#!/usr/bin/env bash
# Fixture-only timing test for tests/timing/verify-tasks-timing.sh.
# Run from anywhere:
#   bash plugins/issue-workflow/tests/test-verify-tasks-timing.sh
# issue-workflow: serial-only (the fixture uses a parallel start barrier)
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

cat >"$tmp/sleeper.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${CLAUDE_ISSUE_VERIFY_TASK_PARALLEL:-off} == on ]]; then
  : >"$1/ready-$2"
  deadline=$((SECONDS + 120))
  until [[ $(find "$1" -maxdepth 1 -name 'ready-*' | wc -l) -eq 4 ]]; do
    (( SECONDS < deadline )) || exit 1
    sleep 0.1
  done
fi
sleep 3
EOF

{
  printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n'
  printf '|---|---|---|---|---|---|\n'
  for i in 1 2 3 4; do
    printf '| sleep%s | sleep%s | command | bash %s/sleeper.sh %s %s | - | no |\n' "$i" "$i" "$tmp" "$tmp" "$i"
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
[[ $before_ms =~ ^[1-9][0-9]*$ && $after_ms =~ ^[1-9][0-9]*$ ]] && pass 'both reported durations are positive integers' || fail "reported durations before.ms=$before_ms after.ms=$after_ms"
[[ $before_ms =~ ^[0-9]+$ && $before_ms -ge 3500 ]] && pass 'serial run at least 3500 ms' || fail "before.ms=$before_ms"
timing_work="$(sed -n 's/^verify-tasks-timing: logs in //p' "$tmp/stderr" | tail -n 1)"
if [[ -f $timing_work/after/timing.json ]] && jq -e '
  [.tasks[] | select(.status == "PASS" and (.start_ms | type) == "number" and (.end_ms | type) == "number")] as $tasks
  | ($tasks | length) == 4 and (($tasks | map(.start_ms) | max) < ($tasks | map(.end_ms) | min))
' "$timing_work/after/timing.json" >/dev/null; then
  pass 'parallel tasks overlap'
else
  fail 'parallel tasks did not overlap'
fi
if [[ -f $timing_work/after/timing.json ]] && jq -e '
  [.tasks[] | select(.status == "PASS" and (.active_ms | type) == "number")] as $tasks
  | ($tasks | length) == 4 and
    (($tasks | map(.active_ms) | add) - (($tasks | map(.end_ms) | max) - ($tasks | map(.start_ms) | min)) >= 2000)
' "$timing_work/after/timing.json" >/dev/null; then
  pass 'parallel task overlap saves at least 2000 ms of work span'
else
  fail 'parallel task overlap saved less than 2000 ms of work span'
fi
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

shared_tool="$plugin_root/tests/timing/shared-evidence-ab.sh"
[[ -x $shared_tool ]] && pass 'shared evidence A/B executable' || fail 'shared evidence A/B must be executable'
rc=0
bash "$shared_tool" --runs 3 --jobs 4 --command true --out "$tmp/se.json" \
  >"$tmp/se.stdout" 2>"$tmp/se.stderr" </dev/null || rc=$?
[[ $rc == 0 ]] && grep -qx 'PARITY: ok' "$tmp/se.stdout" && pass 'shared evidence A/B parity exit 0' || fail "shared evidence A/B exit $rc: $(cat "$tmp/se.stderr")"
if [[ -f $tmp/se.json ]] && jq -e '
  .runs == 3 and .jobs == 4 and .command == "true" and .parity == "ok" and
  (.snapshot.head | type == "string") and (.snapshot.dirty | type == "boolean") and
  (.modes.off.runs_ms | length) == 3 and (.modes.on.runs_ms | length) == 3 and
  (.modes.off.median_ms | type == "number") and (.modes.on.median_ms | type == "number") and
  (.modes.off.p95_ms | type == "number") and (.modes.on.p95_ms | type == "number") and
  .modes.off.executions == 4 and .modes.on.executions == 1 and
  (.modes.off.task_ms_sums | length) == 3 and (.modes.on.task_ms_sums | length) == 3
' "$tmp/se.json" >/dev/null; then
  pass 'shared evidence A/B JSON timing, executions, and parity'
else
  fail 'shared evidence A/B JSON fields'
fi
rc=0
bash "$shared_tool" --runs 2 --jobs 4 --command true --out "$tmp/rejected.json" \
  >"$tmp/rejected.stdout" 2>"$tmp/rejected.stderr" </dev/null || rc=$?
[[ $rc == 64 ]] && pass 'shared evidence A/B rejects fewer than three runs' || fail "shared evidence A/B --runs 2 exit $rc"

timing_dir="$plugin_root/timing"
shared_md="$timing_dir/shared-evidence.md"
shared_json="$timing_dir/shared-evidence.json"
fanout_md="$timing_dir/selective-fanout-395.md"
if [[ -f $shared_md ]] && grep -Fqx 'PARITY: ok' "$shared_md"; then
  pass 'measured shared evidence markdown parity'
else
  fail 'measured shared evidence markdown parity'
fi
recorded_runs="$(sed -nE 's/^Runs per mode: ([0-9]+)$/\1/p' "$shared_md" 2>/dev/null | head -n 1 || true)"
[[ $recorded_runs =~ ^[0-9]+$ ]] && (( 10#$recorded_runs >= 3 )) && pass 'measured shared evidence runs per mode' || fail 'measured shared evidence runs per mode'
if [[ -f $shared_json ]] && jq -e '.parity == "ok" and .runs >= 3 and .modes.off.executions == 4 and .modes.on.executions == 1' "$shared_json" >/dev/null; then
  pass 'measured shared evidence JSON parity and executions'
else
  fail 'measured shared evidence JSON parity and executions'
fi
if [[ -f $fanout_md ]] && grep -Fq '72/80' "$fanout_md" && grep -Fqx 'DECISION: no-narrowing' "$fanout_md"; then
  pass 'selective fanout baseline and decision'
else
  fail 'selective fanout baseline and decision'
fi

if (( failures > 0 )); then
  echo "test-verify-tasks-timing: $failures failure(s)" >&2
  exit 1
fi
echo 'test-verify-tasks-timing: all passed'
