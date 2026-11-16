#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 LC_ALL=C
command -v jq >/dev/null 2>&1 || { echo 'jq is required' >&2; exit 1; }

tmp="$(fixture_tmpdir full-gate-policy)"
trap 'rm -rf -- "$tmp"' EXIT
repo="$tmp/repo"; mkdir -p "$repo"
git -C "$repo" init -q -b issue/210-fixture
git -C "$repo" config core.autocrlf false
git -C "$repo" config core.excludesfile /dev/null
printf 'commit refs/heads/issue/210-fixture\nauthor Test <test@example.com> 1 +0000\ncommitter Test <test@example.com> 1 +0000\ndata 7\ninitial\n' | git -C "$repo" fast-import --quiet
git -C "$repo" read-tree HEAD
head="$(git -C "$repo" rev-parse HEAD)"
policy="$plugin_root/scripts/full-gate-policy.sh"
atomic="$plugin_root/scripts/atomic-pr.sh"
selection="$tmp/selection-raw.md"
fail() { echo "not ok - $*" >&2; exit 1; }
ok() { echo "ok - $*"; }
line() { grep -Fqx -- "$1" <<< "$output" || fail "missing '$1' in $output"; }
fixture() { printf 'SELECTION=selective\nHEAD: %s\n%s\n' "$head" "$1" > "$selection"; }
check() {
  local name="$1" risk="$2" trigger="$3" ci_decision="$4" ci_reason="$5"
  local mode
  for mode in local ci; do
    output="$(bash "$policy" -C "$repo" decide --mode "$mode" --selection "$selection")" || fail "$name $mode exit"
    line "RISK: $risk"; line "TRIGGER: $trigger"
    if [[ "$mode" == local ]]; then
      line 'FULL_GATE_DECISION: local_required'; line 'REASON: no_required_ci'
    else
      line "FULL_GATE_DECISION: $ci_decision"; line "REASON: $ci_reason"
    fi
  done
  ok "$name"
}
deferred=deferred_to_ci
reliable=required_ci_on_head
fixture ''
check no_changes isolated 'no_changes -' "$deferred" "$reliable"
fixture $'CHANGE M src/a\nDOMAIN alpha changed'
check isolated isolated 'single_domain alpha' "$deferred" "$reliable"
fixture $'CHANGE M src/a\nDOMAIN alpha changed\nDOMAIN beta consumer'
check domain domain 'consumer_domains beta' "$deferred" "$reliable"
fixture $'CHANGE M src/a\nCHANGE M src/b\nDOMAIN alpha changed\nDOMAIN beta changed'
check cross_domain cross-domain 'multiple_domains alpha,beta' "$deferred" "$reliable"
fixture $'DIAG repo_shared_path README.md\nCHANGE M README.md\nDOMAIN alpha changed'
check repo_shared full 'shared_change README.md' "$deferred" "$reliable"
fixture $'DIAG shared_change common/a\nCHANGE M common/a\nDOMAIN alpha shared'
check shared full 'shared_change common/a' "$deferred" "$reliable"
fixture $'CHANGE M src/unmapped'
check unmapped full 'unknown_impact unmapped_change' "$deferred" "$reliable"
fixture $'CHANGE M .github/workflows/ci.yml\nDOMAIN alpha changed'
check ci_config full 'ci_config_change .github/workflows/ci.yml' local_required 'required_ci_unreliable:ci_config_change'
fixture $'CHANGE M plugins/x/scripts/run-quiet.sh\nDOMAIN alpha changed'
check runner full 'runner_change plugins/x/scripts/run-quiet.sh' local_required 'required_ci_unreliable:runner_change'
fixture $'CHANGE M plugins/x/scripts/hooks/a.sh\nDOMAIN alpha changed'
check security full 'security_change plugins/x/scripts/hooks/a.sh' "$deferred" "$reliable"
fixture $'CHANGE R src/a .github/workflows/ci.yml\nDOMAIN alpha changed'
check rename_new_path full 'ci_config_change .github/workflows/ci.yml' local_required 'required_ci_unreliable:ci_config_change'
fixture $'CHANGE M src/custom\nCHANGE M .github/workflows/ci.yml\nDOMAIN alpha changed'
CLAUDE_ISSUE_RISK_PATHS='security=src/custom' output="$(CLAUDE_ISSUE_RISK_PATHS='security=src/custom' bash "$policy" -C "$repo" decide --mode ci --selection "$selection")"
line 'TRIGGER: security_change src/custom'; line 'TRIGGER: ci_config_change .github/workflows/ci.yml'
line 'REASON: required_ci_unreliable:ci_config_change'
ok additive_risk_paths
output="$(CLAUDE_ISSUE_RISK_PATHS='bad=src/*' bash "$policy" -C "$repo" decide --mode ci --selection "$selection")"
line 'TRIGGER: unknown_impact risk_paths_malformed'; line 'REASON: required_ci_unreliable:risk_paths_malformed'
fixture $'CHANGE M src/a\nDOMAIN alpha changed'
output="$(CLAUDE_ISSUE_RISK_PATHS='bad=src/*' bash "$policy" -C "$repo" decide --mode ci --selection "$selection")"
line 'TRIGGER: unknown_impact risk_paths_malformed'; line 'REASON: required_ci_unreliable:risk_paths_malformed'
ok malformed_risk_paths
printf 'SELECTION=all\nHEAD: %s\nDIAG invalid_change changes\n' "$head" > "$selection"
check selection_all full 'selection_all invalid_change' "$deferred" "$reliable"
printf 'SELECTION=selective\nHEAD: %s\n' "$(printf 'a%.0s' {1..40})" > "$selection"
check stale full "stale_selection $(printf 'a%.0s' {1..40})" "$deferred" "$reliable"
printf 'SELECTION=selective\n' > "$selection"
check malformed full 'unknown_impact malformed_selection' "$deferred" "$reliable"
for mode in local ci; do
  output="$(bash "$policy" -C "$repo" decide --mode "$mode" --no-selection unavailable)"
  line 'RISK: full'; line 'TRIGGER: unknown_impact unavailable'
  if [[ "$mode" == local ]]; then line 'REASON: no_required_ci'; else line 'REASON: required_ci_on_head'; fi
