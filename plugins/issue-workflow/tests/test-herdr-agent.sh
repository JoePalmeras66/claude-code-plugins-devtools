#!/usr/bin/env bash
# Contract test of the implementer agent lifecycle on Herdr
# (scripts/herdr-agent.sh start|resolve) against a temporary repository whose
# package worktrees come from work-packages.sh, contexts opened by
# herdr-context.sh, and the deterministic fake in tests/fakes/herdr. No Herdr
# server is needed; jq is. Multi-line jq output is read through `tr -d '\r'`
# because the Windows build of jq writes CRLF. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-herdr-agent.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
cd "$plugin_root"
agent_sh="$plugin_root/scripts/herdr-agent.sh"
ctx_sh="$plugin_root/scripts/herdr-context.sh"
wp_sh="$plugin_root/scripts/work-packages.sh"
fake="$plugin_root/tests/fakes/herdr"

jq --version >/dev/null 2>&1 || { echo "jq is required to run this test" >&2; exit 1; }
[[ -x "$agent_sh" ]] || { echo "scripts/herdr-agent.sh must exist and be executable" >&2; exit 1; }
[[ -x "$fake" ]] || { echo "tests/fakes/herdr must exist and be executable" >&2; exit 1; }
bash -n "$agent_sh"

tmp="$(fixture_tmpdir claude-herdr-agent-test)"
trap 'rm -rf "$tmp" || true' EXIT
fake_dir="$tmp/fake"
mkdir -p "$fake_dir"
export HERDR_FAKE_DIR="$fake_dir"
export CLAUDE_ISSUE_HERDR_BIN="$fake"
unset CLAUDE_PLUGIN_ROOT

# Temporary repository with two package worktrees from work-packages.sh and contexts from
# herdr-context.sh; the agent script builds on both and owns neither.
repo="$tmp/repo"
git -c init.defaultBranch=master init -q "$repo"
git -C "$repo" config user.email test@example.com
git -C "$repo" config user.name test
git -C "$repo" config core.autocrlf false
git -C "$repo" config commit.gpgsign false
printf 'a\n' >"$repo/a.txt"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
git -C "$repo" switch -q -c issue/9-topic
(cd "$repo" && bash "$wp_sh" create 9 HEAD a b issue-implementer >/dev/null)
root="$(git -C "$repo" rev-parse --show-toplevel)"
wp_a="$root/.claude/worktrees/issue-9/wp-a"
records="$repo/.claude/worktrees/workflow/issue-9/herdr"

scenario() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$fake_dir/scenario"; }
reset_fake() { rm -f "$fake_dir/scenario" "$fake_dir/calls.jsonl"; }

# The profile capability (ISSUE-014): the runtime of a role — agent kind, model,
# execution mode and native start arguments — is resolved by Herdr, never by the
# plugin. The fake answers `plugin list --json` with the REAL
# herdr-plugins/issue-workflow-profiles of this repository, so every start below
# runs the real resolver against the temporary profiles.ini written here; only
# the Herdr server is faked.
profiles_plugin_root="$(cd "$plugin_root/../.." && pwd)/herdr-plugins/issue-workflow-profiles"
[[ -x "$profiles_plugin_root/bin/profiles.sh" ]] || { echo "$profiles_plugin_root/bin/profiles.sh must exist and be executable" >&2; exit 1; }
profiles_dir="$tmp/profiles"
mkdir -p "$profiles_dir"
# write_profiles <line>...: the whole profiles.ini, one argument per line.
write_profiles() { printf '%s\n' "$@" >"$profiles_dir/profiles.ini"; }
# claude_profiles: every workflow role on agent kind claude and nothing else —
# the configuration whose argv must equal the one of ISSUE-016.
claude_profiles() {
  local r
  : >"$profiles_dir/profiles.ini"
  while IFS= read -r r; do
    printf '[profile %s]\nkind = claude\n' "$r" >>"$profiles_dir/profiles.ini"
  done < <(bash "$plugin_root/scripts/roles.sh" list)
}
claude_profiles
# scenario_profiles [enabled]: the two replies scripts/herdr.sh needs to find
# the resolver — `plugin list --json` and the plain-text `plugin config-dir`.
scenario_profiles() {
  scenario 'plugin list --json' 0 "$(jq -cn --arg r "$profiles_plugin_root" --argjson e "${1:-true}" \
    '{type: "plugin_list", plugins: [{plugin_id: "issue-workflow.profiles", name: "issue-workflow profiles", version: "0.1.0", enabled: $e, plugin_root: $r}]}' | tr -d '\r')\n"
  scenario 'plugin config-dir issue-workflow.profiles' 0 "$profiles_dir\n"
}
# resolved_args <role> [--fallback]: the args the real resolver returns, as JSON.
resolved_args() {
  HERDR_PLUGIN_CONFIG_DIR="$profiles_dir" bash "$profiles_plugin_root/bin/profiles.sh" resolve "$@" | jq -c '.args' | tr -d '\r'
}
# profile_calls: the argv of the capability calls, joined like calls_joined.
profile_calls() {
  if [[ -f "$fake_dir/calls.jsonl" ]]; then jq -j 'select(.[0] == "plugin") | join(" ") | gsub("\r"; "") | gsub("\n"; "|") | . + "|"' "$fake_dir/calls.jsonl"; fi
}
# run_agent <args...>: herdr-agent.sh from the main working tree; stdout in $out, stderr in $err, status in $rc.
run_agent() {
  set +e
  (cd "$repo" && bash "$agent_sh" "$@") >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(<"$tmp/out")"
  err="$(<"$tmp/err")"
}
# ncalls and calls_joined ignore the two `plugin` calls of the profile
# capability: they precede every start by construction and are pinned once, in
# their own block, so the sequences below stay about agents.
ncalls() { if [[ -f "$fake_dir/calls.jsonl" ]]; then jq -sj '[.[] | select(.[0] != "plugin")] | length' "$fake_dir/calls.jsonl"; else echo 0; fi; }
call_n() { sed -n "${1}p" "$fake_dir/calls.jsonl"; }
# calls_joined: one line per call, argv joined with spaces, lines separated by `|`.
calls_joined() { if [[ -f "$fake_dir/calls.jsonl" ]]; then jq -j 'select(.[0] != "plugin") | join(" ") | gsub("\r"; "") | gsub("\n"; "|") | . + "|"' "$fake_dir/calls.jsonl"; fi; }
# start_call: the argv of the single `agent start` call the fake saw (JSON array), or nothing.
start_call() { if [[ -f "$fake_dir/calls.jsonl" ]]; then jq -c 'select(.[0] == "agent" and .[1] == "start")' "$fake_dir/calls.jsonl" | tr -d '\r'; fi; }
record_field() { jq -r "$2" "$records/$1.json"; }
# put_record <ctx> <jq filter>: rewrites one record in place.
put_record() { jq -c "$2" "$records/$1.json" | tr -d '\r' >"$records/$1.json.tmp" && mv "$records/$1.json.tmp" "$records/$1.json"; }

opened_a='{"type":"worktree_opened","workspace":{"workspace_id":"ws-a","number":2,"label":"issue-9/wp-a","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-a","agent_status":"unknown"},"tab":{"tab_id":"tab-a","workspace_id":"ws-a","number":1,"label":"","focused":true,"pane_count":1,"agent_status":"unknown"},"root_pane":{"pane_id":"pane-a","terminal_id":"t-a","workspace_id":"ws-a","tab_id":"tab-a","focused":true,"agent_status":"unknown","revision":1},"worktree":{"path":"WT","branch":"issue/9-wp-a","is_bare":false,"is_detached":false,"is_prunable":false,"is_linked_worktree":true,"label":"issue-9/wp-a"},"already_open":false}'
opened_i="$(printf '%s' "$opened_a" | sed 's/ws-a/ws-i/g; s/tab-a/tab-i/g; s/pane-a/pane-i/g; s#issue-9/wp-a#issue-9/wp-issue-implementer#g; s#issue/9-wp-a#issue/9-wp-issue-implementer#g')"
info_a='{"type":"workspace_info","workspace":{"workspace_id":"ws-a","number":2,"label":"issue-9/wp-a","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-a","agent_status":"idle"}}'
not_found='{"id":"r","error":{"code":"not_found","message":"not found"}}'
# agent_json <name> <pane> <status>: an AgentInfo object as Herdr returns it.
agent_json() { printf '{"terminal_id":"t-%s","agent_status":"%s","workspace_id":"ws-a","tab_id":"tab-a","pane_id":"%s","focused":false,"revision":3,"name":"%s","agent":"claude","display_agent":"Claude","interactive_ready":true,"launch_pending":false,"cwd":null,"foreground_cwd":null,"screen_detection_skipped":false,"state_change_seq":1,"state_labels":{},"tokens":{},"terminal_title":null,"terminal_title_stripped":null,"title":null,"agent_session":null}' "$2" "$3" "$2" "$1"; }
empty_list='{"type":"agent_list","agents":[]}'
started_a="{\"type\":\"agent_started\",\"agent\":$(agent_json iw9-wp-a pane-a idle),\"argv\":[\"claude\",\"--agent\",\"issue-workflow:issue-implementer\"]}"

# live_context: a fresh wp-a context record with pane-a and a fake that answers `workspace get ws-a`.
live_context() {
  reset_fake
  rm -f "$records/wp-a.json"
  scenario 'worktree open *' 0 "$opened_a\n"
  (cd "$repo" && bash "$ctx_sh" open 9 wp-a >/dev/null)
  reset_fake
  scenario 'workspace get ws-a' 0 "$info_a\n"
  scenario_profiles
}

# Usage: missing/invalid arguments exit 64 before anything touches Herdr or the file system.
run_agent; [[ $rc -eq 64 && "$err" == *"usage: herdr-agent.sh"* ]] || { echo "no command must exit 64 with usage" >&2; exit 1; }
run_agent start; [[ $rc -eq 64 ]] || { echo "start without issue must exit 64" >&2; exit 1; }
run_agent start 9; [[ $rc -eq 64 ]] || { echo "start without context must exit 64" >&2; exit 1; }
run_agent start abc wp-a; [[ $rc -eq 64 ]] || { echo "non-numeric issue must exit 64" >&2; exit 1; }
run_agent frob 9 wp-a; [[ $rc -eq 64 ]] || { echo "unknown command must exit 64" >&2; exit 1; }
run_agent start 9 wp-a --role issue-implementer --bogus; [[ $rc -eq 64 ]] || { echo "unknown option must exit 64" >&2; exit 1; }
run_agent start 9 wp-a --role issue-implementer --timeout; [[ $rc -eq 64 ]] || { echo "--timeout without value must exit 64" >&2; exit 1; }
run_agent resolve 9 wp-a extra; [[ $rc -eq 64 ]] || { echo "resolve takes no extra argument" >&2; exit 1; }
for bad in a Wp-A wp-Bad_Id wp- single-x; do
  run_agent start 9 "$bad"; [[ $rc -eq 64 ]] || { echo "context '$bad' must be rejected with 64, got $rc" >&2; exit 1; }
done
[[ "$(ncalls)" -eq 0 && ! -e "$records" ]] || { echo "usage errors must never call Herdr or write records" >&2; exit 1; }

# Running from a linked worktree is refused (2), like the other scripts.
set +e
(cd "$wp_a" && bash "$agent_sh" start 9 wp-a --role issue-implementer) >/dev/null 2>"$tmp/err"; rc=$?
set -e
[[ $rc -eq 2 && "$(cat "$tmp/err")" == *"main working tree"* ]] || { echo "the script must refuse to run from a linked worktree (exit 2), got $rc" >&2; exit 1; }

# No context record: 2 (from herdr-context.sh resolve), no agent call.
reset_fake
scenario_profiles
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 2 && "$err" == *"not live"* && "$(ncalls)" -eq 0 ]] || { echo "start without a context record must exit 2 without Herdr calls, got $rc: $err" >&2; exit 1; }

# Stale context: 5, nothing started.
reset_fake
scenario 'worktree open *' 0 "$opened_a\n"
(cd "$repo" && bash "$ctx_sh" open 9 wp-a >/dev/null)
reset_fake
scenario 'workspace get ws-a' 1 '' "$not_found\n"
scenario_profiles
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 5 && "$(calls_joined)" == 'workspace get ws-a|' ]] || { echo "a stale context must exit 5 after workspace get only, got $rc: $err ($(calls_joined))" >&2; exit 1; }
[[ -z "$(record_field wp-a '.agentName // empty')" ]] || { echo "a failed start must not record an agent" >&2; exit 1; }

# The invalid names: an issue number that makes iw<issue>-<ctx> longer than 32 characters is refused
# before any Herdr call (uppercase contexts already fail the context regex above).
reset_fake
run_agent start 123456789012 wp-abcdefghijklmnopqrst --role issue-implementer
[[ $rc -eq 64 && "$err" == *"must match"* && "$(ncalls)" -eq 0 ]] || { echo "an over-long agent name must exit 64 without Herdr calls, got $rc: $err" >&2; exit 1; }

# Timeouts: env, --timeout, --timeout=, and the Herdr range (3001..300000) checked before any call.
for bad in 0 3000 300001 abc -5 1.5; do
  reset_fake
  run_agent start 9 wp-a --role issue-implementer --timeout "$bad"
  [[ $rc -eq 64 && "$(ncalls)" -eq 0 ]] || { echo "--timeout $bad must exit 64 without Herdr calls, got $rc" >&2; exit 1; }
  set +e
  (cd "$repo" && CLAUDE_ISSUE_HERDR_START_TIMEOUT_MS="$bad" bash "$agent_sh" start 9 wp-a --role issue-implementer) >/dev/null 2>&1; rc=$?
  set -e
  [[ $rc -eq 64 && "$(ncalls)" -eq 0 ]] || { echo "CLAUDE_ISSUE_HERDR_START_TIMEOUT_MS=$bad must exit 64, got $rc" >&2; exit 1; }
done

# Plain start: exact argv (order included), stdout shape, record fields.
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
printf 'scratch\n' >"$wp_a/scratch.txt"
status_before="$(cd "$repo" && bash "$wp_sh" status 9)"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] || { echo "start must succeed: $err" >&2; exit 1; }
[[ "$(calls_joined)" == "workspace get ws-a|agent list|agent start iw9-wp-a --kind claude --pane pane-a --timeout 60000 -- --agent issue-workflow:issue-implementer --permission-mode acceptEdits|" ]] \
  || { echo "start call sequence wrong: $(calls_joined)" >&2; exit 1; }
start_call | jq -e '. == ["agent","start","iw9-wp-a","--kind","claude","--pane","pane-a","--timeout","60000","--","--agent","issue-workflow:issue-implementer","--permission-mode","acceptEdits"]' >/dev/null \
  || { echo "agent start argv wrong: $(start_call)" >&2; exit 1; }
printf '%s' "$out" | jq -e '.alreadyStarted == false and .agent.name == "iw9-wp-a" and .agent.pane_id == "pane-a" and .record.agentName == "iw9-wp-a"' >/dev/null \
  || { echo "start output shape wrong: $out" >&2; exit 1; }
