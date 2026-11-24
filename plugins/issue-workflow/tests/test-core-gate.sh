#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
plugin_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
command -v jq >/dev/null || { printf 'jq required\n' >&2; exit 1; }
command -v timeout >/dev/null || { printf 'timeout required\n' >&2; exit 1; }
tmp="$(fixture_tmpdir core-gate)"
trap 'rm -rf -- "$tmp"' EXIT
repo="$(git rev-parse --show-toplevel)"
gate="$plugin_root/scripts/core-gate.sh"
fixture="$plugin_root/tests/fixtures/core-gate"
manifest="$tmp/manifest.json"
# Generous budget for every node so parallel load never turns a fast node into
# a timeout; only the timeout cases use timeout_manifest, where unit-a alone has 1 s.
jq '.profiles[].nodes[].timeoutSeconds = 120' "$fixture/manifest.json" > "$manifest"
timeout_manifest="$tmp/timeout-manifest.json"
jq '.profiles[0].nodes[0].timeoutSeconds = 1' "$manifest" > "$timeout_manifest"
failures=0 checks=0
check() { checks=$((checks+1)); if ! eval "$1"; then printf 'FAIL core-gate: %s\n' "$2" >&2; failures=$((failures+1)); fi; }
run() { local rc=0; output="$("$@" 2>&1)" || rc=$?; status=$rc; }
is() { [[ $1 == "$2" ]]; }
has() { [[ $1 == *"$2"* ]]; }
expect() { checks=$((checks+1)); if [[ $status != "$1" ]] || [[ $output != *"$2"* ]]; then printf 'FAIL core-gate: %s (exit %s, output %s)\n' "$3" "$status" "$output" >&2; failures=$((failures+1)); fi; }

