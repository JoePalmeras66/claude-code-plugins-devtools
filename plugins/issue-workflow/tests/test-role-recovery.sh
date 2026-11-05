#!/usr/bin/env bash
# Recovery decisions and fake-Herdr restart/fallback/resume integration.
set -euo pipefail
trap 'echo "test-role-recovery: failed at line $LINENO" >&2' ERR
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
chain="$plugin_root/scripts/role-recovery.sh"
summary="$plugin_root/scripts/workflow-summary.sh"
context="$plugin_root/scripts/herdr-context.sh"
agent="$plugin_root/scripts/herdr-agent.sh"
fake="$plugin_root/tests/fakes/herdr"
profiles_root="$(cd "$plugin_root/../.." && pwd)/herdr-plugins/issue-workflow-profiles"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
bash -n "$chain"
tmp="$(fixture_tmpdir role-recovery-test)"
trap 'rm -rf "$tmp"' EXIT
repo="$tmp/repo"; mkdir -p "$repo" "$tmp/fake" "$tmp/profiles"
git -C "$repo" init -q
export HERDR_FAKE_DIR="$tmp/fake" CLAUDE_ISSUE_HERDR_BIN="$fake" CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS=0
unset CLAUDE_PLUGIN_ROOT
file="$repo/.claude/worktrees/workflow/issue-9/recovery/role-test.json"
circuits="$repo/.claude/worktrees/workflow/issue-9/recovery/circuits.json"
herdr_record="$repo/.claude/worktrees/workflow/issue-9/herdr/role-test.json"
run() {
  set +e
  (cd "$repo" && bash "$1" "${@:2}") >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(tr -d '\r' <"$tmp/out")"
  err="$(tr -d '\r' <"$tmp/err")"
}
assert() { [[ "$1" == "$2" ]] || { echo "expected $2, got $1: ${3:-$out} $err" >&2; exit 1; }; }
field() { jq -r "$1" "$file" | tr -d '\r'; }
begin() { rm -f "$circuits"; run "$chain" begin 9 role-test --role issue-implementer; assert "$rc" 0; }
next() { run "$chain" next 9 role-test --event "$1"; }
expect() {
  local event="$1" code="$2" action="$3" stage="$4" class="$5" stop="$6" signal="$7"
  next "$event"; assert "$rc" "$code"
  jq -e --arg a "$action" --arg s "$stage" --arg c "$class" --arg stop "$stop" --arg sig "$signal" \
    '.action==$a and .stage==$s and .class==$c and (.stopReason // "")==$stop and (.signal // "")==$sig' <<<"$out" >/dev/null \
    || { echo "bad decision: $out" >&2; exit 1; }
}
rewrite_deadline() {
  local temp
  temp="$(mktemp "$(dirname "$file")/.deadline.XXXXXX")"
  jq -c --argjson value "$1" '.deadlineAt=$value' "$file" | tr -d '\r' >"$temp"
  mv "$temp" "$file"
}
run "$chain" check 9 role-test; assert "$rc" 3; assert "$out" '{"error":"no_chain"}'
run "$chain" next 9 role-test --event stalled; assert "$rc" 3
run "$chain" show 9 role-test; assert "$rc" 3
run "$chain" fence 9 role-test --attempt 1; assert "$rc" 3
run "$chain" fence 9 role-test --attempt 0; assert "$rc" 64
run "$chain" fence 9 role-test --attempt abc; assert "$rc" 64
for knob in CLAUDE_ISSUE_MAX_STALL_RESTARTS CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES CLAUDE_ISSUE_MAX_SAFE_CONTINUES CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES; do
  for bad in 0 -1 abc 1.5; do
    export "$knob=$bad"
    run "$chain" begin 9 role-test --role issue-implementer
    assert "$rc" 4; assert "$out" '{"error":"invalid_configuration"}'
  done
  unset "$knob"
