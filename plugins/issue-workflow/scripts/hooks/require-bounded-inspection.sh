#!/usr/bin/env bash
# Mechanical gate `bounded-inspection` of the role issue-planner
# (scripts/roles.sh gates issue-planner): blocks commands whose output grows
# with the repository instead of staying bounded, so that a whole file or a
# full patch never lands in the agent's context:
#   - `git log`, `git show` and `git diff` with `-p`/`--patch`/`-u`/`--full-diff`,
#   - `git show <rev>:<path>` (prints a whole file),
#   - `git log`/`git show`/`git diff` without `--stat`, `--shortstat`, `--numstat`,
#     `--name-only`, `--name-status`, `--oneline`, `--format`, `--pretty`, `-s`,
#     `--no-patch`, a commit count for `git log`, or a ` -- <path>` limiter,
#   - `cat` of a source file (extensions from the project's
#     CLAUDE_ISSUE_SOURCE_EXT, written by /issue-workflow:setup); use
#     outline.sh or a ranged Read instead,
#   - any shell expansion outside single quotes ($VAR, ${VAR}, $(...), $?,
#     backticks; ${CLAUDE_PLUGIN_ROOT} excepted), which the runtime cannot
#     check before it runs and answers with a protected permission prompt.
# Every simple command of a pipeline or command list is checked on its own, so
# `git show --stat HEAD && git show HEAD` is still blocked.
#
# Two ways to call the same checker, with the same exit codes:
#   bash require-bounded-inspection.sh --command '<command>'  provider-independent
#   bash require-bounded-inspection.sh                        Claude Code
#                                                             PreToolUse hook
#                                                             JSON on stdin
# The argv form synthesises the same JSON shape the hook form receives, so the
# matching code below exists exactly once and the hooks stay jq-free (only
# greps, no jq on every machine). Exit 2 blocks the call and shows the stderr
# line to the agent; exit 0 lets it through; exit 64 (also blocking) when the
# project is not configured.
set -u

# shellcheck source=../config.sh
source "$(dirname "${BASH_SOURCE[0]}")/../config.sh"
require_config CLAUDE_ISSUE_SOURCE_EXT

# json_string <value>: the value as a JSON string body (no quotes), with
# backslashes, double quotes and newlines escaped. sed only, never jq.
json_string() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | sed -e ':a' -e 'N' -e '$!ba' -e 's/\n/\\n/g'
}

ext_re="$(printf '%s|' $CLAUDE_ISSUE_SOURCE_EXT)"
ext_re="(${ext_re%|})"
outline_hint="bash \"\${CLAUDE_PLUGIN_ROOT}/scripts/outline.sh\" <path>"

case "${1:-}" in
  --command)
    [[ $# -eq 2 ]] || { echo "usage: require-bounded-inspection.sh --command '<command>' | < hook JSON" >&2; exit 64; }
    input="$(printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$(json_string "$2")")"
    ;;
  --command=*)
    input="$(printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$(json_string "${1#--command=}")")"
    ;;
  -*)
    echo "usage: require-bounded-inspection.sh --command '<command>' | < hook JSON" >&2
    exit 64
    ;;
  *)
    [[ $# -eq 0 ]] || { echo "usage: require-bounded-inspection.sh --command '<command>' | < hook JSON" >&2; exit 64; }
    input="$(cat)"
    ;;
esac
command="$(printf '%s' "$input" | grep -oE '"command":"([^"\\]|\\.)*"' | head -n 1)"
command="${command#\"command\":\"}"
command="${command%\"}"
# Undo the JSON escapes that matter for matching; a newline separates commands.
command="$(printf '%s' "$command" | sed -e 's/\\n/;/g' -e 's/\\"/"/g' -e 's/\\\\/\\/g')"

block() {
  echo "blocked: $1" >&2
  exit 2
}

# A shell expansion outside single quotes ($VAR, ${VAR}, $(…), $((…)), $?, `…`)
# cannot be checked by the runtime's permission system before it runs: Claude
# Code then stops the agent at "A variable in this command can't be checked
# before it runs - Do you want to proceed?", a protected prompt that no AUTO
# policy may answer. Blocking it here makes the agent retry with literal paths.
# ${CLAUDE_PLUGIN_ROOT} stays allowed: the contract names the plugin scripts
# through it.
unquoted="$(printf '%s' "$command" | sed -e "s/'[^']*'//g" -e 's/\\\$//g' \
  -e 's/\${CLAUDE_PLUGIN_ROOT}//g' -e 's/\$CLAUDE_PLUGIN_ROOT//g')"
if printf '%s' "$unquoted" | grep -Eq '\$[A-Za-z_{(0-9?#@*!$-]|`'; then
  block "shell expansions (\$VAR, \${VAR}, \$(...), backticks) cannot be checked before they run and stop the agent at a permission prompt; write every path literally, set no variables, and use Read/Grep/Glob or one plain command per path"
fi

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
