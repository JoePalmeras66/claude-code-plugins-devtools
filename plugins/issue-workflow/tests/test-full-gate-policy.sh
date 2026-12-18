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
run_repo="$tmp/run-repo"; mkdir -p "$run_repo" "$tmp/run-out"
git -C "$run_repo" init -q -b issue/run-bound-fixture
git -C "$run_repo" config core.autocrlf false
git -C "$run_repo" config core.excludesfile /dev/null
git -C "$run_repo" config user.name Test
git -C "$run_repo" config user.email test@example.com
printf '.claude/worktrees/\n.claude/settings.json\n' > "$run_repo/.gitignore"
printf 'initial\n' > "$run_repo/tracked.txt"
git -C "$run_repo" add .gitignore tracked.txt
git -C "$run_repo" commit -q -m initial
run_head="$(git -C "$run_repo" rev-parse HEAD)"
cat > "$tmp/mutate.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  exit5) exit 5 ;;
  noisy) printf 'command output\n' ;;
  untracked) printf 'new\n' > "$2/untracked.txt" ;;
  tracked) printf 'changed\n' > "$2/tracked.txt" ;;
  staged) printf 'changed\n' > "$2/tracked.txt"; git -C "$2" add tracked.txt ;;
  commit) printf 'changed\n' > "$2/tracked.txt"; git -C "$2" add tracked.txt; git -C "$2" commit -q -m changed ;;
  config) mkdir -p "$2/.claude"; printf '{"env":{"CLAUDE_ISSUE_VERIFY_CMD":"changed"}}\n' > "$2/.claude/settings.json" ;;
esac
SH
run_out="$tmp/run-out/record.md"
run_bound_check() {
  local name="$1" expected_rc="$2" expected_result="$3" expected_reason="$4"; shift 4
  local -a keys=(FULL_GATE_RUN HEAD TREE CONFIG_FINGERPRINT HEAD_AFTER TREE_AFTER CONFIG_FINGERPRINT_AFTER EXIT_CODE FULL_GATE_RUN_RESULT REASON)
  local -a lines=()
  local i
  output="$(bash "$policy" -C "$run_repo" run-bound --out "$run_out" -- "$@")" && rc=0 || rc=$?
  [[ "$rc" -eq "$expected_rc" ]] || fail "$name exit $rc, expected $expected_rc"
  [[ "$output" == "$(cat "$run_out")" ]] || fail "$name stdout differs from out"
  mapfile -t lines < "$run_out"
  [[ "${#lines[@]}" -eq "${#keys[@]}" ]] || fail "$name field count"
  for i in "${!keys[@]}"; do
    [[ "${lines[$i]}" == "${keys[$i]}: "* ]] || fail "$name field order $i: ${lines[$i]}"
  done
  line 'FULL_GATE_RUN: 1'; line "FULL_GATE_RUN_RESULT: $expected_result"; line "REASON: $expected_reason"
  [[ -z "$(find "$tmp/run-out" -maxdepth 1 -name '.full-gate-run.*')" ]] || fail "$name temp left behind"
  ok "run_bound_$name"
}
run_bound_check pass 0 PASS gate_passed true
line 'EXIT_CODE: 0'
run_bound_check noisy 0 PASS gate_passed bash "$tmp/mutate.sh" noisy "$run_repo"
for field in HEAD TREE CONFIG_FINGERPRINT; do
  before="$(sed -n "s/^$field: //p" "$run_out")"
  after="$(sed -n "s/^${field}_AFTER: //p" "$run_out")"
  [[ "$before" =~ ^[0-9a-f]{40}$ && "$after" == "$before" ]] || fail "run_bound_pass $field"
done
run_bound_check fail 1 FAIL gate_failed false
line 'EXIT_CODE: 1'
run_bound_check exit5 5 FAIL gate_failed bash "$tmp/mutate.sh" exit5 "$run_repo"
line 'EXIT_CODE: 5'
for change in untracked tracked staged commit config; do
  case "$change" in commit) reason=head_changed ;; config) reason=config_changed ;; *) reason=tree_changed ;; esac
  run_bound_check "$change" 7 DRIFT "$reason" bash "$tmp/mutate.sh" "$change" "$run_repo"
  line 'EXIT_CODE: 0'
  git -C "$run_repo" reset --hard -q "$run_head"
  rm -f -- "$run_repo/untracked.txt" "$run_repo/.claude/settings.json"
