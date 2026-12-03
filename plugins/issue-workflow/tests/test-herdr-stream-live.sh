#!/usr/bin/env bash
# Loopback Herdr stream integration test. The unset path is safe in CI.
set -euo pipefail

if [[ -z "${CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_TARGET:-}" || -z "${CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION:-}" ]]; then
  echo 'SKIP herdr-stream-live: LIVE target and session required'
  exit 0
fi

target="$CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_TARGET"
session="$CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION"
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
export CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_TARGET="$target"
export CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION="$session"
gateway="$plugin_root/scripts/herdr-gateway.sh"
remote="$plugin_root/scripts/herdr-remote.sh"
stream="$plugin_root/scripts/herdr-stream.sh"
tmp="$(fixture_tmpdir claude-herdr-stream-live-test)"
export CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS="$tmp/grants"
export CLAUDE_ISSUE_HERDR_STREAM_DIR="$tmp/streams"
label="iw-stream-test-$(date +%s%N)-$$-$RANDOM"
marker="IW_STREAM_TEST_$(date +%s%N)_$RANDOM"
workspace_id=''
response='' rc=0

fail() { echo "herdr-stream-live: $*" >&2; exit 1; }
evidence() { jq -cn --arg step "$1" --arg detail "$2" '{step:$step,detail:$detail,ok:true}'; }
call_gateway() {
  local op="$1"
  shift
  rc=0
  response="$(bash "$gateway" request --contract-version 1 --op "$op" --target "$target" --session "$session" --request-id live "$@")" || rc=$?
  response="${response//$'\r'/}"
  (( rc == 0 )) && jq -e '.ok == true' >/dev/null <<<"$response" || fail "gateway $op failed ($rc): $response"
}
call_stream() {
  rc=0
  response="$(bash "$stream" "$@")" || rc=$?
  response="${response//$'\r'/}"
  (( rc == 0 )) || fail "stream $1 failed ($rc): $response"
}
cleanup() {
  local original_rc=$? id result close_rc=0
  trap - EXIT
  if [[ -z "$workspace_id" ]]; then
    result="$(bash "$gateway" request --contract-version 1 --op workspaces.list --target "$target" --session "$session" 2>/dev/null)" || result=''
    id="$(jq -r --arg label "$label" '.result.workspaces[]? | select(.label == $label) | (.id // .workspace_id) // empty' <<<"$result" 2>/dev/null | head -n 1)"
  else id="$workspace_id"; fi
  if [[ -n "$id" ]]; then
    result="$(bash "$gateway" request --contract-version 1 --op workspace.close --target "$target" --session "$session" --workspace "$id" 2>/dev/null)" || close_rc=$?
    if (( close_rc != 0 )) || ! jq -e '.ok == true and .result.closed == true' >/dev/null 2>&1 <<<"$result"; then
      echo "herdr-stream-live: cleanup failed for $id: $result" >&2
      original_rc=1
    fi
  fi
  rm -rf "$tmp"
  exit "$original_rc"
}
trap cleanup EXIT

printf 'workspace.create %s\nworkspace.close %s\npane.send-text %s\npane.send-keys %s\npane.resize %s\n' "$session" "$session" "$session" "$session" "$session" >"$CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS"

call_gateway workspace.create --label "$label"
workspace_id="$(jq -r '.result.workspace.id // .result.workspace.workspace_id // empty' <<<"$response")"
pane_id="$(jq -r '.result.root_pane.id // .result.root_pane.pane_id // empty' <<<"$response")"
[[ -n "$workspace_id" && -n "$pane_id" ]] || fail "created workspace has no IDs: $response"
# Split this test workspace's root pane so split resize has a neighbour to move.
split_response="$(bash "$remote" exec --target "$target" --session "$session" -- pane split "$pane_id" --direction right --ratio 0.5 --no-focus)" || fail "pane split failed: $split_response"
evidence workspace "$label; workspace=$workspace_id; pane=$pane_id"

