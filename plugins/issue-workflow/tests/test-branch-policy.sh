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
  'rev-parse HEAD^{tree}') printf '%s\n' "$MOCK_TREE" ;;
  'rev-parse --verify --quiet HEAD^1') [[ -n "${MOCK_PARENT:-}" ]] && printf '%s\n' "$MOCK_PARENT" ;;
  'branch --show-current') printf '%s\n' "${MOCK_BRANCH:-issue/286-x}" ;;
  'status --porcelain --untracked-files=no') ;;
  'fetch --quiet origin '*) [[ ! -f "$MOCK_DIR/fail-fetch" ]] ;;
  'merge-base --is-ancestor origin/'*) [[ ! -f "$MOCK_DIR/base-drift" ]] ;;
  'diff --check') ;;
  'status --porcelain --untracked-files=all') ;;
  'push -u origin '*) ;;
  *) printf 'unexpected git: %s\n' "$*" >&2; exit 99 ;;
esac
EOF
cat >"$mock_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_DIR/calls"
jq_arg() { while (($#)); do [[ "$1" == --jq ]] && { printf '%s' "$2"; return; }; shift; done; printf '.'; }
case "$1 $2" in
  'pr list') jq -r "$(jq_arg "$@")" "$MOCK_DIR/pr-list.json" 2>/dev/null || jq -rn "[] | $(jq_arg "$@")" ;;
  'pr create') printf '%s\n' https://example/pr/10 ;;
  'issue view') printf '%s\n' 'Branch policy – prepare' ;;
  'pr view')
    if [[ "$*" == *'--jq .number'* ]]; then jq .number "$MOCK_DIR/pr.json"
    elif [[ "$*" == *'--jq {pr:'* ]]; then jq -c "$(jq_arg "$@")" "$MOCK_DIR/pr.json"
    elif [[ -f "$MOCK_DIR/merged" ]]; then jq '. + {state:"MERGED",mergedAt:"2026-01-01T00:00:00Z",mergeCommit:{oid:.headRefOid}}' "$MOCK_DIR/pr.json"
    else cat "$MOCK_DIR/pr.json"; fi ;;
  'pr merge') touch "$MOCK_DIR/merged" ;;
  'repo view')
    if [[ "$*" == *defaultBranchRef* ]]; then cat "$MOCK_DIR/default-branch"; exit 0; fi
    printf '%s\n' '{"mergeCommitAllowed":true,"squashMergeAllowed":false,"rebaseMergeAllowed":false}' ;;
  'api repos/owner/repo/actions/workflows/ci.yml')
    [[ -f "$MOCK_DIR/workflow-state" ]] || exit 1
    cat "$MOCK_DIR/workflow-state" ;;
  *) printf 'unexpected gh: %s\n' "$*" >&2; exit 99 ;;
esac
EOF
chmod +x "$mock_dir/bin/git" "$mock_dir/bin/gh"
real_git="$(command -v git)"
export MOCK_TREE="" MOCK_PARENT=""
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
run 7 verified 286; field '.fullGateBinding == "run_missing"'
ok verified_integration_evidence

# Full gate PASS uses records produced against a real repository. The ignored
# workflow directory keeps the snapshot stable while evidence is written.
bound_repo="$tmp/bound-repo"
mkdir -p "$bound_repo"
mkdir -p "$tmp/bound-bin"
cp "$mock_dir/bin/gh" "$tmp/bound-bin/gh"
bgit() { GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 "$real_git" -C "$bound_repo" \
  -c core.autocrlf=false -c user.name=t -c user.email=t@example.invalid "$@" | tr -d '\r'; }
bpolicy() { PATH="$(dirname "$real_git"):$PATH" GIT_CONFIG_GLOBAL=/dev/null \
  bash "$plugin_root/scripts/full-gate-policy.sh" -C "$bound_repo" "$@"; }