done
outside_marker="$tmp/outside-marker"
cat > "$tmp/mark.sh" <<'SH'
#!/usr/bin/env bash
printf 'ran\n' > "$1"
SH
output="$(bash "$policy" -C "$tmp/not-a-repo" run-bound --out "$run_out" -- bash "$tmp/mark.sh" "$outside_marker")" && rc=0 || rc=$?
[[ "$rc" -eq 3 && ! -e "$outside_marker" ]] || fail "run_bound_blocked $rc"
[[ "$output" == "$(cat "$run_out")" ]] || fail run_bound_blocked_out
line 'FULL_GATE_RUN_RESULT: BLOCKED'; line 'REASON: snapshot_unavailable'; line 'EXIT_CODE: -'
for field in HEAD TREE CONFIG_FINGERPRINT HEAD_AFTER TREE_AFTER CONFIG_FINGERPRINT_AFTER; do line "$field: unavailable"; done
ok run_bound_blocked
for args in 'run-bound --out x' 'run-bound -- true' 'run-bound --out x --out y -- true' 'run-bound --out x --' 'run-bound --out -- true' 'run-bound --out x --unknown -- true'; do
  read -r -a words <<< "$args"
  bash "$policy" -C "$run_repo" "${words[@]}" >/dev/null 2>&1 && rc=0 || rc=$?
  [[ "$rc" -eq 64 ]] || fail "run_bound_usage $args: $rc"
done
ok run_bound_usage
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
    line 'BRANCH_TARGET: release'; line 'FULL_GATE_DECISION: release_ci_required'; line 'REASON: release_gate_on_candidate'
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

