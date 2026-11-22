#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"

tmp="$(fixture_tmpdir selective-tasks)"
trap 'rm -rf -- "$tmp"' EXIT
repo="$tmp/repo"
mkdir -p "$repo/src/a" "$repo/src/b"
selector="$plugin_root/scripts/change-impact.sh"
builder="$plugin_root/scripts/selective-tasks.sh"
runner="$plugin_root/scripts/verify-tasks.sh"
evidence_script="$plugin_root/scripts/evidence-impact.sh"
inventory="$tmp/inventory.json"
selection="$tmp/selection.raw"
mandatory="$tmp/mandatory.md"
tasks="$tmp/tasks.md"
decisions="$tmp/selection.md"
out_dir="$tmp/verification"
mkdir -p "$out_dir"

atomic() { local target="$1" scratch; scratch="$(mktemp "$(dirname "$target")/.fixture.XXXXXX")"; cat > "$scratch"; mv -f "$scratch" "$target"; }
ok() { printf 'ok - %s\n' "$1"; }
die() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
contains() { grep -Fqx -- "$2" "$1" || die "$3: missing $2"; }
absent() { ! grep -Fq -- "$2" "$1" || die "$3: unexpected $2"; }
invoke() {
  local expected="$1"; shift
  local rc=0
  output="$("$@" 2>&1)" || rc=$?
  [[ $rc == "$expected" ]] || die "exit code for $*: expected $expected, got $rc ($output)"
}
row() { printf '| %s | %s | %s | %s | %s | %s |\n' "$@"; }
table() {
  local target="$1"; shift
  { printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n|---|---|---|---|---|---|\n'; printf '%s\n' "$@"; } | atomic "$target"
}
build() { invoke "$1" bash "$builder" build --selection "$selection" --inventory "$inventory" --mandatory "$mandatory" --out "$tasks" --decisions "$decisions"; }
check_tasks() {
  local expected="$1" verdict="$2"; shift 2
  invoke "$expected" bash "$builder" check --tasks "$tasks" --out-dir "$out_dir" --criteria-count 2 --decisions "$decisions" "$@"
  contains "$out_dir/selection-check.md" "SELECTION_VERDICT: $verdict" "check $verdict"
  [[ $output == *"SELECTION_VERDICT: $verdict"* ]] || die "stdout verdict $verdict"
}
run_tasks() { invoke "$1" bash "$runner" run --tasks "$tasks" --out-dir "$out_dir" --jobs 2; }

cat <<'JSON' | atomic "$inventory"
{
  "format":"issue-workflow.test-inventory","schemaVersion":1,
  "domains":[
    {"id":"a","paths":["src/a"],"configPaths":[],"testPaths":[],"interfaces":["a.api"],"consumes":[]},
    {"id":"b","paths":["src/b"],"configPaths":[],"testPaths":[],"interfaces":["b.api"],"consumes":["a"]}
  ],
  "tests":[
    {"id":"a-test","domain":"a","class":"unit","cost":"low","adapter":"shell-internal","command":{"explicit":"exit 0"}},
    {"id":"b-test","domain":"b","class":"unit","cost":"low","adapter":"shell-internal","command":{"explicit":"true"}}
  ],
  "sharedPaths":[],"overrides":[]
}
JSON
printf 'original\n' | atomic "$repo/src/a/code"
printf 'original\n' | atomic "$repo/src/b/code"
git -C "$repo" init -q
git -C "$repo" config core.autocrlf false
git -C "$repo" config core.excludesfile /dev/null
{
  printf 'commit refs/heads/master\nauthor Test <test@example.com> 1 +0000\ncommitter Test <test@example.com> 1 +0000\ndata 8\ninitial\n'
  for path in src/a/code src/b/code; do printf 'M 100644 inline %s\ndata 9\noriginal\n' "$path"; done
  printf '\n'
} | git -C "$repo" fast-import --quiet
git -C "$repo" read-tree HEAD

table "$mandatory" \
  "$(row AC-1 AC-1 command true - no)" \
  "$(row AC-2 AC-2 command true - no)" \
  "$(row ALWAYS-integrity integrity command true - no)"
printf 'changed b\n' | atomic "$repo/src/b/code"
invoke 0 bash "$selector" -C "$repo" select --inventory "$inventory" --out "$selection"
contains "$selection" 'SELECTION=selective' first
grep -Eq '^DECISION a-test not_selected not_impacted [0-9a-f]{40}$' "$selection" || die 'a not selected'
grep -Eq '^DECISION b-test selected domain_changed:b [0-9a-f]{40}$' "$selection" || die 'b selected'
fp="$(sed -n 's/^FINGERPRINT: //p' "$selection")"
contains "$selection" "DECISION b-test selected domain_changed:b $(printf '%s %s' "$fp" b-test | git hash-object --stdin)" first
build 0
contains "$tasks" '| SEL-b-test | selected:domain_changed:b | test | true | - | no |' first
absent "$tasks" 'SEL-a-test' first
for id in AC-1 AC-2 ALWAYS-integrity; do
  grep -Fqx -- "$(grep -F "| $id |" "$mandatory")" "$tasks" || die "mandatory row changed: $id"
done
grep -Eq '^\| a-test \| not_selected \| not_impacted \| [0-9a-f]{40} \| - \| not_selected \|$' "$decisions" || die 'not_selected decision row'
absent "$decisions" 'PASS' first
absent "$decisions" 'reused' first
run_tasks 0
check_tasks 0 PASS
contains "$out_dir/selection-check.md" 'NOT_SELECTED: 1' first
contains "$out_dir/selection-check.md" 'FAIL_FAST_NOT_RUN: 0' first
[[ ! -e "$out_dir/tasks/SEL-a-test.md" ]] || die 'not_selected evidence created'
ok 'first run selects only b and preserves mandatory rows'

# Shared AC evidence must preserve selection decisions and count every criterion.
cp "$decisions" "$tmp/selection-shared-off.md"
export CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE=on
build 0
cmp -s "$tmp/selection-shared-off.md" "$decisions" || die 'shared evidence changed selection fingerprints'
run_tasks 0
check_tasks 0 PASS
for id in AC-1 AC-2; do
  contains "$out_dir/selection-check.md" "| criterion | $id | PASS |" shared_criterion
done
contains "$out_dir/selection-check.md" '| tasks | aggregate | PASS |' shared_aggregate
contains "$out_dir/selection-check.md" '| not_selected | SEL-a-test | not_selected |' shared_not_selected
[[ ! -e "$out_dir/tasks/SEL-a-test.md" ]] || die 'shared run created not_selected evidence'
contains "$out_dir/tasks/AC-1.md" 'Shared-Members: AC-2' shared_leader
contains "$out_dir/tasks/AC-2.md" 'Shared: AC-1' shared_member
shared_fp="$(sed -n 's/^Fingerprint: //p' "$out_dir/tasks/AC-1.md")"
[[ -n $shared_fp ]] || die 'shared leader fingerprint missing'
contains "$out_dir/tasks/AC-2.md" "Fingerprint: $shared_fp" shared_member_fp
cp "$out_dir/tasks/AC-1.md" "$tmp/shared-leader.md"
ok 'shared AC members pass selection without changing not_selected decisions or fingerprints'

rm -f -- "$out_dir/tasks/AC-1.md"
check_tasks 7 BLOCKED
contains "$out_dir/selection-check.md" '| tasks | aggregate | BLOCKED |' shared_missing_leader
cat "$tmp/shared-leader.md" | atomic "$out_dir/tasks/AC-1.md"
ok 'missing shared leader blocks selection aggregate'

sed 's/^Fingerprint: .*/Fingerprint: changed/' "$tmp/shared-leader.md" | atomic "$out_dir/tasks/AC-1.md"
check_tasks 7 BLOCKED
contains "$out_dir/selection-check.md" '| tasks | aggregate | BLOCKED |' shared_tampered_leader
cat "$tmp/shared-leader.md" | atomic "$out_dir/tasks/AC-1.md"
unset CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE
ok 'tampered shared leader blocks selection aggregate'

cp "$out_dir/tasks/SEL-b-test.md" "$tmp/selected-pass.md"
cp "$out_dir/tasks/AC-1.md" "$tmp/ac1-pass.md"
cp "$out_dir/tasks/AC-2.md" "$tmp/ac2-pass.md"
fail_fast_head="$(git rev-parse HEAD)"
cat <<EOF | atomic "$out_dir/tasks/SEL-b-test.md"
| Id | Criterion | Kind | Command | Exit | Ms | Result | Group | Log |
|---|---|---|---|---|---|---|---|---|
| SEL-b-test | selected:domain_changed:b | test | true | - | 0 | BLOCKED | parallel | $out_dir/logs/SEL-b-test.log |
Reason: not_run_due_to_fail_fast cause=AC-2 exit=9 run=run-1 attempt=attempt-1 head=$fail_fast_head tree=-
EOF
cat <<EOF | atomic "$out_dir/tasks/AC-2.md"
| Id | Criterion | Kind | Command | Exit | Ms | Result | Group | Log |
|---|---|---|---|---|---|---|---|---|
| AC-2 | AC-2 | command | true | 9 | 0 | FAIL | parallel | $out_dir/logs/AC-2.log |
EOF
check_tasks 1 FAIL
contains "$out_dir/selection-check.md" '| selected | SEL-b-test | BLOCKED not_run_due_to_fail_fast |' fail_fast_selected
contains "$out_dir/selection-check.md" 'FAIL_FAST_NOT_RUN: 1' fail_fast_count

sed 's/head=[^ ]* tree=/head=0000000000000000000000000000000000000000 tree=/' \
  "$out_dir/tasks/SEL-b-test.md" | atomic "$tmp/stale-fast.md"
cat "$tmp/stale-fast.md" | atomic "$out_dir/tasks/SEL-b-test.md"
check_tasks 1 FAIL
contains "$out_dir/selection-check.md" '| selected | SEL-b-test | BLOCKED fail_fast_stale |' fail_fast_stale

cat "$tmp/selected-pass.md" | atomic "$out_dir/tasks/SEL-b-test.md"
cat <<EOF | atomic "$out_dir/tasks/AC-1.md"
| Id | Criterion | Kind | Command | Exit | Ms | Result | Group | Log |
|---|---|---|---|---|---|---|---|---|---|
| AC-1 | AC-1 | command | true | - | 0 | BLOCKED | parallel | $out_dir/logs/AC-1.log |
Reason: not_run_due_to_fail_fast cause=AC-2 exit=9 run=- attempt=- head=$fail_fast_head tree=-
EOF
check_tasks 1 FAIL
contains "$out_dir/selection-check.md" '| fail_fast | AC-1 | BLOCKED fail_fast_mandatory |' fail_fast_mandatory
contains "$out_dir/selection-check.md" 'FAIL_FAST_NOT_RUN: 1' fail_fast_mandatory_count

cat "$tmp/ac1-pass.md" | atomic "$out_dir/tasks/AC-1.md"
cat "$tmp/ac2-pass.md" | atomic "$out_dir/tasks/AC-2.md"
cat <<EOF | atomic "$out_dir/tasks/SEL-b-test.md"
| Id | Criterion | Kind | Command | Exit | Ms | Result | Group | Log |
|---|---|---|---|---|---|---|---|---|---|
| SEL-b-test | selected:domain_changed:b | test | true | - | 0 | BLOCKED | parallel | $out_dir/logs/SEL-b-test.log |
Reason: not_run_due_to_fail_fast cause=AC-2 exit=9 run=- attempt=- head=$fail_fast_head tree=-
EOF
check_tasks 7 BLOCKED
contains "$out_dir/selection-check.md" '| fail_fast | aggregate | BLOCKED fail_fast_without_fail |' fail_fast_without_fail
contains "$out_dir/selection-check.md" 'FAIL_FAST_NOT_RUN: 1' fail_fast_without_fail_count
cat "$tmp/selected-pass.md" | atomic "$out_dir/tasks/SEL-b-test.md"
ok 'fail-fast evidence blocks selected and mandatory tasks and checks aggregate consistency'

cp "$tasks" "$tmp/executed-tasks.md"
grep -Fv '| SEL-b-test |' "$tasks" | atomic "$tmp/deferred-tasks.md"
cat "$tmp/deferred-tasks.md" | atomic "$tasks"
deferred_head="$(git rev-parse HEAD)"
deferred_tree="$(git rev-parse HEAD^{tree})"
cat <<EOF | atomic "$tmp/dedup.md"
GATE_DEDUP: on
REASON: shared_gate
HEAD: $deferred_head
TREE: $deferred_tree
CONFIG_FINGERPRINT: $fp
GATE_COMMAND: bash verify.sh
FILES: 1
SET_HASH: $fp
| Task | File | Group |
|---|---|---|
| SEL-b-test | tests/b.sh | shared |
EOF
check_tasks 5 PENDING_FULL_GATE --deferred "$tmp/dedup.md"
contains "$out_dir/selection-check.md" '| deferred | SEL-b-test | PENDING full_gate |' pending_deferred
contains "$out_dir/selection-check.md" '| not_selected | SEL-a-test | not_selected |' pending_not_selected

cat <<EOF | atomic "$tmp/dedup-evidence.md"
DEDUP_RESULT: PASS
HEAD: $deferred_head
TREE: $deferred_tree
CONFIG_FINGERPRINT: $fp
SET_HASH: $fp
| Task | File | Result | Evidence |
|---|---|---|---|
| SEL-b-test | tests/b.sh | PASS | PASS tests/b.sh exit=0 |
EOF
check_tasks 0 PASS --deferred "$tmp/dedup-evidence.md"
contains "$out_dir/selection-check.md" '| deferred | SEL-b-test | PASS |' reconciled_pass
sed 's/| PASS | PASS tests\/b.sh exit=0 |/| FAIL | FAIL tests\/b.sh exit=1 |/' "$tmp/dedup-evidence.md" | atomic "$tmp/dedup-fail.md"
check_tasks 1 FAIL --deferred "$tmp/dedup-fail.md"
contains "$out_dir/selection-check.md" '| deferred | SEL-b-test | FAIL |' reconciled_fail
sed '/| SEL-b-test | tests\/b.sh | PASS |/d' "$tmp/dedup-evidence.md" | atomic "$tmp/dedup-missing.md"
check_tasks 7 BLOCKED --deferred "$tmp/dedup-missing.md"
contains "$out_dir/selection-check.md" '| selected | SEL-b-test | BLOCKED missing_selected |' missing_evidence_row
sed "s/^HEAD: $deferred_head/HEAD: $fp/" "$tmp/dedup-evidence.md" | atomic "$tmp/dedup-drift.md"
check_tasks 7 BLOCKED --deferred "$tmp/dedup-drift.md"
contains "$out_dir/selection-check.md" '| deferred | SEL-b-test | BLOCKED head_drift |' deferred_head_drift
cat "$tmp/executed-tasks.md" | atomic "$tasks"
check_tasks 7 BLOCKED --deferred "$tmp/dedup.md"
contains "$out_dir/selection-check.md" '| deferred | SEL-b-test | BLOCKED duplicate_execution |' duplicate_execution
invoke 3 bash "$builder" check --tasks "$tasks" --out-dir "$out_dir" --criteria-count 2 --decisions "$decisions" --deferred "$tmp/absent-dedup.md"
ok 'deferred proof and evidence reconciliation'

# CORE rows participate in task evidence, but never supply criterion coverage.
{ cat "$tasks"; row CORE-unit-a CORE command true - no; } | atomic "$tmp/with-core.md"
cat "$tmp/with-core.md" | atomic "$tasks"
run_tasks 0
check_tasks 0 PASS
contains "$out_dir/aggregate.md" "| CORE-unit-a | PASS | $out_dir/tasks/CORE-unit-a.md |" core_pass
absent "$decisions" 'CORE-unit-a' core_selection
ok 'CORE row with evidence passes and stays out of selection.md'

rm -f -- "$out_dir/tasks/CORE-unit-a.md"
check_tasks 7 BLOCKED
contains "$out_dir/aggregate.md" "| CORE-unit-a | BLOCKED | $out_dir/tasks/CORE-unit-a.md |" core_missing
ok 'missing CORE evidence blocks selection'

run_tasks 0
grep -Fv '| AC-1 |' "$tasks" | atomic "$tmp/core-without-ac1.md"
cat "$tmp/core-without-ac1.md" | atomic "$tasks"
check_tasks 7 BLOCKED
contains "$out_dir/selection-check.md" '| criterion | AC-1 | BLOCKED missing_criterion AC-1 |' core_coverage
ok 'CORE criterion does not count as AC-1 coverage'
build 0

printf 'changed a\n' | atomic "$repo/src/a/code"
invoke 0 bash "$selector" -C "$repo" select --inventory "$inventory" --out "$selection"
contains "$selection" 'SELECTED: 2' fix_loop
table "$mandatory" "$(row AC-2 AC-2 command true - no)" "$(row ALWAYS-integrity integrity command true - no)"
build 0
contains "$tasks" '| SEL-a-test | selected:domain_changed:a | test | exit 0 | - | no |' fix_loop
contains "$tasks" '| SEL-b-test | selected:domain_changed:b | test | true | - | no |' fix_loop
run_tasks 0
check_tasks 7 BLOCKED
contains "$out_dir/selection-check.md" '| criterion | AC-1 | BLOCKED missing_criterion AC-1 |' fix_loop
check_tasks 0 PASS --reused AC-1
contains "$out_dir/selection-check.md" '| criterion | AC-1 | reused |' fix_loop
contains "$out_dir/selection-check.md" '| always | ALWAYS-integrity | PASS |' fix_loop
ok 'second selection requires explicit AC-1 reuse and ALWAYS row'

table "$mandatory" \
  "$(row AC-1 AC-1 command true - no)" "$(row AC-2 AC-2 command true - no)" \
  "$(row ALWAYS-integrity integrity command true - no)" "$(row BROWSER-ui visual browser manual - no)"
build 0
invoke 0 bash "$runner" classify --tasks "$tasks"
grep -Fqx 'serial BROWSER-ui reason=kind' <<< "$output" || die 'browser classification'
run_tasks 7
check_tasks 7 BLOCKED
grep -Fq '| BROWSER-ui | BLOCKED |' "$out_dir/aggregate.md" || die 'browser aggregate'
ok 'browser task stays serial and needs verifier evidence'

serial_script="$tmp/serial-only.sh"
printf '# issue-workflow: serial-only\ntrue\n' | atomic "$serial_script"
table "$mandatory" \
  "$(row AC-1 AC-1 command true - no)" "$(row AC-2 AC-2 command true - no)" \
  "$(row ALWAYS-integrity integrity command true - no)" \
  "$(row MUTATE-safe safety command true - yes)" \
  "$(row GIT-mutating safety command 'git commit --help' - no)" \
  "$(row SCRIPT-serial safety command "bash $serial_script" - no)" \
  "$(row DEP-parent safety command true - no)" \
  "$(row DEP-child safety command true DEP-parent no)"
build 0
invoke 0 bash "$runner" classify --tasks "$tasks"
for line in 'serial MUTATE-safe reason=mutates' 'serial GIT-mutating reason=mutating-command' \
  'serial SCRIPT-serial reason=serial-only' 'serial DEP-parent reason=depends' \
  'serial DEP-child reason=depends'; do
  grep -Fqx "$line" <<< "$output" || die "classification $line"
done
order_script="$tmp/order.sh"
cat <<'SH' | atomic "$order_script"
#!/usr/bin/env bash
set -euo pipefail
if [[ $1 == parent ]]; then
  scratch="$(mktemp "$2/.order.XXXXXX")"
  printf 'parent\n' > "$scratch"
  mv -f "$scratch" "$2/order"
else
  [[ $(cat "$2/order") == parent ]]
fi
SH
table "$mandatory" \
  "$(row DEP-child safety command "bash $order_script child $tmp" DEP-parent no)" \
  "$(row DEP-parent safety command "bash $order_script parent $tmp" - no)" \
  "$(row AC-1 AC-1 command true - no)" "$(row AC-2 AC-2 command true - no)" \
  "$(row ALWAYS-integrity integrity command true - no)"
build 0
run_tasks 0
grep -Fq '| DEP-child | PASS |' "$out_dir/aggregate.md" || die 'dependency execution order'
ok 'mutating commands and serial marker classify serial; Depends runs in order'
table "$mandatory" \
  "$(row AC-1 AC-1 command true - no)" "$(row AC-2 AC-2 command true - no)" \
  "$(row ALWAYS-integrity integrity command true - no)"
build 0
run_tasks 0

rm -f -- "$out_dir/tasks/SEL-a-test.md"
check_tasks 7 BLOCKED
grep -Fq '| SEL-a-test | BLOCKED |' "$out_dir/aggregate.md" || die 'missing evidence aggregate'
ok 'missing task evidence blocks selection'
run_tasks 0
grep -Fv '| SEL-a-test |' "$tasks" | atomic "$tmp/missing-selected.md"
cat "$tmp/missing-selected.md" | atomic "$tasks"
check_tasks 7 BLOCKED
contains "$out_dir/selection-check.md" '| selected | SEL-a-test | BLOCKED missing_selected |' missing_selected
ok 'missing selected task row blocks selection'
build 0

table "$tmp/no-ac2.md" "$(row AC-1 AC-1 command true - no)" "$(row ALWAYS-integrity integrity command true - no)"
cat "$tmp/no-ac2.md" | atomic "$mandatory"
build 0
check_tasks 7 BLOCKED
contains "$out_dir/selection-check.md" '| criterion | AC-2 | BLOCKED missing_criterion AC-2 |' missing_ac2
ok 'missing AC-2 blocks selection'

table "$mandatory" "$(row AC-1 AC-1 command true - no)" "$(row AC-2 AC-2 command true - no)"
build 0
check_tasks 7 BLOCKED
contains "$out_dir/selection-check.md" '| always | - | BLOCKED missing_always |' missing_always
ok 'missing ALWAYS row blocks selection'

table "$mandatory" \
  "$(row AC-1 AC-1 command true - no)" "$(row AC-2 AC-2 command true - no)" \
  "$(row ALWAYS-integrity integrity command true - no)"
printf 'changed b again\n' | atomic "$repo/src/b/code"
invoke 0 bash "$selector" -C "$repo" select --inventory "$inventory" --out "$selection"
# A first-run not_selected decision is needed for planted evidence checks.
printf 'original\n' | atomic "$repo/src/a/code"
invoke 0 bash "$selector" -C "$repo" select --inventory "$inventory" --out "$selection"
build 0
run_tasks 0
printf 'planted\n' | atomic "$out_dir/tasks/SEL-a-test.md"
check_tasks 7 BLOCKED
contains "$out_dir/selection-check.md" '| not_selected | SEL-a-test | BLOCKED not_selected_evidence |' planted
rm -f -- "$out_dir/tasks/SEL-a-test.md"
{ cat "$tasks"; row SEL-a-test planted test true - no; } | atomic "$tmp/planted-tasks.md"
cat "$tmp/planted-tasks.md" | atomic "$tasks"
check_tasks 7 BLOCKED
contains "$out_dir/selection-check.md" '| not_selected | SEL-a-test | BLOCKED not_selected_evidence |' planted
ok 'planted not_selected task or evidence blocks selection'

build 0
first_char="$(sed -n 's/^FINGERPRINT: \(.*\)/\1/p' "$selection" | cut -c1)"
if [[ $first_char == f ]]; then replacement=e; else replacement=f; fi
sed "s/^FINGERPRINT: ./FINGERPRINT: $replacement/" "$selection" | atomic "$tmp/tampered.raw"
cat "$tmp/tampered.raw" | atomic "$selection"
build 3
ok 'tampered fingerprint is malformed'
invoke 0 bash "$selector" -C "$repo" select --inventory "$inventory" --out "$selection"
sed 's/^SELECTED: 1$/SELECTED: 2/' "$selection" | atomic "$tmp/tampered.raw"
cat "$tmp/tampered.raw" | atomic "$selection"
build 3
ok 'wrong selected count is malformed'
invoke 0 bash "$selector" -C "$repo" select --inventory "$inventory" --out "$selection"
table "$mandatory" \
  "$(row AC-1 AC-1 command true - no)" "$(row AC-2 AC-2 command true - no)" \
  "$(row ALWAYS-integrity integrity command true - no)" "$(row SEL-rogue rogue test true - no)"
build 3
ok 'SEL id in mandatory table is malformed'
table "$mandatory" \
  "$(row AC-1 AC-1 command true - no)" "$(row AC-2 AC-2 command true - no)" \
  "$(row ALWAYS-integrity integrity command true - no)" "$(row CORE-unit-a CORE command true - no)"
build 3
[[ $output == *'malformed tasks'* ]] || die 'CORE mandatory rejection text'
ok 'CORE id in mandatory table is malformed'
table "$mandatory" \
  "$(row AC-1 AC-1 command true - no)" "$(row AC-2 AC-2 command true - no)" \
  "$(row ALWAYS-integrity integrity command true - no)"
core_hash="$(printf '%s %s' "$(sed -n 's/^FINGERPRINT: //p' "$selection")" CORE-b-test | git hash-object --stdin)"
sed -E "s/^(DECISION )b-test( selected [^ ]+ )[^ ]+$/\1CORE-b-test\2$core_hash/" "$selection" | atomic "$tmp/core-selection.raw"
cat "$tmp/core-selection.raw" | atomic "$selection"
build 3
[[ $output == *'malformed selection'* ]] || die 'CORE selection rejection text'
ok 'CORE id in selection is malformed'
invoke 0 bash "$selector" -C "$repo" select --inventory "$inventory" --out "$selection"
jq '.tests |= map(if .id == "b-test" then .command.explicit = "true | false" else . end)' "$inventory" | atomic "$tmp/invalid.json"
cat "$tmp/invalid.json" | atomic "$inventory"
build 3
ok 'pipe in selected command is malformed'
jq '.tests |= map(if .id == "b-test" then .command.explicit = "false" else . end)' "$inventory" | atomic "$tmp/failing.json"
cat "$tmp/failing.json" | atomic "$inventory"
build 0
run_tasks 1
check_tasks 1 FAIL
grep -Fq '| SEL-b-test | FAIL |' "$out_dir/aggregate.md" || die 'selected fail aggregate'
grep -Fq '| AC-1 | PASS |' "$out_dir/aggregate.md" || die 'passing task aggregate'
ok 'selected task FAIL overrides other PASS tasks'

snapshot="$tmp/snapshot.md"
prior="$tmp/evidence.md"
invoke 0 bash "$evidence_script" -C "$repo" snapshot --out "$snapshot"
head="$(git -C "$repo" rev-parse HEAD)"
printf '| Criterion | Kind | Paths | Evidence | Head | Result | Reusable | Always | Source |\n|---|---|---|---|---|---|---|---|---|\n| AC-1 | test | `src/a` | prior.md | %s | NOT_SELECTED | yes | no | verifier |\n' "$head" | atomic "$prior"
invoke 0 bash "$evidence_script" -C "$repo" resolve --evidence "$prior" --snapshot "$snapshot"
grep -Fqx "| AC-1 | reverify | previous_not_pass | verifier | $head |" <<< "$output" || die 'NOT_SELECTED reuse separation'
ok 'NOT_SELECTED previous evidence requires reverify'

invoke 64 bash "$builder" build --selection "$selection"
invoke 64 bash "$builder" check --tasks "$tasks" --out-dir "$out_dir" --criteria-count nope
ok 'usage errors return 64'

# Compare the batch builder with the frozen per-test builder using identical inputs.
cp -R "$plugin_root/scripts" "$tmp/legacy-scripts"
cp "$plugin_root/tests/fixtures/selective-tasks/legacy-selective-tasks.sh" "$tmp/legacy-scripts/selective-tasks.sh"
legacy_builder="$tmp/legacy-scripts/selective-tasks.sh"
mkdir -p "$tmp/head-scripts"
cp "$plugin_root/scripts/config.sh" "$plugin_root/scripts/verify-tasks.sh" "$tmp/head-scripts/"
git show 9e596e1:plugins/issue-workflow/scripts/selective-tasks.sh > "$tmp/head-scripts/selective-tasks.sh" || die 'HEAD oracle unavailable'
check_tasks 1 FAIL
cp "$out_dir/selection-check.md" "$tmp/current-check.md"
invoke 1 bash "$tmp/head-scripts/selective-tasks.sh" check --tasks "$tasks" --out-dir "$out_dir" --criteria-count 2 --decisions "$decisions"
sed '/^FAIL_FAST_NOT_RUN: 0$/d' "$tmp/current-check.md" | atomic "$tmp/legacy-format-check.md"
cmp -s "$tmp/legacy-format-check.md" "$out_dir/selection-check.md" || die 'without deferred differs from HEAD version except fail-fast count'
ok 'without deferred check matches HEAD version except fail-fast count'
real_jq="$(command -v jq)"
mkdir -p "$tmp/bin"
cat <<SH | atomic "$tmp/bin/jq"
#!/usr/bin/env bash
printf 'jq\n' >> "\$JQ_COUNT_LOG"
exec "$real_jq" "\$@"
SH
chmod +x "$tmp/bin/jq"
parity_selection="$tmp/parity-selection.raw"
parity_inventory="$tmp/parity-inventory.json"
parity_mandatory="$tmp/parity-mandatory.md"
parity_fp="$(printf 'parity fixture' | git hash-object --stdin)"
table "$parity_mandatory" \
  "$(row AC-1 AC-1 command true - no)" "$(row AC-2 AC-2 command true - no)" \
  "$(row ALWAYS-integrity integrity command true - no)"

# Arguments are mode followed by id/decision/reason triples.
write_selection() {
  local mode="$1" id decision reason selected=0 not_selected=0; shift
  {
    printf 'SELECTION=%s\nBASE: %s\nHEAD: %s\nWORKTREE: included\nFINGERPRINT: %s\n' \
      "$mode" "$parity_fp" "$parity_fp" "$parity_fp"
    while (( $# )); do
      id="$1"; decision="$2"; reason="$3"; shift 3
      printf 'DECISION %s %s %s %s\n' "$id" "$decision" "$reason" \
        "$(printf '%s %s' "$parity_fp" "$id" | git hash-object --stdin)"
      if [[ $decision == selected ]]; then selected=$((selected + 1)); else not_selected=$((not_selected + 1)); fi
    done
    printf 'SELECTED: %s\nNOT_SELECTED: %s\n' "$selected" "$not_selected"
  } | atomic "$parity_selection"
}

parity() {
  local case_name="$1" expected="${2:-0}" side script rc legacy_rc='' new_rc='' count
  local case_dir="$tmp/parity-$case_name"
  mkdir -p "$case_dir/legacy/check" "$case_dir/new/check"
  for side in legacy new; do
    if [[ $side == legacy ]]; then script="$legacy_builder"; else script="$builder"; fi
    printf 'untouched tasks sentinel\n' | atomic "$case_dir/$side/tasks.md"
    printf 'untouched decisions sentinel\n' | atomic "$case_dir/$side/selection.md"
    : > "$case_dir/$side/jq.log"
    rc=0
    JQ_COUNT_LOG="$case_dir/$side/jq.log" PATH="$tmp/bin:$PATH" \
      bash "$script" build --selection "$parity_selection" --inventory "$parity_inventory" \
        --mandatory "$parity_mandatory" --out "$case_dir/$side/tasks.md" \
        --decisions "$case_dir/$side/selection.md" \
        > "$case_dir/$side/stdout" 2> "$case_dir/$side/stderr" || rc=$?
    if [[ $side == legacy ]]; then legacy_rc=$rc; else new_rc=$rc; fi
  done
  [[ $legacy_rc == "$expected" && $new_rc == "$expected" ]] || die "$case_name build rc: legacy=$legacy_rc new=$new_rc expected=$expected"
  cmp -s "$case_dir/legacy/stderr" "$case_dir/new/stderr" || die "$case_name build stderr differs"
  cmp -s "$case_dir/legacy/tasks.md" "$case_dir/new/tasks.md" || die "$case_name tasks differ"
  cmp -s "$case_dir/legacy/selection.md" "$case_dir/new/selection.md" || die "$case_name decisions differ"
  if [[ $expected == 3 ]]; then
    contains "$case_dir/new/tasks.md" 'untouched tasks sentinel' "$case_name atomic tasks"
    contains "$case_dir/new/selection.md" 'untouched decisions sentinel' "$case_name atomic decisions"
  fi
  for side in legacy new; do
    if [[ $side == legacy ]]; then script="$legacy_builder"; else script="$builder"; fi
    rc=0
    JQ_COUNT_LOG="$case_dir/$side/jq.log" PATH="$tmp/bin:$PATH" \
      bash "$script" check --tasks "$case_dir/$side/tasks.md" \
        --out-dir "$case_dir/$side/check" --criteria-count 2 \
        --decisions "$case_dir/$side/selection.md" \
        > "$case_dir/$side/check.stdout" 2> "$case_dir/$side/check.stderr" || rc=$?
    if [[ $side == legacy ]]; then legacy_rc=$rc; else new_rc=$rc; fi
  done
  [[ $legacy_rc == "$new_rc" ]] || die "$case_name check rc: legacy=$legacy_rc new=$new_rc"
  if [[ -e $case_dir/new/check/selection-check.md ]]; then
    contains "$case_dir/new/check/selection-check.md" 'FAIL_FAST_NOT_RUN: 0' "$case_name count"
    sed '/^FAIL_FAST_NOT_RUN: 0$/d' "$case_dir/new/check/selection-check.md" | atomic "$case_dir/new/legacy-format-check.md"
    cmp -s "$case_dir/legacy/check/selection-check.md" "$case_dir/new/legacy-format-check.md" \
      || die "$case_name check output differs"
  else
    [[ ! -e $case_dir/legacy/check/selection-check.md ]] || die "$case_name check output differs"
  fi
  cmp -s "$case_dir/legacy/check.stderr" "$case_dir/new/check.stderr" || die "$case_name check stderr differs"
  count="$(wc -l < "$case_dir/new/jq.log")"
  parity_new_jq_count="$count"
  parity_legacy_jq_count="$(wc -l < "$case_dir/legacy/jq.log")"
}

cat <<'JSON' | atomic "$parity_inventory"
{"tests":[{"id":"one","adapter":"shell-internal","command":{"explicit":"true"}}]}
JSON
write_selection selective one not_selected not_impacted
parity zero
[[ $parity_new_jq_count == 1 ]] || die 'zero selected entries should start one jq'
write_selection selective one selected selected_for_test
parity one
[[ $parity_new_jq_count == 1 ]] || die 'one selected entry should start one jq'

many_ids=()
for (( i=1; i<=40; i++ )); do many_ids+=("test-$i"); done
{
  printf '{"tests":['
  for (( i=1; i<=40; i++ )); do
    (( i == 1 )) || printf ','
    case $((i % 4)) in
      0) printf '{"id":"test-%s","adapter":"shell-internal","command":{"explicit":"true"}}' "$i" ;;
      1) printf '{"id":"test-%s","adapter":"shell-internal","command":{"capability":"verify.focused","args":"focused.sh"}}' "$i" ;;
      2) printf '{"id":"test-%s","adapter":"shell-internal","command":{"capability":"verify.other","args":"other.sh"}}' "$i" ;;
      3) printf '{"id":"test-%s","adapter":"agent","command":{"capability":"verify.focused","args":"agent.sh"}}' "$i" ;;
    esac
  done
  printf ']}\n'
} | atomic "$parity_inventory"
many_decisions=()
for id in "${many_ids[@]}"; do many_decisions+=("$id" selected full_fallback); done
write_selection all "${many_decisions[@]}"
parity many
[[ $parity_new_jq_count == 1 && $parity_legacy_jq_count -gt 40 ]] \
  || die "many jq counts: new=$parity_new_jq_count legacy=$parity_legacy_jq_count"