done
ok no_selection
printf 'old\n' > "$tmp/decision.md"
output="$(bash "$policy" -C "$repo" decide --mode ci --no-selection unavailable --out "$tmp/decision.md")"
[[ "$output" == "$(cat "$tmp/decision.md")" ]] || fail decision_out
line 'FULL_GATE_POLICY: 1'; line "HEAD: $head"
grep -Eq '^CONFIG_FINGERPRINT: [0-9a-f]{40}$' <<< "$output" || fail decision_fingerprint
ok decision_record
tree_repo="$tmp/tree-repo"; mkdir -p "$tree_repo"
git -C "$tree_repo" init -q -b issue/322-fixture
git -C "$tree_repo" config core.autocrlf false
git -C "$tree_repo" config core.excludesfile /dev/null
git -C "$tree_repo" config user.name Test
git -C "$tree_repo" config user.email test@example.com
printf 'ignored.log\n' > "$tree_repo/.gitignore"
printf 'one\n' > "$tree_repo/tracked.txt"
printf 'one\n' > "$tree_repo/other.txt"
git -C "$tree_repo" add .gitignore tracked.txt other.txt
git -C "$tree_repo" commit -q -m initial
printf 'two\n' > "$tree_repo/tracked.txt"
git -C "$tree_repo" add tracked.txt
printf 'three\n' > "$tree_repo/tracked.txt"
printf 'changed\n' > "$tree_repo/other.txt"
printf 'new\n' > "$tree_repo/untracked.txt"
printf 'noise\n' > "$tree_repo/ignored.log"
cached_before="$(git -C "$tree_repo" diff --cached)"
index_before="$(git -C "$tree_repo" hash-object .git/index)"
output="$(bash "$policy" -C "$tree_repo" decide --mode local --no-selection unavailable --out "$tmp/tree-decision.md")"
[[ "$output" == "$(cat "$tmp/tree-decision.md")" ]] || fail decision_tree_out
(( $(grep -c '^TREE: ' <<< "$output") == 1 )) || fail "decision_tree count in $output"
tree_line="$(grep '^TREE: ' <<< "$output")"; recorded_tree="${tree_line#TREE: }"
[[ "$recorded_tree" =~ ^[0-9a-f]{40}$ ]] || fail "decision_tree value $tree_line"
decision_before_tree="$output"
tree_output="$(bash "$policy" -C "$tree_repo" tree)" || fail tree_subcommand_exit
[[ "$tree_output" == "$tree_line" ]] || fail "tree subcommand differs from decide: $tree_output"
[[ "$(bash "$policy" -C "$tree_repo" decide --mode local --no-selection unavailable --out "$tmp/tree-decision.md")" == "$decision_before_tree" ]] || fail decide_changed_after_tree
[[ "$(sed -n '3p' <<< "$output")" == "$tree_line" && "$(sed -n '2p' <<< "$output")" == HEAD:\ * ]] || fail "decision_tree position in $output"
[[ "$(git -C "$tree_repo" diff --cached)" == "$cached_before" ]] || fail decision_tree_cached_changed
[[ "$(git -C "$tree_repo" hash-object .git/index)" == "$index_before" ]] || fail decision_tree_index_changed
cp -- "$tree_repo/.git/index" "$tmp/expected-index"
expected_tree="$(cd -- "$tree_repo" && GIT_INDEX_FILE="$tmp/expected-index" git add -A && GIT_INDEX_FILE="$tmp/expected-index" git write-tree)"
[[ "$recorded_tree" == "$expected_tree" ]] || fail "decision_tree $recorded_tree != $expected_tree"
tree_files="$(git -C "$tree_repo" ls-tree -r --name-only "$recorded_tree")"
grep -Fqx untracked.txt <<< "$tree_files" || fail decision_tree_untracked_missing
! grep -Fqx ignored.log <<< "$tree_files" || fail decision_tree_ignored_included
[[ "$(git -C "$tree_repo" cat-file -p "$recorded_tree:tracked.txt")" == three ]] || fail decision_tree_unstaged_missing
[[ "$(git -C "$tree_repo" cat-file -p "$recorded_tree:other.txt")" == changed ]] || fail decision_tree_other_missing
[[ -z "$(find "$tree_repo/.git" -maxdepth 1 -name '.full-gate-tree.*')" ]] || fail decision_tree_tmp_left
printf 'later\n' > "$tree_repo/later-untracked.txt"
later_tree="$(bash "$policy" -C "$tree_repo" tree)" || fail tree_after_untracked_exit
[[ "$later_tree" =~ ^TREE:\ [0-9a-f]{40}$ && "$later_tree" != "$tree_line" ]] || fail tree_after_untracked
output="$(bash "$policy" -C "$tree_repo" decide --mode local --no-selection unavailable)" || fail decide_after_untracked_exit
[[ "$(grep '^TREE: ' <<< "$output")" == "$later_tree" ]] || fail tree_after_untracked_decide
mkdir -p "$tmp/not-a-repo"
outside_rc=0
outside_tree="$(bash "$policy" -C "$tmp/not-a-repo" tree)" || outside_rc=$?
[[ $outside_rc == 3 && $outside_tree == 'TREE: unavailable' ]] || fail "tree outside repo: $outside_rc $outside_tree"
ok decision_tree
for args in 'decide --mode other --no-selection unavailable' 'decide --mode ci' 'decide --mode ci --no-selection x --no-selection y'; do
  read -r -a words <<< "$args"
  bash "$policy" -C "$repo" "${words[@]}" >/dev/null 2>&1 && rc=0 || rc=$?
  [[ "$rc" -eq 64 ]] || fail "usage $args: $rc"
