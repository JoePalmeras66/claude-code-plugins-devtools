#!/usr/bin/env bash
# PostToolUse hook (issue 152): records a finished tool call as material
# progress of the agent in this Herdr pane, as the spool line `tool <hash>`.
# Claude Code fires PostToolUse for successful calls only.
#
#   bash record-tool-progress.sh     Claude Code PostToolUse hook JSON on stdin
#
# The hash covers tool_name and tool_input only, so that the same call hashes
# the same and a repeated call is recognisable; tool_response and tool_use_id
# stay out because they differ on every call. Like every hook this one stays
# jq-free (test-herdr.sh): the keys are cut out with sed, relying on the order
# of the hook JSON, where tool_name and tool_input precede both of those keys.
# Should the order change, the result degrades to no line or a constant hash,
# which reads as no new progress and never as false progress.
#
# It can never block a tool: it prints nothing and always exits 0. It does not
# source config.sh, whose require_config exits non-zero.
set -u
exec >/dev/null 2>&1
trap 'exit 0' EXIT

# Without a pane there is no spool. Drain stdin so that the writer sees no EPIPE.
if [[ -z "${HERDR_PANE_ID:-}" ]]; then
  cat
  exit 0
fi

source "$(dirname "${BASH_SOURCE[0]}")/../progress-note.sh" || exit 0

# JSON strings hold no raw line break, so one line is the same document. LC_ALL=C:
# in a UTF-8 locale `.` stops at the first invalid byte of a tool's output.
call="$(tr -d '\r\n' | LC_ALL=C sed -n \
  -e 's/"tool_response"[[:space:]]*:.*$//' \
  -e 's/"tool_use_id"[[:space:]]*:.*$//' \
  -e 's/^.*"tool_name"[[:space:]]*:/"tool_name":/p')"
[[ -n "$call" ]] || exit 0

hash="$(printf '%s' "$call" | cksum)"
progress_note tool "${hash%% *}"
exit 0
