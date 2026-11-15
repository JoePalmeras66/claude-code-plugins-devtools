#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
. "$script_dir/config.sh"

usage() { printf 'usage: core-gate.sh validate|tasks|exec|evaluate|verdict [options]\n' >&2; exit 64; }
blocked() { printf 'CORE_GATE: BLOCKED\nCORE_REASON: %s\n' "$1" >&2; exit 7; }
valid_id() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; }
need_tool() { command -v "$1" >/dev/null 2>&1; }
cg_jq() { jq "$@" | tr -d '\r'; }
ms() { date +%s%3N; }
fingerprint() { git hash-object -- "$1" 2>/dev/null; }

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

manifest_filter='
  def keys_only($allow): (keys - $allow | length) == 0;
  def id_ok: type == "string" and test("^[A-Za-z0-9][A-Za-z0-9_.-]*$");
  def unique_ids: (map(.id) | unique | length) == length;
  type == "object" and keys_only(["format","schemaVersion","profiles","runner"]) and
  .format == "issue-workflow.core-gate" and .schemaVersion == 1 and
  (.profiles | type == "array" and length > 0 and unique_ids and
    all(.[]; type == "object" and keys_only(["id","collect","nodes"]) and
      (.id | id_ok) and
      ((has("collect") | not) or (.collect | type == "string" and length > 0)) and
      (.nodes | type == "array" and length > 0 and unique_ids and
        all(.[]; type == "object" and
          keys_only(["id","command","timeoutSeconds","serialOnly","mutates","requires"]) and
          (.id | id_ok) and (.command | type == "string" and length > 0 and (contains("|") | not)) and
          (.timeoutSeconds | type == "number" and . > 0 and floor == .) and
          (.serialOnly | type == "boolean") and (.mutates | type == "boolean") and
          (.requires | type == "array" and all(.[]; id_ok) and (unique | length) == length))))) and
  (.runner | type == "object" and
    keys_only(["skipPattern","assertionExitCodes","dependencyExitCodes"]) and
    (.skipPattern | type == "string") and
    (.assertionExitCodes | type == "array" and all(.[]; type == "number" and floor == .)) and
    (.dependencyExitCodes | type == "array" and all(.[]; type == "number" and floor == .)) and
    ((.assertionExitCodes - .dependencyExitCodes | length) == (.assertionExitCodes | length)))
