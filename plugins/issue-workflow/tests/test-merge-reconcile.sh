#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
tmp="$(fixture_tmpdir merge-reconcile)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
: >"$tmp/gitconfig"
: >"$tmp/excludes"
export GIT_CONFIG_GLOBAL="$tmp/gitconfig"
export GIT_CONFIG_COUNT=2
export GIT_CONFIG_KEY_0=core.autocrlf GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=core.excludesfile GIT_CONFIG_VALUE_1="$tmp/excludes"
script="$plugin_root/scripts/atomic-pr.sh"

cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_DIR/calls"
case "$1 $2" in
  'pr view')
    if [[ "$*" == *'--json number,state,mergedAt,url,mergeCommit,headRefOid,mergeStateStatus'* && -f "$MOCK_DIR/readback-fails" ]]; then
      exit 1
    fi
    state=OPEN
    merged_at=''
    if [[ -f "$MOCK_DIR/merged" ]]; then
      state=MERGED
      merged_at=2026-01-01T00:00:00Z
    elif [[ -f "$MOCK_DIR/closed" ]]; then
      state=CLOSED
    elif [[ -f "$MOCK_DIR/open-with-merged-at" ]]; then
      merged_at=2026-01-01T00:00:00Z
    fi
    jq -cn --arg state "$state" --arg mergedAt "$merged_at" --arg head "$MOCK_HEAD" \
      '{number:10,url:"https://example.invalid/pr/10",state:$state,
        mergedAt:(if $mergedAt == "" then null else $mergedAt end),
        mergeCommit:(if $mergedAt == "" then null else {oid:$head} end),
        headRefOid:$head,isDraft:false,mergeable:"MERGEABLE",mergeStateStatus:"CLEAN",
        headRefName:"issue/105-demo",baseRefName:"main",reviews:[],
        statusCheckRollup:[{name:"required",status:"COMPLETED",conclusion:"SUCCESS"}]}' ;;
  'pr merge')
    if [[ -f "$MOCK_DIR/timeout-after-merge" ]]; then
      : >"$MOCK_DIR/merged"
    fi
    exit 1 ;;
  'repo view')
    printf '%s\n' '{"mergeCommitAllowed":true,"squashMergeAllowed":false,"rebaseMergeAllowed":false}' ;;
  *) printf 'unexpected gh call: %s\n' "$*" >&2; exit 99 ;;
esac
EOF
cat >"$tmp/bin/sleep" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$MOCK_DIR/sleeps"
EOF
chmod +x "$tmp/bin/gh" "$tmp/bin/sleep"

die() { printf '%s\n' "$*" >&2; exit 1; }
check_json() {
  local expected="$1" filter="$2"
  [[ "$rc" -eq "$expected" ]] || die "expected exit $expected, got $rc: $out $(cat "$case_dir/stderr")"
  jq -e "$filter" <<<"$out" >/dev/null || die "unexpected JSON: $out"
  [[ "$out" != *$'\n'* ]] || die "multiple output lines: $out"
}
check_json_tail() {
  local expected="$1" filter="$2" json_line="${out##*$'\n'}"
  [[ "$rc" -eq "$expected" ]] || die "expected exit $expected, got $rc: $out $(cat "$case_dir/stderr")"
  jq -e "$filter" <<<"$json_line" >/dev/null || die "unexpected final JSON line: $out"
}
count_merge_calls() {
  local count
  count="$(awk '$1 == "pr" && $2 == "merge" {n++} END {print n+0}' "$case_dir/calls")"
  [[ "$count" -eq "$1" ]] || die "expected $1 pr merge calls, got $count"
}
run_atomic() {
  out="$(cd "$repo" && env PATH="$tmp/bin:$PATH" MOCK_DIR="$case_dir" MOCK_HEAD="$head" \
    CLAUDE_ISSUE_REPO=owner/repo CLAUDE_ISSUE_BASE_BRANCH=main \
    CLAUDE_ISSUE_CI_CHECK=required CLAUDE_ISSUE_MAX_GH_RETRIES=2 \
    CLAUDE_ISSUE_CI_POLL_SECONDS=1 bash "$script" "$@" 2>"$case_dir/stderr")" && rc=0 || rc=$?
}
setup_repo() {
  local name="$1"
  case_dir="$tmp/$name"
  seed="$case_dir/seed"
  repo="$case_dir/clone"
  origin="$case_dir/origin.git"
  mkdir -p "$seed"
  git init -q --bare "$origin"
  git -C "$seed" init -q
  git -C "$seed" config user.name Fixture
  git -C "$seed" config user.email fixture@example.invalid
  git -C "$seed" config core.autocrlf false
  git -C "$seed" branch -M main
  printf 'initial\n' >"$seed/shared.txt"
  git -C "$seed" add shared.txt
  git -C "$seed" commit -qm initial
  git -C "$seed" remote add origin "$origin"
  git -C "$seed" push -q -u origin main
  git -C "$origin" symbolic-ref HEAD refs/heads/main
  git clone -q "$origin" "$repo"
  git -C "$repo" config user.name Fixture
  git -C "$repo" config user.email fixture@example.invalid
  git -C "$repo" config core.autocrlf false
  git -C "$repo" checkout -qb issue/105-demo
  printf 'issue work\n' >"$repo/issue.txt"
  git -C "$repo" add issue.txt
  git -C "$repo" commit -qm issue
  git -C "$repo" push -q -u origin issue/105-demo
  head="$(git -C "$repo" rev-parse HEAD)"
}
advance_base() {
  printf '%s\n' "$1" >"$seed/$2"
  git -C "$seed" add "$2"
  git -C "$seed" commit -qm 'advance base'
  git -C "$seed" push -q origin main
}
run_case() {
  local label="$1" fn="$2"
  if ( "$fn" ); then
    printf 'PASS %s\n' "$label"
  else
    printf 'FAIL %s\n' "$label"
    return 1
  fi
}

