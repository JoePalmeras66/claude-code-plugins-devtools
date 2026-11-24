#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
plugin_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
tmp="$(fixture_tmpdir gate-dedup)"
trap 'rm -rf -- "$tmp"' EXIT
repo="$tmp/repo"; mkdir -p "$repo/tests" "$tmp/counters"
dedup="$plugin_root/scripts/gate-dedup.sh"
builder="$plugin_root/scripts/selective-tasks.sh"
policy="$plugin_root/scripts/full-gate-policy.sh"
runner="$plugin_root/scripts/verify-tasks.sh"
gate="$plugin_root/scripts/parallel-gate.sh"
die() { echo "not ok - $1" >&2; exit 1; }
ok() { echo "ok - $1"; }
invoke() { local want="$1"; shift; rc=0; output="$("$@" 2>&1)" || rc=$?; [[ $rc == "$want" ]] || die "exit $want for $*; got $rc: $output"; }
has() { grep -Fq -- "$2" "$1" || die "$3: missing $2"; }
sha() { git hash-object --stdin | tr -d '\r'; }

for name in a b serial; do
  marker=''; [[ $name != serial ]] || marker='# issue-workflow: serial-only'
  cat > "$repo/tests/test-$name.sh" <<EOF
#!/usr/bin/env bash
$marker
echo '$name' >> "\$COUNTER_FILE"
[[ "\${FAIL_FILE:-}" != '$name' ]]
EOF
done
git -C "$repo" init -q
git -C "$repo" config core.autocrlf false
git -C "$repo" config core.excludesfile /dev/null
{
  printf 'commit refs/heads/master\nauthor Test <test@example.com> 1 +0000\ncommitter Test <test@example.com> 1 +0000\ndata 8\ninitial\n'
  for name in a b serial; do
    file="$repo/tests/test-$name.sh"; size="$(wc -c < "$file" | tr -d ' ')"
    printf 'M 100644 inline tests/%s.sh\ndata %s\n' "$name" "$size"
    cat "$file"; printf '\n'
  done
  printf '\n'
} | git -C "$repo" fast-import --quiet
git -C "$repo" read-tree HEAD
cd "$repo"
export COUNTER_FILE="$tmp/counters/count" CLAUDE_ISSUE_GATE_DEDUP=on
export CLAUDE_ISSUE_SELECTIVE_MODE=active CLAUDE_ISSUE_INTEGRATION_BRANCH=develop
export CLAUDE_ISSUE_VERIFY_PARALLEL_CMD="bash $gate tests/test-*.sh"
head_sha="$(git rev-parse HEAD | tr -d '\r')"
fp="$(printf 'fixture' | sha)"
selection="$tmp/selection.raw"; inventory="$tmp/inventory.json"
mandatory="$tmp/mandatory.md"; tasks="$tmp/tasks.md"; decisions="$tmp/decisions.md"
full_gate="$tmp/full-gate.md"; proof="$tmp/dedup.md"; out_dir="$tmp/verification"
mkdir -p "$out_dir"
cat > "$inventory" <<'JSON'
{"format":"issue-workflow.test-inventory","schemaVersion":1,"domains":[{"id":"core","paths":["tests"],"configPaths":[],"testPaths":[],"interfaces":["core.api"],"consumes":[]}],"tests":[{"id":"a","domain":"core","class":"unit","cost":"low","adapter":"shell-internal","command":{"capability":"verify.focused","args":"tests/test-a.sh"}},{"id":"b","domain":"core","class":"unit","cost":"low","adapter":"shell-internal","command":{"capability":"verify.focused","args":"tests/test-b.sh"}},{"id":"serial","domain":"core","class":"unit","cost":"low","adapter":"shell-internal","command":{"capability":"verify.focused","args":"tests/test-serial.sh"}}],"sharedPaths":[],"overrides":[]}
JSON
cat > "$mandatory" <<'MD'
| Id | Criterion | Kind | Command | Depends | Mutates |
|---|---|---|---|---|---|
| AC-1 | acceptance | command | true | - | no |
| ALWAYS-1 | integrity | command | true | - | no |
MD
make_selection() {
  local mode="$1" id hash
  printf 'SELECTION=%s\nBASE: %s\nHEAD: %s\nWORKTREE: included\nFINGERPRINT: %s\n' "$mode" "$head_sha" "$head_sha" "$fp" > "$selection"
  for id in a b serial; do hash="$(printf '%s %s' "$fp" "$id" | sha)"; printf 'DECISION %s selected all %s\n' "$id" "$hash" >> "$selection"; done
  printf 'SELECTED: 3\nNOT_SELECTED: 0\n' >> "$selection"
}
make_selection all
invoke 0 bash "$builder" build --selection "$selection" --inventory "$inventory" --mandatory "$mandatory" --out "$tasks" --decisions "$decisions"
invoke 0 bash "$policy" decide --mode local --selection "$selection" --target integration --out "$full_gate"
has "$full_gate" 'FULL_GATE_DECISION: local_required' decision
prove() { invoke 0 bash "$dedup" prove --selection "$selection" --inventory "$inventory" --tasks "$tasks" --full-gate "$full_gate" --out "$proof"; }
expect_off() {
  local reason="$1" before
  before="$(sha < "$tasks")"
  prove
  [[ $output == "GATE_DEDUP: off reason=$reason" ]] || die "expected $reason, got $output; inventory=$(jq -c '.tests[] | [.id,.adapter,.command.capability,.command.args]' "$inventory" | tr '\n' ';')"
  [[ "$(sha < "$tasks")" == "$before" ]] || die "tasks changed on $reason"
  ok "fallback $reason"
}
original_tasks="$tmp/original-tasks.md"; cp "$tasks" "$original_tasks"

