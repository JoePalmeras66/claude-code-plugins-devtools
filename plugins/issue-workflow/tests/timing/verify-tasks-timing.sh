#!/usr/bin/env bash
# Serial-vs-parallel wall clock of the verification task runner.
#
# Usage:
#   verify-tasks-timing.sh [--tasks FILE] [--jobs N] [--json OUT]
#
# Runs the same task table once with parallel tasks off, then once with them
# on. Without --tasks, the table has four independent one-second sleep tasks.
# Each run has its own output directory and logs in a private temp directory.
# Prints one JSON line; --json OUT also writes that line to OUT. The log
# directory is reported on stderr and kept.
#
# Exit codes: 0 both runs passed, 1 either run failed, 64 usage error.
#
# This file lives outside the tests/test-*.sh glob on purpose: it is tooling,
# not a suite member, and is not run by CI.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

usage() {
  printf 'usage: %s [--tasks FILE] [--jobs N] [--json OUT]\n' "$(basename "$0")" >&2
  exit 64
}

tasks_file=""
requested_jobs=""
json_out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --tasks) [[ $# -ge 2 && -n $2 && -r $2 && -f $2 ]] || usage; tasks_file="$2"; shift 2 ;;
    --jobs) [[ $# -ge 2 && $2 =~ ^[1-9][0-9]*$ ]] || usage; requested_jobs="$2"; shift 2 ;;
    --json) [[ $# -ge 2 && -n $2 ]] || usage; json_out="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
done

base="${TMPDIR:-${TEMP:-/tmp}}"
if [[ $base == *\\* || $base == [A-Za-z]:* ]] && command -v cygpath >/dev/null 2>&1; then
  base="$(cygpath -u "$base")"
fi
work="$(mktemp -d "${base%/}/verify-tasks-timing.XXXXXX")"

if [[ -z $tasks_file ]]; then
  tasks_file="$work/tasks.md"
  {
    printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n'
    printf '|---|---|---|---|---|---|\n'
    for i in 1 2 3 4; do
      printf '| sleep%s | sleep%s | command | sleep 1 | - | no |\n' "$i" "$i"
    done
  } >"$tasks_file"
fi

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

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/ }"
  s="${s//$'\r'/}"
  printf '%s' "$s"
}

# run_tasks <name> <parallel setting> [runner args...]: sets run_ms and run_exit.
run_tasks() {
  local name="$1" parallel="$2" start end
  shift 2
  mkdir -p "$work/tmp-$name"
  start="$(now_ms)"
  run_exit=0
  TMPDIR="$work/tmp-$name" CLAUDE_ISSUE_VERIFY_TASK_PARALLEL="$parallel" \
    bash "$plugin_root/scripts/verify-tasks.sh" run --tasks "$tasks_file" \
      --out-dir "$work/$name" "$@" >"$work/$name.log" 2>"$work/$name.err.log" </dev/null || run_exit=$?
  end="$(now_ms)"
  run_ms=$(( end - start ))
}

run_tasks before off
before_ms="$run_ms" before_exit="$run_exit"
after_args=()
if [[ -n $requested_jobs ]]; then after_args=(--jobs "$requested_jobs"); fi
run_tasks after on "${after_args[@]}"
after_ms="$run_ms" after_exit="$run_exit"

after_jobs="${requested_jobs:-0}"
summary="$(tail -n 1 "$work/after.log")"
if [[ $summary =~ ^verify-tasks:\ tasks=[0-9]+\ parallel=[0-9]+\ serial=[0-9]+\ failed=[0-9]+\ blocked=[0-9]+\ jobs=([0-9]+)$ ]]; then
  after_jobs="${BASH_REMATCH[1]}"
fi

platform="$(json_escape "$(uname -s 2>/dev/null || echo unknown)")"
line="$(printf '{"platform":"%s","before":{"ms":%s,"exit":%s},"after":{"ms":%s,"exit":%s,"jobs":%s}}' \
  "$platform" "$before_ms" "$before_exit" "$after_ms" "$after_exit" "$after_jobs")"
printf '%s\n' "$line"
if [[ -n $json_out ]]; then
  printf '%s\n' "$line" >"$json_out"
fi
echo "verify-tasks-timing: logs in $work" >&2

[[ "$before_exit" -eq 0 && "$after_exit" -eq 0 ]] || exit 1
exit 0
