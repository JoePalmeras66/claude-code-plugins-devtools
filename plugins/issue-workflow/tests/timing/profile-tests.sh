#!/usr/bin/env bash
# Timing harness for the issue-workflow test suite.
#
# Usage:
#   profile-tests.sh [--runs N] [--json <out>] [<test file>...]
#   profile-tests.sh --compare <before.json> <after.json>
#
# Runs every given test file N times sequentially (`bash <file>`; default: every
# plugins/issue-workflow/tests/test-*.sh, N defaults to 3 and must be >= 3),
# measures the wall-clock milliseconds of each run and prints a platform line
# and a runs-per-file line before a Markdown table sorted by median descending:
# file, runs, median ms, p95 ms (nearest rank),
# min, max, failed runs (flake count). It is followed by the sum of medians
# (sequential suite cost) and the critical path (largest median, the bound of
# the parallel CI jobs). `--json <out>` writes the same data as one JSON array
# with one object per file, including a platform string in every object.
#
# Every run gets its own TMPDIR inside a private temp dir, so no test falls back
# to creating scratch dirs inside the plugin; the temp dir is removed on exit.
# The output of each run goes to a per-run log in that temp dir; the tail of a
# failing run's log is printed to stderr.
#
# `--compare` prints per-file and total median deltas between two JSON files.
#
# Exit codes: 0 all runs passed, 1 at least one run failed (a flake is never
# silent), 64 usage error.
#
# This file lives outside the tests/test-*.sh glob on purpose: it is tooling,
# not a suite member, and is not run by CI.
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tests_dir=$(cd "$script_dir/.." && pwd)

usage() {
  printf 'usage: %s [--runs N] [--json <out>] [<test file>...]\n' "$(basename "$0")" >&2
  printf '       %s --compare <before.json> <after.json>\n' "$(basename "$0")" >&2
  exit 64
}

die_usage() {
  printf 'profile-tests: %s\n' "$1" >&2
  usage
}

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  printf '%s' "$s"
}