done
for bad in 0 -1 abc 1.5; do
  export "CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS=$bad"
  run "$chain" begin 9 role-test --role issue-implementer
  assert "$rc" 4; assert "$out" '{"error":"invalid_configuration"}'
done
unset CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS
for bad in 0 abc; do
  export "CLAUDE_ISSUE_CIRCUIT_OPEN_MINUTES=$bad"
  run "$chain" begin 9 role-test --role issue-implementer
  assert "$rc" 4; assert "$out" '{"error":"invalid_configuration"}'
done
unset CLAUDE_ISSUE_CIRCUIT_OPEN_MINUTES
begin
jq -e '.circuit=="CLOSED" and .useFallback==false' <<<"$out" >/dev/null
cp "$file" "$tmp/chain-before-fence"
run "$chain" fence 9 role-test --attempt 1; assert "$rc" 0
assert "$out" '{"fence":"current","attempt":1}'
cmp -s "$tmp/chain-before-fence" "$file"
run "$chain" fence 9 role-test --attempt 2; assert "$rc" 5
assert "$out" '{"error":"stale_attempt","attempt":2,"current":1}'
cmp -s "$tmp/chain-before-fence" "$file"
[[ "$(field .schema)" == 1 && "$(field .attempt)" == 1 && "$(field .stage)" == primary ]] || exit 1
[[ $(( $(field .deadlineAt) - $(field .startedAt) )) -eq 10800 ]] || exit 1
run "$chain" check 9 role-test; assert "$rc" 0
run "$chain" show 9 role-test; assert "$rc" 0
[[ "$(jq -r .role <<<"$out")" == issue-implementer ]] || exit 1
expect stalled 0 restart primary STALLED '' ''
assert "$(field .stallRestarts)" 1
assert "$(field .attempt)" 2
cp "$file" "$tmp/chain-before-fence"
run "$chain" fence 9 role-test --attempt 1; assert "$rc" 5
assert "$out" '{"error":"stale_attempt","attempt":1,"current":2}'
cmp -s "$tmp/chain-before-fence" "$file"
expect stalled 0 fallback fallback STALLED '' ''
assert "$(field .fallbackUsed)" true
assert "$(field .attempt)" 3
expect stalled 7 fail fallback STALLED stalled stall_budget_exceeded
assert "$(field '.events | length')" 3
begin; expect exhausted 0 fallback fallback AUTO_RECOVERABLE '' ''
jq -e '.schema==1 and .roles["issue-implementer"].state=="OPEN" and
  (.roles["issue-implementer"].openedAt | type)=="number" and
  (.roles["issue-implementer"].until - .roles["issue-implementer"].openedAt)==1800' "$circuits" >/dev/null
