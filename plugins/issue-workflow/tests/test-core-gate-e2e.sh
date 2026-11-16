#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

plugin_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
for tool in git jq timeout; do command -v "$tool" >/dev/null || { printf '%s required\n' "$tool" >&2; exit 1; }; done
tmp="$(fixture_tmpdir core-gate-e2e)"
trap 'rm -rf -- "$tmp"' EXIT
core="$plugin_root/scripts/core-gate.sh"
policy="$plugin_root/scripts/full-gate-policy.sh"
verify="$plugin_root/scripts/verify-tasks.sh"
atomic="$plugin_root/scripts/atomic-pr.sh"
runner="$plugin_root/tests/fixtures/core-gate/runner.sh"
fixture_manifest="$plugin_root/tests/fixtures/core-gate/manifest.json"
fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }
ok() { printf 'ok - %s\n' "$*"; }
field() { tr -d '\r' < "$1" | sed -n "s/^$2: //p"; }
has() { grep -Fqx -- "$2" < <(tr -d '\r' < "$1") || fail "$3"; }
not_required_never() { ! grep -Fqx 'FULL_GATE: NOT_REQUIRED' < <(tr -d '\r' < "$1") || fail "$2 became NOT_REQUIRED"; }
expect_rc() { local want=$1 label=$2; shift 2; local got=0; "$@" >/dev/null 2>&1 || got=$?; [[ $got == "$want" ]] || fail "$label exit $got, expected $want"; }

