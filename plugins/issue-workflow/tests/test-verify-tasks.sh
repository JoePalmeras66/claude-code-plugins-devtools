#!/usr/bin/env bash
# Fixture-only contract and concurrency tests for verify-tasks.sh.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
runner="$plugin_root/scripts/verify-tasks.sh"
tmp="$(fixture_tmpdir claude-verify-tasks-test)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/fx" "$tmp/state"
export VT_STATE="$tmp/state"
failures=0
pass() { printf 'ok %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; failures=$((failures+1)); }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }
invoke() { local output="$1"; shift; local rc=0; bash "$runner" "$@" >"$output" 2>&1 </dev/null || rc=$?; printf '%s' "$rc"; }
table() { local file="$1"; shift; { printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n|---|---|---|---|---|---|\n'; printf '%s\n' "$@"; } > "$file"; }
row() { printf '| %s | %s | %s | %s | %s | %s |' "$1" "$1" "$2" "$3" "$4" "$5"; }
count() { local file="$1"; if [[ -f $file ]]; then wc -l < "$file" | tr -d ' '; else printf '0'; fi; }
reset_state() { rm -rf "$VT_STATE"; mkdir -p "$VT_STATE"; }

[[ -x $runner ]] || fail 'runner executable'

# Each fixture writes markers, then sleeps long enough for another worker to start.
for name in a b c d e f g h; do
  cat > "$tmp/fx/$name.sh" <<'EOF'
#!/usr/bin/env bash
name="${0##*/}"; name="${name%.sh}"
printf 'start %s\n' "$name" >> "$VT_STATE/order"
: > "$VT_STATE/start-$name"
sleep 0.5
: > "$VT_STATE/end-$name"
printf 'end %s\n' "$name" >> "$VT_STATE/order"
EOF
done
cat > "$tmp/fx/fail.sh" <<'EOF'
#!/usr/bin/env bash
echo failure
exit 5
EOF
cat > "$tmp/fx/order.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$VT_STATE/order"
EOF
cat > "$tmp/fx/counter.sh" <<'EOF'
#!/usr/bin/env bash
name="$1"
while ! mkdir "$VT_STATE/lock" 2>/dev/null; do sleep 0.02; done
active="$(cat "$VT_STATE/active" 2>/dev/null || echo 0)"
active=$((active+1)); printf '%s\n' "$active" > "$VT_STATE/active"
maximum="$(cat "$VT_STATE/max" 2>/dev/null || echo 0)"
if (( active > maximum )); then printf '%s\n' "$active" > "$VT_STATE/max"; fi
rmdir "$VT_STATE/lock"
sleep 0.35
while ! mkdir "$VT_STATE/lock" 2>/dev/null; do sleep 0.02; done
active="$(cat "$VT_STATE/active")"
printf '%s\n' "$((active-1))" > "$VT_STATE/active"
rmdir "$VT_STATE/lock"
printf '%s\n' "$name" >> "$VT_STATE/done"
EOF

# T1: two independent workers overlap, and their evidence aggregates to PASS.
reset_state
table "$tmp/t1.md" "$(row a test "bash $tmp/fx/a.sh" - no)" "$(row b test "bash $tmp/fx/b.sh" - no)"
rc="$(invoke "$tmp/t1.class" classify --tasks "$tmp/t1.md")"
check 'T1 classify' test "$rc" = 0
check 'T1 parallel lines' test "$(cat "$tmp/t1.class")" = $'parallel a\nparallel b'
rc="$(invoke "$tmp/t1.out" run --tasks "$tmp/t1.md" --out-dir "$tmp/t1" --jobs 2)"
check 'T1 run PASS' test "$rc" = 0
first_end="$(grep -n '^end ' "$VT_STATE/order" | head -1 | cut -d: -f1)"
last_start="$(grep -n '^start ' "$VT_STATE/order" | tail -1 | cut -d: -f1)"
check 'T1 workers overlap' test "$last_start" -lt "$first_end"
check 'T1 aggregate PASS' grep -qx 'TASKS_VERDICT: PASS' "$tmp/t1/aggregate.md"
check 'T1 aggregate counts' grep -qx 'TASKS: 2/0/0' "$tmp/t1/aggregate.md"

# T2: FAIL wins over BLOCKED; BLOCKED alone uses exit 7.
table "$tmp/t2.md" "$(row a test "bash $tmp/fx/a.sh" - no)" "$(row bad test "bash $tmp/fx/fail.sh" - no)"
rc="$(invoke "$tmp/t2.out" run --tasks "$tmp/t2.md" --out-dir "$tmp/t2" --jobs 2)"
check 'T2 failure exit 1' test "$rc" = 1
check 'T2 failure verdict' grep -qx 'TASKS_VERDICT: FAIL' "$tmp/t2/aggregate.md"
check 'T2 failing row' grep -q '| bad | FAIL |' "$tmp/t2/aggregate.md"
table "$tmp/t2b.md" "$(row a test "bash $tmp/fx/a.sh" - no)" "$(row browser browser - - no)"
rc="$(invoke "$tmp/t2b.out" run --tasks "$tmp/t2b.md" --out-dir "$tmp/t2b" --jobs 2)"
check 'T2 blocked exit 7' test "$rc" = 7
check 'T2 blocked verdict' grep -qx 'TASKS_VERDICT: BLOCKED' "$tmp/t2b/aggregate.md"
table "$tmp/t2c.md" "$(row bad test "bash $tmp/fx/fail.sh" - no)" "$(row browser browser - - no)"
rc="$(invoke "$tmp/t2c.out" run --tasks "$tmp/t2c.md" --out-dir "$tmp/t2c" --jobs 2)"
check 'T2 FAIL precedence' test "$rc" = 1
check 'T2 FAIL plus BLOCKED verdict' grep -qx 'TASKS_VERDICT: FAIL' "$tmp/t2c/aggregate.md"

# T3: table order differs from dependency order; serial starts after parallel.
reset_state
table "$tmp/t3.md" \
  "$(row last command "bash $tmp/fx/order.sh last" middle no)" \
  "$(row free test "bash $tmp/fx/a.sh" - no)" \
  "$(row middle command "bash $tmp/fx/order.sh middle" first no)" \
  "$(row first command "bash $tmp/fx/order.sh first" - yes)"
rc="$(invoke "$tmp/t3.class" classify --tasks "$tmp/t3.md")"
check 'T3 dependency classification' grep -qx 'serial middle reason=depends' "$tmp/t3.class"
check 'T3 prerequisite classification' grep -qx 'serial first reason=depends' "$tmp/t3.class"
rc="$(invoke "$tmp/t3.out" run --tasks "$tmp/t3.md" --out-dir "$tmp/t3" --jobs 2)"
check 'T3 run exit 0' test "$rc" = 0
check 'T3 serial topological order' test "$(tail -3 "$VT_STATE/order")" = $'first\nmiddle\nlast'
check 'T3 serial after parallel' grep -q '^end a$' "$VT_STATE/order"
table "$tmp/t3fail.md" "$(row bad test "bash $tmp/fx/fail.sh" - no)" "$(row child command "bash $tmp/fx/order.sh child" bad no)"
reset_state
rc="$(invoke "$tmp/t3fail.out" run --tasks "$tmp/t3fail.md" --out-dir "$tmp/t3fail" --jobs 2)"
check 'T3 failure blocks child' test "$rc" = 1
check 'T3 dependency reason' grep -qx 'Reason: dependency bad' "$tmp/t3fail/tasks/child.md"
check 'T3 child did not run' test ! -f "$VT_STATE/order"
table "$tmp/cycle.md" "$(row x command "bash $tmp/fx/order.sh x" y no)" "$(row y command "bash $tmp/fx/order.sh y" x no)"
rc="$(invoke "$tmp/cycle.out" run --tasks "$tmp/cycle.md" --out-dir "$tmp/cycle" --jobs 2)"
check 'T3 cycle exit 3' test "$rc" = 3
check 'T3 cycle ran nothing' test ! -d "$tmp/cycle"

# T4: eight workers each get one owned evidence row and no temporary residue.
reset_state
rows=()
for name in a b c d e f g h; do rows+=("$(row "$name" test "bash $tmp/fx/$name.sh" - no)"); done
table "$tmp/t4.md" "${rows[@]}"
rc="$(invoke "$tmp/t4.out" run --tasks "$tmp/t4.md" --out-dir "$tmp/t4" --jobs 4)"
check 'T4 run exit 0' test "$rc" = 0
for name in a b c d e f g h; do
  check "T4 evidence $name has header and row" test "$(grep -c '^|' "$tmp/t4/tasks/$name.md")" = 3
  check "T4 log $name exists" test -f "$tmp/t4/logs/$name.log"
done
check 'T4 aggregate eight rows' test "$(grep -c '^| [a-h] |' "$tmp/t4/aggregate.md")" = 8
check 'T4 one aggregate' test "$(find "$tmp/t4" -name aggregate.md | wc -l | tr -d ' ')" = 1
check 'T4 no temp files' test -z "$(find "$tmp/t4" -name '.*.??????' -print)"
# The command receives no evidence-path API; only the runner selects task files.
table "$tmp/t4api.md" "$(row own command 'test -z "${VERIFY_TASK_EVIDENCE_PATH:-}"' - no)"
rc="$(invoke "$tmp/t4api.out" run --tasks "$tmp/t4api.md" --out-dir "$tmp/t4api" --jobs 2)"
check 'T4 runner owns evidence paths' test "$rc" = 0

# T5: lock-protected active count checks bounds without relying on elapsed time.
rows=()
for name in a b c d e f; do rows+=("$(row "$name" test "bash $tmp/fx/counter.sh $name" - no)"); done
table "$tmp/t5.md" "${rows[@]}"
reset_state
rc="$(invoke "$tmp/t5.out" run --tasks "$tmp/t5.md" --out-dir "$tmp/t5" --jobs 2)"
check 'T5 jobs 2 exit 0' test "$rc" = 0
check 'T5 observed max <= 2' test "$(cat "$VT_STATE/max")" -le 2
check 'T5 all six ran' test "$(count "$VT_STATE/done")" = 6
reset_state
export CLAUDE_ISSUE_VERIFY_TASK_JOBS=3
rc="$(invoke "$tmp/t5c.out" run --tasks "$tmp/t5.md" --out-dir "$tmp/t5c" --jobs 9)"
check 'T5 clamped exit 0' test "$rc" = 0
check 'T5 observed max <= 3' test "$(cat "$VT_STATE/max")" -le 3
check 'T5 jobs summary clamped' grep -q 'jobs=3$' "$tmp/t5c.out"
unset CLAUDE_ISSUE_VERIFY_TASK_JOBS

# T6: both off and unrecognized values disable parallel execution.
for mode in off yes; do
  reset_state
  export CLAUDE_ISSUE_VERIFY_TASK_PARALLEL="$mode"
  rc="$(invoke "$tmp/t6-$mode.class" classify --tasks "$tmp/t5.md")"
  check "T6 $mode classification" test "$(grep -c 'reason=disabled$' "$tmp/t6-$mode.class")" = 6
  rc="$(invoke "$tmp/t6-$mode.out" run --tasks "$tmp/t5.md" --out-dir "$tmp/t6-$mode" --jobs 3)"
  check "T6 $mode exit 0" test "$rc" = 0
  check "T6 $mode max 1" test "$(cat "$VT_STATE/max")" = 1
  check "T6 $mode verdict" grep -qx 'TASKS_VERDICT: PASS' "$tmp/t6-$mode/aggregate.md"
done
unset CLAUDE_ISSUE_VERIFY_TASK_PARALLEL

# T7: claims of no mutation cannot override recognized mutation commands.
table "$tmp/t7.md" \
  "$(row mut command true - yes)" \
  "$(row git command 'git commit --help' - no)" \
  "$(row gh command 'gh pr merge --help' - no)" \
  "$(row browser browser - - no)"
rc="$(invoke "$tmp/t7.class" classify --tasks "$tmp/t7.md")"
check 'T7 mutates reason' grep -qx 'serial mut reason=mutates' "$tmp/t7.class"
check 'T7 git mutation reason' grep -qx 'serial git reason=mutating-command' "$tmp/t7.class"
check 'T7 gh mutation reason' grep -qx 'serial gh reason=mutating-command' "$tmp/t7.class"
check 'T7 browser kind reason' grep -qx 'serial browser reason=kind' "$tmp/t7.class"
# Use a browser-only fixture to avoid running the mutation examples.
table "$tmp/t7run.md" "$(row browser browser - - no)"
rc="$(invoke "$tmp/t7.out" run --tasks "$tmp/t7run.md" --out-dir "$tmp/t7" --jobs 2)"
check 'T7 browser blocked' test "$rc" = 7
check 'T7 browser evidence' grep -q '| BLOCKED | serial |' "$tmp/t7/tasks/browser.md"

# T8: input validation happens before execution; aggregate fails closed.
reset_state
printf '| Wrong | Header |\n|---|---|\n' > "$tmp/malformed.md"
table "$tmp/duplicate.md" "$(row same test "bash $tmp/fx/a.sh" - no)" "$(row same test "bash $tmp/fx/a.sh" - no)"
table "$tmp/unknown.md" "$(row x test "bash $tmp/fx/a.sh" absent no)"
for label in malformed duplicate unknown; do
  rc="$(invoke "$tmp/t8-$label.out" run --tasks "$tmp/$label.md" --out-dir "$tmp/t8-$label" --jobs 2)"
  check "T8 $label exit 3" test "$rc" = 3
  check "T8 $label ran nothing" test ! -d "$tmp/t8-$label"
done
rc="$(invoke "$tmp/t8-option.out" classify --tasks "$tmp/t1.md" --bogus)"
check 'T8 unknown option 64' test "$rc" = 64
mkdir -p "$tmp/t8-missing/tasks"
rc="$(invoke "$tmp/t8-aggregate.out" aggregate --tasks "$tmp/t1.md" --out-dir "$tmp/t8-missing")"
check 'T8 missing evidence exit 7' test "$rc" = 7
check 'T8 missing evidence blocked' grep -qx 'TASKS: 0/0/2' "$tmp/t8-missing/aggregate.md"
mkdir -p "$tmp/t8-malformed/tasks"
printf '| Id | Criterion | Kind | Command | Exit | Ms | Result | Group | Log |\n|---|---|---|---|---|---|---|---|---|\n| a | a | test | wrong command | 0 | 0 | PASS | parallel | log |\n' > "$tmp/t8-malformed/tasks/a.md"
rc="$(invoke "$tmp/t8-malformed.out" aggregate --tasks "$tmp/t1.md" --out-dir "$tmp/t8-malformed")"
check 'T8 malformed evidence exit 7' test "$rc" = 7
check 'T8 malformed evidence blocked' grep -qx 'TASKS: 0/0/2' "$tmp/t8-malformed/aggregate.md"
table "$tmp/empty.md"
rc="$(invoke "$tmp/t8-empty.out" run --tasks "$tmp/empty.md" --out-dir "$tmp/t8-empty" --jobs 2)"
check 'T8 zero tasks exit 7' test "$rc" = 7
check 'T8 zero tasks BLOCKED' grep -qx 'TASKS_VERDICT: BLOCKED' "$tmp/t8-empty/aggregate.md"

# T9: the wait action blocks on aggregate.md with a bounded foreground poll (issue 292).
wait_pids=()
trap 'for p in "${wait_pids[@]:-}"; do [[ -z $p ]] || kill "$p" 2>/dev/null || true; done; rm -rf "$tmp"' EXIT
children_of() { ps -ef 2>/dev/null | awk -v p="$1" 'NR > 1 && $3 == p { print }'; }
no_spinning_child() { ! children_of "$1" | grep -Eq '/dev/zero|(^|[ /])(yes|cat)( |$)'; }
no_child() { [[ -z $(children_of "$1") ]]; }
write_aggregate() { local dir="$1"; printf '| Id | Result | Evidence |\n|---|---|---|\nTASKS_VERDICT: PASS\nTASKS: 1/0/0\n' > "$dir/.aggregate.tmp"; mv -f "$dir/.aggregate.tmp" "$dir/aggregate.md"; }
mkdir -p "$tmp/t9-late" "$tmp/t9-ready" "$tmp/t9-empty" "$tmp/t9-spin"
bash "$runner" wait --out-dir "$tmp/t9-late" --timeout 20 >"$tmp/t9-late.out" 2>&1 </dev/null &
late_pid=$!; wait_pids+=("$late_pid")
sleep 1
write_aggregate "$tmp/t9-late"
rc=0; wait "$late_pid" || rc=$?
check 'T9 wait aggregate exit 0' test "$rc" = 0
check 'T9 wait prints verdict lines' test "$(cat "$tmp/t9-late.out")" = $'TASKS_VERDICT: PASS\nTASKS: 1/0/0'
write_aggregate "$tmp/t9-ready"
start=$SECONDS
rc="$(invoke "$tmp/t9-ready.out" wait --out-dir "$tmp/t9-ready" --timeout 20)"
check 'T9 present aggregate exit 0' test "$rc" = 0
check 'T9 present aggregate immediate' test $((SECONDS - start)) -le 1
check 'T9 present aggregate verdict' grep -qx 'TASKS_VERDICT: PASS' "$tmp/t9-ready.out"
start=$SECONDS
bash "$runner" wait --out-dir "$tmp/t9-empty" --timeout 2 >"$tmp/t9-empty.out" 2>"$tmp/t9-empty.err" </dev/null &
empty_pid=$!; wait_pids+=("$empty_pid")
rc=0; wait "$empty_pid" || rc=$?
elapsed=$((SECONDS - start))
check 'T9 timeout within 5 s' test "$elapsed" -le 5
check 'T9 timeout exit 75' test "$rc" = 75
check 'T9 timeout one JSON line' test "$(wc -l < "$tmp/t9-empty.out" | tr -d ' ')" = 1
check 'T9 timeout JSON' grep -Eq '^\{"status":"timeout",.*"timeout_s":2\}$' "$tmp/t9-empty.out"
check 'T9 timeout leaves no child' no_child "$empty_pid"
bash "$runner" wait --out-dir "$tmp/t9-spin" --timeout 4 >"$tmp/t9-spin.out" 2>&1 </dev/null &
spin_pid=$!; wait_pids+=("$spin_pid")
sleep 1
check 'T9 no spinning child (sample 1)' no_spinning_child "$spin_pid"
sleep 1
check 'T9 no spinning child (sample 2)' no_spinning_child "$spin_pid"
rc=0; wait "$spin_pid" || rc=$?
check 'T9 spin wait exit 75' test "$rc" = 75
check 'T9 spin wait leaves no child' no_child "$spin_pid"
wait_branch="$(awk '/^if \[\[ \$action == wait \]\]; then/ { on = 1 } on { print } on && /^fi$/ { exit }' "$runner")"
check 'T9 wait branch found' test -n "$wait_branch"
check 'T9 wait branch has no busy-wait construct' bash -c '! grep -Eq "/dev/zero|read -t|(^|[^A-Za-z_])yes([^A-Za-z_]|$)|&[[:space:]]*($|;)" <<< "$1"' _ "$wait_branch"
check 'T9 wait branch polls with sleep 1' grep -q 'sleep 1' <<< "$wait_branch"
for args in '' '--out-dir' '--out-dir DIR --timeout 0' '--out-dir DIR --timeout -3' '--out-dir DIR --timeout abc' '--out-dir DIR --timeout 1.5' '--out-dir DIR --timeout' '--out-dir DIR --bogus' '--timeout 3'; do
  read -r -a argv <<< "${args//DIR/$tmp/t9-empty}"
  rc=0; bash "$runner" wait "${argv[@]}" >"$tmp/t9-usage.out" 2>"$tmp/t9-usage.err" </dev/null || rc=$?
  check "T9 wait usage 64 [$args]" test "$rc" = 64
  check "T9 wait usage text [$args]" grep -q 'usage:' "$tmp/t9-usage.err"
done
rc="$(invoke "$tmp/t9-classify.out" classify)"
check 'T9 classify without tasks still 64' test "$rc" = 64

# T10: runner events and timing.json (issue 332): ids, groups and codes only.
md_field() { awk -F'|' -v c="$2" 'NR == 3 { v = $c; gsub(/^ +| +$/, "", v); print v }' "$1"; }
# Six-second overlapping spans keep the sum of spans above the runner's own fork overhead.
printf '#!/usr/bin/env bash\nsleep 6\n' > "$tmp/fx/slow.sh"
reset_state
table "$tmp/t10.md" \
  "$(row a test "bash $tmp/fx/slow.sh" - no)" \
  "$(row b test "bash $tmp/fx/slow.sh" - no)" \
  "$(row c test "bash $tmp/fx/slow.sh" - no)" \
  "$(row bad test "bash $tmp/fx/fail.sh" - no)" \
  "$(row child command "bash $tmp/fx/order.sh child" bad no)"
rc="$(invoke "$tmp/t10.out" run --tasks "$tmp/t10.md" --out-dir "$tmp/t10" --jobs 4)"
check 'T10 run exit 1 unchanged' test "$rc" = 1
run_dirs=("$tmp/t10/events"/verify-tasks-*)
check 'T10 one run directory' test "${#run_dirs[@]}" = 1 -a -f "${run_dirs[0]}/run.jsonl"
run_dir="${run_dirs[0]}"
run_id="$(jq -r 'select(.event == "RUN_START") | .run_id' "$run_dir/run.jsonl" | tr -d '\r')"
check 'T10 RUN_START runner' test "$(jq -r 'select(.event == "RUN_START") | .runner' "$run_dir/run.jsonl" | tr -d '\r')" = verify-tasks
check 'T10 RUN_END exit 1 FAIL' test "$(jq -r 'select(.event == "RUN_END") | "\(.exit) \(.status)"' "$run_dir/run.jsonl" | tr -d '\r')" = '1 FAIL'
for id in a b c bad; do
  ev="$run_dir/$id.jsonl"; group=parallel; [[ $id != bad ]] || group=serial
  check "T10 $id one START" test "$(jq -r 'select(.event == "START") | .id' "$ev" | grep -c .)" = 1
  check "T10 $id one END" test "$(jq -r 'select(.event == "END") | .id' "$ev" | grep -c .)" = 1
  check "T10 $id same run_id" test -z "$(jq -r --arg r "$run_id" 'select(.run_id != $r) | .event' "$ev")"
  end="$(jq -r 'select(.event == "END") | "\(.exit) \(.status) \(.group)"' "$ev" | tr -d '\r')"
  check "T10 $id END matches evidence" test "$end" = "$(md_field "$tmp/t10/tasks/$id.md" 6) $(md_field "$tmp/t10/tasks/$id.md" 8) $group"
done
check 'T10 bad END exit 5 FAIL' test "$(jq -r 'select(.event == "END") | "\(.exit) \(.status)"' "$run_dir/bad.jsonl" | tr -d '\r')" = '5 FAIL'
check 'T10 PASS duration positive' test "$(jq -r 'select(.event == "END") | .duration_ms > 0' "$run_dir/a.jsonl" | tr -d '\r')" = true
check 'T10 blocked child has no START' test -z "$(jq -r 'select(.event == "START") | .id' "$run_dir/child.jsonl")"
check 'T10 blocked child END' test "$(jq -c 'select(.event == "END") | [.status, .exit, .duration_ms, .group]' "$run_dir/child.jsonl" | tr -d '\r')" = '["BLOCKED",null,null,"serial"]'
check 'T10 blocked child evidence' grep -q '| - | 0 | BLOCKED | serial |' "$tmp/t10/tasks/child.md"
check 'T10 no command text in events' test -z "$(grep -rlF -e "$tmp/fx" -e 'fail.sh' -e 'order.sh' "$tmp/t10/events" "$tmp/t10/timing.json")"
check 'T10 timing.json exists' test -f "$tmp/t10/timing.json"
check 'T10 timing child BLOCKED' test "$(jq -c '.tasks[] | select(.id == "child") | [.status, .active_ms]' "$tmp/t10/timing.json" | tr -d '\r')" = '["BLOCKED",null]'
wall="$(jq -r '.total_wall_ms' "$tmp/t10/timing.json" | tr -d '\r')"
longest="$(jq -r '[.active_ms[] | numbers] | max' "$tmp/t10/timing.json" | tr -d '\r')"
span_sum="$(jq -r '[.active_ms[] | numbers] | add' "$tmp/t10/timing.json" | tr -d '\r')"
check 'T10 wall >= longest span' test "$wall" -ge "$longest"
check 'T10 overlapping spans not summed' test "$wall" -le "$span_sum"
check 'T10 summary line kept' grep -qx 'verify-tasks: tasks=5 parallel=3 serial=2 failed=1 blocked=1 jobs=4' "$tmp/t10.out"
check 'T10 timing line last' test "$(tail -1 "$tmp/t10.out")" = "verify-tasks: events=$run_dir timing=$tmp/t10/timing.json total_wall_ms=$wall"
check 'T10 timing line after summary' grep -q '^verify-tasks: tasks=' <<< "$(tail -2 "$tmp/t10.out" | head -1)"
check 'T10 aggregate unchanged' test "$(cat "$tmp/t10/aggregate.md")" = "$(printf '| Id | Result | Evidence |\n|---|---|---|\n| a | PASS | %s |\n| b | PASS | %s |\n| c | PASS | %s |\n| bad | FAIL | %s |\n| child | BLOCKED | %s |\nTASKS_VERDICT: FAIL\nTASKS: 3/1/1' "$tmp/t10/tasks/a.md" "$tmp/t10/tasks/b.md" "$tmp/t10/tasks/c.md" "$tmp/t10/tasks/bad.md" "$tmp/t10/tasks/child.md")"
rc="$(invoke "$tmp/t10-wait.out" wait --out-dir "$tmp/t10" --timeout 5)"
check 'T10 wait unchanged' test "$rc:$(cat "$tmp/t10-wait.out")" = $'0:TASKS_VERDICT: FAIL\nTASKS: 3/1/1'
# The off switch writes no events; the line stays and says so.
rc=0; CLAUDE_ISSUE_RUNNER_EVENTS=off bash "$runner" run --tasks "$tmp/t1.md" --out-dir "$tmp/t10-off" --jobs 2 >"$tmp/t10-off.out" 2>&1 </dev/null || rc=$?
check 'T10 events off exit 0' test "$rc" = 0
check 'T10 events off no events dir' test ! -e "$tmp/t10-off/events" -a ! -e "$tmp/t10-off/timing.json"
check 'T10 events off line' test "$(tail -1 "$tmp/t10-off.out")" = 'verify-tasks: events=- timing=- total_wall_ms=null'

if (( failures )); then printf 'test-verify-tasks: %s failure(s)\n' "$failures" >&2; exit 1; fi
printf 'test-verify-tasks: all passed\n'