bgit init -q -b issue/286-x
printf '.claude/worktrees/\n' >"$bound_repo/.gitignore"
printf 'base\n' >"$bound_repo/a.txt"
bgit add -A; bgit commit -q -m base
bound_dir="$bound_repo/.claude/worktrees/workflow/issue-286"
mkdir -p "$bound_dir/verification-1.d"
local_pass_report() { # <mutator>: run real decide/run-bound, then mutate evidence
  printf 'BRANCH_TARGET: integration\nFULL_GATE: PASS\nVERIFICATION: PASS\n' >"$bound_dir/verification-1.md"
  bpolicy decide --mode local --target integration --no-selection x --out "$bound_dir/verification-1.d/full-gate.md" >/dev/null
  bpolicy run-bound --out "$bound_dir/verification-1.d/full-gate-run.md" -- true >/dev/null
  [[ "$1" == : ]] || "$1"
}
bound_run() { # <expected-rc> <command...>
  local expected="$1"; shift
  rc=0; out="$(cd "$bound_repo" && env PATH="$tmp/bound-bin:${PATH#"$mock_dir/bin:"}" bash "$script" "$@" 2>"$mock_dir/stderr")" || rc=$?
  [[ "$rc" == "$expected" ]] || fail "bound $* exit $rc, expected $expected: $out $(cat "$mock_dir/stderr") record=$(cat "$bound_dir/verification-1.d/full-gate-run.md") snapshot=$(bpolicy tree)"
}
binding() { field '.result == "not_verified" and .fullGateBinding == "'"$1"'"'; }
local_pass_report :
bound_run 0 verified 286; field '.result == null and .fullGate == "PASS"'
printf 'new\n' >"$bound_repo/new.txt"
local_pass_report :
bgit add -A; bgit commit -q -m prepare
bound_run 0 verified 286
printf 'late\n' >"$bound_repo/late.txt"
bound_run 7 verified 286; binding tree_mismatch
rm -f "$bound_repo/late.txt"
local_pass_report :
printf 'unstaged\n' >>"$bound_repo/a.txt"
bound_run 7 verified 286; binding tree_mismatch
bgit checkout -q -- a.txt
local_pass_report :
printf 'staged\n' >>"$bound_repo/a.txt"; bgit add a.txt
bound_run 7 verified 286; binding tree_mismatch
bgit checkout -q HEAD -- a.txt
local_pass_report :
printf 'untracked\n' >"$bound_repo/untracked.txt"
bound_run 7 verified 286; binding tree_mismatch
rm -f "$bound_repo/untracked.txt"
local_pass_report :
printf 'HEAD: unavailable\n' >>"$bound_dir/verification-1.d/full-gate-run.md"
bound_run 7 verified 286; binding run_malformed
local_pass_report :
sed -i 's/^TREE: .*/TREE: unavailable/' "$bound_dir/verification-1.d/full-gate-run.md"
bound_run 7 verified 286; binding run_unavailable
local_pass_report :
sed -i 's/^TREE: .*/TREE: bad/' "$bound_dir/verification-1.d/full-gate-run.md"
bound_run 7 verified 286; binding run_malformed
local_pass_report :
sed -i 's/^FULL_GATE_RUN_RESULT: PASS/FULL_GATE_RUN_RESULT: DRIFT/' "$bound_dir/verification-1.d/full-gate-run.md"
bound_run 7 verified 286; binding run_not_pass
local_pass_report :
sed -i 's/^TREE_AFTER: .*/TREE_AFTER: 1111111111111111111111111111111111111111/' "$bound_dir/verification-1.d/full-gate-run.md"
bound_run 7 verified 286; binding run_drift
local_pass_report :
sed -i 's/^FULL_GATE_RUN_RESULT: PASS/FULL_GATE_RUN_RESULT: FAIL/' "$bound_dir/verification-1.d/full-gate-run.md"
bound_run 7 verified 286; binding run_not_pass
local_pass_report :
rm -f "$bound_dir/verification-1.d/full-gate-run.md"
bound_run 7 verified 286; binding run_missing
local_pass_report :
CLAUDE_ISSUE_CI_CHECK=changed bound_run 7 verified 286; binding config_drift
local_pass_report :
sed -i 's/^FULL_GATE_DECISION: local_required/FULL_GATE_DECISION: selective_only/' "$bound_dir/verification-1.d/full-gate.md"
bound_run 7 verified 286; binding decision_mismatch
local_pass_report :
printf 'extra\n' >"$bound_repo/extra.txt"; bgit add -A; bgit commit -q -m extra
bound_run 7 verified 286; binding tree_mismatch
local_pass_report :
bgit commit -q --allow-empty -m first
bgit commit -q --allow-empty -m second
bound_run 7 verified 286; binding parent_mismatch
bgit checkout -q issue/286-x
local_pass_report :
foreign="$(bgit commit-tree "$(bgit rev-parse HEAD^{tree})" -p "$(bgit rev-parse HEAD^1)" -m foreign)"
bgit checkout -q --detach "$foreign"
bound_run 7 verified 286; binding parent_mismatch
bgit checkout -q issue/286-x
local_pass_report :
pr_fixture develop issue/286-x "$(bgit rev-parse HEAD)" '.statusCheckRollup = []'
bound_run 0 gate 286 10; field '.ready == true and .fullGateSource == "local"'
printf 'new head\n' >"$bound_repo/next.txt"; bgit add -A; bgit commit -q -m next
pr_fixture develop issue/286-x "$(bgit rev-parse HEAD)" '.statusCheckRollup = []'
bound_run 7 gate 286 10; field '.cause == "integration_evidence_missing" and .fullGateBinding == "tree_mismatch"'
local_pass_report :
bound_run 0 gate 286 10; field '.ready == true and .fullGateSource == "local"'
printf 'stray\n' >"$bound_repo/stray.txt"
CLAUDE_ISSUE_VERIFY_CMD=true bound_run 7 local-gate 286 10 "$(bgit rev-parse HEAD)"; field '.result == "dirty_worktree"'
rm -f "$bound_repo/stray.txt"
CLAUDE_ISSUE_VERIFY_CMD='touch generated.txt' bound_run 7 local-gate 286 10 "$(bgit rev-parse HEAD)"; field '.result == "tree_changed"'
[[ ! -f "$bound_dir/full-gate-$(bgit rev-parse HEAD).json" ]] || fail 'tree_changed wrote evidence'
rm -f "$bound_repo/generated.txt"
CLAUDE_ISSUE_VERIFY_CMD=true bound_run 0 local-gate 286 10 "$(bgit rev-parse HEAD)"
field '.result == "PASS" and .tree == .treeAfter and .configFingerprint == .configFingerprintAfter'
ok verified_full_gate_bound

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

# Tree binding (#322): selective evidence recorded on base B with TREE T (index
# + worktree incl. untracked files) also holds for the commit prepare makes on
# it (tree T, first parent B). Real fixture repo + real full-gate-policy decide;
# the mock git only replays the values read from that repo.
tree_repo="$tmp/tree-repo"
rgit() { GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 "$real_git" -C "$tree_repo" \
  -c core.autocrlf=false -c user.name=t -c user.email=t@example.invalid "$@" | tr -d '\r'; }
mkdir -p "$tree_repo"
rgit init -q
rgit config core.autocrlf false
printf 'base\n' >"$tree_repo/a.txt"
rgit add -A; rgit commit -q -m base
tree_base="$(rgit rev-parse HEAD)"
printf 'changed\n' >"$tree_repo/a.txt"; printf 'new\n' >"$tree_repo/untracked.txt"
decide_out="$(PATH="$(dirname "$real_git"):$PATH" GIT_CONFIG_GLOBAL=/dev/null bash "$plugin_root/scripts/full-gate-policy.sh" \
  -C "$tree_repo" decide --mode local --no-selection unavailable --target integration | tr -d '\r')" || fail tree_decide
ev_head="$(sed -nE 's/^HEAD: ([0-9a-f]{40})$/\1/p' <<<"$decide_out")"
ev_tree="$(sed -nE 's/^TREE: ([0-9a-f]{40})$/\1/p' <<<"$decide_out")"
[[ "$ev_head" == "$tree_base" && -n "$ev_tree" ]] || fail "decide HEAD/TREE: $decide_out"
rgit diff --cached --quiet || fail "decide changed the index"
tree_report() { # <head> <tree|-> [extra raw TREE line]
  printf 'BRANCH_TARGET: integration\nFULL_GATE: NOT_REQUIRED\nVERIFICATION: PASS\n' >"$report_dir/verification-1.md"
  { printf 'FULL_GATE_POLICY: 1\nHEAD: %s\n' "$1"
    [[ "$2" == - ]] || printf 'TREE: %s\n' "$2"
    [[ -z "${3:-}" ]] || printf 'TREE: %s\n' "$3"
    printf 'BRANCH_TARGET: integration\nFULL_GATE_DECISION: selective_only\n'; } >"$report_dir/verification-1.d/full-gate.md"
}
rgit add -A; rgit commit -q -m prepare
tree_c="$(rgit rev-parse HEAD)"
[[ "$(rgit rev-parse 'HEAD^{tree}')" == "$ev_tree" ]] || fail "prepare commit tree differs from TREE"
tree_bind() { # <commit>: replay HEAD/tree/first parent of <commit> from the real repo
  MOCK_HEAD="$1"; MOCK_TREE="$(rgit rev-parse "$1^{tree}")"
  MOCK_PARENT="$(rgit rev-parse --verify --quiet "$1^1" || true)"
}
# AC-2: commit C (tree T, parent B) is verified.
tree_report "$ev_head" "$ev_tree"; tree_bind "$tree_c"
run 0 verified 286; field '.fullGate == "NOT_REQUIRED" and .branchTarget == "integration" and .result == null'; no_gh
# AC-3: extra change after the verification -> C2 tree != T.
printf 'late\n' >"$tree_repo/late.txt"; rgit add -A; rgit commit -q --amend -m prepare-late
tree_c2="$(rgit rev-parse HEAD)"; tree_bind "$tree_c2"
[[ "$MOCK_TREE" != "$ev_tree" && "$MOCK_PARENT" == "$tree_base" ]] || fail tree_c2_fixture
run 7 verified 286; field '.result == "not_verified"'
# AC-4: same tree T on another parent B2 (rebase).
rgit checkout -q --detach "$tree_base"; printf 'b2\n' >"$tree_repo/b2.txt"; rgit add -A; rgit commit -q -m base2
tree_b2="$(rgit rev-parse HEAD)"
tree_c3="$(rgit commit-tree "$ev_tree" -p "$tree_b2" -m rebased)"; tree_bind "$tree_c3"
[[ "$MOCK_TREE" == "$ev_tree" && "$MOCK_PARENT" == "$tree_b2" ]] || fail tree_c3_fixture
run 7 verified 286; field '.result == "not_verified"'
# AC-5: on C, a missing / doubled / unavailable / malformed TREE: fails closed.
tree_bind "$tree_c"
tree_report "$ev_head" -; run 7 verified 286; field '.result == "not_verified"'
tree_report "$ev_head" "$ev_tree" "$ev_tree"; run 7 verified 286; field '.result == "not_verified"'
tree_report "$ev_head" "$ev_tree" "$old"; run 7 verified 286; field '.result == "not_verified"'
tree_report "$ev_head" unavailable; run 7 verified 286; field '.result == "not_verified"'
tree_report "$ev_head" "${ev_tree:0:39}"; run 7 verified 286; field '.result == "not_verified"'
tree_report "$ev_head" "${ev_tree}0"; run 7 verified 286; field '.result == "not_verified"'
# Root commit (no first parent) never matches.
MOCK_PARENT=""; tree_report "$ev_head" "$ev_tree"; run 7 verified 286; field '.result == "not_verified"'
ok verified_tree_binding
# gate inherits it: C passes, C2 is integration_evidence_missing.
tree_bind "$tree_c"; tree_report "$ev_head" "$ev_tree"
pr_fixture develop issue/286-x "$tree_c" '.statusCheckRollup = []'
run 0 gate 286 10; field '.ready == true and .fullGateSource == "selective" and .cause != "integration_evidence_missing"'
tree_bind "$tree_c2"; pr_fixture develop issue/286-x "$tree_c2" '.statusCheckRollup = []'
run 7 gate 286 10; field '.cause == "integration_evidence_missing"'
ok gate_tree_binding
MOCK_HEAD="$sha" MOCK_TREE="" MOCK_PARENT=""
integration_report "$sha"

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

# prepare (#284): new issue PRs target the integration branch whatever the
# repository default branch is; an open PR on a foreign base is never reused
# or retargeted under the policy (wrong_base, exit 7). Legacy reuse unchanged.
created() { grep -E '^pr create ' "$mock_dir/calls" || true; }
no_retarget() { ! grep -Eq '^pr (create|edit) ' "$mock_dir/calls" || fail "prepare must not create or retarget: $(cat "$mock_dir/calls")"; }
no_default_lookup() { ! grep -Fq defaultBranchRef "$mock_dir/calls" || fail "prepare must not read defaultBranchRef under the policy"; }
pr_fixture develop issue/286-x "$sha"
rm -f "$mock_dir/pr-list.json"
for default in master develop; do
  printf '%s\n' "$default" >"$mock_dir/default-branch"
  run 0 prepare 286; field '.pr == 10 and .commit == "'"$sha"'" and .commitCreated == false'
  [[ "$(created)" == *'--base develop '* ]] || fail "prepare with default $default must create the PR on develop: $(created)"
  no_default_lookup
done
ok prepare_new_pr_integration_base
printf '%s\n' master >"$mock_dir/default-branch"
printf '%s\n' '[{"number":10,"baseRefName":"develop"}]' >"$mock_dir/pr-list.json"
run 0 prepare 286; field '.pr == 10 and .base == "develop"'; no_retarget; no_default_lookup
ok prepare_reuses_integration_pr
for foreign in master main; do
  printf '%s\n' '[{"number":10,"baseRefName":"'"$foreign"'"}]' >"$mock_dir/pr-list.json"
  run 7 prepare 286
  field '.result == "wrong_base" and .branchTarget == "wrong_base" and .pr == 10 and .base == "'"$foreign"'" and .expectedBase == "develop"'
  no_retarget
done
ok prepare_wrong_base
printf '%s\n' '[{"number":10,"baseRefName":"master"}]' >"$mock_dir/pr-list.json"
pr_fixture master issue/286-x "$sha"
CLAUDE_ISSUE_INTEGRATION_BRANCH= CLAUDE_ISSUE_RELEASE_BRANCH= run 0 prepare 286
field '.pr == 10 and .base == "master"'; no_retarget
grep -Fq defaultBranchRef "$mock_dir/calls" || fail "legacy prepare reads the default branch"
ok prepare_legacy_reuse
rm -f "$mock_dir/pr-list.json"
CLAUDE_ISSUE_BASE_BRANCH=master run 2 prepare 286
grep -Fq base_conflict "$mock_dir/stderr" || fail prepare_base_conflict_message
! grep -Eq '^pr ' "$mock_dir/calls" 2>/dev/null || fail "base_conflict must stop before any PR action"
ok prepare_base_conflict

# release_branch_name (#284) never infers the release branch from the default
# branch: no gh call at all, empty when unset.
release_name="$(cd "$mock_dir" && rm -f calls && env -u CLAUDE_ISSUE_RELEASE_BRANCH bash -c '. "$1"; release_branch_name' _ "$plugin_root/scripts/config.sh")"
[[ -z "$release_name" ]] || fail "release_branch_name must be empty when unset, got '$release_name'"
no_gh
release_name="$(cd "$mock_dir" && CLAUDE_ISSUE_RELEASE_BRANCH=master bash -c '. "$1"; release_branch_name' _ "$plugin_root/scripts/config.sh")"
[[ "$release_name" == master ]] || fail "release_branch_name must print CLAUDE_ISSUE_RELEASE_BRANCH, got '$release_name'"
no_gh
ok release_branch_name_no_default_branch

# README (#284): release branch requirement, default-branch migration
# checklist with rollback, and an audit naming every defaultBranchRef script.
readme="$plugin_root/README.md"
for literal in '#### Default branch migration to develop' 'gh repo edit --default-branch develop' \
  'gh repo edit --default-branch master' 'git remote set-head origin --auto' 'gh pr edit' \
  'CLAUDE_ISSUE_RELEASE_BRANCH=master' '#### Branch reference audit'; do
  grep -Fq -- "$literal" "$readme" || fail "README lacks: $literal"
done
audit="$(awk '/^#### Branch reference audit/{on=1; next} on && /^#{2,4} /{exit} on' "$readme")"
[[ -n "$audit" ]] || fail "README branch reference audit section is empty"
while IFS= read -r user; do
  [[ -n "$user" ]] || continue
  user="plugins/issue-workflow/${user#"$plugin_root/"}"
  grep -Fq "$user" <<<"$audit" || fail "branch reference audit misses $user"
done < <(grep -rl defaultBranchRef "$plugin_root/scripts")
ok readme_branch_migration_and_audit

# ci_not_required (#319): A2b, the AUTO contract, branch-policy.md and the
# ci-recovery.sh usage name the event; the old "feed no CI event" rule is gone.
ci_not_required_docs() {
  local completion="$1" a2b
  a2b="$(awk '/^## A2b/{on=1; next} on && /^## /{exit} on' "$completion")"
  grep -Fq -- 'ci_not_required --head' <<<"$a2b" || return 1
  ! grep -Fq -- 'feed no CI event' "$completion" || return 1
  grep -Fq -- '`ci_not_required --head H`' "$plugin_root/auto-contract.md" || return 1
  grep -Fq -- 'ci_not_required' "$plugin_root/skills/develop-issue/references/branch-policy.md" || return 1
  grep -E '^usage\(\)' "$plugin_root/scripts/ci-recovery.sh" | grep -F -- 'ci_not_required' >/dev/null || return 1
}
ci_not_required_docs "$plugin_root/auto-completion.md" || fail "ci_not_required docs are inconsistent"
mutated="$tmp/auto-completion-old-phrase.md"
cp "$plugin_root/auto-completion.md" "$mutated"
printf '\n%s\n' '- A2: feed no CI event and go straight to `gate`.' >>"$mutated"
if ci_not_required_docs "$mutated"; then fail "ci_not_required docs check accepted the old phrase"; fi
ok ci_not_required_docs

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

# Release parity (#287): under AUTO and APPROVE alike an issue run never merges
# the release PR (even with a green check), and release-gate refuses a missing,
# failed, stale or drifted gate and CI offline although local PASS evidence exists.
export CLAUDE_ISSUE_RELEASE_CI_CHECK=required CLAUDE_ISSUE_CI_WORKFLOW=ci.yml
printf 'active\n' >"$mock_dir/workflow-state"
[[ -f "$report_dir/full-gate-$sha.json" ]] || fail "release parity needs local PASS evidence"
for mode in AUTO APPROVE; do
  rm -f "$mock_dir/merged"
  release
  CLAUDE_ISSUE_RUN_MODE="$mode" run 7 merge 286 10; field '.result == "wrong_base" and .branchTarget == "release"'
  [[ ! -f "$mock_dir/merged" ]] || fail "$mode: an issue run merged the release PR"
  release '.statusCheckRollup = []'
  CLAUDE_ISSUE_RUN_MODE="$mode" run 7 release-gate 10; field '.result == "full_gate_missing"'
  release '.statusCheckRollup = [{name:"required",status:"COMPLETED",conclusion:"FAILURE"}]'
  CLAUDE_ISSUE_RUN_MODE="$mode" run 7 release-gate 10; field '.result == "ci_failure"'
  release
  CLAUDE_ISSUE_RUN_MODE="$mode" run 7 release-gate 10 "$old"; field '.result == "head_mismatch"'
  release '.mergeStateStatus = "BEHIND"'
  CLAUDE_ISSUE_RUN_MODE="$mode" run 7 release-gate 10; field '.result == "base_drift"'
  release
  printf 'disabled_manually\n' >"$mock_dir/workflow-state"
  CLAUDE_ISSUE_RUN_MODE="$mode" run 5 release-gate 10; field '.result == "ci_unavailable"'
  printf 'active\n' >"$mock_dir/workflow-state"
  [[ ! -f "$mock_dir/merged" ]] || fail "$mode: release-gate merged"
done
release
release_auto="$(cd "$mock_dir" && CLAUDE_ISSUE_RUN_MODE=AUTO bash "$script" release-gate 10)"
release_approve="$(cd "$mock_dir" && CLAUDE_ISSUE_RUN_MODE=APPROVE bash "$script" release-gate 10)"
[[ -n "$release_auto" && "$release_auto" == "$release_approve" ]] || fail "release AUTO/APPROVE parity: $release_auto vs $release_approve"
jq -e '.ready == true' <<<"$release_auto" >/dev/null || fail "green release-gate not ready: $release_auto"
unset CLAUDE_ISSUE_RELEASE_CI_CHECK CLAUDE_ISSUE_CI_WORKFLOW
ok release_auto_approve_parity

# ci-workflow.sh scope against fixture workflow files (real git, no gh).
scope_repo="$tmp/scope"
mkdir -p "$scope_repo/.github/workflows"
PATH="${PATH#"$mock_dir/bin:"}" git -C "$scope_repo" init -q
# release.yml: guarded release-only workflow (#285); unguarded.yml: same
# triggers without the release-guard job; ungated.yml: guard present but one
# test job lacks the gate; notypes.yml: guarded but no ready_for_review type.
guard_jobs="  release-guard:\n    runs-on: x\n  a:\n    needs: release-guard\n    if: needs.release-guard.outputs.release == 'true'\n    runs-on: x\n  required:\n    name: required\n    needs: [release-guard, a]\n    runs-on: x\n"
printf "name: ci\non:\n  pull_request:\n    branches: [master]\n    types: [opened, reopened, synchronize, ready_for_review]\njobs:\n$guard_jobs" >"$scope_repo/.github/workflows/release.yml"
printf 'name: ci\non:\n  pull_request:\n    branches: [master]\n    types: [opened, reopened, synchronize, ready_for_review]\njobs:\n  a:\n    runs-on: x\n' >"$scope_repo/.github/workflows/unguarded.yml"
printf "name: ci\non:\n  pull_request:\n    branches: [master]\n    types: [opened, reopened, synchronize, ready_for_review]\njobs:\n${guard_jobs}  b:\n    runs-on: x\n" >"$scope_repo/.github/workflows/ungated.yml"
printf "name: ci\non:\n  pull_request:\n    branches: [master]\njobs:\n$guard_jobs" >"$scope_repo/.github/workflows/notypes.yml"
printf 'name: ci\non:\n  push:\n    branches: [master]\n  pull_request:\n    branches: [master]\njobs: {}\n' >"$scope_repo/.github/workflows/push.yml"
printf 'name: ci\non:\n  pull_request:\njobs: {}\n' >"$scope_repo/.github/workflows/open.yml"
printf 'name: ci\non:\n  pull_request:\n    branches:\n      - master\n      - develop\njobs: {}\n' >"$scope_repo/.github/workflows/list.yml"
scope() { # <expected-rc> <workflow> [env...]
  local expected="$1" workflow="$2"; shift 2
  rc=0; out="$(cd "$scope_repo" && env PATH="${PATH#"$mock_dir/bin:"}" CLAUDE_ISSUE_CI_WORKFLOW="$workflow" "$@" bash "$ci_workflow" scope)" || rc=$?
  [[ "$rc" == "$expected" ]] || fail "scope $workflow exit $rc, expected $expected: $out"
}
scope 0 release.yml; field '.releaseOnly == true and .push == false and .pullRequestBranches == ["master"]'
field '.releaseGuard == true and (.pullRequestTypes | index("ready_for_review")) != null'
scope 7 unguarded.yml; field '.releaseGuard == false and .releaseOnly == false and .pullRequestBranches == ["master"]'
scope 7 ungated.yml; field '.releaseGuard == false and .releaseOnly == false'
scope 7 notypes.yml; field '.releaseGuard == true and .pullRequestTypes == [] and .releaseOnly == false'
scope 0 unguarded.yml CLAUDE_ISSUE_INTEGRATION_BRANCH= CLAUDE_ISSUE_RELEASE_BRANCH=; field '.releaseGuard == false'
scope 7 push.yml; field '.releaseOnly == false and .push == true'
scope 7 open.yml; field '.releaseOnly == false and .pullRequestBranches == []'
scope 7 list.yml; field '.releaseOnly == false and .pullRequestBranches == ["master","develop"]'
scope 7 missing.yml; field '.result == "workflow_missing"'
scope 0 push.yml CLAUDE_ISSUE_INTEGRATION_BRANCH=; field '.releaseOnly == false'
scope 3 '' ; field '.result == "not_configured"'
ok ci_workflow_scope
repo_scope="$(cd "$plugin_root/../.." && env PATH="${PATH#"$mock_dir/bin:"}" CLAUDE_ISSUE_CI_WORKFLOW=ci.yml bash "$ci_workflow" scope)" \
  || fail "the repository ci.yml must be release-only: $repo_scope"
jq -e '.releaseOnly == true and .releaseGuard == true and .push == false and .pullRequestBranches == ["master"]
  and (.pullRequestTypes | index("ready_for_review")) != null' <<<"$repo_scope" >/dev/null || fail "repository ci.yml scope: $repo_scope"
ok repository_ci_release_only

# ci-required.sh release guard: only integration -> release carries gate evidence.
needs='{"contract":{"result":"success"}}'
export PR_HEAD_REPO=owner/repo REPOSITORY=owner/repo
NEEDS_JSON="$needs" RELEASE_HEAD_REF=develop RELEASE_BASE_REF=master PR_HEAD_REF=develop PR_BASE_REF=master \
  bash "$ci_required" >/dev/null || fail ci_required_release_pass
# Fork check (#285): a fork branch named like the integration branch carries no evidence.
for head_repo in fork/repo ''; do
  rc=0; out="$(NEEDS_JSON="$needs" RELEASE_HEAD_REF=develop RELEASE_BASE_REF=master PR_HEAD_REF=develop PR_BASE_REF=master \
    PR_HEAD_REPO="$head_repo" bash "$ci_required" 2>&1)" || rc=$?
  [[ "$rc" == 1 ]] && grep -Fq "ci-required: release PR head is not from this repository ($head_repo); no gate evidence" <<<"$out" \
    || fail "ci-required fork head '$head_repo': $rc $out"
done
for result in skipped failure cancelled; do
  NEEDS_JSON='{"contract":{"result":"success"},"herdr":{"result":"'"$result"'"}}' RELEASE_HEAD_REF=develop RELEASE_BASE_REF=master \
    PR_HEAD_REF=develop PR_BASE_REF=master bash "$ci_required" >/dev/null 2>&1 && fail "ci-required must fail on a $result job"
done
NEEDS_JSON='{}' RELEASE_HEAD_REF=develop RELEASE_BASE_REF=master PR_HEAD_REF=develop PR_BASE_REF=master \
  bash "$ci_required" >/dev/null 2>&1 && fail "ci-required must fail without upstream jobs"
for refs in 'issue/286-x master' 'develop main' 'issue/286-x develop' ' master'; do
  read -r head_ref base_ref <<<"$refs" || true
  [[ -n "$base_ref" ]] || { base_ref="$head_ref"; head_ref=''; }
  rc=0; out="$(NEEDS_JSON="$needs" RELEASE_HEAD_REF=develop RELEASE_BASE_REF=master PR_HEAD_REF="$head_ref" PR_BASE_REF="$base_ref" bash "$ci_required" 2>&1)" || rc=$?
  [[ "$rc" == 1 ]] && grep -Fq 'ci-required: not a release PR' <<<"$out" || fail "ci-required $refs: $rc $out"
done
NEEDS_JSON="$needs" RELEASE_HEAD_REF= PR_HEAD_REF=issue/286-x PR_BASE_REF=master bash "$ci_required" >/dev/null || fail ci_required_legacy
NEEDS_JSON='{"a":{"result":"failure"}}' RELEASE_HEAD_REF=develop RELEASE_BASE_REF=master PR_HEAD_REF=develop PR_BASE_REF=master \
  bash "$ci_required" >/dev/null 2>&1 && fail ci_required_release_failure
unset PR_HEAD_REPO REPOSITORY
ok ci_required_release_guard

# ci-release-guard.sh (#285): only the same-repo, non-draft release PR
# develop -> master (or a dispatch on master) starts the test jobs.
ci_guard="$plugin_root/../../.github/scripts/ci-release-guard.sh"
guard() { # <expected release> <expected reason> [env...]
  local release="$1" reason="$2"; shift 2
  : >"$tmp/guard-output"
  rc=0; out="$(env -i PATH="$PATH" GITHUB_OUTPUT="$tmp/guard-output" RELEASE_HEAD_REF=develop RELEASE_BASE_REF=master \
    REPOSITORY=owner/repo "$@" bash "$ci_guard" 2>&1)" || rc=$?
  [[ "$rc" == 0 && "$out" == "release=$release"$'\n'"reason=$reason" ]] || fail "guard $* -> rc $rc: $out (expected $release/$reason)"
  [[ "$(tr -d '\r' <"$tmp/guard-output")" == "release=$release" ]] || fail "guard GITHUB_OUTPUT $*: $(cat "$tmp/guard-output")"
}
pr_env=(EVENT_NAME=pull_request PR_HEAD_REPO=owner/repo PR_DRAFT=false)
for action in opened reopened synchronize ready_for_review; do
  guard true release_pr "${pr_env[@]}" PR_ACTION="$action" PR_HEAD_REF=develop PR_BASE_REF=master
done
guard true release_dispatch EVENT_NAME=workflow_dispatch REF_NAME=master
guard true legacy_pr RELEASE_HEAD_REF= EVENT_NAME=pull_request PR_ACTION=opened PR_HEAD_REF=issue/x PR_BASE_REF=master
guard true legacy_dispatch RELEASE_HEAD_REF= EVENT_NAME=workflow_dispatch REF_NAME=develop
guard false not_release_pr RELEASE_HEAD_REF= EVENT_NAME=pull_request PR_ACTION=opened PR_HEAD_REF=issue/x PR_BASE_REF=develop
guard false not_release_pr "${pr_env[@]}" PR_ACTION=opened PR_HEAD_REF=issue/x PR_BASE_REF=master
guard false not_release_pr "${pr_env[@]}" PR_ACTION=opened PR_HEAD_REF=issue/x PR_BASE_REF=develop
guard false not_release_pr "${pr_env[@]}" PR_ACTION=opened PR_HEAD_REF=develop PR_BASE_REF=main
guard false foreign_head_repo EVENT_NAME=pull_request PR_HEAD_REPO=fork/repo PR_DRAFT=false PR_ACTION=opened PR_HEAD_REF=develop PR_BASE_REF=master
guard false foreign_head_repo EVENT_NAME=pull_request PR_DRAFT=false PR_ACTION=opened PR_HEAD_REF=develop PR_BASE_REF=master
guard false draft EVENT_NAME=pull_request PR_HEAD_REPO=owner/repo PR_DRAFT=true PR_ACTION=opened PR_HEAD_REF=develop PR_BASE_REF=master
for action in closed edited labeled; do
  guard false event_action "${pr_env[@]}" PR_ACTION="$action" PR_HEAD_REF=develop PR_BASE_REF=master
done
guard false dispatch_ref EVENT_NAME=workflow_dispatch REF_NAME=develop
guard false event_unsupported EVENT_NAME=push REF_NAME=develop
guard false event_unsupported EVENT_NAME=push REF_NAME=master
guard false event_unsupported RELEASE_HEAD_REF= EVENT_NAME=push REF_NAME=master
for missing in EVENT_NAME RELEASE_BASE_REF; do
  rc=0; env -i PATH="$PATH" EVENT_NAME=pull_request RELEASE_BASE_REF=master "$missing=" bash "$ci_guard" >/dev/null 2>&1 || rc=$?
  [[ "$rc" == 2 ]] || fail "guard without $missing: exit $rc, expected 2"
done
rc=0; out="$(env -i PATH="$PATH" EVENT_NAME=workflow_dispatch REF_NAME=master RELEASE_HEAD_REF=develop RELEASE_BASE_REF=master bash "$ci_guard")" || rc=$?
[[ "$rc" == 0 && "$out" == *release=true* ]] || fail "guard without GITHUB_OUTPUT: $rc $out"
ok ci_release_guard_matrix

# ci.yml literals (#285): no push trigger, the guard job runs the guard script
# and the aggregate job is named exactly like the release check in tests.
ci_yml="$plugin_root/../../.github/workflows/ci.yml"
grep -Eq '^[[:space:]]+push:' "$ci_yml" && fail "ci.yml must not trigger on push"
grep -Fq 'bash .github/scripts/ci-release-guard.sh' "$ci_yml" || fail "ci.yml must run ci-release-guard.sh"
release_check=required
grep -Eq "^    name: $release_check\$" "$ci_yml" || fail "ci.yml aggregate job must be named $release_check"
ok ci_yml_literals

# Rulesets (#285): versioned master/develop rulesets match the CI check name.
rulesets_dir="$plugin_root/../../.github/rulesets"
rulesets_sh="$plugin_root/../../.github/scripts/rulesets.sh"
master_rs="$rulesets_dir/master.json"
develop_rs="$rulesets_dir/develop.json"
jq -e --arg c "$release_check" '[.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context] == [$c]' \
  "$master_rs" >/dev/null || fail "master ruleset context must be $release_check"
jq -e '.rules[] | select(.type == "required_status_checks") | .parameters.strict_required_status_checks_policy == true
  and (.parameters.required_status_checks[0].integration_id == 15368)' "$master_rs" >/dev/null || fail "master ruleset must be strict, GitHub Actions"
jq -e '([.rules[].type] | contains(["deletion","non_fast_forward","pull_request"])) and .bypass_actors == []
  and .enforcement == "active" and .conditions.ref_name.include == ["refs/heads/master"]' "$master_rs" >/dev/null || fail "master ruleset rules"
jq -e '([.rules[].type] | index("required_status_checks")) == null and .bypass_actors == []
  and .conditions.ref_name.include == ["refs/heads/develop"]' "$develop_rs" >/dev/null || fail "develop ruleset must have no required check"
settings_check="$(jq -r '.env.CLAUDE_ISSUE_CI_CHECK // empty' "$plugin_root/../../.claude/settings.json" | tr -d '\r')"
[[ "$settings_check" == "$release_check" ]] || fail "CLAUDE_ISSUE_CI_CHECK '$settings_check' != $release_check"
ok rulesets_versioned

# rulesets.sh check with fake gh (GET only): ok, missing, drift, 403/404, other failure.
rs_bin="$tmp/rulesets-bin"
mkdir -p "$rs_bin"
cat >"$rs_bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$RS_DIR/calls"
[[ "$1" == api && "$#" == 2 ]] || { echo "unexpected gh: $*" >&2; exit 99; }
if [[ -f "$RS_DIR/error" ]]; then cat "$RS_DIR/error" >&2; exit 1; fi
case "$2" in
  repos/owner/repo/rulesets) cat "$RS_DIR/list.json" ;;
  repos/owner/repo/rulesets/*) cat "$RS_DIR/ruleset-${2##*/}.json" ;;
  *) echo "unexpected gh: $*" >&2; exit 99 ;;
