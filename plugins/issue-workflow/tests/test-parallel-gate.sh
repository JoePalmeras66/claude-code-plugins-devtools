#!/usr/bin/env bash
# Unit test of scripts/parallel-gate.sh (ISSUE-117): the bounded-parallel
# runner of the complete verification gate. It runs only fixture test files
# under a fixture_tmpdir (counter and order files prove that every file runs
# exactly once, that failures are aggregated and that serial-only files run
# after the parallel group); the repository's real test-*.sh set is only
# passed to --list, never run. A contract case (issue #191) pins that
# tests/serial-only.txt lists exactly the marked files, each with a reason.
# Run from anywhere:
#   bash plugins/issue-workflow/tests/test-parallel-gate.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
gate_sh="$plugin_root/scripts/parallel-gate.sh"
[[ -x "$gate_sh" ]] || { echo "$gate_sh must exist and be executable" >&2; exit 1; }

tmp="$(fixture_tmpdir claude-parallel-gate-test)"
trap 'rm -rf "$tmp" || true' EXIT
export PG_FX_STATE="$tmp/state"
fx="$tmp/fx"
mkdir -p "$fx" "$PG_FX_STATE"

failures=0
fail() { printf 'FAIL: %s\n' "$*" >&2; failures=$((failures + 1)); }
pass() { printf 'ok: %s\n' "$*"; }

# fixture <name> <exit code> [serial]: a test file that counts its runs,
# records its TMPDIR and appends start/end lines to the shared order file.
# A requested rendezvous waits for peer starts, with a bounded timeout.
fixture() {
  local name="$1" code="$2" serial="${3:-}"
  {
    printf '#!/usr/bin/env bash\n'
    [[ $serial == serial ]] && printf '# issue-workflow: serial-only (fixture)\n'
    cat <<EOF
echo "run $name" >>"\$PG_FX_STATE/count-$name"
printf '%s\n' "\$TMPDIR" >"\$PG_FX_STATE/tmpdir-$name"
delay_var="PG_FX_START_DELAY_$name"
if [[ -n \${!delay_var:-} ]]; then sleep "\${!delay_var}"; fi
echo "start $name" >>"\$PG_FX_STATE/order"
if [[ -n \${PG_FX_RENDEZVOUS:-} ]]; then
  deadline=\$((SECONDS + \${PG_FX_RENDEZVOUS_TIMEOUT:-60}))
  while (( SECONDS < deadline )); do
    starts=\$(grep -c '^start ' "\$PG_FX_STATE/order" || true)
    (( starts >= PG_FX_RENDEZVOUS )) && break
    sleep 0.1
  done
else
  sleep 1
fi
echo "fixture $name output line"
echo "end $name" >>"\$PG_FX_STATE/order"
exit $code
EOF
  } >"$fx/$name.sh"
}

reset_state() { rm -rf "$PG_FX_STATE"; mkdir -p "$PG_FX_STATE"; }
runs() { if [[ -f $PG_FX_STATE/count-$1 ]]; then wc -l <"$PG_FX_STATE/count-$1" | tr -d ' '; else echo 0; fi; }

# gate <out-file> <args...>: runs the gate, prints its exit code.
gate() {
  local out="$1"
  shift
  local rc=0
  bash "$gate_sh" "$@" >"$out" 2>&1 </dev/null || rc=$?
  echo "$rc"
}

order_concurrent() {
  local line starts=0
  while IFS= read -r line; do
    case $line in
      'start '*) starts=$((starts + 1)) ;;
      'end '*) (( starts >= 2 )) && return 0 || return 1 ;;
    esac
  done <"$PG_FX_STATE/order"
  return 1
}

fixture pass_a 0
fixture pass_b 0
fixture pass_c 0
fixture broken 3
fixture serial_one 0 serial