# The ordinary path executes each selected test and then executes the full gate.
invoke 0 bash "$runner" run --tasks "$tasks" --out-dir "$out_dir" --jobs 2
invoke 0 bash "$builder" check --tasks "$tasks" --out-dir "$out_dir" --criteria-count 1 --decisions "$decisions"
invoke 0 bash "$gate" --jobs 2 tests/test-*.sh
for name in a b serial; do [[ "$(grep -c "^$name$" "$COUNTER_FILE")" == 2 ]] || die "before counter $name"; done
ok 'counter-before=2'
: > "$COUNTER_FILE"

export CLAUDE_ISSUE_GATE_DEDUP=off
expect_off disabled
export CLAUDE_ISSUE_GATE_DEDUP=on
make_selection selective; expect_off selection_not_all; make_selection all
cp "$full_gate" "$tmp/full-original"
sed 's/FULL_GATE_DECISION: local_required/FULL_GATE_DECISION: selective_only/' "$tmp/full-original" > "$full_gate"
expect_off decision_not_local
sed 's/BRANCH_TARGET: integration/BRANCH_TARGET: release/' "$tmp/full-original" > "$full_gate"
expect_off release_target
cp "$tmp/full-original" "$full_gate"
sed "s/HEAD: $head_sha/HEAD: 0000000000000000000000000000000000000000/" "$tmp/full-original" > "$full_gate"
expect_off head_drift; cp "$tmp/full-original" "$full_gate"
echo drift > tests/untracked; expect_off tree_drift; rm tests/untracked
export CLAUDE_ISSUE_VERIFY_TASK_JOBS=3; expect_off config_drift; unset CLAUDE_ISSUE_VERIFY_TASK_JOBS
export CLAUDE_ISSUE_VERIFY_PARALLEL_CMD='for f in tests/test-*.sh; do bash "$f"; done'
invoke 0 bash "$policy" decide --mode local --selection "$selection" --target integration --out "$full_gate"
expect_off gate_command_unprovable
export CLAUDE_ISSUE_VERIFY_PARALLEL_CMD="bash $gate tests/test-*.sh"
cp "$tmp/full-original" "$full_gate"
cp "$inventory" "$tmp/inventory-original"
sed 's/"adapter":"shell-internal"/"adapter":"subagent"/' "$tmp/inventory-original" > "$inventory"
invoke 0 bash "$policy" decide --mode local --selection "$selection" --target integration --out "$full_gate"
expect_off dynamic_collection; cp "$tmp/inventory-original" "$inventory"
sed 's/"id":"serial","domain"/"id":"extra","domain"/' "$tmp/inventory-original" > "$inventory"
invoke 0 bash "$policy" decide --mode local --selection "$selection" --target integration --out "$full_gate"
expect_off coverage_mismatch; cp "$tmp/inventory-original" "$inventory"
cp "$original_tasks" "$tmp/tasks-original"
sed 's/bash tests\/test-a.sh/bash tests\/test-b.sh/' "$tmp/tasks-original" > "$tasks"
cp "$tmp/full-original" "$full_gate"
expect_off command_not_equivalent
cp "$tmp/tasks-original" "$tasks"
cp tests/test-serial.sh "$tmp/serial-original"
printf '# issue-workflow: skip\n' >> tests/test-serial.sh
invoke 0 bash "$policy" decide --mode local --selection "$selection" --target integration --out "$full_gate"
expect_off skip_marker
cp "$tmp/serial-original" tests/test-serial.sh; cp "$tmp/full-original" "$full_gate"