call_stream open --target "$target" --session "$session" --pane "$pane_id" --role controller
controller="$(jq -r '.stream_id' <<<"$response")"
[[ -n "$controller" && "$controller" != null ]] || fail "controller stream not opened: $response"
call_stream open --target "$target" --session "$session" --pane "$pane_id" --role observer
observer="$(jq -r '.stream_id' <<<"$response")"
evidence open "controller=$controller; observer=$observer"

call_gateway pane.layout --pane "$pane_id"
before="$(jq -c '.result.layout' <<<"$response")"
call_stream send --stream "$controller" --input-id input.text --text "echo $marker"
jq -e '.type == "input_ack" and .duplicate == false' >/dev/null <<<"$response" || fail "text not acknowledged: $response"
call_stream send --stream "$controller" --input-id input.enter --keys enter
jq -e '.type == "input_ack" and .duplicate == false' >/dev/null <<<"$response" || fail "enter not acknowledged: $response"
evidence input "text and enter acknowledged; stream_id=$controller"

found=0
for (( attempt=0; attempt<20; attempt++ )); do
  call_stream poll --stream "$controller"
  call_stream read --stream "$controller"
  if jq -e --arg marker "$marker" -s 'any(.[]; .type == "output" and (.safe | split("\n") | any(.[]; rtrimstr("\r") == $marker)))' >/dev/null <<<"$response"; then found=1; break; fi
  sleep 1
done
(( found == 1 )) || fail "output marker not found: $response"
output="$response"
evidence output "standalone marker observed; stream_id=$controller"

call_stream send --stream "$controller" --input-id input.enter --keys enter
jq -e '.type == "input_ack" and .duplicate == true' >/dev/null <<<"$response" || fail "duplicate input not acknowledged: $response"
call_stream poll --stream "$controller"
call_stream read --stream "$controller"
count="$(jq -sr --arg marker "$marker" '[.[] | select(.type == "output") | .safe | split("\n")[] | select(rtrimstr("\r") == $marker)] | length' <<<"$response")"
[[ "$count" -eq 1 ]] || fail "marker occurred $count times: $response"
last_seq="$(jq -sr 'map(.seq) | max' <<<"$response")"
call_stream read --stream "$controller" --after-seq "$last_seq"
[[ -z "$response" ]] || fail "replay included old frames: $response"
call_stream read --stream "$controller" --after-seq 1
jq -es 'length > 0 and all(.[]; .seq > 1)' >/dev/null <<<"$response" || fail "reconnect replay failed: $response"
evidence reconnect "duplicate:true; marker_count=$count; replay after seq 1"

if jq -es 'any(.[]; .type == "output" and (.data | contains("\u001b[")) and (.safe | contains("\u001b[")) and ((.safe | contains("\u001b]")) | not))' >/dev/null <<<"$output"; then
  evidence ansi 'SGR present in raw and safe; OSC absent from safe'
else
  fail 'ANSI SGR not observed or OSC remained in safe output'
fi

call_stream resize --stream "$controller" --input-id resize.one --direction right --amount 0.1
jq -e '.type == "resize" and .direction == "right" and .amount == 0.1' >/dev/null <<<"$response" || fail "resize frame invalid: $response"
call_gateway pane.layout --pane "$pane_id"
after="$(jq -c '.result.layout' <<<"$response")"
[[ "$before" != "$after" ]] || fail "pane.layout unchanged after resize: $after"
evidence resize 'split resize changed pane.layout'

rc=0
response="$(bash "$stream" send --stream "$observer" --input-id refused.one --text nope)" || rc=$?
[[ "$rc" -eq 4 ]] && jq -e '.error.code == "observer_read_only"' >/dev/null <<<"$response" || fail "observer input was not refused: $response"
evidence observer 'observer_read_only'

call_stream poll --stream "$observer"
call_stream read --stream "$observer"
if jq -es 'any(.[]; .type == "agent" and .pane_id != null and .agent_status != null)' >/dev/null <<<"$response"; then
  evidence events "agent event; stream_id=$observer"
else
  fail "agent event missing: $response"
fi

call_stream close --stream "$controller"
call_stream close --stream "$observer"
evidence close 'streams closed; workspace closes in exit trap'