'
validate_manifest() {
  local manifest=$1 reason='' fp=unavailable ids deps id dep progress count jq_rc=0
  if [[ -f $manifest && -r $manifest ]] && need_tool git; then
    fp="$(fingerprint "$manifest" 2>/dev/null || printf unavailable)"
  fi
  if ! need_tool jq || ! need_tool git; then reason=missing_validator
  elif [[ ! -f $manifest || ! -r $manifest ]]; then reason=manifest_unreadable
  elif { jq -e "$manifest_filter" "$manifest" >/dev/null 2>&1 || jq_rc=$?; (( jq_rc != 0 )); }; then
    if (( jq_rc == 1 )); then reason=invalid_schema; else reason=jq_error; fi
  elif [[ $fp == unavailable ]]; then reason=fingerprint_unavailable
  else
    local pattern regex_rc=0
    pattern="$(cg_jq -r '.runner.skipPattern' "$manifest")"
    grep -E -- "$pattern" /dev/null >/dev/null 2>&1 || regex_rc=$?
    if (( regex_rc == 2 )); then reason=invalid_skip_pattern; fi
    # Require globally unique node ids and dependencies within their profile.
    if [[ -n $reason ]]; then :
    elif ! jq -e '([.profiles[].nodes[].id] | unique | length) == ([.profiles[].nodes[].id] | length)' "$manifest" >/dev/null; then
      reason=duplicate_id
    elif ! jq -e 'all(.profiles[]; .nodes as $nodes | all($nodes[]; .requires as $r | all($r[]; . as $dep | any($nodes[]; .id == $dep))))' "$manifest" >/dev/null; then
      reason=unknown_dependency
    else
      # Kahn-style elimination detects dependency cycles without executing a node.
      ids="$(cg_jq -r '.profiles[].nodes[] | [.id, (.requires | join(","))] | @tsv' "$manifest")"
      local -A done=()
      local -a rows=()
      mapfile -t rows <<< "$ids"
      count=0
      while (( count < ${#rows[@]} )); do
        progress=0
        for row in "${rows[@]}"; do
          IFS=$'\t' read -r id deps <<< "$row"
          [[ -z ${done[$id]+x} ]] || continue
          local ready=1
          IFS=, read -r -a required <<< "$deps"
          for dep in "${required[@]}"; do [[ -z $dep || -n ${done[$dep]+x} ]] || ready=0; done
          if (( ready )); then done[$id]=1; count=$((count+1)); progress=1; fi
        done
        if (( ! progress )); then reason=dependency_cycle; break; fi
      done
    fi
  fi
  if [[ -n $reason ]]; then
    printf 'CORE_GATE_CONFIG: INVALID\nREASON: %s\nMANIFEST_FINGERPRINT: %s\n' "$reason" "$fp"
    return 3
  fi
  printf 'CORE_GATE_CONFIG: VALID\nREASON: valid\nMANIFEST_FINGERPRINT: %s\n' "$fp"
}

atomic_write() {
  local target=$1 temp
  mkdir -p -- "$(dirname -- "$target")"
  temp="$(mktemp "${target}.XXXXXXXX")" || return 1
  cat > "$temp" || { rm -f -- "$temp"; return 1; }
  mv -f -- "$temp" "$target"
}
atomic_write_new() {
  local target=$1 temp
  mkdir -p -- "$(dirname -- "$target")"
  temp="$(mktemp "${target}.XXXXXXXX")" || return 1
  cat > "$temp" || { rm -f -- "$temp"; return 1; }
  if ! ln -- "$temp" "$target" 2>/dev/null; then
    rm -f -- "$temp"
    return 1
  fi
  rm -f -- "$temp"
}

action=${1:-}; [[ -n $action ]] || usage; shift
manifest='' tasks='' out_dir='' node='' out='' core='' phase1='' decision='' full=''
while (( $# )); do
  (( $# >= 2 )) || usage
  key=$1 value=$2; [[ -n $value && $value != --* ]] || usage
  case "$key" in
    --manifest) [[ -z $manifest ]] || usage; manifest=$value ;;
    --tasks) [[ -z $tasks ]] || usage; tasks=$value ;;
    --out-dir) [[ -z $out_dir ]] || usage; out_dir=$value ;;
    --node) [[ -z $node ]] || usage; node=$value ;;
    --out) [[ -z $out ]] || usage; out=$value ;;
    --core) [[ -z $core ]] || usage; core=$value ;;
    --phase1) [[ -z $phase1 ]] || usage; phase1=$value ;;
    --decision) [[ -z $decision ]] || usage; decision=$value ;;
    --full-gate) [[ -z $full ]] || usage; full=$value ;;
    *) usage ;;
  esac
  shift 2
done

