#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
tmp="$(fixture_tmpdir close-reconcile)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/repo/.git"

cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$CASE_DIR/calls"
case "$1 $2" in
  'issue view')
    [[ "$SCENARIO" != read_failure ]] || { echo 'temporary failure' >&2; exit 1; }
    if [[ "$SCENARIO" == already_closed || "$SCENARIO" == completion_absent ]] || [[ -f "$CASE_DIR/closed" ]] || { [[ "$SCENARIO" == readback_closed && -f "$CASE_DIR/close-count" ]]; }; then state=CLOSED; else state=OPEN; fi
    if [[ "$*" == *'--json state '* ]]; then echo "$state"; else printf '%s\thttps://example/issues/7\n' "$state"; fi ;;
  'pr list')
    [[ "$SCENARIO" != no_pr ]] || exit 0
    if [[ "$SCENARIO" == unmerged ]]; then
      printf '70\tOPEN\tmain\tissue/7-demo\t-\thttps://example/pr/70\n'
    else
      printf '70\tMERGED\tmain\tissue/7-demo\t2026-01-01T00:00:00Z\thttps://example/pr/70\n'
    fi ;;
  'pr view')
    if [[ "$SCENARIO" == pr_open ]]; then state=OPEN; date=-; else state=MERGED; date=2026-01-01T00:00:00Z; fi
    case "$SCENARIO" in
      head_present) printf '%s\t%s\tissue/7-demo\thttps://example/pr/70\tabc123def456\n' "$state" "$date" ;;
      head_dash) printf '%s\t%s\tissue/7-demo\thttps://example/pr/70\t-\n' "$state" "$date" ;;
      *) printf '%s\t%s\tissue/7-demo\thttps://example/pr/70\n' "$state" "$date" ;;
    esac ;;
  'api repos/owner/repo/branches/issue/7-demo')
    if [[ "$SCENARIO" == completion_absent ]] || [[ -f "$CASE_DIR/deleted" ]] || { [[ "$SCENARIO" == branch_absent && -f "$CASE_DIR/delete-attempted" ]]; }; then
      echo 'HTTP 404 Not Found' >&2; exit 1
    fi
    exit 0 ;;
  'api --method')
    if [[ "$SCENARIO" == branch_absent ]]; then : >"$CASE_DIR/delete-attempted"; echo 'HTTP 404' >&2; exit 1; fi
    : >"$CASE_DIR/deleted" ;;
  'issue close')
    count=0
    [[ ! -f "$CASE_DIR/close-count" ]] || count="$(cat "$CASE_DIR/close-count")"
    count=$((count + 1))
    printf '%s\n' "$count" >"$CASE_DIR/close-count"
    if [[ "$SCENARIO" == close_retry && "$count" -eq 1 ]]; then exit 1; fi
    if [[ "$SCENARIO" == readback_closed || "$SCENARIO" == close_exhausted ]]; then exit 1; fi
    : >"$CASE_DIR/closed" ;;
  *) echo "unexpected gh: $*" >&2; exit 99 ;;
esac
EOF
cat >"$tmp/bin/git" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$CASE_DIR/git-calls"
case "$*" in
  'show-ref --verify --quiet refs/heads/issue/7-demo') exit 1 ;;
  'fetch --prune origin') [[ "$SCENARIO" != fetch_failure ]] ;;
  'rev-parse --verify --quiet refs/heads/main'|'rev-parse --verify --quiet refs/remotes/origin/main') echo abc ;;
  'rev-parse --path-format=absolute --git-common-dir') printf '%s/.git\n' "$MOCK_REPO" ;;
  *) echo "unexpected git: $*" >&2; exit 99 ;;
esac
EOF
cat >"$tmp/bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$tmp/bin/gh" "$tmp/bin/git" "$tmp/bin/sleep"

