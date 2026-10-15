#!/usr/bin/env bash
# Least-privilege Claude Code permission rules of the issue-workflow, merged
# into a project's committed .claude/settings.json by /issue-workflow:setup
# (the mandatory finalization after the user-scoped plugin install; a plugin
# cannot ship `permissions` itself). The catalogue below is derived from the
# inventory in permissions.md; every rule is narrow (one script, one read-only
# command, the workflow artefact directory) and none is `Bash(*)`, a whole
# `scripts/*` directory, a Write/Edit rule or a bypass.
#
#   permissions.sh list [base|sensitive|all]
#       prints `<id>\t<tier>\t<rule>` lines of the catalogue (focused-test rule
#       excluded: it needs --focused)
#   permissions.sh plan  <settings> [--focused <prefix>] [--sensitive <id,...>] [--no-base]
#       read-only: prints one JSON line
#       {file,state:missing|valid,add,present,skippedDeny,skippedAsk,legacy}
#   permissions.sh apply <settings> [--focused <prefix>] [--sensitive <id,...>] [--no-base]
#       appends exactly the `add` rules of `plan` to permissions.allow; no
#       write and no backup when nothing is to add ("changed":false); else a
#       backup <settings>.bak-<UTC timestamp> of an existing file, every other
#       key and entry kept in place, 2-space indent, temp file + jq check + mv
#   --no-base leaves out the base tier (the user declined it; only the
#   approved sensitive ids are planned)
#   permissions.sh match <rule> <command-or-path>
#       exit 0 when the rule matches, 1 otherwise: a model of the documented
#       Claude Code rule semantics (Bash: exact, `*` anywhere, legacy `:*`
#       prefix; Read: gitignore-style `*` and `**`), used by the contract tests
#
# Base tier: the plugin's orchestration scripts, `codex-auth.sh status`,
# `ci-workflow.sh status`, `atomic-pr.sh verified|wait-ci|gate`, read-only gh/git, Read of
# .claude/worktrees/workflow/, and with --focused the run-quiet.sh rule
# narrowed to the focused-test prefix. Sensitive ids (only with --sensitive,
# never by default): local-git, push-pr, merge, close, issue-create,
# ci-fallback (`atomic-pr.sh local-gate`, `ci-workflow.sh disable`).
# Never provisioned: raw git push, git push --delete, git branch -D,
# git reset --hard, git clean, gh pr merge, gh issue close, codex-auth.sh
# ensure, ci-workflow.sh enable, run-quiet.sh with arbitrary commands,
# any Write/Edit rule.
# A rule already in permissions.deny or permissions.ask is never added; legacy
# broader issue-workflow rules are reported, never removed.
#
# Exit codes: 0 ok; 64 usage, unknown sensitive id or jq missing;
# 65 malformed settings (invalid JSON, non-object root or permissions,
# non-array allow/ask/deny) — nothing is written.
set -u

usage() {
  echo "usage: permissions.sh list [base|sensitive|all] | plan|apply <settings> [--focused <prefix>] [--sensitive <id,...>] [--no-base] | match <rule> <command>" >&2
  exit 64
}

CACHE_ROOT='*.claude/plugins/cache/devtools/issue-workflow/*/scripts/'
DEV_ROOT='*plugins/issue-workflow/scripts/'
SENSITIVE_IDS=(local-git push-pr merge close issue-create ci-fallback)

CATALOGUE=()
add_rule() { CATALOGUE+=("$1"$'\t'"$2"$'\t'"$3"); }
# script_rules <id> <tier> <script>: the whole script, quoted or unquoted,
# under the versioned cache root and the --plugin-dir root.
script_rules() {
  local root
  for root in "$CACHE_ROOT" "$DEV_ROOT"; do
    add_rule "$1" "$2" "Bash(bash ${root}$3*)"
  done
}
# sub_rules <id> <tier> <script> <sub>: one subcommand only, quoted and
# unquoted form, both roots.
sub_rules() {
  local root
  for root in "$CACHE_ROOT" "$DEV_ROOT"; do
    add_rule "$1" "$2" "Bash(bash ${root}$3\" $4*)"
    add_rule "$1" "$2" "Bash(bash ${root}$3 $4*)"
  done
}

