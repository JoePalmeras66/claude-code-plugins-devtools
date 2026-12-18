#!/usr/bin/env bash
# Explicit release start (#285): release-pr.sh creates or reuses the one
# integration -> release PR, refuses every unclear state, never merges and
# never dispatches a workflow; the local issue workflow never invokes it.
# Release finish (#327): the back-sync after a release merge, on a real bare
# origin at the end of this file. Fake gh/git on PATH, no network.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
command -v jq >/dev/null 2>&1 || { echo 'jq is required' >&2; exit 1; }
tmp="$(fixture_tmpdir release-pr)"
trap 'rm -rf -- "$tmp"' EXIT
script="$plugin_root/scripts/release-pr.sh"
mock_dir="$tmp/mock"
mkdir -p "$mock_dir/bin"
sha=4444444444444444444444444444444444444444
old=5555555555555555555555555555555555555555

fail() { echo "not ok - $*" >&2; exit 1; }
ok() { echo "ok - $*"; }

cat >"$mock_dir/bin/git" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'git %s\n' "$*" >>"$MOCK_DIR/calls"
case "$*" in
  'rev-parse --show-toplevel') printf '%s\n' "$MOCK_DIR" ;;
  'fetch --quiet origin '*) [[ ! -f "$MOCK_DIR/fail-fetch" ]] ;;
  'rev-list --count origin/'*) cat "$MOCK_DIR/ahead" ;;
  'rev-parse origin/'*) printf '%s\n' "$MOCK_HEAD" ;;
  'rev-parse --verify --quiet refs/heads/'*) exit 1 ;;
  'diff --quiet origin/'*) if [[ -f "$MOCK_DIR/tree-equal" ]]; then exit 0; else exit 1; fi ;;
  'merge-base --is-ancestor origin/'*)
    [[ ! -f "$MOCK_DIR/fail-ancestor" ]] || exit 128
    if [[ -f "$MOCK_DIR/not-ancestor" ]]; then exit 1; else exit 0; fi
    ;;
  *) printf 'unexpected git: %s\n' "$*" >&2; exit 99 ;;
esac
EOF
cat >"$mock_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'gh %s\n' "$*" >>"$MOCK_DIR/calls"
case "$1 $2" in
  'pr list') [[ ! -f "$MOCK_DIR/fail-gh" ]] || exit 1; cat "$MOCK_DIR/prs.json" ;;
  'pr create') [[ ! -f "$MOCK_DIR/fail-create" ]] || exit 1; printf 'https://github.com/owner/repo/pull/42\n' ;;
  'repo view') [[ -f "$MOCK_DIR/default-branch" ]] || exit 1; cat "$MOCK_DIR/default-branch" ;;
  *) printf 'unexpected gh: %s\n' "$*" >&2; exit 99 ;;
esac
EOF
chmod +x "$mock_dir/bin/git" "$mock_dir/bin/gh"
saved_path="$PATH"
export MOCK_DIR="$mock_dir" MOCK_HEAD="$sha" PATH="$mock_dir/bin:$PATH"

reset() { # fresh fixture state, configured branch policy
  rm -f "$mock_dir/calls" "$mock_dir/fail-fetch" "$mock_dir/fail-gh" "$mock_dir/fail-create" "$mock_dir/default-branch"
  rm -f "${mock_dir:?}/tree-equal" "${mock_dir:?}/not-ancestor" "${mock_dir:?}/fail-ancestor"
  printf '[]\n' >"$mock_dir/prs.json"
  printf '3\n' >"$mock_dir/ahead"
  : >"$mock_dir/calls"
  export CLAUDE_ISSUE_INTEGRATION_BRANCH=develop CLAUDE_ISSUE_RELEASE_BRANCH=master
  export CLAUDE_ISSUE_RELEASE_CI_CHECK='full-gate' CLAUDE_ISSUE_REPO=owner/repo
}

run_dir="$PWD"
run() { # <expected exit> <args...> : stdout of the script (run in $run_dir) in $out
  local want="$1" rc=0
  shift
  out="$(cd "$run_dir" && bash "$script" "$@" 2>"$tmp/stderr")" || rc=$?
  [[ "$rc" -eq "$want" ]] || fail "release-pr.sh $* exited $rc, expected $want: $(cat "$tmp/stderr") $out"
  jq -e . >/dev/null <<<"$out" || fail "release-pr.sh $* printed no JSON: $out"
  [[ "$(printf '%s\n' "$out" | wc -l)" -eq 1 ]] || fail "release-pr.sh $* printed more than one line"
}

field() { jq -r ".$1" <<<"$out"; }

no_forbidden_calls() {
  ! grep -qE '^gh (pr merge|workflow run)' "$mock_dir/calls" || fail "$1: forbidden gh call: $(grep -E '^gh (pr merge|workflow run)' "$mock_dir/calls")"
  ! grep -qE '^gh api .*(dispatches|merge)' "$mock_dir/calls" || fail "$1: forbidden gh api call"
  ! grep -qE '^git push' "$mock_dir/calls" || fail "$1: forbidden git push"
}

# --- create path --------------------------------------------------------------
reset
run 0 start
[[ "$(field result)" == created && "$(field created)" == true && "$(field pr)" == 42 ]] || fail "create: $out"
[[ "$(field head)" == "$sha" && "$(field branchTarget)" == release && "$(field ciCheck)" == full-gate ]] || fail "create fields: $out"
grep -qE '^gh pr list --repo owner/repo --state open --base master --head develop --json number,headRefOid,isCrossRepository,isDraft,url$' "$mock_dir/calls" || fail "create: pr list call: $(cat "$mock_dir/calls")"
grep -qE '^gh pr create --repo owner/repo --base master --head develop --title Release: develop -> master --body ' "$mock_dir/calls" || fail "create: pr create call"
grep -q 'release-gate' "$mock_dir/calls" || fail "create: PR body does not name atomic-pr.sh release-gate"
grep -q 'evidence for another head is void' "$tmp/stderr" || fail "create: stderr lacks the void-evidence note"
no_forbidden_calls create
ok "start creates the develop -> master PR with branchTarget release and ciCheck"

