#!/usr/bin/env bash
# Usage: evidence-impact.sh [-C repo] snapshot --out file
#        evidence-impact.sh [-C repo] resolve --evidence file --snapshot file
#          [--changed file]... [--out file]
# Snapshot format: HEAD, optional CONFIG fingerprint, then the Path/Blob table.
# Exit 0: resolved; 3: evidence missing/malformed; 64: invalid usage.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$script_dir/config.sh"

usage() { echo 'usage: evidence-impact.sh [-C repo] snapshot --out file | resolve --evidence file --snapshot file [--changed file]... [--out file]' >&2; exit 64; }
valid_path() {
  local path="$1" part
  [[ -n "$path" && "$path" != /* && ! "$path" =~ ^[A-Za-z]: && "$path" != *\\* && "$path" != *'|'* && "$path" != *'`'* && "$path" != *$'\t'* && "$path" != *$'\n'* && "$path" != */ && "$path" != *//* ]] || return 1
  local -a parts
  IFS=/ read -r -a parts <<<"$path"
  for part in "${parts[@]}"; do [[ "$part" != . && "$part" != .. ]] || return 1; done
}
inside() { [[ "$1" == "$2" || "$1" == "$2/"* ]]; }
excluded() { inside "$1" .claude/worktrees; }
hash40() { [[ "$1" =~ ^[0-9a-fA-F]{40}$ ]]; }
git_lines() {
  local line
  while IFS= read -r line; do printf '%s\n' "${line%$'\r'}"; done < <(git -c core.quotepath=false "$@")
}
dirty_paths() {
  git_lines diff --no-renames --name-only HEAD
  git_lines ls-files -o --exclude-standard
}
blob_now() {
  local value
  if [[ -e "$1" || -L "$1" ]]; then
    value="$(git hash-object -- "$1")" || return 1
    value="${value%$'\r'}"
    hash40 "$value" || return 1
    printf '%s' "$value"
  else
    printf deleted
  fi
}
blob_at() {
  local value
  value="$(git rev-parse --verify "$1:$2" 2>/dev/null)" || { printf deleted; return; }
  value="${value%$'\r'}"
  hash40 "$value" || return 1
  printf '%s' "$value"
}
collect_dirty() {
  local path
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    excluded "$path" && continue
    valid_path "$path" || return 1
    dirty["$path"]=1
  done < <(dirty_paths)
}
emit_snapshot() {
  local head config path
  head="$(git rev-parse --verify HEAD 2>/dev/null)" || return 1
  head="${head%$'\r'}"
  hash40 "$head" || return 1
  declare -A dirty=()
  collect_dirty || return 1
  config="$(config_fingerprint)" || config=unavailable
  printf 'HEAD: %s\nCONFIG: %s\n| Path | Blob |\n|---|---|\n' "$head" "$config"
  for path in "${!dirty[@]}"; do
    printf '| `%s` | %s |\n' "$path" "$(blob_now "$path")"
  done | LC_ALL=C sort
}

parse_table() {
  local mode="$1" file="$2"
  awk -v mode="$mode" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function fields(line,a, n,i) {
      n=split(line,a,"|"); if (trim(a[1])!="" || trim(a[n])!="") return 0
      for(i=2;i<n;i++) a[i-1]=trim(a[i]); return n-2
    }
    BEGIN { header=(mode=="snapshot" ? "Path Blob" : "Criterion Kind Paths Evidence Head Result Reusable Always Source"); seen=0; sep=0; head_seen=0; config_seen=0; rows=0 }
    { sub(/\r$/, ""); line=trim($0)
      if(mode=="snapshot" && !seen && line ~ /^HEAD: /) { if(head_seen++) exit 3; print "HEAD\t" substr(line,7); next }
      if(mode=="snapshot" && !seen && line ~ /^CONFIG: /) { if(config_seen++) exit 3; print "CONFIG\t" substr(line,9); next }
      if(line !~ /^\|/) next
      n=fields(line,a)
      if(!seen) {
        expected=(mode=="snapshot" ? 2 : 9)
        if(n!=expected) next
        joined=""; for(i=1;i<=n;i++) joined=joined (i==1 ? "" : " ") a[i]
        if(joined!=header) next
        seen=1; next
      }
      if(!sep) {
        for(i=1;i<=n;i++) if(a[i] !~ /^:?-+:?$/) exit 3
        if(n!=expected) exit 3
        sep=1; next
      }
      rows++
      if(mode=="snapshot") {
        if(n!=2 || a[1] !~ /^`[^`]+`$/) exit 3
        print "ROW\t" substr(a[1],2,length(a[1])-2) "\t" a[2]
      } else {
        if(n!=9) { print "BAD\034" (n>0 ? a[1] : "unknown"); next }
        for(i=1;i<=n;i++) if(a[i] ~ /[\t\034]/) { print "BAD\034" a[1]; next }
        printf "ROW"; for(i=1;i<=n;i++) printf "\034%s",a[i]; printf "\n"
      }
    }
    END { if(!seen || !sep || (mode=="snapshot" && head_seen!=1) || (mode=="evidence" && rows==0)) exit 3 }
  ' "$file"
}

repo=''
if [[ "${1:-}" == -C ]]; then [[ $# -ge 3 ]] || usage; repo="$2"; shift 2; fi
[[ $# -gt 0 ]] || usage
mode="$1"; shift
case "$mode" in snapshot|resolve) ;; *) usage ;; esac
if [[ -n "$repo" ]]; then cd "$repo" || usage; fi
git rev-parse --show-toplevel >/dev/null 2>&1 || usage
out='' evidence='' snapshot=''
changed_files=()
while [[ $# -gt 0 ]]; do
  [[ $# -ge 2 ]] || usage
  case "$1" in
    --out) [[ -z "$out" && -n "$2" ]] || usage; out="$2" ;;
    --evidence) [[ "$mode" == resolve && -z "$evidence" && -n "$2" ]] || usage; evidence="$2" ;;
    --snapshot) [[ "$mode" == resolve && -z "$snapshot" && -n "$2" ]] || usage; snapshot="$2" ;;
    --changed) [[ "$mode" == resolve && -n "$2" ]] || usage; changed_files+=("$2") ;;
    *) usage ;;
  esac
  shift 2
done
if [[ "$mode" == snapshot ]]; then
  [[ -n "$out" ]] || usage
  emit_snapshot > "$out"
  exit
fi
[[ -n "$evidence" && -n "$snapshot" ]] || usage
if [[ ! -r "$evidence" ]] || ! parsed="$(parse_table evidence "$evidence")"; then
  printf 'REUSE: 0\n'
  exit 3
fi

declare -a rows=()
while IFS= read -r line; do [[ -n "$line" ]] && rows+=("$line"); done <<<"$parsed"
stale=false
if [[ ! -r "$snapshot" ]] || ! parsed_snapshot="$(parse_table snapshot "$snapshot")"; then stale=true; fi
declare -A snapshot_blobs=() dirty=() changes=()
s0=''; s_config=''
if [[ "$stale" == false ]]; then
  while IFS=$'\t' read -r type key value; do
    if [[ "$type" == HEAD ]]; then s0="$key"; continue; fi
    if [[ "$type" == CONFIG ]]; then s_config="$key"; continue; fi
    [[ "$type" == ROW ]] || { stale=true; continue; }
    valid_path "$key" && ! excluded "$key" && [[ -z "${snapshot_blobs[$key]+x}" ]] && { hash40 "$value" || [[ "$value" == deleted ]]; } || { stale=true; continue; }
    snapshot_blobs["$key"]="$value"
  done <<<"$parsed_snapshot"
fi
config_changed=true
if current_config="$(config_fingerprint)" && [[ -n "$s_config" && "$s_config" != unavailable && "$s_config" == "$current_config" ]]; then config_changed=false; fi
h1="$(git rev-parse --verify HEAD 2>/dev/null || true)"; h1="${h1%$'\r'}"
if ! hash40 "$s0" || ! hash40 "$h1" || ! git cat-file -e "$s0^{commit}" 2>/dev/null || ! git merge-base --is-ancestor "$s0" "$h1"; then stale=true; fi
unknown=false
if [[ "$stale" == false ]]; then
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    excluded "$path" && continue
    valid_path "$path" || { unknown=true; continue; }
    changes["$path"]=1
  done < <(git_lines diff --no-renames --name-only "$s0" "$h1")
  collect_dirty || unknown=true
  for path in "${!snapshot_blobs[@]}" "${!dirty[@]}"; do
    [[ -n "$path" ]] || continue
    before="${snapshot_blobs[$path]-}"
    [[ -n "$before" ]] || before="$(blob_at "$s0" "$path")"
    if [[ -n "${dirty[$path]+x}" ]]; then after="$(blob_now "$path")"; else after="$(blob_at "$h1" "$path")"; fi
    [[ "$before" == "$after" ]] || changes["$path"]=1
  done
fi
for file in "${changed_files[@]}"; do
  if [[ ! -r "$file" ]]; then unknown=true; continue; fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -n "$line" ]] || continue
    if [[ "$line" =~ ^[[:space:]]*-[[:space:]]*\`([^\`]+)\`[[:space:]]*$ ]]; then
      path="${BASH_REMATCH[1]}"
      valid_path "$path" || { unknown=true; continue; }
      excluded "$path" || changes["$path"]=1
    else unknown=true; fi
  done < "$file"
done

declare -a ordered_changes=() shared_paths=() ui_paths=()
mapfile -t ordered_changes < <(printf '%s\n' "${!changes[@]}" | sed '/^$/d' | LC_ALL=C sort)
read -r -a shared_paths <<<"$(impact_shared_paths)"
read -r -a ui_paths <<<"$(impact_ui_paths)"
for prefix in "${shared_paths[@]}" "${ui_paths[@]}"; do valid_path "$prefix" || unknown=true; done

impact_shared=''; impact_unmapped=''
for path in "${ordered_changes[@]}"; do
  if [[ "$path" != */* ]]; then impact_shared="$path"; break; fi
  for prefix in "${shared_paths[@]}"; do if inside "$path" "$prefix"; then impact_shared="$path"; break; fi; done
  [[ -z "$impact_shared" ]] || break
done

# Parse all row paths before deciding whether a change is unowned.
declare -a all_paths=()
for row in "${rows[@]}"; do
  IFS=$'\034' read -r tag criterion kind paths evidence_field row_head result reusable always source <<<"$row"
  [[ "$tag" == ROW ]] || continue
  paths="${paths//\`/}"
  paths="${paths//,/ }"
  read -r -a pieces <<<"$paths"
  for prefix in "${pieces[@]}"; do valid_path "$prefix" && [[ "$prefix" != '*' && "$prefix" != unknown ]] && all_paths+=("$prefix"); done
done
for path in "${ordered_changes[@]}"; do
  covered=false
  for prefix in "${all_paths[@]}"; do if inside "$path" "$prefix" || inside "$prefix" "$path"; then covered=true; break; fi; done
  if [[ "$covered" == false ]]; then impact_unmapped="$path"; break; fi
done

output='| Criterion | Decision | Reason | Source | Head |'$'\n''|---|---|---|---|---|'$'\n'
reuse_count=0; reverify_count=0
for row in "${rows[@]}"; do
  IFS=$'\034' read -r tag criterion kind paths evidence_field row_head result reusable always source <<<"$row"
  decision=reverify; reason=''; path_list=()
  if [[ "$tag" != ROW ]]; then reason=malformed_row; criterion="${criterion:-unknown}"; source=''; row_head=''
  elif [[ -z "$criterion" || -z "$kind" || -z "$evidence_field" || -z "$row_head" || -z "$result" || -z "$reusable" || -z "$always" || -z "$source" || "$criterion" == *'|'* || "$source" == *'|'* || "$reusable" != yes && "$reusable" != no || "$always" != yes && "$always" != no ]]; then reason=malformed_row
  elif ! evidence_reuse_enabled; then reason=reuse_disabled
  elif [[ "$always" == yes ]]; then reason=always_reverify
  elif [[ "$result" != PASS ]]; then reason=previous_not_pass
  elif [[ "$reusable" == no ]]; then reason=not_reusable
  elif [[ -z "$paths" || "${paths//\`/}" == unknown || "${paths//\`/}" == '*' ]]; then reason=unknown_paths
  else
    paths="${paths//\`/}"; paths="${paths//,/ }"
    read -r -a path_list <<<"$paths"
    for prefix in "${path_list[@]}"; do valid_path "$prefix" || { reason=malformed_row; break; }; done
    if [[ -z "$reason" && "$stale" == true ]]; then reason=stale_snapshot
    elif [[ -z "$reason" ]] && { ! hash40 "$row_head" || ! git cat-file -e "$row_head^{commit}" 2>/dev/null || ! git merge-base --is-ancestor "$row_head" "$s0"; }; then reason=stale_head
    elif [[ -z "$reason" && "$config_changed" == true ]]; then reason=config_changed
    elif [[ -z "$reason" && "$unknown" == true ]]; then reason=unknown_changes
    elif [[ -z "$reason" && -n "$impact_shared" ]]; then reason="shared_change:$impact_shared"
    elif [[ -z "$reason" && -n "$impact_unmapped" ]]; then reason="unmapped_change:$impact_unmapped"
    else
      if [[ "$kind" == browser ]]; then
        for path in "${ordered_changes[@]}"; do
          for prefix in "${ui_paths[@]}"; do if inside "$path" "$prefix"; then reason="ui_change:$path"; break 2; fi; done
        done
      fi
      if [[ -z "$reason" ]]; then
        for path in "${ordered_changes[@]}"; do
          for prefix in "${path_list[@]}"; do
            if inside "$path" "$prefix" || inside "$prefix" "$path"; then reason="path_changed:$path"; break 2; fi
          done
        done
      fi
    fi
  fi
  if [[ -z "$reason" ]]; then decision=reuse; reason=unchanged; reuse_count=$((reuse_count+1)); else reverify_count=$((reverify_count+1)); fi
  output+="| $criterion | $decision | $reason | $source | $row_head |"$'\n'
done
output+="REUSE: $reuse_count"$'\n'"REVERIFY: $reverify_count"$'\n'
printf '%s' "$output"
if [[ -n "$out" ]]; then printf '%s' "$output" > "$out"; fi
