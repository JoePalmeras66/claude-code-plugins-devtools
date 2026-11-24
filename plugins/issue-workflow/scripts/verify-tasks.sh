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
platform_mode="$(verify_task_platform)" || usage
case "$platform_mode" in native|wsl|require-wsl) ;; *) usage ;; esac

declare -a ids=() criteria=() kinds=() commands=() depends=() mutates=() groups=() reasons=() topo=() platforms=() platform_reasons=() fallback_reasons=()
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

if [[ $platform_mode != native ]]; then
  repo_root="$(git rev-parse --show-toplevel 2>/dev/null)" || exit 3
  for i in "${!ids[@]}"; do
    platforms[$i]=native; platform_reasons[$i]=''
    if [[ ${kinds[$i]} != test ]]; then platform_reasons[$i]=kind
    elif [[ ${mutates[$i]} != no ]]; then platform_reasons[$i]=mutates
    elif [[ ${reasons[$i]} == mutating-command ]]; then platform_reasons[$i]=ineligible_command
    elif [[ ${commands[$i]} =~ ^bash[\ ]([A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*)\.sh$ ]]; then
      script_path="${BASH_REMATCH[1]}.sh"
      if [[ $script_path == *..* || ! -f $repo_root/$script_path ]]; then platform_reasons[$i]=ineligible_command
      elif grep -Eq '^# issue-workflow: windows-only( \(.*\))?[[:space:]]*$' "$repo_root/$script_path"; then platform_reasons[$i]=windows_only
      else platforms[$i]=wsl; fi
    else platform_reasons[$i]=ineligible_command; fi
  done
else
  for i in "${!ids[@]}"; do platforms[$i]=native; done
fi

if [[ $action == classify ]]; then
  for i in "${!ids[@]}"; do
    if [[ ${groups[$i]} == parallel ]]; then printf 'parallel %s' "${ids[$i]}"
    else printf 'serial %s reason=%s' "${ids[$i]}" "${reasons[$i]}"; fi
    if [[ $platform_mode != native ]]; then
      printf ' platform=%s' "${platforms[$i]}"
      [[ -z ${platform_reasons[$i]} ]] || printf ' platform_reason=%s' "${platform_reasons[$i]}"
    fi
    printf '\n'
  done
  exit 0
fi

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

fail_fast_on=false
if [[ $action == run ]] && verify_task_fail_fast_enabled; then fail_fast_on=true; fi
shared_on=false
if [[ $action == run ]] && verify_task_shared_evidence_enabled; then shared_on=true; fi
declare -a shared_leader=() shared_members=() shared_eligible=()
shared_groups=0 shared_member_count=0
if [[ $shared_on == true ]]; then
  for i in "${topo[@]}"; do
    [[ ${ids[$i]} =~ ^AC-[1-9][0-9]*(\.[A-Za-z0-9_-]+)?$ ]] || continue
    [[ ${kinds[$i]} == test || ${kinds[$i]} == command ]] || continue
    [[ ${mutates[$i]} == no && ${depends[$i]} == - && -z ${edges[${ids[$i]}]:-} ]] || continue
    [[ ${reasons[$i]} != mutating-command && ${reasons[$i]} != serial-only ]] || continue
    [[ ! ${commands[$i]} =~ $mutation_re ]] || continue
    read -r first rest <<< "${commands[$i]}"
    if [[ $first == bash ]]; then read -r first rest <<< "$rest"; fi
    if [[ -f $first ]] && grep -q '^# issue-workflow: serial-only' "$first"; then continue; fi
    shared_eligible[$i]=true
    leader=''
    for j in "${topo[@]}"; do
      [[ $j == "$i" ]] && break
      [[ ${shared_eligible[$j]:-} == true ]] || continue
      [[ ${commands[$j]} == "${commands[$i]}" ]] || continue
      leader="${shared_leader[$j]:-$j}"
      break
    done
    [[ -n $leader ]] || continue
    if [[ -z ${shared_members[$leader]:-} ]]; then shared_groups=$((shared_groups+1)); fi
    shared_leader[$i]="$leader"
    shared_members[$leader]="${shared_members[$leader]:+${shared_members[$leader]},}${ids[$i]}"
    shared_member_count=$((shared_member_count+1))
  done
fi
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

# Exactly one table row is accepted. Metadata stays outside the table.
read_evidence_raw() {
  local file="$1" expected="$2" line n=0 seen_platform=false seen_backend=false seen_fallback=false seen_snapshot=false
  evidence_result='' evidence_ms='' evidence_exit='' evidence_log='' evidence_shared='' evidence_members='' evidence_fingerprint=''
  evidence_platform='' evidence_backend='' evidence_fallback='' evidence_snapshot=''
  [[ -r $file ]] || return 1
  while IFS= read -r line || [[ -n $line ]]; do
    line="${line%$'\r'}"
    case "$line" in
      'Shared: '*) [[ -z $evidence_shared ]] || return 1; evidence_shared="${line#Shared: }"; [[ -n $evidence_shared ]] || return 1; continue ;;
      'Shared-Members: '*) [[ -z $evidence_members ]] || return 1; evidence_members="${line#Shared-Members: }"; [[ -n $evidence_members ]] || return 1; continue ;;
      'Fingerprint: '*) [[ -z $evidence_fingerprint ]] || return 1; evidence_fingerprint="${line#Fingerprint: }"; [[ -n $evidence_fingerprint ]] || return 1; continue ;;
      'Platform: '*) [[ $seen_platform == false ]] || return 1; seen_platform=true; evidence_platform="${line#Platform: }"; [[ $evidence_platform == native || $evidence_platform == wsl ]] || return 1; continue ;;
      'Backend: '*) [[ $seen_backend == false ]] || return 1; seen_backend=true; evidence_backend="${line#Backend: }"; [[ $evidence_backend == git-bash || $evidence_backend == wsl:* ]] || return 1; continue ;;
      'Fallback-Reason: '*) [[ $seen_fallback == false ]] || return 1; seen_fallback=true; evidence_fallback="${line#Fallback-Reason: }"; [[ $evidence_fallback =~ ^[a-z_]+$ ]] || return 1; continue ;;
      'Snapshot: '*) [[ $seen_snapshot == false ]] || return 1; seen_snapshot=true; evidence_snapshot="${line#Snapshot: }"; [[ -n $evidence_snapshot ]] || return 1; continue ;;
    esac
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
        evidence_result="${f[6]}"; evidence_ms="${f[5]}"; evidence_exit="${f[4]}"; evidence_log="${f[8]}" ;;
      *) return 1 ;;
    esac
    n=$((n + 1))
  done < "$file"
  [[ $n == 3 ]]
}

