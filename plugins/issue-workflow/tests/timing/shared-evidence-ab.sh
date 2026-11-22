#!/usr/bin/env bash
# Alternating A/B measurement of shared AC verification evidence.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
repo_root="$(cd "$plugin_root/../.." && pwd)"
usage() { printf 'usage: %s [--runs N] [--command CMD] [--jobs N] [--keep-dir DIR] --out JSON\n' "$(basename "$0")" >&2; exit 64; }

runs=3 jobs=4 command='bash plugins/issue-workflow/tests/test-work-packages-rebuild.sh' json_out='' keep_dir=''
while (( $# )); do
  case "$1" in
    --runs) (( $# >= 2 )) && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage; runs="$2"; shift 2 ;;
    --jobs) (( $# >= 2 )) && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage; jobs="$2"; shift 2 ;;
    --command) (( $# >= 2 )) && [[ -n $2 && $2 != *'|'* ]] || usage; command="$2"; shift 2 ;;
    --out) (( $# >= 2 )) && [[ -n $2 ]] || usage; json_out="$2"; shift 2 ;;
    --keep-dir) (( $# >= 2 )) && [[ -n $2 ]] || usage; keep_dir="$2"; shift 2 ;;
    *) usage ;;
  esac
done
runs="$((10#$runs))"; jobs="$((10#$jobs))"
(( runs >= 3 && jobs >= 1 )) && [[ -n $json_out ]] || usage
json_out="$(cd "$(dirname "$json_out")" && pwd)/$(basename "$json_out")"
snapshot_head="$(git -C "$repo_root" rev-parse HEAD)"
snapshot_dirty=false
[[ -z $(git -C "$repo_root" status --porcelain) ]] || snapshot_dirty=true
if [[ -n $keep_dir ]]; then
  mkdir -p "$keep_dir"
  keep_dir="$(cd "$keep_dir" && pwd)"
fi
cd "$repo_root"
host="$(hostname)"

base="${TMPDIR:-${TEMP:-/tmp}}"
if [[ $base == *\\* || $base == [A-Za-z]:* ]] && command -v cygpath >/dev/null 2>&1; then
  base="$(cygpath -u "$base")"
fi
work="$(mktemp -d "${base%/}/shared-evidence-ab.XXXXXX")"
trap 'rm -rf -- "${work:?}"' EXIT
{
  printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n|---|---|---|---|---|---|\n'
  for id in 1 2 3 4; do
    printf '| AC-%s | AC-%s | command | %s | - | no |\n' "$id" "$id" "$command"
  done
} >"$work/tasks.md"
: >"$work/off.jsonl"; : >"$work/on.jsonl"
diagnose_run() {
  printf 'shared-evidence-ab: incomplete %s run %s (exit=%s): %s\n' "$side" "$pair" "$rc" "$1" >&2
  tail -n 10 "$work/$side-$pair.err.log" | sed 's/^/shared-evidence-ab: stderr: /' >&2
  tail -n 10 "$work/$side-$pair.log" | sed 's/^/shared-evidence-ab: stdout: /' >&2
}
parity=ok; complete=true
for (( pair=1; pair<=runs; pair++ )); do
  for side in off on; do
    out_dir="$work/$side-$pair"
    mkdir -p "$work/tmp-$side-$pair"
    start_ms="$(date +%s%3N)"
    rc=0
    TMPDIR="$work/tmp-$side-$pair" CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE="$side" \
      CLAUDE_ISSUE_VERIFY_TASK_PARALLEL=on CLAUDE_ISSUE_VERIFY_TASK_JOBS="$jobs" \
      bash "$plugin_root/scripts/verify-tasks.sh" run --tasks "$work/tasks.md" \
        --out-dir "$out_dir" --jobs "$jobs" >"$work/$side-$pair.log" \
        2>"$work/$side-$pair.err.log" </dev/null || rc=$?
    wall_ms="$(($(date +%s%3N) - start_ms))"
    if [[ -n $keep_dir ]]; then
      keep_run="$keep_dir/$side-$pair"
      mkdir -p "$keep_run"
      if [[ -d $out_dir ]]; then
        mkdir -p "$keep_run/out_dir"
        cp -a "$out_dir/." "$keep_run/out_dir/"
      fi
      cp "$work/$side-$pair.log" "$work/$side-$pair.err.log" "$keep_run/"
    fi
    verdict=''
    if [[ -f $out_dir/aggregate.md ]]; then
      verdict="$(awk '{sub(/\r$/, ""); if ($0 ~ /^[[:space:]]*TASKS_VERDICT:/) {sub(/^[[:space:]]*TASKS_VERDICT:[[:space:]]*/, ""); print; exit}}' "$out_dir/aggregate.md")"
    fi
    if [[ -z $verdict || ! -d $out_dir/tasks ]]; then
      complete=false; parity=drift
      run_issue=''
      if [[ ! -f $out_dir/aggregate.md ]]; then run_issue='missing aggregate.md'
      elif [[ -z $verdict ]]; then run_issue='missing TASKS_VERDICT'; fi
      if [[ ! -d $out_dir/tasks ]]; then run_issue="${run_issue:+$run_issue, }missing tasks dir"; fi
      diagnose_run "$run_issue"
      continue
    fi
    task_sum=0; executions=0; results='{}'
    run_issue=''
    for id in 1 2 3 4; do
      file="$out_dir/tasks/AC-$id.md"
      if [[ ! -f $file ]]; then complete=false; parity=drift; run_issue="${run_issue:+$run_issue, }missing AC-$id.md"; continue; fi
      ms="$(awk -F'|' 'NR==3 {gsub(/[[:space:]]/, "", $7); print $7}' "$file")"
      result="$(awk -F'|' 'NR==3 {gsub(/[[:space:]]/, "", $8); print $8}' "$file")"
      if [[ ! $ms =~ ^[0-9]+$ || ! $result =~ ^(PASS|FAIL|BLOCKED)$ ]]; then
        complete=false; parity=drift; run_issue="${run_issue:+$run_issue, }bad Ms or Result in AC-$id.md"; continue
      fi
      task_sum=$((task_sum + ms))
      if ! grep -q '^Shared: ' "$file"; then executions=$((executions + 1)); fi
      results="$(jq -cn --argjson old "$results" --arg id "AC-$id" --arg result "$result" '$old + {($id): $result}')"
    done
    if [[ $side == on ]]; then
      grep -qx 'verify-tasks: shared_evidence=on groups=1 members=3' "$work/$side-$pair.log" &&
        grep -qx 'SHARED: 3' "$out_dir/aggregate.md" || { complete=false; parity=drift; run_issue="${run_issue:+$run_issue, }missing shared evidence marker"; }
    else
      grep -qx 'verify-tasks: shared_evidence=off' "$work/$side-$pair.log" || { complete=false; parity=drift; run_issue="${run_issue:+$run_issue, }missing shared evidence marker"; }
    fi
    if [[ -n $run_issue ]]; then diagnose_run "$run_issue"; fi
    jq -cn --argjson wall "$wall_ms" --argjson sum "$task_sum" \
      --argjson executions "$executions" --argjson results "$results" \
      --arg verdict "$verdict" --argjson exit "$rc" \
      '{wall_ms:$wall, task_ms_sum:$sum, executions:$executions, results:$results, verdict:$verdict, exit:$exit}' \
      >>"$work/$side.jsonl"
  done
done

line="$(jq -cn --slurpfile off "$work/off.jsonl" --slurpfile on "$work/on.jsonl" \
  --argjson runs "$runs" --argjson jobs "$jobs" --arg command "$command" \
  --arg host "$host" --arg head "$snapshot_head" --argjson dirty "$snapshot_dirty" \
  --argjson complete "$complete" '
  def stats($v):
    ($v | map(.wall_ms) | sort) as $ms |
    {runs_ms: ($v | map(.wall_ms)), task_ms_sums: ($v | map(.task_ms_sum)),
     median_ms: (if ($ms|length)==0 then null else
       ($ms[((($ms|length)-1)/2|floor)] + $ms[(($ms|length)/2|floor)]) / 2 end),
     p95_ms: (if ($ms|length)==0 then null else $ms[(($ms|length)*0.95|ceil)-1] end),
     executions: (if ($v|length)==0 then null else $v[0].executions end)};
  {runs:$runs, jobs:$jobs, command:$command, host:$host,
   snapshot:{head:$head, dirty:$dirty},
   modes:{off:stats($off), on:stats($on)},
   parity:(if $complete and ($off|length)==$runs and ($on|length)==$runs and
      all(range(0;$runs); . as $i | $off[$i].verdict == $on[$i].verdict and
        $off[$i].results == $on[$i].results and $off[$i].exit == $on[$i].exit) and
      all($off[]; .executions==4 and (.results|length)==4) and
      all($on[]; .executions==1 and (.results|length)==4)
      then "ok" else "drift" end),
   rollback:"unset CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE or set off"}' )"
printf '%s\n' "$line" >"$json_out"
if [[ $(jq -r '.parity' "$json_out") == ok ]]; then printf 'PARITY: ok\n'; else printf 'PARITY: drift\n'; exit 1; fi
