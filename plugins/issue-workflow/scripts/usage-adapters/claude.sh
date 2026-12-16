#!/usr/bin/env bash
# Claude Code StopFailure(error=rate_limit) reports exhaustion, not recovery;
# Notification has no documented usage-recovered type. See:
# https://code.claude.com/docs/en/hooks#stopfailure
# https://code.claude.com/docs/en/hooks#notification
usage_native_events() {
  printf '%s\n' '{"supported":false,"evidence":"Claude Code hooks document StopFailure rate_limit, but no CLI usage-recovery event: https://code.claude.com/docs/en/hooks#stopfailure"}'
}
usage_reset_at() {
  usage_parse_reset "$1" "${2:-$(date -u +%s)}"
  printf '%s\n' "$usage_reset_value"
}
usage_capacity() { usage_classify_capacity "$1" "${2:-}"; }
