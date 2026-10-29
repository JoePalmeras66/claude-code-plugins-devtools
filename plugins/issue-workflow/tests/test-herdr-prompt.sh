#!/usr/bin/env bash
# Contract test of prompt delivery and lifecycle observation on Herdr
# (scripts/herdr-agent.sh prompt|wait|observe) against a temporary repository
# whose package worktree comes from work-packages.sh, a context opened by
# herdr-context.sh, an agent started by herdr-agent.sh start, and the
# deterministic fake in tests/fakes/herdr. No Herdr server is needed; jq is.
# Multi-line jq output is read through `tr -d '\r'` because the Windows build
# of jq writes CRLF. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-herdr-prompt.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
. "$plugin_root/tests/lib/skill-corpus.sh"
corpus_dir="$(fixture_tmpdir claude-skill-corpus)"
trap 'rm -rf "$corpus_dir" || true' EXIT
develop_corpus="$(skill_corpus "$plugin_root" develop-issue "$corpus_dir")"
cd "$plugin_root"
agent_sh="$plugin_root/scripts/herdr-agent.sh"
ctx_sh="$plugin_root/scripts/herdr-context.sh"
wp_sh="$plugin_root/scripts/work-packages.sh"
fake="$plugin_root/tests/fakes/herdr"

jq --version >/dev/null 2>&1 || { echo "jq is required to run this test" >&2; exit 1; }
[[ -x "$agent_sh" ]] || { echo "scripts/herdr-agent.sh must exist and be executable" >&2; exit 1; }
[[ -x "$fake" ]] || { echo "tests/fakes/herdr must exist and be executable" >&2; exit 1; }
bash -n "$agent_sh"

tmp="$(fixture_tmpdir claude-herdr-prompt-test)"
trap 'rm -rf "$corpus_dir" "$tmp" || true' EXIT
fake_dir="$tmp/fake"
mkdir -p "$fake_dir"
export HERDR_FAKE_DIR="$fake_dir"
export CLAUDE_ISSUE_HERDR_BIN="$fake"
unset CLAUDE_PLUGIN_ROOT

# Temporary repository with one package worktree from work-packages.sh, a context from
# herdr-context.sh and an agent from herdr-agent.sh start.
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
# scenario_profiles <config dir> [enabled]: the two replies scripts/herdr.sh
# needs to find the profile capability (ISSUE-014). plugin_root points at the
# REAL herdr-plugins/issue-workflow-profiles of this repository, so the real
# resolver runs against the temporary profiles.ini below; only the Herdr server
# is faked.
profiles_plugin_root="$(cd "$plugin_root/../.." && pwd)/herdr-plugins/issue-workflow-profiles"
profiles_dir="$tmp/profiles"
mkdir -p "$profiles_dir"
printf '[profile issue-implementer]\nkind = claude\n' >"$profiles_dir/profiles.ini"
scenario_profiles() {
  scenario 'plugin list --json' 0 "$(jq -cn --arg r "$profiles_plugin_root" --argjson e "${2:-true}" \
    '{type: "plugin_list", plugins: [{plugin_id: "issue-workflow.profiles", name: "issue-workflow profiles", version: "0.1.0", enabled: $e, plugin_root: $r}]}' | tr -d '\r')\n"
  scenario 'plugin config-dir issue-workflow.profiles' 0 "$1\n"
}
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
# calls_joined: one line per call, argv joined with spaces, lines separated by `|`.
calls_joined() { if [[ -f "$fake_dir/calls.jsonl" ]]; then jq -r 'join(" ")' "$fake_dir/calls.jsonl" | tr -d '\r' | tr '\n' '|'; fi; }
# call_of <sub>: the argv (JSON array) of the `agent <sub>` calls the fake saw.
call_of() { if [[ -f "$fake_dir/calls.jsonl" ]]; then jq -c --arg sub "$1" 'select(.[0] == "agent" and .[1] == $sub)' "$fake_dir/calls.jsonl" | tr -d '\r'; fi; }
record_field() { jq -r "$1" "$record"; }
record_check() { jq -e "$1" "$record" >/dev/null || { echo "$2: $(cat "$record")" >&2; exit 1; }; }
# put_record <jq filter>: rewrites the wp-a record in place.
put_record() { jq -c "$1" "$record" | tr -d '\r' >"$record.tmp" && mv "$record.tmp" "$record"; }
out_check() { printf '%s' "$out" | jq -e "$1" >/dev/null || { echo "$2: $out" >&2; exit 1; }; }

