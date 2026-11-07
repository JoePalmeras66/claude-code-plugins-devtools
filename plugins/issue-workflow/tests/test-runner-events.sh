#!/usr/bin/env bash
# Unit test of scripts/runner-events.sh (issue 332): the iw.runner-event
# library and its `report` CLI. Every case is deterministic: the clock is the
# fake clock CLAUDE_ISSUE_RUNNER_FAKE_CLOCK (a file holding milliseconds), and
# the only concurrency case waits for its own two background writers. Cases:
# overlap (total_wall_ms is RUN_END - RUN_START, not the sum of spans),
# serial-only time, FAIL/TERM/INT/BLOCKED/TIMEOUT END, NOT_STARTED,
# MISSING_END (crash and signal abort), torn line, stale generation refusal and
# the no-fence path, secret scan, disabled events, library hygiene.
# Run from anywhere:
#   bash plugins/issue-workflow/tests/test-runner-events.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
clean_claude_issue_env
unset HERDR_PANE_ID CLAUDE_ISSUE_ATTEMPT_FENCE CLAUDE_ISSUE_RUNNER_EVENTS \
  CLAUDE_ISSUE_RUNNER_EVENTS_DIR CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID CLAUDE_ISSUE_RUNNER_FAKE_CLOCK || true
lib="$plugin_root/scripts/runner-events.sh"
contract="$plugin_root/runner-events-contract.md"
[[ -x "$lib" ]] || { echo "$lib must exist and be executable" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; exit 1; }

tmp="$(fixture_tmpdir claude-runner-events-test)"
trap 'rm -rf "${tmp:?}" || true' EXIT
clock="$tmp/clock"

failures=0
fail() { printf 'FAIL: %s\n' "$*" >&2; failures=$((failures + 1)); }
pass() { printf 'ok: %s\n' "$*"; }

# at <ms>: sets the fake clock.
at() { printf '%s\n' "$1" >"$clock"; }

# check <file> <jq expression> <expected compact JSON> <label>
check() {
  local actual
  actual="$(jq -c "$2" "$1" 2>/dev/null | tr -d '\r')" || actual='<jq error>'
  if [[ "$actual" == "$3" ]]; then pass "$4"; else fail "$4: expected $3, got $actual"; fi
}

# report <run dir> [args...]: runs the CLI; sets rc and writes stdout to $tmp/report.out.
report() {
  rc=0
  CLAUDE_ISSUE_RUNNER_FAKE_CLOCK="$clock" bash "$lib" report "$@" >"$tmp/report.out" 2>"$tmp/report.err" || rc=$?
  tr -d '\r' <"$tmp/report.out" >"$tmp/report.json"
}

# run_lib <name> <body>: runs <body> (a function name) in a strict subshell with
# the library sourced and the fake clock; the run directory is saved in
# $tmp/<name>.dir and every byte the library printed in $tmp/<name>.print.
run_lib() {
  local name="$1" body="$2"
  (
    set -euo pipefail
    export CLAUDE_ISSUE_RUNNER_FAKE_CLOCK="$clock"
    # shellcheck source=../scripts/runner-events.sh
    . "$lib"
    "$body"
    printf '%s' "$RUNNER_EVENTS_RUN_DIR" >"$tmp/$name.dir"
  ) >"$tmp/$name.print" 2>&1 || fail "$name: library body exited nonzero"
  [[ ! -s "$tmp/$name.print" ]] || fail "$name: library printed output: $(head -c 200 "$tmp/$name.print")"
}
run_dir() { cat "$tmp/$1.dir"; }

# ---------------------------------------------------------------- contract
for needle in 'iw.runner-event' 'version 1' 'never PASS' 'RUNNER_EVENTS_RUN_DIR' \
  'No command, argument or stdout/stderr content or length' \
  PASS FAIL BLOCKED TERM INT TIMEOUT NOT_STARTED MISSING_END total_wall_ms stale_attempt; do
  grep -qF -- "$needle" "$contract" && pass "contract names $needle" || fail "contract lacks $needle"
done

