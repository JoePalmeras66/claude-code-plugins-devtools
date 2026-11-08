#!/usr/bin/env bash
set -euo pipefail

plugin_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
bench="$plugin_root/tests/timing/workflow-benchmark.sh"
events="$plugin_root/scripts/runner-events.sh"
fixtures="$plugin_root/tests/fixtures/benchmark"
tmp=$(fixture_tmpdir workflow-benchmark-test)
trap 'rm -rf "$tmp"' EXIT
export TMPDIR="$tmp"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
run() {
  rc=0
  bash "$bench" "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
  tr -d '\r' <"$tmp/out" >"$tmp/clean"
  tr -d '\r' <"$tmp/err" >"$tmp/clean-err"
}
expect_rc() { [[ $rc -eq $1 ]] || fail "exit $rc, expected $1"; }
assert() { jq -e "$1" "$tmp/clean" >/dev/null || fail "JSON assertion: $1"; }

[[ -x $bench ]] || fail 'benchmark script is not executable'
if [[ $(git -C "$plugin_root" rev-parse --is-inside-work-tree 2>/dev/null || :) == true ]]; then
  repo_root=$(git -C "$plugin_root" rev-parse --show-toplevel)
  for path in \
    plugins/issue-workflow/tests/test-workflow-benchmark.sh \
    plugins/issue-workflow/tests/timing/workflow-benchmark.sh \
    plugins/issue-workflow/tests/fixtures/benchmark/after.json \
    plugins/issue-workflow/tests/fixtures/benchmark/baseline.json \
    plugins/issue-workflow/tests/fixtures/benchmark/regression.json \
    plugins/issue-workflow/tests/fixtures/benchmark/scenarios.json; do
    mode=$(git -C "$repo_root" ls-files -s -- "$path")
    [[ ${mode%% *} == 100755 ]] || fail "index mode for $path is not 100755"
  done
fi
run report "$fixtures/after.json"
expect_rc 0
assert '.schema == 1 and .scenarios["S1-single-no-browser"].runs == 3'
assert '.scenarios["S1-single-no-browser"].metrics.total == {values:[1340000,1375000,1410000],median:1375000,p95:1410000}'
assert '.scenarios["S4-fix-loop"].metrics.total.p95 | type == "number"'
report=$(<"$tmp/clean")
run report "$fixtures/after.json"
expect_rc 0
[[ $report == "$(<"$tmp/clean")" ]] || fail 'report output changed between runs'

mkdir "$tmp/directory"
jq -r 'keys[]' "$fixtures/after.json" | tr -d '\r' >"$tmp/ids"
while IFS= read -r id; do
  mkdir "$tmp/directory/$id"
  n=0
  while IFS= read -r summary; do
    n=$((n+1))
    printf '%s\n' "$summary" >"$tmp/directory/$id/$n.json"
  done < <(jq -c --arg id "$id" '.[$id][]' "$fixtures/after.json" | tr -d '\r')
done <"$tmp/ids"
run report "$tmp/directory"
expect_rc 0
[[ $report == "$(<"$tmp/clean")" ]] || fail 'directory and bundle reports differ'

jq 'with_entries(.value |= .[:2])' "$fixtures/after.json" >"$tmp/two.json"
run report "$tmp/two.json"
expect_rc 3
assert '.error == "too_few_values"'
jq 'del(.["S1-single-no-browser"])' "$fixtures/after.json" >"$tmp/mismatch.json"
run report "$tmp/mismatch.json"
expect_rc 5
assert '.error == "scenario_mismatch"'

# Four finished runs exercise the floored even-count median and nearest-rank p95.
jq '.["S1-single-no-browser"] += [.["S1-single-no-browser"][0]]' "$fixtures/after.json" >"$tmp/four.json"
run report "$tmp/four.json"
expect_rc 0
assert '.scenarios["S1-single-no-browser"].metrics.total == {values:[1340000,1340000,1375000,1410000],median:1357500,p95:1410000}'

run compare "$fixtures/baseline.json" "$fixtures/after.json"
expect_rc 0
assert '.checks | .fixLoop.met and .fullGateMinimum and .roleFullGateZero and .noDevServerNonUi and .noFewerChecks'
run compare "$fixtures/baseline.json" "$tmp/mismatch.json"
expect_rc 5

printf '[{"file":"a.sh","runs":3,"failedRuns":0}]\n' >"$tmp/suite-before.json"
printf '[{"file":"a.sh","runs":4,"failedRuns":0},{"file":"b.sh","runs":3,"failedRuns":0}]\n' >"$tmp/suite-after.json"
run compare "$fixtures/baseline.json" "$fixtures/after.json" --suite "$tmp/suite-before.json" "$tmp/suite-after.json"
expect_rc 0
assert '.suite.before == {files:1,runs:3,failedRuns:0} and .suite.after == {files:2,runs:7,failedRuns:0} and .checks.noFewerChecks'

