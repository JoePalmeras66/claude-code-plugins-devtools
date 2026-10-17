#!/usr/bin/env bash
# Compare recorded workflow summaries without running a workflow.
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
scenarios_file="$script_dir/../fixtures/benchmark/scenarios.json"
budget_file="$script_dir/../../timing/benchmark-budget.json"
command -v jq >/dev/null 2>&1 || { echo 'jq is required' >&2; exit 64; }
usage() { echo 'usage: workflow-benchmark.sh report|compare|trend <set> [<set>] [--scenarios file] [--budget file] [--suite before after] [--strict]' >&2; exit 64; }
error() { jq -cn --arg error "$1" '{error:$error}' | tr -d '\r'; exit "$2"; }
[[ $# -gt 0 ]] || usage
mode=$1; shift
case $mode in report|compare|trend) ;; *) usage ;; esac
sets=()
suite_before= suite_after= strict=false
while (($#)); do
  case $1 in
    --scenarios) [[ $# -ge 2 ]] || usage; scenarios_file=$2; shift 2 ;;
    --budget) [[ $# -ge 2 && $mode != report ]] || usage; budget_file=$2; shift 2 ;;
    --suite) [[ $# -ge 3 && $mode == compare ]] || usage; suite_before=$2; suite_after=$3; shift 3 ;;
    --strict) [[ $mode == trend ]] || usage; strict=true; shift ;;
    -*) usage ;;
    *) sets+=("$1"); shift ;;
  esac
done
if [[ $mode == report ]]; then ((${#sets[@]} == 1)) || usage; else ((${#sets[@]} == 2)) || usage; fi
[[ -f $scenarios_file && -f $budget_file ]] || usage
[[ -z $suite_before || ( -f $suite_before && -f $suite_after ) ]] || usage
scenarios=$(jq -c '.' "$scenarios_file" | tr -d '\r') || usage
budget=$(jq -c '.' "$budget_file" | tr -d '\r') || usage

load_set() {
  local path=$1 dest=$2 id arr sub
  if [[ -f $path ]]; then jq -c '.' "$path" | tr -d '\r' >"$dest"; return; fi
  [[ -d $path ]] || usage
  printf '{}\n' >"$dest"
  for sub in "$path"/*; do
    [[ -d $sub ]] || continue
    id=${sub##*/}
    local files=("$sub"/*.json)
    if [[ -f ${files[0]} ]]; then jq -cs '.' "${files[@]}" | tr -d '\r' >"$work/array"; else printf '[]\n' >"$work/array"; fi
    jq -cn --slurpfile r "$dest" --slurpfile a "$work/array" --arg id "$id" '$r[0] + {($id):$a[0]}' | tr -d '\r' >"$work/next"
    mv "$work/next" "$dest"
  done
}

make_report() {
  local data=$1
  jq -cn --slurpfile input "$data" --argjson scenarios "$scenarios" '
    $input[0] as $data |
    def stats: sort as $v | ($v|length) as $n
      | {values:$v, median:(if $n==0 then null elif $n%2==1 then $v[($n-1)/2]
          else (($v[$n/2-1]+$v[$n/2])/2|floor) end),
         p95:(if $n==0 then null else $v[((95*$n+99)/100|floor)-1] end)};
    def phase($s;$p): ($s.timings[$p] // {}) | if .state=="finished" and (.durationMs|type)=="number" then .durationMs else empty end;
    def value($s;$m):
      if $m=="total" then phase($s;"total")
      elif ["preflight","planning","packagePlanning","implementation","integration","acceptanceVerification","fix","ciWait"] | index($m) then phase($s;$m)
      elif $m=="verifierAttempts" then ($s.timings.acceptanceVerification.attempts // [] | length)
      elif $m=="fixerAttempts" then ($s.timings.fix.attempts // [] | length)
      elif $m=="unnecessaryFullGateRuns" then [0, (($s.metrics.fullGateRuns // 0)-($s.metrics.fullGateFailures // 0)-(if $s.fullGateSource=="local" then 1 else 0 end))] | max
      else ($s.metrics[$m] // 0) end;
    ["total","preflight","planning","packagePlanning","implementation","integration","acceptanceVerification","fix","ciWait","verifierAttempts","fixerAttempts","waitRounds","devServerStarts","fullGateRuns","unnecessaryFullGateRuns","roleFullGateRuns","focusedTestRuns","criteriaPassed"] as $names
    | {schema:1, scenarios:(reduce ($scenarios.scenarios[].id) as $id ({};
        ($data[$id] | map(select(.status=="completed"))) as $runs
        | .[$id]={runs:($runs|length),metrics:(reduce $names[] as $m ({};
          .[$m]=([$runs[] | value(.;$m)] | stats)))}))}
  ' | tr -d '\r'
}

work=$(mktemp -d "${TMPDIR:-/tmp}/workflow-benchmark.XXXXXX")
trap 'rm -rf "$work"' EXIT
load_set "${sets[0]}" "$work/first.json"
ids=$(jq -cn --slurpfile d "$work/first.json" --argjson s "$scenarios" '($d[0]|keys)==([$s.scenarios[].id]|sort)' | tr -d '\r')
[[ $ids == true ]] || error scenario_mismatch 5
if [[ $mode != report ]]; then
  load_set "${sets[1]}" "$work/second.json"
  ids=$(jq -cn --slurpfile d "$work/second.json" --argjson s "$scenarios" '($d[0]|keys)==([$s.scenarios[].id]|sort)' | tr -d '\r')
  [[ $ids == true ]] || error scenario_mismatch 5
fi
before=$(make_report "$work/first.json")
min_runs=$(jq -nr --argjson b "$budget" '$b.minRuns // 3' | tr -d '\r')
few=$(jq -nr --argjson r "$before" --argjson n "$min_runs" '[ $r.scenarios[] | select(.runs<$n) ] | length' | tr -d '\r')
((few==0)) || error too_few_values 3
if [[ $mode == report ]]; then printf '%s\n' "$before"; exit 0; fi
after=$(make_report "$work/second.json")
few=$(jq -nr --argjson r "$after" --argjson n "$min_runs" '[ $r.scenarios[] | select(.runs<$n) ] | length' | tr -d '\r')
((few==0)) || error too_few_values 3

if [[ $mode == compare ]]; then
  suite='null'
  if [[ -n $suite_before ]]; then
    suite=$(jq -cn --slurpfile b "$suite_before" --slurpfile a "$suite_after" '
      def summary($x): {files:($x|length),runs:([$x[].runs]|add//0),failedRuns:([$x[].failedRuns]|add//0)};
      {before:summary($b[0]),after:summary($a[0])}' | tr -d '\r')
  fi
  jq -cn --argjson b "$before" --argjson a "$after" --argjson s "$scenarios" --argjson budget "$budget" --argjson suite "$suite" '
    def delta($x;$y): {deltaMs:(if $x==null or $y==null then null else $y-$x end),
      deltaPct:(if $x==null or $y==null or $x==0 then null else ((($y-$x)*1000/$x|round)/10) end)};
    def comparisons($id): reduce ($b.scenarios[$id].metrics|keys[]) as $m ({};
      .[$m]={median:delta($b.scenarios[$id].metrics[$m].median;$a.scenarios[$id].metrics[$m].median),
             p95:delta($b.scenarios[$id].metrics[$m].p95;$a.scenarios[$id].metrics[$m].p95)});
    ([ $s.scenarios[] | select(.fixLoop) | .id ]) as $fix
    | ([ $fix[] | $b.scenarios[.].metrics.total.median ]|add//0) as $fb
    | ([ $fix[] | $a.scenarios[.].metrics.total.median ]|add//0) as $fa
    | (delta($fb;$fa).deltaPct) as $fix_pct
    | {schema:1,scenarios:(reduce ($s.scenarios[].id) as $id ({};.[$id]=comparisons($id))),
       checks:{fixLoop:{deltaPct:$fix_pct,met:($fix_pct!=null and $fix_pct <= -$budget.fixLoopTargetPct),
          dominantPhase:(if $fix_pct!=null and $fix_pct <= -$budget.fixLoopTargetPct then null else
            (["preflight","planning","packagePlanning","implementation","integration","acceptanceVerification","fix","ciWait"]
             | map(. as $phase | {phase:$phase,value:([ $fix[] | $a.scenarios[.].metrics[$phase].median // 0 ]|add//0)})
             | sort_by(-.value,.phase)[0].phase) end)},
        fullGateMinimum:all($s.scenarios[].id; $a.scenarios[.].metrics.unnecessaryFullGateRuns.p95==0),
        roleFullGateZero:all($s.scenarios[].id; $a.scenarios[.].metrics.roleFullGateRuns.p95==0),
        noDevServerNonUi:all($s.scenarios[] | select(.browser==false) | .id; $a.scenarios[.].metrics.devServerStarts.p95==0),
        noFewerChecks:(all($s.scenarios[].id; $a.scenarios[.].metrics.criteriaPassed.median >= $b.scenarios[.].metrics.criteriaPassed.median)
          and ($suite==null or ($suite.after.files >= $suite.before.files and $suite.after.runs >= $suite.before.runs and $suite.after.failedRuns==0)))}}
      + (if $suite==null then {} else {suite:$suite} end)
  ' | tr -d '\r'
  exit 0
fi

verdict=$(jq -cn --argjson b "$before" --argjson a "$after" --argjson budget "$budget" --argjson scenarios "$scenarios" '
  def pct($old;$new): if $old==0 then (if $new>0 then 100 else null end) else ((($new-$old)*1000/$old|round)/10) end;
  [($b.scenarios|keys[]) as $id | ($b.scenarios[$id].metrics|keys[]) as $m
    | (if ($m=="total" or $m=="preflight" or $m=="planning" or $m=="packagePlanning" or $m=="implementation" or $m=="integration" or $m=="acceptanceVerification" or $m=="fix" or $m=="ciWait") then ["median","p95"] else ["median","p95"] end)[] as $kind
    | $b.scenarios[$id].metrics[$m][$kind] as $old | $a.scenarios[$id].metrics[$m][$kind] as $new
    | select($old!=null and $new!=null)
    | ($new-$old) as $d | pct($old;$new) as $p
    | (if $m=="roleFullGateRuns" then $budget.counts.roleFullGateRuns
       elif $m=="unnecessaryFullGateRuns" then $budget.counts.unnecessaryFullGateRuns
       elif $m=="devServerStarts" and ([$scenarios.scenarios[]|select(.id==$id)][0].browser==false) then $budget.counts.devServerStartsNonUi
       else null end) as $cap
    | ($cap // $budget.metrics[$m][$kind] // (if $kind=="median" then $budget.medianPct else $budget.p95Pct end)) as $limit
    | select($d>0 and $p!=null and (if $cap!=null then $new>$cap else $p>$limit end) and (if $m=="total" or $m=="preflight" or $m=="planning" or $m=="packagePlanning" or $m=="implementation" or $m=="integration" or $m=="acceptanceVerification" or $m=="fix" or $m=="ciWait" then $d >= $budget.minDeltaMs else true end))
    | "WARN \($id) \($m) \($kind) +\($p)% (+\($d) ms) > budget \($limit)%"
  ] as $warnings | {trend:(if $warnings|length>0 then "regression" else "ok" end),warnings:$warnings}
' | tr -d '\r')
jq -r '.warnings[]' <<<"$verdict" >&2
printf '%s\n' "$verdict"
if [[ $strict == true && $(jq -r '.trend' <<<"$verdict" | tr -d '\r') == regression ]]; then exit 4; fi
