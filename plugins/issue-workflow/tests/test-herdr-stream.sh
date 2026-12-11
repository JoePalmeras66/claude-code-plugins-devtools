#!/usr/bin/env bash
# Offline contract test for the production stream and gateway scripts.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
stream="$plugin_root/scripts/herdr-stream.sh"
gateway="$plugin_root/scripts/herdr-gateway.sh"
fixture="$plugin_root/tests/fixtures/herdr-stream"
tmp="$(fixture_tmpdir claude-herdr-stream-test)"
trap 'rm -rf "$tmp" || true' EXIT
mkdir -p "$tmp/bin" "$tmp/ledger-bin" "$tmp/state"
export CLAUDE_ISSUE_HERDR_STREAM_DIR="$tmp/state"
export CLAUDE_ISSUE_HERDR_STREAM_GATEWAY="$fixture/fake-gateway.sh"
export STREAM_FIXTURE_SCENARIO="$fixture/scenario.json" STREAM_FIXTURE_DIR="$tmp"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
check() { jq -e "$1" "$2" >/dev/null || fail "$3"; }
run_stream() {
  rc=0
  bash "$stream" "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
}
open_stream() {
  run_stream open --target remote --session demo --pane p1 --role "$1" --buffer "${2:-64}" "${@:3}"
  [[ "$rc" -eq 0 ]] || fail "open: $(cat "$tmp/out") $(cat "$tmp/err")"
  stream_id="$(jq -r '.stream_id' "$tmp/out")"
  [[ "$stream_id" == stream.* ]] || fail 'missing stream ID'
}
count_calls() {
  if [[ -f "$tmp/calls.jsonl" ]]; then jq -s --arg op "$1" '[.[] | select(.op == $op)] | length' "$tmp/calls.jsonl"; else echo 0; fi
}
expect_error() {
  [[ "$rc" -eq "$2" ]] || fail "$1 exit: $rc $(cat "$tmp/out")"
  check ".ok == false and .error.code == \"$1\"" "$tmp/out" "$1 response"
}

[[ -x "$fixture/fake-gateway.sh" && -x "$stream" ]] || fail 'stream and fixture must be executable'
bash -n "$stream" "$fixture/fake-gateway.sh"
jq -e '.ledger | length == 2' "$STREAM_FIXTURE_SCENARIO" >/dev/null || fail 'scenario ledger missing'

# The ledger dependency is isolated by sourcing the real stream code and
# pointing its script directory at a temporary read-only ledger fixture.
cat >"$tmp/ledger-bin/execution-ledger.sh" <<'SH'
#!/usr/bin/env bash
[[ "$1" == log && "$2" == 432 ]] || exit 2
jq -c '.ledger[]' "$STREAM_FIXTURE_SCENARIO"
SH
chmod +x "$tmp/ledger-bin/execution-ledger.sh"
poll_with_ledger() {
  rc=0
  ( source "$stream"; stream_script_dir="$tmp/ledger-bin"; stream_main poll --stream "$1" --ledger-issue 432 ) >"$tmp/out" 2>"$tmp/err" || rc=$?
}

open_stream controller
main_id="$stream_id"
cp "$tmp/out" "$tmp/all-frames.jsonl"
poll_with_ledger "$main_id"
[[ "$rc" -eq 0 ]] || fail "poll: $(cat "$tmp/err")"
cat "$tmp/out" >>"$tmp/all-frames.jsonl"
jq -se 'any(.[]; .type == "output" and (.data | contains("\u001b[31mred")) and (.data | contains("\u001b]52;")) and (.safe | contains("\u001b[31mred")))' "$tmp/out" >/dev/null || fail 'ANSI output missing'
jq -se 'any(.[]; .type == "output" and (.safe | contains("title") | not) and (.safe | contains("\u001b]0;") | not) and (.safe | contains("\u001b]52;") | not) and (.safe | contains("private") | not) and (.safe | contains("\u001b[2J") | not) and (.safe | contains("\u0001") | not))' "$tmp/out" >/dev/null || fail 'unsafe terminal control remained'
jq -se '[.[] | select(.type == "workflow") | .ledger_seq] == [1,2] and any(.[]; .type == "agent" and .agent_status == "working")' "$tmp/out" >/dev/null || fail 'agent or ledger events missing'
: >"$tmp/changed-agents"
run_stream poll --stream "$main_id"
[[ "$rc" -eq 0 ]] || fail 'agent change poll failed'
cat "$tmp/out" >>"$tmp/all-frames.jsonl"
jq -e 'select(.type == "agent" and .agent_status == "done")' "$tmp/out" >/dev/null || fail 'agent status change missing'

