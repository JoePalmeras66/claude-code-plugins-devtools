#!/usr/bin/env bash
# Controlled, bounded measurement of the focused-task/full-gate deduplication chain.
set -euo pipefail
export LC_ALL=C GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

usage() {
  printf 'usage: gate-dedup.sh [--out MD] [--runs 3] [--domain selection] | --check MD\n' >&2
  exit 64
}
die() { printf 'gate-dedup-timing: %s\n' "$*" >&2; exit 1; }

check_page() {
  local page=$1 line variant run executed assertions ms key value
  local -A rows=() sums=() fields=()
  [[ -f $page && -r $page ]] || die "unreadable page: $page"
  for key in '## Method' '## Environment' '## Revision' '## Rollback'; do
    grep -Fqx "$key" <(tr -d '\r' < "$page") || die "missing $key"
  done
  [[ $(tr -d '\r' < "$page" | grep -Ec '^HEAD: [0-9a-f]{40}$' || true) == 1 ]] || die 'missing or invalid HEAD'
  grep -Fqx '| Variant | Run | Executed | Assertions | Wall ms |' <(tr -d '\r' < "$page") || die 'missing table header'
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    if [[ $line =~ ^\|[[:space:]]*(off|on)[[:space:]]*\|[[:space:]]*([1-3])[[:space:]]*\|[[:space:]]*([0-9]+)[[:space:]]*\|[[:space:]]*([0-9]+)[[:space:]]*\|[[:space:]]*([0-9]+)[[:space:]]*\|$ ]]; then
      variant=${BASH_REMATCH[1]} run=${BASH_REMATCH[2]}
      executed=${BASH_REMATCH[3]} assertions=${BASH_REMATCH[4]} ms=${BASH_REMATCH[5]}
      [[ -z ${rows[$variant:$run]+x} ]] || die "duplicate $variant run $run"
      rows[$variant:$run]=$executed
      [[ -z ${sums[$variant]+x} || ${sums[$variant]} == "$executed" ]] || die "inconsistent $variant executed count"
      sums[$variant]=$executed
      (( ms >= 0 )) || die 'invalid measurement row'
    elif [[ $line == '| off '* || $line == '| on '* ]]; then
      die 'malformed measurement row'
    elif [[ $line =~ ^(EXECUTED_off|EXECUTED_on|ASSERTIONS_IDENTICAL|MEDIAN_MS_off|P95_MS_off|MEDIAN_MS_on|P95_MS_on|RESULT):[[:space:]]*(.*)$ ]]; then
      key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
      [[ -z ${fields[$key]+x} ]] || die "duplicate $key"
      fields[$key]=$value
    fi
  done < "$page"
  (( ${#rows[@]} == 6 )) || die 'expected exactly three off and three on rows'
  for variant in off on; do
    for run in 1 2 3; do [[ -n ${rows[$variant:$run]+x} ]] || die "missing $variant run $run"; done
    [[ ${fields[EXECUTED_$variant]:-} =~ ^[0-9]+$ ]] || die "invalid EXECUTED_$variant"
    [[ ${fields[EXECUTED_$variant]} == "${sums[$variant]}" ]] || die "EXECUTED_$variant disagrees with table"
    for key in MEDIAN_MS P95_MS; do
      [[ ${fields[${key}_$variant]:-} =~ ^[0-9]+$ ]] || die "invalid ${key}_$variant"
    done
  done
  [[ ${fields[ASSERTIONS_IDENTICAL]:-} == yes ]] || die 'assertions not identical'
  (( 10#${fields[EXECUTED_on]} < 10#${fields[EXECUTED_off]} )) || die 'executed count did not fall'
  [[ ${fields[RESULT]:-} =~ ^(SAVING[[:space:]][0-9]+([.][0-9]+)?%|FALSIFIED)$ ]] || die 'invalid RESULT'
}

if [[ ${1:-} == --check ]]; then
  (( $# == 2 )) && [[ -n $2 ]] || usage
  check_page "$2"
  exit 0
fi

out='' runs=3 domain=selection
declare -A supplied=()
while (( $# )); do
  (( $# >= 2 )) && [[ -n $2 && -z ${supplied[$1]+x} ]] || usage
  case $1 in
    --out) out=$2 ;;
    --runs) [[ $2 == 3 ]] || usage; runs=$2 ;;
    --domain) [[ $2 =~ ^[A-Za-z0-9_-]+$ ]] || usage; domain=$2 ;;
    *) usage ;;
  esac
  supplied[$1]=1
  shift 2
done
command -v jq >/dev/null 2>&1 || die 'jq is required'

plugin_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
repo_root=$(cd -- "$plugin_root/../.." && pwd -P)
cd "$repo_root"
inventory=$plugin_root/tests/inventory/test-inventory.json
scripts=$plugin_root/scripts
[[ -r $inventory ]] || die 'inventory missing'
head=$(git rev-parse --verify HEAD | tr -d '\r')
[[ $head =~ ^[0-9a-f]{40}$ ]] || die 'invalid HEAD'

tmp_base=${TMPDIR:-${TEMP:-/tmp}}
if [[ $tmp_base == *\\* || $tmp_base == [A-Za-z]:* ]] && command -v cygpath >/dev/null 2>&1; then
  tmp_base=$(cygpath -u "$tmp_base")
fi
work=$(mktemp -d "${tmp_base%/}/gate-dedup-timing.XXXXXX") || die 'cannot create temp directory'
trap 'rm -rf -- "$work"' EXIT

# The inventory is reduced to low-cost, shell-internal files in the chosen
# domain. The gate command uses this exact list, so proof checks set equality.
jq -er --arg domain "$domain" '
  . as $all | ($all.domains[] | select(.id == $domain) | .testPaths) as $paths |
  [ $all.tests[] | select(.cost == "low" and .adapter == "shell-internal"
      and .command.capability == "verify.focused" and (.command | has("explicit") | not))
    | select(.command.args as $arg | $paths | index($arg)) ]
  | if length > 0 then . else error("empty domain") end
' "$inventory" | tr -d '\r' > "$work/tests.json" || die "no low-cost tests for domain $domain"
jq --slurpfile tests "$work/tests.json" '.tests = $tests[0]' "$inventory" > "$work/inventory.json" || die 'cannot build fixture inventory'
mapfile -t files < <(jq -r '.[].command.args' "$work/tests.json" | tr -d '\r')
mapfile -t ids < <(jq -r '.[].id' "$work/tests.json" | tr -d '\r')
n=${#files[@]}
(( n > 0 && n == ${#ids[@]} )) || die 'invalid fixture'
for file in "${files[@]}"; do
  [[ $file =~ ^[A-Za-z0-9_./-]+$ && -f $file && -r $file ]] || die "invalid test file: $file"
  grep -Eiq '^#[[:space:]]*issue-workflow:[[:space:]]*(skip|disabled)' "$file" && die "skipped test file: $file"
done

export CLAUDE_ISSUE_SELECTIVE_MODE=active CLAUDE_ISSUE_INTEGRATION_BRANCH=develop
export CLAUDE_ISSUE_VERIFY_PARALLEL_CMD="bash $scripts/parallel-gate.sh ${files[*]}"
fp=$(printf 'gate-dedup-timing %s' "$head" | git hash-object --stdin | tr -d '\r')
selection=$work/selection.raw mandatory=$work/mandatory.md
printf 'SELECTION=all\nBASE: %s\nHEAD: %s\nWORKTREE: included\nFINGERPRINT: %s\n' "$head" "$head" "$fp" > "$selection"
for id in "${ids[@]}"; do
  hash=$(printf '%s %s' "$fp" "$id" | git hash-object --stdin | tr -d '\r')
  printf 'DECISION %s selected all %s\n' "$id" "$hash" >> "$selection"
done
printf 'SELECTED: %s\nNOT_SELECTED: 0\n' "$n" >> "$selection"
printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n|---|---|---|---|---|---|\n| AC-1 | acceptance | command | true | - | no |\n| ALWAYS-1 | integrity | command | true | - | no |\n' > "$mandatory"

now_ms() {
  if [[ -n ${EPOCHREALTIME:-} ]]; then
    local t=${EPOCHREALTIME/[.,]/} ; printf '%s\n' "$(( 10#$t / 1000 ))"
  else
    local ns; ns=$(date +%s%N)
    [[ $ns =~ ^[0-9]+$ ]] || die 'millisecond clock unavailable'
    printf '%s\n' "$(( ns / 1000000 ))"
  fi
}
count_ok() { awk '/^ok - / { n++ } END { print n+0 }' "$1"; }

declare -A baseline=() values=()
for variant in off on; do
  export CLAUDE_ISSUE_GATE_DEDUP=$variant
  for (( run=1; run<=runs; run++ )); do
    run_dir=$work/$variant-$run
    mkdir -p "$run_dir/gate-logs" "$run_dir/verification"
    tasks=$run_dir/tasks.md decisions=$run_dir/decisions.md
    policy=$run_dir/full-gate.md proof=$run_dir/proof.md
    gate_log=$run_dir/gate.log evidence=$run_dir/evidence.md
    start=$(now_ms)
    bash "$scripts/selective-tasks.sh" build --selection "$selection" --inventory "$work/inventory.json" --mandatory "$mandatory" --out "$tasks" --decisions "$decisions" > "$run_dir/build.log" 2>&1 || die "task build failed: $variant $run"
    bash "$scripts/full-gate-policy.sh" decide --mode local --selection "$selection" --target integration --out "$policy" > "$run_dir/policy.log" 2>&1 || die "policy failed: $variant $run"
    [[ $(sed -n 's/^FULL_GATE_DECISION: //p' "$policy" | tr -d '\r') == local_required ]] || die 'local full gate was not required'
    bash "$scripts/gate-dedup.sh" prove --selection "$selection" --inventory "$work/inventory.json" --tasks "$tasks" --full-gate "$policy" --out "$proof" > "$run_dir/prove.log" 2>&1 || die "proof failed: $variant $run"
    [[ $(sed -n 's/^GATE_DEDUP: //p' "$proof" | tr -d '\r') == "$variant" ]] || die "unexpected proof result: $variant $run"
    if [[ $variant == on ]]; then
      bash "$scripts/gate-dedup.sh" apply --tasks "$tasks" --dedup "$proof" > "$run_dir/apply.log" 2>&1 || die 'apply failed'
    fi
    bash "$scripts/verify-tasks.sh" run --tasks "$tasks" --out-dir "$run_dir/verification" --jobs 2 > "$run_dir/tasks.log" 2>&1 || die "focused tasks failed: $variant $run"
    if [[ $variant == on ]]; then
      rc=0
      bash "$scripts/selective-tasks.sh" check --tasks "$tasks" --out-dir "$run_dir/verification" --criteria-count 1 --decisions "$decisions" --deferred "$proof" > "$run_dir/check-pending.log" 2>&1 || rc=$?
      [[ $rc == 5 ]] || die "pending check returned $rc"
    else
      bash "$scripts/selective-tasks.sh" check --tasks "$tasks" --out-dir "$run_dir/verification" --criteria-count 1 --decisions "$decisions" > "$run_dir/check.log" 2>&1 || die 'focused check failed'
    fi
    bash "$scripts/parallel-gate.sh" --jobs 2 --log-dir "$run_dir/gate-logs" "${files[@]}" > "$gate_log" 2>&1 || die "gate failed: $variant $run"
    if [[ $variant == on ]]; then
      bash "$scripts/gate-dedup.sh" reconcile --dedup "$proof" --gate-log "$gate_log" --full-gate-result PASS --out "$evidence" > "$run_dir/reconcile.log" 2>&1 || die 'reconcile failed'
      grep -Fqx 'DEDUP_RESULT: PASS' "$evidence" || die 'reconcile did not pass'
      bash "$scripts/selective-tasks.sh" check --tasks "$tasks" --out-dir "$run_dir/verification" --criteria-count 1 --decisions "$decisions" --deferred "$evidence" > "$run_dir/check.log" 2>&1 || die 'final check failed'
    fi
    end=$(now_ms)
    executed=0 assertions=0
    for i in "${!files[@]}"; do
      file=${files[$i]} id=${ids[$i]}
      gate_name=${file##*/}; gate_name=$run_dir/gate-logs/$gate_name.log
      [[ -f $gate_name ]] || die "missing gate log: $file"
      [[ $(grep -Ec "^PASS $file exit=0 [0-9]+ms$" "$gate_log" || true) == 1 ]] || die "missing gate execution: $file"
      gate_count=$(count_ok "$gate_name")
      [[ $gate_count =~ ^[0-9]+$ ]] || die 'invalid assertion count'
      if [[ -n ${baseline[$file]+x} ]]; then
        [[ ${baseline[$file]} == "$gate_count" ]] || die "assertion drift: $file"
      else baseline[$file]=$gate_count; fi
      assertions=$(( assertions + gate_count ))
      executed=$(( executed + 1 ))
      task_log=$run_dir/verification/logs/SEL-$id.log
      if [[ $variant == off ]]; then
        [[ -f $task_log ]] || die "missing focused execution: $file"
        task_count=$(count_ok "$task_log")
        [[ $task_count == "$gate_count" ]] || die "assertion drift between task and gate: $file"
        assertions=$(( assertions + task_count ))
        executed=$(( executed + 1 ))
      else
        [[ ! -e $task_log ]] || die "duplicate focused execution: $file"
      fi
    done
    expected=$n; [[ $variant == off ]] && expected=$(( 2*n ))
    (( executed == expected )) || die "execution count mismatch: $variant $run"
    values[$variant:$run]="$executed $assertions $(( end - start ))"
  done
done

stat() {
  local variant=$1 rank=$2 item
  for (( i=1; i<=runs; i++ )); do
    read -r _ _ item <<< "${values[$variant:$i]}"
    printf '%s\n' "$item"
  done | sort -n | sed -n "${rank}p"
}
median_off=$(stat off 2); p95_off=$(stat off 3)
median_on=$(stat on 2); p95_on=$(stat on 3)
if (( median_on < median_off )); then
  pct=$(awk -v off="$median_off" -v on="$median_on" 'BEGIN { printf "%.1f", 100*(off-on)/off }')
  result="SAVING $pct%"
else result=FALSIFIED; fi

page=$work/report.md
{
  printf '# Gate deduplication timing\n\n## Method\n\n'
  printf 'Domain: %s; %s real low-cost repository test files from the inventory. Three runs per variant, identical file set. Each run builds focused tasks, decides the local gate, proves deduplication, runs tasks and the full gate, and checks evidence. The on variant applies proof before tasks and reconciles after the gate. Executed counts come from task logs and gate PASS records; assertions count `ok -` lines in each execution log. Median is the middle run; p95 is the nearest-rank third run. Wall time covers the full chain.\n\n' "$domain" "$n"
  printf '## Environment\n\nOS: %s; Bash: %s; jq: %s; jobs: 2; LC_ALL: C.\n\n' "$(uname -s)" "$BASH_VERSION" "$(jq --version | tr -d '\r')"
  printf '## Revision\n\nHEAD: %s\n\n' "$head"
  printf '| Variant | Run | Executed | Assertions | Wall ms |\n|---|---:|---:|---:|---:|\n'
  for variant in off on; do
    for (( run=1; run<=runs; run++ )); do
      read -r executed assertions ms <<< "${values[$variant:$run]}"
      printf '| %s | %s | %s | %s | %s |\n' "$variant" "$run" "$executed" "$assertions" "$ms"
    done
  done
  printf '\nEXECUTED_off: %s\nEXECUTED_on: %s\nASSERTIONS_IDENTICAL: yes\n' "$(( 2*n ))" "$n"
  printf 'MEDIAN_MS_off: %s\nP95_MS_off: %s\nMEDIAN_MS_on: %s\nP95_MS_on: %s\nRESULT: %s\n\n' "$median_off" "$p95_off" "$median_on" "$p95_on" "$result"
  printf '## Rollback\n\nSet `CLAUDE_ISSUE_GATE_DEDUP=off` to restore focused-task execution followed by the full gate.\n'
} > "$page"
check_page "$page"
if [[ -n $out ]]; then cp -- "$page" "$out"; else cat "$page"; fi
