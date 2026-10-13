#!/usr/bin/env bash
# Contract test of the blocked/approval safety on Herdr (scripts/herdr-agent.sh
# answer, and the refusal of prompt/wait/observe to act on a blocked or
# dialog-showing agent) against a temporary repository whose package worktree
# comes from work-packages.sh, a context opened by herdr-context.sh, an agent
# started by herdr-agent.sh start, and the deterministic fake in
# tests/fakes/herdr. Because the fake has no call sequencing, the agent's
# reaction to a key is simulated by a wrapper that swaps in
# $HERDR_FAKE_DIR/scenario.after once it has seen `send-keys`. No Herdr server
# is needed; jq is. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-herdr-answer.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
cd "$plugin_root"
agent_sh="$plugin_root/scripts/herdr-agent.sh"
ctx_sh="$plugin_root/scripts/herdr-context.sh"
wp_sh="$plugin_root/scripts/work-packages.sh"
fake="$plugin_root/tests/fakes/herdr"

jq --version >/dev/null 2>&1 || { echo "jq is required to run this test" >&2; exit 1; }
[[ -x "$agent_sh" ]] || { echo "scripts/herdr-agent.sh must exist and be executable" >&2; exit 1; }
[[ -x "$fake" ]] || { echo "tests/fakes/herdr must exist and be executable" >&2; exit 1; }
bash -n "$agent_sh"

# Static contracts first: `send-keys` exists exactly once, inside cmd_answer; no other command body
# sends keys or carries a key literal; the dialog heuristic is shared, not duplicated.
fn_body() { awk -v fn="$1" '$0 ~ "^" fn "[(][)]" {inside=1; next} inside && /^}/ {inside=0} inside' "$agent_sh" | grep -v '^[[:space:]]*#'; }
outside_answer() { awk '/^cmd_answer\(\)/ {skip=1} skip && /^}/ {skip=0; next} !skip' "$agent_sh" | grep -v '^[[:space:]]*#'; }
# Function bodies are captured once and grepped from a variable: under `pipefail`, a live
# `awk | grep -v | grep -q` pipeline fails (or silently passes a negative check) when `grep -q`
# exits on an early match and the producer gets EPIPE, as it did on the CI runners.
answer_body="$(fn_body cmd_answer)"
observe_body="$(fn_body cmd_observe)"
outside="$(outside_answer)"
[[ -n "$answer_body" ]] || { echo "herdr-agent.sh must define cmd_answer" >&2; exit 1; }
# The dialog contract is provider-neutral (ISSUE-015): cmd_answer holds no key table at all. It asks
# Herdr how the semantic decision is expressed for the recorded agent kind and sends back exactly the
# keys that came out of `profile respond`, in one call.
grep -Fq 'profile respond' <<<"$answer_body" || { echo "cmd_answer must resolve the keys of a decision through \`herdr.sh profile respond\`" >&2; exit 1; }
grep -Fq 'no_dialog_profile' "$agent_sh" || { echo "herdr-agent.sh must refuse an undescribed dialog with no_dialog_profile" >&2; exit 1; }
[[ "$(grep -c 'herdr_call agent send-keys' <<<"$answer_body")" -eq 1 && "$(grep -c 'herdr_call agent send-keys' "$agent_sh")" -eq 1 ]] || { echo "cmd_answer must call send-keys exactly once, and be the only caller" >&2; exit 1; }
grep -Fq 'herdr_call agent send-keys "$recorded_name" "${keys[@]}"' <<<"$answer_body" || { echo "cmd_answer must send the profile's keys to the resolved agent in one call through the boundary" >&2; exit 1; }
if grep -Eq 'send-keys|send-text|send-input|pane run|pane write' <<<"$outside"; then
  echo "send-keys must occur only inside cmd_answer" >&2; exit 1
fi
for fn in cmd_start cmd_resolve cmd_prompt cmd_wait cmd_observe; do
  body="$(fn_body "$fn")"
  [[ -n "$body" ]] || { echo "herdr-agent.sh must define $fn" >&2; exit 1; }
  if grep -Eq 'send-keys|send-text' <<<"$body"; then echo "$fn must never send keys" >&2; exit 1; fi
  if grep -Eqi "(^|[^a-z_])(enter|esc|escape)([^a-z_]|$)|key=|--decision" <<<"$body"; then echo "$fn must not carry a key literal" >&2; exit 1; fi
done
# ... and no key literal lives anywhere else in the script either: since ISSUE-015 the keys of a
# decision come from the Herdr dialog profile, so the source must not be able to name one. The body
# of looks_interactive is stripped out first: `Press Enter` and `Esc to` there are screen text the
# heuristic recognises, not keys this script would send.
no_key_source="$(awk '/^looks_interactive\(\)/ {skip=1} skip && /^}/ {skip=0; next} !skip' "$agent_sh" | grep -v '^[[:space:]]*#')"
if grep -Eqi "(^|[^a-z_])(enter|esc|escape)([^a-z_]|$)|key=" <<<"$no_key_source"; then
  echo "no key literal may live in herdr-agent.sh: the keys of a decision come from the Herdr profile" >&2
  grep -Eni "(^|[^a-z_])(enter|esc|escape)([^a-z_]|$)|key=" <<<"$no_key_source" >&2
  exit 1
fi
grep -q '^looks_interactive()' "$agent_sh" || { echo "the dialog heuristic must be a shared function" >&2; exit 1; }
grep -q 'looks_interactive' <<<"$observe_body" && grep -q 'looks_interactive' <<<"$answer_body" || { echo "observe and answer must share looks_interactive" >&2; exit 1; }
grep -Fq 'expectation_mismatch' "$agent_sh" && grep -Fq 'not_interactive' "$agent_sh" && grep -Fq 'no_dialog_profile' "$agent_sh" || { echo "answer must implement its three refusals" >&2; exit 1; }
if grep -Eq 'git worktree|branch -D|git switch|git checkout|git reset|git clean' "$agent_sh"; then
  echo "herdr-agent.sh must never touch git worktrees or branches" >&2; exit 1
