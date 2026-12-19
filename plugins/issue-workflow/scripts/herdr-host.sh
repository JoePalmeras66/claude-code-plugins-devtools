#!/usr/bin/env bash
# Forced-command entry point. The SSH key supplies identity; the client supplies data only.
set -euo pipefail
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$script_dir/herdr-access.sh"
gateway="$script_dir/herdr-gateway.sh"
remote_workflow="$script_dir/remote-workflow.sh"
remote_queue="$script_dir/remote-queue.sh"
contract="$script_dir/../herdr-gateway-contract.json"
id=''; op=''; request_id=''; session=''; sid=''; action_id=''; binding=''
code_exit() {
  case "$1" in
    unsupported_version) echo 10;; unknown_operation) echo 11;; invalid_argument) echo 12;; unauthenticated) echo 13;; unauthorized) echo 14;; private_transport_required) echo 15;; herdr_unavailable) echo 16;; not_found) echo 17;; access_revoked) echo 19;; access_expired) echo 20;; action_binding_mismatch) echo 21;; approval_required) echo 22;; session_mismatch) echo 23;; action_uncertain) echo 24;; workflow_active) echo 25;; workflow_not_active) echo 26;; unsupported_in_mode) echo 27;; orchestrator_busy) echo 28;; workflow_unconfigured) echo 29;; repo_not_allowed) echo 30;; stale_revision) echo 31;; job_started) echo 32;; job_terminal) echo 33;; queue_unavailable) echo 34;; queue_refused) echo 35;; *) echo 18;;
  esac
}
audit() {
  local decision="$1" code="$2" record
  record="$(jq -cn --arg id "$id" --arg op "$op" --arg action "$action_id" --arg binding "$binding" --arg decision "$decision" --arg code "$code" '{identity:$id,op:$op,action_id:$action,binding:$binding,decision:$decision,code:$code}')"
  access_audit "$record" >/dev/null
}
fail() {
  local code="$1" rc
  rc="$(code_exit "$code")"
  audit deny "$code" || { code=herdr_error; rc=18; }
  jq -cn --arg id "$(printf '%s' "$request_id" | access_redact)" --arg op "$op" --arg code "$code" '{contract:"herdr-remote-gateway",version:2,request_id:$id,op:$op,ok:false,error:{code:$code,message:$code}}' | access_redact
  exit "$rc"
}
succeed() {
  local result="$1" duplicate="${2:-false}" decision=allow
  [[ "$duplicate" == false ]] || decision=duplicate
  audit "$decision" '' || fail herdr_error
  jq -cn --arg id "$(printf '%s' "$request_id" | access_redact)" --arg op "$op" --argjson result "$result" --argjson duplicate "$duplicate" '{contract:"herdr-remote-gateway",version:2,request_id:$id,op:$op,ok:true,result:$result} + (if $duplicate then {duplicate:true} else {} end)'
}
safe_name() { [[ -n "$1" && "$1" =~ ^[A-Za-z0-9._@:-]+$ ]]; }
safe_value() { [[ -n "$1" && "$1" != *[$'\r\n\t'^\&\|\"\<\>\%]* ]]; }
safe_text() { safe_value "$1" && { [[ "$1" =~ ^[A-Za-z0-9._@:-]+$ ]] || [[ "$1" =~ ^echo\ [A-Za-z0-9\ ._@:=/-]+$ ]]; }; }
[[ $# == 2 && "$1" == --identity ]] || fail invalid_argument
id="$2"
access_valid_id "$id" || fail unauthenticated
# The remote-bin word is fixed syntax, never a command to execute.
original="${SSH_ORIGINAL_COMMAND:-}"
[[ "$original" =~ ^[A-Za-z0-9._-]+\ v2\ [A-Za-z0-9_-]+$ ]] || fail invalid_argument
encoded="${original##* }"
(( ${#encoded} <= 16384 )) || fail invalid_argument
encoded="${encoded//-/+}"; encoded="${encoded//_//}"
while (( ${#encoded} % 4 )); do encoded+='='; done
request="$(printf '%s' "$encoded" | base64 -d 2>/dev/null)" || fail invalid_argument
jq -e 'type=="object" and .version==2 and (.op|type=="string") and (.session|type=="string") and (.session_id|type=="string") and (.action_id|type=="string") and (.request_id|type=="string") and (.args|type=="object") and ((keys_unsorted) | all(. == "version" or . == "op" or . == "session" or . == "session_id" or . == "action_id" or . == "request_id" or . == "args"))' <<<"$request" >/dev/null 2>&1 || fail invalid_argument
op="$(jq -r '.op' <<<"$request")"; session="$(jq -r '.session' <<<"$request")"; sid="$(jq -r '.session_id' <<<"$request")"; action_id="$(jq -r '.action_id' <<<"$request")"; request_id="$(jq -r '.request_id' <<<"$request")"
for value in "$op" "$session" "$sid" "$action_id" "$request_id"; do [[ -z "$value" ]] || safe_name "$value" || fail invalid_argument; done
safe_name "$op" && safe_name "$session" || fail invalid_argument
[[ -z "$action_id" || ${#action_id} -le 128 ]] || fail invalid_argument
kind="$(jq -r --arg op "$op" '.operations[] | select(.op==$op) | .kind' "$contract")"
[[ "$op" == session.connect || -n "$kind" ]] || fail unknown_operation
# Validate argument shape before using any value as a gateway option.
case "$op" in
  session.connect) allowed='["resume"]';;
  pane.read) allowed='["pane","format","lines"]';;
  pane.layout) allowed='["pane"]';;
  workspace.create) allowed='["label"]';;
  pane.run|pane.send-text) allowed='["pane","text"]';;
  pane.send-keys) allowed='["pane","keys"]';;
  pane.resize) allowed='["pane","direction","amount"]';;
  workspace.close) allowed='["workspace"]';;
  workflow.issues) allowed='[]';;
  workflow.status) allowed='["issue"]';;
  workflow.log) allowed='["issue","ref","lines"]';;
  workflow.start) allowed='["issue","mode","pane"]';;
  workflow.pause|workflow.resume) allowed='["issue","pane"]';;
  queue.list) allowed='["repo"]';;
  queue.events) allowed='["repo","after_seq"]';;
  queue.enqueue) allowed='["repo","issue","mode","priority"]';;
  queue.prioritize) allowed='["repo","job","revision","priority"]';;
  queue.pause|queue.resume|queue.cancel) allowed='["repo","job","revision"]';;
  *) allowed='[]';;