# agent_json <name> <pane> <status>: an AgentInfo object as Herdr returns it.
agent_json() { printf '{"terminal_id":"t-%s","agent_status":"%s","workspace_id":"ws-a","tab_id":"tab-a","pane_id":"%s","focused":false,"revision":3,"name":"%s","agent":"claude","display_agent":"Claude","interactive_ready":true,"launch_pending":false,"cwd":null,"state_labels":{},"tokens":{}}' "$2" "$3" "$2" "$1"; }
agent_info() { printf '{"type":"agent_info","agent":%s}\n' "$(agent_json iw9-wp-a pane-a "$1")"; }
prompted() { printf '{"type":"agent_prompted","agent":%s}\n' "$(agent_json iw9-wp-a pane-a "$1")"; }
herdr_error() { printf '{"id":"r","error":{"code":"%s","message":"%s"}}\n' "$1" "$2"; }
status_event() { printf '{"type":"wait_matched","event":{"event":"pane_agent_status_changed","data":{"type":"pane_agent_status_changed","pane_id":"pane-a","workspace_id":"ws-a","agent_status":"%s","agent":"claude","display_agent":"Claude","title":null,"state_labels":{}}}}\n' "$1"; }
# read_reply <text>: a pane_read reply carrying <text>; backslashes doubled so the fake's %b keeps the JSON escapes.
read_reply() { jq -cn --arg text "$1" '{type: "pane_read", read: {pane_id: "pane-a", workspace_id: "ws-a", tab_id: "tab-a", source: "recent_unwrapped", format: "text", text: $text, revision: 7, truncated: false}}' | tr -d '\r' | sed 's/\\/\\\\/g'; printf '\n'; }
opened_a='{"type":"worktree_opened","workspace":{"workspace_id":"ws-a","number":2,"label":"issue-9/wp-a","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-a","agent_status":"unknown"},"tab":{"tab_id":"tab-a","workspace_id":"ws-a","number":1,"label":"","focused":true,"pane_count":1,"agent_status":"unknown"},"root_pane":{"pane_id":"pane-a","terminal_id":"t-a","workspace_id":"ws-a","tab_id":"tab-a","focused":true,"agent_status":"unknown","revision":1},"worktree":{"path":"WT","branch":"issue/9-wp-a","is_bare":false,"is_detached":false,"is_prunable":false,"is_linked_worktree":true,"label":"issue-9/wp-a"},"already_open":false}'
info_a='{"type":"workspace_info","workspace":{"workspace_id":"ws-a","number":2,"label":"issue-9/wp-a","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-a","agent_status":"idle"}}'

# started_agent: a fresh wp-a context with a started agent and an empty fake.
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
}
prompt_file="$tmp/prompt.md"
printf 'Implement package a.\n\nSPEC: .claude/worktrees/workflow/issue-9/wp-a.md\nQuote "double" and '"'"'single'"'"', `backticks`, $HOME and \\backslash.\n' >"$prompt_file"
prompt_text="$(cat "$prompt_file")"

# Usage: missing/invalid arguments exit 64 before anything touches Herdr or the record.
started_agent
printf 'scratch\n' >"$wp_a/scratch.txt"
status_before="$(cd "$repo" && bash "$wp_sh" status 9)"
record_before="$(cat "$record")"
run_agent prompt 9 wp-a; [[ $rc -eq 64 && "$err" == *"usage: herdr-agent.sh"* ]] || { echo "prompt without --file must exit 64 with usage, got $rc" >&2; exit 1; }
run_agent prompt 9 wp-a --file; [[ $rc -eq 64 ]] || { echo "--file without value must exit 64" >&2; exit 1; }
run_agent prompt 9 wp-a --file "$tmp/missing.md"; [[ $rc -eq 64 && "$err" == *"does not exist"* ]] || { echo "a missing prompt file must exit 64, got $rc: $err" >&2; exit 1; }
printf ' \n\t\n' >"$tmp/empty.md"
run_agent prompt 9 wp-a --file "$tmp/empty.md"; [[ $rc -eq 64 && "$err" == *"is empty"* ]] || { echo "an empty prompt file must exit 64, got $rc: $err" >&2; exit 1; }
run_agent prompt 9 wp-a --file "$prompt_file" --bogus; [[ $rc -eq 64 ]] || { echo "an unknown prompt option must exit 64" >&2; exit 1; }
run_agent prompt 9 wp-a "$prompt_text"; [[ $rc -eq 64 ]] || { echo "prompt text on argv must be refused with 64, got $rc" >&2; exit 1; }
for bad in 0 5000 300001 abc -5; do
  run_agent prompt 9 wp-a --file "$prompt_file" --wait-timeout "$bad"; [[ $rc -eq 64 ]] || { echo "--wait-timeout $bad must exit 64, got $rc" >&2; exit 1; }
  set +e
  (cd "$repo" && CLAUDE_ISSUE_HERDR_PROMPT_WAIT_MS="$bad" bash "$agent_sh" prompt 9 wp-a --file "$prompt_file") >/dev/null 2>&1; rc=$?
  set -e
  [[ $rc -eq 64 ]] || { echo "CLAUDE_ISSUE_HERDR_PROMPT_WAIT_MS=$bad must exit 64, got $rc" >&2; exit 1; }
done
for bad in 0 999 300001 abc; do
  run_agent wait 9 wp-a --timeout "$bad"; [[ $rc -eq 64 ]] || { echo "wait --timeout $bad must exit 64, got $rc" >&2; exit 1; }
done
run_agent wait 9 wp-a --timeout; [[ $rc -eq 64 ]] || { echo "wait --timeout without value must exit 64" >&2; exit 1; }
run_agent wait 9 wp-a extra; [[ $rc -eq 64 ]] || { echo "wait with an extra argument must exit 64" >&2; exit 1; }
for bad in 0 -1 abc 1.5; do
  run_agent observe 9 wp-a --lines "$bad"; [[ $rc -eq 64 ]] || { echo "observe --lines $bad must exit 64, got $rc" >&2; exit 1; }
done
run_agent observe 9 wp-a --bogus; [[ $rc -eq 64 ]] || { echo "observe with an unknown option must exit 64" >&2; exit 1; }
[[ "$(ncalls)" -eq 0 && "$(cat "$record")" == "$record_before" ]] || { echo "usage errors must never call Herdr or touch the record" >&2; exit 1; }

# Without a record / without a started agent: 2, no Herdr call.
run_agent prompt 9 wp-b --file "$prompt_file"; [[ $rc -eq 2 && "$err" == *"no context record"* ]] || { echo "prompt without a record must exit 2, got $rc: $err" >&2; exit 1; }
run_agent wait 9 wp-b; [[ $rc -eq 2 ]] || { echo "wait without a record must exit 2, got $rc" >&2; exit 1; }
run_agent observe 9 wp-b; [[ $rc -eq 2 ]] || { echo "observe without a record must exit 2, got $rc" >&2; exit 1; }
put_record 'del(.agentName, .agentPaneId)'
run_agent prompt 9 wp-a --file "$prompt_file"; [[ $rc -eq 2 && "$err" == *"no started agent"* ]] || { echo "prompt without a started agent must exit 2, got $rc: $err" >&2; exit 1; }
[[ "$(ncalls)" -eq 0 ]] || { echo "precondition failures must not call Herdr" >&2; exit 1; }

