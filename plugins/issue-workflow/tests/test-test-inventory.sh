#!/usr/bin/env bash
# Contract checks for the test inventory CLI.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
inventory="$plugin_root/scripts/test-inventory.sh"
fixtures="$plugin_root/tests/fixtures/test-inventory"
examples="$plugin_root/examples/test-inventory"
tmp="$(fixture_tmpdir claude-test-inventory-test)"
trap 'rm -rf "$tmp" || true' EXIT

failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures + 1)); }
expect() {
  local label="$1" want_rc="$2" want="$3"
  shift 3
  local rc=0 out
  out="$(bash "$inventory" "$@" 2>"$tmp/err")" || rc=$?
  if [[ $rc -eq $want_rc && "$out" == "$want" ]]; then
    pass "$label"
  else
    fail "$label (exit $rc, wanted $want_rc; output $(printf '%q' "$out"), wanted $(printf '%q' "$want"))"
  fi
}
change() { printf '%s\n' "$1" >"$tmp/changes"; }
resolve() { expect "$1" "$2" "$3" resolve "${4:-$fixtures/base.json}" --changes "$tmp/changes"; }

# a. The merged examples and the base fixture are valid.
expect 'base validates' 0 'INVENTORY: OK 5 5' validate "$fixtures/base.json"
for name in shell-internal python java rust js-ts unknown-command; do
  counts="$(jq -r '"INVENTORY: OK \(.domains|length) \(.tests|length)"' "$examples/$name.json" | tr -d '\r')"
  expect "$name validates" 0 "$counts" validate "$examples/$name.json"
done

# b. One mutation per structural rule, with one exact diagnostic.
negative() {
  local label="$1" filter="$2" diagnostic="$3"
  jq "$filter" "$fixtures/base.json" >"$tmp/negative.json"
  expect "$label" 3 "$diagnostic" validate "$tmp/negative.json"
}
negative 'schema version rejected' '.schemaVersion = 2' 'DIAG schema_version inventory'
negative 'override reason required' 'del(.overrides[0].reason)' 'DIAG override_reason_missing src/api/legacy'
negative 'shared reason required' 'del(.sharedPaths[0].reason)' 'DIAG shared_reason_missing config/shared.ini'
negative 'unknown provider rejected' '.domains[3].consumes = ["ghost"]' 'DIAG unknown_domain ghost'
negative 'unknown capability rejected' '.tests[0].command.capability = "ghost"' 'DIAG unknown_capability lib-test'
negative 'parent path rejected' '.domains[0].paths = ["../x"]' 'DIAG invalid_path ../x'
negative 'drive path rejected' '.domains[0].paths = ["C:/x"]' 'DIAG invalid_path C:/x'
negative 'backslash path rejected' '.domains[0].paths = ["a\\b"]' $'DIAG invalid_path a\\b'
negative 'unknown adapter needs explicit command' '.tests[0].adapter = "unknown"' 'DIAG unknown_command lib-test'
negative 'duplicate domain id rejected' '.domains[1].id = "lib" | .tests[1].domain = "lib"' 'DIAG duplicate_id lib'

# c. Prefix boundaries and the nested owner.
change 'M src/lib-extra/x'
resolve 'segment prefix selects lib-extra' 0 $'SELECTION=selective\nDOMAIN lib-extra changed\nTEST lib-extra-test lib-extra unit low'
change 'M src/lib/vendor/x'
resolve 'nested prefix selects vendor' 0 $'SELECTION=selective\nDOMAIN vendor changed\nTEST vendor-test vendor unit low'

# d. The override takes precedence over the enclosing domain.
change 'M src/api/legacy/x'
resolve 'override selects lib and consumers' 0 $'SELECTION=selective\nDOMAIN api consumer\nDOMAIN lib changed\nDOMAIN ui consumer\nTEST api-test api unit low\nTEST lib-test lib unit low\nTEST ui-test ui unit low'
change 'M config/shared.ini'
resolve 'shared path selects all domains' 0 $'SELECTION=selective\nDOMAIN api shared\nDOMAIN lib shared\nDOMAIN lib-extra shared\nDOMAIN ui shared\nDOMAIN vendor shared\nTEST api-test api unit low\nTEST lib-extra-test lib-extra unit low\nTEST lib-test lib unit low\nTEST ui-test ui unit low\nTEST vendor-test vendor unit low'

# e. Renames use both paths, and deletes still map without reading the file.
change 'R src/lib-extra/old src/lib/vendor/new'
resolve 'rename selects both owners' 0 $'SELECTION=selective\nDOMAIN lib-extra changed\nDOMAIN vendor changed\nTEST lib-extra-test lib-extra unit low\nTEST vendor-test vendor unit low'
change 'D src/lib/vendor/gone'
resolve 'delete selects its path' 0 $'SELECTION=selective\nDOMAIN vendor changed\nTEST vendor-test vendor unit low'

# f. Effects travel from providers to consumers only.
change 'M src/lib/a'
resolve 'provider selects transitive consumers' 0 $'SELECTION=selective\nDOMAIN api consumer\nDOMAIN lib changed\nDOMAIN ui consumer\nTEST api-test api unit low\nTEST lib-test lib unit low\nTEST ui-test ui unit low'
change 'M src/ui/a'
resolve 'consumer does not select providers' 0 $'SELECTION=selective\nDOMAIN ui changed\nTEST ui-test ui unit low'
expect 'graph edge direction and stable order' 0 $'EDGE api ui\nEDGE lib api\nORDER lib api lib-extra ui vendor' graph "$fixtures/base.json"