[[ "$(printf '%s' "$out" | jq -c '.record')" == "$(cat "$records/wp-a.json")" ]] || { echo "start must print the record it wrote" >&2; exit 1; }
jq -e '.agentName == "iw9-wp-a" and .agentPaneId == "pane-a" and .agentKind == "claude"
  and .argv == ["--agent","issue-workflow:issue-implementer","--permission-mode","acceptEdits"]
  and (.startedAt | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T")) and .agentStatus == "idle" and (has("startupError") | not) and .kind == "worktree"
  and .workspaceId == "ws-a" and .paneId == "pane-a" and .path != null and .branch == "issue/9-wp-a"' "$records/wp-a.json" >/dev/null \
  || { echo "record fields after start wrong: $(cat "$records/wp-a.json")" >&2; exit 1; }
[[ "$(wc -l <"$records/wp-a.json" | tr -d ' ')" -eq 1 ]] || { echo "record must stay one JSON line" >&2; exit 1; }
if grep -q $'\r' "$records/wp-a.json"; then echo "record must not contain CR" >&2; exit 1; fi
[[ ! -e "$records/wp-a.json.tmp" ]] || { echo "the atomic write must leave no temp file" >&2; exit 1; }
# ISSUE-014: the runtime was resolved by Herdr before the first agent call — the two capability calls
# come first, in this order, exactly once, and the record says who resolved what.
[[ "$(profile_calls)" == 'plugin list --json|plugin config-dir issue-workflow.profiles|' ]] \
  || { echo "the profile capability must be discovered through plugin list/config-dir before the start: $(profile_calls)" >&2; exit 1; }
all_calls="$(jq -r 'join(" ")' "$fake_dir/calls.jsonl" | tr -d '\r')"
[[ "$(head -n 2 <<<"$all_calls" | tr '\n' '|')" == 'plugin list --json|plugin config-dir issue-workflow.profiles|' ]] \
  || { echo "the profile must be resolved before any other Herdr call: $all_calls" >&2; exit 1; }
jq -e '.profile.kind == "claude" and .profile.model == null and .profile.mode == null and .profile.profile == "issue-implementer"
  and .resolvedBy == "issue-workflow.profiles" and .fallbackUsed == false and .gatesEnforcedBy == "claude-agent"
  and .agentKind == .profile.kind' "$records/wp-a.json" >/dev/null \
  || { echo "the record must carry the resolved profile, its resolver and the gate enforcement: $(cat "$records/wp-a.json")" >&2; exit 1; }

# Logical roles (ISSUE-013): --role is required, validated before Herdr is called and before any
# record is written, kept apart from the agent name, the pane and the kind, and only the implementer
# has a start path on the claude compatibility path.
live_context
run_agent start 9 wp-a
[[ $rc -eq 64 && "$err" == *"--role"* && "$(ncalls)" -eq 0 ]] || { echo "start without --role must exit 64 without Herdr calls, got $rc: $err" >&2; exit 1; }
jq -e 'has("role") | not' "$records/wp-a.json" >/dev/null || { echo "a rejected start must not write a role" >&2; exit 1; }
run_agent start 9 wp-a --role
[[ $rc -eq 64 && "$(ncalls)" -eq 0 ]] || { echo "--role without a value must exit 64 without Herdr calls, got $rc" >&2; exit 1; }
for bad in bogus wp-a 9 iw9-wp-a single Issue-Implementer claude 'issue implementer' 'issue-implementer '; do
  reset_fake
  scenario 'workspace get ws-a' 0 "$info_a\n"
  scenario_profiles
  run_agent start 9 wp-a --role "$bad"
  [[ $rc -eq 64 && "$err" == *"unknown role"* && "$(ncalls)" -eq 0 ]] || { echo "role '$bad' must exit 64 with 'unknown role' and without Herdr calls, got $rc: $err" >&2; exit 1; }
  jq -e 'has("role") | not' "$records/wp-a.json" >/dev/null || { echo "role '$bad' must not be recorded" >&2; exit 1; }
done
# Every known role starts on the Claude Code adapter (ISSUE-016): the argv names the role's own agent
# definition, and the record carries the adapter that installs its gates and the gate ids themselves.
while IFS= read -r known_role; do
  live_context
  scenario 'agent list' 0 "$empty_list\n"
  scenario 'agent start *' 0 "$started_a\n"
  run_agent start 9 wp-a --role "$known_role"
  [[ $rc -eq 0 ]] || { echo "role $known_role must start on kind claude through the adapter: $err" >&2; exit 1; }
  # Only the verifier gets the browser: --chrome and an allowlist scoped to the claude-in-chrome server.
  start_call | jq -e --arg role "$known_role" '. == ["agent","start","iw9-wp-a","--kind","claude","--pane","pane-a","--timeout","60000","--","--agent",("issue-workflow:" + $role),"--permission-mode","acceptEdits"]
    + (if $role == "acceptance-verifier" then ["--chrome","--allowedTools","mcp__claude-in-chrome__*"] else [] end)' >/dev/null \
    || { echo "the claude adapter of $known_role must load its own agent definition (browser flags for the verifier only): $(start_call)" >&2; exit 1; }
  gates_json="$(bash "$plugin_root/scripts/roles.sh" gates "$known_role" | jq -Rsc 'split("\n") | map(select(length > 0))')"
  jq -e --arg role "$known_role" --argjson gates "$gates_json" \
    '.role == $role and .adapter == "claude-agent" and .gates == $gates' "$records/wp-a.json" >/dev/null \
    || { echo "the record of $known_role must carry its adapter and gates: $(cat "$records/wp-a.json")" >&2; exit 1; }
done < <(bash "$plugin_root/scripts/roles.sh" list)
# The verifier runs unattended: its allowlist adds the complete verification command and every
# `;`-separated prefix of CLAUDE_ISSUE_VERIFIER_BASH_ALLOW (trimmed, empty entries dropped), and no
# other role gets any of it.
for known_role in acceptance-verifier issue-implementer implementation-fixer; do
  live_context
  scenario 'agent list' 0 "$empty_list
"
  scenario 'agent start *' 0 "$started_a
"
  CLAUDE_ISSUE_VERIFY_CMD='make verify' CLAUDE_ISSUE_VERIFIER_BASH_ALLOW=' npx vitest run * ;;git diff *;' run_agent start 9 wp-a --role "$known_role"
  [[ $rc -eq 0 ]] || { echo "role $known_role must start with the verifier allowlist configured: $err" >&2; exit 1; }
  start_call | jq -e --arg role "$known_role" '.[10:] == ["--agent",("issue-workflow:" + $role),"--permission-mode","acceptEdits"]
    + (if $role == "acceptance-verifier" then ["--chrome","--allowedTools","mcp__claude-in-chrome__*","Bash(make verify)","Bash(npx vitest run *)","Bash(git diff *)"] else [] end)' >/dev/null     || { echo "the allowlist of $known_role is wrong: $(start_call)" >&2; exit 1; }
done
# A configured parallel gate (CLAUDE_ISSUE_VERIFY_PARALLEL_CMD) joins the verifier's allowlist right
# after the complete verification command, so the unattended verifier can run it without a prompt;
# implementer and fixer get neither gate rule (S35, issue #117).
for known_role in acceptance-verifier issue-implementer implementation-fixer; do
  live_context
  scenario 'agent list' 0 "$empty_list
"
  scenario 'agent start *' 0 "$started_a
"
  CLAUDE_ISSUE_VERIFY_CMD='make verify' CLAUDE_ISSUE_VERIFY_PARALLEL_CMD='make verify-parallel'     CLAUDE_ISSUE_VERIFIER_BASH_ALLOW='git diff *' run_agent start 9 wp-a --role "$known_role"
  [[ $rc -eq 0 ]] || { echo "role $known_role must start with the parallel gate configured: $err" >&2; exit 1; }
  start_call | jq -e --arg role "$known_role" '.[10:] == ["--agent",("issue-workflow:" + $role),"--permission-mode","acceptEdits"]
    + (if $role == "acceptance-verifier" then ["--chrome","--allowedTools","mcp__claude-in-chrome__*","Bash(make verify)","Bash(make verify-parallel)","Bash(git diff *)"] else [] end)' >/dev/null     || { echo "the parallel-gate allowlist of $known_role is wrong: $(start_call)" >&2; exit 1; }
  if [[ "$known_role" != acceptance-verifier ]]; then
    start_call | jq -e 'index("Bash(make verify)") == null and index("Bash(make verify-parallel)") == null' >/dev/null       || { echo "$known_role must get neither gate rule: $(start_call)" >&2; exit 1; }
  fi
done
# Browser gating (issue #176, AC-7/AC-10/V-6): plan.md `BROWSER_REQUIRED: no` drops --chrome and the
# chrome rule from the verifier's argv while its verification-command rules stay; yes, malformed and a
# missing plan or line keep the exact current argv; no other role ever gets --chrome or a chrome tool.
browser_plan="$repo/.claude/worktrees/workflow/issue-9/plan.md"
for browser_case in no yes malformed missing-line missing-plan; do
  case "$browser_case" in
    no|yes) printf '# Plan\n\nBROWSER_REQUIRED: %s\n' "$browser_case" >"$browser_plan" ;;
    malformed) printf '# Plan\n\nBROWSER_REQUIRED: maybe\n' >"$browser_plan" ;;
    missing-line) printf '# Plan\n' >"$browser_plan" ;;
    missing-plan) rm -f "$browser_plan" ;;
  esac
  for known_role in $(bash "$plugin_root/scripts/roles.sh" list); do
    for verify_cmd in '' 'make verify'; do
      live_context
      scenario 'agent list' 0 "$empty_list
"
      scenario 'agent start *' 0 "$started_a
"
      CLAUDE_ISSUE_VERIFY_CMD="$verify_cmd" run_agent start 9 wp-a --role "$known_role"
      [[ $rc -eq 0 ]] || { echo "role $known_role must start with BROWSER_REQUIRED case $browser_case: $err" >&2; exit 1; }
      start_call | jq -e --arg role "$known_role" --arg case "$browser_case" --arg cmd "$verify_cmd" '
        (if $role != "acceptance-verifier" then []
         elif $case == "no" then (if $cmd == "" then [] else ["--allowedTools",("Bash(" + $cmd + ")")] end)
         else ["--chrome","--allowedTools","mcp__claude-in-chrome__*"] + (if $cmd == "" then [] else [("Bash(" + $cmd + ")")] end)
         end) as $extra
        | .[10:] == ["--agent",("issue-workflow:" + $role),"--permission-mode","acceptEdits"] + $extra' >/dev/null \
        || { echo "the argv of $known_role for BROWSER_REQUIRED case $browser_case (verify '$verify_cmd') is wrong: $(start_call)" >&2; exit 1; }
      jq -e --arg role "$known_role" --arg case "$browser_case" '
        ((.argv | index("--chrome")) != null or any(.argv[]; test("claude-in-chrome")))
          == ($role == "acceptance-verifier" and $case != "no")' "$records/wp-a.json" >/dev/null \
        || { echo "only the verifier outside BROWSER_REQUIRED: no may record --chrome or a chrome rule ($known_role, $browser_case): $(cat "$records/wp-a.json")" >&2; exit 1; }
    done
  done
done
rm -f "$browser_plan"
# The recorded and started argv carry no secret-shaped value and no bypass flag (AC-8, V-9): the
# parent session's messaging token, session id and socket stay in the environment, never in argv.
for browser_case in yes no; do
  printf '# Plan\n\nBROWSER_REQUIRED: %s\n' "$browser_case" >"$browser_plan"
  live_context
  scenario 'agent list' 0 "$empty_list
"
  scenario 'agent start *' 0 "$started_a
"
  CLAUDE_CODE_MESSAGING_TOKEN='cc-msg-sekret-token-176' CLAUDE_CODE_SESSION_ID='sess-sekret-176' \
    CLAUDE_CODE_MESSAGING_SOCKET='\\.\pipe\sekret-pipe-176' CLAUDE_ISSUE_VERIFY_CMD='make verify' \
    run_agent start 9 wp-a --role acceptance-verifier
  [[ $rc -eq 0 ]] || { echo "the verifier must start with a parent session in the environment: $err" >&2; exit 1; }
  for leaked in "$(start_call)" "$(cat "$records/wp-a.json")" "$out" "$err"; do
    if grep -Eiq 'sekret|cc-msg-|MESSAGING_TOKEN|SESSION_ID|danger[o]usly|bypass' <<<"$leaked"; then
      echo "the verifier start must not carry a secret-shaped value or a bypass flag ($browser_case): $leaked" >&2; exit 1
    fi
  done
done
rm -f "$browser_plan"
# Package + fixer + verifier (ISSUE-062): the three test-running roles of one issue start on kind
# claude with the complete gate configured. Implementer and fixer carry no-full-gate, enforced by the
# claude adapter; the verifier carries no gate and is the only one whose argv allows the complete
# gate — exactly one full-gate authority.
fg_authorities=()
for known_role in issue-implementer implementation-fixer acceptance-verifier; do
  live_context
  scenario 'agent list' 0 "$empty_list\n"
  scenario 'agent start *' 0 "$started_a\n"
  CLAUDE_ISSUE_VERIFY_CMD='make verify' run_agent start 9 wp-a --role "$known_role"
  [[ $rc -eq 0 ]] || { echo "role $known_role must start in the package+fixer+verifier scenario: $err" >&2; exit 1; }
  if [[ "$known_role" == acceptance-verifier ]]; then
    jq -e '.role == "acceptance-verifier" and .gates == [] and .adapter == "claude-agent"' "$records/wp-a.json" >/dev/null \
      || { echo "the verifier must carry no gate: $(cat "$records/wp-a.json")" >&2; exit 1; }
  else
    jq -e --arg role "$known_role" '.role == $role and (.gates | index("no-full-gate")) != null
      and .gatesEnforcedBy == "claude-agent" and .adapter == "claude-agent"' "$records/wp-a.json" >/dev/null \
      || { echo "$known_role must carry no-full-gate enforced by the claude adapter: $(cat "$records/wp-a.json")" >&2; exit 1; }
  fi
  if start_call | jq -e 'index("Bash(make verify)") != null' >/dev/null; then fg_authorities+=("$known_role"); fi
done
[[ "${fg_authorities[*]}" == "acceptance-verifier" ]] \
  || { echo "only acceptance-verifier may be allowed the complete gate, got '${fg_authorities[*]}'" >&2; exit 1; }
# A kind without an adapter passes a gate-free role through unchanged (ISSUE-016): the kind now comes
# from the role's profile, so the configuration decides it, not an environment variable (ISSUE-014).
write_profiles '[profile acceptance-verifier]' 'kind = codex' '[profile issue-implementer]' 'kind = codex' \
  '[profile issue-planner]' 'kind = codex' '[profile implementation-fixer]' 'kind = codex'
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "${started_a//claude/codex}\n"
run_agent start 9 wp-a --role acceptance-verifier -- --full-auto
[[ $rc -eq 0 ]] || { echo "another kind must start a gate-free role: $err" >&2; exit 1; }
start_call | jq -e '. == ["agent","start","iw9-wp-a","--kind","codex","--pane","pane-a","--timeout","60000","--","--full-auto"]' >/dev/null \
  || { echo "the role must not change the pass-through argv of another kind: $(start_call)" >&2; exit 1; }
jq -e '.role == "acceptance-verifier" and .agentKind == "codex" and .adapter == "none" and .gates == []
  and .gatesEnforcedBy == null and .profile.kind == "codex"' "$records/wp-a.json" >/dev/null \
  || { echo "role, kind, adapter and gates must be separate record fields: $(cat "$records/wp-a.json")" >&2; exit 1; }
# A gated role on a kind without an adapter is refused after the profile was resolved, before any
# agent call and before any record write; the refusal names the role's own gate ids (ISSUE-062:
# the fixer is gated by no-full-gate alone).
for gated_role in issue-implementer issue-planner implementation-fixer; do
  reset_fake
  scenario 'workspace get ws-a' 0 "$info_a\n"
  scenario_profiles
  run_agent start 9 wp-a --role "$gated_role"
  [[ $rc -eq 64 && "$err" == *"gates_unenforceable"* && -z "$out" && "$(ncalls)" -eq 0 ]] \
    || { echo "gated role $gated_role on a kind without an adapter must exit 64 gates_unenforceable before any agent call, got $rc: $err" >&2; exit 1; }
  while IFS= read -r own_gate; do
    [[ "$err" == *"$own_gate"* ]] || { echo "the refusal of $gated_role must name its gate $own_gate: $err" >&2; exit 1; }
  done < <(bash "$plugin_root/scripts/roles.sh" gates "$gated_role")
  if [[ "$gated_role" == implementation-fixer && "$err" == *"(run-quiet"* ]]; then
    echo "the refusal of the fixer must name only its own gate no-full-gate: $err" >&2; exit 1
  fi
  [[ "$(record_field wp-a .role)" != "$gated_role" ]] || { echo "gates_unenforceable must not record the role" >&2; exit 1; }
done
claude_profiles
# Role, agent name, pane and kind are four distinct fields.
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] || { echo "start with the implementer role must succeed: $err" >&2; exit 1; }
jq -e '.role == "issue-implementer" and .agentName == "iw9-wp-a" and .agentPaneId == "pane-a" and .agentKind == "claude"
  and ([.role, .agentName, .agentPaneId, .agentKind] | unique | length) == 4' "$records/wp-a.json" >/dev/null \
  || { echo "role, agent name, pane and kind must be four distinct record fields: $(cat "$records/wp-a.json")" >&2; exit 1; }
# The role is independent of the issue number, the package id and the context: a package that is
# named like a role and another context both record the role that was asked for.
reset_fake
rm -f "$records/wp-issue-implementer.json"
scenario 'worktree open *' 0 "$opened_i\n"
(cd "$repo" && bash "$ctx_sh" open 9 wp-issue-implementer >/dev/null)
reset_fake
scenario 'workspace get ws-i' 0 "${info_a//ws-a/ws-i}\n"
scenario_profiles
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "{\"type\":\"agent_started\",\"agent\":$(agent_json iw9-wp-issue-implementer pane-i idle)}\n"
run_agent start 9 wp-issue-implementer --role issue-implementer
[[ $rc -eq 0 ]] || { echo "a package named like a role must start: $err" >&2; exit 1; }
jq -e '.role == "issue-implementer" and .agentName == "iw9-wp-issue-implementer" and .ctx == "wp-issue-implementer"' "$records/wp-issue-implementer.json" >/dev/null \
  || { echo "the role must not be derived from the package id: $(cat "$records/wp-issue-implementer.json")" >&2; exit 1; }
[[ "$(record_field wp-issue-implementer .role)" == "$(record_field wp-a .role)" ]] \
  && [[ "$(record_field wp-issue-implementer .agentName)" != "$(record_field wp-a .agentName)" ]] \
  && [[ "$(record_field wp-issue-implementer .ctx)" != "$(record_field wp-a .ctx)" ]] \
  || { echo "two contexts of one role must share the role and differ in agent name and context" >&2; exit 1; }
# Reuse: the same role keeps the record, a different recorded role is refused before anything is written.
live_context
scenario 'agent list' 0 "{\"type\":\"agent_list\",\"agents\":[$(agent_json iw9-wp-a pane-a working)]}\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 && "$(record_field wp-a .role)" == "issue-implementer" ]] || { echo "a reused agent must keep its role, got $rc" >&2; exit 1; }
reset_fake
scenario 'workspace get ws-a' 0 "$info_a\n"
scenario_profiles
scenario 'agent list' 0 "{\"type\":\"agent_list\",\"agents\":[$(agent_json iw9-wp-a pane-a working)]}\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 && "$(record_field wp-a .role)" == "issue-implementer" ]] || { echo "a second reuse with the same role must succeed, got $rc: $err" >&2; exit 1; }
put_record wp-a '.role = "issue-planner"'
reset_fake
scenario 'workspace get ws-a' 0 "$info_a\n"
scenario_profiles
scenario 'agent list' 0 "{\"type\":\"agent_list\",\"agents\":[$(agent_json iw9-wp-a pane-a working)]}\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 5 && "$err" == *"role_mismatch"* && -z "$out" ]] || { echo "a reuse with another recorded role must exit 5 with role_mismatch, got $rc: $err" >&2; exit 1; }
[[ "$(calls_joined)" == 'workspace get ws-a|agent list|' ]] || { echo "a role mismatch must not start an agent: $(calls_joined)" >&2; exit 1; }
[[ "$(record_field wp-a .role)" == "issue-planner" ]] || { echo "a role mismatch must not rewrite the record" >&2; exit 1; }

# Environment: permission mode, plugin root (verbatim, with a space), timeout, kind.
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_PERMISSION_MODE=plan CLAUDE_PLUGIN_ROOT="$tmp/plug in root" CLAUDE_ISSUE_HERDR_START_TIMEOUT_MS=4000 \
  bash "$agent_sh" start 9 wp-a --role issue-implementer -- --model 'sonnet 4' --append-system-prompt 'say "hi" $HOME') >"$tmp/out" 2>"$tmp/err"; rc=$?
set -e
[[ $rc -eq 0 ]] || { echo "start with environment must succeed: $(cat "$tmp/err")" >&2; exit 1; }
start_call | jq -e --arg root "$tmp/plug in root" '. == ["agent","start","iw9-wp-a","--kind","claude","--pane","pane-a","--timeout","4000","--","--agent","issue-workflow:issue-implementer","--permission-mode","plan","--plugin-dir",$root,"--model","sonnet 4","--append-system-prompt","say \"hi\" $HOME"]' >/dev/null \
  || { echo "environment/extra args must reach agent start verbatim: $(start_call)" >&2; exit 1; }