# Core decision reads immutable policy/core evidence and writes its own record.
core_script="$plugin_root/scripts/core-gate.sh"
manifest="$tmp/core-manifest.json"
cat > "$manifest" <<'JSON'
{"format":"issue-workflow.core-gate","schemaVersion":1,"profiles":[{"id":"smoke","nodes":[{"id":"check","command":"true","timeoutSeconds":10,"serialOnly":false,"mutates":false,"requires":[]}]}],"runner":{"skipPattern":"SKIP","assertionExitCodes":[1],"dependencyExitCodes":[2]}}
JSON
validation="$(bash "$core_script" validate --manifest "$manifest")" || fail core_manifest
grep -Fqx 'CORE_GATE_CONFIG: VALID' <<< "$validation" || fail core_manifest_valid
manifest_fp="$(sed -n 's/^MANIFEST_FINGERPRINT: //p' <<< "$validation")"
core_record="$tmp/core-gate.md"; policy_record="$tmp/full-gate.md"; core_out="$tmp/core-decision.md"
core_fingerprint_before="$(fingerprint)"
export CLAUDE_ISSUE_CORE_GATE_MODE=active CLAUDE_ISSUE_CORE_GATE_MANIFEST="$manifest"
core_fixture() {
  local result="${1:-PASS}" reason="${2:-none}" head_value tree_value config_value
  head_value="$(sed -n 's/^HEAD: //p' "$policy_record")"
  tree_value="$(sed -n 's/^TREE: //p' "$policy_record")"
  config_value="$(sed -n 's/^CONFIG_FINGERPRINT: //p' "$policy_record")"
  printf 'CORE_GATE_RESULT: 1\nHEAD: %s\nTREE: %s\nCONFIG_FINGERPRINT: %s\nMANIFEST_FINGERPRINT: %s\nCORE_GATE: %s\nCORE_REASON: %s\nGATING_FAILURE: -\n' \
    "$head_value" "$tree_value" "$config_value" "$manifest_fp" "$result" "$reason" > "$core_record"
}
base_fixture() {
  local mode="$1" target="$2" change="$3"
  fixture "$change"
  bash "$policy" -C "$repo" decide --mode "$mode" --target "$target" --selection "$selection" --out "$policy_record" >/dev/null || fail "base $mode $target"
  core_fixture
}
core_check() {
  local name="$1" expected="$2" cause="$3"; shift 3
  cp -- "$policy_record" "$tmp/policy-before.md"
  output="$(bash "$policy" -C "$repo" core-decide --policy "$policy_record" --core "$core_record" --phase1 PASS --out "$core_out" "$@")" || fail "$name exit"
  line "FULL_GATE_DECISION: $expected"; line "REASON: $cause"
  line 'FULL_GATE_CORE: 1'
  [[ "$output" == "$(cat "$core_out")" ]] || fail "$name output"
  cmp -s -- "$policy_record" "$tmp/policy-before.md" || fail "$name changed policy"
  [[ "$(grep -c '^FULL_GATE_CORE: ' "$core_out")" == 1 ]] || fail "$name duplicate header"
  ok "$name"
}
safe_change=$'CHANGE M src/a\nDOMAIN alpha changed'
domain_change=$'CHANGE M src/a\nDOMAIN alpha changed\nDOMAIN beta consumer'
base_fixture local legacy "$safe_change"
core_check core_pass_local core_gate_only core_pass
base_fixture local legacy "$domain_change"
core_check core_pass_domain core_gate_only core_pass
export CLAUDE_ISSUE_SELECTIVE_MODE=active
base_fixture ci integration "$safe_change"
core_check core_pass_integration core_gate_only core_pass
base_fixture local legacy "$safe_change"
output="$(bash "$policy" -C "$repo" core-decide --policy "$policy_record" --core "$core_record" --phase1 FAIL --out "$core_out")" || fail phase1_fail_exit
line 'FULL_GATE_DECISION: policy'; line 'REASON: core_not_eligible'
ok phase1_fail
core_fixture FAIL assertion_failure
core_check core_fail_local diagnostic_full_gate core_assertion_failure
core_fixture BLOCKED dependency_missing
core_check core_blocked escalate_full_gate core_blocked:dependency_missing
base_fixture ci legacy "$safe_change"
core_fixture FAIL assertion_failure
core_check core_fail_ci policy core_base_deferred_to_ci
base_fixture local release "$safe_change"
core_check core_release policy core_base_release_ci_required
base_fixture ci legacy $'CHANGE M .github/workflows/ci.yml\nDOMAIN alpha changed'
core_check core_required_ci_unreliable policy core_not_eligible
core_fixture FAIL assertion_failure
core_check core_fail_ci_mode policy core_fail_ci_mode
base_fixture ci integration $'CHANGE M src/unmapped'
core_check core_integration_unknown policy core_not_eligible
export CLAUDE_ISSUE_SELECTIVE_MODE=off
base_fixture local integration "$safe_change"
core_check core_selection_inactive policy core_not_eligible
export CLAUDE_ISSUE_SELECTIVE_MODE=active
base_fixture local legacy $'CHANGE M src/a\nCHANGE M src/b\nDOMAIN alpha changed\nDOMAIN beta changed'
core_check core_cross_domain policy core_not_eligible
base_fixture local legacy $'CHANGE M plugins/x/scripts/hooks/a.sh\nDOMAIN alpha changed'
core_check core_security_trigger policy core_not_eligible
base_fixture local legacy "$safe_change"
for setting in off unknown; do
  output="$(CLAUDE_ISSUE_CORE_GATE_MODE="$setting" bash "$policy" -C "$repo" core-decide --policy "$policy_record" --core "$core_record" --phase1 PASS --out "$core_out")" || fail "core_mode_$setting"
  line 'FULL_GATE_DECISION: policy'; line 'REASON: core_inactive'
