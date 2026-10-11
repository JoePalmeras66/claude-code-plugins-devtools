#!/usr/bin/env bash
# Planner wall-clock median of the issue-workflow (issue #121).
#
# Usage:
#   planner-timing.sh <workflow-summary.json>...
#   planner-timing.sh --compare <before-dir> <after-dir>
#
# Reads timings.planning.durationMs of every given workflow-summary.json
# (scripts/workflow-summary.sh; only phases in state "finished" count, an
# unreadable file or one without a finished planning phase is skipped) and
# prints one JSON line {"runs":N,"medianMs":M,"values":[...]} (values sorted
# ascending). The median of an even count is the mean of the two middle
# values, floored. `--compare` reads every *.json directly inside each
# directory and prints {"before":{...},"after":{...},"deltaMs":D,"deltaPct":P}
# with D = after.medianMs - before.medianMs and P = 100 * D / before.medianMs
# rounded to one decimal (null when before.medianMs is 0); a negative delta
# means the planner got faster.
#
# Exit codes: 0 ok, 3 fewer than three values in a set ({"error":"too_few_values",
# "runs":N} on stdout), 64 usage error or jq missing.
#
# This file lives outside the tests/test-*.sh glob on purpose: it is tooling,
# not a suite member, and is not run by CI.
set -euo pipefail

usage() {
  printf 'usage: %s <workflow-summary.json>...\n' "$(basename "$0")" >&2
  printf '       %s --compare <before-dir> <after-dir>\n' "$(basename "$0")" >&2
  exit 64
}

command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; exit 64; }

# stats <file>... : prints {"runs","medianMs","values"} or the error JSON and
# returns 3 when fewer than three values were found.
stats() {
  local f v values=()
  for f in "$@"; do
    v="$( (jq -r '.timings.planning // {} | select(.state == "finished") | .durationMs | select(type == "number" and . >= 0) | floor' "$f" 2>/dev/null | tr -d '\r') || true)"
    [[ "$v" =~ ^[0-9]+$ ]] && values+=("$v")
  done
  if [[ "${#values[@]}" -lt 3 ]]; then
    printf '{"error":"too_few_values","runs":%s}\n' "${#values[@]}"
    return 3
  fi
  printf '%s\n' "${values[@]}" | jq -cs 'sort as $v | ($v | length) as $n
    | {runs: $n,
       medianMs: (if $n % 2 == 1 then $v[($n - 1) / 2]
                  else (($v[$n / 2 - 1] + $v[$n / 2]) / 2 | floor) end),
       values: $v}' | tr -d '\r'
}

dir_files() {
  local dir="$1" f
  for f in "$dir"/*.json; do
    [[ -f "$f" ]] && printf '%s\n' "$f"
  done
  return 0
}

[[ $# -ge 1 ]] || usage

if [[ "$1" == --compare ]]; then
  [[ $# -eq 3 && -d "$2" && -d "$3" ]] || usage
  mapfile -t before_files < <(dir_files "$2")
  mapfile -t after_files < <(dir_files "$3")
  rc=0
  before="$(stats ${before_files[@]+"${before_files[@]}"})" || rc=$?
  [[ $rc -eq 0 ]] || { printf '%s\n' "$before"; exit 3; }
  after="$(stats ${after_files[@]+"${after_files[@]}"})" || rc=$?
  [[ $rc -eq 0 ]] || { printf '%s\n' "$after"; exit 3; }
  jq -cn --argjson b "$before" --argjson a "$after" '
    ($a.medianMs - $b.medianMs) as $d
    | {before: $b, after: $a, deltaMs: $d,
       deltaPct: (if $b.medianMs == 0 then null
                  else ($d * 1000 / $b.medianMs | round) / 10 end)}' | tr -d '\r'
  exit 0
fi

[[ "$1" != -* ]] || usage
rc=0
out="$(stats "$@")" || rc=$?
printf '%s\n' "$out"
exit "$rc"
