#!/usr/bin/env bash
# Checks a verifier end-to-end timing report against its raw runs (issue #339).
# Tooling outside the tests/test-*.sh suite glob.
#
#   verifier-e2e-check.sh <report.md> <raw.json>
#
# <raw.json> is the archive {"schema":"iw.verifier-e2e","version":1,"host":{...},
# "fingerprint":{"head","tree","inventorySha"},"inputs":{...},"runs":[...]}
# with the run keys of verifier-e2e.sh run. Every published number is
# recomputed from the raw runs with jq:
#   - only runs with status "complete" count; profiled runs (profiled:true) are
#     excluded from the wall, critical-path and sum statistics, childProcesses
#     comes from every complete run that recorded it;
#   - median (floor of the middle mean), nearest-rank p95, min, max and
#     spread = max - min; missing values are "unavailable", never 0;
#   - every variant needs >= 3 complete non-profiled runs;
#   - compared pairs come from inputs.pairs [{scenario, baseline, candidate}]
#     or, without it, every non-"baseline" variant of a scenario against its
#     "baseline" variant; minDeltaMs from inputs.minDeltaMs,
#     inputs.budget.minDeltaMs or 5000;
#   - hypothesis per pair, from wallMs only (never sumTaskMs): "refuted" when
#     the candidate median >= the baseline median, "gain" when parity holds and
#     the candidate median is lower by more than both the baseline spread and
#     minDeltaMs with a p95 not higher, else "inconclusive";
#   - parity: same test list, fingerprint (head/tree/inventory/platform),
#     verdict, task results, assertions and coverage; the fail-fast scenario
#     may only turn tasks into NOT_RUN when the candidate run has a FAIL.
# The report must carry the header lines HEAD, TREE, PLATFORM, DATE and
# RUNS_PER_VARIANT (>= 3), the sections "## Results", "## Comparison",
# "## Parity" (tables, every row recomputed), "## Flakes and aborts"
# (NON_COMPLETE_RUNS, FLAKY_TASKS) and "## Rollback", one
# `HYPOTHESIS <scenario>/<candidate>: gain|refuted|inconclusive` line per pair
# and the lines DECISION_WINDOWS, DECISION_LINUX_PILOT and
# DECISION_SHELL_SCHEDULER with `recommend opt-in`, `keep opt-in` or `refuted`.
# The table layout is documented by tests/fixtures/verifier-e2e/report-gain.md.
# Prints `verifier-e2e-check: PASS` (exit 0) or the first mismatch as
# `verifier-e2e-check: FAIL <reason>` (exit 1); usage errors exit 64, a missing
# jq exits 69.
set -euo pipefail