jq -e --arg root "$tmp/plug in root" '.argv == ["--agent","issue-workflow:issue-implementer","--permission-mode","plan","--plugin-dir",$root,"--model","sonnet 4","--append-system-prompt","say \"hi\" $HOME"]' "$records/wp-a.json" >/dev/null \
  || { echo "record argv must carry the composed argv: $(cat "$records/wp-a.json")" >&2; exit 1; }
# --timeout beats the environment.
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_START_TIMEOUT_MS=4000 bash "$agent_sh" start 9 wp-a --role issue-implementer --timeout=5000) >/dev/null 2>&1; rc=$?
set -e
[[ $rc -eq 0 ]] && start_call | jq -e '.[8] == "5000"' >/dev/null || { echo "--timeout must win over the environment: $(start_call)" >&2; exit 1; }
# Another kind gets the profile's args and the caller's, and no `--` when there are none at all
# (gate-free role). The profile of implementation-merger names a provider model; the argv tail must
# be byte-identical to what the resolver returned, and no model may be composed by this plugin.
write_profiles '[profile implementation-merger]' 'kind  = codex' 'model = gpt-6-astra' \
  'args  = -m ${model} --profile background'
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "${started_a//claude/codex}\n"
run_agent start 9 wp-a --role implementation-merger -- --full-auto
[[ $rc -eq 0 ]] || { echo "start with another kind must succeed: $err" >&2; exit 1; }
start_call | jq -e '. == ["agent","start","iw9-wp-a","--kind","codex","--pane","pane-a","--timeout","60000","--","-m","gpt-6-astra","--profile","background","--full-auto"]' >/dev/null \
  || { echo "another kind must get the profile args and then the caller arguments: $(start_call)" >&2; exit 1; }
merger_args="$(resolved_args implementation-merger)"
jq -e --argjson args "$merger_args" '.argv[0:($args | length)] == $args and .argv[-1] == "--full-auto"' "$records/wp-a.json" >/dev/null \
  || { echo "the recorded argv must start with the resolver's args verbatim ($merger_args): $(cat "$records/wp-a.json")" >&2; exit 1; }
[[ "$(record_field wp-a .agentKind)" == "codex" ]] || { echo "record must carry the kind" >&2; exit 1; }
jq -e '.adapter == "none" and .gates == [] and .profile.model == "gpt-6-astra" and .profile.args == ["-m","gpt-6-astra","--profile","background"]' "$records/wp-a.json" >/dev/null \
  || { echo "a kind without an adapter must record adapter none, no gates and the resolved profile: $(cat "$records/wp-a.json")" >&2; exit 1; }
# A profile without args and without caller arguments sends no `--` at all.
write_profiles '[profile implementation-merger]' 'kind = codex'
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "${started_a//claude/codex}\n"
run_agent start 9 wp-a --role implementation-merger
[[ $rc -eq 0 ]] && start_call | jq -e '. == ["agent","start","iw9-wp-a","--kind","codex","--pane","pane-a","--timeout","60000"]' >/dev/null \
  || { echo "without arguments no -- may be sent: $(start_call)" >&2; exit 1; }
# A claude profile with args of its own: the adapter's arguments come first, the profile's after.
write_profiles '[profile issue-implementer]' 'kind  = claude' 'model = sonnet' 'args  = --model ${model}'
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer -- --verbose
[[ $rc -eq 0 ]] || { echo "a claude profile with args must start: $err" >&2; exit 1; }
start_call | jq -e '. == ["agent","start","iw9-wp-a","--kind","claude","--pane","pane-a","--timeout","60000","--","--agent","issue-workflow:issue-implementer","--permission-mode","acceptEdits","--model","sonnet","--verbose"]' >/dev/null \
  || { echo "adapter args must precede the profile args and the caller args: $(start_call)" >&2; exit 1; }
jq -e '.gatesEnforcedBy == "claude-agent" and .adapter == "claude-agent" and .profile.model == "sonnet"' "$records/wp-a.json" >/dev/null \
  || { echo "a claude profile keeps the adapter and its gates: $(cat "$records/wp-a.json")" >&2; exit 1; }
# The gated implementer on a kind without an in-plugin adapter (ISSUE-018): the profile's
# `gates = hooks` is the owner's assertion that the runtime installs the checkers itself, so the
# start is allowed and the record says who enforces them. The argv carries the resolver's own words
# and nothing else — no --agent, no --permission-mode, no model and no mode composed here.
write_profiles '[profile issue-implementer]' 'kind  = codex' 'model = gpt-6-astra' 'mode  = background' \
  'args  = -m ${model} --profile background' 'gates = hooks'
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "${started_a//claude/codex}\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] || { echo "a gated role must start on a kind whose profile asserts gates = hooks: $err" >&2; exit 1; }
start_call | jq -e '. == ["agent","start","iw9-wp-a","--kind","codex","--pane","pane-a","--timeout","60000","--","-m","gpt-6-astra","--profile","background"]' >/dev/null \
  || { echo "the gated implementer must start with the resolver's args only: $(start_call)" >&2; exit 1; }
jq -e '.role == "issue-implementer" and .agentKind == "codex" and .adapter == "none"
  and .gatesEnforcedBy == "profile:hooks" and .gates == ["run-quiet","no-full-gate"]
  and .profile.kind == "codex" and .profile.model == "gpt-6-astra" and .profile.mode == "background"
  and .profile.gates == "hooks"
  and (.argv | index("--agent")) == null and (.argv | index("--permission-mode")) == null' "$records/wp-a.json" >/dev/null \
  || { echo "the record must name the profile runtime and profile:hooks as the gate enforcement: $(cat "$records/wp-a.json")" >&2; exit 1; }
# The same profile without the assertion: refused before any agent call and before any record write.
write_profiles '[profile issue-implementer]' 'kind  = codex' 'model = gpt-6-astra' 'mode  = background' \
  'args  = -m ${model} --profile background'
live_context
scenario 'agent start *' 0 "${started_a//claude/codex}\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 64 && -z "$out" && "$err" == *"gates_unenforceable"* && "$err" == *"run-quiet"* ]] \
  || { echo "a gated role without gates = hooks must exit 64 gates_unenforceable, got $rc: $err" >&2; exit 1; }
[[ "$err" == *"gates = hooks"* && "$err" == *"trust"* ]] \
  || { echo "the refusal must say how to fix it (install the adapter, trust it, set gates = hooks): $err" >&2; exit 1; }
[[ -z "$(start_call)" && "$(ncalls)" -eq 0 ]] || { echo "gates_unenforceable must refuse before any agent call: $(calls_joined)" >&2; exit 1; }
[[ "$(record_field wp-a .role)" != "issue-implementer" ]] || { echo "gates_unenforceable must not record the role" >&2; exit 1; }
claude_profiles
# The fixer and the verifier are Herdr roles too (ISSUE-019): the fixer is gated by no-full-gate
# (ISSUE-062), the verifier is gate-free. The profile is the only source of kind, model and execution
# mode, and the argv tail is the resolver's own words. The fixer's target configuration of issue #30
# — another provider, a provider model, background mode — is resolved, never composed here and never
# stored in this plugin; on a kind without an in-plugin adapter it needs `gates = hooks`.
write_profiles '[profile implementation-fixer]' 'kind  = codex' 'model = gpt-6-astra' 'mode  = background'   'args  = -m ${model} --profile background' 'gates = hooks'
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "${started_a//claude/codex}\n"
run_agent start 9 wp-a --role implementation-fixer
[[ $rc -eq 0 ]] || { echo "the fixer must start on the kind its profile resolves: $err" >&2; exit 1; }
start_call | jq -e '. == ["agent","start","iw9-wp-a","--kind","codex","--pane","pane-a","--timeout","60000","--","-m","gpt-6-astra","--profile","background"]' >/dev/null   || { echo "the fixer must start with the resolver's args only: $(start_call)" >&2; exit 1; }
fixer_args="$(resolved_args implementation-fixer)"
jq -e --argjson args "$fixer_args" '.role == "implementation-fixer" and .agentKind == "codex"
  and .adapter == "none" and .gates == ["no-full-gate"] and .gatesEnforcedBy == "profile:hooks"
  and .profile.kind == "codex" and .profile.model == "gpt-6-astra" and .profile.mode == "background"
  and .argv == $args
  and (.argv | index("--agent")) == null and (.argv | index("--permission-mode")) == null' "$records/wp-a.json" >/dev/null   || { echo "the fixer record must carry the resolved kind, model and mode and no adapter argument: $(cat "$records/wp-a.json")" >&2; exit 1; }
# The same fixer profile without the assertion: refused like the implementer (ISSUE-062), before any
# agent call and before any record write, naming its gate no-full-gate.
write_profiles '[profile implementation-fixer]' 'kind  = codex' 'model = gpt-6-astra' 'mode  = background'   'args  = -m ${model} --profile background'
live_context
scenario 'agent start *' 0 "${started_a//claude/codex}\n"
run_agent start 9 wp-a --role implementation-fixer
[[ $rc -eq 64 && -z "$out" && "$err" == *"gates_unenforceable"* && "$err" == *"no-full-gate"* ]] \
  || { echo "the fixer without gates = hooks must exit 64 gates_unenforceable naming no-full-gate, got $rc: $err" >&2; exit 1; }
[[ -z "$(start_call)" && "$(ncalls)" -eq 0 ]] || { echo "gates_unenforceable must refuse the fixer before any agent call: $(calls_joined)" >&2; exit 1; }
[[ "$(record_field wp-a .role)" != "implementation-fixer" ]] || { echo "gates_unenforceable must not record the fixer" >&2; exit 1; }
# A gate-free role needs no `gates = hooks`: the verifier starts on yet another kind with nothing but
# its profile's arguments, and this plugin never adds a model, a mode or an adapter flag of its own.
write_profiles '[profile acceptance-verifier]' 'kind  = gemini' 'model = provider-model-x'   'args  = --model ${model}'
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "${started_a//claude/gemini}\n"
run_agent start 9 wp-a --role acceptance-verifier
[[ $rc -eq 0 ]] || { echo "a gate-free verifier must start on any kind its profile names: $err" >&2; exit 1; }
start_call | jq -e '. == ["agent","start","iw9-wp-a","--kind","gemini","--pane","pane-a","--timeout","60000","--","--model","provider-model-x"]' >/dev/null   || { echo "the verifier must start with the profile args only: $(start_call)" >&2; exit 1; }
jq -e '.role == "acceptance-verifier" and .agentKind == "gemini" and .adapter == "none"
  and .gates == [] and .gatesEnforcedBy == null and .profile.mode == null' "$records/wp-a.json" >/dev/null   || { echo "the verifier record must name the profile runtime and no gates: $(cat "$records/wp-a.json")" >&2; exit 1; }
claude_profiles
# The removed knob is refused, never ignored (ISSUE-014).
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
for removed in codex claude '' 'Bad Kind'; do
  reset_fake
  scenario 'workspace get ws-a' 0 "$info_a\n"
  scenario_profiles
  set +e
  (cd "$repo" && CLAUDE_ISSUE_HERDR_AGENT_KIND="$removed" bash "$agent_sh" start 9 wp-a --role issue-implementer) >"$tmp/out" 2>"$tmp/err"; rc=$?
  set -e
  out="$(cat "$tmp/out")"; err="$(cat "$tmp/err")"
  [[ $rc -eq 64 && "$err" == *"kind_override_removed"* && -z "$out" && "$(ncalls)" -eq 0 ]] \
    || { echo "CLAUDE_ISSUE_HERDR_AGENT_KIND='$removed' must exit 64 kind_override_removed without any Herdr call, got $rc: $err" >&2; exit 1; }
done

# The profile is the only source of the runtime (ISSUE-014): an unknown profile is 3, an invalid
# configuration is 4 and a missing capability is 64 — each before `agent list` and before any record.
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
write_profiles '[profile implementation-merger]' 'kind = claude'
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 3 && "$err" == *"unknown_profile"* && "$(ncalls)" -eq 0 ]] \
  || { echo "a role without a profile must exit 3 unknown_profile before any agent call, got $rc: $err" >&2; exit 1; }
jq -e 'has("agentName") | not' "$records/wp-a.json" >/dev/null || { echo "unknown_profile must not record an agent" >&2; exit 1; }
live_context
scenario 'agent list' 0 "$empty_list\n"
write_profiles '[profile issue-implementer]' 'model = sonnet'
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 4 && "$err" == *"invalid_profile"* && "$(ncalls)" -eq 0 ]] \
  || { echo "an invalid profile must exit 4 invalid_profile before any agent call, got $rc: $err" >&2; exit 1; }
write_profiles '[profile issue-implementer]' 'kind = claude' 'env  = FOO=1'
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 4 && "$err" == *"env_unsupported"* ]] \
  || { echo "a profile env key must exit 4 env_unsupported (herdr 0.9.1 agent start has no --env), got $rc: $err" >&2; exit 1; }
claude_profiles
# Capability missing / disabled: 64 with the link hint, before any agent call.
for enabled in false; do
  reset_fake
  scenario 'workspace get ws-a' 0 "$info_a\n"
  scenario_profiles "$enabled"
  run_agent start 9 wp-a --role issue-implementer
  [[ $rc -eq 64 && "$err" == *"profile_capability_missing"* && "$err" == *"herdr plugin"* && "$(ncalls)" -eq 0 ]] \
    || { echo "a disabled profile plugin must exit 64 profile_capability_missing, got $rc: $err" >&2; exit 1; }
done
reset_fake
scenario 'workspace get ws-a' 0 "$info_a\n"
scenario 'plugin list --json' 0 '{"type":"plugin_list","plugins":[]}\n'
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 64 && "$err" == *"profile_capability_missing"* && "$err" == *"herdr plugin link"* && "$err" == *"issue-workflow-profiles"* && "$(ncalls)" -eq 0 ]] \
  || { echo "a missing profile plugin must exit 64 with the link hint, got $rc: $err" >&2; exit 1; }

# Startup failures: agent_not_ready -> 5 and timeout -> 6 keep the agent fields (the name stays
# resolvable for inspection and cleanup); any other Herdr error -> 1 without agent fields.
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 1 '' '{"id":"r","error":{"code":"agent_not_ready","message":"agent is blocked during startup"}}\n'
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 5 && "$err" == *"startup_blocked"* && "$err" == *"herdr agent read iw9-wp-a"* && -z "$out" ]] || { echo "agent_not_ready must exit 5 with startup_blocked, got $rc: $err" >&2; exit 1; }
jq -e '.agentName == "iw9-wp-a" and .agentPaneId == "pane-a" and .startupError == "agent_not_ready" and .agentStatus == "blocked"' "$records/wp-a.json" >/dev/null \
  || { echo "a blocked startup must still record the agent: $(cat "$records/wp-a.json")" >&2; exit 1; }
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 1 '' '{"id":"r","error":{"code":"timeout","message":"no agent detected"}}\n'
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 6 && "$err" == *"startup_timeout"* && -z "$out" ]] || { echo "timeout must exit 6 with startup_timeout, got $rc: $err" >&2; exit 1; }
jq -e '.agentName == "iw9-wp-a" and .startupError == "timeout"' "$records/wp-a.json" >/dev/null || { echo "a startup timeout must still record the agent" >&2; exit 1; }
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 1 '' '{"id":"r","error":{"code":"pane_busy","message":"pane is not at a shell prompt"}}\n'
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 1 && "$err" == *"pane_busy"* && "$err" == *"not at a shell prompt"* ]] || { echo "another Herdr error must exit 1 naming it, got $rc: $err" >&2; exit 1; }
jq -e '(has("agentName") | not) and (has("argv") | not)' "$records/wp-a.json" >/dev/null || { echo "a failed start must leave the record without agent fields: $(cat "$records/wp-a.json")" >&2; exit 1; }
# Malformed replies and boundary failures: 65 / 70, no agent fields.
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 '{"type":"agent_info","agent":{"pane_id":"pane-a"}}\n'
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 65 ]] && jq -e 'has("agentName") | not' "$records/wp-a.json" >/dev/null || { echo "an unexpected agent start reply must exit 65 without agent fields, got $rc" >&2; exit 1; }
live_context
scenario 'agent list' 0 'not json\n'
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 65 && "$(ncalls)" -eq 2 ]] || { echo "malformed agent list must exit 65 before agent start, got $rc" >&2; exit 1; }
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 137 '' 'killed\n'
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 70 ]] && jq -e 'has("agentName") | not' "$records/wp-a.json" >/dev/null || { echo "an unexpected Herdr exit must pass 70 through, got $rc" >&2; exit 1; }
live_context
scenario 'agent list' 1 '' '{"error":{"code":"server_not_running","message":"no server"}}\n'
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 1 && "$err" == *"server_not_running"* && "$(ncalls)" -eq 2 ]] || { echo "a failing agent list must exit 1 without starting, got $rc: $err" >&2; exit 1; }

# Name collisions: the same name in our pane is reused without a new start; in another pane it is 4.
live_context
scenario 'agent list' 0 "{\"type\":\"agent_list\",\"agents\":[$(agent_json other pane-z working),$(agent_json iw9-wp-a pane-a working)]}\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] || { echo "an existing agent in our pane must be reused: $err" >&2; exit 1; }
[[ "$(calls_joined)" == 'workspace get ws-a|agent list|' ]] || { echo "reuse must not call agent start: $(calls_joined)" >&2; exit 1; }
printf '%s' "$out" | jq -e '.alreadyStarted == true and .agent.name == "iw9-wp-a" and .agent.pane_id == "pane-a" and .record.agentName == "iw9-wp-a"' >/dev/null \
  || { echo "reuse output wrong: $out" >&2; exit 1; }
jq -e '.agentName == "iw9-wp-a" and .agentPaneId == "pane-a" and .agentKind == "claude" and .agentStatus == "working" and .argv == ["--agent","issue-workflow:issue-implementer","--permission-mode","acceptEdits"]' "$records/wp-a.json" >/dev/null \
  || { echo "reuse must record the agent: $(cat "$records/wp-a.json")" >&2; exit 1; }
live_context
scenario 'agent list' 0 "{\"type\":\"agent_list\",\"agents\":[$(agent_json iw9-wp-a pane-z idle)]}\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 4 && "$err" == *"agent_name_taken"* && "$err" == *"pane-z"* && -z "$out" ]] || { echo "a name in another pane must exit 4 with agent_name_taken, got $rc: $err" >&2; exit 1; }
[[ "$(calls_joined)" == 'workspace get ws-a|agent list|' ]] || { echo "a collision must not call agent start: $(calls_joined)" >&2; exit 1; }
jq -e 'has("agentName") | not' "$records/wp-a.json" >/dev/null || { echo "a collision must not record an agent" >&2; exit 1; }
# The collision check is deterministic: the same fake state gives the same answer twice.
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 4 ]] || { echo "a repeated collision must still exit 4, got $rc" >&2; exit 1; }