fi

tmp="$(fixture_tmpdir claude-herdr-answer-test)"
trap 'rm -rf "$tmp" || true' EXIT
fake_dir="$tmp/fake"
mkdir -p "$fake_dir"
# The wrapper: delegates to the fake and, after a send-keys call, replaces the scenario with
# scenario.after so the next `agent get`/`agent read` show the agent's reaction.
wrapper="$tmp/herdr-after"
cat >"$wrapper" <<'EOF'
#!/usr/bin/env bash
"$HERDR_FAKE_REAL" "$@"
rc=$?
for a in "$@"; do
  if [[ "$a" == send-keys && -f "$HERDR_FAKE_DIR/scenario.after" ]]; then
    mv "$HERDR_FAKE_DIR/scenario.after" "$HERDR_FAKE_DIR/scenario"
  fi
done
exit "$rc"
EOF
chmod +x "$wrapper"
export HERDR_FAKE_DIR="$fake_dir"
export HERDR_FAKE_REAL="$fake"
export CLAUDE_ISSUE_HERDR_BIN="$wrapper"
export CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS=0
unset CLAUDE_ISSUE_HERDR_SESSION CLAUDE_ISSUE_HERDR_AGENT_KIND CLAUDE_ISSUE_HERDR_PERMISSION_MODE \
  CLAUDE_ISSUE_HERDR_START_TIMEOUT_MS CLAUDE_ISSUE_HERDR_PROMPT_WAIT_MS CLAUDE_ISSUE_HERDR_WAIT_MS CLAUDE_PLUGIN_ROOT CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS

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
(cd "$repo" && bash "$wp_sh" create 9 HEAD a >/dev/null)
root="$(git -C "$repo" rev-parse --show-toplevel)"
wp_a="$root/.claude/worktrees/issue-9/wp-a"
records="$repo/.claude/worktrees/workflow/issue-9/herdr"
record="$records/wp-a.json"
output_file="$records/wp-a.output.txt"

scenario() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$fake_dir/scenario"; }
# The two replies scripts/herdr.sh needs to find the profile capability
# (ISSUE-014). plugin_root points at the REAL
# herdr-plugins/issue-workflow-profiles of this repository, so the real resolver
# runs against the temporary profiles.ini below; only the Herdr server is faked.
# Since ISSUE-015 `answer` goes through the same boundary to learn which keys
# express a decision, so the [dialog <kind>] sections below are what every key
# assertion of this test is really asserting.
profiles_plugin_root="$(cd "$plugin_root/../.." && pwd)/herdr-plugins/issue-workflow-profiles"
profiles_dir="$tmp/profiles"
mkdir -p "$profiles_dir"
printf '[profile issue-implementer]\nkind = claude\n\n[dialog claude]\napprove = enter\nreject = esc\ncancel = esc\n' >"$profiles_dir/profiles.ini"
# scenario_profiles <config dir> [enabled] [argv prefix]: the third argument scopes the two records
# to a session (`--session iw-t `), because `answer` resolves its keys through the same boundary.
scenario_profiles() {
  scenario "${3:-}plugin list --json" 0 "$(jq -cn --arg r "$profiles_plugin_root" --argjson e "${2:-true}" \
    '{type: "plugin_list", plugins: [{plugin_id: "issue-workflow.profiles", name: "issue-workflow profiles", version: "0.1.0", enabled: $e, plugin_root: $r}]}' | tr -d '\r')\n"
  scenario "${3:-}plugin config-dir issue-workflow.profiles" 0 "$1\n"
}
# Every `answer` past the record load asks Herdr how the decision is expressed, so each case must
# register the two profile records again after started_agent's reset_fake.
profile_calls='plugin list --json|plugin config-dir issue-workflow.profiles|'
after() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$fake_dir/scenario.after"; }
reset_fake() { rm -f "$fake_dir/scenario" "$fake_dir/scenario.after" "$fake_dir/calls.jsonl"; }
run_agent() {
  set +e
  (cd "$repo" && bash "$agent_sh" "$@") >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(<"$tmp/out")"
  err="$(<"$tmp/err")"
}
ncalls() {
  local count=0 line
  if [[ -f "$fake_dir/calls.jsonl" ]]; then
    while IFS= read -r line; do ((count+=1)); done <"$fake_dir/calls.jsonl"
  fi
  printf '%s\n' "$count"
}
calls_joined() { if [[ -f "$fake_dir/calls.jsonl" ]]; then jq -j 'join(" ") | gsub("\n"; "|") + "|"' "$fake_dir/calls.jsonl" | tr -d '\r'; fi; }
call_of() { if [[ -f "$fake_dir/calls.jsonl" ]]; then jq -c --arg sub "$1" 'select(.[0] == "agent" and .[1] == $sub)' "$fake_dir/calls.jsonl" | tr -d '\r'; fi; }
nsend() { if [[ -f "$fake_dir/calls.jsonl" ]]; then jq -s 'map(select(.[0] == "agent" and .[1] == "send-keys")) | length' "$fake_dir/calls.jsonl" | tr -d '\r'; else printf '0\n'; fi; }
record_field() { jq -r "$1" "$record"; }
record_check() { jq -e "$1" "$record" >/dev/null || { echo "$2: $(<"$record")" >&2; exit 1; }; }
put_record() { jq -c "$1" "$record" | tr -d '\r' >"$record.tmp" && mv "$record.tmp" "$record"; }
out_check() { printf '%s' "$out" | jq -e "$1" >/dev/null || { echo "$2: $out" >&2; exit 1; }; }

