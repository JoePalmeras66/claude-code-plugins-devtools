#!/usr/bin/env bash
# Check the required skill-loading scenarios, then let skill-budget.sh decide
# the loading budgets. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-skill-loading.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
fixture="$plugin_root/tests/fixtures/skill-loading/scenarios.json"

failures=0
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures + 1)); }

if command -v jq >/dev/null 2>&1; then
  for required in approve-plan-rejected approve-single-pass auto-single-pass auto-packages-fix \
    develop-auto-full atomic-approve atomic-auto-full setup-full; do
    present="$(jq -r --arg n "$required" '.scenarios | any(.name == $n)' "$fixture" | tr -d '\r')"
    [[ $present == true ]] || fail "missing scenario $required"
  done
else
  fail 'jq required'
fi

base_rev="$(git -C "$plugin_root" merge-base HEAD origin/develop 2>/dev/null)" || base_rev=''
base_rev="${base_rev//$'\r'/}"
base_args=()
[[ -z $base_rev ]] || base_args=(--base-rev "$base_rev")

if output="$(bash "$plugin_root/scripts/skill-budget.sh" check "${base_args[@]}" 2>&1)"; then
  :
else
  fail 'skill-budget.sh check failed'
fi
output="${output//$'\r'/}"
[[ -z $output ]] || printf '%s\n' "$output"
grep -q '^skill-loading: ' <<< "$output" || fail 'skill-budget.sh check printed no skill-loading line'

if (( failures > 0 )); then
  printf 'test-skill-loading: %d failure(s)\n' "$failures" >&2
  exit 1
fi
printf 'test-skill-loading: all tests passed\n'
