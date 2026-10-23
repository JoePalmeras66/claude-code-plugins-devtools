#!/usr/bin/env bash
# Focused file-backed verification loop and role stall coverage; no Herdr.
set -euo pipefail
trap 'echo "test-verify-recovery: failed at line $LINENO" >&2' ERR
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
chain="$plugin_root/scripts/verify-recovery.sh"
role_chain="$plugin_root/scripts/role-recovery.sh"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
bash -n "$chain"
tmp="$(fixture_tmpdir verify-recovery-test)"
trap 'rm -rf "$tmp"' EXIT
repo="$tmp/repo"
mkdir -p "$repo"
git -C "$repo" init -q
wf="$repo/.claude/worktrees/workflow/issue-9"
mkdir -p "$wf/plan"
issue_file="$wf/issue.json"
matrix="$wf/plan/acceptance-matrix.md"
state_file="$wf/recovery/verify-loop.json"
body=$'## Acceptance criteria\n- [ ] One\n- [ ] Two\n- [ ] Three\n- [ ] Four\n- [ ] Five\n- [ ] Six\n- [ ] Seven\n## Tests / Verification\n- Run checks'
jq -cn --arg body "$body" '{body:$body}' >"$issue_file"
printf '%s\n' '| Criterion | Test |' '| AC-1 | check |' >"$matrix"
run() {
  set +e
  (cd "$repo" && bash "$1" "${@:2}") >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(tr -d '\r' <"$tmp/out")"
  err="$(tr -d '\r' <"$tmp/err")"
}
assert() { [[ "$1" == "$2" ]] || { echo "expected $2, got $1: $out $err" >&2; exit 1; }; }
begin() {
  run "$chain" begin 9; assert "$rc" 0
  jq -e '.schema==1 and .criteriaCount==7 and .expect=="verify" and .fixAttempts==0 and .escalated==false' <<<"$out" >/dev/null
}
next() { run "$chain" next 9 --event "$1" "${@:2}"; }
expect_action() {
  local event="$1" code="$2" action="$3" stop="$4" signal="$5"
  shift 5
  next "$event" "$@"; assert "$rc" "$code"
  jq -e --arg a "$action" --arg stop "$stop" --arg sig "$signal" \
    '.action==$a and (.stopReason // "")==$stop and (.signal // "")==$sig and .class!=null' <<<"$out" >/dev/null \
    || { echo "bad decision: $out" >&2; exit 1; }
}
pass() { expect_action pass 0 complete '' '' --criteria 7/0/0; }

run "$chain" show 9; assert "$rc" 3; assert "$out" '{"error":"no_chain"}'
run "$chain" next 9 --event fail; assert "$rc" 3
run "$chain" begin; assert "$rc" 64
run "$chain" next 9 --event nonsense; assert "$rc" 64
for knob in CLAUDE_ISSUE_MAX_FIX_ATTEMPTS CLAUDE_ISSUE_MAX_VERIFIER_RETRIES CLAUDE_ISSUE_MAX_ENV_RECOVERIES CLAUDE_ISSUE_MAX_FIX_REPLANS; do
  for bad in 0 x; do
    export "$knob=$bad"
    run "$chain" begin 9; assert "$rc" 4; assert "$out" '{"error":"invalid_configuration"}'
  done
  unset "$knob"
done
mv "$matrix" "$tmp/matrix-saved"
run "$chain" begin 9; assert "$rc" 3; assert "$out" '{"error":"missing_input"}'
mv "$tmp/matrix-saved" "$matrix"

begin
run "$chain" show 9; assert "$rc" 0
jq -e '.events==[] and (.acceptanceDigest|length)==64' <<<"$out" >/dev/null
expect_action no_verdict 0 verify '' ''
pass
next fail; assert "$rc" 3; assert "$out" '{"error":"invalid_transition"}'

# The fifth FAIL consumes the fifth fix slot and requests the first replan.
begin
for i in 1 2 3 4; do
  expect_action fail 0 fix '' ''
  jq -e --argjson i "$i" '.attempt==$i and .useFallback==false' <<<"$out" >/dev/null
  expect_action fix_ready 0 verify '' ''
