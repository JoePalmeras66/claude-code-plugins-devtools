#!/usr/bin/env bash
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
tmp="$(fixture_tmpdir auto-preflight-github)"
trap 'rm -rf "$tmp"' EXIT
repo="$tmp/repo"
mkdir -p "$repo" "$tmp/bin" "$tmp/herdr" "$tmp/gh" "$tmp/profiles" "$tmp/codex-home" "$tmp/xdg"
export XDG_CONFIG_HOME="$tmp/xdg"
git -C "$repo" init -q
printf '.claude/worktrees/\n' >"$repo/.gitignore"
git -C "$repo" config user.email test@example.invalid
git -C "$repo" config user.name Test

export HERDR_FAKE_DIR="$tmp/herdr" GH_FAKE_DIR="$tmp/gh"
export CLAUDE_ISSUE_HERDR_BIN="$plugin_root/tests/fakes/herdr"
export PATH="$tmp/bin:$PATH"
export CLAUDE_ISSUE_CLAUDE_BIN=claude CLAUDE_ISSUE_CODEX_BIN=codex
export CLAUDE_ISSUE_CLAUDE_CONFIG="$tmp/claude.json" CODEX_HOME="$tmp/codex-home"
export CLAUDE_ISSUE_REPO=owner/repo CLAUDE_ISSUE_BASE_BRANCH=main CLAUDE_ISSUE_CI_CHECK=ci
export CLAUDE_ISSUE_VERIFY_CMD=true CLAUDE_ISSUE_BUILD_PATTERN=build CLAUDE_ISSUE_SIGNAL_PATTERN=PASS
export CLAUDE_ISSUE_SOURCE_EXT=sh CLAUDE_ISSUE_SOURCE_ROOTS=src CLAUDE_ISSUE_IGNORE_DIRS=dist
export CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX='bash test.sh'
cat >"$tmp/bin/codex" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == 'login status' ]] || exit 70
printf 'Logged in using ChatGPT\n'
EOF
cat >"$tmp/bin/claude" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == 'auth status --json' ]] || exit 70
printf '{"loggedIn":true}\n'
EOF
cp "$plugin_root/tests/fakes/gh" "$tmp/bin/gh"
chmod +x "$tmp/bin/codex" "$tmp/bin/claude" "$tmp/bin/gh"
[[ "$(command -v gh)" == "$tmp/bin/gh" ]] || { echo 'FAIL fake gh is not first on PATH' >&2; exit 1; }

profiles_root="$(cd "$plugin_root/../.." && pwd)/herdr-plugins/issue-workflow-profiles"
scenario() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$5"; }
scenario '--version' 0 'herdr 0.9.1\n' '' "$HERDR_FAKE_DIR/scenario"
scenario 'status --json' 0 '{"server":{"running":true}}\n' '' "$HERDR_FAKE_DIR/scenario"
plugin_list="$(jq -cn --arg r "$profiles_root" '{plugins:[{plugin_id:"issue-workflow.profiles",plugin_root:$r,enabled:true}]}')"
scenario 'plugin list --json' 0 "$plugin_list\n" '' "$HERDR_FAKE_DIR/scenario"
scenario 'plugin config-dir issue-workflow.profiles' 0 "$tmp/profiles\n" '' "$HERDR_FAKE_DIR/scenario"
for role in issue-planner work-package-planner issue-implementer implementation-merger acceptance-verifier implementation-fixer issue-close; do
  printf '[profile %s]\nkind = claude\nmodel = sonnet\nargs = --model ${model}\n\n' "$role" >>"$tmp/profiles/profiles.ini"
done
jq -cn --arg p "$repo" '{projects:{($p):{hasTrustDialogAccepted:true}}}' >"$CLAUDE_ISSUE_CLAUDE_CONFIG"