# --- reuse path with a new head ---------------------------------------------------
reset
jq -n --arg h "$sha" '[{number:7,headRefOid:$h,isCrossRepository:false,isDraft:false,url:"https://github.com/owner/repo/pull/7"}]' >"$mock_dir/prs.json"
run 0 start
[[ "$(field result)" == reused && "$(field created)" == false && "$(field pr)" == 7 && "$(field head)" == "$sha" ]] || fail "reuse: $out"
grep -q "$old" <<<"$out" && fail "reuse: old head reported: $out"
! grep -q '^gh pr create' "$mock_dir/calls" || fail "reuse: created a second PR"
grep -q 'evidence for another head is void' "$tmp/stderr" || fail "reuse: stderr lacks the void-evidence note"
no_forbidden_calls reuse
ok "start reuses the one open PR and reports only its new head"

# --- status ----------------------------------------------------------------------
run 0 status
[[ "$(field result)" == reused && "$(field pr)" == 7 ]] || fail "status with PR: $out"
reset
run 0 status
[[ "$(field result)" == none && "$(field pr)" == null && "$(field created)" == false ]] || fail "status without PR: $out"
! grep -q '^gh pr create' "$mock_dir/calls" || fail "status created a PR"
no_forbidden_calls status
ok "status is read-only"

# --- dry run ---------------------------------------------------------------------
reset
run 0 start --dry-run
[[ "$(field result)" == would_create && "$(field created)" == false && "$(field pr)" == null && "$(field head)" == "$sha" ]] || fail "dry-run: $out"
! grep -q '^gh pr create' "$mock_dir/calls" || fail "dry-run ran gh pr create"
no_forbidden_calls dry-run
ok "--dry-run makes no gh pr create"

# --- unconfigured ----------------------------------------------------------------
reset
unset CLAUDE_ISSUE_INTEGRATION_BRANCH
run 7 start
[[ "$(field result)" == release_unconfigured ]] || fail "no integration branch: $out"
! grep -q '^gh ' "$mock_dir/calls" || fail "unconfigured: gh called"
reset
export CLAUDE_ISSUE_RELEASE_BRANCH=develop
run 7 start
[[ "$(field result)" == release_unconfigured ]] || fail "release == integration: $out"
reset
unset CLAUDE_ISSUE_RELEASE_BRANCH
printf 'develop\n' >"$mock_dir/default-branch"
run 7 start
[[ "$(field result)" == release_unconfigured ]] || fail "default branch == integration: $out"
reset
unset CLAUDE_ISSUE_RELEASE_BRANCH
run 7 start
[[ "$(field result)" == release_unconfigured ]] || fail "unresolvable release branch: $out"
reset
unset CLAUDE_ISSUE_RELEASE_BRANCH
printf 'master\n' >"$mock_dir/default-branch"
run 7 start
[[ "$(field result)" == release_unconfigured ]] || fail "unset release with default master: $out"
! grep -q '^gh pr create' "$mock_dir/calls" || fail "unset release: gh pr create"
! grep -q 'defaultBranchRef' "$mock_dir/calls" || fail "unset release: default branch queried"
ok "refuses without branch policy, without a release branch (never the default branch) and when release equals integration"

# --- cross-repo and ambiguous ----------------------------------------------------
reset
jq -n --arg h "$sha" '[{number:8,headRefOid:$h,isCrossRepository:true,isDraft:false,url:"u"}]' >"$mock_dir/prs.json"
run 7 start
[[ "$(field result)" == release_pr_ambiguous && "$(field created)" == false ]] || fail "cross-repo: $out"
! grep -q '^gh pr create' "$mock_dir/calls" || fail "cross-repo: created a PR"
reset
jq -n --arg h "$sha" '[{number:8,headRefOid:$h,isCrossRepository:false,isDraft:false,url:"u"},{number:9,headRefOid:$h,isCrossRepository:false,isDraft:false,url:"v"}]' >"$mock_dir/prs.json"
run 7 start
[[ "$(field result)" == release_pr_ambiguous ]] || fail "ambiguous: $out"
! grep -q '^gh pr create' "$mock_dir/calls" || fail "ambiguous: created a PR"
no_forbidden_calls ambiguous
ok "refuses a cross-repo PR and more than one open PR"

# --- nothing to release ----------------------------------------------------------
reset
printf '0\n' >"$mock_dir/ahead"
run 3 start
[[ "$(field result)" == nothing_to_release ]] || fail "nothing_to_release: $out"
! grep -q '^gh pr create' "$mock_dir/calls" || fail "nothing_to_release: created a PR"
ok "nothing_to_release when integration has no commit beyond release"

# --- transient failures ----------------------------------------------------------
reset
touch "$mock_dir/fail-gh"
run 6 start
[[ "$(field result)" == github_transient ]] || fail "gh list failure: $out"
reset
touch "$mock_dir/fail-create"
run 6 start
[[ "$(field result)" == github_transient && "$(field created)" == false ]] || fail "gh create failure: $out"
reset
touch "$mock_dir/fail-fetch"
run 6 start
[[ "$(field result)" == github_transient ]] || fail "fetch failure: $out"
reset
printf 'not json\n' >"$mock_dir/prs.json"
run 6 start
[[ "$(field result)" == github_transient ]] || fail "invalid gh output: $out"
no_forbidden_calls transient
ok "gh and fetch failures exit 6 github_transient"