run_case() {
  local script="$1" scenario="$2" expected="$3" label="$4"
  case_dir="$tmp/$label"
  mkdir -p "$case_dir"
  set +e
  out="$(cd "$tmp/repo" && env PATH="$tmp/bin:$PATH" CASE_DIR="$case_dir" SCENARIO="$scenario" \
    MOCK_REPO="$tmp/repo" CLAUDE_ISSUE_REPO=owner/repo CLAUDE_ISSUE_BASE_BRANCH=main \
    CLAUDE_ISSUE_MAX_GH_RETRIES=2 CLAUDE_ISSUE_CLOSE_RETRY_SECONDS=0 \
    bash "$plugin_root/scripts/$script" 7 "${5:-}" 2>"$case_dir/err")"
  rc=$?
  set -e
  [[ $rc -eq $expected ]] || { echo "$label: expected $expected, got $rc: $out $(cat "$case_dir/err")" >&2; exit 1; }
  [[ -z "$out" || "$out" != *$'\n'* ]] || { echo "$label: multiple output lines" >&2; exit 1; }
}
expect() { [[ "$out" == *"$1"* ]] || { echo "unexpected output: $out" >&2; exit 1; }; }

run_case close-issue.sh already_closed 0 already_closed; expect '"action":"branch-cleanup"'
[[ ! -f "$case_dir/close-count" ]]
run_case close-issue.sh branch_absent 0 branch_absent; expect '"remoteBranch":"absent"'
[[ -f "$case_dir/delete-attempted" ]]
run_case close-issue.sh close_retry 0 close_retry; expect '"action":"closed"'
[[ "$(cat "$case_dir/close-count")" -eq 2 ]]
run_case close-issue.sh readback_closed 0 readback_closed; expect '"action":"closed"'
[[ "$(cat "$case_dir/close-count")" -eq 1 ]]
run_case close-issue.sh close_exhausted 6 close_exhausted
run_case close-issue.sh fetch_failure 0 fetch_failure; expect '"localSync":"failed"'
expect '"action":"closed"'
[[ -f "$case_dir/closed" ]]
run_case close-issue.sh no_pr 3 no_pr
run_case close-issue.sh unmerged 5 unmerged

# AC-1: both literals were captured once from the script before the sync existed.
run_case close-issue.sh normal 0 unset_key_unchanged
golden_json='{"issue":7,"issueUrl":"https://example/issues/7","pr":70,"prUrl":"https://example/pr/70","baseBranch":"main","headBranch":"issue/7-demo","mergedAt":"2026-01-01T00:00:00Z","localBranch":"absent","remoteBranch":"deleted","localBaseBranch":"up-to-date","action":"closed","localSync":"ok"}'
[[ "$out" == "$golden_json" ]] || { echo "unset_key_unchanged: JSON differs: $out" >&2; exit 1; }
golden_calls='rev-parse --show-toplevel
rev-parse --show-toplevel
rev-parse --git-common-dir
show-ref --verify --quiet refs/heads/issue/7-demo
fetch --prune origin
rev-parse --verify --quiet refs/heads/main
rev-parse --verify --quiet refs/remotes/origin/main'
[[ "$(cat "$case_dir/git-calls")" == "$golden_calls" ]] || { echo "unset_key_unchanged: git calls differ: $(cat "$case_dir/git-calls")" >&2; exit 1; }
echo 'ok unset_key_unchanged'

# Branch sync against real repositories: the gh mock stays, git is a wrapper that
# logs every call and hands it to the real git.
real_git="$(command -v git)"
mkdir -p "$tmp/realbin"
cp "$tmp/bin/gh" "$tmp/bin/sleep" "$tmp/realbin/"
cat >"$tmp/realbin/git" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CASE_DIR/git-calls"
exec "$REAL_GIT" "$@"
EOF
chmod +x "$tmp/realbin/git"

