#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
clock_dir="$plugin_root/tests/fakes/clock"
if command -v cygpath >/dev/null 2>&1; then clock_dir="$(cygpath -u "$clock_dir")"; fi
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
mock_dir="$(fixture_tmpdir atomic-pr-recovery)"
trap 'rm -rf "$mock_dir"' EXIT
script="$plugin_root/scripts/atomic-pr.sh"
sha=2222222222222222222222222222222222222222
other=3333333333333333333333333333333333333333
mkdir -p "$mock_dir/.git"

cat >"$mock_dir/git" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  'rev-parse --show-toplevel') printf '%s\n' "$MOCK_DIR" ;;
  'rev-parse --path-format=absolute --git-common-dir') printf '%s/.git\n' "$MOCK_DIR" ;;
  'rev-parse HEAD')
    if [[ -f "$MOCK_DIR/synced" ]]; then
      printf '%s\n' 4444444444444444444444444444444444444444
    else
      printf '%s\n' "$MOCK_HEAD"
    fi ;;
  'rev-parse --git-dir'|'rev-parse --git-common-dir') printf '%s/.git\n' "$MOCK_DIR" ;;
  'rev-parse origin/master') printf '%s\n' 3333333333333333333333333333333333333333 ;;
  'branch --show-current') echo issue/79-ci ;;
  'status --porcelain --untracked-files=all')
    [[ ! -f "$MOCK_DIR/dirty" ]] || echo ' M dirty-file' ;;
  'fetch origin master')
    [[ ! -f "$MOCK_DIR/fail-fetch" ]] ;;
  'merge-base --is-ancestor origin/master HEAD')
    [[ ! -f "$MOCK_DIR/needs-sync" ]] ;;
  'merge --no-edit origin/master')
    [[ ! -f "$MOCK_DIR/merge-conflict" ]] || exit 1
    touch "$MOCK_DIR/synced" ;;
  'diff --name-only --diff-filter=U') echo conflicted-file ;;
  'merge --abort') touch "$MOCK_DIR/merge-aborted" ;;
  *) printf 'unexpected git: %s\n' "$*" >&2; exit 99 ;;
esac
EOF
cat >"$mock_dir/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_DIR/calls"
case "$1 $2" in
  'pr view')
    [[ ! -f "$MOCK_DIR/fail-view" ]] || exit 1
    if [[ -f "$MOCK_DIR/merged-at" ]]; then
      jq --arg mergedAt "$(cat "$MOCK_DIR/merged-at")" \
        '. + {state:"MERGED",mergedAt:$mergedAt,mergeCommit:{oid:.headRefOid}}' "$MOCK_DIR/pr.json" \
        | { if [[ "$*" == *'--jq'* ]]; then jq -c "${@: -1}"; else cat; fi; }
    else
      if [[ "$*" == *'--jq'* ]]; then jq -c "${@: -1}" "$MOCK_DIR/pr.json"; else cat "$MOCK_DIR/pr.json"; fi
    fi ;;
  'pr merge')
    printf '%s\n' "$*" >"$MOCK_DIR/merged"
    printf '%s\n' '2026-01-01T00:00:00Z' >"$MOCK_DIR/merged-at"
    [[ ! -f "$MOCK_DIR/merge-exit-1" ]] ;;
  'repo view') printf '%s\n' '{"mergeCommitAllowed":true,"squashMergeAllowed":false,"rebaseMergeAllowed":false}' ;;
  'run view')
    [[ ! -f "$MOCK_DIR/fail-run" ]] || exit 1
    cat "$MOCK_DIR/log" ;;
  'api repos/owner/repo/pulls/10/reviews/'*)
    [[ ! -f "$MOCK_DIR/fail-api" ]] || exit 1
    id="${2#repos/owner/repo/pulls/10/reviews/}"
    id="${id%/comments}"
    cat "$MOCK_DIR/comments-$id.json" ;;
  *) printf 'unexpected gh: %s\n' "$*" >&2; exit 99 ;;
