#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo 'usage: auto-worktree.sh ensure <issue> <issue-branch> <base-ref>' >&2
  echo '       auto-worktree.sh status <issue>' >&2
  echo '       auto-worktree.sh remove <issue>' >&2
  exit 64
}

fail() {
  local code="$1"
  shift
  echo "$*" >&2
  exit "$code"
}

json_str() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '"%s"' "$s"
}

normalize_path() {
  local path="$1"
  if command -v cygpath >/dev/null 2>&1; then
    path="$(cygpath -u "$path")"
  fi
  printf '%s\n' "${path%/}"
}

# Prints the registered worktree path for a local branch, if any.
worktree_of_branch() {
  git worktree list --porcelain | awk -v ref="branch refs/heads/$1" '
    /^worktree / { path = substr($0, 10) }
    $0 == ref { print path; exit }
  '
}

target_branch() {
  git -C "$path" symbolic-ref --quiet --short HEAD 2>/dev/null || true
}

dirty() {
  [[ -n "$(git -C "$path" status --porcelain --untracked-files=all)" ]]
}

unfinished() {
  local git_dir
  git_dir="$(git -C "$path" rev-parse --absolute-git-dir)"
  [[ -f "$git_dir/MERGE_HEAD" || -d "$git_dir/rebase-merge" || -d "$git_dir/rebase-apply" ]]
}

command_name="${1:-}"
issue="${2:-}"
case "$command_name" in
  ensure) (( $# == 4 )) || usage ;;
  status|remove) (( $# == 2 )) || usage ;;
  *) usage ;;
esac
[[ "$issue" =~ ^[0-9]+$ ]] || usage
issue_json="$(printf '%s' "$issue" | sed 's/^0*//')"
issue_json="${issue_json:-0}"
if [[ "$command_name" == ensure ]]; then
  branch="$3"
  base_ref="$4"
  [[ "$branch" == "issue/$issue-"* && "$branch" != "issue/$issue-" ]] || usage
fi

root="$(git rev-parse --show-toplevel 2>/dev/null)" || fail 2 'not inside a git repository'
[[ "$(git rev-parse --git-dir)" == "$(git rev-parse --git-common-dir)" ]] \
  || fail 2 'run auto-worktree.sh from the main working tree, not from a linked worktree'
root="$(cd "$root" && pwd -P)"
issue_dir="$root/.claude/worktrees/issue-$issue"
path="$issue_dir/auto"

case "$command_name" in
  ensure)
    base_commit="$(git rev-parse --verify --quiet "$base_ref^{commit}")" \
      || fail 2 "base ref $base_ref not found"
    occupied="$(worktree_of_branch "$branch")"
    if [[ -n "$occupied" && "$(normalize_path "$occupied")" != "$(normalize_path "$path")" ]]; then
      fail 2 "branch $branch is checked out in another worktree"
    fi
    if [[ -e "$path" ]]; then
      [[ -d "$path" && -e "$path/.git" ]] || fail 2 "path $path is not a worktree"
      [[ "$(target_branch)" == "$branch" && -n "$occupied" ]] \
        || fail 2 "path $path does not have branch $branch checked out"
      unfinished && fail 5 "worktree $path has an unfinished merge or rebase"
      state=reused
    else
      [[ -z "$occupied" ]] || fail 2 "branch $branch is checked out in another worktree"
      mkdir -p "$issue_dir"
      if git show-ref --verify --quiet "refs/heads/$branch"; then
        git worktree add --quiet "$path" "$branch"
      else
        git worktree add --quiet "$path" -b "$branch" "$base_ref"
      fi
      state=created
    fi
    head="$(git -C "$path" rev-parse HEAD)"
    dirty_value=false
    dirty && dirty_value=true
    printf '{"issue":%s,"path":%s,"branch":%s,"baseCommit":%s,"head":%s,"state":%s,"dirty":%s}\n' \
      "$issue_json" "$(json_str "$path")" "$(json_str "$branch")" "$(json_str "$base_commit")" \
      "$(json_str "$head")" "$(json_str "$state")" "$dirty_value"
    ;;
  status)
    if [[ -d "$path" && -e "$path/.git" ]]; then
      branch="$(target_branch)"
      head="$(git -C "$path" rev-parse HEAD)"
      dirty_value=false
      dirty && dirty_value=true
      printf '{"issue":%s,"exists":true,"path":%s,"branch":%s,"head":%s,"dirty":%s}\n' \
        "$issue_json" "$(json_str "$path")" "$(json_str "$branch")" "$(json_str "$head")" "$dirty_value"
    else
      printf '{"issue":%s,"exists":false,"path":%s,"branch":null,"head":null,"dirty":false}\n' \
        "$issue_json" "$(json_str "$path")"
    fi
    ;;
  remove)
    if [[ -d "$path" && -e "$path/.git" ]]; then
      branch="$(target_branch)"
      dirty && fail 5 "worktree $path is dirty"
      unfinished && fail 5 "worktree $path has an unfinished merge or rebase"
      git worktree remove "$path"
      rmdir "$issue_dir" 2>/dev/null || true
      printf '{"issue":%s,"removed":true,"path":%s,"branch":%s}\n' \
        "$issue_json" "$(json_str "$path")" "$(json_str "$branch")"
    else
      printf '{"issue":%s,"removed":false,"path":%s,"branch":null}\n' \
        "$issue_json" "$(json_str "$path")"
    fi
    ;;
esac