ok 'parity cases 0, 1 and many selected entries'
ok 'build output is byte-identical to the legacy oracle'

parity_inventory="$plugin_root/tests/inventory/test-inventory.json"
full_decisions=()
while IFS= read -r -d '' id; do full_decisions+=("$id" selected full_fallback); done \
  < <(jq -j '.tests[].id + "\u0000"' "$parity_inventory")
write_selection all "${full_decisions[@]}"
parity full_inventory
[[ $parity_new_jq_count == 1 ]] || die "full inventory jq count: $parity_new_jq_count"
ok 'build starts exactly one jq process independent of N'

parity_inventory="$tmp/parity-invalid.json"
printf '{"tests":[{"id":"one","command":{"explicit":"true"}}]}\n' | atomic "$parity_inventory"
write_selection selective one selected selected_for_test
cp "$parity_inventory" "$tmp/parity-valid.json"
printf '{broken\n' | atomic "$parity_inventory"; parity invalid_json 3
printf '{"tests":{}}\n' | atomic "$parity_inventory"; parity tests_not_array 3
for entry in 'false' 'null' '{"id":"one"}' \
  '{"id":"one","command":false}' \
  '{"id":"one","command":{"explicit":"true | false"}}' \
  '{"id":"one","command":{"explicit":"true\rfalse"}}' \
  '{"id":"one","command":{"explicit":"true\nfalse"}}' \
  '{"id":"one","command":{"explicit":""}}' \
  '{"id":"one","command":{"explicit":false}}' \
  '{"id":"one","command":{"args":false}}'; do
  printf '{"tests":[%s]}\n' "$entry" | atomic "$parity_inventory"
  parity "malformed-$(( ${malformed_index:-0} + 1 ))" 3
  malformed_index=$(( ${malformed_index:-0} + 1 ))
