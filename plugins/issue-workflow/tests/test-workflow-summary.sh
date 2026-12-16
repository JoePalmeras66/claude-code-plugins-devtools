#!/usr/bin/env bash
# Tests of scripts/workflow-summary.sh (the schema-2 audit summary of one
# issue-workflow run) and of the audit fields that scripts/atomic-pr.sh adds
# to its prepare/merge output. A throw-away git repository with a bare origin
# and a fake `gh` (written into the temp dir, first on the PATH) replace
# GitHub; no network. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-workflow-summary.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
summary_sh="$plugin_root/scripts/workflow-summary.sh"
verify_sh="$plugin_root/scripts/verify-recovery.sh"
atomic_sh="$plugin_root/scripts/atomic-pr.sh"
taxonomy="$plugin_root/failure-taxonomy.json"
[[ -x "$summary_sh" ]] || { echo "$summary_sh must exist and be executable" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "test-workflow-summary.sh: jq is required" >&2; exit 1; }

tmp="$(fixture_tmpdir claude-workflow-summary-test)"
repo="$tmp/repo"
cleanup() { rm -rf "$tmp" || true; }
trap cleanup EXIT
mkdir -p "$repo"
git -C "$repo" init -q

fail() { echo "test-workflow-summary.sh: $*" >&2; exit 1; }

run() {
  set +e
  out="$(cd "$repo" && bash "$summary_sh" "$@" 2>"$tmp/err")"
  rc=$?
  set -e
  out="${out//$'\r'/}"
}

# expect <rc> <args...>: run and require the exit code.
expect() {
  local want="$1"
  shift
  run "$@"
  if [[ $rc -ne $want ]]; then
    local f="$(file_of "${2:-0}")"
    fail "'$*' must exit $want, got $rc (out: $out; err: $(cat "$tmp/err"); summary: $(if [[ -f "$f" ]]; then jq -c . "$f" | tr -d '\r'; else printf 'absent'; fi))"
  fi
}

file_of() { printf '%s/.claude/worktrees/workflow/issue-%s/workflow-summary.json' "$repo" "$1"; }

digest() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum <"$1" | cut -d' ' -f1
  else cat "$1"
  fi
}

# same_bytes <file> <copy>: byte-identical (sha256sum, cmp as fallback).
same_bytes() {
  if command -v sha256sum >/dev/null 2>&1; then
    [[ "$(sha256sum <"$1" | cut -d' ' -f1)" == "$(sha256sum <"$2" | cut -d' ' -f1)" ]]
  else
    cmp -s "$1" "$2"
  fi
}

field() { jq -c ".$2" "$(file_of "$1")" | tr -d '\r'; }

keys='["schema","issue","mode","status","stopReason","failureClass","finalOutcome","recoveryCount","acceptanceUnfulfillable","planApproval","route","worktree","replans","mergeRepairs","routeReasons","inventory","verification","evidenceReused","evidenceReverified","commit","commitCreated","pr","prUrl","gateResult","fullGate","fullGateHead","fullGateSource","coreGate","diagnosticFullGate","mergeStrategy","mergedAt","closeResult"]'

assert_keys() {
  local got
  got="$(jq -c 'keys_unsorted' "$(file_of "$1")" | tr -d '\r')"
  [[ "$got" == "$keys" ]] || fail "issue $1: keys must be $keys in order, got $got"
}

assert_clean() {
  local f
  f="$(file_of "$1")"
  if grep -Eiq 'ghp_|gho_|github_pat_|token|password|diff --git|^@@' "$f"; then fail "issue $1: summary contains secret-like or diff text"; fi
  assert_keys "$1"
}

sha_a=0123456789abcdef0123456789abcdef01234567
url_a=https://github.com/acme/widgets/pull/12

# ---------------------------------------------------------------- contract

# Usage.
for bad in "" "start" "start 0 AUTO" "start x AUTO" "bogus 5" "start 5" "start 5 AUTO extra" "set 5" "stop 5" "complete" "show 5 extra"; do
  run $bad
  [[ $rc -eq 64 ]] || fail "'$bad' must exit 64, got $rc"
done

# No summary yet.
expect 3 show 5
[[ "$out" == '{"error":"no_summary"}' ]] || fail "show without summary: $out"
expect 3 set 5 verification=PASS
[[ "$out" == '{"error":"no_summary"}' ]] || fail "set without summary: $out"
expect 3 stop 5 gate_failed
expect 3 complete 5
[[ ! -e "$(file_of 5)" ]] || fail "failed commands must not create a summary"

# Invalid mode is rejected without a file.
expect 3 start 5 approve
[[ ! -e "$(file_of 5)" ]] || fail "invalid mode must not create a summary"

# start writes exactly the schema keys in order, all null but the header.
expect 0 start 5 APPROVE
assert_keys 5
[[ "$(jq -c . "$(file_of 5)" | tr -d '\r')" == '{"schema":2,"issue":5,"mode":"APPROVE","status":"running","stopReason":null,"failureClass":null,"finalOutcome":null,"recoveryCount":0,"acceptanceUnfulfillable":null,"planApproval":null,"route":null,"worktree":null,"replans":null,"mergeRepairs":null,"routeReasons":null,"inventory":null,"verification":null,"evidenceReused":null,"evidenceReverified":null,"commit":null,"commitCreated":null,"pr":null,"prUrl":null,"gateResult":null,"fullGate":null,"fullGateHead":null,"fullGateSource":null,"coreGate":null,"diagnosticFullGate":null,"mergeStrategy":null,"mergedAt":null,"closeResult":null}' ]] \
  || fail "fresh summary wrong: $(cat "$(file_of 5)")"
[[ "$out" == "$(jq -c . "$(file_of 5)" | tr -d '\r')" ]] || fail "start must print the summary as one compact line"
[[ "$(tail -c 1 "$(file_of 5)" | od -An -c | tr -d ' ')" == '\n' ]] || fail "summary must end with a newline"
grep -q $'\r' "$(file_of 5)" && fail "summary must use LF line endings"

# Every enum value and pattern is accepted.
for v in manual auto-approved; do expect 0 set 5 planApproval=$v; done
for v in SINGLE_FAST_PATH WORK_PACKAGE_PLANNER; do
  expect 0 set 5 route=$v
  [[ "$(field 5 route)" == "\"$v\"" ]] || fail "route $v must be stored as a string"
done
for v in main auto; do
  expect 0 set 5 worktree=$v
  [[ "$(field 5 worktree)" == "\"$v\"" ]] || fail "worktree $v must be stored as a string"
done
for v in 0 9; do
  expect 0 set 5 replans=$v mergeRepairs=$v
  [[ "$(field 5 replans)" == "$v" && "$(field 5 mergeRepairs)" == "$v" ]] || fail "replans and mergeRepairs $v must be stored as JSON ints"
done
all_codes=FILES_WITHIN_LIMIT,COMPONENTS_WITHIN_LIMIT,NO_RISK_PATH,STEP_GROUPS_WITHIN_LIMIT,FILES_OVER_LIMIT,MULTI_COMPONENT,RISK_PATH_CI,RISK_PATH_MIGRATION,RISK_PATH_SECURITY,RISK_PATH_DEPENDENCY,SHARED_CONTRACT_CHANGE,RISK_PATH_WORKFLOW,INDEPENDENT_STEPS,UNKNOWN_SIGNAL
for v in UNKNOWN_SIGNAL "RISK_PATH_WORKFLOW,FILES_OVER_LIMIT,MULTI_COMPONENT" "$all_codes"; do
  expect 0 set 5 "routeReasons=$v"
  [[ "$(field 5 routeReasons)" == "$(jq -cn --arg v "$v" '$v | split(",")' | tr -d '\r')" ]] \
    || fail "routeReasons $v must be stored as an array in the given order, got $(field 5 routeReasons)"
done
expect 0 set 5 route=SINGLE_FAST_PATH worktree=main replans=2 mergeRepairs=3 routeReasons=FILES_WITHIN_LIMIT,COMPONENTS_WITHIN_LIMIT,NO_RISK_PATH,STEP_GROUPS_WITHIN_LIMIT
[[ "$(jq -c '[.planApproval,.route,.worktree,.replans,.mergeRepairs,.routeReasons]' "$(file_of 5)" | tr -d '\r')" == '["auto-approved","SINGLE_FAST_PATH","main",2,3,["FILES_WITHIN_LIMIT","COMPONENTS_WITHIN_LIMIT","NO_RISK_PATH","STEP_GROUPS_WITHIN_LIMIT"]]' ]] \
  || fail "route, worktree, replans, mergeRepairs and routeReasons must be stored together after planApproval"
for v in reused built unavailable; do
  expect 0 set 5 inventory=$v
  [[ "$(field 5 inventory)" == "\"$v\"" ]] || fail "inventory $v must be stored as a string"
done
expect 0 set 5 inventory=reused
assert_keys 5
[[ "$(jq -c '[.routeReasons[0],.inventory]' "$(file_of 5)" | tr -d '\r')" == '["FILES_WITHIN_LIMIT","reused"]' ]] \
  || fail "inventory must be stored as a string right after routeReasons"
for v in PASS READY_FOR_CI FAIL BLOCKED; do expect 0 set 5 verification=$v; done
expect 0 set 5 evidenceReused=0 evidenceReverified=3
jq -e '.evidenceReused | type == "number"' "$(file_of 5)" >/dev/null || fail "evidenceReused must be a JSON number"
jq -e '.evidenceReverified | type == "number"' "$(file_of 5)" >/dev/null || fail "evidenceReverified must be a JSON number"
[[ "$(field 5 evidenceReused)" == 0 && "$(field 5 evidenceReverified)" == 3 ]] || fail "evidence counts not stored"
expect 0 set 5 evidenceReused=12
[[ "$(field 5 evidenceReused)" == 12 && "$(field 5 evidenceReverified)" == 3 ]] || fail "evidenceReused must overwrite its previous value"
for v in true false; do expect 0 set 5 commitCreated=$v; done
[[ "$(field 5 commitCreated)" == false ]] || fail "commitCreated must be a JSON bool"
for v in PASS FAIL; do expect 0 set 5 gateResult=$v; done
for v in CI_PENDING FAIL; do expect 0 set 5 fullGate=$v; done
expect 0 set 5 fullGate=PASS fullGateHead=$sha_a
[[ "$(jq -c '[.fullGate,.fullGateHead]' "$(file_of 5)" | tr -d '\r')" == "[\"PASS\",\"$sha_a\"]" ]] || fail "fullGate PASS must be stored with its head"
expect 0 set 5 fullGateHead=$sha_a
for v in local ci; do
  expect 0 set 5 fullGateSource=$v
  [[ "$(field 5 fullGateSource)" == "\"$v\"" ]] || fail "fullGateSource $v must be stored as a string"
done
for v in PASS FAIL BLOCKED; do
  expect 0 set 5 coreGate=$v
  [[ "$(field 5 coreGate)" == "\"$v\"" ]] || fail "coreGate $v must be stored as a string"
done
for v in PASS FAIL TIMEOUT; do
  expect 0 set 5 diagnosticFullGate=$v
  [[ "$(field 5 diagnosticFullGate)" == "\"$v\"" ]] || fail "diagnosticFullGate $v must be stored as a string"
