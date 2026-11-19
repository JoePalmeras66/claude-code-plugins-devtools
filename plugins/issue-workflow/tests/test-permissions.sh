#!/usr/bin/env bash
# Test of scripts/permissions.sh (issue #159): the least-privilege permission
# rules /issue-workflow:setup merges into a project's .claude/settings.json.
# Behaviour cases (fresh, existing merge, deny/ask precedence, idempotence,
# reconfiguration, malformed JSON, declined grants, selective opt-in), the
# catalogue contract (no wildcard/bypass, matcher accepts the real command
# shapes and rejects the high-risk ones), regressions of the gates and agent
# tool lists, and doc assertions. Everything runs in a temp dir; no network.
#   bash plugins/issue-workflow/tests/test-permissions.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
repo_root="$(cd "$plugin_root/../.." && pwd)"
perm="$plugin_root/scripts/permissions.sh"
hooks="$plugin_root/scripts/hooks"
[[ -x "$perm" ]] || { echo "$perm must exist and be executable" >&2; exit 1; }
[[ "$(git -C "$plugin_root" ls-files -s scripts/permissions.sh | cut -d' ' -f1)" != 100644 ]] \
  || { echo "permissions.sh must be executable in git" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

tmp="$(fixture_tmpdir claude-permissions-test)"
trap 'rm -rf "$tmp" || true' EXIT
# Skills are read as their corpus: SKILL.md with its triggered references inlined (issue 110).
. "$plugin_root/tests/lib/skill-corpus.sh"
skill_corpus "$plugin_root/skills/develop-issue" >"$tmp/develop-issue-SKILL.md"
skill_corpus "$plugin_root/skills/setup" >"$tmp/setup-SKILL.md"

fail() { echo "test-permissions: $*" >&2; exit 1; }
hash_of() { cksum <"$1" | cut -d' ' -f1-2; }
backups() { find "$(dirname "$1")" -maxdepth 1 -name "$(basename "$1").bak-*" | wc -l | tr -d ' '; }
focus='bash plugins/issue-workflow/tests/'

# --- usage ---------------------------------------------------------------
rc=0; bash "$perm" >/dev/null 2>&1 || rc=$?; [[ $rc == 64 ]] || fail "no arguments must exit 64 (got $rc)"
rc=0; bash "$perm" bogus >/dev/null 2>&1 || rc=$?; [[ $rc == 64 ]] || fail "unknown subcommand must exit 64 (got $rc)"
rc=0; bash "$perm" list nope >/dev/null 2>&1 || rc=$?; [[ $rc == 64 ]] || fail "unknown tier must exit 64 (got $rc)"
rc=0; bash "$perm" plan "$tmp/x.json" --focused '' >/dev/null 2>&1 || rc=$?; [[ $rc == 64 ]] || fail "empty --focused must exit 64"
rc=0; bash "$perm" plan "$tmp/x.json" --focused '*' >/dev/null 2>&1 || rc=$?; [[ $rc == 64 ]] || fail "wildcard --focused must exit 64"

# --- catalogue contract --------------------------------------------------
all="$(bash "$perm" list all)"
base="$(bash "$perm" list base)"
sens="$(bash "$perm" list sensitive)"
[[ -n "$base" && -n "$sens" ]] || fail "catalogue tiers must not be empty"
[[ "$(wc -l <<<"$all")" -eq $(( $(wc -l <<<"$base") + $(wc -l <<<"$sens") )) ]] || fail "all = base + sensitive"
[[ "$(bash "$perm" list all)" == "$all" ]] || fail "catalogue order must be deterministic"
for id in local-git push-pr merge close issue-create ci-fallback; do
  cut -f1 <<<"$sens" | grep -Fx "$id" >/dev/null || fail "sensitive id $id missing"
  cut -f1 <<<"$base" | grep -Fx "$id" >/dev/null && fail "sensitive id $id must not be in the base tier"
done
while IFS=$'\t' read -r id tier rule; do
  case "$rule" in
    'Bash(*)'|'Bash'|'Bash(bash *)'|Write\(*|Edit\(*|*'/scripts/*)'|*'/scripts/*"'*) fail "forbidden rule in catalogue: $rule" ;;
  esac
  grep -Eiq 'bypassPermissions|dangerously|skip-permissions' <<<"$rule" && fail "bypass in catalogue: $rule"
  grep -Eq '[0-9]+\.[0-9]+\.[0-9]+' <<<"$rule" && fail "versioned rule in catalogue: $rule"
  [[ "$rule" =~ ^(Bash|Read)\(.+\)$ ]] || fail "rule $rule must be Bash(...) or Read(...)"
  : "$id" "$tier"
done <<<"$all"

# matcher semantics
m() { bash "$perm" match "$1" "$2"; }
m 'Bash(npm run test)' 'npm run test' || fail "exact rule must match"
m 'Bash(npm run test)' 'npm run test x' && fail "exact rule must not match a longer command"
m 'Bash(npm run:*)' 'npm run lint' || fail "legacy :* prefix must match"
m 'Bash(npm run:*)' 'npm runx' && fail "legacy :* prefix must respect the word boundary"
m 'Bash(git diff *)' 'git diff --stat' || fail "* must match"
m 'Read(**/.claude/worktrees/workflow/**)' 'C:\r\.claude\worktrees\workflow\issue-1\plan.md' || fail "Read ** must match a Windows path"
m 'Read(**/.claude/worktrees/workflow/**)' '/home/u/r/.claude/worktrees/issue-1/src/a.sh' && fail "Read rule must not match a package worktree source"
m 'Read(src/*.sh)' 'src/a/b.sh' && fail "Read * must not cross /"

base_rules="$(cut -f3 <<<"$base")"
[[ "$(wc -l <<<"$base_rules")" -eq 59 ]] || fail "base tier must have 59 rules"
[[ "$(awk -F'\t' '$1=="ci-workflow-status" && $2=="base" {print $3}' <<<"$base" | wc -l)" -eq 4 ]] || fail "base tier must have four ci-workflow.sh status rules"
base_matches() { # <command>: 0 when any base rule (plus the focused rule) matches
  local r
  while IFS= read -r r; do m "$r" "$1" && return 0; done <<<"$base_rules"
  for r in "Bash(bash *.claude/plugins/cache/devtools/issue-workflow/*/scripts/run-quiet.sh* *.log ${focus}*)" \
           "Bash(bash *plugins/issue-workflow/scripts/run-quiet.sh* *.log ${focus}*)"; do
    m "$r" "$1" && return 0
  done
  return 1
}
win_root='C:/Users/x/.claude/plugins/cache/devtools/issue-workflow/0.9.0'
posix_root='/home/u/.claude/plugins/cache/devtools/issue-workflow/0.10.1'
dev_root='/home/u/src/claude-code-plugins-devtools/plugins/issue-workflow'
calls=(
  'workflow-summary.sh set 1 a=b' 'herdr-result.sh collect 1 single' 'herdr-context.sh open 1'
  'herdr-agent.sh wait iw-1-single' 'herdr.sh probe' 'roles.sh gates issue-implementer'
  'work-packages.sh status 1' 'select-issue-save.sh next' 'select-issue.sh 7' 'outline.sh a.sh'
  'stack-proposals.sh list' 'dev-server.sh stop 1' 'codex-auth.sh status'
  'atomic-pr.sh verified 1' 'atomic-pr.sh wait-ci 1' 'atomic-pr.sh gate 1'
  'repo-inventory.sh ensure' 'ci-workflow.sh status'
)
for call in "${calls[@]}"; do
  script="${call%% *}" args="${call#* }"
  for root in "$win_root" "$posix_root" "$dev_root"; do
    base_matches "bash \"$root/scripts/$script\" $args" || fail "base tier must allow quoted: bash \"$root/scripts/$script\" $args"
    base_matches "bash $root/scripts/$script $args" || fail "base tier must allow unquoted: bash $root/scripts/$script $args"
  done
done
for cmd in 'gh issue view 7 --json title' 'gh pr checks 3' 'git status --short' 'git diff --stat' 'git log --oneline -5' \
           "bash \"$win_root/scripts/run-quiet.sh\" C:/r/logs/01-x.log bash plugins/issue-workflow/tests/test-herdr.sh"; do
  base_matches "$cmd" || fail "base tier must allow: $cmd"
done
for cmd in "bash \"$win_root/scripts/atomic-pr.sh\" merge 1" "bash $win_root/scripts/atomic-pr.sh prepare 1" \
           "bash \"$win_root/scripts/atomic-pr.sh\" local-gate 1" "bash $win_root/scripts/ci-workflow.sh disable" \
           "bash \"$win_root/scripts/close-issue.sh\" 1 2" "bash \"$win_root/scripts/codex-auth.sh\" ensure" \
           'git push origin HEAD' 'git push --delete origin b' 'git branch -D b' 'gh pr merge 3' 'gh issue close 7' \
           'gh issue create --title x' 'git commit -m x' 'git reset --hard' 'git clean -fd' \
           "bash \"$win_root/scripts/run-quiet.sh\" C:/r/logs/01-x.log npm run evil"; do
  base_matches "$cmd" && fail "base tier must reject: $cmd"
done
sens_ok() { # <id> <command>
  local r
  while IFS= read -r r; do m "$r" "$2" && return 0; done < <(awk -F'\t' -v i="$1" '$1==i{print $3}' <<<"$sens")
  return 1
}
sens_ok push-pr "bash \"$win_root/scripts/atomic-pr.sh\" prepare 1" || fail "push-pr must allow atomic-pr.sh prepare"
sens_ok merge "bash \"$win_root/scripts/atomic-pr.sh\" merge 1" || fail "merge must allow atomic-pr.sh merge"
sens_ok close "bash \"$win_root/scripts/close-issue.sh\" 1 2" || fail "close must allow close-issue.sh"
sens_ok issue-create 'gh issue create --title x' || fail "issue-create must allow gh issue create"
sens_ok local-git 'git commit -m x' || fail "local-git must allow git commit"
sens_ok ci-fallback "bash \"$win_root/scripts/atomic-pr.sh\" local-gate 1" || fail "ci-fallback must allow atomic-pr.sh local-gate"
sens_ok ci-fallback "bash $dev_root/scripts/ci-workflow.sh disable" || fail "ci-fallback must allow ci-workflow.sh disable"
for id in local-git push-pr merge close issue-create; do
  for cmd in 'git push origin HEAD' 'gh pr merge 3' 'gh issue close 7' 'git branch -D b'; do
    sens_ok "$id" "$cmd" && fail "$id must never allow: $cmd"
  done
done
for cmd in "bash \"$win_root/scripts/ci-workflow.sh\" enable" "bash $dev_root/scripts/ci-workflow.sh enable"; do
  while IFS= read -r rule; do
    m "$rule" "$cmd" && fail "catalogue must never allow: $cmd (rule: $rule)"
  done <<<"$(cut -f3 <<<"$all")"
done

# --- fresh install: missing .claude/ and file -----------------------------
fresh="$tmp/fresh/.claude/settings.json"
mkdir -p "$tmp/fresh"
out="$(bash "$perm" plan "$fresh" --focused "$focus")"
[[ "$(jq -r .state <<<"$out")" == missing ]] || fail "plan of a missing file must report state missing"
[[ ! -e "$tmp/fresh/.claude" ]] || fail "plan must never write"
out="$(bash "$perm" apply "$fresh" --focused "$focus")"
[[ "$(jq -r .changed <<<"$out")" == true && "$(jq -r .backup <<<"$out")" == null ]] || fail "fresh apply: changed true, no backup: $out"
jq -e . "$fresh" >/dev/null || fail "fresh file must be valid JSON"
[[ "$(jq -r '.permissions.allow | length' "$fresh")" -eq $(( $(wc -l <<<"$base") + 2 )) ]] || fail "fresh file must hold the base tier plus the focused rule"
jq -e --arg f "$focus" '.permissions.allow | any(contains("run-quiet.sh") and contains($f))' "$fresh" >/dev/null || fail "focused rule missing"
jq -e '.permissions.allow | any(contains("atomic-pr.sh\" merge") or contains("close-issue") or startswith("Bash(git commit"))' "$fresh" >/dev/null \
  && fail "fresh apply without --sensitive must not add a sensitive rule"
[[ "$(head -c 4 "$fresh" | tail -c 2)" == '  ' ]] || fail "output must use 2-space indentation"

# --- existing settings merge --------------------------------------------
exist="$tmp/exist/.claude/settings.json"
mkdir -p "$(dirname "$exist")"
cat >"$exist" <<'JSON'
{
  "env": {"CLAUDE_ISSUE_VERIFY_CMD": "make verify", "X": "a\\b"},
  "enabledPlugins": {"issue-workflow@devtools": true},
  "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "true"}]}]},
  "unknownKey": [1, {"z": null}],
  "permissions": {
    "defaultMode": "default",
    "allow": ["Bash(make lint)", "Bash(git status*)", "Bash(make lint)",
              "Bash(bash *.claude/plugins/cache/devtools/issue-workflow/*/scripts/*)"],
    "ask": ["Bash(gh pr list*)"],
    "deny": ["Bash(git diff*)", "Read(.env)"]
  }
}
JSON
before="$tmp/exist-before.json"; cp "$exist" "$before"
out="$(bash "$perm" plan "$exist" --focused "$focus")"
[[ "$(hash_of "$exist")" == "$(hash_of "$before")" ]] || fail "plan must not write"
jq -e '.present == ["Bash(git status*)"]' <<<"$out" >/dev/null || fail "plan must report present rules: $out"
jq -e '.skippedDeny == ["Bash(git diff*)"] and .skippedAsk == ["Bash(gh pr list*)"]' <<<"$out" >/dev/null || fail "plan must report deny/ask skips: $out"
jq -e '.legacy == ["Bash(bash *.claude/plugins/cache/devtools/issue-workflow/*/scripts/*)"]' <<<"$out" >/dev/null || fail "plan must report the legacy rule: $out"
out="$(bash "$perm" apply "$exist" --focused "$focus")"
backup="$(jq -r .backup <<<"$out")"
[[ "$(jq -r .changed <<<"$out")" == true && -f "$backup" ]] || fail "apply must change and back up: $out"
cmp -s "$backup" "$before" || fail "backup must be the original file"
[[ "$(backups "$exist")" == 1 ]] || fail "exactly one backup expected"
strip='del(.permissions.allow)'
[[ "$(jq -S "$strip" "$exist")" == "$(jq -S "$strip" "$before")" ]] || fail "every key but permissions.allow must survive unchanged"
[[ "$(jq -c 'keys_unsorted' "$exist")" == "$(jq -c 'keys_unsorted' "$before")" ]] || fail "top-level key order must be kept"
[[ "$(jq -c '.permissions | keys_unsorted' "$exist")" == "$(jq -c '.permissions | keys_unsorted' "$before")" ]] || fail "permissions key order must be kept"
jq -e --slurpfile b "$before" '.permissions.allow[0:4] == $b[0].permissions.allow' "$exist" >/dev/null || fail "existing allow entries must stay first and in order (duplicates kept)"
jq -e '[.permissions.allow[] | select(. == "Bash(git diff*)" or . == "Bash(gh pr list*)")] | length == 0' "$exist" >/dev/null || fail "deny/ask-listed rules must never be added"
jq -e '[.permissions.allow[4:][]] | length == (unique | length)' "$exist" >/dev/null || fail "added rules must be unique"
jq -e '.permissions.allow | index("Bash(bash *.claude/plugins/cache/devtools/issue-workflow/*/scripts/*)") != null' "$exist" >/dev/null || fail "legacy rule must never be removed"

# --- idempotent rerun -------------------------------------------------------
h1="$(hash_of "$exist")"
out="$(bash "$perm" apply "$exist" --focused "$focus")"
[[ "$(jq -r .changed <<<"$out")" == false && "$(jq -r .backup <<<"$out")" == null ]] || fail "second apply must be a no-op: $out"
[[ "$(hash_of "$exist")" == "$h1" ]] || fail "second apply must not change the file"
[[ "$(backups "$exist")" == 1 ]] || fail "second apply must not create a backup"

# --- reconfiguration: new focused prefix ------------------------------------
out="$(bash "$perm" apply "$exist" --focused 'npm test -- ')"
[[ "$(jq -r '.add | length' <<<"$out")" == 2 ]] || fail "reconfigure must add exactly the two new focused rules: $out"
jq -e --arg f "$focus" '.permissions.allow | any(contains($f))' "$exist" >/dev/null || fail "reconfigure must keep the old focused rule"
jq -e '.permissions.allow | any(contains("npm test -- "))' "$exist" >/dev/null || fail "reconfigure must add the new focused rule"
[[ "$(backups "$exist")" == 2 ]] || fail "a changing apply must create a new backup"

# --- selective opt-in --------------------------------------------------------
out="$(bash "$perm" apply "$exist" --focused "$focus" --sensitive push-pr)"
jq -e '(.add | length) == 4 and all(.add[]; contains("atomic-pr.sh") and contains("prepare"))' <<<"$out" >/dev/null || fail "--sensitive push-pr must add only push-pr: $out"
jq -e '.permissions.allow | any(contains("close-issue") or contains("\" merge") or startswith("Bash(gh issue create"))' "$exist" >/dev/null \
  && fail "unselected sensitive ids must not be added"
fallback_rules="$(awk -F'\t' '$1=="ci-fallback" {print $3}' <<<"$sens")"
[[ "$(wc -l <<<"$fallback_rules")" -eq 8 ]] || fail "ci-fallback must have eight rules"
[[ "$(grep -Fc 'atomic-pr.sh" local-gate' <<<"$fallback_rules")" -eq 2 \
   && "$(grep -Fc 'atomic-pr.sh local-gate' <<<"$fallback_rules")" -eq 2 \
   && "$(grep -Fc 'ci-workflow.sh" disable' <<<"$fallback_rules")" -eq 2 \
   && "$(grep -Fc 'ci-workflow.sh disable' <<<"$fallback_rules")" -eq 2 ]] || fail "ci-fallback must contain only local-gate and disable rules"
fallback="$tmp/fallback/settings.json"
out="$(bash "$perm" plan "$fallback" --no-base --sensitive ci-fallback)"
expected_fallback="$(jq -R . <<<"$fallback_rules" | jq -s .)"
jq -e --argjson expected "$expected_fallback" '(.add | length) == 8 and .add == $expected' <<<"$out" >/dev/null || fail "ci-fallback must add only its eight rules: $out"
all_sensitive='local-git,push-pr,merge,close,issue-create,ci-fallback'
out="$(bash "$perm" plan "$tmp/all-sensitive/settings.json" --sensitive "$all_sensitive")"
while IFS= read -r rule; do
  for cmd in "bash \"$win_root/scripts/ci-workflow.sh\" enable" "bash $dev_root/scripts/ci-workflow.sh enable"; do
    m "$rule" "$cmd" && fail "plan with all sensitive ids must never allow: $cmd (rule: $rule)"
  done
done < <(jq -r '.add[]' <<<"$out")
rc=0; bash "$perm" apply "$exist" --sensitive nope >/dev/null 2>&1 || rc=$?; [[ $rc == 64 ]] || fail "unknown sensitive id must exit 64 (got $rc)"
nb="$tmp/nobase/settings.json"
out="$(bash "$perm" apply "$nb" --no-base --sensitive merge)"
[[ "$(jq -r '.permissions.allow | length' "$nb")" == 4 ]] || fail "--no-base --sensitive merge must add only the merge rules"
out="$(bash "$perm" apply "$tmp/nobase2/settings.json" --no-base)"
[[ "$(jq -r .changed <<<"$out")" == false && ! -e "$tmp/nobase2/settings.json" ]] || fail "--no-base without ids must write nothing"

# --- declined grants: plan only, never apply ---------------------------------
dec="$tmp/declined/.claude/settings.json"; mkdir -p "$(dirname "$dec")"
printf '{\n  "env": {}\n}\n' >"$dec"; hd="$(hash_of "$dec")"
bash "$perm" plan "$dec" --focused "$focus" --sensitive merge,close >/dev/null
[[ "$(hash_of "$dec")" == "$hd" && "$(backups "$dec")" == 0 ]] || fail "declined grants (plan only) must leave the file unchanged"

# --- malformed JSON ------------------------------------------------------------
for body in '{"env": {' '[1,2]' '{"permissions": []}' '{"permissions": {"allow": "Bash(x)"}}' '{"permissions": {"deny": {}}}'; do
  bad="$tmp/bad/settings.json"; rm -rf "$tmp/bad"; mkdir -p "$tmp/bad"; printf '%s' "$body" >"$bad"; hb="$(hash_of "$bad")"
  for sub in plan apply; do
    rc=0; bash "$perm" "$sub" "$bad" --focused "$focus" >/dev/null 2>&1 || rc=$?
    [[ $rc == 65 ]] || fail "$sub of malformed settings '$body' must exit 65 (got $rc)"
  done
  [[ "$(hash_of "$bad")" == "$hb" && "$(backups "$bad")" == 0 ]] || fail "malformed settings must stay byte-identical without backup"
  [[ "$(find "$tmp/bad" -type f | wc -l | tr -d ' ')" == 1 ]] || fail "malformed settings: no temp file may remain"
done

# --- jq missing fails closed ------------------------------------------------------
mkdir -p "$tmp/nojq"; for t in bash dirname sed cat; do ln -s "$(command -v "$t")" "$tmp/nojq/$t" 2>/dev/null || true; done
rc=0; PATH="$tmp/nojq" "$(command -v bash)" "$perm" apply "$tmp/nojq-settings.json" >/dev/null 2>&1 || rc=$?
[[ $rc == 64 && ! -e "$tmp/nojq-settings.json" ]] || fail "missing jq must exit 64 and write nothing (got $rc)"

# --- gate regressions ---------------------------------------------------------------
bash "$hooks/restrict-plan-write.sh" --path "$repo_root/plugins/issue-workflow/scripts/permissions.sh" >/dev/null 2>&1 && fail "plan-write gate must block a source path"
bash "$hooks/restrict-plan-write.sh" --path "$repo_root/.claude/worktrees/workflow/issue-1/plan.md" >/dev/null 2>&1 || fail "plan-write gate must allow plan.md"
export CLAUDE_ISSUE_BUILD_PATTERN='bash plugins/issue-workflow/tests/' CLAUDE_ISSUE_VERIFY_CMD='make verify-all'
rc=0; bash "$hooks/require-run-quiet.sh" --command 'bash plugins/issue-workflow/tests/test-herdr.sh' >/dev/null 2>&1 || rc=$?
[[ $rc == 2 ]] || fail "run-quiet gate must still block a bare focused test (got $rc)"
rc=0; bash "$hooks/deny-full-gate.sh" --command 'make verify-all' >/dev/null 2>&1 || rc=$?
[[ $rc == 2 ]] || fail "no-full-gate must still block the complete verification command (got $rc)"
rc=0; bash "$hooks/deny-full-gate.sh" --command "bash \"$win_root/scripts/run-quiet.sh\" l.log make verify-all" >/dev/null 2>&1 || rc=$?
[[ $rc == 2 ]] || fail "no-full-gate must block the gate wrapped in run-quiet.sh (got $rc)"
unset CLAUDE_ISSUE_BUILD_PATTERN CLAUDE_ISSUE_VERIFY_CMD
adapter="$(sed -n '/^claude_adapter_argv() {/,/^}/p' "$plugin_root/scripts/herdr-agent.sh")"
# Issue #176: the allowlist starts empty; the chrome tools (and --chrome) are left out only for BROWSER_REQUIRED: no.
grep -Fq 'local -a rules=()' <<<"$adapter" || fail "verifier allowlist must start empty"
grep -Fq "[[ \"\$browser\" == no ]] || rules+=('mcp__claude-in-chrome__*')" <<<"$adapter" || fail "verifier allowlist must add the chrome tools unless the browser is classified no"
grep -Fq "[[ \"\$browser\" == no ]] || printf '%s\\0' --chrome" <<<"$adapter" || fail "verifier must get --chrome unless the browser is classified no"
[[ "$(grep -v '^[[:space:]]*#' <<<"$adapter" | grep -c -- '--chrome')" == 1 ]] || fail "the adapter must pass --chrome exactly once"
[[ "$(grep -c 'rules+=' <<<"$adapter")" == 4 ]] || fail "verifier allowlist must add only the chrome tools, the verify command, the parallel verify command and VERIFIER_BASH_ALLOW"
grep -Fq 'rules+=("Bash($CLAUDE_ISSUE_VERIFY_PARALLEL_CMD)")' <<<"$adapter" || fail "verifier allowlist must add the parallel verify command"
grep -Fq 'rules+=("Bash($CLAUDE_ISSUE_VERIFY_CMD)")' <<<"$adapter" && grep -Fq 'CLAUDE_ISSUE_VERIFIER_BASH_ALLOW' <<<"$adapter" \
  || fail "verifier allowlist must keep the verify command and CLAUDE_ISSUE_VERIFIER_BASH_ALLOW"
grep -Eiq 'bypassPermissions|dangerously' <<<"$adapter" && fail "adapter must not pass a bypass"
declare -A tools=(
  [acceptance-verifier]='Read, Grep, Glob, Bash, Write, Agent, ToolSearch, mcp__claude-in-chrome__tabs_context_mcp, mcp__claude-in-chrome__tabs_create_mcp, mcp__claude-in-chrome__tabs_close_mcp, mcp__claude-in-chrome__navigate, mcp__claude-in-chrome__computer, mcp__claude-in-chrome__read_page, mcp__claude-in-chrome__find, mcp__claude-in-chrome__get_page_text, mcp__claude-in-chrome__form_input, mcp__claude-in-chrome__javascript_tool, mcp__claude-in-chrome__read_console_messages, mcp__claude-in-chrome__read_network_requests, mcp__claude-in-chrome__resize_window, mcp__claude-in-chrome__gif_creator'
  [implementation-fixer]='Read, Edit, Write, Grep, Glob, Bash, Agent'
  [implementation-merger]='Read, Edit, Write, Grep, Glob, Bash, Agent'
  [issue-close]='Bash'
  [issue-implementer]='Read, Edit, Write, Grep, Glob, Bash, Agent'
  [issue-planner]='Read, Grep, Glob, Bash, Write, Edit'
  [issue-selector]='Bash'
  [work-package-planner]='Read, Grep, Glob, Bash, Write, Agent'
)
# Issue #176: the browser stays fail-closed and verifier-only. An unusable browser for a UI criterion is
# BLOCKED with a reason code, never PASS; no other role's contract or adapter mentions --chrome, the
# chrome tools or the probe; the probe paragraph of the skill carries no bypass or site-access change.
verifier_role="$plugin_root/roles/acceptance-verifier.md"
for needle in '`BROWSER_CAPABILITY: UNAVAILABLE` and `BROWSER_REASON: <browserReasons code>`' \
              'the verdict is `VERIFICATION: BLOCKED` (or `FAIL` when another criterion fails), never `PASS` and never `READY_FOR_CI`' \
              'never use a permission-bypass flag to get a browser' 'Never change browser site-access settings'; do
  grep -Fq -- "$needle" "$verifier_role" || fail "verifier contract lacks fail-closed text '$needle'"
  grep -Fq -- "$needle" "$plugin_root/agents/acceptance-verifier.md" || fail "verifier adapter lacks fail-closed text '$needle'"
done
for f in "$plugin_root"/roles/*.md "$plugin_root"/agents/*.md; do
  [[ "$(basename "$f")" == acceptance-verifier.md ]] && continue
  grep -Eq -- '--chrome|mcp__claude-in-chrome|BROWSER_PROBE' "$f" && fail "$f must not mention the browser capability; only the verifier gets it"
done
probe_par="$(grep -m 1 '^Browser probe, once per run before verifier attempt 1' "$tmp/develop-issue-SKILL.md" || true)"
[[ -n "$probe_par" ]] || fail "develop-issue must run the browser probe before verifier attempt 1"
grep -Eiq 'danger[o]usly|bypassPermissions|--permission-mode' <<<"$probe_par" && fail "the browser probe must not pass a permission bypass"
grep -Fq 'no site-access change' <<<"$probe_par" || fail "the browser probe must state that it changes no site access"
for role in "${!tools[@]}"; do
  f="$plugin_root/agents/$role.md"
  [[ "$(sed -n 's/^tools: //p' "$f" | tr -d '\r')" == "${tools[$role]}" ]] || fail "tool list of $role changed"
  grep -Fxq 'permissionMode: default' <(tr -d '\r' <"$f") || fail "$role must keep permissionMode: default"
done

# --- doc assertions -------------------------------------------------------------------
setup="$tmp/setup-SKILL.md"
readme="$plugin_root/README.md"
inv="$plugin_root/permissions.md"
profiles="$repo_root/herdr-plugins/issue-workflow-profiles/README.md"
for needle in 'permissions.sh" plan' 'permissions.sh" apply' '## 6a. Permissions' 'mandatory finalization' 'AskUserQuestion' \
              'permissions.deny' 'legacy' 'CLAUDE_ISSUE_VERIFIER_BASH_ALLOW' 'Exit 65' 'restart'; do
  grep -Fq -- "$needle" "$setup" || fail "setup SKILL.md lacks '$needle'"
done
grep -Fq 'run the Herdr runtime check of step 8, and stop' "$setup" && fail "setup must no longer stop before the permission step"
for f in "$readme" "$inv"; do
  for needle in 'mandatory' 'permissions.allow' 'CLAUDE_ISSUE_VERIFIER_BASH_ALLOW' 'kind = claude' 'local-git' 'push-pr' '`merge`' '`close`' 'issue-create' 'restart'; do
    grep -Fq -- "$needle" "$f" || fail "$f lacks '$needle'"
  done
done
grep -Fq 'does not touch any project' "$readme" || fail "README Install must state that install does not touch the project"
grep -Fq 'exit 65' "$readme" || fail "README must document that malformed JSON fails closed"
for needle in '## Lifecycle' '## Phases' '## Never provisioned' '## Not safely expressible' '## Herdr / provider boundary' '## Reload' \
              'Read' 'Grep' 'Glob' 'Edit' 'Write' 'Bash' 'Agent' 'gh issue' 'git worktree' 'run-quiet.sh' 'mcp__claude-in-chrome__' 'Bash(*)'; do
  grep -Fq -- "$needle" "$inv" || fail "permissions.md lacks '$needle'"
done
[[ "$(grep -c '^### ' "$inv")" -ge 7 ]] || fail "permissions.md must have one table per phase"
# CLAUDE_CODE_USE_POWERSHELL_TOOL: setup keeps the key and states that the scripts run through Bash.
for f in "$setup" "$readme" "$inv"; do
  grep -Fq 'CLAUDE_CODE_USE_POWERSHELL_TOOL' "$f" || fail "$f must document CLAUDE_CODE_USE_POWERSHELL_TOOL"
done
grep -Fq 'never add, change or remove it' "$setup" || fail "setup must keep CLAUDE_CODE_USE_POWERSHELL_TOOL unchanged"
grep -Fq '## PowerShell tool' "$inv" || fail "permissions.md lacks the PowerShell tool section"
bash "$plugin_root/scripts/permissions.sh" list all | grep 'PowerShell(' >/dev/null && fail "the catalogue must not contain PowerShell rules"
for needle in 'kind = claude' 'gates = hooks' 'permissions.allow' 'restart'; do
  grep -Fq -- "$needle" "$profiles" || fail "profiles README lacks '$needle'"
done

echo "permissions checks passed"
