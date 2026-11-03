#!/usr/bin/env bash
# Explicit release start (#285): release-pr.sh creates or reuses the one
# integration -> release PR, refuses every unclear state, never merges and
# never dispatches a workflow; the local issue workflow never invokes it.
# Fake gh/git on PATH, no network.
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
export MOCK_DIR="$mock_dir" MOCK_HEAD="$sha" PATH="$mock_dir/bin:$PATH"

reset() { # fresh fixture state, configured branch policy
  rm -f "$mock_dir/calls" "$mock_dir/fail-fetch" "$mock_dir/fail-gh" "$mock_dir/fail-create" "$mock_dir/default-branch"
  printf '[]\n' >"$mock_dir/prs.json"
  printf '3\n' >"$mock_dir/ahead"
  : >"$mock_dir/calls"
  export CLAUDE_ISSUE_INTEGRATION_BRANCH=develop CLAUDE_ISSUE_RELEASE_BRANCH=master
  export CLAUDE_ISSUE_RELEASE_CI_CHECK='full-gate' CLAUDE_ISSUE_REPO=owner/repo
}

run() { # <expected exit> <args...> : stdout of the script in $out
  local want="$1" rc=0
  shift
  out="$(bash "$script" "$@" 2>"$tmp/stderr")" || rc=$?
  [[ "$rc" -eq "$want" ]] || fail "release-pr.sh $* exited $rc, expected $want: $(cat "$tmp/stderr") $out"
  jq -e . >/dev/null <<<"$out" || fail "release-pr.sh $* printed no JSON: $out"
  [[ "$(printf '%s\n' "$out" | wc -l)" -eq 1 ]] || fail "release-pr.sh $* printed more than one line"
}

field() { jq -r ".$1" <<<"$out"; }

no_forbidden_calls() {
  ! grep -qE '^gh (pr merge|workflow run)' "$mock_dir/calls" || fail "$1: forbidden gh call: $(grep -E '^gh (pr merge|workflow run)' "$mock_dir/calls")"
  ! grep -qE '^gh api .*(dispatches|merge)' "$mock_dir/calls" || fail "$1: forbidden gh api call"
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

# --- usage -----------------------------------------------------------------------
rc=0; bash "$script" merge >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 2 ]] || fail "unknown subcommand exited $rc"
rc=0; bash "$script" start --force >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 2 ]] || fail "unknown option exited $rc"
ok "unknown subcommands and options are usage errors"

# --- the script itself never merges or dispatches -------------------------------
! grep -nE '(^|[^[:alnum:]_-])gh[[:space:]].*(pr[[:space:]]+merge|workflow[[:space:]]+run)' "$script" || fail "release-pr.sh contains a merge or workflow dispatch"
ok "release-pr.sh contains no gh pr merge or gh workflow run"

# --- static negative test: the local issue workflow never invokes release-pr.sh -
# An invocation is an executed command line (bash/sh/source/exec or a plugin
# script path variable followed by release-pr.sh); a plain documentation
# mention such as "the user runs `release-pr.sh start`" is allowed.
invocation='((^|[[:space:];&|(`])(bash|sh|exec|source|\.)[[:space:]]+["'"'"']?[^[:space:]]*release-pr\.sh)|(\$\{?(CLAUDE_PLUGIN_ROOT|script_dir|plugin_root)\}?/(scripts/)?release-pr\.sh)'
printf '%s\n' 'bash "${CLAUDE_PLUGIN_ROOT}/scripts/release-pr.sh" start' | grep -qE "$invocation" || fail "invocation pattern misses a bash call"
printf '%s\n' '  "$script_dir/release-pr.sh" start' | grep -qE "$invocation" || fail "invocation pattern misses a script_dir call"
printf '%s\n' 'Only the user runs `release-pr.sh start`; AUTO never does.' | grep -qE "$invocation" && fail "invocation pattern flags a documentation mention"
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

echo "all release-pr tests passed"