compare() {
  local before=$1 after=$2
  command -v jq >/dev/null 2>&1 || { printf 'profile-tests: jq is required for --compare\n' >&2; exit 64; }
  [[ -f $before ]] || die_usage "no such file: $before"
  [[ -f $after ]] || die_usage "no such file: $after"
  jq -nr --slurpfile b "$before" --slurpfile a "$after" '
    def idx(x): reduce x[] as $e ({}; .[$e.file] = $e.median);
    def delta(o; n): if o == null or n == null then "-" else (n - o | tostring) end;
    def pct(o; n): if o == null or n == null or o == 0 then "-"
                   else (((n - o) * 1000 / o | round) / 10 | tostring) + "%" end;
    def cell(v): if v == null then "-" else (v | tostring) end;
    (idx($b[0])) as $bi | (idx($a[0])) as $ai
    | ([$bi, $ai | keys[]] | unique) as $files
    | ([$bi[]] | add // 0) as $bs | ([$ai[]] | add // 0) as $as
    | ([$bi[]] | max // 0) as $bc | ([$ai[]] | max // 0) as $ac
    | "| file | before median ms | after median ms | delta ms | delta % |",
      "|---|---:|---:|---:|---:|",
      ($files
       | sort_by(-($ai[.] // $bi[.] // 0))[]
       | "| \(.) | \(cell($bi[.])) | \(cell($ai[.])) | \(delta($bi[.]; $ai[.])) | \(pct($bi[.]; $ai[.])) |"),
      "",
      "sum of medians: \($bs) ms -> \($as) ms (delta \($as - $bs) ms, \(pct($bs; $as)))",
      "critical path: \($bc) ms -> \($ac) ms (delta \($ac - $bc) ms, \(pct($bc; $ac)))"
  '
}

runs=3
json_out=
files=()

if [[ ${1:-} == --compare ]]; then
  [[ $# -eq 3 ]] || die_usage '--compare needs exactly <before.json> <after.json>'
  compare "$2" "$3"
  exit 0
fi

while [[ $# -gt 0 ]]; do
  case $1 in
    --runs)
      [[ $# -ge 2 ]] || die_usage '--runs needs a value'
      runs=$2
      shift 2
      ;;
    --runs=*)
      runs=${1#--runs=}
      shift
      ;;
    --json)
      [[ $# -ge 2 && -n $2 ]] || die_usage '--json needs an output path'
      json_out=$2
      shift 2
      ;;
    --json=*)
      json_out=${1#--json=}
      [[ -n $json_out ]] || die_usage '--json needs an output path'
      shift
      ;;
    -h|--help)
      usage
      ;;
    --)
      shift
      files+=("$@")
      break
      ;;
    -*)
      die_usage "unknown option: $1"
      ;;
    *)
      files+=("$1")
      shift
      ;;
  esac
done

[[ $runs =~ ^[0-9]+$ ]] || die_usage "--runs must be an integer, got '$runs'"
runs=$((10#$runs))
(( runs >= 3 )) || die_usage "--runs must be >= 3, got $runs"

if [[ ${#files[@]} -eq 0 ]]; then
  shopt -s nullglob
  files=("$tests_dir"/test-*.sh)
  shopt -u nullglob
  [[ ${#files[@]} -gt 0 ]] || die_usage "no test files found in $tests_dir"
fi

for f in "${files[@]}"; do
  [[ -f $f ]] || die_usage "no such test file: $f"
done

uname_info=$(uname -s -r -m 2>/dev/null) || uname_info='?'
[[ -n $uname_info ]] || uname_info='?'
jq_info=$(jq --version 2>/dev/null) || jq_info='jq missing'
[[ -n $jq_info ]] || jq_info='jq missing'
cpu_count=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || printf '?')
[[ -n $cpu_count ]] || cpu_count='?'
platform="$uname_info; bash $BASH_VERSION; $jq_info; $cpu_count CPUs"

work=$(mktemp -d "${TMPDIR:-/tmp}/profile-tests.XXXXXX")
cleanup() { rm -rf "$work"; }
trap cleanup EXIT

now_ms() {
  local ns
  ns=$(date +%s%N)
  printf '%s' "$((ns / 1000000))"
}

# One record per file: median p95 min max failed name (tab-separated).
records=()
any_failed=0
n=0

for f in "${files[@]}"; do
  n=$((n + 1))
  name=$(basename "$f")
  durations=()
  failed=0
  for ((i = 1; i <= runs; i++)); do
    log="$work/$n-$name.run$i.log"
    run_tmp="$work/tmp-$n-$i"
    mkdir -p "$run_tmp"
    start=$(now_ms)
    rc=0
    TMPDIR="$run_tmp" bash "$f" >"$log" 2>&1 </dev/null || rc=$?
    end=$(now_ms)
    durations+=("$((end - start))")
    rm -rf "$run_tmp"
    if [[ $rc -ne 0 ]]; then
      failed=$((failed + 1))
      any_failed=1
      {
        printf 'profile-tests: %s run %d/%d failed (exit %d); last lines of its log:\n' "$name" "$i" "$runs" "$rc"
        tail -n 20 "$log" | sed 's/^/  /'
      } >&2
    fi
    printf 'profile-tests: %s run %d/%d: %d ms (exit %d)\n' "$name" "$i" "$runs" "${durations[-1]}" "$rc" >&2
  done

  mapfile -t sorted < <(printf '%s\n' "${durations[@]}" | sort -n)
  count=${#sorted[@]}
  if (( count % 2 == 1 )); then
    median=${sorted[$((count / 2))]}
  else
    median=$(( (sorted[count / 2 - 1] + sorted[count / 2]) / 2 ))
  fi
  # Nearest-rank p95: rank = ceil(0.95 * count).
  rank=$(( (95 * count + 99) / 100 ))
  p95=${sorted[$((rank - 1))]}
  min=${sorted[0]}
  max=${sorted[$((count - 1))]}
  records+=("$median"$'\t'"$p95"$'\t'"$min"$'\t'"$max"$'\t'"$failed"$'\t'"$f")
done

mapfile -t ordered < <(printf '%s\n' "${records[@]}" | sort -t$'\t' -k1,1nr)

sum=0
critical=0
critical_file=
printf 'platform: %s\n' "$platform"
printf 'runs per file: %d\n\n' "$runs"
printf '| file | runs | median ms | p95 ms | min ms | max ms | failed runs |\n'
printf '|---|---:|---:|---:|---:|---:|---:|\n'
for rec in "${ordered[@]}"; do
  IFS=$'\t' read -r median p95 min max failed f <<<"$rec"
  printf '| %s | %d | %d | %d | %d | %d | %d |\n' "$(basename "$f")" "$runs" "$median" "$p95" "$min" "$max" "$failed"
  sum=$((sum + median))
  if (( median > critical )) || [[ -z $critical_file ]]; then
    critical=$median
    critical_file=$(basename "$f")
  fi
done
printf '\n'
printf 'sum of medians: %d ms\n' "$sum"
printf 'critical path: %d ms (%s)\n' "$critical" "$critical_file"

if [[ -n $json_out ]]; then
  {
    printf '['
    sep=
    for rec in "${ordered[@]}"; do
      IFS=$'\t' read -r median p95 min max failed f <<<"$rec"
      printf '%s\n  {"file": "%s", "path": "%s", "runs": %d, "median": %d, "p95": %d, "min": %d, "max": %d, "failedRuns": %d, "platform": "%s"}' \
        "$sep" "$(json_escape "$(basename "$f")")" "$(json_escape "$f")" "$runs" "$median" "$p95" "$min" "$max" "$failed" "$(json_escape "$platform")"
      sep=,
    done
    printf '\n]\n'
  } >"$json_out"
fi

exit "$any_failed"