esac
jq -e --argjson allowed "$allowed" '.args | all(to_entries[]; (.key as $k | $allowed | index($k)) != null and (.value|type)=="string")' <<<"$request" >/dev/null 2>&1 || fail invalid_argument
args=()
for key in workspace pane label text format lines keys direction amount issue mode ref repo job revision priority after_seq; do
  value="$(jq -r --arg key "$key" '.args[$key] // empty' <<<"$request")"
  [[ -z "$value" ]] && continue
  case "$key" in
    text) safe_text "$value" || fail invalid_argument;;
    format) [[ "$value" == text || "$value" == ansi ]] || fail invalid_argument;;
    lines) [[ "$value" =~ ^[1-9][0-9]{0,3}$ ]] && (( 10#$value <= 2000 )) || fail invalid_argument;;
    keys) [[ "$value" =~ ^(enter|esc|tab|backspace|up|down|left|right|ctrl-c)(,(enter|esc|tab|backspace|up|down|left|right|ctrl-c))*$ ]] || fail invalid_argument;;
    direction) [[ "$value" == left || "$value" == right || "$value" == up || "$value" == down ]] || fail invalid_argument;;
    amount) [[ "$value" =~ ^0\.[0-9]+$ ]] && awk -v a="$value" 'BEGIN {exit !(a>=0.01 && a<=0.9)}' || fail invalid_argument;;
    issue) [[ "$value" =~ ^[1-9][0-9]{0,8}$ ]] || fail invalid_argument;;
    mode) [[ "$value" == APPROVE || "$value" == AUTO ]] || fail invalid_argument;;
    ref) [[ "$value" =~ ^[A-Za-z0-9._/-]{1,200}$ && "$value" != *..* ]] || fail invalid_argument;;
    repo) [[ "$value" =~ ^[A-Za-z0-9._-]{1,100}/[A-Za-z0-9._-]{1,100}$ ]] || fail invalid_argument;;
    job) [[ "$value" =~ ^q-[0-9a-f]{16}$ ]] || fail invalid_argument;;
    revision) [[ "$value" =~ ^[1-9][0-9]{0,8}$ ]] || fail invalid_argument;;
    priority) [[ "$value" =~ ^P[0-3]$ ]] || fail invalid_argument;;
    after_seq) [[ "$value" =~ ^(0|[1-9][0-9]{0,8})$ ]] || fail invalid_argument;;
    *) safe_name "$value" || fail invalid_argument;;
  esac
  args+=("--$key" "$value")
