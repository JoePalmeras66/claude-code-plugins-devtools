#!/usr/bin/env bash
# PreToolUse hook for the Bash tool of the issue-planner subagent and of the
# issue-implementer (a `claude --agent issue-workflow:issue-implementer` process
# on Herdr, whose agent frontmatter registers this hook for the main session
# too): blocks a build, test or verification call that matches the project's
# CLAUDE_ISSUE_BUILD_PATTERN (written by /issue-workflow:setup) and does not go
# through run-quiet.sh, so that build output never lands in the agent's
# context. Reads the hook JSON from stdin and only greps it (no jq on every
# machine). Exit 2 blocks the call and shows the stderr line to the agent; exit
# 0 lets it through; exit 64 (also blocking) when the project is not configured.
set -u

# shellcheck source=../config.sh
source "$(dirname "${BASH_SOURCE[0]}")/../config.sh"
require_config CLAUDE_ISSUE_BUILD_PATTERN

input="$(cat)"
if printf '%s' "$input" | grep -Eq -- "$CLAUDE_ISSUE_BUILD_PATTERN" \
  && ! printf '%s' "$input" | grep -Fq 'run-quiet.sh'; then
  echo "blocked: run build, test and verification commands through 'bash \"\${CLAUDE_PLUGIN_ROOT}/scripts/run-quiet.sh\" <log-file> <command...>' so that only the summary reaches your context" >&2
  exit 2
fi
exit 0
