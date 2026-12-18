#!/usr/bin/env bash
# Push adapter of the notification outbox, contract issue-workflow-push version 1
# (../push-contract.md and .json). `push-service.sh enable` registers it as a `command`
# adapter: no arguments, one issue-workflow-notification version 1 on stdin.
#
# Sends the fixed message of the notification type to every active device and records one
# receipt chain per (device, notification id): send_started before the provider call, then
# sent, send_failed or send_rejected. A device that has `sent` is never sent to again. A
# send_started without a result is an interrupted pass: the provider cache is asked first.
# Nothing but these receipts is written.
#
# Exits: 0 every active device sent or skipped, 75 at least one device retryable (also an
# unavailable store or a corrupt audit, so the outbox tries again), 65 otherwise: refused
# input, a rejected device or no active device. 99 only through the crash test hook.

PADP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PADP_CONTRACT="$PADP_DIR/../push-contract.json"
# The outbox stops an adapter after 10 s and a provider call takes up to 3 s: no call
# starts after this second. A device left out counts as retryable.
PADP_LAST_START=4
# Waiting for the store lock must fit into the same limit.
PADP_LOCK_SECONDS=2
# Allowed clock difference to the provider when its cache is read.
PADP_SKEW=60

# Reads stdin. Sets PADP_ID, PADP_AT, PADP_TITLE and PADP_MESSAGE or exits 65.
padp_read() {
  local line
  # shellcheck disable=SC2016
  line="$(head -c 65536 | push_jq -rs --slurpfile contract "$PADP_CONTRACT" '
    $contract[0].message as $m
    | select(length == 1) | .[0]
    | select(type == "object" and .contract == "issue-workflow-notification" and .version == 1)
    | select([.id, .type, .recordedAt] | all(type == "string"))
    | .type as $type | select($m.texts | has($type))
    | select(.issue == null or (.issue | type == "number" and . >= 1 and . <= 999999999 and . == floor))
    | [.id, (.recordedAt | fromdate), $m.title,
       $m.texts[$type] + (if .issue == null then "" else (.issue | floor | tostring) as $n | $m.issue_suffix | sub("<n>"; $n) end)]
    | @tsv' 2>/dev/null)" || exit 65
  IFS=$'\t' read -r PADP_ID PADP_AT PADP_TITLE PADP_MESSAGE <<<"$line"
  [[ "$PADP_ID" =~ ^n-[0-9a-f]{32}$ && "$PADP_AT" =~ ^[0-9]+$ && -n "$PADP_MESSAGE" ]] || exit 65
}

# Opens the store with the current time.
padp_open() { push_clock; push_open; }

