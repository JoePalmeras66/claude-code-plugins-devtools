#!/usr/bin/env bash
set -euo pipefail
plugin_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
export LC_ALL=C
tmp="$(fixture_tmpdir selection-report)"
trap 'rm -rf -- "$tmp"' EXIT
inventory_script="$plugin_root/scripts/test-inventory.sh"
report_script="$plugin_root/scripts/selection-report.sh"
fixture="$plugin_root/tests/fixtures/selective-fanout"
inventory="$fixture/inventory-2526747.json"
changes="$fixture/issue-395-changes.txt"
failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures+1)); }

printf 'M src/lib/a\n' > "$tmp/base-changes"
bash "$inventory_script" trace "$plugin_root/tests/fixtures/test-inventory/base.json" --changes "$tmp/base-changes" > "$tmp/base-trace"
grep -Fqx 'MAP src/lib/a lib changed' "$tmp/base-trace" && grep -Fqx 'VIA ui api 2' "$tmp/base-trace" &&
  pass 'trace maps changes and records transitive edges' || fail 'trace maps changes and records transitive edges'
base_resolve="$(bash "$inventory_script" resolve "$plugin_root/tests/fixtures/test-inventory/base.json" --changes "$tmp/base-changes")"
[[ $base_resolve == $'SELECTION=selective\nDOMAIN api consumer\nDOMAIN lib changed\nDOMAIN ui consumer\nTEST api-test api unit low\nTEST lib-test lib unit low\nTEST ui-test ui unit low' ]] &&
  pass 'resolve output is unchanged' || fail 'resolve output changed'

bash "$inventory_script" resolve "$inventory" --changes "$changes" > "$tmp/resolve"
bash "$inventory_script" trace "$inventory" --changes "$changes" > "$tmp/trace"
selected="$(grep -c '^TEST ' "$tmp/resolve")"
total="$(jq '.tests|length' "$inventory")"
[[ $selected == 72 && $total == 80 ]] && pass '#395 selects 72 of 80' || fail '#395 selection count'
actual_roots="$(grep '^MAP ' "$tmp/trace" | awk '{print $3}' | sort -u | paste -sd, -)"
[[ $actual_roots == contracts,planning,release,workflow-contract ]] && pass '#395 changed domains' || fail '#395 changed domains'
actual_consumers="$(grep '^VIA ' "$tmp/trace" | awk '{print $2}' | sort -u | paste -sd, -)"
[[ $actual_consumers == audit,auto-e2e,contract-tests,herdr,herdr-workflow,pr,preflight,security,selection,timing ]] && pass '#395 consumers' || fail '#395 consumers'

{
  printf 'SELECTION=selective\nFINGERPRINT: fixture-395\n'
  sed 's/^/CHANGE /' "$changes"
  jq -r '.tests[] | .id' "$inventory" | tr -d '\r' | sort | while IFS= read -r id; do
    if grep -q "^TEST $id " "$tmp/resolve"; then printf 'DECISION %s selected fixture hash\n' "$id"
    else printf 'DECISION %s not_selected not_impacted hash\n' "$id"; fi
  done
} > "$tmp/selector"
if bash "$report_script" explain --selection "$tmp/selector" --inventory "$inventory" --out "$tmp/report"; then
  grep -Fqx 'SELECTED: 72/80' "$tmp/report" && grep -Fqx 'EXPLAIN_STATUS: OK' "$tmp/report" &&
    pass '#395 report is consistent' || fail '#395 report count or status'
else fail "#395 report failed: $(tail -n 1 "$tmp/report")"; fi

# Verify each chain starts at a changed file and each transition exists in consumes.
jq -nr --rawfile report "$tmp/report" --slurpfile inv "$inventory" --rawfile changes "$changes" '
  ($inv[0]) as $v |
  [$changes|split("\n")[]|select(length>0)|.[2:]] as $paths |
  [$report|split("\n")[]|select(startswith("| ") and (contains(" | selected |") or contains(" | not_selected |"))) |
    split(" | ") | map(gsub("^\\| | \\|$"; ""))] as $rows |
  all($rows[]; . as $r |
    if $r[2] == "selected" then
      ($r[4] | split(" > ")) as $chain |
      (($chain[0] | IN($paths[])) and ($chain|length)>=2 and
       all(range(2; $chain|length); . as $i | any($v.domains[]; .id == $chain[$i] and (.consumes | index($chain[$i-1]) != null))))
    else
      ($r[1] | IN("profiles", "summary", "capabilities")) and ($r[4] | startswith("no path from {"))
    end)