done
# Match the gateway's required fields before an action can be reserved.
case "$op" in
  pane.read|pane.layout|pane.run|pane.send-text|pane.send-keys|pane.resize)
    [[ -n "$(jq -r '.args.pane // empty' <<<"$request")" ]] || fail invalid_argument ;;
esac
case "$op" in
  pane.run|pane.send-text) [[ -n "$(jq -r '.args.text // empty' <<<"$request")" ]] || fail invalid_argument ;;
  pane.send-keys) [[ -n "$(jq -r '.args.keys // empty' <<<"$request")" ]] || fail invalid_argument ;;
  pane.resize)
    [[ -n "$(jq -r '.args.direction // empty' <<<"$request")" && -n "$(jq -r '.args.amount // empty' <<<"$request")" ]] || fail invalid_argument ;;
  workspace.create) [[ -n "$(jq -r '.args.label // empty' <<<"$request")" ]] || fail invalid_argument ;;
  workspace.close) [[ -n "$(jq -r '.args.workspace // empty' <<<"$request")" ]] || fail invalid_argument ;;
  workflow.status|workflow.log|workflow.start|workflow.pause|workflow.resume)
    [[ -n "$(jq -r '.args.issue // empty' <<<"$request")" ]] || fail invalid_argument ;;
esac
case "$op" in
  workflow.log) [[ -n "$(jq -r '.args.ref // empty' <<<"$request")" ]] || fail invalid_argument ;;
  workflow.start) [[ -n "$(jq -r '.args.mode // empty' <<<"$request")" && -n "$(jq -r '.args.pane // empty' <<<"$request")" ]] || fail invalid_argument ;;
  workflow.pause|workflow.resume) [[ -n "$(jq -r '.args.pane // empty' <<<"$request")" ]] || fail invalid_argument ;;
esac
case "$op" in
  queue.enqueue)
    [[ -n "$(jq -r '.args.repo // empty' <<<"$request")" && -n "$(jq -r '.args.issue // empty' <<<"$request")" && -n "$(jq -r '.args.mode // empty' <<<"$request")" ]] || fail invalid_argument ;;
  queue.prioritize)
    [[ -n "$(jq -r '.args.priority // empty' <<<"$request")" ]] || fail invalid_argument ;;
esac
case "$op" in
  queue.prioritize|queue.pause|queue.resume|queue.cancel)
    [[ -n "$(jq -r '.args.repo // empty' <<<"$request")" && -n "$(jq -r '.args.job // empty' <<<"$request")" && -n "$(jq -r '.args.revision // empty' <<<"$request")" ]] || fail invalid_argument ;;
esac
# Identity, session, role, grants, approval, then reserve.
identity_result="$(access_check_identity "$id")" || fail "$(jq -r '.error' <<<"$identity_result")"
if [[ "$op" == session.connect ]]; then
  [[ -z "$sid$action_id" ]] || fail invalid_argument
  resume="$(jq -r '.args.resume // empty' <<<"$request")"
  [[ -z "$resume" ]] || safe_name "$resume" || fail invalid_argument
  connect_result="$(access_session_connect "$id" "$session" "$resume")" || fail "$(jq -r '.error' <<<"$connect_result")"
  succeed "$connect_result"
  exit 0