# g-j. Conservative selection for cyclic, ambiguous, unmapped and bad changes.
expect 'cycle invalidates graph' 3 'DIAG cycle a b' graph "$fixtures/cycle.json"
expect 'cycle invalidates inventory' 3 'DIAG cycle a b' validate "$fixtures/cycle.json"
change 'M src/a/x'
resolve 'cycle widens selection' 3 $'SELECTION=all\nDIAG cycle a b\nDOMAIN a changed\nDOMAIN b changed\nTEST a-test a unit low\nTEST b-test b unit low' "$fixtures/cycle.json"
expect 'overlap invalidates inventory' 3 'DIAG ambiguous_owner src/shared' validate "$fixtures/overlap.json"
change 'M src/shared/x'
resolve 'overlap widens selection' 3 $'SELECTION=all\nDIAG ambiguous_owner src/shared\nDOMAIN x changed\nDOMAIN y changed\nTEST x-test x unit low\nTEST y-test y unit low' "$fixtures/overlap.json"
change 'M somewhere/else'
resolve 'unmapped path widens selection' 0 $'SELECTION=all\nDIAG unmapped_path somewhere/else\nDOMAIN api changed\nDOMAIN lib changed\nDOMAIN lib-extra changed\nDOMAIN ui changed\nDOMAIN vendor changed\nTEST api-test api unit low\nTEST lib-extra-test lib-extra unit low\nTEST lib-test lib unit low\nTEST ui-test ui unit low\nTEST vendor-test vendor unit low'
change 'broken change record'
resolve 'malformed change widens selection' 0 $'SELECTION=all\nDIAG invalid_change changes\nDOMAIN api changed\nDOMAIN lib changed\nDOMAIN lib-extra changed\nDOMAIN ui changed\nDOMAIN vendor changed\nTEST api-test api unit low\nTEST lib-extra-test lib-extra unit low\nTEST lib-test lib unit low\nTEST ui-test ui unit low\nTEST vendor-test vendor unit low'
jq '.tests[0].adapter = "unknown"' "$fixtures/base.json" >"$tmp/negative.json"
change 'M src/lib/a'
resolve 'invalid unknown command widens and exits 3' 3 $'SELECTION=all\nDIAG unknown_command lib-test\nDOMAIN api changed\nDOMAIN lib changed\nDOMAIN lib-extra changed\nDOMAIN ui changed\nDOMAIN vendor changed\nTEST api-test api unit low\nTEST lib-extra-test lib-extra unit low\nTEST lib-test lib unit low\nTEST ui-test ui unit low\nTEST vendor-test vendor unit low' "$tmp/negative.json"

# k. Output is byte identical across runs, array order and change order.
cp "$fixtures/changes-rename-delete.txt" "$tmp/changes"
first="$(bash "$inventory" resolve "$fixtures/base.json" --changes "$tmp/changes")"
second="$(bash "$inventory" resolve "$fixtures/base.json" --changes "$tmp/changes")"
jq '.domains |= reverse | .tests |= reverse' "$fixtures/base.json" >"$tmp/reversed.json"
sort -r "$tmp/changes" >"$tmp/shuffled"
third="$(bash "$inventory" resolve "$tmp/reversed.json" --changes "$tmp/shuffled")"
[[ "$first" == "$second" && "$first" == "$third" ]] && pass 'resolve is deterministic under reorder' || fail 'resolve is deterministic under reorder'
graph_first="$(bash "$inventory" graph "$fixtures/base.json")"
graph_second="$(bash "$inventory" graph "$tmp/reversed.json")"
[[ "$graph_first" == "$graph_second" ]] && pass 'graph is deterministic under reorder' || fail 'graph is deterministic under reorder'

# l. Every example maps a real change to the tests of its impacted domains.
for name in shell-internal python java rust js-ts unknown-command; do
  example="$examples/$name.json"
  path="$(jq -r '.domains[0].paths[0]' "$example" | tr -d '\r')"
  change "M $path/check"
  expected="$(jq -r --arg path "$path" '
    .domains as $domains | .tests as $tests |
    ($domains[0].id) as $start |
    [$start, ($domains[] | select(.consumes | index($start)) | .id)] | unique as $selected |
    "SELECTION=selective",
    ([$tests[] | select(.domain as $d | $selected | index($d)) | select(.adapter == "unknown") | "DIAG unknown_command \(.id)"] | sort | .[]),
    ([$selected[] | "DOMAIN \(.) \(if . == $start then "changed" else "consumer" end)"] | sort | .[]),
    ([$tests[] | select(.domain as $d | $selected | index($d)) | "TEST \(.id) \(.domain) \(.class) \(.cost)"] | sort | .[])
  ' "$example" | tr -d '\r')"
  resolve "$name maps selected tests" 0 "$expected" "$example"
done

# m. The core script remains free of section-j stack tokens.
tokens='pytest|xdist|gradle|maven|mvn|surefire|cargo|jest|vitest|playwright|\bnpm\b|pnpm|-n auto|python|\bjava\b|\brust\b|\bnode\b|\.py\b|\.java\b|\.rs\b|\.ts\b'
scan_rc=0
grep -niE "$tokens" "$inventory" >"$tmp/token-scan" || scan_rc=$?
[[ $scan_rc -eq 1 ]] && pass 'inventory core is stack neutral' || fail 'inventory core token scan'

# n. Argument errors and missing inventory have distinct exit codes.
expect 'missing subcommand is usage' 64 ''
expect 'missing operand is usage' 64 '' validate
expect 'bad resolve syntax is usage' 64 '' resolve "$fixtures/base.json" --bad "$tmp/changes"
expect 'missing inventory is invalid' 3 'DIAG format inventory' validate "$tmp/absent.json"

if (( failures > 0 )); then printf '%s test(s) failed\n' "$failures" >&2; exit 1; fi
printf 'PASS: test-test-inventory.sh\n'
