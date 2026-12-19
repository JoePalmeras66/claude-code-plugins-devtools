#!/usr/bin/env bash
# Versioned, client-side adapter for the private Herdr SSH CLI transport.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
remote_sh="$script_dir/herdr-remote.sh"
contract="$script_dir/../herdr-gateway-contract.json"
grants="${CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS:-}"

request_id='' op='' target='' session='' workspace='' pane='' label='' payload='' version=''
session_id='' action_id='' resume=''
issue='' workflow_mode='' ref=''
issue_seen=0 workflow_mode_seen=0 ref_seen=0
repo='' job_id='' revision='' priority='' after_seq=''
repo_seen=0 job_id_seen=0 revision_seen=0 priority_seen=0 after_seq_seen=0
format='' lines='' keys='' direction='' amount=''
fail() {
  local code="$1" exit_code
  case "$code" in
    unsupported_version) exit_code=10 ;; unknown_operation) exit_code=11 ;;
    invalid_argument) exit_code=12 ;; unauthenticated) exit_code=13 ;;
    unauthorized) exit_code=14 ;; private_transport_required) exit_code=15 ;;
    herdr_unavailable) exit_code=16 ;; not_found) exit_code=17 ;;
    access_revoked) exit_code=19 ;; access_expired) exit_code=20 ;;
    action_binding_mismatch) exit_code=21 ;; approval_required) exit_code=22 ;;
    session_mismatch) exit_code=23 ;; action_uncertain) exit_code=24 ;;
    workflow_active) exit_code=25 ;; workflow_not_active) exit_code=26 ;;
    unsupported_in_mode) exit_code=27 ;; orchestrator_busy) exit_code=28 ;;
    workflow_unconfigured) exit_code=29 ;; repo_not_allowed) exit_code=30 ;;
    stale_revision) exit_code=31 ;; job_started) exit_code=32 ;;
    job_terminal) exit_code=33 ;; queue_unavailable) exit_code=34 ;;
    queue_refused) exit_code=35 ;;
    *) code=herdr_error; exit_code=18 ;;
  esac
  jq -cn --arg id "$request_id" --arg op "$op" --arg code "$code" --argjson version "$([[ "$version" == 2 ]] && echo 2 || echo 1)" \
    '{contract:"herdr-remote-gateway",version:$version,request_id:$id,op:$op,ok:false,error:{code:$code,message:$code}}' | tr -d '\r'
  exit "$exit_code"
}
success() {
  jq -cn --arg id "$request_id" --arg op "$op" --argjson result "$1" \
    '{contract:"herdr-remote-gateway",version:1,request_id:$id,op:$op,ok:true,result:$result}' | tr -d '\r'
}
safe_name() { [[ -n "$1" && "$1" =~ ^[A-Za-z0-9._@:-]+$ ]]; }
safe_value() { [[ -n "$1" && "$1" != *[$'\r\n\t'^\&\|\"\<\>\%]* ]]; }
safe_text() {
  safe_value "$1" && { [[ "$1" =~ ^[A-Za-z0-9._@:-]+$ ]] || [[ "$1" =~ ^echo\ [A-Za-z0-9\ ._@:=/-]+$ ]]; }
}
private_target() {
  local host="$1" a b c d
  [[ "$host" == local ]] && return 0
  host="${host##*@}"
  [[ "$host" == localhost || "$host" == ::1 ]] && return 0
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    a="${BASH_REMATCH[1]}"; b="${BASH_REMATCH[2]}"; c="${BASH_REMATCH[3]}"; d="${BASH_REMATCH[4]}"
    for octet in "$a" "$b" "$c" "$d"; do
      [[ "${#octet}" -eq 1 || "$octet" != 0* ]] || return 1
    done
    (( 10#$a <= 255 && 10#$b <= 255 && 10#$c <= 255 && 10#$d <= 255 )) || return 1
    (( 10#$a == 127 || 10#$a == 10 || (10#$a == 172 && 10#$b >= 16 && 10#$b <= 31) ||
       (10#$a == 192 && 10#$b == 168) || (10#$a == 100 && 10#$b >= 64 && 10#$b <= 127) )) && return 0
  fi
  # Explicit host entries share the grant file; action entries remain <op> <session>.
  [[ -n "$grants" && -r "$grants" ]] && awk -v h="$host" '$1 == "host" && $2 == h && NF == 2 {found=1} END {exit !found}' "$grants"
}
granted() {
  [[ -n "$grants" && -r "$grants" ]] && awk -v o="$op" -v s="$session" '$1 == o && $2 == s && NF == 2 {found=1} END {exit !found}' "$grants"
}
remote() {
  local output rc=0
  output="$(bash "$remote_sh" exec --target "$target" ${session:+--session "$session"} -- "$@")" || rc=$?
  remote_output="$(printf '%s' "$output" | tr -d '\r')"
  case "$rc" in
    0) : ;;
    3) fail unauthenticated ;;
    4)
      if jq -e '.error.code' >/dev/null 2>&1 <<<"$remote_output"; then
        if jq -e '.error.code | test("not_found|not found";"i")' >/dev/null 2>&1 <<<"$remote_output"; then fail not_found; fi
        fail herdr_error
      fi
      fail herdr_unavailable ;;
    *) fail herdr_unavailable ;;
  esac
}
remote_version() { local session=''; remote --version; }

v2_unavailable() {
  jq -cn --arg id "$request_id" --arg op "$op" --arg action_id "$action_id" '
    {contract:"herdr-remote-gateway",version:2,request_id:$id,op:$op,ok:false,
     action_id:$action_id,
     error:({code:"herdr_unavailable",message:"herdr_unavailable",retryable:true}
       + (if $action_id == "" then {} else {action_id:$action_id} end))}' | tr -d '\r'
  exit 16
}

v2_request() {
  local kind args envelope encoded output rc=0 error_code
  [[ -n "$target" && -n "$session" ]] || fail invalid_argument
  safe_name "$target" && safe_name "$session" || fail invalid_argument
  private_target "$target" || fail private_transport_required
  for value in "$workspace" "$pane" "$label" "$request_id" "$session_id" "$resume" "$action_id"; do
    [[ -z "$value" ]] || safe_name "$value" || fail invalid_argument
  done
  [[ -z "$issue" || "$issue" =~ ^[1-9][0-9]{0,8}$ ]] || fail invalid_argument
  [[ -z "$workflow_mode" || "$workflow_mode" == APPROVE || "$workflow_mode" == AUTO ]] || fail invalid_argument
  [[ -z "$ref" || ( "$ref" =~ ^[A-Za-z0-9._/-]{1,200}$ && "$ref" != *..* ) ]] || fail invalid_argument
  [[ -z "$action_id" || ${#action_id} -le 128 ]] || fail invalid_argument
  [[ "$repo_seen" == 0 || "$repo" =~ ^[A-Za-z0-9._-]{1,100}/[A-Za-z0-9._-]{1,100}$ ]] || fail invalid_argument
  [[ "$job_id_seen" == 0 || "$job_id" =~ ^q-[0-9a-f]{16}$ ]] || fail invalid_argument
  [[ "$revision_seen" == 0 || "$revision" =~ ^[1-9][0-9]{0,8}$ ]] || fail invalid_argument
  [[ "$priority_seen" == 0 || "$priority" =~ ^P[0-3]$ ]] || fail invalid_argument
  [[ "$after_seq_seen" == 0 || "$after_seq" =~ ^(0|[1-9][0-9]{0,8})$ ]] || fail invalid_argument
  if [[ "$op" == session.connect ]]; then
    [[ "$mode" == connect && -z "$session_id$action_id$workspace$pane$label$payload$format$lines$keys$direction$amount$issue$workflow_mode$ref$repo$job_id$revision$priority$after_seq" ]] || fail invalid_argument
  else
    [[ "$mode" == request && -n "$session_id" && -z "$resume" ]] || fail invalid_argument
  fi
  kind="$(jq -r --arg op "$op" '.operations[] | select(.op == $op) | .kind' "$contract")"
  [[ "$kind" != action || -n "$action_id" ]] || fail invalid_argument
  args="$(jq -cn --arg workspace "$workspace" --arg pane "$pane" --arg label "$label" \
    --arg text "$payload" --arg format "$format" --arg lines "$lines" --arg keys "$keys" \
    --arg direction "$direction" --arg amount "$amount" --arg resume "$resume" \
    --arg issue "$issue" --arg mode "$workflow_mode" --arg ref "$ref" \
    --arg repo "$repo" --arg job "$job_id" --arg revision "$revision" \
    --arg priority "$priority" --arg after_seq "$after_seq" '
    [{workspace:$workspace,pane:$pane,label:$label,text:$text,format:$format,
      lines:$lines,keys:$keys,direction:$direction,amount:$amount,resume:$resume,
      issue:$issue,mode:$mode,ref:$ref,repo:$repo,job:$job,revision:$revision,
      priority:$priority,after_seq:$after_seq}
     | with_entries(select(.value != ""))][0]')" || fail invalid_argument
  envelope="$(jq -cn --arg op "$op" --arg session "$session" --arg session_id "$session_id" \
    --arg action_id "$action_id" --arg request_id "$request_id" --argjson args "$args" '
    {version:2,op:$op,session:$session,session_id:$session_id,action_id:$action_id,
     request_id:$request_id,args:$args}')" || fail invalid_argument
  encoded="$(printf '%s' "$envelope" | base64 | tr -d '\r\n' | tr '+/' '-_' | tr -d '=')"
  output="$(bash "$remote_sh" exec --target "$target" -- v2 "$encoded")" || rc=$?
  output="${output//$'\r'/}"
  if (( rc == 3 || rc == 4 )) && ! jq -e 'type == "object" and (.ok | type == "boolean")' <<<"$output" >/dev/null 2>&1; then
    v2_unavailable
  fi
  if ! jq -e 'type == "object" and (.ok | type == "boolean")' <<<"$output" >/dev/null 2>&1; then
    fail herdr_error
  fi
  if (( rc == 0 )); then
    printf '%s\n' "$output"
    return 0
  fi
  error_code="$(jq -r '.error.code // empty' <<<"$output")"
  case "$error_code" in
    unsupported_version|unknown_operation|invalid_argument|unauthenticated|unauthorized|private_transport_required|herdr_unavailable|not_found|herdr_error|access_revoked|access_expired|action_binding_mismatch|approval_required|session_mismatch|action_uncertain|workflow_active|workflow_not_active|unsupported_in_mode|orchestrator_busy|workflow_unconfigured|repo_not_allowed|stale_revision|job_started|job_terminal|queue_unavailable|queue_refused)
      printf '%s\n' "$output"
      case "$error_code" in
        unsupported_version) exit 10 ;; unknown_operation) exit 11 ;; invalid_argument) exit 12 ;;
        unauthenticated) exit 13 ;; unauthorized) exit 14 ;; private_transport_required) exit 15 ;;
        herdr_unavailable) exit 16 ;; not_found) exit 17 ;; herdr_error) exit 18 ;;
        access_revoked) exit 19 ;; access_expired) exit 20 ;; action_binding_mismatch) exit 21 ;;
        approval_required) exit 22 ;; session_mismatch) exit 23 ;; action_uncertain) exit 24 ;;
        workflow_active) exit 25 ;; workflow_not_active) exit 26 ;; unsupported_in_mode) exit 27 ;;
        orchestrator_busy) exit 28 ;; workflow_unconfigured) exit 29 ;;
        repo_not_allowed) exit 30 ;; stale_revision) exit 31 ;; job_started) exit 32 ;;
        job_terminal) exit 33 ;; queue_unavailable) exit 34 ;; queue_refused) exit 35 ;;
      esac ;;
    *) fail herdr_error ;;
  esac
}