done
expect_action fail 0 replan '' ''
jq -e '.replan==1' <<<"$out" >/dev/null
expect_action replan_ready 0 fix '' ''
expect_action fix_ready 0 verify '' ''
pass

begin
expect_action fail 0 fix '' ''
expect_action fix_blocked 0 fix '' ''
jq -e '.useFallback==false' <<<"$out" >/dev/null
expect_action fix_blocked 0 fix '' ''
jq -e '.useFallback==true' <<<"$out" >/dev/null
expect_action fix_blocked 0 replan '' ''
expect_action replan_ready 0 fix '' ''
expect_action fix_ready 0 verify '' ''
pass

begin
expect_action dev_server_failed 0 recover_environment '' ''
expect_action blocked 0 recover_environment '' '' --blocker-type ENVIRONMENT
pass
begin
expect_action blocked 0 recover_environment '' '' --blocker-type DEPENDENCY
expect_action blocked 0 recover_environment '' '' --blocker-type ENVIRONMENT
expect_action blocked 7 fail verification_blocked '' --blocker-type ENVIRONMENT
begin
expect_action dev_server_failed 0 recover_environment '' ''
expect_action dev_server_failed 0 recover_environment '' ''
expect_action dev_server_failed 7 fail dev_server_failed ''

begin
expect_action blocked 0 escalate '' '' --blocker-type ACCEPTANCE_UNFULFILLABLE --criterion AC-3 --reason not_verifiable
jq -e '.criterion=="AC-3" and .reason=="not_verifiable" and .class=="ACCEPTANCE_UNFULFILLABLE"' <<<"$out" >/dev/null
next blocked --blocker-type ACCEPTANCE_UNFULFILLABLE --criterion AC-3 --reason not_verifiable
assert "$rc" 3; assert "$out" '{"error":"invalid_transition"}'
jq -e '.escalated==true and (.events|length)==1' "$state_file" >/dev/null
for args in 'AC-9 not_verifiable' 'AC-03 not_verifiable' 'AC-3 missing' 'AC-3 transient_retries_exhausted'; do
  read -r criterion reason <<<"$args"
  begin
  if [[ "$reason" == missing ]]; then
    expect_action blocked 0 verify '' '' --blocker-type ACCEPTANCE_UNFULFILLABLE --criterion "$criterion"
  else
    expect_action blocked 0 verify '' '' --blocker-type ACCEPTANCE_UNFULFILLABLE --criterion "$criterion" --reason "$reason"
  fi
done
begin; expect_action blocked 0 verify '' ''
begin; expect_action blocked 0 verify '' '' --blocker-type RUNTIME
begin; expect_action blocked 0 verify '' '' --blocker-type UNKNOWN
begin; expect_action blocked 0 recover_environment '' '' --blocker-type DEPENDENCY
begin; expect_action blocked 0 verify '' '' --blocker-type RUNTIME
expect_action blocked 0 verify '' '' --blocker-type RUNTIME
expect_action blocked 7 fail verification_blocked transient_retries_exhausted --blocker-type RUNTIME
begin
expect_action no_verdict 0 verify '' ''
expect_action no_verdict 0 verify '' ''
expect_action no_verdict 7 fail verifier_no_verdict transient_retries_exhausted

# Replan failures stop technically unless the criterion and taxonomy reason are valid.
begin
for i in 1 2 3 4; do
  expect_action fail 0 fix '' ''
  expect_action fix_ready 0 verify '' ''
done
expect_action fail 0 replan '' ''
expect_action replan_blocked 7 fail plan_blocked ''
begin
for i in 1 2 3 4; do
  expect_action fail 0 fix '' ''
  expect_action fix_ready 0 verify '' ''
