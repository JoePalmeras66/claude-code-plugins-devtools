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