sha() { git -C "$1" rev-parse "$2" | tr -d '\r'; }
fixture_repo() {
  git -C "$1" config user.name Fixture
  git -C "$1" config user.email fixture@example.invalid
  git -C "$1" config core.autocrlf false
}
# Commits on <branch> of the seed clone and pushes it to origin.
seed_commit() {
  git -C "$seed" checkout -q "$1"
  printf '%s\n' "$2" >"$seed/$2.txt"
  git -C "$seed" add "$2.txt"
  git -C "$seed" commit -qm "$2"
  git -C "$seed" push -q origin "$1"
}
# origin.git with main and develop, a clone with both local and on a third branch,
# and a merged commit on origin/main the clone has not fetched yet.
sync_fixture() {
  local fixture="$tmp/sync/$1"
  mkdir -p "$fixture"
  origin="$fixture/origin.git"
  seed="$fixture/seed"
  clone="$fixture/clone"
  git init -q --bare -b main "$origin"
  git init -q -b main "$seed"
  fixture_repo "$seed"
  git -C "$seed" remote add origin "$origin"
  printf 'base\n' >"$seed/base.txt"
  git -C "$seed" add base.txt
  git -C "$seed" commit -qm base
  git -C "$seed" push -q origin main
  git -C "$seed" push -q origin main:refs/heads/develop
  git -C "$seed" branch -q develop
  git clone -q -c core.autocrlf=false "$origin" "$clone" 2>/dev/null
  fixture_repo "$clone"
  git -C "$clone" branch -q develop origin/develop
  git -C "$clone" checkout -qb session
  seed_commit main merged
  target="$(sha "$seed" main)"
  before="$(sha "$clone" develop)"
}
run_sync() {
  local label="$1" dir="$2"
  shift 2
  case_dir="$tmp/$label"
  mkdir -p "$case_dir"
  set +e
  out="$(cd "$dir" && env PATH="$tmp/realbin:$PATH" CASE_DIR="$case_dir" SCENARIO=normal REAL_GIT="$real_git" \
    CLAUDE_ISSUE_REPO=owner/repo CLAUDE_ISSUE_BASE_BRANCH=main \
    CLAUDE_ISSUE_MAX_GH_RETRIES=2 CLAUDE_ISSUE_CLOSE_RETRY_SECONDS=0 "$@" \
    bash "$plugin_root/scripts/close-issue.sh" 7 2>"$case_dir/err")"
  rc=$?
  set -e
  [[ $rc -eq 0 ]] || { echo "$label: expected 0, got $rc: $out $(cat "$case_dir/err")" >&2; exit 1; }
  [[ "$out" != *$'\n'* ]] || { echo "$label: multiple output lines: $out" >&2; exit 1; }
  [[ "$out" == *'"action":"closed"'* && -f "$case_dir/closed" ]] || { echo "$label: issue not closed: $out" >&2; exit 1; }
}
# <label> <status> <local-sha> <origin-sha>: the one JSON entry and both SHAs.
assert_sync() {
  local label="$1" status="$2" want_local="$3" want_origin="$4" got
  [[ "$out" == *",\"syncBranches\":{\"develop\":\"$status\"}}" ]] || { echo "$label: expected $status: $out" >&2; exit 1; }
  got="$(sha "$clone" refs/heads/develop)"
  [[ "$got" == "$want_local" ]] || { echo "$label: local develop is $got, expected $want_local" >&2; exit 1; }
  got="$(sha "$origin" refs/heads/develop)"
  [[ "$got" == "$want_origin" ]] || { echo "$label: origin develop is $got, expected $want_origin" >&2; exit 1; }
}
assert_no_force() {
  if grep -E -- '--force|(^| )-f( |$)|(^| )\+' "$case_dir/git-calls"; then
    echo "$1: force option used" >&2
    exit 1
  fi
}
assert_no_push() {
  if grep -E '^push( |$)' "$case_dir/git-calls"; then
    echo "$1: unexpected push" >&2
    exit 1
  fi
}
sync_key=(CLAUDE_ISSUE_SYNC_BRANCHES=develop)

sync_fixture sync_ff_checked_out
git -C "$clone" checkout -q develop
run_sync sync_ff_checked_out "$clone" "${sync_key[@]}"
assert_sync sync_ff_checked_out updated "$target" "$target"
[[ "$(sha "$clone" HEAD)" == "$target" && -z "$(git -C "$clone" status --porcelain)" ]] || { echo 'sync_ff_checked_out: worktree not updated' >&2; exit 1; }
echo 'ok sync_ff_checked_out'

