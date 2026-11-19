#!/usr/bin/env bash
# Generation fence for AUTO role attempts. CLI and library: sourcing defines
# only fence_* functions and FENCE_* variables and runs nothing.
# The generation counts per context <ctx>, never per role, so that parallel
# wp-<id> siblings do not fence each other; it only ever rises.
# Files below .claude/worktrees/workflow/issue-<issue>/ of the main repository
# (resolved through the git common dir, so linked worktrees reach the same files):
#   recovery/generations.json     {schema:1,runId,contexts:{<ctx>:{role,generation,attemptId,publishedGeneration}}}
#   recovery/fence-rejects.jsonl  append-only, one record per reject
#   attempts/<ctx>/g<generation>/ staged tree, mirrors the workflow directory
# Token format: <ctx>:<generation>:<attemptId>.
# mint <issue> <ctx> --role <role>       generation + 1, prints the new identity
# current <issue> <ctx>                  read-only
# check <issue> <ctx> --token <t> --operation <op>
# evidence <issue> <ctx> --generation <g>  read-only: directory of any generation
# rejects <issue>                        read-only: the reject records
# stage <issue> <ctx> <canonical path> [--seed <canonical path>]... [--seed-previous]
#   prints the path of the canonical file inside the attempt directory; seeds
#   never overwrite a staged file. CLAUDE_ISSUE_ATTEMPT_FENCE of the same ctx
#   selects its generation, so that a late attempt stays in its own directory.
#   A canonical path is absolute or relative to the main repository.
# publish <issue> <ctx> --token <t>      moves the staged tree to its canonical
#   paths under the lock; publishedGeneration is written last.
# fence_guard <issue> <operation>        library function: no-op when
#   CLAUDE_ISSUE_ATTEMPT_FENCE is unset, otherwise check, silent when current.
# Without a chain (no generations entry for <ctx>) stage and publish are
# pass-through. Exits: 0 ok, 3 {error:no_chain}, 4 {error:invalid_configuration}
# or {error:invalid_generations}, 5 {error:stale_attempt,reason:STALE_ATTEMPT,...},
# 6 {error:lock_timeout} (nothing written), 64 usage.
# Knob: CLAUDE_ISSUE_FENCE_LOCK_SECONDS=30, positive. A lock is broken only when
# it is at least that old and its owner process is gone, never under a live
# holder; a waiter gives up after that time plus two seconds.

FENCE_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/attempt-fence.sh"
: "${FENCE_LOCK_HELD:=}"

fence_jq() { jq "$@" | tr -d '\r'; }

fence_usage() {
  echo 'usage: attempt-fence.sh mint <issue> <ctx> --role <role> | current <issue> <ctx> | check <issue> <ctx> --token <token> --operation <op> | evidence <issue> <ctx> --generation <g> | rejects <issue> | stage <issue> <ctx> <canonical path> [--seed <canonical path>]... [--seed-previous] | publish <issue> <ctx> --token <token>' >&2
  exit 64
}

fence_die() { printf '{"error":"%s"}\n' "$1"; exit "$2"; }

# Sets the FENCE_* paths of <issue>. Returns 64 outside a git repository.
fence_paths() {
  local common
  common="$(git rev-parse --git-common-dir 2>/dev/null)" || return 64
  FENCE_ROOT="$(cd "$common/.." && pwd -P)" || return 64
  FENCE_WORKFLOW="$FENCE_ROOT/.claude/worktrees/workflow/issue-$1"
  FENCE_RECOVERY="$FENCE_WORKFLOW/recovery"
  FENCE_GENERATIONS="$FENCE_RECOVERY/generations.json"
  FENCE_REJECTS="$FENCE_RECOVERY/fence-rejects.jsonl"
  FENCE_LOCK="$FENCE_RECOVERY/.fence.lock"
}

fence_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }

# True when the lock is old enough and no live process owns it.
fence_lock_stale() {
  local limit="$1" mtime owner=''
  mtime="$(fence_mtime "$FENCE_LOCK")" || return 1
  (( $(date -u +%s) - mtime >= limit )) || return 1
  [[ -f "$FENCE_LOCK/owner" ]] && owner="$(<"$FENCE_LOCK/owner")"
  [[ "$owner" =~ ^[1-9][0-9]*$ ]] && kill -0 "$owner" 2>/dev/null && return 1
  return 0
}

