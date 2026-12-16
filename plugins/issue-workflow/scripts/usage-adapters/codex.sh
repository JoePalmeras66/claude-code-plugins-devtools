#!/usr/bin/env bash
# Codex app-server publishes account/rateLimits/updated, but this is an
# app-server notification, not a recovery event exposed by the interactive CLI.
# https://learn.chatgpt.com/docs/app-server#rate-limits-chatgpt
# https://learn.chatgpt.com/docs/hooks
usage_native_events() {
  printf '%s\n' '{"supported":false,"evidence":"Codex app-server documents account/rateLimits/updated, but no interactive CLI usage-recovery event: https://learn.chatgpt.com/docs/app-server#rate-limits-chatgpt"}'
}
usage_reset_at() {
  usage_parse_reset "$1" "${2:-$(date -u +%s)}"
  printf '%s\n' "$usage_reset_value"
}
usage_capacity() { usage_classify_capacity "$1" "${2:-}"; }