# A record without a pane (Herdr omitted root_pane on open) falls back to the only pane of the
# workspace via `pane list --workspace`; none or several panes are refused with 5.
live_context
put_record wp-a '.paneId = null | .tabId = null'
scenario 'pane list --workspace ws-a' 0 '{"type":"pane_list","panes":[{"pane_id":"pane-f","terminal_id":"t","workspace_id":"ws-a","tab_id":"tab-a","focused":true,"agent_status":"unknown","revision":1}]}\n'
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "${started_a//pane-a/pane-f}\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] || { echo "start without a recorded pane must fall back to pane list: $err" >&2; exit 1; }
[[ "$(calls_joined)" == "workspace get ws-a|pane list --workspace ws-a|agent list|agent start iw9-wp-a --kind claude --pane pane-f --timeout 60000 -- --agent issue-workflow:issue-implementer --permission-mode acceptEdits|" ]] \
  || { echo "pane fallback sequence wrong: $(calls_joined)" >&2; exit 1; }
[[ "$(record_field wp-a .agentPaneId)" == "pane-f" ]] || { echo "the fallback pane must be recorded" >&2; exit 1; }
live_context
put_record wp-a '.paneId = null | .tabId = "tab-a"'
scenario 'pane list --workspace ws-a' 0 '{"type":"pane_list","panes":[{"pane_id":"pane-x","tab_id":"tab-x","workspace_id":"ws-a"},{"pane_id":"pane-t","tab_id":"tab-a","workspace_id":"ws-a"}]}\n'
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "${started_a//pane-a/pane-t}\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 && "$(record_field wp-a .agentPaneId)" == "pane-t" ]] || { echo "the fallback must prefer the recorded tab, got $rc: $err" >&2; exit 1; }
live_context
put_record wp-a '.paneId = null | .tabId = null'
scenario 'pane list --workspace ws-a' 0 '{"type":"pane_list","panes":[]}\n'
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 5 && "$err" == *"no_pane"* && "$(calls_joined)" == 'workspace get ws-a|pane list --workspace ws-a|' ]] || { echo "no pane must exit 5 with no_pane, got $rc: $err" >&2; exit 1; }
live_context
put_record wp-a '.paneId = null | .tabId = null'
scenario 'pane list --workspace ws-a' 0 '{"type":"pane_list","panes":[{"pane_id":"pane-1","tab_id":"tab-a"},{"pane_id":"pane-2","tab_id":"tab-a"}]}\n'
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 5 && "$err" == *"no_pane"* && "$err" == *"pane-1, pane-2"* ]] || { echo "several candidate panes must exit 5 with no_pane, got $rc: $err" >&2; exit 1; }
jq -e 'has("agentName") | not' "$records/wp-a.json" >/dev/null || { echo "no_pane must not record an agent" >&2; exit 1; }

# single mode: the agent lives in the workspace on the main tree.
reset_fake
rm -f "$records/single.json"
scenario 'workspace create *' 0 '{"type":"workspace_created","workspace":{"workspace_id":"ws-s","number":3,"label":"issue-9","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-s","agent_status":"unknown"},"tab":{"tab_id":"tab-s","workspace_id":"ws-s","number":1,"label":"","focused":true,"pane_count":1,"agent_status":"unknown"},"root_pane":{"pane_id":"pane-s","terminal_id":"t","workspace_id":"ws-s","tab_id":"tab-s","focused":true,"agent_status":"unknown","revision":1}}\n'
(cd "$repo" && bash "$ctx_sh" open 9 single >/dev/null)
reset_fake
scenario 'workspace get ws-s' 0 "${info_a//ws-a/ws-s}\n"
scenario_profiles
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "${started_a//iw9-wp-a/iw9-single}\n"
run_agent start 9 single --role issue-implementer
[[ $rc -eq 0 ]] || { echo "start single must succeed: $err" >&2; exit 1; }
start_call | jq -e '.[2] == "iw9-single" and .[6] == "pane-s"' >/dev/null || { echo "single start argv wrong: $(start_call)" >&2; exit 1; }
[[ "$(record_field single .agentName)" == "iw9-single" ]] || { echo "single record must carry the agent" >&2; exit 1; }

# Nothing above touched git: the dirty package work and the package plumbing are unchanged.
[[ -f "$wp_a/scratch.txt" ]] || { echo "start must never touch the package worktrees" >&2; exit 1; }
[[ "$(cd "$repo" && bash "$wp_sh" status 9)" == "$status_before" ]] || { echo "work-packages.sh status must be unchanged by agent starts" >&2; exit 1; }

# resolve: the recorded agent is cross-checked by name and pane through `agent get <name>`.
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer; [[ $rc -eq 0 ]] || { echo "start before resolve: $err" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a working)}\n"
run_agent resolve 9 wp-a
[[ $rc -eq 0 ]] || { echo "resolve must succeed: $err" >&2; exit 1; }
[[ "$(calls_joined)" == 'agent get iw9-wp-a|' ]] || { echo "resolve must call agent get by the stored name once: $(calls_joined)" >&2; exit 1; }
printf '%s' "$out" | jq -e '.agentName == "iw9-wp-a" and .paneId == "pane-a" and .status == "working" and .record.agentName == "iw9-wp-a" and .record.workspaceId == "ws-a"' >/dev/null \
  || { echo "resolve output wrong: $out" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 1 '' "$not_found\n"
run_agent resolve 9 wp-a
[[ $rc -eq 10 && "$err" == *"agent_gone"* && -z "$out" ]] || { echo "a missing agent must exit 10 with agent_gone, got $rc: $err" >&2; exit 1; }
[[ "$(record_field wp-a .agentName)" == "iw9-wp-a" ]] || { echo "resolve must not rewrite the record" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-z idle)}\n"
run_agent resolve 9 wp-a
[[ $rc -eq 5 && "$err" == *"agent_mismatch"* && "$err" == *"pane-z"* ]] || { echo "a pane mismatch must exit 5 with agent_mismatch, got $rc: $err" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json other pane-a idle)}\n"
run_agent resolve 9 wp-a
[[ $rc -eq 5 && "$err" == *"agent_mismatch"* ]] || { echo "a name mismatch must exit 5 with agent_mismatch, got $rc: $err" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 1 '' '{"error":{"code":"server_not_running","message":"no server"}}\n'
run_agent resolve 9 wp-a
[[ $rc -eq 1 && "$err" == *"server_not_running"* ]] || { echo "another Herdr error on resolve must exit 1, got $rc: $err" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$empty_list\n"
run_agent resolve 9 wp-a
[[ $rc -eq 65 ]] || { echo "an unexpected agent get reply must exit 65, got $rc" >&2; exit 1; }
# resolve without a started agent / without a record.
live_context
run_agent resolve 9 wp-a
[[ $rc -eq 2 && "$err" == *"no started agent"* && "$(ncalls)" -eq 0 ]] || { echo "resolve without an agent must exit 2 without Herdr calls, got $rc: $err" >&2; exit 1; }
run_agent resolve 9 wp-b
[[ $rc -eq 2 && "$err" == *"no context record"* && "$(ncalls)" -eq 0 ]] || { echo "resolve without a record must exit 2, got $rc: $err" >&2; exit 1; }

# Fallback profiles and provider exhaustion (ISSUE-014): role recovery can request
# --fallback for a stall or blocked delegate. Exhaustion pauses the job and never
# answers, prompts or sends anything to the pane.
# read_reply <text>: a pane_read reply carrying <text>; backslashes doubled so the fake's %b keeps them.
read_reply() { jq -cn --arg text "$1" '{type: "pane_read", read: {pane_id: "pane-a", workspace_id: "ws-a", tab_id: "tab-a", source: "recent_unwrapped", format: "text", text: $text, revision: 7, truncated: false}}' | tr -d '\r' | sed 's/\\/\\\\/g'; printf '\n'; }
fallback_profiles() {
  write_profiles '[profile issue-implementer]' 'kind      = claude' 'model     = primary-model' \
    'args      = --model ${model}' 'exhausted = usage limit|no available tokens' 'fallback  = implementer-fallback' \
    '' '[profile implementer-fallback]' 'kind  = claude' 'model = fallback-model' 'args  = --model ${model}'
}
fallback_profiles
live_context
put_record wp-a '.usageResume = {at: "2026-01-01T00:00:00Z", marker: "<!-- prior resume -->"} | .exhausted = {at: "2026-01-01T00:00:00Z", where: "wait", pattern: "usage limit", outputFile: "old"}'
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] || { echo "a profile with a fallback must start on its primary: $err" >&2; exit 1; }
jq -e '(has("usageResume") | not) and (has("exhausted") | not)' "$records/wp-a.json" >/dev/null \
  || { echo "a fresh start must clear the prior usage resume and exhaustion: $(cat "$records/wp-a.json")" >&2; exit 1; }
[[ "$(start_call)" == *'"primary-model"'* && "$(start_call)" != *fallback-model* ]] \
  || { echo "the primary start must use the primary model and never the fallback's: $(start_call)" >&2; exit 1; }
jq -e '.fallbackUsed == false and .profile.fallbackOf == null and .profile.fallback == "implementer-fallback"
  and .profile.exhausted == "usage limit|no available tokens"' "$records/wp-a.json" >/dev/null \
  || { echo "the record must carry the configured fallback and exhaustion pattern: $(cat "$records/wp-a.json")" >&2; exit 1; }
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer --fallback
[[ $rc -eq 0 ]] || { echo "--fallback must start the configured fallback profile: $err" >&2; exit 1; }
[[ "$(start_call)" == *'"fallback-model"'* && "$(start_call)" != *primary-model* ]] \
  || { echo "--fallback must start with the fallback's arguments: $(start_call)" >&2; exit 1; }
fallback_args="$(resolved_args issue-implementer --fallback)"
jq -e --argjson a "$fallback_args" '(.argv | join(" ")) | endswith($a | join(" "))' "$records/wp-a.json" >/dev/null \
  || { echo "the recorded argv must end with the resolver's fallback args ($fallback_args): $(cat "$records/wp-a.json")" >&2; exit 1; }
jq -e '.role == "issue-implementer" and .fallbackUsed == true and .profile.profile == "implementer-fallback"
  and .profile.fallbackOf == "issue-implementer" and .adapter == "claude-agent" and .gatesEnforcedBy == "claude-agent"' "$records/wp-a.json" >/dev/null \
  || { echo "a fallback start must be recorded as one and keep the role's gates: $(cat "$records/wp-a.json")" >&2; exit 1; }
# Without a configured fallback there is none: 3 no_fallback, never a guessed runtime.
claude_profiles
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer --fallback
[[ $rc -eq 3 && "$err" == *"no_fallback"* && "$(ncalls)" -eq 0 ]] \
  || { echo "--fallback without a configured fallback must exit 3 no_fallback before any agent call, got $rc: $err" >&2; exit 1; }
# Exhaustion: the pane matches the profile's pattern -> outcome exhausted, exit 11, nothing sent.
fallback_profiles
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] || { echo "start before the exhaustion checks must succeed: $err" >&2; exit 1; }
printf 'Implement package a.\n' >"$tmp/prompt.md"
exhausted_text="$(printf 'working\nError: usage limit reached for this account\n')"
busy_text="$(printf 'working\nstill implementing the package\n')"
for verb in wait observe prompt; do
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$exhausted_text")"
  case "$verb" in
    prompt) run_agent prompt 9 wp-a --file "$tmp/prompt.md" ;;
    *) run_agent "$verb" 9 wp-a ;;
  esac
  [[ $rc -eq 11 ]] || { echo "$verb must exit 11 when the pane matches the profile's exhaustion pattern, got $rc: $err $out" >&2; exit 1; }
  printf '%s' "$out" | jq -e '.outcome == "exhausted" and (.outputFile | type == "string")' >/dev/null \
    || { echo "$verb must report the outcome exhausted with the pane path: $out" >&2; exit 1; }
  printf '%s' "$out" | jq -e '.reason | contains("pause the job (usage-pause.sh pause); never start another profile") and (contains("--fallback") | not)' >/dev/null \
    || { echo "$verb must direct the orchestrator to pause without fallback: $out" >&2; exit 1; }
  [[ "$(calls_joined)" != *"send-keys"* && "$(calls_joined)" != *"agent prompt"* ]] \
    || { echo "$verb must send nothing to an exhausted agent: $(calls_joined)" >&2; exit 1; }
  jq -e '.exhausted.pattern == "usage limit|no available tokens"' "$records/wp-a.json" >/dev/null \
    || { echo "$verb must record the exhaustion: $(cat "$records/wp-a.json")" >&2; exit 1; }
  put_record wp-a 'del(.exhausted)'
done
# A kept pane can retain old usage text. Only text after the last resume marker
# is eligible; a later limit still produces exit 11 on the same agent.
resume_marker='<!-- usage-resume 9/wp-a/1 -->'
put_record wp-a ".usageResume = {at: \"2026-01-01T00:00:00Z\", marker: \"$resume_marker\"}"
old_limit_text="$(printf 'Error: usage limit reached\n%s\ncontinuing work\n' "$resume_marker")"
for verb in wait observe; do
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$old_limit_text")"
  run_agent "$verb" 9 wp-a
  [[ $rc -eq 0 && "$(printf '%s' "$out" | jq -r '.outcome')" == settled ]] \
    || { echo "$verb must ignore the old limit before the resume marker, got $rc: $out $err" >&2; exit 1; }
  jq -e 'has("exhausted") | not' "$records/wp-a.json" >/dev/null \
    || { echo "$verb must not record an old exhaustion" >&2; exit 1; }
done
for pane_text in \
  "$(printf 'Error: usage limit reached\n%s\ncontinuing\nError: no available tokens\n' "$resume_marker")" \
  "$(printf '%s\nError: usage limit reached\n%s\ncontinuing\n' "$resume_marker" "$resume_marker")"; do
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$pane_text")"
  run_agent wait 9 wp-a
  if [[ "$pane_text" == *'no available tokens'* ]]; then
    [[ $rc -eq 11 ]] || { echo "a new limit after the resume marker must exit 11: $rc $out $err" >&2; exit 1; }
    [[ "$(calls_joined)" != *'agent prompt'* && "$(calls_joined)" != *'send-keys'* ]] \
      || { echo "a new limit must send nothing to the pane" >&2; exit 1; }
    put_record wp-a 'del(.exhausted)'
  else
    [[ $rc -eq 0 && "$(printf '%s' "$out" | jq -r '.outcome')" == settled ]] \
      || { echo "only text after the last marker may match: $rc $out $err" >&2; exit 1; }
  fi
done
# When the marker is older than the 200-line read, all visible text is new.
reset_fake
scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
scrolled_text="$(printf 'Error: usage limit reached\n'; printf 'continuing\n%.0s' {1..25})"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$scrolled_text")"
run_agent wait 9 wp-a
[[ $rc -eq 11 ]] || { echo "the full read after a scrolled-out marker must detect a limit: $rc $out $err" >&2; exit 1; }
# The limit lines known at the pause stay visible in the kept pane and never match.
known_text="$(printf 'working\nError: usage limit reached\n> \n')"
known_keys="$(bash -c 'source "$1"; usage_known_limits "$2" "usage limit|no available tokens"' _ "$plugin_root/scripts/usage-adapters.sh" "$known_text")"
put_record wp-a "del(.exhausted) | .usageResume = {at: 1, marker: \"usage-resume:wp-a:1:1\", known: $known_keys, lastSeq: (.lastPrompt.seq // 0)}"
for verb in wait observe prompt; do
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$known_text")"
  scenario 'agent prompt iw9-wp-a *' 0 "{\"type\":\"agent_prompted\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
  case "$verb" in
    prompt) run_agent prompt 9 wp-a --file "$tmp/prompt.md" ;;
    *) run_agent "$verb" 9 wp-a ;;
  esac
  [[ $rc -eq 0 && "$(printf '%s' "$out" | jq -r '.outcome')" == settled ]] \
    || { echo "$verb must ignore the known limit of the last pause, got $rc: $out $err" >&2; exit 1; }
done
[[ "$(calls_joined)" == *'agent prompt'* ]] || { echo 'the first prompt after a resume must be sent' >&2; exit 1; }
# The same message again is new, with and without the visible delivery marker.
prompt_marker="$(jq -r '.lastPrompt.marker' "$records/wp-a.json" | tr -d '\r')"
for pane_text in "$known_text"$'\ncontinue\nError: usage limit reached' \
  "$prompt_marker"$'\nworking\nError: usage limit reached'; do
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$pane_text")"
  run_agent wait 9 wp-a
  [[ $rc -eq 11 ]] || { echo "a repeated limit after the resume must exit 11: $rc $out $err" >&2; exit 1; }
  put_record wp-a 'del(.exhausted)'
done
put_record wp-a 'del(.usageResume, .exhausted)'
# Text that does not match the pattern leaves the outcomes unchanged.
reset_fake
scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$busy_text")"
run_agent wait 9 wp-a
[[ $rc -eq 0 && "$(printf '%s' "$out" | jq -r '.outcome')" == settled ]] \
  || { echo "a pane without the exhaustion pattern must settle as before, got $rc: $out" >&2; exit 1; }
run_agent observe 9 wp-a
[[ $rc -eq 0 && "$(printf '%s' "$out" | jq -r '.outcome')" == settled ]] \
  || { echo "observe of a non-exhausted agent must be unchanged, got $rc: $out" >&2; exit 1; }
jq -e 'has("exhausted") | not' "$records/wp-a.json" >/dev/null || { echo "a non-matching pane must not record an exhaustion" >&2; exit 1; }
# #434: the exhaustion check's pane read must not replace the prompt with the agent's screen.
reset_fake
scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$(printf 'SCREEN-BANNER of the agent\n> Ask anything\n')")"
scenario 'agent prompt iw9-wp-a *' 0 "{\"type\":\"agent_prompted\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
run_agent prompt 9 wp-a --file "$tmp/prompt.md"
sent="$(jq -r 'select(.[0] == "agent" and .[1] == "prompt") | .[3]' "$fake_dir/calls.jsonl" | tr -d '\r')"
[[ "$sent" == "Implement package a."$'\n'"<!-- iw-delivery 9/wp-a/"* && "$sent" != *SCREEN-BANNER* ]] \
  || { echo "prompt must send the prompt file plus marker, not the pane read by the exhaustion check, got $rc: $sent" >&2; exit 1; }
