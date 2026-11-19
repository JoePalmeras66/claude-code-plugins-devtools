#!/usr/bin/env bash
# Real-repository shadow evidence for the selective mode (issue #282):
#  - tests/timing/repo-shadow.sh select on the shipped critical matrix passes:
#    isolated/cross-domain/contracts changes stay selective with fewer than all
#    tests and keep every transitive consumer test, every conservative class
#    (shared, unmapped, security, runner, config, ci) widens to SELECTION=all,
#    the reference oracle finds no false negative;
#  - negatives: a dropped consumes edge in an inventory copy and an extra
#    mustSelect id in a matrix copy both fail;
#  - compare against synthetic parallel-gate logs: all PASS -> PASS (exit 0),
#    a FAIL in a not_selected test -> FAIL (exit 1), a missing test -> ESCALATE
#    (exit 7); not_selected is never a PASS outcome;
#  - the local full gate stays required (full-gate-policy.sh decide --mode local);
#  - the committed block of timing/selective-active.md equals a fresh report.
set -euo pipefail

plugin_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
repo_root="$(cd -- "$plugin_root/../.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 LC_ALL=C

tmp="$(fixture_tmpdir repo-shadow-test)"
trap 'rm -rf -- "${tmp:?}"' EXIT
tool="$plugin_root/tests/timing/repo-shadow.sh"
matrix="$plugin_root/tests/fixtures/selective-eval/repo-shadow-matrix.json"
inventory="$plugin_root/tests/inventory/test-inventory.json"
doc="$plugin_root/timing/selective-active.md"
failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures+1)); }
jqr() { jq -r "$@" | tr -d '\r'; }
run() { if out="$("$@" 2>&1)"; then rc=0; else rc=$?; fi; out="$(tr -d '\r' <<< "$out")"; }

# ------------------------------------------------------------ select, shipped matrix
run bash "$tool" select --out-dir "$tmp/full"
if [[ $rc == 0 ]] && grep -qx 'REPO_SHADOW_SELECT: PASS' <<< "$out"; then pass 'select on the shipped matrix passes'
else fail "select rc=$rc: $out"; fi
sel="$tmp/full/select.json"
if [[ -r $sel ]]; then
  total="$(jqr '.tests | length' "$inventory")"
  bad="$(jqr --argjson t "$total" '.scenarios[] | select(.class == "isolated" or .class == "cross-domain" or .class == "contracts")
    | select(.selection != "selective" or .selected >= $t or (.missing | length) > 0 or (.oracleMisses | length) > 0) | .id' "$sel")"
  n="$(jqr '[.scenarios[] | select(.class == "isolated")] | length' "$sel")"
  [[ -z $bad && $n -ge 2 ]] && pass "isolated/cross-domain/contracts: selective, fewer than $total, all transitive tests ($n isolated)" \
    || fail "selective scenarios: ${bad:-fewer than 2 isolated}"
  for class in shared unmapped security runner config ci; do
    got="$(jqr --arg c "$class" --argjson t "$total" '[.scenarios[] | select(.class == $c)]
      | if length > 0 and all(.selection == "all" and .selected == $t and (.diag | length) > 0) then "all" else "bad" end' "$sel")"
    [[ $got == all ]] && pass "fallback $class -> SELECTION=all" || fail "fallback $class: $(jq -c --arg c "$class" '.scenarios[] | select(.class == $c)' "$sel")"
  done
  # not_selected rows in every selection.md: evidence not_selected, never PASS
  if ! grep -hE '^\| [^ |]+ \| not_selected \|' "$tmp"/full/*/selection.md | grep 'PASS' >/dev/null \
     && grep -qhE '^\| [^ |]+ \| not_selected \| .* \| not_selected \|$' "$tmp"/full/*/selection.md; then
    pass 'selection.md: not_selected rows carry evidence not_selected, never PASS'
  else fail 'selection.md: a not_selected row carries PASS or no not_selected evidence'; fi
else fail 'select.json missing'; fi

# ------------------------------------------------------------ negatives
one="$(jqr '[.scenarios[] | select(.class == "isolated")][0].id' "$matrix")"
jq --arg i "$one" '.scenarios |= map(select(.id == $i))' "$matrix" > "$tmp/one.json"
# a consumer edge of the changed domain dropped from an inventory copy
changed="$(jqr --arg i "$one" '.scenarios[] | select(.id == $i) | .changed[0]' "$sel")"
consumer="$(jqr --arg d "$changed" '[.domains[] | select((.consumes // []) | index($d)) | .id] | sort | .[0]' "$inventory")"
jq --arg d "$changed" --arg c "$consumer" '.domains |= map(if .id == $c then .consumes -= [$d] else . end)' "$inventory" > "$tmp/mutated-inventory.json"
run bash "$tool" select --matrix "$tmp/one.json" --inventory "$tmp/mutated-inventory.json" --out-dir "$tmp/mutated"
[[ $rc == 1 ]] && grep -q "SCENARIO $one .* FAIL missing=" <<< "$out" && grep -qx 'REPO_SHADOW_SELECT: FAIL' <<< "$out" \
  && pass "dropped consumes edge $consumer->$changed fails ($one)" || fail "dropped edge rc=$rc: $out"
# an extra mustSelect id the selection cannot satisfy
jqr --arg i "$one" '.scenarios[] | select(.id == $i) | .expect.mustSelect[]' "$matrix" > "$tmp/must"
extra="$(jqr '.tests[].id' "$inventory" | grep -vxFf "$tmp/must" | sed -n 1p)"
jq --arg i "$one" --arg x "$extra" '.scenarios[0].expect.mustSelect += [$x] | .scenarios[0].expect.mustSelect |= sort' "$tmp/one.json" > "$tmp/extra.json"
run bash "$tool" select --matrix "$tmp/extra.json" --out-dir "$tmp/extra"
[[ $rc == 1 ]] && grep -q "SCENARIO $one .* FAIL missing=$extra" <<< "$out" && pass "extra mustSelect id $extra fails" || fail "extra mustSelect rc=$rc: $out"

