#!/usr/bin/env bash
# Provider usage observations from saved pane text. Source this file for
# usage_adapter_load <claude|codex>, then call usage_native_events,
# usage_reset_at <pane-text> [now-epoch], or usage_capacity <pane-text> <exhausted-ERE>.
# CLI: usage-adapters.sh native-events|reset-at|capacity <kind> [--pane-file <path>] [--now <epoch>]
# reset-at prints {"resetAt":<UTC epoch or null>,"resetSource":"reset_timestamp"|"retry_after"|null}.
# capacity prints {"capacity":"available"|"exhausted"|"unknown"}.
# The CLI reads the profile's exhausted ERE from USAGE_EXHAUSTED_ERE; no
# provider-specific exhaustion expression lives in these adapters.
# A kept pane still shows the limit text of an earlier pause. usage_known_limits
# records the limit lines of a pane, usage_strip_known removes them from a later
# read, so only a limit reported since then can match.

usage_adapters_usage() {
  echo 'usage: usage-adapters.sh native-events|reset-at|capacity <kind> [--pane-file <path>] [--now <epoch>]' >&2
  printf '{"error":"usage"}\n'
  return 64
}

usage_adapter_load() {
  case "$1" in
    claude|codex) source "$(dirname "${BASH_SOURCE[0]}")/usage-adapters/$1.sh" ;;
    *) printf '{"error":"unknown_provider"}\n'; return 3 ;;
  esac
}

# usage_limit_keys <pane-text> <exhausted-ERE>: one "<line number>TAB<key>" per
# matching line. The key is the line with up to two non-blank lines before it
# (separator 0x1f), so an equal message below newer output has another key.
usage_limit_keys() {
  local pane="${1//$'\r'/}" ere="$2" number i line key count
  local -a lines=()
  [[ -n "$pane" && -n "$ere" ]] || return 0
  mapfile -t lines <<<"$pane"
  while IFS= read -r number; do
    [[ "$number" =~ ^[0-9]+$ ]] || continue
    key='' count=0
    for ((i=number-1; i>=0 && count<3; i--)); do
      line="${lines[i]}"
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%"${line##*[![:space:]]}"}"
      [[ -n "$line" ]] || continue
      if (( count == 0 )); then key="$line"; else key="$line"$'\x1f'"$key"; fi
      count=$((count + 1))
    done
    printf '%s\t%s\n' "$number" "$key"
  done < <(grep -nE -- "$ere" <<<"$pane" 2>/dev/null | cut -d: -f1)
}

# usage_known_limits <pane-text> <exhausted-ERE>: the keys as one JSON array.
usage_known_limits() {
  usage_limit_keys "$1" "$2" | cut -f2- | jq -R . | jq -sc . | tr -d '\r'
}