read_evidence() {
  local file="$1" expected="$2" leader member_result member_exit member_fp member_log member_platform member_backend member_fallback member_snapshot
  read_evidence_raw "$file" "$expected" || return 1
  [[ -n $evidence_shared ]] || return 0
  [[ -n ${index[$evidence_shared]+x} && -n $evidence_fingerprint ]] || return 1
  [[ -z $evidence_members ]] || return 1
  leader="$evidence_shared" member_result="$evidence_result" member_exit="$evidence_exit" member_fp="$evidence_fingerprint"
  member_log="$evidence_log"
  member_platform="$evidence_platform" member_backend="$evidence_backend" member_fallback="$evidence_fallback" member_snapshot="$evidence_snapshot"
  [[ ${commands[${index[$leader]}]} == "${commands[${index[$expected]}]}" ]] || return 1
  read_evidence_raw "$out_dir/tasks/$leader.md" "$leader" || return 1
  [[ -z $evidence_shared && -n $evidence_members && $evidence_fingerprint == "$member_fp" ]] || return 1
  [[ $evidence_result == "$member_result" && $evidence_exit == "$member_exit" ]] || return 1
  [[ $evidence_platform == "$member_platform" && $evidence_backend == "$member_backend" && $evidence_fallback == "$member_fallback" && $evidence_snapshot == "$member_snapshot" ]] || return 1
  [[ $member_log == "$out_dir/logs/$leader.log" ]] || return 1
  [[ ,$evidence_members, == *,$expected,* ]] || return 1
  evidence_result="$member_result"; evidence_exit="$member_exit"; evidence_fingerprint="$member_fp"
}