done
ok usage
mkdir -p "$repo/.claude" "$repo/deep/nested"
fingerprint() { bash "$policy" -C "$repo" fingerprint; }
first="$(fingerprint)"; [[ "$first" =~ ^CONFIG_FINGERPRINT:\ [0-9a-f]{40}$ ]] || fail fingerprint_format
[[ "$(fingerprint)" == "$first" ]] || fail fingerprint_stability
CLAUDE_ISSUE_VERIFY_CMD=changed second="$(CLAUDE_ISSUE_VERIFY_CMD=changed fingerprint)"
[[ "$second" != "$first" ]] || fail fingerprint_env
printf '{}\n' > "$repo/inventory.json"
base="$(CLAUDE_ISSUE_TEST_INVENTORY=inventory.json fingerprint)"
printf '{"tests":[]}\n' > "$repo/inventory.json"
[[ "$(CLAUDE_ISSUE_TEST_INVENTORY=inventory.json fingerprint)" != "$base" ]] || fail fingerprint_inventory
base="$(fingerprint)"; printf '{}\n' > "$repo/.claude/settings.json"
[[ "$(fingerprint)" != "$base" ]] || fail fingerprint_settings
base="$(fingerprint)"; printf '{}\n' > "$repo/deep/nested/package-lock.json"
[[ "$(fingerprint)" != "$base" ]] || fail fingerprint_manifest
[[ "$(fingerprint)" == "$(fingerprint)" ]] || fail fingerprint_repeat
ok fingerprint

