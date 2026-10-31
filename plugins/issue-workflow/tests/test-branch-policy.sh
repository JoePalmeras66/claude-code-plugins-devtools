#!/usr/bin/env bash
# Branch-aware merge policy (#286): issue PRs into the integration branch merge
# on local selective/acceptance evidence without CI; only the integration ->
# release PR merges, on the exact required release check green on its head.
# Fake gh/git, no network; negative fixtures for every refusal path.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
command -v jq >/dev/null 2>&1 || { echo 'jq is required' >&2; exit 1; }
tmp="$(fixture_tmpdir branch-policy)"
trap 'rm -rf -- "$tmp"' EXIT
script="$plugin_root/scripts/atomic-pr.sh"
ci_workflow="$plugin_root/scripts/ci-workflow.sh"
ci_required="$plugin_root/../../.github/scripts/ci-required.sh"
mock_dir="$tmp/mock"
mkdir -p "$mock_dir/bin" "$mock_dir/.git"
sha=2222222222222222222222222222222222222222
old=3333333333333333333333333333333333333333

fail() { echo "not ok - $*" >&2; exit 1; }
ok() { echo "ok - $*"; }

cat >"$mock_dir/bin/git" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  'rev-parse --show-toplevel') printf '%s\n' "$MOCK_DIR" ;;
  'rev-parse --path-format=absolute --git-common-dir') printf '%s/.git\n' "$MOCK_DIR" ;;
  'rev-parse --git-dir'|'rev-parse --git-common-dir') printf '%s/.git\n' "$MOCK_DIR" ;;
  'rev-parse HEAD') printf '%s\n' "$MOCK_HEAD" ;;
  'branch --show-current') printf '%s\n' "${MOCK_BRANCH:-issue/286-x}" ;;
  'status --porcelain --untracked-files=no') ;;
  'fetch --quiet origin '*) [[ ! -f "$MOCK_DIR/fail-fetch" ]] ;;
  'merge-base --is-ancestor origin/'*) [[ ! -f "$MOCK_DIR/base-drift" ]] ;;
  *) printf 'unexpected git: %s\n' "$*" >&2; exit 99 ;;
esac
EOF
cat >"$mock_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_DIR/calls"
case "$1 $2" in
  'pr view')
    if [[ -f "$MOCK_DIR/merged" ]]; then jq '. + {state:"MERGED",mergedAt:"2026-01-01T00:00:00Z",mergeCommit:{oid:.headRefOid}}' "$MOCK_DIR/pr.json"
    else cat "$MOCK_DIR/pr.json"; fi ;;
  'pr merge') touch "$MOCK_DIR/merged" ;;
  'repo view') printf '%s\n' '{"mergeCommitAllowed":true,"squashMergeAllowed":false,"rebaseMergeAllowed":false}' ;;
  'api repos/owner/repo/actions/workflows/ci.yml')
    [[ -f "$MOCK_DIR/workflow-state" ]] || exit 1
    cat "$MOCK_DIR/workflow-state" ;;
  *) printf 'unexpected gh: %s\n' "$*" >&2; exit 99 ;;
esac
EOF
chmod +x "$mock_dir/bin/git" "$mock_dir/bin/gh"
export MOCK_DIR="$mock_dir" MOCK_HEAD="$sha" PATH="$mock_dir/bin:$PATH" CLAUDE_ISSUE_REPO=owner/repo CLAUDE_ISSUE_CI_POLL_SECONDS=1
export CLAUDE_ISSUE_INTEGRATION_BRANCH=develop CLAUDE_ISSUE_RELEASE_BRANCH=master