# --- start: sync_required and the tree-equal release (#327) ------------------------
reset
touch "$mock_dir/not-ancestor"
jq -n --arg h "$sha" '[{number:7,headRefOid:$h,isCrossRepository:false,isDraft:false,url:"u"}]' >"$mock_dir/prs.json"
run 7 start
[[ "$(field result)" == sync_required && "$(field pr)" == 7 && "$(field created)" == false ]] || fail "sync_required: $out"
grep -q 'release-pr.sh finish' "$tmp/stderr" || fail "sync_required does not name release-pr.sh finish"
! grep -q '^gh pr create' "$mock_dir/calls" || fail "sync_required: created a PR"
jq -e 'has("localRelease") | not' <<<"$out" >/dev/null || fail "start reports localRelease: $out"
run 0 status
[[ "$(field result)" == reused ]] || fail "status must not report sync_required: $out"
reset
touch "$mock_dir/fail-ancestor"
run 6 start
[[ "$(field result)" == github_transient ]] || fail "merge-base failure: $out"
no_forbidden_calls sync_required
echo "ok start_sync_required"

reset
touch "$mock_dir/tree-equal" "$mock_dir/not-ancestor"
run 3 start
[[ "$(field result)" == nothing_to_release ]] || fail "tree equal: $out"
! grep -q '^gh pr create' "$mock_dir/calls" || fail "tree equal: created a PR"
echo "ok start_tree_equal_nothing"

# --- finish: results and refusals (#327) -------------------------------------------
reset
touch "$mock_dir/not-ancestor"
run 0 finish --dry-run
[[ "$(field result)" == would_create_sync && "$(field branchTarget)" == integration && "$(field localRelease)" == absent ]] || fail "finish dry-run: $out"
[[ "$(field pr)" == null && "$(field created)" == false ]] || fail "finish dry-run fields: $out"
! grep -q '^gh pr create' "$mock_dir/calls" || fail "finish --dry-run ran gh pr create"
run 0 finish
[[ "$(field result)" == sync_pr_created && "$(field created)" == true && "$(field pr)" == 42 ]] || fail "finish create: $out"
grep -qE '^gh pr list --repo owner/repo --state open --base develop --head master --json ' "$mock_dir/calls" || fail "finish: pr list call"
grep -qE '^gh pr create --repo owner/repo --base develop --head master --title Sync: master -> develop --body ' "$mock_dir/calls" || fail "finish: pr create call"
grep -q 'Merge this PR with a merge commit, never with squash or rebase' "$mock_dir/calls" || fail "finish: PR body does not require a merge commit"
grep -q 'Never delete the head branch' "$mock_dir/calls" || fail "finish: PR body allows deleting the head branch"
no_forbidden_calls finish
reset
touch "$mock_dir/not-ancestor"
jq -n --arg h "$sha" '[{number:7,headRefOid:$h,isCrossRepository:false,isDraft:false,url:"u"}]' >"$mock_dir/prs.json"
run 0 finish
[[ "$(field result)" == sync_pr_reused && "$(field pr)" == 7 && "$(field created)" == false ]] || fail "finish reuse: $out"
! grep -q '^gh pr create' "$mock_dir/calls" || fail "finish reuse: created a second PR"
reset
run 0 finish
[[ "$(field result)" == synced && "$(field pr)" == null ]] || fail "finish synced: $out"
! grep -q '^gh ' "$mock_dir/calls" || fail "finish synced: gh called"
reset
touch "$mock_dir/not-ancestor"
jq -n --arg h "$sha" '[{number:8,headRefOid:$h,isCrossRepository:false,isDraft:false,url:"u"},{number:9,headRefOid:$h,isCrossRepository:false,isDraft:false,url:"v"}]' >"$mock_dir/prs.json"
run 7 finish
[[ "$(field result)" == release_pr_ambiguous ]] || fail "finish ambiguous: $out"
reset
touch "$mock_dir/not-ancestor"
jq -n --arg h "$sha" '[{number:8,headRefOid:$h,isCrossRepository:true,isDraft:false,url:"u"}]' >"$mock_dir/prs.json"
run 7 finish
[[ "$(field result)" == release_pr_ambiguous ]] || fail "finish cross-repo: $out"
! grep -q '^gh pr create' "$mock_dir/calls" || fail "finish cross-repo: created a PR"
reset
touch "$mock_dir/not-ancestor" "$mock_dir/fail-create"
run 6 finish
[[ "$(field result)" == github_transient && "$(field created)" == false ]] || fail "finish create failure: $out"
reset
touch "$mock_dir/not-ancestor" "$mock_dir/fail-gh"
run 6 finish
[[ "$(field result)" == github_transient ]] || fail "finish list failure: $out"
reset
touch "$mock_dir/fail-fetch"
run 6 finish
[[ "$(field result)" == github_transient ]] || fail "finish fetch failure: $out"
reset
unset CLAUDE_ISSUE_RELEASE_BRANCH
run 7 finish
[[ "$(field result)" == release_unconfigured && "$(field branchTarget)" == integration ]] || fail "finish unconfigured: $out"
no_forbidden_calls finish-refusals
ok "finish reports its result for every state and never merges or pushes"

# --- usage -----------------------------------------------------------------------
rc=0; bash "$script" merge >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 2 ]] || fail "unknown subcommand exited $rc"
rc=0; bash "$script" start --force >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 2 ]] || fail "unknown option exited $rc"
rc=0; bash "$script" finish --force >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 2 ]] || fail "unknown finish option exited $rc"
for argv in 'start --commit' "start --commit abc" "start --commit $sha --commit $sha" 'evidence' 'evidence abc' \
  "local-gate $sha extra" 'dispatch' "dispatch $sha --force" "dispatch $sha --ci --ci" "finish --ci" "status --commit $sha"; do
  rc=0; bash "$script" $argv >/dev/null 2>&1 || rc=$?
  [[ "$rc" -eq 2 ]] || fail "usage error expected for '$argv', exit $rc"
done
ok "unknown subcommands and options are usage errors"

# --- the script itself never merges or dispatches -------------------------------
! grep -nE '(^|[^[:alnum:]_-])gh[[:space:]].*pr[[:space:]]+merge' "$script" || fail "release-pr.sh contains a merge"
# gh workflow run (#502) is allowed only inside the explicit dispatch branch.
stray="$(awk '/^if \[\[ "\$cmd" == dispatch \]\]; then$/ {d=1} d && /^fi$/ {d=0; next}
  /^[[:space:]]*#/ {next} /gh[[:space:]]+workflow[[:space:]]+run/ && !d {print NR": "$0}' "$script")"