run trend "$fixtures/baseline.json" "$fixtures/after.json"
expect_rc 0
assert '.trend == "ok" and (.warnings | length) == 0'
for from in baseline after; do
  run trend "$fixtures/$from.json" "$fixtures/regression.json"
  expect_rc 0
  assert '.trend == "regression" and (.warnings | length) > 0'
  jq -r '.warnings[]' "$tmp/clean" | tr -d '\r' >"$tmp/warnings"
  [[ $(<"$tmp/warnings") == "$(<"$tmp/clean-err")" ]] || fail "$from warning lines differ from verdict"
  [[ $(<"$tmp/clean-err") == *'WARN S1-single-no-browser total median '* ]] || fail "$from total median warning missing"
  run trend "$fixtures/$from.json" "$fixtures/regression.json" --strict
  expect_rc 4
done

run compare "$fixtures/baseline.json" "$fixtures/after.json" --suite "$plugin_root/timing/baseline-132.json" "$plugin_root/timing/after-132.json"
expect_rc 0
assert '.suite | type == "object"'
run report
expect_rc 64
run trend "$fixtures/after.json" "$fixtures/regression.json" --bogus
expect_rc 64

# AC1: event files are written in a different order from their fake timestamps.
export CLAUDE_ISSUE_RUNNER_FAKE_CLOCK="$tmp/clock"
clock() { printf '%s\n' "$1" >"$CLAUDE_ISSUE_RUNNER_FAKE_CLOCK"; }
. "$events"
clock 10000
runner_events_init "$tmp" parallel-gate
event_dir=$RUNNER_EVENTS_RUN_DIR
clock 10100; runner_event_queued B B parallel
clock 10500; runner_event_start B B parallel
clock 10000; runner_event_queued A A parallel
clock 10000; runner_event_start A A parallel
clock 11500; runner_event_end B B parallel 0 PASS 10500
clock 11000; runner_event_end A A parallel 0 PASS 10000
clock 12000; runner_events_finish 0 PASS
clock 12200
bash "$events" report "$event_dir" >"$tmp/timing-output" || fail 'runner event report failed'
tr -d '\r' <"$tmp/timing-output" >"$tmp/timing-clean"
jq -e '.total_wall_ms == 2000 and .parallel_span_ms == 1500 and ([.active_ms[]] | add) == 2000' "$tmp/timing-clean" >/dev/null || fail 'fake event timing is wrong'
printf '{"status":"completed"}\n' >"$tmp/run.json"
run attach "$tmp/run.json" --timing "$event_dir/timing.json" --wait-mode event --config fake-clock --head aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
expect_rc 0
jq -e '.verifier.schema == "iw.verifier-bench" and .verifier.version == 1 and .verifier.spawn == null' "$tmp/clean" >/dev/null || fail 'attach lost verifier fields'
jq -cn --slurpfile r "$tmp/clean" '{"V1-verifier-gate":[$r[0],$r[0],$r[0]]}' >"$tmp/fake-set.json"
run report "$tmp/fake-set.json" --scenarios "$fixtures/verifier-scenarios.json"
expect_rc 0
assert '.scenarios["V1-verifier-gate"].verifier as $v | $v.status == "complete" and $v.result == "PASS" and $v.metrics.workerBusyMs.median == 1500 and $v.metrics.wallMs.median == 2000 and $v.metrics.criticalPathMs.median == 1500 and $v.metrics.workerBusyMs.median != 2000 and $v.metrics.workerBusyMs.median <= $v.metrics.wallMs.median and $v.criticalTests == ["B"]'
run report "$fixtures/verifier-after.json" --scenarios "$fixtures/verifier-scenarios.json"
expect_rc 0
assert '.scenarios["V1-verifier-gate"].verifier as $v | $v.status == "complete" and $v.metrics.workerBusyMs.median == 1500 and $v.metrics.wallMs.median == 9000 and $v.metrics.criticalPathMs.median == 1500 and $v.metrics.workerBusyMs.median != 2000 and $v.metrics.workerBusyMs.median <= $v.metrics.wallMs.median and $v.criticalTests == ["B"]'
cp "$tmp/out" "$tmp/verifier-report-first"
run report "$fixtures/verifier-after.json" --scenarios "$fixtures/verifier-scenarios.json"
expect_rc 0
cmp -s "$tmp/verifier-report-first" "$tmp/out" || fail 'verifier report changed bytes between runs'