' | grep -Fqx true && pass '#395 paths and exclusions have edge proofs' || fail '#395 path proof'

jq '(.domains[] | select(.id == "selection") | .consumes) -= ["pr"]' "$inventory" > "$tmp/mutated.json"
bash "$inventory_script" resolve "$tmp/mutated.json" --changes "$changes" > "$tmp/mutated-resolve"
if ! grep -q '^TEST .* selection ' "$tmp/mutated-resolve" && ! grep -q '^TEST .* timing ' "$tmp/mutated-resolve"; then
  pass 'edge mutation narrows resolver'
else fail 'edge mutation did not narrow resolver'; fi
rc=0
bash "$report_script" explain --selection "$tmp/selector" --inventory "$tmp/mutated.json" --out "$tmp/mutated-report" || rc=$?
[[ $rc == 3 ]] && grep -q '^EXPLAIN_STATUS: INCONSISTENT ' "$tmp/mutated-report" &&
  pass 'edge mutation is reported inconsistent' || fail 'edge mutation consistency guard'

cat > "$tmp/tasks.md" <<'TASKS'
| Id | Criterion | Kind | Command | Depends | Mutates |
| --- | --- | --- | --- | --- | --- |
| AC-1 | AC-1 | command | true | - | no |
| AC-2 | AC-2 | command | true | - | no |
| AC-3 | AC-3 | command | true | - | no |
| AC-4 | AC-4 | command | true | - | no |
TASKS
bash "$report_script" explain --selection "$tmp/selector" --inventory "$inventory" --tasks "$tmp/tasks.md" --out "$tmp/tasks-report"
grep -Eq '^DUPLICATE [0-9a-f]{40} AC-1,AC-2,AC-3,AC-4$' "$tmp/tasks-report" &&
  [[ $(grep -c '^DUPLICATE ' "$tmp/tasks-report") == 1 ]] && grep -Fqx 'TASKS: 4' "$tmp/tasks-report" &&
  pass 'identical task commands group all four ids' || fail 'task duplicate grouping'

mkdir -p "$tmp/evidence/tasks"
cat > "$tmp/evidence/tasks/AC-1.md" <<'EVIDENCE'
| Id | Criterion | Kind | Command | Exit | Ms | Result | Group | Log |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| AC-1 | AC-1 | command | true | 0 | 17 | PASS | serial | log |
EVIDENCE
bash "$report_script" explain --selection "$tmp/selector" --inventory "$inventory" --evidence-dir "$tmp/evidence" --out "$tmp/evidence-report"
grep -Fqx 'REAL_MS AC-1 17' "$tmp/evidence-report" && grep -Fqx 'REAL_MS_TOTAL 17' "$tmp/evidence-report" &&
  pass 'recorded task milliseconds are reported' || fail 'recorded milliseconds'

sed 's/^SELECTION=selective$/SELECTION=all/' "$tmp/selector" | sed 's/ not_selected / selected /' > "$tmp/all-selector"
sed -i '/^FINGERPRINT:/a DIAG repo_shared_path README.md' "$tmp/all-selector"
bash "$report_script" explain --selection "$tmp/all-selector" --inventory "$inventory" --out "$tmp/all-report"
grep -Fqx 'SELECTED: 80/80' "$tmp/all-report" && grep -Fqx 'EXPLAIN_STATUS: OK' "$tmp/all-report" &&
  pass 'selector-wide all fallback is explainable' || fail 'selector-wide all fallback'

rc=0; bash "$report_script" explain --selection "$tmp/selector" --inventory "$inventory" >/dev/null 2>&1 || rc=$?
[[ $rc == 64 ]] && pass 'usage errors exit 64' || fail 'usage error exit'
(( failures == 0 )) || exit 1