agent_json() {
  local format='{"terminal_id":"t-%s","agent_status":"%s","workspace_id":"ws-a","tab_id":"tab-a","pane_id":"%s","focused":false,"revision":3,"name":"%s","agent":"claude","display_agent":"Claude","interactive_ready":true,"launch_pending":false,"cwd":null,"state_labels":{},"tokens":{}}'
  if [[ $# -eq 4 ]]; then
    printf -v "$4" "$format" "$2" "$3" "$2" "$1"
  else
    printf "$format" "$2" "$3" "$2" "$1"
  fi
}
agent_info() { local json; agent_json iw9-wp-a pane-a "$1" json; printf '{"type":"agent_info","agent":%s}\n' "$json"; }
prompted() { local json; agent_json iw9-wp-a pane-a "$1" json; printf '{"type":"agent_prompted","agent":%s}\n' "$json"; }
herdr_error() { printf '{"id":"r","error":{"code":"%s","message":"%s"}}\n' "$1" "$2"; }
read_reply() {
  local reply
  reply="$(jq -cn --arg text "$1" '{type: "pane_read", read: {pane_id: "pane-a", workspace_id: "ws-a", tab_id: "tab-a", source: "recent_unwrapped", format: "text", text: $text, revision: 7, truncated: false}}' | tr -d '\r')"
  printf '%s\n\n' "${reply//\\/\\\\}"
}
ok_reply='{"type":"ok"}\n'
opened_a='{"type":"worktree_opened","workspace":{"workspace_id":"ws-a","number":2,"label":"issue-9/wp-a","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-a","agent_status":"unknown"},"tab":{"tab_id":"tab-a","workspace_id":"ws-a","number":1,"label":"","focused":true,"pane_count":1,"agent_status":"unknown"},"root_pane":{"pane_id":"pane-a","terminal_id":"t-a","workspace_id":"ws-a","tab_id":"tab-a","focused":true,"agent_status":"unknown","revision":1},"worktree":{"path":"WT","branch":"issue/9-wp-a","is_bare":false,"is_detached":false,"is_prunable":false,"is_linked_worktree":true,"label":"issue-9/wp-a"},"already_open":false}'
info_a='{"type":"workspace_info","workspace":{"workspace_id":"ws-a","number":2,"label":"issue-9/wp-a","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-a","agent_status":"idle"}}'

# The dialog claude shows for a Bash permission; the user is shown exactly this text.
dialog="$(printf 'Bash command\n\n  rm -rf build\n\nDo you want to proceed?\n❯ 1. Yes\n  2. No\n')"
expect='Do you want to proceed?'

started_agent() {
  reset_fake
  rm -f "$record" "$output_file"
  scenario 'worktree open *' 0 "$opened_a\n"
  (cd "$repo" && bash "$ctx_sh" open 9 wp-a >/dev/null)
  reset_fake
  scenario 'workspace get ws-a' 0 "$info_a\n"
  scenario 'agent list' 0 '{"type":"agent_list","agents":[]}\n'
  scenario 'agent start *' 0 "{\"type\":\"agent_started\",\"agent\":$(agent_json iw9-wp-a pane-a idle),\"argv\":[\"claude\"]}\n"
  scenario_profiles "$profiles_dir"
  (cd "$repo" && bash "$agent_sh" start 9 wp-a --role issue-implementer >/dev/null)
  reset_fake
  put_record '.lastPrompt = {seq: 3, marker: "<!-- iw-delivery 9/wp-a/3 -->", promptFile: "p.md", sentAt: "2026-01-01T00:00:00Z", outcome: "delivered", herdrResult: "agent_prompted"}'
}
prompt_file="$tmp/prompt.md"
printf 'Implement package a.\n' >"$prompt_file"

# Usage: every missing or invalid argument exits 64 before Herdr or the record is touched.
started_agent
printf 'scratch\n' >"$wp_a/scratch.txt"
status_before="$(cd "$repo" && bash "$wp_sh" status 9)"
record_before="$(cat "$record")"
run_agent answer 9 wp-a; [[ $rc -eq 64 && "$err" == *"usage: herdr-agent.sh"* ]] || { echo "answer without options must exit 64 with usage, got $rc" >&2; exit 1; }
run_agent answer 9 wp-a --expect "$expect"; [[ $rc -eq 64 ]] || { echo "answer without --decision must exit 64, got $rc" >&2; exit 1; }
run_agent answer 9 wp-a --decision approve; [[ $rc -eq 64 && "$err" == *"--expect"* ]] || { echo "answer without --expect must exit 64, got $rc: $err" >&2; exit 1; }
run_agent answer 9 wp-a --decision approve --expect ''; [[ $rc -eq 64 ]] || { echo "an empty --expect must exit 64, got $rc" >&2; exit 1; }
run_agent answer 9 wp-a --decision approve --expect '   '; [[ $rc -eq 64 ]] || { echo "a blank --expect must exit 64, got $rc" >&2; exit 1; }
run_agent answer 9 wp-a --decision yes --expect "$expect"; [[ $rc -eq 64 && "$err" == *"approve, reject or cancel"* ]] || { echo "an unknown decision must exit 64, got $rc: $err" >&2; exit 1; }
run_agent answer 9 wp-a --decision approve --expect "$expect" --lines 0; [[ $rc -eq 64 ]] || { echo "--lines 0 must exit 64, got $rc" >&2; exit 1; }
run_agent answer 9 wp-a --decision approve --expect "$expect" --bogus; [[ $rc -eq 64 ]] || { echo "an unknown option must exit 64, got $rc" >&2; exit 1; }
run_agent answer 9 wp-a --decision; [[ $rc -eq 64 ]] || { echo "--decision without value must exit 64" >&2; exit 1; }
for bad in -1 60001 abc; do
  set +e
  (cd "$repo" && CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS="$bad" bash "$agent_sh" answer 9 wp-a --decision approve --expect "$expect") >/dev/null 2>&1; rc=$?
  set -e
  [[ $rc -eq 64 ]] || { echo "CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS=$bad must exit 64, got $rc" >&2; exit 1; }
done
[[ "$(ncalls)" -eq 0 && "$(cat "$record")" == "$record_before" ]] || { echo "usage errors must never call Herdr or touch the record" >&2; exit 1; }
# Without a record / without a started agent: refused before any Herdr call.
run_agent answer 9 wp-b --decision approve --expect "$expect"; [[ $rc -eq 2 ]] || { echo "answer without a record must exit 2, got $rc" >&2; exit 1; }
put_record 'del(.agentName, .agentPaneId)'
run_agent answer 9 wp-a --decision approve --expect "$expect"; [[ $rc -eq 2 ]] || { echo "answer without a started agent must exit 2, got $rc" >&2; exit 1; }
[[ "$(ncalls)" -eq 0 ]] || { echo "precondition failures must not call Herdr" >&2; exit 1; }
# An agent kind no `[dialog ...]` section describes: 64 no_dialog_profile, and the refusal costs
# neither a pane read nor a key — the two calls that find the profile capability are all Herdr sees.
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply "$dialog")"
scenario 'agent send-keys *' 0 "$ok_reply"
put_record '.agentKind = "gemini"'
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 64 && "$err" == *"no_dialog_profile"* && "$err" == *"gemini"* ]] || { echo "a kind without a dialog profile must exit 64 no_dialog_profile, got $rc: $err" >&2; exit 1; }
[[ "$(calls_joined)" == "$profile_calls" ]] || { echo "an undescribed dialog must be refused before the agent is touched: $(calls_joined)" >&2; exit 1; }
joined="$(calls_joined)"
[[ "$joined" != *"agent get"* && "$joined" != *"agent read"* && "$joined" != *"send-keys"* ]] || { echo "an undescribed dialog must read no pane and send nothing: $joined" >&2; exit 1; }
record_check 'has("lastAnswer") | not' "a refused kind must not record lastAnswer"
# A record without an agent kind is refused before the resolver is asked at all: zero Herdr calls.
started_agent
scenario_profiles "$profiles_dir"
put_record 'del(.agentKind)'
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 64 && "$err" == *"no_dialog_profile"* ]] || { echo "a record without agentKind must exit 64 no_dialog_profile, got $rc: $err" >&2; exit 1; }
[[ "$(ncalls)" -eq 0 ]] || { echo "an empty agent kind must not even ask the resolver: $(calls_joined)" >&2; exit 1; }
# Without the profile capability there is no dialog contract to read: 64, nothing sent.
started_agent
scenario_profiles "$profiles_dir" false
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply "$dialog")"
scenario 'agent send-keys *' 0 "$ok_reply"
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 64 && "$err" == *"profile_capability_missing"* ]] || { echo "a missing profile capability must exit 64, got $rc: $err" >&2; exit 1; }
[[ "$(calls_joined)" == 'plugin list --json|' && "$(nsend)" -eq 0 ]] || { echo "a missing profile capability must send nothing: $(calls_joined)" >&2; exit 1; }