# ---------------------------------------------------------------- overlap + serial
body_overlap() {
  at 1000; runner_events_init "$tmp/ev" parallel-gate
  runner_event_queued a tests/test-a.sh parallel
  runner_event_queued b tests/test-b.sh parallel
  at 1100; runner_event_start a tests/test-a.sh parallel
  at 1200; runner_event_start b tests/test-b.sh parallel
  at 4100; runner_event_end a tests/test-a.sh parallel 0 PASS 1100
  at 5200; runner_event_end b tests/test-b.sh parallel 0 PASS 1200
  at 5300; runner_event_queued s tests/test-s.sh serial
  runner_event_start s tests/test-s.sh serial
  at 6300; runner_event_end s tests/test-s.sh serial 0 PASS 5300
  at 6400; runner_events_finish 0
}
run_lib overlap body_overlap
dir="$(run_dir overlap)"
[[ "$dir" == "$tmp/ev/parallel-gate-1000-"* ]] && pass "run dir is <dir>/<runner>-<ms>-<pid>" || fail "run dir $dir"
for f in run a b s; do [[ -f "$dir/$f.jsonl" ]] || fail "overlap: $f.jsonl missing"; done
at 7000
report "$dir"
[[ $rc == 0 ]] && pass "overlap report exits 0" || fail "overlap report exit $rc: $(cat "$tmp/report.err")"
check "$tmp/report.json" '.total_wall_ms' '5400' "total_wall_ms is RUN_END - RUN_START"
check "$tmp/report.json" '[.tasks[].active_ms] | add' '8000' "task spans sum to 8000"
check "$tmp/report.json" '.total_wall_ms < ([.tasks[].active_ms] | add)' 'true' "total_wall_ms below the sum of spans"
check "$tmp/report.json" '.parallel_span_ms' '4100' "parallel_span_ms is the union of overlapping spans"
check "$tmp/report.json" '.serial_ms' '1000' "serial_ms counts serial-only time"
check "$tmp/report.json" '.queue_wait_ms' '{"tests/test-a.sh":100,"tests/test-b.sh":200,"tests/test-s.sh":0}' "queue_wait_ms per id"
check "$tmp/report.json" '.active_ms["tests/test-b.sh"]' '4000' "active_ms per id"
check "$tmp/report.json" '[.status, .pass, .report_end_ms, .invalid_lines]' '["PASS",true,7000,0]' "passing run"
check "$tmp/report.json" '.correlation' "{\"run_id\":\"$(basename "$dir")\",\"parent_run_id\":null,\"runner\":\"parallel-gate\",\"attempt\":null,\"herdr_pane\":null,\"clock\":\"fake\"}" "no fence and no HERDR_PANE_ID: correlation is null-safe"
cmp -s <(tr -d '\r' <"$dir/timing.json") "$tmp/report.json" && pass "timing.json written" || fail "timing.json differs from printed report"
check "$dir/run.jsonl" '.event' '"RUN_START"
"RUN_END"
"REPORT_END"' "run.jsonl ends with REPORT_END"
last_event="$(tail -n 1 "$dir/run.jsonl" | jq -r '[.event, .t_ms] | @tsv' | tr -d '\r')"
[[ "$last_event" == $'REPORT_END\t7000' ]] && pass "REPORT_END appended at report time" || fail "last run.jsonl line: $last_event"
check "$dir/a.jsonl" '[.schema, .version, .clock, .group, .seq > 0]' '["iw.runner-event",1,"fake","parallel",true]
["iw.runner-event",1,"fake","parallel",true]
["iw.runner-event",1,"fake","parallel",true]' "event lines carry schema, version, clock, group, seq"
check "$dir/a.jsonl" 'select(.event == "END") | [.start_ms, .duration_ms, .exit, .status]' '[1100,3000,0,"PASS"]' "END fields"
# A second report run is idempotent on the numbers.
report "$dir"
check "$tmp/report.json" '[.total_wall_ms, .invalid_lines, .status]' '[5400,0,"PASS"]' "report reruns over its own REPORT_END"

