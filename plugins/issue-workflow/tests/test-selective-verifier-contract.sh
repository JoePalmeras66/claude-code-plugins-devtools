#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"

failures=0
has() {
  local file="$1" needle="$2"
  if grep -Fq -- "$needle" "$file"; then
    printf 'ok - %s: %s\n' "${file#"$plugin_root/"}" "$needle"
  else
    printf 'not ok - %s lacks %s\n' "${file#"$plugin_root/"}" "$needle" >&2
    failures=$((failures + 1))
  fi
}

for verifier in "$plugin_root/roles/acceptance-verifier.md" "$plugin_root/agents/acceptance-verifier.md"; do
  for needle in 'change-impact.sh select' 'selective-tasks.sh build' 'selective-tasks.sh check' \
    'SELECTION_VERDICT: PASS' 'selection.md' 'not_selected' 'ALWAYS-' \
    'full-gate-policy.sh decide' 'full-gate.md' 'FULL_GATE_DECISION:' \
    'LOCAL_FULL_GATE: PASS' 'required_ci_unreliable' 'config_changed' \
    'CLAUDE_ISSUE_SELECTIVE_MODE' 'selective-shadow.sh compare' \
    'shadow.md' 'shadow-tasks.md' 'gate-dedup.sh prove'     'gate-dedup.sh reconcile' 'dedup-evidence.md' 'PENDING_FULL_GATE'     'CLAUDE_ISSUE_GATE_DEDUP' 'never deferred' 'BLOCKED not_executed'     'core-gate.sh evaluate' 'full-gate-policy.sh core-decide'     'core_gate_only' 'diagnostic_full_gate' 'DIAGNOSTIC_FULL_GATE:'     'GATING_FAILURE:' 'CLAUDE_ISSUE_CORE_GATE_MODE'; do
    has "$verifier" "$needle"
  done
done
for verifier in "$plugin_root/roles/acceptance-verifier.md" "$plugin_root/agents/acceptance-verifier.md"; do
  for needle in \
    'selection-report.sh explain --selection <REPORT .d>/selection-raw.md --inventory <inv> --tasks <REPORT .d>/tasks.md --out <REPORT .d>/selection-report.md' \
    'The explanation is diagnostic only: exit 3 is recorded in `commands.md` and never changes `tasks.md`, the selection, a criterion, or `VERIFICATION:`.' \
    'CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE=on' \
    'keep one `evidence.md` row per AC referencing that AC' \
    'Mark a criterion `PASS` only when that AC' \
    '`BLOCKED shared_fingerprint_drift` and `BLOCKED shared_leader_blocked` are never `PASS`'; do
    has "$verifier" "$needle"
  done
done
has "$plugin_root/scripts/config.sh" 'CLAUDE_ISSUE_TEST_INVENTORY'
has "$plugin_root/README.md" 'CLAUDE_ISSUE_TEST_INVENTORY'
has "$plugin_root/scripts/config.sh" 'CLAUDE_ISSUE_RISK_PATHS'
has "$plugin_root/README.md" 'CLAUDE_ISSUE_RISK_PATHS'
has "$plugin_root/scripts/config.sh" 'selective_mode'
has "$plugin_root/README.md" 'CLAUDE_ISSUE_SELECTIVE_MODE'
has "$plugin_root/scripts/config.sh" 'CLAUDE_ISSUE_GATE_DEDUP'
has "$plugin_root/README.md" 'CLAUDE_ISSUE_GATE_DEDUP'
has "$plugin_root/scripts/config.sh" 'CLAUDE_ISSUE_CORE_GATE_MODE'
has "$plugin_root/scripts/config.sh" 'CLAUDE_ISSUE_CORE_GATE_MANIFEST'
has "$plugin_root/README.md" 'CLAUDE_ISSUE_CORE_GATE_MODE'
has "$plugin_root/README.md" 'CLAUDE_ISSUE_CORE_GATE_MANIFEST'
has "$plugin_root/test-inventory-contract.md" '## Full-gate policy'
has "$plugin_root/test-inventory-contract.md" '## Full-gate deduplication'
has "$plugin_root/test-inventory-contract.md" '## Core integration gate'
has "$plugin_root/test-inventory-contract.md" '## Shadow mode and rollout'

if bash "$plugin_root/scripts/roles.sh" check-sync >/dev/null; then
  printf 'ok - roles.sh check-sync\n'
else
  printf 'not ok - roles.sh check-sync\n' >&2
  failures=$((failures + 1))
fi

(( failures == 0 )) || exit 1
printf 'test-selective-verifier-contract: all tests passed\n'
