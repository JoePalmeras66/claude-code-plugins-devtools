#!/usr/bin/env bash
# Deterministic issue selection of the issue-workflow plugin (ISSUE-081).
# Runs the unchanged select-issue.sh, saves its output byte-identically as the
# issue artifact and writes the selector report, so develop-issue needs no
# selector agent for this mechanical step.
#
#   select-issue-save.sh <next|issue-number>   run from the repository root
#
# Output (stdout and <repo>/.claude/worktrees/workflow/select/select.md):
#   exit 0   ISSUE_SELECTION: READY, ISSUE_NUMBER, ISSUE_JSON, TITLE
#            (the issue JSON is saved to <workflow>/issue-<n>/issue.json)
#   exit 7   ISSUE_SELECTION: BLOCKED, BLOCKER (no issue-<n>/ is created)
#   exit 64  usage error on stderr, nothing written
#
# The issue JSON is written only by the shell redirection of select-issue.sh
# and then moved with mv: never piped, never reformatted. The script never
# prints the issue body or the whole JSON, never calls herdr and never runs a
# mutating gh command (select-issue.sh only reads). Fail-closed: an empty,
# invalid or mismatching issue number is BLOCKED; nothing is guessed.
set -euo pipefail

usage() {
  echo "usage: select-issue-save.sh <next|issue-number>" >&2
  exit 64
}

[[ $# -eq 1 ]] || usage
selector="$1"
if [[ "$selector" != "next" && ! "$selector" =~ ^[1-9][0-9]*$ ]]; then
  echo "selector must be 'next' or a positive issue number" >&2
  usage
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
toplevel="$(git rev-parse --show-toplevel | tr -d '\r')"
wf="${toplevel//\\//}/.claude/worktrees/workflow"
select_dir="$wf/select"
report="$select_dir/select.md"
mkdir -p "$select_dir"

tmp="$(mktemp "$select_dir/issue.XXXXXX.json")"
err="$(mktemp "$select_dir/select-err.XXXXXX")"
cleanup() { rm -f "$tmp" "$err" 2>/dev/null || true; }
trap cleanup EXIT

# Writes the given report lines to select.md (via a temp file and mv) and to
# stdout.
emit() {
  local part
  part="$(mktemp "$select_dir/select.XXXXXX.md")"
  printf '%s\n' "$@" >"$part"
  mv -f "$part" "$report"
  printf '%s\n' "$@"
}

blocked() {
  rm -f "$tmp" 2>/dev/null || true
  emit "ISSUE_SELECTION: BLOCKED" "BLOCKER: $1"
  exit 7
}

rc=0
bash "$script_dir/select-issue.sh" "$selector" >"$tmp" 2>"$err" || rc=$?

if [[ $rc -ne 0 ]]; then
  message="$( (tr -d '\r' <"$err" | grep -v '^[[:space:]]*$' | tail -n 1) || true)"
  [[ -n "$message" ]] || message="no error message"
  blocked "select-issue.sh exit $rc: $message"
fi

number="$( (jq -r '.number' "$tmp" 2>/dev/null | tr -d '\r') || true)"
if [[ ! "$number" =~ ^[1-9][0-9]*$ ]]; then
  blocked "select-issue.sh returned no valid issue number"
fi
if [[ "$selector" != "next" && "$number" != "$selector" ]]; then
  blocked "select-issue.sh returned no valid issue number"
fi

title="$( (jq -r '.title // ""' "$tmp" 2>/dev/null | tr -d '\r' | sed -n 1p) || true)"

issue_dir="$wf/issue-$number"
mkdir -p "$issue_dir"
mv -f "$tmp" "$issue_dir/issue.json"

emit "ISSUE_SELECTION: READY" \
  "ISSUE_NUMBER: $number" \
  "ISSUE_JSON: $issue_dir/issue.json" \
  "TITLE: $title"
exit 0
