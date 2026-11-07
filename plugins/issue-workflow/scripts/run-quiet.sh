#!/usr/bin/env bash
# Runs a noisy command (build, tests, linters) with its complete output in a
# log file and prints only a short summary, so that an agent's context is not
# filled with build output.
#
#   run-quiet.sh <log-file> <command> [args...]
#
# The command runs in the current directory with the given arguments (no shell
# string), stdin closed, stdout and stderr to the log. Prints
# `exit=<n> log=<path> lines=<n>`, then the signal lines matching the project's
# CLAUDE_ISSUE_SIGNAL_PATTERN (written by /issue-workflow:setup) with two lines
# of context each, deduplicated and capped at QUIET_MAX_LINES (default 40); the
# last 10 log lines when a failing run has no signal line. Exit code: the
# command's; 64 on usage errors or missing configuration.
set -u

# shellcheck source=config.sh
source "$(dirname "${BASH_SOURCE[0]}")/config.sh"
# shellcheck source=progress-note.sh
source "$(dirname "${BASH_SOURCE[0]}")/progress-note.sh"
require_config CLAUDE_ISSUE_SIGNAL_PATTERN

[[ $# -ge 2 ]] || { echo "usage: run-quiet.sh <log-file> <command> [args...]" >&2; exit 64; }
log="$1"
shift
max_lines="${QUIET_MAX_LINES:-40}"
[[ "$max_lines" =~ ^[1-9][0-9]*$ ]] || { echo "QUIET_MAX_LINES must be a positive integer, got '$max_lines'" >&2; exit 64; }
mkdir -p "$(dirname "$log")" || exit 64

# A redirect instead of tee: no pipe status handling, and build tools choose
# their plain console themselves when stdout is not a terminal.
"$@" >"$log" 2>&1 </dev/null
rc=$?
progress_note command

signal="$CLAUDE_ISSUE_SIGNAL_PATTERN"
total="$(wc -l < "$log" | tr -d ' ')"
# Build tools on Windows write CRLF; strip the CR so that $-anchored patterns
# match and the lines print cleanly. No -n on grep: numbered lines never deduplicate.
summary="$(tr -d '\r' < "$log" | grep -E -A 2 --no-group-separator -- "$signal" | awk '!seen[$0]++' | head -n "$max_lines")"
if [[ -z "$summary" && "$rc" -ne 0 ]]; then
  summary="$(tr -d '\r' < "$log" | tail -n 10)"
fi
printf 'exit=%s log=%s lines=%s\n' "$rc" "$log" "$total"
if [[ -n "$summary" ]]; then
  printf '%s\n' "$summary"
  [[ "$(printf '%s\n' "$summary" | wc -l)" -lt "$max_lines" ]] \
    || printf '... capped at %s lines; grep -n the log for more\n' "$max_lines"
fi
exit "$rc"
