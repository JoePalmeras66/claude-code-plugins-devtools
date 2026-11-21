#!/usr/bin/env bash
# A/B timing fixture for issue #395's late verification failure.
# Tooling outside the tests/test-*.sh suite glob.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

usage() {
  printf 'usage: %s [--runs N] [--unit-ms MS] [--jobs 4] [--json OUT]\n' "$(basename "$0")" >&2
  exit 64
}

runs=3 unit_ms=2000 jobs=4 json_out=''
while (( $# )); do
  case "$1" in
    --runs) (( $# >= 2 )) && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage; runs="$2"; shift 2 ;;
    --unit-ms) (( $# >= 2 )) && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage; unit_ms="$2"; shift 2 ;;
    --jobs) (( $# >= 2 )) && [[ $2 == 4 ]] || usage; jobs="$2"; shift 2 ;;
    --json) (( $# >= 2 )) && [[ -n $2 ]] || usage; json_out="$2"; shift 2 ;;
    *) usage ;;
  esac
done
runs="$((10#$runs))"
unit_ms="$((10#$unit_ms))"

base="${TMPDIR:-${TEMP:-/tmp}}"
if [[ $base == *\\* || $base == [A-Za-z]:* ]] && command -v cygpath >/dev/null 2>&1; then
  base="$(cygpath -u "$base")"
fi
work="$(mktemp -d "${base%/}/fail-fast-ab.XXXXXX")"
trap 'rm -rf -- "${work:?}"' EXIT

# Two protected checks precede 77 skippable checks. SEL-059 is row 61 of 79.
sleep_seconds="$(printf '%d.%03d' "$((unit_ms / 1000))" "$((unit_ms % 1000))")"
{
  printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n'
  printf '|---|---|---|---|---|---|\n'
  printf '| AC-1 | AC-1 | command | sleep %s | - | yes |\n' "$sleep_seconds"
  printf '| ALWAYS-integrity | ALWAYS-integrity | command | sleep %s | - | yes |\n' "$sleep_seconds"
  for (( i=1; i<=77; i++ )); do
    printf -v id 'SEL-%03d' "$i"
    command="sleep $sleep_seconds"
    if (( i == 59 )); then command="sleep $sleep_seconds; exit 5"; fi
    printf '| %s | %s | command | %s | - | no |\n' "$id" "$id" "$command"
  done
} >"$work/tasks.md"

: >"$work/off.jsonl"
: >"$work/on.jsonl"
complete=true verdict_equal=true off_verdict='' on_verdict=''
for (( pair=1; pair<=runs; pair++ )); do
  for side in off on; do
    out_dir="$work/$side-$pair"
    mkdir -p "$work/tmp-$side-$pair"
    rc=0
    TMPDIR="$work/tmp-$side-$pair" CLAUDE_ISSUE_VERIFY_TASK_PARALLEL=on \
      CLAUDE_ISSUE_VERIFY_TASK_JOBS="$jobs" CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST="$side" \
      bash "$plugin_root/scripts/verify-tasks.sh" run --tasks "$work/tasks.md" \
        --out-dir "$out_dir" --jobs "$jobs" >"$work/$side-$pair.log" \
        2>"$work/$side-$pair.err.log" </dev/null || rc=$?

    verdict=''
    if [[ -f $out_dir/aggregate.md ]]; then
      verdict="$(sed -n 's/^TASKS_VERDICT: //p' "$out_dir/aggregate.md" | tr -d '\r')"
    fi
    if [[ $rc != 1 || $verdict != FAIL || ! -f $out_dir/timing.json ]] ||
       ! jq -e '(.total_wall_ms | type == "number") and
                 (.parallel_span_ms | type == "number") and
                 (.serial_ms | type == "number") and
                 (if $side == "on" then .fail_fast.trigger == "SEL-059" else .fail_fast == null end)' \
           --arg side "$side" "$out_dir/timing.json" >/dev/null; then
      complete=false
      printf 'fail-fast-ab: incomplete %s run %s (exit=%s verdict=%s)\n' \
        "$side" "$pair" "$rc" "${verdict:--}" >&2
      continue
    fi
    if [[ $side == off ]]; then off_verdict="$verdict"; else on_verdict="$verdict"; fi
    jq -c --arg verdict "$verdict" '{total_wall_ms, parallel_span_ms, serial_ms,
      critical_path_ms: (.parallel_span_ms + .serial_ms), verdict: $verdict,
      not_run: {ids: (.fail_fast.not_run // []), count: ((.fail_fast.not_run // []) | length)}}' \
      "$out_dir/timing.json" >>"$work/$side.jsonl"
  done
  [[ -n $off_verdict && $off_verdict == "$on_verdict" ]] || verdict_equal=false
done

line="$(jq -cn --slurpfile off "$work/off.jsonl" --slurpfile on "$work/on.jsonl" \
  --argjson expected "$runs" --argjson equal "$([[ $verdict_equal == true ]] && echo true || echo false)" '
  def stats($runs):
    ($runs | map(.total_wall_ms) | sort) as $ms |
    {runs: $runs,
     median_ms: (if ($ms | length) == 0 then null else
       (($ms[((($ms | length) - 1) / 2 | floor)] + $ms[(($ms | length) / 2 | floor)]) / 2) end),
     p95_ms: (if ($ms | length) == 0 then null else $ms[((($ms | length) * 0.95 | ceil) - 1)] end)};
  (stats($off)) as $before | (stats($on)) as $after |
  ($before.median_ms - $after.median_ms) as $saving |
  {off: $before, on: $after, saving_ms: $saving,
   saving_pct: (if $before.median_ms == null or $before.median_ms == 0 then null
                else ($saving * 100 / $before.median_ms) end),
   verdict_equal: ($equal and ($off | length) == $expected and ($on | length) == $expected),
   not_run: {ids: ([$on[].not_run.ids[]] | unique),
             count: ([$on[].not_run.ids[]] | unique | length)},
   revert_flag: "CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST"}' )"
printf '%s\n' "$line"
if [[ -n $json_out ]]; then printf '%s\n' "$line" >"$json_out"; fi
[[ $complete == true && $verdict_equal == true ]] || exit 1