case $action in
  validate)
    [[ -n $manifest && -z $tasks$out_dir$node$out$core$phase1$decision$full ]] || usage
    validate_manifest "$manifest"; exit $? ;;
  tasks|exec|evaluate)
    [[ -n $manifest && -n $out_dir && -z $core$phase1$decision$full ]] || usage
    case $action in
      tasks) [[ -n $tasks && -z $node$out ]] || usage ;;
      exec) [[ -n $node && -z $tasks$out ]] && valid_id "$node" || usage ;;
      evaluate) [[ -n $out && -z $tasks$node ]] || usage ;;
    esac
    validation="$(validate_manifest "$manifest")" || { printf '%s\n' "$validation"; exit 3; }
    manifest_fp="$(printf '%s\n' "$validation" | sed -n 's/^MANIFEST_FINGERPRINT: //p')" ;;
  verdict)
    [[ -z $manifest$tasks$out_dir$node$out && -n $core && -n $phase1 && -n $decision && -n $full ]] || usage
    case $core in PASS|FAIL|BLOCKED|INACTIVE) ;; *) usage ;; esac
    case $phase1 in PASS|FAIL|BLOCKED) ;; *) usage ;; esac
    case $decision in core_gate_only|diagnostic_full_gate|escalate_full_gate|policy) ;; *) usage ;; esac
    case $full in PASS|FAIL|TIMEOUT|NONE) ;; *) usage ;; esac
    [[ $decision != core_gate_only || $full == NONE ]] || usage
    verification=BLOCKED full_status=BLOCKED diagnostic=NOT_RUN failure=no
    if [[ $core == FAIL ]]; then
      verification=FAIL full_status=SKIPPED failure=yes
      [[ $full == NONE ]] || diagnostic=$full
    elif [[ $phase1 == FAIL ]]; then
      verification=FAIL full_status=SKIPPED failure=yes
    elif [[ $phase1 == BLOCKED ]]; then
      full_status=SKIPPED
    elif [[ $decision == core_gate_only ]]; then
      [[ $core == PASS ]] || usage
      verification=PASS full_status=NOT_REQUIRED
    elif [[ $decision == diagnostic_full_gate ]]; then
      [[ $core == FAIL ]] || usage
    elif [[ $decision == escalate_full_gate ]]; then
      case $full in
        PASS) full_status=PASS; [[ $core == BLOCKED ]] || verification=PASS ;;
        FAIL) full_status=FAIL; verification=FAIL; failure=yes ;;
        TIMEOUT|NONE) full_status=BLOCKED ;;
      esac
    else
      # Pure policy fallback: a completed gate determines its own status.
      case $full in
        PASS) verification=PASS; full_status=PASS ;;
        FAIL) verification=FAIL; full_status=FAIL; failure=yes ;;
        TIMEOUT|NONE) verification=BLOCKED; full_status=BLOCKED ;;
      esac
    fi
    printf 'VERIFICATION: %s\nFULL_GATE: %s\nDIAGNOSTIC_FULL_GATE: %s\nGATING_FAILURE: %s\n' "$verification" "$full_status" "$diagnostic" "$failure"
    exit 0 ;;
  *) usage ;;
esac