cd -- "$repo"
run bash "$gate" validate --manifest "$manifest"
expect 0 'CORE_GATE_CONFIG: VALID' 'valid fixture'
check 'has "$output" "MANIFEST_FINGERPRINT: "' 'fingerprint printed'
run bash "$gate" validate --manifest "$plugin_root/examples/core-gate/manifest.json"
expect 0 'CORE_GATE_CONFIG: VALID' 'shipped example validates'
for spec in \
  'empty|.profiles[0].nodes = []' \
  'duplicate|.profiles[0].nodes[1].id = "unit-a"' \
  'timeout|.profiles[0].nodes[0].timeoutSeconds = 0' \
  'fractional-timeout|.profiles[0].nodes[0].timeoutSeconds = 1.5' \
  'unknown|.profiles[0].nodes[0].surprise = true' \
  'format|.format = "wrong"' \
  'schema-version|.schemaVersion = 2' \
  'id|.profiles[0].nodes[0].id = "../bad"'; do
  label=${spec%%|*}; filter=${spec#*|}
  jq "$filter" "$manifest" > "$tmp/$label.json"
  run bash "$gate" validate --manifest "$tmp/$label.json"
  expect 3 'CORE_GATE_CONFIG: INVALID' "invalid $label"
  check 'has "$output" "REASON: invalid_schema"' "schema reason $label"
done
jq '.profiles += [(.profiles[0] | .id = "other" | .nodes = [.nodes[0]])]' "$manifest" > "$tmp/cross-profile-duplicate.json"
run bash "$gate" validate --manifest "$tmp/cross-profile-duplicate.json"
expect 3 'REASON: duplicate_id' 'duplicate id across profiles'
printf '{' > "$tmp/malformed.json"
run bash "$gate" validate --manifest "$tmp/malformed.json"
expect 3 'REASON: jq_error' 'malformed manifest'

table="$tmp/tasks.md"
printf '| Id | Criterion | Kind | Command | Depends | Mutates |\r\n|---|---|---|---|---|---|\r\n| EXIST | existing | test | bash plugins/issue-workflow/tests/fixtures/core-gate/runner.sh unit-a | - | no |\r\n' > "$table"
run bash "$gate" tasks --manifest "$manifest" --tasks "$table" --out-dir "$tmp/tasks-out"
expect 0 '' 'tasks runs'
check 'has "$(cat "$table")" "| CORE-serial-db | CORE | command |"' 'serial row'
check 'has "$(cat "$table")" "| CORE-dependent | CORE | command |"' 'dependent row'
check 'has "$(cat "$table")" "| EXIST | existing |"' 'existing row retained'
check '! has "$(cat "$table")" "| CORE-unit-a |"' 'existing command deduped'
check 'has "$(cat "$tmp/tasks-out/core-nodes.md")" "NODE: unit-a PROFILE: core TASK: EXIST"' 'mapping to existing row'
check 'has "$(cat "$table")" "| EXIST,CORE-serial-db | no |"' 'requires mapped'
check 'has "$(cat "$table")" "| - | yes |"' 'serial or mutating node serialized'
two="$tmp/two.json"
jq '.profiles[0].nodes[1].command = .profiles[0].nodes[0].command' "$manifest" > "$two"
printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n|---|---|---|---|---|---|\n' > "$tmp/two-tasks.md"
run bash "$gate" tasks --manifest "$two" --tasks "$tmp/two-tasks.md" --out-dir "$tmp/two-out"
expect 0 '' 'same-command nodes tasks'
check 'has "$(cat "$tmp/two-tasks.md")" "| CORE-unit-a |" && has "$(cat "$tmp/two-tasks.md")" "| CORE-unit-b |"' 'core rows not deduped'
jq '.profiles[0].nodes[1].mutates = true' "$manifest" > "$tmp/mutates.json"
printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n|---|---|---|---|---|---|\n' > "$tmp/mutates-tasks.md"
run bash "$gate" tasks --manifest "$tmp/mutates.json" --tasks "$tmp/mutates-tasks.md" --out-dir "$tmp/mutates-out"
expect 0 '' 'mutates-only tasks'
check 'grep -Eq "^\\| CORE-unit-b \\|.*\\| yes \\|$" "$tmp/mutates-tasks.md"' 'mutates-only serialized'

exec_case() {
  local label=$1 node=$2 behaviour=$3 expected_class=$4 expected_status=$5
  local dir="$tmp/exec-$label" case_manifest="$manifest"
  if [[ $behaviour == timeout ]]; then case_manifest="$timeout_manifest"; fi
  mkdir -p "$dir"
  local var="CORE_GATE_STUB_$(printf '%s' "$node" | tr '[:lower:]-' '[:upper:]_')"
  export "$var=$behaviour"
  run bash "$gate" exec --manifest "$case_manifest" --node "$node" --out-dir "$dir"
  expect "$expected_status" '' "exec $label exit"
  check 'has "$(cat "$dir/core/$node.md")" "CLASS: $expected_class"' "exec $label class"
  if [[ $label == pass ]]; then
    run bash "$gate" exec --manifest "$manifest" --node "$node" --out-dir "$dir"
    expect 7 'duplicate_evidence' 'no overwrite'
  fi
  unset "$var"
}
exec_case pass unit-a pass pass 0
exec_case fail unit-a fail assertion_failure 1
exec_case dependency serial-db dependency dependency_missing 7
exec_case timeout unit-a timeout timeout 7
exec_case missing unit-a missing runner_missing 7
exec_case error unit-a unknown error 7
exec_case skip unit-a skip unexpected_skip 7
# Regression (issue 401): a node slower than 1 s under load must not be classified
# as timeout in the non-timeout cases; only timeout_manifest keeps the 1 s budget.
check '[[ "$(jq "[.profiles[].nodes[].timeoutSeconds] | min" "$manifest")" -ge 60 ]]' 'non-timeout cases keep a load-safe budget'
check 'is "$(jq -c "[.profiles[].nodes[].timeoutSeconds]" "$timeout_manifest")" "[1,120,120,120]"' 'only unit-a has the 1 s timeout budget'
CORE_GATE_STUB_UNIT_B=timeout CORE_GATE_STUB_SLEEP=2 run bash "$gate" exec --manifest "$manifest" --node unit-b --out-dir "$tmp/exec-slow"
expect 0 '' 'slow node under load exit'
check 'has "$(cat "$tmp/exec-slow/core/unit-b.md")" "CLASS: pass"' 'slow node under load is not a timeout'
crlf_skip="$tmp/crlf-skip.json"
jq --arg command "printf 'SKIPPED unit-a\\r\\n'" '.profiles[0].nodes[0].command = $command' "$manifest" > "$crlf_skip"
run bash "$gate" exec --manifest "$crlf_skip" --node unit-a --out-dir "$tmp/exec-crlf-skip"
expect 7 '' 'CRLF skip output exit'
check 'has "$(cat "$tmp/exec-crlf-skip/core/unit-a.md")" "CLASS: unexpected_skip"' 'CRLF skip output class'
nonexec="$tmp/not-executable"
printf 'exit 0\n' > "$nonexec"
chmod 600 "$nonexec"
jq --arg command "$nonexec" '.profiles[0].nodes[0].command = $command' "$manifest" > "$tmp/nonexec.json"
run bash "$gate" exec --manifest "$tmp/nonexec.json" --node unit-a --out-dir "$tmp/exec-nonexec"
expect 7 '' 'non-executable runner exit'
check 'has "$(cat "$tmp/exec-nonexec/core/unit-a.md")" "CLASS: runner_missing"' 'non-executable runner class'
jq '.profiles[0].nodes[0].command = "/certainly/missing/core-gate-runner"' "$manifest" > "$tmp/no-runner.json"
run bash "$gate" exec --manifest "$tmp/no-runner.json" --node unit-a --out-dir "$tmp/exec-no-runner"
expect 7 '' 'absent runner exit'
check 'has "$(cat "$tmp/exec-no-runner/core/unit-a.md")" "CLASS: runner_missing"' 'absent runner class'

# Execute the fixture in isolated output directories to exercise evaluation.
prepare() {
  local dir=$1 behaviour=${2:-pass} case_manifest=${3:-$manifest} node rc=0
  mkdir -p "$dir"
  for node in unit-a unit-b serial-db dependent; do
    case "$node" in
      unit-a) CORE_GATE_STUB_UNIT_A="$behaviour" bash "$gate" exec --manifest "$case_manifest" --node "$node" --out-dir "$dir" >/dev/null 2>&1 || rc=$? ;;
      *) bash "$gate" exec --manifest "$case_manifest" --node "$node" --out-dir "$dir" >/dev/null 2>&1 || rc=$? ;;
    esac
  done
}
prepare "$tmp/eval-pass"
for evidence in "$tmp/eval-pass"/core/*.md; do
  awk '{printf "%s\r\n", $0}' "$evidence" > "$evidence.crlf"
  mv -- "$evidence.crlf" "$evidence"
done
run bash "$gate" evaluate --manifest "$manifest" --out-dir "$tmp/eval-pass" --out "$tmp/eval-pass/result.md"
expect 0 '' 'evaluate pass'
record="$(cat "$tmp/eval-pass/result.md")"
for field in 'CORE_GATE: PASS' 'HEAD:' 'TREE:' 'CONFIG_FINGERPRINT:' 'MANIFEST_FINGERPRINT:' 'PROFILES:' 'PARALLELISM:'; do
  check 'has "$record" "$field"' "record $field"
done
for spec in 'fail|assertion_failure|1' 'dependency|dependency_missing|7' 'timeout|timeout|7' 'missing|runner_missing|7' 'skip|unexpected_skip|7'; do
  label=${spec%%|*}; rest=${spec#*|}; class=${rest%%|*}; rc=${rest##*|}
  case_manifest="$manifest"
  if [[ $label == timeout ]]; then case_manifest="$timeout_manifest"; fi
  prepare "$tmp/eval-$label" "$label" "$case_manifest"
  run bash "$gate" evaluate --manifest "$case_manifest" --out-dir "$tmp/eval-$label" --out "$tmp/eval-$label/result.md"
  expect "$rc" '' "evaluate $label"
  check 'has "$(cat "$tmp/eval-$label/result.md")" "CORE_REASON: $class"' "evaluate $label reason"
  if [[ $rc == 1 ]]; then gate_result=FAIL; else gate_result=BLOCKED; fi
  check 'has "$(cat "$tmp/eval-$label/result.md")" "CORE_GATE: $gate_result"' "evaluate $label gate"
done
prepare "$tmp/eval-mixed" fail
sed -i 's/^CLASS: pass$/CLASS: unexpected_skip/' "$tmp/eval-mixed/core/unit-b.md"
run bash "$gate" evaluate --manifest "$manifest" --out-dir "$tmp/eval-mixed" --out "$tmp/eval-mixed/result.md"
expect 1 '' 'assertion wins over blocked per requested test'
check 'has "$(cat "$tmp/eval-mixed/result.md")" "CORE_GATE: FAIL"' 'assertion wins over blocked gate'
check 'has "$(cat "$tmp/eval-mixed/result.md")" "CORE_REASON: assertion_failure"' 'assertion wins over blocked reason'
prepare "$tmp/eval-lost"
rm -- "$tmp/eval-lost/core/unit-b.md"
run bash "$gate" evaluate --manifest "$manifest" --out-dir "$tmp/eval-lost" --out "$tmp/eval-lost/result.md"
expect 7 '' 'lost evidence'
check 'has "$(cat "$tmp/eval-lost/result.md")" "CORE_REASON: lost_evidence"' 'lost evidence reason'
check 'has "$(cat "$tmp/eval-lost/result.md")" "CORE_GATE: BLOCKED"' 'lost evidence gate'
prepare "$tmp/eval-duplicate"
printf 'NODE: unit-a\n' >> "$tmp/eval-duplicate/core/unit-a.md"
run bash "$gate" evaluate --manifest "$manifest" --out-dir "$tmp/eval-duplicate" --out "$tmp/eval-duplicate/result.md"
expect 7 '' 'duplicate evidence'
check 'has "$(cat "$tmp/eval-duplicate/result.md")" "CORE_REASON: duplicate_evidence"' 'duplicate evidence reason'
check 'has "$(cat "$tmp/eval-duplicate/result.md")" "CORE_GATE: BLOCKED"' 'duplicate evidence gate'
prepare "$tmp/eval-fingerprint"
sed -i 's/^MANIFEST_FINGERPRINT: .*/MANIFEST_FINGERPRINT: stale/' "$tmp/eval-fingerprint/core/unit-a.md"
run bash "$gate" evaluate --manifest "$manifest" --out-dir "$tmp/eval-fingerprint" --out "$tmp/eval-fingerprint/result.md"
expect 7 '' 'manifest drift'
check 'has "$(cat "$tmp/eval-fingerprint/result.md")" "CORE_REASON: manifest_fingerprint_mismatch"' 'manifest drift reason'
check 'has "$(cat "$tmp/eval-fingerprint/result.md")" "CORE_GATE: BLOCKED"' 'manifest drift gate'
prepare "$tmp/eval-drift"
CORE_GATE_STUB_NODES='unit-a unit-b serial-db stranger' run bash "$gate" evaluate --manifest "$manifest" --out-dir "$tmp/eval-drift" --out "$tmp/eval-drift/result.md"
expect 7 '' 'collect drift'
check 'has "$(cat "$tmp/eval-drift/result.md")" "CORE_REASON: test_set_drift"' 'collect drift reason'
check 'has "$(cat "$tmp/eval-drift/result.md")" "CORE_GATE: BLOCKED"' 'collect drift gate'
CORE_GATE_STUB_NODES='' run bash "$gate" evaluate --manifest "$manifest" --out-dir "$tmp/eval-drift" --out "$tmp/eval-drift/empty.md"
expect 7 '' 'empty collect'
check 'has "$(cat "$tmp/eval-drift/empty.md")" "CORE_REASON: empty_test_list"' 'empty collect reason'
check 'has "$(cat "$tmp/eval-drift/empty.md")" "CORE_GATE: BLOCKED"' 'empty collect gate'

for core in PASS FAIL BLOCKED; do
  for phase in PASS FAIL BLOCKED; do
    for decision in core_gate_only diagnostic_full_gate escalate_full_gate policy; do
      for full in PASS FAIL TIMEOUT NONE; do
        args=(verdict --core "$core" --phase1 "$phase" --decision "$decision" --full-gate "$full")
        run bash "$gate" "${args[@]}"; first=$output; first_status=$status
        run bash "$gate" "${args[@]}"
        check 'is "$output" "$first" && is "$status" "$first_status"' "deterministic $core $phase $decision $full"
        if [[ $status == 0 ]]; then
          check '[[ $output =~ VERIFICATION:\ (PASS|FAIL|BLOCKED) ]]' "bounded verdict $core $phase $decision $full"
          if [[ $core == FAIL ]]; then check '! has "$output" "VERIFICATION: PASS"' 'core fail never passes'; fi
          if [[ $decision != core_gate_only ]]; then check '! has "$output" "FULL_GATE: NOT_REQUIRED"' 'not required only core gate'; fi
        else
          check 'is "$status" 64' "usage error $core $phase $decision $full"
        fi
      done
    done
  done
done
printf 'core-gate: %s checks, %s failures\n' "$checks" "$failures"
(( failures == 0 ))