# All project files live in a disposable repository; the real repository is read only.
cat > "$tmp/full-gate.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'run\n' >> "$FULL_GATE_COUNTER"
case "${STUB_FULL_RESULT:-PASS}" in PASS) exit 0;; FAIL) exit 1;; TIMEOUT) exit 124;; *) exit 2;; esac
SH
chmod +x "$tmp/full-gate.sh"
new_case() {
  local name=$1
  repo="$tmp/$name"; mkdir -p "$repo/.claude/worktrees/workflow/issue-388" "$repo/core"
  git -C "$repo" init -q
  git -C "$repo" config core.autocrlf false
  git -C "$repo" config core.excludesfile /dev/null
  printf 'commit refs/heads/master\nauthor Test <test@example.com> 1 +0000\ncommitter Test <test@example.com> 1 +0000\ndata 7\ninitial\n' | git -C "$repo" fast-import --quiet
  git -C "$repo" read-tree HEAD
  printf '.claude/worktrees/\n' > "$repo/.gitignore"
  report="$repo/.claude/worktrees/workflow/issue-388/verification-1.md"
  out="${report%.md}.d"; mkdir -p "$out"
  manifest="$repo/core/manifest.json"
  jq --arg runner "$runner" '.profiles[0].collect = ("bash " + $runner + " --list") | .profiles[0].nodes |= map(.command = ("bash " + $runner + " " + .id) | .timeoutSeconds = 2)' "$fixture_manifest" > "$manifest"
  inventory="$repo/core/inventory.json"; printf '{"tests":[]}\n' > "$inventory"
  jq -n --arg manifest core/manifest.json --arg inventory core/inventory.json --arg gate "bash $tmp/full-gate.sh" \
    '{env:{CLAUDE_ISSUE_CORE_GATE_MODE:"active",CLAUDE_ISSUE_CORE_GATE_MANIFEST:$manifest,CLAUDE_ISSUE_TEST_INVENTORY:$inventory,CLAUDE_ISSUE_VERIFY_CMD:$gate}}' > "$repo/.claude/settings.json"
  counter="$tmp/$name.counter"; : > "$counter"
  export FULL_GATE_COUNTER="$counter" STUB_FULL_RESULT=PASS
  export CLAUDE_ISSUE_CORE_GATE_MODE=active CLAUDE_ISSUE_CORE_GATE_MANIFEST=core/manifest.json
  export CLAUDE_ISSUE_TEST_INVENTORY=core/inventory.json CLAUDE_ISSUE_VERIFY_CMD="bash $tmp/full-gate.sh"
  export CLAUDE_ISSUE_VERIFY_TASK_PARALLEL=on CLAUDE_ISSUE_VERIFY_TASK_JOBS=2
  unset CORE_GATE_STUB_UNIT_A CORE_GATE_STUB_UNIT_B CORE_GATE_STUB_SERIAL_DB CORE_GATE_STUB_DEPENDENT CORE_GATE_STUB_NODES CORE_GATE_STUB_SLEEP CLAUDE_ISSUE_RISK_PATHS CLAUDE_ISSUE_CI_CHECK
  cd -- "$repo"
  head="$(git rev-parse HEAD | tr -d '\r')"
  selection="$out/selection.md"
  printf 'SELECTION=selective\nHEAD: %s\nCHANGE M src/a\nDOMAIN alpha changed\n' "$head" > "$selection"
}
decide() {
  local target=${1:-legacy}
  bash "$policy" -C "$repo" decide --mode local --target "$target" --selection "$selection" --out "$out/full-gate.md" >/dev/null || fail "policy $target"
  cp -- "$out/full-gate.md" "$tmp/policy-before.md"
}
core_decide() {
  bash "$policy" -C "$repo" core-decide --policy "$out/full-gate.md" --core "$out/core-gate.md" --phase1 PASS --out "$out/core-decision.md" >/dev/null || fail core_decide
  cmp -s -- "$out/full-gate.md" "$tmp/policy-before.md" || fail 'core-decide rewrote full-gate.md'
}
counter_is() { local n; n="$(wc -l < "$counter" | tr -d '[:space:]\r')"; [[ $n == "$1" ]] || fail "full gate ran $n times, expected $1"; }
run_full() {
  local rc=0
  bash -c "$CLAUDE_ISSUE_VERIFY_CMD" >/dev/null 2>&1 || rc=$?
  case "$rc" in 0) full=PASS;; 1) full=FAIL;; 124) full=TIMEOUT;; *) fail "stub full gate exit $rc";; esac
}
write_report() {
  local verdict=$1
  {
    printf 'CORE_GATE: %s\n' "$core_result"
    tr -d '\r' < "$verdict" | grep -E '^(FULL_GATE|GATING_FAILURE):'
    if [[ $(field "$verdict" DIAGNOSTIC_FULL_GATE) != NOT_RUN ]]; then
      grep '^DIAGNOSTIC_FULL_GATE:' "$verdict" | tr -d '\r'
    fi
    grep '^VERIFICATION:' "$verdict" | tr -d '\r'
  } > "$report"
}
atomic_is() {
  local expected=$1 rc=0
  bash "$atomic" verified 388 > "$tmp/atomic.json" || rc=$?
  if [[ $expected == verified ]]; then
    [[ $rc == 0 ]] && jq -e '(.result == null) and .verification == "PASS"' "$tmp/atomic.json" >/dev/null || fail 'atomic verified'
  else
    [[ $rc == 7 ]] && jq -e '.result == "not_verified"' "$tmp/atomic.json" >/dev/null || fail 'atomic not_verified'
  fi
}
pipeline() {
  local label=$1 target=${2:-legacy} tasks="$out/tasks.md" rc
  decide "$target"
  printf '| Id | Criterion | Kind | Command | Depends | Mutates |\r\n|---|---|---|---|---|---|\r\n' > "$tasks"
  bash "$core" tasks --manifest "$manifest" --tasks "$tasks" --out-dir "$out" >/dev/null || fail "$label tasks"
  rc=0; bash "$verify" run --tasks "$tasks" --out-dir "$out" --jobs 2 > "$tmp/verify.log" || rc=$?
  [[ $rc == 0 || $rc == 1 ]] || fail "$label verifier exit $rc"
  [[ -f "$out/aggregate.md" && -f "$out/timing.json" ]] || fail "$label verifier artifacts"
  rc=0; bash "$core" evaluate --manifest "$manifest" --out-dir "$out" --out "$out/core-gate.md" >/dev/null || rc=$?
  core_result="$(field "$out/core-gate.md" CORE_GATE)"
  case "$core_result:$rc" in PASS:0|FAIL:1|BLOCKED:7) ;; *) fail "$label core evaluation $core_result/$rc";; esac
  core_decide
  decision="$(field "$out/core-decision.md" FULL_GATE_DECISION)"
  full=NONE
  case "$decision" in diagnostic_full_gate|escalate_full_gate|policy) run_full;; core_gate_only) ;; *) fail "$label decision $decision";; esac
  bash "$core" verdict --core "$core_result" --phase1 PASS --decision "$decision" --full-gate "$full" > "$out/verdict.md" || fail "$label verdict"
  write_report "$out/verdict.md"
}