done
printf '{"tests":[{"id":"one","adapter":false,"command":{"args":"true"}}]}\n' | atomic "$parity_inventory"
parity adapter_non_string
printf '{"tests":[{"id":"one","command":{"explicit":"","args":"true"}}]}\n' | atomic "$parity_inventory"
parity empty_explicit_with_args
printf '{"tests":[{"id":"one","command":{"explicit":"true"}},{"id":"one","command":{"explicit":"false"}}]}\n' | atomic "$parity_inventory"
parity duplicate_selected 3
write_selection selective one not_selected not_impacted
parity duplicate_not_selected
write_selection selective missing selected selected_for_test
cp "$tmp/parity-valid.json" "$parity_inventory"
parity missing_selected 3
write_selection selective one selected selected_for_test
table "$parity_mandatory" \
  "$(row AC-1 AC-1 command true - no)" "$(row AC-2 AC-2 command true - no)" \
  "$(row ALWAYS-integrity integrity command true - no)" "$(row SEL-one collision test true - no)"
printf '{"tests":[{"id":"one","command":{"explicit":"true | false"}}]}\n' | atomic "$parity_inventory"
parity collision_precedence 3
contains "$tmp/parity-collision_precedence/new/stderr" 'malformed tasks' collision_precedence
table "$parity_mandatory" \
  "$(row AC-1 AC-1 command true - no)" "$(row AC-2 AC-2 command true - no)" \
  "$(row ALWAYS-integrity integrity command true - no)"
