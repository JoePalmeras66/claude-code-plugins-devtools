#!/usr/bin/env bash
# Contract tests for failure-taxonomy.json and workflow-summary.sh.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
summary_sh="$plugin_root/scripts/workflow-summary.sh"
taxonomy="$plugin_root/failure-taxonomy.json"
command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; exit 1; }

tmp="$(fixture_tmpdir failure-taxonomy-test)"
trap 'rm -rf "$tmp"' EXIT
repo="$tmp/repo"
mkdir -p "$repo"
git -C "$repo" init -q

passed=0 failed=0 next_issue=100
out='' rc=0
pass() { passed=$((passed + 1)); }
fail() { printf 'FAIL %s: %s\n' "$1" "$2" >&2; failed=$((failed + 1)); }
check() {
  local name="$1" expected="$2" actual="$3"
  if [[ "$actual" == "$expected" ]]; then pass; else fail "$name" "expected $expected, got $actual"; fi
}
new_issue() { issue=$next_issue; next_issue=$((next_issue + 1)); }
file_of() { printf '%s/.claude/worktrees/workflow/issue-%s/workflow-summary.json' "$repo" "$1"; }
dir_of() { printf '%s/.claude/worktrees/workflow/issue-%s' "$repo" "$1"; }
run() {
  set +e
  (cd "$repo" && bash "$summary_sh" "$@") >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(tr -d '\r' <"$tmp/out")"
}
expect_exit() {
  local name="$1" want="$2"
  shift 2
  run "$@"
  check "$name exit" "$want" "$rc"
}
expect_json() { check "$1 output" "$2" "$out"; }
snapshot() { cp "$(file_of "$1")" "$tmp/before"; }
unchanged() {
  if cmp -s "$tmp/before" "$(file_of "$1")"; then pass; else fail "$2 bytes" 'summary changed'; fi
}
absent() {
  if [[ ! -e "$(file_of "$1")" ]]; then pass; else fail "$2 absent" 'summary was created'; fi
}
field() { jq -c "$2" "$(file_of "$1")" | tr -d '\r'; }
tax() { jq -c "$1" "$taxonomy" | tr -d '\r'; }

# Literal contract. These lists are independent of the taxonomy being checked.
classes=(ACCEPTANCE_UNFULFILLABLE AUTO_PRECONDITION_FAILED AUTO_RECOVERABLE AUTO_TECHNICAL_FAILED IMPLEMENTATION_DEFECT VERIFICATION_DEFECT CI_DEFECT RUNTIME_TRANSIENT STALLED USER_DECISION)
stops=(
  awaiting_manual_pr:USER_DECISION awaiting_manual_merge:USER_DECISION plan_rejected:USER_DECISION user_cancelled:USER_DECISION
  acceptance_unfulfillable:ACCEPTANCE_UNFULFILLABLE
  full_gate_missing:AUTO_PRECONDITION_FAILED invalid_configuration:AUTO_PRECONDITION_FAILED preflight_failed:AUTO_PRECONDITION_FAILED wrong_base:AUTO_PRECONDITION_FAILED integration_evidence_missing:AUTO_PRECONDITION_FAILED
  plan_blocked:AUTO_TECHNICAL_FAILED planner_budget_exhausted:AUTO_TECHNICAL_FAILED work_packages_blocked:AUTO_TECHNICAL_FAILED
  replan_budget_exhausted:AUTO_TECHNICAL_FAILED prepare_failed:AUTO_TECHNICAL_FAILED ledger_corrupt:AUTO_TECHNICAL_FAILED merge_failed:AUTO_TECHNICAL_FAILED
  merge_unconfirmed:AUTO_TECHNICAL_FAILED close_skipped:AUTO_TECHNICAL_FAILED close_blocked:AUTO_TECHNICAL_FAILED
  close_no_verdict:AUTO_TECHNICAL_FAILED runtime_dialog:AUTO_TECHNICAL_FAILED
  runtime_invariant:AUTO_TECHNICAL_FAILED ci_recovery_exhausted:AUTO_TECHNICAL_FAILED
  implementation_blocked:IMPLEMENTATION_DEFECT merger_blocked:IMPLEMENTATION_DEFECT merge_repair_exhausted:IMPLEMENTATION_DEFECT
  fix_blocked:IMPLEMENTATION_DEFECT fix_limit_reached:IMPLEMENTATION_DEFECT
  dev_server_failed:VERIFICATION_DEFECT verification_blocked:VERIFICATION_DEFECT
  gate_failed:CI_DEFECT ci_wait_failed:CI_DEFECT ci_unavailable:CI_DEFECT
  runtime_failure:RUNTIME_TRANSIENT verifier_no_verdict:RUNTIME_TRANSIENT stalled:STALLED
)
signals=(
  stale_attempt:AUTO_RECOVERABLE
  runtime_missing:RUNTIME_TRANSIENT provider_outage:RUNTIME_TRANSIENT github_transient:RUNTIME_TRANSIENT transient_retries_exhausted:RUNTIME_TRANSIENT
  timeout:STALLED wait_budget_exceeded:STALLED stall_budget_exceeded:STALLED recovery_deadline_exceeded:STALLED
  ci_failure:CI_DEFECT head_drift:CI_DEFECT base_drift:CI_DEFECT review_changes:CI_DEFECT merge_conflict:IMPLEMENTATION_DEFECT
  acceptance_integrity_violation:VERIFICATION_DEFECT
  close_failure:AUTO_TECHNICAL_FAILED unknown_runtime_state:AUTO_TECHNICAL_FAILED
)
reasons=(contradicts_criterion contradicts_repository_constraint requires_unavailable_capability not_verifiable)
roles=(issue-planner acceptance-verifier)

