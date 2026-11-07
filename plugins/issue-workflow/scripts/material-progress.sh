#!/usr/bin/env bash
# Material progress of an AUTO role attempt (issue 152): monotonic clock, stall
# budget, fingerprints of the material sources and their diff. CLI and library:
# sourcing defines only progress_* functions, FENCE_* and PROGRESS_* variables
# and runs nothing. Pane text and agent status are never an input.
#
#   now                            integer monotonic seconds
#   budget <role>                  stall budget of <role> in seconds
#   event <issue> <ctx> --kind <k> ledger heartbeat for the current attempt
#
# Library only:
#   progress_probe <issue> <ctx> <generation> [--worktree p] [--pr n]
#       prints `<kind> <fingerprint>`, one line per kind in fixed order.
#   progress_diff <old> <new>
#       prints the changed kinds in fixed order, one per line.
#
# Kinds: tool command test file checkpoint evidence github. Nothing else exists,
# so `event` refuses a text or status kind with exit 4.
#
# Sources of the probe:
#   tool, command, test  <main>/.claude/worktrees/workflow/progress/<pane>.spool,
#       from .progress.spoolOffset of recovery/<ctx>.json (bytes, missing is 0)
#       on, for agentPaneId of herdr/<ctx>.json. `tool` counts distinct hashes,
#       so identical calls count once per attempt; the others count lines.
#   file        HEAD, `git status --porcelain -uall`, size and mtime of the
#       listed paths of --worktree.
#   checkpoint  names and sizes below attempts/<ctx>/g<generation>/.
#   evidence    the same for files below a `*.d/` directory.
#   github      `gh pr view` state, head and check rollup of --pr.
# A source that fails or is not configured keeps its previous fingerprint, kept
# per attempt in recovery/<ctx>.g<generation>.fingerprints. Without one it prints
# the fingerprint `-`, which progress_diff never reports, on either side. An
# empty old set is a baseline and reports nothing.
#
# Exits: 0 ok, 4 {error:monotonic_unavailable|invalid_configuration|invalid_kind}
# on stderr, 64 usage. `event` passes on the exit of attempt-fence.sh (3 no_chain)
# and execution-ledger.sh. Errors of the library functions return the same code.
# Knobs: CLAUDE_ISSUE_MONOTONIC_FILE (test seam, integer seconds),
# CLAUDE_ISSUE_STALL_BUDGET_SECONDS_<ROLE> (uppercase, `-` becomes `_`), else
# CLAUDE_ISSUE_STALL_BUDGET_SECONDS, else 1800.

PROGRESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROGRESS_KINDS='tool command test file checkpoint evidence github'
PROGRESS_DEFAULT_BUDGET=1800
PROGRESS_UNKNOWN='-'

source "$PROGRESS_DIR/attempt-fence.sh"
source "$PROGRESS_DIR/progress-note.sh"

progress_usage() {
  echo 'usage: material-progress.sh now | budget <role> | event <issue> <ctx> --kind <tool|command|test|file|checkpoint|evidence|github>' >&2
  return 64
}

progress_fail() { printf '{"error":"%s"}\n' "$1" >&2; return "$2"; }

progress_jq() { jq "$@" | tr -d '\r'; }

progress_hash() { cksum | tr ' ' '-'; }

progress_kind_valid() { [[ " $PROGRESS_KINDS " == *" $1 "* && "$1" != *' '* && -n "$1" ]]; }

# Integer seconds that only ever rise while the machine runs; never `date`.
progress_now() {
  local value='' _rest
  if [[ -n "${CLAUDE_ISSUE_MONOTONIC_FILE:-}" ]]; then
    [[ -r "$CLAUDE_ISSUE_MONOTONIC_FILE" ]] || { progress_fail monotonic_unavailable 4; return; }
    value="$(<"$CLAUDE_ISSUE_MONOTONIC_FILE")"
    value="${value%$'\r'}"
  elif [[ -r /proc/uptime ]]; then
    # read fails on input without a trailing newline but still sets the value.
    read -r value _rest </proc/uptime || true
  elif command -v perl >/dev/null 2>&1; then
    value="$(perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC \
      -e 'print int(clock_gettime(CLOCK_MONOTONIC))' 2>/dev/null)" || value=''
  fi
  value="${value%%.*}"
  [[ "$value" =~ ^[0-9]{1,18}$ ]] || { progress_fail monotonic_unavailable 4; return; }
  printf '%d\n' "$((10#$value))"
}