# Regression (issue 401): under parallel load the TMPDIR scratch dir vanished
# mid-run and the shared_gate proof failed with "malformed inventory". A mktemp
# shim records every call: gate-dedup.sh must create its own scratch dir beside the
# output, not under TMPDIR, and must leave none behind.
shim="$tmp/mktemp-shim"; mkdir -p "$shim"; real_mktemp="$(command -v mktemp)"
cat > "$shim/mktemp" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tmp/mktemp-calls"
exec "$real_mktemp" "\$@"
EOF
chmod +x "$shim/mktemp"; : > "$tmp/mktemp-calls"
calls() { tr '\n' ';' < "$tmp/mktemp-calls"; }
rc=0; output="$(PATH="$shim:$PATH" bash "$dedup" prove --selection "$selection" --inventory "$inventory" --tasks "$tasks" --full-gate "$full_gate" --out "$proof" 2>&1)" || rc=$?
[[ $rc == 0 && $output == 'GATE_DEDUP: on reason=shared_gate' ]] || die "proof with mktemp shim: rc=$rc $output"
grep -Fxq -- "-d $(dirname -- "$proof")/.gate-dedup-scratch.XXXXXX" "$tmp/mktemp-calls" || die "scratch not beside the proof: $(calls)"
! compgen -G "$(dirname -- "$proof")/.gate-dedup-scratch.*" >/dev/null || die 'scratch dir left beside the proof'
ok 'proof scratch independent of TMPDIR'