# ---------------------------------------------------------------- statuses
body_statuses() {
  at 2000; runner_events_init "$tmp/ev" verify-tasks
  for t in fail term int blocked timeout crash queued; do runner_event_queued "$t" "task-$t" parallel; done
  at 2100
  for t in fail term int timeout crash; do runner_event_start "$t" "task-$t" parallel; done
  runner_event_end fail task-fail parallel 1 FAIL 2100       # same ms: never 0 ms
  at 2600
  runner_event_end term task-term parallel 143 TERM 2100
  runner_event_end int task-int parallel 130 INT 2100
  runner_event_end blocked task-blocked parallel - BLOCKED -
  runner_event_end timeout task-timeout parallel 124 TIMEOUT 2100
  at 3000; runner_events_finish 1
}
run_lib statuses body_statuses
report "$(run_dir statuses)"
[[ $rc == 0 ]] && pass "status report exits 0" || fail "status report exit $rc"
check "$tmp/report.json" '[.tasks[] | [.id, .status]]' '[["task-blocked","BLOCKED"],["task-crash","MISSING_END"],["task-fail","FAIL"],["task-int","INT"],["task-queued","NOT_STARTED"],["task-term","TERM"],["task-timeout","TIMEOUT"]]' "every status marked distinctly"
check "$tmp/report.json" '[.tasks[] | select(.status == "PASS")] | length' '0' "no non-PASS status becomes PASS"
check "$tmp/report.json" '[.tasks[] | select(.active_ms == 0)] | length' '0' "no non-PASS task reports 0 ms"
check "$tmp/report.json" '[.tasks[] | select(.status == ("BLOCKED","NOT_STARTED","MISSING_END")) | .active_ms]' '[null,null,null]' "non-run durations are null"
check "$tmp/report.json" '.active_ms["task-fail"]' 'null' "FAIL with zero duration is null, not 0"
check "$tmp/report.json" '[.tasks[] | select(.id == "task-term") | .exit, .active_ms]' '[143,500]' "TERM END keeps exit and duration"
check "$tmp/report.json" '[.tasks[] | select(.id == "task-blocked") | .exit]' '[null]' "exit - becomes null"
check "$tmp/report.json" '[.status, .pass, .missing, .aborted, .not_started]' '["FAIL",false,["task-crash"],[],["task-queued"]]' "crash: START without END is missing"
check "$tmp/report.json" '.queue_wait_ms["task-queued"]' 'null' "NOT_STARTED has no queue wait"

# Signal abort: RUN_END TERM reports the open task as aborted.
body_abort() {
  at 100; runner_events_init "$tmp/ev" parallel-gate
  runner_event_start w1 tests/test-w1.sh parallel
  at 900; runner_events_finish 143
}
run_lib abort body_abort
report "$(run_dir abort)"
check "$tmp/report.json" '[.status, .pass, .missing, .aborted, .total_wall_ms]' '["TERM",false,[],["tests/test-w1.sh"],800]' "TERM run: open task is aborted"
check "$(run_dir abort)/run.jsonl" 'select(.event == "RUN_END") | [.exit, .status]' '[143,"TERM"]' "finish 143 is TERM"

body_codes() {
  at 100; runner_events_init "$tmp/ev" local-gate
  at 200; runner_events_finish 124
}
run_lib codes body_codes
check "$(run_dir codes)/run.jsonl" 'select(.event == "RUN_END") | .status' '"TIMEOUT"' "finish 124 is TIMEOUT"

# Crash of the runner itself: no RUN_END.
body_noend() {
  at 100; runner_events_init "$tmp/ev" local-gate
  runner_event_start x task-x serial
  at 150; runner_event_end x task-x serial 0 PASS 100
}
run_lib noend body_noend
report "$(run_dir noend)"
check "$tmp/report.json" '[.status, .pass, .total_wall_ms]' '["MISSING_END",false,null]' "no RUN_END: never PASS, wall time null"

# ---------------------------------------------------------------- torn line
body_torn() {
  at 100; runner_events_init "$tmp/ev" parallel-gate
  runner_event_start t tests/test-t.sh parallel
  at 300; runner_events_finish 0
}
run_lib torn body_torn
printf '{"schema":"iw.runner-event","version":1,"event":"END","id":"tests/test-t.sh","status":"PA' >>"$(run_dir torn)/t.jsonl"
report "$(run_dir torn)"
[[ $rc == 0 ]] && pass "torn line still reports" || fail "torn report exit $rc"
check "$tmp/report.json" '[.invalid_lines, .pass, (.tasks[] | .status)]' '[1,false,"MISSING_END"]' "torn line counted and never PASS"