# Branch-aware merge policy (#286): target matrix, base_conflict, integration
# and release decisions; legacy stays the matrix above.
target() { bash "$policy" -C "$repo" target "$@"; }
output="$(target --base main --head-ref issue/1-x)" || fail target_legacy_exit
line 'BRANCH_TARGET: legacy'; line 'FULL_GATE_REQUIREMENT: legacy'
ok target_legacy
export CLAUDE_ISSUE_INTEGRATION_BRANCH=develop CLAUDE_ISSUE_RELEASE_BRANCH=master
output="$(target --base develop --head-ref issue/1-x)" || fail target_integration_exit
line 'BRANCH_TARGET: integration'; line 'BASE: develop'; line 'FULL_GATE_REQUIREMENT: local_selective'
output="$(target --base master --head-ref develop)" || fail target_release_exit
line 'BRANCH_TARGET: release'; line 'FULL_GATE_REQUIREMENT: release_ci'
ok target_integration_release
for args in '--base master --head-ref issue/1-x' '--base master' '--base feature --head-ref issue/1-x' '--base main --head-ref develop'; do
  read -r -a words <<< "$args"
  output="$(target "${words[@]}")" && rc=0 || rc=$?
  [[ "$rc" -eq 7 ]] || fail "wrong_base $args: $rc"
  line 'BRANCH_TARGET: wrong_base'; line 'FULL_GATE_REQUIREMENT: blocked'