run "$chain" begin 9 role-test --role issue-implementer; assert "$rc" 0
jq -e '.stage=="fallback" and .fallbackUsed==true and .circuit=="OPEN" and .useFallback==true' <<<"$out" >/dev/null
assert "$(field .attempt)" 1
run "$chain" begin 9 other-role --role acceptance-verifier; assert "$rc" 0
jq -e '.stage=="primary" and .fallbackUsed==false and .circuit=="CLOSED" and .useFallback==false' <<<"$out" >/dev/null
temp="$(mktemp "$(dirname "$circuits")/.expired.XXXXXX")"
jq -c '.roles["issue-implementer"].until=0' "$circuits" | tr -d '\r' >"$temp"
mv "$temp" "$circuits"
run "$chain" begin 9 role-test --role issue-implementer; assert "$rc" 0
jq -e '.stage=="primary" and .fallbackUsed==false and .circuit=="CLOSED" and .useFallback==false' <<<"$out" >/dev/null
begin; expect exhausted 0 fallback fallback AUTO_RECOVERABLE '' ''
expect exhausted 7 fail fallback AUTO_TECHNICAL_FAILED provider_exhausted ''
begin; expect transient 0 restart primary AUTO_RECOVERABLE '' ''
expect transient 0 restart primary AUTO_RECOVERABLE '' ''
expect transient 7 fail primary RUNTIME_TRANSIENT runtime_failure transient_retries_exhausted
begin
for i in 1 2 3; do expect dialog 0 resume primary AUTO_RECOVERABLE '' ''; done
expect dialog 7 fail primary AUTO_TECHNICAL_FAILED runtime_dialog unknown_runtime_state
begin; expect unknown_state 7 fail primary AUTO_TECHNICAL_FAILED runtime_dialog unknown_runtime_state
begin; expect invariant 7 fail primary AUTO_TECHNICAL_FAILED runtime_invariant ''
begin; expect stalled 0 restart primary STALLED '' ''
expect no_fallback 7 fail primary STALLED stalled stall_budget_exceeded
begin; expect exhausted 0 fallback fallback AUTO_RECOVERABLE '' ''
expect no_fallback 7 fail fallback AUTO_TECHNICAL_FAILED provider_exhausted ''
begin; rewrite_deadline 0
run "$chain" check 9 role-test; assert "$rc" 7
jq -e '.action=="fail" and .stopReason=="stalled" and .signal=="recovery_deadline_exceeded" and .class=="STALLED"' <<<"$out" >/dev/null
expect transient 7 fail primary STALLED stalled recovery_deadline_exceeded
begin; rewrite_deadline 0
expect invariant 7 fail primary AUTO_TECHNICAL_FAILED runtime_invariant ''
export CLAUDE_ISSUE_MAX_STALL_RESTARTS=2 CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES=1 CLAUDE_ISSUE_MAX_SAFE_CONTINUES=1 CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES=5
begin; [[ $(( $(field .deadlineAt) - $(field .startedAt) )) -eq 300 ]] || exit 1
expect stalled 0 restart primary STALLED '' ''
expect stalled 0 restart primary STALLED '' ''
expect stalled 0 fallback fallback STALLED '' ''
begin; expect transient 0 restart primary AUTO_RECOVERABLE '' ''
expect transient 7 fail primary RUNTIME_TRANSIENT runtime_failure transient_retries_exhausted
begin; expect dialog 0 resume primary AUTO_RECOVERABLE '' ''
expect dialog 7 fail primary AUTO_TECHNICAL_FAILED runtime_dialog unknown_runtime_state
unset CLAUDE_ISSUE_MAX_STALL_RESTARTS CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES CLAUDE_ISSUE_MAX_SAFE_CONTINUES CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES

begin
assert "$(field .autoDenyUntil)" null
expect auto_deny 0 wait primary AUTO_RECOVERABLE '' ''
assert "$(field '.autoDenyUntil | type')" number
assert "$(field .attempt)" 1
begin
run "$chain" next 9 role-test --event auto_deny --countdown 95
assert "$rc" 0
jq -e '.action=="wait" and .stage=="primary" and .class=="AUTO_RECOVERABLE" and .stopReason==null and .signal==null' <<<"$out" >/dev/null
auto_deny_until="$(field .autoDenyUntil)"
expect auto_deny 0 wait primary AUTO_RECOVERABLE '' ''
assert "$(field .autoDenyUntil)" "$auto_deny_until"
assert "$(field .attempt)" 1
temp="$(mktemp "$(dirname "$file")/.auto-deny.XXXXXX")"
jq -c '.autoDenyUntil=1' "$file" | tr -d '\r' >"$temp"
mv "$temp" "$file"
expect auto_deny 7 fail primary AUTO_TECHNICAL_FAILED runtime_dialog unknown_runtime_state
begin; rewrite_deadline 0
expect auto_deny 7 fail primary AUTO_TECHNICAL_FAILED runtime_dialog unknown_runtime_state
run "$chain" next 9 role-test --event auto_deny --countdown abc; assert "$rc" 64
run "$chain" next 9 role-test --event stalled --countdown 5; assert "$rc" 64
run "$chain" next 9 role-test --event auto_deny --countdown 123456; assert "$rc" 64