done
for v in merge squash rebase; do expect 0 set 5 mergeStrategy=$v; done
for v in CLOSED SKIPPED BLOCKED MISSING MALFORMED; do expect 0 set 5 closeResult=$v; done
expect 0 set 5 commit=$sha_a pr=12 prUrl=$url_a mergedAt=2026-10-06T12:34:56Z
[[ "$(field 5 pr)" == 12 ]] || fail "pr must be a JSON int"
[[ "$(field 5 commit)" == "\"$sha_a\"" ]] || fail "commit not stored"
for v in AUTO APPROVE; do expect 0 ensure 5 $v; done
[[ "$(field 5 commit)" == "\"$sha_a\"" ]] || fail "ensure must keep every other value"
for r in $(jq -r '.stopReasons | keys_unsorted[]' "$taxonomy" | tr -d '\r'); do
  [[ "$r" == acceptance_unfulfillable ]] && continue
  expect 0 stop 5 $r
  [[ "$(field 5 stopReason)" == "\"$r\"" && "$(field 5 status)" == '"stopped"' ]] || fail "stop $r not recorded"
  jq -e --arg code "$r" --slurpfile tax "$taxonomy" '.failureClass == $tax[0].stopReasons[$code] and .finalOutcome == $tax[0].classes[.failureClass].finalOutcome' "$(file_of 5)" >/dev/null || fail "stop $r class/outcome wrong"
done
assert_keys 5
expect 0 stop 5 ci_unavailable
[[ "$(field 5 status)" == '"stopped"' && "$(field 5 stopReason)" == '"ci_unavailable"' ]] || fail "ci_unavailable must stop the issue"

# Invalid values, null, unknown or protected keys and free text: exit 3, file byte-identical.
# set_rejection_field <pair>: the field a rejected single-pair set must carry
# next to "error":"invalid_value" (a rule id, or the settable key; never free text).
settable=" planApproval route worktree replans mergeRepairs routeReasons inventory verification evidenceReused evidenceReverified commit commitCreated pr prUrl gateResult fullGate fullGateHead fullGateSource coreGate diagnosticFullGate branchTarget mergeStrategy mergedAt closeResult "
set_rejection_field() {
  local pair="$1" key
  [[ "$pair" == *=* ]] || { printf '{"rule":"pair_requires_equals"}'; return; }
  [[ "$pair" == fullGate=PASS ]] && { printf '{"rule":"fullGate_requires_fullGateHead"}'; return; }
  key="${pair%%=*}"
  if [[ "$key" =~ ^[A-Za-z]+$ && "$settable" == *" $key "* ]]; then printf '{"key":"%s"}' "$key"
  else printf '{"rule":"unknown_key"}'
  fi
}
cp "$(file_of 5)" "$tmp/before"
for bad in \
  verification=pass verification=null verification= planApproval=yes commit=abc commit=${sha_a^^} \
  commitCreated=yes commitCreated=1 pr=0 pr=-1 pr=1.5 pr=x prUrl=https://example.com/a/b/pull/1 \
  prUrl=http://github.com/a/b/pull/1 gateResult=SKIP mergeStrategy=fast mergedAt=2026-10-06 \
  mergedAt=2026-10-06T12:34:56+02:00 closeResult=OPEN status=completed stopReason=gate_failed \
  schema=2 issue=6 mode=AUTO foo=bar noequals   verification=ready_for_ci fullGate=pass fullGate=SKIPPED fullGate=null fullGate=PASS   fullGateHead=abc fullGateHead=${sha_a^^} fullGateHead=null "fullGateHead=$sha_a token=x" fullGateSource=LOCAL fullGateSource=remote coreGate=SKIPPED coreGate=pass coreGate=null diagnosticFullGate=SKIPPED diagnosticFullGate=BLOCKED diagnosticFullGate=null \
  "verification=PASS please" "planApproval=manual token=abc" "closeResult=ghp_abcdefghijklmnop" \
  "commit=$sha_a"$'\n'"diff --git a/x b/x" "verification=PASS"$'\n' "prUrl=$url_a?token=x" \
  route=single route=packages route=single_fast_path route= route=null "route=SINGLE_FAST_PATH please" \
  worktree=foo replans=10 replans=-1 replans=x mergeRepairs=10 \
  evidenceReused=-1 evidenceReused=x evidenceReused= evidenceReverified=-1 evidenceReverified=x evidenceReverified= \
  inventory=bogus inventory=Reused inventory= inventory=null "inventory=reused please" \
  routeReasons= routeReasons=BOGUS routeReasons=files_over_limit "routeReasons=FILES_OVER_LIMIT,,MULTI_COMPONENT" \
  routeReasons=FILES_OVER_LIMIT, routeReasons=,FILES_OVER_LIMIT "routeReasons=FILES_OVER_LIMIT,FILES_OVER_LIMIT" \
  "routeReasons=MULTI_COMPONENT,RISK_PATH_CI,MULTI_COMPONENT" "routeReasons=FILES_OVER_LIMIT, MULTI_COMPONENT" \
  "routeReasons=FILES_OVER_LIMIT because too many files" "routeReasons=[\"FILES_OVER_LIMIT\"]" \
  "routeReasons=UNKNOWN_SIGNAL"$'\n' "routeReasons=UNKNOWN_SIGNAL token=x"; do
  expect 3 set 5 "$bad"
  want_field="$(set_rejection_field "$bad")"
  jq -e --argjson want "$want_field" '.error == "invalid_value" and (. | del(.error)) == $want' <<<"$out" >/dev/null \
    || fail "invalid set '$bad' must print invalid_value with $want_field, got $out"
  [[ "$out" == "{\"error\":\"invalid_value\",${want_field:1}" ]] || fail "set rejection must be compact with error first, got $out"
  same_bytes "$(file_of 5)" "$tmp/before" || fail "rejected set '$bad' changed the file"
done
# One bad pair rejects the whole set.
expect 3 set 5 verification=PASS "gateResult=PASS password=x"
same_bytes "$(file_of 5)" "$tmp/before" || fail "a partly invalid set must not write anything"
# fullGate=PASS is only accepted together with its head in the same call.
for bad in "fullGate=PASS commit=$sha_a" "fullGate=PASS verification=READY_FOR_CI" "fullGate=PASS fullGateHead=abc"; do
  # shellcheck disable=SC2086
  expect 3 set 5 $bad
  case "$bad" in
    *fullGateHead=abc) want_field='{"key":"fullGateHead"}' ;;
    *) want_field='{"rule":"fullGate_requires_fullGateHead"}' ;;
  esac
  jq -e --argjson want "$want_field" '.error == "invalid_value" and (. | del(.error)) == $want' <<<"$out" >/dev/null \
    || fail "'$bad' must print invalid_value with $want_field, got $out"
  same_bytes "$(file_of 5)" "$tmp/before" || fail "rejected set '$bad' changed the file"
done
for bad in unknown_reason "gate failed" "" GATE_FAILED "gate_failed token=x"; do
  expect 3 stop 5 "$bad"
  same_bytes "$(file_of 5)" "$tmp/before" || fail "rejected stop '$bad' changed the file"
done
for bad in auto "AUTO token=x"; do
  expect 3 ensure 5 "$bad"
  same_bytes "$(file_of 5)" "$tmp/before" || fail "rejected ensure '$bad' changed the file"
done
assert_clean 5

# Taxonomy lookup needs no summary and has no write side effects.
expect 0 classify 99 gate_failed
[[ "$out" == '{"code":"gate_failed","kind":"stopReason","class":"CI_DEFECT"}' ]] || fail "stop classification wrong: $out"
expect 0 classify 99 timeout
[[ "$out" == '{"code":"timeout","kind":"technicalSignal","class":"STALLED"}' ]] || fail "signal classification wrong: $out"
expect 3 classify 99 arbitrary_text
[[ "$out" == '{"error":"invalid_value"}' && ! -e "$(file_of 99)" ]] || fail "unknown classification must not write"

# AUTO cannot hand off a USER_DECISION; only the dedicated command can mark
# an acceptance criterion unfulfillable.
expect 0 start 80 AUTO
cp "$(file_of 80)" "$tmp/before"
expect 3 stop 80 awaiting_manual_pr
[[ "$out" == '{"error":"user_decision_in_auto"}' ]] || fail "AUTO user decision error wrong: $out"
same_bytes "$(file_of 80)" "$tmp/before" || fail "AUTO user decision changed the file"
expect 3 stop 80 acceptance_unfulfillable
[[ "$out" == '{"error":"criterion_required"}' ]] || fail "criterion_required error wrong: $out"
same_bytes "$(file_of 80)" "$tmp/before" || fail "criterion_required changed the file"
expect 0 recover 80 AUTO_RECOVERABLE
expect 0 recover 80 STALLED
[[ "$(field 80 recoveryCount)" == 2 && "$(field 80 status)" == '"running"' && "$(field 80 failureClass)" == null && "$(field 80 finalOutcome)" == null ]] || fail "recover changed fields beyond count"
cp "$(file_of 80)" "$tmp/before"
for bad in USER_DECISION CI_DEFECT bogus "STALLED token=x"; do
  expect 3 recover 80 "$bad"
  [[ "$out" == '{"error":"invalid_value"}' ]] || fail "bad recovery class error wrong: $out"
  same_bytes "$(file_of 80)" "$tmp/before" || fail "bad recover changed file"
done
expect 0 stop 80 gate_failed
[[ "$(jq -c '[.failureClass,.finalOutcome]' "$(file_of 80)" | tr -d '\r')" == '["CI_DEFECT","technical-failed"]' ]] || fail "technical outcome wrong"
cp "$(file_of 80)" "$tmp/before"
expect 3 recover 80 STALLED
[[ "$out" == '{"error":"invalid_transition"}' ]] || fail "stopped recovery error wrong: $out"
same_bytes "$(file_of 80)" "$tmp/before" || fail "stopped recovery changed file"
expect 0 start 80 AUTO
jq '.recoveryCount = 99' "$(file_of 80)" >"$tmp/cap"
cp "$tmp/cap" "$(file_of 80)"
expect 3 recover 80 STALLED
[[ "$out" == '{"error":"invalid_value"}' ]] || fail "recovery cap error wrong: $out"
same_bytes "$(file_of 80)" "$tmp/cap" || fail "recovery cap changed file"

# Only the criterion ID is derived from untrusted issue text. Evidence must
# resolve to a file inside the issue workflow directory.
expect 0 start 84 AUTO
issue84="$(dirname "$(file_of 84)")"
cat >"$issue84/issue.json" <<'EOF'
{"body":"## Acceptance criteria\n- [ ] First criterion with ghp_secret\n- [x] Second criterion\n### Notes\n- [ ] Not a criterion"}
EOF
mkdir -p "$issue84/evidence"
printf 'PASS\n' >"$issue84/evidence/proof.txt"
cp "$(file_of 84)" "$tmp/before"
for bad in AC-x AC-01 'AC-1 token=x'; do
  expect 3 unfulfillable 84 "$bad" reason=not_verifiable evidence=evidence/proof.txt detectedBy=issue-planner attempts=1
  [[ "$out" == '{"error":"invalid_value"}' ]] || fail "bad criterion format error wrong: $out"
  same_bytes "$(file_of 84)" "$tmp/before" || fail "bad criterion changed file"
done
for bad in AC-0 AC-1000 AC-99999999999999999999; do
  expect 3 unfulfillable 84 "$bad" reason=not_verifiable evidence=evidence/proof.txt detectedBy=issue-planner attempts=1
  [[ "$out" == '{"error":"unknown_criterion"}' ]] || fail "unknown criterion error wrong: $out"
  same_bytes "$(file_of 84)" "$tmp/before" || fail "unknown criterion changed file"
