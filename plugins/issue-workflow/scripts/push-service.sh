#!/usr/bin/env bash
# Push command line, contract issue-workflow-push version 1 (../push-contract.md and
# .json). Store and audit: push-devices.sh. Provider port: push-ntfy.sh.
#
# Commands (one JSON object on stdout; device list and log print JSON lines):
#   device add --name <text> --platform ios|windows|macos --link <url>
#       [--server <https origin>] [--days <1-365>] --consent
#     creates a pending device and prints its subscribe address once; without --consent it
#     only prints the consent text and fails
#   device challenge --id <id>             sends a pairing number to the device
#   device confirm --id <id> --code <nnnnnn>  activates the device. The number is stored as
#     a hash, valid 10 minutes, single use, 5 tries; it permits nothing else
#   device list | device block|unblock|revoke --id <id>   revoke deletes the secret, final
#   device renew --id <id> [--days <1-365>] --consent
#   enable | disable     the push adapter in the notification outbox
#   status | log | verify   read only
#
# Failures print {"error":<code>}. Exits: 0 ok, 3 not found, 4 invalid value (also missing
# consent and a wrong pairing number), 5 conflict, 6 lock, write or provider unavailable,
# 7 audit corrupt, 64 usage.

PUSH_SERVICE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PUSH_CONSENT_VERSION=1
PUSH_CONSENT_TEXT='Push messages to this device go through the named push server. The server sees the secret topic, a fixed text, the issue number or a pairing number, the link with its host name and the time of each message. Anyone who knows the topic can read the messages. A message permits nothing; consent ends with the expiry or the revocation of the device.'
PUSH_CHALLENGE_SECONDS=600
PUSH_CHALLENGE_TRIES=5

push_usage() {
  echo 'usage: push-service.sh device add --name <text> --platform ios|windows|macos --link <url> [--server <https origin>] [--days <1-365>] --consent | device challenge|block|unblock|revoke --id <id> | device confirm --id <id> --code <number> | device renew --id <id> [--days <1-365>] --consent | device list | enable | disable | status | log | verify' >&2
  exit 64
}

# push_args <allowed options> <args...>: sets OPT_*.
push_args() {
  local allowed=" $1 "
  shift
  OPT_ID='' OPT_NAME='' OPT_PLATFORM='' OPT_LINK='' OPT_SERVER=https://ntfy.sh OPT_DAYS=90 OPT_CODE='' OPT_CONSENT=''
  while (( $# > 0 )); do
    [[ "$1" == --* && "$allowed" == *" $1 "* ]] || push_usage
    if [[ "$1" == --consent ]]; then OPT_CONSENT=1; shift; continue; fi
    (( $# >= 2 )) || push_usage
    case "$1" in
      --id) OPT_ID="$2" ;;
      --name) OPT_NAME="$2" ;;
      --platform) OPT_PLATFORM="$2" ;;
      --link) OPT_LINK="$2" ;;
      --server) OPT_SERVER="${2%/}" ;;
      --days) OPT_DAYS="$2" ;;
      --code) OPT_CODE="$2" ;;
    esac
    shift 2
  done
}

push_require_consent() {
  [[ -z "$OPT_CONSENT" ]] || return 0
  # shellcheck disable=SC2016
  push_jq -cn --argjson v "$PUSH_CONSENT_VERSION" --arg text "$PUSH_CONSENT_TEXT" \
    '{error:"consent_required", consent:{version:$v, text:$text}}'
  exit 4
}

push_require_days() { [[ "$OPT_DAYS" =~ ^[1-9][0-9]{0,2}$ ]] && (( OPT_DAYS <= 365 )) || push_bad days; }

# Loads the record of --id into PUSH_DEVICE; the caller holds the lock.
push_require_device() {
  local rc=0
  PUSH_DEVICE="$(push_device_get "$OPT_ID")" || rc=$?
  if (( rc == 3 )); then push_die unknown_device 3; fi
  if (( rc != 0 )); then printf '%s\n' "$PUSH_DEVICE"; exit "$rc"; fi
}

push_field() { push_jq -r ".$1" <<<"$PUSH_DEVICE"; }

push_print_device() { push_device_get "$OPT_ID" | push_jq -c '{id, state, effectiveState, expiresAt}'; }

