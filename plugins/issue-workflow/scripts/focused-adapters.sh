#!/usr/bin/env bash
# Adapters are data. The runner command comes only from configuration
# (CLAUDE_ISSUE_FOCUSED_TEST_RUNNER); there is no global runner default.
# CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX is never used here.

focused_adapter_known() {
  [[ ${1:-} == python ]]
}

focused_target_valid() {
  local adapter=${1:-} target=${2:-} path
  local python_target_re='^[A-Za-z0-9_][A-Za-z0-9_./-]*\.py(::[A-Za-z_][A-Za-z0-9_]*){1,2}(\[[A-Za-z0-9_.,+=-]*\])?$'

  focused_adapter_known "$adapter" || return 1
  [[ $target =~ $python_target_re ]] || return 1
  path=${target%%::*}
  [[ $path != /* && $path != '~'* && $path != *'//'* ]] || return 1
  [[ ! $path =~ ^[A-Za-z]: && ! $path =~ (^|/)\.\.(/|$) ]] || return 1
  [[ $path != *'\'* ]] || return 1
}

focused_runner_argv() {
  local value=${1:-} word
  FOCUSED_ARGV=()
  IFS=$' \t\n' read -r -a FOCUSED_ARGV <<< "${value//$'\n'/ }"
  if (( ${#FOCUSED_ARGV[@]} == 0 )) || [[ ${FOCUSED_ARGV[0]} == -* ]]; then
    FOCUSED_ARGV=()
    return 1
  fi
  for word in "${FOCUSED_ARGV[@]}"; do
    if [[ ! $word =~ ^[A-Za-z0-9_./:=+@,-]+$ ]]; then
      FOCUSED_ARGV=()
      return 1
    fi
  done
}

focused_adapter_probe_argv() {
  FOCUSED_PROBE_ARGV=()
  focused_adapter_known "${1:-}" || return 1
  FOCUSED_PROBE_ARGV=(--version)
}

focused_blocked_code() {
  focused_adapter_known "${1:-}" && [[ ${2:-} =~ ^[2345]$ ]]
}
