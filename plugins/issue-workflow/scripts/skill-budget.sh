#!/usr/bin/env bash
# The single authority for skill loading budgets. precheck evidence is diagnostic
# only; it is never PASS evidence for the full gate, CI, or verifier.
# precheck accepts --skills, --fixture, and --base-skills for synthetic fixtures.
set -u
set -o pipefail
export LC_ALL=C

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
plugin_root="$(cd -- "$script_dir/.." && pwd)"
usage() {
  printf 'usage: skill-budget.sh check [--skills DIR] [--fixture FILE] [--base-rev REV | --base-skills DIR] [--skill NAME]...\n       skill-budget.sh precheck --out FILE [--base-rev REV] [--changes FILE] [--skills DIR] [--fixture FILE] [--base-skills DIR]\n' >&2
  exit 64
}
error() { printf 'skill-budget: %s\n' "$*" >&2; return 1; }
jqr() { jq "$@" | tr -d '\r'; }
bytes() { tr -d '\r' < "$1" | wc -c | tr -d '[:space:]'; }
now_ms() {
  local sec frac
  sec=${EPOCHREALTIME%.*}; frac=${EPOCHREALTIME#*.}
  printf '%s\n' "$((10#$sec * 1000 + 10#${frac:0:3}))"
}
base_bytes() {
  local skill=$1 relative=$2 path
  if [[ -n $base_skills ]]; then
    path="$base_skills/$skill/$relative"
    [[ -f $path ]] && bytes "$path" || printf '%s\n' '-'
  elif [[ -n $base_rev ]]; then
    path="plugins/issue-workflow/skills/$skill/$relative"
    if git -C "$plugin_root" cat-file -e "$base_rev:$path" 2>/dev/null; then
      git -C "$plugin_root" cat-file -p "$base_rev:$path" | tr -d '\r' | wc -c | tr -d '[:space:]'
    else
      printf '%s\n' '-'
    fi
  else
    printf '%s\n' '-'
  fi
}
check() {
  local count i name skill mode full before after file ref size base change failure=0
  local -a loads files causes
  local -A loaded
  [[ -f $fixture && -d $skills ]] || { error 'skills or fixture missing'; return 1; }
  jq -e '.scenarios | type == "array"' "$fixture" >/dev/null 2>&1 || { error 'invalid fixture'; return 1; }
  count=$(jqr '.scenarios | length' "$fixture") || return 1
  if (( count < 8 )); then error "expected at least 8 scenarios, found $count"; failure=1; fi
  for name in auto-packages-fix develop-auto-full; do
    if ! jq -e --arg n "$name" '.scenarios | any(.name == $n)' "$fixture" >/dev/null; then
      error "missing scenario $name"; failure=1
    fi
  done
  for ((i=0; i<count; i++)); do
    name=$(jqr -r ".scenarios[$i].name" "$fixture") || return 1
    skill=$(jqr -r ".scenarios[$i].skill" "$fixture") || return 1
    if (( ${#selected[@]} )); then
      local wanted=false choice
      for choice in "${selected[@]}"; do [[ $choice == "$skill" ]] && wanted=true; done
      [[ $wanted == true ]] || continue
    fi
    mode=$(jqr -r ".scenarios[$i].mode" "$fixture") || return 1
    full=$(jqr -r ".scenarios[$i].fullLoading" "$fixture") || return 1
    before=$(jqr -r --arg s "$skill" '.beforeBytes[$s] // empty' "$fixture") || return 1
    mapfile -t loads < <(jqr -r ".scenarios[$i].loads[]" "$fixture")
    if [[ $mode != APPROVE && $mode != AUTO ]]; then error "$name: invalid mode $mode"; failure=1; continue; fi
    if [[ ! $before =~ ^[0-9]+$ ]]; then error "$name: no beforeBytes for $skill"; failure=1; continue; fi
    if [[ ! -f $skills/$skill/SKILL.md ]]; then error "$name: unknown skill $skill"; failure=1; continue; fi
    files=("SKILL.md")
    loaded=()
    local scenario_fail=0
    for ref in "${loads[@]}"; do
      file="$skills/$skill/references/$ref.md"
      if [[ ! -f $file ]]; then error "$name: loads missing reference $ref"; scenario_fail=1; continue; fi
      files+=("references/$ref.md")
      loaded["$ref"]=1
    done
    if [[ $full == true ]]; then
      for file in "$skills/$skill"/references/*.md; do
        [[ -f $file ]] || continue
        ref=${file##*/}; ref=${ref%.md}
        if [[ -z ${loaded[$ref]:-} ]]; then error "$name: full loading misses reference $ref"; scenario_fail=1; fi
      done
    fi
    after=0; causes=()
    for file in "${files[@]}"; do
      size=$(bytes "$skills/$skill/$file") || return 1
      base=$(base_bytes "$skill" "$file") || return 1
      after=$((after + size))
      if [[ $base == - ]]; then
        change=-
        causes+=("$size"$'\t'"$file"$'\t'"+$size")
      else
        change=$((size - base))
        (( change > 0 )) && causes+=("$change"$'\t'"$file"$'\t'"+$change")
        (( change > 0 )) && change="+$change"
      fi
      printf 'skill-loading-ref: %s %s bytes=%s base=%s change=%s\n' "$name" "$file" "$size" "$base" "$change"
    done
    printf 'skill-loading: %s %s before=%d after=%d delta=%d margin=%d\n' \
      "$name" "$mode" "$before" "$after" "$((after-before))" "$((before-1-after))"
    if [[ $full != true ]] && (( after >= before )); then
      error "$name: loads $after bytes, not less than the unsplit $before"
      scenario_fail=1
    fi
    if (( scenario_fail )); then
      failure=1
      if (( ${#causes[@]} )); then
        while IFS=$'\t' read -r size file change; do
          printf 'skill-loading-cause: %s %s change=%s\n' "$name" "$file" "$change"
        done < <(printf '%s\n' "${causes[@]}" | sort -t $'\t' -k1,1nr -k2,2)
      fi
      printf '%s\n' 'skill-loading-advice: shorten text without losing semantics or safety, load references conditionally; never raise beforeBytes or disable the test'
    fi
  done
  return "$failure"
}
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
precheck() {
  local started ended elapsed head tree result list path skill tmp check_output
  local -a affected=() paths=()
  started=$(now_ms)
  head=$(git rev-parse HEAD 2>/dev/null) || { error 'git HEAD unavailable'; return 1; }
  tree=$(worktree_tree) || { error 'worktree tree unavailable'; return 1; }
  if [[ -n $changes ]]; then
    [[ -f $changes ]] || { error 'changes file missing'; return 1; }
    while IFS= read -r path || [[ -n $path ]]; do
      [[ $path =~ ^[AMDR][[:space:]]+(.+)$ ]] || usage
      paths+=("${BASH_REMATCH[1]}")
    done < "$changes"
  else
    mapfile -t paths < <({ git diff --name-only "${base_rev:-HEAD}"; git ls-files --others --exclude-standard; } | tr -d '\r')
  fi
  for path in "${paths[@]}"; do
    if [[ $path == plugins/issue-workflow/tests/fixtures/skill-loading/scenarios.json ]]; then
      mapfile -t affected < <(jqr -r '.scenarios[].skill' "$fixture" | sort -u)
      break
    elif [[ $path =~ ^plugins/issue-workflow/skills/([^/]+)/SKILL\.md$ || $path =~ ^plugins/issue-workflow/skills/([^/]+)/references/[^/]+\.md$ ]]; then
      affected+=("${BASH_REMATCH[1]}")
    fi
  done
  if (( ${#affected[@]} )); then
    mapfile -t affected < <(printf '%s\n' "${affected[@]}" | sort -u)
    list=$(IFS=,; printf '%s' "${affected[*]}")
    selected=("${affected[@]}")
    check_output=$(check 2>&1) && result=PASS || result=FAIL
  else
    list=-; result=SKIPPED; check_output='reason: no_skill_change'
  fi
  ended=$(now_ms); elapsed=$((ended-started))
  [[ -n $out ]] || usage
  tmp=$(mktemp "${out}.tmp.XXXXXXXX") || { error 'cannot create evidence'; return 1; }
  {
    printf 'PRECHECK: skill-budget\nTASK: SEL-iw-skill-loading\nHEAD: %s\nTREE: %s\nSKILLS: %s\nRESULT: %s\nELAPSED_MS: %s\n' "$head" "$tree" "$list" "$result" "$elapsed"
    [[ -z $check_output ]] || printf '%s\n' "$check_output"
  } > "$tmp"
  mv -- "$tmp" "$out" || { rm -f -- "$tmp"; return 1; }
  printf 'skill-budget: precheck result=%s elapsed_ms=%s skills=%s\n' "$result" "$elapsed" "$list"
  [[ $result != FAIL ]]
}

(( $# )) || usage
command=$1; shift
[[ $command == check || $command == precheck ]] || usage
skills="$plugin_root/skills" fixture="$plugin_root/tests/fixtures/skill-loading/scenarios.json"
base_rev='' base_skills='' out='' changes=''
declare -a selected=()
while (( $# )); do
  case $1 in
    --skills|--fixture|--base-rev|--base-skills|--out|--changes|--skill)
      (( $# >= 2 )) && [[ -n $2 ]] || usage
      case $1 in
        --skills) skills=$2 ;; --fixture) fixture=$2 ;; --base-rev) base_rev=$2 ;;
        --base-skills) base_skills=$2 ;; --out) out=$2 ;; --changes) changes=$2 ;;
        --skill) [[ $command == check ]] || usage; selected+=("$2") ;;
      esac
      shift 2 ;;
    *) usage ;;
  esac
done
[[ $command == precheck || -z $base_rev || -z $base_skills ]] || usage
if [[ $command == check ]]; then
  [[ -z $out && -z $changes ]] || usage
  check
else
  [[ -n $out ]] || usage
  precheck
fi