done
expect 3 unfulfillable 84 AC-3 reason=not_verifiable evidence=evidence/proof.txt detectedBy=issue-planner attempts=1
[[ "$out" == '{"error":"unknown_criterion"}' ]] || fail "unknown criterion error wrong: $out"
same_bytes "$(file_of 84)" "$tmp/before" || fail "unknown criterion changed file"
for bad in 'reason=timeout evidence=evidence/proof.txt detectedBy=issue-planner attempts=1' \
  'reason=not_verifiable evidence=../proof.txt detectedBy=issue-planner attempts=1' \
  'reason=not_verifiable evidence=evidence/missing.txt detectedBy=issue-planner attempts=1' \
  'reason=not_verifiable evidence=evidence/proof.txt detectedBy=unknown attempts=1' \
  'reason=not_verifiable evidence=evidence/proof.txt detectedBy=issue-planner attempts=0' \
  'reason=not_verifiable evidence=evidence/proof.txt detectedBy=issue-planner' \
  'reason=not_verifiable reason=not_verifiable evidence=evidence/proof.txt detectedBy=issue-planner'; do
  # shellcheck disable=SC2086
  expect 3 unfulfillable 84 AC-1 $bad
  [[ "$out" == '{"error":"invalid_value"}' ]] || fail "bad unfulfillable input error wrong: $out"
  same_bytes "$(file_of 84)" "$tmp/before" || fail "bad unfulfillable input changed file"
done
expect 0 unfulfillable 84 AC-2 attempts=2 detectedBy=acceptance-verifier evidence=evidence/proof.txt reason=not_verifiable
jq -e '.status == "stopped" and .stopReason == "acceptance_unfulfillable" and .failureClass == "ACCEPTANCE_UNFULFILLABLE" and .finalOutcome == "acceptance-unfulfillable" and .acceptanceUnfulfillable == {criterion:"AC-2",reason:"not_verifiable",evidence:"evidence/proof.txt",detectedBy:"acceptance-verifier",attempts:2}' "$(file_of 84)" >/dev/null || fail "unfulfillable record wrong"
! grep -q 'ghp_secret' "$(file_of 84)" || fail "criterion text leaked into summary"
assert_clean 84

# AC-prefixed bullets count as criteria even when they are not checkboxes.
expect 0 start 86 AUTO
issue86="$(dirname "$(file_of 86)")"
jq -cn --arg body $'## Akzeptanzkriterien\n- AC-1: a\n- AC-2: b\n- AC-3: c\n- AC-4: d\n- AC-5: e\n- AC-6 (nach dem Merge, manuell): f' '{body:$body}' >"$issue86/issue.json"
mkdir -p "$issue86/evidence"
printf 'PASS\n' >"$issue86/evidence/proof.txt"
expect 0 unfulfillable 86 AC-6 reason=not_verifiable evidence=evidence/proof.txt detectedBy=issue-planner attempts=1
cp "$(file_of 86)" "$tmp/before"
expect 3 unfulfillable 86 AC-7 reason=not_verifiable evidence=evidence/proof.txt detectedBy=issue-planner attempts=1
[[ "$out" == '{"error":"unknown_criterion"}' ]] || fail "AC-7 error wrong: $out"
same_bytes "$(file_of 86)" "$tmp/before" || fail "AC-7 changed the file"

# The summary boundary agrees with verify-recovery.sh for every supported line form.
for spec in \
  '90 6' \
  '91 3' \
  '92 2' \
  '93 3'; do
  read -r n expected <<<"$spec"
  case "$n" in
    90) body=$'## Akzeptanzkriterien\n- AC-1: a\n- AC-2: b\n- AC-3: c\n- AC-4: d\n- AC-5: e\n- AC-6 (nach dem Merge, manuell): f' ;;
    91) body=$'## Acceptance criteria\n- [ ] One\n- [x] Two\n* [X] Three' ;;
    92) body=$'## Acceptance criteria\n- [ ] AC-1: a\n- [x] AC-2: b' ;;
    93) body=$'## Acceptance criteria\n- [ ] A\n- AC-2: b\n- [x] AC-3: c\n- note\n1. AC-4\n### Notes\n- AC-9: x' ;;
  esac
  expect 0 start "$n" AUTO
  issue_dir="$(dirname "$(file_of "$n")")"
  jq -cn --arg body "$body" '{body:$body}' >"$issue_dir/issue.json"
  mkdir -p "$issue_dir/plan" "$issue_dir/evidence"
  printf '%s\n' '| Criterion | Test |' '| AC-1 | check |' >"$issue_dir/plan/acceptance-matrix.md"
  printf 'PASS\n' >"$issue_dir/evidence/proof.txt"
  verify_out="$(cd "$repo" && bash "$verify_sh" begin "$n")" || fail "verify begin failed for issue $n"
  count="$(jq -er '.criteriaCount' <<<"$verify_out")" || fail "verify criteriaCount missing for issue $n"
  [[ "$count" == "$expected" ]] || fail "issue $n: expected $expected criteria, got $count"
  cp "$(file_of "$n")" "$tmp/before"
  expect 3 unfulfillable "$n" "AC-$((count + 1))" reason=not_verifiable evidence=evidence/proof.txt detectedBy=issue-planner attempts=1
  [[ "$out" == '{"error":"unknown_criterion"}' ]] || fail "issue $n: unknown criterion error wrong: $out"
  same_bytes "$(file_of "$n")" "$tmp/before" || fail "issue $n: unknown criterion changed file"
  expect 0 unfulfillable "$n" "AC-$count" reason=not_verifiable evidence=evidence/proof.txt detectedBy=issue-planner attempts=1
done

# Schema 1 remains readable, show never migrates, and each write path upgrades
# while preserving the old audit values.
for spec in '81 running set' '82 stopped ensure' '83 completed timing'; do
  read -r n old_status action <<<"$spec"
  old_reason=null
  [[ "$old_status" != stopped ]] || old_reason='"gate_failed"'
  mkdir -p "$(dirname "$(file_of "$n")")"
  cat >"$(file_of "$n")" <<EOF
{"schema":1,"issue":$n,"mode":"APPROVE","status":"$old_status","stopReason":$old_reason,"planApproval":"manual","replans":4,"inventory":"built"}
EOF
  cp "$(file_of "$n")" "$tmp/before"
  expect 0 show "$n"
  same_bytes "$(file_of "$n")" "$tmp/before" || fail "show migrated schema 1"
  case "$action" in
    set) expect 0 set "$n" planApproval=manual ;;
    ensure) expect 0 ensure "$n" APPROVE ;;
    timing) expect 0 timing "$n" skip packagePlanning ;;
  esac
  jq -e --arg status "$old_status" '.schema == 2 and .status == $status and .recoveryCount == 0 and .acceptanceUnfulfillable == null and .planApproval == "manual" and .replans == 4 and .inventory == "built" and .failureClass == (if $status == "stopped" then "CI_DEFECT" else null end) and .finalOutcome == (if $status == "stopped" then "technical-failed" elif $status == "completed" then "completed" else null end)' "$(file_of "$n")" >/dev/null || fail "schema 1 $old_status migration wrong"
  [[ "$(field "$n" stopReason)" == "$(jq -c .stopReason "$tmp/before" | tr -d '\r')" ]] || fail "migration changed old stop reason"
done
expect 0 start 85 AUTO
jq '.schema = 3' "$(file_of 85)" >"$tmp/schema3"
cp "$tmp/schema3" "$(file_of 85)"
expect 3 show 85
[[ "$out" == '{"error":"invalid_summary"}' ]] || fail "schema 3 show error wrong: $out"
expect 3 set 85 verification=PASS
[[ "$out" == '{"error":"invalid_summary"}' ]] || fail "schema 3 set error wrong: $out"
same_bytes "$(file_of 85)" "$tmp/schema3" || fail "schema 3 refusal changed file"

# Idempotency: repeating start/set/stop/ensure gives identical bytes.
expect 0 start 8 AUTO
h1="$(digest "$(file_of 8)")"
expect 0 start 8 AUTO
[[ "$(digest "$(file_of 8)")" == "$h1" ]] || fail "repeated start must be byte-identical"
expect 0 set 8 planApproval=auto-approved verification=PASS
h2="$(digest "$(file_of 8)")"
expect 0 set 8 planApproval=auto-approved verification=PASS
[[ "$(digest "$(file_of 8)")" == "$h2" ]] || fail "repeated set must be byte-identical"
expect 0 stop 8 verification_blocked
h3="$(digest "$(file_of 8)")"
expect 0 stop 8 verification_blocked
[[ "$(digest "$(file_of 8)")" == "$h3" ]] || fail "repeated stop must be byte-identical"
expect 0 ensure 8 AUTO
[[ "$(digest "$(file_of 8)")" == "$h3" ]] || fail "ensure with the same mode must be byte-identical"
# start resets a run.
expect 0 start 8 AUTO
[[ "$(digest "$(file_of 8)")" == "$h1" ]] || fail "start must write a fresh summary"
ls -A "$repo/.claude/worktrees/workflow/issue-8" | grep '^\.workflow-summary' >/dev/null && fail "no temp file may remain"

# --------------------------------------------------------- timing contract

# tj <issue> <jq filter>: one compact value of the summary.
tj() { jq -c "$2" "$(file_of "$1")" | tr -d '\r'; }

timed_keys='["schema","issue","mode","status","stopReason","failureClass","finalOutcome","recoveryCount","acceptanceUnfulfillable","planApproval","route","worktree","replans","mergeRepairs","routeReasons","inventory","verification","evidenceReused","evidenceReverified","commit","commitCreated","pr","prUrl","gateResult","fullGate","fullGateHead","fullGateSource","coreGate","diagnosticFullGate","mergeStrategy","mergedAt","closeResult","timings"]'
timing_keys='["schema","abortedPhase","preflight","selection","planning","packagePlanning","implementation","integration","acceptanceVerification","fix","ciWait","merge","close","total"]'
phase_keys='["state","startedAt","finishedAt","durationMs"]'
multi_keys='["state","startedAt","finishedAt","durationMs","attempts"]'
attempt_keys='["attempt","state","startedAt","finishedAt","durationMs"]'

