#!/usr/bin/env bash
# Consistency check of timing/core-gate.md against its quoted raw measurements
# (issue #388).
#
# Usage:
#   core-gate-check.sh [--report FILE] [--manifest FILE] [--data DIR]
#
# The raw lines are the fenced block under `## Raw data` of the report, one
# JSON line per run written by tests/timing/core-gate-timing.sh:
#   {"platform":"<uname -s>","head":"<sha>",
#    "core":{"ms":N,"exit":N,"nodes":N,"skipped":N},
#    "full":{"ms":N,"exit":N,"files":N,"failed":N}}
# The check requires at least 3 lines from one platform and one HEAD
# (comparable runs) and recomputes with jq, per variant (core, full): runs,
# median, nearest-rank p95, min and max of `ms` and the failed-run count
# (`exit` != 0). Median: the middle value of the sorted list; for an even
# count the mean of the two middle values, rounded down. p95: the value at
# rank ceil(0.95 * runs) of the sorted list. Saving = (full median - core
# median) / full median, in percent rounded half up to one decimal; the
# target is a saving of at least 50 %. It then compares the report:
#   - the table rows `| core | <runs> | <median> | <p95> | <min> | <max> | <failed> |`
#     and `| full | ... |`,
#   - the lines `- core gate: <n> runs`, `- full gate: <n> runs` and
#     `- HEAD: `<sha>``,
#   - the lines `- core nodes per run: <n>` (equal to every run and to the
#     node count of the manifest) and `- full gate files per run: <n>`,
#   - the lines `Saving: <x.x> %` and `Target 50 %: met|missed`,
#   - the `## Rollback` section: `FULL_GATE_DECISION: policy` and
#     `REASON: core_inactive`,
#   - a `#422` reference (productive activation waits for it),
# and requires every run to have succeeded (0 failed runs per variant,
# 0 skipped core nodes, 0 failed full-gate files). With --data DIR the raw
# block must also equal DIR/run-1.json .. run-<n>.json byte for byte; the raw
# files are local measurement inputs and are never committed.
#
# Defaults: --report is timing/core-gate.md and --manifest is
# tests/inventory/core-gate.json of this plugin.
#
# Prints one `ok:` or `FAIL:` line per check and `core-gate-check: PASS` or
# `core-gate-check: FAIL`. Exit codes: 0 every check passed, 1 any mismatch,
# 64 usage error, missing jq, or a missing or malformed input.
#
# This file lives outside the tests/test-*.sh glob on purpose: it is tooling,
# not a suite member, and is not run by CI.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

usage() {
  printf 'usage: %s [--report FILE] [--manifest FILE] [--data DIR]\n' "$(basename "$0")" >&2
  exit 64
}
die() { printf 'core-gate-check: %s\n' "$*" >&2; exit 64; }

