#!/usr/bin/env bash
# Sourceable library: records one material progress event of the agent running
# in the current Herdr pane (issue 152). The reader is material-progress.sh.
#
#   progress_note <kind> [hash]     appends the line `<kind> [hash]` to
#                                   <main>/.claude/worktrees/workflow/progress/<pane>.spool
#   progress_sanitize_pane <pane>   prints the base name <pane> of that spool
#
# run-quiet.sh sources this file, so progress_note runs inside every build and
# test call: it starts no process on its normal path (only the first note of a
# pane creates the directory, bash has no builtin for that), never prints, never
# changes a shell option and always returns 0, also under `set -eu`. Without
# HERDR_PANE_ID, or outside a repository with a workflow directory, it does
# nothing. Pane text and agent output are never an input to it.

# Every other character of a pane id becomes `_`, also `:` of `w87:p1`.
_PROGRESS_PANE_UNSAFE='[^A-Za-z0-9_.-]'

progress_sanitize_pane() {
  local pane="${1:-}"
  printf '%s\n' "${pane//$_PROGRESS_PANE_UNSAFE/_}"
}

progress_note() {
  local kind="${1:-}" hash="${2:-}" pane="${HERDR_PANE_ID:-}" dir="${PWD:-}"
  local level workflow='' spool_dir
  [[ -n "$kind" && -n "$pane" ]] || return 0

  # A package worktree lies inside the main repository; start at the main one.
  dir="${dir%%/.claude/worktrees/*}"
  for ((level = 0; level < 16; level++)); do
    [[ -n "$dir" ]] || return 0
    if [[ -d "$dir/.claude/worktrees/workflow" ]]; then
      workflow="$dir/.claude/worktrees/workflow"
      break
    fi
    [[ "$dir" == */* ]] || return 0
    dir="${dir%/*}"
  done
  [[ -n "$workflow" ]] || return 0

  spool_dir="$workflow/progress"
  [[ -d "$spool_dir" ]] || mkdir -p "$spool_dir" 2>/dev/null || return 0
  # One short O_APPEND write, so concurrent notes never interleave.
  { printf '%s\n' "$kind${hash:+ $hash}" >>"$spool_dir/${pane//$_PROGRESS_PANE_UNSAFE/_}.spool"; } 2>/dev/null || true
  return 0
}
