#!/usr/bin/env bash
# Jobs x start-order sweep of the parallel gate (issue #338).
# Tooling outside the tests/test-*.sh suite glob.
#
#   parallel-gate-sweep.sh [--runs N] [--jobs-list 2,4,6,8] [--orders legacy,lpt]
#                          [--profile FILE] [--synthetic --unit-ms MS] [--json OUT]
#                          [<test file>...]
#
# For every run index 1..N (N >= 3, default 3) every (order, jobs) variant runs
# once in a fixed round-robin order (orders outer, jobs inner), so host noise
# spreads over all variants. Each run is one
#   parallel-gate.sh --jobs J --order O [--profile P] --log-dir D --events-dir D <files>
# with identical inputs, a fresh log and events directory and its own TMPDIR.
# Per run it records from the run's timing.json (iw.runner-timing v1):
# total_wall_ms, parallel_span_ms, serial_ms, sum and max of queue_wait_ms, sum
# of active_ms, peak concurrency (max overlapping start_ms..end_ms intervals),
# utilisation in percent = sum active / (effective jobs x parallel span), CPU ms
# (user+sys of children from the bash `times` builtin before/after), the exit
# code and the gate's `order=`/`reason=`/`jobs=`/`jobs_cap=` line.
# Per variant: median (lower/upper middle mean for even counts) and p95 (nearest
# rank, as in profile-tests.sh) of wall, queue (sum) and CPU ms.
#
# --synthetic generates a deterministic fixture set in a private temp dir: six
# 1-unit files followed by one 6-unit file (slow file last), each a `sleep` of
# --unit-ms per unit (default 1000). Its profile is built with
# `gate-order.sh build` from one legacy warm-up run (not part of the results).
# Without --synthetic the test files are the arguments; without --profile the
# lpt variant then reports reason=profile_missing.
#
# Output: a Markdown report on stdout (one table row per variant, checked by
# parallel-gate-sweep-check.sh); --json OUT writes
#   {"schema":"iw.gate-sweep","version":1,"platform":..,"cpus":..,"head":..,
#    "inputs":[..],"runs":[..],"variants":[..]}
# Progress goes to stderr. Exit 0 when every run passed, 1 otherwise, 64 on
# usage errors (--runs < 3 included).
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
gate="$plugin_root/scripts/parallel-gate.sh"
gate_order="$plugin_root/scripts/gate-order.sh"