# Herdr answers are scenario-driven. Every context replacement changes its
# workspace and pane; the old pane must never receive a later wait call.
scenario() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$HERDR_FAKE_DIR/scenario"; }
reset_fake() { rm -f "$HERDR_FAKE_DIR/scenario"; }
workspace_reply() {
  jq -cn --arg ws "$1" --arg pane "$2" '{type:"workspace_created",workspace:{workspace_id:$ws},tab:{tab_id:"tab-a"},root_pane:{pane_id:$pane},already_open:false}' | tr -d '\r'
}
profile_scenario() {
  scenario 'plugin list --json' 0 "$(jq -cn --arg root "$profiles_root" '{type:"plugin_list",plugins:[{plugin_id:"issue-workflow.profiles",enabled:true,plugin_root:$root}]}' | tr -d '\r')\n"
  scenario 'plugin config-dir issue-workflow.profiles' 0 "$tmp/profiles\n"
}
printf '%s\n' '[profile issue-implementer]' 'kind = claude' 'fallback = implementer-fallback' \
  'exhausted = usage limit' '' \
  '[profile implementer-fallback]' 'kind = claude' 'exhausted = usage limit' >"$tmp/profiles/profiles.ini"
open_context() {
  local ws="$1" pane="$2"
  reset_fake
  scenario 'workspace create *' 0 "$(workspace_reply "$ws" "$pane")\n"
  run "$context" open 9 role-test; assert "$rc" 0
  assert "$(jq -r .paneId "$herdr_record" | tr -d '\r')" "$pane"
}
start_agent() {
  local ws="$1" pane="$2" fallback="${3:-false}"
  reset_fake; profile_scenario
  scenario "workspace get $ws" 0 "$(jq -cn --arg ws "$ws" '{type:"workspace_info",workspace:{workspace_id:$ws}}' | tr -d '\r')\n"
  scenario 'agent list' 0 '{"type":"agent_list","agents":[]}'$'\n'
  scenario 'agent start *' 0 "$(jq -cn --arg p "$pane" '{type:"agent_started",agent:{name:"iw9-test",pane_id:$p,agent_status:"idle"}}' | tr -d '\r')\n"
  if [[ "$fallback" == true ]]; then run "$agent" start 9 role-test --role issue-implementer --fallback
  else run "$agent" start 9 role-test --role issue-implementer; fi
  assert "$rc" 0
  assert "$(jq -r .agent.pane_id <<<"$out" | tr -d '\r')" "$pane"
  assert "$(jq -r .fallbackUsed "$herdr_record" | tr -d '\r')" "$fallback"
}
close_context() {
  local ws="$1"
  reset_fake; scenario "workspace close $ws" 0 '{"type":"ok"}'$'\n'
  run "$context" close 9 role-test; assert "$rc" 0
  [[ ! -e "$herdr_record" ]] || exit 1
}
summary_start() { run "$summary" start 9 AUTO; assert "$rc" 0; }
summary_recover() {
  run "$summary" recover 9 "$1"; assert "$rc" 0
  jq -e '.recoveryCount > 0 and .status == "running"' <<<"$out" >/dev/null
}
summary_stop() {
  run "$summary" stop 9 "$1"; assert "$rc" 0
  jq -e --arg reason "$1" '.stopReason==$reason and .finalOutcome=="technical-failed"' <<<"$out" >/dev/null
}
summary_success() {
  run "$summary" set 9 verification=PASS closeResult=CLOSED; assert "$rc" 0
  run "$summary" complete 9; assert "$rc" 0
  jq -e '.status=="completed" and .finalOutcome=="completed"' <<<"$out" >/dev/null
}
exhaust_agent() {
  local pane="$1"
  reset_fake
  scenario 'agent get iw9-test' 0 "$(jq -cn --arg p "$pane" '{type:"agent_info",agent:{name:"iw9-test",pane_id:$p,agent_status:"idle"}}' | tr -d '\r')\n"
  scenario 'agent read iw9-test *' 0 '{"type":"pane_read","read":{"text":"usage limit reached"}}'$'\n'
  run "$agent" wait 9 role-test; assert "$rc" 11
  jq -e '.outcome=="exhausted"' <<<"$out" >/dev/null
}
# (a) Fresh restart after a stall: close, open, start in a new pane.
begin; summary_start; open_context ws-old pane-old; start_agent ws-old pane-old
expect stalled 0 restart primary STALLED '' ''; summary_recover STALLED
close_context ws-old; open_context ws-new pane-new; start_agent ws-new pane-new
[[ "$(jq -r .agentPaneId "$herdr_record" | tr -d '\r')" == pane-new ]] || exit 1
printf 'READY\n' >"$tmp/role-report"
[[ "$(cat "$tmp/role-report")" == READY ]] || exit 1
summary_success
if [[ -f "$HERDR_FAKE_DIR/calls.jsonl" ]]; then
  jq -s -e '
    ([.[] | select(.[0]=="workspace" and .[1]=="close" and .[2]=="ws-old")] | length)==1
    and ([.[] | select(.[0]=="agent" and .[1]=="start" and (index("pane-old") or index("pane-new")))] | length)==2
    and all(.[]; .[1] != "wait")' "$HERDR_FAKE_DIR/calls.jsonl" >/dev/null