# approve on a blocked agent whose screen shows the expected text: exactly one `agent send-keys
# iw9-wp-a enter`, the state is re-read afterwards, the record gets lastAnswer and keeps lastPrompt.
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply "$dialog")"
scenario 'agent send-keys *' 0 "$ok_reply"
after 'agent get iw9-wp-a' 0 "$(agent_info working)"
after 'agent read *' 0 "$(read_reply "$(printf 'Bash command\n\n  rm -rf build\n\nRunning...\n')")"
lastprompt_before="$(record_field '.lastPrompt | tojson')"
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 0 ]] || { echo "approve must succeed: $err" >&2; exit 1; }
[[ "$(calls_joined)" == "${profile_calls}agent get iw9-wp-a|agent read iw9-wp-a --source visible --lines 200|agent send-keys iw9-wp-a enter|agent get iw9-wp-a|agent read iw9-wp-a --source visible --lines 200|" ]] \
  || { echo "answer call sequence wrong: $(calls_joined)" >&2; exit 1; }
# The dialog profile is asked before the agent is resolved: no `agent` call precedes it.
first_call="$(head -n 1 "$fake_dir/calls.jsonl" | jq -r 'join(" ")' | tr -d '\r')"
[[ "$first_call" == 'plugin list --json' ]] || { echo "answer must ask the dialog profile first, not $first_call" >&2; exit 1; }
call_of send-keys | jq -e '. == ["agent","send-keys","iw9-wp-a","enter"]' >/dev/null || { echo "approve must send exactly the profile's key: $(call_of send-keys)" >&2; exit 1; }
[[ "$(nsend)" -eq 1 ]] || { echo "exactly one send-keys call expected" >&2; exit 1; }
out_check '.answered == true and .decision == "approve" and .keys == ["enter"] and .statusBefore == "blocked" and .statusAfter == "working" and .stillInteractive == false and .reread == "ok" and (.outputFile | endswith("herdr/wp-a.output.txt"))' "approve output wrong"
record_check '.lastAnswer.decision == "approve" and .lastAnswer.keys == ["enter"] and .lastAnswer.expect == "Do you want to proceed?" and (.lastAnswer.at | test("^[0-9]{4}-")) and .lastAnswer.statusAfter == "working" and .agentStatus == "working"' "record after approve wrong"
[[ "$(record_field '.lastPrompt | tojson')" == "$lastprompt_before" ]] || { echo "answer must leave lastPrompt untouched" >&2; exit 1; }
grep -Fq 'Running...' "$output_file" || { echo "answer must write the re-read screen to $output_file" >&2; exit 1; }
if grep -q $'\r' "$record" "$output_file"; then echo "record and output must not contain CR" >&2; exit 1; fi
[[ -f "$record" ]] || { echo "the context must stay open after an answer" >&2; exit 1; }
# --lines reaches both reads; the wrapper's scenario swap is what turned the status.
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply "$dialog")"
scenario 'agent send-keys *' 0 "$ok_reply"
after 'agent get iw9-wp-a' 0 "$(agent_info idle)"
after 'agent read *' 0 "$(read_reply 'done.')"
run_agent answer 9 wp-a --decision approve --expect "$expect" --lines 40
[[ $rc -eq 0 && "$(calls_joined)" == *'--lines 40|agent send-keys'*'--lines 40|' ]] || { echo "--lines must reach both reads, got $rc: $(calls_joined)" >&2; exit 1; }
[[ "$(calls_joined)" == *'agent send-keys iw9-wp-a enter|agent get iw9-wp-a|agent read iw9-wp-a --source recent-unwrapped --lines 40|' ]] \
  || { echo "the re-read of an idle agent must keep --source recent-unwrapped: $(calls_joined)" >&2; exit 1; }
