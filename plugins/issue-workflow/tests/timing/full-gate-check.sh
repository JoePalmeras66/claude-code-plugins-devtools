#!/usr/bin/env bash
# Consistency check of timing/full-gate.md against the raw full-gate
# measurements (issue #191).
#
# Usage:
#   full-gate-check.sh [--data DIR] [--report FILE] [--manifest FILE]
#
# Reads DIR/run-1.json .. DIR/run-3.json, each one JSON line written by
# tests/timing/gate-timing.sh
#   {"platform":"<uname -s>","serial":{"ms":N,"exit":N},"parallel":{"ms":N,"exit":N}}
# and recomputes with jq, per gate (serial, parallel): runs, median, min and
# max of `ms` and the failed-run count (`exit` != 0). Median: the middle value
# of the sorted list; for an even count the mean of the two middle values,
# rounded down. Speedup = serial median / parallel median, rounded half up to
# two decimals. It then compares the report:
#   - the table rows `| serial | <runs> | <median> | <min> | <max> | <failed> |`
#     and `| parallel | ... |`,
#   - the lines `- serial gate: <n> runs` and `- parallel gate: <n> runs`,
#   - the line `Speedup: <x.xx>`,
#   - the fenced block under `## Raw data` (byte-identical to the run files,
#     in order),
#   - the `- <entry>` lines under `## Serial-only list` (identical to the
#     entry lines of the manifest),
# and requires 0 failed parallel runs.
#
# Defaults: --data is plugins/issue-workflow/timing/data/issue-191 of the main
# worktree (found through `git rev-parse --git-common-dir`, so the check works
# from an issue worktree; the raw data is never committed), --report is
# timing/full-gate.md and --manifest is tests/serial-only.txt of this plugin.
#
# Prints one `ok:` or `FAIL:` line per check and `full-gate-check: PASS` or
# `full-gate-check: FAIL`. Exit codes: 0 every check passed, 1 any mismatch,
# 64 usage error, missing jq, or a missing or malformed input file.
#
# This file lives outside the tests/test-*.sh glob on purpose: it is tooling,
# not a suite member, and is not run by CI.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

usage() {
  printf 'usage: %s [--data DIR] [--report FILE] [--manifest FILE]\n' "$(basename "$0")" >&2
  exit 64
}
die() { printf 'full-gate-check: %s\n' "$*" >&2; exit 64; }

data=""
report="$plugin_root/timing/full-gate.md"
manifest="$plugin_root/tests/serial-only.txt"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --data) [[ $# -ge 2 ]] || usage; data="$2"; shift 2 ;;
    --report) [[ $# -ge 2 ]] || usage; report="$2"; shift 2 ;;
    --manifest) [[ $# -ge 2 ]] || usage; manifest="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
done

command -v jq >/dev/null 2>&1 || die "jq is required"

if [[ -z $data ]]; then
  common="$(git -C "$plugin_root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
    || die "no --data given and no git repository found"
  data="$(dirname "$common")/plugins/issue-workflow/timing/data/issue-191"
fi
[[ -f $report ]] || die "report not found: $report"
[[ -f $manifest ]] || die "manifest not found: $manifest"

runs=()
for i in 1 2 3; do
  f="$data/run-$i.json"
  [[ -f $f ]] || die "run file not found: $f"
  [[ $(tr -d '\r' <"$f" | grep -c .) == 1 ]] || die "not one JSON line: $f"
  jq -e '(.serial.ms|type=="number") and (.serial.exit|type=="number")
         and (.parallel.ms|type=="number") and (.parallel.exit|type=="number")' \
    "$f" >/dev/null 2>&1 || die "malformed run file: $f"
  runs+=("$f")
done

failures=0
pass() { printf 'ok: %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*"; failures=$((failures + 1)); }

# stats <gate>: prints `<runs> <median> <min> <max> <failed>`.
stats() {
  jq -rs --arg g "$1" '
    [.[][$g]] as $r
    | ($r | map(.ms) | sort) as $v
    | ($v | length) as $n
    | (if $n % 2 == 1 then $v[($n - 1) / 2]
       else (($v[$n / 2 - 1] + $v[$n / 2]) / 2 | floor) end) as $median
    | "\($n) \($median) \($v[0]) \($v[$n - 1]) \($r | map(select(.exit != 0)) | length)"
  ' "${runs[@]}"
}

# report_row <gate>: the table row of the gate as `<runs> <median> <min> <max> <failed>`.
report_row() {
  tr -d '\r' <"$report" | grep -E "^\| $1 \|" | sed -n 1p \
    | awk -F'|' '{ out = ""; for (i = 3; i <= 7; i++) { gsub(/[[:space:]]/, "", $i); out = out (i > 3 ? " " : "") $i } print out }'
}

for gate in serial parallel; do
  want="$(stats "$gate")"
  got="$(report_row "$gate")"
  if [[ $got == "$want" ]]; then
    pass "$gate row: runs median min max failed = $want"
  else
    fail "$gate row: report '${got:-<missing>}', recomputed '$want'"
  fi
  n="${want%% *}"
  if tr -d '\r' <"$report" | grep -x -- "- $gate gate: $n runs" >/dev/null; then
    pass "$gate run count line: $n runs"
  else
    fail "$gate run count line '- $gate gate: $n runs' missing"
  fi
done

parallel_failed="$(stats parallel | awk '{ print $5 }')"
[[ $parallel_failed == 0 ]] && pass "parallel failed runs = 0" || fail "parallel failed runs = $parallel_failed"

# Speedup in hundredths, rounded half up, formatted with two decimals.
hundredths="$(jq -rs '
  def med: sort | length as $n
    | if $n % 2 == 1 then .[($n - 1) / 2] else ((.[$n / 2 - 1] + .[$n / 2]) / 2 | floor) end;
  ([.[].serial.ms] | med) as $s | ([.[].parallel.ms] | med) as $p
  | ($s * 100 / $p + 0.5 | floor)
' "${runs[@]}")"
speedup="$(printf '%d.%02d' $((hundredths / 100)) $((hundredths % 100)))"
if tr -d '\r' <"$report" | grep -x -- "Speedup: $speedup" >/dev/null; then
  pass "speedup: $speedup"
else
  fail "speedup: report '$(tr -d '\r' <"$report" | grep -m1 '^Speedup:' || echo '<missing>')', recomputed 'Speedup: $speedup'"
fi

# section <heading>: the lines of a `## <heading>` section up to the next `## `.
section() {
  tr -d '\r' <"$report" | awk -v h="## $1" 'done { next } $0 == h { on = 1; next } on && /^## / { done = 1; next } on { print }'
}

raw_report="$(section 'Raw data' | awk 'done { next } /^```/ { if (on) { done = 1; next } on = 1; next } on { print }')"
raw_files="$(for f in "${runs[@]}"; do tr -d '\r' <"$f"; done)"
if [[ -n $raw_report && $raw_report == "$raw_files" ]]; then
  pass "raw data block equals run-1..3.json"
else
  fail "raw data block differs from run-1..3.json"
fi

list_report="$(section 'Serial-only list' | grep -E '^- ' | sed 's/^- //' || true)"
list_manifest="$(tr -d '\r' <"$manifest" | grep -vE '^(#|[[:space:]]*$)' || true)"
if [[ -n $list_manifest && $list_report == "$list_manifest" ]]; then
  pass "serial-only list equals $(basename "$manifest")"
else
  fail "serial-only list differs from $(basename "$manifest")"
fi

if (( failures > 0 )); then
  echo "full-gate-check: FAIL"
  exit 1
fi
echo "full-gate-check: PASS"
