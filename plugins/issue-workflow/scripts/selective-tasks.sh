#!/usr/bin/env bash
# Build selected verification tasks and check their evidence and criterion coverage.
# Usage: selective-tasks.sh build --selection FILE --inventory JSON --mandatory FILE --out FILE --decisions FILE
#        selective-tasks.sh check --tasks FILE --out-dir DIR --criteria-count N [--decisions FILE] [--reused AC-1,AC-2] [--deferred FILE]
# Build starts exactly one jq process per run, including when no tests are selected.
# Configured, validated verify.focused entries become focused test tasks;
# all other capability entries remain subagent tasks.
set -euo pipefail
export LC_ALL=C

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$script_dir/config.sh"
. "$script_dir/focused-adapters.sh"

usage() { printf '%s\n' 'usage: selective-tasks.sh build --selection FILE --inventory JSON --mandatory FILE --out FILE --decisions FILE | check --tasks FILE --out-dir DIR --criteria-count N [--decisions FILE] [--reused AC-1,AC-2] [--deferred FILE]' >&2; exit 64; }
malformed() { printf 'malformed %s\n' "$1" >&2; exit 3; }
trim() { local v="$1"; v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"; printf '%s' "$v"; }
atomic_temp() { local dir; dir="$(dirname "$1")"; mktemp "$dir/.selective-tasks.XXXXXX"; }
valid_id() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; }
valid_hash() { [[ $1 =~ ^[0-9a-fA-F]{40}$ ]]; }

[[ $# -gt 0 ]] || usage
action="$1"; shift
case "$action" in build|check) ;; *) usage ;; esac
selection='' inventory='' mandatory='' out='' decisions='' tasks='' out_dir='' criteria_count='' reused='' deferred=''
declare -A supplied=()
while (( $# )); do
  opt="$1"
  case "$action:$opt" in
    build:--selection|build:--inventory|build:--mandatory|build:--out|build:--decisions|check:--tasks|check:--out-dir|check:--criteria-count|check:--decisions|check:--reused|check:--deferred) ;;
    *) usage ;;
  esac
  (( $# >= 2 )) && [[ -n $2 && -z ${supplied[$opt]+x} ]] || usage
  supplied[$opt]=1
  case "$opt" in
    --selection) selection="$2";; --inventory) inventory="$2";; --mandatory) mandatory="$2";;
    --out) out="$2";; --decisions) decisions="$2";; --tasks) tasks="$2";;
    --out-dir) out_dir="$2";; --criteria-count) criteria_count="$2";; --reused) reused="$2";; --deferred) deferred="$2";;
  esac
  shift 2
done
if [[ $action == build ]]; then
  load_settings_env CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER CLAUDE_ISSUE_FOCUSED_TEST_RUNNER
  [[ -n $selection && -n $inventory && -n $mandatory && -n $out && -n $decisions ]] || usage
else
  [[ -n $tasks && -n $out_dir && -n $criteria_count ]] || usage
fi
command -v jq >/dev/null 2>&1 || usage

declare -a test_ids=() test_decisions=() reasons=() test_hashes=()
declare -A seen=()

