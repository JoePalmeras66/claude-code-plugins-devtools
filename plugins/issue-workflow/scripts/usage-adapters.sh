#!/usr/bin/env bash
# Provider usage observations from saved pane text. Source this file for
# usage_adapter_load <claude|codex>, then call usage_native_events,
# usage_reset_at <pane-text> [now-epoch], or usage_capacity <pane-text> <exhausted-ERE>.
# CLI: usage-adapters.sh native-events|reset-at|capacity <kind> [--pane-file <path>] [--now <epoch>]
# reset-at prints {"resetAt":<UTC epoch or null>,"resetSource":"reset_timestamp"|"retry_after"|null}.
# capacity prints {"capacity":"available"|"exhausted"|"unknown"}.
# The CLI reads the profile's exhausted ERE from USAGE_EXHAUSTED_ERE; no
# provider-specific exhaustion expression lives in these adapters.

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

# Only fully specified, zone-qualified times are accepted. GNU date converts
# offsets to UTC and -d rejects impossible calendar values.
usage_parse_absolute() {
  local stamp="$1" epoch
  [[ "$stamp" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[T\ ]+[0-9]{2}:[0-9]{2}(:[0-9]{2})?(Z|UTC|GMT|[+-][0-9]{2}:[0-9]{2})$ ]] || return 1
  epoch="$(date -u -d "$stamp" +%s 2>/dev/null)" || return 1
  printf '%s\n' "$epoch"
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

usage_parse_reset() {
  local pane="$1" now="$2" line candidate value
  usage_reset_source=''
  while IFS= read -r line; do
    line="${line%$'\r'}"
    if [[ "$line" =~ [Rr]esets?[[:space:]]+at[[:space:]]+([0-9]{4}-[0-9]{2}-[0-9]{2}[T\ ][0-9]{2}:[0-9]{2}(:[0-9]{2})?(Z|UTC|GMT|[+-][0-9]{2}:[0-9]{2}))[[:space:].!]*$ ]]; then
      candidate="${BASH_REMATCH[1]}"
      if value="$(usage_parse_absolute "$candidate")"; then
        usage_reset_value="$value" usage_reset_source=reset_timestamp
        return
      fi
    fi
    if [[ "$line" =~ [Rr]etry-[Aa]fter:[[:space:]]*([0-9]+([[:space:]]*[a-zA-Z]+([[:space:]]+[0-9]+[[:space:]]*[a-zA-Z]+)*)?)[[:space:].!]*$ ]]; then
      candidate="${BASH_REMATCH[1]}"
      if value="$(usage_parse_relative "$candidate" "$now")"; then
        usage_reset_value="$value" usage_reset_source=retry_after
        return
      fi
    fi
    if [[ "$line" =~ ([Rr]esets?[[:space:]]+in|[Tt]ry[[:space:]]+again[[:space:]]+in)[[:space:]]+([0-9]+[[:space:]]*[a-zA-Z]+([[:space:]]+[0-9]+[[:space:]]*[a-zA-Z]+)*)[[:space:].!]*$ ]]; then
      candidate="${BASH_REMATCH[2]}"
      if value="$(usage_parse_relative "$candidate" "$now")"; then
        usage_reset_value="$value" usage_reset_source=retry_after
        return
      fi
    fi
  done <<< "$pane"
  usage_reset_value=null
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
