#!/usr/bin/env bash
# PreToolUse hook for the Bash tool of the issue-planner agent: blocks commands
# whose output grows with the repository instead of staying bounded, so that a
# whole file or a full patch never lands in the agent's context:
#   - `git log`, `git show` and `git diff` with `-p`/`--patch`/`-u`/`--full-diff`,
#   - `git show <rev>:<path>` (prints a whole file),
#   - `git log`/`git show`/`git diff` without `--stat`, `--shortstat`, `--numstat`,
#     `--name-only`, `--name-status`, `--oneline`, `--format`, `--pretty`, `-s`,
#     `--no-patch`, a commit count for `git log`, or a ` -- <path>` limiter,
#   - `cat` of a source file (extensions from the project's
#     CLAUDE_ISSUE_SOURCE_EXT, written by /issue-workflow:setup); use
#     outline.sh or a ranged Read instead.
# Every simple command of a pipeline or command list is checked on its own, so
# `git show --stat HEAD && git show HEAD` is still blocked. Reads the hook JSON
# from stdin and only greps it (no jq on every machine). Exit 2 blocks the call
# and shows the stderr line to the agent; exit 0 lets it through; exit 64 (also
# blocking) when the project is not configured.
set -u

# shellcheck source=../config.sh
source "$(dirname "${BASH_SOURCE[0]}")/../config.sh"
require_config CLAUDE_ISSUE_SOURCE_EXT

ext_re="$(printf '%s|' $CLAUDE_ISSUE_SOURCE_EXT)"
ext_re="(${ext_re%|})"
outline_hint="bash \"\${CLAUDE_PLUGIN_ROOT}/scripts/outline.sh\" <path>"

input="$(cat)"
command="$(printf '%s' "$input" | grep -oE '"command":"([^"\\]|\\.)*"' | head -n 1)"
command="${command#\"command\":\"}"
command="${command%\"}"
# Undo the JSON escapes that matter for matching; a newline separates commands.
command="$(printf '%s' "$command" | sed -e 's/\\n/;/g' -e 's/\\"/"/g' -e 's/\\\\/\\/g')"

block() {
  echo "blocked: $1" >&2
  exit 2
}

mapfile -t segments < <(printf '%s\n' "$command" | awk '{ n = split($0, s, /(&&|\|\||;|\|)/); for (i = 1; i <= n; i++) print s[i] }')
for segment in "${segments[@]}"; do
  seg=" $(printf '%s' "$segment" | sed -E 's/ -C +[^ ]+//g') "
  if printf '%s' "$seg" | grep -Eq " cat +([^ ]+ +)*[^ ]+\.$ext_re "; then
    block "cat of a source file prints it whole; use '$outline_hint' or a ranged Read"
  fi
  printf '%s' "$seg" | grep -Eq ' git +(--no-pager +)?(log|show|diff) ' || continue
  head="${seg%% -- *}"
  if printf '%s' "$seg" | grep -Eq ' (-p|--patch|-u|--full-diff) '; then
    block "git log/show/diff must not print patches; use --stat, --name-only or a ranged Read of the file"
  fi
  if printf '%s' "$seg" | grep -Eq ' git +(--no-pager +)?show ' && printf '%s' "$head" | grep -Eq ' [^- ][^ ]*:[^ ]'; then
    block "git show <rev>:<path> prints a whole file; use '$outline_hint' or a ranged Read"
  fi
  printf '%s' "$seg" | grep -Eq ' (--stat(=[^ ]*)?|--shortstat|--numstat|--name-only|--name-status|--oneline|--format(=[^ ]*)?|--pretty(=[^ ]*)?|-s|--no-patch) ' && continue
  printf '%s' "$seg" | grep -Eq ' git +(--no-pager +)?log ' && printf '%s' "$seg" | grep -Eq ' (-n +[0-9]+|-[0-9]+|--max-count(=| +)[0-9]+) ' && continue
  printf '%s' "$seg" | grep -Eq ' -- [^ ]' && continue
  block "git log/show/diff need --stat, --name-only, --oneline, --format, a commit count or ' -- <path>' so that only bounded output reaches your context"
done
exit 0