run_stream send --stream "$main_id" --input-id key1 --text 'echo hello'
[[ "$rc" -eq 0 ]] || fail "send: $(cat "$tmp/out")"
cat "$tmp/out" >>"$tmp/all-frames.jsonl"
check '.type == "input_ack" and .duplicate == false' "$tmp/out" 'send acknowledgment missing'
[[ "$(count_calls pane.send-text)" == 1 ]] || fail 'send did not reach gateway once'
jq -se 'all(.[]; .version == "1" and .session_id == "" and .action_id == "")' "$tmp/calls.jsonl" >/dev/null || fail 'v1 gateway arguments changed'
run_stream send --stream "$main_id" --input-id key1 --text 'echo hello'
[[ "$rc" -eq 0 ]] || fail 'duplicate send failed'
cat "$tmp/out" >>"$tmp/all-frames.jsonl"
check '.duplicate == true' "$tmp/out" 'duplicate acknowledgment missing'
# A fresh process reconnects to the existing stream without opening a new one.
run_stream read --stream "$main_id" --after-seq 1
[[ "$rc" -eq 0 ]] || fail 'reconnect read failed'
jq -se 'all(.[]; .seq > 1)' "$tmp/out" >/dev/null || fail 'replay returned old frames'
run_stream send --stream "$main_id" --input-id key1 --text 'echo hello'
[[ "$rc" -eq 0 ]] || fail 'reconnect duplicate failed'
cat "$tmp/out" >>"$tmp/all-frames.jsonl"
check '.duplicate == true' "$tmp/out" 'reconnect did not deduplicate'
[[ "$(count_calls pane.send-text)" == 1 ]] || fail 'duplicate input reached gateway'

run_stream send --stream "$main_id" --input-id key2 --keys enter,ctrl-c
[[ "$rc" -eq 0 ]] || fail 'key send failed'
cat "$tmp/out" >>"$tmp/all-frames.jsonl"
[[ "$(count_calls pane.send-keys)" == 1 ]] || fail 'key input missing'
run_stream resize --stream "$main_id" --input-id resize1 --direction left --amount 0.25
[[ "$rc" -eq 0 ]] || fail "resize: $(cat "$tmp/out")"
cat "$tmp/out" >>"$tmp/all-frames.jsonl"
check '.type == "resize" and .layout == {width:60,height:24} and .direction == "left" and .amount == 0.25' "$tmp/out" 'resize layout missing'
[[ "$(count_calls pane.resize)" == 1 ]] || fail 'resize did not reach gateway once'
jq -se 'all(.[]; .contract == "herdr-stream" and .version == 1 and (.stream_id | type == "string") and (.seq | type == "number") and (.status | IN("open","degraded","resync_required","closed"))) and ([.[].seq] == [range(1; length+1)]) and any(.[]; .type == "output") and any(.[]; .type == "agent") and any(.[]; .type == "workflow")' "$tmp/all-frames.jsonl" >/dev/null || fail 'frames have missing fields or nonconsecutive sequence'
jq -se 'all(.[]; .version == "1" and .session_id == "" and .action_id == "")' "$tmp/calls.jsonl" >/dev/null || fail 'v1 gateway arguments changed after input and resize'
check 'has("session_id") | not' "$tmp/state/$main_id.json" 'v1 stream state changed'
open_stream controller 64 --session-id sid1
v2_id="$stream_id"
check '.type == "opened" and .session_id == "sid1"' "$tmp/out" 'v2 opened frame missing session id'
check '.session_id == "sid1"' "$tmp/state/$v2_id.json" 'v2 session id not stored'
run_stream poll --stream "$v2_id"
[[ "$rc" -eq 0 ]] || fail 'v2 poll failed'
run_stream send --stream "$v2_id" --input-id v2text --text 'echo hello'
[[ "$rc" -eq 0 ]] || fail 'v2 text send failed'
run_stream send --stream "$v2_id" --input-id v2text --text 'echo hello'
check '.duplicate == true' "$tmp/out" 'v2 duplicate acknowledgment missing'
run_stream send --stream "$v2_id" --input-id v2keys --keys enter,ctrl-c
[[ "$rc" -eq 0 ]] || fail 'v2 keys send failed'
run_stream resize --stream "$v2_id" --input-id v2resize --direction left --amount 0.25
[[ "$rc" -eq 0 ]] || fail 'v2 resize failed'
jq -se 'all(.[]; .version == "2" and .session_id == "sid1") and ([.[] | select(.op == "pane.send-text" and .action_id == "v2text")] | length) == 1 and any(.[]; .op == "pane.send-keys" and .action_id == "v2keys") and any(.[]; .op == "pane.resize" and .action_id == "v2resize") and all(.[] | select(.op == "pane.read" or .op == "agents.list" or .op == "pane.layout"); .action_id == "")' < <(jq -c 'select(.version == "2")' "$tmp/calls.jsonl") >/dev/null || fail 'v2 gateway arguments incorrect'
run_stream open --target remote --session demo --pane p1 --role controller --session-id ''
expect_error invalid_argument 2
run_stream open --target remote --session demo --pane p1 --role controller --session-id 'bad value'
expect_error invalid_argument 2

