#!/usr/bin/env bash
# Fixture-only timing test for tests/timing/verify-tasks-timing.sh.
# Run from anywhere:
#   bash plugins/issue-workflow/tests/test-verify-tasks-timing.sh
# issue-workflow: serial-only (wall-clock saving assertion; parallel-gate load skews it)
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
tool="$plugin_root/tests/timing/verify-tasks-timing.sh"
[[ -x $tool ]] || { echo "$tool must exist and be executable" >&2; exit 1; }
fail_fast_tool="$plugin_root/tests/timing/fail-fast-ab.sh"
[[ -x $fail_fast_tool ]] || { echo "$fail_fast_tool must exist and be executable" >&2; exit 1; }

tmp="$(fixture_tmpdir claude-verify-tasks-timing-test)"
trap 'rm -rf "${tmp:?}" || true' EXIT
export CLAUDE_ISSUE_VERIFY_TASK_JOBS=4

{
  printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n'
  printf '|---|---|---|---|---|---|\n'
  for i in 1 2 3 4; do
    printf '| sleep%s | sleep%s | command | sleep 3 | - | no |\n' "$i" "$i"
  done
} >"$tmp/tasks.md"

failures=0
fail() { printf 'FAIL: %s\n' "$*" >&2; failures=$((failures + 1)); }
pass() { printf 'ok: %s\n' "$*"; }

rc=0
bash "$tool" --tasks "$tmp/tasks.md" --jobs 4 --json "$tmp/result.json" >"$tmp/stdout" 2>"$tmp/stderr" </dev/null || rc=$?
[[ $rc == 0 ]] && pass 'timing exit 0' || fail "timing exit $rc: $(cat "$tmp/stderr")"

line="$(cat "$tmp/stdout")"
[[ $(wc -l <"$tmp/stdout" | tr -d ' ') == 1 ]] && pass 'one JSON line' || fail 'expected one stdout line'
json_pattern='^\{"platform":"[^"]+","before":\{"ms":[0-9]+,"exit":[0-9]+\},"after":\{"ms":[0-9]+,"exit":[0-9]+,"jobs":[0-9]+\}\}$'
if [[ $line =~ $json_pattern ]]; then
  pass 'all JSON keys and numeric values'
else
  fail "JSON shape: $line"
fi

before_ms="$(printf '%s\n' "$line" | sed -nE 's/.*"before":\{"ms":([0-9]+),.*/\1/p')"
before_exit="$(printf '%s\n' "$line" | sed -nE 's/.*"before":\{"ms":[0-9]+,"exit":([0-9]+)\}.*/\1/p')"
after_ms="$(printf '%s\n' "$line" | sed -nE 's/.*"after":\{"ms":([0-9]+),.*/\1/p')"
after_exit="$(printf '%s\n' "$line" | sed -nE 's/.*"after":\{"ms":[0-9]+,"exit":([0-9]+),.*/\1/p')"
after_jobs="$(printf '%s\n' "$line" | sed -nE 's/.*"jobs":([0-9]+)\}\}$/\1/p')"
[[ $before_exit == 0 && $after_exit == 0 ]] && pass 'both runner exits 0' || fail "runner exits $before_exit/$after_exit"
[[ $before_ms =~ ^[0-9]+$ && $before_ms -ge 3500 ]] && pass 'serial run at least 3500 ms' || fail "before.ms=$before_ms"
[[ $after_ms =~ ^[0-9]+$ && $before_ms =~ ^[0-9]+$ && $after_ms -lt $before_ms ]] && pass 'parallel run faster' || fail "after.ms=$after_ms before.ms=$before_ms"
[[ $before_ms =~ ^[0-9]+$ && $after_ms =~ ^[0-9]+$ && $((before_ms - after_ms)) -ge 2000 ]] && pass 'parallel run saves at least 2000 ms' || fail "before.ms=$before_ms after.ms=$after_ms saving=$((before_ms - after_ms)) ms"
[[ $after_jobs == 4 ]] && pass 'effective jobs 4' || fail "after.jobs=$after_jobs"
[[ -f $tmp/result.json && $(cat "$tmp/result.json") == "$line" ]] && pass '--json matches stdout' || fail '--json differs from stdout'

for args in '--bogus' '--jobs 0'; do
  rc=0
  # shellcheck disable=SC2086
  bash "$tool" $args >"$tmp/usage.out" 2>&1 </dev/null || rc=$?
  [[ $rc == 64 ]] && pass "usage '$args' exit 64" || fail "usage '$args' exit $rc"
done

rc=0
bash "$fail_fast_tool" --runs 1 --unit-ms 1 --jobs 4 --json "$tmp/fail-fast.json" \
  >"$tmp/fail-fast.stdout" 2>"$tmp/fail-fast.stderr" </dev/null || rc=$?
[[ $rc == 0 ]] && pass 'fail-fast A/B smoke exit 0' || fail "fail-fast A/B exit $rc: $(cat "$tmp/fail-fast.stderr")"
[[ $(wc -l <"$tmp/fail-fast.stdout" | tr -d ' ') == 1 ]] && pass 'fail-fast A/B one JSON line' || fail 'fail-fast A/B expected one stdout line'
if jq -e '
  (.off.runs | length) == 1 and (.on.runs | length) == 1 and
  (.off.runs[0] | has("total_wall_ms") and has("parallel_span_ms") and has("serial_ms") and has("critical_path_ms")) and
  (.on.runs[0] | has("total_wall_ms") and has("parallel_span_ms") and has("serial_ms") and has("critical_path_ms")) and
  (.off.median_ms != null) and (.off.p95_ms != null) and
  (.on.median_ms != null) and (.on.p95_ms != null) and
  (.saving_ms | type == "number") and (.saving_pct | type == "number") and
  .verdict_equal == true and .not_run.count > 0 and
  (.not_run.ids | length) == .not_run.count and
  .revert_flag == "CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST"
' "$tmp/fail-fast.stdout" >/dev/null; then
  pass 'fail-fast A/B JSON keys, equal verdicts, and lost breadth'
else
  fail "fail-fast A/B JSON: $(cat "$tmp/fail-fast.stdout")"
fi
[[ -f $tmp/fail-fast.json && $(cat "$tmp/fail-fast.json") == "$(cat "$tmp/fail-fast.stdout")" ]] && pass 'fail-fast A/B --json matches stdout' || fail 'fail-fast A/B --json differs from stdout'

if (( failures > 0 )); then
  echo "test-verify-tasks-timing: $failures failure(s)" >&2
  exit 1
fi
echo 'test-verify-tasks-timing: all passed'