# ISSUE-086: a re-read after the key that fails for another reason never turns the delivered key
# into a failure: reread "failed", a warning on stderr, the resolved status recorded, exit 0.
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply "$dialog")"
scenario 'agent send-keys *' 0 "$ok_reply"
after 'agent get iw9-wp-a' 0 "$(agent_info working)"
after 'agent read *' 1 '' "$(herdr_error internal_error 'read broke')"
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 0 ]] || { echo "a failed re-read after the key must exit 0, got $rc: $err" >&2; exit 1; }
out_check '.answered == true and .statusAfter == "working" and .stillInteractive == false and .reread == "failed"' "a failed re-read must be reported as reread failed"
[[ "$err" == *"internal_error"* && "$err" == *"the keys were delivered"* ]] || { echo "a failed re-read must warn on stderr: $err" >&2; exit 1; }
record_check '.lastAnswer.statusAfter == "working" and .agentStatus == "working"' "a failed re-read must still record statusAfter"
[[ "$(nsend)" -eq 1 ]] || { echo "a failed re-read must never repeat the key" >&2; exit 1; }

# reject and cancel send `esc`; nothing else.
for decision in reject cancel; do
  started_agent
  scenario_profiles "$profiles_dir"
  scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
  scenario 'agent read *' 0 "$(read_reply "$dialog")"
  scenario 'agent send-keys *' 0 "$ok_reply"
  after 'agent get iw9-wp-a' 0 "$(agent_info idle)"
  after 'agent read *' 0 "$(read_reply "$(printf 'Interrupted.\n\n> ')")"
  run_agent answer 9 wp-a --decision "$decision" --expect "$expect"
  [[ $rc -eq 0 ]] || { echo "$decision must succeed: $err" >&2; exit 1; }
  call_of send-keys | jq -e '. == ["agent","send-keys","iw9-wp-a","esc"]' >/dev/null || { echo "$decision must send exactly esc: $(call_of send-keys)" >&2; exit 1; }
  [[ "$(nsend)" -eq 1 ]] || { echo "$decision must send exactly one key" >&2; exit 1; }
  out_check ".decision == \"$decision\" and .keys == [\"esc\"] and .statusAfter == \"idle\" and .stillInteractive == false" "$decision output wrong"
  record_check ".lastAnswer.decision == \"$decision\" and .lastAnswer.keys == [\"esc\"]" "$decision record wrong"
done

# Another agent kind expresses the same decision differently, and answer sends whatever its dialog
# profile says — here a two-key sequence — in one call, in order, without knowing what it means.
printf '[profile issue-implementer]\nkind = claude\n\n[dialog claude]\napprove = enter\nreject = esc\ncancel = esc\n\n[dialog codex]\napprove = y enter\n' >"$profiles_dir/profiles.ini"
started_agent
scenario_profiles "$profiles_dir"
put_record '.agentKind = "codex"'
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply "$dialog")"
scenario 'agent send-keys *' 0 "$ok_reply"
after 'agent get iw9-wp-a' 0 "$(agent_info working)"
after 'agent read *' 0 "$(read_reply "$(printf 'Bash command\n\n  rm -rf build\n\nRunning...\n')")"
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 0 ]] || { echo "approve on codex must succeed: $err" >&2; exit 1; }
[[ "$(nsend)" -eq 1 ]] || { echo "codex approve must send exactly one send-keys call, got $(nsend)" >&2; exit 1; }
call_of send-keys | jq -e '. == ["agent","send-keys","iw9-wp-a","y","enter"]' >/dev/null || { echo "codex approve must send the keys of its own dialog profile: $(call_of send-keys)" >&2; exit 1; }
out_check '.answered == true and .decision == "approve" and .keys == ["y","enter"]' "codex approve output wrong"
record_check '.lastAnswer.decision == "approve" and .lastAnswer.keys == ["y","enter"]' "codex approve record wrong"