progress_budget() {
  local role="${1:-}" name value
  [[ "$#" -eq 1 && "$role" =~ ^[A-Za-z0-9_-]+$ ]] || { progress_usage; return; }
  name="$(tr 'a-z' 'A-Z' <<<"${role//-/_}")"
  name="CLAUDE_ISSUE_STALL_BUDGET_SECONDS_${name%$'\r'}"
  value="${!name:-${CLAUDE_ISSUE_STALL_BUDGET_SECONDS:-$PROGRESS_DEFAULT_BUDGET}}"
  [[ "$value" =~ ^[0-9]{1,18}$ ]] && (( 10#$value > 0 )) \
    || { progress_fail invalid_configuration 4; return; }
  printf '%d\n' "$((10#$value))"
}

# Sets PROGRESS_FIELD to the fingerprint of kind $2 in the set $1, or empty.
progress_field() {
  local key value
  PROGRESS_FIELD=''
  while read -r key value; do
    if [[ "$key" == "$2" ]]; then
      PROGRESS_FIELD="${value%$'\r'}"
      return 0
    fi
  done <<<"$1"
}

progress_diff() {
  local old="${1:-}" new="${2:-}" kind before
  [[ "$old" =~ [^[:space:]] ]] || return 0
  for kind in $PROGRESS_KINDS; do
    progress_field "$old" "$kind"
    before="$PROGRESS_FIELD"
    progress_field "$new" "$kind"
    [[ -n "$before" && "$before" != "$PROGRESS_UNKNOWN" ]] || continue
    [[ -n "$PROGRESS_FIELD" && "$PROGRESS_FIELD" != "$PROGRESS_UNKNOWN" ]] || continue
    [[ "$before" == "$PROGRESS_FIELD" ]] || printf '%s\n' "$kind"
  done
  return 0
}

# Prints `<distinct tool hashes> <command lines> <test lines>` after the offset.
progress_probe_spool() {
  local ctx="$1" state="$FENCE_RECOVERY/$1.json" pane offset=0 spool size
  pane="$(progress_jq -r '.agentPaneId // empty' "$FENCE_WORKFLOW/herdr/$ctx.json" 2>/dev/null)"
  [[ -n "$pane" ]] || return 1
  if [[ -f "$state" ]]; then
    offset="$(progress_jq -r '.progress.spoolOffset // 0' "$state" 2>/dev/null)"
  fi
  [[ "$offset" =~ ^[0-9]{1,18}$ ]] || return 1
  spool="$FENCE_ROOT/.claude/worktrees/workflow/progress/$(progress_sanitize_pane "$pane").spool"
  if [[ ! -f "$spool" ]]; then
    (( 10#$offset == 0 )) || return 1
    echo '0 0 0'
    return 0
  fi
  size="$(wc -c <"$spool")" || return 1
  (( 10#$offset <= size )) || return 1
  tail -c "+$((10#$offset + 1))" "$spool" | awk '
    $1 == "tool" && NF >= 2 && !seen[$2]++ { tools++ }
    $1 == "command" { commands++ }
    $1 == "test" { tests++ }
    END { printf "%d %d %d\n", tools, commands, tests }'
}

# Sets PROGRESS_STAT to the stat options that print <gnu format> or <bsd format>.
progress_stat_format() {
  if stat -c %s . >/dev/null 2>&1; then PROGRESS_STAT=(-c "$1"); else PROGRESS_STAT=(-f "$2"); fi
}

progress_probe_file() {
  local worktree="$1" top head status entry fields next_is_origin=0
  local -a paths=()
  [[ -n "$worktree" ]] || return 1
  fields="$(git --no-optional-locks -C "$worktree" rev-parse --show-toplevel HEAD 2>/dev/null)" || return 1
  top="${fields%%$'\n'*}"
  head="${fields##*$'\n'}"
  status="$(set -o pipefail
    git --no-optional-locks -C "$worktree" status --porcelain -uall -z 2>/dev/null | tr '\0' '\n')" || return 1
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    if (( next_is_origin )); then
      next_is_origin=0
      paths+=("$entry")
      continue
    fi
    [[ "${entry:0:2}" != *[RC]* ]] || next_is_origin=1
    paths+=("${entry:3}")
  done <<<"$status"
  progress_stat_format '%n %s %.9Y' '%N %z %m'
  {
    printf '%s\n%s\n' "$head" "$status"
    # A deleted path has no size and is covered by its status line.
    if (( ${#paths[@]} )); then
      (cd "$top" && printf '%s\0' "${paths[@]}" | xargs -0 stat "${PROGRESS_STAT[@]}") 2>/dev/null || true
    fi
  } | progress_hash
}

# Sets PROGRESS_LISTING to the sorted `<size> <name>` lines of the attempt.
progress_probe_attempt() {
  local dir="$FENCE_WORKFLOW/attempts/$1/g$2" listing=''
  PROGRESS_LISTING=''
  [[ -d "$dir" ]] || return 0
  progress_stat_format '%s %n' '%z %N'
  listing="$(cd "$dir" && find . -type f -exec stat "${PROGRESS_STAT[@]}" {} + 2>/dev/null)" || return 1
  PROGRESS_LISTING="$(LC_ALL=C sort <<<"$listing")"
}

progress_probe_github() {
  local worktree="$1" pr="$2" view normal
  [[ -n "$pr" ]] || return 1
  view="$( [[ -z "$worktree" ]] || cd "$worktree" || exit 1
    gh pr view "$pr" --json state,headRefOid,statusCheckRollup 2>/dev/null)" || return 1
  normal="$(progress_jq -c '[.state, .headRefOid, ((.statusCheckRollup // [])
    | map([.name // .context // "", .status // "", .conclusion // .state // ""]) | sort)]' \
    <<<"$view" 2>/dev/null)"
  [[ -n "$normal" ]] || return 1
  printf '%s' "$normal" | progress_hash
}

# Stores the new fingerprints of the attempt. Best effort: a failed write only
# costs the carry-over of a later failing source.
progress_remember() {
  local file="$1" set="$2" tmp="$1.$$"
  mkdir -p "$FENCE_RECOVERY" 2>/dev/null || return 0
  if ! { printf '%s\n' "$set" >"$tmp" && mv -f "$tmp" "$file"; } 2>/dev/null; then
    rm -f "${tmp:?}" 2>/dev/null || true
  fi
  return 0
}

progress_probe() {
  local issue="${1:-}" ctx="${2:-}" generation="${3:-}" worktree='' pr=''
  local previous='' memory spool='' tool='' command='' tests='' file='' checkpoint='' evidence='' github=''
  local kind value out='' attempt_ok=1
  (( $# >= 3 )) || { progress_usage; return; }
  shift 3
  while (( $# )); do
    (( $# >= 2 )) || { progress_usage; return; }
    case "$1" in
      --worktree) worktree="$2" ;;
      --pr) pr="$2" ;;
      *) progress_usage; return ;;
    esac
    shift 2
  done
  [[ "$issue" =~ ^[1-9][0-9]{0,8}$ && "$ctx" =~ ^[a-z][a-z0-9-]*$ && "$generation" =~ ^[1-9][0-9]*$ ]] \
    || { progress_usage; return; }
  [[ -z "$pr" || "$pr" =~ ^[1-9][0-9]*$ ]] || { progress_usage; return; }
  fence_paths "$issue" || { progress_fail invalid_configuration 4; return; }

  memory="$FENCE_RECOVERY/$ctx.g$generation.fingerprints"
  [[ ! -f "$memory" ]] || previous="$(<"$memory")"

  spool="$(progress_probe_spool "$ctx" 2>/dev/null)" || spool=''
  [[ "$spool" =~ ^[0-9]+\ [0-9]+\ [0-9]+$ ]] && read -r tool command tests <<<"$spool"
  file="$(progress_probe_file "$worktree")" || file=''
  progress_probe_attempt "$ctx" "$generation" || attempt_ok=0
  if (( attempt_ok )); then
    checkpoint="$( { grep -Ev '/[^/]*\.d/' <<<"$PROGRESS_LISTING" || true; } | progress_hash)"
    evidence="$( { grep -E '/[^/]*\.d/' <<<"$PROGRESS_LISTING" || true; } | progress_hash)"
  fi
  github="$(progress_probe_github "$worktree" "$pr")" || github=''

  for kind in $PROGRESS_KINDS; do
    case "$kind" in
      test) value="$tests" ;;
      *) value="${!kind}" ;;
    esac
    if [[ -z "$value" ]]; then
      progress_field "$previous" "$kind"
      value="${PROGRESS_FIELD:-$PROGRESS_UNKNOWN}"
    fi
    out+="$kind $value"$'\n'
  done
  out="${out%$'\n'}"
  progress_remember "$memory" "$out"
  printf '%s\n' "$out"
}

progress_event() {
  local issue="${1:-}" ctx="${2:-}" kind="${4:-}" entry fields role generation attempt budget rc=0
  [[ "$#" -eq 4 && "${3:-}" == --kind ]] || { progress_usage; return; }
  progress_kind_valid "$kind" || { progress_fail invalid_kind 4; return; }
  entry="$(bash "$PROGRESS_DIR/attempt-fence.sh" current "$issue" "$ctx")" || rc=$?
  if (( rc != 0 )); then
    printf '%s\n' "$entry" >&2
    return "$rc"
  fi
  fields="$(progress_jq -r '[.role, .generation, .attemptId] | @tsv' <<<"$entry")"
  IFS=$'\t' read -r role generation attempt <<<"$fields"
  budget="$(progress_budget "$role")" || return
  # The ledger shows a wall-clock deadline; the stall decision itself runs on
  # progress_now and never reads this value.
  bash "$PROGRESS_DIR/execution-ledger.sh" heartbeat "$issue" --ctx "$ctx" --attempt-id "$attempt" \
    --generation "$generation" --kind "$kind" --stall-deadline "$(( $(date -u +%s) + budget ))"
}

progress_main() {
  local cmd="${1:-}"
  (( $# )) && shift
  case "$cmd" in
    now) (( $# == 0 )) || { progress_usage; return; }; progress_now ;;
    budget) progress_budget "$@" ;;
    event) progress_event "$@" ;;
    *) progress_usage ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  progress_main "$@"
fi