esac
EOF
chmod +x "$rs_bin/gh"
rs_dir="$tmp/rulesets-state"
mkdir -p "$rs_dir"
rs_live() { # [jq update for the master ruleset]: live state = versioned files with ids
  jq -c '. + {id: 1}' "$master_rs" | jq -c "${1:-.}" >"$rs_dir/ruleset-1.json"
  jq -c '. + {id: 2}' "$develop_rs" >"$rs_dir/ruleset-2.json"
  printf '[{"id":1,"target":"branch"},{"id":2,"target":"branch"}]\n' >"$rs_dir/list.json"
  rm -f "$rs_dir/error" "$rs_dir/calls"
}
rs_check() { # <expected-rc>; output in $out
  rc=0; out="$(env PATH="$rs_bin:${PATH#"$mock_dir/bin:"}" RS_DIR="$rs_dir" bash "$rulesets_sh" check --repo owner/repo 2>"$rs_dir/stderr")" || rc=$?
  [[ "$rc" == "$1" ]] || fail "rulesets.sh check exit $rc, expected $1: $out $(cat "$rs_dir/stderr")"
  [[ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" == 1 ]] || fail "rulesets.sh check must print one JSON line: $out"
}
rs_live; rs_check 0; field '.result == "ok" and .missing == [] and .drift == []'
grep -qv '^api repos/owner/repo/rulesets' "$rs_dir/calls" && fail "rulesets.sh check must only GET rulesets: $(cat "$rs_dir/calls")"
rs_live; printf '[{"id":2,"target":"branch"}]\n' >"$rs_dir/list.json"
rs_check 7; field '.result == "ruleset_missing" and .missing == ["master"]'
rs_live '(.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks) = [{context:"contract",integration_id:15368}]'
rs_check 7; field '.result == "ruleset_drift" and (.drift[0] | contains("required checks"))'
rs_live '(.rules[] | select(.type == "required_status_checks") | .parameters.strict_required_status_checks_policy) = false'
rs_check 7; field '.result == "ruleset_drift" and (.drift[0] | contains("strict"))'
rs_live '.bypass_actors = [{actor_id:1,actor_type:"RepositoryRole",bypass_mode:"always"}]'
rs_check 7; field '.result == "ruleset_drift" and (.drift[0] | contains("bypass"))'
rs_live '.enforcement = "disabled"'
rs_check 7; field '.result == "ruleset_drift" and (.drift[0] | contains("not active"))'
rs_live '.rules |= map(select(.type != "non_fast_forward"))'
rs_check 7; field '.result == "ruleset_drift" and (.drift[0] | contains("non_fast_forward"))'
for status in 403 404; do
  rs_live; printf 'gh: Forbidden (HTTP %s)\n' "$status" >"$rs_dir/error"
  rs_check 5; field '.result == "plan_unsupported" and .missing == [] and .drift == []'
done
rs_live; printf 'gh: connection refused\n' >"$rs_dir/error"
rc=0; env PATH="$rs_bin:${PATH#"$mock_dir/bin:"}" RS_DIR="$rs_dir" bash "$rulesets_sh" check --repo owner/repo >/dev/null 2>&1 || rc=$?
[[ "$rc" == 6 ]] || fail "rulesets.sh check on a gh failure: exit $rc, expected 6"
rc=0; bash "$rulesets_sh" bogus >/dev/null 2>&1 || rc=$?
[[ "$rc" == 2 ]] || fail "rulesets.sh usage error: exit $rc, expected 2"
out="$(bash "$rulesets_sh" render --repo owner/repo)"
grep -Fxq 'gh api --method POST repos/owner/repo/rulesets --input .github/rulesets/master.json' <<<"$out" || fail "rulesets.sh render: $out"
ok rulesets_check

# workflow-summary.sh: NOT_REQUIRED/selective only for the integration target.
summary_repo="$tmp/summary"
mkdir -p "$summary_repo"
real_path="${PATH#"$mock_dir/bin:"}"
PATH="$real_path" git -C "$summary_repo" init -q
summary() { (cd "$summary_repo" && PATH="$real_path" bash "$plugin_root/scripts/workflow-summary.sh" "$@"); }
summary start 286 AUTO >/dev/null
rc=0; out="$(summary set 286 fullGate=NOT_REQUIRED)" || rc=$?
[[ "$rc" == 3 ]] || fail "fullGate=NOT_REQUIRED without branchTarget: $rc"
field '.rule == "selective_requires_integration"'
rc=0; out="$(summary set 286 fullGateSource=selective branchTarget=release)" || rc=$?
[[ "$rc" == 3 ]] || fail "selective with branchTarget=release: $rc"
field '.rule == "selective_requires_integration"'
out="$(summary set 286 verification=PASS fullGate=NOT_REQUIRED fullGateSource=selective branchTarget=integration)" || fail summary_integration
field '.fullGate == "NOT_REQUIRED" and .fullGateSource == "selective" and .branchTarget == "integration"'
summary start 287 AUTO >/dev/null
out="$(summary set 287 verification=PASS fullGate=PASS fullGateHead="$sha" fullGateSource=local)" || fail summary_legacy
jq -e 'has("branchTarget") | not' <<<"$out" >/dev/null || fail "legacy summary must not carry branchTarget: $out"
rc=0; summary set 287 branchTarget=other >/dev/null || rc=$?
[[ "$rc" == 3 ]] || fail "branchTarget=other: $rc"
ok workflow_summary_integration

# summary_set_docs (#320): every verify-time set call that branch-policy.md
# (Verify:) and verify.md prescribe runs on a fresh summary; the integration
# FULL_GATE: PASS verdict has exactly one call without fullGate/fullGateHead.
summary_set_docs() { # <branch-policy.md> <verify.md>
  local policy="$1" verify="$2" calls policy_calls bare call n=3200
  policy_calls="$(grep -E '^Verify:' "$policy" | grep -oE 'workflow-summary\.sh" set <number> [^`]*')" || return 1
  bare="$(grep -v 'fullGate=' <<<"$policy_calls" || true)"
  [[ -n "$bare" && "$(wc -l <<<"$bare")" -eq 1 ]] || return 1
  grep -Fq 'verification=PASS branchTarget=integration' <<<"$bare" || return 1
  ! grep -Fq fullGateHead <<<"$bare" || return 1
  calls="$policy_calls"$'\n'"$(grep -oE 'workflow-summary\.sh" set <number> verification=PASS([^`]*)?`' "$verify" | grep -E 'verification=PASS`$' | tr -d '`')" || return 1
  [[ "$(grep -c 'verification=PASS' <<<"$calls")" -ge 3 ]] || return 1
  while IFS= read -r call; do
    [[ -n "$call" ]] || continue
    n=$((n + 1))
    summary start "$n" AUTO >/dev/null || return 1
    read -ra args <<<"${call#*\" set <number> }"
    out="$(summary set "$n" "${args[@]}")" || return 1
    jq -e '.verification == "PASS"' <<<"$out" >/dev/null || return 1
  done <<<"$calls"
}
policy_doc="$plugin_root/skills/develop-issue/references/branch-policy.md"
verify_doc="$plugin_root/skills/develop-issue/references/verify.md"
summary_set_docs "$policy_doc" "$verify_doc" || fail "summary_set_docs: a prescribed set call is missing or rejected"
mutated="$tmp/branch-policy-fullgate-pass.md"
sed 's/set <number> verification=PASS branchTarget=integration/set <number> verification=PASS fullGate=PASS fullGateSource=local branchTarget=integration/' "$policy_doc" >"$mutated"
! cmp -s "$policy_doc" "$mutated" || fail "summary_set_docs mutation did not change the copy"
if summary_set_docs "$mutated" "$verify_doc"; then fail "summary_set_docs accepted fullGate=PASS without fullGateHead"; fi
ok summary_set_docs