# ------------------------------------------------------------ compare (synthetic gate logs)
# reduced out-dir: the isolated scenario of the full run only
mkdir -p "$tmp/cmp"; cp -R "$tmp/full/$one" "$tmp/cmp/$one"
jq --arg i "$one" '.scenarios |= map(select(.id == $i))' "$sel" > "$tmp/cmp/select.json"
gate_log() { # <file> <fail id|-> <missing id|->
  jqr '.tests[] | [.id, .command.args] | @tsv' "$inventory" | awk -F '\t' -v f="$2" -v m="$3" '
    $1 == m { next }
    $1 == f { printf "FAIL %s exit=1 log=/tmp/x.log\n", $2; next }
    { printf "PASS %s exit=0 %dms\n", $2, NR * 10 }
    END { print "parallel-gate: files=" NR " parallel=" NR " serial=0 failed=" (f == "-" ? 0 : 1) " jobs=4" }' > "$1"
}
not_selected="$(sed -n 's/^| \([^ |]*\) | not_selected | .*/\1/p' "$tmp/cmp/$one/selection.md" | tr -d '\r' | sed -n 1p)"
gate_log "$tmp/gate-pass.log" - -
run bash "$tool" compare --out-dir "$tmp/cmp" --gate-log "$tmp/gate-pass.log"
[[ $rc == 0 ]] && grep -qx 'SHADOW_AGGREGATE: PASS' <<< "$out" && grep -qx 'FALSE_NEGATIVES: 0' <<< "$out" \
  && pass 'compare: all-PASS gate log -> SHADOW_AGGREGATE: PASS' || fail "compare pass rc=$rc: $out"
if jq -e '.scenarios[0] | .all.count > .selectedTests.count and .selectedTests.count > 0 and .all.p95Ms >= .all.medianMs' "$tmp/cmp/compare.json" >/dev/null; then
  pass 'compare: duration sum/median/p95 recorded for all and selected tests'
else fail "compare.json: $(cat "$tmp/cmp/compare.json")"; fi
if ! grep -E '^\| [^ |]+ \| not_selected \| [^ |]+ \| PASS \|$' "$tmp/cmp/$one/shadow.md" >/dev/null \
   && grep -qE '^\| [^ |]+ \| not_selected \| PASS \| saved \|$' "$tmp/cmp/$one/shadow.md"; then
  pass 'shadow.md: not_selected outcome is saved, never PASS'
else fail 'shadow.md: not_selected outcome'; fi
gate_log "$tmp/gate-fail.log" "$not_selected" -
run bash "$tool" compare --out-dir "$tmp/cmp" --gate-log "$tmp/gate-fail.log"
[[ $rc == 1 ]] && grep -qx 'SHADOW_AGGREGATE: FAIL' <<< "$out" && grep -qx 'FALSE_NEGATIVES: 1' <<< "$out" \
  && pass "compare: FAIL in not_selected $not_selected -> FAIL (exit 1)" || fail "compare fail rc=$rc: $out"
gate_log "$tmp/gate-missing.log" - "$not_selected"
run bash "$tool" compare --out-dir "$tmp/cmp" --gate-log "$tmp/gate-missing.log"
[[ $rc == 7 ]] && grep -qx 'SHADOW_AGGREGATE: ESCALATE' <<< "$out" && pass 'compare: missing test -> ESCALATE (exit 7)' || fail "compare missing rc=$rc: $out"

# ------------------------------------------------------------ local full gate stays required
mode="$(jqr '.env.CLAUDE_ISSUE_SELECTIVE_MODE // empty' "$repo_root/.claude/settings.json")"
run env CLAUDE_ISSUE_SELECTIVE_MODE="$mode" bash "$plugin_root/scripts/full-gate-policy.sh" -C "$repo_root" decide --mode local \
  --selection "$tmp/full/$one/selection-raw.md"
grep -qx 'FULL_GATE_DECISION: local_required' <<< "$out" && pass "full-gate-policy decide --mode local (mode ${mode:-unset}) -> local_required" \
  || fail "full-gate-policy rc=$rc: $out"

# ------------------------------------------------------------ committed block reproducible
if [[ -r $sel ]]; then
  run bash "$tool" report --out-dir "$tmp/full" --format md; first="$out"
  run bash "$tool" report --out-dir "$tmp/full" --format md
  [[ $first == "$out" && -n $out ]] && pass 'report is identical twice' || fail 'report differs between runs'
  block="$(sed -n '/^<!-- repo-shadow:start -->$/,/^<!-- repo-shadow:end -->$/p' "$doc" | tr -d '\r' | sed '1d;$d')"
  [[ $block == "$first" ]] && pass 'timing/selective-active.md block equals a fresh repo-shadow report' \
    || { fail 'timing/selective-active.md block is stale; regenerate it with repo-shadow.sh report --format md'; diff <(printf '%s\n' "$block") <(printf '%s\n' "$first") >&2 || true; }
  grep -Fq 'CLAUDE_ISSUE_SELECTIVE_MODE' "$doc" && grep -Fq 'shadow' "$doc" && pass 'selective-active.md documents the rollback' \
    || fail 'selective-active.md: rollback missing'
fi

if ((failures)); then printf '%s failure(s)\n' "$failures" >&2; exit 1; fi