done
output="$(env -u CLAUDE_ISSUE_CORE_GATE_MODE bash "$policy" -C "$repo" core-decide --policy "$policy_record" --core "$core_record" --phase1 PASS --out "$core_out")" || fail core_unset
line 'REASON: core_inactive'
output="$(CLAUDE_ISSUE_CORE_GATE_MANIFEST= bash "$policy" -C "$repo" core-decide --policy "$policy_record" --core "$core_record" --phase1 PASS --out "$core_out")" || fail core_manifest_unset
line 'REASON: core_invalid'
output="$(CLAUDE_ISSUE_CORE_GATE_MANIFEST="$tmp/no-manifest" bash "$policy" -C "$repo" core-decide --policy "$policy_record" --core "$core_record" --phase1 PASS --out "$core_out")" || fail core_manifest_invalid
line 'REASON: core_invalid'
printf '{}\n' > "$tmp/bad-core-manifest.json"
bad_fp="$(git -C "$repo" hash-object "$tmp/bad-core-manifest.json")"
output="$(CLAUDE_ISSUE_CORE_GATE_MANIFEST="$tmp/bad-core-manifest.json" bash "$policy" -C "$repo" core-decide --policy "$policy_record" --core "$core_record" --phase1 PASS --out "$core_out")" || fail core_manifest_schema
line 'REASON: core_invalid'; line "MANIFEST_FINGERPRINT: $bad_fp"
output="$(CLAUDE_ISSUE_CORE_GATE_MODE=shadow bash "$policy" -C "$repo" core-decide --policy "$policy_record" --core "$core_record" --phase1 PASS --out "$core_out")" || fail core_shadow
line 'REASON: core_shadow'
ok core_modes
core_check core_clean core_gate_only core_pass
cp -- "$policy_record" "$tmp/policy-lf.md"
cp -- "$core_record" "$tmp/core-lf.md"
sed 's/$/\r/' "$tmp/policy-lf.md" > "$policy_record"
sed 's/$/\r/' "$tmp/core-lf.md" > "$core_record"
core_check core_crlf core_gate_only core_pass
cp -- "$tmp/policy-lf.md" "$policy_record"
cp -- "$tmp/core-lf.md" "$core_record"
for field in HEAD TREE CONFIG_FINGERPRINT MANIFEST_FINGERPRINT; do
  cp -- "$core_record" "$tmp/core-clean.md"
  if [[ "$field" == MANIFEST_FINGERPRINT ]]; then
    sed "s/^$field: .*/$field: $(printf 'a%.0s' {1..40})/" "$tmp/core-clean.md" > "$core_record"
  else
    sed "s/^$field: .*/$field: $(printf 'a%.0s' {1..40})/" "$tmp/core-clean.md" > "$core_record"
  fi
  core_check "core_drift_$field" escalate_full_gate core_drift
  cp -- "$tmp/core-clean.md" "$core_record"
done
for field in HEAD TREE CONFIG_FINGERPRINT; do
  cp -- "$policy_record" "$tmp/policy-clean.md"
  sed "s/^$field: .*/$field: $(printf 'a%.0s' {1..40})/" "$tmp/policy-clean.md" > "$policy_record"
  core_check "policy_drift_$field" escalate_full_gate core_drift
  cp -- "$tmp/policy-clean.md" "$policy_record"
done
cp -- "$core_record" "$tmp/core-clean.md"
sed '/^CORE_GATE: /d' "$tmp/core-clean.md" > "$core_record"
core_check malformed_core escalate_full_gate core_malformed:core_CORE_GATE
cp -- "$tmp/core-clean.md" "$core_record"
cp -- "$policy_record" "$tmp/policy-clean.md"
sed '/^FULL_GATE_POLICY: /d' "$tmp/policy-clean.md" > "$policy_record"
core_check malformed_policy escalate_full_gate core_malformed:policy_FULL_GATE_POLICY
cp -- "$tmp/policy-clean.md" "$policy_record"
printf 'CORE_GATE: PASS\n' >> "$core_record"
core_check duplicate_core escalate_full_gate core_malformed:core_CORE_GATE
cp -- "$tmp/core-clean.md" "$core_record"
sed 's/^CORE_GATE: PASS$/CORE_GATE: UNKNOWN/' "$tmp/core-clean.md" > "$core_record"
core_check unknown_core escalate_full_gate core_malformed:core_CORE_GATE
cp -- "$tmp/core-clean.md" "$core_record"
cp -- "$policy_record" "$tmp/policy-clean.md"
sed 's/^FULL_GATE_DECISION: local_required$/FULL_GATE_DECISION: UNKNOWN/' "$tmp/policy-clean.md" > "$policy_record"
core_check unknown_policy escalate_full_gate core_malformed:policy_FULL_GATE_DECISION
cp -- "$tmp/policy-clean.md" "$policy_record"
base_fixture local release "$safe_change"
sed '/^CORE_GATE: /d' "$tmp/core-clean.md" > "$core_record"
core_check malformed_release_core policy core_base_release_ci_required
base_fixture local legacy "$safe_change"
core_fixture
cp -- "$policy_record" "$tmp/policy-before.md"
output="$(bash "$policy" -C "$repo" core-decide --policy "$policy_record" --core "$core_record" --phase1 UNKNOWN --out "$core_out")" || fail malformed_phase1
line 'FULL_GATE_DECISION: escalate_full_gate'; line 'REASON: core_malformed:phase1'
cmp -s -- "$policy_record" "$tmp/policy-before.md" || fail malformed_phase1_policy_changed
ok malformed_records
for args in '--policy x --core y --phase1 PASS' '--policy x --core y --phase1 PASS --out z --out w' '--policy x --core y --phase1 PASS --out z --unknown q'; do
  read -r -a words <<< "$args"
  bash "$policy" -C "$repo" core-decide "${words[@]}" >/dev/null 2>&1 && rc=0 || rc=$?
  [[ "$rc" == 64 ]] || fail "core_usage $args: $rc"
