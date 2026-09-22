#!/usr/bin/env bash
# Mechanical gate `run-quiet` of the roles issue-implementer and issue-planner
# (scripts/roles.sh gates <role>): blocks a build, test or verification call
# that matches the project's CLAUDE_ISSUE_BUILD_PATTERN (written by
# /issue-workflow:setup) and does not go through run-quiet.sh, so that build
# output never lands in the agent's context.
#
# Two ways to call the same checker, with the same exit codes:
#   bash require-run-quiet.sh --command '<command>'   provider-independent
#   bash require-run-quiet.sh                         Claude Code PreToolUse
#                                                     hook JSON on stdin
# The argv form synthesises the same JSON shape the hook form receives, so the
# matching code below exists exactly once and the hooks stay jq-free.
#
# Exit 2 blocks the call and shows the stderr line to the agent; exit 0 lets it
# through; exit 64 (also blocking) when the project is not configured.
set -u

# shellcheck source=../config.sh
source "$(dirname "${BASH_SOURCE[0]}")/../config.sh"
require_config CLAUDE_ISSUE_BUILD_PATTERN

# json_string <value>: the value as a JSON string body (no quotes), with
# backslashes, double quotes and newlines escaped. sed only, never jq.
json_string() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | sed -e ':a' -e 'N' -e '$!ba' -e 's/\n/\\n/g'
}

case "${1:-}" in
  --command)
    [[ $# -eq 2 ]] || { echo "usage: require-run-quiet.sh --command '<command>' | < hook JSON" >&2; exit 64; }
    input="$(printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$(json_string "$2")")"
    ;;
  --command=*)
    input="$(printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$(json_string "${1#--command=}")")"
    ;;
  -*)
    echo "usage: require-run-quiet.sh --command '<command>' | < hook JSON" >&2
    exit 64
    ;;
  *)
    [[ $# -eq 0 ]] || { echo "usage: require-run-quiet.sh --command '<command>' | < hook JSON" >&2; exit 64; }
    input="$(cat)"
    ;;
esac

if printf '%s' "$input" | grep -Eq -- "$CLAUDE_ISSUE_BUILD_PATTERN" \
  && ! printf '%s' "$input" | grep -Fq 'run-quiet.sh'; then
  echo "blocked: run build, test and verification commands through 'bash \"\${CLAUDE_PLUGIN_ROOT}/scripts/run-quiet.sh\" <log-file> <command...>' so that only the summary reaches your context" >&2
  exit 2
fi
exit 0
