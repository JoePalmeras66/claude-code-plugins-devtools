#!/usr/bin/env bash
# Checks a parallel-gate-sweep.sh report against its JSON data (issue #338).
# Tooling outside the tests/test-*.sh suite glob.
#
#   parallel-gate-sweep-check.sh [<report.md>] [<data.json>]
#
# Defaults: plugins/issue-workflow/timing/parallel-gate-sweep.md and .json.
# Validates the JSON (schema iw.gate-sweep v1, at least one variant, every
# variant names order and jobs and has >= 3 runs, every run exit 0, the wall,
# queue and CPU fields numeric, effective jobs <= the recorded jobs cap),
# recomputes every median/p95 from the raw runs with jq (median and nearest-rank
# p95 as in profile-tests.sh) and checks that the JSON variants and every
# variant row of the report table match the recomputed numbers.
# Prints `parallel-gate-sweep-check: PASS` (exit 0) or one
# `parallel-gate-sweep-check: FAIL <reason>` line per problem (exit 1);
# usage errors exit 64.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

(( $# <= 2 )) || { echo 'usage: parallel-gate-sweep-check.sh [<report.md>] [<data.json>]' >&2; exit 64; }
case "${1:-}" in -*) echo 'usage: parallel-gate-sweep-check.sh [<report.md>] [<data.json>]' >&2; exit 64 ;; esac
report="${1:-$plugin_root/timing/parallel-gate-sweep.md}"
data="${2:-$plugin_root/timing/parallel-gate-sweep.json}"

fail_one() { echo "parallel-gate-sweep-check: FAIL $*"; exit 1; }
command -v jq >/dev/null 2>&1 || fail_one "jq is required"
[[ -r $report ]] || fail_one "report $report is not readable"
[[ -r $data ]] || fail_one "data $data is not readable"
json="$(tr -d '\r' <"$data")"
jq -e 'type == "object"' >/dev/null 2>&1 <<<"$json" || fail_one "data $data is not a JSON object"
report_text="$(tr -d '\r' <"$report")"

# Identical to the definitions in parallel-gate-sweep.sh.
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

problems="$(jq -r --arg report "$report_text" "$stats_jq"'
  def isnum: type == "number";
  . as $d
  | ($report | split("\n") | map(select(test("^\\| *(legacy|lpt) *\\|")))) as $rows
  | ($d.runs // []) as $runs
  | [
      (if $d.schema != "iw.gate-sweep" or $d.version != 1 then "schema is not iw.gate-sweep v1" else empty end),
      (if ($d.runs | type) != "array" then "runs is not an array" else empty end),
      (if ($d.variants | type) != "array" or ($d.variants | length) == 0 then "no variants" else empty end),
      ($runs[] | select((.exit | isnum | not) or .exit != 0)
        | "run \(.run) \(.order)/\(.jobs) exit \(.exit)"),
      ($runs[] | . as $r | ("total_wall_ms", "queue_wait_sum_ms", "cpu_ms")
        | select(($r[.] | isnum) | not)
        | "run \($r.run) \($r.order)/\($r.jobs) field \(.) is not numeric"),
      ($runs[] | select((.jobs_effective | isnum | not) or (.jobs_cap | isnum | not) or .jobs_effective > .jobs_cap)
        | "run \(.run) \(.order)/\(.jobs) jobs \(.jobs_effective) exceeds cap \(.jobs_cap)"),
      ($runs[] | select(. as $r | [$d.variants[]? | select(.order == $r.order and .jobs == $r.jobs)] | length == 0)
        | "run \(.run) \(.order)/\(.jobs) belongs to no variant"),
      ($d.variants[]? | . as $v
        | if (($v.order | type) != "string") or (($v.jobs | isnum) | not) then "a variant does not name order and jobs"
          else ($runs | vstats($v.order; $v.jobs)) as $s
            | (if $s.runs < 3 then "variant \($v.order)/\($v.jobs) has \($s.runs) runs (< 3)" else empty end),
              (if $s.jobs_effective == null or $s.jobs_cap == null or $s.jobs_effective > $s.jobs_cap
               then "variant \($v.order)/\($v.jobs) jobs \($s.jobs_effective) exceeds cap \($s.jobs_cap)" else empty end),
              (if $v != $s then "json variant \($v.order)/\($v.jobs) differs from the recomputed statistics" else empty end),
              (($s | row) as $want
                | if ($rows | index([$want])) == null
                  then "report row \($v.order)/\($v.jobs) differs: want \($want)" else empty end)
          end),
      ([$d.variants[]? | select((.order | type) == "string" and (.jobs | isnum)) | . as $v | $runs | vstats($v.order; $v.jobs) | row] as $want
        | $rows[] | select(. as $row | $want | index([$row]) | not)
        | "report row not backed by the data: \(.)")
    ] | .[]' <<<"$json" 2>&1)" || problems="data could not be evaluated: $problems"
problems="${problems//$'\r'/}"

if [[ -n $problems ]]; then
  while IFS= read -r p; do echo "parallel-gate-sweep-check: FAIL $p"; done <<<"$problems"
  exit 1
fi
echo 'parallel-gate-sweep-check: PASS'