[[ -z "$stray" ]] || fail "gh workflow run outside the dispatch branch: $stray"
[[ "$(grep -cE '^[[:space:]]*gh[[:space:]]+workflow[[:space:]]+run' "$script")" -eq 2 ]] || fail "release-pr.sh must dispatch exactly release-attest.yml and the CI workflow"
ok "release-pr.sh contains no gh pr merge and runs gh workflow run only in dispatch"
! grep -nE '(^|[^[:alnum:]_-])git[[:space:]].*push' "$script" "$plugin_root/scripts/branch-sync.sh" || fail "release-pr.sh or branch-sync.sh contains a git push"
ok "release-pr.sh and branch-sync.sh contain no git push"

# --- static negative test: the local issue workflow never invokes release-pr.sh -
# An invocation is an executed command line (bash/sh/source/exec or a plugin
# script path variable followed by release-pr.sh); a plain documentation
# mention such as "the user runs `release-pr.sh start`" is allowed.
invocation='((^|[[:space:];&|(`])(bash|sh|exec|source|\.)[[:space:]]+["'"'"']?[^[:space:]]*release-pr\.sh)|(\$\{?(CLAUDE_PLUGIN_ROOT|script_dir|plugin_root)\}?/(scripts/)?release-pr\.sh)'
printf '%s\n' 'bash "${CLAUDE_PLUGIN_ROOT}/scripts/release-pr.sh" start' | grep -E "$invocation" >/dev/null || fail "invocation pattern misses a bash call"
printf '%s\n' '  "$script_dir/release-pr.sh" start' | grep -E "$invocation" >/dev/null || fail "invocation pattern misses a script_dir call"
printf '%s\n' 'Only the user runs `release-pr.sh start`; AUTO never does.' | grep -E "$invocation" >/dev/null && fail "invocation pattern flags a documentation mention"
targets=(
  "$plugin_root/skills/develop-issue"
  "$plugin_root/skills/atomic-commits-and-open-pr"
  "$plugin_root/auto-completion.md"
  "$plugin_root/scripts/atomic-pr.sh"
  "$plugin_root/auto-contract.md"
  "$plugin_root/roles"
  "$plugin_root/agents"
  "$plugin_root/skills/close-issue"
  "$plugin_root/scripts/close-issue.sh"
  "$plugin_root/scripts/workflow-summary.sh"
  "$plugin_root/scripts/herdr-agent.sh"
  "$plugin_root/scripts/herdr-result.sh"
)
for target in "${targets[@]}"; do
  [[ -e "$target" ]] || fail "static target missing: $target"
done
if hits="$(grep -rnE "$invocation" "${targets[@]}")"; then
  fail "the local issue workflow invokes release-pr.sh: $hits"
fi
# The issue run (APPROVE and AUTO) never merges or dispatches a workflow itself.
if hits="$(grep -rnE 'gh[[:space:]]+(pr[[:space:]]+merge|workflow[[:space:]]+run)' "$plugin_root/skills/develop-issue" "$plugin_root/auto-completion.md")"; then
  fail "develop-issue or auto-completion runs gh pr merge or gh workflow run: $hits"
fi
ok "no issue-run file (develop-issue APPROVE and AUTO, references, auto-completion, auto-contract, roles, agents, atomic-pr, atomic-commits-and-open-pr, close-issue, workflow-summary, herdr scripts) invokes release-pr.sh"

# --- real git: the release merge and the back-sync (#327) -------------------------
# Real git and a real bare origin, gh alone is a mock. The update hook of
# origin.git enforces the ruleset: develop and master take only pushes of the
# actor github, which is what gh_merge simulates. Every simulated merge is
# --no-ff, because a fast-forward would hide the blockade.
real_dir="$tmp/real"
mkdir -p "$real_dir/bin"
cat >"$real_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'gh %s\n' "$*" >>"$MOCK_DIR/calls"
sub="$1 $2"
shift 2
base='' head=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    --base) base="$2"; shift ;;
    --head) head="$2"; shift ;;
  esac
  shift
done
case "$sub" in
  'pr view')
    develop="$(git --git-dir="$REAL_DIR/origin.git" rev-parse refs/heads/develop | tr -d '\r')"
    jq -n --arg head "$develop" --arg check "$CLAUDE_ISSUE_RELEASE_CI_CHECK" '{number:11,url:"https://example/pr/11",state:"OPEN",isDraft:false,
      mergeable:"MERGEABLE",mergeStateStatus:"CLEAN",headRefName:"develop",baseRefName:"master",headRefOid:$head,reviews:[],
      statusCheckRollup:[{name:$check,status:"COMPLETED",conclusion:"SUCCESS"}]}'
    ;;
  'pr list')
    if [[ -f "$REAL_DIR/prs/$base-$head.json" ]]; then cat "$REAL_DIR/prs/$base-$head.json"; else printf '[]\n'; fi
    ;;
  'workflow run') [[ ! -f "$REAL_DIR/fail-workflow" ]] || exit 1 ;;
  'pr create')
    jq -n --arg h "$head" '[{number:43,headRefOid:$h,isCrossRepository:false,isDraft:false,url:"https://github.com/owner/repo/pull/43"}]' \
      >"$REAL_DIR/prs/$base-$head.json"
    printf 'https://github.com/owner/repo/pull/43\n'
    ;;
  *) printf 'unexpected gh: %s\n' "$sub" >&2; exit 99 ;;
esac
EOF
chmod +x "$real_dir/bin/gh"
export REAL_DIR="$real_dir" PATH="$real_dir/bin:$saved_path"
origin="$real_dir/origin.git"
work="$real_dir/work"
run_dir="$work"

clone_as_user() { # <dir> : clone of origin with an identity
  git clone --quiet "$origin" "$1"
  git -C "$1" config user.name 'Fixture User'
  git -C "$1" config user.email fixture@example.invalid
  git -C "$1" config commit.gpgsign false
}

