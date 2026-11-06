#!/usr/bin/env bash
# Fast-forward of a local branch to a target commit. Library: sourcing defines
# only branch_* functions and runs nothing. It never publishes anything and
# only ever moves a branch forward.
# branch_worktree <branch>                  prints the worktree path that has the
#   branch checked out, nothing when none.
# branch_ff_precheck <branch> <target-sha>  mutates nothing and prints exactly one
#   of absent, up-to-date, diverged, dirty, ready. A worktree lookup that fails
#   counts as dirty, so an unknown state is never ready.
# branch_ff_apply <branch> <target-sha>     non-zero on failure.
# Every git call sits in a conditional, so a caller under set -euo pipefail does
# not abort; git output goes to stderr.

# Sets BRANCH_WORKTREE to the path of <branch>, empty when it is not checked
# out. Returns 1 when the worktrees cannot be listed.
branch_worktree_lookup() {
  local branch="$1" listing line path=''
  BRANCH_WORKTREE=''
  listing="$(git worktree list --porcelain)" || return 1
  while IFS= read -r line; do
    line="${line%$'\r'}"
    case "$line" in
      'worktree '*) path="${line#worktree }" ;;
      "branch refs/heads/$branch")
        if [[ "$path" == *\\* || "$path" == [A-Za-z]:* ]] && command -v cygpath >/dev/null 2>&1; then
          path="$(cygpath -u "$path")" || return 1
        fi
        BRANCH_WORKTREE="$path"
        return 0
        ;;
    esac
  done <<<"$listing"
  return 0
}

branch_worktree() {
  if branch_worktree_lookup "$1" && [[ -n "$BRANCH_WORKTREE" ]]; then
    printf '%s\n' "$BRANCH_WORKTREE"
  fi
  return 0
}

branch_ff_precheck() {
  local branch="$1" target="$2" local_sha changes
  if ! local_sha="$(git rev-parse --verify --quiet "refs/heads/$branch")"; then
    echo absent
    return 0
  fi
  if [[ "$local_sha" == "$target" ]]; then
    echo up-to-date
    return 0
  fi
  if ! git merge-base --is-ancestor "$local_sha" "$target"; then
    echo diverged
    return 0
  fi
  if ! branch_worktree_lookup "$branch"; then
    echo dirty
    return 0
  fi
  if [[ -n "$BRANCH_WORKTREE" ]]; then
    if ! changes="$(git -C "$BRANCH_WORKTREE" status --porcelain)" || [[ -n "$changes" ]]; then
      echo dirty
      return 0
    fi
  fi
  echo ready
}

branch_ff_apply() {
  local branch="$1" target="$2" old_sha
  branch_worktree_lookup "$branch" || return 1
  if [[ -n "$BRANCH_WORKTREE" ]]; then
    git -C "$BRANCH_WORKTREE" merge --ff-only "$target" >&2 || return 1
    return 0
  fi
  old_sha="$(git rev-parse --verify --quiet "refs/heads/$branch")" || return 1
  git merge-base --is-ancestor "$old_sha" "$target" >&2 || return 1
  git update-ref "refs/heads/$branch" "$target" "$old_sha" >&2 || return 1
}