done
cp -- "$policy_record" "$tmp/policy-before.md"
bash "$policy" -C "$repo" core-decide --policy "$policy_record" --core "$core_record" --phase1 PASS --out "$policy_record" >/dev/null 2>&1 && rc=0 || rc=$?
[[ "$rc" == 64 ]] || fail "core_policy_output_usage: $rc"
cmp -s -- "$policy_record" "$tmp/policy-before.md" || fail core_policy_output_changed
ok core_usage
unset CLAUDE_ISSUE_CORE_GATE_MODE CLAUDE_ISSUE_CORE_GATE_MANIFEST CLAUDE_ISSUE_SELECTIVE_MODE
base="$(fingerprint)"
[[ "$base" == "$core_fingerprint_before" ]] || fail core_fingerprint_absent
[[ "$(CLAUDE_ISSUE_CORE_GATE_MODE=active fingerprint)" != "$base" ]] || fail core_fingerprint_mode
[[ "$(CLAUDE_ISSUE_CORE_GATE_MANIFEST="$manifest" fingerprint)" != "$base" ]] || fail core_fingerprint_manifest
ok core_fingerprint

# release-evidence: read-only classifier over release, issue local-gate and
# verifier records (valid|failed|incomplete|stale|missing).
ev_root="$tmp/evidence"
ev_c="$(printf 'c%.0s' {1..40})"; ev_t="$(printf 'a%.0s' {1..40})"; ev_f="$(printf 'b%.0s' {1..40})"
ev_x="$(printf 'd%.0s' {1..40})"
ev_full='bash full-gate.sh'; ev_par='bash parallel-gate.sh'
ev_reset() { rm -rf -- "${ev_root:?}"; mkdir -p "$ev_root/release" "$ev_root/issue-7/verification-1.d"; }
ev_run() {
  CLAUDE_ISSUE_VERIFY_CMD="$ev_full" CLAUDE_ISSUE_VERIFY_PARALLEL_CMD="$ev_par" \
    bash "$policy" -C "$repo" release-evidence --candidate "$ev_c" --tree "$ev_t" --fingerprint "$ev_f" --evidence-root "$ev_root"
}
ev_expect() {
  local name="$1" class="$2" source="$3" reason="$4" want=7 rc
  [[ "$class" == valid ]] && want=0
  output="$(ev_run)" && rc=0 || rc=$?
  [[ "$rc" == "$want" ]] || fail "release_evidence $name exit $rc: $output"
  line "RELEASE_EVIDENCE: $class"; line "SOURCE: $source"; line "REASON: $reason"
  [[ "$(grep -c '' <<< "$output")" == 6 ]] || fail "release_evidence $name lines: $output"
  ok "release_evidence_$name"
}
# ev_json file tree treeAfter fp fpAfter command exitCode result
ev_json() {
  jq -n --arg tree "$2" --arg treeAfter "$3" --arg fp "$4" --arg fpAfter "$5" --arg command "$6" \
    --argjson exitCode "$7" --arg result "$8" --arg candidate "$ev_c" \
    '{candidate:$candidate,tree:$tree,treeAfter:$treeAfter,configFingerprint:$fp,configFingerprintAfter:$fpAfter,command:$command,exitCode:$exitCode,result:$result,run:"r1"}' > "$1"
}
# ev_runrec dir tree treeAfter fp fpAfter exit result decision ('' = no full-gate.md)
ev_runrec() {
  printf 'FULL_GATE_RUN: 1\nHEAD: %s\nTREE: %s\nCONFIG_FINGERPRINT: %s\nHEAD_AFTER: %s\nTREE_AFTER: %s\nCONFIG_FINGERPRINT_AFTER: %s\nEXIT_CODE: %s\nFULL_GATE_RUN_RESULT: %s\nREASON: x\n' \
    "$ev_c" "$2" "$4" "$ev_c" "$3" "$5" "$6" "$7" > "$1/full-gate-run.md"
  rm -f -- "$1/full-gate.md"
  [[ -z "$8" ]] || printf 'FULL_GATE_POLICY: 1\nFULL_GATE_DECISION: %s\nREASON: y\n' "$8" > "$1/full-gate.md"
}
rel="$ev_root/release/full-gate-$ev_c.json"
iss="$ev_root/issue-7/full-gate-$ev_c.json"
ver="$ev_root/issue-7/verification-1.d"