# Read-only commands create nothing: without a directory there is no device and no event.
push_read_open() {
  PUSH_SEQ=0 PUSH_SEQ_HASH=genesis
  [[ ! -d "$PUSH_DIR" ]] || push_open
}

push_device_add() {
  local id hex record field
  push_args '--name --platform --link --server --days --consent' "$@"
  [[ -n "$OPT_NAME" && -n "$OPT_PLATFORM" && -n "$OPT_LINK" ]] || push_usage
  [[ "$OPT_NAME" != *[[:cntrl:]]* && "$OPT_NAME" == *[![:space:]]* ]] && (( ${#OPT_NAME} <= 64 )) || push_bad name
  [[ "$OPT_PLATFORM" =~ ^(ios|windows|macos)$ ]] || push_bad platform
  push_valid_link "$OPT_LINK" || push_bad link
  push_valid_server "$OPT_SERVER" || push_bad server
  push_require_days
  # Checked here, so that a later audit event or message never fails on these values.
  for field in name link server; do
    case "$field" in name) record="$OPT_NAME" ;; link) record="$OPT_LINK" ;; server) record="$OPT_SERVER" ;; esac
    printf '%s' "$record" | push_jq -Rs . | push_safe || push_bad "$field"
  done
  push_require_consent
  hex="$(push_random_hex 8)" || push_die random_failed 6
  id="d-$hex" OPT_ID="d-$hex"
  # Through stdin: Git Bash would rewrite a value that looks like a path as an argument.
  # shellcheck disable=SC2016
  record="$(printf '%s\037%s\037%s' "$OPT_NAME" "$OPT_LINK" "$OPT_SERVER" \
    | push_jq -cRs --arg id "$id" --arg platform "$OPT_PLATFORM" --argjson days "$OPT_DAYS" \
      --argjson now "$PUSH_NOW" --argjson v "$PUSH_CONSENT_VERSION" '
      split("\u001f") as [$name, $link, $server]
      | {id:$id, name:$name, platform:$platform, provider:"ntfy", server:$server, link:$link, state:"pending",
         consent:{version:$v, at:($now | todate)}, createdAt:($now | todate), activatedAt:null,
         expiresAt:($now + $days * 86400 | todate)}')" || push_die write_failed 6
  push_open
  push_secret_create "$id"
  push_append device_added "$(push_jq -c '{device:.id, platform, provider, server, consent, expiresAt}' <<<"$record")"
  # shellcheck disable=SC2016
  push_store_update '.devices[$id] = $record' --arg id "$id" --argjson record "$record"
  push_unlock
  # The only output of the topic; it joins the JSON in the shell, not in an argv.
  # shellcheck disable=SC2016
  record="$(push_jq -c --arg text "$PUSH_CONSENT_TEXT" '{id, state, consent:(.consent + {text:$text})}' <<<"$record")"
  printf '%s,"subscribe":"%s/%s"}\n' "${record%\}}" "$OPT_SERVER" "$PUSH_TOPIC"
}

# push_code_hash <id> <number>: keyed with the topic, because the hash of six digits alone
# is found by trying all of them. Needs PUSH_TOPIC.
push_code_hash() { printf '%s:%s:%s\n' "$PUSH_TOPIC" "$1" "$2" | push_sha256; }

push_random_code() {
  local hex
  while :; do
    hex="$(push_random_hex 4)" || return 1
    # The largest multiple of 1000000 below 2^32 keeps every number equally likely.
    (( 16#$hex >= 4294000000 )) || { printf '%06d\n' "$((16#$hex % 1000000))"; return 0; }
  done
}

push_device_challenge() {
  local code hash nonce rc=0
  push_args '--id' "$@"
  [[ -n "$OPT_ID" ]] || push_usage
  push_open
  push_require_device
  case "$(push_field effectiveState)" in
    pending) ;;
    expired) push_die device_expired 5 ;;
    *) push_die invalid_transition 5 ;;
  esac
  push_secret_read "$OPT_ID" || push_die secret_missing 3
  code="$(push_random_code)" || push_die random_failed 6
  nonce="$(push_random_hex 8)" || push_die random_failed 6
  hash="$(push_code_hash "$OPT_ID" "$code")"
  push_append device_challenged "{\"device\":\"$OPT_ID\"}"
  # shellcheck disable=SC2016
  push_store_update '.challenges[$id] = {hash:$hash, expiresAt:($until | todate), tries:0}' \
    --arg id "$OPT_ID" --arg hash "$hash" --argjson until "$((PUSH_NOW + PUSH_CHALLENGE_SECONDS))"
  push_unlock
  push_ntfy_send "$(push_field server)" "$PUSH_TOPIC" 'Software Factory' "Pairing number: $code" \
    "$(push_field link)" "p-$nonce" || rc=$?
  if (( rc != 0 )); then
    [[ "$rc" == 65 ]] && rc=provider_rejected || rc=provider_unavailable
    printf '{"error":"%s","code":"%s"}\n' "$rc" "$PUSH_NTFY_CODE"
    exit 6
  fi
  push_jq -cn --arg id "$OPT_ID" --argjson until "$((PUSH_NOW + PUSH_CHALLENGE_SECONDS))" \
    '{id:$id, state:"pending", challengeExpiresAt:($until | todate)}'
}

