#!/usr/bin/env bash
# Host access state and CLI. Source safely: only access_* functions and ACCESS_*
# variables are defined. Library arguments, in order:
# access_check_identity id
# access_authorize id op herdr_session
# access_session_connect id herdr_session [resume_sid]
# access_action_reserve id action_id binding_sha256
# access_action_finish id action_id done|failed result_json
# access_approval_consume id action_id binding_sha256
# access_audit record_json
# access_redact < input > output
# Errors are JSON {"error":code}; mutating calls serialize under the state lock.

ACCESS_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/herdr-access.sh"
ACCESS_CONTRACT="$(dirname "$(dirname "$ACCESS_SCRIPT")")/herdr-access-contract.json"
ACCESS_DIR="${CLAUDE_ISSUE_HERDR_ACCESS_DIR:-$HOME/.claude/herdr-access}"
ACCESS_LOCK="$ACCESS_DIR/.access.lock"

access_jq() { jq "$@" | tr -d '\r'; }
access_error() { access_jq -cn --arg code "$1" '{error:$code}'; return "${2:-1}"; }
access_valid_id() { [[ "$1" =~ ^[A-Za-z0-9._@-]{1,128}$ ]]; }
access_valid_action() { [[ "$1" =~ ^[A-Za-z0-9._:-]{1,128}$ ]]; }
access_valid_hash() { [[ "$1" =~ ^[a-fA-F0-9]{64}$ ]]; }
access_hash() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 | awk '{print $1}'
  else return 1; fi
}
access_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }
access_lock_stale() {
  local age owner=''
  age="$(access_mtime "$ACCESS_LOCK")" || return 1
  (( $(date -u +%s) - age >= ${CLAUDE_ISSUE_HERDR_ACCESS_LOCK_SECONDS:-30} )) || return 1
  [[ -f "$ACCESS_LOCK/owner" ]] && owner="$(<"$ACCESS_LOCK/owner")"
  [[ "$owner" =~ ^[1-9][0-9]*$ ]] && kill -0 "$owner" 2>/dev/null && return 1
  return 0
}
access_mkdir_excl() {
  local dir="$1" claim="$1.claim" reaped age limit="${CLAUDE_ISSUE_HERDR_ACCESS_LOCK_SECONDS:-30}"
  if ( set -C; printf '%s\n' "$$" >"$claim" ) 2>/dev/null; then
    if mkdir "$dir" 2>/dev/null; then rm -f "$claim"; return 0; fi
    rm -f "$claim"
  elif age="$(access_mtime "$claim")" && (( $(date -u +%s) - age >= limit )); then
    reaped="$claim.reap.$$"
    if mv -f "$claim" "$reaped" 2>/dev/null; then
      if age="$(access_mtime "$reaped")" && (( $(date -u +%s) - age >= limit )); then
        rm -f "$reaped"
      else
        ( set -C; cat "$reaped" >"$claim" ) 2>/dev/null || :
        rm -f "$reaped"
      fi
    fi
  fi
  return 1
}
access_lock_break() {
  local mutex="$ACCESS_LOCK.break" age limit="${CLAUDE_ISSUE_HERDR_ACCESS_LOCK_SECONDS:-30}"
  access_lock_stale || return 0
  if access_mkdir_excl "$mutex"; then
    if access_lock_stale; then rm -f "$ACCESS_LOCK/owner"; rmdir "$ACCESS_LOCK" 2>/dev/null || :; fi
    rmdir "$mutex" 2>/dev/null || :
  elif age="$(access_mtime "$mutex")" && (( $(date -u +%s) - age >= limit )); then
    rmdir "$mutex" 2>/dev/null || :
  fi
}
access_lock_acquire() {
  local limit="${CLAUDE_ISSUE_HERDR_ACCESS_LOCK_SECONDS:-30}" deadline
  [[ "$limit" =~ ^[1-9][0-9]*$ ]] || return 4
  mkdir -p "$ACCESS_DIR" || return 6
  deadline=$((SECONDS + limit + 2))
  while :; do
    if access_mkdir_excl "$ACCESS_LOCK"; then
      printf '%s\n' "$$" >"$ACCESS_LOCK/owner" || return 6
      return 0
    fi
    access_lock_break
    (( SECONDS < deadline )) || return 6
    sleep 0.05
  done
}
access_lock_release() { rm -f "$ACCESS_LOCK/owner"; rmdir "$ACCESS_LOCK" 2>/dev/null || :; }
access_locked() (
  access_lock_acquire || { access_error lock_timeout 6; return 6; }
  trap access_lock_release EXIT
  "$@"
)
access_read() { if [[ -f "$ACCESS_DIR/$1.json" ]]; then cat "$ACCESS_DIR/$1.json"; else printf '{}\n'; fi; }
access_write() {
  local file="$1" value="$2" tmp
  tmp="$(mktemp "$ACCESS_DIR/.$file.XXXXXX")" || return 6
  if ! printf '%s\n' "$value" >"$tmp" || ! mv -f "$tmp" "$ACCESS_DIR/$file.json"; then rm -f "$tmp"; return 6; fi
}
access_identity_record() { access_read identities | access_jq -c --arg id "$1" '.[$id] // null'; }
access_check_identity() {
  local row expires
  access_valid_id "$1" || { access_error unauthenticated 13; return 13; }
  row="$(access_identity_record "$1")" || { access_error invalid_state 6; return 6; }
  [[ "$row" != null ]] || { access_error unauthenticated 13; return 13; }
  [[ "$(access_jq -r '.revoked // false' <<<"$row")" != true ]] || { access_error access_revoked 13; return 13; }
  expires="$(access_jq -r '.expires // empty' <<<"$row")"
  [[ -z "$expires" ]] || (( $(date -u +%s) < expires )) || { access_error access_expired 13; return 13; }
}
access_authorize() {
  local row role session
  access_check_identity "$1" || return $?
  row="$(access_identity_record "$1")"
  role="$(access_jq -r '.role' <<<"$row")"
  session="$(access_jq -r '.session' <<<"$row")"
  [[ "$3" == "$session" ]] || { access_error unauthorized 14; return 14; }
  access_jq -e --arg role "$role" --arg op "$2" '.roles[$role] | index($op) != null' "$ACCESS_CONTRACT" >/dev/null 2>&1 || { access_error unauthorized 14; return 14; }
}
access_random_sid() {
  local hex
  hex="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n\r')" || return 1
  [[ "$hex" =~ ^[a-f0-9]{32}$ ]] || return 1
  printf 'sess-%s\n' "$hex"
}
access_session_connect_locked() {
  local id="$1" herdr="$2" resume="${3:-}" row role sessions existing sid updated
  access_check_identity "$id" || return $?
  row="$(access_identity_record "$id")"
  [[ "$herdr" == "$(access_jq -r '.session' <<<"$row")" ]] || { access_error session_mismatch 14; return 14; }
  role="$(access_jq -r '.role' <<<"$row")"
  sessions="$(access_read sessions)" || return 6
  if [[ -n "$resume" ]]; then
    existing="$(access_jq -c --arg sid "$resume" '.[$sid] // null' <<<"$sessions")"
    [[ "$existing" != null ]] || { access_error session_mismatch 14; return 14; }
    [[ "$(access_jq -r '.identity' <<<"$existing")" == "$id" && "$(access_jq -r '.herdr_session' <<<"$existing")" == "$herdr" ]] || { access_error session_mismatch 14; return 14; }
    sid="$resume"
    access_jq -cn --arg sid "$sid" --arg id "$id" --arg role "$role" '{session_id:$sid,identity:$id,role:$role,resumed:true}'
    return
  fi
  sid="$(access_random_sid)" || { access_error random_failed 6; return 6; }
  updated="$(access_jq -c --arg sid "$sid" --arg id "$id" --arg herdr "$herdr" '.[$sid]={identity:$id,herdr_session:$herdr}' <<<"$sessions")" || return 6
  access_write sessions "$updated" || return $?
  access_jq -cn --arg sid "$sid" --arg id "$id" --arg role "$role" '{session_id:$sid,identity:$id,role:$role,resumed:false}'
}
access_session_connect() { access_locked access_session_connect_locked "$@"; }
access_action_reserve_locked() {
  local id="$1" action="$2" binding="$3" actions old state updated
  access_check_identity "$id" || return $?
  { access_valid_action "$action" && access_valid_hash "$binding"; } || { access_error invalid_argument 12; return 12; }
  actions="$(access_read actions)" || return 6
  old="$(access_jq -c --arg id "$id" --arg action "$action" '.[$id][$action] // null' <<<"$actions")"
  if [[ "$old" != null ]]; then
    [[ "$(access_jq -r '.binding' <<<"$old")" == "$binding" ]] || { access_error action_binding_mismatch 14; return 14; }
    state="$(access_jq -r '.state' <<<"$old")"
    [[ "$state" != reserved ]] || { access_error action_uncertain 14; return 14; }
    access_jq -c '. + {duplicate:true}' <<<"$old"
    return
  fi
  updated="$(access_jq -c --arg id "$id" --arg action "$action" --arg binding "$binding" '.[$id][$action]={binding:$binding,state:"reserved"}' <<<"$actions")" || return 6
  access_write actions "$updated" || return $?
  access_jq -cn --arg binding "$binding" '{state:"reserved",binding:$binding,duplicate:false}'
}
access_action_reserve() { access_locked access_action_reserve_locked "$@"; }
access_action_finish_locked() {
  local id="$1" action="$2" state="$3" result="$4" actions old updated
  [[ "$state" == done || "$state" == failed ]] || { access_error invalid_argument 12; return 12; }
  access_valid_action "$action" || { access_error invalid_argument 12; return 12; }
  access_jq -e . <<<"$result" >/dev/null 2>&1 || { access_error invalid_argument 12; return 12; }
  actions="$(access_read actions)" || return 6
  old="$(access_jq -c --arg id "$id" --arg action "$action" '.[$id][$action] // null' <<<"$actions")"
  [[ "$old" != null && "$(access_jq -r '.state' <<<"$old")" == reserved ]] || { access_error action_uncertain 14; return 14; }
  updated="$(access_jq -c --arg id "$id" --arg action "$action" --arg state "$state" --argjson result "$result" '.[$id][$action] |= . + {state:$state,result:$result}' <<<"$actions")" || return 6
  access_write actions "$updated" || return $?
  access_jq -c --arg id "$id" --arg action "$action" '.[$id][$action]' <<<"$updated"
}
access_action_finish() { access_locked access_action_finish_locked "$@"; }
access_approval_consume_locked() {
  local id="$1" action="$2" binding="$3" approvals entry updated
  access_check_identity "$id" || return $?
  { access_valid_action "$action" && access_valid_hash "$binding"; } || { access_error invalid_argument 12; return 12; }
  approvals="$(access_read approvals)" || return 6
  entry="$(access_jq -c --arg id "$id" --arg action "$action" '.[$id][$action] // null' <<<"$approvals")"
  [[ "$entry" != null && "$(access_jq -r '.binding' <<<"$entry")" == "$binding" ]] || { access_error approval_required 14; return 14; }
  updated="$(access_jq -c --arg id "$id" --arg action "$action" 'del(.[$id][$action])' <<<"$approvals")" || return 6
  access_write approvals "$updated" || return $?
  access_jq -cn '{approved:true}'
}
access_approval_consume() { access_locked access_approval_consume_locked "$@"; }
access_redact() {
  # jq handles JSON string escaping; mask secret-looking runs in arbitrary text.
  sed -E 's/(cc-msg-|sk-|ghp_|gho_|github_pat_|AKIA)[A-Za-z0-9_=-]*/[REDACTED]/g; s/-----BEGIN[^-]*-----/[REDACTED]/g; s/(token|password|secret)=[^[:space:]" ,}]+/\1=[REDACTED]/g; s/sess-[a-fA-F0-9]{32}/[REDACTED]/g; s@(/[[:alnum:]_.-]+)+\.(sock|socket)@[REDACTED]@g; s@\\\\\.\\pipe\\[[:alnum:]_.\\-]+@[REDACTED]@g'
}
access_audit_verify() {
  local line seq=0 prev=genesis computed canon hash stored headseq headhash
  [[ -f "$ACCESS_DIR/audit.jsonl" ]] || {
    [[ ! -f "$ACCESS_DIR/audit-head.json" ]] && return 0
    access_error audit_tampered 7
  }
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -n "$line" ]] || { access_error audit_tampered 7; return 7; }
    access_jq -e 'type == "object" and (.seq|type == "number") and (.hash|type == "string") and (.prevHash|type == "string")' <<<"$line" >/dev/null 2>&1 || { access_error audit_tampered 7; return 7; }
    ((seq+=1))
    [[ "$(access_jq -r '.seq' <<<"$line")" == "$seq" && "$(access_jq -r '.prevHash' <<<"$line")" == "$prev" ]] || { access_error audit_tampered 7; return 7; }
    canon="$(access_jq -cS 'del(.hash)' <<<"$line")" || { access_error audit_tampered 7; return 7; }
    computed="$(printf '%s\n' "$canon" | access_hash)" || return 6
    hash="$(access_jq -r '.hash' <<<"$line")"
    [[ "$hash" == "$computed" ]] || { access_error audit_tampered 7; return 7; }
    prev="$hash"
  done <"$ACCESS_DIR/audit.jsonl"
  [[ -f "$ACCESS_DIR/audit-head.json" ]] || { access_error audit_tampered 7; return 7; }
  headseq="$(access_jq -r '.seq // empty' "$ACCESS_DIR/audit-head.json")"
  headhash="$(access_jq -r '.hash // empty' "$ACCESS_DIR/audit-head.json")"
  [[ "$headseq" == "$seq" && "$headhash" == "$prev" ]] || { access_error audit_tampered 7; return 7; }
}
access_audit_locked() {
  local input="$1" row seq=1 prev=genesis canon hash line tmp
  access_jq -e 'type == "object" and (.decision == "allow" or .decision == "deny" or .decision == "duplicate" or .decision == "uncertain")' <<<"$input" >/dev/null 2>&1 || { access_error invalid_argument 12; return 12; }
  access_audit_verify || return $?
  if [[ -f "$ACCESS_DIR/audit-head.json" ]]; then
    seq=$(( $(access_jq -r '.seq' "$ACCESS_DIR/audit-head.json") + 1 ))
    prev="$(access_jq -r '.hash' "$ACCESS_DIR/audit-head.json")"
  fi
  # Identifiers for sessions and arbitrary caller strings must not escape to audit.
  row="$(access_jq -c --argjson seq "$seq" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg prev "$prev" '
    {seq:$seq,ts:$ts,identity:(.identity // null),session_id:"[REDACTED]",herdr_session:"[REDACTED]",op:(.op // null),action_id:(.action_id // null),binding:(.binding // null),decision:.decision,code:(.code // null),prevHash:$prev}' <<<"$input" | access_redact)" || return 6
  canon="$(access_jq -cS . <<<"$row")" || return 6
  hash="$(printf '%s\n' "$canon" | access_hash)" || return 6
  line="$(access_jq -c --arg hash "$hash" '. + {hash:$hash}' <<<"$row")" || return 6
  printf '%s\n' "$line" >>"$ACCESS_DIR/audit.jsonl" || return 6
  tmp="$(mktemp "$ACCESS_DIR/.audit-head.XXXXXX")" || return 6
  if ! access_jq -cn --argjson seq "$seq" --arg hash "$hash" '{schema:1,seq:$seq,hash:$hash}' >"$tmp" || ! mv -f "$tmp" "$ACCESS_DIR/audit-head.json"; then rm -f "$tmp"; return 6; fi
  printf '%s\n' "$line"
}
access_audit() { access_locked access_audit_locked "$@"; }
access_identity_add_locked() {
  local id="$1" role="$2" session="$3" expires="$4" identities updated
  { access_valid_id "$id" && access_valid_id "$session"; } || { access_error invalid_argument 12; return 12; }
  [[ "$role" == observer || "$role" == operator || "$role" == admin ]] || { access_error invalid_argument 12; return 12; }
  [[ -z "$expires" || "$expires" =~ ^[0-9]+$ ]] || { access_error invalid_argument 12; return 12; }
  identities="$(access_read identities)" || return 6
  [[ "$(access_jq -r --arg id "$id" 'has($id)' <<<"$identities")" == false ]] || { access_error identity_exists 12; return 12; }
  updated="$(access_jq -c --arg id "$id" --arg role "$role" --arg session "$session" --arg expires "$expires" '.[$id]={role:$role,session:$session,expires:(if $expires == "" then null else ($expires|tonumber) end),revoked:false}' <<<"$identities")" || return 6
  access_write identities "$updated" || return $?
  access_jq -cn --arg id "$id" --arg role "$role" '{id:$id,role:$role,added:true}'
}
access_revoke_locked() {
  local id="$1" identities updated
  access_valid_id "$id" || { access_error invalid_argument 12; return 12; }
  identities="$(access_read identities)" || return 6
  [[ "$(access_jq -r --arg id "$id" 'has($id)' <<<"$identities")" == true ]] || { access_error unauthenticated 13; return 13; }
  updated="$(access_jq -c --arg id "$id" '.[$id].revoked=true' <<<"$identities")" || return 6
  access_write identities "$updated" || return $?
  access_jq -cn --arg id "$id" '{id:$id,revoked:true}'
}
access_approve_locked() {
  local id="$1" action="$2" binding="$3" approvals updated
  access_check_identity "$id" || return $?
  { access_valid_action "$action" && access_valid_hash "$binding"; } || { access_error invalid_argument 12; return 12; }
  approvals="$(access_read approvals)" || return 6
  updated="$(access_jq -c --arg id "$id" --arg action "$action" --arg binding "$binding" '.[$id][$action]={binding:$binding}' <<<"$approvals")" || return 6
  access_write approvals "$updated" || return $?
  access_jq -cn '{approved:true}'
}
access_key_line() {
  local id="$1" pubfile="$2" key bash_bin host
  access_check_identity "$id" >/dev/null || return $?
  [[ -f "$pubfile" ]] || { access_error invalid_argument 12; return 12; }
  key="$(<"$pubfile")"
  [[ "$key" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521))[[:space:]][A-Za-z0-9+/=]+([[:space:]][^[:cntrl:]]*)?$ ]] || { access_error invalid_argument 12; return 12; }
  bash_bin="$(command -v bash)"; host="$(dirname "$ACCESS_SCRIPT")/herdr-host.sh"
  [[ "$bash_bin" != *'"'* && "$host" != *'"'* ]] || { access_error invalid_argument 12; return 12; }
  printf 'restrict,command="%s %s --identity %s" %s\n' "$bash_bin" "$host" "$id" "$key"
}
access_usage() { echo 'usage: herdr-access.sh identity add --id I --role ROLE --session S [--expires EPOCH|ISO] | revoke --id I | key-line --id I --pubkey FILE | approve --id I --action-id A --binding SHA256 | audit verify|show' >&2; return 64; }
access_main() {
  local cmd="${1:-}" sub="${2:-}" id='' role='' session='' expires='' action='' binding='' pubkey='' parsed
  case "$cmd" in
    audit)
      [[ $# -eq 2 ]] || { access_usage; return $?; }
      case "$sub" in
        verify) access_audit_verify ;;
        show) access_audit_verify || return $?; [[ ! -f "$ACCESS_DIR/audit.jsonl" ]] || cat "$ACCESS_DIR/audit.jsonl" ;;
        *) access_usage ;;
      esac
      return $? ;;
    identity) [[ "$sub" == add ]] || { access_usage; return $?; }; shift 2 ;;
    revoke|key-line|approve) shift ;;
    *) access_usage; return $? ;;
  esac
  while (( $# )); do
    (( $# >= 2 )) || { access_usage; return $?; }
    case "$1" in
      --id) id="$2" ;; --role) role="$2" ;; --session) session="$2" ;;
      --expires) expires="$2" ;; --action-id) action="$2" ;;
      --binding) binding="$2" ;; --pubkey) pubkey="$2" ;;
      *) access_usage; return $? ;;
    esac
    shift 2
  done
  case "$cmd" in
    identity)
      [[ -n "$id" && -n "$role" && -n "$session" && -z "$action" && -z "$binding" && -z "$pubkey" ]] || { access_usage; return $?; }
      if [[ -n "$expires" && ! "$expires" =~ ^[0-9]+$ ]]; then
        parsed="$(date -u -d "$expires" +%s 2>/dev/null)" || { access_error invalid_argument 12; return 12; }
        expires="$parsed"
      fi
      access_locked access_identity_add_locked "$id" "$role" "$session" "$expires" ;;
    revoke)
      [[ -n "$id" && -z "$role$session$expires$action$binding$pubkey" ]] || { access_usage; return $?; }
      access_locked access_revoke_locked "$id" ;;
    key-line)
      [[ -n "$id" && -n "$pubkey" && -z "$role$session$expires$action$binding" ]] || { access_usage; return $?; }
      access_key_line "$id" "$pubkey" ;;
    approve)
      [[ -z "${SSH_CONNECTION:-}" && -z "${SSH_ORIGINAL_COMMAND:-}" ]] || { access_error local_approval_required 3; return 3; }
      [[ -n "$id" && -n "$action" && -n "$binding" && -z "$role$session$expires$pubkey" ]] || { access_usage; return $?; }
      access_locked access_approve_locked "$id" "$action" "$binding" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  access_main "$@"
fi
