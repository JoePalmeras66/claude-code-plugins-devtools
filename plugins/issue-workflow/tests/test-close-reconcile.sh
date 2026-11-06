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