origin_sha() { git --git-dir="$origin" rev-parse "refs/heads/$1" | tr -d '\r'; }
local_sha() { git -C "$work" rev-parse "refs/heads/$1" | tr -d '\r'; }

new_fixture() { # fresh origin.git with master == develop, hook active, $work cloned
  rm -rf -- "${origin:?}" "${work:?}" "${real_dir:?}/seed" "${real_dir:?}/prs"
  mkdir -p "$real_dir/prs"
  : >"$mock_dir/calls"
  : >"$real_dir/pushes"
  git init --quiet --bare -b master "$origin"
  git init --quiet -b master "$real_dir/seed"
  git -C "$real_dir/seed" config user.name 'Fixture User'
  git -C "$real_dir/seed" config user.email fixture@example.invalid
  git -C "$real_dir/seed" config commit.gpgsign false
  printf 'base\n' >"$real_dir/seed/base.txt"
  git -C "$real_dir/seed" add base.txt
  git -C "$real_dir/seed" commit --quiet -m base
  git -C "$real_dir/seed" push --quiet "$origin" master master:develop
  cat >"$origin/hooks/update" <<'EOF'
#!/bin/sh
printf '%s %s\n' "$1" "${FIXTURE_ACTOR:-user}" >>"$REAL_DIR/pushes"
case "$1" in
  refs/heads/develop|refs/heads/master)
    [ "${FIXTURE_ACTOR:-}" = github ] || { echo "ruleset: direct push to $1 refused" >&2; exit 1; }
    ;;
esac
EOF
  chmod +x "$origin/hooks/update"
  clone_as_user "$work"
  printf '.claude/worktrees/\n' >>"$work/.git/info/exclude"
  export CLAUDE_ISSUE_INTEGRATION_BRANCH=develop CLAUDE_ISSUE_RELEASE_BRANCH=master
  export CLAUDE_ISSUE_RELEASE_CI_CHECK='full-gate' CLAUDE_ISSUE_REPO=owner/repo
}

origin_branch() { # <new branch> <from> : push a branch with one commit
  local clone="$real_dir/commit-clone"
  rm -rf -- "${clone:?}"
  clone_as_user "$clone"
  git -C "$clone" checkout --quiet -b "$1" "origin/$2"
  printf '%s\n' "$1" >"$clone/$1.txt"
  git -C "$clone" add "$1.txt"
  git -C "$clone" commit --quiet -m "commit on $1"
  git -C "$clone" push --quiet origin "$1"
}

gh_merge() { # <base> <head> : GitHub merges the PR with a merge commit
  local clone="$real_dir/merge-clone"
  rm -rf -- "${clone:?}"
  clone_as_user "$clone"
  git -C "$clone" checkout --quiet -B "$1" "origin/$1"
  git -C "$clone" merge --quiet --no-ff --no-edit "origin/$2"
  FIXTURE_ACTOR=github git -C "$clone" push --quiet origin "$1"
  rm -f -- "${real_dir:?}/prs/$1-$2.json"
}

gate() { # <expected exit> : atomic-pr.sh release-gate on the live develop head, $out
  local want="$1" rc=0
  out="$(cd "$work" && bash "$plugin_root/scripts/atomic-pr.sh" release-gate 11 "$(origin_sha develop)" 2>"$tmp/stderr")" || rc=$?
  [[ "$rc" -eq "$want" ]] || fail "release-gate exited $rc, expected $want: $(cat "$tmp/stderr") $out"
  jq -e . >/dev/null <<<"$out" || fail "release-gate printed no JSON: $out"
}

new_fixture
git -C "$work" commit --quiet --allow-empty -m 'direct commit'
rc=0; git -C "$work" push --quiet origin HEAD:refs/heads/develop 2>/dev/null || rc=$?
[[ "$rc" -ne 0 ]] || fail "fixture: the update hook let a direct push to develop through"
new_fixture

# The first release: develop merges into master with a merge commit, which
# develop does not contain. The next commit on develop opens the next release.
origin_branch feature-1 develop
gh_merge develop feature-1
gh_merge master develop
origin_branch feature-2 develop
gh_merge develop feature-2
! git --git-dir="$origin" merge-base --is-ancestor refs/heads/master refs/heads/develop \
  || fail "reproduction: master is an ancestor of develop, the fixture hides the blockade"
gate 7
[[ "$(field result)" == base_drift ]] || fail "blockade not reproduced, release-gate reported: $out"
echo "ok release_gate_blockade_reproduced"

# --- real git: the back-sync through a PR, then the second release ------------------
assert_no_push() { # <label> <develop sha> <master sha>
  [[ ! -s "$real_dir/pushes" ]] || fail "$1: a push reached origin.git: $(cat "$real_dir/pushes")"
  [[ "$(origin_sha develop)" == "$2" && "$(origin_sha master)" == "$3" ]] || fail "$1: an origin branch moved"
}

run 7 start
[[ "$(field result)" == sync_required && "$(field pr)" == null ]] || fail "real: start before the back-sync: $out"
: >"$real_dir/pushes"
develop_before="$(origin_sha develop)"
master_before="$(origin_sha master)"
local_before="$(local_sha master)"
[[ "$local_before" != "$master_before" ]] || fail "real: local master is not behind"
run 0 finish --dry-run
[[ "$(field result)" == would_create_sync && "$(field localRelease)" == would-update ]] || fail "real: finish dry-run: $out"
[[ "$(local_sha master)" == "$local_before" ]] || fail "real: finish --dry-run moved local master"
[[ ! -e "$real_dir/prs/develop-master.json" ]] || fail "real: finish --dry-run created the sync PR"
run 0 finish
[[ "$(field result)" == sync_pr_created && "$(field localRelease)" == updated ]] || fail "real: finish: $out"
[[ "$(local_sha master)" == "$master_before" ]] || fail "real: checked-out local master did not follow origin/master"
[[ -z "$(git -C "$work" status --porcelain)" ]] || fail "real: finish left the worktree dirty"
run 0 finish
[[ "$(field result)" == sync_pr_reused && "$(field localRelease)" == up-to-date ]] || fail "real: second finish: $out"
run 7 start
[[ "$(field result)" == sync_required ]] || fail "real: start before the sync merge: $out"
assert_no_push finish "$develop_before" "$master_before"
no_forbidden_calls real-finish
gh_merge develop master
run 0 finish
[[ "$(field result)" == synced ]] || fail "real: finish after the sync merge: $out"
run 0 start
[[ "$(field result)" == created ]] || fail "real: second release start: $out"
gate 0
jq -e '.ready == true' <<<"$out" >/dev/null || fail "real: release-gate after the sync: $out"
git --git-dir="$origin" merge-base --is-ancestor refs/heads/master refs/heads/develop || fail "real: master is no ancestor of develop"
echo "ok second_release_no_base_drift"