write_evidence() {
  local i="$1" result="$2" code="$3" ms="$4" reason="${5:-}" log_id="${6:-${ids[$1]}}" shared="${7:-}" fp="${8:-}" members="${9:-}" file tmp
  file="$out_dir/tasks/${ids[$i]}.md"
  tmp="$(mktemp "$out_dir/tasks/.${ids[$i]}.XXXXXX")" || return 1
  {
    printf '| Id | Criterion | Kind | Command | Exit | Ms | Result | Group | Log |\n'
    printf '|---|---|---|---|---|---|---|---|---|\n'
    printf '| %s | %s | %s | %s | %s | %s | %s | %s | %s |\n' \
      "${ids[$i]}" "${criteria[$i]}" "${kinds[$i]}" "${commands[$i]}" "$code" "$ms" "$result" "${groups[$i]}" "$out_dir/logs/$log_id.log"
    [[ -z $reason ]] || printf 'Reason: %s\n' "$reason"
    [[ -z $shared ]] || printf 'Shared: %s\n' "$shared"
    [[ -z $fp ]] || printf 'Fingerprint: %s\n' "$fp"
    [[ -z $members ]] || printf 'Shared-Members: %s\n' "$members"
    if [[ $platform_mode != native ]]; then
      printf 'Platform: %s\n' "${platforms[$i]}"
      if [[ ${platforms[$i]} == wsl ]]; then
        printf 'Backend: wsl:%s\n' "$wsl_distro"
        [[ -z $wsl_snapshot ]] || printf 'Snapshot: %s\n' "$wsl_snapshot"
      else
        printf 'Backend: git-bash\n'
      fi
      [[ -z ${fallback_reasons[$i]:-} ]] || printf 'Fallback-Reason: %s\n' "${fallback_reasons[$i]}"
    fi
  } > "$tmp"
  mv -f "$tmp" "$file" || return
  progress_note test
}

aggregate() {
  local i result pass=0 fail=0 blocked=0 fail_fast_not_run=0 shared_count=0 wsl_drift=0 verdict tmp current_head='' current_tree='' current_config='' snapshot_head snapshot_tree snapshot_config
  mkdir -p "$out_dir" || return 3
  tmp="$(mktemp "$out_dir/.aggregate.XXXXXX")" || return 3
  {
    printf '| Id | Result | Evidence |\n|---|---|---|\n'
    for i in "${!ids[@]}"; do
      result=BLOCKED
      if read_evidence "$out_dir/tasks/${ids[$i]}.md" "${ids[$i]}"; then
        result="$evidence_result"
        if [[ $evidence_platform == wsl ]]; then
          if [[ -z $current_head ]]; then
            current_head="$(git rev-parse --verify HEAD 2>/dev/null)" || current_head=-
            current_tree="$(worktree_tree 2>/dev/null)" || current_tree=-
            current_config="$(config_fingerprint 2>/dev/null)" || current_config=-
          fi
          if [[ $evidence_snapshot =~ ^head=([0-9a-f]{40,64})[[:space:]]tree=([0-9a-f]{40,64})[[:space:]]config=([0-9a-f]{40,64})[[:space:]]attempt=([^[:space:]]+)$ ]]; then
            snapshot_head="${BASH_REMATCH[1]}" snapshot_tree="${BASH_REMATCH[2]}" snapshot_config="${BASH_REMATCH[3]}"
            if [[ $snapshot_head != "$current_head" || $snapshot_tree != "$current_tree" || $snapshot_config != "$current_config" ]]; then result=BLOCKED; wsl_drift=$((wsl_drift+1)); fi
          else result=BLOCKED; wsl_drift=$((wsl_drift+1)); fi
        fi
      elif [[ -r $out_dir/tasks/${ids[$i]}.md ]] && grep -q '^Platform: wsl$' "$out_dir/tasks/${ids[$i]}.md"; then
        wsl_drift=$((wsl_drift+1))
      fi
      if [[ -r $out_dir/tasks/${ids[$i]}.md ]] && grep -q '^Shared: ' "$out_dir/tasks/${ids[$i]}.md"; then shared_count=$((shared_count+1)); fi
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
    (( shared_count == 0 )) || printf 'SHARED: %s\n' "$shared_count"
    (( fail_fast_not_run == 0 )) || printf 'FAIL_FAST_NOT_RUN: %s\n' "$fail_fast_not_run"
    (( wsl_drift == 0 )) || printf 'WSL_DRIFT: %s\n' "$wsl_drift"
  } > "$tmp"
  mv -f "$tmp" "$out_dir/aggregate.md"
  case "$verdict" in PASS) return 0;; FAIL) return 1;; BLOCKED) return 7;; esac
}