gh_base() {
  : >"$GH_FAKE_DIR/scenario"
  scenario 'auth status' 0 '' '' "$GH_FAKE_DIR/scenario"
  scenario 'repo view owner/repo --json nameWithOwner,defaultBranchRef,viewerPermission' 0 \
    '{"nameWithOwner":"owner/repo","defaultBranchRef":{"name":"main"},"viewerPermission":"WRITE"}\n' '' "$GH_FAKE_DIR/scenario"
  scenario 'api repos/owner/repo/rules/branches/main' 0 '[]\n' '' "$GH_FAKE_DIR/scenario"
  scenario 'api repos/owner/repo/branches/main' 0 '{"protected":false}\n' '' "$GH_FAKE_DIR/scenario"
  scenario 'repo view owner/repo --json mergeCommitAllowed,squashMergeAllowed,rebaseMergeAllowed' 0 \
    '{"mergeCommitAllowed":false,"squashMergeAllowed":true,"rebaseMergeAllowed":false}\n' '' "$GH_FAKE_DIR/scenario"
}
override() {
  scenario "$1" "$2" "$3" "${4:-}" "$tmp/override"
  cat "$GH_FAKE_DIR/scenario" >>"$tmp/override"
  mv "$tmp/override" "$GH_FAKE_DIR/scenario"
}
snapshot() {
  git status --porcelain --ignored
  find . -type f -print | LC_ALL=C sort | while IFS= read -r file; do cksum "$file"; done
}
read_only_gh() {
  local line word next i
  local -a words=()
  [[ -f "$GH_FAKE_DIR/calls.log" ]] || { echo 'missing gh calls.log' >&2; return 1; }
  while IFS= read -r line; do
    [[ ! $line =~ (^|[[:space:]])pr[[:space:]] && ! $line =~ (^|[[:space:]])repo[[:space:]]edit([[:space:]]|$) \
      && ! $line =~ (^|[[:space:]])workflow[[:space:]] ]] || { echo "mutating gh call: $line" >&2; return 1; }
    read -r -a words <<<"$line"
    for ((i=0; i<${#words[@]}; i++)); do
      word=${words[i]}
      case $word in
        -X|--method)
          next=${words[i+1]:-}
          [[ $next == GET ]] || { echo "non-GET gh method: $line" >&2; return 1; }
          ((i+=1)) ;;
        -X=*|--method=*)
          [[ ${word#*=} == GET ]] || { echo "non-GET gh method: $line" >&2; return 1; } ;;
        -X*)
          [[ ${word#-X} == GET ]] || { echo "non-GET gh method: $line" >&2; return 1; } ;;
      esac
    done
  done <"$GH_FAKE_DIR/calls.log"
}
failures=0
run_case() {
  local name=$1 expected_rc=$2 expected_code=$3 expected_strategy=$4 kind=$5 before after output rc
  shift 5
  : >"$GH_FAKE_DIR/calls.log"
  before="$(snapshot)"
  set +e
  output="$(bash "$@" 2>"$tmp/err")"; rc=$?
  set -e
  after="$(snapshot)"
  if [[ $before != "$after" ]]; then echo "FAIL $name: repository changed" >&2; failures=$((failures+1)); return; fi
  if ! read_only_gh; then echo "FAIL $name: unsafe gh call" >&2; failures=$((failures+1)); return; fi
  if [[ $rc != "$expected_rc" ]]; then
    echo "FAIL $name: exit $rc, expected $expected_rc; output: $output; stderr: $(cat "$tmp/err")" >&2
    failures=$((failures+1)); return
  fi
  if [[ $(printf '%s\n' "$output" | wc -l) != 1 || $output == *$'\r'* ]]; then
    echo "FAIL $name: expected one LF-terminated JSON line" >&2; failures=$((failures+1)); return
  fi
  if [[ $kind == global ]]; then
    if ! printf '%s\n' "$output" | jq -e --arg code "$expected_code" --arg strategy "$expected_strategy" '
      .stage=="global" and (.checks|type=="array") and
      (if $code=="" then .result=="PASS" and .failureClass==null and .failed==[]
       else .result=="AUTO_PRECONDITION_FAILED" and .failureClass=="AUTO_PRECONDITION_FAILED"
         and (.failed|index($code)!=null) and any(.checks[]; .status=="fail" and .code==$code) end) and
      (if $strategy=="" then .mergeStrategy==null else .mergeStrategy==$strategy end)
    ' >/dev/null; then
      echo "FAIL $name: wrong preflight JSON: $output" >&2; failures=$((failures+1)); return
    fi
  else
    if ! printf '%s\n' "$output" | jq -e --arg code "$expected_code" --arg strategy "$expected_strategy" '
      if $code=="usage" then false
      elif $code=="" then .mergeStrategy==$strategy
      else .result==$code end
    ' >/dev/null; then
      if [[ $expected_code != usage || -n $output ]]; then
        echo "FAIL $name: wrong merge-strategy JSON: $output" >&2; failures=$((failures+1)); return
      fi
    fi
  fi
  echo "PASS $name"
}

cd "$repo"
gh_base
override 'auth status' 1 '' 'not authenticated\n'
run_case gh_unauthenticated 7 gh_unauthenticated squash global "$plugin_root/scripts/auto-preflight.sh" global

gh_base
override 'repo view owner/repo --json nameWithOwner,defaultBranchRef,viewerPermission' 0 \
  '{"nameWithOwner":"owner/repo","defaultBranchRef":{"name":"main"},"viewerPermission":"READ"}\n'
run_case gh_permission_insufficient 7 gh_permission_insufficient squash global "$plugin_root/scripts/auto-preflight.sh" global

gh_base
override 'api repos/owner/repo/rules/branches/main' 0 \
  '[{"type":"pull_request","parameters":{"required_approving_review_count":1}}]\n'
run_case ruleset_human_approval 7 human_approval_required squash global "$plugin_root/scripts/auto-preflight.sh" global

gh_base
override 'api repos/owner/repo/branches/main' 0 '{"protected":true}\n'
override 'api repos/owner/repo/branches/main/protection' 0 \
  '{"required_pull_request_reviews":{"required_approving_review_count":1}}\n'
run_case classic_human_approval 7 human_approval_required squash global "$plugin_root/scripts/auto-preflight.sh" global

gh_base
override 'api repos/owner/repo/branches/main' 0 '{"protected":true}\n'
override 'api repos/owner/repo/branches/main/protection' 1 '' 'HTTP 403 Forbidden\n'
run_case protection_403 7 branch_rules_unreadable squash global "$plugin_root/scripts/auto-preflight.sh" global

gh_base
override 'api repos/owner/repo/rules/branches/main' 0 '[{"type":"merge_queue"}]\n'
run_case merge_queue 7 merge_queue_required squash global "$plugin_root/scripts/auto-preflight.sh" global

export CLAUDE_ISSUE_CI_WORKFLOW=ci.yml
unset CLAUDE_ISSUE_CI_CHECK
gh_base
override 'api repos/owner/repo/actions/workflows/ci.yml --jq .state' 0 'active\n'
run_case ci_unconfigured_active 7 ci_check_unconfigured squash global "$plugin_root/scripts/auto-preflight.sh" global

gh_base
override 'api repos/owner/repo/actions/workflows/ci.yml --jq .state' 0 'disabled_manually\n'
run_case ci_unconfigured_disabled 0 '' squash global "$plugin_root/scripts/auto-preflight.sh" global
unset CLAUDE_ISSUE_CI_WORKFLOW
export CLAUDE_ISSUE_CI_CHECK=ci

gh_base
override 'repo view owner/repo --json mergeCommitAllowed,squashMergeAllowed,rebaseMergeAllowed' 0 \
  '{"mergeCommitAllowed":false,"squashMergeAllowed":true,"rebaseMergeAllowed":true}\n'
run_case merge_ambiguous 7 merge_strategy_ambiguous '' global "$plugin_root/scripts/auto-preflight.sh" global

gh_base
run_case merge_single_method 0 '' squash global "$plugin_root/scripts/auto-preflight.sh" global
run_case merge_cli_single 0 '' squash cli "$plugin_root/scripts/merge-strategy.sh" owner/repo main

gh_base
override 'repo view owner/repo --json mergeCommitAllowed,squashMergeAllowed,rebaseMergeAllowed' 0 \
  '{"mergeCommitAllowed":false,"squashMergeAllowed":true,"rebaseMergeAllowed":true}\n'
run_case merge_cli_ambiguous 7 merge_strategy_ambiguous '' cli "$plugin_root/scripts/merge-strategy.sh" owner/repo main

gh_base
run_case merge_cli_usage 64 usage '' cli "$plugin_root/scripts/merge-strategy.sh" owner/repo

: >"$GH_FAKE_DIR/calls.log"
before="$(snapshot)"
if grep -Eq -- '--admin|bypass|ci-workflow\.sh disable' "$plugin_root/scripts/auto-preflight.sh"; then
  echo 'FAIL forbidden_source_text: auto-preflight.sh contains a forbidden string' >&2
  failures=$((failures+1))
elif [[ $(snapshot) != "$before" ]] || ! read_only_gh; then
  echo 'FAIL forbidden_source_text: repository changed or unsafe gh call' >&2
  failures=$((failures+1))
else
  echo 'PASS forbidden_source_text'
fi
if ((failures)); then echo "FAIL auto-preflight GitHub tests: $failures case(s)" >&2; exit 1; fi
echo 'PASS auto-preflight GitHub tests'