origin_branch hotfix master
gh_merge master hotfix
gate 7
[[ "$(field result)" == base_drift ]] || fail "real: stale head reported $out"
echo "ok real_base_drift_still_reported"

release_merged() { # fresh fixture right after a release merge, local master behind
  new_fixture
  origin_branch feature-1 develop
  gh_merge develop feature-1
  gh_merge master develop
}

release_merged
run 3 start
[[ "$(field result)" == nothing_to_release ]] || fail "real: start right after the release merge: $out"
run 0 finish
[[ "$(field result)" == sync_pr_created ]] || fail "real: finish after the release merge: $out"
gh_merge develop master
[[ "$(git --git-dir="$origin" rev-list --count refs/heads/master..refs/heads/develop | tr -d '\r')" -eq 1 ]] || fail "real: develop must be one sync merge ahead"
run 3 start
[[ "$(field result)" == nothing_to_release ]] || fail "real: the sync merge alone is a release: $out"
ok "the back-sync merge commit alone is no release"

release_merged
git -C "$work" checkout --quiet -b elsewhere
elsewhere="$(local_sha elsewhere)"
run 0 finish
[[ "$(field localRelease)" == updated && "$(local_sha master)" == "$(origin_sha master)" ]] || fail "real: not checked out: $out"
[[ "$(local_sha elsewhere)" == "$elsewhere" ]] || fail "real: finish moved another branch"
[[ "$(git -C "$work" symbolic-ref --short HEAD | tr -d '\r')" == elsewhere ]] || fail "real: finish changed the checkout"
echo "ok local_master_follows"

release_merged
git -C "$work" commit --quiet --allow-empty -m 'local only'
diverged="$(local_sha master)"
run 0 finish
[[ "$(field localRelease)" == diverged && "$(field result)" == sync_pr_created ]] || fail "real: diverged: $out"
[[ "$(local_sha master)" == "$diverged" ]] || fail "real: finish moved a diverged local master"
grep -q 'stays unchanged: diverged' "$tmp/stderr" || fail "real: diverged not reported on stderr"
echo "ok local_master_diverged_reported"

release_merged
printf 'local change\n' >"$work/dirty.txt"
dirty="$(local_sha master)"
run 0 finish
[[ "$(field localRelease)" == dirty && "$(local_sha master)" == "$dirty" ]] || fail "real: dirty: $out"
[[ -f "$work/dirty.txt" ]] || fail "real: finish removed a local change"
release_merged
git -C "$work" checkout --quiet -b elsewhere
git -C "$work" branch --quiet -D master
run 0 finish
[[ "$(field localRelease)" == absent ]] || fail "real: absent: $out"
release_merged
git -C "$work" checkout --quiet -b elsewhere
blocked="$(local_sha master)"
: >"$work/.git/refs/heads/master.lock"
run 0 finish
[[ "$(field localRelease)" == failed && "$(field result)" == sync_pr_created ]] || fail "real: failed: $out"
rm -f -- "${work:?}/.git/refs/heads/master.lock"
[[ "$(local_sha master)" == "$blocked" ]] || fail "real: a failed update moved local master"
no_forbidden_calls real-local
ok "a dirty, absent or locked local master stays as it is and is reported"

# --- commit-bound release, evidence, local gate and dispatch (#502) ------------------
# Real git and origin, fake gh records `workflow run`; evidence lives in the
# temp repo under .claude/worktrees/workflow, the candidate worktree under
# .claude/worktrees/release-<sha>. No network.
new_fixture
origin_branch feature-1 develop
gh_merge develop feature-1
c1="$(origin_sha develop)"
t1="$(git --git-dir="$origin" rev-parse "$c1^{tree}" | tr -d '\r')"
unset CLAUDE_ISSUE_VERIFY_PARALLEL_CMD
export CLAUDE_ISSUE_VERIFY_CMD='test -f feature-1.txt' CLAUDE_ISSUE_CI_WORKFLOW=ci.yml
evidence_dir="$work/.claude/worktrees/workflow"
release_log="$evidence_dir/release/release-log.jsonl"
open_release_pr() { # <head sha> : the open develop -> master PR at <head>
  jq -n --arg h "$1" '[{number:12,headRefOid:$h,isCrossRepository:false,isDraft:false,url:"https://github.com/owner/repo/pull/12"}]' \
    >"$real_dir/prs/master-develop.json"
}
no_dispatch() { ! grep -q '^gh workflow run' "$mock_dir/calls" || fail "$1: dispatched a workflow: $(grep '^gh workflow run' "$mock_dir/calls")"; }
no_merge() { ! grep -qE '^gh (pr merge|api .*merge)' "$mock_dir/calls" || fail "$1: merged"; ! grep -q '^git push' "$mock_dir/calls" || fail "$1: pushed"; }

run 7 start --commit "$old"
[[ "$(field result)" == candidate_moved && "$(field candidate)" == "$c1" && "$(field created)" == false ]] || fail "start --commit other: $out"
! grep -q '^gh pr create' "$mock_dir/calls" || fail "start --commit other created a PR"
run 0 start --commit "$c1" --dry-run
[[ "$(field result)" == would_create && "$(field candidate)" == "$c1" && "$(field head)" == "$c1" ]] || fail "start --commit dry-run: $out"
run 0 start --commit "$c1"
[[ "$(field result)" == created && "$(field candidate)" == "$c1" ]] || fail "start --commit: $out"
open_release_pr "$c1"
run 0 start --commit "$c1"
[[ "$(field result)" == reused && "$(field pr)" == 12 && "$(field candidate)" == "$c1" ]] || fail "start --commit reuse: $out"
ok "start --commit binds the release start to origin/develop and reports candidate"