setup_repo merge
: >"$case_dir/calls"
case_timeout() {
  : >"$case_dir/timeout-after-merge"
  run_atomic merge 105 10
  check_json 0 '.merged == true and .reconciled == true and .mergeExit == 1'
  count_merge_calls 1
  grep -Fq -- "--match-head-commit $head --delete-branch" "$case_dir/calls" || die 'merge did not pin the head and delete the branch'
}
case_rerun() {
  run_atomic merge 105 10
  check_json 0 '.merged == true and .reconciled == true and .mergeStrategy == "merge"'
  count_merge_calls 1
  [[ "$(awk '$1 == "pr" && $2 == "view" {n++} END {print n+0}' "$case_dir/calls")" -eq 4 ]] || die 'rerun made extra PR reads'
  ! grep -Eq '^pr checks( |$)' "$case_dir/calls" || die 'rerun called the checks gate'
}
case_unknown() {
  rm -f "$case_dir/timeout-after-merge" "$case_dir/merged"
  : >"$case_dir/calls"
  : >"$case_dir/readback-fails"
  rm -f "$case_dir/sleeps"
  run_atomic merge 105 10
  check_json 6 '.result == "merge_state_unknown"'
  count_merge_calls 1
  [[ "$(wc -l <"$case_dir/sleeps")" -eq 1 ]] || die 'read-back did not use one bounded retry sleep'
}
case_rejected() {
  rm -f "$case_dir/readback-fails"
  : >"$case_dir/calls"
  run_atomic merge 105 10
  check_json 7 '.result == "merge_rejected" and .state == "OPEN" and .mergeStateStatus == "CLEAN"'
  count_merge_calls 1
}
case_closed() {
  : >"$case_dir/closed"
  : >"$case_dir/calls"
  run_atomic merge 105 10
  check_json 7 '.result == "closed_unmerged"'
  count_merge_calls 0
}
case_open_with_merged_at() {
  setup_repo open_with_merged_at
  : >"$case_dir/open-with-merged-at"
  : >"$case_dir/calls"
  run_atomic merge 105 10
  check_json 0 '.merged == true'
  count_merge_calls 1
  grep -Fq -- "--match-head-commit $head" "$case_dir/calls" || die 'merge did not pin the gated head'
}
case_up_to_date() {
  setup_repo up_to_date
  run_atomic sync-base 105 10
  check_json 0 ".result == \"up_to_date\" and .head == \"$head\""
}
case_synced() {
  setup_repo synced
  local remote_issue base_head parents
  remote_issue="$(git -C "$origin" rev-parse refs/heads/issue/105-demo)"
  advance_base 'base work' base.txt
  base_head="$(git -C "$origin" rev-parse refs/heads/main)"
  run_atomic sync-base 105 10
  check_json_tail 0 ".result == \"synced\" and .base == \"main\" and .baseHead == \"$base_head\" and .head == \"$(git -C "$repo" rev-parse HEAD)\""
  parents="$(git -C "$repo" rev-list --parents -n 1 HEAD)"
  [[ "$(wc -w <<<"$parents")" -eq 3 ]] || die "expected merge commit with two parents: $parents"
  [[ "$(git -C "$origin" rev-parse refs/heads/issue/105-demo)" == "$remote_issue" ]] || die 'synced head was pushed'
}
case_conflict() {
  setup_repo conflict
  printf 'issue edit\n' >"$repo/shared.txt"
  git -C "$repo" add shared.txt
  git -C "$repo" commit -qm 'issue edit'
  advance_base 'base edit' shared.txt
  run_atomic sync-base 105 10
  check_json_tail 7 '.result == "conflict" and (.files | index("shared.txt") != null)'
  [[ -z "$(git -C "$repo" status --porcelain)" ]] || die 'working tree left dirty after conflict'
  [[ ! -e "$(git -C "$repo" rev-parse --git-path MERGE_HEAD)" ]] || die 'MERGE_HEAD remains after conflict'
}
case_dirty() {
  setup_repo dirty
  printf 'untracked\n' >"$repo/untracked.txt"
  run_atomic sync-base 105 10
  check_json 7 '.result == "dirty"'
}

run_case 'merge timeout reconciled' case_timeout
run_case 'merge rerun' case_rerun
run_case 'merge state unknown' case_unknown
run_case 'merge rejected' case_rejected
run_case 'closed unmerged' case_closed
run_case 'open with mergedAt proceeds to merge' case_open_with_merged_at
run_case 'sync up to date' case_up_to_date
run_case 'sync creates local merge' case_synced
run_case 'sync conflict aborts' case_conflict
run_case 'sync dirty' case_dirty