# T1 (A5): two passing parallel files -> exit 0, both PASS, each ran once,
# each with its own TMPDIR.
reset_state
rc="$(PG_FX_RENDEZVOUS=2 gate "$tmp/t1.out" --jobs 2 --log-dir "$tmp/logs1" "$fx/pass_a.sh" "$fx/pass_b.sh")"
[[ $rc == 0 ]] && pass "T1 exit 0" || fail "T1 exit $rc: $(cat "$tmp/t1.out")"
grep -qE "^PASS $fx/pass_a.sh exit=0 [0-9]+ms$" "$tmp/t1.out" && grep -qE "^PASS $fx/pass_b.sh exit=0 [0-9]+ms$" "$tmp/t1.out" \
  && pass "T1 both PASS" || fail "T1 PASS lines: $(cat "$tmp/t1.out")"
grep -qx 'parallel-gate: files=2 parallel=2 serial=0 failed=0 jobs=2' "$tmp/t1.out" \
  && pass "T1 summary" || fail "T1 summary: $(cat "$tmp/t1.out")"
[[ $(runs pass_a) == 1 && $(runs pass_b) == 1 ]] && pass "T1 each ran once" || fail "T1 runs a=$(runs pass_a) b=$(runs pass_b)"
ta="$(cat "$PG_FX_STATE/tmpdir-pass_a")"; tb="$(cat "$PG_FX_STATE/tmpdir-pass_b")"
[[ -n $ta && -n $tb && $ta != "$tb" && $ta != "${TMPDIR:-}" ]] && pass "T1 own TMPDIR per worker" || fail "T1 TMPDIRs '$ta' '$tb'"
[[ -f $tmp/logs1/pass_a.sh.log && -f $tmp/logs1/pass_b.sh.log ]] && grep -q 'fixture pass_a output line' "$tmp/logs1/pass_a.sh.log" \
  && pass "T1 own log per file" || fail "T1 logs missing"
# Both started before either ended: the two files really ran concurrently.
order_concurrent && pass "T1 ran concurrently" || fail "T1 order: $(tr '\n' ' ' <"$PG_FX_STATE/order")"

# T1b: a delayed second start still overlaps with the first worker.
reset_state
rc="$(PG_FX_RENDEZVOUS=2 PG_FX_START_DELAY_pass_b=2 gate "$tmp/t1b.out" --jobs 2 --log-dir "$tmp/logs1b" "$fx/pass_a.sh" "$fx/pass_b.sh")"
[[ $rc == 0 ]] && pass "T1b exit 0" || fail "T1b exit $rc: $(cat "$tmp/t1b.out")"
order_concurrent && pass "T1b ran concurrently" || fail "T1b order: $(tr '\n' ' ' <"$PG_FX_STATE/order")"

# T1c: serial workers must fail the strict concurrency check.
reset_state
rc="$(PG_FX_RENDEZVOUS=2 PG_FX_RENDEZVOUS_TIMEOUT=1 gate "$tmp/t1c.out" --jobs 1 --log-dir "$tmp/logs1c" "$fx/pass_a.sh" "$fx/pass_b.sh")"
[[ $rc == 0 ]] && pass "T1c exit 0" || fail "T1c exit $rc: $(cat "$tmp/t1c.out")"
order_concurrent && fail "T1c order: $(tr '\n' ' ' <"$PG_FX_STATE/order")" || pass "T1c ran serially"