run 7 evidence "$c1"
[[ "$(field result)" == evidence && "$(field evidence)" == missing && "$(field candidate)" == "$c1" && "$(field tree)" == "$t1" ]] || fail "evidence missing: $out"
[[ "$(field source)" == null && "$(field reason)" == no_evidence ]] || fail "evidence missing fields: $out"
cand_wt="$work/.claude/worktrees/release-$c1"
[[ "$(git -C "$cand_wt" rev-parse HEAD | tr -d '\r')" == "$c1" ]] || fail "evidence: candidate worktree not at $c1"
run 7 evidence "$c1"
[[ "$(field evidence)" == missing ]] || fail "evidence with the reused worktree: $out"
: >"$mock_dir/calls"
run 7 dispatch "$c1"
[[ "$(field result)" == full_gate_missing && "$(field pr)" == 12 && "$(field candidate)" == "$c1" ]] || fail "dispatch without evidence: $out"
grep -q "local-gate $c1" "$tmp/stderr" && grep -q -- '--ci' "$tmp/stderr" || fail "full_gate_missing names neither local-gate nor --ci"
no_dispatch full_gate_missing
ok "evidence is missing without a record and dispatch refuses full_gate_missing"

export CLAUDE_ISSUE_VERIFY_CMD='test -f missing.txt'
run 7 local-gate "$c1"
[[ "$(field result)" == local_gate_fail && "$(field gate)" == FAIL && "$(field tree)" == "$t1" ]] || fail "local-gate FAIL: $out"
gate_json="$(field path)"
[[ "$gate_json" == */.claude/worktrees/workflow/release/full-gate-"$c1".json && -f "$gate_json" ]] || fail "local-gate FAIL json path: $out"
jq -e --arg c "$c1" --arg t "$t1" '.candidate == $c and .tree == $t and .result == "FAIL" and .exitCode == 1 and .command == "test -f missing.txt"' "$gate_json" >/dev/null \
  || fail "local-gate FAIL record: $(cat "$gate_json")"
run 7 evidence "$c1"
[[ "$(field evidence)" == failed && "$(field source)" == release ]] || fail "evidence failed: $out"
export CLAUDE_ISSUE_VERIFY_CMD='test -f feature-1.txt'
run 0 local-gate "$c1"
[[ "$(field result)" == local_gate_pass && "$(field gate)" == PASS && "$(field candidate)" == "$c1" ]] || fail "local-gate PASS: $out"
jq -e --arg c "$c1" --arg t "$t1" '.candidate == $c and .tree == $t and .treeAfter == $t and .result == "PASS" and .exitCode == 0
  and .command == "test -f feature-1.txt" and (.configFingerprint|test("^[0-9a-f]{40}$")) and .configFingerprint == .configFingerprintAfter
  and (.run|endswith("full-gate-" + $c + ".md"))' "$gate_json" >/dev/null || fail "local-gate PASS record: $(cat "$gate_json")"
grep -q '^FULL_GATE_RUN_RESULT: PASS$' "$(field run)" || fail "local-gate md record"
run 0 evidence "$c1"
[[ "$(field evidence)" == valid && "$(field source)" == release && "$(field path)" == "$gate_json" && "$(field reason)" == complete_full_gate_pass ]] || fail "evidence valid: $out"
ok "local-gate writes bound PASS/FAIL records and evidence classifies them failed and valid"

export CLAUDE_ISSUE_VERIFY_CMD='test -f base.txt'
run 7 evidence "$c1"
[[ "$(field evidence)" == stale && "$(field reason)" == fingerprint_mismatch ]] || fail "evidence fingerprint drift: $out"
run 7 dispatch "$c1"
[[ "$(field result)" == full_gate_missing ]] || fail "dispatch with stale evidence: $out"
export CLAUDE_ISSUE_VERIFY_CMD='test -f feature-1.txt'
ok "a config fingerprint drift makes the evidence stale"

: >"$mock_dir/calls"
run 0 dispatch "$c1" --dry-run
[[ "$(field result)" == would_dispatch && "$(field workflow)" == release-attest.yml && "$(field fullGateSource)" == local ]] || fail "dispatch dry-run: $out"
run 0 dispatch "$c1" --ci --dry-run
[[ "$(field result)" == would_dispatch && "$(field workflow)" == ci.yml && "$(field fullGateSource)" == ci ]] || fail "dispatch --ci dry-run: $out"
no_dispatch dry-run
run 0 dispatch "$c1"
[[ "$(field result)" == attest_dispatched && "$(field fullGateSource)" == local && "$(field pr)" == 12 && "$(field head)" == "$c1" ]] || fail "dispatch attest: $out"
attest="$(grep '^gh workflow run' "$mock_dir/calls")"
[[ "$(wc -l <<<"$attest")" -eq 1 ]] || fail "dispatch attest: not exactly one workflow run: $attest"
[[ "$attest" =~ ^gh\ workflow\ run\ release-attest\.yml\ --repo\ owner/repo\ --ref\ develop\ -f\ candidate=$c1\ -f\ tree=$t1\ -f\ result=PASS\ -f\ command=test\ -f\ feature-1\.txt\ -f\ source=release\ -f\ evidence_sha256=[0-9a-f]{64}$ ]] \
  || fail "dispatch attest argv: $attest"