esac
EOF
chmod +x "$mock_dir/git" "$mock_dir/gh"

base_fixture() {
  jq -n --arg head "$sha" '{number:10,url:"https://example/pr/10",state:"OPEN",isDraft:false,
    mergeable:"MERGEABLE",mergeStateStatus:"CLEAN",headRefName:"issue/79-ci",baseRefName:"master",
    headRefOid:$head,reviews:[],statusCheckRollup:[{name:"required",status:"COMPLETED",conclusion:"SUCCESS"}]}' \
    >"$mock_dir/pr.json"
}
change_fixture() {
  jq "$1" "$mock_dir/pr.json" >"$mock_dir/next.json"
  mv "$mock_dir/next.json" "$mock_dir/pr.json"
}
run_atomic() {
  out="$(env PATH="$clock_dir:$mock_dir:$PATH" FAKE_SLEEP_LOG="$mock_dir/sleeps" \
    MOCK_DIR="$mock_dir" MOCK_HEAD="$sha" CLAUDE_ISSUE_REPO=owner/repo \
    CLAUDE_ISSUE_BASE_BRANCH=master CLAUDE_ISSUE_CI_CHECK="${TEST_CI_CHECK-required}" \
    CLAUDE_ISSUE_CI_POLL_SECONDS=1 CLAUDE_ISSUE_CI_TIMEOUT_SECONDS=5 \
    bash "$script" "$@" 2>"$mock_dir/stderr")" && rc=0 || rc=$?
}
assert_json() {
  local expected_rc="$1" expression="$2" label="$3"
  [[ "$rc" -eq "$expected_rc" ]] && jq -e "$expression" <<<"$out" >/dev/null || {
    printf '%s: exit %s, output %s, stderr %s\n' "$label" "$rc" "$out" "$(cat "$mock_dir/stderr")" >&2
    exit 1
  }
}
gate_case() {
  local filter="$1" wanted="$2" code="$3" label="$4"
  base_fixture
  change_fixture "$filter"
  run_atomic gate 79 10
  assert_json "$code" ".cause == \"$wanted\"" "$label"
}

base_fixture
touch "$mock_dir/fail-view"
run_atomic wait-ci 79 10 "$sha"
assert_json 6 '.result == "github_transient" and .head == null and .polls == 0 and .checks == []' 'wait-ci GitHub failure'
run_atomic gate 79 10
assert_json 6 '.result == "github_transient" and .pr == 10' 'gate GitHub failure'
rm "$mock_dir/fail-view"

rm -f "$mock_dir/sleeps"
run_atomic wait-ci 79 10 "$sha" --backoff 4
assert_json 0 '.result == "success" and .polls == 1 and .elapsedSeconds >= 4' 'backoff success'
[[ "$(cat "$mock_dir/sleeps")" == 4 ]] || { echo 'backoff must sleep once for four seconds' >&2; exit 1; }
run_atomic wait-ci 79 10 "$sha" --backoff 0
[[ "$rc" -eq 64 ]] || { echo 'invalid backoff must exit 64' >&2; exit 1; }
base_fixture
change_fixture '.statusCheckRollup = [{name:"required",status:"IN_PROGRESS",conclusion:""}]'
run_atomic wait-ci 79 10 "$sha"
assert_json 7 '.result == "timeout" and .state == "pending"' 'pending timeout'
base_fixture
change_fixture '.statusCheckRollup = []'
run_atomic wait-ci 79 10 "$sha"
assert_json 7 '.result == "timeout" and .state == "missing"' 'missing timeout'

gate_case ".headRefOid = \"$other\"" head_mismatch 7 'head mismatch'
base_fixture
change_fixture ".headRefOid = \"$other\""
TEST_CI_CHECK='' run_atomic gate 79 10
assert_json 0 ".ready == true and .head == \"$other\"" 'different head without CI check'
gate_case '.isDraft = true' blocked 7 'draft'
gate_case '.mergeable = "CONFLICTING"' base_drift 7 'conflict'
gate_case '.mergeStateStatus = "BEHIND"' base_drift 7 'behind base'
gate_case '.reviews = [
  {id:101,author:{login:"alice"},state:"CHANGES_REQUESTED",commit:"old",submittedAt:"2026-01-01T00:00:00Z",body:"fix"},
  {id:102,author:{login:"alice"},state:"COMMENTED",submittedAt:"2026-01-02T00:00:00Z"}]' changes_requested 7 'current review'