new_case pass
pipeline pass
has "$out/core-decision.md" 'FULL_GATE_DECISION: core_gate_only' 'PASS decision'
for key in HEAD TREE CONFIG_FINGERPRINT MANIFEST_FINGERPRINT; do
  [[ $(field "$out/core-decision.md" "$key") =~ ^[0-9a-f]{40}$ ]] || fail "PASS $key"
done
has "$out/verdict.md" 'FULL_GATE: NOT_REQUIRED' 'PASS full gate'
counter_is 0; atomic_is verified
ok 'AC-2 PASS: core only, bound evidence, verified'

new_case failure
export CORE_GATE_STUB_UNIT_A=fail
pipeline failure
has "$out/core-gate.md" 'CORE_GATE: FAIL' 'core assertion'
has "$out/core-decision.md" 'FULL_GATE_DECISION: diagnostic_full_gate' 'diagnostic decision'
has "$out/verdict.md" 'VERIFICATION: FAIL' 'core failure verdict'
has "$out/verdict.md" 'DIAGNOSTIC_FULL_GATE: PASS' 'diagnostic PASS'
has "$out/verdict.md" 'GATING_FAILURE: yes' 'core gating failure'
counter_is 1; atomic_is not_verified
ok 'AC-3 assertion failure stays FAIL after diagnostic PASS'

for result in FAIL TIMEOUT; do
  new_case "diagnostic-${result,,}"
  export CORE_GATE_STUB_UNIT_A=fail STUB_FULL_RESULT="$result"
  pipeline "diagnostic-$result"
  has "$out/verdict.md" 'VERIFICATION: FAIL' "diagnostic $result core failure"
  has "$out/verdict.md" "DIAGNOSTIC_FULL_GATE: $result" "diagnostic $result recorded"
  grep -q '^GATING_FAILURE: unit-a ' "$out/core-gate.md" || fail "diagnostic $result core node"
  has "$out/verdict.md" 'GATING_FAILURE: yes' "diagnostic $result gating failure"
  counter_is 1; atomic_is not_verified
done
ok 'AC-4 diagnostic FAIL and TIMEOUT preserve core failure'

for kind in skip timeout missing manifest; do
  new_case "blocked-$kind"
  case "$kind" in
    skip) export CORE_GATE_STUB_UNIT_A=skip; expected=unexpected_skip;;
    timeout) export CORE_GATE_STUB_UNIT_A=timeout CORE_GATE_STUB_SLEEP=3; expected=timeout;;
    missing) export CORE_GATE_STUB_UNIT_A=missing; expected=runner_missing;;
    manifest) expected=manifest_fingerprint_mismatch;;
  esac
  decide
  tasks="$out/tasks.md"
  printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n|---|---|---|---|---|---|\n' > "$tasks"
  bash "$core" tasks --manifest "$manifest" --tasks "$tasks" --out-dir "$out" >/dev/null || fail "$kind tasks"
  bash "$verify" run --tasks "$tasks" --out-dir "$out" --jobs 2 > "$tmp/verify.log" || :
  if [[ $kind == manifest ]]; then
    sed 's/^MANIFEST_FINGERPRINT: .*/MANIFEST_FINGERPRINT: 0000000000000000000000000000000000000000/' "$out/core/unit-a.md" > "$tmp/evidence.md"
    cp -- "$tmp/evidence.md" "$out/core/unit-a.md"
  fi
  expect_rc 7 "$kind evaluate" bash "$core" evaluate --manifest "$manifest" --out-dir "$out" --out "$out/core-gate.md"
  core_result="$(field "$out/core-gate.md" CORE_GATE)"
  has "$out/core-gate.md" 'CORE_GATE: BLOCKED' "$kind blocked"
  has "$out/core-gate.md" "CORE_REASON: $expected" "$kind reason"
  core_decide
  has "$out/core-decision.md" 'FULL_GATE_DECISION: escalate_full_gate' "$kind escalate"
  run_full
  bash "$core" verdict --core BLOCKED --phase1 PASS --decision escalate_full_gate --full-gate "$full" > "$out/verdict.md"
  not_required_never "$out/verdict.md" "$kind verdict"
  write_report "$out/verdict.md"
  counter_is 1; atomic_is not_verified
