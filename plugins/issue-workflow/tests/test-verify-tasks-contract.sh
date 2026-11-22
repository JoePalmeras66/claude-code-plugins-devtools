#!/usr/bin/env bash
# Issue #122: verification task contract pins.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures + 1)); }
has() {
  local file="$1" label="$2" needle="$3"
  if [[ -f "$file" ]] && grep -Fq -- "$needle" "$file"; then
    pass "$label"
  else
    fail "$label: $(basename "$file") lacks: $needle"
  fi
}

role="$plugin_root/roles/acceptance-verifier.md"
adapter="$plugin_root/agents/acceptance-verifier.md"
for verifier in "$role" "$adapter"; do
  name="${verifier#"$plugin_root/"}"
  for needle in \
    'verify-tasks.sh run' \
    'aggregate.md' \
    'CLAUDE_ISSUE_VERIFY_TASK_JOBS' \
    'CLAUDE_ISSUE_VERIFY_TASK_PARALLEL' \
    'CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST' \
    'not_run_due_to_fail_fast' \
    'FAIL_FAST_NOT_RUN' \
    'never stops at its first' \
    'A fixed attempt needs a fresh verifier run with all tasks; never reuse not-run evidence.' \
    'never outweighed' \
    'carries no verdict' \
    'Browser calls are strictly sequential' \
    'exactly once'; do
    has "$verifier" "$name: $needle" "$needle"
  done
done

# Issue #404: skill-loading precheck is diagnostic and precedes task verification.
for verifier in "$role" "$adapter"; do
  name="${verifier#"$plugin_root/"}"
  for needle in 'skill-budget.sh precheck' '--precheck' 'never counts as PASS'; do
    has "$verifier" "$name: $needle" "$needle"
  done
  if awk 'index($0, "skill-budget.sh precheck") && !precheck { precheck = NR }
          index($0, "verify-tasks.sh run --tasks") && !task_run { task_run = NR }
          END { exit !(precheck && task_run && precheck < task_run) }' "$verifier"; then
    pass "$name: precheck precedes verify-tasks.sh run --tasks"
  else
    fail "$name: precheck precedes verify-tasks.sh run --tasks"
  fi
done

# Issue #292: verify-tasks.sh wait is the only waiting path.
for verifier in "$role" "$adapter"; do
  name="${verifier#"$plugin_root/"}"
  for needle in 'verify-tasks.sh wait' 'is the only waiting path'; do
    has "$verifier" "$name: $needle" "$needle"
  done
done