jq -e '.blockingReviews == [{id:101,author:"alice",state:"CHANGES_REQUESTED",commit:"old",submittedAt:"2026-01-01T00:00:00Z"}]' <<<"$out" >/dev/null
base_fixture
change_fixture '.reviews = [
  {id:101,author:{login:"alice"},state:"CHANGES_REQUESTED",submittedAt:"2026-01-01T00:00:00Z"},
  {id:102,author:{login:"alice"},state:"COMMENTED",submittedAt:"2026-01-02T00:00:00Z"},
  {id:103,author:{login:"alice"},state:"APPROVED",submittedAt:"2026-01-03T00:00:00Z"}]'
run_atomic gate 79 10
assert_json 0 '.ready == true' 'superseded review'
gate_case '.statusCheckRollup = [{name:"required",status:"COMPLETED",conclusion:"FAILURE"}]' ci_failure 7 'CI failure'
gate_case '.statusCheckRollup = []' ci_pending 7 'empty checks'
gate_case '.statusCheckRollup += [{name:"other",status:"IN_PROGRESS",conclusion:""}]' ci_pending 7 'unnamed pending check'
gate_case '.mergeable = "UNKNOWN"' transient 6 'unknown mergeability'

base_fixture
run_atomic merge 79 10
assert_json 0 '.merged == true' 'merge'
grep -Fq -- "--match-head-commit $sha" "$mock_dir/merged" || { echo 'merge must pin the head' >&2; exit 1; }

rm "$mock_dir/merged"
base_fixture
run_atomic merge 79 10
assert_json 0 '.merged == true and .reconciled == true' 'already merged'
[[ ! -e "$mock_dir/merged" ]] || { echo 'already merged must not call pr merge' >&2; exit 1; }

rm "$mock_dir/merged-at"
touch "$mock_dir/merge-exit-1"
base_fixture
run_atomic merge 79 10
assert_json 0 '.merged == true and .reconciled == true and .mergeExit == 1' 'merge exit reconciled'
grep -Fq -- "--match-head-commit $sha" "$mock_dir/merged" || { echo 'reconciled merge must pin the head' >&2; exit 1; }
rm "$mock_dir/merge-exit-1" "$mock_dir/merged-at" "$mock_dir/merged"

base_fixture
run_atomic sync-base 79 10
assert_json 0 ".result == \"up_to_date\" and .head == \"$sha\"" 'base up to date'
touch "$mock_dir/needs-sync"
run_atomic sync-base 79 10
assert_json 0 '.result == "synced" and .base == "master" and .baseHead == "3333333333333333333333333333333333333333" and .head == "4444444444444444444444444444444444444444"' 'base synced'
rm "$mock_dir/synced"
touch "$mock_dir/merge-conflict"
run_atomic sync-base 79 10
assert_json 7 '.result == "conflict" and .files == ["conflicted-file"]' 'base conflict'
[[ -e "$mock_dir/merge-aborted" ]] || { echo 'conflicted merge must be aborted' >&2; exit 1; }
rm "$mock_dir/merge-conflict" "$mock_dir/needs-sync"
touch "$mock_dir/dirty"
run_atomic sync-base 79 10
assert_json 7 '.result == "dirty"' 'dirty base sync'
rm "$mock_dir/dirty"

base_fixture
change_fixture '.statusCheckRollup = [{name:"required",status:"COMPLETED",conclusion:"FAILURE",
  detailsUrl:"https://github.com/owner/repo/actions/runs/50/job/501"}]'