rm -rf -- "${ev_root:?}"
ev_expect absent_root missing none no_evidence
line 'PATH: '; line 'TREE: '; line 'COMMAND: '
ev_reset
ev_expect empty_root missing none no_evidence

ev_json "$rel" "$ev_t" "$ev_t" "$ev_f" "$ev_f" "$ev_full" 0 PASS
ev_expect release_valid valid release complete_full_gate_pass
line "PATH: $rel"; line "TREE: $ev_t"; line "COMMAND: $ev_full"
ev_json "$rel" "$ev_t" "$ev_t" "$ev_f" "$ev_f" "$ev_par" 0 PASS
ev_expect release_valid_parallel valid release complete_full_gate_pass
ev_json "$rel" "$ev_t" "$ev_t" "$ev_f" "$ev_f" "$ev_full" 1 FAIL
ev_expect release_failed failed release gate_failed
ev_json "$rel" "$ev_t" "$ev_t" "$ev_f" "$ev_f" "$ev_full" 3 PASS
ev_expect release_pass_nonzero failed release gate_failed
ev_json "$rel" "$ev_t" "$ev_t" "$ev_f" "$ev_f" 'bash plugins/x/tests/test-selective.sh' 0 PASS
ev_expect release_selective_command incomplete release incomplete_command
ev_json "$rel" "$ev_x" "$ev_x" "$ev_f" "$ev_f" "$ev_full" 0 PASS
ev_expect release_tree_mismatch stale release tree_mismatch
line "TREE: $ev_x"
ev_json "$rel" "$ev_t" "$ev_t" "$ev_x" "$ev_x" "$ev_full" 0 PASS
ev_expect release_fingerprint_mismatch stale release fingerprint_mismatch
ev_json "$rel" "$ev_t" "$ev_x" "$ev_f" "$ev_f" "$ev_full" 0 PASS
ev_expect release_tree_drift stale release tree_drift
ev_json "$rel" "$ev_t" "$ev_t" "$ev_f" "$ev_x" "$ev_full" 0 PASS
ev_expect release_fingerprint_drift stale release fingerprint_drift
ev_json "$rel" "$ev_t" "$ev_t" "$ev_f" "$ev_f" "$ev_full" 0 PASS
jq 'del(.command)' "$rel" > "$rel.tmp" && mv -f -- "$rel.tmp" "$rel"
ev_expect release_missing_command incomplete release missing_fields
ev_json "$rel" "$ev_t" "$ev_t" "$ev_f" "$ev_f" "$ev_full" 0 PASS
jq 'del(.treeAfter)' "$rel" > "$rel.tmp" && mv -f -- "$rel.tmp" "$rel"
ev_expect release_missing_tree_after incomplete release missing_fields
printf '{"tree": "%s", ' "$ev_t" > "$rel"
ev_expect release_invalid_json incomplete release malformed_record
printf '[1,2]\n' > "$rel"
ev_expect release_json_array incomplete release malformed_record
ev_json "$rel" "$ev_t" "$ev_t" "$ev_f" "$ev_f" "$ev_full" 0 PASS
CLAUDE_ISSUE_VERIFY_CMD= CLAUDE_ISSUE_VERIFY_PARALLEL_CMD= bash "$policy" -C "$repo" release-evidence \
  --candidate "$ev_c" --tree "$ev_t" --fingerprint "$ev_f" --evidence-root "$ev_root" > /dev/null && rc=0 || rc=$?