sed 's/^DECISION one selected selected_for_test ./DECISION one selected selected_for_test z/' \
  "$parity_selection" | atomic "$tmp/parity-tampered.raw"
cat "$tmp/parity-tampered.raw" | atomic "$parity_selection"
parity tampered_hash 3
ok 'malformed, missing and duplicate inventory input fails closed like legacy'

parity_inventory="$inventory"
printf 'changed shared\n' | atomic "$repo/shared.txt"
jq '.sharedPaths = [{"path":"shared.txt","reason":"parity shared fallback"}]' "$inventory" | atomic "$tmp/shared-inventory.json"
parity_inventory="$tmp/shared-inventory.json"
invoke 0 bash "$selector" -C "$repo" select --inventory "$parity_inventory" --out "$parity_selection"
contains "$parity_selection" 'SELECTION=all' shared_fallback
contains "$parity_selection" 'DIAG shared_change shared.txt' shared_fallback
parity shared_fallback
rm -f -- "$repo/shared.txt"
mkdir -p "$repo/docs"
printf 'changed unknown\n' | atomic "$repo/docs/unmapped.txt"
parity_inventory="$inventory"
invoke 0 bash "$selector" -C "$repo" select --inventory "$parity_inventory" --out "$parity_selection"
contains "$parity_selection" 'SELECTION=all' unknown_fallback
contains "$parity_selection" 'DIAG unmapped_path docs/unmapped.txt' unknown_fallback
parity unknown_fallback
ok 'shared and unknown impact fallback selects every test'

