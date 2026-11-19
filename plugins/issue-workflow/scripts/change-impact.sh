#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
. "$script_dir/config.sh"
export LC_ALL=C

usage() { echo 'usage: change-impact.sh [-C repo] select --inventory file [--base rev] [--head rev] [--no-worktree] [--out file]' >&2; exit 64; }
valid_path() {
  local path="$1" part
  [[ -n "$path" && "$path" != /* && ! "$path" =~ ^[A-Za-z]: && "$path" != *\\* && "$path" != *'|'* && "$path" != *'`'* && "$path" != *$'\t'* && "$path" != *$'\n'* && "$path" != */ && "$path" != *//* ]] || return 1
  local -a parts
  IFS=/ read -r -a parts <<<"$path"
  for part in "${parts[@]}"; do [[ "$part" != . && "$part" != .. ]] || return 1; done
}
inside() { [[ "$1" == "$2" || "$1" == "$2/"* ]]; }
excluded() { inside "$1" .claude/worktrees; }
hash40() { [[ "$1" =~ ^[0-9a-f]{40}$ ]]; }
git_cmd() { git -c core.quotepath=false "$@"; }

repo=''
if [[ "${1:-}" == -C ]]; then [[ $# -ge 3 && -n "$2" ]] || usage; repo="$2"; shift 2; fi
[[ "${1:-}" == select ]] || usage
shift
inventory='' base_rev='' head_rev=HEAD out='' no_worktree=false
base_set=false head_set=false
while (( $# )); do
  case "$1" in
    --inventory|--base|--head|--out)
      (( $# >= 2 )) && [[ -n "$2" && "$2" != --* ]] || usage
      case "$1" in
        --inventory) [[ -z "$inventory" ]] || usage; inventory="$2" ;;
        --base) [[ "$base_set" == false ]] || usage; base_rev="$2"; base_set=true ;;
        --head) [[ "$head_set" == false ]] || usage; head_rev="$2"; head_set=true ;;
        --out) [[ -z "$out" ]] || usage; out="$2" ;;
      esac
      shift 2 ;;
    --no-worktree) [[ "$no_worktree" == false ]] || usage; no_worktree=true; shift ;;
    *) usage ;;
  esac
done
[[ -n "$inventory" ]] || usage
command -v jq >/dev/null 2>&1 || usage
[[ -z "$repo" ]] || cd -- "$repo" || usage
git_cmd rev-parse --is-inside-work-tree >/dev/null 2>&1 || usage

tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
: > "$tmp/changes.raw"
: > "$tmp/extra.raw"
: > "$tmp/paths.raw"
: > "$tmp/canonical"
status=0
zero=0000000000000000000000000000000000000000
head="$zero" base="$zero"
if head_value="$(git_cmd rev-parse --verify "$head_rev^{commit}" 2>/dev/null)" && hash40 "${head_value%$'\r'}"; then
  head="${head_value%$'\r'}"
else
  printf 'DIAG unresolved_ref head\n' >> "$tmp/extra.raw"; status=3
fi
if [[ "$base_set" == false ]]; then base="$head"
elif base_value="$(git_cmd rev-parse --verify "$base_rev^{commit}" 2>/dev/null)" && hash40 "${base_value%$'\r'}"; then
  base="${base_value%$'\r'}"
else
  printf 'DIAG unresolved_ref base\n' >> "$tmp/extra.raw"; status=3
fi
worktree=excluded
if [[ "$no_worktree" == false && "$head" != "$zero" ]]; then
  current="$(git_cmd rev-parse --verify HEAD 2>/dev/null || true)"
  if [[ "${current%$'\r'}" == "$head" ]]; then worktree=included; fi
fi

collect_diff() {
  local kind="$1" line code old new path extra
  shift
  if ! git_cmd "$@" > "$tmp/git-output" 2>/dev/null; then
    printf 'DIAG git_failure %s\n' "$kind" >> "$tmp/extra.raw"; status=3; return
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -n "$line" ]] || continue
    IFS=$'\t' read -r code old new extra <<< "$line"
    if [[ "$code" =~ ^[AMT]$ && -n "${old:-}" && -z "${new:-}" ]] && valid_path "$old"; then
      excluded "$old" || { printf '%s %s\n' "${code/T/M}" "$old" >> "$tmp/changes.raw"; printf '%s\n' "$old" >> "$tmp/paths.raw"; }
    elif [[ "$code" == D && -n "${old:-}" && -z "${new:-}" ]] && valid_path "$old"; then
      excluded "$old" || { printf 'D %s\n' "$old" >> "$tmp/changes.raw"; printf '%s\n' "$old" >> "$tmp/paths.raw"; }
    elif [[ "$code" =~ ^[RC][0-9]+$ && -n "${old:-}" && -n "${new:-}" && -z "${extra:-}" ]] && valid_path "$old" && valid_path "$new"; then
      if ! excluded "$old" && ! excluded "$new"; then
        printf 'R %s %s\n' "$old" "$new" >> "$tmp/changes.raw"
        printf '%s\n%s\n' "$old" "$new" >> "$tmp/paths.raw"
      elif ! excluded "$old"; then printf 'D %s\n' "$old" >> "$tmp/changes.raw"; printf '%s\n' "$old" >> "$tmp/paths.raw"
      elif ! excluded "$new"; then printf 'A %s\n' "$new" >> "$tmp/changes.raw"; printf '%s\n' "$new" >> "$tmp/paths.raw"; fi
    else
      printf 'DIAG invalid_change changes\n' >> "$tmp/extra.raw"
    fi
  done < "$tmp/git-output"
}
if [[ "$head" != "$zero" && "$base" != "$zero" ]]; then
  collect_diff committed diff --name-status -M --no-color "$base" "$head"
  if [[ "$worktree" == included ]]; then
    collect_diff staged diff --cached --name-status -M
    collect_diff unstaged diff --name-status -M
    if git_cmd ls-files -o --exclude-standard > "$tmp/untracked" 2>/dev/null; then
      while IFS= read -r path || [[ -n "$path" ]]; do
        path="${path%$'\r'}"; [[ -n "$path" ]] || continue
        if ! valid_path "$path"; then printf 'DIAG invalid_change changes\n' >> "$tmp/extra.raw"; continue; fi
        excluded "$path" && continue
        printf 'A %s\n' "$path" >> "$tmp/changes.raw"
        printf '%s\n' "$path" >> "$tmp/paths.raw"
        printf 'DIAG untracked_path %s\n' "$path" >> "$tmp/extra.raw"
      done < "$tmp/untracked"
    else
      printf 'DIAG git_failure untracked\n' >> "$tmp/extra.raw"; status=3
    fi
  fi