parse_selection() {
  local file="$1" line state=0 id decision reason hash expected selected=0 not_selected=0 decisions_started=false
  [[ -r $file ]] || malformed selection
  while IFS= read -r line || [[ -n $line ]]; do
    case "$state" in
      0) [[ $line == SELECTION=selective || $line == SELECTION=all ]] || malformed selection
         mode="${line#SELECTION=}"; state=1 ;;
      1) [[ $line =~ ^BASE:\ [0-9a-fA-F]{40}$ ]] || malformed selection; state=2 ;;
      2) [[ $line =~ ^HEAD:\ [0-9a-fA-F]{40}$ ]] || malformed selection; state=3 ;;
      3) [[ $line == 'WORKTREE: included' || $line == 'WORKTREE: excluded' ]] || malformed selection; state=4 ;;
      4) [[ $line == 'FINGERPRINT: '* ]] || malformed selection
         fp="${line#FINGERPRINT: }"; valid_hash "$fp" || malformed selection; state=5 ;;
      5)
        if [[ $line =~ ^DECISION\ ([^[:space:]]+)\ (selected|not_selected)\ ([^[:space:]]+)\ ([0-9a-fA-F]{40})$ ]]; then
          id="${BASH_REMATCH[1]}"; decision="${BASH_REMATCH[2]}"; reason="${BASH_REMATCH[3]}"; hash="${BASH_REMATCH[4]}"
          valid_id "$id" && [[ $id != CORE-* && -z ${seen[$id]+x} && $reason != *'|'* ]] || malformed selection
          expected="$(printf '%s %s' "$fp" "$id" | git hash-object --stdin 2>/dev/null)" || malformed selection
          [[ $hash == "$expected" ]] || malformed selection
          decisions_started=true
          seen[$id]=1; test_ids+=("$id"); test_decisions+=("$decision"); reasons+=("$reason"); test_hashes+=("$hash")
          if [[ $decision == selected ]]; then selected=$((selected+1)); else not_selected=$((not_selected+1)); fi
        elif [[ $line == DIAG\ * || $line == CHANGE\ * || $line == DOMAIN\ * ]]; then
          [[ $decisions_started == false ]] || malformed selection
        elif [[ $line =~ ^SELECTED:\ ([0-9]+)$ ]]; then
          [[ ${BASH_REMATCH[1]} == "$selected" ]] || malformed selection; state=6
        else malformed selection; fi ;;
      6) [[ $line =~ ^NOT_SELECTED:\ ([0-9]+)$ && ${BASH_REMATCH[1]} == "$not_selected" ]] || malformed selection; state=7 ;;
      *) malformed selection ;;
    esac
  done < "$file"
  [[ $state == 7 ]] || malformed selection
}

parse_task_ids() {
  local file="$1" line id n=0
  [[ -r $file ]] || malformed tasks
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == '|'* ]] || continue
    n=$((n+1)); (( n > 2 )) || continue
    [[ $line =~ ^\|[[:space:]]*([A-Za-z0-9][A-Za-z0-9_.-]*)[[:space:]]*\| ]] || malformed tasks
    id="${BASH_REMATCH[1]}"; task_ids[$id]=1
  done < "$file"
}