# A profile with `prompt = file` gets one line naming the prompt file: some runtimes corrupt
# a long multi-line first prompt that is typed while their TUI is still starting.
put_record wp-a '.profile.prompt = "file"'
reset_fake
scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$(printf 'SCREEN-BANNER of the agent\n> Ask anything\n')")"
scenario 'agent prompt iw9-wp-a *' 0 "{\"type\":\"agent_prompted\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
run_agent prompt 9 wp-a --file "$tmp/prompt.md"
sent="$(jq -r 'select(.[0] == "agent" and .[1] == "prompt") | .[3]' "$fake_dir/calls.jsonl" | tr -d '\r')"
[[ $rc -eq 0 && "$sent" == "Your complete task input is the file $tmp/prompt.md - read it fully and follow it exactly. <!-- iw-delivery 9/wp-a/"*" -->" \
   && "$sent" != *$'\n'* && "$sent" != *"Implement package a."* ]] \
  || { echo "a profile with prompt = file must get one line naming the prompt file, got $rc: $sent" >&2; exit 1; }
put_record wp-a 'del(.profile.prompt)'
# A profile without an `exhausted` pattern reads no extra pane and never reports exhaustion.
claude_profiles
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
reset_fake
scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
run_agent wait 9 wp-a
[[ $rc -eq 0 && "$(calls_joined)" == 'agent get iw9-wp-a|agent read iw9-wp-a --source recent-unwrapped --lines 200|' ]] \
  || { echo "without an exhaustion pattern wait must make one soft marker read: $rc $(calls_joined)" >&2; exit 1; }

# Background work (issue #69): an agent that ended its turn (idle/done) while a background shell it
# started still runs has no result yet. The profile's `busy` pattern (Herdr's text, never the
# script's) on the screen bottom makes wait/prompt/observe report `working`, never `settled`; wait
# polls within its round. Rounds of 1 s, polls of 100 ms: the poll budget counts sleeps, so the
# number of calls per round is fixed and asserted instead of wall time.
busy_re='· [0-9]+ shells? ·|[0-9]+ shells? still running'
write_profiles '[profile issue-implementer]' 'kind = claude' "busy = $busy_re"
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] || { echo "start with a busy profile must succeed: $err" >&2; exit 1; }
jq -e --arg re "$busy_re" '.profile.busy == $re' "$records/wp-a.json" >/dev/null \
  || { echo "the record must carry the profile's busy pattern: $(cat "$records/wp-a.json")" >&2; exit 1; }
export CLAUDE_ISSUE_HERDR_BUSY_POLL_MS=100
shell_text="$(printf 'running the full verification gate\n✻ Crunched for 10m 32s · done 8:47 PM · 1 shell still running\n⏵⏵ auto mode on · 1 shell · ↓ to manage\n')"
clean_text="$(printf 'VERIFICATION: PASS\n⏵⏵ auto mode on\n')"
# count_calls <verb>: how many `agent <verb>` calls the fake saw.
count_calls() { if [[ -f "$fake_dir/calls.jsonl" ]]; then jq -sj --arg v "$1" '[.[] | select(.[0] == "agent" and .[1] == $v)] | length' "$fake_dir/calls.jsonl"; else echo 0; fi; }
get_reply() { printf '{"type":"agent_info","agent":{"terminal_id":"t-pane-a","agent_status":"%s","workspace_id":"ws-a","tab_id":"tab-a","pane_id":"pane-a","focused":false,"revision":3,"name":"iw9-wp-a","agent":"claude","display_agent":"Claude","interactive_ready":true,"launch_pending":false,"cwd":null,"foreground_cwd":null,"screen_detection_skipped":false,"state_change_seq":1,"state_labels":{},"tokens":{},"terminal_title":null,"terminal_title_stripped":null,"title":null,"agent_session":null}}\\n' "$1"; }
# The `run_agent wait` calls of this block run on the fake clock: the shim's `sleep` returns at
# once and logs each requested interval to $clock_log, so the round is polled without wall time.
# run_agent_clock prepends the shim for that one call only and restores PATH afterwards.
clock_log="$tmp/sleep.log"
clock_path="$plugin_root/tests/fakes/clock"
if command -v cygpath >/dev/null 2>&1; then clock_path="$(cygpath -u "$clock_path")"; fi
run_agent_clock() {
  local saved_path="$PATH"
  : >"$clock_log"
  PATH="$clock_path:$PATH"
  export FAKE_SLEEP_LOG="$clock_log"
  run_agent "$@"
  PATH="$saved_path"
  unset FAKE_SLEEP_LOG
}
# assert_sleeps <n> <what>: the last clocked call requested exactly <n> sleeps of 0.100 s
# (CLAUDE_ISSUE_HERDR_BUSY_POLL_MS=100) and nothing else.
assert_sleeps() {
  local want="" got i
  for ((i = 0; i < $1; i++)); do want+="0.100"$'\n'; done
  got="$(tr -d '\r' <"$clock_log")"
  [[ "$got" == "${want%$'\n'}" ]] \
    || { echo "$2 must sleep exactly $1 x 0.100 s on the fake clock, got: $(tr '\n' ' ' <"$clock_log")" >&2; exit 1; }
}
# Shell readiness: retry only agent_pane_busy, with a fixed 500 ms poll and a bounded budget.
claude_profiles
live_context
scenario 'agent list' 0 "$empty_list\n"
cp "$fake_dir/scenario" "$fake_dir/scenario.after"
printf '%s\t%s\t%s\t%s\n' 'agent start *' 0 "$started_a\n" '' >>"$fake_dir/scenario.after"
scenario 'agent start *' 1 '' '{"error":{"code":"agent_pane_busy","message":"agent target pane pane-a is not an available shell"}}\n'
cat >"$fake_dir/on-call" <<'HOOK'
#!/usr/bin/env bash
[[ "$1 $2" == "agent start" ]] || exit 0
# The hook runs before the current reply, so switch after three busy replies.
n="$(jq -sj '[.[] | select(.[0] == "agent" and .[1] == "start")] | length' "$HERDR_FAKE_DIR/calls.jsonl" | tr -d '\r')"
if [[ $n -gt 3 ]]; then cp "$HERDR_FAKE_DIR/scenario.after" "$HERDR_FAKE_DIR/scenario"; fi
HOOK
chmod +x "$fake_dir/on-call"
CLAUDE_ISSUE_HERDR_SHELL_READY_MS=15000 run_agent_clock start 9 wp-a --role issue-implementer
rm -f "$fake_dir/on-call" "$fake_dir/scenario.after"
[[ $rc -eq 0 && "$(count_calls start)" -eq 4 ]] || { echo "a shell ready on the fourth start must succeed, got $rc after $(count_calls start) calls: $err" >&2; exit 1; }
jq -e '.agentName == "iw9-wp-a" and .agentPaneId == "pane-a" and .argv == ["--agent","issue-workflow:issue-implementer","--permission-mode","acceptEdits"]' "$records/wp-a.json" >/dev/null \
  || { echo "a successful shell readiness retry must record the agent: $(cat "$records/wp-a.json")" >&2; exit 1; }
[[ "$(tr -d '\r' <"$clock_log")" == $'0.500\n0.500\n0.500' ]] || { echo "three busy replies must sleep 3 x 0.500 s: $(tr '\n' ' ' <"$clock_log")" >&2; exit 1; }

live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 1 '' '{"error":{"code":"agent_pane_busy","message":"agent target pane pane-a is not an available shell"}}\n'
CLAUDE_ISSUE_HERDR_SHELL_READY_MS=1200 run_agent_clock start 9 wp-a --role issue-implementer
[[ $rc -eq 6 && "$err" == *"shell_not_ready"* && "$err" == *"pane-a"* && -z "$out" && "$(count_calls start)" -eq 4 ]] \
  || { echo "a busy shell past 1200 ms must exit 6 after four starts, got $rc: $err ($(calls_joined))" >&2; exit 1; }
jq -e 'has("agentName") | not' "$records/wp-a.json" >/dev/null || { echo "shell_not_ready must leave the record without agent fields" >&2; exit 1; }
[[ "$(tr -d '\r' <"$clock_log")" == $'0.500\n0.500\n0.200' ]] || { echo "a 1200 ms shell budget must sleep 0.500, 0.500, 0.200 s: $(tr '\n' ' ' <"$clock_log")" >&2; exit 1; }

live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 1 '' '{"error":{"code":"agent_pane_busy","message":"pane-a is busy"}}\n'
CLAUDE_ISSUE_HERDR_SHELL_READY_MS=0 run_agent_clock start 9 wp-a --role issue-implementer
[[ $rc -eq 6 && "$err" == *"shell_not_ready"* && "$(count_calls start)" -eq 1 && ! -s "$clock_log" ]] \
  || { echo "a zero shell budget must fail without sleeping or retrying, got $rc: $err" >&2; exit 1; }

for error_code in agent_not_ready timeout pane_busy; do
  live_context
  scenario 'agent list' 0 "$empty_list\n"
  scenario 'agent start *' 1 '' "{\"error\":{\"code\":\"$error_code\",\"message\":\"start failed\"}}\n"
  CLAUDE_ISSUE_HERDR_SHELL_READY_MS=15000 run_agent_clock start 9 wp-a --role issue-implementer
  case "$error_code" in
    agent_not_ready) expected_rc=5; expected_reason=startup_blocked ;;
    timeout) expected_rc=6; expected_reason=startup_timeout ;;
    pane_busy) expected_rc=1; expected_reason=pane_busy ;;
  esac
  [[ $rc -eq $expected_rc && "$err" == *"$expected_reason"* && "$(count_calls start)" -eq 1 && ! -s "$clock_log" ]] \
    || { echo "$error_code must not retry, got $rc after $(count_calls start) calls: $err" >&2; exit 1; }
done

for bad in abc -1 300001; do
  reset_fake
  CLAUDE_ISSUE_HERDR_SHELL_READY_MS="$bad" run_agent_clock start 9 wp-a --role issue-implementer
  [[ $rc -eq 64 && "$(ncalls)" -eq 0 && "$err" == *"CLAUDE_ISSUE_HERDR_SHELL_READY_MS"* ]] \
    || { echo "CLAUDE_ISSUE_HERDR_SHELL_READY_MS=$bad must exit 64 without Herdr calls, got $rc: $err" >&2; exit 1; }
done

live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
CLAUDE_ISSUE_HERDR_SHELL_READY_MS=15000 run_agent_clock start 9 wp-a --role issue-implementer
[[ $rc -eq 0 && "$(count_calls start)" -eq 1 && ! -s "$clock_log" ]] \
  || { echo "a ready shell must start without sleeping or retrying, got $rc: $err" >&2; exit 1; }

# Restore the busy profile and started agent expected by the wait cases below.
write_profiles '[profile issue-implementer]' 'kind = claude' "busy = $busy_re"
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent_clock start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] || { echo "restoring the busy profile agent must succeed: $err" >&2; exit 1; }

# a/b. idle and done with a running shell on the screen bottom: the whole round is polled
# (1 read + 10 polls of 100 ms), the outcome stays working with the real status, nothing is sent.
for st in idle done; do
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(get_reply "$st")"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$shell_text")"
  run_agent_clock wait 9 wp-a --timeout 1000
  [[ $rc -eq 0 ]] || { echo "wait on a busy $st agent must exit 0, got $rc: $err $out" >&2; exit 1; }
  printf '%s' "$out" | jq -e --arg st "$st" '.outcome == "working" and .status == $st and (.reason | test("detached shell"))' >/dev/null \
    || { echo "wait on a busy $st agent must report working with status $st, never settled: $out" >&2; exit 1; }
  [[ "$(count_calls read)" -eq 11 && "$(count_calls get)" -eq 11 ]] \
    || { echo "wait on a busy $st agent must poll the round (11 reads, 11 gets), got $(count_calls read)/$(count_calls get): $(calls_joined)" >&2; exit 1; }
  assert_sleeps 10 "wait on a busy $st agent (one poll per read after the first)"
  [[ "$(calls_joined)" != *"send-keys"* && "$(calls_joined)" != *"agent prompt"* && "$(calls_joined)" != *"agent wait"* ]] \
    || { echo "wait on a busy $st agent must send nothing: $(calls_joined)" >&2; exit 1; }
  jq -e --arg re "$busy_re" '.backgroundBusy.pattern == $re and .backgroundBusy.where == "wait" and (.backgroundBusy.outputFile | type == "string")' "$records/wp-a.json" >/dev/null \
    || { echo "wait on a busy $st agent must record backgroundBusy: $(cat "$records/wp-a.json")" >&2; exit 1; }
done
# b. the `agent_info` reply to `agent wait` (the agent turned done while Herdr waited) is busy too.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply working)"
scenario 'agent wait iw9-wp-a *' 0 "$(get_reply done)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$shell_text")"
cat >"$fake_dir/on-call" <<'HOOK'
#!/usr/bin/env bash
# After the first `agent wait`, `agent get` reports done like the wait did.
[[ "$1 $2" == "agent wait" ]] || exit 0
sed -i 's/"agent_status":"working"/"agent_status":"done"/' "$HERDR_FAKE_DIR/scenario"
HOOK
chmod +x "$fake_dir/on-call"
run_agent_clock wait 9 wp-a --timeout 1000
rm -f "$fake_dir/on-call"
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.outcome == "working" and .status == "done"' >/dev/null \
  || { echo "an agent_info reply of a busy done agent must stay working, got $rc: $out $err" >&2; exit 1; }
[[ "$(count_calls wait)" -eq 1 && "$(count_calls read)" -eq 11 ]] \
  || { echo "the agent_info path must poll the rest of the round, got $(calls_joined)" >&2; exit 1; }
assert_sleeps 10 "the agent_info path (one poll per read after the first)"
jq -e '.backgroundBusy.pattern' "$records/wp-a.json" >/dev/null || { echo "the agent_info path must record backgroundBusy" >&2; exit 1; }
# c. the shell ends within the round: two busy reads, then the report without a shell line ->
# the same wait call ends settled and backgroundBusy is gone (proxy of a > 120 s suite).
reset_fake
rm -f "$fake_dir/reads"
scenario 'agent get iw9-wp-a' 0 "$(get_reply idle)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$shell_text")"
{ printf 'agent get iw9-wp-a\t0\t%s\t\n' "$(get_reply idle)"; printf 'agent read iw9-wp-a *\t0\t%s\t\n' "$(read_reply "$clean_text")"; } >"$fake_dir/scenario.after"
cat >"$fake_dir/on-call" <<'HOOK'
#!/usr/bin/env bash
# The third pane read finds the shell finished.
[[ "$1 $2" == "agent read" ]] || exit 0
n=$(( $(cat "$HERDR_FAKE_DIR/reads" 2>/dev/null || echo 0) + 1 ))
echo "$n" >"$HERDR_FAKE_DIR/reads"
if [[ $n -ge 3 ]]; then cp "$HERDR_FAKE_DIR/scenario.after" "$HERDR_FAKE_DIR/scenario"; fi
HOOK
chmod +x "$fake_dir/on-call"
run_agent_clock wait 9 wp-a --timeout 1000
rm -f "$fake_dir/on-call" "$fake_dir/reads" "$fake_dir/scenario.after"
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.outcome == "settled" and .status == "idle"' >/dev/null \
  || { echo "wait must settle once the shell line is gone, got $rc: $out $err" >&2; exit 1; }
[[ "$(count_calls read)" -eq 3 ]] || { echo "wait must settle on the first read without the shell line (3 reads), got $(calls_joined)" >&2; exit 1; }
assert_sleeps 2 "a wait that settles on the third read"
jq -e 'has("backgroundBusy") | not' "$records/wp-a.json" >/dev/null \
  || { echo "a finished background shell must remove backgroundBusy: $(cat "$records/wp-a.json")" >&2; exit 1; }
# d. the pattern only in old scrollback (above the last CLAUDE_ISSUE_HERDR_BUSY_LINES=10 lines) is not busy.
reset_fake
old_text="$shell_text"$'\n'"$(printf 'line %s\n' 1 2 3 4 5 6 7 8 9 10 11 12)"
scenario 'agent get iw9-wp-a' 0 "$(get_reply idle)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$old_text")"
run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 0 && "$(printf '%s' "$out" | jq -r '.outcome')" == settled && "$(count_calls read)" -eq 1 ]] \
  || { echo "a shell line only in old scrollback must not keep the agent busy, got $rc: $out $(calls_joined)" >&2; exit 1; }
assert_sleeps 0 "a wait whose shell line is only in old scrollback"
# The window is configurable: 20 lines reach the old shell line again.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply idle)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$old_text")"
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_BUSY_LINES=20 bash "$agent_sh" observe 9 wp-a) >"$tmp/out" 2>"$tmp/err"; rc=$?
set -e
[[ $rc -eq 0 && "$(jq -r '.outcome' "$tmp/out" | tr -d '\r')" == working ]] \
  || { echo "CLAUDE_ISSUE_HERDR_BUSY_LINES=20 must include the shell line, got $rc: $(cat "$tmp/out" "$tmp/err")" >&2; exit 1; }
# Invalid knobs are usage errors.
for knob in CLAUDE_ISSUE_HERDR_BUSY_POLL_MS=50 CLAUDE_ISSUE_HERDR_BUSY_LINES=0; do
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(get_reply idle)"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$shell_text")"
  set +e
  (cd "$repo" && env "$knob" bash "$agent_sh" wait 9 wp-a --timeout 1000) >"$tmp/out" 2>"$tmp/err"; rc=$?
  set -e
  [[ $rc -eq 64 ]] || { echo "$knob must exit 64, got $rc: $(cat "$tmp/err")" >&2; exit 1; }
done
# e. observe and prompt on an idle busy agent report working (exit 0), never settled.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply idle)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$shell_text")"
run_agent observe 9 wp-a
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.outcome == "working" and .status == "idle"' >/dev/null \
  || { echo "observe of a busy idle agent must report working, got $rc: $out $err" >&2; exit 1; }