# assert_timings <issue>: the ISSUE-029 keys in order with timings last, the
# timing schema (keys, states, null/int durations) and no secret/diff text.
assert_timings() {
  local f got
  f="$(file_of "$1")"
  if grep -Eiq 'ghp_|gho_|github_pat_|token|password|diff --git|^@@' "$f"; then fail "issue $1: summary contains secret-like or diff text"; fi
  got="$(tj "$1" 'keys_unsorted')"
  [[ "$got" == "$timed_keys" ]] || fail "issue $1: keys must be $timed_keys, got $got"
  got="$(tj "$1" '.timings | keys_unsorted')"
  [[ "$got" == "$timing_keys" ]] || fail "issue $1: timings keys must be $timing_keys, got $got"
  jq -e --argjson pk "$phase_keys" --argjson mk "$multi_keys" --argjson ak "$attempt_keys" '
    def iso: type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$");
    def timed: if .state == "finished" or .state == "aborted"
      then (.startedAt | iso) and (.finishedAt | iso) and .startedAt <= .finishedAt
        and (.durationMs | type) == "number" and .durationMs >= 0 and .durationMs == (.durationMs | floor)
      elif .state == "running" then (.startedAt | iso) and .finishedAt == null and .durationMs == null
      else .startedAt == null and .finishedAt == null and .durationMs == null end;
    .timings as $t
    | $t.schema == 1
    and ($t.abortedPhase == null or ($t.abortedPhase | IN("preflight","selection","planning","packagePlanning","implementation","integration","acceptanceVerification","fix","ciWait","merge","close")))
    and all($t | to_entries[] | select(.value | type == "object"); .value as $p
      | ($p.state | IN("not_run","skipped","running","finished","aborted"))
      and ($p | timed)
      and (($p | keys_unsorted) == (if .key == "acceptanceVerification" or .key == "fix" then $mk else $pk end))
      and all(($p.attempts // [])[]; (keys_unsorted == $ak) and (.state | IN("running","finished","aborted")) and timed))
  ' "$f" >/dev/null || fail "issue $1: timing schema violated: $(tj "$1" .timings)"
}

# Usage: wrong arity exits 64.
for bad in "timing 30" "timing 30 start" "timing 30 start planning 1 at=2020-01-01T00:00:00Z extra" "timing x start planning"; do
  run $bad
  [[ $rc -eq 64 ]] || fail "'$bad' must exit 64, got $rc"
done
expect 3 timing 30 start planning
[[ "$out" == '{"error":"no_summary"}' ]] || fail "timing without summary: $out"
[[ ! -e "$(file_of 30)" ]] || fail "timing without summary must not create one"

expect 0 start 30 AUTO
fresh30="$(tj 30 .)"
cp "$(file_of 30)" "$tmp/before"
# Only enum phases, int attempts 1..99 and ISO at= are accepted; free text is
# rejected with exit 3 and the bytes stay identical (no timings key yet).
for bad in "bogus planning" "START planning" "start total" "start Planning" "start notes" "start planning 1" \
  "start acceptanceVerification" "finish fix" "start fix 0" "start fix 100" "start fix 01" "start fix x" "start fix -1" \
  "skip fix 1" "skip acceptanceVerification 2" "start planning at=2020-13-01T00:00:00Z" "start planning at=yesterday" \
  "start planning at=2020-01-01T00:00:00+01:00" "start planning at=2020-01-01 00:00:00Z" "start planning at=" \
  "start planning at=2020-01-01T00:00:00Z at=2020-01-01T00:00:01Z" "start fix at=2020-01-01T00:00:00Z 1" \
  "start fix 1 2" "start planning ghp_secret" "start planning token=abc" "start planning diff --git"; do
  run timing 30 $bad
  [[ $rc -eq 3 && "$out" == '{"error":"invalid_value"}' ]] || fail "timing '$bad' must exit 3 invalid_value, got $rc: $out"
  same_bytes "$(file_of 30)" "$tmp/before" || fail "rejected timing '$bad' changed the file"
done
expect 3 timing 30 start planning "rm -rf /"
same_bytes "$(file_of 30)" "$tmp/before" || fail "rejected free-text timing changed the file"
# An illegal first transition writes nothing either.
expect 3 timing 30 finish planning
[[ "$out" == '{"error":"invalid_transition"}' ]] || fail "finish of a not_run phase: $out"
same_bytes "$(file_of 30)" "$tmp/before" || fail "invalid_transition changed the file"
assert_keys 30

# The first timing call appends timings after the 19 ISSUE-029 keys, all 12
# phases not_run except the touched one; the ISSUE-029 fields stay identical.
expect 0 timing 30 skip packagePlanning
assert_timings 30
[[ "$out" == "$(tj 30 .)" ]] || fail "timing must print the summary as one compact line"
[[ "$(tj 30 'del(.timings)')" == "$fresh30" ]] || fail "timing must not change ISSUE-029 fields: $(tj 30 .)"
[[ "$(tj 30 '[.timings | to_entries[] | select(.value | type == "object") | select(.key != "packagePlanning") | .value.state] | unique')" == '["not_run"]' ]] \
  || fail "untouched phases must be not_run: $(tj 30 .timings)"
[[ "$(tj 30 '[.timings.schema, .timings.abortedPhase, .timings.acceptanceVerification.attempts, .timings.fix.attempts]')" == '[1,null,[],[]]' ]] \
  || fail "fresh timings header wrong: $(tj 30 .timings)"
# skipped (null duration) is distinguishable from a 0 ms run and from not_run.
[[ "$(tj 30 .timings.packagePlanning)" == '{"state":"skipped","startedAt":null,"finishedAt":null,"durationMs":null}' ]] \
  || fail "skip must leave null times: $(tj 30 .timings.packagePlanning)"
expect 0 timing 30 start planning at=2020-01-01T10:00:00Z
[[ "$(tj 30 .timings.planning)" == '{"state":"running","startedAt":"2020-01-01T10:00:00Z","finishedAt":null,"durationMs":null}' ]] \
  || fail "start must set running: $(tj 30 .timings.planning)"
[[ "$(tj 30 '.timings.total | [.state,.startedAt]')" == '["running","2020-01-01T10:00:00Z"]' ]] || fail "start must start total: $(tj 30 .timings.total)"
h="$(digest "$(file_of 30)")"
expect 0 timing 30 start planning at=2020-01-01T10:00:00Z
[[ "$(digest "$(file_of 30)")" == "$h" ]] || fail "repeated start must be byte-identical"
expect 0 timing 30 start planning
[[ "$(digest "$(file_of 30)")" == "$h" ]] || fail "repeated start without at= must be byte-identical"
expect 0 timing 30 finish planning at=2020-01-01T10:00:00Z
[[ "$(tj 30 .timings.planning)" == '{"state":"finished","startedAt":"2020-01-01T10:00:00Z","finishedAt":"2020-01-01T10:00:00Z","durationMs":0}' ]] \
  || fail "start and finish at the same second must be a 0 ms run: $(tj 30 .timings.planning)"
[[ "$(tj 30 .timings.selection.state)" == '"not_run"' ]] || fail "untouched phase must stay not_run"
h="$(digest "$(file_of 30)")"
expect 0 timing 30 finish planning at=2020-01-01T11:00:00Z
[[ "$(digest "$(file_of 30)")" == "$h" ]] || fail "repeated finish must be byte-identical"
expect 0 timing 30 skip packagePlanning
[[ "$(digest "$(file_of 30)")" == "$h" ]] || fail "repeated skip must be byte-identical"
assert_timings 30

# invalid_transition: exit 3, nothing written.
cp "$(file_of 30)" "$tmp/before"
for bad in "start planning" "skip planning" "finish selection" "start packagePlanning at=2020-01-01T10:00:00Z" \
  "finish packagePlanning" "finish acceptanceVerification 1" "start acceptanceVerification 2" "finish fix 1"; do
  run timing 30 $bad
  [[ $rc -eq 3 && "$out" == '{"error":"invalid_transition"}' ]] || fail "timing '$bad' must exit 3 invalid_transition, got $rc: $out"
  same_bytes "$(file_of 30)" "$tmp/before" || fail "invalid timing '$bad' changed the file"
done
expect 0 timing 30 start acceptanceVerification 1 at=2020-01-01T10:01:00Z
cp "$(file_of 30)" "$tmp/before"
for bad in "start acceptanceVerification 2" "finish acceptanceVerification 2" "skip acceptanceVerification" "start acceptanceVerification 3"; do
  run timing 30 $bad
  [[ $rc -eq 3 && "$out" == '{"error":"invalid_transition"}' ]] || fail "timing '$bad' must exit 3 invalid_transition, got $rc: $out"
  same_bytes "$(file_of 30)" "$tmp/before" || fail "invalid timing '$bad' changed the file"
done
expect 0 timing 30 start acceptanceVerification 1
same_bytes "$(file_of 30)" "$tmp/before" || fail "repeated attempt start must be byte-identical"
expect 0 timing 30 finish acceptanceVerification 1 at=2020-01-01T10:02:00Z
h="$(digest "$(file_of 30)")"
expect 0 timing 30 finish acceptanceVerification 1
[[ "$(digest "$(file_of 30)")" == "$h" ]] || fail "repeated attempt finish must be byte-identical"
expect 3 timing 30 start acceptanceVerification 1
[[ "$out" == '{"error":"invalid_transition"}' ]] || fail "restart of a finished attempt: $out"
assert_timings 30

# Default at= is now: only ordering and >= 0 are asserted.
expect 0 timing 30 start ciWait
expect 0 timing 30 finish ciWait
jq -e '.timings.ciWait | .state == "finished" and .startedAt <= .finishedAt and .durationMs >= 0' "$(file_of 30)" >/dev/null \
  || fail "default-now timing wrong: $(tj 30 .timings.ciWait)"

# complete refuses while a phase still runs and writes nothing.
expect 0 set 30 verification=PASS closeResult=CLOSED
expect 0 timing 30 start close at=2020-01-01T10:05:00Z
cp "$(file_of 30)" "$tmp/before"
expect 7 complete 30
[[ "$out" == '{"error":"not_complete"}' ]] || fail "complete with a running phase: $out"
same_bytes "$(file_of 30)" "$tmp/before" || fail "refused complete changed the file"
expect 0 timing 30 finish close at=2020-01-01T10:06:00Z
expect 0 complete 30
jq -e '.status == "completed" and .timings.total.state == "finished" and .timings.abortedPhase == null
  and .timings.total.startedAt == "2020-01-01T10:00:00Z" and .timings.total.finishedAt >= .timings.close.finishedAt
  and .timings.total.durationMs >= 0' "$(file_of 30)" >/dev/null || fail "complete must finish total: $(tj 30 .timings.total)"
h="$(digest "$(file_of 30)")"
expect 0 complete 30
[[ "$(digest "$(file_of 30)")" == "$h" ]] || fail "repeated complete must be byte-identical"
assert_timings 30
ls -A "$repo/.claude/worktrees/workflow/issue-30" | grep '^\.workflow-summary' >/dev/null && fail "no temp file may remain"

# --------------------------------------------------------------- scenarios

# (a) APPROVE run up to the manual merge stop.
expect 0 start 21 APPROVE
expect 0 set 21 planApproval=manual
expect 0 set 21 verification=PASS
expect 0 stop 21 awaiting_manual_pr
expect 0 ensure 21 APPROVE
[[ "$(field 21 stopReason)" == '"awaiting_manual_pr"' && "$(field 21 verification)" == '"PASS"' ]] || fail "(a) ensure must keep values"
expect 0 set 21 commit=$sha_a commitCreated=true pr=12 prUrl=$url_a gateResult=PASS
expect 0 stop 21 awaiting_manual_merge
[[ "$(jq -c '[.mode,.status,.stopReason,.planApproval,.verification,.commit,.commitCreated,.pr,.prUrl,.gateResult,.mergeStrategy,.mergedAt,.closeResult]' "$(file_of 21)" | tr -d '\r')" \
  == "[\"APPROVE\",\"stopped\",\"awaiting_manual_merge\",\"manual\",\"PASS\",\"$sha_a\",true,12,\"$url_a\",\"PASS\",null,null,null]" ]] \
  || fail "(a) final summary wrong: $(cat "$(file_of 21)")"
assert_clean 21

# (b) successful AUTO run.
expect 0 start 22 AUTO
expect 0 set 22 planApproval=auto-approved
expect 0 set 22 verification=PASS
expect 0 ensure 22 AUTO
expect 0 set 22 commit=$sha_a commitCreated=false pr=12 prUrl=$url_a
expect 0 set 22 gateResult=PASS
expect 0 set 22 mergeStrategy=merge mergedAt=2026-10-06T12:34:56Z
cp "$(file_of 22)" "$tmp/before"
expect 7 complete 22
[[ "$out" == '{"error":"not_complete"}' ]] || fail "(b) complete before close must print not_complete"
same_bytes "$(file_of 22)" "$tmp/before" || fail "(b) refused complete changed the file"
expect 0 set 22 closeResult=CLOSED
expect 0 complete 22
[[ "$(jq -c '[.mode,.status,.stopReason,.planApproval,.verification,.commit,.commitCreated,.pr,.prUrl,.gateResult,.mergeStrategy,.mergedAt,.closeResult]' "$(file_of 22)" | tr -d '\r')" \
  == "[\"AUTO\",\"completed\",null,\"auto-approved\",\"PASS\",\"$sha_a\",false,12,\"$url_a\",\"PASS\",\"merge\",\"2026-10-06T12:34:56Z\",\"CLOSED\"]" ]] \
  || fail "(b) final summary wrong: $(cat "$(file_of 22)")"
assert_clean 22

# (c) AUTO gate failure keeps the summary with an unambiguous stop reason.
expect 0 start 23 AUTO
expect 0 set 23 planApproval=auto-approved verification=PASS
expect 0 set 23 commit=$sha_a commitCreated=true pr=12 prUrl=$url_a
expect 0 set 23 gateResult=FAIL
expect 0 stop 23 gate_failed
expect 3 stop 23 not_a_reason
[[ "$(jq -c '[.mode,.status,.stopReason,.planApproval,.verification,.commit,.commitCreated,.pr,.prUrl,.gateResult,.mergeStrategy,.mergedAt,.closeResult]' "$(file_of 23)" | tr -d '\r')" \
  == "[\"AUTO\",\"stopped\",\"gate_failed\",\"auto-approved\",\"PASS\",\"$sha_a\",true,12,\"$url_a\",\"FAIL\",null,null,null]" ]] \
  || fail "(c) final summary wrong: $(cat "$(file_of 23)")"
expect 7 complete 23
assert_clean 23

# ------------------------------------------- atomic-pr.sh audit output fields

bin="$tmp/bin"
mkdir -p "$bin"
cat >"$bin/gh" <<'EOF'
#!/usr/bin/env bash
# Fake gh for atomic-pr.sh: canned JSON, --jq applied with the real jq.
# FAKE_GH_PR_HEAD (PR headRefOid) and FAKE_GH_CI_CONCLUSION (conclusion of the
# "ci" check) shape the headRefOid,statusCheckRollup snapshot for wait-ci and
# gate; FAKE_GH_CALLS, when set, records every call.
set -euo pipefail
pr_head="${FAKE_GH_PR_HEAD:-0123456789abcdef0123456789abcdef01234567}"
if [[ -n "${FAKE_GH_CALLS:-}" ]]; then printf '%s\n' "$*" >>"$FAKE_GH_CALLS"; fi
filter=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  [[ "${args[$i]}" == --jq ]] && filter="${args[$((i + 1))]}"
done
case "$1 $2" in
  "issue view") json='{"title":"Audit summary – record the run"}' ;;
  "pr list") json='[]' ;;
  "pr create") echo "https://github.com/acme/widgets/pull/12"; exit 0 ;;
  "pr merge")
    # An optional --match-head-commit <sha> (newer atomic-pr.sh) must name the
    # head reported by pr view; the older call shape without it is accepted too.
    for ((i = 0; i < ${#args[@]}; i++)); do
      if [[ "${args[$i]}" == --match-head-commit ]]; then
        [[ "${args[$((i + 1))]:-}" == "$pr_head" ]] \
          || { echo "fake gh: unexpected --match-head-commit ${args[$((i + 1))]:-}" >&2; exit 1; }
      fi
    done
    exit 0 ;;
  "pr view")
    json="$(jq -n --arg head "$FAKE_GH_HEAD" --arg oid "$pr_head" --arg conclusion "${FAKE_GH_CI_CONCLUSION:-SUCCESS}" '{number:12,url:"https://github.com/acme/widgets/pull/12",state:"OPEN",isDraft:false,mergeable:"MERGEABLE",mergeStateStatus:"CLEAN",headRefName:$head,headRefOid:$oid,baseRefName:"master",statusCheckRollup:[{name:"ci",status:"COMPLETED",conclusion:$conclusion}],reviews:[],mergedAt:"2026-10-06T12:34:56Z",mergeCommit:{oid:"fedcba9876543210fedcba9876543210fedcba98"}}')" ;;
  "repo view") json="$FAKE_GH_METHODS" ;;
  *) echo "fake gh: unexpected call: $*" >&2; exit 1 ;;