if [[ $action == tasks ]]; then
  [[ -r $tasks ]] || usage
  mkdir -p -- "$out_dir"
  mapfile -t existing < <(tr -d '\r' < "$tasks" | awk -F '|' '/^\|/ && NR > 2 {gsub(/^[ \t]+|[ \t]+$/, "", $2); gsub(/^[ \t]+|[ \t]+$/, "", $5); if ($2 !~ /^CORE-/) print $2 "\t" $5}')
  rows=''; mapping=''
  while IFS=$'\t' read -r id command serial mutates requires profile; do
    mapped="CORE-$id"
    for entry in "${existing[@]}"; do
      [[ ${entry#*$'\t'} == "$command" ]] && { mapped=${entry%%$'\t'*}; break; }
    done
    mapping+="NODE: $id PROFILE: $profile TASK: $mapped"$'\n'
    [[ $mapped == CORE-"$id" ]] || continue
    deps=-
    if [[ $requires != - ]]; then
      deps=''
      IFS=, read -r -a reqs <<< "$requires"
      for dep in "${reqs[@]}"; do
        dep_map="CORE-$dep"
        if [[ $mapping == *"NODE: $dep "* ]]; then dep_map="$(printf '%s' "$mapping" | sed -n "s/^NODE: $dep PROFILE: .* TASK: //p" | tail -n 1)"; fi
        deps+="${deps:+,}$dep_map"
      done
    fi
    mutation=no; [[ $serial == true || $mutates == true ]] && mutation=yes
    rows+="| CORE-$id | CORE | command | bash $script_dir/core-gate.sh exec --manifest $manifest --node $id --out-dir $out_dir | $deps | $mutation |"$'\n'
  done < <(cg_jq -r '.profiles[] | .id as $p | .nodes[] | [.id,.command,(.serialOnly|tostring),(.mutates|tostring),(if .requires == [] then "-" else (.requires|join(",")) end),$p] | @tsv' "$manifest")
  printf '%s' "$rows" >> "$tasks"
  printf '%s' "$mapping" | atomic_write "$out_dir/core-nodes.md"
  exit 0
fi

if [[ $action == exec ]]; then
  record="$(cg_jq -c --arg id "$node" '[.profiles[] | .id as $p | .nodes[] | select(.id == $id) | . + {profile:$p}] | .[0] // empty' "$manifest")"
  [[ -n $record ]] || usage
  evidence="$out_dir/core/$node.md"; log="$out_dir/core/$node.log"
  mkdir -p -- "$out_dir/core"
  if [[ -e $evidence ]]; then blocked duplicate_evidence; fi
  command="$(cg_jq -r '.command' <<< "$record")"
  profile="$(cg_jq -r '.profile' <<< "$record")"
  seconds="$(cg_jq -r '.timeoutSeconds' <<< "$record")"
  read -r runner _ <<< "$command"
  start="$(ms)"; code=0
  if ! need_tool timeout; then
    printf 'timeout binary missing\n' > "$log"
    code=127
  elif [[ $runner == */* && ( ! -e $runner || ! -x $runner ) ]] ||
       { [[ $runner != */* ]] && ! need_tool "$runner"; }; then
    printf 'runner missing or not executable: %s\n' "$runner" > "$log"
    code=127
  else
    timeout "$seconds" bash -c "$command" > "$log" 2>&1 || code=$?
  fi
  end="$(ms)"
  skip="$(cg_jq -r '.runner.skipPattern' "$manifest")"
  skipped=no
  if [[ -n $skip ]] && grep -Eq -- "$skip" < <(tr -d '\r' < "$log") 2>/dev/null; then skipped=yes; fi
  class=error
  if ! need_tool timeout || [[ $code == 126 || $code == 127 ]]; then class=runner_missing
  elif [[ $code == 124 || $code == 137 ]]; then class=timeout
  elif [[ $skipped == yes ]]; then class=unexpected_skip
  elif [[ $code == 0 ]]; then class=pass
  elif jq -e --argjson code "$code" '.runner.assertionExitCodes | index($code) != null' "$manifest" >/dev/null; then class=assertion_failure
  elif jq -e --argjson code "$code" '.runner.dependencyExitCodes | index($code) != null' "$manifest" >/dev/null; then class=dependency_missing
  fi
  head="$(git rev-parse --verify HEAD 2>/dev/null || printf unavailable)"
  tree="$(worktree_tree 2>/dev/null || printf unavailable)"
  config="$(config_fingerprint 2>/dev/null || printf unavailable)"
  {
    printf 'NODE: %s\nPROFILE: %s\nCOMMAND: %s\nSTART_MS: %s\nEND_MS: %s\nEXIT_CODE: %s\nSKIP: %s\nLOG: %s\nCLASS: %s\n' "$node" "$profile" "$command" "$start" "$end" "$code" "$skipped" "$log" "$class"
    printf 'HEAD: %s\nTREE: %s\nCONFIG_FINGERPRINT: %s\nMANIFEST_FINGERPRINT: %s\n' "$head" "$tree" "$config" "$manifest_fp"
  } | atomic_write_new "$evidence" || blocked duplicate_evidence
  case $class in pass) exit 0 ;; assertion_failure) exit 1 ;; *) exit 7 ;; esac
fi