fi
sort -u "$tmp/changes.raw" > "$tmp/changes"
sort -u "$tmp/paths.raw" > "$tmp/paths"
read -r -a shared_paths <<<"$(impact_shared_paths)"
while IFS= read -r path; do
  if [[ "$path" != */* ]]; then printf 'DIAG repo_shared_path %s\n' "$path" >> "$tmp/extra.raw"; continue; fi
  for prefix in "${shared_paths[@]}"; do
    if valid_path "$prefix" && inside "$path" "$prefix"; then
      printf 'DIAG repo_shared_path %s\n' "$path" >> "$tmp/extra.raw"; break
    fi
  done
done < "$tmp/paths"

resolver_output=''
if resolver_output="$(bash "$script_dir/test-inventory.sh" resolve "$inventory" --changes "$tmp/changes")"; then resolver_status=0
else resolver_status=$?; fi
if (( resolver_status != 0 )); then status=3; fi
printf '%s\n' "$resolver_output" | sed -n '/^DIAG /p' >> "$tmp/extra.raw"
if [[ -r "$inventory" ]]; then
  jq -r '.sharedPaths[]? | .path | select(type == "string")' "$inventory" 2>/dev/null | tr -d '\r' > "$tmp/inventory-shared" || : > "$tmp/inventory-shared"
  while IFS= read -r path; do
    while IFS= read -r prefix; do
      if valid_path "$prefix" && inside "$path" "$prefix"; then
        printf 'DIAG shared_change %s\n' "$path" >> "$tmp/extra.raw"
        break
      fi
    done < "$tmp/inventory-shared"
  done < "$tmp/paths"
fi
sort -u "$tmp/extra.raw" > "$tmp/diags"

inventory_blob="$zero"
if [[ -r "$inventory" ]] && inventory_value="$(git_cmd hash-object -- "$inventory" 2>/dev/null)" && hash40 "${inventory_value%$'\r'}"; then
  inventory_blob="${inventory_value%$'\r'}"
fi
printf '%s\n%s\n%s\n%s\n' "$inventory_blob" "$base" "$head" "$worktree" > "$tmp/canonical"
blob_for_path() {
  local path="$1" value
  if [[ "$worktree" == included ]]; then
    if [[ ! -e "$path" && ! -L "$path" ]]; then printf deleted; return; fi
    value="$(git_cmd hash-object -- "$path" 2>/dev/null)" || return 1
  else
    value="$(git_cmd rev-parse --verify "$head:$path" 2>/dev/null)" || { printf deleted; return; }
  fi
  value="${value%$'\r'}"; hash40 "$value" || return 1
  printf '%s' "$value"
}
while IFS= read -r line; do
  [[ -n "$line" ]] || continue
  read -r kind first second <<< "$line"
  blob="$(blob_for_path "$first")" || { blob=deleted; printf 'DIAG git_failure blob\n' >> "$tmp/diags"; status=3; }
  printf '%s %s\n' "$line" "$blob" >> "$tmp/canonical"
  if [[ "$kind" == R ]]; then
    blob="$(blob_for_path "$second")" || { blob=deleted; printf 'DIAG git_failure blob\n' >> "$tmp/diags"; status=3; }
    printf '%s %s\n' "$second" "$blob" >> "$tmp/canonical"
  fi
done < "$tmp/changes"
sort -u "$tmp/diags" > "$tmp/diags.sorted"
fingerprint="$(git_cmd hash-object -- "$tmp/canonical")"
fingerprint="${fingerprint%$'\r'}"

selection=selective
if [[ "$resolver_output" == SELECTION=all* || -s "$tmp/diags.sorted" ]]; then selection=all; fi
first_diag=''
if [[ -s "$tmp/diags.sorted" ]]; then
  IFS=' ' read -r _ first_diag _ < "$tmp/diags.sorted"
fi
[[ -n "$first_diag" ]] || first_diag=invalid_change
if [[ -r "$inventory" ]]; then
  jq -r 'if (.tests | type) == "array" then .tests[] | select((.id|type)=="string" and (.domain|type)=="string") | [.id,.domain] | @tsv else empty end' "$inventory" 2>/dev/null | tr -d '\r' | sort -u > "$tmp/tests" || : > "$tmp/tests"
else : > "$tmp/tests"; fi
declare -A domain_kinds=()
while IFS= read -r resolver_line; do
  read -r tag resolver_domain kind _ <<< "$resolver_line"
  if [[ "$tag" == DOMAIN && -n "$resolver_domain" && -z "${domain_kinds[$resolver_domain]+x}" ]]; then
    domain_kinds["$resolver_domain"]="$kind"
  fi
done <<< "$resolver_output"
{
  printf 'SELECTION=%s\nBASE: %s\nHEAD: %s\nWORKTREE: %s\nFINGERPRINT: %s\n' "$selection" "$base" "$head" "$worktree" "$fingerprint"
  cat "$tmp/diags.sorted"
  sed 's/^/CHANGE /' "$tmp/changes"
  printf '%s\n' "$resolver_output" | sed -n '/^DOMAIN /p'
  selected=0 not_selected=0
  while IFS=$'\t' read -r id domain; do
    [[ -n "$id" ]] || continue
    reason=not_impacted decision=not_selected
    if [[ "$selection" == all ]]; then
      reason="escalated:$first_diag"; decision=selected
      if [[ "$first_diag" == shared_change ]]; then reason="shared_change:$domain"; fi
    else
      domain_kind="${domain_kinds[$domain]-}"
      case "$domain_kind" in
        changed) reason="domain_changed:$domain"; decision=selected ;;
        consumer) reason="consumer_of_changed:$domain"; decision=selected ;;
        shared) reason="shared_change:$domain"; decision=selected ;;
      esac
    fi
    if [[ "$decision" == selected ]]; then selected=$((selected+1)); else not_selected=$((not_selected+1)); fi
    test_fingerprint="$(printf '%s %s' "$fingerprint" "$id" | git_cmd hash-object --stdin)"
    printf 'DECISION %s %s %s %s\n' "$id" "$decision" "$reason" "${test_fingerprint%$'\r'}"
  done < "$tmp/tests"
  printf 'SELECTED: %s\nNOT_SELECTED: %s\n' "$selected" "$not_selected"
} > "$tmp/output"
cat "$tmp/output"
[[ -z "$out" ]] || cat "$tmp/output" > "$out"
exit "$status"