pr_fixture() { # <base> <head-ref> <head-sha> [jq update]
  jq -n --arg base "$1" --arg ref "$2" --arg head "$3" '{number:10,url:"https://example/pr/10",state:"OPEN",isDraft:false,
    mergeable:"MERGEABLE",mergeStateStatus:"CLEAN",headRefName:$ref,baseRefName:$base,headRefOid:$head,reviews:[],
    statusCheckRollup:[{name:"required",status:"COMPLETED",conclusion:"SUCCESS"}]}' | jq "${4:-.}" >"$mock_dir/pr.json"
}
run() { # <expected-rc> <command...>; output in $out
  local expected="$1"; shift
  rm -f "$mock_dir/calls"
  rc=0; out="$(cd "$mock_dir" && bash "$script" "$@" 2>"$mock_dir/stderr")" || rc=$?
  [[ "$rc" == "$expected" ]] || fail "$* exit $rc, expected $expected: $out $(cat "$mock_dir/stderr")"
}
field() { jq -e "$1" <<<"$out" >/dev/null || fail "expected $1 in $out"; }
no_gh() { [[ ! -s "$mock_dir/calls" ]] || fail "unexpected gh call: $(cat "$mock_dir/calls")"; }

report_dir="$mock_dir/.claude/worktrees/workflow/issue-286"
mkdir -p "$report_dir/verification-1.d"
integration_report() { # <full-gate-head> [report target] [decision]
  printf 'BRANCH_TARGET: %s\nFULL_GATE: NOT_REQUIRED\nVERIFICATION: PASS\n' "${2:-integration}" >"$report_dir/verification-1.md"
  [[ "${2-x}" != none ]] || printf 'FULL_GATE: NOT_REQUIRED\nVERIFICATION: PASS\n' >"$report_dir/verification-1.md"
  printf 'FULL_GATE_POLICY: 1\nHEAD: %s\nBRANCH_TARGET: integration\nFULL_GATE_DECISION: %s\n' "$1" "${3:-selective_only}" \
    >"$report_dir/verification-1.d/full-gate.md"
}

# verified: integration PASS + NOT_REQUIRED only with selective evidence on HEAD.
integration_report "$sha"
run 0 verified 286; field '.fullGate == "NOT_REQUIRED" and .branchTarget == "integration" and .result == null'; no_gh
integration_report "$old"; run 7 verified 286; field '.result == "not_verified"'
integration_report "$sha" none; run 7 verified 286; field '.result == "not_verified"'
integration_report "$sha" integration deferred_to_ci; run 7 verified 286
integration_report "$sha" integration local_required; run 7 verified 286
integration_report "$sha" release; run 7 verified 286
printf 'FULL_GATE: CI_PENDING\nVERIFICATION: READY_FOR_CI\n' >"$report_dir/verification-1.md"
CLAUDE_ISSUE_CI_CHECK=required run 7 verified 286; field '.result == "not_verified"'
integration_report "$sha"
CLAUDE_ISSUE_INTEGRATION_BRANCH= run 7 verified 286; field '.result == "not_verified" and .branchTarget == null'
printf 'FULL_GATE: PASS\nVERIFICATION: PASS\n' >"$report_dir/verification-1.md"
run 0 verified 286
ok verified_integration_evidence

# wait-ci: integration target needs no CI, no gh call at all.
CLAUDE_ISSUE_CI_CHECK=required run 3 wait-ci 286 10 "$sha"
field '.result == "not_required" and .branchTarget == "integration"'; no_gh
ok wait_ci_not_required

# config.sh base_conflict fails closed before any PR action.
CLAUDE_ISSUE_BASE_BRANCH=main run 2 gate 286 10
grep -Fq base_conflict "$mock_dir/stderr" || fail base_conflict_message
ok base_conflict