prove
[[ $output == 'GATE_DEDUP: on reason=shared_gate' ]] || die "proof: $output"
invoke 0 bash "$dedup" apply --tasks "$tasks" --dedup "$proof"
has "$tasks" '| AC-1 |' mandatory_ac
has "$tasks" '| ALWAYS-1 |' mandatory_always
! grep -Fq '| SEL-' "$tasks" || die 'SEL rows remain'
[[ -r "$tmp/deferred.md" ]] || die 'deferred missing'
invoke 0 bash "$runner" run --tasks "$tasks" --out-dir "$tmp/dedup-verification" --jobs 2
grep -Eq '^\| AC-1 \|.*\| PASS \|' "$tmp/dedup-verification/tasks/AC-1.md" || die ac_evidence
grep -Eq '^\| ALWAYS-1 \|.*\| PASS \|' "$tmp/dedup-verification/tasks/ALWAYS-1.md" || die always_evidence
invoke 5 bash "$builder" check --tasks "$tasks" --out-dir "$tmp/dedup-verification" --criteria-count 1 --decisions "$decisions" --deferred "$proof"
has "$tmp/dedup-verification/selection-check.md" 'SELECTION_VERDICT: PENDING_FULL_GATE' pending
invoke 0 bash "$gate" --jobs 2 tests/test-*.sh
printf '%s\n' "$output" > "$tmp/gate.log"
printf 'FULL_GATE: PASS\n' > "$tmp/gate-result.md"
has "$tmp/gate-result.md" 'FULL_GATE: PASS' gate_pass
ok 'FULL_GATE: PASS'
evidence="$tmp/dedup-evidence.md"
invoke 0 bash "$dedup" reconcile --dedup "$proof" --gate-log "$tmp/gate.log" --full-gate-result PASS --out "$evidence"
has "$evidence" 'DEDUP_RESULT: PASS' reconcile_pass
invoke 0 bash "$builder" check --tasks "$tasks" --out-dir "$tmp/dedup-verification" --criteria-count 1 --decisions "$decisions" --deferred "$evidence"
has "$tmp/dedup-verification/selection-check.md" 'SELECTION_VERDICT: PASS' final_check
ok 'final SELECTION_VERDICT PASS'
for name in a b serial; do [[ "$(grep -c "^$name$" "$COUNTER_FILE")" == 1 ]] || die "after counter $name"; done
ok 'counter-after=1'

invoke 7 bash "$dedup" reconcile --dedup "$proof" --gate-log /dev/null --full-gate-result PASS --out "$evidence"
has "$evidence" 'BLOCKED missing_gate_evidence' missing_line
ok 'missing gate line blocks'
invoke 7 bash "$dedup" reconcile --dedup "$proof" --gate-log "$tmp/gate.log" --full-gate-result SKIPPED --out "$evidence"
has "$evidence" 'BLOCKED not_executed' skipped
ok 'skipped gate blocks'
invoke 1 bash "$dedup" reconcile --dedup "$proof" --gate-log "$tmp/gate.log" --full-gate-result FAIL --out "$evidence"
has "$evidence" 'DEDUP_RESULT: FAIL' failed
invoke 1 bash "$builder" check --tasks "$tasks" --out-dir "$tmp/dedup-verification" --criteria-count 1 --decisions "$decisions" --deferred "$evidence"
ok 'failed gate fails final check'
export FAIL_FILE=b
invoke 1 bash "$gate" --jobs 2 tests/test-*.sh
printf '%s\n' "$output" > "$tmp/failing-gate.log"
has "$tmp/failing-gate.log" 'FAIL tests/test-b.sh exit=' failing_test
invoke 1 bash "$dedup" reconcile --dedup "$proof" --gate-log "$tmp/failing-gate.log" --full-gate-result FAIL --out "$evidence"
has "$evidence" 'DEDUP_RESULT: FAIL' failing_test_reconcile
unset FAIL_FILE
ok 'failing test in gate fails reconcile'
echo drift > tests/untracked
invoke 7 bash "$dedup" reconcile --dedup "$proof" --gate-log "$tmp/gate.log" --full-gate-result PASS --out "$evidence"
has "$evidence" 'BLOCKED drift' drift
rm tests/untracked
ok 'reconcile drift blocks'

# Task runner serial mode still leaves the deferred tests to the gate exactly once.
: > "$COUNTER_FILE"
export CLAUDE_ISSUE_VERIFY_TASK_PARALLEL=off
invoke 0 bash "$runner" run --tasks "$tasks" --out-dir "$tmp/serial-verification" --jobs 2
invoke 0 bash "$gate" --jobs 2 tests/test-*.sh
for name in a b serial; do [[ "$(grep -c "^$name$" "$COUNTER_FILE")" == 1 ]] || die "serial mode counter $name"; done
ok 'task parallel off counter-after=1'