# Plain prompt: the file text reaches Herdr verbatim as one argument with the delivery marker as its
# last line, the argv is exact, the wait returned idle -> settled, and the record carries lastPrompt.
started_agent
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 0 "$(prompted idle)"
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 0 ]] || { echo "prompt must succeed: $err" >&2; exit 1; }
marker1='<!-- iw-delivery 9/wp-a/1 -->'
[[ "$(calls_joined)" == "agent get iw9-wp-a|agent prompt iw9-wp-a "*"|" ]] || { echo "prompt call sequence wrong: $(calls_joined)" >&2; exit 1; }
[[ "$(call_of prompt | wc -l | tr -d ' ')" -eq 1 ]] || { echo "exactly one agent prompt call expected" >&2; exit 1; }
call_of prompt | jq -e --arg text "$prompt_text"$'\n'"$marker1" '. == ["agent","prompt","iw9-wp-a",$text,"--wait","--timeout","20000"]' >/dev/null \
  || { echo "agent prompt argv wrong: $(call_of prompt)" >&2; exit 1; }
[[ "$(call_of prompt | jq -r '.[3]' | tr -d '\r' | tail -n 1)" == "$marker1" ]] || { echo "the marker must be the last line of the text" >&2; exit 1; }
call_of prompt | jq -e '.[3] | contains("Quote \"double\" and '"'"'single'"'"', `backticks`, $HOME and \\backslash.")' >/dev/null \
  || { echo "quotes, dollar signs, backticks and backslashes must reach Herdr verbatim: $(call_of prompt)" >&2; exit 1; }
out_check '.outcome == "settled" and .status == "idle" and .seq == 1 and .marker == "<!-- iw-delivery 9/wp-a/1 -->" and .recorded == "delivered"' "settled prompt output wrong"
out_check '.reason | test("proves nothing about the work") and (test("complete|correct|success") | not)' "a settled outcome must not claim correctness"
record_check '.lastPrompt.seq == 1 and .lastPrompt.marker == "<!-- iw-delivery 9/wp-a/1 -->" and .lastPrompt.outcome == "delivered"
  and .lastPrompt.herdrResult == "agent_prompted" and (.lastPrompt.sentAt | test("^[0-9]{4}-")) and .lastPrompt.promptFile != null and .agentStatus == "idle"' "record after a settled prompt wrong"
[[ "$(wc -l <"$record" | tr -d ' ')" -eq 1 ]] || { echo "record must stay one JSON line" >&2; exit 1; }
if grep -q $'\r' "$record"; then echo "record must not contain CR" >&2; exit 1; fi
# A CRLF prompt file is sent without carriage returns.
printf 'line one\r\nline two\r\n' >"$tmp/crlf.md"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info done)"
scenario 'agent prompt *' 0 "$(prompted done)"
run_agent prompt 9 wp-a --file "$tmp/crlf.md"
[[ $rc -eq 0 ]] && call_of prompt | jq -e '.[3] == "line one\nline two\n<!-- iw-delivery 9/wp-a/2 -->"' >/dev/null || { echo "CRLF prompt files must be sent as LF text with the marker: $(call_of prompt)" >&2; exit 1; }
out_check '.outcome == "settled" and .status == "done" and .seq == 2' "the sequence must increment across settled prompts"
[[ "$(record_field .lastPrompt.seq)" == 2 ]] || { echo "seq must be 2 after the second prompt" >&2; exit 1; }
# --wait-timeout and the environment reach Herdr; the flag wins.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 0 "$(prompted idle)"
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_PROMPT_WAIT_MS=30000 bash "$agent_sh" prompt 9 wp-a --file "$prompt_file" --wait-timeout=6000) >/dev/null 2>&1; rc=$?
set -e
[[ $rc -eq 0 ]] && call_of prompt | jq -e '.[6] == "6000"' >/dev/null || { echo "--wait-timeout must win over the environment: $(call_of prompt)" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 0 "$(prompted idle)"
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_PROMPT_WAIT_MS=30000 bash "$agent_sh" prompt 9 wp-a --file "$prompt_file") >/dev/null 2>&1; rc=$?
set -e
[[ $rc -eq 0 ]] && call_of prompt | jq -e '.[6] == "30000"' >/dev/null || { echo "CLAUDE_ISSUE_HERDR_PROMPT_WAIT_MS must reach Herdr: $(call_of prompt)" >&2; exit 1; }
seq_now="$(record_field .lastPrompt.seq)"

# Preconditions: a blocked agent gets nothing (7), a working one is busy (5), unknown is unresolved (5);
# in all three cases no `agent prompt` call happens and lastPrompt is untouched.
for pre in 'blocked 7 blocked' 'working 5 busy' 'unknown 5 unresolved'; do
  set -- $pre
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(agent_info "$1")"
  run_agent prompt 9 wp-a --file "$prompt_file"
  [[ $rc -eq $2 ]] || { echo "a $1 agent must make prompt exit $2, got $rc: $err" >&2; exit 1; }
  out_check ".outcome == \"$3\" and .status == \"$1\"" "precondition output for $1 wrong"
  [[ "$(calls_joined)" == 'agent get iw9-wp-a|' ]] || { echo "a $1 agent must not be prompted: $(calls_joined)" >&2; exit 1; }
  [[ "$(record_field .lastPrompt.seq)" == "$seq_now" && "$(record_field .lastPrompt.outcome)" == delivered ]] || { echo "a refused prompt must not touch lastPrompt" >&2; exit 1; }
  [[ "$(record_field .agentStatus)" == "$1" ]] || { echo "the observed status must be recorded" >&2; exit 1; }