fi
close_context ws-new
# (b) Primary exhaustion moves to a configured fallback.
begin; summary_start; open_context ws-primary pane-primary; start_agent ws-primary pane-primary
exhaust_agent pane-primary
expect exhausted 0 fallback fallback AUTO_RECOVERABLE '' ''; summary_recover AUTO_RECOVERABLE
close_context ws-primary; open_context ws-fallback pane-fallback; start_agent ws-fallback pane-fallback true
assert "$(field .fallbackUsed)" true
summary_success; close_context ws-fallback
# (c) Exhaustion on the fallback is a technical failure.
begin; summary_start; expect exhausted 0 fallback fallback AUTO_RECOVERABLE '' ''; summary_recover AUTO_RECOVERABLE
open_context ws-exhausted pane-exhausted; start_agent ws-exhausted pane-exhausted true
exhaust_agent pane-exhausted
expect exhausted 7 fail fallback AUTO_TECHNICAL_FAILED provider_exhausted ''
summary_stop provider_exhausted
close_context ws-exhausted
# (d) Second stall uses fallback and third stall terminates.
begin; summary_start; expect stalled 0 restart primary STALLED '' ''; summary_recover STALLED
expect stalled 0 fallback fallback STALLED '' ''; summary_recover STALLED
expect stalled 7 fail fallback STALLED stalled stall_budget_exceeded
summary_stop stalled
# (e) Known safe dialog is resumed by the real policy resolver.
begin; summary_start; open_context ws-dialog pane-dialog; start_agent ws-dialog pane-dialog
printf '%s\n' '[dialog claude]' 'approve = enter' 'safe = Press Enter to continue' 'continue = enter' >>"$tmp/profiles/profiles.ini"
expect dialog 0 resume primary AUTO_RECOVERABLE '' ''; summary_recover AUTO_RECOVERABLE
reset_fake; profile_scenario
scenario 'agent get iw9-test' 0 '{"type":"agent_info","agent":{"name":"iw9-test","pane_id":"pane-dialog","agent_status":"blocked"}}'$'\n'
scenario 'agent read *' 0 '{"type":"pane_read","read":{"text":"Press Enter to continue"}}'$'\n'
scenario 'agent send-keys *' 0 '{"type":"ok"}'$'\n'
run "$agent" resume 9 role-test; assert "$rc" 0
jq -e '.outcome=="continued" and .safeContinues==1' <<<"$out" >/dev/null
summary_success; close_context ws-dialog
# (f) Unknown interactive state never sends keys and stops technically.
keys_before="$(jq -s '[.[] | select(.[0]=="agent" and .[1]=="send-keys")] | length' "$HERDR_FAKE_DIR/calls.jsonl" | tr -d '\r')"
begin; summary_start; open_context ws-unknown pane-unknown; start_agent ws-unknown pane-unknown
reset_fake; profile_scenario
scenario 'agent get iw9-test' 0 '{"type":"agent_info","agent":{"name":"iw9-test","pane_id":"pane-unknown","agent_status":"blocked"}}'$'\n'
scenario 'agent read *' 0 '{"type":"pane_read","read":{"text":"Unexpected approval prompt"}}'$'\n'
run "$agent" resume 9 role-test; assert "$rc" 7
[[ "$err" == *unknown_state* ]] || exit 1
expect unknown_state 7 fail primary AUTO_TECHNICAL_FAILED runtime_dialog unknown_runtime_state
summary_stop runtime_dialog
if [[ -f "$HERDR_FAKE_DIR/calls.jsonl" ]]; then
  keys_after="$(jq -s '[.[] | select(.[0]=="agent" and .[1]=="send-keys")] | length' "$HERDR_FAKE_DIR/calls.jsonl" | tr -d '\r')"
  assert "$keys_after" "$keys_before"
