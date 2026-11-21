#!/usr/bin/env bash
# Run a validated markdown task table and collect one evidence file per task.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$script_dir/config.sh"
# shellcheck source=progress-note.sh
. "$script_dir/progress-note.sh"
# shellcheck source=runner-events.sh
. "$script_dir/runner-events.sh"

# wait --out-dir DIR [--timeout SECONDS] blocks until DIR/aggregate.md exists.
# Exit codes of wait: 0 aggregate present (prints its TASKS_VERDICT:/TASKS: lines,
# whatever the verdict), 75 timeout (one compact JSON line on stdout), 64 usage.
# It polls with a foreground external `sleep 1` and starts no other process.
# Tasks may write a lowercase underscore reason to VERIFY_TASK_BLOCKED_FILE before a nonzero exit to report BLOCKED.
usage() { echo 'usage: verify-tasks.sh classify --tasks FILE | run --tasks FILE --out-dir DIR [--jobs N] [--precheck FILE] | aggregate --tasks FILE --out-dir DIR | wait --out-dir DIR [--timeout SECONDS]' >&2; exit 64; }
bad_table() { printf 'verify-tasks: malformed tasks: %s\n' "$1" >&2; exit 3; }
trim() { local v="$1"; v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"; printf '%s' "$v"; }
now_ms() {
  if [[ -n ${EPOCHREALTIME:-} ]]; then
    local t="${EPOCHREALTIME/[.,]/}"
    printf '%s\n' "$(( 10#$t / 1000 ))"
  else
    printf '%s000\n' "$(date +%s)"
  fi
}

[[ $# -gt 0 ]] || usage
action="$1"; shift
if [[ $action == wait ]]; then
  wait_dir='' wait_timeout=540
  while (( $# )); do
    case "$1" in
      --out-dir) (( $# >= 2 )) && [[ -n $2 ]] || usage; wait_dir="$2"; shift 2 ;;
      --timeout) (( $# >= 2 )) && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage; wait_timeout="$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  [[ -n $wait_dir ]] || usage
  trap 'exit 130' INT
  trap 'exit 143' TERM
  deadline=$(( SECONDS + 10#$wait_timeout ))
  while [[ ! -f $wait_dir/aggregate.md ]] && (( SECONDS < deadline )); do
    sleep 1
  done
  if [[ -f $wait_dir/aggregate.md ]]; then
    grep -E '^(TASKS_VERDICT|TASKS):' "$wait_dir/aggregate.md"
    exit 0
  fi
  json_dir="${wait_dir//\\/\\\\}"; json_dir="${json_dir//\"/\\\"}"
  printf '{"status":"timeout","out_dir":"%s","timeout_s":%s}\n' "$json_dir" "$wait_timeout"
  exit 75
fi
case "$action" in classify|run|aggregate) ;; *) usage ;; esac
tasks_file='' out_dir='' requested_jobs='' precheck_file=''
while (( $# )); do
  case "$1" in
    --tasks) (( $# >= 2 )) && [[ -n $2 ]] || usage; tasks_file="$2"; shift 2 ;;
    --out-dir) [[ $action != classify ]] && (( $# >= 2 )) && [[ -n $2 ]] || usage; out_dir="$2"; shift 2 ;;
    --jobs) [[ $action == run ]] && (( $# >= 2 )) || usage; requested_jobs="$2"; shift 2 ;;
    --precheck) [[ $action == run ]] && (( $# >= 2 )) && [[ -n $2 ]] || usage; precheck_file="$2"; shift 2 ;;
    *) usage ;;
  esac
done
[[ -n $tasks_file && -r $tasks_file ]] || usage
[[ $action == classify || -n $out_dir ]] || usage
[[ -z $requested_jobs || $requested_jobs =~ ^[1-9][0-9]*$ ]] || usage
configured_jobs="$(verify_task_jobs)" || usage
jobs_n="$configured_jobs"
if [[ -n $requested_jobs ]] && (( 10#$requested_jobs < 10#$configured_jobs )); then jobs_n="$requested_jobs"; fi
parallel_on=true
verify_task_parallel_enabled || parallel_on=false

declare -a ids=() criteria=() kinds=() commands=() depends=() mutates=() groups=() reasons=() topo=()
declare -A index=() edges=()
state=header
while IFS= read -r line || [[ -n $line ]]; do
  line="${line%$'\r'}"
  [[ -n $(trim "$line") ]] || continue
  [[ $line == *'|'* ]] || { [[ $state == rows ]] && continue; bad_table 'expected table'; }
  [[ $line == '|'* && $line == *'|' ]] || bad_table 'table boundary'
  bars="${line//[^|]/}"
  [[ ${#bars} == 7 ]] || bad_table 'column count'
  IFS='|' read -r -a cells <<< "$line"
  declare -a fields=()
  for col in 1 2 3 4 5 6; do fields+=("$(trim "${cells[$col]:-}")"); done
  case "$state" in
    header)
      [[ ${fields[*]} == 'Id Criterion Kind Command Depends Mutates' ]] || bad_table 'header'
      state=separator ;;
    separator)
      for value in "${fields[@]}"; do [[ $value =~ ^:?-+:?$ ]] || bad_table 'separator'; done
      state=rows ;;
    rows)
      id="${fields[0]}"
      [[ $id =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ && -z ${index[$id]+x} ]] || bad_table 'id'
      [[ -n ${fields[1]} && -n ${fields[3]} ]] || bad_table 'empty field'
      case "${fields[2]}" in command|test|static|browser|subagent) ;; *) bad_table 'kind' ;; esac
      [[ ${fields[5]} == yes || ${fields[5]} == no ]] || bad_table 'mutates'
      [[ ${fields[4]} == - || ${fields[4]} =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*(,[A-Za-z0-9][A-Za-z0-9_.-]*)*$ ]] || bad_table 'depends'
      index[$id]="${#ids[@]}"
      ids+=("$id"); criteria+=("${fields[1]}"); kinds+=("${fields[2]}")
      commands+=("${fields[3]}"); depends+=("${fields[4]}"); mutates+=("${fields[5]}") ;;
  esac
done < "$tasks_file"
[[ $state == rows ]] || bad_table 'incomplete table'

# Validate every edge and obtain a stable topological order before any command runs.
declare -a done_node=()
for i in "${!ids[@]}"; do
  [[ ${depends[$i]} == - ]] && continue
  IFS=, read -r -a deps <<< "${depends[$i]}"
  for dep in "${deps[@]}"; do
    [[ -n ${index[$dep]+x} ]] || bad_table "unknown dependency $dep"
    edges["$dep"]=1
  done
done
for (( picked=0; picked<${#ids[@]}; picked++ )); do
  found=''
  for i in "${!ids[@]}"; do
    [[ -z ${done_node[$i]:-} ]] || continue
    ready=true
    if [[ ${depends[$i]} != - ]]; then
      IFS=, read -r -a deps <<< "${depends[$i]}"
      for dep in "${deps[@]}"; do [[ -n ${done_node[${index[$dep]}]:-} ]] || ready=false; done
    fi
    if [[ $ready == true ]]; then found="$i"; break; fi
  done
  [[ -n $found ]] || bad_table 'dependency cycle'
  done_node[$found]=1; topo+=("$found")
done

mutation_re='(^|[[:space:];&|])((git[[:space:]]+(commit|push|checkout|switch|merge|rebase|reset|restore|stash|tag|branch|worktree|cherry-pick|am|apply|clean|rm|mv|add))|(gh[[:space:]]+(pr|issue|release|repo))|(([^[:space:];&|]*/)?(atomic-pr\.sh|close-issue\.sh|work-packages\.sh|auto-worktree\.sh|ci-workflow\.sh|dev-server\.sh|herdr)))([[:space:];&|]|$)'
for i in "${!ids[@]}"; do
  reason=''
  if [[ $parallel_on == false || $jobs_n == 1 ]]; then reason=disabled
  elif [[ ${depends[$i]} != - || -n ${edges[${ids[$i]}]:-} ]]; then reason=depends
  elif [[ ${mutates[$i]} == yes ]]; then reason=mutates
  elif [[ ${kinds[$i]} == browser || ${kinds[$i]} == subagent ]]; then reason=kind
  elif [[ ${commands[$i]} =~ $mutation_re ]]; then reason=mutating-command
  else
    # A direct script path may opt out of parallel execution.
    read -r first rest <<< "${commands[$i]}"
    if [[ $first == bash ]]; then read -r first rest <<< "$rest"; fi
    if [[ -f $first ]] && grep -q '^# issue-workflow: serial-only' "$first"; then reason=serial-only; fi
  fi
  reasons[$i]="$reason"
  if [[ -n $reason ]]; then groups[$i]=serial; else groups[$i]=parallel; fi
done

if [[ $action == classify ]]; then
  for i in "${!ids[@]}"; do
    if [[ ${groups[$i]} == parallel ]]; then printf 'parallel %s\n' "${ids[$i]}"
    else printf 'serial %s reason=%s\n' "${ids[$i]}" "${reasons[$i]}"; fi
  done
  exit 0
fi

fail_fast_on=false
if [[ $action == run ]] && verify_task_fail_fast_enabled; then fail_fast_on=true; fi
declare -a skippable=() protected=()
if [[ $fail_fast_on == true ]]; then
  for i in "${!ids[@]}"; do
    if [[ ${ids[$i]} == SEL-* && ${kinds[$i]} != browser && ${kinds[$i]} != subagent ]]; then
      skippable[$i]=true
    else
      protected[$i]=true
    fi
  done
  for (( pos=${#topo[@]}-1; pos>=0; pos-- )); do
    i="${topo[$pos]}"
    [[ ${protected[$i]:-} == true && ${depends[$i]} != - ]] || continue
    IFS=, read -r -a deps <<< "${depends[$i]}"
    for dep in "${deps[@]}"; do protected[${index[$dep]}]=true; skippable[${index[$dep]}]=false; done
  done
fi

# Exactly one table row is accepted. The optional Reason line is informational.
read_evidence() {
  local file="$1" expected="$2" line n=0
  evidence_result='' evidence_ms='' evidence_exit=''
  [[ -r $file ]] || return 1
  while IFS= read -r line || [[ -n $line ]]; do
    line="${line%$'\r'}"
    [[ $line == '|'* ]] || continue
    bars="${line//[^|]/}"
    [[ ${#bars} == 10 ]] || return 1
    IFS='|' read -r -a cells <<< "$line"
    declare -a f=()
    for col in 1 2 3 4 5 6 7 8 9; do f+=("$(trim "${cells[$col]:-}")"); done
    case "$n" in
      0) [[ ${f[*]} == 'Id Criterion Kind Command Exit Ms Result Group Log' ]] || return 1 ;;
      1) for value in "${f[@]}"; do [[ $value =~ ^:?-+:?$ ]] || return 1; done ;;
      2)
        local task_index="${index[$expected]}"
        [[ ${f[0]} == "$expected" && ${f[1]} == "${criteria[$task_index]}" && ${f[2]} == "${kinds[$task_index]}" && ${f[3]} == "${commands[$task_index]}" ]] || return 1
        [[ ${f[5]} =~ ^[0-9]+$ && -n ${f[8]} ]] || return 1
        [[ ${f[6]} == PASS || ${f[6]} == FAIL || ${f[6]} == BLOCKED ]] || return 1
        [[ ${f[7]} == "${groups[$task_index]}" ]] || return 1
        case "${f[6]}" in
          PASS) [[ ${f[4]} == 0 ]] || return 1 ;;
          FAIL) [[ ${f[4]} =~ ^[0-9]+$ && ${f[4]} != 0 ]] || return 1 ;;
          BLOCKED) [[ ${f[4]} == - ]] || return 1 ;;
        esac
        evidence_result="${f[6]}"; evidence_ms="${f[5]}"; evidence_exit="${f[4]}" ;;
      *) return 1 ;;
    esac
    n=$((n + 1))
  done < "$file"
  [[ $n == 3 ]]
}

write_evidence() {
  local i="$1" result="$2" code="$3" ms="$4" reason="${5:-}" file tmp
  file="$out_dir/tasks/${ids[$i]}.md"
  tmp="$(mktemp "$out_dir/tasks/.${ids[$i]}.XXXXXX")" || return 1
  {
    printf '| Id | Criterion | Kind | Command | Exit | Ms | Result | Group | Log |\n'
    printf '|---|---|---|---|---|---|---|---|---|\n'
    printf '| %s | %s | %s | %s | %s | %s | %s | %s | %s |\n' \
      "${ids[$i]}" "${criteria[$i]}" "${kinds[$i]}" "${commands[$i]}" "$code" "$ms" "$result" "${groups[$i]}" "$out_dir/logs/${ids[$i]}.log"
    [[ -z $reason ]] || printf 'Reason: %s\n' "$reason"
  } > "$tmp"
  mv -f "$tmp" "$file" || return
  progress_note test
}

aggregate() {
  local i result pass=0 fail=0 blocked=0 fail_fast_not_run=0 verdict tmp
  mkdir -p "$out_dir" || return 3
  tmp="$(mktemp "$out_dir/.aggregate.XXXXXX")" || return 3
  {
    printf '| Id | Result | Evidence |\n|---|---|---|\n'
    for i in "${!ids[@]}"; do
      result=BLOCKED
      if read_evidence "$out_dir/tasks/${ids[$i]}.md" "${ids[$i]}"; then result="$evidence_result"; fi
      if [[ $result == BLOCKED ]] && grep -q '^Reason: not_run_due_to_fail_fast\([[:space:]]\|$\)' "$out_dir/tasks/${ids[$i]}.md" 2>/dev/null; then
        fail_fast_not_run=$((fail_fast_not_run+1))
      fi
      case "$result" in PASS) pass=$((pass+1));; FAIL) fail=$((fail+1));; BLOCKED) blocked=$((blocked+1));; esac
      printf '| %s | %s | %s |\n' "${ids[$i]}" "$result" "$out_dir/tasks/${ids[$i]}.md"
    done
    verdict=PASS
    (( blocked == 0 )) || verdict=BLOCKED
    (( fail_fast_not_run == 0 || fail > 0 )) || verdict=BLOCKED
    (( fail == 0 )) || verdict=FAIL
    (( ${#ids[@]} > 0 )) || verdict=BLOCKED
    printf 'TASKS_VERDICT: %s\nTASKS: %s/%s/%s\n' "$verdict" "$pass" "$fail" "$blocked"
    (( fail_fast_not_run == 0 )) || printf 'FAIL_FAST_NOT_RUN: %s\n' "$fail_fast_not_run"
  } > "$tmp"
  mv -f "$tmp" "$out_dir/aggregate.md"
  case "$verdict" in PASS) return 0;; FAIL) return 1;; BLOCKED) return 7;; esac
}

if [[ $action == aggregate ]]; then aggregate; exit $?; fi

# The policy snapshot uses a temporary index. update-index expresses the same
# index-plus-worktree contents without touching the real index.
worktree_tree() (
  local top index_path temp sha
  top="$(git rev-parse --show-toplevel 2>/dev/null)" || exit 1
  index_path="$(git rev-parse --git-path index 2>/dev/null)" || exit 1
  [[ $index_path == /* || $index_path =~ ^[A-Za-z]: ]] || index_path="$PWD/$index_path"
  cd -- "$top" || exit 1
  temp="$(mktemp "${TMPDIR:-/tmp}/core-gate-tree.XXXXXXXX")" || exit 1
  trap 'rm -f -- "$temp" "$temp.lock"' EXIT
  if [[ -f $index_path ]]; then cp -- "$index_path" "$temp"; else
    rm -f -- "$temp"
    GIT_INDEX_FILE="$temp" git read-tree HEAD >/dev/null
  fi
  { git ls-files -co --exclude-standard -z; git ls-files -d -z; } |
    GIT_INDEX_FILE="$temp" git update-index -z --add --remove --stdin >/dev/null || exit 1
  sha="$(GIT_INDEX_FILE="$temp" git write-tree)" || exit 1
  printf '%s\n' "$sha"
)

precheck_i=''
if [[ -n $precheck_file ]]; then
  precheck_header='' precheck_result='' precheck_task='' precheck_head='' precheck_tree=''
  reason=''
  if [[ ! -r $precheck_file ]]; then
    reason=missing
  else
    while IFS= read -r line || [[ -n $line ]]; do
      line="${line%$'\r'}"
      case "$line" in
        'PRECHECK: '*) precheck_header="${line#PRECHECK: }" ;;
        'RESULT: '*) precheck_result="${line#RESULT: }" ;;
        'TASK: '*) precheck_task="${line#TASK: }" ;;
        'HEAD: '*) precheck_head="${line#HEAD: }" ;;
        'TREE: '*) precheck_tree="${line#TREE: }" ;;
      esac
    done < "$precheck_file"
    if [[ $precheck_header != skill-budget ]]; then reason=empty
    elif [[ $precheck_result != FAIL ]]; then reason=not_fail
    elif [[ -z $precheck_task ]]; then reason=unknown_task
    elif [[ -z ${index[$precheck_task]+x} ]]; then reason=unknown_task
    else
      current_head="$(git rev-parse HEAD 2>/dev/null)" || current_head=''
      current_tree="$(worktree_tree 2>/dev/null)" || current_tree=''
      if [[ -z $current_head || $precheck_head != "$current_head" ]]; then reason=stale_head
      elif [[ -z $current_tree || $precheck_tree != "$current_tree" ]]; then reason=stale_tree
      else precheck_i="${index[$precheck_task]}"; fi
    fi
  fi
  if [[ -n $reason ]]; then printf 'verify-tasks: precheck=ignored reason=%s\n' "$reason"
  else printf 'verify-tasks: precheck=first task=%s\n' "$precheck_task"; fi
fi

mkdir -p "$out_dir/tasks" "$out_dir/logs" || exit 3
tmp_base="${TMPDIR:-${TEMP:-/tmp}}"
if [[ $tmp_base == *\\* || $tmp_base == [A-Za-z]:* ]] && command -v cygpath >/dev/null 2>&1; then tmp_base="$(cygpath -u "$tmp_base")"; fi
work="$(mktemp -d "$tmp_base/verify-tasks.XXXXXX")" || exit 3
mkdir -p "$work/started" "$work/blocked" || exit 3
cleanup() { local pids; pids="$(jobs -pr)"; [[ -z $pids ]] || kill $pids 2>/dev/null || true; rm -rf "$work"; }
# Timing events (issue 332): ids, groups and codes only, never a task command.
runner_events_init "$out_dir/events" verify-tasks
events_report() {
  [[ -n $RUNNER_EVENTS_RUN_DIR ]] || return 0
  bash "$script_dir/runner-events.sh" report "$RUNNER_EVENTS_RUN_DIR" --out "$out_dir/timing.json" >/dev/null 2>&1 || true
}
# A started task without END is marked INT/TERM; $work/started/<index> holds its start ms.
on_signal() {
  local status="$1" code="$2" f i start
  trap '' INT TERM
  for f in "$work"/started/*; do
    [[ -f $f ]] || continue
    i="${f##*/}"; start=''
    { read -r start < "$f"; } 2>/dev/null || true
    runner_event_end "${ids[$i]}" "${ids[$i]}" "${groups[$i]}" "$code" "$status" "${start:--}"
  done
  runner_events_finish "$code" "$status"
  events_report
  exit "$code"
}
trap cleanup EXIT
trap 'on_signal INT 130' INT
trap 'on_signal TERM 143' TERM

run_one() {
  local i="$1" start rc ms result event_start reason='' blocked_file code
  mkdir -p "$work/tmp/${ids[$i]}"
  blocked_file="$work/blocked/${ids[$i]}"
  runner_event_start "${ids[$i]}" "${ids[$i]}" "${groups[$i]}"
  event_start="$_RE_NOW"
  printf '%s\n' "$event_start" > "$work/started/$i"
  start="$(now_ms)"
  TMPDIR="$work/tmp/${ids[$i]}" VERIFY_TASK_BLOCKED_FILE="$blocked_file" bash -c "${commands[$i]}" >"$out_dir/logs/${ids[$i]}.log" 2>&1 </dev/null
  rc=$?
  ms=$(( $(now_ms) - start ))
  result=PASS; (( rc == 0 )) || result=FAIL
  code="$rc"
  if (( rc != 0 )) && [[ -f $blocked_file ]]; then
    reason="$(< "$blocked_file")"
    while [[ $reason == *$'\r' ]]; do reason="${reason%$'\r'}"; done
    if [[ $reason =~ ^[a-z_]+$ ]]; then result=BLOCKED; code=-; fi
  fi
  if [[ $fail_fast_on == true && $result == FAIL ]] && (( rc >= 1 && rc <= 123 )); then
    if mkdir "$work/failfast.d" 2>/dev/null; then
      printf '%s %s\n' "${ids[$i]}" "$rc" > "$work/failfast.d/trigger"
    fi
  fi
  runner_event_end "${ids[$i]}" "${ids[$i]}" "${groups[$i]}" "$rc" "$result" "$event_start"
  rm -f "$work/started/$i"
  if [[ $result == BLOCKED ]]; then write_evidence "$i" "$result" "$code" "$ms" "$reason"
  else write_evidence "$i" "$result" "$code" "$ms"; fi
}

# A task that never starts gets END without START: BLOCKED has exit null and no duration.
end_not_run() {
  runner_event_end "${ids[$1]}" "${ids[$1]}" "${groups[$1]}" "$3" "$2" - "${4:-}"
}

fail_fast_not_run=0; fail_fast_csv=''; fail_fast_tree=''; fail_fast_head=''
not_run_fail_fast() {
  local i="$1" trigger_id trigger_rc attempt=-
  read -r trigger_id trigger_rc < "$work/failfast.d/trigger" || return 1
  if [[ -z $fail_fast_head ]]; then
    fail_fast_head="$(git rev-parse HEAD 2>/dev/null)" || fail_fast_head=-
    [[ -n $fail_fast_head ]] || fail_fast_head=-
    fail_fast_tree="$(worktree_tree 2>/dev/null)" || fail_fast_tree=-
    [[ -n $fail_fast_tree ]] || fail_fast_tree=-
  fi
  if [[ ${CLAUDE_ISSUE_ATTEMPT_FENCE:-} =~ ^[a-z][a-z0-9-]*:[1-9][0-9]{0,8}:([^:[:space:]]+)$ ]]; then
    attempt="${BASH_REMATCH[1]}"
  fi
  : > "$out_dir/logs/${ids[$i]}.log"
  end_not_run "$i" BLOCKED - not_run_due_to_fail_fast
  write_evidence "$i" BLOCKED - 0 "not_run_due_to_fail_fast cause=$trigger_id exit=$trigger_rc run=${RUNNER_EVENTS_RUN_ID:--} attempt=$attempt head=$fail_fast_head tree=$fail_fast_tree"
  fail_fast_not_run=$((fail_fast_not_run+1))
  [[ -z $fail_fast_csv ]] || fail_fast_csv+=,
  fail_fast_csv+="${ids[$i]}"
}

for i in "${!ids[@]}"; do
  [[ ${groups[$i]} != parallel ]] || runner_event_queued "${ids[$i]}" "${ids[$i]}" parallel
done
for i in "${topo[@]}"; do
  [[ ${groups[$i]} != serial ]] || runner_event_queued "${ids[$i]}" "${ids[$i]}" serial
done

parallel_count=0; serial_count=0
if [[ -n $precheck_i ]]; then
  if [[ ${groups[$precheck_i]} == parallel ]]; then parallel_count=$((parallel_count+1))
  else serial_count=$((serial_count+1)); fi
  run_one "$precheck_i"
fi
for i in "${!ids[@]}"; do
  [[ $i != "$precheck_i" ]] || continue
  [[ ${groups[$i]} == parallel ]] || continue
  parallel_count=$((parallel_count+1))
  while (( $(jobs -pr | wc -l) >= jobs_n )); do wait -n 2>/dev/null || true; done
  if [[ $fail_fast_on == true && ${skippable[$i]:-} == true && -f $work/failfast.d/trigger ]]; then
    not_run_fail_fast "$i"
    continue
  fi
  run_one "$i" &
done
wait

for i in "${topo[@]}"; do
  [[ $i != "$precheck_i" ]] || continue
  [[ ${groups[$i]} == serial ]] || continue
  serial_count=$((serial_count+1))
  blocked_by=''
  if [[ ${depends[$i]} != - ]]; then
    IFS=, read -r -a deps <<< "${depends[$i]}"
    for dep in "${deps[@]}"; do
      if ! read_evidence "$out_dir/tasks/$dep.md" "$dep" || [[ $evidence_result != PASS ]]; then blocked_by="$dep"; break; fi
    done
  fi
  if [[ -n $blocked_by ]]; then
    : > "$out_dir/logs/${ids[$i]}.log"
    end_not_run "$i" BLOCKED -
    write_evidence "$i" BLOCKED - 0 "dependency $blocked_by"
  elif [[ ${kinds[$i]} == browser || ${kinds[$i]} == subagent ]]; then
    if ! read_evidence "$out_dir/tasks/${ids[$i]}.md" "${ids[$i]}"; then
      : > "$out_dir/logs/${ids[$i]}.log"
      end_not_run "$i" BLOCKED -
      write_evidence "$i" BLOCKED - 0 'external verifier required'
    else
      # Evidence recorded by an external verifier: its result, without a runner span.
      end_not_run "$i" "$evidence_result" "$evidence_exit"
    fi
  elif [[ $fail_fast_on == true && ${skippable[$i]:-} == true && -f $work/failfast.d/trigger ]]; then
    not_run_fail_fast "$i"
  else
    run_one "$i"
  fi
done

if (( fail_fast_not_run > 0 )); then
  read -r trigger_id trigger_rc < "$work/failfast.d/trigger"
  runner_event_fail_fast "$trigger_id" "$trigger_rc" "$fail_fast_csv"
fi

failed=0; blocked=0
for i in "${!ids[@]}"; do
  if read_evidence "$out_dir/tasks/${ids[$i]}.md" "${ids[$i]}"; then
    result="$evidence_result"; ms="$evidence_ms"
  else result=BLOCKED; ms=0; fi
  [[ $result != FAIL ]] || failed=$((failed+1))
  [[ $result != BLOCKED ]] || blocked=$((blocked+1))
  printf '%s %s group=%s %sms\n' "$result" "${ids[$i]}" "${groups[$i]}" "$ms"
done
# RUN_END and timing.json precede aggregate.md, so a waiter that sees the
# aggregate also sees the timing; the run exit mirrors aggregate's verdict.
run_rc=0
(( blocked == 0 && ${#ids[@]} > 0 )) || run_rc=7
(( failed == 0 )) || run_rc=1
runner_events_finish "$run_rc"
events_report
aggregate; rc=$?
printf 'verify-tasks: tasks=%s parallel=%s serial=%s failed=%s blocked=%s jobs=%s\n' \
  "${#ids[@]}" "$parallel_count" "$serial_count" "$failed" "$blocked" "$jobs_n"
events_line='-' timing_line='-' total_wall=null
if [[ -n $RUNNER_EVENTS_RUN_DIR && -f $out_dir/timing.json ]]; then
  events_line="$RUNNER_EVENTS_RUN_DIR" timing_line="$out_dir/timing.json"
  total_wall="$(jq -r '.total_wall_ms // "null"' "$out_dir/timing.json" 2>/dev/null | tr -d '\r')" || total_wall=null
  [[ -n $total_wall ]] || total_wall=null
fi
printf 'verify-tasks: events=%s timing=%s total_wall_ms=%s\n' "$events_line" "$timing_line" "$total_wall"
if [[ $fail_fast_on == true ]]; then
  trigger_id=-
  if [[ -f $work/failfast.d/trigger ]]; then read -r trigger_id trigger_rc < "$work/failfast.d/trigger"; fi
  printf 'verify-tasks: fail_fast=on trigger=%s not_run=%s\n' "$trigger_id" "$fail_fast_not_run"
fi
exit "$rc"