done

# Herdr results: agent_blocked -> 7 not_delivered (a later prompt is allowed), agent_prompt_stalled
# -> 8 ambiguous, timeout -> working 0 delivered, not_found -> 10, other errors -> 1 ambiguous.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 1 '' "$(herdr_error agent_blocked 'agent is blocked')"
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 7 ]] || { echo "agent_blocked must exit 7, got $rc: $err" >&2; exit 1; }
out_check '.outcome == "blocked" and .status == "blocked" and .recorded == "not_delivered" and (.reason | test("nothing was sent"))' "agent_blocked output wrong"
record_check '.lastPrompt.outcome == "not_delivered" and .lastPrompt.herdrResult == "agent_blocked" and .agentStatus == "blocked"' "agent_blocked must record not_delivered"
seq_blocked="$(record_field .lastPrompt.seq)"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 0 "$(prompted idle)"
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 0 && "$(record_field .lastPrompt.seq)" -eq $((seq_blocked + 1)) ]] || { echo "after not_delivered the next prompt is allowed and gets a new seq, got $rc: $err" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 1 '' "$(herdr_error timeout 'timed out')"
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 0 ]] || { echo "a wait timeout must exit 0 as working, got $rc: $err" >&2; exit 1; }
out_check '.outcome == "working" and .status == "working" and .recorded == "delivered" and (.reason | test("wait"))' "timeout output wrong"
record_check '.lastPrompt.outcome == "delivered" and .lastPrompt.herdrResult == "timeout" and .agentStatus == "working"' "timeout must record delivered"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 0 "$(prompted working)"
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 0 ]] && out_check '.outcome == "working" and .status == "working" and .recorded == "delivered"' "agent_prompted working must be working" || { echo "agent_prompted working must exit 0, got $rc" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 0 "$(prompted blocked)"
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 7 ]] && out_check '.outcome == "blocked" and .status == "blocked" and .recorded == "delivered"' "agent_prompted blocked output wrong" || { echo "agent_prompted blocked must exit 7, got $rc" >&2; exit 1; }
record_check '.lastPrompt.outcome == "delivered" and .agentStatus == "blocked"' "a delivered prompt that ends blocked is still delivered"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 0 "$(prompted unknown)"
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 5 ]] && out_check '.outcome == "unresolved" and .status == "unknown"' "agent_prompted unknown output wrong" || { echo "agent_prompted unknown must exit 5, got $rc" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 1 '' "$(herdr_error not_found 'no such agent')"
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 10 && "$err" == *"agent_gone"* && "$(calls_joined)" == 'agent get iw9-wp-a|' ]] || { echo "a gone agent must exit 10 before sending, got $rc: $err" >&2; exit 1; }
seq_gone="$(record_field .lastPrompt.seq)"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 1 '' "$(herdr_error not_found 'agent exited')"
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 10 ]] && out_check '.outcome == "exited" and .recorded == "not_delivered"' "exited output wrong" || { echo "not_found on prompt must exit 10, got $rc: $err" >&2; exit 1; }
[[ "$(record_field .lastPrompt.seq)" -eq $((seq_gone + 1)) && "$(record_field .lastPrompt.outcome)" == not_delivered ]] || { echo "an exited agent must record not_delivered" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 1 '' "$(herdr_error server_not_running 'no server')"
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 1 && "$err" == *"server_not_running"* && "$err" == *"run observe"* && -z "$out" ]] || { echo "another Herdr error must exit 1 and point at observe, got $rc: $err" >&2; exit 1; }
record_check '.lastPrompt.outcome == "ambiguous" and .lastPrompt.herdrResult == "server_not_running"' "another Herdr error must record ambiguous"
# ... and an ambiguous prompt is never resent: the next prompt exits 9 without any Herdr call.
reset_fake
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 9 && "$err" == *"duplicate_prompt"* && "$err" == *"observe 9 wp-a"* && "$(ncalls)" -eq 0 ]] || { echo "an ambiguous prompt must make the next prompt exit 9 without Herdr calls, got $rc: $err" >&2; exit 1; }

# The regression named in the plan: agent_prompt_stalled -> 8 ambiguous, and a second prompt is
# refused (9, no Herdr call) until observe decides. Herdr's stall does not prove non-delivery.
put_record '.lastPrompt.outcome = "delivered"'
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 1 '' "$(herdr_error agent_prompt_stalled 'no activity within 5000ms')"
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 8 ]] || { echo "agent_prompt_stalled must exit 8, got $rc: $err" >&2; exit 1; }
out_check '.outcome == "ambiguous" and .status == "unknown" and .recorded == "ambiguous" and (.reason | test("never resend"))' "stalled output wrong"
record_check '.lastPrompt.outcome == "ambiguous" and .lastPrompt.herdrResult == "agent_prompt_stalled"' "stalled must record ambiguous"
seq_stalled="$(record_field .lastPrompt.seq)"
marker_stalled="$(record_field .lastPrompt.marker)"
reset_fake
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 9 && "$(ncalls)" -eq 0 && -z "$out" ]] || { echo "the prompt after a stall must exit 9 without Herdr calls, got $rc: $err" >&2; exit 1; }
[[ "$(record_field .lastPrompt.seq)" == "$seq_stalled" ]] || { echo "a refused duplicate must not advance seq" >&2; exit 1; }
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 9 ]] || { echo "the duplicate refusal is deterministic, got $rc" >&2; exit 1; }