# Refusals: the expected text is not on screen (5 expectation_mismatch) — even on a blocked agent —
# and an idle agent without a dialog (5 not_interactive). Neither sends anything; lastAnswer is not set.
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply "$(printf 'Some other dialog\nDo you want to overwrite?\n')")"
scenario 'agent send-keys *' 0 "$ok_reply"
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 5 && "$err" == *"expectation_mismatch"* && "$err" == *"nothing was sent"* ]] || { echo "a missing expectation must exit 5 expectation_mismatch, got $rc: $err" >&2; exit 1; }
out_check '.answered == false and .reason == "expectation_mismatch" and .status == "blocked"' "expectation_mismatch output wrong"
[[ "$(nsend)" -eq 0 && "$(calls_joined)" == "${profile_calls}agent get iw9-wp-a|agent read iw9-wp-a --source visible --lines 200|" ]] || { echo "expectation_mismatch must send nothing: $(calls_joined)" >&2; exit 1; }
record_check 'has("lastAnswer") | not' "a refused answer must not record lastAnswer"
[[ -f "$output_file" ]] && grep -Fq 'overwrite' "$output_file" || { echo "the refused screen must be saved for the user" >&2; exit 1; }
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent read *' 0 "$(read_reply "$(printf 'I ran rm -rf build for you.\n\nDone.\n\n> ')")"
scenario 'agent send-keys *' 0 "$ok_reply"
run_agent answer 9 wp-a --decision approve --expect 'rm -rf build'
[[ $rc -eq 5 && "$err" == *"not_interactive"* ]] || { echo "an idle agent without a dialog must exit 5 not_interactive, got $rc: $err" >&2; exit 1; }
out_check '.answered == false and .reason == "not_interactive" and .status == "idle"' "not_interactive output wrong"
[[ "$(nsend)" -eq 0 ]] || { echo "not_interactive must send nothing" >&2; exit 1; }
record_check 'has("lastAnswer") | not' "not_interactive must not record lastAnswer"
for st in working done unknown; do
  started_agent
  scenario_profiles "$profiles_dir"
  scenario 'agent get iw9-wp-a' 0 "$(agent_info "$st")"
  scenario 'agent read *' 0 "$(read_reply 'quiet screen mentioning rm -rf build in a transcript')"
  scenario 'agent send-keys *' 0 "$ok_reply"
  run_agent answer 9 wp-a --decision approve --expect 'rm -rf build'
  [[ $rc -eq 5 && "$err" == *"not_interactive"* && "$(nsend)" -eq 0 ]] || { echo "a $st agent without a dialog must be refused with 5, got $rc" >&2; exit 1; }
done
# The user already answered the dialog in the pane (issue #134): the expected text is gone, the
# agent works again and shows no dialog -> exit 0 answered_in_pane, nothing sent, no lastAnswer.
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent read *' 0 "$(read_reply "$(printf 'Running the build...\n\n  2 files changed\n')")"
scenario 'agent send-keys *' 0 "$ok_reply"
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 0 && "$err" == *"answered in pane"* ]] || { echo "a dialog answered in the pane must exit 0 answered_in_pane, got $rc: $err" >&2; exit 1; }
out_check '.answered == false and .resolvedInPane == true and .reason == "answered_in_pane" and .status == "working"' "answered_in_pane output wrong"
[[ "$(nsend)" -eq 0 ]] || { echo "answered_in_pane must send nothing: $(calls_joined)" >&2; exit 1; }
record_check '(has("lastAnswer") | not) and .agentStatus == "working"' "answered_in_pane must not record lastAnswer and must record working"
# A working agent that shows another dialog stays expectation_mismatch (5), nothing sent.
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent read *' 0 "$(read_reply "$(printf 'Some other dialog\nDo you want to overwrite?\n\xe2\x9d\xaf 1. Yes\n  2. No\n')")"
scenario 'agent send-keys *' 0 "$ok_reply"
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 5 && "$err" == *"expectation_mismatch"* ]] || { echo "a working agent with another dialog must exit 5 expectation_mismatch, got $rc: $err" >&2; exit 1; }
out_check '.answered == false and .reason == "expectation_mismatch" and .status == "working"' "expectation_mismatch (working, other dialog) output wrong"
[[ "$(nsend)" -eq 0 ]] || { echo "expectation_mismatch must send nothing" >&2; exit 1; }
record_check 'has("lastAnswer") | not' "expectation_mismatch must not record lastAnswer"
# An idle agent that shows a dialog Herdr did not classify as blocked is answerable — a dialog is a
# dialog whatever the lifecycle state says.
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent read *' 0 "$(read_reply "$dialog")"
scenario 'agent send-keys *' 0 "$ok_reply"
after 'agent get iw9-wp-a' 0 "$(agent_info working)"
after 'agent read *' 0 "$(read_reply 'Running...')"
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 0 && "$(nsend)" -eq 1 ]] || { echo "an idle agent with a visible dialog must be answerable, got $rc: $err" >&2; exit 1; }
out_check '.statusBefore == "idle" and .statusAfter == "working"' "idle+dialog output wrong"

# Still blocked or still showing a dialog after the key: exit 7, exactly one send-keys, no retry.
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply "$dialog")"
scenario 'agent send-keys *' 0 "$ok_reply"
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 7 ]] || { echo "an agent still blocked after the key must exit 7, got $rc: $err" >&2; exit 1; }
[[ "$(nsend)" -eq 1 ]] || { echo "answer must never repeat the key: $(nsend) send-keys calls" >&2; exit 1; }
out_check '.answered == true and .statusAfter == "blocked" and .stillInteractive == true' "still-blocked output wrong"
[[ "$err" == *"ask the user again"* ]] || { echo "still blocked must tell the orchestrator to ask again: $err" >&2; exit 1; }
record_check '.lastAnswer.statusAfter == "blocked" and .agentStatus == "blocked"' "still-blocked record wrong"
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply "$dialog")"
scenario 'agent send-keys *' 0 "$ok_reply"
after 'agent get iw9-wp-a' 0 "$(agent_info idle)"
after 'agent read *' 0 "$(read_reply "$(printf 'Next question\nOverwrite existing file? (y/N)\n')")"
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 7 && "$(nsend)" -eq 1 ]] || { echo "a new dialog after the key must exit 7 without a second key, got $rc" >&2; exit 1; }
out_check '.statusAfter == "idle" and .stillInteractive == true' "still-interactive output wrong"

