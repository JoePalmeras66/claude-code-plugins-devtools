#!/usr/bin/env bash
# Tests of tests/timing/gate-timing.sh (issue #117): the serial-vs-parallel
# gate timer. Only fake gate commands (`true`, `sleep 0`, `exit 3`) are timed;
# the real verification gate never runs. Every case runs in a temporary
# directory outside any git repository, so no .claude/settings.json fallback
# applies. It also covers tests/timing/full-gate-check.sh (issue #191) on
# fixture run files and a fixture report, and tests/timing/parallel-gate-sweep.sh
# plus parallel-gate-sweep-check.sh (issue #338) on one bounded synthetic sweep
# with temp-dir report and data. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-gate-timing.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
timer="$plugin_root/tests/timing/gate-timing.sh"
[[ -x "$timer" ]] || { echo "$timer must exist and be executable" >&2; exit 1; }

tmp="$(fixture_tmpdir claude-gate-timing-test)"
trap 'rm -rf "$tmp" || true' EXIT
mkdir -p "$tmp/work" "$tmp/tmp"
export TMPDIR="$tmp/tmp"
# Keep git from finding a repository above the fixture directory.
export GIT_CEILING_DIRECTORIES="$tmp"

failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
pass() { echo "ok: $*"; }

# run_timer <args...> : sets out, rc.
run_timer() {
  rc=0
  out="$(cd "$tmp/work" && bash "$timer" "$@" 2>"$tmp/stderr")" || rc=$?
  out="${out//$'\r'/}"
}

json_re='^\{"platform":"[^"]+","serial":\{"ms":([0-9]+),"exit":([0-9]+)\},"parallel":\{"ms":([0-9]+),"exit":([0-9]+)\}\}$'

# expect <case> <rc> <serial exit> <parallel exit>
expect() {
  local name="$1" want_rc="$2" want_s="$3" want_p="$4"
  if [[ "$rc" -ne "$want_rc" ]]; then
    fail "$name: exit $rc, want $want_rc"
    return 0
  fi
  if [[ ! "$out" =~ $json_re ]]; then
    fail "$name: output is not one JSON line of the expected shape: $out"
    return 0
  fi
  if [[ "${BASH_REMATCH[2]}" != "$want_s" || "${BASH_REMATCH[4]}" != "$want_p" ]]; then
    fail "$name: exits serial=${BASH_REMATCH[2]} parallel=${BASH_REMATCH[4]}, want $want_s/$want_p"
    return 0
  fi
  pass "$name"
}

# 1. Both gates pass -> exit 0.
run_timer --serial-cmd true --parallel-cmd 'sleep 0'
expect "both pass" 0 0 0

# 2. Parallel gate fails -> exit 1, its exit code recorded.
run_timer --serial-cmd true --parallel-cmd 'exit 3'
expect "parallel fails" 1 0 3

# 3. Serial gate fails -> exit 1, the parallel gate still runs.
run_timer --serial-cmd 'exit 3' --parallel-cmd true
expect "serial fails" 1 3 0

# 4. Each gate gets its own TMPDIR inside the timer's private directory.
run_timer --serial-cmd 'case "$TMPDIR" in */gate-timing.*/tmp-serial) ;; *) exit 5 ;; esac' \
  --parallel-cmd 'case "$TMPDIR" in */gate-timing.*/tmp-parallel) ;; *) exit 5 ;; esac'
expect "own TMPDIR per gate" 0 0 0

# 5. Gate output goes to the log, not to stdout.
run_timer --serial-cmd 'echo noisy-serial' --parallel-cmd 'echo noisy-parallel >&2'
expect "output only in logs" 0 0 0
if [[ "$out" == *noisy* ]] || grep -q noisy "$tmp/stderr"; then
  fail "gate output leaked to the timer's stdout or stderr"
fi

# 6. A missing parallel command exits 64.
run_timer --serial-cmd true
if [[ "$rc" -eq 64 && -z "$out" ]]; then pass "missing parallel command"; else fail "missing parallel command: exit $rc, out '$out'"; fi

# 7. A missing serial command exits 64.
run_timer --parallel-cmd true
if [[ "$rc" -eq 64 ]]; then pass "missing serial command"; else fail "missing serial command: exit $rc"; fi