[[ "$rc" == 7 ]] || fail "release_evidence_unconfigured_command $rc"
ok release_evidence_unconfigured_command

ev_reset
ev_json "$iss" "$ev_t" "$ev_t" "$ev_f" "$ev_f" "$ev_full" 0 PASS
ev_expect issue_local_gate_valid valid issue-local-gate complete_full_gate_pass
line "PATH: $iss"
ev_json "$iss" "$ev_t" "$ev_t" "$ev_f" "$ev_f" "$ev_full" 1 FAIL
ev_expect issue_local_gate_failed failed issue-local-gate gate_failed
ev_json "$iss" "$ev_x" "$ev_x" "$ev_f" "$ev_f" "$ev_full" 0 PASS
ev_expect issue_local_gate_stale stale issue-local-gate tree_mismatch

ev_reset
ev_runrec "$ver" "$ev_t" "$ev_t" "$ev_f" "$ev_f" 0 PASS local_required
ev_expect verifier_valid valid issue-verifier complete_full_gate_pass
line "PATH: $ver/full-gate-run.md"; line "TREE: $ev_t"
for decision in selective_only core_gate_only; do
  ev_runrec "$ver" "$ev_t" "$ev_t" "$ev_f" "$ev_f" 0 PASS "$decision"
  ev_expect "verifier_$decision" incomplete issue-verifier selective_decision
done
ev_runrec "$ver" "$ev_t" "$ev_t" "$ev_f" "$ev_f" 0 PASS deferred_to_ci
ev_expect verifier_deferred incomplete issue-verifier decision_not_full
ev_runrec "$ver" "$ev_t" "$ev_t" "$ev_f" "$ev_f" 0 PASS ''
ev_expect verifier_no_policy incomplete issue-verifier missing_decision
ev_runrec "$ver" "$ev_t" "$ev_t" "$ev_f" "$ev_f" 0 PASS local_required
printf 'FULL_GATE_DECISION: selective_only\n' >> "$ver/full-gate.md"
ev_expect verifier_duplicate_decision incomplete issue-verifier malformed_decision
ev_runrec "$ver" "$ev_t" "$ev_t" "$ev_f" "$ev_f" 1 FAIL local_required
ev_expect verifier_failed failed issue-verifier gate_failed
ev_runrec "$ver" "$ev_t" "$ev_t" "$ev_f" "$ev_f" 0 BLOCKED local_required
ev_expect verifier_blocked incomplete issue-verifier result_not_pass
ev_runrec "$ver" "$ev_x" "$ev_x" "$ev_f" "$ev_f" 0 PASS local_required
ev_expect verifier_stale stale issue-verifier tree_mismatch
ev_runrec "$ver" "$ev_t" "$ev_x" "$ev_f" "$ev_f" 7 DRIFT local_required
ev_expect verifier_drift stale issue-verifier tree_drift
ev_runrec "$ver" "$ev_t" "$ev_t" "$ev_f" "$ev_f" 0 PASS local_required
printf 'TREE: %s\n' "$ev_t" >> "$ver/full-gate-run.md"
ev_expect verifier_duplicate_field incomplete issue-verifier malformed_record
ev_runrec "$ver" "$ev_t" "$ev_t" "$ev_f" "$ev_f" 0 PASS local_required
sed -i '/^FULL_GATE_RUN: /d' "$ver/full-gate-run.md"
ev_expect verifier_no_header incomplete issue-verifier malformed_record
ev_runrec "$ver" "$ev_t" "$ev_t" "$ev_f" "$ev_f" 0 PASS local_required
sed -i '/^EXIT_CODE: /d' "$ver/full-gate-run.md"
ev_expect verifier_missing_exit incomplete issue-verifier missing_fields