open_stream observer
observer_id="$stream_id"
before="$(wc -l <"$tmp/calls.jsonl")"
run_stream send --stream "$observer_id" --input-id denied1 --text hello
expect_error observer_read_only 4
run_stream resize --stream "$observer_id" --input-id denied2 --direction left --amount 0.25
expect_error observer_read_only 4
[[ "$(wc -l <"$tmp/calls.jsonl")" -eq "$before" ]] || fail 'observer called gateway'

# A failed gateway call creates a degraded error frame.
echo pane.read >"$tmp/fail-op"
run_stream poll --stream "$main_id"
[[ "$rc" -eq 0 ]] || fail 'poll failed instead of emitting error'
jq -e 'select(.type == "error" and .status == "degraded" and .code == "herdr_unavailable" and .retryable == true)' "$tmp/out" >/dev/null || fail 'degraded error frame missing'
rm "$tmp/fail-op"

open_stream controller 4
small_id="$stream_id"
for n in {1..10}; do
  run_stream send --stream "$small_id" --input-id "overflow$n" --text hello
  [[ "$rc" -eq 0 ]] || fail "overflow send $n failed"
done
check '.frames | length <= 4' "$tmp/state/$small_id.json" 'buffer bound exceeded'
check '([.frames[] | select(.type == "overflow")] | length) == 1 and .status == "resync_required"' "$tmp/state/$small_id.json" 'overflow marker missing'
run_stream read --stream "$small_id" --after-seq 0
[[ "$rc" -eq 0 ]] || fail 'overflow read failed'
# Sequence zero starts a fresh read of retained frames. A gap requires an
# established cursor older than the first retained frame.
jq -se 'length > 0 and all(.[]; .seq > 0 and .type != "gap")' "$tmp/out" >/dev/null || fail 'read from sequence zero did not return retained frames'
run_stream read --stream "$small_id" --after-seq 1
[[ "$rc" -eq 0 ]] || fail 'older-cursor read failed'
jq -se 'any(.[]; .type == "gap" and .status == "resync_required" and .after_seq == 1 and .oldest_seq > 2)' "$tmp/out" >/dev/null || fail 'older cursor did not report gap'
run_stream read --stream "$small_id" --ack 999
[[ "$rc" -eq 0 ]] || fail 'ack failed'
check '.frames | length == 0' "$tmp/state/$small_id.json" 'ack did not free frames'