# observe finds the marker in the pane output -> delivered, the record flips to delivered, and the
# next prompt is allowed again.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent read *' 0 "$(read_reply "$(printf '> Implement package a.\n%s\n\nDone with package a.\n\n> ' "$marker_stalled")")"
run_agent observe 9 wp-a
[[ $rc -eq 0 ]] || { echo "observe must succeed: $err" >&2; exit 1; }
[[ "$(calls_joined)" == 'agent get iw9-wp-a|agent read iw9-wp-a --source recent-unwrapped --lines 200|' ]] || { echo "observe call sequence wrong: $(calls_joined)" >&2; exit 1; }
printf '%s' "$out" | jq -e --arg seq "$seq_stalled" '.outcome == "settled" and .status == "idle" and .delivered == true and .interactive == false and (.seq | tostring) == $seq and (.tail | test("Done with package a")) and (.outputFile | endswith("herdr/wp-a.output.txt"))' >/dev/null \
  || { echo "observe output wrong: $out" >&2; exit 1; }
[[ -f "$output_file" ]] && grep -Fq -- "$marker_stalled" "$output_file" && [[ "$(head -n 1 "$output_file")" == '> Implement package a.' ]] || { echo "observe must write the full pane text to $output_file" >&2; exit 1; }
if grep -q $'\r' "$output_file"; then echo "the output file must not contain CR" >&2; exit 1; fi
record_check '.lastPrompt.outcome == "delivered" and (.lastPrompt.observedAt | test("^[0-9]{4}-")) and .agentStatus == "idle"' "observe must flip an ambiguous delivered prompt to delivered"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 0 "$(prompted idle)"
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 0 && "$(record_field .lastPrompt.seq)" -eq $((seq_stalled + 1)) ]] || { echo "after observe found the marker the next prompt is allowed, got $rc: $err" >&2; exit 1; }

# observe without the marker, agent idle, no dialog -> not_delivered; the next prompt is allowed.
put_record '.lastPrompt.outcome = "ambiguous"'
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent read *' 0 "$(read_reply "$(printf '> \n\nWelcome back.\n\n> ')")"
run_agent observe 9 wp-a
[[ $rc -eq 0 ]] && out_check '.outcome == "settled" and .delivered == false and .interactive == false' "observe without marker output wrong" || { echo "observe without the marker must exit 0, got $rc: $err" >&2; exit 1; }
record_check '.lastPrompt.outcome == "not_delivered"' "a missing marker on an idle agent without dialog is not_delivered"
seq_before="$(record_field .lastPrompt.seq)"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 0 "$(prompted idle)"
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 0 && "$(record_field .lastPrompt.seq)" -eq $((seq_before + 1)) ]] || { echo "after not_delivered the next prompt is allowed, got $rc: $err" >&2; exit 1; }
# observe without the marker while the agent is still working keeps it ambiguous and refuses a prompt.
put_record '.lastPrompt.outcome = "ambiguous"'
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent read *' 0 "$(read_reply "$(printf 'Thinking...\n')")"
run_agent observe 9 wp-a
[[ $rc -eq 0 ]] && out_check '.outcome == "working" and .delivered == false' "observe on a working agent output wrong" || { echo "observe on a working agent must exit 0, got $rc: $err" >&2; exit 1; }
[[ "$(record_field .lastPrompt.outcome)" == ambiguous ]] || { echo "no marker on a working agent must stay ambiguous" >&2; exit 1; }
reset_fake
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 9 && "$(ncalls)" -eq 0 ]] || { echo "an ambiguous prompt is still refused after an inconclusive observe, got $rc" >&2; exit 1; }

# observe with a dialog in the tail (no marker): interactive, exit 7, outcome unresolved, the record
# stays ambiguous and a prompt is still refused. Unrecognized state is never treated as settled.
for dialog in 'Continue? [y/n]' 'Overwrite (y/N)' 'Do you want to proceed?' 'Press Enter to continue' 'Esc to cancel' '❯ 1. Yes'; do
  put_record '.lastPrompt.outcome = "ambiguous"'
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
  scenario 'agent read *' 0 "$(read_reply "$(printf 'Some earlier output\n\n%s\n' "$dialog")")"
  run_agent observe 9 wp-a
  [[ $rc -eq 7 ]] || { echo "a visible dialog '$dialog' must make observe exit 7, got $rc: $err" >&2; exit 1; }
  out_check '.outcome == "unresolved" and .interactive == true and .delivered == false and .status == "idle"' "dialog output for '$dialog' wrong"
  [[ "$(record_field .lastPrompt.outcome)" == ambiguous ]] || { echo "a dialog must keep the prompt ambiguous ($dialog)" >&2; exit 1; }
  reset_fake
  run_agent prompt 9 wp-a --file "$prompt_file"
  [[ $rc -eq 9 && "$(ncalls)" -eq 0 ]] || { echo "a prompt after an unresolved dialog must exit 9, got $rc" >&2; exit 1; }