[[ "$(count_calls read)" -eq 1 ]] || { echo "observe must decide busy from its own single pane read: $(calls_joined)" >&2; exit 1; }
jq -e '.backgroundBusy.where == "observe"' "$records/wp-a.json" >/dev/null || { echo "observe must record backgroundBusy" >&2; exit 1; }
put_record wp-a 'del(.lastPrompt)'
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply idle)"
scenario 'agent prompt iw9-wp-a *' 0 "{\"type\":\"agent_prompted\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$shell_text")"
run_agent prompt 9 wp-a --file "$tmp/prompt.md"
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.outcome == "working" and .status == "idle" and .recorded == "delivered"' >/dev/null \
  || { echo "prompt answered idle with a running shell must report working (delivered), got $rc: $out $err" >&2; exit 1; }
jq -e '.lastPrompt.outcome == "delivered" and .backgroundBusy.where == "prompt"' "$records/wp-a.json" >/dev/null \
  || { echo "prompt must record the delivery and backgroundBusy: $(cat "$records/wp-a.json")" >&2; exit 1; }
put_record wp-a 'del(.lastPrompt) | del(.backgroundBusy)'
# f. a profile without `busy` still makes the one soft marker read.
claude_profiles
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply idle)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$shell_text")"
run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 0 && "$(printf '%s' "$out" | jq -r '.outcome')" == settled && "$(calls_joined)" == 'agent get iw9-wp-a|agent read iw9-wp-a --source recent-unwrapped --lines 200|' ]] \
  || { echo "without a busy pattern wait must settle after one marker read: $rc $out $(calls_joined)" >&2; exit 1; }
assert_sleeps 0 "a wait without a busy pattern"
jq -e 'has("backgroundBusy") | not' "$records/wp-a.json" >/dev/null || { echo "without a busy pattern nothing is recorded" >&2; exit 1; }
# k. A completed shell command is not the documented busy status line.
write_profiles '[profile issue-implementer]' 'kind = claude' "busy = $busy_re"
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply idle)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$(printf '  Ran 1 shell command\n❯ prompt\n')")"
run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 0 && "$(count_calls read)" -eq 1 ]] && printf '%s' "$out" | jq -e '.outcome == "settled" and (has("reasonCode") | not)' >/dev/null \
  || { echo "a completed shell command must settle: $out $err" >&2; exit 1; }
assert_sleeps 0 "a completed shell command"
jq -e 'has("backgroundBusy") | not' "$records/wp-a.json" >/dev/null || { echo "a completed shell command must not be busy" >&2; exit 1; }

# l. Each documented live-shell status form works on its own.
for live_line in '✻ Crunched · 1 shell still running' '⏵⏵ auto mode on · 1 shell · ↓ to manage'; do
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(get_reply idle)"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$live_line")"
  run_agent_clock wait 9 wp-a --timeout 1000
  [[ $rc -eq 0 && "$(count_calls read)" -eq 11 ]] && printf '%s' "$out" | jq -e '.outcome == "working" and .status == "idle"' >/dev/null \
    || { echo "live shell form must keep wait working: $live_line $out $err" >&2; exit 1; }
  assert_sleeps 10 "live shell form"
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(get_reply idle)"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$live_line")"
  run_agent observe 9 wp-a
  [[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.outcome == "working" and .status == "idle"' >/dev/null \
    || { echo "live shell form must keep observe working: $live_line $out $err" >&2; exit 1; }
  jq -e '.backgroundBusy.where == "observe"' "$records/wp-a.json" >/dev/null || { echo "live shell form must be recorded" >&2; exit 1; }
done

# m. Both settled Herdr states recognize straight and typographic apostrophes on the first round.
for lost_case in 'idle|didn'"'"'t' 'done|didn’t'; do
  lost_status="${lost_case%%|*}"
  lost_word="${lost_case#*|}"
  lost_text="Background agent delegate-1 ${lost_word} finish before the previous session ended"
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(get_reply "$lost_status")"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$lost_text")"
  run_agent_clock wait 9 wp-a --timeout 1000
  [[ $rc -eq 0 && "$(count_calls get)" -eq 1 && "$(count_calls read)" -eq 1 ]] && printf '%s' "$out" | jq -e '.outcome == "settled" and .reasonCode == "delegate_lost" and (.reason | startswith("delegate_lost:"))' >/dev/null \
    || { echo "lost delegate must settle on the first wait round: $out $err" >&2; exit 1; }
  assert_sleeps 0 "a lost delegate"
  jq -e '.delegateLost.reason == "delegate_lost" and .delegateLost.where == "wait" and (has("backgroundBusy") | not)' "$records/wp-a.json" >/dev/null \
    || { echo "lost delegate record wrong: $(cat "$records/wp-a.json")" >&2; exit 1; }
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(get_reply "$lost_status")"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$lost_text")"
  run_agent observe 9 wp-a
  [[ $rc -eq 0 && "$(count_calls read)" -eq 1 ]] && printf '%s' "$out" | jq -e '.outcome == "settled" and .reasonCode == "delegate_lost" and (.reason | startswith("delegate_lost:"))' >/dev/null \
    || { echo "lost delegate observe wrong: $out $err" >&2; exit 1; }
  jq -e '.delegateLost.where == "observe"' "$records/wp-a.json" >/dev/null || { echo "observe must record the loss" >&2; exit 1; }
done

# n. The marker wins when a live-shell status also appears in the pane bottom.
lost_busy_text="$(printf "Background agent delegate-1 didn't finish before the previous session ended\n✻ Crunched · 1 shell still running\n")"
for verb in wait observe; do
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(get_reply idle)"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$lost_busy_text")"
  if [[ $verb == wait ]]; then run_agent_clock wait 9 wp-a --timeout 1000; assert_sleeps 0 "marker before busy"; else run_agent observe 9 wp-a; fi
  [[ $rc -eq 0 && "$(count_calls read)" -eq 1 ]] && printf '%s' "$out" | jq -e '.outcome == "settled" and .reasonCode == "delegate_lost"' >/dev/null \
    || { echo "marker must beat busy in $verb: $out $err" >&2; exit 1; }
  jq -e '.delegateLost.reason == "delegate_lost" and (has("backgroundBusy") | not)' "$records/wp-a.json" >/dev/null || { echo "marker must clear busy" >&2; exit 1; }
done

# o. A working Herdr status stays working and clears any stale loss.
put_record wp-a '.delegateLost = {reason: "delegate_lost", at: "old", where: "wait", outputFile: "old"}'
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply working)"
scenario 'agent wait iw9-wp-a *' 1 '' '{"id":"r","error":{"code":"timeout","message":"timed out"}}'
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$lost_busy_text")"
run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.outcome == "working" and .status == "working" and (has("reasonCode") | not)' >/dev/null \
  || { echo "working agent with marker must stay working: $out $err" >&2; exit 1; }
jq -e 'has("delegateLost") | not' "$records/wp-a.json" >/dev/null || { echo "working status must clear stale loss" >&2; exit 1; }

# p. The marker requires no profile busy pattern; ordinary panes still settle.
claude_profiles
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
for pane in "$lost_busy_text" 'ordinary output'; do
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(get_reply idle)"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$pane")"
  run_agent_clock wait 9 wp-a --timeout 1000
  [[ $rc -eq 0 && "$(count_calls read)" -eq 1 ]] && printf '%s' "$out" | jq -e --argjson lost "$([[ $pane == "$lost_busy_text" ]] && echo true || echo false)" '.outcome == "settled" and ((.reasonCode == "delegate_lost") == $lost)' >/dev/null \
    || { echo "no-busy profile pane result wrong: $out $err" >&2; exit 1; }
  assert_sleeps 0 "no-busy profile"
done

# r. A new start drops a loss recorded for the previous agent turn.
put_record wp-a '.delegateLost = {reason: "delegate_lost", at: "old", where: "wait", outputFile: "old"}'
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] && jq -e 'has("delegateLost") | not' "$records/wp-a.json" >/dev/null \
  || { echo "start must drop a stale delegate loss: $err $(cat "$records/wp-a.json")" >&2; exit 1; }

# Report-aware wait (issue #134): start stores the REPORT: path of the context's prompt file and
# the role's status key; an idle/done agent then settles on a final report status line even with a
# busy screen bottom, stays working with a busy screen and a missing/pending report, and without a
# busy match gets a grace (CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS) re-reading only the report file.
write_profiles '[profile issue-implementer]' 'kind = claude' "busy = $busy_re"
report_a="$tmp/reports/wp-a.md"
mkdir -p "$tmp/reports"
printf 'MODE: package\nROLE: issue-implementer\nREPORT: %s\r\n' "$report_a" >"$records/wp-a.prompt.md"
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] || { echo "start with a prompt file must succeed: $err" >&2; exit 1; }
jq -e --arg p "$report_a" '.reportPath == $p and .statusKey == "IMPLEMENTATION_STATUS"' "$records/wp-a.json" >/dev/null \
  || { echo "start must record reportPath and statusKey from the prompt file: $(cat "$records/wp-a.json")" >&2; exit 1; }
# A later start without the prompt file (already started path) removes both fields.
rm -f "$records/wp-a.prompt.md"
reset_fake
scenario 'workspace get ws-a' 0 "$info_a\n"
scenario_profiles
scenario 'agent list' 0 "{\"type\":\"agent_list\",\"agents\":[$(agent_json iw9-wp-a pane-a idle)]}\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] && jq -e '(has("reportPath") or has("statusKey")) | not' "$records/wp-a.json" >/dev/null \
  || { echo "a start without a prompt file must remove reportPath/statusKey, got $rc: $err $(cat "$records/wp-a.json")" >&2; exit 1; }
# A fresh start without a prompt file records neither field.
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] && jq -e '(has("reportPath") or has("statusKey")) | not' "$records/wp-a.json" >/dev/null \
  || { echo "a start without a prompt file must not record reportPath/statusKey: $(cat "$records/wp-a.json")" >&2; exit 1; }
# l. that record (no reportPath, like every older record) behaves exactly as before: a done agent
# without a busy match settles on the first read, no grace sleep.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply done)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$clean_text")"
run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 0 && "$(count_calls get)" -eq 1 && "$(count_calls read)" -eq 1 ]] \
  && printf '%s' "$out" | jq -e '.outcome == "settled" and .reason == "the agent is already done — evidence (report, worktree) still required, this proves nothing about the work"' >/dev/null \
  || { echo "a record without reportPath must settle as before, got $rc: $out $(calls_joined)" >&2; exit 1; }
assert_sleeps 0 "a wait on a record without reportPath"
put_record wp-a ".reportPath = \"$report_a\" | .statusKey = \"IMPLEMENTATION_STATUS\""
# g. done + busy + final report status -> settled at once, no poll, backgroundBusy gone.
printf '## Progress\nDone: 1\n\nIMPLEMENTATION_STATUS: READY_FOR_MERGE\n' >"$report_a"
put_record wp-a '.backgroundBusy = {at: "x", where: "wait", pattern: "p", outputFile: "o"}'
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply done)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$shell_text")"
run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.outcome == "settled" and .status == "done" and (.reason | test("IMPLEMENTATION_STATUS: READY_FOR_MERGE"))' >/dev/null \
  || { echo "done + busy + final report must settle naming the status line, got $rc: $out $err" >&2; exit 1; }
assert_sleeps 0 "a wait with a final report status"
jq -e 'has("backgroundBusy") | not' "$records/wp-a.json" >/dev/null \
  || { echo "a final report status must clear backgroundBusy: $(cat "$records/wp-a.json")" >&2; exit 1; }
# q. A missing report cannot delay the marker; a final report still wins over it.
rm -f "$report_a"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply done)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$lost_busy_text")"
export CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS=1000
run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 0 && "$(count_calls read)" -eq 1 ]] && printf '%s' "$out" | jq -e '.outcome == "settled" and .reasonCode == "delegate_lost"' >/dev/null \
  || { echo "marker with missing report must settle immediately: $out $err" >&2; exit 1; }
assert_sleeps 0 "marker with missing report"
printf 'IMPLEMENTATION_STATUS: READY_FOR_MERGE\n' >"$report_a"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply done)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$lost_busy_text")"
run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.outcome == "settled" and (has("reasonCode") | not) and (.reason | test("IMPLEMENTATION_STATUS: READY_FOR_MERGE"))' >/dev/null \
  || { echo "final report must win over marker: $out $err" >&2; exit 1; }
assert_sleeps 0 "final report before marker"
jq -e 'has("delegateLost") | not' "$records/wp-a.json" >/dev/null || { echo "final report must clear stale loss" >&2; exit 1; }
unset CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS
# h/i. done + busy + IN_PROGRESS or missing report -> working, the round is polled as before.
for state in pending missing; do
  if [[ $state == pending ]]; then printf '## Progress\nIMPLEMENTATION_STATUS: IN_PROGRESS\n' >"$report_a"; else rm -f "$report_a"; fi
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(get_reply done)"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$shell_text")"
  run_agent_clock wait 9 wp-a --timeout 1000
  [[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.outcome == "working" and .status == "done" and (.reason | test("detached shell"))' >/dev/null \
    || { echo "done + busy + $state report must stay working, got $rc: $out $err" >&2; exit 1; }
  [[ "$(count_calls read)" -eq 11 ]] || { echo "done + busy + $state report must poll the round: $(calls_joined)" >&2; exit 1; }
  assert_sleeps 10 "done + busy + $state report"
done
# j. done, not busy, no report: settled only after the whole grace (10 report re-reads of 100 ms),
# never on the first read; the grace reads only the report file, never Herdr.
rm -f "$report_a"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply done)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$clean_text")"
export CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS=1000
run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.outcome == "settled" and (.reason | test("no final report status after the grace of 1000 ms"))' >/dev/null \
  || { echo "done without busy and without report must settle only after the grace, got $rc: $out $err" >&2; exit 1; }
assert_sleeps 10 "the report grace of 1000 ms"
[[ "$(count_calls read)" -eq 1 && "$(count_calls get)" -eq 1 ]] \
  || { echo "the grace must re-read only the report file, never Herdr: $(calls_joined)" >&2; exit 1; }
# k. the report appears during the grace (on the 3rd sleep): settled in the same call. A test-local
# sleep in front of the clock shim writes the report, then delegates to the shim.
mkdir -p "$tmp/clock-report"
{
  printf '#!/usr/bin/env bash\n'
  printf 'n=$(( $(cat "%s" 2>/dev/null || echo 0) + 1 ))\n' "$tmp/clock-report/n"
  printf 'echo "$n" >"%s"\n' "$tmp/clock-report/n"
  printf 'if [[ $n -eq 3 ]]; then printf "IMPLEMENTATION_STATUS: READY_FOR_MERGE\\n" >"%s"; fi\n' "$report_a"
  printf 'exec bash "%s" "$@"\n' "$plugin_root/tests/fakes/clock/sleep"
} >"$tmp/clock-report/sleep"
chmod +x "$tmp/clock-report/sleep"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply done)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$clean_text")"
saved_report_path="$PATH"
: >"$clock_log"
report_clock_path="$tmp/clock-report"
if command -v cygpath >/dev/null 2>&1; then report_clock_path="$(cygpath -u "$report_clock_path")"; fi
PATH="$report_clock_path:$PATH"
export FAKE_SLEEP_LOG="$clock_log"
run_agent wait 9 wp-a --timeout 1000
PATH="$saved_report_path"
unset FAKE_SLEEP_LOG
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.outcome == "settled" and (.reason | test("report status found after 300 ms: IMPLEMENTATION_STATUS: READY_FOR_MERGE"))' >/dev/null \
  || { echo "a report that appears within the grace must settle in the same call, got $rc: $out $err" >&2; exit 1; }
assert_sleeps 3 "a report that appears on the third grace poll"
# m. the grace is a validated knob: 60001 is a usage error, 0 disables the grace.
rm -f "$report_a"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply done)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$clean_text")"
CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS=60001 run_agent wait 9 wp-a --timeout 1000
[[ $rc -eq 64 ]] || { echo "CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS=60001 must exit 64, got $rc: $err" >&2; exit 1; }
CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS=0 run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.outcome == "settled"' >/dev/null || { echo "a grace of 0 must settle at once: $out $err" >&2; exit 1; }
assert_sleeps 0 "a grace of 0"
unset CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS
# A final line from an earlier attempt is missing for this agent, including
# while a busy screen would otherwise keep the agent working.
export CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS=1000
started_at="$(record_field wp-a '.startedAt')"
for stale_status in BLOCKED READY_FOR_MERGE; do
  printf 'IMPLEMENTATION_STATUS: %s\n' "$stale_status" >"$report_a"
  touch -t 200001010000 "$report_a"
  stale_mtime_epoch="$(stat -c %Y -- "$report_a" 2>/dev/null)" || stale_mtime_epoch="$(stat -f %m "$report_a")"
  stale_mtime_iso="$(printf '%s' "$stale_mtime_epoch" | jq -R 'tonumber | todateiso8601' | tr -d '"\r')"
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(get_reply done)"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$clean_text")"
  run_agent_clock wait 9 wp-a --timeout 1000
  [[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e --arg mtime "$stale_mtime_iso" --arg started "$started_at" \
    '.outcome == "settled" and (.reason | contains("no final report status after the grace of 1000 ms") and contains("predates this agent") and contains("mtime " + $mtime + " < startedAt " + $started) and (contains("the report shows the final status line") | not))' >/dev/null \
    || { echo "stale $stale_status report must wait through grace: $rc $out $err" >&2; exit 1; }
  assert_sleeps 10 "a stale $stale_status report"
done
printf 'IMPLEMENTATION_STATUS: BLOCKED\n' >"$report_a"
touch -t 200001010000 "$report_a"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply done)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$shell_text")"
run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e --arg mtime "$stale_mtime_iso" --arg started "$started_at" \
  '.outcome == "working" and (.reason | contains("predates this agent") and contains("mtime " + $mtime + " < startedAt " + $started))' >/dev/null \
  || { echo "a stale final report with a busy screen must stay working: $rc $out $err" >&2; exit 1; }
printf 'IMPLEMENTATION_STATUS: READY_FOR_MERGE\n' >"$report_a"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply done)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$clean_text")"
run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e \
  '.outcome == "settled" and (.reason | contains("the report shows the final status line IMPLEMENTATION_STATUS: READY_FOR_MERGE") and (contains("predates") | not))' >/dev/null \
  || { echo "a freshly written final report must settle at once: $rc $out $err" >&2; exit 1; }