done
ok 'AC-5 skipped, timed out, missing runner, and fingerprint drift block'

for change in runner security; do
  new_case "risk-$change"
  if [[ $change == runner ]]; then path=plugins/x/scripts/run-quiet.sh; else path=plugins/x/scripts/hooks/a.sh; fi
  printf 'SELECTION=selective\nHEAD: %s\nCHANGE M %s\nDOMAIN alpha changed\n' "$head" "$path" > "$selection"
  pipeline "risk-$change"
  has "$out/core-decision.md" 'FULL_GATE_DECISION: policy' "$change policy"
  has "$out/full-gate.md" 'RISK: full' "$change risk"
  not_required_never "$out/verdict.md" "$change verdict"
  counter_is 1
done
new_case release
pipeline release release
has "$out/full-gate.md" 'FULL_GATE_DECISION: release_ci_required' 'release base'
has "$out/core-decision.md" 'FULL_GATE_DECISION: policy' 'release core policy'
not_required_never "$out/verdict.md" 'release verdict'
counter_is 1
ok 'AC-6 runner/security risk and release target retain policy'

new_case drift
pipeline drift
atomic_is verified
cp -- "$out/core-gate.md" "$tmp/core-clean.md"
for key in HEAD TREE CONFIG_FINGERPRINT MANIFEST_FINGERPRINT; do
  sed "s/^$key: .*/$key: 0000000000000000000000000000000000000000/" "$tmp/core-clean.md" > "$out/core-gate.md"
  core_decide
  has "$out/core-decision.md" 'FULL_GATE_DECISION: escalate_full_gate' "$key drift decision"
  bash "$core" verdict --core PASS --phase1 PASS --decision escalate_full_gate --full-gate NONE > "$out/drift-verdict.md"
  not_required_never "$out/drift-verdict.md" "$key drift verdict"
done
cp -- "$tmp/core-clean.md" "$out/core-gate.md"
core_decide
has "$out/core-decision.md" 'FULL_GATE_DECISION: core_gate_only' 'clean core decision restored'
atomic_is verified
# TREE-only drift: same HEAD, an uncommitted worktree change after the core PASS.
printf 'drift\n' > "$repo/tree-drift.txt"
atomic_is not_verified
rm -f -- "$repo/tree-drift.txt"
atomic_is verified
# A stale HEAD or configuration in old core-only evidence is rejected by verified.
cp -- "$out/core-decision.md" "$tmp/drift-decision.md"
sed 's/^HEAD: .*/HEAD: 0000000000000000000000000000000000000000/' "$tmp/drift-decision.md" > "$out/core-decision.md"
atomic_is not_verified
cp -- "$tmp/drift-decision.md" "$out/core-decision.md"
export CLAUDE_ISSUE_RISK_PATHS='security=src/*'
core_decide
has "$out/core-decision.md" 'FULL_GATE_DECISION: escalate_full_gate' 'current config drift'
atomic_is not_verified
unset CLAUDE_ISSUE_RISK_PATHS
printf '\n' >> "$manifest"
core_decide
has "$out/core-decision.md" 'FULL_GATE_DECISION: escalate_full_gate' 'current manifest drift'
atomic_is not_verified
ok 'AC-6 HEAD, TREE, config and manifest decision drift; stale evidence rejection by verified'