report="$plugin_root/timing/core-gate.md"
manifest="$plugin_root/tests/inventory/core-gate.json"
data=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --report) [[ $# -ge 2 ]] || usage; report="$2"; shift 2 ;;
    --manifest) [[ $# -ge 2 ]] || usage; manifest="$2"; shift 2 ;;
    --data) [[ $# -ge 2 ]] || usage; data="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
done

command -v jq >/dev/null 2>&1 || die "jq is required"
[[ -f $report ]] || die "report not found: $report"
[[ -f $manifest ]] || die "manifest not found: $manifest"

# section <heading>: the lines of a `## <heading>` section up to the next `## `.
section() {
  tr -d '\r' <"$report" | awk -v h="## $1" 'done { next } $0 == h { on = 1; next } on && /^## / { done = 1; next } on { print }'
}

raw="$(section 'Raw data' | awk 'done { next } /^```/ { if (on) { done = 1; next } on = 1; next } on { print }')"
[[ -n $raw ]] || die "no fenced block under '## Raw data' in $report"
n_lines="$(grep -c . <<<"$raw")"
(( n_lines >= 3 )) || die "fewer than 3 raw lines in $report"
while IFS= read -r line; do
  jq -e '(.platform|type=="string") and (.head|type=="string")
         and ([.core.ms,.core.exit,.core.nodes,.core.skipped,
               .full.ms,.full.exit,.full.files,.full.failed] | all(type=="number"))' \
    <<<"$line" >/dev/null 2>&1 || die "malformed raw line: $line"
done <<<"$raw"

failures=0
pass() { printf 'ok: %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*"; failures=$((failures + 1)); }
has_line() { tr -d '\r' <"$report" | grep -xF -- "$1" >/dev/null; }

# stats <variant>: prints `<runs> <median> <p95> <min> <max> <failed>`.
stats() {
  jq -rs --arg v "$1" '
    [.[][$v]] as $r
    | ($r | map(.ms) | sort) as $s
    | ($s | length) as $n
    | (if $n % 2 == 1 then $s[($n - 1) / 2]
       else (($s[$n / 2 - 1] + $s[$n / 2]) / 2 | floor) end) as $median
    | ((($n * 95 + 99) / 100 | floor) - 1) as $rank
    | "\($n) \($median) \($s[$rank]) \($s[0]) \($s[$n - 1]) \($r | map(select(.exit != 0)) | length)"
  ' <<<"$raw"
}

# report_row <variant>: the table row as `<runs> <median> <p95> <min> <max> <failed>`.
report_row() {
  tr -d '\r' <"$report" | grep -E "^\| $1 \|" | sed -n 1p \
    | awk -F'|' '{ out = ""; for (i = 3; i <= 8; i++) { gsub(/[[:space:]]/, "", $i); out = out (i > 3 ? " " : "") $i } print out }'
}

# Comparable runs: one platform, one HEAD.
platforms="$(jq -rs 'map(.platform) | unique | length' <<<"$raw")"
heads="$(jq -rs 'map(.head) | unique | length' <<<"$raw")"
head="$(jq -rs -r '.[0].head' <<<"$raw")"
[[ $platforms == 1 ]] && pass "one platform" || fail "raw lines span $platforms platforms"
[[ $heads == 1 ]] && pass "one HEAD: $head" || fail "raw lines span $heads HEADs"
if has_line "- HEAD: \`$head\`"; then pass "HEAD line: $head"; else fail "HEAD line '- HEAD: \`$head\`' missing"; fi

for variant in core full; do
  want="$(stats "$variant")"
  got="$(report_row "$variant")"
  if [[ $got == "$want" ]]; then
    pass "$variant row: runs median p95 min max failed = $want"
  else
    fail "$variant row: report '${got:-<missing>}', recomputed '$want'"
  fi
  n="${want%% *}"
  if has_line "- $variant gate: $n runs"; then
    pass "$variant run count line: $n runs"
  else
    fail "$variant run count line '- $variant gate: $n runs' missing"
  fi
  failed="${want##* }"
  [[ $failed == 0 ]] && pass "$variant failed runs = 0" || fail "$variant failed runs = $failed"
done

skipped="$(jq -rs 'map(.core.skipped) | add' <<<"$raw")"
[[ $skipped == 0 ]] && pass "skipped core nodes = 0" || fail "skipped core nodes = $skipped"
full_failed="$(jq -rs 'map(.full.failed) | add' <<<"$raw")"
[[ $full_failed == 0 ]] && pass "failed full-gate files = 0" || fail "failed full-gate files = $full_failed"

manifest_nodes="$(jq -r '[.profiles[].nodes[]] | length' "$manifest" | tr -d '\r')"
node_counts="$(jq -rs 'map(.core.nodes) | unique | map(tostring) | join(",")' <<<"$raw")"
if [[ $node_counts == "$manifest_nodes" ]] && has_line "- core nodes per run: $manifest_nodes"; then
  pass "core nodes per run: $manifest_nodes (manifest)"
else
  fail "core nodes per run: raw '$node_counts', manifest '$manifest_nodes', report line '- core nodes per run: $manifest_nodes' required"
fi
file_counts="$(jq -rs 'map(.full.files) | unique | map(tostring) | join(",")' <<<"$raw")"
if [[ $file_counts =~ ^[1-9][0-9]*$ ]] && has_line "- full gate files per run: $file_counts"; then
  pass "full gate files per run: $file_counts"
else
  fail "full gate files per run: raw '$file_counts', report line '- full gate files per run: <n>' required"
fi

# Saving in tenths of a percent, rounded half up.
tenths="$(jq -rs '
  def med: sort | length as $n
    | if $n % 2 == 1 then .[($n - 1) / 2] else ((.[$n / 2 - 1] + .[$n / 2]) / 2 | floor) end;
  ([.[].core.ms] | med) as $c | ([.[].full.ms] | med) as $f
  | (($f - $c) * 1000 / $f + 0.5 | floor)
' <<<"$raw")"
if (( tenths < 0 )); then
  saving="-$(( -tenths / 10 )).$(( -tenths % 10 ))"
else
  saving="$(( tenths / 10 )).$(( tenths % 10 ))"
fi
if has_line "Saving: $saving %"; then
  pass "saving: $saving %"
else
  fail "saving: report '$(tr -d '\r' <"$report" | grep -m1 '^Saving:' || echo '<missing>')', recomputed 'Saving: $saving %'"
fi
target=missed; (( tenths >= 500 )) && target=met
if has_line "Target 50 %: $target"; then pass "target 50 %: $target"; else fail "line 'Target 50 %: $target' missing"; fi

rollback="$(section 'Rollback')"
if grep -qx 'FULL_GATE_DECISION: policy' <<<"$rollback" && grep -qx 'REASON: core_inactive' <<<"$rollback"; then
  pass "rollback: FULL_GATE_DECISION: policy, REASON: core_inactive"
else
  fail "rollback section lacks 'FULL_GATE_DECISION: policy' and 'REASON: core_inactive'"
fi

if tr -d '\r' <"$report" | grep '#422' >/dev/null; then pass "activation waits for #422"; else fail "no #422 reference"; fi

if [[ -n $data ]]; then
  raw_files=""
  for ((i = 1; i <= n_lines; i++)); do
    f="$data/run-$i.json"
    [[ -f $f ]] || die "run file not found: $f"
    raw_files+="$(tr -d '\r' <"$f")"$'\n'
  done
  if [[ "$raw"$'\n' == "$raw_files" ]]; then
    pass "raw data block equals run-1..$n_lines.json"
  else
    fail "raw data block differs from run-1..$n_lines.json"
  fi
fi

if (( failures > 0 )); then
  echo "core-gate-check: FAIL"
  exit 1
fi
echo "core-gate-check: PASS"
