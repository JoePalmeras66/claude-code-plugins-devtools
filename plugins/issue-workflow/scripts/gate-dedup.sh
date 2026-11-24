#!/usr/bin/env bash
# Prove that selected focused tests are exactly the local full gate's test set.
set -euo pipefail
export LC_ALL=C
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
. "$script_dir/config.sh"

usage() { echo 'usage: gate-dedup.sh prove --selection FILE --inventory JSON --tasks FILE --full-gate FILE --out FILE | apply --tasks FILE --dedup FILE | reconcile --dedup FILE --gate-log FILE --full-gate-result PASS|FAIL|SKIPPED --out FILE' >&2; exit 64; }
malformed() { [[ -z ${scratch:-} || -d $scratch ]] || { echo "gate-dedup: scratch directory vanished: $scratch" >&2; exit 3; }; echo "gate-dedup: malformed $1" >&2; exit 3; }
trim() { local x="$1"; x="${x#"${x%%[![:space:]]*}"}"; x="${x%"${x##*[![:space:]]}"}"; printf '%s' "$x"; }
field() { sed -n "s/^$2: //p" "$1" | tr -d '\r'; }
sha() { [[ $1 =~ ^[0-9a-f]{40}$ ]]; }
atomic() { local target="$1" source="$2" temp; temp="$(mktemp "$(dirname -- "$target")/.gate-dedup.XXXXXX")" || return 1; cp -- "$source" "$temp" && mv -f -- "$temp" "$target" || { rm -f -- "$temp"; return 1; }; }
[[ $# -gt 0 ]] || usage
action="$1"; shift
case "$action" in prove|apply|reconcile) ;; *) usage ;; esac
declare -A opts=()
while (( $# )); do
  [[ $# -ge 2 && -n $2 && -z ${opts[$1]+x} ]] || usage
  case "$action:$1" in
    prove:--selection|prove:--inventory|prove:--tasks|prove:--full-gate|prove:--out|apply:--tasks|apply:--dedup|reconcile:--dedup|reconcile:--gate-log|reconcile:--full-gate-result|reconcile:--out) opts[$1]="$2" ;;
    *) usage ;;
  esac
  shift 2
done
case "$action" in
  prove) [[ ${#opts[@]} == 5 ]] || usage ;;
  apply) [[ ${#opts[@]} == 2 ]] || usage ;;
  reconcile) [[ ${#opts[@]} == 4 ]] || usage; case "${opts[--full-gate-result]}" in PASS|FAIL|SKIPPED) ;; *) usage ;; esac ;;
esac
# Scratch lives beside the caller-owned output, never under TMPDIR: under
# parallel load a task's TMPDIR scratch dir vanished mid-run (issue 401).
case "$action" in apply) anchor="${opts[--tasks]}" ;; *) anchor="${opts[--out]}" ;; esac
scratch="$(mktemp -d "$(dirname -- "$anchor")/.gate-dedup-scratch.XXXXXX" 2>/dev/null)" || { echo 'gate-dedup: cannot create a scratch directory beside the output' >&2; exit 3; }
trap 'rm -rf -- "$scratch"' EXIT

read_dedup() {
  local doc="$1" line task file group
  [[ -r $doc ]] || malformed dedup
  declare -ga tasks=() files=() groups=()
  declare -gA by_task=() by_file=()
  [[ "$(field "$doc" HEAD | wc -l)" == 1 && "$(field "$doc" SET_HASH | wc -l)" == 1 ]] || malformed dedup
  bound_head="$(field "$doc" HEAD)"; bound_tree="$(field "$doc" TREE)"
  bound_config="$(field "$doc" CONFIG_FINGERPRINT)"; bound_set="$(field "$doc" SET_HASH)"
  sha "$bound_head" && sha "$bound_tree" && sha "$bound_config" && sha "$bound_set" || malformed dedup
  grep -Fqx '| Task | File | Group |' "$doc" || malformed dedup
  while IFS= read -r line || [[ -n $line ]]; do
    line="${line%$'\r'}"
    [[ $line == '| SEL-'* ]] || continue
    IFS='|' read -r _ task file group _ <<< "$line"
    task="$(trim "$task")"; file="$(trim "$file")"; group="$(trim "$group")"
    [[ $task =~ ^SEL-[A-Za-z0-9_.-]+$ && $file =~ ^[A-Za-z0-9_./-]+$ && ( $group == parallel || $group == serial ) ]] || malformed dedup
    [[ -z ${by_task[$task]+x} && -z ${by_file[$file]+x} ]] || malformed dedup
    by_task[$task]="$file"; by_file[$file]="$task"; tasks+=("$task"); files+=("$file"); groups+=("$group")
  done < "$doc"
  (( ${#tasks[@]} > 0 )) || malformed dedup
  [[ "$(field "$doc" FILES)" == "${#tasks[@]}" ]] || malformed dedup
  printf '%s\n' "${files[@]}" | sort > "$scratch/set"
  [[ "$(git hash-object "$scratch/set" | tr -d '\r')" == "$bound_set" ]] || malformed dedup
}

if [[ $action == prove ]]; then
  selection="${opts[--selection]}"; inventory="${opts[--inventory]}"; task_file="${opts[--tasks]}"
  gate_file="${opts[--full-gate]}"; out="${opts[--out]}"
  for f in "$selection" "$inventory" "$task_file" "$gate_file"; do [[ -r $f ]] || malformed input; done
  reason=shared_gate; head="$(git rev-parse --verify HEAD 2>/dev/null | tr -d '\r')" || malformed repository
  tree="$(field "$gate_file" TREE)"; config="$(field "$gate_file" CONFIG_FINGERPRINT)"
  gate_cmd="$(full_gate_command 2>/dev/null | tr -d '\r')" || gate_cmd=''
  if ! gate_dedup_enabled; then reason=disabled
  elif [[ "$(head -n 1 "$selection" | tr -d '\r')" != SELECTION=all || "$(field "$selection" NOT_SELECTED)" != 0 ]]; then reason=selection_not_all
  elif [[ "$(field "$gate_file" FULL_GATE_DECISION)" != local_required ]]; then reason=decision_not_local
  elif [[ "$(field "$gate_file" BRANCH_TARGET)" == release ]]; then reason=release_target
  elif ! sha "$head" || [[ "$(field "$selection" HEAD)" != "$head" || "$(field "$gate_file" HEAD)" != "$head" ]]; then reason=head_drift
  elif ! sha "$tree" || [[ "$(bash "$script_dir/full-gate-policy.sh" tree 2>/dev/null | tr -d '\r')" != "TREE: $tree" ]]; then reason=tree_drift
  elif ! sha "$config" || [[ "$(bash "$script_dir/full-gate-policy.sh" fingerprint 2>/dev/null | tr -d '\r')" != "CONFIG_FINGERPRINT: $config" ]]; then reason=config_drift
  else
    # A word-only command is deliberately parsed without eval or shell expansion.
    if [[ ! $gate_cmd =~ ^bash[[:space:]]+[^[:space:]\;\&\|\$\`\"\'\<\>\(\)\{\}]+/parallel-gate\.sh([[:space:]]+[^[:space:]\;\&\|\$\`\"\'\<\>\(\)\{\}]+)+$ ]]; then
      reason=gate_command_unprovable
    else
      read -r -a words <<< "$gate_cmd"
      gate_script="${words[1]}"
      if [[ "$(cd -- "$(dirname -- "$gate_script")" 2>/dev/null && pwd -P)" != "$script_dir" ]]; then reason=gate_command_unprovable; fi
      declare -a gate_args=()
      if [[ $reason == shared_gate ]]; then
        for word in "${words[@]:2}"; do
          if [[ $word == -* || $word == *'#'* || $word == *'!'* || $word == *'~'* || $word == *'\\'* ]]; then reason=gate_command_unprovable; break; fi
          if [[ $word == *'*'* || $word == *'?'* || $word == *'['* ]]; then
            mapfile -t expanded < <(compgen -G "$word" | sort)
            (( ${#expanded[@]} )) || { reason=coverage_mismatch; break; }
            gate_args+=("${expanded[@]}")
          else gate_args+=("$word"); fi
        done
      fi
    fi
    if [[ $reason == shared_gate ]]; then
      jq -er '.tests | if type == "array" and length > 0 then .[] | [.id, .adapter, .command.capability, (.command.args // ""), (if .command | has("explicit") then "explicit" else "implicit" end)] | @tsv else error("tests") end' "$inventory" 2>/dev/null | tr -d '\r' > "$scratch/inventory" || malformed inventory
      while IFS=$'\t' read -r id adapter capability args explicit; do
        if [[ $adapter != shell-internal || $capability != verify.focused || $explicit != implicit ]]; then reason=dynamic_collection; break; fi
      done < "$scratch/inventory"
    fi
    declare -A selected=() inventory_ids=() listed=() groups_map=()
    if [[ $reason == shared_gate ]]; then
      while IFS=$'\t' read -r id adapter capability args explicit; do
        [[ -z ${inventory_ids[$id]+x} ]] || { reason=dynamic_collection; break; }
        inventory_ids[$id]=1
      done < "$scratch/inventory"
    fi
    if [[ $reason == shared_gate ]]; then
      while IFS= read -r line || [[ -n $line ]]; do
        line="${line%$'\r'}"; [[ $line == '| SEL-'* ]] || continue
        IFS='|' read -r _ task criterion kind command depends mutates _ <<< "$line"
        task="$(trim "$task")"; kind="$(trim "$kind")"; command="$(trim "$command")"; depends="$(trim "$depends")"; mutates="$(trim "$mutates")"
        if [[ ! $task =~ ^SEL-[A-Za-z0-9_.-]+$ || $kind != test || $depends != - || $mutates != no || ! $command =~ ^bash[[:space:]]+[^[:space:]]+$ ]]; then reason=command_not_equivalent; break; fi
        file="${command#bash }"
        if [[ ! $file =~ ^[A-Za-z0-9_./-]+$ || -n ${selected[$file]+x} ]]; then reason=command_not_equivalent; break; fi
        selected[$file]="$task"
      done < "$task_file"
    fi
    if [[ $reason == shared_gate ]]; then
      for file in "${!selected[@]}"; do
        id="${selected[$file]#SEL-}"
        [[ -n ${inventory_ids[$id]+x} ]] || { reason=coverage_mismatch; break; }
        args="$(awk -F '\t' -v id="$id" '$1==id {print $4}' "$scratch/inventory")"
        [[ $args == "$file" ]] || { reason=command_not_equivalent; break; }
      done
    fi
    if [[ $reason == shared_gate && ${#selected[@]} -ne ${#inventory_ids[@]} ]]; then reason=coverage_mismatch; fi
    if [[ $reason == shared_gate ]]; then
      bash "$gate_script" --list "${gate_args[@]}" > "$scratch/list" 2>/dev/null || reason=coverage_mismatch
    fi
    if [[ $reason == shared_gate ]]; then
      while IFS= read -r line || [[ -n $line ]]; do
        line="${line%$'\r'}"; group="${line%% *}"; file="${line#* }"
        if [[ ( $group != serial && $group != parallel ) || ! -f $file || -n ${listed[$file]+x} ]]; then reason=coverage_mismatch; break; fi
        listed[$file]=1; groups_map[$file]="$group"
      done < "$scratch/list"
    fi
    if [[ $reason == shared_gate ]]; then
      [[ ${#listed[@]} == ${#selected[@]} ]] || reason=coverage_mismatch
      for file in "${!listed[@]}"; do [[ -n ${selected[$file]+x} ]] || reason=coverage_mismatch; done
    fi
    if [[ $reason == shared_gate ]]; then
      for file in "${!listed[@]}"; do
        expected=parallel; grep -q '^# issue-workflow: serial-only' "$file" && expected=serial
        [[ ${groups_map[$file]} == "$expected" ]] || { reason=serial_partition_mismatch; break; }
      done
    fi
    if [[ $reason == shared_gate ]]; then
      for file in "${!listed[@]}"; do
        if grep -Eiq '^#[[:space:]]*issue-workflow:[[:space:]]*(skip|disabled)' "$file"; then reason=skip_marker; break; fi
      done
    fi
  fi
  {
    if [[ $reason == shared_gate ]]; then echo 'GATE_DEDUP: on'; else echo 'GATE_DEDUP: off'; fi
    printf 'REASON: %s\nHEAD: %s\nTREE: %s\nCONFIG_FINGERPRINT: %s\nGATE_COMMAND: %s\n' "$reason" "$head" "$tree" "$config" "$gate_cmd"
    if [[ $reason == shared_gate ]]; then
      printf '%s\n' "${!listed[@]}" | sort > "$scratch/set"
      printf 'FILES: %s\nSET_HASH: %s\n' "${#listed[@]}" "$(git hash-object "$scratch/set" | tr -d '\r')"
      printf '| Task | File | Group |\n|---|---|---|\n'
      while IFS= read -r file; do printf '| %s | %s | %s |\n' "${selected[$file]}" "$file" "${groups_map[$file]}"; done < "$scratch/set"
    else printf 'FILES: 0\nSET_HASH: unavailable\n| Task | File | Group |\n|---|---|---|\n'; fi
  } > "$scratch/out"
  atomic "$out" "$scratch/out" || exit 3
  if [[ $reason == shared_gate ]]; then echo 'GATE_DEDUP: on reason=shared_gate'; else echo "GATE_DEDUP: off reason=$reason"; fi
  exit 0
fi

if [[ $action == apply ]]; then
  task_file="${opts[--tasks]}"; doc="${opts[--dedup]}"
  [[ -r $task_file && "$(field "$doc" GATE_DEDUP)" == on ]] || malformed input
  read_dedup "$doc"
  current_head="$(git rev-parse --verify HEAD 2>/dev/null | tr -d '\r')" || current_head=''
  current_tree="$(bash "$script_dir/full-gate-policy.sh" tree 2>/dev/null | tr -d '\r')" || current_tree=''
  current_config="$(bash "$script_dir/full-gate-policy.sh" fingerprint 2>/dev/null | tr -d '\r')" || current_config=''
  [[ $current_head == "$bound_head" && $current_tree == "TREE: $bound_tree" && $current_config == "CONFIG_FINGERPRINT: $bound_config" ]] || malformed drift
  declare -A found=()
  : > "$scratch/newtasks"
  while IFS= read -r line || [[ -n $line ]]; do
    task=''
    if [[ $line == '| SEL-'* ]]; then IFS='|' read -r _ task _ <<< "$line"; task="$(trim "$task")"; fi
    if [[ -n $task && -n ${by_task[$task]+x} ]]; then
      [[ -z ${found[$task]+x} && $line == *"| test | bash ${by_task[$task]} | - | no |" ]] || malformed tasks
      found[$task]=1
    else printf '%s\n' "$line" >> "$scratch/newtasks"; fi
  done < "$task_file"
  [[ ${#found[@]} == ${#tasks[@]} ]] || malformed tasks
  deferred="$(dirname -- "$task_file")/deferred.md"
  atomic "$deferred" "$doc" || exit 3
  atomic "$task_file" "$scratch/newtasks" || exit 3
  exit 0
fi

doc="${opts[--dedup]}"; log="${opts[--gate-log]}"; out="${opts[--out]}"; gate_result="${opts[--full-gate-result]}"
[[ -r $log && "$(field "$doc" GATE_DEDUP)" == on ]] || malformed input
read_dedup "$doc"
current_head="$(git rev-parse --verify HEAD 2>/dev/null | tr -d '\r')" || current_head=''
current_tree="$(bash "$script_dir/full-gate-policy.sh" tree 2>/dev/null | tr -d '\r')" || current_tree=''
current_config="$(bash "$script_dir/full-gate-policy.sh" fingerprint 2>/dev/null | tr -d '\r')" || current_config=''
drift=false
[[ $current_head == "$bound_head" && $current_tree == "TREE: $bound_tree" && $current_config == "CONFIG_FINGERPRINT: $bound_config" ]] || drift=true
overall=PASS
printf '| Task | File | Result | Evidence |\n|---|---|---|---|\n' > "$scratch/rows"
for i in "${!tasks[@]}"; do
  file="${files[$i]}"; task="${tasks[$i]}"; evidence='-'
  if [[ $drift == true ]]; then result='BLOCKED drift'
  elif [[ $gate_result == SKIPPED ]]; then result='BLOCKED not_executed'
  elif [[ $gate_result == FAIL ]]; then result=FAIL
  else
    mapfile -t matches < <(grep -F " $file exit=" "$log" | tr -d '\r' || true)
    if [[ ${#matches[@]} == 1 && ${matches[0]} == "PASS $file exit=0 "* ]]; then result=PASS; evidence="${matches[0]}"
    else result='BLOCKED missing_gate_evidence'; fi
  fi
  [[ $result != BLOCKED* ]] || overall=BLOCKED
  if [[ $result == FAIL && $overall == PASS ]]; then overall=FAIL; fi
  printf '| %s | %s | %s | %s |\n' "$task" "$file" "$result" "$evidence" >> "$scratch/rows"
done
{
  printf 'DEDUP_RESULT: %s\nHEAD: %s\nTREE: %s\nCONFIG_FINGERPRINT: %s\nSET_HASH: %s\n' "$overall" "$bound_head" "$bound_tree" "$bound_config" "$bound_set"
  cat "$scratch/rows"
} > "$scratch/out"
atomic "$out" "$scratch/out" || exit 3
case "$overall" in PASS) exit 0 ;; FAIL) exit 1 ;; BLOCKED) exit 7 ;; esac