# Issue #292: every role contract and adapter forbids self-built wait or spin loops.
wait_rule='never write your own sleep, wait or polling loop'
contracts_seen=0
for contract in "$plugin_root"/roles/*.md "$plugin_root"/agents/*.md; do
  [[ -f $contract ]] || continue
  contracts_seen=$((contracts_seen + 1))
  has "$contract" "${contract#"$plugin_root/"}: no-wait-loop rule" "$wait_rule"
done
if (( contracts_seen == 16 )); then pass 'no-wait-loop rule checked in 8 roles and 8 adapters'
else fail "no-wait-loop rule checked in 8 roles and 8 adapters (saw $contracts_seen)"; fi
rule_tmp="$(fixture_tmpdir claude-verify-tasks-contract)"
trap 'rm -rf "$rule_tmp"' EXIT
grep -vF -- "$wait_rule" "$role" > "$rule_tmp/stripped.md" || true
if ( failures=0; has "$rule_tmp/stripped.md" 'stripped copy' "$wait_rule" >/dev/null 2>&1; exit "$failures" ); then
  fail 'no-wait-loop check rejects a contract without the rule'
else
  pass 'no-wait-loop check rejects a contract without the rule'
fi

adapter_body_matches_role() {
  local file="$1" closing
  closing="$(awk '{ sub(/\r$/, ""); if ($0 == "---" && ++delimiters == 2) { print NR; exit } }' "$file")"
  [[ -n $closing ]] &&
    [[ -z "$(sed -n "$((closing + 1))p" "$file" | tr -d '\r')" ]] &&
    diff -q <(tr -d '\r' < "$role") <(tail -n +"$((closing + 2))" "$file" | tr -d '\r') >/dev/null
}

if adapter_body_matches_role "$adapter"; then
  pass 'role and adapter bodies match after frontmatter'
else
  fail 'role and adapter bodies match after frontmatter'
fi

cp "$adapter" "$rule_tmp/changed-body.md"
printf '\nbody differs\n' >> "$rule_tmp/changed-body.md"
if adapter_body_matches_role "$rule_tmp/changed-body.md"; then
  fail 'role and adapter body check rejects a changed body'
else
  pass 'role and adapter body check rejects a changed body'
fi

for planner in "$plugin_root/roles/issue-planner.md" "$plugin_root/agents/issue-planner.md"; do
  has "$planner" "${planner#"$plugin_root/"}: depends marker" '`depends` marker'
done

# Issue #332: runner-events contract and the verifier's events/timing outputs.
events_contract="$plugin_root/runner-events-contract.md"
for needle in \
  '"iw.runner-event"' \
  '`version` | `1`' \
  '"iw.runner-timing"' \
  'Statuses are `PASS`, `FAIL`, `BLOCKED`, `TERM`, `INT` and `TIMEOUT`; the report adds `NOT_STARTED` and `MISSING_END`.' \
  'Only `PASS` is a pass: `FAIL`, `BLOCKED`, `TERM`, `INT`, `TIMEOUT`, `NOT_STARTED` and `MISSING_END` are never PASS.' \
  'No command, argument or stdout/stderr content or length is ever copied into an event or the report' \
  'they never decide whether a gate passed'; do
  has "$events_contract" "runner-events-contract.md: $needle" "$needle"
done
for needle in 'FAIL_FAST' 'fail_fast'; do
  has "$events_contract" "runner-events-contract.md: $needle" "$needle"
done

for verifier in "$role" "$adapter"; do
  name="${verifier#"$plugin_root/"}"
  for needle in \
    '`verification-<attempt>.d/events/`' \
    '`verification-<attempt>.d/timing.json`' \
    '- `events/`: the `iw.runner-event` JSONL run directory written by `verify-tasks.sh`' \
    '- `timing.json`: the `iw.runner-timing` report written by `verify-tasks.sh`' \
    'its `verify-tasks: events=<run dir> timing=<out-dir>/timing.json total_wall_ms=<n>` line'; do
    has "$verifier" "$name: $needle" "$needle"
  done
done

readme="$plugin_root/README.md"
for needle in \
  'CLAUDE_ISSUE_VERIFY_TASK_PARALLEL' \
  'CLAUDE_ISSUE_VERIFY_TASK_JOBS' \
  'CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST' \
  'Parallel verification tasks' \
  'verify-tasks.sh' \
  'verify-tasks.sh wait' \
  'bash plugins/issue-workflow/tests/test-verify-tasks.sh' \
  'bash plugins/issue-workflow/tests/test-verify-tasks-contract.sh' \
  'bash plugins/issue-workflow/tests/test-verify-tasks-timing.sh' \
  'tests/timing/verify-tasks-timing.sh'; do
  has "$readme" "README.md: $needle" "$needle"
done

architecture="$plugin_root/workflow-architecture.md"
for needle in 'verify-tasks.sh' 'aggregate.md'; do
  has "$architecture" "workflow-architecture.md: $needle" "$needle"
done

inventory_contract="$plugin_root/test-inventory-contract.md"
for needle in \
  'verify-tasks: shared_evidence=on groups=<g> members=<m>' \
  'verify-tasks: shared_evidence=off' \
  'SHARED: <members>'; do
  has "$inventory_contract" "test-inventory-contract.md: $needle" "$needle"
done

for script in \
  scripts/verify-tasks.sh \
  tests/test-verify-tasks.sh \
  tests/test-verify-tasks-contract.sh \
  tests/test-verify-tasks-timing.sh \
  tests/timing/verify-tasks-timing.sh; do
  if [[ "$(git -C "$plugin_root" ls-files -s "$script" | cut -d' ' -f1)" == 100755 ]]; then
    pass "$script is executable in git"
  else
    fail "$script is executable in git"
  fi
done

if (( failures > 0 )); then
  printf '%s test(s) failed\n' "$failures" >&2
  exit 1
fi
printf 'test-verify-tasks-contract: all tests passed\n'
