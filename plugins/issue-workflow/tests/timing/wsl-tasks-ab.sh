#!/usr/bin/env bash
# Compare fixed verify-tasks selections on the native and WSL task platforms.
set -euo pipefail
usage() { echo 'usage: wsl-tasks-ab.sh run --tasks FILE --out DIR [--runs N>=3] [--jobs N] | drift --tasks FILE --out DIR' >&2; exit 64; }
(( $# >= 1 )) || usage
action=$1; shift
[[ $action == run || $action == drift ]] || usage
tasks= out= runs=3 jobs=4
while (($#)); do
  case $1 in
    --tasks) (($# >= 2)) || usage; tasks=$2; shift 2 ;;
    --out) (($# >= 2)) || usage; out=$2; shift 2 ;;
    --runs) (($# >= 2)) || usage; runs=$2; shift 2 ;;
    --jobs) (($# >= 2)) || usage; jobs=$2; shift 2 ;;
    *) usage ;;
  esac
done
[[ -f $tasks && -n $out && $runs =~ ^[1-9][0-9]*$ && $jobs =~ ^[1-9][0-9]*$ ]] || usage
(( runs >= 3 )) || usage
command -v jq >/dev/null || { echo 'jq required' >&2; exit 69; }
repo=$(git rev-parse --show-toplevel)
runner="$repo/plugins/issue-workflow/scripts/verify-tasks.sh"
[[ -f $runner ]] || { echo 'verify-tasks.sh missing' >&2; exit 69; }
resolved_pwd() { pwd -W 2>/dev/null || pwd; }
tasks=$(cd "$(dirname "$tasks")" && resolved_pwd)/$(basename "$tasks")
mkdir -p "$out"
out=$(cd "$out" && resolved_pwd)
head=$(git rev-parse HEAD)
tree() {
  local index temp
  index=$(git rev-parse --git-path index)
  temp=$(mktemp)
  if [[ -f $index ]]; then cp "$index" "$temp"; else GIT_INDEX_FILE="$temp" git read-tree HEAD; fi
  git ls-files -co --exclude-standard -z | GIT_INDEX_FILE="$temp" git update-index -z --add --remove --stdin >/dev/null
  GIT_INDEX_FILE="$temp" git write-tree
  rm -f "$temp" "$temp.lock"
}
initial_tree=$(tree)
check_tree() { [[ $(git rev-parse HEAD) == "$head" && $(tree) == "$initial_tree" ]] || { echo 'wsl-tasks-ab: source tree changed between runs' >&2; exit 5; }; }
cd "$repo"
if [[ $action == drift ]]; then
  # The negative case is deliberately restricted to disposable fixture repositories.
  [[ ${WSL_TASKS_AB_DRIFT_FIXTURE:-} == 1 ]] || { echo 'drift requires WSL_TASKS_AB_DRIFT_FIXTURE=1 on a disposable repo' >&2; exit 64; }
  tracked=$(git ls-files '*.sh' | sed -n 1p)
  [[ -n $tracked ]] || { echo 'drift needs a tracked shell file' >&2; exit 64; }
  backup=$(mktemp); cp "$tracked" "$backup"
  restore() { cp "$backup" "$tracked"; rm -f "$backup"; }
  trap restore EXIT
  CLAUDE_ISSUE_VERIFY_TASK_PLATFORM=require-wsl CLAUDE_ISSUE_RUNNER_EVENTS=on bash "$runner" run --tasks "$tasks" --out-dir "$out/drift" --jobs "$jobs" >"$out/drift.log" 2>&1 &
  pid=$!
  started=false
  for ((i=0;i<200;i++)); do
    if grep -Rq '"event":"START"' "$out/drift/events" 2>/dev/null; then started=true; break; fi
    sleep 0.05
  done
  [[ $started == true ]] || { wait "$pid" || true; echo 'drift task never started' >&2; exit 3; }
  printf '\n# drift probe\n' >>"$tracked"
  wait "$pid" || true
  if grep -Rq '^Reason: wsl_snapshot_drift$' "$out/drift/tasks" 2>/dev/null; then result='BLOCKED wsl_snapshot_drift'; else result='MISSING drift evidence'; fi
  jq -n --arg result "$result" '{drift_case:$result}' >"$out/wsl-tasks-ab.json"
  printf 'DRIFT_CASE: %s\n' "$result" >"$out/wsl-tasks-ab.md"
  [[ $result == 'BLOCKED wsl_snapshot_drift' ]]
  exit $?
fi
: >"$out/runs.jsonl"
for ((n=1;n<=runs;n++)); do
  for side in native require-wsl; do
    check_tree
    dir="$out/$side-$n"
    rc=0
    CLAUDE_ISSUE_VERIFY_TASK_PLATFORM="$side" CLAUDE_ISSUE_RUNNER_EVENTS=on \
      bash "$runner" run --tasks "$tasks" --out-dir "$dir" --jobs "$jobs" >"$dir.log" 2>&1 || rc=$?
    [[ -f $dir/timing.json && -f $dir/aggregate.md ]] || { echo "wsl-tasks-ab: incomplete $side run $n" >&2; exit 3; }
    verdict=$(sed -n 's/^TASKS_VERDICT: //p' "$dir/aggregate.md")
    jq -cn --arg side "$side" --argjson n "$n" --argjson exit "$rc" --arg verdict "$verdict" \
      --slurpfile timing "$dir/timing.json" --rawfile aggregate "$dir/aggregate.md" '
      {side:$side,run:$n,exit:$exit,verdict:$verdict,
       total_wall_ms:$timing[0].total_wall_ms,
       critical_path_ms:($timing[0].serial_ms + $timing[0].parallel_span_ms),
       tasks:($timing[0].tasks | map({id,status,platform,active_ms}) ),
       results:($aggregate | split("\n") | map(select(startswith("| ") and (contains(" | PASS |") or contains(" | FAIL |") or contains(" | BLOCKED |")))) | map(split(" | ") | {key:(.[0] | ltrimstr("| ")),value:.[1]}) | from_entries)}' >>"$out/runs.jsonl"
    check_tree
  done
done
jq -s --arg head "$head" --arg tree "$initial_tree" --arg tasks "$tasks" --argjson runs "$runs" --argjson jobs "$jobs" '
  def median($a): ($a|sort) as $s | if ($s|length)==0 then null else (($s[(($s|length)-1)/2|floor]+$s[($s|length)/2|floor])/2) end;
  def p95($a): ($a|sort) as $s | if ($s|length)==0 then null else $s[(($s|length)*0.95|ceil)-1] end;
  . as $all | ($all|map(select(.side=="native"))) as $native | ($all|map(select(.side=="require-wsl"))) as $wsl |
  {head:$head,tree:$tree,tasks_file:$tasks,runs_per_side:$runs,jobs:$jobs,
   native:{total_wall_ms:($native|map(.total_wall_ms)),median_ms:median($native|map(.total_wall_ms)),p95_ms:p95($native|map(.total_wall_ms)),critical_path_ms:median($native|map(.critical_path_ms))},
   wsl:{total_wall_ms:($wsl|map(.total_wall_ms)),median_ms:median($wsl|map(.total_wall_ms)),p95_ms:p95($wsl|map(.total_wall_ms)),critical_path_ms:median($wsl|map(.critical_path_ms))},
   equality:[$native[] as $a | $wsl[] | select(.run==$a.run) | {run:.run,verdict_equal:(.verdict==$a.verdict),results_equal:(.results==$a.results),native:$a.results,wsl:.results}],
   per_task_equality:[$native[0].results | to_entries[] as $r | {id:$r.key,native:$r.value,wsl:$wsl[0].results[$r.key],equal:($r.value==$wsl[0].results[$r.key])}],
   per_task:[$wsl[0].tasks[] as $t | {id:$t.id,
     native:{platform:([$native[0].tasks[]|select(.id==$t.id)|.platform][0]),active_ms_median:median([$native[].tasks[] | select(.id==$t.id) | .active_ms | select(.!=null)])},
     wsl:{platform:$t.platform,active_ms_median:median([$wsl[].tasks[] | select(.id==$t.id) | .active_ms | select(.!=null)])}}],
   windows_only_in_wsl:([$wsl[0].tasks[] | select(.platform=="wsl" and (.id|test("browser-smoke|herdr-smoke|wsl-gate")))]|length)}' "$out/runs.jsonl" >"$out/wsl-tasks-ab.json"
jq -r '"RUNS_PER_SIDE: \(.runs_per_side)\nNATIVE_MEDIAN_MS: \(.native.median_ms)\nWSL_MEDIAN_MS: \(.wsl.median_ms)\nNATIVE_P95_MS: \(.native.p95_ms)\nWSL_P95_MS: \(.wsl.p95_ms)\nCRITICAL_PATH_BEFORE_MS: \(.native.critical_path_ms)\nCRITICAL_PATH_AFTER_MS: \(.wsl.critical_path_ms)\nEQUAL: \(if all(.equality[]; .verdict_equal and .results_equal) then "yes" else "no" end)\nMISMATCH: \([.equality[] | select(.verdict_equal==false or .results_equal==false)]|length)\nWINDOWS_ONLY_IN_WSL: \(.windows_only_in_wsl)"' "$out/wsl-tasks-ab.json" >"$out/wsl-tasks-ab.md"
jq -r '"\n| Task | Native | WSL | Equal | Native active median ms | WSL active median ms | WSL platform |\n|---|---|---|---|---:|---:|---|", (.per_task[] as $t | .per_task_equality[] | select(.id==$t.id) | "| \(.id) | \(.native) | \(.wsl) | \(.equal) | \($t.native.active_ms_median) | \($t.wsl.active_ms_median) | \($t.wsl.platform) |")' "$out/wsl-tasks-ab.json" >>"$out/wsl-tasks-ab.md"