check 'class keys' "$(printf '%s\n' "${classes[@]}" | sort | jq -Rsc 'split("\n")[:-1]' | tr -d '\r')" "$(tax '.classes | keys')"
for class in "${classes[@]}"; do
  terminal=true outcome=technical-failed modes='["APPROVE","AUTO"]'
  case "$class" in
    ACCEPTANCE_UNFULFILLABLE) outcome=acceptance-unfulfillable ;;
    AUTO_PRECONDITION_FAILED) outcome=precondition-failed ;;
    AUTO_RECOVERABLE) terminal=false; outcome=null ;;
    USER_DECISION) outcome=handed-off; modes='["APPROVE"]' ;;
  esac
  [[ "$outcome" == null ]] || outcome="\"$outcome\""
  check "class $class" "[$terminal,$outcome,$modes]" "$(tax ".classes.$class | [.terminal,.finalOutcome,.modes]")"
done

expected_stops="$(printf '%s\n' "${stops[@]}" | jq -Rsc 'split("\n")[:-1] | map(split(":") | {key:.[0],value:.[1]}) | from_entries' | tr -d '\r')"
check 'stop reason mapping' "$expected_stops" "$(tax '.stopReasons')"
check 'stop reason count' 37 "$(tax '.stopReasons | length')"
check 'provider exhaustion is not a stop reason' false "$(tax '.stopReasons | has("provider_exhausted")')"
check 'circuit open is not a signal' false "$(tax '.technicalSignals | has("circuit_open")')"
check 'stop values valid' true "$(tax '. as $t | all(.stopReasons[]; . as $c | ($t.classes | has($c)) and $c != "AUTO_RECOVERABLE")')"
duplicates="$(sed -n '/"stopReasons"[[:space:]]*:/,/^[[:space:]]*},/p' "$taxonomy" | grep -E '^[[:space:]]*"[a-z_]+"[[:space:]]*:' | sed -E 's/^[[:space:]]*"([a-z_]+)"[[:space:]]*:.*/\1/' | sort | uniq -d | tr -d '\r')"
check 'duplicate raw stop keys' '' "$duplicates"
check 'recover classes' '["AUTO_RECOVERABLE","STALLED"]' "$(tax '.recoverClasses')"
check 'verification blocker types' '{"ENVIRONMENT":"VERIFICATION_DEFECT","RUNTIME":"RUNTIME_TRANSIENT","DEPENDENCY":"VERIFICATION_DEFECT","ACCEPTANCE_UNFULFILLABLE":"ACCEPTANCE_UNFULFILLABLE"}' "$(tax '.verificationBlockerTypes')"
check 'verification blocker values valid' true "$(tax '. as $t | all(.verificationBlockerTypes[]; . as $c | $t.classes | has($c))')"
expected_signals="$(printf '%s\n' "${signals[@]}" | jq -Rsc 'split("\n")[:-1] | map(split(":") | {key:.[0],value:.[1]}) | from_entries' | tr -d '\r')"
check 'technical signal mapping' "$expected_signals" "$(tax '.technicalSignals')"
check 'unfulfillable reasons' '["contradicts_criterion","contradicts_repository_constraint","requires_unavailable_capability","not_verifiable"]' "$(tax '.unfulfillableReasons')"
check 'reason/signal disjoint' true "$(tax '. as $t | all(.unfulfillableReasons[]; . as $r | $t.technicalSignals | has($r) | not)')"
check 'detectedBy' '["issue-planner","acceptance-verifier"]' "$(tax '.detectedBy')"