if [[ $action == aggregate ]]; then aggregate; exit $?; fi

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
if [[ -n $precheck_i && -n ${shared_leader[$precheck_i]:-} ]]; then precheck_i="${shared_leader[$precheck_i]}"; fi

mkdir -p "$out_dir/tasks" "$out_dir/logs" || exit 3
tmp_base="${TMPDIR:-${TEMP:-/tmp}}"
if [[ $tmp_base == *\\* || $tmp_base == [A-Za-z]:* ]] && command -v cygpath >/dev/null 2>&1; then tmp_base="$(cygpath -u "$tmp_base")"; fi
work="$(mktemp -d "$tmp_base/verify-tasks.XXXXXX")" || exit 3
mkdir -p "$work/started" "$work/blocked" || exit 3
wsl_backend="$script_dir/wsl-tasks.sh" wsl_session="$work/wsl-session" wsl_distro="${CLAUDE_ISSUE_WSL_DISTRO:-Ubuntu}" wsl_snapshot='' wsl_stage_reason=''
wsl_requested=0
for i in "${!ids[@]}"; do [[ ${platforms[$i]} != wsl ]] || wsl_requested=$((wsl_requested+1)); done
cleanup() {
  local pids
  pids="$(jobs -pr)"; [[ -z $pids ]] || kill $pids 2>/dev/null || true
  if (( wsl_requested > 0 )); then bash "$wsl_backend" cleanup --session-dir "$wsl_session" >/dev/null 2>&1 || true; fi
  rm -rf -- "${work:?}"
}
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
    if [[ $platform_mode == native ]]; then runner_event_end "${ids[$i]}" "${ids[$i]}" "${groups[$i]}" "$code" "$status" "${start:--}"
    else runner_event_end "${ids[$i]}" "${ids[$i]}" "${groups[$i]}" "$code" "$status" "${start:--}" '' "${platforms[$i]}" "$(task_backend "$i")" "${fallback_reasons[$i]:-}"; fi
  done
  if (( wsl_requested > 0 )); then bash "$wsl_backend" cleanup --session-dir "$wsl_session" >/dev/null 2>&1 || true; fi
  runner_events_finish "$code" "$status"
  events_report
  exit "$code"
}
trap cleanup EXIT
trap 'on_signal INT 130' INT
trap 'on_signal TERM 143' TERM