# gate: integration ignores CI checks but needs evidence for the exact head.
integration_report "$sha"
pr_fixture develop issue/286-x "$sha" '.statusCheckRollup = []'
run 0 gate 286 10; field '.ready == true and .branchTarget == "integration" and .fullGateSource == "selective"'
pr_fixture develop issue/286-x "$sha" '.statusCheckRollup = [{name:"required",status:"COMPLETED",conclusion:"FAILURE"}]'
run 0 gate 286 10; field '.fullGateSource == "selective"'
gate_out_auto="$(cd "$mock_dir" && CLAUDE_ISSUE_RUN_MODE=AUTO bash "$script" gate 286 10)"
gate_out_approve="$(cd "$mock_dir" && CLAUDE_ISSUE_RUN_MODE=APPROVE bash "$script" gate 286 10)"
[[ "$gate_out_auto" == "$gate_out_approve" ]] || fail "AUTO/APPROVE parity: $gate_out_auto vs $gate_out_approve"
ok auto_approve_parity
pr_fixture develop issue/286-x "$old"; run 7 gate 286 10; field '.cause == "head_mismatch"'
integration_report "$old"; pr_fixture develop issue/286-x "$sha"
run 7 gate 286 10; field '.cause == "integration_evidence_missing"'
integration_report "$sha"
pr_fixture master issue/286-x "$sha"; run 7 gate 286 10; field '.cause == "wrong_base" and .branchTarget == "wrong_base"'
pr_fixture main issue/286-x "$sha"; run 7 gate 286 10; field '.cause == "wrong_base"'
pr_fixture master develop "$sha"; run 7 gate 286 10; field '.cause == "wrong_base" and .branchTarget == "release"'
pr_fixture develop issue/286-x "$sha" '.mergeStateStatus = "BEHIND"'; run 7 gate 286 10; field '.cause == "base_drift"'
pr_fixture develop issue/286-x "$sha" '.mergeable = "UNKNOWN"'; run 6 gate 286 10; field '.cause == "transient"'
pr_fixture develop issue/286-x "$sha" '.isDraft = true'; run 7 gate 286 10; field '.cause == "blocked"'
ok gate_integration

# local-gate and merge refuse every non-integration base.
pr_fixture master issue/286-x "$sha"
CLAUDE_ISSUE_VERIFY_CMD=true run 7 local-gate 286 10 "$sha"; field '.result == "wrong_base"'
[[ ! -d "$report_dir/logs" ]] || fail "local-gate must not run the gate for a wrong base"
pr_fixture master develop "$sha"
run 7 merge 286 10; field '.result == "wrong_base"'
[[ ! -f "$mock_dir/merged" ]] || fail "merge into the release branch must never run"
pr_fixture main issue/286-x "$sha"
run 7 merge 286 10; field '.cause == "wrong_base"'
[[ ! -f "$mock_dir/merged" ]] || fail "merge into a foreign base must never run"
pr_fixture develop issue/286-x "$sha"
run 0 merge 286 10
[[ -f "$mock_dir/merged" ]] || fail "integration merge must run"
rm -f "$mock_dir/merged"
ok local_gate_merge_wrong_base