open_stream controller
journal_id="$stream_id"
jq '.journal = [range(0;1024) | "reserved-" + tostring]' "$tmp/state/$journal_id.json" >"$tmp/journal.json"
mv "$tmp/journal.json" "$tmp/state/$journal_id.json"
before="$(wc -l <"$tmp/calls.jsonl")"
run_stream send --stream "$journal_id" --input-id beyond-limit --text hello
expect_error input_journal_full 5
[[ "$(wc -l <"$tmp/calls.jsonl")" -eq "$before" ]] || fail 'full journal sent input'

# Case workflow_v2_frames: with a session id, poll --ledger-issue reads workflow.status
# through gateway v2 (no local ledger read) and emits a frame only on a status change.
cat >"$tmp/wf-gateway.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
args=("$@") issue='' op='' version='' session_id=''
for ((i=1; i<${#args[@]}; i+=2)); do
  case "${args[i]}" in --op) op="${args[i+1]}" ;; --issue) issue="${args[i+1]}" ;; --contract-version) version="${args[i+1]}" ;; --session-id) session_id="${args[i+1]}" ;; esac
done
[[ "$op" == workflow.status ]] || exec bash "$WF_FAKE_GATEWAY" "$@"
jq -cn --arg op "$op" --arg version "$version" --arg session_id "$session_id" --arg issue "$issue" '{op:$op,version:$version,session_id:$session_id,issue:$issue}' >>"$STREAM_FIXTURE_DIR/wf-calls.jsonl"
jq -cn --argjson version "$version" --slurpfile status "$STREAM_FIXTURE_DIR/wf-status.json" '{contract:"herdr-remote-gateway",version:$version,op:"workflow.status",ok:true,result:$status[0]}'
SH
chmod +x "$tmp/wf-gateway.sh"
mkdir -p "$tmp/wf-ledger-bin"
printf '#!/usr/bin/env bash\necho called >>"$STREAM_FIXTURE_DIR/wf-ledger-called"\n' >"$tmp/wf-ledger-bin/execution-ledger.sh"
chmod +x "$tmp/wf-ledger-bin/execution-ledger.sh"
wf_poll() {
  rc=0
  ( source "$stream"; stream_script_dir="$tmp/wf-ledger-bin"; stream_gateway="$tmp/wf-gateway.sh"; stream_main poll --stream "$1" --ledger-issue 434 ) >"$tmp/out" 2>"$tmp/err" || rc=$?
}
export WF_FAKE_GATEWAY="$fixture/fake-gateway.sh"
write_status() {
  jq -cn --arg status "$1" --arg phase "$2" --argjson seq "$3" '{contract:"issue-workflow-status",version:1,issue:434,runId:"run-434",mode:"AUTO",status:$status,phase:$phase,ledgerSeq:$seq}' >"$tmp/wf-status.json"
}
open_stream observer 64 --session-id sidwf
wf_id="$stream_id"
write_status running implementation 7
wf_poll "$wf_id"
[[ "$rc" -eq 0 ]] || fail "workflow_v2_frames: poll failed $(cat "$tmp/out") $(cat "$tmp/err")"
jq -se '[.[] | select(.type == "workflow")] | length == 1 and (.[0] | .issue == 434 and .run_id == "run-434" and .status == "running" and .state == "running" and .phase == "implementation" and .ledger_seq == 7 and .contract == "herdr-stream" and .stream_id != null)' "$tmp/out" >/dev/null || fail 'workflow_v2_frames: first workflow frame missing run_id/status'
jq -se 'length == 1 and .[0].version == "2" and .[0].session_id == "sidwf" and .[0].issue == "434"' "$tmp/wf-calls.jsonl" >/dev/null || fail 'workflow_v2_frames: workflow.status not read through gateway v2'
[[ ! -e "$tmp/wf-ledger-called" ]] || fail 'workflow_v2_frames: v2 stream read the local ledger'
wf_poll "$wf_id"
[[ "$rc" -eq 0 ]] || fail 'workflow_v2_frames: unchanged poll failed'
jq -se '[.[] | select(.type == "workflow")] | length == 0' "$tmp/out" >/dev/null || fail 'workflow_v2_frames: frame emitted on unchanged status'
write_status running verification 7
wf_poll "$wf_id"
jq -se '[.[] | select(.type == "workflow")] | length == 1 and .[0].phase == "verification"' "$tmp/out" >/dev/null || fail 'workflow_v2_frames: phase change not emitted'
write_status running verification 8
wf_poll "$wf_id"
jq -se '[.[] | select(.type == "workflow")] | length == 1 and .[0].ledger_seq == 8' "$tmp/out" >/dev/null || fail 'workflow_v2_frames: ledgerSeq change not emitted'
write_status failed verification 8
wf_poll "$wf_id"
jq -se '[.[] | select(.type == "workflow")] | length == 1 and .[0].status == "failed" and .[0].run_id == "run-434"' "$tmp/out" >/dev/null || fail 'workflow_v2_frames: status change not emitted'
[[ ! -e "$tmp/wf-ledger-called" ]] || fail 'workflow_v2_frames: v2 stream read the local ledger'
jq -e '.frame.types.workflow == ["issue","ledger_seq","phase","state","run_id","status"]' "$plugin_root/herdr-stream-contract.json" >/dev/null || fail 'workflow_v2_frames: contract fields missing'
echo 'workflow_v2_frames: PASS'