task_backend() {
  if [[ ${platforms[$1]} == wsl ]]; then printf 'wsl:%s' "$wsl_distro"; else printf 'git-bash'; fi
}
task_end() {
  local i="$1" code="$2" result="$3" start="$4" reason="${5:-}"
  if [[ $platform_mode == native ]]; then
    if (( $# >= 5 )); then runner_event_end "${ids[$i]}" "${ids[$i]}" "${groups[$i]}" "$code" "$result" "$start" "$reason"
    else runner_event_end "${ids[$i]}" "${ids[$i]}" "${groups[$i]}" "$code" "$result" "$start"; fi
  else runner_event_end "${ids[$i]}" "${ids[$i]}" "${groups[$i]}" "$code" "$result" "$start" "$reason" "${platforms[$i]}" "$(task_backend "$i")" "${fallback_reasons[$i]:-}"; fi
}

if (( wsl_requested > 0 )); then
  stage_output="$(bash "$wsl_backend" stage --session-dir "$wsl_session" --log-dir "$out_dir/logs")"
  stage_rc=$?
  if (( stage_rc != 0 )); then
    if [[ $stage_output == 'WSL_TASKS_UNAVAILABLE: '* ]]; then wsl_stage_reason="${stage_output#WSL_TASKS_UNAVAILABLE: }"
    else wsl_stage_reason=staging_failed; fi
    [[ $wsl_stage_reason =~ ^[a-z_]+$ ]] || wsl_stage_reason=staging_failed
    if [[ $platform_mode == wsl ]]; then
      for i in "${!ids[@]}"; do
        if [[ ${platforms[$i]} == wsl ]]; then platforms[$i]=native; fallback_reasons[$i]="$wsl_stage_reason"; fi
      done
    fi
  else
    session_head='' session_tree='' session_config='' session_attempt=''
    while IFS='=' read -r key value; do
      case "$key" in
        HEAD) session_head="$value" ;;
        TREE) session_tree="$value" ;;
        CONFIG) session_config="$value" ;;
        ATTEMPT) session_attempt="$value" ;;
        DISTRO) wsl_distro="$value" ;;
      esac
    done < "$wsl_session/session"
    wsl_snapshot="head=${session_head:--} tree=${session_tree:--} config=${session_config:--} attempt=${session_attempt:--}"
  fi
fi

shared_fingerprint() {
  local head tree config
  head="$(git rev-parse --verify HEAD 2>/dev/null)" || head=unavailable
  tree="$(worktree_tree 2>/dev/null)" || tree=unavailable
  config="$(config_fingerprint 2>/dev/null)" || config=unavailable
  {
    printf 'HEAD: %s\nTREE: %s\nCONFIG_FINGERPRINT: %s\nCOMMAND: %s\n' "$head" "$tree" "$config" "$1"
    env | LC_ALL=C sort | grep '^CLAUDE_ISSUE_' || true
  } | git hash-object --stdin
}