# usage_strip_known <pane-text> <exhausted-ERE> <known JSON array>: the pane
# without its known limit lines. Each known key removes one line. A line at the
# top of the read can have lost its context and then matches a key by its end.
usage_strip_known() {
  local pane="${1//$'\r'/}" number key i
  local -a lines=() known=()
  mapfile -t known < <(jq -r '.[]?' <<<"${3:-[]}" | tr -d '\r')
  mapfile -t lines <<<"$pane"
  while IFS=$'\t' read -r number key; do
    [[ -n "$number" ]] || continue
    for i in "${!known[@]}"; do
      if [[ "${known[i]}" == "$key" ]] \
        || [[ "$key" != *$'\x1f'*$'\x1f'* && "${known[i]}" == *$'\x1f'"$key" ]]; then
        unset 'known[i]' 'lines[number-1]'
        break
      fi
    done
  done < <(usage_limit_keys "$pane" "$2")
  (( ${#lines[@]} == 0 )) || printf '%s\n' "${lines[@]}"
}

# Absolute dates: only fully specified, zone-qualified times are accepted. GNU date converts
# offsets to UTC and -d rejects impossible calendar values.
usage_parse_absolute() {
  local stamp="$1" epoch
  [[ "$stamp" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[T\ ]+[0-9]{2}:[0-9]{2}(:[0-9]{2})?(Z|UTC|GMT|[+-][0-9]{2}:[0-9]{2})$ ]] || return 1
  epoch="$(date -u -d "$stamp" +%s 2>/dev/null)" || return 1
  printf '%s\n' "$epoch"
}

# A clock time without a date ("3:39 PM", "3pm (Europe/Berlin)"), as the CLIs
# print it in the zone of the host. A named zone is used when the host has its
# zone data; otherwise the host zone applies. The result is the next such
# time when it is at most 12 hours away ("resets 2am" in the evening). Otherwise
# the message is probably old: no value, so the caller uses its backoff.
# With a date ("Dec 20th, 2026 3:39 PM") the result is that time, past or not;
# without a year it is the one nearest to now.
usage_parse_clock() {
  local hour="$1" minute="${2:-00}" half="${3,,}" zone="${4:-}" now="$5" month="${6:-}" mday="${7:-}" year="${8:-}" day epoch
  (( 10#$hour >= 1 && 10#$hour <= 12 && 10#$minute <= 59 )) || return 1
  hour=$((10#$hour % 12))
  [[ "$half" != pm ]] || hour=$((hour + 12))
  (
    if [[ "$zone" =~ ^[A-Za-z_]+(/[A-Za-z0-9_+-]+)*$ && -f "/usr/share/zoneinfo/$zone" ]]; then export TZ="$zone"; fi
    if [[ -n "$month" ]]; then
      case "${month,,}" in
        jan*) month=01 ;; feb*) month=02 ;; mar*) month=03 ;; apr*) month=04 ;;
        may) month=05 ;; jun*) month=06 ;; jul*) month=07 ;; aug*) month=08 ;;
        sep*) month=09 ;; oct*) month=10 ;; nov*) month=11 ;; dec*) month=12 ;;
        *) exit 1 ;;
      esac
      day="${year:-$(date -d "@$now" +%Y)}"
      epoch="$(date -d "$day-$month-$mday $hour:$minute" +%s 2>/dev/null)" || exit 1
      if [[ -z "$year" ]]; then
        if (( now - epoch > 15768000 )); then day=$((day + 1)); elif (( epoch - now > 15768000 )); then day=$((day - 1)); fi
        epoch="$(date -d "$day-$month-$mday $hour:$minute" +%s 2>/dev/null)" || exit 1
      fi
      printf '%s\n' "$epoch"
      exit 0
    fi
    day="$(date -d "@$now" +%F 2>/dev/null)" || exit 1
    epoch="$(date -d "$day $hour:$minute" +%s 2>/dev/null)" || exit 1
    if (( epoch <= now )); then
      epoch="$(date -d "$day $hour:$minute 1 day" +%s 2>/dev/null)" || exit 1
    fi
    (( epoch - now <= 43200 )) || exit 1
    printf '%s\n' "$epoch"
  )
}