build_catalogue() {
  local s
  for s in workflow-summary herdr-result herdr-context herdr-agent herdr roles \
           work-packages select-issue-save select-issue outline stack-proposals dev-server \
           repo-inventory; do
    script_rules "$s" base "$s.sh"
  done
  sub_rules codex-auth-status base codex-auth.sh status
  sub_rules ci-workflow-status base ci-workflow.sh status
  for s in verified wait-ci gate; do
    sub_rules atomic-pr-read base atomic-pr.sh "$s"
  done
  add_rule artifact-read base 'Read(**/.claude/worktrees/workflow/**)'
  for s in 'gh issue list' 'gh issue view' 'gh repo view' 'gh pr view' 'gh pr list' 'gh pr checks'; do
    add_rule gh-read base "Bash($s*)"
  done
  for s in 'git status' 'git diff' 'git log' 'git rev-parse' 'git worktree list' 'git branch --show-current'; do
    add_rule git-read base "Bash($s*)"
  done
  for s in 'git add' 'git commit' 'git switch' 'git merge'; do
    add_rule local-git sensitive "Bash($s*)"
  done
  sub_rules push-pr sensitive atomic-pr.sh prepare
  sub_rules merge sensitive atomic-pr.sh merge
  sub_rules ci-fallback sensitive atomic-pr.sh local-gate
  sub_rules ci-fallback sensitive ci-workflow.sh disable
  script_rules close sensitive close-issue.sh
  add_rule issue-create sensitive 'Bash(gh issue create*)'
}

# match_rule <rule> <input>: see the header.
match_rule() {
  local rule="$1" input="$2" tool spec pat
  [[ "$rule" =~ ^([A-Za-z_]+)\((.*)\)$ ]] || { [[ "$rule" == "$input" ]]; return; }
  tool="${BASH_REMATCH[1]}" spec="${BASH_REMATCH[2]}"
  case "$tool" in
    Bash)
      if [[ "$spec" == *':*' ]]; then
        spec="${spec%:\*}"
        [[ "$input" == "$spec" || "${input:0:${#spec}+1}" == "$spec " ]]
        return
      fi
      pat="$(printf '%s' "$spec" | sed 's/[^A-Za-z0-9*]/\\&/g')"
      # shellcheck disable=SC2053
      [[ "$input" == $pat ]]
      ;;
    Read|Edit|Write)
      input="${input//\\//}"
      pat="$(printf '%s' "$spec" | sed -e 's/[^A-Za-z0-9*]/\\&/g' -e 's/\*\*/\x01/g' -e 's/\*/*([!\/])/g' -e 's/\x01/*/g')"
      # shellcheck disable=SC2053
      [[ "$input" == $pat ]] && return 0
      if [[ "$spec" == '**/'* ]]; then
        pat="${pat#\*\\/}"
        # shellcheck disable=SC2053
        [[ "$input" == $pat ]] && return 0
      fi
      return 1
      ;;
    *) return 1 ;;
  esac
}

cmd=${1:-}
[[ -n "$cmd" ]] || usage
shift