run_one() {
  local i="$1" start rc ms result event_start reason='' blocked_file code fp='' after_fp='' member member_result member_code member_reason exec_output check_output check_rc
  if [[ ${platforms[$i]} == wsl && -n $wsl_stage_reason ]]; then
    : > "$out_dir/logs/${ids[$i]}.log"
    end_not_run "$i" BLOCKED - "wsl_$wsl_stage_reason"
    write_evidence "$i" BLOCKED - 0 "wsl_$wsl_stage_reason"
    if [[ -n ${shared_members[$i]:-} ]]; then
      IFS=, read -r -a members <<< "${shared_members[$i]}"
      for member in "${members[@]}"; do
        local mi="${index[$member]}"
        platforms[$mi]="${platforms[$i]}"
        end_not_run "$mi" BLOCKED - "wsl_$wsl_stage_reason"
        write_evidence "$mi" BLOCKED - 0 "wsl_$wsl_stage_reason" "${ids[$i]}"
      done
    fi
    return 0
  fi
  mkdir -p "$work/tmp/${ids[$i]}"
  blocked_file="$work/blocked/${ids[$i]}"
  if [[ -n ${shared_members[$i]:-} ]]; then fp="$(shared_fingerprint "${commands[$i]}")" || fp=unavailable; fi
  runner_event_start "${ids[$i]}" "${ids[$i]}" "${groups[$i]}"
  event_start="$_RE_NOW"
  printf '%s\n' "$event_start" > "$work/started/$i"
  start="$(now_ms)"
  if [[ ${platforms[$i]} == wsl ]]; then
    script_path="${commands[$i]#bash }"
    exec_output="$(bash "$wsl_backend" exec --session-dir "$wsl_session" --id "${ids[$i]}" --log "$out_dir/logs/${ids[$i]}.log" --blocked-file "$blocked_file" --script "$script_path")"
    rc=$?
    if (( rc == 69 )); then
      if [[ $exec_output == 'WSL_TASKS_UNAVAILABLE: '* ]]; then reason="wsl_${exec_output#WSL_TASKS_UNAVAILABLE: }"
      else reason=wsl_staging_failed; fi
      [[ $reason =~ ^wsl_[a-z_]+$ ]] || reason=wsl_staging_failed
    fi
    check_output="$(bash "$wsl_backend" check --session-dir "$wsl_session")"
    check_rc=$?
  else
    TMPDIR="$work/tmp/${ids[$i]}" VERIFY_TASK_BLOCKED_FILE="$blocked_file" bash -c "${commands[$i]}" >"$out_dir/logs/${ids[$i]}.log" 2>&1 </dev/null
    rc=$?
    check_rc=0
  fi
  ms=$(( $(now_ms) - start ))
  result=PASS; (( rc == 0 )) || result=FAIL
  code="$rc"
  if [[ ${platforms[$i]} == wsl && $rc == 69 ]]; then result=BLOCKED; code=-; fi
  if (( rc != 0 )) && [[ -f $blocked_file ]]; then
    reason="$(< "$blocked_file")"
    while [[ $reason == *$'\r' ]]; do reason="${reason%$'\r'}"; done
    if [[ $reason =~ ^[a-z_]+$ ]]; then result=BLOCKED; code=-; fi
  fi
  if [[ ${platforms[$i]} == wsl && $check_rc != 0 ]]; then
    result=BLOCKED; code=-
    if (( check_rc == 5 )); then reason=wsl_snapshot_drift
    elif [[ $check_output == 'WSL_TASKS_UNAVAILABLE: '* ]]; then reason="wsl_${check_output#WSL_TASKS_UNAVAILABLE: }"
    else reason=wsl_staging_failed; fi
  fi
  if [[ $fail_fast_on == true && $result == FAIL ]] && (( rc >= 1 && rc <= 123 )); then
    if mkdir "$work/failfast.d" 2>/dev/null; then
      printf '%s %s\n' "${ids[$i]}" "$rc" > "$work/failfast.d/trigger"
    fi
  fi
  if [[ $platform_mode == native ]]; then task_end "$i" "$rc" "$result" "$event_start"
  else task_end "$i" "$rc" "$result" "$event_start" "$reason"; fi
  rm -f "$work/started/$i"
  if [[ -n ${shared_members[$i]:-} ]]; then
    after_fp="$(shared_fingerprint "${commands[$i]}")" || after_fp=unavailable
    write_evidence "$i" "$result" "$code" "$ms" "$reason" "${ids[$i]}" '' "$fp" "${shared_members[$i]}"
    IFS=, read -r -a members <<< "${shared_members[$i]}"
    for member in "${members[@]}"; do
      local mi="${index[$member]}"
      platforms[$mi]="${platforms[$i]}"; fallback_reasons[$mi]="${fallback_reasons[$i]:-}"
      member_result="$result" member_code="$code" member_reason=''
      if [[ $fp != "$after_fp" ]]; then member_result=BLOCKED; member_code=-; member_reason=shared_fingerprint_drift
      elif [[ $result == BLOCKED ]]; then member_result=BLOCKED; member_code=-; member_reason=shared_leader_blocked; fi
      end_not_run "$mi" "$member_result" "$member_code"
      write_evidence "$mi" "$member_result" "$member_code" "$ms" "$member_reason" "${ids[$i]}" "${ids[$i]}" "$fp"
    done
  elif [[ $result == BLOCKED ]]; then write_evidence "$i" "$result" "$code" "$ms" "$reason"
  else write_evidence "$i" "$result" "$code" "$ms"; fi
}

