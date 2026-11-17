#!/usr/bin/env bash
# Capability contract and resolver regression tests. No network or repository settings.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
contract="$plugin_root/capabilities.json"
resolver="$plugin_root/scripts/capabilities.sh"
config="$plugin_root/scripts/config.sh"
fixtures="$plugin_root/tests/fixtures/capabilities"
tmp="$(fixture_tmpdir claude-capabilities-test)"
trap 'rm -rf "$tmp" || true' EXIT
mkdir -p "$tmp/norepo" "$tmp/markers"
export GIT_DIR=/nonexistent

failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures + 1)); }
expect() {
  local label="$1" want="$2" got="$3"
  if [[ "$got" == "$want" ]]; then pass "$label"; else fail "$label (want '$want', got '$got')"; fi
}
run_resolve() {
  local fixture="$1" id="$2" dir="${3:-$tmp/norepo}" override="${4:-}"
  rc=0
  out="$(
    cd "$dir"
    while IFS= read -r assignment || [[ -n "$assignment" ]]; do export "$assignment"; done <"$fixtures/$fixture.env"
    if [[ -n "$override" ]]; then export "$override"; fi
    bash "$resolver" resolve "$id" 2>"$tmp/err"
  )" || rc=$?
}
expect_resolution() {
  local label="$1" fixture="$2" id="$3" source="$4" value="$5" want_rc="${6:-0}" dir="${7:-$tmp/norepo}" override="${8:-}"
  run_resolve "$fixture" "$id" "$dir" "$override"
  expect "$label" "rc=$want_rc out=$(printf 'CAPABILITY=%s\nSOURCE=%s\nVALUE=%s' "$id" "$source" "$value")" "rc=$rc out=$out"
}

# a. Validate the schema, identifiers, documented keys and fallback references.
ids='verify.full verify.focused verify.parallel build lint format dev_server.start dev_server.ready source_roots test_roots dependency_graph changed_components verify.focused.adapter verify.focused.runner'
ids_ok=1
jq -e '.schemaVersion == 1 and (.capabilities | type == "array") and ([.capabilities[].id] | length == (unique | length))' "$contract" >/dev/null 2>&1 || ids_ok=0
for id in $ids; do jq -e --arg id "$id" 'any(.capabilities[]; .id == $id)' "$contract" >/dev/null 2>&1 || ids_ok=0; done
[[ $ids_ok -eq 1 ]] && pass 'valid JSON and required capability ids' || fail 'valid JSON and required capability ids'
keys_ok=1
while IFS= read -r key; do
  grep -Fq "$key" "$config" || keys_ok=0
done < <(jq -r '.capabilities[].configKeys[]' "$contract" | tr -d '\r')
[[ $keys_ok -eq 1 ]] && pass 'all config keys documented' || fail 'all config keys documented'
fallback_ok=1
while IFS= read -r target; do
  jq -e --arg id "$target" 'any(.capabilities[]; .id == $id)' "$contract" >/dev/null || fallback_ok=0
done < <(jq -r '.capabilities[].fallback.capability // empty' "$contract" | tr -d '\r')
[[ $fallback_ok -eq 1 ]] && pass 'fallback targets exist' || fail 'fallback targets exist'

# b. List order and describe fields follow the JSON contract.
expect 'list order follows contract' "$(jq -r '.capabilities[].id' "$contract" | tr -d '\r')" "$(cd "$tmp/norepo" && bash "$resolver" list)"
expect 'describe exposes contract fields' $'KIND=command-template\nKEYS=CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX\nREQUIRED=true\nFALLBACK=capability:verify.full' "$(cd "$tmp/norepo" && bash "$resolver" describe verify.focused)"
expect 'describe exposes focused adapter fields' $'KIND=adapter-id\nKEYS=CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER\nREQUIRED=false\nFALLBACK=null' "$(cd "$tmp/norepo" && bash "$resolver" describe verify.focused.adapter)"
expect 'describe exposes focused runner fields' $'KIND=argv\nKEYS=CLAUDE_ISSUE_FOCUSED_TEST_RUNNER\nREQUIRED=false\nFALLBACK=null' "$(cd "$tmp/norepo" && bash "$resolver" describe verify.focused.runner)"
mapped="$(cd "$tmp/norepo" && printf 'UNKNOWN_KEY=ignored\nCLAUDE_ISSUE_SOURCE_ROOTS=modules\nCLAUDE_ISSUE_VERIFY_CMD=make verify-all\n' | bash "$resolver" map)"
expect 'map ignores unknown keys and keeps contract order' $'verify.full=make verify-all\nsource_roots=modules' "$mapped"