push_device_confirm() {
  local challenge tries
  push_args '--id --code' "$@"
  [[ -n "$OPT_ID" && -n "$OPT_CODE" ]] || push_usage
  [[ "$OPT_CODE" =~ ^[0-9]{6}$ ]] || push_bad code
  push_open
  push_require_device
  case "$(push_field effectiveState)" in
    pending) ;;
    expired) push_die device_expired 5 ;;
    *) push_die invalid_transition 5 ;;
  esac
  push_secret_read "$OPT_ID" || push_die secret_missing 3
  # shellcheck disable=SC2016
  challenge="$(push_store '.challenges[$id] // empty | "\(.hash) \(.tries) \((.expiresAt | fromdate) <= $now)"' \
    -r --arg id "$OPT_ID" --argjson now "$PUSH_NOW")" || push_die store_corrupt 6
  [[ -n "$challenge" ]] || push_die no_challenge 5
  if [[ "$challenge" == *' true' ]]; then
    push_append device_challenge_failed "{\"device\":\"$OPT_ID\",\"reason\":\"expired\"}"
    # shellcheck disable=SC2016
    push_store_update 'del(.challenges[$id])' --arg id "$OPT_ID"
    push_die challenge_expired 5
  fi
  if [[ "${challenge%% *}" != "$(push_code_hash "$OPT_ID" "$OPT_CODE")" ]]; then
    tries="${challenge#* }" tries="$((${tries%% *} + 1))"
    push_append device_challenge_failed "{\"device\":\"$OPT_ID\",\"reason\":\"wrong_code\",\"tries\":$tries}"
    # shellcheck disable=SC2016
    push_store_update 'if $tries >= $max then del(.challenges[$id]) else .challenges[$id].tries = $tries end' \
      --arg id "$OPT_ID" --argjson tries "$tries" --argjson max "$PUSH_CHALLENGE_TRIES"
    printf '{"error":"wrong_code","triesLeft":%s}\n' "$((PUSH_CHALLENGE_TRIES - tries))"
    exit 4
  fi
  push_append device_activated "{\"device\":\"$OPT_ID\"}"
  # shellcheck disable=SC2016
  push_store_update 'del(.challenges[$id]) | .devices[$id] |= (.state = "active" | .activatedAt = ($now | todate))' \
    --arg id "$OPT_ID" --argjson now "$PUSH_NOW"
  push_unlock
  push_print_device
}

# push_device_move <from> <to> <event> <args...>
push_device_move() {
  local from="$1" to="$2" event="$3"
  shift 3
  push_args '--id' "$@"
  [[ -n "$OPT_ID" ]] || push_usage
  push_open
  push_require_device
  [[ "$(push_field state)" == "$from" ]] || push_die invalid_transition 5
  push_append "$event" "{\"device\":\"$OPT_ID\"}"
  # shellcheck disable=SC2016
  push_store_update '.devices[$id].state = $to' --arg id "$OPT_ID" --arg to "$to"
  push_unlock
  push_print_device
}

push_device_renew() {
  local payload
  push_args '--id --days --consent' "$@"
  [[ -n "$OPT_ID" ]] || push_usage
  push_require_days
  push_require_consent
  push_open
  push_require_device
  [[ "$(push_field state)" != revoked ]] || push_die invalid_transition 5
  # shellcheck disable=SC2016
  payload="$(push_jq -cn --arg id "$OPT_ID" --argjson now "$PUSH_NOW" --argjson days "$OPT_DAYS" --argjson v "$PUSH_CONSENT_VERSION" \
    '{device:$id, consent:{version:$v, at:($now | todate)}, expiresAt:($now + $days * 86400 | todate)}')"
  push_append device_renewed "$payload"
  # shellcheck disable=SC2016
  push_store_update '.devices[$p.device] += {consent:$p.consent, expiresAt:$p.expiresAt}' --argjson p "$payload"
  push_unlock
  push_print_device
}