esac
if [[ -n "$filter" ]]; then jq -r "$filter" <<<"$json"; else printf '%s\n' "$json"; fi
EOF
chmod +x "$bin/gh"

work="$tmp/work"
git init -q --bare "$tmp/origin.git"
git init -q -b master "$work" 2>/dev/null || { git init -q "$work"; git -C "$work" checkout -q -b master; }
git -C "$work" config user.email test@example.com
git -C "$work" config user.name test
git -C "$work" config core.autocrlf false
git -C "$work" remote add origin "$tmp/origin.git"
printf 'base\n' >"$work/README.md"
git -C "$work" add README.md
git -C "$work" commit -q -m base
git -C "$work" push -q origin master 2>/dev/null
git -C "$work" checkout -q -b issue/66-audit-summary
printf 'change\n' >"$work/feature.txt"

atomic() {
  set +e
  # Session-exported CI-wait keys must not change the expectations below.
  out="$(cd "$work" && env -u CLAUDE_ISSUE_CI_CHECK -u CLAUDE_ISSUE_CI_TIMEOUT_SECONDS -u CLAUDE_ISSUE_CI_POLL_SECONDS \
    PATH="$bin:$PATH" CLAUDE_ISSUE_REPO=acme/widgets CLAUDE_ISSUE_BASE_BRANCH=master \
    FAKE_GH_HEAD=issue/66-audit-summary FAKE_GH_METHODS="$methods" bash "$atomic_sh" "$@" 2>"$tmp/err" | tail -n 1)"
  rc=$?
  set -e
  out="${out//$'\r'/}"
  [[ $rc -eq 0 ]] || fail "atomic-pr.sh $* exited $rc: $(cat "$tmp/err")"
}

# Simulate a session that exported the CI-wait keys: atomic() strips them.
export CLAUDE_ISSUE_CI_CHECK=bogus CLAUDE_ISSUE_CI_TIMEOUT_SECONDS=1 CLAUDE_ISSUE_CI_POLL_SECONDS=1
methods='{"mergeCommitAllowed":true,"squashMergeAllowed":false,"rebaseMergeAllowed":false}'
atomic prepare 66
head_sha="$(git -C "$work" rev-parse HEAD | tr -d '\r')"
[[ "$head_sha" =~ ^[0-9a-f]{40}$ ]] || fail "HEAD sha unexpected: $head_sha"
[[ "$(jq -c '[.pr,.commit,.commitCreated]' <<<"$out" | tr -d '\r')" == "[12,\"$head_sha\",true]" ]] \
  || fail "prepare on a dirty tree must print commit and commitCreated true: $out"