done
output="$(CLAUDE_ISSUE_RELEASE_BRANCH=develop bash "$policy" -C "$repo" target --base develop --head-ref develop)" && rc=0 || rc=$?
[[ "$rc" -eq 7 ]] || fail "integration == release: $rc"
line 'BRANCH_TARGET: wrong_base'
ok target_wrong_base
# #284: an unset release branch is never inferred from the default branch,
# even when gh would report master; an explicit master still gives release.
mkdir -p "$tmp/default-gh"
cat > "$tmp/default-gh/gh" <<'GH'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >> "$GH_DEFAULT_CALLS"
case "$*" in *defaultBranchRef*) echo master ;; esac
GH
chmod +x "$tmp/default-gh/gh"
: > "$tmp/default-gh-calls"
output="$(PATH="$tmp/default-gh:$PATH" GH_DEFAULT_CALLS="$tmp/default-gh-calls" CLAUDE_ISSUE_RELEASE_BRANCH= bash "$policy" -C "$repo" target --base develop --head-ref issue/1-x)" && rc=0 || rc=$?
[[ "$rc" -eq 7 ]] || fail "release unset: $rc"
line 'BRANCH_TARGET: wrong_base'; line 'FULL_GATE_REQUIREMENT: blocked'
output="$(PATH="$tmp/default-gh:$PATH" GH_DEFAULT_CALLS="$tmp/default-gh-calls" CLAUDE_ISSUE_RELEASE_BRANCH= bash "$policy" -C "$repo" target --base master --head-ref develop)" && rc=0 || rc=$?
[[ "$rc" -eq 7 ]] || fail "release unset, default master: $rc"
line 'BRANCH_TARGET: wrong_base'
! grep -q defaultBranchRef "$tmp/default-gh-calls" || fail "release unset: defaultBranchRef queried"
output="$(PATH="$tmp/default-gh:$PATH" GH_DEFAULT_CALLS="$tmp/default-gh-calls" CLAUDE_ISSUE_RELEASE_BRANCH=master bash "$policy" -C "$repo" target --base master --head-ref develop)" || fail target_explicit_master_exit
line 'BRANCH_TARGET: release'
ok target_release_unset_fails_closed
output="$(CLAUDE_ISSUE_BASE_BRANCH=main bash "$policy" -C "$repo" target --base develop)" && rc=0 || rc=$?
[[ "$rc" -eq 2 ]] || fail "base_conflict: $rc"
line 'BRANCH_TARGET: base_conflict'; line 'FULL_GATE_REQUIREMENT: blocked'
output="$(CLAUDE_ISSUE_BASE_BRANCH=develop bash "$policy" -C "$repo" target --base develop)" || fail base_same_exit
line 'BRANCH_TARGET: integration'
ok base_conflict
for args in 'target' 'target --base' 'target --base a --base b' 'target --base a --other x' 'decide --mode ci --no-selection x --target other'; do
  read -r -a words <<< "$args"
  bash "$policy" -C "$repo" "${words[@]}" >/dev/null 2>&1 && rc=0 || rc=$?
  [[ "$rc" -eq 64 ]] || fail "usage $args: $rc"
done
ok target_usage
integration() {
  local name="$1" decision="$2" reason="$3" mode
  for mode in local ci; do
    output="$(bash "$policy" -C "$repo" decide --mode "$mode" --target integration "${@:4}")" || fail "$name $mode exit"
    line 'BRANCH_TARGET: integration'; line "FULL_GATE_DECISION: $decision"; line "REASON: $reason"
  done
  ok "integration_$name"
}
export CLAUDE_ISSUE_SELECTIVE_MODE=active
fixture $'CHANGE M src/a\nDOMAIN alpha changed'
integration selective selective_only integration_selective --selection "$selection"
fixture $'CHANGE M src/a\nDOMAIN alpha changed\nDOMAIN beta consumer'
integration consumer selective_only integration_selective --selection "$selection"
fixture $'CHANGE M src/unmapped'
integration unmapped local_required integration_unknown_impact:unknown_impact --selection "$selection"
fixture $'DIAG shared_change common/a\nCHANGE M common/a\nDOMAIN alpha shared'
integration shared local_required integration_unknown_impact:shared_change --selection "$selection"
fixture $'CHANGE M .github/workflows/ci.yml\nDOMAIN alpha changed'
integration ci_config local_required integration_unknown_impact:ci_config_change --selection "$selection"
fixture $'CHANGE M plugins/x/scripts/hooks/a.sh\nDOMAIN alpha changed'
integration security local_required integration_unknown_impact:security_change --selection "$selection"
fixture $'CHANGE M src/a\nDOMAIN alpha changed'
CLAUDE_ISSUE_RISK_PATHS='bad=src/*' integration malformed_risk_paths local_required integration_unknown_impact:unknown_impact --selection "$selection"
printf 'SELECTION=all\nHEAD: %s\nDIAG invalid_change changes\n' "$head" > "$selection"
integration selection_all local_required integration_unknown_impact:selection_all --selection "$selection"
printf 'SELECTION=selective\nHEAD: %s\n' "$(printf 'a%.0s' {1..40})" > "$selection"
integration stale local_required integration_unknown_impact:stale_selection --selection "$selection"
printf 'SELECTION=selective\n' > "$selection"
integration malformed local_required integration_unknown_impact:unknown_impact --selection "$selection"
integration inventory_missing local_required integration_unknown_impact:unknown_impact --no-selection test_inventory_missing
fixture $'CHANGE M src/a\nDOMAIN alpha changed'
for selective in shadow off; do
  CLAUDE_ISSUE_SELECTIVE_MODE="$selective" integration "selective_$selective" local_required integration_selection_inactive --selection "$selection"