done
put_record '.lastPrompt.outcome = "ambiguous"'
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent read *' 0 "$(read_reply "$(printf 'Bash command\n\n  1. Allow\n  2. Deny\n')")"
run_agent observe 9 wp-a
[[ $rc -eq 7 ]] && out_check '.interactive == true' "Allow/Deny must be interactive" || { echo "an Allow/Deny menu must exit 7, got $rc" >&2; exit 1; }
# A dialog below a delivered marker: delivered, still 7 (the user must decide).
put_record '.lastPrompt.outcome = "ambiguous"'
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent read *' 0 "$(read_reply "$(printf '> task\n%s\n\nDo you want to proceed?\n❯ 1. Yes\n  2. No\n' "$(record_field .lastPrompt.marker)")")"
run_agent observe 9 wp-a
[[ $rc -eq 7 ]] && out_check '.delivered == true and .interactive == true and .outcome == "unresolved"' "delivered + dialog output wrong" || { echo "a delivered prompt with a dialog must still exit 7, got $rc" >&2; exit 1; }
[[ "$(record_field .lastPrompt.outcome)" == delivered ]] || { echo "the marker proves delivery even when a dialog follows" >&2; exit 1; }
# A blocked agent: observe exits 7 with outcome blocked, whatever the screen shows.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply 'quiet screen')"
run_agent observe 9 wp-a
[[ $rc -eq 7 ]] && out_check '.outcome == "blocked" and .status == "blocked"' "blocked observe output wrong" || { echo "observe on a blocked agent must exit 7, got $rc" >&2; exit 1; }
# Unknown status: unresolved (5); observe without any lastPrompt: delivered null; --lines reaches Herdr.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info unknown)"
scenario 'agent read *' 0 "$(read_reply 'x')"
run_agent observe 9 wp-a --lines 50
[[ $rc -eq 5 ]] && out_check '.outcome == "unresolved" and .status == "unknown"' "unknown observe output wrong" || { echo "observe on unknown status must exit 5, got $rc" >&2; exit 1; }
[[ "$(calls_joined)" == 'agent get iw9-wp-a|agent read iw9-wp-a --source recent-unwrapped --lines 50|' ]] || { echo "--lines must reach agent read: $(calls_joined)" >&2; exit 1; }
put_record 'del(.lastPrompt)'
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent read *' 0 "$(read_reply "$(seq 1 30 | sed 's/^/line /')")"
run_agent observe 9 wp-a
[[ $rc -eq 0 ]] && out_check '.delivered == null and .seq == null and .outcome == "settled" and (.tail | split("\n") | length) == 20 and (.tail | startswith("line 11"))' "observe without lastPrompt wrong" || { echo "observe without lastPrompt must exit 0, got $rc: $err" >&2; exit 1; }
[[ "$(wc -l <"$output_file" | tr -d ' ')" -eq 30 ]] || { echo "the output file must hold the whole read text" >&2; exit 1; }
record_check 'has("lastPrompt") | not' "observe must not invent a lastPrompt"
# observe on a gone agent / malformed read / read failure.
reset_fake
scenario 'agent get iw9-wp-a' 1 '' "$(herdr_error not_found 'gone')"
run_agent observe 9 wp-a; [[ $rc -eq 10 ]] || { echo "observe on a gone agent must exit 10, got $rc" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent read *' 0 '{"type":"pane_read","read":{"pane_id":"pane-a"}}\n'
run_agent observe 9 wp-a; [[ $rc -eq 65 ]] || { echo "a read reply without text must exit 65, got $rc" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent read *' 1 '' "$(herdr_error pane_not_found 'no pane')"
run_agent observe 9 wp-a; [[ $rc -eq 1 && "$err" == *"pane_not_found"* ]] || { echo "a failing read must exit 1, got $rc: $err" >&2; exit 1; }

# A crash mid-call: the record is written as pending before Herdr is called; when the boundary dies
# (70) the prompt is recorded ambiguous, the next prompt is refused, and observe resolves it.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 137 '' 'killed\n'
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 70 && "$err" == *"run observe"* ]] || { echo "a boundary failure during prompt must pass 70 through and point at observe, got $rc: $err" >&2; exit 1; }
record_check '.lastPrompt.outcome == "ambiguous" and .lastPrompt.herdrResult == "boundary_exit_70" and .lastPrompt.seq == 1' "a boundary failure must record ambiguous"
reset_fake
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 9 && "$(ncalls)" -eq 0 ]] || { echo "after a boundary failure the next prompt must exit 9, got $rc" >&2; exit 1; }
# A record left at pending (the script itself was killed) is treated the same way.
put_record '.lastPrompt.outcome = "pending"'
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 9 && "$(ncalls)" -eq 0 ]] || { echo "a pending prompt must be refused with 9, got $rc" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent read *' 0 "$(read_reply "$(printf 'x\n<!-- iw-delivery 9/wp-a/1 -->\ny\n')")"
run_agent observe 9 wp-a
[[ $rc -eq 0 && "$(record_field .lastPrompt.outcome)" == delivered ]] || { echo "observe must resolve a pending prompt whose marker is visible, got $rc: $err" >&2; exit 1; }
# A malformed prompt reply is ambiguous too.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent prompt *' 0 "$(agent_info idle)"
run_agent prompt 9 wp-a --file "$prompt_file"
[[ $rc -eq 65 && "$(record_field .lastPrompt.outcome)" == ambiguous ]] || { echo "an unexpected prompt reply must exit 65 and record ambiguous, got $rc" >&2; exit 1; }
put_record '.lastPrompt.outcome = "delivered"'

# wait: one bounded round. Already settled agents are answered from agent get; otherwise the exact
# `agent wait <name> --timeout <ms>` call; a Herdr timeout is working, never ambiguous.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
run_agent wait 9 wp-a
[[ $rc -eq 0 ]] && out_check '.outcome == "settled" and .status == "idle" and (.reason | test("proves nothing about the work"))' "wait on an idle agent output wrong" || { echo "wait on an idle agent must exit 0, got $rc: $err" >&2; exit 1; }
[[ "$(calls_joined)" == 'agent get iw9-wp-a|agent read iw9-wp-a --source recent-unwrapped --lines 200|' ]] || { echo "an idle agent needs one soft read and no agent wait call: $(calls_joined)" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
run_agent wait 9 wp-a
[[ $rc -eq 7 ]] && out_check '.outcome == "blocked" and .status == "blocked"' "wait on a blocked agent output wrong" || { echo "wait on a blocked agent must exit 7, got $rc" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent wait *' 1 '' "$(herdr_error timeout 'timed out')"
run_agent wait 9 wp-a
[[ $rc -eq 0 ]] || { echo "a wait timeout must exit 0, got $rc: $err" >&2; exit 1; }
out_check '.outcome == "working" and .status == "working" and (.reason | test("wait again")) and (.outcome != "ambiguous")' "wait timeout output wrong"
[[ "$(calls_joined)" == 'agent get iw9-wp-a|agent wait iw9-wp-a --timeout 120000|' ]] || { echo "wait call sequence wrong: $(calls_joined)" >&2; exit 1; }
call_of wait | jq -e '. == ["agent","wait","iw9-wp-a","--timeout","120000"]' >/dev/null || { echo "agent wait argv wrong: $(call_of wait)" >&2; exit 1; }
[[ "$(record_field .agentStatus)" == working ]] || { echo "wait must record the status" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent wait *' 0 "$(status_event idle)"
run_agent wait 9 wp-a --timeout 1000
[[ $rc -eq 0 ]] && out_check '.outcome == "settled" and .status == "idle"' "wait -> idle output wrong" || { echo "a wait that reaches idle must exit 0 settled, got $rc: $err" >&2; exit 1; }
call_of wait | jq -e '.[4] == "1000"' >/dev/null || { echo "--timeout must reach agent wait: $(call_of wait)" >&2; exit 1; }
[[ "$(record_field .agentStatus)" == idle ]] || { echo "wait must record the settled status" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent wait *' 0 "$(status_event blocked)"
run_agent wait 9 wp-a
[[ $rc -eq 7 ]] && out_check '.outcome == "blocked" and .status == "blocked"' "wait -> blocked output wrong" || { echo "a wait that reaches blocked must exit 7, got $rc: $err" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent wait *' 0 "$(status_event done)"
run_agent wait 9 wp-a
[[ $rc -eq 0 ]] && out_check '.outcome == "settled" and .status == "done"' "wait -> done output wrong" || { echo "a wait that reaches done must exit 0, got $rc" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info unknown)"
scenario 'agent wait *' 0 "$(status_event unknown)"
run_agent wait 9 wp-a
[[ $rc -eq 5 ]] && out_check '.outcome == "unresolved" and .status == "unknown"' "wait -> unknown output wrong" || { echo "a wait that reaches unknown must exit 5, got $rc" >&2; exit 1; }
# Environment default and precedence.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent wait *' 1 '' "$(herdr_error timeout 'timed out')"
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_WAIT_MS=2000 bash "$agent_sh" wait 9 wp-a) >/dev/null 2>&1; rc=$?
set -e
[[ $rc -eq 0 ]] && call_of wait | jq -e '.[4] == "2000"' >/dev/null || { echo "CLAUDE_ISSUE_HERDR_WAIT_MS must reach agent wait: $(call_of wait)" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent wait *' 1 '' "$(herdr_error timeout 'timed out')"
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_WAIT_MS=2000 bash "$agent_sh" wait 9 wp-a --timeout=3000) >/dev/null 2>&1; rc=$?
set -e
[[ $rc -eq 0 ]] && call_of wait | jq -e '.[4] == "3000"' >/dev/null || { echo "--timeout must win over CLAUDE_ISSUE_HERDR_WAIT_MS: $(call_of wait)" >&2; exit 1; }
# A wait_matched without a status (another event) falls back to agent get; pane_exited is exited (10);
# a gone agent is 10; other errors 1; a malformed reply 65.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent wait *' 0 '{"type":"wait_matched","event":{"event":"pane_updated","data":{"type":"pane_updated","pane_id":"pane-a"}}}\n'
run_agent wait 9 wp-a
[[ $rc -eq 0 ]] && out_check '.outcome == "working"' "fallback wait output wrong" || { echo "a wait_matched without status must fall back to agent get, got $rc: $err" >&2; exit 1; }
[[ "$(calls_joined)" == 'agent get iw9-wp-a|agent wait iw9-wp-a --timeout 120000|agent get iw9-wp-a|' ]] || { echo "fallback sequence wrong: $(calls_joined)" >&2; exit 1; }
# herdr 0.9.1 answers `agent_info` (not wait_matched) when the agent settled between agent get and
# agent wait; the status comes from that reply, and a blocked one is still 7.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent wait *' 0 "$(agent_info idle)"
run_agent wait 9 wp-a
[[ $rc -eq 0 ]] && out_check '.outcome == "settled" and .status == "idle"' "agent_info wait output wrong" || { echo "an agent_info reply to wait must settle, got $rc: $err" >&2; exit 1; }
[[ "$(calls_joined)" == 'agent get iw9-wp-a|agent wait iw9-wp-a --timeout 120000|agent read iw9-wp-a --source recent-unwrapped --lines 200|' ]] || { echo "agent_info wait must read once without re-get: $(calls_joined)" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent wait *' 0 "$(agent_info blocked)"
run_agent wait 9 wp-a
[[ $rc -eq 7 ]] && out_check '.outcome == "blocked"' "agent_info blocked wait output wrong" || { echo "an agent_info blocked reply to wait must exit 7, got $rc" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent wait *' 0 '{"type":"wait_matched","event":{"event":"pane_exited","data":{"type":"pane_exited","pane_id":"pane-a","workspace_id":"ws-a"}}}\n'
run_agent wait 9 wp-a
[[ $rc -eq 10 ]] && out_check '.outcome == "exited"' "pane_exited output wrong" || { echo "a pane_exited event must exit 10, got $rc" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent wait *' 1 '' "$(herdr_error not_found 'gone')"
run_agent wait 9 wp-a
[[ $rc -eq 10 ]] && out_check '.outcome == "exited"' "wait not_found output wrong" || { echo "not_found on wait must exit 10, got $rc" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 1 '' "$(herdr_error not_found 'gone')"
run_agent wait 9 wp-a; [[ $rc -eq 10 && "$err" == *"agent_gone"* ]] || { echo "wait on a gone agent must exit 10, got $rc" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent wait *' 1 '' "$(herdr_error server_not_running 'no server')"
run_agent wait 9 wp-a; [[ $rc -eq 1 && "$err" == *"server_not_running"* ]] || { echo "another Herdr error on wait must exit 1, got $rc: $err" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent wait *' 0 '{"type":"pane_list","panes":[]}\n'
run_agent wait 9 wp-a; [[ $rc -eq 65 ]] || { echo "an unexpected wait reply must exit 65, got $rc" >&2; exit 1; }
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent wait *' 137 '' 'killed\n'
run_agent wait 9 wp-a; [[ $rc -eq 70 ]] || { echo "an unexpected Herdr exit on wait must pass 70 through, got $rc" >&2; exit 1; }

# A mismatched agent (pane reused) blocks prompt, wait and observe with 5 before anything is sent.
reset_fake
scenario 'agent get iw9-wp-a' 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json iw9-wp-a pane-z idle)}\n"
for cmd in prompt wait observe; do
  if [[ $cmd == prompt ]]; then run_agent prompt 9 wp-a --file "$prompt_file"; else run_agent "$cmd" 9 wp-a; fi
  [[ $rc -eq 5 && "$err" == *"agent_mismatch"* ]] || { echo "$cmd on a mismatched agent must exit 5, got $rc: $err" >&2; exit 1; }
done
[[ "$(calls_joined)" == 'agent get iw9-wp-a|agent get iw9-wp-a|agent get iw9-wp-a|' ]] || { echo "a mismatch must stop after agent get: $(calls_joined)" >&2; exit 1; }

# Session scoping reaches Herdr through the boundary on every call.
reset_fake
scenario '--session iw-t agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario '--session iw-t agent prompt *' 0 "$(prompted idle)"
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_SESSION=iw-t bash "$agent_sh" prompt 9 wp-a --file "$prompt_file") >/dev/null 2>"$tmp/err"; rc=$?
set -e
[[ $rc -eq 0 && "$(sed -n 2p "$fake_dir/calls.jsonl" | jq -c '.[0:4]' | tr -d '\r')" == '["--session","iw-t","agent","prompt"]' ]] || { echo "session must reach Herdr on prompt: rc=$rc $(cat "$tmp/err")" >&2; exit 1; }

# Nothing above touched git: the dirty package work and the package plumbing are unchanged.
[[ -f "$wp_a/scratch.txt" ]] || { echo "prompt/wait/observe must never touch the package worktrees" >&2; exit 1; }
[[ "$(cd "$repo" && bash "$wp_sh" status 9)" == "$status_before" ]] || { echo "work-packages.sh status must be unchanged" >&2; exit 1; }

# Contracts: outside `cmd_answer` (the user-decision path pinned by tests/test-herdr-answer.sh) no
# key is ever sent by this script, Enter is never typed to "help" a stalled prompt, git stays
# untouched, Herdr is reached only through the boundary, and the skill runs its implementers on
# Herdr (ISSUE-009).
outside_answer() { awk '/^cmd_answer\(\)/ {skip=1} skip && /^}/ {skip=0; next} !skip' "$agent_sh" | grep -v '^[[:space:]]*#'; }
# Captured once, grepped from a variable: a live pipeline into `grep -q` gets EPIPE under pipefail.
outside="$(outside_answer)"
if grep -Eq 'send-keys|send-text|pane run|pane write|--until' <<<"$outside"; then
  echo "herdr-agent.sh must never send keys or text outside cmd_answer and must use Herdr's default settled states" >&2; exit 1
fi
if grep -Eqi "['\"]enter['\"]|key.*enter|enter.*key" <<<"$outside"; then
  echo "herdr-agent.sh must never send Enter outside cmd_answer" >&2; exit 1
fi
if grep -Eq 'git worktree|branch -D|git switch|git checkout|git reset|git clean' "$agent_sh"; then
  echo "herdr-agent.sh must never touch git worktrees or branches" >&2; exit 1
fi
agent_code="$(grep -v '^[[:space:]]*#' "$agent_sh")"
if grep -Eq '\.herdr/|packages/standalone|AppData|CLAUDE_ISSUE_HERDR_BIN|\$CLAUDE_ISSUE_HERDR_SESSION|command -v herdr' <<<"$agent_code"; then
  echo "herdr-agent.sh must reach Herdr only through herdr.sh" >&2; exit 1
fi
grep -Fq 'iw-delivery' "$agent_sh" || { echo "herdr-agent.sh must append the iw-delivery marker" >&2; exit 1; }
grep -Fq 'duplicate_prompt' "$agent_sh" || { echo "herdr-agent.sh must refuse duplicate prompts" >&2; exit 1; }
grep -Fq 'herdr-agent.sh" start <number> <ctx>' "$develop_corpus" || { echo "skills/develop-issue/SKILL.md must start its implementers on Herdr (ISSUE-009)" >&2; exit 1; }
if grep -Eq 'Delegate to `issue-implementer`|Start all `issue-implementer`' "$develop_corpus"; then
  echo "skills/develop-issue/SKILL.md must not run implementers as subagents after the cutover (ISSUE-009)" >&2; exit 1
fi

echo "herdr prompt checks passed"
