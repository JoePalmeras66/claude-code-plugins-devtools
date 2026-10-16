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
    'never outweighed' \
    'carries no verdict' \
    'Browser calls are strictly sequential' \
    'exactly once'; do
    has "$verifier" "$name: $needle" "$needle"
  done
done

if [[ "$(sed -n '8p' "$adapter" | tr -d '\r')" == '---' &&
      -z "$(sed -n '9p' "$adapter" | tr -d '\r')" ]] &&
   diff -q <(tr -d '\r' < "$role") <(tail -n +10 "$adapter" | tr -d '\r') >/dev/null; then
  pass 'role and adapter bodies match after frontmatter'
else
  fail 'role and adapter bodies match after frontmatter'
fi

for planner in "$plugin_root/roles/issue-planner.md" "$plugin_root/agents/issue-planner.md"; do
  has "$planner" "${planner#"$plugin_root/"}: depends marker" '`depends` marker'
done

readme="$plugin_root/README.md"
for needle in \
  'CLAUDE_ISSUE_VERIFY_TASK_PARALLEL' \
  'CLAUDE_ISSUE_VERIFY_TASK_JOBS' \
  'Parallel verification tasks' \
  'verify-tasks.sh' \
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