mode="${1:-}"; [[ $# -gt 0 ]] && shift
case "$mode" in
  capabilities) op=capabilities ;;
  request|connect) [[ "$mode" != connect ]] || { op=session.connect; version=2; } ;;
  *) fail invalid_argument ;;
esac
while (( $# )); do
  (( $# >= 2 )) || fail invalid_argument
  case "$1" in
    --contract-version) [[ "$mode" == request && -z "$version" ]] || fail invalid_argument; version="$2" ;;
    --op) [[ "$mode" == request && -z "$op" ]] || fail invalid_argument; op="$2" ;;
    --target) [[ -z "$target" ]] || fail invalid_argument; target="$2" ;;
    --session) [[ ( "$mode" == request || "$mode" == connect ) && -z "$session" ]] || fail invalid_argument; session="$2" ;;
    --workspace) [[ "$mode" == request && -z "$workspace" ]] || fail invalid_argument; workspace="$2" ;;
    --pane) [[ "$mode" == request && -z "$pane" ]] || fail invalid_argument; pane="$2" ;;
    --label) [[ "$mode" == request && -z "$label" ]] || fail invalid_argument; label="$2" ;;
    --text) [[ "$mode" == request && -z "$payload" ]] || fail invalid_argument; payload="$2" ;;
    --format) [[ "$mode" == request && -z "$format" ]] || fail invalid_argument; format="$2" ;;
    --lines) [[ "$mode" == request && -z "$lines" ]] || fail invalid_argument; lines="$2" ;;
    --keys) [[ "$mode" == request && -z "$keys" ]] || fail invalid_argument; keys="$2" ;;
    --direction) [[ "$mode" == request && -z "$direction" ]] || fail invalid_argument; direction="$2" ;;
    --amount) [[ "$mode" == request && -z "$amount" ]] || fail invalid_argument; amount="$2" ;;
    --request-id) [[ "$mode" == request && -z "$request_id" ]] || fail invalid_argument; request_id="$2" ;;
    --session-id) [[ "$mode" == request && -z "$session_id" ]] || fail invalid_argument; session_id="$2" ;;
    --action-id) [[ "$mode" == request && -z "$action_id" ]] || fail invalid_argument; action_id="$2" ;;
    --resume) [[ "$mode" == connect && -z "$resume" ]] || fail invalid_argument; resume="$2" ;;
    --issue) [[ "$mode" == request && "$issue_seen" == 0 ]] || fail invalid_argument; issue_seen=1; issue="$2" ;;
    --workflow-mode) [[ "$mode" == request && "$workflow_mode_seen" == 0 ]] || fail invalid_argument; workflow_mode_seen=1; workflow_mode="$2" ;;
    --ref) [[ "$mode" == request && "$ref_seen" == 0 ]] || fail invalid_argument; ref_seen=1; ref="$2" ;;
    --repo) [[ "$mode" == request && "$repo_seen" == 0 ]] || fail invalid_argument; repo_seen=1; repo="$2" ;;
    --job-id) [[ "$mode" == request && "$job_id_seen" == 0 ]] || fail invalid_argument; job_id_seen=1; job_id="$2" ;;
    --revision) [[ "$mode" == request && "$revision_seen" == 0 ]] || fail invalid_argument; revision_seen=1; revision="$2" ;;
    --priority) [[ "$mode" == request && "$priority_seen" == 0 ]] || fail invalid_argument; priority_seen=1; priority="$2" ;;
    --after-seq) [[ "$mode" == request && "$after_seq_seen" == 0 ]] || fail invalid_argument; after_seq_seen=1; after_seq="$2" ;;
    *) fail invalid_argument ;;
  esac
  shift 2
