#!/usr/bin/env bash
# Mechanical gate `no-full-gate` of the roles issue-implementer and
# implementation-fixer (scripts/roles.sh gates <role>): blocks the project's
# complete verification gate (CLAUDE_ISSUE_VERIFY_CMD and, when configured,
# CLAUDE_ISSUE_VERIFY_PARALLEL_CMD). The acceptance-verifier is the only role
# that runs the complete gate; implementers and fixers run focused tests.
#
# Blocked: the gate command as a whole command (also inside a pipeline, a
# `bash -c "..."` string or wrapped in run-quiet.sh), and any reference to the
# variables themselves ($CLAUDE_ISSUE_VERIFY_CMD, ${CLAUDE_ISSUE_VERIFY_CMD...}).
# Allowed: focused commands, including the gate command used as the prefix of
# a longer command with extra arguments (`npm test -- foo` when the gate is
# `npm test`). There is no escape hatch or override variable.
#
# Two ways to call the same checker, with the same exit codes:
#   bash deny-full-gate.sh --command '<command>'   provider-independent
#   bash deny-full-gate.sh                         Claude Code PreToolUse hook
#                                                  JSON on stdin (also from a
#                                                  delegated subagent)
# The argv form synthesises the same JSON shape the hook form receives, so the
# matching code below exists exactly once and the hooks stay jq-free.
#
# Exit 2 blocks the call and shows the stderr line to the agent; exit 0 lets it
# through; exit 64 (also blocking) when the project is not configured or the
# arguments are wrong.
set -u

# shellcheck source=../config.sh
source "$(dirname "${BASH_SOURCE[0]}")/../config.sh"
require_config CLAUDE_ISSUE_VERIFY_CMD
# Optional: empty means "not configured", never an error.
load_settings_env CLAUDE_ISSUE_VERIFY_PARALLEL_CMD

# json_string <value>: the value as a JSON string body (no quotes), with
# backslashes, double quotes and newlines escaped. sed only, never jq.
json_string() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | sed -e ':a' -e 'N' -e '$!ba' -e 's/\n/\\n/g'
}

usage() {
  echo "usage: deny-full-gate.sh --command '<command>' | < hook JSON" >&2
  exit 64
}

case "${1:-}" in
  --command)
    [[ $# -eq 2 ]] || usage
    input="$(printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$(json_string "$2")")"
    ;;
  --command=*)
    [[ $# -eq 1 ]] || usage
    input="$(printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$(json_string "${1#--command=}")")"
    ;;
  -*)
    usage
    ;;
  *)
    [[ $# -eq 0 ]] || usage
    input="$(cat)"
    ;;
esac

# normalise <escaped text>: JSON \n \t \r escapes and whitespace runs become
# one space; leading and trailing space is trimmed.
normalise() {
  printf '%s' "$1" | sed -e 's/\\[ntr]/ /g' | tr '\n\t\r' '   ' | sed -e 's/  */ /g' -e 's/^ //' -e 's/ $//'
}

# The subject: the first "command" string value of the input (escaped form);
# the whole input when there is none.
subject="$(printf '%s' "$input" | grep -oE '"command"[[:space:]]*:[[:space:]]*"([^"\\]|\\.)*"' | head -n 1 || true)"
if [[ -n "$subject" ]]; then
  subject="${subject#*:}"
  subject="${subject#"${subject%%[![:space:]]*}"}"
  subject="${subject#\"}"
  subject="${subject%\"}"
else
  subject="$input"
fi
subject="$(normalise "$subject")"

block() {
  echo "blocked: the complete verification gate (CLAUDE_ISSUE_VERIFY_CMD / CLAUDE_ISSUE_VERIFY_PARALLEL_CMD) is reserved to acceptance-verifier; run your focused test command through run-quiet.sh" >&2
  exit 2
}

# (b) a reference to the gate variables, in any form.
if printf '%s' "$subject" | grep -Eq '\$(\{)?CLAUDE_ISSUE_VERIFY(_PARALLEL)?_CMD([^A-Za-z0-9_]|$)'; then
  block
fi

# whole_command <subject> <gate>: true when <gate> occurs in <subject> as a
# whole command: preceded by start, space, ; & | ( or a quote, and followed by
# end, ; & | ) a quote, or a space and then a separator or a redirection.
whole_command() {
  local subj="$1" gate="$2" before after prev rest
  before=""
  rest="$subj"
  while [[ "$rest" == *"$gate"* ]]; do
    prev="${rest%%"$gate"*}"
    before="$before$prev"
    after="${rest#*"$gate"}"
    local ok_before=false ok_after=false
    if [[ -z "$before" ]]; then
      ok_before=true
    else
      case "${before: -1}" in
        ' ' | ';' | '&' | '|' | '(' | '"' | "'") ok_before=true ;;
      esac
    fi
    if [[ -z "$after" ]]; then
      ok_after=true
    else
      case "$after" in
        ';'* | '&'* | '|'* | ')'* | '"'* | "'"* | '\"'*) ok_after=true ;;
        ' ;'* | ' &'* | ' |'* | ' )'* | ' "'* | " '"* | ' \"'* | ' >'* | ' <'* | ' '[0-9]'>'*) ok_after=true ;;
      esac
    fi
    [[ "$ok_before" == true && "$ok_after" == true ]] && return 0
    # Continue the search one character after the start of this occurrence.
    before="$before${gate:0:1}"
    rest="${gate:1}$after"
  done
  return 1
}

# (a) a configured gate command as a whole command (run-quiet.sh does not exempt).
for gate_var in CLAUDE_ISSUE_VERIFY_CMD CLAUDE_ISSUE_VERIFY_PARALLEL_CMD; do
  gate="${!gate_var:-}"
  [[ -n "$gate" ]] || continue
  gate="$(normalise "$(json_string "$gate")")"
  [[ -n "$gate" ]] || continue
  if whole_command "$subject" "$gate"; then
    block
  fi
done
exit 0