# mkdir that is exclusive even where mkdir(1) is not: uutils mkdir 0.8.0
# (Ubuntu 25.10) lets two concurrent callers both succeed. A noclobber claim
# file (O_EXCL, done by bash itself) admits one mkdir at a time; a claim left
# by a killed caller is reaped once it is <limit> seconds old. Reaping renames
# the claim first and judges the renamed file, so a waiter that read an old
# mtime never deletes a fresh claim taken in the meantime; it puts it back.
fence_mkdir_excl() {
  local dir="$1" limit="$2" claim="$1.claim" reaped mtime rc=1
  if ( set -C; printf '%s\n' "$$" >"$claim" ) 2>/dev/null; then
    mkdir "$dir" 2>/dev/null && rc=0
    rm -f "$claim"
  elif mtime="$(fence_mtime "$claim")" && (( $(date -u +%s) - mtime >= limit )); then
    reaped="$claim.reap.$$"
    if mv -f "$claim" "$reaped" 2>/dev/null; then
      if mtime="$(fence_mtime "$reaped")" && (( $(date -u +%s) - mtime >= limit )); then
        rm -f "$reaped"
      else
        ( set -C; cat "$reaped" >"$claim" ) 2>/dev/null
        rm -f "$reaped"
      fi
    fi
  fi
  return "$rc"
}

# The break mutex makes the staleness decision and the removal one step: a
# second waiter must not remove the fresh lock of the waiter that broke first.
fence_lock_break() {
  local limit="$1" mutex="$FENCE_LOCK.break" mtime
  fence_lock_stale "$limit" || return 0
  if fence_mkdir_excl "$mutex" "$limit"; then
    if fence_lock_stale "$limit"; then
      rm -f "${FENCE_LOCK:?}/owner"
      rmdir "$FENCE_LOCK" 2>/dev/null || true
    fi
    rmdir "$mutex" 2>/dev/null || true
  elif mtime="$(fence_mtime "$mutex")" && (( $(date -u +%s) - mtime >= limit )); then
    rmdir "$mutex" 2>/dev/null || true
  fi
}

# fence_paths must have run. Returns 6 on timeout. Must not run in a subshell.
fence_lock_acquire() {
  local limit="${CLAUDE_ISSUE_FENCE_LOCK_SECONDS:-30}" deadline
  deadline=$((SECONDS + limit + 2))
  mkdir -p "$FENCE_RECOVERY"
  while :; do
    if fence_mkdir_excl "$FENCE_LOCK" "$limit"; then
      FENCE_LOCK_HELD=1
      printf '%s\n' "$$" >"$FENCE_LOCK/owner"
      return 0
    fi
    fence_lock_break "$limit"
    (( SECONDS < deadline )) || return 6
    sleep 0.05
  done
}

fence_lock_release() {
  [[ -n "$FENCE_LOCK_HELD" ]] || return 0
  FENCE_LOCK_HELD=
  rm -f "${FENCE_LOCK:?}/owner"
  rmdir "$FENCE_LOCK" 2>/dev/null || true
}

fence_lock_seconds_valid() { [[ "${CLAUDE_ISSUE_FENCE_LOCK_SECONDS:-30}" =~ ^[1-9][0-9]*$ ]]; }

# Prints the entry of <ctx> with the runId; 3 without a chain, 4 when unreadable.
fence_entry() {
  local doc entry
  [[ -f "$FENCE_GENERATIONS" ]] || return 3
  doc="$(fence_jq -ce 'select(.schema == 1 and (.contexts | type == "object"))' "$FENCE_GENERATIONS")" || return 4
  entry="$(fence_jq -c --arg ctx "$1" '.runId as $run | (.contexts[$ctx] // empty) | . + {runId:$run}' <<<"$doc")"
  [[ -n "$entry" ]] || return 3
  printf '%s\n' "$entry"
}

fence_write_generations() {
  local temp
  temp="$(mktemp "$FENCE_RECOVERY/.generations.json.XXXXXX")"
  if ! printf '%s\n' "$1" >"$temp"; then rm -f "${temp:?}"; return 1; fi
  if ! mv -f "$temp" "$FENCE_GENERATIONS"; then rm -f "${temp:?}"; return 1; fi
}