done

if [[ "$mode" == request ]]; then
  jq -e --arg v "$version" '.supported_versions | index($v | tonumber?) != null' "$contract" >/dev/null 2>&1 || fail unsupported_version
  jq -e --arg op "$op" --argjson version "$version" '.operations | any(.op == $op and ((.versions // [1,2]) | index($version) != null))' "$contract" >/dev/null 2>&1 || fail unknown_operation
  [[ "$version" != 1 || "$op" != session.connect ]] || fail unknown_operation
  # Queue options exist only in contract version 2.
  [[ "$version" == 2 || "$repo_seen$job_id_seen$revision_seen$priority_seen$after_seq_seen" == 00000 ]] || fail invalid_argument
fi
if [[ "$mode" == connect || "$version" == 2 ]]; then
  v2_request
  exit 0
fi
for value in "$target" "$session" "$workspace" "$pane" "$label" "$payload" "$request_id"; do
  [[ -z "$value" ]] || safe_value "$value" || fail invalid_argument
done
[[ -z "$target" ]] || safe_name "$target" || fail invalid_argument
for value in "$session" "$workspace" "$pane" "$label" "$request_id"; do
  [[ -z "$value" ]] || safe_name "$value" || fail invalid_argument
done
if [[ "$mode" == request ]]; then
  [[ -n "$target" ]] || fail invalid_argument
  case "$op" in
    capabilities|sessions.list) [[ -z "$session$workspace$pane$label$payload$format$lines$keys$direction$amount" ]] || fail invalid_argument ;;
    workspaces.list|panes.list|agents.list) [[ -n "$session" && -z "$workspace$pane$label$payload$format$lines$keys$direction$amount" ]] || fail invalid_argument ;;
    pane.read)
      [[ -n "$session" && -n "$pane" && -z "$workspace$label$payload$keys$direction$amount" ]] || fail invalid_argument
      [[ -z "$format" || "$format" == text || "$format" == ansi ]] || fail invalid_argument
      if [[ -n "$lines" ]]; then
        [[ "$lines" =~ ^[1-9][0-9]*$ && ${#lines} -le 4 ]] || fail invalid_argument
        (( 10#$lines <= 2000 )) || fail invalid_argument
      fi ;;
    pane.layout) [[ -n "$session" && -n "$pane" && -z "$workspace$label$payload$format$lines$keys$direction$amount" ]] || fail invalid_argument ;;
    workspace.create) [[ -n "$session" && -n "$label" && -z "$workspace$pane$payload$format$lines$keys$direction$amount" ]] || fail invalid_argument ;;
    pane.run|pane.send-text)
      [[ -n "$session" && -n "$pane" && -n "$payload" && -z "$workspace$label$format$lines$keys$direction$amount" ]] || fail invalid_argument
      safe_text "$payload" || fail invalid_argument ;;
    pane.send-keys)
      [[ -n "$session" && -n "$pane" && -n "$keys" && -z "$workspace$label$payload$format$lines$direction$amount" ]] || fail invalid_argument
      IFS=',' read -r -a key_list <<<"$keys"
      [[ "$keys" != ,* && "$keys" != *, && "$keys" != *,,* ]] || fail invalid_argument
      for key in "${key_list[@]}"; do
        case "$key" in enter|esc|tab|backspace|up|down|left|right|ctrl-c) ;; *) fail invalid_argument ;; esac
      done ;;
    pane.resize)
      [[ -n "$session" && -n "$pane" && -n "$direction" && -n "$amount" && -z "$workspace$label$payload$format$lines$keys" ]] || fail invalid_argument
      case "$direction" in left|right|up|down) ;; *) fail invalid_argument ;; esac
      [[ "$amount" =~ ^0\.[0-9]+$ ]] || fail invalid_argument
      awk -v a="$amount" 'BEGIN {exit !(a >= 0.01 && a <= 0.9)}' || fail invalid_argument ;;
    workspace.close) [[ -n "$session" && -n "$workspace" && -z "$pane$label$payload$format$lines$keys$direction$amount" ]] || fail invalid_argument ;;
  esac