assert_sleeps 0 "a fresh final report"
put_record wp-a 'del(.startedAt)'
touch -t 200001010000 "$report_a"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply done)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$clean_text")"
run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.outcome == "settled" and (.reason | contains("the report shows the final status line IMPLEMENTATION_STATUS: READY_FOR_MERGE"))' >/dev/null \
  || { echo "an old record without startedAt must use the final report: $rc $out $err" >&2; exit 1; }
assert_sleeps 0 "a final report without startedAt"
put_record wp-a ".startedAt = \"$started_at\""
# A fresh start cannot inherit the preceding attempt's final report line.
printf 'MODE: package\nROLE: issue-implementer\nREPORT: %s\n' "$report_a" >"$records/wp-a.prompt.md"
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] || { echo "a second start with the same report path must succeed: $err" >&2; exit 1; }
touch -t 200001010000 "$report_a"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply done)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$clean_text")"
run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.outcome == "settled" and (.reason | contains("no final report status after the grace") and contains("predates this agent") and (contains("the report shows the final status line") | not))' >/dev/null \
  || { echo "a second start must ignore the first attempt's report: $rc $out $err" >&2; exit 1; }
assert_sleeps 10 "a second start with a predecessor report"
unset CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS
# Default and explicit wait round (issue #134): 120000 ms without the environment, the
# environment wins over the default, --timeout wins over the environment.
put_record wp-a 'del(.reportPath, .statusKey)'
for wait_case in "default|120000" "env|5000" "flag|7000"; do
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(get_reply working)"
  scenario 'agent wait iw9-wp-a *' 0 "$(get_reply idle)"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$clean_text")"
  case "${wait_case%%|*}" in
    default) run_agent wait 9 wp-a ;;
    env) CLAUDE_ISSUE_HERDR_WAIT_MS=5000 run_agent wait 9 wp-a ;;
    flag) CLAUDE_ISSUE_HERDR_WAIT_MS=5000 run_agent wait 9 wp-a --timeout 7000 ;;
  esac
  [[ $rc -eq 0 && "$(calls_joined)" == *"agent wait iw9-wp-a --timeout ${wait_case#*|}|"* ]] \
    || { echo "wait (${wait_case%%|*}) must call agent wait with --timeout ${wait_case#*|}, got $rc: $(calls_joined) $err" >&2; exit 1; }
done
# Wait round metrics: an absent summary stays absent, while an existing one
# counts each completed round without changing the caller-visible result.
summary="$repo/.claude/worktrees/workflow/issue-9/workflow-summary.json"
[[ ! -e "$summary" ]] || { echo "wait metric case needs an absent summary" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply working)"
scenario 'agent wait iw9-wp-a *' 0 "$(get_reply idle)"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$clean_text")"
run_agent wait 9 wp-a --timeout 1000
[[ $rc -eq 0 && -z "$err" && ! -e "$summary" ]] \
  || { echo "wait without a summary must keep its exit, stderr, and absent summary: $rc $err" >&2; exit 1; }
printf '%s' "$out" | jq -e '.outcome == "settled" and .status == "idle"' >/dev/null \
  || { echo "wait without a summary must keep its settled stdout: $out" >&2; exit 1; }
wait_no_summary_out="$out"
(cd "$repo" && bash "$plugin_root/scripts/workflow-summary.sh" start 9 AUTO) >/dev/null
for round in 1 2; do
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(get_reply working)"
  if [[ $round -eq 1 ]]; then wait_metric_status=idle; else wait_metric_status=blocked; fi
  scenario 'agent wait iw9-wp-a *' 0 "$(get_reply "$wait_metric_status")"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$clean_text")"
  run_agent wait 9 wp-a --timeout 1000
  if [[ $round -eq 1 ]]; then
    [[ $rc -eq 0 && -z "$err" && "$out" == "$wait_no_summary_out" ]] \
      || { echo "settled wait with a summary changed its result: $rc $err $out" >&2; exit 1; }
  else
    [[ $rc -eq 7 && -z "$err" ]] && printf '%s' "$out" | jq -e '.outcome == "blocked" and .status == "blocked"' >/dev/null \
      || { echo "blocked wait with a summary changed its result: $rc $err $out" >&2; exit 1; }
  fi
done
jq -e '.metrics.schema == 1 and .metrics.waitRounds == 2' "$summary" >/dev/null \
  || { echo "two wait rounds must increment metrics.waitRounds to 2" >&2; exit 1; }