fi
close_context ws-unknown
# Fence identity: generation is monotone per context, resume keeps it, the next
# decision JSON stays unchanged, and only a stale fence leaves an audit record.
rejects="$repo/.claude/worktrees/workflow/issue-9/recovery/fence-rejects.jsonl"
generations="$repo/.claude/worktrees/workflow/issue-9/recovery/generations.json"
begin
first_generation="$(jq -r .generation <<<"$out")"
jq -e '(.runId|type)=="string" and (.attemptId|type)=="string" and .attempt==1 and .schema==1' <<<"$out" >/dev/null
assert "$(field .generation)" "$first_generation"
assert "$(jq -r '.contexts["role-test"].generation' "$generations" | tr -d '\r')" "$first_generation"
begin
assert "$(field .generation)" "$((first_generation + 1))"
assert "$(field .attempt)" 1
next dialog; assert "$rc" 0
assert "$(field .generation)" "$((first_generation + 1))"
next stalled; assert "$rc" 0
jq -e 'keys == (["action","attempt","class","reason","signal","stage","stopReason","useFallback"])' <<<"$out" >/dev/null
assert "$(field .generation)" "$((first_generation + 2))"
next stalled; assert "$rc" 0
jq -e '.action=="fallback"' <<<"$out" >/dev/null
assert "$(field .generation)" "$((first_generation + 3))"
assert "$(field .attemptId)" "$(field .runId)-role-test-g$((first_generation + 3))"
next stalled; assert "$rc" 7
assert "$(field .generation)" "$((first_generation + 3))"
rm -f "$rejects"
run "$chain" fence 9 role-test --attempt 3; assert "$rc" 0
[[ ! -e "$rejects" ]] || exit 1
cp "$file" "$tmp/chain-before-fence"
run "$chain" fence 9 role-test --attempt 1; assert "$rc" 5
cmp -s "$tmp/chain-before-fence" "$file"
assert "$(wc -l <"$rejects" | tr -d ' ')" 1
jq -e '.ctx=="role-test" and .role=="issue-implementer" and .operation=="fence-attempt" and .requested==1 and .current==3 and .reason=="STALE_ATTEMPT"' "$rejects" >/dev/null
for bad in 0 abc; do
  export "CLAUDE_ISSUE_FENCE_LOCK_SECONDS=$bad"
  run "$chain" begin 9 role-test --role issue-implementer
  assert "$rc" 4; assert "$out" '{"error":"invalid_configuration"}'
done
unset CLAUDE_ISSUE_FENCE_LOCK_SECONDS
echo 'test-role-recovery: ok'