# c. Every configured full fixture value is resolved directly from its config key.
full_ok=1
while IFS=$'\t' read -r id key; do
  # full.env omits these ids; section d checks their explicit resolution.
  case "$id" in verify.focused.adapter|verify.focused.runner) continue ;; esac
  value="$(sed -n "s/^$key=//p" "$fixtures/full.env" | tr -d '\r')"
  run_resolve full "$id"
  [[ $rc -eq 0 && "$out" == "$(printf 'CAPABILITY=%s\nSOURCE=config:%s\nVALUE=%s' "$id" "$key" "$value")" ]] || full_ok=0
done < <(jq -r '.capabilities[] | [.id,.configKeys[0]] | @tsv' "$contract" | tr -d '\r')
[[ $full_ok -eq 1 ]] && pass 'full fixture resolves every capability from config' || fail 'full fixture resolves every capability from config'

# d. Minimal setup falls back or remains explicitly unconfigured.
expect_resolution 'parallel falls back to serial' minimal verify.parallel fallback:verify.full 'make verify-all'
expect_resolution 'focused command remains configured' minimal verify.focused config:CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX './run focused <target>'
expect_resolution 'test roots fall back to source roots' minimal test_roots fallback:source_roots 'modules checks'
expect_resolution 'component depth is generic' minimal changed_components generic:path-depth 2
expect_resolution 'dependency graph is generic' minimal dependency_graph generic:all-impacted ''
for id in build lint format dev_server.start dev_server.ready verify.focused.adapter verify.focused.runner; do
  expect_resolution "$id is unconfigured" minimal "$id" unconfigured '' 3
done
expect_resolution 'focused adapter resolves from config' minimal verify.focused.adapter config:CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER python-pytest 0 "$tmp/norepo" 'CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER=python-pytest'
expect_resolution 'focused runner resolves from config' minimal verify.focused.runner config:CLAUDE_ISSUE_FOCUSED_TEST_RUNNER 'python -m pytest' 0 "$tmp/norepo" 'CLAUDE_ISSUE_FOCUSED_TEST_RUNNER=python -m pytest'

# e. Missing required values and invalid requests fail with usage status.
run_resolve minimal verify.full "$tmp/norepo" 'CLAUDE_ISSUE_VERIFY_CMD='
[[ $rc -eq 64 && -z "$out" ]] && pass 'missing required verify command exits 64' || fail 'missing required verify command exits 64'
run_resolve minimal unknown.capability
[[ $rc -eq 64 && -z "$out" ]] && pass 'unknown capability exits 64' || fail 'unknown capability exits 64'
rc=0; out="$(cd "$tmp/norepo" && bash "$resolver" resolve 2>"$tmp/err")" || rc=$?
[[ $rc -eq 64 && -z "$out" ]] && pass 'bad usage exits 64' || fail 'bad usage exits 64'

# f. Marker files cannot turn a missing parallel command into a guessed one.
printf '[project.optional-dependencies]\ntest = ["pytest-xdist"]\n' >"$tmp/markers/pyproject.toml"
printf 'plugins {}\n' >"$tmp/markers/build.gradle"
printf '[package]\nname = "sample"\n' >"$tmp/markers/Cargo.toml"
printf '{"name":"sample"}\n' >"$tmp/markers/package.json"
expect_resolution 'marker files do not infer a parallel command' minimal verify.parallel fallback:verify.full 'make verify-all' 0 "$tmp/markers"

