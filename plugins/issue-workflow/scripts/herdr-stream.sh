#!/usr/bin/env bash
# Poll-only, client-side Herdr stream. Source this file for the stream_* functions.
stream_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
stream_gateway="${CLAUDE_ISSUE_HERDR_STREAM_GATEWAY:-$stream_script_dir/herdr-gateway.sh}"
stream_dir="${CLAUDE_ISSUE_HERDR_STREAM_DIR:-${TMPDIR:-/tmp}/herdr-stream}"

stream_safe_name() { [[ -n "$1" && "$1" =~ ^[A-Za-z0-9._@:-]+$ ]]; }
stream_number() { [[ "$1" =~ ^(0|[1-9][0-9]*)$ && ${#1} -le 9 ]]; }
stream_fail() {
  local code="$1" message="${2:-$1}" rc=3
  case "$code" in invalid_argument) rc=2 ;; observer_read_only) rc=4 ;; input_journal_full) rc=5 ;; not_found) rc=6 ;; gateway_error) rc=7 ;; lock_timeout) rc=8 ;; esac
  jq -cn --arg code "$code" --arg message "$message" '{ok:false,error:{code:$code,message:$message}}'
  return "$rc"
}
stream_sanitize() {
  # Read all bytes, preserving UTF-8 text and only complete SGR escape sequences.
  if (( $# )); then printf '%s' "$1"; else cat; fi | perl -CSDA -0777 -pe '
    s/\e\][^\a\e]*(?:\a|\e\\)?//g;
    s/\e[PX^_].*?(?:\e\\|\z)//sg;
    s/\e\[[0-?]*[ -\/]*([@-~])/$1 eq "m" ? $& : ""/ge;
    s/\e(?!\[[0-?]*[ -\/]*m)[ -\/]*[@-~]?//g;
    s/(?:[\x00-\x08\x0b-\x1a\x1c-\x1f\x7f-\x9f]|\e(?!\[[0-?]*[ -\/]*m))//g;
  '
}
stream_lock() {
  local i now stamp
  for ((i=0;i<100;i++)); do
    if mkdir "$stream_path.lock" 2>/dev/null; then
      date +%s >"$stream_path.lock/created"
      return 0
    fi
    stamp="$(cat "$stream_path.lock/created" 2>/dev/null || echo 0)"
    now="$(date +%s)"
    if stream_number "$stamp" && (( now - stamp > 30 )); then rm -rf "$stream_path.lock"; continue; fi
    sleep 0.1
  done
  stream_fail lock_timeout >&2
  return 8
}
stream_unlock() { rm -rf "$stream_path.lock"; }
stream_load() {
  stream_safe_name "$1" || { stream_fail invalid_argument; return 2; }
  stream_path="$stream_dir/$1.json"
  [[ -f "$stream_path" ]] || { stream_fail not_found; return 6; }
  stream_lock || return $?
  stream_state="$(cat "$stream_path")"
}
stream_save() {
  local temp="$stream_path.tmp.$$.$RANDOM"
  printf '%s\n' "$stream_state" >"$temp"
  mv -f "$temp" "$stream_path"
}
stream_emit() {
  local type="$1" fields="${2-}" ts frame count buffer drop
  [[ -n "$fields" ]] || fields='{}'
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  frame="$(jq -cn --argjson state "$stream_state" --argjson fields "$fields" --arg type "$type" --arg ts "$ts" \
    '{contract:"herdr-stream",version:1,stream_id:$state.id,session:$state.session,pane:$state.pane,seq:($state.seq+1),ts:$ts,type:$type,status:$state.status} + $fields')"
  stream_state="$(jq -c --argjson frame "$frame" '.seq += 1 | .frames += [$frame]' <<<"$stream_state")"
  printf '%s\n' "$frame"
  buffer="$(jq -r '.buffer' <<<"$stream_state")"
  count="$(jq -r '.frames|length' <<<"$stream_state")"
  if (( count > buffer )); then
    drop=$((count-buffer))
    if jq -e --argjson drop "$drop" '.frames[$drop:] | any(.[]; .type == "overflow")' >/dev/null <<<"$stream_state"; then
      stream_state="$(jq -c --argjson drop "$drop" '.frames |= (.[ $drop: ] | map(if .type == "overflow" then .dropped += $drop else . end)) | .status="resync_required"' <<<"$stream_state")"
    else
      drop=$((drop+1))
      stream_state="$(jq -c --argjson drop "$drop" '.frames |= .[$drop:] | .status="resync_required"' <<<"$stream_state")"
      [[ "$type" == overflow ]] || stream_emit overflow "$(jq -cn --argjson dropped "$drop" '{dropped:$dropped}')"
    fi
  fi
}
stream_gateway_call() {
  local op="$1" output rc=0
  local -a gateway_args=(--contract-version 1 --op "$op" --target "$stream_target" --session "$stream_session" --request-id "stream.$RANDOM")
  shift
  if [[ -n "$stream_session_id" ]]; then
    gateway_args=(--contract-version 2 --op "$op" --target "$stream_target" --session "$stream_session" --session-id "$stream_session_id" --request-id "stream.$RANDOM")
    [[ -z "${stream_action_id:-}" ]] || gateway_args+=(--action-id "$stream_action_id")
  fi
  output="$(bash "$stream_gateway" request "${gateway_args[@]}" "$@")" || rc=$?
  stream_action_id=''
  output="${output//$'\r'/}"
  if (( rc != 0 )) || ! jq -e '.ok == true' >/dev/null 2>&1 <<<"$output"; then
    stream_gateway_error="$(jq -r '.error.code // "gateway_error"' <<<"$output" 2>/dev/null || echo gateway_error)"
    return 7
  fi
  stream_result="$(jq -c '.result' <<<"$output")"
}
stream_context() {
  stream_target="$(jq -r '.target' <<<"$stream_state")"
  stream_session="$(jq -r '.session' <<<"$stream_state")"
  stream_pane="$(jq -r '.pane' <<<"$stream_state")"
  stream_session_id="$(jq -r '.session_id // ""' <<<"$stream_state")"
  stream_action_id=''
}
stream_open() {
  local target='' session='' session_id='' pane='' role='' buffer="${CLAUDE_ISSUE_HERDR_STREAM_BUFFER:-256}" id opened_fields
  while (( $# )); do
    (( $# >= 2 )) || { stream_fail invalid_argument; return 2; }
    case "$1" in --target) target="$2" ;; --session) session="$2" ;; --session-id) stream_safe_name "$2" || { stream_fail invalid_argument; return 2; }; session_id="$2" ;; --pane) pane="$2" ;; --role) role="$2" ;; --buffer) buffer="$2" ;; *) stream_fail invalid_argument; return 2 ;; esac
    shift 2
  done
  stream_safe_name "$target" && stream_safe_name "$session" && stream_safe_name "$pane" && [[ "$role" == controller || "$role" == observer ]] && stream_number "$buffer" && (( buffer >= 1 && buffer <= 4096 )) || { stream_fail invalid_argument; return 2; }
  [[ -z "$session_id" ]] || { stream_safe_name "$session_id" && (( ${#session_id} <= 128 )); } || { stream_fail invalid_argument; return 2; }
  mkdir -p "$stream_dir"
  id="stream.$(date +%s%N).$$.$RANDOM"
  stream_path="$stream_dir/$id.json"
  stream_lock || return $?
  stream_state="$(jq -cn --arg id "$id" --arg target "$target" --arg session "$session" --arg session_id "$session_id" --arg pane "$pane" --arg role "$role" --argjson buffer "$buffer" '{id:$id,target:$target,session:$session,pane:$pane,role:$role,buffer:$buffer,status:"open",seq:0,frames:[],journal:[],output_hash:"",agents:{},ledger_seq:0} + (if $session_id == "" then {} else {session_id:$session_id} end)')"
  opened_fields="$(jq -cn --arg role "$role" --arg session_id "$session_id" '{role:$role} + (if $session_id == "" then {} else {session_id:$session_id} end)')"
  stream_emit opened "$opened_fields"
  stream_save
  stream_unlock
}
stream_poll() {
  local id='' issue='' raw safe hash old agents agent key status prior ledger line lseq fields
  while (( $# )); do
    (( $# >= 2 )) || { stream_fail invalid_argument; return 2; }
    case "$1" in --stream) id="$2" ;; --ledger-issue) issue="$2" ;; *) stream_fail invalid_argument; return 2 ;; esac
    shift 2
  done
  [[ -z "$issue" ]] || [[ "$issue" =~ ^[1-9][0-9]{0,8}$ ]] || { stream_fail invalid_argument; return 2; }
  stream_load "$id" || return $?
  stream_context
  [[ "$(jq -r '.status' <<<"$stream_state")" != closed ]] || { stream_unlock; stream_fail invalid_argument; return 2; }
  if stream_gateway_call pane.read --pane "$stream_pane" --format ansi --lines 2000; then
    raw="$(jq -r '.text' <<<"$stream_result")"
    hash="$(printf '%s' "$raw" | sha256sum | cut -d' ' -f1)"
    old="$(jq -r '.output_hash' <<<"$stream_state")"
    if [[ -n "$raw" && "$hash" != "$old" ]]; then
      safe="$(stream_sanitize "$raw")"
      fields="$(jq -cn --arg data "$raw" --arg safe "$safe" --arg hash "$hash" '{data:$data,safe:$safe,hash:$hash,truncated:false}')"
      if (( ${#raw} > 65536 )); then
        fields="$(jq -cn --arg data "${raw:0:65536}" --arg safe "$(stream_sanitize "${raw:0:65536}")" --arg hash "$hash" '{data:$data,safe:$safe,hash:$hash,truncated:true}')"
      fi
      stream_state="$(jq -c --arg hash "$hash" '.output_hash=$hash' <<<"$stream_state")"
      stream_emit output "$fields"
    fi
    if [[ "$(jq -r '.status' <<<"$stream_state")" == degraded ]]; then stream_state="$(jq -c '.status="open"' <<<"$stream_state")"; fi
  else
    stream_state="$(jq -c '.status="degraded"' <<<"$stream_state")"
    stream_emit error "$(jq -cn --arg code "$stream_gateway_error" '{code:$code,message:$code,retryable:true}')"
  fi
  if stream_gateway_call agents.list; then
    agents="$(jq -c '.agents' <<<"$stream_result")"
    while IFS= read -r agent; do
      [[ -n "$agent" ]] || continue
      key="$(jq -r '.pane_id' <<<"$agent")"
      status="$(jq -r '.agent_status // .status // "unknown"' <<<"$agent")"
      prior="$(jq -r --arg key "$key" '.agents[$key] // empty' <<<"$stream_state")"
      if [[ "$status" != "$prior" ]]; then
        stream_state="$(jq -c --arg key "$key" --arg status "$status" '.agents[$key]=$status' <<<"$stream_state")"
        stream_emit agent "$(jq -cn --arg pane_id "$key" --arg agent_status "$status" '{pane_id:$pane_id,agent_status:$agent_status}')"
      fi
    done < <(jq -c '.[]' <<<"$agents")
  else
    stream_state="$(jq -c '.status="degraded"' <<<"$stream_state")"
    stream_emit error "$(jq -cn --arg code "$stream_gateway_error" '{code:$code,message:$code,retryable:true}')"
  fi
  if [[ -n "$issue" && -n "$stream_session_id" ]]; then
    # v2 streams read the host's workflow status through the gateway, never the local ledger.
    if stream_gateway_call workflow.status --issue "$issue"; then
      key="$(jq -r '[(.ledgerSeq // null), (.status // null), (.phase // null)] | tojson' <<<"$stream_result")"
      if [[ "$key" != "$(jq -r '.workflow_key // ""' <<<"$stream_state")" ]]; then
        fields="$(jq -c --argjson issue "$issue" '{issue:$issue,ledger_seq:(.ledgerSeq // null),phase:(.phase // null),state:(.state // .status // null),run_id:(.runId // null),status:(.status // null)}' <<<"$stream_result")"
        stream_emit workflow "$fields"
        stream_state="$(jq -c --arg key "$key" '.workflow_key=$key' <<<"$stream_state")"
      fi
    else
      stream_state="$(jq -c '.status="degraded"' <<<"$stream_state")"
      stream_emit error "$(jq -cn --arg code "$stream_gateway_error" '{code:$code,message:$code,retryable:true}')"
    fi
  elif [[ -n "$issue" ]]; then
    ledger="$(bash "$stream_script_dir/execution-ledger.sh" log "$issue" 2>/dev/null)" || ledger=''
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      lseq="$(jq -r '.seq // 0' <<<"$line")"
      if stream_number "$lseq" && (( lseq > $(jq -r '.ledger_seq' <<<"$stream_state") )); then
        fields="$(jq -cn --argjson issue "$issue" --argjson record "$line" '{issue:$issue,ledger_seq:$record.seq,phase:$record.phase,state:$record.state}')"
        stream_emit workflow "$fields"
        stream_state="$(jq -c --argjson seq "$lseq" '.ledger_seq=$seq' <<<"$stream_state")"
      fi
    done <<<"$ledger"
  fi
  stream_save
  stream_unlock
}
stream_input() {
  local kind="$1" id='' input_id='' text='' keys='' direction='' amount='' fields layout rc=0
  shift
  while (( $# )); do
    (( $# >= 2 )) || { stream_fail invalid_argument; return 2; }
    case "$1" in --stream) id="$2" ;; --input-id) input_id="$2" ;; --text) text="$2" ;; --keys) keys="$2" ;; --direction) direction="$2" ;; --amount) amount="$2" ;; *) stream_fail invalid_argument; return 2 ;; esac
    shift 2
  done
  stream_safe_name "$input_id" || { stream_fail invalid_argument; return 2; }
  if [[ "$kind" == send ]]; then
    [[ -n "$text" && -z "$keys" || -n "$keys" && -z "$text" ]] || { stream_fail invalid_argument; return 2; }
  else
    [[ "$direction" == left || "$direction" == right || "$direction" == up || "$direction" == down ]] && [[ "$amount" =~ ^0\.[0-9]+$ ]] || { stream_fail invalid_argument; return 2; }
  fi
  stream_load "$id" || return $?
  stream_context
  if [[ "$(jq -r '.role' <<<"$stream_state")" == observer ]]; then stream_unlock; stream_fail observer_read_only; return 4; fi
  if [[ "$(jq -r '.status' <<<"$stream_state")" == closed ]]; then stream_unlock; stream_fail invalid_argument; return 2; fi
  if jq -e --arg id "$input_id" '.journal | index($id) != null' >/dev/null <<<"$stream_state"; then
    stream_emit input_ack "$(jq -cn --arg input_id "$input_id" '{input_id:$input_id,duplicate:true}')"
    stream_save; stream_unlock; return 0
  fi
  if (( $(jq -r '.journal|length' <<<"$stream_state") >= 1024 )); then stream_unlock; stream_fail input_journal_full; return 5; fi
  # Reserve the ID before transport: an uncertain transport result must never run twice.
  stream_state="$(jq -c --arg id "$input_id" '.journal += [$id]' <<<"$stream_state")"
  stream_save
  stream_action_id="$input_id"
  if [[ "$kind" == send ]]; then
    if [[ -n "$text" ]]; then stream_gateway_call pane.send-text --pane "$stream_pane" --text "$text" || rc=$?; else stream_gateway_call pane.send-keys --pane "$stream_pane" --keys "$keys" || rc=$?; fi
  else
    stream_gateway_call pane.resize --pane "$stream_pane" --direction "$direction" --amount "$amount" || rc=$?
  fi
  if (( rc != 0 )); then
    stream_state="$(jq -c '.status="degraded"' <<<"$stream_state")"
    stream_emit error "$(jq -cn --arg code "$stream_gateway_error" '{code:$code,message:$code,retryable:true}')"
    stream_save; stream_unlock; return 7
  fi
  if [[ "$kind" == send ]]; then
    stream_emit input_ack "$(jq -cn --arg input_id "$input_id" '{input_id:$input_id,duplicate:false}')"
  else
    if stream_gateway_call pane.layout --pane "$stream_pane"; then
      layout="$(jq -c '.layout' <<<"$stream_result")"
      stream_emit resize "$(jq -cn --arg direction "$direction" --argjson amount "$amount" --argjson layout "$layout" '{direction:$direction,amount:$amount,layout:$layout}')"
    else
      stream_state="$(jq -c '.status="degraded"' <<<"$stream_state")"
      stream_emit error "$(jq -cn --arg code "$stream_gateway_error" '{code:$code,message:$code,retryable:true}')"
      stream_save; stream_unlock; return 7
    fi
  fi
  stream_save; stream_unlock
}
stream_read() {
  local id='' after=0 ack='' max=4096 oldest gap
  while (( $# )); do
    (( $# >= 2 )) || { stream_fail invalid_argument; return 2; }
    case "$1" in --stream) id="$2" ;; --after-seq) after="$2" ;; --ack) ack="$2" ;; --max) max="$2" ;; *) stream_fail invalid_argument; return 2 ;; esac
    shift 2
  done
  stream_number "$after" && stream_number "$max" && (( max >= 1 && max <= 4096 )) && { [[ -z "$ack" ]] || stream_number "$ack"; } || { stream_fail invalid_argument; return 2; }
  stream_load "$id" || return $?
  if [[ -n "$ack" ]]; then
    stream_state="$(jq -c --argjson ack "$ack" '.frames |= map(select(.seq > $ack))' <<<"$stream_state")"
  fi
  oldest="$(jq -r '.frames[0].seq // (.seq+1)' <<<"$stream_state")"
  if (( after > 0 && after < oldest - 1 )); then
    gap="$(jq -cn --argjson state "$stream_state" --argjson after "$after" --argjson oldest "$oldest" '{contract:"herdr-stream",version:1,stream_id:$state.id,session:$state.session,pane:$state.pane,seq:($state.seq+1),ts:(now|todateiso8601),type:"gap",status:"resync_required",after_seq:$after,oldest_seq:$oldest}')"
    stream_state="$(jq -c '.status="resync_required"' <<<"$stream_state")"
    stream_emit gap "$(jq -c '{after_seq,oldest_seq}' <<<"$gap")" >/dev/null
  fi
  jq -c --argjson after "$after" --argjson max "$max" '[.frames[] | select(.seq > $after)][: $max][]' <<<"$stream_state"
  stream_save; stream_unlock
}
stream_close() {
  [[ "${1:-}" == --stream && $# == 2 ]] || { stream_fail invalid_argument; return 2; }
  stream_load "$2" || return $?
  stream_state="$(jq -c '.status="closed"' <<<"$stream_state")"
  stream_emit closed
  stream_save; stream_unlock
}
stream_main() {
  command -v jq >/dev/null || { echo 'herdr-stream: jq required' >&2; return 2; }
  local command="${1:-}"; (( $# )) && shift
  case "$command" in open) stream_open "$@" ;; poll) stream_poll "$@" ;; send|resize) stream_input "$command" "$@" ;; read) stream_read "$@" ;; close) stream_close "$@" ;; *) stream_fail invalid_argument; return 2 ;; esac
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then set -euo pipefail; stream_main "$@"; fi