# T2 (A4): one failing parallel file -> exit 1, failed=1, the others still ran.
reset_state
rc="$(gate "$tmp/t2.out" --jobs 2 --log-dir "$tmp/logs2" "$fx/broken.sh" "$fx/pass_a.sh" "$fx/pass_b.sh" "$fx/pass_c.sh")"
[[ $rc == 1 ]] && pass "T2 exit 1" || fail "T2 exit $rc: $(cat "$tmp/t2.out")"
grep -qx "FAIL $fx/broken.sh exit=3 log=$tmp/logs2/broken.sh.log" "$tmp/t2.out" && pass "T2 FAIL line" || fail "T2 FAIL line: $(cat "$tmp/t2.out")"
grep -q 'fixture broken output line' "$tmp/t2.out" && pass "T2 log tail printed" || fail "T2 no log tail"
grep -qx 'parallel-gate: files=4 parallel=4 serial=0 failed=1 jobs=2' "$tmp/t2.out" && pass "T2 summary" || fail "T2 summary: $(cat "$tmp/t2.out")"
[[ $(runs broken) == 1 && $(runs pass_a) == 1 && $(runs pass_b) == 1 && $(runs pass_c) == 1 ]] \
  && pass "T2 all files still ran once" || fail "T2 runs $(runs broken) $(runs pass_a) $(runs pass_b) $(runs pass_c)"

# T3 (A6): a serial-only file runs exactly once and after every parallel file.
reset_state
rc="$(gate "$tmp/t3.out" --log-dir "$tmp/logs3" "$fx/serial_one.sh" "$fx/pass_a.sh" "$fx/pass_b.sh")"
[[ $rc == 0 ]] && pass "T3 exit 0" || fail "T3 exit $rc: $(cat "$tmp/t3.out")"
[[ $(runs serial_one) == 1 ]] && pass "T3 serial ran once" || fail "T3 serial runs $(runs serial_one)"
serial_start="$(grep -n '^start serial_one$' "$PG_FX_STATE/order" | cut -d: -f1)"
last_par_end="$(grep -n '^end pass_' "$PG_FX_STATE/order" | tail -1 | cut -d: -f1)"
[[ -n $serial_start && -n $last_par_end ]] && (( serial_start > last_par_end )) \
  && pass "T3 serial after parallel group" || fail "T3 order: $(tr '\n' ' ' <"$PG_FX_STATE/order")"
grep -qE '^parallel-gate: files=3 parallel=2 serial=1 failed=0 jobs=[1-9][0-9]*$' "$tmp/t3.out" \
  && pass "T3 summary (default jobs)" || fail "T3 summary: $(cat "$tmp/t3.out")"

# A5: duplicates run once and are reported; --jobs 1 works.
reset_state
rc="$(gate "$tmp/t4.out" --jobs 1 --log-dir "$tmp/logs4" "$fx/pass_a.sh" "$fx/pass_b.sh" "$fx/../fx/pass_a.sh" "$fx/serial_one.sh")"
[[ $rc == 0 ]] && pass "jobs=1 exit 0" || fail "jobs=1 exit $rc: $(cat "$tmp/t4.out")"
[[ $(runs pass_a) == 1 && $(runs pass_b) == 1 && $(runs serial_one) == 1 ]] && pass "duplicate runs once" || fail "duplicate runs $(runs pass_a)"
grep -q "^parallel-gate: duplicate $fx/../fx/pass_a.sh runs once$" "$tmp/t4.out" && pass "duplicate reported" || fail "duplicate not reported: $(cat "$tmp/t4.out")"
grep -qx 'parallel-gate: files=3 parallel=2 serial=1 failed=0 jobs=1' "$tmp/t4.out" && pass "jobs=1 summary" || fail "jobs=1 summary: $(cat "$tmp/t4.out")"
[[ $(grep -c '^PASS ' "$tmp/t4.out") == 3 ]] && pass "one result line per file" || fail "result lines: $(cat "$tmp/t4.out")"

# Usage errors exit 64 and run nothing.
reset_state
for case_args in "--jobs 0 $fx/pass_a.sh" "--jobs abc $fx/pass_a.sh" "--jobs -2 $fx/pass_a.sh" "$fx/missing.sh $fx/pass_a.sh" "" "--bogus $fx/pass_a.sh" "--jobs"; do
  # shellcheck disable=SC2086
  rc="$(gate "$tmp/usage.out" $case_args)"
  [[ $rc == 64 ]] && pass "usage '$case_args' exit 64" || fail "usage '$case_args' exit $rc: $(cat "$tmp/usage.out")"