# release-gate: only the exact required check green on the release PR head.
release() { pr_fixture master develop "$sha" "${1:-.}"; }
export CLAUDE_ISSUE_RELEASE_CI_CHECK=required CLAUDE_ISSUE_CI_WORKFLOW=ci.yml
printf 'active\n' >"$mock_dir/workflow-state"
printf '{"issue":286,"pr":10,"commit":"%s","exitCode":0,"result":"PASS"}\n' "$sha" >"$report_dir/full-gate-$sha.json"
release; run 0 release-gate 10
field '.ready == true and .branchTarget == "release" and .fullGateSource == "ci" and .ciCheck == "required" and .head == "'"$sha"'"'
run 0 release-gate 10 "$sha"
MOCK_BRANCH=master run 0 release-gate 10
CLAUDE_ISSUE_RELEASE_CI_CHECK= run 7 release-gate 10; field '.result == "release_gate_unconfigured"'
CLAUDE_ISSUE_INTEGRATION_BRANCH= run 7 release-gate 10; field '.result == "release_gate_unconfigured"'
pr_fixture master issue/286-x "$sha"; run 7 release-gate 10; field '.result == "wrong_base"'
pr_fixture main develop "$sha"; run 7 release-gate 10; field '.result == "wrong_base"'
release '.isDraft = true'; run 7 release-gate 10; field '.result == "wrong_base"'
release '.state = "CLOSED"'; run 7 release-gate 10; field '.result == "wrong_base"'
release
printf 'disabled_manually\n' >"$mock_dir/workflow-state"
run 5 release-gate 10; field '.result == "ci_unavailable"'
rm -f "$mock_dir/workflow-state"
run 5 release-gate 10; field '.result == "ci_unavailable"'
printf 'active\n' >"$mock_dir/workflow-state"
release '.statusCheckRollup = [{name:"required",status:"IN_PROGRESS"}]'; run 7 release-gate 10; field '.result == "ci_pending"'
release '.statusCheckRollup = [{name:"required",status:"COMPLETED",conclusion:"FAILURE"}]'; run 7 release-gate 10; field '.result == "ci_failure"'
release '.statusCheckRollup = [{name:"required",status:"COMPLETED",conclusion:"SKIPPED"}]'; run 7 release-gate 10; field '.result == "ci_failure"'
release '.statusCheckRollup = [{name:"required-lookalike",status:"COMPLETED",conclusion:"SUCCESS"},{name:"contract",status:"COMPLETED",conclusion:"SUCCESS"}]'
run 7 release-gate 10; field '.result == "full_gate_missing"'
release '.statusCheckRollup = []'; run 7 release-gate 10; field '.result == "full_gate_missing"'
release; run 7 release-gate 10 "$old"; field '.result == "head_mismatch"'
release '.mergeStateStatus = "BEHIND"'; run 7 release-gate 10; field '.result == "base_drift"'
release; touch "$mock_dir/base-drift"; run 7 release-gate 10; field '.result == "base_drift"'; rm -f "$mock_dir/base-drift"
release '.mergeable = "CONFLICTING"'; run 7 release-gate 10; field '.result == "base_drift"'
release '.mergeable = "UNKNOWN"'; run 6 release-gate 10; field '.result == "transient"'
release '.mergeStateStatus = "UNKNOWN"'; run 6 release-gate 10; field '.result == "transient"'
release '.reviews = [{id:"r1",author:{login:"a"},state:"CHANGES_REQUESTED",submittedAt:"2026-01-01T00:00:00Z"}]'
run 7 release-gate 10; field '.result == "changes_requested"'
release; touch "$mock_dir/fail-fetch"; run 6 release-gate 10; field '.result == "github_transient"'; rm -f "$mock_dir/fail-fetch"
run 64 release-gate abc
unset CLAUDE_ISSUE_RELEASE_CI_CHECK CLAUDE_ISSUE_CI_WORKFLOW
ok release_gate

