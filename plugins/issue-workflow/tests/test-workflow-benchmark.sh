#!/usr/bin/env bash
set -euo pipefail

plugin_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
bench="$plugin_root/tests/timing/workflow-benchmark.sh"
fixtures="$plugin_root/tests/fixtures/benchmark"
tmp=$(fixture_tmpdir workflow-benchmark-test)
trap 'rm -rf "$tmp"' EXIT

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
printf 'all workflow-benchmark tests passed\n'
