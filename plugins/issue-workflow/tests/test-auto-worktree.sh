#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
auto_sh="$plugin_root/scripts/auto-worktree.sh"
[[ -x "$auto_sh" ]] || { echo "$auto_sh must exist and be executable" >&2; exit 1; }

tmp="$(fixture_tmpdir claude-auto-worktree-test)"
trap 'rm -rf "$tmp" || true' EXIT
repo="$tmp/repo"
mkdir -p "$repo"
git -C "$repo" init -q
git -C "$repo" config user.name 'Fixture User'
git -C "$repo" config user.email 'fixture@example.invalid'
git -C "$repo" config commit.gpgsign false
git -C "$repo" config core.autocrlf false
printf 'original\n' >"$repo/tracked.txt"
printf 'original\n' >"$repo/staged.txt"
printf '.claude/worktrees/\n' >"$repo/.gitignore"
git -C "$repo" add .gitignore tracked.txt staged.txt
git -C "$repo" commit -qm initial
base="$(git -C "$repo" rev-parse HEAD)"
printf 'changed\n' >"$repo/tracked.txt"
printf 'staged change\n' >"$repo/staged.txt"
git -C "$repo" add staged.txt
printf 'untracked\n' >"$repo/untracked.txt"

snapshot() {
  local dest="$1"
  git -C "$repo" status --porcelain >"$dest.status"
  git -C "$repo" diff >"$dest.diff"
  git -C "$repo" diff --cached >"$dest.cached"
  git -C "$repo" hash-object "$repo/tracked.txt" "$repo/staged.txt" "$repo/untracked.txt" >"$dest.hashes"
}
expect_snapshot() {
  local label="$1" suffix
  snapshot "$tmp/after"
  for suffix in status diff cached hashes; do
    cmp "$tmp/before.$suffix" "$tmp/after.$suffix" \
      || { echo "$label: main tree $suffix changed" >&2; exit 1; }
  done
}
run_from() {
  local cwd="$1"
  shift
  set +e
  out="$(cd "$cwd" && bash "$auto_sh" "$@" 2>"$tmp/err")"
  rc=$?
  set -e
  err="$(cat "$tmp/err")"
}
run() { run_from "$repo" "$@"; }
expect_rc() {
  [[ $rc -eq $1 ]] || { echo "$2: expected exit $1, got $rc: $out $err" >&2; exit 1; }
}
expect_json() {
  [[ "$out" == *"$2"* ]] || { echo "$1: unexpected JSON: $out" >&2; exit 1; }
  [[ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" -eq 1 ]] \
    || { echo "$1: expected one JSON line: $out" >&2; exit 1; }
}

snapshot "$tmp/before"
run ensure 7 issue/7-demo HEAD; expect_rc 0 'create'
expect_json create '"state":"created"'
expect_json create '"dirty":false'
expect_json create "\"baseCommit\":\"$base\""
expect_json create "\"head\":\"$base\""
path="$repo/.claude/worktrees/issue-7/auto"
[[ -d "$path" && "$(git -C "$path" rev-parse HEAD)" == "$base" ]] \
  || { echo 'create: wrong worktree HEAD' >&2; exit 1; }
[[ -z "$(git -C "$path" status --porcelain)" ]] \
  || { echo 'create: worktree is dirty' >&2; exit 1; }
reported_path="$(printf '%s\n' "$out" | sed -n 's/.*"path":"\([^"]*\)".*/\1/p')"
[[ -n "$reported_path" && "$(cd "$reported_path" && pwd -P)" == "$(cd "$path" && pwd -P)" ]] \
  || { echo "create: wrong absolute path: $out" >&2; exit 1; }
expect_snapshot create

run ensure 7 issue/7-demo HEAD; expect_rc 0 'reuse'
expect_json reuse '"state":"reused"'
expect_snapshot reuse

run status 7; expect_rc 0 'status'
expect_json status '"exists":true'
expect_json status '"branch":"issue/7-demo"'
expect_json status "\"head\":\"$base\""
expect_snapshot status

run ensure 7 issue/8-x HEAD; expect_rc 64 'wrong issue branch'
run ensure 7 feature/x HEAD; expect_rc 64 'wrong branch namespace'
run_from "$path" status 7; expect_rc 2 'linked worktree invocation'

git_dir="$(git -C "$path" rev-parse --absolute-git-dir)"
: >"$git_dir/MERGE_HEAD"
run ensure 7 issue/7-demo HEAD; expect_rc 5 'unfinished merge'
rm "$git_dir/MERGE_HEAD"
mkdir "$git_dir/rebase-merge"
run ensure 7 issue/7-demo HEAD; expect_rc 5 'unfinished rebase'
rmdir "$git_dir/rebase-merge"
mkdir "$git_dir/rebase-apply"
run ensure 7 issue/7-demo HEAD; expect_rc 5 'unfinished apply rebase'
rmdir "$git_dir/rebase-apply"

printf 'dirty\n' >"$path/dirty.txt"
run status 7; expect_rc 0 'dirty status'
expect_json 'dirty status' '"dirty":true'
run remove 7; expect_rc 5 'dirty remove'
[[ -d "$path" ]] || { echo 'dirty remove: worktree disappeared' >&2; exit 1; }
rm "$path/dirty.txt"
run remove 7; expect_rc 0 'clean remove'
expect_json 'clean remove' '"removed":true'
[[ ! -e "$path" && ! -e "$repo/.claude/worktrees/issue-7" ]] \
  || { echo 'clean remove: worktree or empty issue directory remains' >&2; exit 1; }
git -C "$repo" show-ref --verify --quiet refs/heads/issue/7-demo \
  || { echo 'clean remove: branch was deleted' >&2; exit 1; }
expect_snapshot remove

run status 7; expect_rc 0 'missing status'
expect_json 'missing status' '"exists":false'
expect_json 'missing status' '"branch":null'
run remove 7; expect_rc 0 'missing remove'
expect_json 'missing remove' '"removed":false'

run ensure 7 issue/7-demo HEAD; expect_rc 0 'existing branch without worktree'
expect_json 'existing branch without worktree' '"state":"created"'
[[ "$(git -C "$path" rev-parse HEAD)" == "$base" ]] \
  || { echo 'existing branch without worktree: wrong HEAD' >&2; exit 1; }
run remove 7; expect_rc 0 'remove existing branch worktree'
expect_snapshot 'existing branch worktree'

git -C "$repo" switch -q -c issue/7-main
run ensure 7 issue/7-main HEAD; expect_rc 2 'branch in main tree'
git -C "$repo" switch -q -

other="$tmp/other-worktree"
git -C "$repo" worktree add --quiet "$other" -b issue/7-other HEAD
run ensure 7 issue/7-other HEAD; expect_rc 2 'branch in another worktree'
git -C "$repo" worktree remove "$other"

echo 'auto worktree checks passed'