usage() { echo 'usage: verifier-e2e-check.sh <report.md> <raw.json>' >&2; exit 64; }
(( $# == 2 )) || usage
case "$1$2" in -*) usage ;; esac
[[ -n $1 && -n $2 ]] || usage
report="$1" data="$2"

command -v jq >/dev/null 2>&1 || { echo 'verifier-e2e-check: jq is required' >&2; exit 69; }
fail_one() { echo "verifier-e2e-check: FAIL $*"; exit 1; }
[[ -r $report ]] || fail_one "report $report is not readable"
[[ -r $data ]] || fail_one "data $data is not readable"
json="$(tr -d '\r' <"$data")"
jq -e 'type == "object"' >/dev/null 2>&1 <<<"$json" || fail_one "data $data is not a JSON object"
report_text="$(tr -d '\r' <"$report")"

# Statistics as in verifier-e2e.sh summarize/compare (plan step 3).
stats_jq='
def med: sort as $s | ($s | length) as $n
  | if $n == 0 then null elif $n % 2 == 1 then $s[($n - 1) / 2 | floor]
    else (($s[$n / 2 - 1 | floor] + $s[$n / 2 | floor]) / 2 | floor) end;
def p95: sort as $s | ($s | length) as $n
  | if $n == 0 then null else $s[(((95 * $n + 99) / 100) | floor) - 1] end;
def itrunc: if . < 0 then -((-.) | floor) else floor end;
def u: if . == null then "unavailable" else . end;
def nums: map(select(type == "number"));
def complete($s; $v): [.[] | select(.scenario == $s and .variant == $v and .status == "complete")];
def timed($s; $v): complete($s; $v) | map(select(.profiled != true));
def vstats($s; $v): . as $runs
  | ($runs | timed($s; $v)) as $t
  | ([$t[].wallMs] | nums) as $w
  | ([$t[].criticalPathMs] | nums) as $cp
  | ([$t[].sumTaskMs] | nums) as $sum
  | {scenario: $s, variant: $v, n: ($t | length),
     wmed: ($w | med), wp95: ($w | p95), wmin: ($w | min), wmax: ($w | max),
     wspread: (if ($w | length) == 0 then null else ($w | max) - ($w | min) end),
     cpmed: ($cp | med), cpp95: ($cp | p95),
     summed: ($sum | med), sump95: ($sum | p95),
     child: ([($runs | complete($s; $v))[].childProcesses] | nums | med)};
def resrow: "| \(.scenario) | \(.variant) | \(.n) | \(.wmed | u) | \(.wp95 | u) | \(.wmin | u) | \(.wmax | u) | \(.wspread | u) | \(.cpmed | u) | \(.cpp95 | u) | \(.summed | u) | \(.sump95 | u) | \(.child | u) |";
def one: unique | length == 1;
def ffmask($ref; $t): $ref | with_entries(select($t[.key] != "NOT_RUN"));
def parity($s; $a; $b): . as $runs
  | ($runs | complete($s; $a)) as $ra | ($runs | complete($s; $b)) as $rb
  | ($ra + $rb) as $all
  | ($s == "fail-fast") as $ff
  | ([$ra[].tasks] | unique) as $bt
  | ([$ra[].assertions] | unique) as $ba
  | {sameTestList: ([$all[].testListSha] | one),
     sameFingerprint: ([$all[] | [.head, .tree, .inventorySha, .platform]] | one),
     sameVerdict: ([$all[].verdict] | one),
     sameTaskResults: (($bt | length) == 1 and ($bt[0] | type) == "object" and
       all($rb[]; .tasks as $ct
         | if $ff then (($ct | type) == "object" and ($ct | keys) == ($bt[0] | keys)
             and (([$ct[]] | index("FAIL")) != null or ($ct == $bt[0]))
             and all($ct | keys[]; $ct[.] == $bt[0][.] or $ct[.] == "NOT_RUN"))
           else $ct == $bt[0] end)),
     sameAssertions: (($ba | length) == 1 and ($ba[0] | type) == "object" and
       all($rb[]; . as $r
         | if $ff then ffmask($r.assertions; $r.tasks) == ffmask($ba[0]; $r.tasks)
           else $r.assertions == $ba[0] end)),
     sameCoverage: ([$all[] | (.tasks // {} | keys)] | one) and ([$all[].inventorySha] | one)}
  | . + {ok: ([.[]] | all)};
def parrow($s; $a; $b): "| \($s) | \($a) | \($b) | \(.sameTestList) | \(.sameFingerprint) | \(.sameVerdict) | \(.sameTaskResults) | \(.sameAssertions) | \(.sameCoverage) |";
def hypothesis($bs; $cs; $p; $min):
  if $cs.wmed >= $bs.wmed then "refuted"
  elif $p.ok and ($bs.wmed - $cs.wmed) > $bs.wspread and ($bs.wmed - $cs.wmed) > $min and $cs.wp95 <= $bs.wp95 then "gain"
  else "inconclusive" end;
def cmprow($bs; $cs; $h):
  ($cs.wmed - $bs.wmed) as $d
  | "| \($bs.scenario) | \($bs.variant) | \($cs.variant) | \($bs.wmed) | \($cs.wmed) | \($d) | \(if $bs.wmed > 0 then ($d * 100 / $bs.wmed | itrunc | tostring) + "%" else "unavailable" end) | \($bs.wp95) | \($cs.wp95) | \($cs.wp95 - $bs.wp95) | \($bs.wspread) | \(if $bs.summed == null or $cs.summed == null then "unavailable" else $cs.summed - $bs.summed end) | \($h) |";
'

problem="$(jq -r --arg report "$report_text" "$stats_jq"'
  def isnum: type == "number";
  . as $d
  | ($d.runs // []) as $runs
  | ($report | split("\n")) as $lines
  | (reduce $lines[] as $l ({cur: "", s: {}};
      if ($l | test("^## ")) then .cur = ($l | sub("^## +"; "") | sub(" +$"; ""))
      else .s[.cur] += [$l] end) | .s) as $sec
  | def rows($name): ($sec[$name] // []) | map(select(startswith("|")
      and (test("^\\| *Scenario *\\|") | not) and (test("^\\|[-: |]+$") | not)));
    def key($k): [$lines[] | select(startswith($k + ": ")) | ltrimstr($k + ": ")] | first;
    def prefix_of($full): . as $p | ($p | type) == "string" and ($p | length) >= 7
      and ($full | type) == "string" and ($full | startswith($p));
  ([$runs[] | select((.scenario | type) == "string" and (.variant | type) == "string")
    | {scenario, variant}] | unique) as $variants
  | ($d.inputs.minDeltaMs // $d.inputs.budget.minDeltaMs // 5000) as $min
  | (if ($d.inputs.pairs | type) == "array" then $d.inputs.pairs
     else [$variants[] | select(.variant != "baseline") | . as $c
       | select([$variants[] | select(.scenario == $c.scenario and .variant == "baseline")] | length > 0)
       | {scenario: .scenario, baseline: "baseline", candidate: .variant}] end) as $pairs
  | ($variants | map(. as $v | $runs | vstats($v.scenario; $v.variant))) as $stats
  | [
      (if $d.schema != "iw.verifier-e2e" or $d.version != 1 then "schema is not iw.verifier-e2e v1" else empty end),
      (if ($d.runs | type) != "array" or ($d.runs | length) == 0 then "runs is not a non-empty array" else empty end),
      ($runs[] | select((.scenario | type) != "string" or (.variant | type) != "string" or (.status | type) != "string")
        | "run \(.run) does not name scenario, variant and status"),
      ($runs[] | select(.status == "complete" and (.profiled != true) and ((.wallMs | isnum) | not))
        | "run \(.run) \(.scenario)/\(.variant) complete without numeric wallMs"),
      (if ($min | isnum) | not then "minDeltaMs is not numeric" else empty end),
      (if ($pairs | length) == 0 then "no compared pairs" else empty end),
      ($pairs[] | select(((.scenario // "") | test("^[a-z-]+$") | not) or ((.candidate // "") | test("^[A-Za-z0-9_-]+$") | not)
        or ((.baseline // "") | type) != "string")
        | "pair \(.scenario)/\(.baseline)/\(.candidate) has invalid names"),
      (if ([$pairs[] | [.scenario, .candidate]] | unique | length) != ($pairs | length) then "duplicate scenario/candidate pair" else empty end),
      ($pairs[] | . as $p | [.baseline, .candidate][] | . as $v
        | select([$variants[] | select(.scenario == $p.scenario and .variant == $v)] | length == 0)
        | "variant \($p.scenario)/\($v) has no runs"),
      ($stats[] | select(.n < 3) | "variant \(.scenario)/\(.variant) has \(.n) complete runs (< 3): insufficient_runs"),
      # header
      ((key("HEAD")) as $h | if ($h | prefix_of($d.fingerprint.head)) then empty else "header HEAD \($h) does not match fingerprint.head" end),
      ((key("TREE")) as $t | if ($t | prefix_of($d.fingerprint.tree)) then empty else "header TREE \($t) does not match fingerprint.tree" end),
      ((key("PLATFORM")) as $p | if $p != null and $p == $d.host.platform then empty else "header PLATFORM \($p) does not match host.platform" end),
      ((key("DATE")) as $dt | if ($dt // "" | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) then empty else "header DATE \($dt) is not YYYY-MM-DD" end),
      ((key("RUNS_PER_VARIANT")) as $r | ([$stats[].n] | min) as $want
        | if ($r // "" | test("^[0-9]+$")) and ($r | tonumber) >= 3 and ($r | tonumber) == $want then empty
          else "header RUNS_PER_VARIANT \($r) is not the recomputed minimum \($want) (>= 3)" end),
      # sections
      (("Results", "Comparison", "Parity", "Flakes and aborts", "Rollback") as $n
        | if $sec[$n] == null then "section ## \($n) is missing"
          elif ([$sec[$n][] | select(test("[^ ]"))] | length) == 0 then "section ## \($n) is empty" else empty end),
      # results table
      (($stats | map(resrow)) as $want
        | ($want[] | . as $w | select((rows("Results") | index([$w])) == null) | "results row differs: want \($w)"),
          (rows("Results")[] | . as $r | select(($want | index([$r])) == null) | "results row not backed by the data: \($r)")),
      # comparison, parity, hypotheses
      ([$pairs[] | select(.scenario as $s | .baseline as $a | .candidate as $b
          | [$stats[] | select(.scenario == $s and (.variant == $a or .variant == $b))] | length == 2)
        | . as $p
        | ($stats[] | select(.scenario == $p.scenario and .variant == $p.baseline)) as $bs
        | ($stats[] | select(.scenario == $p.scenario and .variant == $p.candidate)) as $cs
        | ($runs | parity($p.scenario; $p.baseline; $p.candidate)) as $par
        | (if $bs.n >= 3 and $cs.n >= 3 then hypothesis($bs; $cs; $par; $min) else "inconclusive" end) as $h
        | {cmp: cmprow($bs; $cs; $h), par: ($par | parrow($p.scenario; $p.baseline; $p.candidate)),
           hyp: "HYPOTHESIS \($p.scenario)/\($p.candidate): \($h)"}]) as $want
      | ($want[] | .cmp as $w | select((rows("Comparison") | index([$w])) == null) | "comparison row differs: want \($w)"),
        (rows("Comparison")[] | . as $r | select(([$want[].cmp] | index([$r])) == null) | "comparison row not backed by the data: \($r)"),
        ($want[] | .par as $w | select((rows("Parity") | index([$w])) == null) | "parity row differs: want \($w)"),
        (rows("Parity")[] | . as $r | select(([$want[].par] | index([$r])) == null) | "parity row not backed by the data: \($r)"),
        ([$lines[] | select(startswith("HYPOTHESIS "))] as $have
          | ($want[] | .hyp as $w | select(($have | index([$w])) == null) | "hypothesis line differs: want \($w)"),
            ($have[] | . as $l | select(([$want[].hyp] | index([$l])) == null) | "hypothesis line not backed by the data: \($l)"),
            (if ($have | length) != ($want | length) then "\($have | length) HYPOTHESIS lines for \($want | length) pairs" else empty end)),
      # flakes and aborts
      (([$runs[] | select(.status != "complete")] | length) as $nc
        | if ([($sec["Flakes and aborts"] // [])[] | select(. == "NON_COMPLETE_RUNS: \($nc)")] | length) == 1 then empty
          else "flakes section lacks NON_COMPLETE_RUNS: \($nc)" end),
      (([$variants[] | . as $v | $runs | complete($v.scenario; $v.variant)
          | [.[].tasks | objects | to_entries[]] | group_by(.key)[] | select(map(.value) | unique | length > 1)] | length) as $fl
        | if ([($sec["Flakes and aborts"] // [])[] | select(. == "FLAKY_TASKS: \($fl)")] | length) == 1 then empty
          else "flakes section lacks FLAKY_TASKS: \($fl)" end),
      # decisions
      (("DECISION_WINDOWS", "DECISION_LINUX_PILOT", "DECISION_SHELL_SCHEDULER") as $k
        | ([$lines[] | select(startswith($k + ": "))]) as $m
        | if ($m | length) != 1 then "\($m | length) \($k) lines (want 1)"
          elif ($m[0] | ltrimstr($k + ": ") | IN("recommend opt-in", "keep opt-in", "refuted")) then empty
          else "\($m[0]) is not recommend opt-in, keep opt-in or refuted" end)
    ] | first // empty' <<<"$json" 2>&1)" || problem="data could not be evaluated: $problem"
problem="${problem//$'\r'/}"

[[ -z $problem ]] || fail_one "$problem"
echo 'verifier-e2e-check: PASS'