# Exercise the real gateway transport with a fake ssh executable on PATH.
cat >"$tmp/bin/ssh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
jq -cn '$ARGS.positional' --args -- "$@" >>"$STREAM_FIXTURE_DIR/ssh-calls.jsonl"
while [[ "${1:-}" == -o ]]; do shift 2; done
[[ "${1:-}" == remote && "${2:-}" == herdr ]] || exit 255
shift 2
case "$*" in
  --version) echo 'herdr 0.9.1' ;;
  '--session demo pane send-text p1 echo hello') echo '{"type":"ok"}' ;;
  '--session demo pane read p1 --source recent --format ansi --lines 2000') printf '\033[32mroundtrip\033[0m\n' ;;
  '--session demo agent list') echo '{"result":{"agents":[]}}' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$tmp/bin/ssh"
export PATH="$tmp/bin:$PATH" CLAUDE_ISSUE_SSH_BIN="$tmp/bin/ssh"
export CLAUDE_ISSUE_HERDR_STREAM_GATEWAY="$gateway"
export CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS="$tmp/grants"
printf 'host remote\npane.send-text demo\n' >"$tmp/grants"
open_stream controller
real_id="$stream_id"
run_stream send --stream "$real_id" --input-id live1 --text 'echo hello'
[[ "$rc" -eq 0 ]] || fail "real gateway send: $(cat "$tmp/out") $(cat "$tmp/err")"
run_stream poll --stream "$real_id"
[[ "$rc" -eq 0 ]] || fail "real gateway poll: $(cat "$tmp/out") $(cat "$tmp/err")"
jq -e 'select(.type == "output" and (.data | contains("\u001b[32mroundtrip")))' "$tmp/out" >/dev/null || fail 'real gateway read missing'
jq -se 'any(.[]; .[-4:] == ["pane","send-text","p1","echo hello"]) and any(.[]; .[-9:] == ["pane","read","p1","--source","recent","--format","ansi","--lines","2000"])' "$tmp/ssh-calls.jsonl" >/dev/null || fail 'SSH send/read argv missing'
before="$(wc -l <"$tmp/ssh-calls.jsonl")"
printf 'host remote\n' >"$tmp/grants"
run_stream send --stream "$real_id" --input-id live2 --text 'echo hello'
[[ "$rc" -eq 7 ]] || fail 'missing grant did not fail send'
jq -e 'select(.type == "error" and .code == "unauthorized" and .status == "degraded")' "$tmp/out" >/dev/null || fail 'unauthorized error frame missing'
[[ "$(wc -l <"$tmp/ssh-calls.jsonl")" -eq "$before" ]] || fail 'unauthorized action reached SSH'

if grep -Eiq 'nc[[:space:]]+-l|socat|ssh[[:space:]]+-(L|R|D)' "$stream"; then fail 'stream contains a listener or port forward'; fi
echo 'test-herdr-stream: PASS'