printf 'line one\nline two\nline three\nline four\n' >"$mock_dir/log"
out="$(env PATH="$mock_dir:$PATH" MOCK_DIR="$mock_dir" MOCK_HEAD="$sha" CLAUDE_ISSUE_REPO=owner/repo \
  CLAUDE_ISSUE_BASE_BRANCH=master CLAUDE_ISSUE_CI_EVIDENCE_LINES=2 \
  bash "$script" evidence 79 10 "$sha" ci 2>"$mock_dir/stderr")" && rc=0 || rc=$?
assert_json 0 '.result == "written" and .kind == "ci" and .entries == 1 and .reviewIds == []' 'CI evidence'
ci_file="$(jq -r '.file' <<<"$out")"
[[ -f "$ci_file" ]] && grep -Fq 'Untrusted remote evidence' "$ci_file" \
  && grep -Fq 'line three' "$ci_file" && grep -Fq 'line four' "$ci_file" \
  && ! grep -Fq 'line one' "$ci_file" || { echo 'CI evidence must be capped to the last lines' >&2; exit 1; }
grep -Fq 'run view 50 --repo owner/repo --job 501 --log-failed' "$mock_dir/calls"
touch "$mock_dir/fail-run"
run_atomic evidence 79 10 "$sha" ci
assert_json 6 '.result == "github_transient"' 'CI evidence GitHub failure'
[[ ! -e "$mock_dir/.claude/worktrees/workflow/issue-79/ci-evidence-2.md" ]] \
  || { echo 'failed CI evidence must not be published' >&2; exit 1; }
rm "$mock_dir/fail-run"

base_fixture
change_fixture '.reviews = [
  {id:201,author:{login:"bob"},state:"CHANGES_REQUESTED",commit:"rev-head",submittedAt:"2026-01-01T00:00:00Z",body:"first\nsecond\nthird"},
  {id:202,author:{login:"alice"},state:"CHANGES_REQUESTED",commit:"rev-head",submittedAt:"2026-01-02T00:00:00Z",body:"old"},
  {id:203,author:{login:"alice"},state:"DISMISSED",submittedAt:"2026-01-03T00:00:00Z"}]'
jq -n '[{path:"src/a.sh",line:12,body:"inline one\ninline two\ninline three"}]' \
  >"$mock_dir/comments-201.json"
out="$(env PATH="$mock_dir:$PATH" MOCK_DIR="$mock_dir" MOCK_HEAD="$sha" CLAUDE_ISSUE_REPO=owner/repo \
  CLAUDE_ISSUE_BASE_BRANCH=master CLAUDE_ISSUE_CI_EVIDENCE_LINES=2 \
  bash "$script" evidence 79 10 "$sha" review 2>"$mock_dir/stderr")" && rc=0 || rc=$?
assert_json 0 '.result == "written" and .kind == "review" and .reviewIds == [201] and .entries == 1' 'review evidence'
review_file="$(jq -r '.file' <<<"$out")"
[[ -f "$review_file" ]] && grep -Fq 'Untrusted remote evidence' "$review_file" \
  && grep -Fq 'inline two' "$review_file" && ! grep -Fq 'inline three' "$review_file" \
  && grep -Fq 'commit: "rev-head"' "$review_file" || { echo 'review evidence content or cap is wrong' >&2; exit 1; }
grep -Fq 'api repos/owner/repo/pulls/10/reviews/201/comments' "$mock_dir/calls"

before="$(find "$mock_dir/.claude/worktrees/workflow/issue-79" -name '*-evidence-*.md' | wc -l)"
change_fixture ".headRefOid = \"$other\""
run_atomic evidence 79 10 "$sha" review
assert_json 7 '.result == "head_changed" and .expectedHead != .head' 'stale head'
after="$(find "$mock_dir/.claude/worktrees/workflow/issue-79" -name '*-evidence-*.md' | wc -l)"
[[ "$before" -eq "$after" ]] || { echo 'stale evidence must not be written' >&2; exit 1; }

echo 'atomic-pr recovery tests passed'