# ---------------------------------------------------------------- stale guard
body_fenced() {
  export CLAUDE_ISSUE_ATTEMPT_FENCE='core:2:run7-core-g2' HERDR_PANE_ID='w87:p1'
  at 100; runner_events_init "$tmp/ev" verify-tasks
  at 200; runner_events_finish 0
}
run_lib fenced body_fenced
fdir="$(run_dir fenced)"
check "$fdir/run.jsonl" 'select(.event == "RUN_START") | [.attempt, .herdr_pane]' '[{"ctx":"core","generation":2,"attemptId":"run7-core-g2"},"w87:p1"]' "attempt and pane recorded"
printf '{"correlation":{"attempt":{"ctx":"core","generation":3,"attemptId":"run7-core-g3"}},"total_wall_ms":1}\n' >"$tmp/newer.json"
cp "$tmp/newer.json" "$tmp/newer.orig"
lines_before="$(wc -l <"$fdir/run.jsonl")"
report "$fdir" --out "$tmp/newer.json"
[[ $rc == 5 ]] && pass "stale generation exits 5" || fail "stale exit $rc"
[[ "$(cat "$tmp/report.json")" == '{"error":"stale_attempt"}' ]] && pass "stale error JSON" || fail "stale output $(cat "$tmp/report.json")"
cmp -s "$tmp/newer.json" "$tmp/newer.orig" && pass "higher generation file byte-identical" || fail "stale report overwrote the newer file"
[[ "$(wc -l <"$fdir/run.jsonl")" == "$lines_before" ]] && pass "stale report appends no REPORT_END" || fail "stale report appended to run.jsonl"
printf '{"correlation":{"attempt":{"ctx":"core","generation":1,"attemptId":"run7-core-g1"}}}\n' >"$tmp/older.json"
report "$fdir" --out "$tmp/older.json"
[[ $rc == 0 ]] && pass "lower generation is replaced" || fail "older exit $rc"
check "$tmp/older.json" '.correlation.attempt.generation' '2' "current generation written"
printf '{"correlation":{"attempt":{"ctx":"other","generation":9,"attemptId":"x"}}}\n' >"$tmp/otherctx.json"
report "$fdir" --out "$tmp/otherctx.json"
[[ $rc == 0 ]] && pass "another context's generation does not fence" || fail "other ctx exit $rc"
# No fence: a run without attempt data writes as before, also over a fenced file.
cp "$tmp/newer.orig" "$tmp/nofence.json"
report "$(run_dir overlap)" --out "$tmp/nofence.json"
[[ $rc == 0 ]] && pass "no-fence run writes normally" || fail "no-fence exit $rc"
check "$tmp/nofence.json" '[.correlation.attempt, .total_wall_ms]' '[null,5400]' "no-fence report content"

# ---------------------------------------------------------------- secret scan
export GH_TOKEN='ghs_fixtureSecret4242'
body_secret() {
  local out
  export CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID='parallel-gate-1-2'
  at 100; runner_events_init "$tmp/ev" verify-tasks
  runner_event_queued sec tests/test-secret.sh parallel
  runner_event_start sec tests/test-secret.sh parallel
  out="$(echo SECRET_TOKEN=abc)"
  at 250; runner_event_end sec tests/test-secret.sh parallel 0 PASS 100
  [[ -n "$out" ]]
  at 300; runner_events_finish 0
}
run_lib secret body_secret
sdir="$(run_dir secret)"
report "$sdir"
unset GH_TOKEN
check "$sdir/run.jsonl" 'select(.event == "RUN_START") | .parent_run_id' '"parallel-gate-1-2"' "parent run id recorded"
if grep -rlE 'SECRET_TOKEN|=abc|ghs_fixtureSecret4242|echo ' "$sdir" --include='*.jsonl' --include='timing.json' >/dev/null; then
  fail "secret, command or output copied into events"
else
  pass "no command, output or env secret in *.jsonl or timing.json"
fi
bad_keys="$(cat "$sdir"/*.jsonl "$sdir/timing.json" | jq -rs '[.[] | paths | .[] | strings] | unique | map(select(test("^(stdout|stderr|command|cmd|args|argv|output|length|bytes|env)$"; "i"))) | join(",")' | tr -d '\r')"
[[ -z "$bad_keys" ]] && pass "no output, command or length field" || fail "forbidden fields: $bad_keys"

# ---------------------------------------------------------------- library hygiene
body_off() {
  export CLAUDE_ISSUE_RUNNER_EVENTS=off
  at 100; runner_events_init "$tmp/off" parallel-gate
  runner_event_start k id parallel
  runner_event_end k id parallel 0 PASS 100
  runner_events_finish 0
}
run_lib off body_off
[[ ! -e "$tmp/off" && -z "$(run_dir off)" ]] && pass "CLAUDE_ISSUE_RUNNER_EVENTS=off writes nothing" || fail "disabled run wrote files"