for mode in unset off unknown invalid; do
  new_case "mode-$mode"
  if [[ $mode == unset ]]; then
    unset CLAUDE_ISSUE_CORE_GATE_MODE
    jq 'del(.env.CLAUDE_ISSUE_CORE_GATE_MODE)' "$repo/.claude/settings.json" > "$tmp/settings-unset.json"
    cp -- "$tmp/settings-unset.json" "$repo/.claude/settings.json"
  else
    export CLAUDE_ISSUE_CORE_GATE_MODE="$mode"
  fi
  if [[ $mode == invalid ]]; then
    export CLAUDE_ISSUE_CORE_GATE_MODE=active
    printf '{}\n' > "$manifest"
  fi
  decide
  # Policy-only baseline and inactive core use the same verdict mapping.
  bash "$core" verdict --core INACTIVE --phase1 PASS --decision policy --full-gate PASS > "$tmp/policy-only.md"
  printf 'CORE_GATE_RESULT: 1\nHEAD: %s\nTREE: %s\nCONFIG_FINGERPRINT: %s\nMANIFEST_FINGERPRINT: unavailable\nCORE_GATE: PASS\nCORE_REASON: none\nGATING_FAILURE: -\n' \
    "$(field "$out/full-gate.md" HEAD)" "$(field "$out/full-gate.md" TREE)" "$(field "$out/full-gate.md" CONFIG_FINGERPRINT)" > "$out/core-gate.md"
  core_decide
  has "$out/core-decision.md" 'FULL_GATE_DECISION: policy' "$mode policy"
  if [[ $mode == invalid ]]; then has "$out/core-decision.md" 'REASON: core_invalid' 'invalid manifest reason'; else has "$out/core-decision.md" 'REASON: core_inactive' "$mode inactive reason"; fi
  run_full
  bash "$core" verdict --core INACTIVE --phase1 PASS --decision "$(field "$out/core-decision.md" FULL_GATE_DECISION)" --full-gate "$full" > "$out/verdict.md"
  cmp -s -- "$tmp/policy-only.md" "$out/verdict.md" || fail "$mode differs from policy-only verdict"
  counter_is 1
done
ok 'AC-1 unset, off, unknown, invalid manifest follow unchanged policy'

new_case overlap
# Brief work in each independent node gives the event reporter a measurable span.
cat > "$tmp/barrier.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
id=$1; shift
case "$id" in
  unit-a|unit-b) sleep 1 ;;
esac
exec bash "$STUB_RUNNER" "$id"
SH
chmod +x "$tmp/barrier.sh"
export STUB_RUNNER="$runner"
jq --arg wrapper "$tmp/barrier.sh" '.profiles[0].nodes |= map(.command = ("bash " + $wrapper + " " + .id) | .timeoutSeconds = 60 | if .id == "dependent" then .requires = ["serial-db"] else . end)' "$manifest" > "$tmp/overlap-manifest.json"
cp -- "$tmp/overlap-manifest.json" "$manifest"
pipeline overlap
if ! grep -Fqx 'CORE_GATE: PASS' < <(tr -d '\r' < "$out/core-gate.md"); then
  cat "$out/core-gate.md" >&2
  for log in "$out"/core/*.log; do cat "$log" >&2; done
  fail 'overlap core PASS'
fi
events=("$out"/events/*)
[[ ${#events[@]} == 1 && -d ${events[0]} ]] || fail 'one event run'
event_dir=${events[0]}
for id in unit-a unit-b serial-db dependent; do
  [[ -f "$out/tasks/CORE-$id.md" && -f "$out/core/$id.md" && -f "$event_dir/CORE-$id.jsonl" ]] || fail "$id evidence"
  [[ $(find "$out/tasks" -maxdepth 1 -type f -name "CORE-$id.md" | wc -l | tr -d '[:space:]\r') == 1 ]] || fail "$id duplicate task evidence"
  [[ $(find "$out/core" -maxdepth 1 -type f -name "$id.md" | wc -l | tr -d '[:space:]\r') == 1 ]] || fail "$id duplicate core evidence"
done
start() { jq -r 'select(.event=="START") | .t_ms' "$event_dir/CORE-$1.jsonl" | tr -d '\r'; }
end() { jq -r 'select(.event=="END") | .t_ms' "$event_dir/CORE-$1.jsonl" | tr -d '\r'; }
a_start=$(start unit-a); b_start=$(start unit-b); a_end=$(end unit-a); b_end=$(end unit-b)
[[ $a_start =~ ^[0-9]+$ && $b_start =~ ^[0-9]+$ && $a_end =~ ^[0-9]+$ && $b_end =~ ^[0-9]+$ ]] || fail 'parallel event timestamps'
if ! (( a_start < b_end && b_start < a_end )); then
  cat "$event_dir/CORE-unit-a.jsonl" "$event_dir/CORE-unit-b.jsonl" >&2
  fail 'independent nodes did not overlap'
fi
serial_start=$(start serial-db); serial_end=$(end serial-db); dep_start=$(start dependent); dep_end=$(end dependent)
(( serial_start >= a_end && serial_start >= b_end )) || fail 'serialOnly/mutates overlapped parallel nodes'
(( dep_start >= serial_end )) || fail 'dependent node overlapped mutating node'
counter_is 0; atomic_is verified
ok 'AC-8 parallel overlap, serial ordering, one evidence record per node'