done
for mode in local ci; do
  for change in $'CHANGE M src/a\nDOMAIN alpha changed' $'CHANGE M .github/workflows/ci.yml\nDOMAIN alpha changed'; do
    fixture "$change"
    output="$(bash "$policy" -C "$repo" decide --mode "$mode" --target release --selection "$selection")" || fail "release $mode exit"
    line 'BRANCH_TARGET: release'; line 'FULL_GATE_DECISION: release_ci_required'; line 'REASON: release_full_gate_on_pr_head'
  done
  output="$(bash "$policy" -C "$repo" decide --mode "$mode" --target release --no-selection unavailable)" || fail "release no_selection $mode"
  line 'FULL_GATE_DECISION: release_ci_required'
done
ok release_always_ci
unset CLAUDE_ISSUE_SELECTIVE_MODE
fixture $'CHANGE M src/a\nDOMAIN alpha changed'
legacy_default="$(CLAUDE_ISSUE_INTEGRATION_BRANCH= CLAUDE_ISSUE_RELEASE_BRANCH= bash "$policy" -C "$repo" decide --mode ci --selection "$selection")"
legacy_explicit="$(CLAUDE_ISSUE_INTEGRATION_BRANCH= CLAUDE_ISSUE_RELEASE_BRANCH= bash "$policy" -C "$repo" decide --mode ci --target legacy --selection "$selection")"
[[ "$legacy_default" == "$legacy_explicit" ]] || fail legacy_explicit
grep -q '^BRANCH_TARGET:' <<< "$legacy_default" && fail legacy_branch_target_line
grep -Fqx 'FULL_GATE_DECISION: deferred_to_ci' <<< "$legacy_default" || fail legacy_decision
ok legacy_unchanged
unset CLAUDE_ISSUE_INTEGRATION_BRANCH CLAUDE_ISSUE_RELEASE_BRANCH
base="$(fingerprint)"
[[ "$base" == "$(CLAUDE_ISSUE_INTEGRATION_BRANCH= fingerprint)" ]] || fail fingerprint_empty_branch_key
for key in CLAUDE_ISSUE_INTEGRATION_BRANCH CLAUDE_ISSUE_RELEASE_BRANCH CLAUDE_ISSUE_RELEASE_CI_CHECK; do
  [[ "$(env "$key=develop" bash "$policy" -C "$repo" fingerprint)" != "$base" ]] || fail "fingerprint $key"
done
[[ "$(CLAUDE_ISSUE_INTEGRATION_BRANCH=develop fingerprint)" != "$(CLAUDE_ISSUE_INTEGRATION_BRANCH=next fingerprint)" ]] || fail fingerprint_integration_value
ok fingerprint_branch_keys

# Read-only merge gate regression. The stub supplies the PR snapshot only.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in
  'repo view') printf 'owner/repo\n' ;;
  'pr view') cat "$GH_FIXTURE" ;;
  *) exit 1 ;;