# Browser reason codes: an exact, unique list that matches the reason-code
# table of browser-runtime.md and never collides with another taxonomy code.
browser_doc="$plugin_root/browser-runtime.md"
browser_reasons=(CHROME_EXTENSION_NOT_INSTALLED CHROME_EXTENSION_UNREACHABLE_FROM_HERDR_PANE CHROME_TOOL_DISCOVERY_FAILED CHROME_SITE_ACCESS_BLOCKED CHROME_PROFILE_SESSION_MISMATCH BROWSER_RUNTIME_UNSUPPORTED)
check 'top-level keys' '["browserReasons","classes","detectedBy","recoverClasses","schema","stopReasons","technicalSignals","unfulfillableReasons","verificationBlockerTypes"]' "$(tax 'keys')"
check 'browser reasons type' true "$(tax '.browserReasons | type == "array" and length > 0 and all(.[]; type == "string" and test("^[A-Z][A-Z_]*$"))')"
check 'browser reasons' "$(printf '%s\n' "${browser_reasons[@]}" | jq -Rsc 'split("\n")[:-1]' | tr -d '\r')" "$(tax '.browserReasons')"
check 'browser reasons unique' true "$(tax '.browserReasons | length == (unique | length)')"
check 'browser reasons disjoint' true "$(tax '. as $t | all(.browserReasons[]; . as $r | ($t.stopReasons | has($r) | not) and ($t.technicalSignals | has($r) | not) and ($t.classes | has($r) | not) and ($t.verificationBlockerTypes | has($r) | not) and ($t.unfulfillableReasons | index($r) == null))')"
for code in "${browser_reasons[@]}"; do
  rows="$(grep -cE "^\| \`$code\` \|" "$browser_doc" | tr -d '\r' || true)"
  check "browser reason $code documented" 1 "$rows"
done
doc_codes="$(sed -n '/^## Reason codes/,$p' "$browser_doc" | grep -oE '^\| `[A-Z_]+` \|' | sed -E 's/^\| `([A-Z_]+)` \|$/\1/' | jq -Rsc 'split("\n")[:-1]' | tr -d '\r')"
check 'browser reason table matches taxonomy' "$(tax '.browserReasons')" "$doc_codes"
if grep -qE 'cc-msg-|MESSAGING_TOKEN=|SESSION_ID=|SOCKET=' "$browser_doc"; then fail 'browser runtime doc secrets' 'secret value pattern found'; else pass; fi

for row in "${stops[@]}"; do
  code=${row%%:*} class=${row#*:}
  expect_exit "classify $code" 0 classify 1 "$code"
  expect_json "classify $code" "{\"code\":\"$code\",\"kind\":\"stopReason\",\"class\":\"$class\"}"
  for mode in APPROVE AUTO; do
    new_issue
    expect_exit "start $issue $mode" 0 start "$issue" "$mode"
    snapshot "$issue"
    case "$class:$mode" in
      USER_DECISION:AUTO)
        expect_exit "stop $code $mode" 3 stop "$issue" "$code"
        expect_json "stop $code $mode" '{"error":"user_decision_in_auto"}'
        unchanged "$issue" "stop $code $mode"
        new_issue
        expect_exit "stop $code without summary" 3 stop "$issue" "$code"
        expect_json "stop $code without summary" '{"error":"no_summary"}'
        absent "$issue" "stop $code without summary"
        ;;
      ACCEPTANCE_UNFULFILLABLE:*)
        expect_exit "stop $code $mode" 3 stop "$issue" "$code"
        expect_json "stop $code $mode" '{"error":"criterion_required"}'
        unchanged "$issue" "stop $code $mode"
        ;;
      *)
        outcome=technical-failed
        [[ "$class" == AUTO_PRECONDITION_FAILED ]] && outcome=precondition-failed
        [[ "$class" == USER_DECISION ]] && outcome=handed-off
        expect_exit "stop $code $mode" 0 stop "$issue" "$code"
        check "stop $code $mode fields" "[\"stopped\",\"$code\",\"$class\",\"$outcome\"]" "$(field "$issue" '[.status,.stopReason,.failureClass,.finalOutcome]')"
        ;;
    esac
  done
done

for row in "${signals[@]}"; do
  signal=${row%%:*} class=${row#*:}
  expect_exit "classify $signal" 0 classify 1 "$signal"
  expect_json "classify $signal" "{\"code\":\"$signal\",\"kind\":\"technicalSignal\",\"class\":\"$class\"}"
  check "signal $signal not acceptance" false "$(jq -nc --arg c "$class" '$c == "ACCEPTANCE_UNFULFILLABLE"' | tr -d '\r')"
  new_issue
  expect_exit "start $issue" 0 start "$issue" APPROVE
  mkdir -p "$(dir_of "$issue")"
  printf 'proof\n' >"$(dir_of "$issue")/proof.txt"
  snapshot "$issue"
  expect_exit "unfulfillable signal $signal" 3 unfulfillable "$issue" AC-1 "reason=$signal" evidence=proof.txt detectedBy=acceptance-verifier attempts=1
  expect_json "unfulfillable signal $signal" '{"error":"invalid_value"}'
  unchanged "$issue" "unfulfillable signal $signal"
done

make_issue() {
  new_issue
  expect_exit "start $issue" 0 start "$issue" APPROVE
  mkdir -p "$(dir_of "$issue")"
  printf 'proof\n' >"$(dir_of "$issue")/proof.txt"
  printf '%s\n' '{"body":"## Acceptance criteria\n- [ ] First\n- [x] Second\n- [ ] Third\n### Notes\n- [ ] Outside section"}' >"$(dir_of "$issue")/issue.json"
}
unfulfillable_args() { uf_args=(reason=not_verifiable evidence=proof.txt detectedBy=acceptance-verifier attempts=1); }
refuse_uf() {
  local name="$1" error="$2" criterion="$3"
  shift 3
  snapshot "$issue"
  expect_exit "$name" 3 unfulfillable "$issue" "$criterion" "$@"
  expect_json "$name" "{\"error\":\"$error\"}"
  unchanged "$issue" "$name"
}
for criterion in AC-1 AC-3; do
  make_issue
  expect_exit "unfulfillable $criterion" 0 unfulfillable "$issue" "$criterion" reason=not_verifiable evidence=proof.txt detectedBy=acceptance-verifier attempts=2
  check "unfulfillable $criterion fields" "[\"stopped\",\"acceptance_unfulfillable\",\"ACCEPTANCE_UNFULFILLABLE\",\"acceptance-unfulfillable\",{\"criterion\":\"$criterion\",\"reason\":\"not_verifiable\",\"evidence\":\"proof.txt\",\"detectedBy\":\"acceptance-verifier\",\"attempts\":2}]" "$(field "$issue" '[.status,.stopReason,.failureClass,.finalOutcome,.acceptanceUnfulfillable]')"
done
for criterion in AC-0 AC-4; do
  make_issue; unfulfillable_args
  refuse_uf "$criterion" unknown_criterion "$criterion" "${uf_args[@]}"
done
for scenario in no_issue no_section no_checkboxes; do
  make_issue
  case "$scenario" in
    no_issue) rm "$(dir_of "$issue")/issue.json" ;;
    no_section) printf '%s\n' '{"body":"## Context\n- [ ] One"}' >"$(dir_of "$issue")/issue.json" ;;
    no_checkboxes) printf '%s\n' '{"body":"## Acceptance criteria\nFirst\nSecond"}' >"$(dir_of "$issue")/issue.json" ;;
  esac
  unfulfillable_args
  refuse_uf "$scenario" unknown_criterion AC-1 "${uf_args[@]}"
done
for criterion in AC-x AC-01 ac-1; do
  make_issue; unfulfillable_args
  refuse_uf "$criterion" invalid_value "$criterion" "${uf_args[@]}"
done
for scenario in missing_evidence traversal unknown_role zero_attempts; do
  make_issue; unfulfillable_args
  case "$scenario" in
    missing_evidence) uf_args[1]=evidence=missing.txt ;;
    traversal) uf_args[1]=evidence=../x ;;
    unknown_role) uf_args[2]=detectedBy=unknown ;;
    zero_attempts) uf_args[3]=attempts=0 ;;
  esac
  refuse_uf "$scenario" invalid_value AC-1 "${uf_args[@]}"
done

# An invalid request must not create a summary when none existed.
new_issue
expect_exit 'invalid absent' 3 unfulfillable "$issue" AC-x reason=not_verifiable evidence=proof.txt detectedBy=acceptance-verifier attempts=1
expect_json 'invalid absent' '{"error":"invalid_value"}'
absent "$issue" 'invalid absent'

for class in AUTO_RECOVERABLE STALLED; do
  new_issue
  expect_exit "start recover $class" 0 start "$issue" AUTO
  for count in 1 2; do
    expect_exit "recover $class $count" 0 recover "$issue" "$class"
    check "recover $class count $count" "$count" "$(field "$issue" '.recoveryCount')"
  done
done
for class in "${classes[@]}"; do
  [[ "$class" == AUTO_RECOVERABLE || "$class" == STALLED ]] && continue
  new_issue
  expect_exit "start recover invalid $class" 0 start "$issue" APPROVE
  snapshot "$issue"
  expect_exit "recover invalid $class" 3 recover "$issue" "$class"
  expect_json "recover invalid $class" '{"error":"invalid_value"}'
  unchanged "$issue" "recover invalid $class"
done
new_issue
expect_exit 'start stopped recovery' 0 start "$issue" AUTO
expect_exit 'stop before recovery' 0 stop "$issue" gate_failed
snapshot "$issue"
expect_exit 'recover stopped' 3 recover "$issue" STALLED
expect_json 'recover stopped' '{"error":"invalid_transition"}'
unchanged "$issue" 'recover stopped'

new_issue
expect_exit 'start complete' 0 start "$issue" AUTO
expect_exit 'set complete prerequisites' 0 set "$issue" verification=PASS closeResult=CLOSED
expect_exit 'complete' 0 complete "$issue"
check 'completed outcome' '"completed"' "$(field "$issue" '.finalOutcome')"
for code in full_gate_missing invalid_configuration gate_failed stalled; do
  new_issue
  expect_exit "start outcome $code" 0 start "$issue" AUTO
  expect_exit "stop outcome $code" 0 stop "$issue" "$code"
  outcome=technical-failed
  [[ "$code" == full_gate_missing || "$code" == invalid_configuration ]] && outcome=precondition-failed
  check "outcome $code" "\"$outcome\"" "$(field "$issue" '.finalOutcome')"
done

printf 'test-failure-taxonomy.sh: PASS %d FAIL %d\n' "$passed" "$failed"
(( failed == 0 ))