# Herdr failures around the key: a gone agent (10, nothing sent), send-keys not_found (10),
# another send-keys error (1, no lastAnswer), an unexpected reply (65, lastAnswer recorded because
# the key may have been written), a failing re-read after the key (10 with lastAnswer recorded).
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 1 '' "$(herdr_error not_found 'gone')"
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 10 && "$err" == *"agent_gone"* && "$(nsend)" -eq 0 ]] || { echo "a gone agent must exit 10 before sending, got $rc: $err" >&2; exit 1; }
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply "$dialog")"
scenario 'agent send-keys *' 1 '' "$(herdr_error not_found 'agent exited')"
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 10 ]] && record_check 'has("lastAnswer") | not' "a failed send must not record lastAnswer" || { echo "send-keys not_found must exit 10, got $rc" >&2; exit 1; }
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply "$dialog")"
scenario 'agent send-keys *' 1 '' "$(herdr_error invalid_key 'unknown key')"
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 1 && "$err" == *"invalid_key"* ]] && record_check 'has("lastAnswer") | not' "a failed send must not record lastAnswer" || { echo "another send-keys error must exit 1, got $rc: $err" >&2; exit 1; }
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply "$dialog")"
scenario 'agent send-keys *' 0 "$(agent_info idle)"
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 65 && "$err" == *"observe"* ]] && record_check '.lastAnswer.decision == "approve" and .lastAnswer.statusAfter == null' "an unexpected send reply must still record the attempt" || { echo "an unexpected send-keys reply must exit 65, got $rc: $err" >&2; exit 1; }
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply "$dialog")"
scenario 'agent send-keys *' 0 "$ok_reply"
after 'agent get iw9-wp-a' 1 '' "$(herdr_error not_found 'exited after cancel')"
run_agent answer 9 wp-a --decision cancel --expect "$expect"
[[ $rc -eq 10 && "$(nsend)" -eq 1 ]] && record_check '.lastAnswer.decision == "cancel" and .lastAnswer.statusAfter == null' "an agent gone after the key keeps the attempt" || { echo "an agent gone after the key must exit 10, got $rc: $err" >&2; exit 1; }
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply "$dialog")"
scenario 'agent send-keys *' 137 '' 'killed\n'
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 70 ]] || { echo "a boundary failure on send-keys must pass 70 through, got $rc" >&2; exit 1; }
# A mismatched agent (pane reused) is refused before anything is read or sent.
started_agent
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-z blocked)}\n"
run_agent answer 9 wp-a --decision approve --expect "$expect"
[[ $rc -eq 5 && "$err" == *"agent_mismatch"* && "$(calls_joined)" == "${profile_calls}agent get iw9-wp-a|" ]] || { echo "a mismatched agent must exit 5 before reading, got $rc: $err" >&2; exit 1; }
# The settle pause comes from the environment; the flag-free default is never hit in tests, but the
# value must be validated (checked above) and honoured. The clock shim (tests/fakes/clock/sleep) is
# put on PATH for these calls only: it logs its argument to FAKE_SLEEP_LOG and returns at once, so
# the exact pause is asserted without waiting for it.
clock_dir="$plugin_root/tests/fakes/clock"
[[ -x "$clock_dir/sleep" ]] || { echo "tests/fakes/clock/sleep must exist and be executable" >&2; exit 1; }
settle_case() {
  started_agent
  scenario_profiles "$profiles_dir"
  scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
  scenario 'agent read *' 0 "$(read_reply "$dialog")"
  scenario 'agent send-keys *' 0 "$ok_reply"
  after 'agent get iw9-wp-a' 0 "$(agent_info idle)"
  after 'agent read *' 0 "$(read_reply 'ok')"
  rm -f "$tmp/sleep.log"
  set +e
  (cd "$repo" && PATH="$clock_dir:$PATH" FAKE_SLEEP_LOG="$tmp/sleep.log" CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS="$1" bash "$agent_sh" answer 9 wp-a --decision approve --expect "$expect") >/dev/null 2>&1; rc=$?
  set -e
}
settle_case 1500
[[ $rc -eq 0 && -f "$tmp/sleep.log" && "$(tr -d '\r' <"$tmp/sleep.log")" == "1.500" ]] || { echo "the settle pause must be honoured as exactly one sleep 1.500, got $rc: $(cat "$tmp/sleep.log" 2>/dev/null)" >&2; exit 1; }
settle_case 0
[[ $rc -eq 0 && ! -s "$tmp/sleep.log" ]] || { echo "a settle pause of 0 must not sleep at all, got $rc: $(cat "$tmp/sleep.log" 2>/dev/null)" >&2; exit 1; }
# Session scoping reaches Herdr on every call of answer.
started_agent
scenario_profiles "$profiles_dir" true '--session iw-t '
scenario '--session iw-t agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario '--session iw-t agent read *' 0 "$(read_reply "$dialog")"
scenario '--session iw-t agent send-keys *' 0 "$ok_reply"
after '--session iw-t agent get iw9-wp-a' 0 "$(agent_info idle)"
after '--session iw-t agent read *' 0 "$(read_reply 'ok')"
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_SESSION=iw-t bash "$agent_sh" answer 9 wp-a --decision approve --expect "$expect") >/dev/null 2>"$tmp/err"; rc=$?
set -e
# Calls 1-2 find the profile capability, 3 resolves the agent, 4 reads the pane, 5 sends the keys.
[[ $rc -eq 0 && "$(sed -n 5p "$fake_dir/calls.jsonl" | jq -c '.[0:5]' | tr -d '\r')" == '["--session","iw-t","agent","send-keys","iw9-wp-a"]' ]] || { echo "session must reach Herdr on send-keys: rc=$rc $(cat "$tmp/err")" >&2; exit 1; }
[[ "$(sed -n 1p "$fake_dir/calls.jsonl" | jq -r 'join(" ")' | tr -d '\r')" == '--session iw-t plugin list --json' ]] || { echo "session must reach Herdr on the profile lookup too: $(calls_joined)" >&2; exit 1; }