if [[ "$cmd" == match ]]; then
  [[ $# -eq 2 ]] || usage
  match_rule "$1" "$2"
  exit $?
fi

build_catalogue

if [[ "$cmd" == list ]]; then
  [[ $# -le 1 ]] || usage
  tier=${1:-all}
  case "$tier" in base|sensitive|all) ;; *) usage ;; esac
  for entry in "${CATALOGUE[@]}"; do
    IFS=$'\t' read -r id t rule <<<"$entry"
    [[ "$tier" == all || "$tier" == "$t" ]] && printf '%s\t%s\t%s\n' "$id" "$t" "$rule"
  done
  exit 0
fi

[[ "$cmd" == plan || "$cmd" == apply ]] || usage
[[ $# -ge 1 ]] || usage
settings="$1"
shift
focused="" focused_set=false sensitive="" with_base=true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --focused) [[ $# -ge 2 ]] || usage; focused="$2"; focused_set=true; shift 2 ;;
    --sensitive) [[ $# -ge 2 ]] || usage; sensitive="$2"; shift 2 ;;
    --no-base) with_base=false; shift ;;
    *) usage ;;
  esac
done
command -v jq >/dev/null 2>&1 || { echo "permissions.sh: jq is required (install jq and put it on the PATH)" >&2; exit 64; }

if [[ "$focused_set" == true ]]; then
  trimmed="${focused//[[:space:]]/}"
  if [[ -z "$trimmed" || "$trimmed" == *'*'* || "$focused" == *')'* ]]; then
    echo "permissions.sh: --focused needs a literal focused-test command prefix without '*' or ')'" >&2
    exit 64
  fi
fi

declare -A selected=()
if [[ -n "$sensitive" ]]; then
  IFS=',' read -r -a ids <<<"$sensitive"
  for id in "${ids[@]}"; do
    id="${id//[[:space:]]/}"
    [[ -n "$id" ]] || continue
    known=false
    for k in "${SENSITIVE_IDS[@]}"; do [[ "$k" == "$id" ]] && known=true; done
    [[ "$known" == true ]] || { echo "permissions.sh: unknown sensitive id '$id' (known: ${SENSITIVE_IDS[*]})" >&2; exit 64; }
    selected["$id"]=1
  done
fi

# The wanted rules in catalogue order.
wanted=()
for entry in "${CATALOGUE[@]}"; do
  IFS=$'\t' read -r id t rule <<<"$entry"
  if [[ "$t" == base ]]; then
    [[ "$with_base" == true ]] || continue
    wanted+=("$rule")
  elif [[ -n "${selected[$id]:-}" ]]; then
    wanted+=("$rule")
  fi
  # The focused-test rule follows the read-only git rules (base tier, derived).
  if [[ "$id" == git-read && "$rule" == 'Bash(git branch --show-current*)' && "$focused_set" == true && "$with_base" == true ]]; then
    wanted+=("Bash(bash ${CACHE_ROOT}run-quiet.sh* *.log ${focused}*)")
    wanted+=("Bash(bash ${DEV_ROOT}run-quiet.sh* *.log ${focused}*)")
  fi
done

state=missing
current='{}'
if [[ -e "$settings" ]]; then
  state=valid
  if ! current="$(jq -e '
        if type != "object" then error("root")
        elif (has("permissions") and (.permissions | type) != "object") then error("permissions")
        elif ([(.permissions // {}) | (.allow, .ask, .deny) | select(. != null) | type] | all(. == "array")) | not then error("lists")
        else . end' "$settings" 2>/dev/null)"; then
    echo "permissions.sh: $settings is not valid JSON or has a malformed permissions block (object with allow/ask/deny arrays expected); nothing was written" >&2
    exit 65
  fi
fi

wanted_json='[]'
[[ ${#wanted[@]} -eq 0 ]] || wanted_json="$(printf '%s\n' "${wanted[@]}" | jq -R . | jq -s -c .)"
planned="$(jq -c --arg file "$settings" --arg state "$state" --argjson wanted "$wanted_json" '
  (.permissions.allow // []) as $allow
  | (.permissions.ask // []) as $ask
  | (.permissions.deny // []) as $deny
  | {file: $file, state: $state,
     add: [ $wanted[] | select(. as $r | ($allow | index([$r])) == null and ($deny | index([$r])) == null and ($ask | index([$r])) == null) ],
     present: [ $wanted[] | select(. as $r | ($allow | index([$r])) != null) ],
     skippedDeny: [ $wanted[] | select(. as $r | ($deny | index([$r])) != null) ],
     skippedAsk: [ $wanted[] | select(. as $r | ($ask | index([$r])) != null and ($deny | index([$r])) == null) ],
     legacy: [ $allow[] | strings | select(. as $r | ($wanted | index([$r])) == null)
               | select((test("issue-workflow") and test("scripts/\\*\\)$")) or . == "Bash(*)" or . == "Bash") ] }' <<<"$current")"

if [[ "$cmd" == plan ]]; then
  printf '%s\n' "$planned" | tr -d '\r'
  exit 0
fi

add_count="$(jq '.add | length' <<<"$planned")"
if [[ "$add_count" -eq 0 ]]; then
  jq -c '. + {changed: false, backup: null}' <<<"$planned" | tr -d '\r'
  exit 0
fi

dir="$(dirname "$settings")"
mkdir -p "$dir" || { echo "permissions.sh: cannot create $dir" >&2; exit 1; }
tmpfile="$(mktemp "$dir/.settings.json.XXXXXX")" || exit 1
# jq on Windows writes CRLF; the settings file keeps LF line endings.
if ! jq --indent 2 --argjson add "$(jq -c '.add' <<<"$planned")" '
      if has("permissions") then .permissions.allow = ((.permissions.allow // []) + $add)
      else . + {permissions: {allow: $add}} end' <<<"$current" >"$tmpfile.crlf" \
   || ! tr -d '\r' <"$tmpfile.crlf" >"$tmpfile" \
   || ! jq -e 'type == "object"' "$tmpfile" >/dev/null 2>&1; then
  rm -f "$tmpfile" "$tmpfile.crlf"
  echo "permissions.sh: merge failed; $settings unchanged" >&2
  exit 1
fi
rm -f "$tmpfile.crlf"
backup=""
if [[ -e "$settings" ]]; then
  base_name="$settings.bak-$(date -u +%Y%m%dT%H%M%SZ)"
  backup="$base_name"
  n=1
  while [[ -e "$backup" ]]; do backup="$base_name.$n"; n=$((n + 1)); done
  cp -p "$settings" "$backup" || { rm -f "$tmpfile"; echo "permissions.sh: cannot write backup $backup" >&2; exit 1; }
fi
mv "$tmpfile" "$settings" || { rm -f "$tmpfile"; exit 1; }
jq -c --arg backup "$backup" '. + {changed: true, backup: (if $backup == "" then null else $backup end)}' <<<"$planned" | tr -d '\r'