parse_deferred() {
  local line task file value result evidence bars key
  local -a cells=()
  local -A fields=()
  [[ -r $deferred && -f $deferred ]] || malformed deferred
  deferred_kind=pending
  if grep -q '^DEDUP_RESULT:' "$deferred"; then deferred_kind=evidence; fi
  deferred_table=false
  declare -gA deferred_results=()
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line == '| Task | File | Group |' && $deferred_kind == pending ]] ||
       [[ $line == '| Task | File | Result | Evidence |' && $deferred_kind == evidence ]]; then
      deferred_table=true
      continue
    fi
    if [[ $line == '|'* && $deferred_table == true ]]; then
      bars="${line//[^|]/}"
      if [[ $deferred_kind == pending ]]; then [[ ${#bars} == 4 ]] || malformed deferred
      else [[ ${#bars} == 5 ]] || malformed deferred; fi
      IFS='|' read -r -a cells <<< "$line"
      task="$(trim "${cells[1]:-}")"
      [[ $task == '---' ]] && continue
      file="$(trim "${cells[2]:-}")"
      [[ $task == SEL-* && -n $file && -z ${deferred_results[$task]+x} ]] || malformed deferred
      valid_id "${task#SEL-}" || malformed deferred
      if [[ $deferred_kind == evidence ]]; then
        result="$(trim "${cells[3]:-}")"
        evidence="$(trim "${cells[4]:-}")"
        [[ -n $evidence ]] || result='BLOCKED missing_evidence'
        deferred_results[$task]="$result"
      else
        deferred_results[$task]=PENDING
      fi
      continue
    fi
    if [[ $line =~ ^(DEDUP_RESULT|GATE_DEDUP|REASON|HEAD|TREE|CONFIG_FINGERPRINT|GATE_COMMAND|FILES|SET_HASH):[[:space:]]*(.*)$ ]]; then
      key="${BASH_REMATCH[1]}"; value="${BASH_REMATCH[2]}"
      [[ -z ${fields[$key]+x} ]] || malformed deferred
      fields[$key]="$value"
    fi
  done < "$deferred"
  [[ $deferred_table == true ]] || malformed deferred
  for key in HEAD TREE CONFIG_FINGERPRINT SET_HASH; do
    [[ -n ${fields[$key]:-} ]] || malformed deferred
    valid_hash "${fields[$key]}" || malformed deferred
  done
  deferred_head="${fields[HEAD]}"
  if [[ $deferred_kind == pending ]]; then
    [[ ${fields[GATE_DEDUP]:-} == on && -n ${fields[REASON]:-} && -n ${fields[GATE_COMMAND]:-} &&
       ${fields[FILES]:-} =~ ^[0-9]+$ ]] || malformed deferred
  else
    [[ ${fields[DEDUP_RESULT]:-} == PASS || ${fields[DEDUP_RESULT]:-} == FAIL ||
       ${fields[DEDUP_RESULT]:-} == BLOCKED ]] || malformed deferred
  fi
}

parse_decisions() {
  local file="$1" line state=0 id decision reason hash task evidence bars decisions_fp value
  local -a cells=()
  [[ -r $file ]] || malformed decisions
  while IFS= read -r line || [[ -n $line ]]; do
    case "$state" in
      0) [[ $line == 'SELECTION: selective' || $line == 'SELECTION: all' ]] || malformed decisions; state=1 ;;
      1) [[ $line == 'FINGERPRINT: '* ]] && valid_hash "${line#FINGERPRINT: }" || malformed decisions
         decisions_fp="${line#FINGERPRINT: }"; state=2 ;;
      2) [[ -z $line ]] || malformed decisions; state=3 ;;
      3) [[ $line == '| Test | Decision | Reason | Fingerprint | Task | Evidence |' ]] || malformed decisions; state=4 ;;
      4)
        bars="${line//[^|]/}"; [[ ${#bars} == 7 && $line == '|'* && $line == *'|' ]] || malformed decisions
        IFS='|' read -r -a cells <<< "$line"
        for value in "${cells[@]:1:6}"; do
          value="$(trim "$value")"; [[ $value =~ ^:?-+:?$ ]] || malformed decisions
        done
        state=5 ;;
      5)
        bars="${line//[^|]/}"; [[ ${#bars} == 7 && $line == '|'* && $line == *'|' ]] || malformed decisions
        IFS='|' read -r -a cells <<< "$line"
        id="$(trim "${cells[1]:-}")"; decision="$(trim "${cells[2]:-}")"; reason="$(trim "${cells[3]:-}")"
        hash="$(trim "${cells[4]:-}")"; task="$(trim "${cells[5]:-}")"; evidence="$(trim "${cells[6]:-}")"
        valid_id "$id" && [[ -z ${seen[$id]+x} && -n $reason && $reason != *'|'* ]] && valid_hash "$hash" || malformed decisions
        [[ $hash == "$(printf '%s %s' "$decisions_fp" "$id" | git hash-object --stdin 2>/dev/null)" ]] || malformed decisions
        if [[ $decision == selected && $task == "SEL-$id" && $evidence == executed ]]; then :
        elif [[ $decision == not_selected && $task == - && $evidence == not_selected ]]; then :
        else malformed decisions; fi
        seen[$id]=1; test_ids+=("$id"); test_decisions+=("$decision"); reasons+=("$reason"); test_hashes+=("$hash")
        : ;;
    esac
  done < "$file"
  [[ $state == 5 ]] || malformed decisions
}

if [[ $action == build ]]; then
  bash "$script_dir/verify-tasks.sh" classify --tasks "$mandatory" >/dev/null 2>&1 || malformed tasks
  declare -A task_ids=()
  parse_task_ids "$mandatory"
  for id in "${!task_ids[@]}"; do [[ $id != SEL-* && $id != CORE-* ]] || malformed tasks; done
  parse_selection "$selection"
  declare -a selected_ids=() selected_indices=() selected_rows=() batch_fields=() batch_statuses=() batch_kinds=() batch_commands=()
  for i in "${!test_ids[@]}"; do
    [[ ${test_decisions[$i]} == selected ]] || continue
    selected_ids+=("${test_ids[$i]}"); selected_indices+=("$i")
  done
  selected_ids_arg="$(IFS=' '; printf '%s' "${selected_ids[*]}")"
  tmp_batch="$(atomic_temp "$out")" || exit 3
  trap 'rm -f "$tmp_batch"' EXIT
  batch_malformed=0
  jq -j --arg ids "$selected_ids_arg" '
    def resolve($id):
      (try (
        [.tests[] | select(.id == $id)] as $matches
        | if ($matches | length) == 1 then $matches[0] else error("missing or duplicate test") end
        | if type == "object" then . else error("invalid test") end
        | . as $entry
        | ($entry.command | if has("explicit") then .explicit else .args end) as $value
        | if ($value | type) == "string" and (($value | test("[|\\r\\n]")) | not)
          then . else error("invalid command") end
        | ($entry.command.explicit) as $e
        | if ($e | type) == "string" and ($e | length) > 0 then
            [$id, "ok", "test", $e]
          else
            ($entry.command.args) as $args
            | if ($args | type) == "string" then . else error("invalid args") end
            | ($args | sub("\n+$"; "")) as $text
            | if ([$entry.adapter // empty | strings | sub("[\r\n]+$"; "")] == ["shell-internal"]
                  and [$entry.command.capability // empty | strings | sub("[\r\n]+$"; "")] == ["verify.focused"])
              then [$id, "ok", "test", "bash " + $text]
              elif ([$entry.adapter // empty | strings | sub("[\r\n]+$"; "")] != ["shell-internal"]
                    and [$entry.command.capability // empty | strings | sub("[\r\n]+$"; "")] == ["verify.focused"])
              then [$id, "ok", "focused", ($entry.adapter | if type == "string" then . else "" end) + " " + $text]
              else [$id, "ok", "subagent", "capability:" + $id + " " + $text] end
          end
      ) catch [$id, "bad", "", ""])
      | map(. + "\u0000") | join("");
    if (.tests | type) != "array" then error("invalid tests") else
      "OK\u0000",
      (. as $root | ($ids | split(" ") | map(select(length > 0))[]) as $id | $root | resolve($id))
    end
  ' "$inventory" > "$tmp_batch" 2>/dev/null || batch_malformed=1
  field=''
  while IFS= read -r -d '' field; do batch_fields+=("$field"); done < "$tmp_batch"
  [[ -z $field ]] || batch_malformed=1
  rm -f "$tmp_batch"
  trap - EXIT
  [[ ${batch_fields[0]:-} == OK && ${#batch_fields[@]} -eq $((1 + 4 * ${#selected_ids[@]})) ]] || batch_malformed=1
  if [[ $batch_malformed == 0 ]]; then
    for i in "${!selected_ids[@]}"; do
      offset=$((1 + 4 * i))
      [[ ${batch_fields[$offset]} == "${selected_ids[$i]}" ]] || batch_malformed=1
      batch_statuses+=("${batch_fields[$((offset + 1))]}")
      batch_kinds+=("${batch_fields[$((offset + 2))]}")
      batch_commands+=("${batch_fields[$((offset + 3))]}")
    done
  fi
  [[ $batch_malformed == 0 ]] || malformed inventory
  for i in "${!selected_ids[@]}"; do
    id="${selected_ids[$i]}"
    [[ -z ${task_ids[SEL-$id]+x} ]] || malformed tasks
    [[ ${batch_statuses[$i]} == ok ]] || malformed inventory
    command="${batch_commands[$i]}"; kind="${batch_kinds[$i]}"
    if [[ $kind == focused ]]; then
      adapter="${command%% *}"
      target="${command#* }"
      kind=subagent
      command="capability:$id $target"
      if focused_adapter_known "$adapter" &&
         [[ $adapter == "${CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER:-}" ]] &&
         focused_runner_argv "${CLAUDE_ISSUE_FOCUSED_TEST_RUNNER:-}" &&
         focused_target_valid "$adapter" "$target" &&
         [[ $script_dir/focused-test.sh != *'|'* && $script_dir/focused-test.sh != *$'\r'* && $script_dir/focused-test.sh != *$'\n'* ]]; then
        printf -v focused_script '%q' "$script_dir/focused-test.sh"
        kind=test
        command="bash $focused_script run $adapter $target"
      fi
    fi
    [[ -n $command && $command != *'|'* && $command != *$'\r'* && $command != *$'\n'* ]] || malformed inventory
    selected_rows+=("| SEL-$id | selected:${reasons[${selected_indices[$i]}]} | $kind | $command | - | no |")
  done
  tmp_out="$(atomic_temp "$out")" || exit 3
  tmp_decisions="$(atomic_temp "$decisions")" || { rm -f "$tmp_out"; exit 3; }
  trap 'rm -f "$tmp_out" "$tmp_decisions"' EXIT
  {
    cat "$mandatory"
    for row in "${selected_rows[@]}"; do printf '%s\n' "$row"; done
  } > "$tmp_out"
  {
    printf 'SELECTION: %s\nFINGERPRINT: %s\n\n' "$mode" "$fp"
    printf '| Test | Decision | Reason | Fingerprint | Task | Evidence |\n|---|---|---|---|---|---|\n'
    for i in "${!test_ids[@]}"; do
      if [[ ${test_decisions[$i]} == selected ]]; then task="SEL-${test_ids[$i]}"; evidence=executed
      else task=-; evidence=not_selected; fi
      printf '| %s | %s | %s | %s | %s | %s |\n' "${test_ids[$i]}" "${test_decisions[$i]}" "${reasons[$i]}" "${test_hashes[$i]}" "$task" "$evidence"
    done
  } > "$tmp_decisions"
  mv -f "$tmp_out" "$out"
  mv -f "$tmp_decisions" "$decisions"
  trap - EXIT
  exit 0
fi

[[ $criteria_count =~ ^[0-9]+$ ]] || usage
declare -A reused_ids=() task_ids=()
if [[ -n $reused ]]; then
  [[ $reused =~ ^AC-[1-9][0-9]*(,AC-[1-9][0-9]*)*$ ]] || usage
  IFS=, read -r -a reuse_list <<< "$reused"
  for id in "${reuse_list[@]}"; do
    number="${id#AC-}"
    (( 10#$number >= 1 && 10#$number <= 10#$criteria_count )) || usage
    [[ -z ${reused_ids[$id]+x} ]] || usage
    reused_ids[$id]=1
  done
fi
parse_task_ids "$tasks"
[[ -z $decisions ]] || parse_decisions "$decisions"
if [[ -n $deferred ]]; then
  parse_deferred
fi
current_head="$(git rev-parse --verify HEAD 2>/dev/null || true)"
current_head="${current_head%$'\r'}"
declare -A fail_fast_heads=()
fail_fast_not_run=0
for id in "${!task_ids[@]}"; do
  evidence_file="$out_dir/tasks/$id.md"
  [[ -r $evidence_file ]] || continue
  while IFS= read -r line || [[ -n $line ]]; do
    line="${line%$'\r'}"
    [[ $line == 'Reason: not_run_due_to_fail_fast '* ]] || continue
    fail_fast_heads[$id]=-
    if [[ $line =~ (^|[[:space:]])head=([^[:space:]]+) ]]; then
      fail_fast_heads[$id]="${BASH_REMATCH[2]}"
    fi
    fail_fast_not_run=$((fail_fast_not_run + 1))
    break
  done < "$evidence_file"
done
declare -a check_rows=()
blocked=false failed=false pending=false not_selected_count=0
for id in "${!fail_fast_heads[@]}"; do
  if [[ $id != SEL-* ]]; then
    check_rows+=("| fail_fast | $id | BLOCKED fail_fast_mandatory |")
    blocked=true
  fi
done
for (( c=1; c<=10#$criteria_count; c++ )); do
  criterion="AC-$c"; covered=false
  for id in "${!task_ids[@]}"; do
    if [[ $id == "$criterion" || $id == "$criterion".* ]]; then covered=true; break; fi
  done
  if [[ $covered == true ]]; then result=PASS
  elif [[ -n ${reused_ids[$criterion]+x} ]]; then result=reused
  else result="BLOCKED missing_criterion $criterion"; blocked=true; fi
  check_rows+=("| criterion | $criterion | $result |")
done
always=''
for id in "${!task_ids[@]}"; do [[ $id == ALWAYS-* ]] && { always="$id"; break; }; done
if [[ -n $always ]]; then check_rows+=("| always | $always | PASS |")
else check_rows+=("| always | - | BLOCKED missing_always |"); blocked=true; fi
for i in "${!test_ids[@]}"; do
  id="SEL-${test_ids[$i]}"
  if [[ ${test_decisions[$i]} == selected ]]; then
    row_kind=selected
    if [[ -n $deferred && -n ${deferred_results[$id]+x} ]]; then
      row_kind=deferred
      if [[ -n ${task_ids[$id]+x} ]]; then result='BLOCKED duplicate_execution'; blocked=true
      elif [[ $deferred_kind == pending ]]; then result='PENDING full_gate'; pending=true
      elif [[ $deferred_head != "$current_head" || -z $current_head ]]; then result='BLOCKED head_drift'; blocked=true
      else
        case "${deferred_results[$id]}" in
          PASS) result=PASS ;;
          FAIL) result=FAIL; failed=true ;;
          BLOCKED*) result="${deferred_results[$id]}"; blocked=true ;;
          *) result='BLOCKED missing_evidence'; blocked=true ;;
        esac
      fi
    elif [[ -n ${task_ids[$id]+x} ]]; then
      if [[ -n ${fail_fast_heads[$id]+x} ]]; then
        result='BLOCKED not_run_due_to_fail_fast'; blocked=true
        if [[ ${fail_fast_heads[$id]} != - && ${fail_fast_heads[$id]} != "$current_head" ]]; then
          result='BLOCKED fail_fast_stale'
        fi
      else result=PASS; fi
    else result='BLOCKED missing_selected'; blocked=true; fi
    check_rows+=("| $row_kind | $id | $result |")
  else
    not_selected_count=$((not_selected_count+1))
    if [[ -n ${task_ids[$id]+x} || -e $out_dir/tasks/$id.md ]]; then result='BLOCKED not_selected_evidence'; blocked=true
    else result=not_selected; fi
    check_rows+=("| not_selected | $id | $result |")
  fi
done
aggregate_rc=0
bash "$script_dir/verify-tasks.sh" aggregate --tasks "$tasks" --out-dir "$out_dir" >/dev/null || aggregate_rc=$?
case "$aggregate_rc" in 0) aggregate_result=PASS;; 1) aggregate_result=FAIL;; 7) aggregate_result=BLOCKED;; *) malformed tasks;; esac
check_rows+=("| tasks | aggregate | $aggregate_result |")
if (( fail_fast_not_run > 0 )) && [[ $aggregate_result != FAIL ]]; then
  check_rows+=("| fail_fast | aggregate | BLOCKED fail_fast_without_fail |")
  blocked=true
fi
verdict=PASS
[[ $blocked == false && $aggregate_result != BLOCKED ]] || verdict=BLOCKED
[[ $aggregate_result != FAIL && $failed == false ]] || verdict=FAIL
if [[ $verdict == PASS && $pending == true ]]; then verdict=PENDING_FULL_GATE; fi
tmp_check="$(atomic_temp "$out_dir/selection-check.md")" || exit 3
trap 'rm -f "$tmp_check"' EXIT
{
  printf '| Check | Subject | Result |\n|---|---|---|\n'
  for row in "${check_rows[@]}"; do printf '%s\n' "$row"; done
  printf 'NOT_SELECTED: %s\nFAIL_FAST_NOT_RUN: %s\nSELECTION_VERDICT: %s\n' "$not_selected_count" "$fail_fast_not_run" "$verdict"
} > "$tmp_check"
mv -f "$tmp_check" "$out_dir/selection-check.md"
trap - EXIT
printf 'SELECTION_VERDICT: %s\n' "$verdict"
case "$verdict" in PASS) exit 0;; FAIL) exit 1;; BLOCKED) exit 7;; PENDING_FULL_GATE) exit 5;; esac