sync_fixture sync_ff_other_branch
session_sha="$(sha "$clone" HEAD)"
run_sync sync_ff_other_branch "$clone" "${sync_key[@]}"
assert_sync sync_ff_other_branch updated "$target" "$target"
[[ "$(git -C "$clone" rev-parse --abbrev-ref HEAD | tr -d '\r')" == session && "$(sha "$clone" HEAD)" == "$session_sha" ]] || { echo 'sync_ff_other_branch: session branch moved' >&2; exit 1; }
grep -qE "^update-ref refs/heads/develop $target $before\$" "$case_dir/git-calls" || { echo 'sync_ff_other_branch: no update-ref with old value' >&2; exit 1; }
echo 'ok sync_ff_other_branch'

sync_fixture sync_ff_other_worktree
git -C "$clone" worktree add -q "$tmp/sync/sync_ff_other_worktree/develop" develop
run_sync sync_ff_other_worktree "$clone" "${sync_key[@]}"
assert_sync sync_ff_other_worktree updated "$target" "$target"
[[ "$(sha "$tmp/sync/sync_ff_other_worktree/develop" HEAD)" == "$target" && -f "$tmp/sync/sync_ff_other_worktree/develop/merged.txt" ]] || { echo 'sync_ff_other_worktree: worktree not updated' >&2; exit 1; }
echo 'ok sync_ff_other_worktree'

sync_fixture sync_up_to_date
git -C "$seed" push -q origin main:refs/heads/develop
git -C "$clone" fetch -q origin
git -C "$clone" update-ref refs/heads/develop "$target"
run_sync sync_up_to_date "$clone" "${sync_key[@]}"
assert_sync sync_up_to_date up-to-date "$target" "$target"
assert_no_push sync_up_to_date
echo 'ok sync_up_to_date'

sync_fixture sync_diverged
git -C "$clone" checkout -q develop
printf 'local\n' >"$clone/local.txt"
git -C "$clone" add local.txt
git -C "$clone" commit -qm local
local_sha="$(sha "$clone" develop)"
run_sync sync_diverged "$clone" "${sync_key[@]}"
assert_sync sync_diverged diverged "$local_sha" "$before"
assert_no_push sync_diverged
assert_no_force sync_diverged
sync_fixture sync_diverged_remote
seed_commit develop remote_only
remote_sha="$(sha "$seed" develop)"
run_sync sync_diverged_remote "$clone" "${sync_key[@]}"
assert_sync sync_diverged_remote diverged "$before" "$remote_sha"
assert_no_push sync_diverged_remote
assert_no_force sync_diverged_remote
echo 'ok sync_diverged'

sync_fixture sync_dirty
git -C "$clone" checkout -q develop
printf 'changed\n' >"$clone/base.txt"
run_sync sync_dirty "$clone" "${sync_key[@]}"
assert_sync sync_dirty dirty "$before" "$before"
assert_no_push sync_dirty
assert_no_force sync_dirty
sync_fixture sync_dirty_untracked
git -C "$clone" checkout -q develop
printf 'new\n' >"$clone/untracked.txt"
run_sync sync_dirty_untracked "$clone" "${sync_key[@]}"
assert_sync sync_dirty_untracked dirty "$before" "$before"
assert_no_push sync_dirty_untracked
assert_no_force sync_dirty_untracked
echo 'ok sync_dirty'

# Like the ruleset of the protected branch: origin refuses the direct update.
sync_fixture sync_push_rejected
cat >"$origin/hooks/update" <<'EOF'
#!/bin/sh
[ "$1" != refs/heads/develop ] || { echo 'develop is protected' >&2; exit 1; }
EOF
chmod +x "$origin/hooks/update"
run_sync sync_push_rejected "$clone" "${sync_key[@]}"
assert_sync sync_push_rejected push-rejected "$before" "$before"
grep -qE "^push origin $target:refs/heads/develop\$" "$case_dir/git-calls" || { echo 'sync_push_rejected: push not attempted' >&2; exit 1; }
assert_no_force sync_push_rejected
echo 'ok sync_push_rejected'

sync_fixture sync_key_from_settings
mkdir -p "$clone/.claude"
printf '{"env":{"CLAUDE_ISSUE_SYNC_BRANCHES":"develop"}}\n' >"$clone/.claude/settings.json"
run_sync sync_key_from_settings "$clone"
assert_sync sync_key_from_settings updated "$target" "$target"
echo 'ok sync_key_from_settings'