# 8. Usage errors exit 64.
run_timer --bogus
if [[ "$rc" -eq 64 ]]; then pass "unknown option"; else fail "unknown option: exit $rc"; fi
run_timer --serial-cmd
if [[ "$rc" -eq 64 ]]; then pass "option without value"; else fail "option without value: exit $rc"; fi

# 9. --json writes the same line to the file.
run_timer --serial-cmd true --parallel-cmd 'sleep 0' --json "$tmp/out.json"
expect "--json stdout" 0 0 0
if [[ -f "$tmp/out.json" ]] && [[ "$(tr -d '\r' <"$tmp/out.json")" == "$out" ]]; then
  pass "--json writes the file"
else
  fail "--json did not write the JSON line to the file"
fi

# 10. Commands default to the configured settings keys.
rc=0
out="$(cd "$tmp/work" && CLAUDE_ISSUE_VERIFY_CMD=true CLAUDE_ISSUE_VERIFY_PARALLEL_CMD='exit 3' bash "$timer" 2>"$tmp/stderr")" || rc=$?
out="${out//$'\r'/}"
expect "defaults from settings keys" 1 0 3

# 11. Defaults come from .claude/settings.json through load_settings_env.
repo="$tmp/repo"
mkdir -p "$repo/.claude"
git -C "$repo" init -q
cat >"$repo/.claude/settings.json" <<'JSON'
{
  "env": {
    "CLAUDE_ISSUE_VERIFY_CMD": "sleep 0",
    "CLAUDE_ISSUE_VERIFY_PARALLEL_CMD": "exit 3"
  }
}
JSON
rc=0
out="$(cd "$repo" && bash "$timer" 2>"$tmp/stderr")" || rc=$?
out="${out//$'\r'/}"
expect "defaults from settings.json" 1 0 3

# 12-18. tests/timing/full-gate-check.sh (issue #191) on fixture data: every
# case passes explicit --data/--report/--manifest inside $tmp.
checker="$plugin_root/tests/timing/full-gate-check.sh"
[[ -x "$checker" ]] || fail "$checker must exist and be executable"
fg="$tmp/fg"
mkdir -p "$fg/data"
printf '%s\n' '{"platform":"FX","serial":{"ms":300,"exit":0},"parallel":{"ms":100,"exit":0}}' >"$fg/data/run-1.json"
printf '%s\n' '{"platform":"FX","serial":{"ms":500,"exit":0},"parallel":{"ms":90,"exit":0}}' >"$fg/data/run-2.json"
printf '%s\n' '{"platform":"FX","serial":{"ms":400,"exit":0},"parallel":{"ms":150,"exit":0}}' >"$fg/data/run-3.json"
printf '%s\n' '# comment' '' 'test-a.sh: reason a' 'test-b.sh: reason b' >"$fg/manifest.txt"
# Medians 400 / 100 -> speedup 4.00.
cat >"$fg/report.md" <<'EOF'
# Fixture report

- serial gate: 3 runs
- parallel gate: 3 runs

| gate | runs | median ms | min ms | max ms | failed runs |
|---|---:|---:|---:|---:|---:|
| serial | 3 | 400 | 300 | 500 | 0 |
| parallel | 3 | 100 | 90 | 150 | 0 |

Speedup: 4.00

## Raw data

```
{"platform":"FX","serial":{"ms":300,"exit":0},"parallel":{"ms":100,"exit":0}}
{"platform":"FX","serial":{"ms":500,"exit":0},"parallel":{"ms":90,"exit":0}}
{"platform":"FX","serial":{"ms":400,"exit":0},"parallel":{"ms":150,"exit":0}}
```

## Serial-only list

- test-a.sh: reason a
- test-b.sh: reason b
EOF

# run_check [report] [data dir] [extra args...] : sets out, rc.
run_check() {
  local report="${1:-$fg/report.md}" data="${2:-$fg/data}"
  shift 2 || shift $#
  rc=0
  out="$(bash "$checker" --data "$data" --report "$report" --manifest "$fg/manifest.txt" "$@" 2>&1)" || rc=$?
  out="${out//$'\r'/}"
}
# variant <name> <sed expression> : a copy of the fixture report.
variant() { sed "$2" "$fg/report.md" >"$fg/$1.md"; }

