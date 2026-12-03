#!/usr/bin/env bash
# Scenario-backed gateway. All state and call records live under the caller's temp dir.
set -euo pipefail

scenario="${STREAM_FIXTURE_SCENARIO:?}"
fixture_dir="${STREAM_FIXTURE_DIR:?}"
[[ "${1:-}" == request ]] || exit 2
shift
op='' target='' session='' pane='' text='' keys='' direction='' amount=''
while (( $# )); do
  (( $# >= 2 )) || exit 2
  case "$1" in
    --op) op="$2" ;; --target) target="$2" ;; --session) session="$2" ;;
    --pane) pane="$2" ;; --text) text="$2" ;; --keys) keys="$2" ;;
    --direction) direction="$2" ;; --amount) amount="$2" ;;
    --contract-version|--request-id|--format|--lines) ;;
    *) exit 2 ;;
  esac
  shift 2
done
jq -cn --arg op "$op" --arg target "$target" --arg session "$session" \
  --arg pane "$pane" --arg text "$text" --arg keys "$keys" \
  --arg direction "$direction" --arg amount "$amount" \
  '{op:$op,target:$target,session:$session,pane:$pane,text:$text,keys:$keys,direction:$direction,amount:$amount}' >>"$fixture_dir/calls.jsonl"
if [[ -f "$fixture_dir/fail-op" && "$(cat "$fixture_dir/fail-op")" == "$op" ]]; then
  jq -cn '{ok:false,error:{code:"herdr_unavailable",message:"fixture failure"}}'
  exit 16
fi
case "$op" in
  pane.read) result="$(jq -c '{text:.output,format:"ansi"}' "$scenario")" ;;
  agents.list)
    if [[ -f "$fixture_dir/changed-agents" ]]; then
      result="$(jq -c '{agents:.changed_agents}' "$scenario")"
    else
      result="$(jq -c '{agents:.agents}' "$scenario")"
    fi ;;
  pane.layout)
    if [[ -f "$fixture_dir/resized" ]]; then
      result="$(jq -c '{layout:.layout_after}' "$scenario")"
    else
      result="$(jq -c '{layout:.layout_before}' "$scenario")"
    fi ;;
  pane.resize) : >"$fixture_dir/resized"; result='{"accepted":true}' ;;
  pane.send-text|pane.send-keys) result='{"accepted":true}' ;;
  *) jq -cn '{ok:false,error:{code:"unknown_operation"}}'; exit 11 ;;
esac
jq -cn --arg op "$op" --argjson result "$result" \
  '{contract:"herdr-remote-gateway",version:1,op:$op,ok:true,result:$result}'