# Raises the generation of <ctx>; the caller holds the lock. Sets
# FENCE_RUN_ID, FENCE_GENERATION and FENCE_ATTEMPT_ID. Returns 4 when unreadable.
fence_mint_locked() {
  local ctx="$1" role="$2" doc
  if [[ -f "$FENCE_GENERATIONS" ]]; then
    doc="$(fence_jq -ce 'select(.schema == 1 and (.contexts | type == "object"))' "$FENCE_GENERATIONS")" || return 4
  else
    doc="$(fence_jq -cn --arg run "$(date -u +%s)-$(printf '%04x%04x' "$RANDOM" "$RANDOM")" \
      '{schema:1,runId:$run,contexts:{}}')"
  fi
  FENCE_RUN_ID="$(fence_jq -r '.runId' <<<"$doc")"
  FENCE_GENERATION=$(( $(fence_jq -r --arg ctx "$ctx" '.contexts[$ctx].generation // 0' <<<"$doc") + 1 ))
  FENCE_ATTEMPT_ID="$FENCE_RUN_ID-$ctx-g$FENCE_GENERATION"
  doc="$(fence_jq -c --arg ctx "$ctx" --arg role "$role" --argjson generation "$FENCE_GENERATION" \
    --arg attemptId "$FENCE_ATTEMPT_ID" \
    '.contexts[$ctx] = {role:$role,generation:$generation,attemptId:$attemptId,
      publishedGeneration:(.contexts[$ctx].publishedGeneration // null)}' <<<"$doc")"
  fence_write_generations "$doc"
}

# Appends one record; requested and current are generations, or attempt numbers
# for role-recovery.sh fence --attempt (operation "fence-attempt").
fence_append_reject() {
  local ctx="$1" role="$2" operation="$3" requested="$4" current="$5"
  mkdir -p "$FENCE_RECOVERY"
  fence_jq -cn --argjson time "$(date -u +%s)" --arg ctx "$ctx" --arg role "$role" --arg operation "$operation" \
    --argjson requested "$requested" --argjson current "$current" \
    '{time:$time,ctx:$ctx,role:$role,operation:$operation,requested:$requested,current:$current,reason:"STALE_ATTEMPT"}' \
    >>"$FENCE_REJECTS"
}

# Sets FENCE_TOKEN_GENERATION and FENCE_TOKEN_ATTEMPT_ID; false when malformed
# or of another context.
fence_parse_token() {
  [[ "$1" =~ ^([a-z][a-z0-9-]*):([1-9][0-9]*):([^:[:space:]]+)$ && "${BASH_REMATCH[1]}" == "$2" ]] || return 1
  FENCE_TOKEN_GENERATION="${BASH_REMATCH[2]}"
  FENCE_TOKEN_ATTEMPT_ID="${BASH_REMATCH[3]}"
}

# The caller holds the lock and parsed the token. Prints the stale JSON and
# records the reject, then exits 5; returns when the token is the current one.
fence_authorize() {
  local ctx="$1" operation="$2" entry rc=0 current attempt role
  entry="$(fence_entry "$ctx")" || rc=$?
  (( rc != 3 )) || fence_die no_chain 3
  (( rc == 0 )) || fence_die invalid_generations 4
  current="$(fence_jq -r '.generation' <<<"$entry")"
  attempt="$(fence_jq -r '.attemptId' <<<"$entry")"
  [[ "$FENCE_TOKEN_GENERATION" == "$current" && "$FENCE_TOKEN_ATTEMPT_ID" == "$attempt" ]] && return 0
  role="$(fence_jq -r '.role' <<<"$entry")"
  fence_append_reject "$ctx" "$role" "$operation" "$FENCE_TOKEN_GENERATION" "$current"
  fence_jq -cn --arg ctx "$ctx" --arg operation "$operation" \
    --argjson generation "$FENCE_TOKEN_GENERATION" --argjson current "$current" \
    '{error:"stale_attempt",reason:"STALE_ATTEMPT",ctx:$ctx,operation:$operation,generation:$generation,current:$current}'
  exit 5
}

# Library entry: silent when the variable is unset or its token is current;
# otherwise prints the JSON of check and returns its exit code.
fence_guard() {
  local issue="$1" operation="$2" token="${CLAUDE_ISSUE_ATTEMPT_FENCE:-}" output rc=0
  [[ -n "$token" ]] || return 0
  output="$(bash "$FENCE_SCRIPT" check "$issue" "${token%%:*}" --token "$token" --operation "$operation")" || rc=$?
  (( rc == 0 )) && return 0
  printf '%s\n' "$output"
  return "$rc"
}

# Physical path, also for a path whose tail does not exist yet.
fence_physical() {
  local head="$1" tail=''
  until [[ -d "$head" ]]; do
    tail="/${head##*/}$tail"
    head="${head%/*}"
    [[ -n "$head" ]] || head=/
  done
  printf '%s%s\n' "$(cd "$head" && pwd -P)" "$tail"
}

# Sets FENCE_RELATIVE to the path below the workflow directory; false when the
# path is outside it or inside the fence's own attempts or recovery trees.
fence_relative() {
  local path="$1" base
  [[ -n "$path" ]] || return 1
  if [[ "$path" == *\\* || "$path" == [A-Za-z]:* ]] && command -v cygpath >/dev/null 2>&1; then
    path="$(cygpath -u "$path")"
  fi
  case "/$path/" in */../*|*/./*) return 1 ;; esac
  [[ "$path" == /* ]] || path="$FENCE_ROOT/$path"
  path="$(fence_physical "$path")"
  base="$(fence_physical "$FENCE_WORKFLOW")"
  [[ "$path" == "$base"/?* ]] || return 1
  FENCE_RELATIVE="${path#"$base"/}"
  case "$FENCE_RELATIVE" in attempts|attempts/*|recovery|recovery/*) return 1 ;; esac
}

# Copies the files of <source tree> to <target tree>, keeping existing files.
fence_seed_tree() {
  local source="$1" target="$2" file relative
  while IFS= read -r -d '' file; do
    relative="${file#"$source"/}"
    [[ ! -e "$target/$relative" ]] || continue
    mkdir -p "$(dirname "$target/$relative")"
    cp -p "$file" "$target/$relative"
  done < <(find "$source" -type f -print0)
}

fence_stage() {
  local issue="$1" ctx="$2" canonical="$3" previous=no entry generation attempt_dir staged rc=0 seed
  local -a seeds=()
  shift 3
  while (( $# > 0 )); do
    case "$1" in
      --seed) (( $# >= 2 )) || fence_usage; seeds+=("$2"); shift 2 ;;
      --seed-previous) previous=yes; shift ;;
      *) fence_usage ;;
    esac
  done
  fence_relative "$canonical" || fence_usage
  staged="$FENCE_RELATIVE"
  for seed in "${seeds[@]+"${seeds[@]}"}"; do fence_relative "$seed" || fence_usage; done
  entry="$(fence_entry "$ctx")" || rc=$?
  if (( rc == 3 )); then printf '%s\n' "$canonical"; return 0; fi
  (( rc == 0 )) || fence_die invalid_generations 4
  generation="$(fence_jq -r '.generation' <<<"$entry")"
  if fence_parse_token "${CLAUDE_ISSUE_ATTEMPT_FENCE:-}" "$ctx"; then generation="$FENCE_TOKEN_GENERATION"; fi
  attempt_dir="$FENCE_WORKFLOW/attempts/$ctx/g$generation"
  mkdir -p "$(dirname "$attempt_dir/$staged")"
  if [[ "$previous" == yes && -d "$FENCE_WORKFLOW/attempts/$ctx/g$((generation - 1))" ]]; then
    fence_seed_tree "$FENCE_WORKFLOW/attempts/$ctx/g$((generation - 1))" "$attempt_dir"
  fi
  for seed in "${seeds[@]+"${seeds[@]}"}"; do
    fence_relative "$seed"
    if [[ -d "$FENCE_WORKFLOW/$FENCE_RELATIVE" ]]; then
      fence_seed_tree "$FENCE_WORKFLOW/$FENCE_RELATIVE" "$attempt_dir/$FENCE_RELATIVE"
    elif [[ -f "$FENCE_WORKFLOW/$FENCE_RELATIVE" && ! -e "$attempt_dir/$FENCE_RELATIVE" ]]; then
      mkdir -p "$(dirname "$attempt_dir/$FENCE_RELATIVE")"
      cp -p "$FENCE_WORKFLOW/$FENCE_RELATIVE" "$attempt_dir/$FENCE_RELATIVE"
    fi
  done
  printf '%s\n' "$attempt_dir/$staged"
}

fence_install() {
  local source="$1" target="$2" temp
  mkdir -p "$(dirname "$target")"
  temp="$(mktemp "$(dirname "$target")/.fence.XXXXXX")"
  if ! cp -p "$source" "$temp" || ! mv -f "$temp" "$target"; then rm -f "${temp:?}"; return 1; fi
}

fence_publish() {
  local ctx="$1" entry rc=0 attempt_dir file doc
  [[ -f "$FENCE_GENERATIONS" ]] || { printf '{"published":false,"reason":"no_chain"}\n'; return 0; }
  fence_lock_acquire || fence_die lock_timeout 6
  entry="$(fence_entry "$ctx")" || rc=$?
  if (( rc == 3 )); then printf '{"published":false,"reason":"no_chain"}\n'; return 0; fi
  fence_authorize "$ctx" publish
  if [[ "$(fence_jq -r '.publishedGeneration // 0' <<<"$entry")" == "$FENCE_TOKEN_GENERATION" ]]; then
    printf '{"published":true,"generation":%s,"idempotent":true}\n' "$FENCE_TOKEN_GENERATION"
    return 0
  fi
  attempt_dir="$FENCE_WORKFLOW/attempts/$ctx/g$FENCE_TOKEN_GENERATION"
  if [[ -d "$attempt_dir" ]]; then
    while IFS= read -r -d '' file; do
      fence_install "$file" "$FENCE_WORKFLOW/${file#"$attempt_dir"/}"
    done < <(find "$attempt_dir" -type f -print0)
  fi
  doc="$(fence_jq -c --arg ctx "$ctx" --argjson generation "$FENCE_TOKEN_GENERATION" \
    '.contexts[$ctx].publishedGeneration = $generation' "$FENCE_GENERATIONS")"
  fence_write_generations "$doc"
  printf '{"published":true,"generation":%s,"idempotent":false}\n' "$FENCE_TOKEN_GENERATION"
}

fence_main() {
  local cmd="${1:-}" issue="${2:-}" ctx="${3:-}" entry rc=0
  command -v jq >/dev/null 2>&1 || fence_usage
  [[ "$issue" =~ ^[1-9][0-9]{0,8}$ ]] || fence_usage
  if [[ "$cmd" != rejects ]]; then [[ "$ctx" =~ ^[a-z][a-z0-9-]*$ ]] || fence_usage; fi
  case "$cmd" in
    mint) [[ $# -eq 5 && "$4" == --role && -n "$5" ]] || fence_usage ;;
    current) [[ $# -eq 3 ]] || fence_usage ;;
    check)
      [[ $# -eq 7 && "$4" == --token && "$6" == --operation && -n "$7" ]] || fence_usage
      fence_parse_token "$5" "$ctx" || fence_usage ;;
    publish)
      [[ $# -eq 5 && "$4" == --token ]] || fence_usage
      fence_parse_token "$5" "$ctx" || fence_usage ;;
    evidence) [[ $# -eq 5 && "$4" == --generation && "$5" =~ ^[1-9][0-9]*$ ]] || fence_usage ;;
    rejects) [[ $# -eq 2 ]] || fence_usage ;;
    stage) [[ $# -ge 4 ]] || fence_usage ;;
    *) fence_usage ;;
  esac
  fence_lock_seconds_valid || fence_die invalid_configuration 4
  fence_paths "$issue" || fence_usage
  trap fence_lock_release EXIT
  case "$cmd" in
    mint)
      fence_lock_acquire || fence_die lock_timeout 6
      fence_mint_locked "$ctx" "$5" || fence_die invalid_generations 4
      fence_jq -cn --arg runId "$FENCE_RUN_ID" --arg ctx "$ctx" --arg role "$5" --argjson generation "$FENCE_GENERATION" \
        --arg attemptId "$FENCE_ATTEMPT_ID" \
        '{runId:$runId,ctx:$ctx,role:$role,generation:$generation,attemptId:$attemptId,
          token:"\($ctx):\($generation):\($attemptId)"}'
      ;;
    current)
      entry="$(fence_entry "$ctx")" || rc=$?
      (( rc != 3 )) || fence_die no_chain 3
      (( rc == 0 )) || fence_die invalid_generations 4
      fence_jq -c --arg ctx "$ctx" '. + {ctx:$ctx,token:"\($ctx):\(.generation):\(.attemptId)"}' <<<"$entry"
      ;;
    check)
      [[ -f "$FENCE_GENERATIONS" ]] || fence_die no_chain 3
      fence_lock_acquire || fence_die lock_timeout 6
      fence_authorize "$ctx" "$7"
      fence_jq -cn --arg ctx "$ctx" --argjson generation "$FENCE_TOKEN_GENERATION" \
        --arg attemptId "$FENCE_TOKEN_ATTEMPT_ID" --arg operation "$7" \
        '{fence:"current",ctx:$ctx,generation:$generation,attemptId:$attemptId,operation:$operation}'
      ;;
    evidence)
      entry="$(fence_entry "$ctx")" || rc=$?
      (( rc != 3 )) || fence_die no_chain 3
      (( rc == 0 )) || fence_die invalid_generations 4
      printf '%s\n' "$FENCE_WORKFLOW/attempts/$ctx/g$5"
      ;;
    rejects) [[ ! -f "$FENCE_REJECTS" ]] || cat "$FENCE_REJECTS" ;;
    stage) shift 3; fence_stage "$issue" "$ctx" "$@" ;;
    publish) fence_publish "$ctx" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  fence_main "$@"
fi