done
expect_action fail 0 replan '' ''
expect_action replan_blocked 0 escalate '' '' --blocker-type ACCEPTANCE_UNFULFILLABLE --criterion AC-3 --reason not_verifiable
begin
for i in 1 2 3 4; do
  expect_action fail 0 fix '' ''
  expect_action fix_ready 0 verify '' ''
done
expect_action fail 0 replan '' ''
expect_action replan_ready 0 fix '' ''
for i in 1 2 3 4; do
  expect_action fix_ready 0 verify '' ''
  expect_action fail 0 fix '' ''
done
expect_action fix_ready 0 verify '' ''
expect_action fail 7 fail fix_limit_reached ''
begin
expect_action fail 0 fix '' ''
next pass --criteria 7/0/0; assert "$rc" 3; assert "$out" '{"error":"invalid_transition"}'
expect_action fix_ready 0 verify '' ''
for counts in 6/0/0 7/1/0 7/0/1; do
  begin; expect_action pass 7 fail verification_blocked acceptance_integrity_violation --criteria "$counts"
done
begin
printf 'weakened\n' >>"$matrix"
expect_action pass 7 fail verification_blocked acceptance_integrity_violation --criteria 7/0/0
sed -i '$d' "$matrix"
begin
jq '.body |= sub("Seven"; "Changed")' "$issue_file" >"$tmp/changed.json"
mv "$tmp/changed.json" "$issue_file"
expect_action pass 7 fail verification_blocked acceptance_integrity_violation --criteria 7/0/0

for ctx in role-verify role-fix; do
  run "$role_chain" begin 9 "$ctx" --role "$ctx"; assert "$rc" 0
  run "$role_chain" next 9 "$ctx" --event stalled; assert "$rc" 0
  jq -e '.action=="restart"' <<<"$out" >/dev/null
  run "$role_chain" next 9 "$ctx" --event stalled; assert "$rc" 0
  jq -e '.action=="fallback"' <<<"$out" >/dev/null
  run "$role_chain" next 9 "$ctx" --event stalled; assert "$rc" 7
  jq -e '.action=="fail" and .stopReason=="stalled"' <<<"$out" >/dev/null
done

criteria_fixture() {
  local fixture_wf="$repo/.claude/worktrees/workflow/issue-$1"
  mkdir -p "$fixture_wf/plan"
  jq -cn --arg body "$2" '{body:$body}' >"$fixture_wf/issue.json"
  printf '%s\n' '| Criterion | Test |' '| AC-1 | check |' >"$fixture_wf/plan/acceptance-matrix.md"
}

criteria_fixture 10 $'## Akzeptanzkriterien\n- AC-1: a\n- AC-2: b\n- AC-3: c\n- AC-4: d\n- AC-5: e\n- AC-6 (nach dem Merge, manuell): f'
run "$chain" begin 10; assert "$rc" 0
jq -e '.criteriaCount==6' <<<"$out" >/dev/null

criteria_fixture 11 $'## Acceptance criteria\n- [ ] One\n- [x] Two\n* [X] Three'
run "$chain" begin 11; assert "$rc" 0
jq -e '.criteriaCount==3' <<<"$out" >/dev/null

criteria_fixture 12 $'## Acceptance criteria\n- [ ] AC-1: a\n- [x] AC-2: b'
run "$chain" begin 12; assert "$rc" 0
jq -e '.criteriaCount==2' <<<"$out" >/dev/null

criteria_fixture 13 $'## Acceptance criteria\n- [ ] A\n- AC-2: b\n- [x] AC-3: c\n- note\n1. AC-4\n### Notes\n- AC-9: x'
run "$chain" begin 13; assert "$rc" 0
jq -e '.criteriaCount==3' <<<"$out" >/dev/null

criteria_fixture 14 $'## Acceptance criteria\nOnly prose appears here.\n- note'
run "$chain" begin 14; assert "$rc" 3; assert "$out" '{"error":"missing_input"}'

criteria_fixture 15 $'## Summary\n- AC-1: outside a criteria section'
run "$chain" begin 15; assert "$rc" 3; assert "$out" '{"error":"missing_input"}'

echo 'test-verify-recovery: ok'