# Accept numeric Retry-After seconds or a fully specified duration. A bare
# number after "in" has no unit and must not become a guessed timestamp.
usage_parse_relative() {
  local value="${1,,}" now="$2" total=0 count unit rest
  value="${value//,/ }"
  if [[ "$value" =~ ^[0-9]+$ ]]; then
    (( ${#value} <= 9 )) || return 1
    printf '%s\n' "$((now + 10#$value))"
    return
  fi
  rest="$value"
  while [[ "$rest" =~ ^[[:space:]]*([0-9]+)[[:space:]]*(seconds?|secs?|s|minutes?|mins?|m|hours?|hrs?|h|days?|d)([[:space:]]*.*)$ ]]; do
    count="${BASH_REMATCH[1]}" unit="${BASH_REMATCH[2]}" rest="${BASH_REMATCH[3]}"
    (( ${#count} <= 9 )) || return 1
    case "$unit" in
      s|sec|secs|second|seconds) total=$((total + 10#$count)) ;;
      m|min|mins|minute|minutes) total=$((total + 10#$count * 60)) ;;
      h|hr|hrs|hour|hours) total=$((total + 10#$count * 3600)) ;;
      d|day|days) total=$((total + 10#$count * 86400)) ;;
    esac
  done
  [[ "$rest" =~ ^[[:space:]]*$ && "$value" != "$rest" ]] || return 1
  printf '%s\n' "$((now + total))"
}

# The last reset information wins: older limit messages are above newer ones.
usage_parse_reset() {
  local pane="$1" now="$2" line candidate value
  local lead='([Rr]esets?([[:space:]]+at)?|[Tt]ry[[:space:]]+again[[:space:]]+at)[[:space:]]+'
  local clock='([0-9]{1,2})(:([0-9]{2}))?[[:space:]]*([AaPp][Mm])([[:space:]]*\(([A-Za-z0-9_/+-]+)\))?[[:space:].!]*$'
  local months='(Jan(uary)?|Feb(ruary)?|Mar(ch)?|Apr(il)?|May|June?|July?|Aug(ust)?|Sept?(ember)?|Oct(ober)?|Nov(ember)?|Dec(ember)?)'
  local dated="$lead$months"'[[:space:]]+([0-9]{1,2})(st|nd|rd|th)?(,?[[:space:]]+([0-9]{4}))?,?[[:space:]]+(at[[:space:]]+)?'"$clock"
  usage_reset_source='' usage_reset_value=null
  while IFS= read -r line; do
    line="${line%$'\r'}"
    if [[ "$line" =~ [Rr]esets?[[:space:]]+at[[:space:]]+([0-9]{4}-[0-9]{2}-[0-9]{2}[T\ ][0-9]{2}:[0-9]{2}(:[0-9]{2})?(Z|UTC|GMT|[+-][0-9]{2}:[0-9]{2}))[[:space:].!]*$ ]]; then
      candidate="${BASH_REMATCH[1]}"
      if value="$(usage_parse_absolute "$candidate")"; then
        usage_reset_value="$value" usage_reset_source=reset_timestamp
        continue
      fi
    fi
    if [[ "$line" =~ [Rr]etry-[Aa]fter:[[:space:]]*([0-9]+([[:space:]]*[a-zA-Z]+([[:space:]]+[0-9]+[[:space:]]*[a-zA-Z]+)*)?)[[:space:].!]*$ ]]; then
      candidate="${BASH_REMATCH[1]}"
      if value="$(usage_parse_relative "$candidate" "$now")"; then
        usage_reset_value="$value" usage_reset_source=retry_after
        continue
      fi
    fi
    if [[ "$line" =~ ([Rr]esets?[[:space:]]+in|[Tt]ry[[:space:]]+again[[:space:]]+in)[[:space:]]+([0-9]+[[:space:]]*[a-zA-Z]+([[:space:]]+[0-9]+[[:space:]]*[a-zA-Z]+)*)[[:space:].!]*$ ]]; then
      candidate="${BASH_REMATCH[2]}"
      if value="$(usage_parse_relative "$candidate" "$now")"; then
        usage_reset_value="$value" usage_reset_source=retry_after
        continue
      fi
    fi
    if [[ "$line" =~ $dated ]]; then
      if value="$(usage_parse_clock "${BASH_REMATCH[18]}" "${BASH_REMATCH[20]}" "${BASH_REMATCH[21]}" "${BASH_REMATCH[23]}" "$now" "${BASH_REMATCH[3]}" "${BASH_REMATCH[13]}" "${BASH_REMATCH[16]}")"; then
        usage_reset_value="$value" usage_reset_source=reset_timestamp
      fi
      continue
    fi
    if [[ "$line" =~ $lead$clock ]]; then
      if value="$(usage_parse_clock "${BASH_REMATCH[3]}" "${BASH_REMATCH[5]}" "${BASH_REMATCH[6]}" "${BASH_REMATCH[8]}" "$now")"; then
        usage_reset_value="$value" usage_reset_source=reset_timestamp
      fi
    fi
  done <<< "$pane"
}

usage_classify_capacity() {
  local pane="$1" ere="$2" rc
  [[ -n "$pane" && -n "$ere" ]] || { printf 'unknown\n'; return; }
  rc=0
  grep -Eq -- "$ere" <<< "$pane" || rc=$?
  case "$rc" in
    0) printf 'exhausted\n' ;;
    1) printf 'available\n' ;;
    *) printf 'unknown\n' ;;
  esac
}

usage_adapters_main() {
  local cmd="${1:-}" kind="${2:-}" pane_file='' now='' pane='' reset
  [[ "$cmd" =~ ^(native-events|reset-at|capacity)$ && -n "$kind" ]] || usage_adapters_usage
  shift 2
  while (( $# )); do
    (( $# >= 2 )) || usage_adapters_usage
    case "$1" in
      --pane-file) [[ -z "$pane_file" && -n "$2" ]] || usage_adapters_usage; pane_file="$2" ;;
      --now) [[ -z "$now" && "$2" =~ ^[0-9]+$ ]] || usage_adapters_usage; now="$2" ;;
      *) usage_adapters_usage ;;
    esac
    shift 2
  done
  usage_adapter_load "$kind" || return $?
  if [[ -n "$pane_file" ]]; then
    [[ -r "$pane_file" ]] || { printf '{"error":"pane_unreadable"}\n'; return 4; }
    pane="$(cat -- "$pane_file")"
  fi
  case "$cmd" in
    native-events) usage_native_events ;;
    reset-at)
      [[ -n "$now" ]] || now="$(date -u +%s)"
      usage_reset_at "$pane" "$now" >/dev/null
      reset="$usage_reset_value"
      if [[ "$reset" == null ]]; then printf '{"resetAt":null,"resetSource":null}\n'
      else printf '{"resetAt":%s,"resetSource":"%s"}\n' "$reset" "$usage_reset_source"; fi ;;
    capacity) printf '{"capacity":"%s"}\n' "$(usage_capacity "$pane" "${USAGE_EXHAUSTED_ERE:-}")" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  usage_adapters_main "$@"
fi