# AC-2: Claude Code's visible countdown leaves the blocked prompt untouched.
auto_deny_pane='Bash command
 rm -f "$D"/*.md
Dangerous rm operation on possibly-empty variable path
⚠ Claude Code will automatically deny this request in 1:35, to avoid blocking progress on an unattended session
Do you want to proceed?
❯ 1. Yes
  2. No'
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply blocked)"
scenario 'agent read iw9-wp-a --source visible --lines 40' 0 "$(read_reply "$auto_deny_pane")"
run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 7 ]] && printf '%s' "$out" | jq -e '.outcome == "blocked" and .status == "blocked" and .reasonCode == "auto_deny_pending" and .autoDenySeconds == 95 and .reason == "Claude Code will auto-deny this prompt in 95 s; nothing was sent"' >/dev/null \
  || { echo "auto-deny wait result wrong: $rc $out $err" >&2; exit 1; }
[[ "$out$err" != *unknown_state* && "$(count_calls send-keys)" -eq 0 ]] \
  || { echo "auto-deny wait must not answer or report unknown_state: $out $err" >&2; exit 1; }
assert_sleeps 10 'blocked auto-deny countdown'
[[ "$(count_calls read)" -eq 11 && "$(calls_joined)" == *'agent read iw9-wp-a --source visible --lines 40|'* ]] \
  || { echo "auto-deny wait must poll the visible agent pane: $(calls_joined)" >&2; exit 1; }

# The second status read changes the scenario, exercising working and settled exits.
for next_status in working idle done; do
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(get_reply blocked)"
  scenario 'agent read iw9-wp-a --source visible --lines 40' 0 "$(read_reply "$auto_deny_pane")"
  { printf 'agent get iw9-wp-a\t0\t%s\t\n' "$(get_reply "$next_status")"
    printf 'agent read iw9-wp-a *\t0\t%s\t\n' "$(read_reply "$clean_text")"
    printf 'agent wait iw9-wp-a *\t0\t%s\t\n' "$(get_reply done)"
  } >"$fake_dir/scenario.after"
  cat >"$fake_dir/on-call" <<'HOOK'
#!/usr/bin/env bash
[[ "$1 $2" == 'agent get' ]] || exit 0
n="$(jq -sj '[.[] | select(.[0] == "agent" and .[1] == "get")] | length' "$HERDR_FAKE_DIR/calls.jsonl" | tr -d '\r')"
if [[ $n -eq 2 ]]; then cp "$HERDR_FAKE_DIR/scenario.after" "$HERDR_FAKE_DIR/scenario"; fi
HOOK
  chmod +x "$fake_dir/on-call"
  run_agent_clock wait 9 wp-a --timeout 1000
  rm -f "$fake_dir/on-call" "$fake_dir/scenario.after"
  [[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.outcome == "settled" and .status == "done" or .outcome == "settled" and .status == "idle"' >/dev/null \
    || { echo "auto-deny switch to $next_status failed: $rc $out $err" >&2; exit 1; }
  [[ "$(count_calls send-keys)" -eq 0 ]] || { echo "auto-deny switch sent keys" >&2; exit 1; }
done

# AC-5: an ordinary dialog and an unreadable pane retain the original JSON.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply blocked)"
scenario 'agent read iw9-wp-a --source visible --lines 40' 0 "$(read_reply 'Do you want to proceed?')"
run_agent_clock wait 9 wp-a --timeout 1000
blocked_without_countdown="$out"
[[ $rc -eq 7 ]] && printf '%s' "$out" | jq -e '.outcome == "blocked" and .status == "blocked" and (has("reasonCode") | not)' >/dev/null \
  || { echo "ordinary blocked dialog changed: $rc $out $err" >&2; exit 1; }
assert_sleeps 0 'blocked without countdown'
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(get_reply blocked)"
scenario 'agent read iw9-wp-a --source visible --lines 40' 1 '' '{"error":{"code":"pane_unavailable","message":"read failed"}}\n'
run_agent_clock wait 9 wp-a --timeout 1000
[[ $rc -eq 7 && "$out" == "$blocked_without_countdown" && "$(count_calls send-keys)" -eq 0 ]] \
  || { echo "failed pane read changed blocked JSON: $rc $out $err" >&2; exit 1; }
assert_sleeps 0 'failed blocked pane read'

# AC-4: even a broad safe policy cannot resume a protected prompt.
stub="$tmp/broad-policy"
mkdir -p "$stub/bin"
cat >"$stub/bin/profiles.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' '{"kind":"claude","decision":"continue","keys":["enter"],"safe":".*"}'
STUB
for policy in broad absent; do
  reset_fake
  if [[ $policy == broad ]]; then
    scenario 'plugin list --json' 0 "$(jq -cn --arg r "$stub" '{type:"plugin_list",plugins:[{plugin_id:"issue-workflow.profiles",enabled:true,plugin_root:$r}]}' | tr -d '\r')\n"
    scenario 'plugin config-dir issue-workflow.profiles' 0 "$profiles_dir\n"
  else
    scenario_profiles
  fi
  scenario 'agent get iw9-wp-a' 0 "$(get_reply blocked)"
  scenario 'agent read iw9-wp-a --source visible --lines 200' 0 "$(read_reply "$auto_deny_pane")"
  run_agent resume 9 wp-a
  [[ $rc -eq 7 && "$(count_calls send-keys)" -eq 0 ]] || { echo "resume with $policy policy sent keys or returned $rc: $out $err" >&2; exit 1; }
  if [[ $policy == broad ]]; then [[ "$err" == *protected_state* ]] || { echo "broad policy missed protected_state: $err" >&2; exit 1; }; fi
done
unset CLAUDE_ISSUE_HERDR_BUSY_POLL_MS
[[ ":$PATH:" != *":$plugin_root/tests/fakes/clock:"* && -z "${FAKE_SLEEP_LOG:-}" ]] \
  || { echo "the fake clock must not leak out of the busy-poll block: PATH=$PATH" >&2; exit 1; }

# Session scoping reaches Herdr through the boundary on every call.
live_context
put_record wp-a '.agentName = "iw9-wp-a" | .agentPaneId = "pane-a"'
reset_fake
scenario '--session iw-t agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_SESSION=iw-t bash "$agent_sh" resolve 9 wp-a) >/dev/null 2>"$tmp/err"; rc=$?
set -e
[[ $rc -eq 0 && "$(call_n 1)" == '["--session","iw-t","agent","get","iw9-wp-a"]' ]] || { echo "session must reach Herdr: rc=$rc $(call_n 1) $(cat "$tmp/err")" >&2; exit 1; }

# Contracts: outside `cmd_answer` (the user-decision path pinned by tests/test-herdr-answer.sh) the
# agent script never sends keys or raw text, never runs git worktree/branch commands or the Herdr
# binary directly, and the skill runs its implementers on Herdr (ISSUE-009). Prompting and
# observing are covered by tests/test-herdr-prompt.sh.
# Captured once, grepped from variables: a live pipeline into `grep -q` gets EPIPE under pipefail.
outside="$(awk '/^cmd_answer\(\)/ {skip=1} skip && /^}/ {skip=0; next} !skip' "$agent_sh" | grep -v '^[[:space:]]*#')"
agent_code="$(grep -v '^[[:space:]]*#' "$agent_sh")"
if grep -Eq 'send-keys|send-text|pane run|pane write' <<<"$outside"; then
  echo "herdr-agent.sh must never send keys or raw text outside cmd_answer" >&2; exit 1
fi
[[ "$(calls_joined)" != *"send-keys"* ]] || { echo "start/resolve must never send keys" >&2; exit 1; }
[[ "$(calls_joined)" != *"agent prompt"* && "$(calls_joined)" != *"agent wait"* ]] || { echo "start/resolve must never prompt or wait" >&2; exit 1; }
if grep -Eq 'git worktree|branch -D|git switch|git checkout|git reset|git clean' "$agent_sh"; then
  echo "herdr-agent.sh must never touch git worktrees or branches" >&2; exit 1
fi
if grep -Eq '\.herdr/|packages/standalone|AppData|CLAUDE_ISSUE_HERDR_BIN|\$CLAUDE_ISSUE_HERDR_SESSION|command -v herdr' <<<"$agent_code"; then
  echo "herdr-agent.sh must reach Herdr only through herdr.sh" >&2; exit 1
fi
grep -Fq 'herdr.sh' "$agent_sh" || { echo "herdr-agent.sh must use scripts/herdr.sh" >&2; exit 1; }
grep -Fq 'herdr-context.sh' "$agent_sh" || { echo "herdr-agent.sh must resolve contexts through scripts/herdr-context.sh" >&2; exit 1; }
grep -Fq 'issue-workflow:$role' "$agent_sh" || { echo "herdr-agent.sh must load the role's own agent definition through the claude adapter (ISSUE-016)" >&2; exit 1; }
# The role ids come from scripts/roles.sh; the script maps no role to a provider, model or mode (ISSUE-013).
grep -Fq 'roles.sh' "$agent_sh" || { echo "herdr-agent.sh must take its role ids from scripts/roles.sh (ISSUE-013)" >&2; exit 1; }
grep -Fq 'require_role' "$agent_sh" || { echo "herdr-agent.sh must validate the role with require_role (ISSUE-013)" >&2; exit 1; }
if grep -Eiq '(^|[^a-z])(haiku|sonnet|opus|gpt-[0-9]|gemini)([^a-z]|$)' <<<"$agent_code"; then
  echo "herdr-agent.sh must not name a provider or model (ISSUE-013)" >&2; exit 1
fi
# The start path is provider-neutral (ISSUE-020): cmd_start resolves the runtime through the profile,
# refuses the removed kind override and has exactly one adapter branch, which delegates the only
# runtime flags this plugin composes to the single function claude_adapter_argv. The literal argv line
# that ISSUE-012 froze inside cmd_start is gone on purpose - it described the old coupling.
start_body="$(awk '/^cmd_start\(\)/ {inside=1; next} inside && /^}/ {inside=0} inside' "$agent_sh" | grep -v '^[[:space:]]*#')"
[[ -n "$start_body" ]] || { echo "herdr-agent.sh must define cmd_start" >&2; exit 1; }
grep -Fq 'profile resolve' <<<"$start_body" || { echo "cmd_start must resolve the role's runtime through herdr.sh profile resolve (ISSUE-014)" >&2; exit 1; }
grep -Fq 'kind_override_removed' <<<"$start_body" || { echo "cmd_start must refuse CLAUDE_ISSUE_HERDR_AGENT_KIND with kind_override_removed instead of ignoring it (ISSUE-014)" >&2; exit 1; }
if grep -Eq '\$\{CLAUDE_ISSUE_HERDR_AGENT_KIND:' <<<"$agent_code"; then
  echo "herdr-agent.sh must not read CLAUDE_ISSUE_HERDR_AGENT_KIND as a value any more (ISSUE-014)" >&2; exit 1
fi
if grep -Fq ':-claude' <<<"$agent_code"; then
  echo "herdr-agent.sh must not default the agent kind to claude; the kind comes from the profile (ISSUE-014)" >&2; exit 1
fi
grep -Fq 'claude_adapter_argv "$role"' <<<"$start_body" || { echo "cmd_start must take the adapter argv from claude_adapter_argv (ISSUE-020)" >&2; exit 1; }
if grep -Eq -- '(--agent|--permission-mode|--plugin-dir)' <<<"$start_body"; then
  echo "cmd_start must not compose a runtime flag itself any more; claude_adapter_argv does (ISSUE-020)" >&2; exit 1
fi
adapter_body="$(awk '/^claude_adapter_argv\(\)/ {inside=1; next} inside && /^}/ {inside=0} inside' "$agent_sh" | grep -v '^[[:space:]]*#')"
[[ -n "$adapter_body" ]] || { echo "herdr-agent.sh must define claude_adapter_argv (ISSUE-020)" >&2; exit 1; }
grep -Fq -- '--agent' <<<"$adapter_body" && grep -Fq 'issue-workflow:$role' <<<"$adapter_body" || { echo "claude_adapter_argv must load the role's adapter through --agent (ISSUE-020)" >&2; exit 1; }
grep -Fq -- '--permission-mode "${CLAUDE_ISSUE_HERDR_PERMISSION_MODE:-acceptEdits}"' <<<"$adapter_body" || { echo "claude_adapter_argv must take the permission mode from CLAUDE_ISSUE_HERDR_PERMISSION_MODE, default acceptEdits (ISSUE-020)" >&2; exit 1; }
grep -Fq -- '--plugin-dir "$CLAUDE_PLUGIN_ROOT"' <<<"$adapter_body" || { echo "claude_adapter_argv must pass the plugin root through --plugin-dir (ISSUE-020)" >&2; exit 1; }
# ... and it is the ONLY place in the script that names a runtime flag (comments aside).
outside_adapter="$(awk '/^claude_adapter_argv\(\)/ {skip=1} skip && /^}/ {skip=0; next} !skip' "$agent_sh" | grep -v '^[[:space:]]*#')"
if grep -Eq -- '(--agent|--permission-mode|--plugin-dir)' <<<"$outside_adapter"; then
  echo "no code outside claude_adapter_argv may compose a runtime flag (ISSUE-020)" >&2
  grep -En -- '(--agent|--permission-mode|--plugin-dir)' <<<"$outside_adapter" >&2
  exit 1
fi
[[ "$(grep -c 'if \[\[ "$kind" == "claude" \]\]' <<<"$start_body" || true)" -eq 1 ]] || { echo "cmd_start must have exactly one claude kind branch (the adapter, not a default kind)" >&2; exit 1; }
[[ "$(grep -c '"claude"' <<<"$agent_code" || true)" -eq 1 ]] || { echo "herdr-agent.sh must compare the resolved kind against \"claude\" in cmd_start only" >&2; exit 1; }
# Neither the agent script nor the boundary may name a provider, a model, an execution mode or a
# concrete agent kind other than the claude adapter branch (ISSUE-014).
herdr_code="$(grep -v '^[[:space:]]*#' "$plugin_root/scripts/herdr.sh")"
if grep -Eiq '(^|[^a-z])(haiku|sonnet|opus|gpt-[0-9]|gemini|codex)([^a-z]|$)' <<<"$agent_code"; then
  echo "herdr-agent.sh must not name a provider, a model or a foreign agent kind (ISSUE-014)" >&2; exit 1
fi
if grep -Eiq '(^|[^a-z])(haiku|sonnet|opus|gpt-[0-9]|gemini|codex)([^a-z]|$)' <<<"$herdr_code"; then
  echo "herdr.sh must not name a provider, a model or a foreign agent kind (ISSUE-014)" >&2; exit 1
fi
# ISSUE-023 B2: the record carries the `commit` key of the profile actually started, top-level and
# in .profile; absent means self, and a --fallback start carries the fallback profile's value.
write_profiles '[profile issue-implementer]' 'kind   = claude' 'commit = orchestrator'
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] || { echo "a start with commit = orchestrator must succeed: $err" >&2; exit 1; }
jq -e '.commit == "orchestrator" and .profile.commit == "orchestrator"' "$records/wp-a.json" >/dev/null \
  || { echo "the record must carry commit = orchestrator: $(cat "$records/wp-a.json")" >&2; exit 1; }
write_profiles '[profile issue-implementer]' 'kind     = claude' 'fallback = implementer-fallback' \
  '' '[profile implementer-fallback]' 'kind   = claude' 'commit = orchestrator'
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer --fallback
[[ $rc -eq 0 && "$(record_field wp-a .commit)" == orchestrator ]] \
  || { echo "a --fallback start must record the fallback profile's commit, got $rc: $(cat "$records/wp-a.json")" >&2; exit 1; }
claude_profiles
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] || { echo "a start without a commit key must succeed: $err" >&2; exit 1; }
jq -e '.commit == "self" and .profile.commit == "self"' "$records/wp-a.json" >/dev/null \
  || { echo "a profile without a commit key must be recorded as commit self: $(cat "$records/wp-a.json")" >&2; exit 1; }
jq -e '.delegate == null and .profile.delegate == null' "$records/wp-a.json" >/dev/null \
  || { echo "a profile without delegate keys must be recorded as delegate null: $(cat "$records/wp-a.json")" >&2; exit 1; }
# ISSUE-024 A: the record carries the resolved delegate of the profile actually started, top-level
# and in .profile, exactly as the resolver split it; a --fallback start carries the fallback's own.
write_profiles '[profile issue-implementer]' 'kind           = claude' 'delegate_agent = helper-agent' \
  'delegate_mode  = background' "delegate_args  = --x \"a b\" 'c d' \$HOME"
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] || { echo "a start with a delegate must succeed: $err" >&2; exit 1; }
want_delegate='{"agent":"helper-agent","mode":"background","args":["--x","a b","c d","$HOME"]}'
jq -e --argjson want "$want_delegate" '.delegate == $want and .profile.delegate == $want' "$records/wp-a.json" >/dev/null \
  || { echo "the record must carry the resolved delegate: $(cat "$records/wp-a.json")" >&2; exit 1; }
write_profiles '[profile issue-implementer]' 'kind           = claude' 'delegate_agent = primary-agent' \
  'delegate_mode  = background' 'fallback       = implementer-fallback' \
  '' '[profile implementer-fallback]' 'kind           = claude' 'delegate_agent = fallback-agent' 'delegate_mode  = foreground'
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer --fallback
jq -e '.delegate == {agent: "fallback-agent", mode: "foreground", args: []} and .profile.delegate == .delegate' "$records/wp-a.json" >/dev/null \
  || { echo "a --fallback start must record the fallback profile's delegate, got $rc: $(cat "$records/wp-a.json")" >&2; exit 1; }
# A delegate on a non-claude profile is invalid_profile at the resolver: the start fails before
# any `agent start`.
write_profiles '[profile issue-implementer]' 'kind           = codex' 'delegate_agent = helper-agent' 'delegate_mode  = background'
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 4 && "$err" == *"invalid_profile"* && -z "$(start_call)" ]] \
  || { echo "a delegate on a codex profile must exit 4 invalid_profile before agent start, got $rc: $err $(start_call)" >&2; exit 1; }
# The blocks below observe a started agent: start one again on the plain claude profiles.
claude_profiles
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "$started_a\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 ]] || { echo "a start on the plain claude profiles must succeed again: $err" >&2; exit 1; }
# ISSUE-023 A3: a blocked agent shows its dialog on the visible screen; Herdr refuses the scrollback
# read of a non-idle agent (agent_not_idle), so observe reads --source visible and reports the dialog.
reset_fake
dialog_text="$(printf 'Edit file a.txt?\nDo you want to make this edit?\n 1. Yes\n 2. No\n')"
scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a blocked)}\n"
scenario 'agent read iw9-wp-a --source recent-unwrapped *' 1 '' '{"id":"r","error":{"code":"agent_not_idle","message":"agent is not idle"}}\n'
scenario 'agent read iw9-wp-a --source visible *' 0 "$(read_reply "$dialog_text")"
run_agent observe 9 wp-a
[[ $rc -eq 7 ]] || { echo "observe of a blocked agent must exit 7, got $rc: $err $out" >&2; exit 1; }
printf '%s' "$out" | jq -e '.outcome == "blocked" and .status == "blocked" and (.tail | contains("Do you want to make this edit?"))' >/dev/null \
  || { echo "observe of a blocked agent must report the visible dialog in tail: $out" >&2; exit 1; }
[[ "$(calls_joined)" == *"agent read iw9-wp-a --source visible"* && "$(calls_joined)" != *"--source recent-unwrapped"* ]] \
  || { echo "observe of a blocked agent must read --source visible only: $(calls_joined)" >&2; exit 1; }
# A non-blocked agent keeps the scrollback read.
reset_fake
scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
scenario 'agent read iw9-wp-a *' 0 "$(read_reply "$busy_text")"
run_agent observe 9 wp-a
[[ $rc -eq 0 && "$(calls_joined)" == *"--source recent-unwrapped"* && "$(calls_joined)" != *"--source visible"* ]] \
  || { echo "observe of an idle agent must keep --source recent-unwrapped, got $rc: $(calls_joined)" >&2; exit 1; }
# ISSUE-086: after `answer` sent its key the agent is working again, and Herdr refuses the scrollback
# read of a non-idle agent (agent_not_idle). The keys were delivered, so answer must not end with 1:
# it re-reads --source visible, or maps agent_not_idle to working, and records statusAfter.
write_profiles '[profile issue-implementer]' 'kind = claude' '' '[dialog claude]' 'approve = enter' 'reject = esc' 'cancel = esc'
# answer_case <status after the key> <after-scenario lines...>: a blocked agent (or the status in
# $answer_status_before) showing the dialog,
# one approve, then the fake swaps to the after-scenario on the send-keys call (on-call hook).
answer_case() {
  local after_status="$1" line
  shift
  reset_fake
  scenario_profiles
  scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a "${answer_status_before:-blocked}")}\n"
  scenario 'agent read iw9-wp-a --source recent-unwrapped *' 1 '' '{"id":"r","error":{"code":"agent_not_idle","message":"agent is not idle"}}\n'
  scenario 'agent read iw9-wp-a --source visible *' 0 "$(read_reply "$dialog_text")"
  {
    printf 'agent send-keys *\t0\t{"type":"ok"}\\n\t\n'
    printf 'agent get iw9-wp-a\t0\t%s\t\n' "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a "$after_status")}\n"
    for line in "$@"; do printf '%s\n' "$line"; done
    printf 'plugin list --json\t0\t%s\t\n' "$(jq -cn --arg r "$profiles_plugin_root" '{type: "plugin_list", plugins: [{plugin_id: "issue-workflow.profiles", name: "issue-workflow profiles", version: "0.1.0", enabled: true, plugin_root: $r}]}' | tr -d '\r')\n"
    printf 'plugin config-dir issue-workflow.profiles\t0\t%s\t\n' "$profiles_dir\n"
  } >"$fake_dir/scenario.after"
  cat >"$fake_dir/on-call" <<'HOOK'
#!/usr/bin/env bash
[[ "$1 $2" == "agent send-keys" && -f "$HERDR_FAKE_DIR/scenario.after" ]] || exit 0
mv "$HERDR_FAKE_DIR/scenario.after" "$HERDR_FAKE_DIR/scenario"
HOOK
  chmod +x "$fake_dir/on-call"
  put_record wp-a 'del(.lastAnswer) | .agentStatus = "blocked"'
  CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS=0 run_agent answer 9 wp-a --decision approve --expect 'Do you want to make this edit?'
  rm -f "$fake_dir/on-call" "$fake_dir/scenario.after"
}
not_idle_line="$(printf 'agent read iw9-wp-a --source recent-unwrapped *\t1\t\t{"id":"r","error":{"code":"agent_not_idle","message":"agent is not idle"}}\\n')"
# (a) working after the key: Herdr refuses recent-unwrapped; the visible re-read succeeds.
answer_case working "$not_idle_line" "$(printf 'agent read iw9-wp-a --source visible *\t0\t%s\t' "$(read_reply 'Running...')")"
[[ $rc -eq 0 ]] || { echo "answer whose re-read sees a working agent must exit 0, got $rc: $err $out" >&2; exit 1; }
printf '%s' "$out" | jq -e '.answered == true and .statusAfter == "working" and .stillInteractive == false' >/dev/null \
  || { echo "answer of a working agent must report answered/working: $out" >&2; exit 1; }
jq -e '.lastAnswer.statusAfter == "working" and .agentStatus == "working"' "$records/wp-a.json" >/dev/null \
  || { echo "answer must record lastAnswer.statusAfter/agentStatus working: $(cat "$records/wp-a.json")" >&2; exit 1; }
[[ "$(count_calls send-keys)" -eq 1 ]] || { echo "answer must send exactly one key: $(calls_joined)" >&2; exit 1; }
# (b) the race: `agent get` still says idle, but the read is refused with agent_not_idle.
answer_case idle "$not_idle_line"
[[ $rc -eq 0 ]] || { echo "answer whose re-read is refused with agent_not_idle must exit 0, got $rc: $err $out" >&2; exit 1; }
printf '%s' "$out" | jq -e '.answered == true and .statusAfter == "working" and .reread == "agent_not_idle" and .stillInteractive == false' >/dev/null \
  || { echo "agent_not_idle after the key must be reported as working: $out" >&2; exit 1; }
jq -e '.lastAnswer.statusAfter == "working" and .agentStatus == "working"' "$records/wp-a.json" >/dev/null \
  || { echo "agent_not_idle after the key must record working: $(cat "$records/wp-a.json")" >&2; exit 1; }
# (c) still blocked after the key: the dialog is read from visible and answer keeps exit 7.
answer_case blocked "$not_idle_line" "$(printf 'agent read iw9-wp-a --source visible *\t0\t%s\t' "$(read_reply "$dialog_text")")"
[[ $rc -eq 7 ]] || { echo "answer of a still blocked agent must keep exit 7, got $rc: $err $out" >&2; exit 1; }
printf '%s' "$out" | jq -e '.answered == true and .statusAfter == "blocked" and .stillInteractive == true' >/dev/null \
  || { echo "a still blocked agent must be reported blocked and interactive: $out" >&2; exit 1; }
# ISSUE-088: before the keys, Herdr refuses the scrollback read of a working agent (agent_not_idle).
# answer must not end with 1: the pre-send read uses --source visible unless the agent is idle/done,
# and a refused pre-send read is refused as 5 not_interactive — nothing was sent.
# (d) working, not at a dialog: the visible screen shows no dialog. Since issue #134 the expected
# dialog being gone while the agent works again is answered_in_pane: exit 0, nothing sent.
reset_fake
scenario_profiles
scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a working)}\n"
scenario 'agent read iw9-wp-a --source recent-unwrapped *' 1 '' '{"id":"r","error":{"code":"agent_not_idle","message":"agent is not idle"}}\n'
scenario 'agent read iw9-wp-a --source visible *' 0 "$(read_reply 'Running...')"
scenario 'agent send-keys *' 0 '{"type":"ok"}\n'
put_record wp-a 'del(.lastAnswer) | .agentStatus = "blocked"'
CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS=0 run_agent answer 9 wp-a --decision approve --expect 'Do you want to make this edit?'
[[ $rc -eq 0 && "$err" == *"nothing was sent"* ]] || { echo "answer of a working agent without a dialog must exit 0 answered_in_pane and say nothing was sent, got $rc: $err $out" >&2; exit 1; }
printf '%s' "$out" | jq -e '.answered == false and .status == "working" and .reason == "answered_in_pane"' >/dev/null \
  || { echo "answer of a working agent must report answered false/working: $out" >&2; exit 1; }
[[ "$(count_calls send-keys)" -eq 0 ]] || { echo "answer of a working agent must send no key: $(calls_joined)" >&2; exit 1; }
[[ "$(calls_joined)" != *"--source recent-unwrapped"* ]] || { echo "the pre-send read of a working agent must use --source visible: $(calls_joined)" >&2; exit 1; }
# (e) working while the dialog is on the visible screen: read from visible, one key, exit 0.
answer_status_before=working answer_case working "$not_idle_line" "$(printf 'agent read iw9-wp-a --source visible *\t0\t%s\t' "$(read_reply 'Running...')")"
[[ $rc -eq 0 ]] || { echo "answer of a working agent showing the dialog must exit 0, got $rc: $err $out" >&2; exit 1; }
printf '%s' "$out" | jq -e '.answered == true and .statusBefore == "working"' >/dev/null \
  || { echo "answer of a working agent showing the dialog must report answered/statusBefore working: $out" >&2; exit 1; }
[[ "$(count_calls send-keys)" -eq 1 ]] || { echo "answer of a working agent showing the dialog must send exactly one key: $(calls_joined)" >&2; exit 1; }
[[ "$(calls_joined)" == *"agent read iw9-wp-a --source visible"* && "$(calls_joined)" != *"--source recent-unwrapped"* ]] \
  || { echo "answer of a working agent must read --source visible before and after the key: $(calls_joined)" >&2; exit 1; }
# (f) the race: `agent get` says idle, but every read is refused with agent_not_idle.
reset_fake
scenario_profiles
scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-a idle)}\n"
scenario 'agent read iw9-wp-a *' 1 '' '{"id":"r","error":{"code":"agent_not_idle","message":"agent is not idle"}}\n'
scenario 'agent send-keys *' 0 '{"type":"ok"}\n'
put_record wp-a 'del(.lastAnswer) | .agentStatus = "idle"'
CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS=0 run_agent answer 9 wp-a --decision approve --expect 'Do you want to make this edit?'
[[ $rc -eq 5 && "$err" == *"not_interactive"* && "$err" == *"nothing was sent"* ]] \
  || { echo "a pre-send read refused with agent_not_idle must exit 5 not_interactive, got $rc: $err $out" >&2; exit 1; }
printf '%s' "$out" | jq -e '.answered == false and .reason == "not_interactive" and .status == "working" and .herdrError == "agent_not_idle"' >/dev/null \
  || { echo "a refused pre-send read must report not_interactive/working: $out" >&2; exit 1; }
[[ "$(count_calls send-keys)" -eq 0 ]] || { echo "a refused pre-send read must send no key: $(calls_joined)" >&2; exit 1; }
jq -e '.agentStatus == "working" and (has("lastAnswer") | not)' "$records/wp-a.json" >/dev/null \
  || { echo "a refused pre-send read must record working and no lastAnswer: $(cat "$records/wp-a.json")" >&2; exit 1; }
# Pins: cmd_answer reads through answer_read_source, never pane_source; header and skill name the case.
answer_body="$(awk '/^cmd_answer\(\)/ {inside=1; next} inside && /^}/ {inside=0} inside' "$agent_sh" | grep -v '^[[:space:]]*#')"
if grep -Fq 'pane_source' <<<"$answer_body"; then
  echo "cmd_answer must read through answer_read_source, not pane_source (ISSUE-088)" >&2; exit 1
fi
grep -Fq 'A pre-send read Herdr refuses with agent_not_idle' "$agent_sh" \
  || { echo "the header of herdr-agent.sh must name the pre-send agent_not_idle refusal (ISSUE-088)" >&2; exit 1; }
# The develop-issue corpus: SKILL.md with its triggered references inlined (issue 110).
. "$plugin_root/tests/lib/skill-corpus.sh"
develop_skill_corpus="$(skill_corpus "$plugin_root/skills/develop-issue")"
grep -Fq 'exit 5 `not_interactive` also covers a pre-send read Herdr refused with `agent_not_idle`' <<<"$develop_skill_corpus" \
  || { echo "step 4c of skills/develop-issue/SKILL.md must name the pre-send agent_not_idle refusal (ISSUE-088)" >&2; exit 1; }
grep -Fq 'nothing was sent — `observe`, then ask the user again' <<<"$develop_skill_corpus" \
  || { echo "step 4c must say: nothing was sent — observe, then ask the user again (ISSUE-088)" >&2; exit 1; }
claude_profiles
# ISSUE-018: no provider, model or execution-mode literal anywhere in the script, and no bypass of a
# runtime's permission or hook-trust check — the gates are confirmed, never worked around.
for pinned in "$agent_sh" "$plugin_root/scripts/herdr.sh"; do
  if grep -Eiq '(^|[^a-z])astra([^a-z]|$)|--background|mode[[:space:]]*[:=][[:space:]]*background' "$pinned"; then
    echo "$pinned must not name a provider model or an execution mode; both come from the profile (ISSUE-018)" >&2; exit 1
  fi
  if grep -Fiq 'dangerously' "$pinned"; then
    echo "$pinned must never pass a permission or hook-trust bypass to a runtime (ISSUE-018)" >&2; exit 1
  fi
done
grep -Fq 'profile:hooks' <<<"$start_body" || { echo "cmd_start must record profile:hooks when the profile asserts gates = hooks (ISSUE-018)" >&2; exit 1; }
grep -Fq 'gates_unenforceable' <<<"$start_body" || { echo "cmd_start must keep the deterministic gates_unenforceable refusal (ISSUE-018)" >&2; exit 1; }
grep -Fq 'herdr-agent.sh" start <number> <ctx>' <<<"$develop_skill_corpus" || { echo "skills/develop-issue/SKILL.md must start its implementers on Herdr (ISSUE-009)" >&2; exit 1; }
if grep -Eq 'Delegate to `issue-implementer`|Start all `issue-implementer`' <<<"$develop_skill_corpus"; then
  echo "skills/develop-issue/SKILL.md must not run implementers as subagents after the cutover (ISSUE-009)" >&2; exit 1
fi

echo "herdr agent checks passed"