# A focused capability needs an exact configured adapter, safe runner and node id.
focused_command_path="$(cd "$plugin_root/scripts" && pwd)/focused-test.sh"
printf -v focused_command_path '%q' "$focused_command_path"
focused_case() {
  local label="$1" adapter="$2" target="$3" capability="${4:-verify.focused}" expected="$5"
  printf '{"tests":[{"id":"one","adapter":"%s","command":{"capability":"%s","args":"%s"}}]}\n' \
    "$adapter" "$capability" "$target" | atomic "$parity_inventory"
  write_selection selective one selected focused_case
  : > "$tmp/focused-jq.log"
  JQ_COUNT_LOG="$tmp/focused-jq.log" PATH="$tmp/bin:$PATH" \
    bash "$builder" build --selection "$parity_selection" --inventory "$parity_inventory" \
      --mandatory "$parity_mandatory" --out "$tasks" --decisions "$decisions" || die "$label build"
  [[ $(wc -l < "$tmp/focused-jq.log") == 1 ]] || die "$label jq count"
  contains "$tasks" "$expected" "$label row"
}
parity_inventory="$tmp/focused-inventory.json"
export CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER=python CLAUDE_ISSUE_FOCUSED_TEST_RUNNER='python3 -m pytest'
focused_case valid python 'tests/test_ops.py::test_add' verify.focused \
  "| SEL-one | selected:focused_case | test | bash $focused_command_path run python tests/test_ops.py::test_add | - | no |"