esac
GH
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" CLAUDE_ISSUE_REPO=owner/repo CLAUDE_ISSUE_BASE_BRANCH=main CLAUDE_ISSUE_CI_CHECK=required GH_FIXTURE="$tmp/pr.json"
gate_fixture() {
  jq -cn --arg head "$1" --argjson checks "$2" '{number:31,url:"https://github.com/owner/repo/pull/31",state:"OPEN",isDraft:false,mergeable:"MERGEABLE",mergeStateStatus:"CLEAN",headRefName:"issue/210-fixture",baseRefName:"main",headRefOid:$head,statusCheckRollup:$checks,reviews:[]}' > "$GH_FIXTURE"
}
gate() {
  local expected="$1" cause="$2"; shift 2
  (cd "$repo" && bash "$atomic" gate 210 31) > "$tmp/gate.out" && rc=0 || rc=$?
  [[ "$rc" -eq "$expected" ]] || fail "gate exit $rc, expected $expected"
  if [[ -n "$cause" ]]; then jq -e --arg cause "$cause" '.cause == $cause' "$tmp/gate.out" >/dev/null || fail "gate cause $cause"; fi
}
gate_fixture "$head" '[{"name":"required","status":"IN_PROGRESS"}]'; gate 7 ci_pending
gate_fixture "$head" '[]'; gate 7 ci_pending
for conclusion in FAILURE SKIPPED NEUTRAL; do
  gate_fixture "$head" "[{\"name\":\"required\",\"status\":\"COMPLETED\",\"conclusion\":\"$conclusion\"}]"
  if [[ "$conclusion" == FAILURE ]]; then
    gate 7 ci_failure
  else
    gate 7 ci_pending
    jq -e '.ciState == "failure"' "$tmp/gate.out" >/dev/null || fail "named $conclusion check must fail"
  fi
done
gate_fixture "$(printf 'b%.0s' {1..40})" '[{"name":"required","status":"COMPLETED","conclusion":"SUCCESS"}]'; gate 7 head_mismatch
gate_fixture "$head" '[{"name":"required","status":"COMPLETED","conclusion":"SUCCESS"}]'; gate 0 ''
jq -e '.ready == true and .fullGateSource == "ci"' "$tmp/gate.out" >/dev/null || fail gate_success
ok merge_gate
report_dir="$repo/.claude/worktrees/workflow/issue-210"
mkdir -p "$report_dir"
printf 'FULL_GATE: CI_PENDING\nVERIFICATION: READY_FOR_CI\n' > "$report_dir/verification-1.md"
(cd "$repo" && CLAUDE_ISSUE_CI_CHECK= bash "$atomic" verified 210) > "$tmp/verified.out" && rc=0 || rc=$?
[[ "$rc" -eq 7 ]] && jq -e '.result == "full_gate_missing"' "$tmp/verified.out" >/dev/null || fail verified_missing
printf 'FULL_GATE: CI_PENDING\nLOCAL_FULL_GATE: PASS\nVERIFICATION: READY_FOR_CI\n' > "$report_dir/verification-1.md"
(cd "$repo" && bash "$atomic" verified 210) > "$tmp/verified.out" || fail verified_local_pass
jq -e '.fullGate == "CI_PENDING" and .result == null' "$tmp/verified.out" >/dev/null || fail verified_value
ok verified
ci_required="$plugin_root/../../.github/scripts/ci-required.sh"
for result in skipped cancelled; do
  NEEDS_JSON="{\"a\":{\"result\":\"success\"},\"b\":{\"result\":\"$result\"}}" bash "$ci_required" >/dev/null 2>&1 && fail "ci-required $result"
done
NEEDS_JSON='{"a":{"result":"success"},"b":{"result":"success"}}' bash "$ci_required" >/dev/null || fail ci_required_success
ok ci_required
