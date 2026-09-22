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
cd "$plugin_root"
agent_sh="$plugin_root/scripts/herdr-agent.sh"
ctx_sh="$plugin_root/scripts/herdr-context.sh"
wp_sh="$plugin_root/scripts/work-packages.sh"
fake="$plugin_root/tests/fakes/herdr"

jq --version >/dev/null 2>&1 || { echo "jq is required to run this test" >&2; exit 1; }
[[ -x "$agent_sh" ]] || { echo "scripts/herdr-agent.sh must exist and be executable" >&2; exit 1; }
[[ -x "$fake" ]] || { echo "tests/fakes/herdr must exist and be executable" >&2; exit 1; }
bash -n "$agent_sh"

tmp="$(mktemp -d "${TMPDIR:-$plugin_root}/claude-herdr-agent-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
fake_dir="$tmp/fake"
mkdir -p "$fake_dir"
export HERDR_FAKE_DIR="$fake_dir"
export CLAUDE_ISSUE_HERDR_BIN="$fake"
unset CLAUDE_ISSUE_HERDR_SESSION CLAUDE_ISSUE_HERDR_AGENT_KIND CLAUDE_ISSUE_HERDR_PERMISSION_MODE \
  CLAUDE_ISSUE_HERDR_START_TIMEOUT_MS CLAUDE_PLUGIN_ROOT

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
records="$repo/.claude/workflow/issue-9/herdr"

scenario() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$fake_dir/scenario"; }
reset_fake() { rm -f "$fake_dir/scenario" "$fake_dir/calls.jsonl"; }
# run_agent <args...>: herdr-agent.sh from the main working tree; stdout in $out, stderr in $err, status in $rc.
run_agent() {
  set +e
  (cd "$repo" && bash "$agent_sh" "$@") >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(cat "$tmp/out")"
  err="$(cat "$tmp/err")"
}
ncalls() { if [[ -f "$fake_dir/calls.jsonl" ]]; then wc -l <"$fake_dir/calls.jsonl" | tr -d ' '; else echo 0; fi; }
call_n() { sed -n "${1}p" "$fake_dir/calls.jsonl"; }
# calls_joined: one line per call, argv joined with spaces, lines separated by `|`.
calls_joined() { if [[ -f "$fake_dir/calls.jsonl" ]]; then jq -r 'join(" ")' "$fake_dir/calls.jsonl" | tr -d '\r' | tr '\n' '|'; fi; }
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
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 2 && "$err" == *"not live"* && "$(ncalls)" -eq 0 ]] || { echo "start without a context record must exit 2 without Herdr calls, got $rc: $err" >&2; exit 1; }

# Stale context: 5, nothing started.
reset_fake
scenario 'worktree open *' 0 "$opened_a\n"
(cd "$repo" && bash "$ctx_sh" open 9 wp-a >/dev/null)
reset_fake
scenario 'workspace get ws-a' 1 '' "$not_found\n"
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
  start_call | jq -e --arg role "$known_role" '. == ["agent","start","iw9-wp-a","--kind","claude","--pane","pane-a","--timeout","60000","--","--agent",("issue-workflow:" + $role),"--permission-mode","acceptEdits"]' >/dev/null \
    || { echo "the claude adapter of $known_role must load its own agent definition: $(start_call)" >&2; exit 1; }
  gates_json="$(bash "$plugin_root/scripts/roles.sh" gates "$known_role" | jq -Rsc 'split("\n") | map(select(length > 0))')"
  jq -e --arg role "$known_role" --argjson gates "$gates_json" \
    '.role == $role and .adapter == "claude-agent" and .gates == $gates' "$records/wp-a.json" >/dev/null \
    || { echo "the record of $known_role must carry its adapter and gates: $(cat "$records/wp-a.json")" >&2; exit 1; }
done < <(bash "$plugin_root/scripts/roles.sh" list)
# A kind without an adapter passes a gate-free role through unchanged (ISSUE-016).
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "${started_a//claude/codex}\n"
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_AGENT_KIND=codex bash "$agent_sh" start 9 wp-a --role acceptance-verifier -- --full-auto) >/dev/null 2>"$tmp/err"; rc=$?
set -e
[[ $rc -eq 0 ]] || { echo "another kind must start a gate-free role: $(cat "$tmp/err")" >&2; exit 1; }
start_call | jq -e '. == ["agent","start","iw9-wp-a","--kind","codex","--pane","pane-a","--timeout","60000","--","--full-auto"]' >/dev/null \
  || { echo "the role must not change the pass-through argv of another kind: $(start_call)" >&2; exit 1; }
jq -e '.role == "acceptance-verifier" and .agentKind == "codex" and .adapter == "none" and .gates == []' "$records/wp-a.json" >/dev/null \
  || { echo "role, kind, adapter and gates must be separate record fields: $(cat "$records/wp-a.json")" >&2; exit 1; }
# A gated role on a kind without an adapter is refused before any Herdr call and before any record write.
for gated_role in issue-implementer issue-planner; do
  reset_fake
  scenario 'workspace get ws-a' 0 "$info_a\n"
  set +e
  (cd "$repo" && CLAUDE_ISSUE_HERDR_AGENT_KIND=codex bash "$agent_sh" start 9 wp-a --role "$gated_role") >"$tmp/out" 2>"$tmp/err"; rc=$?
  set -e
  out="$(cat "$tmp/out")"; err="$(cat "$tmp/err")"
  [[ $rc -eq 64 && "$err" == *"gates_unenforceable"* && "$err" == *"run-quiet"* && -z "$out" && "$(ncalls)" -eq 0 ]] \
    || { echo "gated role $gated_role on a kind without an adapter must exit 64 gates_unenforceable before any Herdr call, got $rc: $err" >&2; exit 1; }
  [[ "$(record_field wp-a .role)" != "$gated_role" ]] || { echo "gates_unenforceable must not record the role" >&2; exit 1; }