fi
[[ -n "$sid" ]] || fail invalid_argument
session_record="$(access_read sessions | jq -c --arg sid "$sid" '.[$sid] // null')" || fail herdr_error
[[ "$session_record" != null && "$(jq -r '.identity' <<<"$session_record")" == "$id" && "$(jq -r '.herdr_session' <<<"$session_record")" == "$session" ]] || fail session_mismatch
role_result="$(access_authorize "$id" "$op" "$session")" || fail "$(jq -r '.error' <<<"$role_result")"
if [[ "$kind" == action ]]; then
  [[ -n "$action_id" ]] && access_valid_action "$action_id" || fail invalid_argument
  grants="${CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS:-}"
  [[ -n "$grants" && -r "$grants" ]] && awk -v o="$op" -v s="$session" '$1==o && $2==s && NF==2 {found=1} END {exit !found}' "$grants" || fail unauthorized
  fields="$(jq -c --arg op "$op" '.binding_fields[$op]' "$ACCESS_CONTRACT")"
  binding_json="$(jq -cS --argjson fields "$fields" '{session:.session,pane_id:(.args.pane // null),workspace_id:(.args.workspace // null),label:(.args.label // null),command:(.args.text // null),text:(.args.text // null),keys:(.args.keys // null),direction:(.args.direction // null),amount:(.args.amount // null),issue:(.args.issue // null),mode:(.args.mode // null),repo:(.args.repo // null),job_id:(.args.job // null),revision:(.args.revision // null),priority:(.args.priority // null)} | with_entries(select(.key as $k | $fields | index($k) != null))' <<<"$request")" || fail invalid_argument
  binding="$(printf '%s\n' "$binding_json" | access_hash)" || fail herdr_error
  old="$(access_read actions | jq -c --arg id "$id" --arg action "$action_id" '.[$id][$action] // null')" || fail herdr_error
  if [[ "$old" != null ]]; then
    [[ "$(jq -r '.binding' <<<"$old")" == "$binding" ]] || fail action_binding_mismatch
    [[ "$(jq -r '.state' <<<"$old")" != reserved ]] || fail action_uncertain
    succeed "$(jq -c '.result' <<<"$old")" true
    exit 0
  fi
  if jq -e --arg op "$op" '.approval_required | index($op) != null' "$ACCESS_CONTRACT" >/dev/null; then
    approval_result="$(access_approval_consume "$id" "$action_id" "$binding")" || fail "$(jq -r '.error' <<<"$approval_result")"
  fi
  reserve="$(access_action_reserve "$id" "$action_id" "$binding")" || fail "$(jq -r '.error' <<<"$reserve")"
  if [[ "$(jq -r '.duplicate' <<<"$reserve")" == true ]]; then
    succeed "$(jq -c '.result' <<<"$reserve")" true
    exit 0
  fi
fi
if [[ "$op" == workflow.* ]]; then
  workflow_args=("${op#workflow.}")
  [[ "$op" == workflow.issues ]] || workflow_args+=("$(jq -r '.args.issue' <<<"$request")")
  case "$op" in
    workflow.log)
      workflow_args+=("$(jq -r '.args.ref' <<<"$request")")
      value="$(jq -r '.args.lines // empty' <<<"$request")"
      [[ -z "$value" ]] || workflow_args+=(--lines "$value") ;;
    workflow.start) workflow_args+=(--mode "$(jq -r '.args.mode' <<<"$request")" --pane "$(jq -r '.args.pane' <<<"$request")") ;;
    workflow.pause|workflow.resume) workflow_args+=(--pane "$(jq -r '.args.pane' <<<"$request")") ;;
  esac
  out="$(bash "$remote_workflow" "${workflow_args[@]}" 2>&1)" && rc=0 || rc=$?
elif [[ "$op" == queue.* ]]; then
  # Stateless queue adapter; the queue event id is bound to identity and action id.
  queue_args=("${op#queue.}")
  for key in repo issue mode priority job revision after_seq; do
    value="$(jq -r --arg key "$key" '.args[$key] // empty' <<<"$request")"
    [[ -z "$value" ]] || queue_args+=("--${key//_/-}" "$value")
  done
  if [[ "$kind" == action ]]; then
    event_id="rq-$(printf '%s\n%s\n' "$id" "$action_id" | access_hash | cut -c1-40)" || fail herdr_error
    [[ "$event_id" =~ ^rq-[0-9a-f]{40}$ ]] || fail herdr_error
    queue_args+=(--event-id "$event_id")
  fi
  out="$(bash "$remote_queue" "${queue_args[@]}" 2>&1)" && rc=0 || rc=$?
else
  gateway_args=(request --contract-version 1 --op "$op" --target local --request-id "$request_id")
  [[ "$op" == capabilities || "$op" == sessions.list ]] || gateway_args+=(--session "$session")
  out="$(bash "$gateway" "${gateway_args[@]}" "${args[@]}")" && rc=0 || rc=$?
fi
out="$(printf '%s' "$out" | access_redact)"
if (( rc != 0 )); then
  code="$(jq -r 'if (.error | type) == "object" then .error.code // "herdr_error" else .error // "herdr_error" end' <<<"$out" 2>/dev/null)" || code=herdr_error
  if [[ "$kind" == action ]]; then access_action_finish "$id" "$action_id" failed "$(jq -cn --arg code "$code" '{error:{code:$code}}')" >/dev/null || fail herdr_error; fi
  fail "$code"
fi
if [[ "$op" == workflow.* || "$op" == queue.* ]]; then result="$(jq -c . <<<"$out")" || fail herdr_error
else result="$(jq -c '.result' <<<"$out")" || fail herdr_error; fi
if [[ "$kind" == action ]]; then access_action_finish "$id" "$action_id" done "$result" >/dev/null || fail herdr_error; fi
succeed "$result"