done
[[ $(runs pass_a) == 0 ]] && pass "usage errors ran nothing" || fail "usage errors ran pass_a"

# --list runs nothing and partitions fixtures.
reset_state
rc="$(gate "$tmp/list.out" --list "$fx/pass_a.sh" "$fx/serial_one.sh")"
[[ $rc == 0 ]] && pass "--list exit 0" || fail "--list exit $rc"
[[ "$(cat "$tmp/list.out")" == "parallel $fx/pass_a.sh"$'\n'"serial $fx/serial_one.sh" ]] && pass "--list fixtures" || fail "--list: $(cat "$tmp/list.out")"
[[ $(runs pass_a) == 0 && $(runs serial_one) == 0 ]] && pass "--list ran nothing" || fail "--list ran a file"

# A5/A6: --list of the real test-*.sh set (never run) covers every file, with
# test-auto-e2e-smoke.sh, test-browser-smoke.sh, test-herdr-smoke.sh and
# test-verify-tasks-timing.sh as the only serial-only files.
real=("$plugin_root"/tests/test-*.sh)
rc="$(gate "$tmp/real.out" --list "${real[@]}")"
[[ $rc == 0 ]] && pass "real --list exit 0" || fail "real --list exit $rc"
[[ $(wc -l <"$tmp/real.out" | tr -d ' ') == "${#real[@]}" ]] && pass "real --list covers all ${#real[@]} files" || fail "real --list lines: $(cat "$tmp/real.out")"
[[ "$(grep '^serial ' "$tmp/real.out" | sort)" == "$(printf 'serial %s\nserial %s\nserial %s\nserial %s' "$plugin_root/tests/test-auto-e2e-smoke.sh" "$plugin_root/tests/test-browser-smoke.sh" "$plugin_root/tests/test-herdr-smoke.sh" "$plugin_root/tests/test-verify-tasks-timing.sh")" ]] \
  && pass "real --list: only the three smoke tests and the timing test are serial" || fail "real serial: $(grep '^serial ' "$tmp/real.out" || true)"