# A task that never starts gets END without START: BLOCKED has exit null and no duration.
end_not_run() {
  task_end "$1" "$3" "$2" - "${4:-}"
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
  [[ -z ${shared_leader[$i]:-} ]] || continue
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
  [[ -z ${shared_leader[$i]:-} ]] || continue
  blocked_by=''
  if [[ ${depends[$i]} != - ]]; then
    IFS=, read -r -a deps <<< "${depends[$i]}"
    for dep in "${deps[@]}"; do
      if ! read_evidence "$out_dir/tasks/$dep.md" "$dep" || [[ $evidence_result != PASS ]]; then blocked_by="$dep"; break; fi
    done
  fi
  if [[ ${platforms[$i]} == wsl && -n $wsl_stage_reason ]]; then
    run_one "$i"
  elif [[ -n $blocked_by ]]; then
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

failed=0; blocked=0; platform_wsl=0; platform_native=0; platform_fallback=0; platform_wsl_blocked=0
summary_head='' summary_tree='' summary_config=''
for i in "${!ids[@]}"; do
  if read_evidence "$out_dir/tasks/${ids[$i]}.md" "${ids[$i]}"; then
    result="$evidence_result"; ms="$evidence_ms"
    if [[ $platform_mode != native ]]; then
      if [[ $evidence_platform == wsl ]]; then
        if [[ -z $summary_head ]]; then
          summary_head="$(git rev-parse --verify HEAD 2>/dev/null)" || summary_head=-
          summary_tree="$(worktree_tree 2>/dev/null)" || summary_tree=-
          summary_config="$(config_fingerprint 2>/dev/null)" || summary_config=-
        fi
        if [[ $evidence_snapshot =~ ^head=([0-9a-f]{40,64})[[:space:]]tree=([0-9a-f]{40,64})[[:space:]]config=([0-9a-f]{40,64})[[:space:]]attempt=([^[:space:]]+)$ ]]; then
          if [[ ${BASH_REMATCH[1]} != "$summary_head" || ${BASH_REMATCH[2]} != "$summary_tree" || ${BASH_REMATCH[3]} != "$summary_config" ]]; then result=BLOCKED; fi
        else result=BLOCKED; fi
        platform_wsl=$((platform_wsl+1))
        [[ $result != BLOCKED ]] || platform_wsl_blocked=$((platform_wsl_blocked+1))
      else platform_native=$((platform_native+1)); fi
      [[ -z $evidence_fallback ]] || platform_fallback=$((platform_fallback+1))
    fi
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
if [[ $shared_on == true ]]; then printf 'verify-tasks: shared_evidence=on groups=%s members=%s\n' "$shared_groups" "$shared_member_count"
else printf 'verify-tasks: shared_evidence=off\n'; fi
printf 'verify-tasks: tasks=%s parallel=%s serial=%s failed=%s blocked=%s jobs=%s\n' \
  "${#ids[@]}" "$parallel_count" "$serial_count" "$failed" "$blocked" "$jobs_n"
if [[ $platform_mode != native ]]; then
  distro_line=-
  (( wsl_requested == 0 )) || distro_line="$wsl_distro"
  printf 'verify-tasks: platform=%s wsl=%s native=%s fallback=%s wsl_blocked=%s distro=%s\n' \
    "$platform_mode" "$platform_wsl" "$platform_native" "$platform_fallback" "$platform_wsl_blocked" "$distro_line"
fi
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