# Best record: valid > failed > incomplete > stale; equal class: newest wins.
ev_reset
ev_json "$rel" "$ev_x" "$ev_x" "$ev_f" "$ev_f" "$ev_full" 0 PASS
ev_runrec "$ver" "$ev_t" "$ev_t" "$ev_f" "$ev_f" 0 PASS local_required
ev_expect best_valid_over_stale valid issue-verifier complete_full_gate_pass
ev_runrec "$ver" "$ev_t" "$ev_t" "$ev_f" "$ev_f" 0 PASS selective_only
ev_json "$iss" "$ev_t" "$ev_t" "$ev_f" "$ev_f" "$ev_full" 1 FAIL
ev_expect best_failed_over_incomplete failed issue-local-gate gate_failed
rm -f -- "$iss"; rm -rf -- "${ver:?}"
ev_json "$rel" "$ev_x" "$ev_x" "$ev_f" "$ev_f" "$ev_full" 0 PASS
ev_json "$iss" "$ev_t" "$ev_t" "$ev_x" "$ev_x" "$ev_full" 0 PASS
touch -d @1000000000 -- "$rel"; touch -d @2000000000 -- "$iss"
ev_expect best_newest_stale stale issue-local-gate fingerprint_mismatch
touch -d @2000000000 -- "$rel"; touch -d @1000000000 -- "$iss"
ev_expect best_newest_stale_release stale release tree_mismatch

# Read-only: the evidence root and the fixture repository stay unchanged.
ev_reset
ev_json "$rel" "$ev_t" "$ev_t" "$ev_f" "$ev_f" "$ev_full" 0 PASS
ev_runrec "$ver" "$ev_t" "$ev_t" "$ev_f" "$ev_f" 0 PASS local_required
ev_before="$(cd -- "$ev_root" && find . -print | sort && cat release/* issue-7/verification-1.d/*)"
repo_before="$(git -C "$repo" status --porcelain --ignored)"
ev_run > /dev/null
[[ "$(cd -- "$ev_root" && find . -print | sort && cat release/* issue-7/verification-1.d/*)" == "$ev_before" ]] || fail release_evidence_wrote
[[ "$(git -C "$repo" status --porcelain --ignored)" == "$repo_before" ]] || fail release_evidence_repo_changed
grep -nE 'git (fetch|push|pull|ls-remote)|gh ' <(sed -n '/^release_evidence() {/,/^}/p' "$policy") && fail release_evidence_network
ok release_evidence_read_only

for args in \
  "--tree $ev_t --fingerprint $ev_f --evidence-root $ev_root" \
  "--candidate $ev_c --tree $ev_t --fingerprint $ev_f --evidence-root $ev_root --tree $ev_t" \
  "--candidate xyz --tree $ev_t --fingerprint $ev_f --evidence-root $ev_root" \
  "--candidate $ev_c --tree $ev_t --fingerprint short --evidence-root $ev_root" \
  "--candidate $ev_c --tree $ev_t --fingerprint $ev_f --evidence-root $ev_root --unknown q" \
  "--candidate $ev_c --tree $ev_t --fingerprint $ev_f --evidence-root"; do
  read -r -a words <<< "$args"
  bash "$policy" -C "$repo" release-evidence "${words[@]}" >/dev/null 2>&1 && rc=0 || rc=$?
  [[ "$rc" == 64 ]] || fail "release_evidence_usage $args: $rc"
done
bash "$policy" -C "$repo" bogus >/dev/null 2>&1 && rc=0 || rc=$?
[[ "$rc" == 64 ]] || fail "unknown_command_usage $rc"
grep -q 'release-evidence --candidate' <(bash "$policy" 2>&1 || true) || fail release_evidence_usage_line
ok release_evidence_usage