# ci-workflow.sh scope against fixture workflow files (real git, no gh).
scope_repo="$tmp/scope"
mkdir -p "$scope_repo/.github/workflows"
PATH="${PATH#"$mock_dir/bin:"}" git -C "$scope_repo" init -q
printf 'name: ci\non:\n  pull_request:\n    branches: [master]\njobs:\n  a:\n    runs-on: x\n' >"$scope_repo/.github/workflows/release.yml"
printf 'name: ci\non:\n  push:\n    branches: [master]\n  pull_request:\n    branches: [master]\njobs: {}\n' >"$scope_repo/.github/workflows/push.yml"
printf 'name: ci\non:\n  pull_request:\njobs: {}\n' >"$scope_repo/.github/workflows/open.yml"
printf 'name: ci\non:\n  pull_request:\n    branches:\n      - master\n      - develop\njobs: {}\n' >"$scope_repo/.github/workflows/list.yml"
scope() { # <expected-rc> <workflow> [env...]
  local expected="$1" workflow="$2"; shift 2
  rc=0; out="$(cd "$scope_repo" && env PATH="${PATH#"$mock_dir/bin:"}" CLAUDE_ISSUE_CI_WORKFLOW="$workflow" "$@" bash "$ci_workflow" scope)" || rc=$?
  [[ "$rc" == "$expected" ]] || fail "scope $workflow exit $rc, expected $expected: $out"
}
scope 0 release.yml; field '.releaseOnly == true and .push == false and .pullRequestBranches == ["master"]'
scope 7 push.yml; field '.releaseOnly == false and .push == true'
scope 7 open.yml; field '.releaseOnly == false and .pullRequestBranches == []'
scope 7 list.yml; field '.releaseOnly == false and .pullRequestBranches == ["master","develop"]'
scope 7 missing.yml; field '.result == "workflow_missing"'
scope 0 push.yml CLAUDE_ISSUE_INTEGRATION_BRANCH=; field '.releaseOnly == false'
scope 3 '' ; field '.result == "not_configured"'
ok ci_workflow_scope
repo_scope="$(cd "$plugin_root/../.." && env PATH="${PATH#"$mock_dir/bin:"}" CLAUDE_ISSUE_CI_WORKFLOW=ci.yml bash "$ci_workflow" scope)" \
  || fail "the repository ci.yml must be release-only: $repo_scope"
jq -e '.releaseOnly == true' <<<"$repo_scope" >/dev/null || fail "repository ci.yml scope: $repo_scope"
ok repository_ci_release_only

# ci-required.sh release guard: only integration -> release carries gate evidence.
needs='{"contract":{"result":"success"}}'
NEEDS_JSON="$needs" RELEASE_HEAD_REF=develop RELEASE_BASE_REF=master PR_HEAD_REF=develop PR_BASE_REF=master \
  bash "$ci_required" >/dev/null || fail ci_required_release_pass
for refs in 'issue/286-x master' 'develop main' 'issue/286-x develop' ' master'; do
  read -r head_ref base_ref <<<"$refs" || true
  [[ -n "$base_ref" ]] || { base_ref="$head_ref"; head_ref=''; }
  rc=0; out="$(NEEDS_JSON="$needs" RELEASE_HEAD_REF=develop RELEASE_BASE_REF=master PR_HEAD_REF="$head_ref" PR_BASE_REF="$base_ref" bash "$ci_required" 2>&1)" || rc=$?
  [[ "$rc" == 1 ]] && grep -Fq 'ci-required: not a release PR' <<<"$out" || fail "ci-required $refs: $rc $out"
done
NEEDS_JSON="$needs" RELEASE_HEAD_REF= PR_HEAD_REF=issue/286-x PR_BASE_REF=master bash "$ci_required" >/dev/null || fail ci_required_legacy
NEEDS_JSON='{"a":{"result":"failure"}}' RELEASE_HEAD_REF=develop RELEASE_BASE_REF=master PR_HEAD_REF=develop PR_BASE_REF=master \
  bash "$ci_required" >/dev/null 2>&1 && fail ci_required_release_failure
ok ci_required_release_guard

# workflow-summary.sh: NOT_REQUIRED/selective only for the integration target.
summary_repo="$tmp/summary"
mkdir -p "$summary_repo"
real_path="${PATH#"$mock_dir/bin:"}"
PATH="$real_path" git -C "$summary_repo" init -q
summary() { (cd "$summary_repo" && PATH="$real_path" bash "$plugin_root/scripts/workflow-summary.sh" "$@"); }
summary start 286 AUTO >/dev/null
rc=0; summary set 286 fullGate=NOT_REQUIRED >/dev/null || rc=$?
[[ "$rc" == 3 ]] || fail "fullGate=NOT_REQUIRED without branchTarget: $rc"
rc=0; summary set 286 fullGateSource=selective branchTarget=release >/dev/null || rc=$?
[[ "$rc" == 3 ]] || fail "selective with branchTarget=release: $rc"
out="$(summary set 286 verification=PASS fullGate=NOT_REQUIRED fullGateSource=selective branchTarget=integration)" || fail summary_integration
field '.fullGate == "NOT_REQUIRED" and .fullGateSource == "selective" and .branchTarget == "integration"'
summary start 287 AUTO >/dev/null
out="$(summary set 287 verification=PASS fullGate=PASS fullGateHead="$sha" fullGateSource=local)" || fail summary_legacy
jq -e 'has("branchTarget") | not' <<<"$out" >/dev/null || fail "legacy summary must not carry branchTarget: $out"
rc=0; summary set 287 branchTarget=other >/dev/null || rc=$?
[[ "$rc" == 3 ]] || fail "branchTarget=other: $rc"
ok workflow_summary_integration