# The ordinary commands never answer for the user: a blocked agent receiving prompt gets nothing
# (7, no agent prompt, no send-keys); wait and observe report blocked (7) without a key.
started_agent
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply "$dialog")"
scenario 'agent prompt *' 0 "$(prompted idle)"
scenario 'agent wait *' 0 "$(agent_info idle)"
scenario 'agent send-keys *' 0 "$ok_reply"
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 7 ]] && out_check '.outcome == "blocked"' "prompt on blocked output wrong" || { echo "prompt on a blocked agent must exit 7, got $rc: $err" >&2; exit 1; }
run_agent wait 9 wp-a
[[ $rc -eq 7 ]] && out_check '.outcome == "blocked"' "wait on blocked output wrong" || { echo "wait on a blocked agent must exit 7, got $rc" >&2; exit 1; }
run_agent observe 9 wp-a
[[ $rc -eq 7 ]] && out_check '.outcome == "blocked" and .interactive == true' "observe on blocked output wrong" || { echo "observe on a blocked agent must exit 7, got $rc" >&2; exit 1; }
[[ "$(calls_joined)" != *"agent prompt"* && "$(calls_joined)" != *"agent wait"* && "$(nsend)" -eq 0 ]] || { echo "a blocked agent must get neither a prompt nor a key: $(calls_joined)" >&2; exit 1; }
record_check '.lastPrompt.seq == 3 and (has("lastAnswer") | not)' "blocked handling must not touch lastPrompt or invent lastAnswer"

# blocked != settled != ambiguous != exited: the same fixture driven through the four states of one
# prompt attempt yields four distinct outcomes and exit codes, and only the settled one advances.
declare -A seen_rc=() seen_outcome=()
for case in 'blocked:7' 'settled:0' 'ambiguous:8' 'exited:10'; do
  name="${case%%:*}"; want="${case##*:}"
  started_agent
  case "$name" in
    blocked) scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)" ;;
    settled) scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"; scenario 'agent prompt *' 0 "$(prompted idle)" ;;
    ambiguous) scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"; scenario 'agent prompt *' 1 '' "$(herdr_error agent_prompt_stalled 'no activity')" ;;
    exited) scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"; scenario 'agent prompt *' 1 '' "$(herdr_error not_found 'agent exited')" ;;
  esac
  scenario 'agent send-keys *' 0 "$ok_reply"
  run_agent prompt 9 wp-a --file "$prompt_file"
  [[ $rc -eq $want ]] || { echo "state $name must make prompt exit $want, got $rc: $err" >&2; exit 1; }
  out_check ".outcome == \"$name\"" "state $name must report outcome $name"
  [[ -z "${seen_rc[$rc]:-}" && -z "${seen_outcome[$name]:-}" ]] || { echo "outcomes and exit codes of the four states must be distinct" >&2; exit 1; }
  seen_rc[$rc]=1; seen_outcome[$name]=1
  [[ "$(nsend)" -eq 0 ]] || { echo "state $name must never send a key" >&2; exit 1; }
  case "$name" in
    blocked) [[ "$(record_field .lastPrompt.seq)" == 3 ]] || { echo "blocked must not advance the prompt sequence" >&2; exit 1; } ;;
    settled) [[ "$(record_field .lastPrompt.seq)" == 4 && "$(record_field .lastPrompt.outcome)" == delivered ]] || { echo "settled must record a delivered prompt #4" >&2; exit 1; } ;;
    ambiguous) [[ "$(record_field .lastPrompt.outcome)" == ambiguous ]] || { echo "ambiguous must stay ambiguous" >&2; exit 1; }
      reset_fake; run_agent prompt 9 wp-a --file "$prompt_file"; [[ $rc -eq 9 && "$(ncalls)" -eq 0 ]] || { echo "ambiguous must refuse the next prompt with 9, got $rc" >&2; exit 1; } ;;
    exited) [[ "$(record_field .lastPrompt.outcome)" == not_delivered ]] || { echo "exited must record not_delivered" >&2; exit 1; } ;;
  esac
done
[[ ${#seen_rc[@]} -eq 4 ]] || { echo "four distinct exit codes expected" >&2; exit 1; }
# ... and an idle agent with a dialog is the fifth, unresolved, state: observe exits 7 with
# interactive true, the prompt stays refused, and only answer (after the user decided) moves on.
started_agent
put_record '.lastPrompt.outcome = "ambiguous"'
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent read *' 0 "$(read_reply "$(printf 'Continue? [y/n]\n')")"
scenario 'agent prompt *' 0 "$(prompted idle)"
run_agent observe 9 wp-a
[[ $rc -eq 7 ]] && out_check '.outcome == "unresolved" and .interactive == true and .status == "idle"' "idle+dialog observe wrong" || { echo "observe on idle+dialog must exit 7, got $rc: $err" >&2; exit 1; }
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 9 && "$(calls_joined)" != *"agent prompt"* ]] || { echo "idle+dialog must keep the prompt refused (9), got $rc" >&2; exit 1; }
[[ "$(nsend)" -eq 0 ]] || { echo "observe/prompt must not answer the dialog" >&2; exit 1; }
reset_fake
scenario_profiles "$profiles_dir"
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent read *' 0 "$(read_reply "$(printf 'Continue? [y/n]\n')")"
scenario 'agent send-keys *' 0 "$ok_reply"
after 'agent get iw9-wp-a' 0 "$(agent_info working)"
after 'agent read *' 0 "$(read_reply 'continuing')"
run_agent answer 9 wp-a --decision approve --expect 'Continue? [y/n]'
[[ $rc -eq 0 && "$(nsend)" -eq 1 ]] || { echo "answer after the user's decision must move on, got $rc: $err" >&2; exit 1; }
[[ "$(record_field .lastPrompt.outcome)" == ambiguous ]] || { echo "answer must not resolve the ambiguous prompt; observe does" >&2; exit 1; }

# Nothing above touched git: the dirty package work and the package plumbing are unchanged.
[[ -f "$wp_a/scratch.txt" ]] || { echo "answer must never touch the package worktrees" >&2; exit 1; }
[[ "$(cd "$repo" && bash "$wp_sh" status 9)" == "$status_before" ]] || { echo "work-packages.sh status must be unchanged" >&2; exit 1; }
[[ -f "$record" ]] || { echo "the context record must survive every answer path" >&2; exit 1; }

echo "herdr answer checks passed"
