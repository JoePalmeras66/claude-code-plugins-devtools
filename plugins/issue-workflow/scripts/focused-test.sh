#!/usr/bin/env bash
set -uo pipefail

usage() {
  printf 'usage: focused-test.sh run <adapter> <target>\n' >&2
  exit 64
}

blocked() {
  local reason=$1
  if [[ -n ${VERIFY_TASK_BLOCKED_FILE:-} ]]; then
    printf '%s\n' "$reason" > "$VERIFY_TASK_BLOCKED_FILE"
  fi
  printf 'BLOCKED %s\n' "$reason" >&2
  exit 78
}

[[ $# == 3 && $1 == run ]] || usage
adapter=$2
target=$3
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 64
source "$script_dir/config.sh"
source "$script_dir/focused-adapters.sh"
load_settings_env CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER CLAUDE_ISSUE_FOCUSED_TEST_RUNNER CLAUDE_ISSUE_FOCUSED_TEST_TIMEOUT

focused_adapter_known "$adapter" || blocked unknown_adapter
# The capability is opt-in: an unset adapter setting is a mismatch too.
[[ -n ${CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER:-} && ${CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER:-} == "$adapter" ]] || blocked adapter_mismatch
[[ -n ${CLAUDE_ISSUE_FOCUSED_TEST_RUNNER:-} ]] || blocked missing_runner_config
focused_runner_argv "$CLAUDE_ISSUE_FOCUSED_TEST_RUNNER" || blocked unsafe_runner
focused_target_valid "$adapter" "$target" || blocked invalid_target

path=${target%%::*}
repo="$(pwd -P)" || blocked target_missing
parent=${path%/*}
[[ $parent != "$path" ]] || parent=.
name=${path##*/}
parent_abs="$(cd -- "$parent" 2>/dev/null && pwd -P)" || blocked target_missing
[[ $parent_abs == "$repo" || $parent_abs == "$repo/"* ]] || blocked target_missing
[[ -f "$parent_abs/$name" && ! -L "$parent_abs/$name" ]] || blocked target_missing

command -v "${FOCUSED_ARGV[0]}" >/dev/null 2>&1 || blocked missing_interpreter
focused_adapter_probe_argv "$adapter"
"${FOCUSED_ARGV[@]}" "${FOCUSED_PROBE_ARGV[@]}" >/dev/null 2>&1 || blocked missing_runner

timeout_configured=${CLAUDE_ISSUE_FOCUSED_TEST_TIMEOUT+x}
timeout_value=${CLAUDE_ISSUE_FOCUSED_TEST_TIMEOUT:-}
if [[ -n $timeout_configured && ! $timeout_value =~ ^[1-9][0-9]*$ ]]; then
  blocked invalid_timeout
fi

printf 'focused-test: argv'
printf ' %q' "${FOCUSED_ARGV[@]}" "$target"
printf '\n'

used_timeout=false
if [[ -n $timeout_configured ]] && command -v timeout >/dev/null 2>&1; then
  used_timeout=true
  if timeout "$timeout_value" "${FOCUSED_ARGV[@]}" "$target"; then rc=0; else rc=$?; fi
else
  if "${FOCUSED_ARGV[@]}" "$target"; then rc=0; else rc=$?; fi
fi

[[ $used_timeout == true && $rc == 124 ]] && blocked timeout
focused_blocked_code "$adapter" "$rc" && blocked not_runnable
exit "$rc"
