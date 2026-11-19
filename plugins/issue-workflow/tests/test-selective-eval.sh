#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

plugin_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
tmp="$(fixture_tmpdir selective-eval-test)"
trap 'rm -rf -- "$tmp"' EXIT
runner="$plugin_root/tests/timing/selective-eval.sh"
matrix="$plugin_root/tests/fixtures/selective-eval/matrix.json"
doc="$plugin_root/timing/selective-shadow.md"
fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }

bash "$runner" run --out-dir "$tmp/first" || fail 'evaluation run'
bash "$runner" report --out-dir "$tmp/first" --format json > "$tmp/report.json" || fail 'JSON report'
bash "$runner" report --out-dir "$tmp/first" --format md > "$tmp/report.md" || fail 'Markdown report'
jq -e '
  .families == ["java","js-ts","python","rust","shell-internal"] and
  .kinds == ["cross-domain","direct","flake","missing-metadata","negative","shared","transitive","unknown"] and
  .criticalFalseNegatives == 0 and .falseNegatives == 0 and
  .undetectedMutations == 0 and .detectedMutations > 0 and
  .unexpectedVerdicts == 0 and .fullGateRuns == .shadowRuns and
  (all(.cases[] | select(.kind == "unknown" or .kind == "missing-metadata" or .kind == "flake"); .verdict == "ESCALATE")) and
  (all(.cases[].mutations[]?; .verdict == "FAIL" and .detected))
' "$tmp/report.json" >/dev/null || fail 'matrix coverage or outcomes'
for family in python java rust js-ts shell-internal; do
  jq -e --arg family "$family" '[.cases[] | select(.family==$family) | .kind] as $k | ($k|index("direct") != null) and ($k|index("negative") != null) and (($k|index("transitive") != null) or ($k|index("cross-domain") != null))' "$tmp/report.json" >/dev/null || fail "$family coverage"
done

bash "$runner" run --out-dir "$tmp/second" || fail 'repeat evaluation run'
bash "$runner" report --out-dir "$tmp/second" --format json > "$tmp/repeat.json" || fail 'repeat JSON report'
bash "$runner" report --out-dir "$tmp/second" --format md > "$tmp/repeat.md" || fail 'repeat Markdown report'
cmp -s "$tmp/report.json" "$tmp/repeat.json" || fail 'JSON report changed between runs'
cmp -s "$tmp/report.md" "$tmp/repeat.md" || fail 'Markdown report changed between runs'

sed -n '/^<!-- selective-eval:start -->$/,/^<!-- selective-eval:end -->$/p' "$doc" | sed '1d;$d' > "$tmp/committed.md"
cmp -s "$tmp/report.md" "$tmp/committed.md" || fail 'committed Markdown tables differ'
[[ $(grep -c -e median -e p95 -e Full-gate -e Coverage "$doc") -ge 4 ]] || fail 'Markdown metric line count'
grep 'median' "$doc" | grep -v 'p95' >/dev/null || fail 'median lacks its own line'
grep 'p95' "$doc" | grep -v 'median' >/dev/null || fail 'p95 lacks its own line'
[[ "$(grep -Fc 'Rollout: not approved' "$doc")" == 1 ]] || fail 'rollout marker count'

jq '.cases |= map(select(.id == "python-negative") | .actual["python-core-unit"] = "FAIL")' "$matrix" > "$tmp/broken.json"
if bash "$runner" run --matrix "$tmp/broken.json" --out-dir "$tmp/broken" >/dev/null 2>&1; then
  fail 'planted false negative was accepted'
fi
jq -e '.criticalFalseNegatives > 0' "$tmp/broken/report.json" >/dev/null || fail 'planted false negative was not reported'
printf 'ok - selective evaluation: false negatives: 0; every mutation detected\n'