done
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
scenario 'agent list' 0 "{\"type\":\"agent_list\",\"agents\":[$(agent_json iw9-wp-a pane-a working)]}\n"
run_agent start 9 wp-a --role issue-implementer
[[ $rc -eq 0 && "$(record_field wp-a .role)" == "issue-implementer" ]] || { echo "a second reuse with the same role must succeed, got $rc: $err" >&2; exit 1; }
put_record wp-a '.role = "issue-planner"'
reset_fake
scenario 'workspace get ws-a' 0 "$info_a\n"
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
# Another kind gets only the caller's arguments and no `--` when there are none (gate-free role).
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "${started_a//claude/codex}\n"
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_AGENT_KIND=codex bash "$agent_sh" start 9 wp-a --role implementation-merger -- --full-auto) >/dev/null 2>"$tmp/err"; rc=$?
set -e
[[ $rc -eq 0 ]] || { echo "start with another kind must succeed: $(cat "$tmp/err")" >&2; exit 1; }
start_call | jq -e '. == ["agent","start","iw9-wp-a","--kind","codex","--pane","pane-a","--timeout","60000","--","--full-auto"]' >/dev/null \
  || { echo "another kind must get only the caller arguments: $(start_call)" >&2; exit 1; }
[[ "$(record_field wp-a .agentKind)" == "codex" ]] || { echo "record must carry the kind" >&2; exit 1; }
jq -e '.adapter == "none" and .gates == []' "$records/wp-a.json" >/dev/null \
  || { echo "a kind without an adapter must record adapter none and no gates: $(cat "$records/wp-a.json")" >&2; exit 1; }
live_context
scenario 'agent list' 0 "$empty_list\n"
scenario 'agent start *' 0 "${started_a//claude/codex}\n"
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_AGENT_KIND=codex bash "$agent_sh" start 9 wp-a --role implementation-merger) >/dev/null 2>&1; rc=$?
set -e
[[ $rc -eq 0 ]] && start_call | jq -e '. == ["agent","start","iw9-wp-a","--kind","codex","--pane","pane-a","--timeout","60000"]' >/dev/null \
  || { echo "without arguments no -- may be sent: $(start_call)" >&2; exit 1; }
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_AGENT_KIND='Bad Kind' bash "$agent_sh" start 9 wp-a --role issue-implementer) >/dev/null 2>&1; rc=$?
set -e
[[ $rc -eq 64 ]] || { echo "an invalid kind must exit 64, got $rc" >&2; exit 1; }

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
# Baseline of the Claude-specific start logic (ISSUE-012): the kind defaults to claude, the claude argv
# is built verbatim in exactly one kind branch of cmd_start, and the plugin root is passed through
# --plugin-dir. Pinned exactly so that the migration to a provider-neutral start path fails here first.
start_body="$(awk '/^cmd_start\(\)/ {inside=1; next} inside && /^}/ {inside=0} inside' "$agent_sh" | grep -v '^[[:space:]]*#')"
[[ -n "$start_body" ]] || { echo "herdr-agent.sh must define cmd_start" >&2; exit 1; }
grep -Fq 'kind="${CLAUDE_ISSUE_HERDR_AGENT_KIND:-claude}"' <<<"$start_body" || { echo "cmd_start must default the agent kind to claude from CLAUDE_ISSUE_HERDR_AGENT_KIND (ISSUE-012 baseline)" >&2; exit 1; }
grep -Fq 'argv=(--agent "issue-workflow:$role" --permission-mode "${CLAUDE_ISSUE_HERDR_PERMISSION_MODE:-acceptEdits}")' <<<"$start_body" || { echo "cmd_start must build the claude adapter argv verbatim (ISSUE-012 baseline, generalised to the role by ISSUE-016)" >&2; exit 1; }
grep -Fq 'argv+=(--plugin-dir "$CLAUDE_PLUGIN_ROOT")' <<<"$start_body" || { echo "cmd_start must pass the plugin root through --plugin-dir (ISSUE-012 baseline)" >&2; exit 1; }
[[ "$(grep -c 'if \[\[ "$kind" == "claude" \]\]' <<<"$start_body" || true)" -eq 1 ]] || { echo "cmd_start must have exactly one claude kind branch (ISSUE-012 baseline)" >&2; exit 1; }
[[ "$(grep -c '"claude"' <<<"$agent_code" || true)" -eq 1 ]] || { echo "herdr-agent.sh must compare the kind against \"claude\" in cmd_start only (ISSUE-012 baseline)" >&2; exit 1; }
grep -Fq 'herdr-agent.sh" start <number> <ctx>' skills/develop-issue/SKILL.md || { echo "skills/develop-issue/SKILL.md must start its implementers on Herdr (ISSUE-009)" >&2; exit 1; }
if grep -Eq 'Delegate to `issue-implementer`|Start all `issue-implementer`' skills/develop-issue/SKILL.md; then
  echo "skills/develop-issue/SKILL.md must not run implementers as subagents after the cutover (ISSUE-009)" >&2; exit 1
fi

echo "herdr agent checks passed"