run_check
if [[ $rc -eq 0 && "$out" == *"full-gate-check: PASS"* ]]; then pass "full-gate-check: matching report"; else fail "full-gate-check: matching report: exit $rc: $out"; fi

variant median 's/^| serial | 3 | 400 |/| serial | 3 | 401 |/'
run_check "$fg/median.md"
if [[ $rc -eq 1 && "$out" == *"FAIL: serial row"* && "$out" == *"full-gate-check: FAIL"* ]]; then pass "full-gate-check: changed median"; else fail "full-gate-check: changed median: exit $rc: $out"; fi

variant speedup 's/^Speedup: 4.00$/Speedup: 4.01/'
run_check "$fg/speedup.md"
if [[ $rc -eq 1 && "$out" == *"FAIL: speedup"* ]]; then pass "full-gate-check: changed speedup"; else fail "full-gate-check: changed speedup: exit $rc: $out"; fi

variant list 's/^- test-b.sh: reason b$/- test-c.sh: reason c/'
run_check "$fg/list.md"
if [[ $rc -eq 1 && "$out" == *"FAIL: serial-only list"* ]]; then pass "full-gate-check: serial-only list differs"; else fail "full-gate-check: serial-only list differs: exit $rc: $out"; fi

variant raw 's/"ms":90,/"ms":91,/'
run_check "$fg/raw.md"
if [[ $rc -eq 1 && "$out" == *"FAIL: raw data"* ]]; then pass "full-gate-check: raw data differs"; else fail "full-gate-check: raw data differs: exit $rc: $out"; fi

mkdir -p "$fg/flaky"
cp "$fg/data/run-1.json" "$fg/data/run-2.json" "$fg/flaky/"
printf '%s\n' '{"platform":"FX","serial":{"ms":400,"exit":0},"parallel":{"ms":150,"exit":1}}' >"$fg/flaky/run-3.json"
run_check "$fg/report.md" "$fg/flaky"
if [[ $rc -eq 1 && "$out" == *"FAIL: parallel failed runs = 1"* ]]; then pass "full-gate-check: failed parallel run"; else fail "full-gate-check: failed parallel run: exit $rc: $out"; fi

mkdir -p "$fg/short"
cp "$fg/data/run-1.json" "$fg/data/run-2.json" "$fg/short/"
run_check "$fg/report.md" "$fg/short"
if [[ $rc -eq 64 ]]; then pass "full-gate-check: missing run-3.json"; else fail "full-gate-check: missing run-3.json: exit $rc: $out"; fi

mkdir -p "$fg/bad"
cp "$fg/data/run-1.json" "$fg/data/run-2.json" "$fg/bad/"
printf '%s\n' '{"platform":"FX","serial":{"ms":"x","exit":0},"parallel":{"ms":1,"exit":0}}' >"$fg/bad/run-3.json"
run_check "$fg/report.md" "$fg/bad"
if [[ $rc -eq 64 ]]; then pass "full-gate-check: malformed run file"; else fail "full-gate-check: malformed run file: exit $rc: $out"; fi

run_check "$fg/report.md" "$fg/data" --bogus
if [[ $rc -eq 64 ]]; then pass "full-gate-check: unknown option"; else fail "full-gate-check: unknown option: exit $rc"; fi

# 19-25. tests/timing/parallel-gate-sweep.sh and parallel-gate-sweep-check.sh
# (issue #338): one bounded synthetic sweep (unit 200 ms, jobs 2, 3 runs per
# order) whose report and data stay in $tmp; the committed timing files are
# never read here.
sweep="$plugin_root/tests/timing/parallel-gate-sweep.sh"
sweep_check="$plugin_root/tests/timing/parallel-gate-sweep-check.sh"
[[ -x "$sweep" ]] || fail "$sweep must exist and be executable"
[[ -x "$sweep_check" ]] || fail "$sweep_check must exist and be executable"
sw="$tmp/sweep"
mkdir -p "$sw"
rc=0
bash "$sweep" --synthetic --unit-ms 200 --runs 3 --jobs-list 2 --orders legacy,lpt \
  --json "$sw/data.json" >"$sw/report.md" 2>"$sw/stderr" || rc=$?
if [[ $rc -eq 0 && -s "$sw/data.json" && -s "$sw/report.md" ]]; then
  pass "sweep: synthetic run exits 0 and writes report and data"
