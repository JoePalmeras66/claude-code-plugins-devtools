#!/usr/bin/env bash
# Mechanical gate `plan-write` of the role issue-planner (scripts/roles.sh
# gates issue-planner): allows only the plan index
# `.claude/worktrees/workflow/issue-<n>/plan.md` and its reference files
# `.claude/worktrees/workflow/issue-<n>/plan/<name>.md` (a flat name of letters, digits,
# `_` and `-`: no subdirectory, no dot, only `.md`), plus the same two shapes
# inside the planner's generation directory
# `.claude/worktrees/workflow/issue-<n>/attempts/role-plan/g<k>/` (nothing else
# under `attempts/`), with forward or back slashes, absolute or relative, so
# that the planner can checkpoint its plan without being able to touch anything
# else.
#
# Two ways to call the same checker, with the same exit codes:
#   bash restrict-plan-write.sh --path '<file>'   provider-independent
#   bash restrict-plan-write.sh                   Claude Code PreToolUse hook
#                                                 JSON (Write/Edit) on stdin
# The argv form synthesises the same JSON shape the hook form receives, so the
# matching code below exists exactly once and the hooks stay jq-free (only
# greps, no jq on every machine); the first `file_path` wins, so a plan body
# that quotes a file_path cannot spoof it. Exit 2 blocks the call and shows the
# stderr line to the agent; exit 0 lets it through. A missing file_path blocks.
set -u

# json_string <value>: the value as a JSON string body (no quotes), with
# backslashes, double quotes and newlines escaped. sed only, never jq.
json_string() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | sed -e ':a' -e 'N' -e '$!ba' -e 's/\n/\\n/g'
}

case "${1:-}" in
  --path)
    [[ $# -eq 2 ]] || { echo "usage: restrict-plan-write.sh --path '<file>' | < hook JSON" >&2; exit 64; }
    input="$(printf '{"tool_name":"Write","tool_input":{"file_path":"%s"}}' "$(json_string "$2")")"
    ;;
  --path=*)
    input="$(printf '{"tool_name":"Write","tool_input":{"file_path":"%s"}}' "$(json_string "${1#--path=}")")"
    ;;
  -*)
    echo "usage: restrict-plan-write.sh --path '<file>' | < hook JSON" >&2
    exit 64
    ;;
  *)
    [[ $# -eq 0 ]] || { echo "usage: restrict-plan-write.sh --path '<file>' | < hook JSON" >&2; exit 64; }
    input="$(cat)"
    ;;
esac

path="$(printf '%s' "$input" | grep -oE '"file_path":"([^"\\]|\\.)*"' | head -n 1)"
if printf '%s' "$path" | grep -Eq '^"file_path":"([^"]*[/\\])?\.claude[/\\]+worktrees[/\\]+workflow[/\\]+issue-[0-9]+[/\\]+(attempts[/\\]+role-plan[/\\]+g[0-9]+[/\\]+)?plan(\.md|[/\\]+[A-Za-z0-9_][A-Za-z0-9_-]*\.md)"$'; then
  exit 0
fi
echo "blocked: issue-planner writes only .claude/worktrees/workflow/issue-<n>/plan.md and plan/<name>.md, or the same inside attempts/role-plan/g<k>/ (got ${path:-no file_path})" >&2
exit 2