fi
if [[ -n "$target" ]]; then private_target "$target" || fail private_transport_required; fi
kind="$(jq -r --arg op "$op" '.operations[] | select(.op == $op) | .kind' "$contract")"
if [[ "$kind" == action ]]; then granted || fail unauthorized; fi

if [[ "$op" == capabilities ]]; then
  if [[ -n "$target" ]]; then remote_version; fi
  result="$(jq -c '{version,supported_versions,operations:[.operations[].op],transport:"ssh-key-private"}' "$contract")"
  success "$result"
  exit 0
fi

# Authenticate before issuing any mutating Herdr command.
if [[ "$kind" == action ]]; then remote_version; fi
case "$op" in
  sessions.list)
    remote session list; raw="$remote_output"
    result="$(printf '%s\n' "$raw" | jq -Rsc '[split("\n")[] | select(length > 0) | split(" ") | map(select(length > 0)) | select(length >= 2 and (.[0] | ascii_downcase) != "name" and (.[0] | ascii_downcase) != "session") | {id:.[0],name:.[0],status:.[1]}] | {sessions:.}')" || fail herdr_error ;;
  workspaces.list) remote workspace list; result="$(jq -ce '(.result // .) | select(.workspaces | type == "array") | {workspaces:.workspaces}' <<<"$remote_output")" || fail herdr_error ;;
  panes.list) remote pane list; result="$(jq -ce '(.result // .) | select(.panes | type == "array") | {panes:.panes}' <<<"$remote_output")" || fail herdr_error ;;
  agents.list) remote agent list; result="$(jq -ce '(.result // .) | select(.agents | type == "array") | {agents:.agents}' <<<"$remote_output")" || fail herdr_error ;;
  pane.read)
    read_args=(pane read "$pane" --source recent)
    [[ -z "$format" ]] || read_args+=(--format "$format")
    [[ -z "$lines" ]] || read_args+=(--lines "$lines")
    remote "${read_args[@]}"
    result="$(jq -cn --arg pane "$pane" --arg text "$remote_output" --arg format "${format:-text}" '{pane_id:$pane,text:$text,format:$format}')" ;;
  pane.layout) remote pane layout --pane "$pane"; result="$(jq -c . <<<"$remote_output")" || fail herdr_error; result="$(jq -cn --arg pane "$pane" --argjson layout "$result" '{pane_id:$pane,layout:$layout}')" ;;
  workspace.create) remote workspace create --label "$label" --no-focus; result="$(jq -ce '(.result // .) | select(.workspace != null and .root_pane != null) | {workspace,root_pane}' <<<"$remote_output")" || fail herdr_error ;;
  pane.run) remote pane run "$pane" "$payload"; result="$(jq -cn --arg pane "$pane" '{pane_id:$pane,accepted:true}')" ;;
  pane.send-text) remote pane send-text "$pane" "$payload"; result="$(jq -cn --arg pane "$pane" '{pane_id:$pane,accepted:true}')" ;;
  pane.send-keys) remote pane send-keys "$pane" "${key_list[@]}"; result="$(jq -cn --arg pane "$pane" '{pane_id:$pane,accepted:true}')" ;;
  pane.resize) remote pane resize --pane "$pane" --direction "$direction" --amount "$amount"; result="$(jq -cn --arg pane "$pane" '{pane_id:$pane,accepted:true}')" ;;
  workspace.close) remote workspace close "$workspace"; result="$(jq -cn --arg workspace "$workspace" '{workspace_id:$workspace,closed:true}')" ;;
esac
[[ -n "${result:-}" ]] && jq -e . >/dev/null 2>&1 <<<"$result" || fail herdr_error
success "$result"