else
  fail "sweep: synthetic run exit $rc: $(tail -n 5 "$sw/stderr" | tr -d '\r')"
fi
if [[ -s "$sw/data.json" ]] && tr -d '\r' <"$sw/data.json" | jq -e '
    .schema == "iw.gate-sweep" and .version == 1 and (.platform | type) == "string"
    and (.cpus | type) == "number" and (.head | type) == "string"
    and (.inputs | length) == 7
    and (.runs | length) == 6
    and all(.runs[]; .exit == 0 and .jobs == 2 and .jobs_effective <= .jobs_cap)
    and all(.runs[]; . as $r | all(["total_wall_ms", "parallel_span_ms", "serial_ms", "queue_wait_sum_ms",
              "queue_wait_max_ms", "active_sum_ms", "peak_concurrency", "utilisation_pct", "cpu_ms"][];
              ($r[.] | type) == "number"))
    and ([.runs[] | select(.order == "lpt")] | length == 3 and all(.[]; .reason == "ok" and .gate_order == "lpt"))
    and ([.runs[] | select(.order == "legacy")] | length == 3 and all(.[]; .reason == "flag_off" and .gate_order == "legacy"))
    and ([.variants[] | "\(.order)/\(.jobs)"] == ["legacy/2", "lpt/2"])
    and all(.variants[]; .runs == 3 and .failed == 0 and (.wall_median_ms | type) == "number"
      and (.wall_p95_ms | type) == "number" and (.queue_median_ms | type) == "number"
      and (.cpu_median_ms | type) == "number" and .peak_concurrency <= 2)' >/dev/null; then
  pass "sweep: 6 runs, both variants, all exits 0, fields present, lpt reason=ok, legacy reason=flag_off"
else
  fail "sweep: JSON data does not have the expected shape"
fi
if grep -q '^| legacy | 2 |' "$sw/report.md" && grep -q '^| lpt | 2 |' "$sw/report.md"; then
  pass "sweep: report table names both variants"
else
  fail "sweep: report table lacks a variant row"
fi

rc=0
bash "$sweep" --synthetic --unit-ms 200 --runs 2 --jobs-list 2 >/dev/null 2>&1 || rc=$?
if [[ $rc -eq 64 ]]; then pass "sweep: --runs 2 exits 64"; else fail "sweep: --runs 2: exit $rc, want 64"; fi

# run_sweep_check <report> <data> : sets out, rc.
run_sweep_check() {
  rc=0
  out="$(bash "$sweep_check" "$1" "$2" 2>&1)" || rc=$?
  out="${out//$'\r'/}"
}
run_sweep_check "$sw/report.md" "$sw/data.json"
if [[ $rc -eq 0 && "$out" == "parallel-gate-sweep-check: PASS" ]]; then pass "sweep-check: generated report"; else fail "sweep-check: generated report: exit $rc: $out"; fi

# Tamper with the legacy wall median (8th column) in the report.
awk -F' \\| ' 'BEGIN { OFS = " | " } /^\| legacy \| 2 \|/ { $8 = $8 + 1 } { print }' "$sw/report.md" >"$sw/tampered.md"
if cmp -s "$sw/report.md" "$sw/tampered.md"; then fail "sweep-check: tampered fixture is unchanged"; fi
run_sweep_check "$sw/tampered.md" "$sw/data.json"
if [[ $rc -eq 1 && "$out" == *"parallel-gate-sweep-check: FAIL report row legacy/2 differs"* ]]; then pass "sweep-check: tampered number"; else fail "sweep-check: tampered number: exit $rc: $out"; fi

# A variant with only 2 runs.
tr -d '\r' <"$sw/data.json" | jq -c '.runs |= map(select(.order != "lpt" or .run != 3))' | tr -d '\r' >"$sw/two-runs.json"
run_sweep_check "$sw/report.md" "$sw/two-runs.json"
if [[ $rc -eq 1 && "$out" == *"FAIL variant lpt/2 has 2 runs (< 3)"* ]]; then pass "sweep-check: 2-run variant"; else fail "sweep-check: 2-run variant: exit $rc: $out"; fi

if [[ "$failures" -gt 0 ]]; then
  echo "$failures failure(s)" >&2
  exit 1
fi
echo "all gate-timing tests passed"