# padp_load <device>: under the lock, sets PADP_SERVER, PADP_LINK, PADP_ACTIVATED, the last
# receipt PADP_LAST, the number of attempts PADP_TRIES and the time of the first attempt
# PADP_SINCE. Returns 1 when the device is not active (any more).
padp_load() {
  local record rc=0 state
  record="$(push_device_get "$1")" || rc=$?
  (( rc != 3 )) || return 1
  (( rc == 0 )) || exit "$rc"
  # shellcheck disable=SC2016
  record="$({ printf '%s\n' "$record" && push_receipts "$PADP_ID"; } | push_jq -rs --arg d "$1" '
    .[0] as $device | .[1:] | map(select(.device == $d)) | map(select(.type == "send_started")) as $starts
    | [$device.effectiveState, $device.server, $device.link, ($device.activatedAt // $device.createdAt | fromdate),
       (last.type // "none"), ($starts | length), ($starts[0].at // "1970-01-01T00:00:00Z" | fromdate)] | @tsv')" || exit 75
  IFS=$'\t' read -r state PADP_SERVER PADP_LINK PADP_ACTIVATED PADP_LAST PADP_TRIES PADP_SINCE <<<"$record"
  [[ "$state" == active ]] || return 1
}

# padp_record <receipt> <device> [code]: the attempt is PADP_TRIES.
padp_record() {
  push_append "$1" "{\"device\":\"$2\",\"id\":\"$PADP_ID\",\"attempt\":$PADP_TRIES${3:+,\"code\":\"$3\"}}"
}

# padp_device <device>: sets PADP_RESULT to done, retry, rejected or gone.
padp_device() {
  local rc=0 asked=''
  PADP_RESULT=gone
  while :; do
    # The state is read under the lock directly before the call, so a device that was
    # revoked, blocked or expired during this pass gets nothing.
    padp_open
    padp_load "$1" || { push_unlock; return 0; }
    if [[ "$PADP_LAST" == sent ]]; then PADP_RESULT='done'; push_unlock; return 0; fi
    if (( PADP_AT < PADP_ACTIVATED )); then
      [[ "$PADP_LAST" == skipped_before_binding ]] || padp_record skipped_before_binding "$1"
      PADP_RESULT='done'
      push_unlock
      return 0
    fi
    if (( SECONDS > PADP_LAST_START )); then
      # The cache did not help and used up the time. Closing the attempt lets the next pass
      # send at once, so a hanging cache cannot consume every pass.
      [[ -z "$asked" ]] || padp_record send_failed "$1" not_seen_in_cache
      PADP_RESULT=retry
      push_unlock
      return 0
    fi
    if ! push_secret_read "$1"; then
      padp_record send_rejected "$1" secret_missing
      PADP_RESULT=rejected
      push_unlock
      return 0
    fi
    [[ "$PADP_LAST" == send_started && -z "$asked" ]] || break
    push_unlock
    asked=1
    if push_ntfy_seen "$PADP_SERVER" "$PUSH_TOPIC" "$PADP_ID" "$((PADP_SINCE > PADP_SKEW ? PADP_SINCE - PADP_SKEW : 0))"; then
      padp_open
      padp_record sent "$1" seen_in_cache
      push_unlock
      PADP_RESULT='done'
      return 0
    fi
  done

  PADP_TRIES=$((PADP_TRIES + 1))
  padp_record send_started "$1"
  push_unlock
  push_crash send_started
  push_ntfy_send "$PADP_SERVER" "$PUSH_TOPIC" "$PADP_TITLE" "$PADP_MESSAGE" "$PADP_LINK" "$PADP_ID" || rc=$?
  (( rc != 0 )) || push_crash provider_accepted
  padp_open
  case "$rc" in
    0) padp_record sent "$1" "$PUSH_NTFY_CODE"; PADP_RESULT='done' ;;
    65) padp_record send_rejected "$1" "$PUSH_NTFY_CODE"; PADP_RESULT=rejected ;;
    *) padp_record send_failed "$1" "$PUSH_NTFY_CODE"; PADP_RESULT=retry ;;
  esac
  push_unlock
}

# The store functions exit with the codes of the command line; the outbox must see any of
# them as retryable.
padp_exit() {
  local rc=$?
  trap - EXIT
  push_unlock
  case "$rc" in 0|65|99) exit "$rc" ;; *) exit 75 ;; esac
}

padp_main() {
  local devices receipts order device ok=0 retry=0 rejected=0
  (( $# == 0 )) || exit 65
  command -v jq >/dev/null 2>&1 && [[ -r "$PADP_CONTRACT" ]] || exit 75
  # shellcheck source=push-devices.sh
  . "$PADP_DIR/push-devices.sh"
  # shellcheck source=push-ntfy.sh
  . "$PADP_DIR/push-ntfy.sh"
  trap padp_exit EXIT
  padp_read
  export CLAUDE_ISSUE_FENCE_LOCK_SECONDS="$PADP_LOCK_SECONDS"
  push_paths

  padp_open
  devices="$(push_devices_list)" || exit 75
  receipts="$(push_receipts "$PADP_ID")" || exit 75
  push_unlock
  # Fewest attempts first, so a hanging device cannot starve the others.
  # shellcheck disable=SC2016
  order="$(printf '%s\n%s\n' "$devices" "$receipts" | push_jq -rs '
    map(select(.type == "send_started").device) as $starts
    | [.[] | select(.effectiveState == "active") | .id as $id | {id:$id, tries:([$starts[] | select(. == $id)] | length)}]
    | sort_by(.tries)[].id')" || exit 75
  for device in $order; do
    padp_device "$device"
    case "$PADP_RESULT" in
      'done') ok=$((ok + 1)) ;;
      retry) retry=$((retry + 1)) ;;
      rejected) rejected=$((rejected + 1)) ;;
    esac
  done
  (( retry == 0 )) || exit 75
  (( rejected == 0 && ok > 0 )) || exit 65
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  padp_main "$@"
fi