[[ "$(jq -r '.url' <<<"$out" | tr -d '\r')" == https://github.com/acme/widgets/pull/12 ]] || fail "prepare must keep its fields: $out"
atomic prepare 66
[[ "$(jq -c '[.commit,.commitCreated]' <<<"$out" | tr -d '\r')" == "[\"$head_sha\",false]" ]] \
  || fail "prepare on a clean tree must print commitCreated false: $out"
# The prepare values are accepted by the summary.
prepared="$out"
expect 0 start 66 AUTO
expect 0 set 66 commit="$(jq -r .commit <<<"$prepared" | tr -d '\r')" commitCreated="$(jq -r .commitCreated <<<"$prepared" | tr -d '\r')" pr=12 prUrl="$(jq -r .url <<<"$prepared" | tr -d '\r')"

atomic merge 66 12
[[ "$(jq -c '[.merged,.pr,.mergeStrategy]' <<<"$out" | tr -d '\r')" == '[true,12,"merge"]' ]] || fail "merge must print mergeStrategy merge: $out"
for m in squash rebase; do
  methods="$(jq -nc --arg m "$m" '{mergeCommitAllowed:false,squashMergeAllowed:($m=="squash"),rebaseMergeAllowed:($m=="rebase")}')"
  atomic merge 66 12
  [[ "$(jq -r .mergeStrategy <<<"$out" | tr -d '\r')" == "$m" ]] || fail "merge must print mergeStrategy $m: $out"
done
merged="$out"
expect 0 set 66 mergeStrategy="$(jq -r .mergeStrategy <<<"$merged" | tr -d '\r')" mergedAt="$(jq -r .mergedAt <<<"$merged" | tr -d '\r')"
assert_clean 66
unset CLAUDE_ISSUE_CI_CHECK CLAUDE_ISSUE_CI_TIMEOUT_SECONDS CLAUDE_ISSUE_CI_POLL_SECONDS

# ------------------------------------------ full gate on the exact PR head

# atomic_ci <rc> <args...>: atomic-pr.sh with the named CI check "$ci_check"
# (empty = not configured), the fake PR head "$pr_head" and the "ci" check
# conclusion "$ci_conclusion"; every gh call is appended to $tmp/gh-calls.
atomic_ci() {
  local want="$1"
  shift
  set +e
  out="$(cd "$work" && env CLAUDE_ISSUE_CI_CHECK="$ci_check" CLAUDE_ISSUE_CI_TIMEOUT_SECONDS=5 CLAUDE_ISSUE_CI_POLL_SECONDS=1 \
    PATH="$bin:$PATH" CLAUDE_ISSUE_REPO=acme/widgets CLAUDE_ISSUE_BASE_BRANCH=master \
    FAKE_GH_HEAD=issue/66-audit-summary FAKE_GH_METHODS="$methods" FAKE_GH_PR_HEAD="$pr_head" \
    FAKE_GH_CI_CONCLUSION="$ci_conclusion" FAKE_GH_CALLS="$tmp/gh-calls" bash "$atomic_sh" "$@" 2>"$tmp/err" | tail -n 1)"
  rc=$?
  set -e
  out="${out//$'\r'/}"
  [[ $rc -eq $want ]] || fail "atomic-pr.sh $* must exit $want, got $rc (out: $out; err: $(cat "$tmp/err"))"
}
# new_head <name>: a dirty tree, so the next prepare creates and pushes a commit.
new_head() { printf '%s\n' "$1" >"$work/$1.txt"; }
local_head() { git -C "$work" rev-parse HEAD | tr -d '\r'; }
merge_calls() { grep -c '^pr merge' "$tmp/gh-calls" || true; }
methods='{"mergeCommitAllowed":true,"squashMergeAllowed":false,"rebaseMergeAllowed":false}'
ci_check=ci ci_conclusion=SUCCESS

# (h) READY_FOR_CI -> prepare (new commit) -> wait-ci green on that commit ->
# gate -> merge pinned to it -> close -> complete. The full gate result only
# exists for the pushed head, so the commit made after acceptance does not
# invalidate an earlier result: there is none before wait-ci.
expect 0 start 71 AUTO
expect 0 set 71 planApproval=auto-approved verification=READY_FOR_CI
new_head h
pr_head=0000000000000000000000000000000000000000
atomic_ci 0 prepare 66
commit_h="$(local_head)"
[[ "$(jq -c '[.commit,.commitCreated]' <<<"$out" | tr -d '\r')" == "[\"$commit_h\",true]" ]] || fail "(h) prepare must commit the dirty tree: $out"
expect 0 set 71 commit=$commit_h commitCreated=true pr=12 prUrl=$url_a fullGate=CI_PENDING
expect 3 set 71 fullGate=PASS
expect 0 set 71 closeResult=CLOSED
cp "$(file_of 71)" "$tmp/before"
expect 7 complete 71
[[ "$out" == '{"error":"not_complete"}' ]] || fail "(h) READY_FOR_CI without full gate PASS must not complete"
same_bytes "$(file_of 71)" "$tmp/before" || fail "(h) refused complete changed the file"
expect 0 set 71 closeResult=MISSING
pr_head="$commit_h"
: >"$tmp/gh-calls"
atomic_ci 0 wait-ci 66 12 "$commit_h"
[[ "$(jq -c '[.result,.expectedHead,.head]' <<<"$out" | tr -d '\r')" == "[\"success\",\"$commit_h\",\"$commit_h\"]" ]] || fail "(h) wait-ci must succeed on the pushed head: $out"
[[ "$(merge_calls)" == 0 ]] || fail "(h) wait-ci must not merge"
expect 0 set 71 fullGate=PASS fullGateHead="$(jq -r .head <<<"$out" | tr -d '\r')"
atomic_ci 0 gate 66 12
[[ "$(jq -c '[.ready,.head]' <<<"$out" | tr -d '\r')" == "[true,\"$commit_h\"]" ]] || fail "(h) gate must pass on the CI-green head: $out"
expect 0 set 71 gateResult=PASS
atomic_ci 0 merge 66 12
grep -q "^pr merge 12 .*--match-head-commit $commit_h" "$tmp/gh-calls" || fail "(h) merge must be pinned to $commit_h: $(cat "$tmp/gh-calls")"
[[ "$(merge_calls)" == 1 ]] || fail "(h) exactly one pr merge call expected"
expect 0 set 71 mergeStrategy="$(jq -r .mergeStrategy <<<"$out" | tr -d '\r')" mergedAt="$(jq -r .mergedAt <<<"$out" | tr -d '\r')"
expect 0 set 71 closeResult=CLOSED
expect 0 complete 71
[[ "$(field 71 finalOutcome)" == '"completed"' && "$(field 71 failureClass)" == null ]] || fail "complete outcome wrong"
[[ "$(jq -c '[.status,.stopReason,.verification,.commit,.fullGate,.fullGateHead,.gateResult,.mergeStrategy,.closeResult]' "$(file_of 71)" | tr -d '\r')" \
  == "[\"completed\",null,\"READY_FOR_CI\",\"$commit_h\",\"PASS\",\"$commit_h\",\"PASS\",\"merge\",\"CLOSED\"]" ]] \
  || fail "(h) final summary wrong: $(cat "$(file_of 71)")"
assert_clean 71

# (i) READY_FOR_CI -> prepare -> wait-ci failure: no merge, no complete.
expect 0 start 72 AUTO
expect 0 set 72 planApproval=auto-approved verification=READY_FOR_CI
new_head i
atomic_ci 0 prepare 66
commit_i="$(local_head)"
expect 0 set 72 commit=$commit_i commitCreated=true pr=12 prUrl=$url_a fullGate=CI_PENDING
pr_head="$commit_i" ci_conclusion=FAILURE
: >"$tmp/gh-calls"
atomic_ci 7 wait-ci 66 12 "$commit_i"
[[ "$(jq -r .result <<<"$out" | tr -d '\r')" == failure ]] || fail "(i) wait-ci must report failure: $out"
expect 0 set 72 fullGate=FAIL
expect 0 stop 72 ci_wait_failed
atomic_ci 7 merge 66 12
[[ "$(merge_calls)" == 0 ]] || fail "(i) a red CI check must never reach pr merge: $(cat "$tmp/gh-calls")"
expect 7 complete 72
[[ "$(jq -c '[.status,.stopReason,.verification,.fullGate,.fullGateHead,.gateResult,.closeResult]' "$(file_of 72)" | tr -d '\r')" \
  == '["stopped","ci_wait_failed","READY_FOR_CI","FAIL",null,null,null]' ]] \
  || fail "(i) final summary wrong: $(cat "$(file_of 72)")"
assert_clean 72
ci_conclusion=SUCCESS

# (j) CI green on head A, then the PR head moves to B: the old result is reset
# and not reused; wait-ci for B against the stale A snapshot is head_mismatch.
expect 0 start 73 AUTO
expect 0 set 73 planApproval=auto-approved verification=READY_FOR_CI
new_head j1
atomic_ci 0 prepare 66
commit_a="$(local_head)"
pr_head="$commit_a"
atomic_ci 0 wait-ci 66 12 "$commit_a"
expect 0 set 73 commit=$commit_a commitCreated=true pr=12 prUrl=$url_a fullGate=PASS fullGateHead=$commit_a fullGateSource=ci
expect 0 set 73 coreGate=PASS
expect 0 set 73 commit=$commit_a commitCreated=false
[[ "$(jq -c '[.fullGate,.fullGateHead,.fullGateSource,.coreGate]' "$(file_of 73)" | tr -d '\r')" == "[\"PASS\",\"$commit_a\",\"ci\",\"PASS\"]" ]] || fail "(j) the same head must keep the full and core gates"
new_head j2
atomic_ci 0 prepare 66
commit_b="$(local_head)"
[[ "$commit_b" != "$commit_a" ]] || fail "(j) prepare must create a new head"
expect 0 set 73 commit=$commit_b commitCreated=true
[[ "$(jq -c '[.commit,.fullGate,.fullGateHead,.fullGateSource,.coreGate]' "$(file_of 73)" | tr -d '\r')" == "[\"$commit_b\",\"CI_PENDING\",null,null,null]" ]] \
  || fail "(j) a new head must reset the full and core gates: $(cat "$(file_of 73)")"
: >"$tmp/gh-calls"
atomic_ci 7 wait-ci 66 12 "$commit_b"
[[ "$(jq -c '[.result,.expectedHead,.head]' <<<"$out" | tr -d '\r')" == "[\"head_mismatch\",\"$commit_b\",\"$commit_a\"]" ]] \
  || fail "(j) wait-ci on a stale snapshot must be head_mismatch: $out"
atomic_ci 7 gate 66 12
atomic_ci 7 merge 66 12
[[ "$(merge_calls)" == 0 ]] || fail "(j) a stale CI result must never reach pr merge"
expect 0 set 73 closeResult=CLOSED
expect 7 complete 73
# A full gate bound to another head than the recorded commit never completes.
expect 0 set 73 fullGate=PASS fullGateHead=$commit_a
expect 7 complete 73
expect 0 set 73 fullGate=PASS fullGateHead=$commit_b
expect 0 complete 73
assert_clean 73

# (k) Local fallback without a named CI check: wait-ci is not_configured and
# the local full gate (verification PASS) completes without fullGate.
ci_check=""
expect 0 start 74 AUTO
expect 0 set 74 planApproval=auto-approved verification=PASS
new_head k
atomic_ci 0 prepare 66
commit_k="$(local_head)"
pr_head="$commit_k"
: >"$tmp/gh-calls"
atomic_ci 3 wait-ci 66 12 "$commit_k"
[[ "$out" == '{"result":"not_configured","ciCheck":null}' ]] || fail "(k) wait-ci without a check must be not_configured: $out"
[[ ! -s "$tmp/gh-calls" ]] || fail "(k) not_configured wait-ci must not call gh"
expect 0 set 74 commit=$commit_k commitCreated=true pr=12 prUrl=$url_a
atomic_ci 0 gate 66 12
expect 0 set 74 gateResult=PASS
atomic_ci 0 merge 66 12
expect 0 set 74 mergeStrategy=merge mergedAt=2026-10-06T12:34:56Z closeResult=CLOSED
expect 0 complete 74
[[ "$(jq -c '[.status,.verification,.fullGate,.fullGateHead,.closeResult]' "$(file_of 74)" | tr -d '\r')" == '["completed","PASS",null,null,"CLOSED"]' ]] \
  || fail "(k) final summary wrong: $(cat "$(file_of 74)")"
# READY_FOR_CI never completes on a local result alone.
expect 0 set 74 verification=READY_FOR_CI
expect 7 complete 74
assert_clean 74

# ------------------------------------------------------- timing scenarios

# assert_durations <issue>: every finished/aborted phase and attempt has
# start <= finish, durationMs >= 0 equal to the ISO difference, and lies
# within total (only ordering and >= 0, never absolute speed).
assert_durations() {
  jq -e '
    def exact: .durationMs == ([0, ((.finishedAt | fromdateiso8601) - (.startedAt | fromdateiso8601)) * 1000] | max);
    .timings as $t
    | all($t | to_entries[] | select(.value | type == "object") | .value | select(.state == "finished" or .state == "aborted");
        .startedAt <= .finishedAt and .durationMs >= 0 and (if (.attempts // []) | length > 0 then true else exact end)
        and .startedAt >= $t.total.startedAt
        and (if $t.total.finishedAt then .finishedAt <= $t.total.finishedAt else true end))
    and all($t.acceptanceVerification.attempts[], $t.fix.attempts[] | select(.state != "running"); .startedAt <= .finishedAt and exact)
  ' "$(file_of "$1")" >/dev/null || fail "issue $1: durations inconsistent: $(tj "$1" .timings)"
}

# (d) Successful single-mode AUTO run: packagePlanning and integration
# skipped, every executed phase timed, total finished on complete.
expect 0 start 41 AUTO
expect 0 timing 41 start preflight at=2020-02-01T08:00:00Z
expect 0 timing 41 finish preflight at=2020-02-01T08:00:05Z
expect 0 timing 41 start selection at=2020-02-01T08:00:05Z
expect 0 timing 41 finish selection at=2020-02-01T08:00:20Z
expect 0 timing 41 start planning at=2020-02-01T08:00:20Z
expect 0 timing 41 finish planning at=2020-02-01T08:05:00Z
expect 0 set 41 planApproval=auto-approved
expect 0 timing 41 skip packagePlanning
expect 0 timing 41 start implementation at=2020-02-01T08:05:00Z
expect 0 timing 41 finish implementation at=2020-02-01T08:30:00Z
expect 0 timing 41 skip integration
expect 0 timing 41 start acceptanceVerification 1 at=2020-02-01T08:30:00Z
expect 0 timing 41 finish acceptanceVerification 1 at=2020-02-01T08:40:00Z
expect 0 set 41 verification=PASS
expect 0 timing 41 skip fix
expect 0 timing 41 start ciWait at=2020-02-01T08:40:00Z
expect 0 timing 41 finish ciWait at=2020-02-01T08:50:00Z
expect 0 set 41 commit=$sha_a commitCreated=true pr=12 prUrl=$url_a gateResult=PASS
expect 0 timing 41 start merge at=2020-02-01T08:50:00Z
expect 0 timing 41 finish merge at=2020-02-01T08:50:30Z
expect 0 set 41 mergeStrategy=merge mergedAt=2020-02-01T08:50:30Z
expect 0 timing 41 start close at=2020-02-01T08:50:30Z
expect 0 timing 41 finish close at=2020-02-01T08:51:00Z
expect 0 set 41 closeResult=CLOSED
expect 0 complete 41
assert_timings 41
assert_durations 41
jq -e '.timings.total | .state == "finished" and .startedAt == "2020-02-01T08:00:00Z" and .finishedAt >= "2020-02-01T08:51:00Z" and .durationMs >= 0' \
  "$(file_of 41)" >/dev/null || fail "(d) total wrong: $(tj 41 .timings.total)"
[[ "$(tj 41 '[.timings | to_entries[] | select(.value | type == "object") | "\(.key)=\(.value.state)"]')" \
  == '["preflight=finished","selection=finished","planning=finished","packagePlanning=skipped","implementation=finished","integration=skipped","acceptanceVerification=finished","fix=skipped","ciWait=finished","merge=finished","close=finished","total=finished"]' ]] \
  || fail "(d) phase states wrong: $(tj 41 .timings)"
[[ "$(tj 41 '[.timings.preflight.durationMs, .timings.planning.durationMs, .timings.implementation.durationMs, .timings.packagePlanning.durationMs]')" == '[5000,280000,1500000,null]' ]] \
  || fail "(d) durations wrong: $(tj 41 .timings)"
[[ "$(tj 41 '[.status,.stopReason,.verification,.gateResult,.closeResult,.timings.abortedPhase]')" == '["completed",null,"PASS","PASS","CLOSED",null]' ]] \
  || fail "(d) ISSUE-029 projection wrong: $(tj 41 .)"

# (e) Fix loop: verifier attempt 1 FAIL, fix attempt 1, verifier attempt 2 PASS.
expect 0 start 42 AUTO
expect 0 timing 42 start implementation at=2020-03-01T09:00:00Z
expect 0 timing 42 finish implementation at=2020-03-01T09:10:00Z
expect 0 timing 42 start acceptanceVerification 1 at=2020-03-01T09:10:00Z
expect 0 timing 42 finish acceptanceVerification 1 at=2020-03-01T09:11:00Z
expect 0 set 42 verification=FAIL
expect 0 timing 42 start fix 1 at=2020-03-01T09:11:00Z
expect 0 timing 42 finish fix 1 at=2020-03-01T09:15:00Z
expect 0 timing 42 start acceptanceVerification 2 at=2020-03-01T09:15:00Z
expect 0 timing 42 finish acceptanceVerification 2 at=2020-03-01T09:15:30Z
expect 0 set 42 verification=PASS
assert_timings 42
assert_durations 42
[[ "$(tj 42 '.timings.acceptanceVerification | [(.attempts | map([.attempt,.state,.durationMs])), .durationMs, .startedAt, .finishedAt, .state]')" \
  == '[[[1,"finished",60000],[2,"finished",30000]],90000,"2020-03-01T09:10:00Z","2020-03-01T09:15:30Z","finished"]' ]] \
  || fail "(e) verifier attempts wrong: $(tj 42 .timings.acceptanceVerification)"
[[ "$(tj 42 '.timings.fix | [(.attempts | map([.attempt,.state,.durationMs])), .durationMs]')" == '[[[1,"finished",240000]],240000]' ]] \
  || fail "(e) fix attempts wrong: $(tj 42 .timings.fix)"
jq -e '.timings | all(.acceptanceVerification, .fix; .durationMs == (.attempts | map(.durationMs) | add))' "$(file_of 42)" >/dev/null \
  || fail "(e) aggregate must be the sum of the attempts"

# (f) BLOCKED stop during implementation: finished phases unchanged,
# implementation aborted, later phases not_run, repeated stop identical.
expect 0 start 43 AUTO
expect 0 timing 43 start preflight at=2020-04-01T07:00:00Z
expect 0 timing 43 finish preflight at=2020-04-01T07:00:10Z
expect 0 timing 43 start selection at=2020-04-01T07:00:10Z
expect 0 timing 43 finish selection at=2020-04-01T07:00:30Z
expect 0 timing 43 start planning at=2020-04-01T07:00:30Z
expect 0 timing 43 finish planning at=2020-04-01T07:03:00Z
expect 0 timing 43 skip packagePlanning
expect 0 timing 43 start implementation at=2020-04-01T07:03:00Z
before43="$(tj 43 '.timings | [.preflight,.selection,.planning,.packagePlanning]')"
expect 0 stop 43 implementation_blocked
[[ "$(tj 43 '.timings | [.preflight,.selection,.planning,.packagePlanning]')" == "$before43" ]] || fail "(f) stop must keep finished timings"
jq -e '.status == "stopped" and .stopReason == "implementation_blocked"
  and .timings.abortedPhase == "implementation"
  and (.timings.implementation | .state == "aborted" and .startedAt == "2020-04-01T07:03:00Z" and .finishedAt >= .startedAt and .durationMs >= 0)
  and (.timings.total | .state == "aborted" and .startedAt == "2020-04-01T07:00:00Z" and .durationMs >= 0)
  and ([.timings.integration, .timings.acceptanceVerification, .timings.fix, .timings.ciWait, .timings.merge, .timings.close] | all(.state == "not_run"))' \
  "$(file_of 43)" >/dev/null || fail "(f) stop timings wrong: $(tj 43 .timings)"
assert_timings 43
assert_durations 43
h="$(digest "$(file_of 43)")"
expect 0 stop 43 implementation_blocked
[[ "$(digest "$(file_of 43)")" == "$h" ]] || fail "(f) repeated stop must be byte-identical"
expect 3 timing 43 start implementation
[[ "$(digest "$(file_of 43)")" == "$h" ]] || fail "(f) restarting an aborted phase must be rejected"
# AUTO gate_failed during ciWait marks ciWait.
expect 0 start 44 AUTO
expect 0 timing 44 start acceptanceVerification 1 at=2020-04-02T07:00:00Z
expect 0 timing 44 finish acceptanceVerification 1 at=2020-04-02T07:05:00Z
expect 0 timing 44 start ciWait at=2020-04-02T07:05:00Z
expect 0 set 44 gateResult=FAIL
expect 0 stop 44 gate_failed
jq -e '.stopReason == "gate_failed" and .timings.abortedPhase == "ciWait" and .timings.ciWait.state == "aborted"
  and .timings.acceptanceVerification.state == "finished" and .timings.total.state == "aborted"' "$(file_of 44)" >/dev/null \
  || fail "(f) gate_failed timings wrong: $(tj 44 .timings)"
assert_timings 44

# (g) The same timing calls give the same timings under APPROVE and AUTO;
# the ISSUE-029 fields equal a run without timing calls.
for n in 45 46 47; do
  mode=AUTO; [[ $n == 45 || $n == 47 ]] && mode=APPROVE
  expect 0 start $n $mode
  expect 0 set $n planApproval=manual verification=PASS
  [[ $n == 47 ]] && continue
  expect 0 timing $n start planning at=2020-05-01T10:00:00Z
  expect 0 timing $n finish planning at=2020-05-01T10:02:00Z
  expect 0 timing $n skip packagePlanning
  expect 0 timing $n start implementation at=2020-05-01T10:02:00Z
  expect 0 timing $n finish implementation at=2020-05-01T10:20:00Z
  expect 0 timing $n start acceptanceVerification 1 at=2020-05-01T10:20:00Z
  expect 0 timing $n finish acceptanceVerification 1 at=2020-05-01T10:25:00Z
done
[[ "$(tj 45 '[.timings | paths]')" == "$(tj 46 '[.timings | paths]')" ]] || fail "(g) timing schema differs between APPROVE and AUTO"
[[ "$(tj 45 .timings)" == "$(tj 46 .timings)" ]] || fail "(g) timing values differ between APPROVE and AUTO"
[[ "$(tj 45 'del(.timings, .issue)')" == "$(tj 47 'del(.issue)')" ]] || fail "(g) timing calls must not change ISSUE-029 fields: $(tj 45 .)"
assert_timings 45
assert_timings 46
# APPROVE stops for the manual PR and resumes: total keeps its start.
expect 0 stop 45 awaiting_manual_pr
expect 0 stop 47 awaiting_manual_pr
[[ "$(tj 45 'del(.timings, .issue)')" == "$(tj 47 'del(.issue)')" ]] || fail "(g) stop must keep ISSUE-029 fields: $(tj 45 .)"
jq -e '.timings.abortedPhase == null and .timings.total.state == "aborted" and .timings.total.startedAt == "2020-05-01T10:00:00Z"' "$(file_of 45)" >/dev/null \
  || fail "(g) manual-PR stop timings wrong: $(tj 45 .timings)"
expect 0 ensure 45 APPROVE
expect 0 timing 45 start ciWait at=2020-05-02T09:00:00Z
jq -e '.timings.total | .state == "running" and .startedAt == "2020-05-01T10:00:00Z" and .finishedAt == null and .durationMs == null' "$(file_of 45)" >/dev/null \
  || fail "(g) resume must keep total.startedAt: $(tj 45 .timings.total)"
[[ "$(tj 45 '[.timings | paths]')" == "$(tj 46 '[.timings | paths]')" ]] || fail "(g) timing schema must not change on resume"
assert_timings 45
assert_durations 45

# --------------------------------------------------------- metric contract

metric_keys='["schema","waitRounds","devServerStarts","fullGateRuns","fullGateFailures","diagnosticFullGateRuns","roleFullGateRuns","focusedTestRuns","usageLimitPauses","usageLimitResumes","criteriaPassed","criteriaTotal"]'
blank_metrics='{"schema":1,"waitRounds":0,"devServerStarts":0,"fullGateRuns":0,"fullGateFailures":0,"diagnosticFullGateRuns":0,"roleFullGateRuns":0,"focusedTestRuns":0,"usageLimitPauses":0,"usageLimitResumes":0,"criteriaPassed":0,"criteriaTotal":0}'

expect 3 metric 63 add waitRounds
[[ "$out" == '{"error":"no_summary"}' && ! -e "$(file_of 63)" ]] || fail "metric without summary must match set"

# A run with no metric call retains the pinned schema-2 bytes and key order.
expect 0 start 60 AUTO
assert_keys 60
cp "$(file_of 60)" "$tmp/no-metric"
expect 0 show 60
same_bytes "$(file_of 60)" "$tmp/no-metric" || fail "show without metrics changed the summary"
[[ "$(tj 60 'has("metrics")')" == false ]] || fail "fresh summary must omit metrics"

expect 0 metric 60 add waitRounds
[[ "$(tj 60 .metrics)" == "${blank_metrics/\"waitRounds\":0/\"waitRounds\":1}" ]] || fail "first metric must create ordered zero counters and add one"
[[ "$(tj 60 'keys_unsorted')" == "${keys%]},\"metrics\"]" ]] || fail "metrics must follow closeResult without timings"
[[ "$(tj 60 '.metrics | keys_unsorted')" == "$metric_keys" ]] || fail "metric keys out of order"
[[ "$out" == "$(tj 60 .)" ]] || fail "metric must print one compact JSON line"
expect 0 metric 60 add waitRounds 4
[[ "$(tj 60 .metrics.waitRounds)" == 5 ]] || fail "add n must increment"
expect 0 metric 60 add waitRounds 0
[[ "$(tj 60 .metrics.waitRounds)" == 5 ]] || fail "add zero must keep the value"
for counter in devServerStarts fullGateRuns fullGateFailures roleFullGateRuns focusedTestRuns usageLimitPauses usageLimitResumes; do
  expect 0 metric 60 add "$counter" 2
  [[ "$(tj 60 ".metrics.$counter")" == 2 ]] || fail "$counter add failed"
done
expect 0 metric 60 add diagnosticFullGateRuns
expect 0 metric 60 add diagnosticFullGateRuns 2
[[ "$(tj 60 '[.metrics.diagnosticFullGateRuns,.metrics.fullGateRuns,.metrics.fullGateFailures]')" == '[3,2,2]' ]] \
  || fail "diagnostic runs must not increment gating full-gate counters"
expect 0 metric 60 set criteriaPassed 3
expect 0 metric 60 set criteriaPassed 1
expect 0 metric 60 set criteriaTotal 5
[[ "$(tj 60 '[.metrics.criteriaPassed,.metrics.criteriaTotal]')" == '[1,5]' ]] || fail "set must overwrite criteria counters"
[[ "$(tj 60 '[.metrics.usageLimitPauses,.metrics.usageLimitResumes]')" == '[2,2]' ]] || fail "usage limit counters must be independent and additive"
cp "$(file_of 60)" "$tmp/valid-metrics"
for bad in 'add unknown 1' 'set unknown 1' 'set waitRounds 1' 'add criteriaPassed 1' \
  'increment waitRounds 1' 'add waitRounds -1' 'add waitRounds 1.5' 'add waitRounds x' \
  'set criteriaTotal -1' 'set criteriaTotal 1.5' 'set criteriaTotal x'; do
  run metric 60 $bad
  [[ $rc -eq 64 ]] || fail "metric '$bad' must exit 64, got $rc"
  same_bytes "$(file_of 60)" "$tmp/valid-metrics" || fail "invalid metric '$bad' changed the file"
done
for bad in 'metric 60' 'metric 60 add' 'metric 60 set criteriaTotal' 'metric 60 add waitRounds 1 extra'; do
  run $bad
  [[ $rc -eq 64 ]] || fail "'$bad' must exit 64, got $rc"
  same_bytes "$(file_of 60)" "$tmp/valid-metrics" || fail "invalid metric arity changed the file"
done
expect 64 metric 60 add waitRounds ''
same_bytes "$(file_of 60)" "$tmp/valid-metrics" || fail "empty add value changed the file"
expect 64 metric 60 set criteriaTotal ''
same_bytes "$(file_of 60)" "$tmp/valid-metrics" || fail "empty set value changed the file"
expect 0 show 60
[[ "$out" == "$(tj 60 .)" && "$(tj 60 .metrics.waitRounds)" == 5 ]] || fail "show must retain metrics"
expect 0 set 60 verification=PASS closeResult=CLOSED
expect 0 complete 60
[[ "$(tj 60 .metrics)" == "$(jq -c .metrics "$tmp/valid-metrics" | tr -d '\r')" ]] || fail "complete must retain metrics"

expect 0 start 61 AUTO
expect 0 timing 61 skip packagePlanning
expect 0 metric 61 add fullGateRuns 2
[[ "$(tj 61 'keys_unsorted')" == "${timed_keys%]},\"metrics\"]" ]] || fail "metrics must follow timings"
[[ "$(tj 61 '.metrics | keys_unsorted')" == "$metric_keys" ]] || fail "timed metric keys out of order"
expect 0 show 61
[[ "$(tj 61 .metrics.fullGateRuns)" == 2 && "$out" == "$(tj 61 .)" ]] || fail "show must print timed metrics"

expect 0 start 62 AUTO
expect 0 metric 62 set criteriaTotal 4
[[ "$(tj 62 .metrics)" == "${blank_metrics/\"criteriaTotal\":0/\"criteriaTotal\":4}" ]] || fail "set as first metric must initialize zero counters"
expect 0 stop 62 gate_failed
[[ "$(tj 62 .metrics.criteriaTotal)" == 4 ]] || fail "stop must retain metrics"

# A pre-upgrade metrics object remains readable. show is byte preserving; the
# next metric write fills both new keys with zero in the pinned order.
expect 0 start 64 AUTO
expect 0 metric 64 add waitRounds 3
jq -c 'del(.metrics.usageLimitPauses,.metrics.usageLimitResumes)' "$(file_of 64)" >"$tmp/old-summary"
cp "$tmp/old-summary" "$(file_of 64)"
expect 0 show 64
same_bytes "$(file_of 64)" "$tmp/old-summary" || fail "show must not migrate old metrics"
[[ "$out" == "$(cat "$tmp/old-summary")" ]] || fail "show must print existing summary without validation"
expect 0 metric 64 add usageLimitPauses
[[ "$(tj 64 '.metrics | keys_unsorted')" == "$metric_keys" ]] || fail "metric write must migrate old metric keys in order"
[[ "$(tj 64 '[.metrics.waitRounds,.metrics.usageLimitPauses,.metrics.usageLimitResumes]')" == '[3,1,0]' ]] || fail "metric write must treat absent counters as zero"

# ------------------------------------------- set rejection rules (issue 320)
# expect_set_rejection <issue> <jq field test> <pairs...>: exit 3, error first,
# the named rule/key, and the summary byte-identical.
expect_set_rejection() {
  local n="$1" test="$2"
  shift 2
  cp "$(file_of "$n")" "$tmp/before-rule"
  expect 3 set "$n" "$@"
  [[ "$out" == '{"error":"invalid_value",'* ]] || fail "set $* must print error first, got $out"
  jq -e ".error == \"invalid_value\" and ($test)" <<<"$out" >/dev/null || fail "set $* must satisfy $test, got $out"
  same_bytes "$(file_of "$n")" "$tmp/before-rule" || fail "rejected set $* changed the file"
}

# AC-3: fullGate=PASS without fullGateHead in the same call names the binding.
expect 0 start 120 AUTO
expect_set_rejection 120 '.rule == "fullGate_requires_fullGateHead"' fullGate=PASS
expect_set_rejection 120 '.rule == "fullGate_requires_fullGateHead"' fullGate=PASS "commit=$sha_a"
expect_set_rejection 120 '.rule == "fullGate_requires_fullGateHead"' fullGate=PASS verification=READY_FOR_CI
expect_set_rejection 120 '.key == "fullGateHead"' fullGate=PASS fullGateHead=abc

# AC-4: NOT_REQUIRED / selective without branchTarget=integration names the rule.
expect 0 start 121 AUTO
expect_set_rejection 121 '.rule == "selective_requires_integration"' fullGate=NOT_REQUIRED
expect_set_rejection 121 '.rule == "selective_requires_integration"' fullGateSource=selective branchTarget=release
expect_set_rejection 121 '.rule == "selective_requires_integration"' fullGate=NOT_REQUIRED fullGateSource=selective branchTarget=legacy

# Core-only NOT_REQUIRED accepts absent, legacy, and integration targets, but not release.
for target in absent legacy integration; do
  case "$target" in
    absent) n=125; expect 0 start "$n" AUTO; expect 0 set "$n" fullGate=NOT_REQUIRED fullGateSource=core ;;
    legacy) n=126; expect 0 start "$n" AUTO; expect 0 set "$n" fullGate=NOT_REQUIRED fullGateSource=core branchTarget=legacy ;;
    integration) n=127; expect 0 start "$n" AUTO; expect 0 set "$n" fullGate=NOT_REQUIRED fullGateSource=core branchTarget=integration ;;
  esac
  jq -e --arg target "$target" '.fullGate == "NOT_REQUIRED" and .fullGateSource == "core" and (if $target == "absent" then has("branchTarget") | not else .branchTarget == $target end)' "$(file_of "$n")" >/dev/null \
    || fail "core-only NOT_REQUIRED must be stored for $target"
done
expect 0 start 128 AUTO
expect_set_rejection 128 '.rule == "core_not_for_release"' fullGate=NOT_REQUIRED fullGateSource=core branchTarget=release
expect_set_rejection 127 '.rule == "core_not_for_release"' branchTarget=release
expect 0 set 128 fullGate=PASS fullGateHead=$sha_a fullGateSource=core branchTarget=release
[[ "$(field 128 fullGateSource)" == '"core"' ]] || fail "core source with a gating full gate must be accepted for release"

# AC-5: an invalid value names the key; unknown keys and pairs without = name a rule.
expect_set_rejection 121 '.key == "verification" and (keys | length) == 2' verification=MAYBE
expect_set_rejection 121 '.rule == "unknown_key" and (keys | length) == 2' foo=bar
[[ "$out" != *foo* ]] || fail "an unknown key must never be echoed, got $out"
expect_set_rejection 121 '.rule == "pair_requires_equals" and (keys | length) == 2' noequals

# The new fields are set-only: other commands keep the bare invalid_value.
expect 3 start 121 auto
[[ "$out" == '{"error":"invalid_value"}' ]] || fail "start must keep the bare invalid_value, got $out"

# AC-2: the verify.md and branch-policy calls are accepted on a fresh summary.
expect 0 start 122 AUTO
expect 0 set 122 verification=PASS
[[ "$(field 122 verification)" == '"PASS"' ]] || fail "verification=PASS must be stored"
expect 0 start 123 AUTO
expect 0 set 123 verification=PASS fullGate=NOT_REQUIRED fullGateSource=selective branchTarget=integration
jq -e '.fullGate == "NOT_REQUIRED" and .fullGateSource == "selective" and .branchTarget == "integration"' "$(file_of 123)" >/dev/null \
  || fail "the branch-policy NOT_REQUIRED set must be stored"

# AC-6: a simulated successful AUTO branch-policy run ends at complete.
expect 0 start 124 AUTO
expect 0 timing 124 start acceptanceVerification 1
expect 0 timing 124 finish acceptanceVerification 1
expect 0 set 124 verification=PASS branchTarget=integration
expect 0 set 124 "commit=$sha_a" pr=12 "prUrl=$url_a"
expect 0 set 124 gateResult=PASS fullGate=PASS "fullGateHead=$sha_a" fullGateSource=local
expect 0 set 124 mergeStrategy=squash mergedAt=2026-11-04T10:00:00Z
expect 0 set 124 closeResult=CLOSED
expect 0 complete 124
jq -e '.finalOutcome == "completed" and .verification == "PASS" and .branchTarget == "integration"' "$(file_of 124)" >/dev/null \
  || fail "the AUTO branch-policy run must complete: $(jq -c . "$(file_of 124)")"

# Fence: every mutating command runs fence_guard with its name as operation.
fence_sh="$plugin_root/scripts/attempt-fence.sh"
mint_token() { (cd "$repo" && bash "$fence_sh" mint "$1" "$2" --role issue-implementer) | jq -r .token | tr -d '\r'; }
rejects_of() { (cd "$repo" && bash "$fence_sh" rejects "$1") | tr -d '\r'; }
expect 0 start 130 AUTO
expect 0 set 130 verification=PASS closeResult=CLOSED
stale="$(mint_token 130 role-impl)"
current="$(mint_token 130 role-impl)"
before="$(digest "$(file_of 130)")"
fenced_calls=(
  'start 130 AUTO'
  'ensure 130 APPROVE'
  'set 130 replans=1'
  'stop 130 user_cancelled'
  'recover 130 role_crash'
  'unfulfillable 130 AC-1 reason=external_dependency evidence=reports/x.md detectedBy=acceptance-verifier attempts=2'
  'complete 130'
  'timing 130 start planning'
  'metric 130 add waitRounds'
)
for call in "${fenced_calls[@]}"; do
  read -r -a call_args <<<"$call"
  CLAUDE_ISSUE_ATTEMPT_FENCE="$stale" expect 5 "${call_args[@]}"
  jq -e --arg op "${call_args[0]}" '.error == "stale_attempt" and .reason == "STALE_ATTEMPT" and .operation == $op and .generation == 1 and .current == 2' <<<"$out" >/dev/null \
    || fail "stale '$call' must name its operation, got $out"
  [[ "$(digest "$(file_of 130)")" == "$before" ]] || fail "stale '$call' must leave the summary byte-identical"
done
[[ "$(rejects_of 130 | wc -l | tr -d ' ')" == "${#fenced_calls[@]}" ]] || fail "every refused call must be recorded: $(rejects_of 130)"

# show and classify stay unfenced: a stale token passes and records nothing.
CLAUDE_ISSUE_ATTEMPT_FENCE="$stale" expect 0 show 130
CLAUDE_ISSUE_ATTEMPT_FENCE="$stale" expect 0 classify 130 user_cancelled
[[ "$(rejects_of 130 | wc -l | tr -d ' ')" == "${#fenced_calls[@]}" ]] || fail "show and classify must not be fenced"

# A failed guard refuses as well, whatever its exit code; nothing is written.
CLAUDE_ISSUE_ATTEMPT_FENCE="role-impl" expect 64 set 130 replans=1
CLAUDE_ISSUE_ATTEMPT_FENCE="other-ctx:1:x" expect 3 set 130 replans=1
[[ "$out" == '{"error":"no_chain"}' ]] || fail "an unknown context must report no_chain, got $out"
[[ "$(digest "$(file_of 130)")" == "$before" ]] || fail "a failed guard must leave the summary byte-identical"

# A stale attempt never creates the file either.
mint_token 131 role-impl >/dev/null
stale_131="$(mint_token 131 role-impl | sed 's/:2:.*/:1:gone/')"
CLAUDE_ISSUE_ATTEMPT_FENCE="$stale_131" expect 5 start 131 AUTO
CLAUDE_ISSUE_ATTEMPT_FENCE="$stale_131" expect 5 ensure 131 AUTO
[[ ! -e "$(file_of 131)" ]] || fail "a stale start must not create the summary"

# The current token and an unset variable behave alike, complete included.
CLAUDE_ISSUE_ATTEMPT_FENCE="$current" expect 0 set 130 replans=1
[[ "$(field 130 replans)" == 1 ]] || fail "the current token must write"
CLAUDE_ISSUE_ATTEMPT_FENCE="$current" expect 0 complete 130
[[ "$(field 130 status)" == '"completed"' ]] || fail "the current token must complete"
expect 0 set 130 replans=2
[[ "$(field 130 replans)" == 2 ]] || fail "an unset variable must keep the unfenced behaviour"

echo "test-workflow-summary.sh: all tests passed"
