#!/usr/bin/env bash
# Serial-vs-parallel wall clock of the complete verification gate (issue #117).
#
# Usage:
#   gate-timing.sh [--serial-cmd CMD] [--parallel-cmd CMD] [--json OUT]
#
# Runs the serial gate once, then the parallel gate once, each through
# `bash -c CMD` with its output in a log file of a private temp directory and
# its own TMPDIR, and prints one JSON line
#   {"platform":"<uname -s>","serial":{"ms":N,"exit":N},"parallel":{"ms":N,"exit":N}}
# `--json OUT` also writes that line to OUT. The commands default to the
# project settings CLAUDE_ISSUE_VERIFY_CMD (serial) and
# CLAUDE_ISSUE_VERIFY_PARALLEL_CMD (parallel), filled from the environment or
# .claude/settings.json through load_settings_env (scripts/config.sh). The log
# directory is reported on stderr and kept.
#
# One run each, no median and no repetition: the measured numbers belong to
# issue #191.
#
# Exit codes: 0 both gates passed, 1 either gate failed, 64 usage error or a
# missing command.
#
# This file lives outside the tests/test-*.sh glob on purpose: it is tooling,
# not a suite member, and is not run by CI.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

usage() {
  printf 'usage: %s [--serial-cmd CMD] [--parallel-cmd CMD] [--json OUT]\n' "$(basename "$0")" >&2
  exit 64
}

serial_cmd=""
parallel_cmd=""
json_out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --serial-cmd) [[ $# -ge 2 ]] || usage; serial_cmd="$2"; shift 2 ;;
    --parallel-cmd) [[ $# -ge 2 ]] || usage; parallel_cmd="$2"; shift 2 ;;
    --json) [[ $# -ge 2 && -n "$2" ]] || usage; json_out="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
done

# shellcheck source=../../scripts/config.sh
. "$plugin_root/scripts/config.sh"
if [[ -z "$serial_cmd" || -z "$parallel_cmd" ]]; then
  load_settings_env CLAUDE_ISSUE_VERIFY_CMD CLAUDE_ISSUE_VERIFY_PARALLEL_CMD || true
  [[ -n "$serial_cmd" ]] || serial_cmd="${CLAUDE_ISSUE_VERIFY_CMD:-}"
  [[ -n "$parallel_cmd" ]] || parallel_cmd="${CLAUDE_ISSUE_VERIFY_PARALLEL_CMD:-}"
fi
[[ -n "$serial_cmd" ]] || { echo "no serial gate command: pass --serial-cmd or set CLAUDE_ISSUE_VERIFY_CMD" >&2; exit 64; }
[[ -n "$parallel_cmd" ]] || { echo "no parallel gate command: pass --parallel-cmd or set CLAUDE_ISSUE_VERIFY_PARALLEL_CMD" >&2; exit 64; }

base="${TMPDIR:-${TEMP:-/tmp}}"
if [[ $base == *\\* || $base == [A-Za-z]:* ]] && command -v cygpath >/dev/null 2>&1; then
  base="$(cygpath -u "$base")"
fi
work="$(mktemp -d "${base%/}/gate-timing.XXXXXX")"

# now_ms : wall clock in milliseconds.
now_ms() {
  if [[ -n "${EPOCHREALTIME:-}" ]]; then
    local t="${EPOCHREALTIME/,/.}"
    local s="${t%.*}" f="${t#*.}000"
    printf '%s\n' "$(( s * 1000 + 10#${f:0:3} ))"
  else
    local ns
    ns="$(date +%s%N)"
    printf '%s\n' "$(( ns / 1000000 ))"
  fi
}

# run_gate <name> <cmd> : sets gate_ms and gate_exit.
run_gate() {
  local name="$1" cmd="$2" start end
  mkdir -p "$work/tmp-$name"
  start="$(now_ms)"
  gate_exit=0
  TMPDIR="$work/tmp-$name" bash -c "$cmd" >"$work/$name.log" 2>&1 </dev/null || gate_exit=$?
  end="$(now_ms)"
  gate_ms=$(( end - start ))
}

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/ }"
  s="${s//$'\r'/}"
  printf '%s' "$s"
}

run_gate serial "$serial_cmd"
serial_ms="$gate_ms" serial_exit="$gate_exit"
run_gate parallel "$parallel_cmd"
parallel_ms="$gate_ms" parallel_exit="$gate_exit"

platform="$(json_escape "$(uname -s 2>/dev/null || echo unknown)")"
line="$(printf '{"platform":"%s","serial":{"ms":%s,"exit":%s},"parallel":{"ms":%s,"exit":%s}}' \
  "$platform" "$serial_ms" "$serial_exit" "$parallel_ms" "$parallel_exit")"
printf '%s\n' "$line"
if [[ -n "$json_out" ]]; then
  printf '%s\n' "$line" >"$json_out"
fi
echo "gate-timing: logs in $work" >&2

[[ "$serial_exit" -eq 0 && "$parallel_exit" -eq 0 ]] || exit 1
exit 0