# AC2: absent profiler data and unfinished events never become a PASS or zero.
run report "$tmp/fake-set.json" --scenarios "$fixtures/verifier-scenarios.json"
expect_rc 0
assert '.scenarios["V1-verifier-gate"].verifier as $v | $v.metrics.cpuMs == "unavailable" and $v.metrics.childProcesses == "unavailable" and $v.metrics.profilerOverheadPct == "unavailable"'
jq -c '.["V1-verifier-gate"][1].verifier.timing' "$fixtures/verifier-incomplete.json" | tr -d '\r' >"$tmp/incomplete-timing.json"
run attach "$tmp/run.json" --timing "$tmp/incomplete-timing.json"
expect_rc 0
jq -e '.verifier.spawn == null' "$tmp/clean" >/dev/null || fail 'absent profiler was not null'
jq -cn --slurpfile r "$tmp/clean" '{"V1-verifier-gate":[$r[0],$r[0],$r[0]]}' >"$tmp/incomplete-no-profiler.json"
run report "$tmp/incomplete-no-profiler.json" --scenarios "$fixtures/verifier-scenarios.json"
expect_rc 0
assert '.scenarios["V1-verifier-gate"].verifier as $v | $v.status == "incomplete" and $v.result == "incomplete" and $v.metrics.cpuMs == "unavailable" and $v.metrics.wallMs == "unavailable" and all($v.metrics[]; . != 0)'
run report "$fixtures/verifier-incomplete.json" --scenarios "$fixtures/verifier-scenarios.json"
expect_rc 0
assert '.scenarios["V1-verifier-gate"].verifier as $v | $v.status == "incomplete" and $v.result == "incomplete" and $v.result != "PASS"'
assert '.scenarios["V1-verifier-gate"].verifier as $v | $v.metrics.cpuMs == "unavailable" and $v.metrics.childProcesses == "unavailable"'
assert '.scenarios["V1-verifier-gate"].verifier as $v | $v.metrics.wallMs != 0 and $v.metrics.reportTailMs != 0 and all($v.metrics[]; . != 0)'

# AC3: legacy summaries still load, while absent verifier metrics are skipped.
for old in baseline after regression; do
  run report "$fixtures/$old.json"
  expect_rc 0
  assert '[.scenarios[].verifier.status] | all(. == "unavailable")'
done
jq --slurpfile v "$fixtures/verifier-after.json" '.["S1-single-no-browser"] |= map(. + {verifier:$v[0]["V1-verifier-gate"][0].verifier})' "$fixtures/after.json" >"$tmp/mixed.json"
run compare "$fixtures/baseline.json" "$tmp/mixed.json"
expect_rc 0
assert '.checks.sameTestList == "unavailable" and .checks.sameVerifierResult == "unavailable" and .scenarios["S1-single-no-browser"].verifier.workerBusyMs.median.deltaMs == null'
run trend "$fixtures/baseline.json" "$tmp/mixed.json"
expect_rc 0
assert '[.warnings[] | select(startswith("WARN S1-single-no-browser verifier."))] | length == 0'
run trend "$fixtures/verifier-before.json" "$fixtures/verifier-regression.json" --scenarios "$fixtures/verifier-scenarios.json"
expect_rc 0
assert '.trend == "regression" and .verifierDecision == "warn" and ([.warnings[] | select(startswith("WARN V1-verifier-gate verifier."))] | length) > 0'
[[ $(<"$tmp/clean-err") == *'WARN V1-verifier-gate verifier.'* ]] || fail 'verifier warning missing from stderr'
run trend "$fixtures/verifier-before.json" "$fixtures/verifier-regression.json" --scenarios "$fixtures/verifier-scenarios.json" --strict
expect_rc 0
assert '.verifierDecision == "warn"'
jq '.verifier.decision = "pilot"' "$plugin_root/timing/benchmark-budget.json" >"$tmp/pilot-budget.json"
run trend "$fixtures/verifier-before.json" "$fixtures/verifier-regression.json" --scenarios "$fixtures/verifier-scenarios.json" --budget "$tmp/pilot-budget.json" --strict
expect_rc 4
assert '.verifierDecision == "pilot" and .trend == "regression"'
jq 'del(.verifier)' "$plugin_root/timing/benchmark-budget.json" >"$tmp/old-budget.json"
run trend "$fixtures/verifier-before.json" "$fixtures/verifier-regression.json" --scenarios "$fixtures/verifier-scenarios.json" --budget "$tmp/old-budget.json"
expect_rc 0
assert '.verifierDecision == "warn"'

# AC4: malformed attach invocations are usage errors.
run attach
expect_rc 64
run attach "$tmp/run.json" --spawn-profile "$tmp/run.json"
expect_rc 64
run attach "$tmp/run.json" --wait-mode invalid
expect_rc 64
printf 'all workflow-benchmark tests passed\n'
