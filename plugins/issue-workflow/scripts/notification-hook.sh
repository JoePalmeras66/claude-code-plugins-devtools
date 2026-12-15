#!/usr/bin/env bash
# Notification hook: the best-effort call of the source modules into the Notifications
# module (contract issue-workflow-notification version 1, ../notification-contract.md).
# Library only: sourcing defines notify_hook and NOTIFY_HOOK_SERVICE and runs nothing.
#
# notify_hook <workflow dir> <source> [issue]     source: queue|ledger|summary
#   Runs `notification-service.sh on-event --source <source> [--issue <n>]` once, after
#   the source module persisted its own fact. It always returns 0 and never writes to
#   stdout, so it cannot change the result of its caller; a failure is one stderr line.
#   No-op while the notifications directory has no config.json.
#
# Knobs:
#   CLAUDE_ISSUE_NOTIFICATIONS=off     disables the hook
#   CLAUDE_ISSUE_NOTIFICATIONS_DIR     notifications directory
#                                      (default <workflow dir>/notifications)

NOTIFY_HOOK_SERVICE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/notification-service.sh"

notify_hook() {
  local workflow_dir="${1:-}" source="${2:-}" issue="${3:-}" dir rc=0
  local -a args
  [[ "${CLAUDE_ISSUE_NOTIFICATIONS:-}" != off ]] || return 0
  dir="${CLAUDE_ISSUE_NOTIFICATIONS_DIR:-$workflow_dir/notifications}"
  [[ -f "$dir/config.json" ]] || return 0
  args=(on-event --source "$source")
  [[ -z "$issue" ]] || args+=(--issue "$issue")
  CLAUDE_ISSUE_NOTIFICATIONS_DIR="$dir" \
    bash "$NOTIFY_HOOK_SERVICE" "${args[@]}" </dev/null >/dev/null 2>&1 || rc=$?
  (( rc == 0 )) || echo "notification-hook: on-event of source $source failed with exit $rc; the next event catches up" >&2 || true
  return 0
}
