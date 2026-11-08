#!/usr/bin/env bash
# Compare recorded workflow summaries without running a workflow.
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
scenarios_file="$script_dir/../fixtures/benchmark/scenarios.json"
budget_file="$script_dir/../../timing/benchmark-budget.json"
command -v jq >/dev/null 2>&1 || { echo 'jq is required' >&2; exit 64; }
usage() { echo 'usage: workflow-benchmark.sh report|compare|trend <set> [<set>] [--scenarios file] [--budget file] [--suite before after] [--strict]; attach <run.json|-> [--timing file] [--spawn-profile file --spawn-file test-path] [--wait-mode event|polling] [--config fingerprint] [--head sha]' >&2; exit 64; }
error() { jq -cn --arg error "$1" '{error:$error}' | tr -d '\r'; exit "$2"; }
[[ $# -gt 0 ]] || usage
mode=$1; shift
case $mode in report|compare|trend|attach) ;; *) usage ;; esac
sets=()
suite_before= suite_after= strict=false
timing_file= spawn_profile= spawn_file= wait_mode= config= head=
while (($#)); do
  case $1 in
    --scenarios) [[ $# -ge 2 && $mode != attach ]] || usage; scenarios_file=$2; shift 2 ;;
    --budget) [[ $# -ge 2 && ( $mode == compare || $mode == trend ) ]] || usage; budget_file=$2; shift 2 ;;
    --suite) [[ $# -ge 3 && $mode == compare ]] || usage; suite_before=$2; suite_after=$3; shift 3 ;;
    --strict) [[ $mode == trend ]] || usage; strict=true; shift ;;
    --timing) [[ $# -ge 2 && $mode == attach ]] || usage; timing_file=$2; shift 2 ;;
    --spawn-profile) [[ $# -ge 2 && $mode == attach ]] || usage; spawn_profile=$2; shift 2 ;;
    --spawn-file) [[ $# -ge 2 && $mode == attach ]] || usage; spawn_file=$2; shift 2 ;;
    --wait-mode) [[ $# -ge 2 && $mode == attach && ( $2 == event || $2 == polling ) ]] || usage; wait_mode=$2; shift 2 ;;
    --config) [[ $# -ge 2 && $mode == attach ]] || usage; config=$2; shift 2 ;;
    --head) [[ $# -ge 2 && $mode == attach && $2 =~ ^[[:xdigit:]]{40}$ ]] || usage; head=$2; shift 2 ;;
    -) [[ $mode == attach ]] || usage; sets+=("$1"); shift ;;
    -*) usage ;;
    *) sets+=("$1"); shift ;;
  esac
done
if [[ $mode == report || $mode == attach ]]; then ((${#sets[@]} == 1)) || usage; else ((${#sets[@]} == 2)) || usage; fi
if [[ $mode == attach ]]; then
  [[ -z $spawn_profile && -z $spawn_file || -n $spawn_profile && -n $spawn_file ]] || usage
  [[ ${sets[0]} == - || -r ${sets[0]} ]] || usage
  [[ -z $timing_file || -r $timing_file ]] || usage
  [[ -z $spawn_profile || -r $spawn_profile ]] || usage
  base='{"status":"completed"}'
  if [[ ${sets[0]} != - ]]; then base=$(jq -c 'if type=="object" then . else error("run must be an object") end' "${sets[0]}" | tr -d '\r') || usage; fi
  timing=null
  if [[ -n $timing_file ]]; then timing=$(jq -c '.' "$timing_file" | tr -d '\r') || usage; fi
  spawn=null
  if [[ -n $spawn_profile ]]; then
    spawn=$(jq -cn --slurpfile p "$spawn_profile" --arg file "$spawn_file" '
      def med: sort as $v | ($v|length) as $n | if $n==0 then null elif $n%2==1 then $v[($n-1)/2] else (($v[$n/2-1]+$v[$n/2])/2|floor) end;
      $p[0] as $p | {userMs:([$p.runs[]? | select(.file==$file and .variant=="baseline") | .userMs | select(type=="number")] | med),
        sysMs:([$p.runs[]? | select(.file==$file and .variant=="baseline") | .sysMs | select(type=="number")] | med),
        childProcesses:([$p.exeClasses[]? | select(.file==$file) | .count | select(type=="number")] | if length==0 then null else add end),
        profilerOverheadPct:([$p.instrumentation[]? | select(.file==$file) | .deltaPct | select(type=="number")][0] // null)}' | tr -d '\r') || usage
  fi
  jq -cn --argjson run "$base" --argjson timing "$timing" --argjson spawn "$spawn" \
    --arg wait "$wait_mode" --arg config "$config" --arg head "$head" '
    $run + {verifier:{schema:"iw.verifier-bench",version:1,timing:$timing,spawn:$spawn,
      waitMode:(if $wait=="" then null else $wait end),head:(if $head=="" then null else $head end),
      configFingerprint:(if $config=="" then null else $config end)}}' | tr -d '\r'
  exit 0
fi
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
    def union_ms: map(select(.[0]|type=="number") | select(.[1]|type=="number") | select(.[1] >= .[0]))
      | sort_by(.[0],.[1]) | reduce .[] as $span ({end:null,total:0};
          if .end==null then {end:$span[1],total:(.total+$span[1]-$span[0])}
          elif $span[1] <= .end then .
          elif $span[0] < .end then {end:$span[1],total:(.total+$span[1]-.end)}
          else {end:$span[1],total:(.total+$span[1]-$span[0])} end) | .total;
    def num($x): if ($x|type)=="number" then $x else "unavailable" end;
    def vrun($r):
      ($r.verifier.timing // null) as $t | ($r.verifier.spawn // null) as $sp
      | (if $t==null then "unavailable"
         elif $t.run_end_ms==null or $t.status=="MISSING_END" or
           (($t.missing // [])|length)>0 or (($t.aborted // [])|length)>0 or
           (($t.not_started // [])|length)>0 or ($t.invalid_lines // 0)>0 then "incomplete"
         else "complete" end) as $status
      | ($t.tasks // []) as $tasks
      | ([ $tasks[] | select((.end_ms|type)=="number") ] | sort_by(-.end_ms,.id) | .[0] // null) as $critical
      | {status:$status,pass:($t.pass == true),
         metrics:{wallMs:num($t.total_wall_ms),
           queueWaitMs:(if [$tasks[] | select((.queued_ms|type)=="number" and (.start_ms|type)=="number")] | length > 0
             then num([$tasks[] | [.queued_ms,.start_ms]] | union_ms) else "unavailable" end),
           workerBusyMs:(if [$tasks[] | select((.start_ms|type)=="number" and (.end_ms|type)=="number")] | length > 0
             then num(([[$tasks[] | [.start_ms,.end_ms]] | union_ms, $t.total_wall_ms] | if (.[1]|type)=="number" then min else .[0] end)) else "unavailable" end),
           reportTailMs:(if ($t.report_end_ms|type)=="number" and ($t.run_end_ms|type)=="number" then $t.report_end_ms-$t.run_end_ms else "unavailable" end),
           criticalPathMs:(if $critical!=null and ($t.run_start_ms|type)=="number" then $critical.end_ms-$t.run_start_ms else "unavailable" end),
           cpuMs:(if ($sp.userMs|type)=="number" and ($sp.sysMs|type)=="number" then $sp.userMs+$sp.sysMs else "unavailable" end),
           childProcesses:num($sp.childProcesses),profilerOverheadPct:num($sp.profilerOverheadPct)},
         criticalTest:($critical.id // "unavailable"),waitMode:($r.verifier.waitMode // "unavailable"),
         head:($r.verifier.head // "unavailable"),config:($r.verifier.configFingerprint // "unavailable"),
         testList:([$tasks[] | .id | select(type=="string")] | sort)};
    def vstats($runs;$name): [$runs[] | .metrics[$name] | select(type=="number")] as $v
      | if ($v|length)==0 then "unavailable" else ($v|stats) as $s
        | $s + {min:$s.values[0],max:$s.values[-1],spread:($s.values[-1]-$s.values[0]),
                available:($v|length),missing:(($runs|length)-($v|length))} end;
    def verifier($runs):
      [$runs[] | vrun(.)] as $vr | [$vr[] | select(.status=="complete")] as $complete
      | ["wallMs","queueWaitMs","workerBusyMs","reportTailMs","criticalPathMs","cpuMs","childProcesses","profilerOverheadPct"] as $vnames
      | {schema:"iw.verifier-bench",version:1,runs:($vr|length),completeRuns:($complete|length),
         incompleteRuns:([$vr[] | select(.status=="incomplete")]|length),
         unavailableRuns:([$vr[] | select(.status=="unavailable")]|length),
         status:(if ($vr|length)==0 or ([$vr[] | select(.status=="unavailable")]|length)==($vr|length) then "unavailable"
           elif any($vr[]; .status=="incomplete") then "incomplete"
           elif any($vr[]; .status=="unavailable") then "unavailable" else "complete" end),
         result:(if ($vr|length)==0 or ([$vr[] | select(.status=="unavailable")]|length)==($vr|length) then "unavailable"
           elif any($vr[]; .status=="incomplete") then "incomplete"
           elif any($vr[]; .status=="unavailable") then "unavailable"
           elif all($vr[]; .pass) then "PASS" else "FAIL" end),
         metrics:(reduce $vnames[] as $name ({}; .[$name]=vstats($complete;$name))),
         criticalTests:([$complete[].criticalTest | select(.!="unavailable")]|unique),
         waitModes:([$complete[].waitMode | select(.!="unavailable")]|unique | if length==0 then ["unavailable"] else . end),
         fingerprints:{heads:([$complete[].head | select(.!="unavailable")]|unique),
           configs:([$complete[].config | select(.!="unavailable")]|unique),
           testLists:([$complete[].testList]|unique)}};
    ["total","preflight","planning","packagePlanning","implementation","integration","acceptanceVerification","fix","ciWait","verifierAttempts","fixerAttempts","waitRounds","devServerStarts","fullGateRuns","unnecessaryFullGateRuns","roleFullGateRuns","focusedTestRuns","criteriaPassed"] as $names
    | {schema:1, scenarios:(reduce ($scenarios.scenarios[].id) as $id ({};
        ($data[$id] | map(select(.status=="completed"))) as $runs
        | .[$id]={runs:($runs|length),metrics:(reduce $names[] as $m ({};
          .[$m]=([$runs[] | value(.;$m)] | stats))),verifier:verifier($runs)}))}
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
printf '%s\n' "$before" >"$work/before.json"
min_runs=$(jq -nr --argjson b "$budget" '$b.minRuns // 3' | tr -d '\r')
few=$(jq -nr --slurpfile r "$work/before.json" --argjson n "$min_runs" '[ $r[0].scenarios[] | select(.runs<$n) ] | length' | tr -d '\r')
((few==0)) || error too_few_values 3
if [[ $mode == report ]]; then printf '%s\n' "$before"; exit 0; fi
after=$(make_report "$work/second.json")
printf '%s\n' "$after" >"$work/after.json"
few=$(jq -nr --slurpfile r "$work/after.json" --argjson n "$min_runs" '[ $r[0].scenarios[] | select(.runs<$n) ] | length' | tr -d '\r')
((few==0)) || error too_few_values 3

if [[ $mode == compare ]]; then
  suite='null'
  if [[ -n $suite_before ]]; then
    suite=$(jq -cn --slurpfile b "$suite_before" --slurpfile a "$suite_after" '
      def summary($x): {files:($x|length),runs:([$x[].runs]|add//0),failedRuns:([$x[].failedRuns]|add//0)};
      {before:summary($b[0]),after:summary($a[0])}' | tr -d '\r')
  fi
  jq -cn --slurpfile rb "$work/before.json" --slurpfile ra "$work/after.json" --argjson s "$scenarios" --argjson budget "$budget" --argjson suite "$suite" '
    $rb[0] as $b | $ra[0] as $a |
    def delta($x;$y): {deltaMs:(if $x==null or $y==null then null else $y-$x end),
      deltaPct:(if $x==null or $y==null or $x==0 then null else ((($y-$x)*1000/$x|round)/10) end)};
    def comparisons($id): reduce ($b.scenarios[$id].metrics|keys[]) as $m ({};
      .[$m]={median:delta($b.scenarios[$id].metrics[$m].median;$a.scenarios[$id].metrics[$m].median),
             p95:delta($b.scenarios[$id].metrics[$m].p95;$a.scenarios[$id].metrics[$m].p95)});
    def vmetric($side;$id;$m;$kind): $side.scenarios[$id].verifier.metrics[$m]
      | if type=="object" then .[$kind] else null end;
    def vcomparisons($id): reduce ($b.scenarios[$id].verifier.metrics|keys[]) as $m ({};
      .[$m]={median:delta(vmetric($b;$id;$m;"median");vmetric($a;$id;$m;"median")),
             p95:delta(vmetric($b;$id;$m;"p95");vmetric($a;$id;$m;"p95"))});
    def available_pair($id): $b.scenarios[$id].verifier.completeRuns>0 and $a.scenarios[$id].verifier.completeRuns>0;
    def scenario_check($id;$field): if available_pair($id) then
      $b.scenarios[$id].verifier[$field]==$a.scenarios[$id].verifier[$field] else "unavailable" end;
    def test_list_check($id): if available_pair($id) then
      $b.scenarios[$id].verifier.fingerprints.testLists==$a.scenarios[$id].verifier.fingerprints.testLists
      else "unavailable" end;
    def pair_check($field): reduce ($s.scenarios[].id) as $id (true;
      if .=="unavailable" then .
      elif available_pair($id) then . and ($b.scenarios[$id].verifier[$field]==$a.scenarios[$id].verifier[$field])
      else "unavailable" end);
    ([ $s.scenarios[] | select(.fixLoop) | .id ]) as $fix
    | ([ $fix[] | $b.scenarios[.].metrics.total.median ]|add//0) as $fb
    | ([ $fix[] | $a.scenarios[.].metrics.total.median ]|add//0) as $fa
    | (delta($fb;$fa).deltaPct) as $fix_pct
    | {schema:1,scenarios:(reduce ($s.scenarios[].id) as $id ({};
        .[$id]=(comparisons($id) + {verifier:vcomparisons($id),
          fingerprints:{before:$b.scenarios[$id].verifier.fingerprints,after:$a.scenarios[$id].verifier.fingerprints},
          checks:{sameTestList:test_list_check($id),sameVerifierResult:scenario_check($id;"result")}}))),
       checks:{fixLoop:{deltaPct:$fix_pct,met:($fix_pct!=null and $fix_pct <= -$budget.fixLoopTargetPct),
          dominantPhase:(if $fix_pct!=null and $fix_pct <= -$budget.fixLoopTargetPct then null else
            (["preflight","planning","packagePlanning","implementation","integration","acceptanceVerification","fix","ciWait"]
             | map(. as $phase | {phase:$phase,value:([ $fix[] | $a.scenarios[.].metrics[$phase].median // 0 ]|add//0)})
             | sort_by(-.value,.phase)[0].phase) end)},
        fullGateMinimum:all($s.scenarios[].id; $a.scenarios[.].metrics.unnecessaryFullGateRuns.p95==0),
        roleFullGateZero:all($s.scenarios[].id; $a.scenarios[.].metrics.roleFullGateRuns.p95==0),
        noDevServerNonUi:all($s.scenarios[] | select(.browser==false) | .id; $a.scenarios[.].metrics.devServerStarts.p95==0),
        noFewerChecks:(all($s.scenarios[].id; $a.scenarios[.].metrics.criteriaPassed.median >= $b.scenarios[.].metrics.criteriaPassed.median)
          and ($suite==null or ($suite.after.files >= $suite.before.files and $suite.after.runs >= $suite.before.runs and $suite.after.failedRuns==0))),
        sameTestList:(reduce ($s.scenarios[].id) as $id (true;
          if .=="unavailable" then . elif available_pair($id) then . and
            ($b.scenarios[$id].verifier.fingerprints.testLists==$a.scenarios[$id].verifier.fingerprints.testLists)
          else "unavailable" end)),sameVerifierResult:pair_check("result")}}
      + (if $suite==null then {} else {suite:$suite} end)
  ' | tr -d '\r'
  exit 0
fi

verdict=$(jq -cn --slurpfile rb "$work/before.json" --slurpfile ra "$work/after.json" --argjson budget "$budget" --argjson scenarios "$scenarios" '
  $rb[0] as $b | $ra[0] as $a |
  def pct($old;$new): if $old==0 then (if $new>0 then 100 else null end) else ((($new-$old)*1000/$old|round)/10) end;
  def vvalue($side;$id;$m;$kind): $side.scenarios[$id].verifier.metrics[$m]
    | if type=="object" then .[$kind] else null end;
  ($budget.verifier // {decision:"warn",medianPct:25,p95Pct:50,minDeltaMs:5000,childProcessesMin:10}) as $vb |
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
  ] as $legacy |
  [($b.scenarios|keys[]) as $id | ($b.scenarios[$id].verifier.metrics|keys[]) as $m
    | ["median","p95"][] as $kind
    | vvalue($b;$id;$m;$kind) as $old | vvalue($a;$id;$m;$kind) as $new
    | select($old!=null and $new!=null)
    | ($new-$old) as $d | pct($old;$new) as $p
    | (if $kind=="median" then $vb.medianPct else $vb.p95Pct end) as $limit
    | select($d>0 and $p!=null and $p>$limit
        and (if ($m|endswith("Ms")) then $d >= $vb.minDeltaMs
          elif $m=="childProcesses" then $d >= $vb.childProcessesMin else true end))
    | "WARN \($id) verifier.\($m) \($kind) +\($p)% (+\($d)\(if ($m|endswith("Ms")) then " ms" else "" end)) > budget \($limit)%"
  ] as $vwarnings |
  [($b.scenarios|keys[]) as $id | ($b.scenarios[$id].verifier.metrics|keys[]) as $m
    | select($b.scenarios[$id].verifier.metrics[$m]=="unavailable" or $a.scenarios[$id].verifier.metrics[$m]=="unavailable")
    | "\($id) verifier.\($m)"] as $unavailable
  | {trend:(if ($legacy|length)+($vwarnings|length)>0 then "regression" else "ok" end),
     warnings:($legacy+$vwarnings),verifierDecision:$vb.decision,unavailable:$unavailable}
' | tr -d '\r')
jq -r '.warnings[]' <<<"$verdict" | tr -d '\r' >&2
printf '%s\n' "$verdict"
if [[ $strict == true && $(jq -r '([.warnings[] | select(test("^WARN [^ ]+ verifier\\."))] | length > 0) as $v |
  ([.warnings[] | select(test("^WARN [^ ]+ verifier\\.") | not)] | length > 0) or (.verifierDecision=="pilot" and $v)' <<<"$verdict" | tr -d '\r') == true ]]; then exit 4; fi
