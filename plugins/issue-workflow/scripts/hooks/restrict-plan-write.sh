#!/usr/bin/env bash
# PreToolUse hook for the Write and Edit tools of the issue-planner agent:
# allows only `.claude/workflow/issue-<n>/plan.md` (forward or back slashes,
# absolute or relative), so that the planner can checkpoint its plan without
# being able to touch anything else. Reads the hook JSON from stdin and only
# greps it (no jq on every machine); the first `file_path` wins, so a plan body
# that quotes a file_path cannot spoof it. Exit 2 blocks the call and shows the
# stderr line to the agent; exit 0 lets it through. A missing file_path blocks.
set -u

input="$(cat)"
path="$(printf '%s' "$input" | grep -oE '"file_path":"([^"\\]|\\.)*"' | head -n 1)"
if printf '%s' "$path" | grep -Eq '^"file_path":"([^"]*[/\\])?\.claude[/\\]+workflow[/\\]+issue-[0-9]+[/\\]+plan\.md"$'; then
  exit 0
fi
echo "blocked: issue-planner writes only .claude/workflow/issue-<n>/plan.md (got ${path:-no file_path})" >&2
exit 2
