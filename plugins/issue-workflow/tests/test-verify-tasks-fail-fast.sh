#!/usr/bin/env bash
# Fixture-only fail-fast contract tests for verify-tasks.sh.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
runner="$plugin_root/scripts/verify-tasks.sh"
tmp="$(fixture_tmpdir claude-verify-tasks-fast-test)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/fx"
failures=0
check() { local name="$1"; shift; if "$@"; then printf 'ok %s\n' "$name"; else printf 'FAIL: %s\n' "$name" >&2; failures=$((failures+1)); fi; }
invoke() { local output="$1"; shift; local rc=0; bash "$runner" "$@" >"$output" 2>&1 </dev/null || rc=$?; printf '%s' "$rc"; }
table() { local file="$1"; shift; { printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n|---|---|---|---|---|---|\n'; printf '%s\n' "$@"; } > "$file"; }
row() { printf '| %s | %s | %s | %s | %s | %s |' "$1" "$1" "$2" "$3" "$4" "$5"; }
result() { awk -F'|' 'NR == 3 { gsub(/^ +| +$/, "", $8); print $8 }' "$1"; }
assert_result() { [[ $(result "$1/tasks/$2.md") == "$3" ]]; }
run_dir() { local dirs=("$1/events"/verify-tasks-*); printf '%s' "${dirs[0]}"; }

cat > "$tmp/fx/pass.sh" <<'EOF'
#!/usr/bin/env bash
printf 'ran %s\n' "$1"
EOF
cat > "$tmp/fx/fail.sh" <<'EOF'
#!/usr/bin/env bash
printf 'failed\n'
exit "$1"
EOF
cat > "$tmp/fx/blocked.sh" <<'EOF'
#!/usr/bin/env bash
printf 'flaky\n' > "$VERIFY_TASK_BLOCKED_FILE"
exit 5
EOF
cat > "$tmp/fx/slow.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$BASHPID" > "$1"
sleep 2
printf 'finished\n'
EOF
cat > "$tmp/fx/term.sh" <<'EOF'
#!/usr/bin/env bash
sleep 0.5
printf '%s\n' "$BASHPID" > "$1"
sleep 2
EOF
pass_cmd="bash $tmp/fx/pass.sh"
fail_cmd="bash $tmp/fx/fail.sh"

# F1: successful runs have the same task results and evidence set.
table "$tmp/f1.md" "$(row SEL-A test "$pass_cmd a" - no)" "$(row AC-A test "$pass_cmd b" - no)"
rc=$(invoke "$tmp/f1-off.out" run --tasks "$tmp/f1.md" --out-dir "$tmp/f1-off" --jobs 1)
check 'F1 off PASS' test "$rc" = 0
rc=$(CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=on invoke "$tmp/f1-on.out" run --tasks "$tmp/f1.md" --out-dir "$tmp/f1-on" --jobs 1)
check 'F1 on PASS' test "$rc" = 0
for id in SEL-A AC-A; do
  check "F1 $id same result" test "$(result "$tmp/f1-off/tasks/$id.md")" = "$(result "$tmp/f1-on/tasks/$id.md")"
  check "F1 $id evidence" test -f "$tmp/f1-off/tasks/$id.md" -a -f "$tmp/f1-on/tasks/$id.md"
done
check 'F1 verdicts PASS' bash -c 'grep -qx "TASKS_VERDICT: PASS" "$1/aggregate.md" && grep -qx "TASKS_VERDICT: PASS" "$2/aggregate.md"' _ "$tmp/f1-off" "$tmp/f1-on"

# F2, F7: deterministic trigger, skipped evidence, non-skippable rows, events.
table "$tmp/f2.md" \
  "$(row SEL-FAIL test "$fail_cmd 5" - no)" \
  "$(row SEL-SKIP test "$pass_cmd skip" - no)" \
  "$(row AC-RUN test "$pass_cmd ac" - no)" \
  "$(row ALWAYS-RUN test "$pass_cmd always" - no)" \
  "$(row CORE-RUN test "$pass_cmd core" - no)"
rc=$(CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=on CLAUDE_ISSUE_ATTEMPT_FENCE='verify:1:attempt42' invoke "$tmp/f2.out" run --tasks "$tmp/f2.md" --out-dir "$tmp/f2" --jobs 1)
check 'F2 exit FAIL' test "$rc" = 1
check 'F2 skip BLOCKED' assert_result "$tmp/f2" SEL-SKIP BLOCKED
check 'F2 reason and provenance' grep -Eq '^Reason: not_run_due_to_fail_fast cause=SEL-FAIL exit=5 run=[^ ]+ attempt=attempt42 head=[^ ]+ tree=[^ ]+$' "$tmp/f2/tasks/SEL-SKIP.md"
check 'F2 empty skip log' test ! -s "$tmp/f2/logs/SEL-SKIP.log"
for id in AC-RUN ALWAYS-RUN CORE-RUN; do
  check "F2 $id ran" bash -c '[[ $(awk -F"|" "NR == 3 { print \$8 }" "$1/tasks/$2.md") == " PASS " && -s $1/logs/$2.log ]]' _ "$tmp/f2" "$id"
done
check 'F2 verdict FAIL' grep -qx 'TASKS_VERDICT: FAIL' "$tmp/f2/aggregate.md"
check 'F2 aggregate count' grep -qx 'FAIL_FAST_NOT_RUN: 1' "$tmp/f2/aggregate.md"
check 'F2 summary' grep -qx 'verify-tasks: fail_fast=on trigger=SEL-FAIL not_run=1' "$tmp/f2.out"
events=$(run_dir "$tmp/f2")
check 'F7 skipped QUEUED and END only' test "$(jq -r '.event' "$events/SEL-SKIP.jsonl" | tr -d '\r')" = $'QUEUED\nEND'
check 'F7 END reason and null duration' test "$(jq -c 'select(.event == "END") | [.status,.exit,.duration_ms,.reason]' "$events/SEL-SKIP.jsonl" | tr -d '\r')" = '["BLOCKED",null,null,"not_run_due_to_fail_fast"]'
check 'F7 timing fail_fast' jq -e '.fail_fast.trigger == "SEL-FAIL" and .fail_fast.not_run == ["SEL-SKIP"] and .pass == false' "$tmp/f2/timing.json" >/dev/null

# F3: self-reported BLOCKED and non-deterministic exits do not trigger.
for mode in blocked 124 127; do
  command="bash $tmp/fx/blocked.sh"
  [[ $mode == blocked ]] || command="$fail_cmd $mode"
  table "$tmp/f3-$mode.md" "$(row SEL-FIRST test "$command" - no)" "$(row SEL-NEXT test "$pass_cmd next" - no)"
  rc=$(CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=on invoke "$tmp/f3-$mode.out" run --tasks "$tmp/f3-$mode.md" --out-dir "$tmp/f3-$mode" --jobs 1)
  check "F3 $mode next PASS" assert_result "$tmp/f3-$mode" SEL-NEXT PASS
  check "F3 $mode no count" test ! -e "$tmp/f3-$mode/failfast.d" -a "$(grep -c '^FAIL_FAST_NOT_RUN:' "$tmp/f3-$mode/aggregate.md" || true)" = 0
done

# F4: protected SEL dependency runs; a dependent of a skipped row is blocked.
table "$tmp/f4.md" \
  "$(row SEL-FAIL test "$fail_cmd 5" - no)" \
  "$(row SEL-NEEDED test "$pass_cmd needed" - no)" \
  "$(row AC-NEEDED test "$pass_cmd ac" SEL-NEEDED no)" \
  "$(row SEL-SKIP test "$pass_cmd skip" - no)" \
  "$(row SEL-CHILD test "$pass_cmd child" SEL-SKIP no)"
rc=$(CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=on invoke "$tmp/f4.out" run --tasks "$tmp/f4.md" --out-dir "$tmp/f4" --jobs 1)
check 'F4 protected dependency ran' assert_result "$tmp/f4" SEL-NEEDED PASS
check 'F4 dependent AC ran' assert_result "$tmp/f4" AC-NEEDED PASS
check 'F4 skippable row skipped' assert_result "$tmp/f4" SEL-SKIP BLOCKED
check 'F4 child dependency reason' grep -qx 'Reason: dependency SEL-SKIP' "$tmp/f4/tasks/SEL-CHILD.md"

# F5: serial SEL tasks are skipped after an earlier failure.
table "$tmp/f5.md" "$(row SEL-FAIL test "$fail_cmd 5" - no)" "$(row SEL-SERIAL test "$pass_cmd serial" - yes)"
rc=$(CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=on invoke "$tmp/f5.out" run --tasks "$tmp/f5.md" --out-dir "$tmp/f5" --jobs 1)
check 'F5 serial skipped' assert_result "$tmp/f5" SEL-SERIAL BLOCKED
check 'F5 serial log empty' test ! -s "$tmp/f5/logs/SEL-SERIAL.log"

# F6: already-started parallel tasks drain and leave no child process.
table "$tmp/f6.md" \
  "$(row SEL-SLOW test "bash $tmp/fx/slow.sh $tmp/f6.pid" - no)" \
  "$(row SEL-FAIL test "$fail_cmd 5" - no)" \
  "$(row SEL-SKIP test "$pass_cmd skip" - no)"
rc=$(CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=on invoke "$tmp/f6.out" run --tasks "$tmp/f6.md" --out-dir "$tmp/f6" --jobs 2)
check 'F6 started worker PASS' assert_result "$tmp/f6" SEL-SLOW PASS
check 'F6 worker finished' grep -qx finished "$tmp/f6/logs/SEL-SLOW.log"
check 'F6 worker gone' bash -c '! kill -0 "$(cat "$1")" 2>/dev/null' _ "$tmp/f6.pid"

# F8 and F10: disabled values run all tasks and replace skipped evidence.
for mode in off invalid; do
  out="$tmp/f8-$mode"
  [[ $mode != off ]] || out="$tmp/f2"
  rc=$(CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST="$mode" invoke "$tmp/f8-$mode.out" run --tasks "$tmp/f2.md" --out-dir "$out" --jobs 1)
  check "F8 $mode next PASS" assert_result "$out" SEL-SKIP PASS
  check "F8 $mode no summary" bash -c '! grep -q "fail_fast=" "$1"' _ "$tmp/f8-$mode.out"
  check "F8 $mode no skip reason" bash -c '! grep -q "not_run_due_to_fail_fast" "$1"' _ "$out/tasks/SEL-SKIP.md"
done
check 'F10 second run replaced evidence' test "$(result "$tmp/f2/tasks/SEL-SKIP.md")" = PASS

# F9: TERM after a trigger ends a started parallel task and writes no aggregate.
mkfifo "$tmp/f9.pipe"
table "$tmp/f9.md" \
  "$(row SEL-FAIL test "$fail_cmd 5" - no)" \
  "$(row AC-SLOW test "bash $tmp/fx/term.sh $tmp/f9.pipe" - no)" \
  "$(row SEL-SKIP test "$pass_cmd skip" - no)"
CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=on bash "$runner" run --tasks "$tmp/f9.md" --out-dir "$tmp/f9" --jobs 2 >"$tmp/f9.out" 2>&1 </dev/null &
runner_pid=$!
read -r -t 15 f9_child_pid < "$tmp/f9.pipe"
sleep 1
kill -TERM "$runner_pid" 2>/dev/null || true
rc=0; wait "$runner_pid" || rc=$?
check 'F9 runner TERM exit' test "$rc" = 143
check 'F9 no aggregate' test ! -f "$tmp/f9/aggregate.md"
check 'F9 trigger skipped pending task' grep -q '^Reason: not_run_due_to_fail_fast ' "$tmp/f9/tasks/SEL-SKIP.md"
events=$(run_dir "$tmp/f9")
check 'F9 started task TERM' jq -e 'select(.event == "END" and .status == "TERM")' "$events/AC-SLOW.jsonl" >/dev/null
sleep 2
check 'F9 child gone' bash -c '! kill -0 "$1" 2>/dev/null' _ "$f9_child_pid"

if (( failures )); then printf 'test-verify-tasks-fail-fast: %s failure(s)\n' "$failures" >&2; exit 1; fi
printf 'test-verify-tasks-fail-fast: all passed\n'