[[ $(grep -c '^parallel ' "$tmp/real.out") == $(( ${#real[@]} - 4 )) ]] && pass "real --list: every other file parallel" || fail "real parallel count"
for f in "${real[@]}"; do
  grep -qE "^(parallel|serial) $f$" "$tmp/real.out" || fail "real --list misses $f"
done

# Issue #191: tests/serial-only.txt mirrors the marker. Every entry line is
# `<basename>: <reason>` with a non-empty reason, no basename appears twice,
# and the basename set equals the serial group of the real --list above.
manifest="$plugin_root/tests/serial-only.txt"
if [[ -f $manifest ]]; then
  entries="$(tr -d '\r' <"$manifest" | grep -vE '^(#|[[:space:]]*$)' || true)"
  bad="$(printf '%s\n' "$entries" | grep -vE '^test-[A-Za-z0-9_-]+\.sh: .*[^[:space:]].*$' || true)"
  [[ -n $entries && -z $bad ]] && pass "manifest: every entry has a reason" || fail "manifest: malformed entries: ${bad:-<none>}"
  names="$(printf '%s\n' "$entries" | sed 's/:.*//' | sort)"
  [[ -z "$(printf '%s\n' "$names" | uniq -d)" ]] && pass "manifest: no duplicate entry" || fail "manifest: duplicates: $(printf '%s\n' "$names" | uniq -d)"
  marked="$(grep '^serial ' "$tmp/real.out" | sed 's/^serial //' | xargs -n1 basename | sort)"
  [[ $names == "$marked" ]] && pass "manifest: equals the serial-only markers" \
    || fail "manifest: entries '$(echo $names)' != markers '$(echo $marked)'"
else
  fail "manifest $manifest is missing"
fi

# ---------------------------------------------------------------- events (issue 332)
# run_dir <events dir>: the single run directory under it.
run_dir() { local d; for d in "$1"/parallel-gate-*; do [[ -d $d ]] && printf '%s\n' "$d"; done; }
# count_ev <jsonl> <event>
count_ev() { if [[ -f $1 ]]; then grep -c "\"event\":\"$2\"" "$1" || true; else echo 0; fi; }

# E1 (AC-2, A5 compatibility): T2's run has one START and one END per file,
# END exit/status equal the PASS/FAIL line, one run_id, an extra timing line.
ev2="$(run_dir "$tmp/logs2/events")"
if [[ -n $ev2 && -f $ev2/run.jsonl ]]; then
  pass "E1 default events dir <log-dir>/events"
  run_id="$(grep -o '"run_id":"[^"]*"' "$ev2/run.jsonl" | sed -n 1p)"
  for n in broken pass_a pass_b pass_c; do
    k="$ev2/$n.sh.jsonl"
    [[ $(count_ev "$k" QUEUED) == 1 && $(count_ev "$k" START) == 1 && $(count_ev "$k" END) == 1 ]] \
      && pass "E1 $n one QUEUED/START/END" || fail "E1 $n events: $(cat "$k" 2>/dev/null)"
    [[ -n $run_id && $(grep -c -F "$run_id" "$k") == 3 ]] && pass "E1 $n same run_id" || fail "E1 $n run_id"
    grep -q "\"id\":\"$fx/$n.sh\",\"group\":\"parallel\"" "$k" && pass "E1 $n id and group" || fail "E1 $n id: $(cat "$k")"
  done
  grep -q '"event":"END".*"exit":3,"status":"FAIL"' "$ev2/broken.sh.jsonl" && pass "E1 FAIL END matches exit=3" || fail "E1 broken END: $(cat "$ev2/broken.sh.jsonl")"
  grep -q '"event":"END".*"exit":0,"status":"PASS"' "$ev2/pass_a.sh.jsonl" && pass "E1 PASS END matches exit=0" || fail "E1 pass_a END"
  grep -q '"event":"RUN_END".*"exit":1,"status":"FAIL"' "$ev2/run.jsonl" && pass "E1 RUN_END exit 1" || fail "E1 RUN_END: $(cat "$ev2/run.jsonl")"
  grep -qE "^parallel-gate: events=$ev2 timing=$ev2/timing.json total_wall_ms=[0-9]+$" "$tmp/t2.out" \
    && pass "E1 timing line" || fail "E1 timing line: $(cat "$tmp/t2.out")"
  [[ "$(tail -n 1 "$tmp/t2.out")" == "parallel-gate: events="* && "$(tail -n 2 "$tmp/t2.out" | sed -n 1p)" == 'parallel-gate: files=4 parallel=4 serial=0 failed=1 jobs=2' ]] \
    && pass "E1 timing line right after the summary" || fail "E1 tail: $(tail -n 2 "$tmp/t2.out")"
  [[ -s $ev2/timing.json ]] && grep -q '"total_wall_ms":[0-9]' "$ev2/timing.json" && pass "E1 timing.json" || fail "E1 timing.json missing"
else
  fail "E1 no run dir under $tmp/logs2/events"
fi

# E2: the serial-only fixture of T3 has group serial.
ev3="$(run_dir "$tmp/logs3/events")"
grep -q '"event":"START".*"group":"serial"' "${ev3:-/nonexistent}/serial_one.sh.jsonl" 2>/dev/null \
  && pass "E2 serial-only group serial" || fail "E2 serial group: $(cat "${ev3:-/nonexistent}/serial_one.sh.jsonl" 2>/dev/null)"

# E3 (AC-1): the slow file ends only after the fast file's START line exists in
# the events dir (bounded wait), so START is written live, not at the end.
cat >"$fx/fast.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$fx/slow.sh" <<'EOF'
#!/usr/bin/env bash
deadline=$((SECONDS + 30))
while (( SECONDS < deadline )); do
  for f in "$PG_FX_EVENTS"/parallel-gate-*/fast.sh.jsonl; do
    if [[ -f $f ]] && grep -q '"event":"START"' "$f"; then
      echo seen >"$PG_FX_STATE/live-start"
      exit 0
    fi
  done
  sleep 0.1
done
echo timeout >"$PG_FX_STATE/live-start"
exit 1
EOF
reset_state
rc="$(PG_FX_EVENTS="$tmp/ev3" gate "$tmp/e3.out" --jobs 2 --log-dir "$tmp/logs-e3" --events-dir "$tmp/ev3" "$fx/slow.sh" "$fx/fast.sh")"
[[ $rc == 0 && "$(cat "$PG_FX_STATE/live-start" 2>/dev/null)" == seen ]] && pass "E3 live START visible before the slow file ends" \
  || fail "E3 rc=$rc live=$(cat "$PG_FX_STATE/live-start" 2>/dev/null): $(cat "$tmp/e3.out")"
ev_e3="$(run_dir "$tmp/ev3")"
[[ -n $ev_e3 && ! -d $tmp/logs-e3/events ]] && pass "E3 --events-dir honoured" || fail "E3 events dir"

# E4 (AC-3): TERM to the gate during a running fixture yields END status TERM
# (exit 143) in run.jsonl and RUN_END TERM, never PASS; the gate does not hang.
cat >"$fx/hold.sh" <<'EOF'
#!/usr/bin/env bash
deadline=$((SECONDS + 20))
while (( SECONDS < deadline )) && [[ ! -e $PG_FX_STATE/release ]]; do sleep 0.1; done
exit 0
EOF
reset_state
PG_FX_STATE="$PG_FX_STATE" bash "$gate_sh" --jobs 2 --log-dir "$tmp/logs-e4" --events-dir "$tmp/ev4" "$fx/hold.sh" >"$tmp/e4.out" 2>&1 </dev/null &
gate_pid=$!
started=false
for _ in $(seq 1 150); do
  for f in "$tmp/ev4"/parallel-gate-*/hold.sh.jsonl; do
    [[ -f $f ]] && grep -q '"event":"START"' "$f" && started=true
  done
  $started && break
  sleep 0.1
done
$started && pass "E4 hold started" || fail "E4 hold never started"
kill -TERM "$gate_pid" 2>/dev/null || true
rc=0
wait "$gate_pid" || rc=$?
touch "$PG_FX_STATE/release"
[[ $rc == 143 ]] && pass "E4 gate exit 143" || fail "E4 gate exit $rc: $(cat "$tmp/e4.out")"
ev_e4="$(run_dir "$tmp/ev4")"
grep -q "\"event\":\"END\",.*\"id\":\"$fx/hold.sh\".*\"exit\":143,\"status\":\"TERM\"" "${ev_e4:-/nonexistent}/run.jsonl" 2>/dev/null \
  && pass "E4 END status TERM" || fail "E4 END: $(cat "${ev_e4:-/nonexistent}/run.jsonl" 2>/dev/null)"
grep -q '"event":"RUN_END".*"exit":143,"status":"TERM"' "${ev_e4:-/nonexistent}/run.jsonl" 2>/dev/null \
  && pass "E4 RUN_END TERM" || fail "E4 RUN_END"
! grep -qh '"status":"PASS"' "${ev_e4:-/nonexistent}"/*.jsonl 2>/dev/null && ! grep -q '^PASS ' "$tmp/e4.out" \
  && pass "E4 never PASS" || fail "E4 PASS recorded"
grep -q '"status":"TERM"' "${ev_e4:-/nonexistent}/timing.json" 2>/dev/null && pass "E4 timing.json TERM" || fail "E4 timing.json"

if (( failures > 0 )); then
  echo "test-parallel-gate: $failures failure(s)" >&2
  exit 1
fi
echo "test-parallel-gate: all passed"