unset CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER
focused_case missing_config python 'tests/test_ops.py::test_add' verify.focused \
  '| SEL-one | selected:focused_case | subagent | capability:one tests/test_ops.py::test_add | - | no |'
export CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER=python
for entry in 'ruby tests/test_ops.py::test_add' 'java tests/test_ops.py::test_add' \
  'python tests/test_ops.py' 'python ../test_ops.py::test_add' \
  'python tests/../test_ops.py::test_add' 'python tests/test_ops.py::bad;id' \
  'python tests/test_ops.py::bad&&id'; do
  adapter="${entry%% *}"; target="${entry#* }"
  focused_case "fallback-$adapter" "$adapter" "$target" verify.focused \
    "| SEL-one | selected:focused_case | subagent | capability:one $target | - | no |"
done
CLAUDE_ISSUE_FOCUSED_TEST_RUNNER='python3; touch injected' focused_case unsafe_runner python \
  'tests/test_ops.py::test_add' verify.focused \
  '| SEL-one | selected:focused_case | subagent | capability:one tests/test_ops.py::test_add | - | no |'
focused_case other_capability python 'tests/test_ops.py::test_add' verify.other \
  '| SEL-one | selected:focused_case | subagent | capability:one tests/test_ops.py::test_add | - | no |'
focused_case shell_internal shell-internal 'tests/test_ops.py::test_add' verify.focused \
  '| SEL-one | selected:focused_case | test | bash tests/test_ops.py::test_add | - | no |'
unset CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER CLAUDE_ISSUE_FOCUSED_TEST_RUNNER
ok 'focused build validates candidates and keeps one jq call'
printf 'test-selective-tasks: all tests passed\n'
