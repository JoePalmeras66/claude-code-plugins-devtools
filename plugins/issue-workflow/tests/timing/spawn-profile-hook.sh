#!/usr/bin/env bash
# Opt-in process-start profiler for the issue-workflow tests (issue #333).
#
# Sourced through BASH_ENV by every new non-interactive bash process that
# tests/timing/spawn-profile.sh starts for a profiled run. It does nothing
# unless IW_SPAWN_PROFILE_LOG is set and non-empty; then it appends
# tab-separated records to that file:
#
#   bash<TAB><start_us><TAB><class>                one per bash process start;
#                                                  class is `herdr` when ${0##*/}
#                                                  is `herdr`, otherwise `bash`
#   end<TAB><start_us><TAB><end_us><TAB><class>    from the EXIT trap of that
#                                                  process (start_us pairs it)
#   exec<TAB><name><TAB><dur_us><TAB><rc><TAB><file>:<line><TAB><function>
#                                                  one per wrapped external call
#
# Timestamps come from ${EPOCHREALTIME/[.,]/} (no process start). The wrappers
# call `command <name> "$@"`, return the exact exit status, leave stdin, stdout
# and stderr untouched, are `set -u`-safe and keep `set -e`/`pipefail`
# semantics (a failing wrapped call fails exactly where the bare call would).
# Nothing but the command name, duration, exit status and call site is
# recorded: never argv, the environment or stdin/stdout content.
#
# Known gaps (reported, never estimated):
# - a script that sets its own EXIT trap replaces the `end` trap, so that
#   process has no duration (gap: exit-trap-owned);
# - `exec <cmd>`, calls by absolute path (/usr/bin/jq), `command <name>`,
#   `env -i ...` and `xargs`/`timeout`/`find -exec` children are not counted
#   per name (only the outer wrapped command is);
# - children that are not bash (sh, python, git hooks) never source this file.

if [[ -n ${IW_SPAWN_PROFILE_LOG:-} ]]; then
  __iwsp_log=$IW_SPAWN_PROFILE_LOG
  __iwsp_start=${EPOCHREALTIME/[.,]/}
  if [[ ${0##*/} == herdr ]]; then
    __iwsp_class=herdr
  else
    __iwsp_class=bash
  fi
  { printf 'bash\t%s\t%s\n' "$__iwsp_start" "$__iwsp_class" >>"$__iwsp_log"; } 2>/dev/null || :

  __iwsp_end() {
    { printf 'end\t%s\t%s\t%s\n' "$__iwsp_start" "${EPOCHREALTIME/[.,]/}" "$__iwsp_class" >>"$__iwsp_log"; } 2>/dev/null || :
  }
  trap __iwsp_end EXIT

  # FUNCNAME[0]=__iwsp_wrap, [1]=<name> wrapper, [2]=caller; BASH_LINENO[1] is
  # the line in BASH_SOURCE[2] where the wrapper was called.
  __iwsp_wrap() {
    { local -; set +x; } 2>/dev/null
    local __iwsp_n=$1 __iwsp_s __iwsp_e __iwsp_rc=0
    shift
    __iwsp_s=${EPOCHREALTIME/[.,]/}
    command "$__iwsp_n" "$@" || __iwsp_rc=$?
    __iwsp_e=${EPOCHREALTIME/[.,]/}
    { printf 'exec\t%s\t%s\t%s\t%s:%s\t%s\n' "$__iwsp_n" "$((__iwsp_e - __iwsp_s))" "$__iwsp_rc" \
        "${BASH_SOURCE[2]:-?}" "${BASH_LINENO[1]:-0}" "${FUNCNAME[2]:-main}" >>"$__iwsp_log"; } 2>/dev/null || :
    return "$__iwsp_rc"
  }

  for __iwsp_name in jq git sed grep awk cat tr cut sort head tail wc date mktemp mkdir rm cp mv ls find xargs tee basename dirname timeout env sleep; do
    eval "${__iwsp_name}() { __iwsp_wrap ${__iwsp_name} \"\$@\"; }"
  done
  unset -v __iwsp_name
fi