if [[ $action == evaluate ]]; then
  head="$(git rev-parse --verify HEAD 2>/dev/null || printf unavailable)"
  tree="$(worktree_tree 2>/dev/null || printf unavailable)"
  config="$(config_fingerprint 2>/dev/null || printf unavailable)"
  reason=none result=PASS failing='-' lines='' profiles='' collected_lines=''
  if [[ $head == unavailable || $tree == unavailable || $config == unavailable ]]; then
    result=BLOCKED reason=invalid_config
  fi
  while IFS= read -r profile_json; do
    profile="$(cg_jq -r '.id' <<< "$profile_json")"
    collect="$(cg_jq -r '.collect // empty' <<< "$profile_json")"
    expected="$(cg_jq -r '.nodes[].id' <<< "$profile_json")"
    profiles+="${profiles:+,}$profile"
    if [[ -n $collect ]]; then collected="$(bash -c "$collect" 2>/dev/null | tr -d '\r' || true)"; else collected="$expected"; fi
    sorted="$(printf '%s\n' "$collected" | sed '/^$/d' | sort)"
    expected_sorted="$(printf '%s\n' "$expected" | sed '/^$/d' | sort)"
    collected_lines+="COLLECTED: $profile $(printf '%s\n' "$sorted" | paste -sd, -)"$'\n'
    if [[ -z $sorted ]]; then result=BLOCKED reason=empty_test_list
    elif [[ $sorted != "$expected_sorted" || $(printf '%s\n' "$sorted" | uniq -d) ]]; then result=BLOCKED reason=test_set_drift; fi
  done < <(cg_jq -c '.profiles[]' "$manifest")
  serial=''; total=0
  while IFS=$'\t' read -r id profile serial_only mutates; do
    total=$((total+1))
    [[ $serial_only == true || $mutates == true ]] && serial+="${serial:+,}$id"
    evidence="$out_dir/core/$id.md"
    if [[ ! -r $evidence ]]; then
      [[ $result == PASS ]] && result=BLOCKED reason=lost_evidence
      [[ $failing != - ]] || failing="$id -"
      continue
    fi
    evidence_content="$(tr -d '\r' < "$evidence")"
    count="$(grep -c '^NODE:' <<< "$evidence_content" || true)"
    if [[ $count != 1 || $(sed -n 's/^NODE: //p' <<< "$evidence_content") != "$id" ]]; then
      result=BLOCKED reason=duplicate_evidence
      [[ $failing != - ]] || failing="$id -"
      continue
    fi
    class="$(sed -n 's/^CLASS: //p' <<< "$evidence_content")"
    code="$(sed -n 's/^EXIT_CODE: //p' <<< "$evidence_content")"
    start="$(sed -n 's/^START_MS: //p' <<< "$evidence_content")"
    end="$(sed -n 's/^END_MS: //p' <<< "$evidence_content")"
    log="$(sed -n 's/^LOG: //p' <<< "$evidence_content")"
    evidence_fp="$(sed -n 's/^MANIFEST_FINGERPRINT: //p' <<< "$evidence_content")"
    evidence_head="$(sed -n 's/^HEAD: //p' <<< "$evidence_content")"
    evidence_tree="$(sed -n 's/^TREE: //p' <<< "$evidence_content")"
    evidence_config="$(sed -n 's/^CONFIG_FINGERPRINT: //p' <<< "$evidence_content")"
    if [[ $evidence_fp != "$manifest_fp" ]]; then result=BLOCKED reason=manifest_fingerprint_mismatch
    elif [[ $evidence_head != "$head" || $evidence_tree != "$tree" || $evidence_config != "$config" ]]; then result=BLOCKED reason=evidence_drift
    elif [[ -z $class || -z $code || -z $start || -z $end || -z $log || ! -f $log ]]; then result=BLOCKED reason=lost_evidence
    elif [[ $class == assertion_failure ]]; then
      result=FAIL reason=assertion_failure
    elif [[ $class != pass ]]; then
      if [[ $result != FAIL ]]; then result=BLOCKED; [[ $reason == none ]] && reason=$class; fi
    fi
    [[ $class == pass ]] || [[ $failing != - ]] || failing="$id $log"
    lines+="NODE: $id profile=$profile exit=$code class=$class start=$start end=$end log=$log"$'\n'
  done < <(cg_jq -r '.profiles[] | .id as $p | .nodes[] | [.id,$p,(.serialOnly|tostring),(.mutates|tostring)] | @tsv' "$manifest")
  [[ -n $serial ]] || serial=-
  {
    printf 'CORE_GATE_RESULT: 1\nHEAD: %s\nTREE: %s\nCONFIG_FINGERPRINT: %s\nMANIFEST_FINGERPRINT: %s\nPROFILES: %s\nPARALLELISM: jobs=%s serial=%s\n' "$head" "$tree" "$config" "$manifest_fp" "$profiles" "$(verify_task_jobs)" "$serial"
    printf '%s%s' "$collected_lines" "$lines"
    printf 'CORE_GATE: %s\nCORE_REASON: %s\nGATING_FAILURE: %s\n' "$result" "$reason" "$failing"
  } | atomic_write "$out"
  case $result in PASS) exit 0 ;; FAIL) exit 1 ;; *) exit 7 ;; esac
fi