push_device_revoke() {
  push_args '--id' "$@"
  [[ -n "$OPT_ID" ]] || push_usage
  push_open
  push_require_device
  [[ "$(push_field state)" != revoked ]] || push_die invalid_transition 5
  # The secret goes first: after an interruption nothing can be sent and revoke can be
  # repeated.
  push_secret_delete "$OPT_ID"
  push_append device_revoked "{\"device\":\"$OPT_ID\"}"
  # shellcheck disable=SC2016
  push_store_update 'del(.challenges[$id]) | .devices[$id].state = "revoked"' --arg id "$OPT_ID"
  push_unlock
  push_print_device
}

push_cmd_device() {
  local action="${1:-}"
  [[ -n "$action" ]] || push_usage
  shift
  case "$action" in
    add) push_device_add "$@" ;;
    challenge) push_device_challenge "$@" ;;
    confirm) push_device_confirm "$@" ;;
    list)
      (( $# == 0 )) || push_usage
      push_read_open
      push_devices_list ;;
    block) push_device_move active blocked device_blocked "$@" ;;
    unblock) push_device_move blocked active device_unblocked "$@" ;;
    renew) push_device_renew "$@" ;;
    revoke) push_device_revoke "$@" ;;
    *) push_usage ;;
  esac
}

push_cmd_enable() {
  local devices
  push_read_open
  devices="$(push_devices_list)" || { printf '%s\n' "$devices"; exit 6; }
  push_unlock
  push_jq -es 'any(.[]; .effectiveState == "active")' <<<"$devices" >/dev/null || push_die no_active_device 5
  bash "$PUSH_SERVICE_DIR/notification-service.sh" adapter set --adapter push --kind command \
    --path "$PUSH_SERVICE_DIR/push-adapter.sh"
}

push_cmd_status() {
  local devices
  push_read_open
  devices="$(push_devices_list)" || { printf '%s\n' "$devices"; exit 6; }
  # shellcheck disable=SC2016
  push_jq -cs --argjson seq "$PUSH_SEQ" '. as $all
    | {contract:"issue-workflow-push", version:1, seq:$seq, devices:(
        reduce ("pending", "active", "blocked", "revoked", "expired") as $s ({total:($all | length)};
          .[$s] = ([$all[] | select(.effectiveState == $s)] | length)))}' <<<"$devices"
}

push_cmd_verify() {
  if [[ -d "$PUSH_DIR" ]]; then
    push_lock
    if ! push_verify; then
      printf '{"ok":false,"error":"audit_corrupt","reason":"%s"}\n' "$PUSH_REASON"
      exit 7
    fi
  else PUSH_SEQ=0 PUSH_SEQ_HASH=genesis; fi
  printf '{"ok":true,"seq":%s,"hash":"%s"}\n' "$PUSH_SEQ" "$PUSH_SEQ_HASH"
}

push_main() {
  local cmd="${1:-}"
  [[ -n "$cmd" ]] && command -v jq >/dev/null 2>&1 || push_usage
  shift
  # shellcheck source=push-devices.sh
  . "$PUSH_SERVICE_DIR/push-devices.sh"
  # shellcheck source=push-ntfy.sh
  . "$PUSH_SERVICE_DIR/push-ntfy.sh"
  [[ "$cmd" == device ]] || (( $# == 0 )) || push_usage
  push_paths
  push_clock
  trap push_unlock EXIT
  case "$cmd" in
    device) push_cmd_device "$@" ;;
    enable) push_cmd_enable ;;
    disable) bash "$PUSH_SERVICE_DIR/notification-service.sh" adapter disable --adapter push ;;
    status) push_cmd_status ;;
    log)
      push_read_open
      [[ ! -f "$PUSH_LOG" ]] || push_jq -c . "$PUSH_LOG" ;;
    verify) push_cmd_verify ;;
    *) push_usage ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  push_main "$@"
fi