: >"$tmp/not-a-dir"
body_unwritable() {
  at 100; runner_events_init "$tmp/not-a-dir" parallel-gate
  runner_event_start k id parallel
  runner_events_finish 0
  runner_events_init "" parallel-gate        # no dir, no CLAUDE_ISSUE_RUNNER_EVENTS_DIR
  runner_events_init "$tmp/ev" not-a-runner  # unknown runner
  runner_event_end k id parallel 0 PASS 100
}
run_lib unwritable body_unwritable
[[ -z "$(run_dir unwritable)" ]] && pass "unusable dir or runner: silent no-op under set -euo pipefail" || fail "unwritable run dir set"

body_envdir() {
  export CLAUDE_ISSUE_RUNNER_EVENTS_DIR="$tmp/envdir"
  at 100; runner_events_init "" local-gate
  runner_event_start 'we/ird key' $'id "q" \\ \n\tnew\x01' serial
  at 200; runner_events_finish 0
}
run_lib envdir body_envdir
edir="$(run_dir envdir)"
[[ "$edir" == "$tmp/envdir/local-gate-100-"* ]] && pass "empty dir falls back to CLAUDE_ISSUE_RUNNER_EVENTS_DIR" || fail "env dir $edir"
[[ -f "$edir/we_ird_key.jsonl" ]] && pass "unsafe key characters become _" || fail "sanitized key file missing"
check "$edir/we_ird_key.jsonl" '.id' '"id \"q\" \\ \n\tnew?"' "builtin JSON escaping round-trips"

if grep -nE '\bjq\b' <(sed -n '1,/^# -* report (CLI)/p' "$lib" | grep -v '^#'); then
  fail "jq used on the library hot path"
else
  pass "no jq on the hot path"
fi

# ---------------------------------------------------------------- concurrency
body_workers() {
  local w i
  at 500; runner_events_init "$tmp/ev" parallel-gate
  for w in 1 2; do
    (
      for ((i = 0; i < 40; i++)); do
        runner_event_start "w$w" "tests/w$w-$i.sh" parallel
        runner_event_end "w$w" "tests/w$w-$i.sh" parallel 0 PASS 500
      done
    ) &
  done
  wait
  runner_events_finish 0
}
run_lib workers body_workers
wdir="$(run_dir workers)"
for w in 1 2; do
  n="$(jq -c . "$wdir/w$w.jsonl" 2>/dev/null | wc -l)"
  [[ "$n" -eq 80 ]] && pass "worker $w file holds 80 complete lines" || fail "worker $w lines $n"
done
report "$wdir"
check "$tmp/report.json" '[(.tasks | length), .invalid_lines, .status]' '[80,0,"PASS"]' "per-worker files merge into one report"

# ---------------------------------------------------------------- real clock
body_real() {
  unset CLAUDE_ISSUE_RUNNER_FAKE_CLOCK
  runner_events_init "$tmp/ev" verify-tasks
  runner_events_finish 0
}
run_lib real body_real
report "$(run_dir real)"
check "$tmp/report.json" '[(.correlation.clock | IN("epochrealtime","date")), (.total_wall_ms >= 0)]' '[true,true]' "real clock source recorded"

# ---------------------------------------------------------------- CLI errors
report
[[ $rc == 64 ]] && pass "report without dir is usage" || fail "no-arg exit $rc"
report "$wdir" --bogus
[[ $rc == 64 ]] && pass "unknown option is usage" || fail "bogus exit $rc"
rc=0; bash "$lib" frobnicate >/dev/null 2>&1 || rc=$?
[[ $rc == 64 ]] && pass "unknown command is usage" || fail "unknown command exit $rc"
report "$tmp/does-not-exist"
[[ $rc == 3 && "$(cat "$tmp/report.json")" == '{"error":"malformed"}' ]] && pass "missing run dir is malformed" || fail "missing dir exit $rc"
mkdir -p "$tmp/nostart"
printf '{"schema":"iw.runner-event","version":1,"event":"START","run_id":"x","id":"a","t_ms":1}\n' >"$tmp/nostart/run.jsonl"
report "$tmp/nostart"
[[ $rc == 3 ]] && pass "no RUN_START is malformed" || fail "no RUN_START exit $rc"

if ((failures > 0)); then
  printf '%d failure(s)\n' "$failures" >&2
  exit 1
fi
echo "all runner-events tests passed"