# g. The invented stack works solely through its configured values.
for row in \
  'verify.full|CLAUDE_ISSUE_VERIFY_CMD' \
  'verify.focused|CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX' \
  'verify.parallel|CLAUDE_ISSUE_VERIFY_PARALLEL_CMD' \
  'build|CLAUDE_ISSUE_BUILD_CMD' \
  'source_roots|CLAUDE_ISSUE_SOURCE_ROOTS' \
  'test_roots|CLAUDE_ISSUE_TEST_ROOTS'; do
  id="${row%%|*}"; key="${row#*|}"
  value="$(sed -n "s/^$key=//p" "$fixtures/unknown-stack.env" | tr -d '\r')"
  expect_resolution "invented stack $id" unknown-stack "$id" "config:$key" "$value"
done

# h. The same configured commands are chosen by full_gate_command.
for state in set unset empty; do
  rc=0
  gate="$(cd "$tmp/norepo" && . "$config" &&
    export CLAUDE_ISSUE_VERIFY_CMD='make verify-all' &&
    unset CLAUDE_ISSUE_VERIFY_PARALLEL_CMD &&
    { [[ "$state" != set ]] || export CLAUDE_ISSUE_VERIFY_PARALLEL_CMD='make verify-all WORKERS=3'; } &&
    { [[ "$state" != empty ]] || export CLAUDE_ISSUE_VERIFY_PARALLEL_CMD=''; } &&
    full_gate_command)" || rc=$?
  parallel='make verify-all'
  [[ "$state" != set ]] || parallel='make verify-all WORKERS=3'
  run_resolve minimal verify.parallel "$tmp/norepo" "CLAUDE_ISSUE_VERIFY_PARALLEL_CMD=$([[ "$state" == set ]] && printf '%s' 'make verify-all WORKERS=3')"
  [[ $rc -eq 0 && "$gate" == "$parallel" && "$out" == *$'\nVALUE='"$gate" ]] && pass "full gate parity: parallel $state" || fail "full gate parity: parallel $state"
done

# i. Each migration names existing capabilities and documented current keys.
migrations_ok=1
for issue in 117 120 122; do
  jq -e --argjson issue "$issue" 'any(.migrations[]; .issue == $issue and (.capabilities | length > 0) and (.currentKeys | length > 0))' "$contract" >/dev/null || migrations_ok=0
  while IFS= read -r id; do jq -e --arg id "$id" 'any(.capabilities[]; .id == $id)' "$contract" >/dev/null || migrations_ok=0; done < <(jq -r --argjson issue "$issue" '.migrations[] | select(.issue == $issue) | .capabilities[]' "$contract" | tr -d '\r')
  while IFS= read -r key; do grep -Fq "$key" "$config" || migrations_ok=0; done < <(jq -r --argjson issue "$issue" '.migrations[] | select(.issue == $issue) | .currentKeys[]' "$contract" | tr -d '\r')
done
[[ $migrations_ok -eq 1 ]] && pass 'migrations 117, 120, 122 reference documented contract' || fail 'migrations 117, 120, 122 reference documented contract'

# j. Only core files are scanned; examples and proposal adapters are separate.
core=("$contract" "$resolver" "$config" "$plugin_root/scripts/parallel-gate.sh" "$plugin_root/scripts/verify-tasks.sh" "$plugin_root/scripts/evidence-impact.sh" "$plugin_root/scripts/dev-server.sh")
tokens='pytest|xdist|gradle|maven|mvn|surefire|cargo|jest|vitest|playwright|\bnpm\b|pnpm|-n auto|python|\bjava\b|\brust\b|\bnode\b|\.py\b|\.java\b|\.rs\b|\.ts\b'
scan_rc=0
grep -niE "$tokens" "${core[@]}" >"$tmp/token-scan" || scan_rc=$?
[[ $scan_rc -eq 1 ]] && pass 'core contract token scan is stack neutral' || fail "core contract token scan (grep exit $scan_rc: $(cat "$tmp/token-scan"))"

if (( failures > 0 )); then printf '%s test(s) failed\n' "$failures" >&2; exit 1; fi
printf 'PASS: test-capabilities.sh\n'