[[ "${attest##*evidence_sha256=}" == "$(sha256sum "$gate_json" | cut -d' ' -f1 | tr -d '\\')" ]] || fail "dispatch attest: evidence checksum"
! grep -q 'ci\.yml' "$mock_dir/calls" || fail "valid local evidence still dispatched ci.yml"
: >"$mock_dir/calls"
run 0 dispatch "$c1" --ci
[[ "$(field result)" == ci_dispatched && "$(field fullGateSource)" == ci && "$(field workflow)" == ci.yml ]] || fail "dispatch --ci: $out"
[[ "$(grep '^gh workflow run' "$mock_dir/calls")" == "gh workflow run ci.yml --repo owner/repo --ref develop -f candidate=$c1" ]] || fail "dispatch --ci argv: $(cat "$mock_dir/calls")"
touch "$real_dir/fail-workflow"
run 6 dispatch "$c1" --ci
[[ "$(field result)" == github_transient ]] || fail "dispatch gh failure: $out"
rm -f -- "${real_dir:?}/fail-workflow"
no_merge dispatch
ok "dispatch runs only release-attest.yml with valid evidence, ci.yml only with --ci, nothing on --dry-run"

# A further integration on the open release PR voids the candidate.
origin_branch feature-2 develop
gh_merge develop feature-2
c2="$(origin_sha develop)"
t2="$(git --git-dir="$origin" rev-parse "$c2^{tree}" | tr -d '\r')"
: >"$mock_dir/calls"
run 7 dispatch "$c1"
[[ "$(field result)" == candidate_moved && "$(field candidate)" == "$c2" ]] || fail "dispatch old candidate: $out"
run 7 dispatch "$c2"
[[ "$(field result)" == candidate_moved && "$(field pr)" == 12 && "$(field head)" == "$c1" ]] || fail "dispatch new sha on the old PR head: $out"
no_dispatch candidate_moved
run 7 start --commit "$c1"
[[ "$(field result)" == candidate_moved ]] || fail "start --commit old candidate: $out"
run 7 evidence "$c2"
[[ "$(field evidence)" == stale && "$(field reason)" == tree_mismatch && "$(field tree)" == "$t2" ]] || fail "evidence after a new develop commit: $out"
ok "a further integration makes the old evidence stale and refuses dispatch candidate_moved"

fp2="$(bash "$plugin_root/scripts/full-gate-policy.sh" -C "$work/.claude/worktrees/release-$c2" fingerprint | sed -n 's/^CONFIG_FINGERPRINT: //p' | tr -d '\r')"
mkdir -p "$evidence_dir/issue-7/verification-1.d"
jq -n --arg t "$t2" --arg f "$fp2" '{tree:$t,treeAfter:$t,configFingerprint:$f,configFingerprintAfter:$f,exitCode:0,result:"PASS",command:"bash tests/test-one.sh"}' \
  >"$evidence_dir/issue-7/full-gate-1.json"
run 7 evidence "$c2"
[[ "$(field evidence)" == incomplete && "$(field reason)" == incomplete_command && "$(field source)" == issue-local-gate ]] || fail "evidence foreign command: $out"
rm -f -- "${evidence_dir:?}/issue-7/full-gate-1.json"
printf 'FULL_GATE_RUN: 1\nTREE: %s\nTREE_AFTER: %s\nCONFIG_FINGERPRINT: %s\nCONFIG_FINGERPRINT_AFTER: %s\nEXIT_CODE: 0\nFULL_GATE_RUN_RESULT: PASS\n' \
  "$t2" "$t2" "$fp2" "$fp2" >"$evidence_dir/issue-7/verification-1.d/full-gate-run.md"
printf 'FULL_GATE_DECISION: selective_only\n' >"$evidence_dir/issue-7/verification-1.d/full-gate.md"
run 7 evidence "$c2"
[[ "$(field evidence)" == incomplete && "$(field reason)" == selective_decision && "$(field source)" == issue-verifier ]] || fail "evidence selective_only: $out"
open_release_pr "$c2"
run 7 dispatch "$c2"
[[ "$(field result)" == full_gate_missing ]] || fail "dispatch with selective evidence: $out"
no_dispatch incomplete
rm -f -- "${real_dir:?}/prs/master-develop.json"
run 7 dispatch "$c2"
[[ "$(field result)" == release_pr_missing && "$(field pr)" == null ]] || fail "dispatch without release PR: $out"
grep -q "start --commit $c2" "$tmp/stderr" || fail "release_pr_missing does not name start --commit"
no_dispatch release_pr_missing
ok "selective and foreign-command evidence is incomplete; dispatch needs the open release PR"

[[ -s "$release_log" ]] || fail "release-log.jsonl missing"
jq -e -s 'all(.[]; (keys == (["at","candidate","cmd","decision","evidence","path","pr","source","tree"])) and (.at|test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T")))' "$release_log" >/dev/null \
  || fail "release-log.jsonl lines lack the fields: $(head -n 3 "$release_log")"
for want in 'start candidate_moved' 'start created' 'start reused' 'evidence missing' 'evidence failed' 'evidence valid' 'evidence stale' \
  'evidence incomplete' 'local-gate local_gate_fail' 'local-gate local_gate_pass' 'dispatch full_gate_missing' 'dispatch would_dispatch' \
  'dispatch attest_dispatched' 'dispatch ci_dispatched' 'dispatch candidate_moved' 'dispatch release_pr_missing'; do
  jq -e -s --arg c "${want% *}" --arg d "${want#* }" 'any(.[]; .cmd == $c and .decision == $d)' "$release_log" >/dev/null \
    || fail "release-log.jsonl has no $want line"
done
jq -e -s --arg c "$c1" --arg t "$t1" 'any(.[]; .cmd == "dispatch" and .decision == "attest_dispatched" and .candidate == $c and .tree == $t
  and .evidence == "valid" and .source == "release" and .pr == 12 and (.path|endswith("full-gate-" + $c + ".json")))' "$release_log" >/dev/null \
  || fail "release-log.jsonl attest line incomplete"
! jq -e -s 'any(.[]; .cmd == "finish" or .cmd == "status")' "$release_log" >/dev/null || fail "finish/status wrote decision lines"
ok "every start/evidence/local-gate/dispatch decision appends one release-log.jsonl line"

echo "all release-pr tests passed"