usage() {
  [[ $# -gt 0 ]] && printf 'parallel-gate-sweep: %s\n' "$1" >&2
  echo 'usage: parallel-gate-sweep.sh [--runs N] [--jobs-list 2,4,6,8] [--orders legacy,lpt] [--profile FILE] [--synthetic --unit-ms MS] [--json OUT] [<test file>...]' >&2
  exit 64
}

runs=3 jobs_list='2,4,6,8' orders_list='legacy,lpt' profile='' synthetic=false unit_ms=1000 unit_given=false json_out=''
files=()
while (( $# )); do
  case "$1" in
    --runs) (( $# >= 2 )) && [[ $2 =~ ^[0-9]+$ ]] || usage "--runs needs a number"; runs="$((10#$2))"; shift 2 ;;
    --jobs-list) (( $# >= 2 )) && [[ $2 =~ ^[1-9][0-9]*(,[1-9][0-9]*)*$ ]] || usage "--jobs-list needs positive integers separated by commas"; jobs_list="$2"; shift 2 ;;
    --orders) (( $# >= 2 )) && [[ $2 =~ ^(legacy|lpt)(,(legacy|lpt))*$ ]] || usage "--orders needs legacy and/or lpt separated by commas"; orders_list="$2"; shift 2 ;;
    --profile) (( $# >= 2 )) && [[ -n $2 ]] || usage "--profile needs a value"; profile="$2"; shift 2 ;;
    --synthetic) synthetic=true; shift ;;
    --unit-ms) (( $# >= 2 )) && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage "--unit-ms needs a positive integer"; unit_ms="$((10#$2))"; unit_given=true; shift 2 ;;
    --json) (( $# >= 2 )) && [[ -n $2 ]] || usage "--json needs a value"; json_out="$2"; shift 2 ;;
    --) shift; files+=("$@"); break ;;
    -*) usage "unknown option $1" ;;
    *) files+=("$1"); shift ;;
  esac
done
(( runs >= 3 )) || usage "--runs must be at least 3, got $runs"
if $synthetic; then
  (( ${#files[@]} == 0 )) || usage "--synthetic takes no test files"
  [[ -z $profile ]] || usage "--synthetic builds its own profile; --profile is not allowed"
else
  ! $unit_given || usage "--unit-ms needs --synthetic"
  (( ${#files[@]} > 0 )) || usage "no test files (or --synthetic)"
  for f in "${files[@]}"; do [[ -f $f ]] || usage "missing test file $f"; done
  [[ -z $profile || -r $profile ]] || usage "profile $profile is not readable"
fi
command -v jq >/dev/null 2>&1 || { echo 'parallel-gate-sweep: jq is required' >&2; exit 64; }
IFS=, read -r -a jobs_arr <<<"$jobs_list"
IFS=, read -r -a orders_arr <<<"$orders_list"

base="${TMPDIR:-${TEMP:-/tmp}}"
if [[ $base == *\\* || $base == [A-Za-z]:* ]] && command -v cygpath >/dev/null 2>&1; then
  base="$(cygpath -u "$base")"
fi
work="$(mktemp -d "${base%/}/parallel-gate-sweep.XXXXXX")"
trap 'rm -rf -- "${work:?}"' EXIT

# The sweep passes order and profile explicitly; events must be on.
unset CLAUDE_ISSUE_GATE_ORDER CLAUDE_ISSUE_GATE_PROFILE CLAUDE_ISSUE_RUNNER_EVENTS CLAUDE_ISSUE_RUNNER_EVENTS_DIR

inputs=()
if $synthetic; then
  mkdir -p "$work/fixture"
  unit_s="$(printf '%d.%03d' "$((unit_ms / 1000))" "$((unit_ms % 1000))")"
  for i in 1 2 3 4 5 6; do
    printf '#!/usr/bin/env bash\nsleep %s\n' "$unit_s" >"$work/fixture/short-$i.sh"
    files+=("$work/fixture/short-$i.sh")
  done
  slow_s="$(printf '%d.%03d' "$((6 * unit_ms / 1000))" "$((6 * unit_ms % 1000))")"
  printf '#!/usr/bin/env bash\nsleep %s\n' "$slow_s" >"$work/fixture/slow.sh"
  files+=("$work/fixture/slow.sh")
  for f in "${files[@]}"; do inputs+=("${f##*/}"); done
else
  inputs=("${files[@]}")
fi

# children_cpu_ms : user+sys ms of waited-for children of this shell. `times`
# runs in the current shell (a redirect, not a command substitution, which
# would report a subshell).
to_ms() {
  [[ $1 =~ ^([0-9]+)m([0-9]+)(\.([0-9]+))?s$ ]] || { echo 0; return; }
  local frac="${BASH_REMATCH[4]:-0}000"
  echo $(( 10#${BASH_REMATCH[1]} * 60000 + 10#${BASH_REMATCH[2]} * 1000 + 10#${frac:0:3} ))
}
children_cpu_ms() {
  times >"$work/times.txt"
  local line user sys
  line="$(tail -n 1 "$work/times.txt" | tr -d '\r')"
  read -r user sys <<<"$line"
  echo $(( $(to_ms "$user") + $(to_ms "$sys") ))
}

run_seq=0
# run_gate <tag> <order> <jobs> [profile] : sets gate_rc, gate_out (gate stdout file), timing_file.
run_gate() {
  local tag="$1" order="$2" jobs="$3" prof="${4:-}" dir
  run_seq=$((run_seq + 1))
  dir="$work/run-$run_seq-$tag"
  mkdir -p "$dir/logs" "$dir/events" "$dir/tmp"
  local args=(--jobs "$jobs" --order "$order")
  [[ -n $prof ]] && args+=(--profile "$prof")
  args+=(--log-dir "$dir/logs" --events-dir "$dir/events")
  gate_rc=0
  TMPDIR="$dir/tmp" bash "$gate" "${args[@]}" "${files[@]}" </dev/null >"$dir/gate.out" 2>&1 || gate_rc=$?
  gate_out="$dir/gate.out"
  timing_file="$(tr -d '\r' <"$gate_out" | sed -n 's/^parallel-gate: events=.* timing=\(.*\) total_wall_ms=.*$/\1/p' | tail -n 1)"
}

if $synthetic; then
  run_gate warmup legacy "${jobs_arr[0]}"
  if [[ $gate_rc -ne 0 || -z $timing_file || ! -f $timing_file ]]; then
    echo "parallel-gate-sweep: synthetic warm-up run failed (exit $gate_rc)" >&2
    tr -d '\r' <"$gate_out" | tail -n 20 >&2
    exit 1
  fi
  profile="$work/profile.json"
  if ! bash "$gate_order" build --out "$profile" "$timing_file" >/dev/null 2>"$work/build.err"; then
    echo 'parallel-gate-sweep: gate-order.sh build failed for the warm-up run' >&2
    tr -d '\r' <"$work/build.err" >&2
    exit 1
  fi
fi

: >"$work/runs.jsonl"
any_failed=0
total=$(( runs * ${#orders_arr[@]} * ${#jobs_arr[@]} ))
n=0
for (( r = 1; r <= runs; r++ )); do
  for order in "${orders_arr[@]}"; do
    for jobs in "${jobs_arr[@]}"; do
      n=$((n + 1))
      prof=''
      [[ $order == lpt && -n $profile ]] && prof="$profile"
      cpu_before="$(children_cpu_ms)"
      run_gate "$order-$jobs" "$order" "$jobs" "$prof"
      cpu_after="$(children_cpu_ms)"
      cpu_ms=$(( cpu_after - cpu_before ))
      line="$(tr -d '\r' <"$gate_out" | grep -E '^parallel-gate: order=' | tail -n 1 || true)"
      g_order='' g_reason='' g_jobs='' g_cap=''
      if [[ $line =~ ^parallel-gate:\ order=([a-z]+)\ reason=([a-z_]+)\ jobs=([0-9]+)\ jobs_cap=([0-9]+)$ ]]; then
        g_order="${BASH_REMATCH[1]}" g_reason="${BASH_REMATCH[2]}" g_jobs="${BASH_REMATCH[3]}" g_cap="${BASH_REMATCH[4]}"
      fi
      timing='null'
      if [[ -n $timing_file && -f $timing_file ]]; then
        timing="$(tr -d '\r' <"$timing_file")"
        jq -e . >/dev/null 2>&1 <<<"$timing" || timing='null'
      fi
      rc="$gate_rc"
      [[ $timing == null || -z $g_order ]] && { [[ $rc -ne 0 ]] || rc=70; }
      [[ $rc -eq 0 ]] || any_failed=1
      jq -c -n --argjson t "$timing" --argjson run "$r" --arg order "$order" --argjson jobs "$jobs" \
        --arg g_order "$g_order" --arg reason "$g_reason" --arg g_jobs "$g_jobs" --arg g_cap "$g_cap" \
        --arg line "$line" --argjson exit "$rc" --argjson cpu "$cpu_ms" '
        def num: if type == "number" then . else null end;
        ($t // {}) as $t
        | ([$t.tasks[]? | select(.start_ms != null and .end_ms != null)
            | [.start_ms, 1], [.end_ms, -1]] | sort_by(.[0], .[1])
           | reduce .[] as $e ({c: 0, m: 0}; .c += $e[1] | .m = ([.m, .c] | max)) | .m) as $peak
        | ([$t.tasks[]? | select(.group == "parallel") | .active_ms | num | select(. != null)] | add // 0) as $par_active
        | ($g_jobs | if . == "" then $jobs else tonumber end) as $eff
        | ($t.parallel_span_ms | num) as $span
        | {run: $run, order: $order, jobs: $jobs,
           jobs_effective: $eff,
           jobs_cap: ($g_cap | if . == "" then null else tonumber end),
           gate_order: $g_order, reason: $reason, gate_line: $line,
           exit: $exit,
           total_wall_ms: ($t.total_wall_ms | num),
           parallel_span_ms: ($span // 0),
           serial_ms: (($t.serial_ms | num) // 0),
           queue_wait_sum_ms: ([$t.queue_wait_ms // {} | .[] | num | select(. != null)] | add // 0),
           queue_wait_max_ms: ([$t.queue_wait_ms // {} | .[] | num | select(. != null)] | max // 0),
           active_sum_ms: ([$t.active_ms // {} | .[] | num | select(. != null)] | add // 0),
           peak_concurrency: $peak,
           utilisation_pct: (if ($span // 0) > 0 then ($par_active * 100 / ($eff * $span) | round) else 0 end),
           cpu_ms: $cpu}' >>"$work/runs.jsonl"
      printf 'parallel-gate-sweep: run %d/%d order=%s jobs=%s exit=%s reason=%s\n' \
        "$n" "$total" "$order" "$jobs" "$rc" "${g_reason:-?}" >&2
    done
  done
done

head_rev="$(git -C "$plugin_root" rev-parse --short HEAD 2>/dev/null | tr -d '\r' || true)"
cpus="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 0)"
cpus="${cpus//$'\r'/}"
[[ $cpus =~ ^[0-9]+$ ]] || cpus=0
inputs_json="$(printf '%s\n' "${inputs[@]}" | jq -R . | jq -s -c .)"
orders_json="$(printf '%s\n' "${orders_arr[@]}" | jq -R . | jq -s -c .)"
jobs_json="$(printf '%s\n' "${jobs_arr[@]}" | jq -s -c 'map(tonumber)')"

# Shared with parallel-gate-sweep-check.sh: median, nearest-rank p95, variant
# statistics and the report row.
stats_jq='
def med: sort as $s | ($s | length) as $n
  | if $n == 0 then null elif $n % 2 == 1 then $s[($n - 1) / 2 | floor]
    else (($s[$n / 2 - 1 | floor] + $s[$n / 2 | floor]) / 2 | floor) end;
def p95: sort as $s | ($s | length) as $n
  | if $n == 0 then null else $s[(((95 * $n + 99) / 100) | floor) - 1] end;
def vstats($o; $j): [.[] | select(.order == $o and .jobs == $j)] as $r
  | {order: $o, jobs: $j,
     jobs_effective: ([$r[].jobs_effective] | max),
     jobs_cap: ([$r[].jobs_cap] | min),
     reason: ([$r[].reason] | unique | join("/")),
     runs: ($r | length),
     failed: ([$r[] | select(.exit != 0)] | length),
     wall_median_ms: ([$r[].total_wall_ms] | med), wall_p95_ms: ([$r[].total_wall_ms] | p95),
     queue_median_ms: ([$r[].queue_wait_sum_ms] | med), queue_p95_ms: ([$r[].queue_wait_sum_ms] | p95),
     cpu_median_ms: ([$r[].cpu_ms] | med), cpu_p95_ms: ([$r[].cpu_ms] | p95),
     peak_concurrency: ([$r[].peak_concurrency] | max),
     utilisation_median_pct: ([$r[].utilisation_pct] | med)};
def row: "| \(.order) | \(.jobs) | \(.jobs_effective) | \(.jobs_cap) | \(.reason) | \(.runs) | \(.failed) | \(.wall_median_ms) | \(.wall_p95_ms) | \(.queue_median_ms) | \(.queue_p95_ms) | \(.cpu_median_ms) | \(.cpu_p95_ms) | \(.peak_concurrency) | \(.utilisation_median_pct) |";
'

data="$(jq -s -c --arg platform "$(uname -s | tr -d '\r')" --argjson cpus "$cpus" --arg head "${head_rev:-unknown}" \
  --argjson inputs "$inputs_json" --argjson orders "$orders_json" --argjson jobs "$jobs_json" \
  --argjson synthetic "$synthetic" --argjson unit "$unit_ms" "$stats_jq"'
  . as $runs
  | {schema: "iw.gate-sweep", version: 1, platform: $platform, cpus: $cpus, head: $head,
     synthetic: $synthetic, unit_ms: (if $synthetic then $unit else null end),
     runs_per_variant: ([$runs[] | .run] | max),
     inputs: $inputs, runs: $runs,
     variants: [$orders[] as $o | $jobs[] as $j | $runs | vstats($o; $j)]}' <"$work/runs.jsonl" | tr -d '\r')"

if [[ -n $json_out ]]; then
  printf '%s\n' "$data" >"$json_out"
fi

jq -r "$stats_jq"'
  "# Parallel gate sweep",
  "",
  "- platform: \(.platform), cpus: \(.cpus), head: \(.head)",
  "- inputs: \(.inputs | length) files\(if .synthetic then " (synthetic, unit \(.unit_ms) ms)" else "" end)",
  "- runs per variant: \(.runs_per_variant)",
  "",
  "| order | jobs | jobs effective | jobs cap | reason | runs | failed | wall median ms | wall p95 ms | queue median ms | queue p95 ms | cpu median ms | cpu p95 ms | peak concurrency | utilisation median % |",
  "|---|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
  (.variants[] | row)' <<<"$data" | tr -d '\r'

exit "$any_failed"