# The remaining status words, in one run: exactly one entry per distinct name.
sync_fixture sync_other_statuses
run_sync sync_other_statuses "$clone" 'CLAUDE_ISSUE_SYNC_BRANCHES=develop develop main release ghost bad~name' CLAUDE_ISSUE_RELEASE_BRANCH=release
expect ',"syncBranches":{"develop":"updated","main":"skipped","release":"skipped","ghost":"missing","bad~name":"invalid"}}'
sync_fixture sync_fetch_failed
git -C "$clone" remote set-url origin "$tmp/sync/sync_fetch_failed/gone.git"
run_sync sync_fetch_failed "$clone" "${sync_key[@]}"
assert_sync sync_fetch_failed failed "$before" "$before"
expect '"localSync":"failed"'
assert_no_force sync_fetch_failed
# A held ref lock fails the local update after the push went through.
sync_fixture sync_local_failed
: >"$clone/.git/refs/heads/develop.lock"
run_sync sync_local_failed "$clone" "${sync_key[@]}"
assert_sync sync_local_failed local-failed "$before" "$target"
expect '"localSync":"ok"'
assert_no_force sync_local_failed
echo 'ok sync_other_statuses'

# AC-7: the only sync push is the one in close-issue.sh, and no force option exists.
if grep -n 'git push' "$plugin_root/scripts/branch-sync.sh" "$plugin_root/scripts/release-pr.sh"; then
  echo 'sync_push_only_in_close: unexpected git push' >&2; exit 1
fi
[[ "$(grep -c 'git push' "$plugin_root/scripts/close-issue.sh")" -eq 1 ]] || { echo 'sync_push_only_in_close: expected exactly one git push in close-issue.sh' >&2; exit 1; }
if grep -nE -- '--force|git push[^#]*( -f( |$)| \+)' "$plugin_root/scripts/close-issue.sh" "$plugin_root/scripts/branch-sync.sh"; then
  echo 'sync_push_only_in_close: force option found' >&2; exit 1
fi
echo 'ok sync_push_only_in_close'

run_case completion-state.sh normal 0 restart 70; expect '"next":"close"'
expect '"head":null'
grep -qF -- '--json state,mergedAt,headRefName,url,headRefOid --jq' "$case_dir/calls"
run_case completion-state.sh head_present 0 head_present 70; expect '"head":"abc123def456"'
expect '"next":"close"'
run_case completion-state.sh head_dash 0 head_dash 70; expect '"head":null'
run_case completion-state.sh pr_open 0 pr_open 70; expect '"next":"gate"'
mkdir -p "$tmp/repo/.claude/worktrees/issue-7/auto"
: >"$tmp/repo/.claude/worktrees/issue-7/auto/.git"
run_case completion-state.sh completion_absent 0 cleanup 70; expect '"next":"cleanup"'
rm -rf "$tmp/repo/.claude/worktrees/issue-7/auto"
run_case completion-state.sh completion_absent 0 done 70; expect '"next":"done"'
run_case completion-state.sh read_failure 6 read_failure 70; expect '"result":"github_transient"'

# Exercise the unchanged worktree remover against a locked worktree in a real temp repository.
real="$tmp/real"
mkdir -p "$real"
git -C "$real" init -q
git -C "$real" -c user.name=Fixture -c user.email=fixture@example.invalid commit --allow-empty -qm initial
git -C "$real" worktree add -qb issue/7-demo "$real/.claude/worktrees/issue-7/auto" HEAD
git -C "$real" worktree lock "$real/.claude/worktrees/issue-7/auto"
if (cd "$real" && bash "$plugin_root/scripts/auto-worktree.sh" remove 7) >"$tmp/locked.out" 2>"$tmp/locked.err"; then
  echo 'locked worktree removal unexpectedly succeeded' >&2; exit 1
fi
git -C "$real" worktree unlock "$real/.claude/worktrees/issue-7/auto"
out="$(cd "$real" && bash "$plugin_root/scripts/auto-worktree.sh" remove 7)"
expect '"removed":true'
echo 'close reconciliation tests passed'
