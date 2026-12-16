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
last_call=''
run() {
  last_call="${1##*/} ${*:2}"
  set +e
  (cd "$repo" && bash "$1" "${@:2}") >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(tr -d '\r' <"$tmp/out")"
  err="$(tr -d '\r' <"$tmp/err")"
}
assert() { [[ "$1" == "$2" ]] || { echo "expected $2, got $1 (line ${BASH_LINENO[0]}, call: $last_call): ${3:-$out} $err" >&2; exit 1; }; }
field() { jq -r "$1" "$file" | tr -d '\r'; }
begin() { run "$chain" begin 9 role-test --role issue-implementer; assert "$rc" 0; }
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
begin
jq -e '.stage=="primary" and .useFallback==false and (has("circuit")|not)' <<<"$out" >/dev/null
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
begin; expect exhausted 0 pause primary AUTO_RECOVERABLE '' ''
[[ ! -e "$circuits" ]] || exit 1
assert "$(field .attempt)" 1
assert "$(field .pauseCycles)" 1
jq -e '.paused.at | type=="number"' "$file" >/dev/null
cp "$file" "$tmp/paused-before"
expect exhausted 0 pause primary AUTO_RECOVERABLE '' ''
jq -e '.replayed==true' <<<"$out" >/dev/null
cmp -s "$tmp/paused-before" "$file"
for event in stalled transient dialog auto_deny invariant no_fallback delegate_blocked unknown_state; do
  next "$event"; assert "$rc" 5; assert "$out" '{"error":"paused"}'
done
run "$chain" next 9 role-test --event capacity_restored; assert "$rc" 0
jq -e '.action=="resume" and .class=="AUTO_RECOVERABLE"' <<<"$out" >/dev/null
assert "$(field .attempt)" 1
assert "$(field .pauseCycles)" 1
run "$chain" next 9 role-test --event capacity_restored; assert "$rc" 5
assert "$out" '{"error":"not_paused"}'
printf 'stale circuit\n' >"$circuits"
begin
jq -e '.stage=="primary" and .fallbackUsed==false and (has("circuit")|not)' <<<"$out" >/dev/null
assert "$(cat "$circuits")" 'stale circuit'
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
begin; expect no_fallback 7 fail primary AUTO_TECHNICAL_FAILED runtime_invariant ''
begin; assert "$(field .delegateRetries)" 0
expect delegate_blocked 0 restart primary AUTO_RECOVERABLE '' ''
assert "$(field .delegateRetries)" 1
assert "$(field .attempt)" 2
expect delegate_blocked 0 fallback fallback AUTO_RECOVERABLE '' ''
assert "$(field .fallbackUsed)" true
assert "$(field .delegateRetries)" 1
assert "$(field .attempt)" 3
expect delegate_blocked 7 fail fallback IMPLEMENTATION_DEFECT implementation_blocked ''
assert "$(field .attempt)" 3
assert "$(field '.events | map(.event) | join(",")')" delegate_blocked,delegate_blocked,delegate_blocked
begin; expect delegate_blocked 0 restart primary AUTO_RECOVERABLE '' ''
expect delegate_blocked 0 fallback fallback AUTO_RECOVERABLE '' ''
expect no_fallback 7 fail fallback IMPLEMENTATION_DEFECT implementation_blocked ''
# A chain written before delegateRetries existed still counts from zero.
begin
temp="$(mktemp "$(dirname "$file")/.legacy.XXXXXX")"
jq -c 'del(.delegateRetries)' "$file" | tr -d '\r' >"$temp"
mv "$temp" "$file"
expect delegate_blocked 0 restart primary AUTO_RECOVERABLE '' ''
assert "$(field .delegateRetries)" 1
expect delegate_blocked 0 fallback fallback AUTO_RECOVERABLE '' ''
begin; rewrite_deadline 0
expect delegate_blocked 7 fail primary STALLED stalled recovery_deadline_exceeded
begin; run "$chain" next 9 role-test --event delegate_blocked --countdown 5; assert "$rc" 64
# A git call that fails once, silently, as under heavy parallel load, is retried
# and never turns a valid call into the usage exit 64.
real_git="$(command -v git)"; flaky_bin="$tmp/flaky-git"; mkdir -p "$flaky_bin"
printf '%s\n' '#!/usr/bin/env bash' \
  "if [[ \"\$1\" == rev-parse && ! -e \"$tmp/git-failed-\$2\" ]]; then : >\"$tmp/git-failed-\$2\"; exit 128; fi" \
  "exec \"$real_git\" \"\$@\"" >"$flaky_bin/git"
chmod +x "$flaky_bin/git"
rm -f "$tmp"/git-failed-*
begin; PATH="$flaky_bin:$PATH" run "$chain" next 9 role-test --event delegate_blocked; assert "$rc" 0
jq -e '.action=="restart"' <<<"$out" >/dev/null
[[ -e "$tmp/git-failed---show-toplevel" && -e "$tmp/git-failed---git-common-dir" ]] || { echo 'flaky git was not exercised' >&2; exit 1; }
# A failed runtime read keeps exit 64 but names its step, unlike bad arguments.
temp="$(mktemp "$(dirname "$file")/.corrupt.XXXXXX")"
printf '%s\n' '{"schema":2}' >"$temp"; mv "$temp" "$file"
run "$chain" next 9 role-test --event delegate_blocked; assert "$rc" 64
[[ "$err" == *'runtime read failed: chain'* ]] || { echo "unnamed runtime failure: $err" >&2; exit 1; }
run "$chain" next 9 role-test --event bogus; assert "$rc" 64
[[ "$err" != *'runtime read failed'* ]] || { echo "usage named a runtime failure: $err" >&2; exit 1; }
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
# (b) Primary exhaustion pauses without replacing the agent or stopping the summary.
begin; summary_start; open_context ws-primary pane-primary; start_agent ws-primary pane-primary
exhaust_agent pane-primary
expect exhausted 0 pause primary AUTO_RECOVERABLE '' ''
assert "$(field .fallbackUsed)" false
jq -e '.status=="running" and .stopReason==null' "$repo/.claude/worktrees/workflow/issue-9/workflow-summary.json" >/dev/null
summary_success; close_context ws-primary
# (c) Exhaustion on an existing fallback stage also pauses.
begin; summary_start; expect stalled 0 restart primary STALLED '' ''
expect stalled 0 fallback fallback STALLED '' ''
open_context ws-exhausted pane-exhausted; start_agent ws-exhausted pane-exhausted true
exhaust_agent pane-exhausted
expect exhausted 0 pause fallback AUTO_RECOVERABLE '' ''
assert "$(field .fallbackUsed)" true
summary_success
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

# Material progress (issue 152): check is the stall authority. The monotonic
# clock is the test seam; wall-clock time never decides a stall.
clock="$tmp/monotonic"
tick() { printf '%s\n' "$1" >"$clock"; }
check() { run "$chain" check 9 role-test "$@"; }
export CLAUDE_ISSUE_MONOTONIC_FILE="$clock" CLAUDE_ISSUE_STALL_BUDGET_SECONDS=100
tick 1000
# begin writes the progress block; a refused budget mints and writes nothing.
begin
jq -e '.progress == {budgetSeconds:100,lastMaterialMono:1000,fingerprints:{},spoolOffset:0,spoolPane:null}
  and .stalledAttempts == [] and .lastStall == null' "$file" >/dev/null
export CLAUDE_ISSUE_STALL_BUDGET_SECONDS_ISSUE_IMPLEMENTER=40
begin; assert "$(field .progress.budgetSeconds)" 40
unset CLAUDE_ISSUE_STALL_BUDGET_SECONDS_ISSUE_IMPLEMENTER
begin
cp "$file" "$tmp/chain-before"; cp "$generations" "$tmp/generations-before"
CLAUDE_ISSUE_STALL_BUDGET_SECONDS=abc run "$chain" begin 9 role-test --role issue-implementer; assert "$rc" 4
[[ "$err" == *invalid_configuration* ]] || exit 1
CLAUDE_ISSUE_MONOTONIC_FILE="$tmp/no-clock" run "$chain" begin 9 role-test --role issue-implementer; assert "$rc" 4
[[ "$err" == *monotonic_unavailable* ]] || exit 1
CLAUDE_ISSUE_STALL_BUDGET_SECONDS=abc run "$chain" next 9 role-test --event transient; assert "$rc" 4
cmp -s "$tmp/chain-before" "$file"; cmp -s "$tmp/generations-before" "$generations"
for bad in '--pr abc' '--pr 0' '--worktree' '--other x' '--pr 1 --pr 2'; do
  # shellcheck disable=SC2086
  check $bad; assert "$rc" 64
done
run "$chain" next 9 role-test --event stalled --attempt 0; assert "$rc" 64
run "$chain" next 9 role-test --event stalled --attempt 1 --attempt 1; assert "$rc" 64

# The stall sequence of next, once per attempt, with exit 8 and a fresh attempt.
begin
check; assert "$rc" 0; assert "$out" ''
tick 1099; check; assert "$rc" 0; assert "$out" ''
assert "$(field .attempt)" 1
tick 1100; old_generation="$(field .generation)"; old_attempt_id="$(field .attemptId)"
check; assert "$rc" 8
jq -e '.action=="restart" and .stage=="primary" and .attempt==2 and .class=="STALLED" and .reason=="stalled" and has("replayed")==false' <<<"$out" >/dev/null
assert "$(field .generation)" "$((old_generation + 1))"
[[ "$(field .attemptId)" != "$old_attempt_id" ]] || exit 1
jq -e '.stallRestarts==1 and .stalledAttempts==[1] and .lastStall.action=="restart" and .lastEvent.event=="stalled"
  and .progress.lastMaterialMono==1100 and .progress.fingerprints=={}' "$file" >/dev/null
cp "$file" "$tmp/chain-before"
check; assert "$rc" 0; assert "$out" ''
assert "$(field .attempt)" 2
# A repeat for the stalled attempt replays and changes nothing, in any order.
cp "$file" "$tmp/chain-before"
run "$chain" next 9 role-test --event stalled --attempt 1; assert "$rc" 0
jq -e '.action=="restart" and .attempt==2 and .replayed==true' <<<"$out" >/dev/null
cmp -s "$tmp/chain-before" "$file"
run "$chain" next 9 role-test --event transient --attempt 1; assert "$rc" 5
assert "$out" '{"error":"stale_attempt"}'
cmp -s "$tmp/chain-before" "$file"
run "$chain" next 9 role-test --event dialog --attempt 2; assert "$rc" 0
tick 1200; check; assert "$rc" 8
jq -e '.action=="fallback" and .stage=="fallback" and .useFallback==true and .attempt==3' <<<"$out" >/dev/null
assert "$(field '.stalledAttempts | length')" 2
tick 1300; check; assert "$rc" 7
jq -e '.action=="fail" and .stopReason=="stalled" and .signal=="stall_budget_exceeded" and has("replayed")==false' <<<"$out" >/dev/null
cp "$file" "$tmp/chain-before"; first_fail="$out"
tick 9000; check; assert "$rc" 7
assert "$out" "$(jq -c '. + {replayed:true}' <<<"$first_fail" | tr -d '\r')"
cmp -s "$tmp/chain-before" "$file"
next stalled; assert "$rc" 7
jq -e '.action=="fail" and .replayed==true' <<<"$out" >/dev/null
cmp -s "$tmp/chain-before" "$file"
assert "$(field '[.events[] | select(.event=="stalled")] | length')" 3
# The stall of next counts for the same attempt.
tick 1000; begin
next stalled; assert "$rc" 0; assert "$(field .attempt)" 2
assert "$(field '.stalledAttempts[0]')" 1
assert "$(field .progress.lastMaterialMono)" 1000
next stalled; assert "$rc" 0
jq -e '.action=="fallback" and has("replayed")==false' <<<"$out" >/dev/null
# A restart of another cause also opens a fresh budget.
tick 1000; begin; tick 1050
next transient; assert "$rc" 0; assert "$(field .progress.lastMaterialMono)" 1050
assert "$(field '.stalledAttempts | length')" 0
run "$chain" next 9 role-test --event stalled --attempt 1; assert "$rc" 5
tick 1149; check; assert "$rc" 0
# With nothing configured the absolute deadline still comes first.
tick 1000; begin; rewrite_deadline 0; tick 5000
check; assert "$rc" 7
jq -e '.signal=="recovery_deadline_exceeded" and .stopReason=="stalled"' <<<"$out" >/dev/null
assert "$(field '.stalledAttempts | length')" 0
assert "$(field .attempt)" 1
# A chain of an older version only has the absolute deadline.
begin; tick 9000
temp="$(mktemp "$(dirname "$file")/.legacy.XXXXXX")"
jq -c 'del(.progress, .stalledAttempts, .lastStall)' "$file" | tr -d '\r' >"$temp"; mv "$temp" "$file"
check; assert "$rc" 0; assert "$out" ''
expect stalled 0 restart primary STALLED '' ''
assert "$(field '.stalledAttempts[0]')" 1
# A reboot lowers the clock: rebase, no stall, and the budget counts from there.
tick 5000; begin
tick 7; check; assert "$rc" 0; assert "$out" ''
assert "$(field .progress.lastMaterialMono)" 7
tick 106; check; assert "$rc" 0
tick 107; check; assert "$rc" 8
# A lock timeout decides nothing.
tick 1000; begin; tick 2000; cp "$file" "$tmp/chain-before"
mkdir "$(dirname "$file")/.fence.lock"
echo "$$" >"$(dirname "$file")/.fence.lock/owner"
CLAUDE_ISSUE_FENCE_LOCK_SECONDS=1 run "$chain" check 9 role-test; assert "$rc" 6
assert "$out" '{"error":"lock_timeout"}'
rm -rf "$(dirname "$file")/.fence.lock"
cmp -s "$tmp/chain-before" "$file"
# A stale fence token of the caller is refused before anything is decided.
stale_token="role-test:$(field .generation):stale"
CLAUDE_ISSUE_ATTEMPT_FENCE="$stale_token" run "$chain" check 9 role-test; assert "$rc" 5
cmp -s "$tmp/chain-before" "$file"

# Two concurrent checks, then check and next: one transition each, in chain and ledger.
ledger="$plugin_root/scripts/execution-ledger.sh"
ledger_log="$repo/.claude/worktrees/workflow/issue-9/recovery/ledger.jsonl"
ledger_events() { jq -s --arg event "$1" '[.[] | select(.event==$event)] | length' "$ledger_log" | tr -d ''; }
rm -f "$ledger_log"
run "$ledger" begin 9 --mode AUTO --input-head "$(printf 'a%.0s' {1..40})" --branch issue/9; assert "$rc" 0
tick 1000; begin; tick 2000
for round in 1 2; do
  # A generous lock limit: under a loaded parallel gate the peer's check can
  # hold the fence lock past the 30 s default and the waiter exits 6
  # lock_timeout (issue #331); the asserted exit codes stay unchanged.
  for i in 1 2; do
    (rc=0; cd "$repo"; CLAUDE_ISSUE_FENCE_LOCK_SECONDS=300 bash "$chain" check 9 role-test >"$tmp/concurrent-$i.out" 2>/dev/null || rc=$?; echo "$rc" >"$tmp/concurrent-$i.rc") &
  done
  wait
  rcs="$(cat "$tmp/concurrent-1.rc" "$tmp/concurrent-2.rc" | tr -d '\r' | sort | tr '\n' ' ')"
  case "$round:$rcs" in
    1:'0 8 '|1:'8 8 ') ;;
    2:'0 7 '|2:'7 7 ') ;;
    *) echo "bad concurrent exit codes: round $round: $rcs" >&2; exit 1 ;;
  esac
  [[ "$round" == 2 ]] || { temp="$(mktemp "$(dirname "$file")/.stage.XXXXXX")"
    jq -c '.stage="fallback"' "$file" | tr -d '\r' >"$temp"; mv "$temp" "$file"
    tick 3000; }
done
assert "$(field '[.events[] | select(.event=="stalled")] | length')" 2
assert "$(field '.stalledAttempts | length')" 2
assert "$(field .attempt)" 2
assert "$(ledger_events stalled)" 2
tick 1000; begin; tick 2000; before_stalled="$(ledger_events stalled)"
(cd "$repo" && bash "$chain" check 9 role-test >/dev/null 2>&1 || true) &
(cd "$repo" && bash "$chain" next 9 role-test --event stalled --attempt 1 >/dev/null 2>&1 || true) &
wait
assert "$(field '[.events[] | select(.event=="stalled")] | length')" 1
assert "$(field .attempt)" 2
assert "$(ledger_events stalled)" "$((before_stalled + 1))"
run "$ledger" verify 9; assert "$rc" 0

# Pauses spend neither the role deadline nor a retry budget. A checkpoint
# resume mints once; a session resume preserves the fence identity.
tick 1000; begin
before_attempt_id="$(field .attemptId)"; before_generation="$(field .generation)"
before_deadline="$(field .deadlineAt)"; before_counters="$(field '[.stallRestarts,.transientRetries,.safeContinues,.delegateRetries]')"
expect exhausted 0 pause primary AUTO_RECOVERABLE '' ''
assert "$(field .attemptId)" "$before_attempt_id"
assert "$(field .generation)" "$before_generation"
assert "$(field .pauseCycles)" 1
pause_at="$(field .paused.at)"
rewrite_deadline 0
tick 9000; check; assert "$rc" 0; assert "$out" ''
assert "$(field '.progress.lastMaterialMono')" 1000
rewrite_deadline "$before_deadline"
temp="$(mktemp "$(dirname "$file")/.pause.XXXXXX")"
jq -c --argjson at "$((pause_at - 120))" '.paused.at=$at' "$file" | tr -d '\r' >"$temp"; mv "$temp" "$file"
tick 9100; run "$chain" next 9 role-test --event capacity_restored; assert "$rc" 0
jq -e '.action=="resume" and .stage=="primary" and .class=="AUTO_RECOVERABLE"' <<<"$out" >/dev/null
assert "$(field .deadlineAt)" "$((before_deadline + $(field .lastResume.at) - pause_at + 120))"
assert "$(field .attempt)" 1
assert "$(field .attemptId)" "$before_attempt_id"
assert "$(field .generation)" "$before_generation"
assert "$(field '.progress.lastMaterialMono')" 9100
assert "$(field '[.stallRestarts,.transientRetries,.safeContinues,.delegateRetries]')" "$before_counters"
jq -e '.paused==null and (.lastResume.at|type)=="number" and .pauseCycles==1' "$file" >/dev/null
run "$chain" next 9 role-test --event capacity_restored --fresh; assert "$rc" 5
assert "$out" '{"error":"not_paused"}'
expect exhausted 0 pause primary AUTO_RECOVERABLE '' ''
assert "$(field .pauseCycles)" 2
old_deadline="$(field .deadlineAt)"
second_pause_at="$(field .paused.at)"
temp="$(mktemp "$(dirname "$file")/.pause.XXXXXX")"
jq -c '.paused.at-=60' "$file" | tr -d '\r' >"$temp"; mv "$temp" "$file"
tick 9200; run "$chain" next 9 role-test --event capacity_restored --fresh; assert "$rc" 0
jq -e '.action=="restart" and .class=="AUTO_RECOVERABLE" and .useFallback==false' <<<"$out" >/dev/null
assert "$(field .deadlineAt)" "$((old_deadline + $(field .lastResume.at) - second_pause_at + 60))"
assert "$(field .attempt)" 2
assert "$(field .generation)" "$((before_generation + 1))"
[[ "$(field .attemptId)" != "$before_attempt_id" ]] || exit 1
assert "$(field '.progress.lastMaterialMono')" 9200
assert "$(field '[.stallRestarts,.transientRetries,.safeContinues,.delegateRetries]')" "$before_counters"
run "$chain" fence 9 role-test --attempt 1; assert "$rc" 5
assert "$(field .pauseCycles)" 2

# A fallback chain from an in-flight run keeps its profile after pause/resume.
begin; expect stalled 0 restart primary STALLED '' ''
expect stalled 0 fallback fallback STALLED '' ''
fallback_attempt="$(field .attempt)"; fallback_generation="$(field .generation)"
expect exhausted 0 pause fallback AUTO_RECOVERABLE '' ''
run "$chain" next 9 role-test --event capacity_restored; assert "$rc" 0
jq -e '.action=="resume" and .stage=="fallback" and .useFallback==true' <<<"$out" >/dev/null
assert "$(field .attempt)" "$fallback_attempt"
assert "$(field .generation)" "$fallback_generation"
assert "$(field .fallbackUsed)" true

# Material sources: one heartbeat per check, of the first changed kind, and the
# ledger deadline is wall-clock now + budget, not the role deadline.
wt="$tmp/worktree"; git init -q "$wt"
git -C "$wt" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
pane_record() {
  local temp
  mkdir -p "$(dirname "$herdr_record")"
  temp="$(mktemp "$(dirname "$herdr_record")/.record.XXXXXX")"
  jq -cn --arg pane "$1" '{agentPaneId:$pane}' | tr -d '\r' >"$temp"
  mv "$temp" "$herdr_record"
}
spool_dir="$repo/.claude/worktrees/workflow/progress"; mkdir -p "$spool_dir"
last_entry() { tail -n 1 "$ledger_log" | tr -d ''; }
pane_record pane-a
printf 'command\n' >"$spool_dir/pane-a.spool"
wall_before="$(date -u +%s)"
tick 1000; begin
wall_after="$(date -u +%s)"
assert "$(field .progress.spoolOffset)" 8
assert "$(field .progress.spoolPane)" pane-a
stall_deadline="$(last_entry | jq -r '.stallDeadline | fromdate' | tr -d '\r')"
(( stall_deadline >= wall_before + 90 && stall_deadline <= wall_after + 100 )) || { echo "ledger stall deadline: $stall_deadline between $wall_before and $wall_after" >&2; exit 1; }
tick 1010; check --worktree "$wt"; assert "$rc" 0
assert "$(field .progress.lastMaterialMono)" 1000
assert "$(field '.progress.fingerprints | keys | length')" 7
heartbeats="$(ledger_events heartbeat)"
tick 1020; check --worktree "$wt"; assert "$rc" 0
assert "$(ledger_events heartbeat)" "$heartbeats"
printf 'x\n' >"$wt/change"
printf 'command\ntool hash\n' >>"$spool_dir/pane-a.spool"
tick 1090; check --worktree "$wt"; assert "$rc" 0; assert "$out" ''
assert "$(field .progress.lastMaterialMono)" 1090
assert "$(ledger_events heartbeat)" "$((heartbeats + 1))"
assert "$(last_entry | jq -r .key | tr -d '\r')" tool
tick 1189; check --worktree "$wt"; assert "$rc" 0
tick 1190; check --worktree "$wt"; assert "$rc" 8
# The new attempt runs in a new pane, whose spool starts at 0.
assert "$(field .progress.spoolPane)" pane-a
offset="$(field .progress.spoolOffset)"
assert "$offset" "$(wc -c <"$spool_dir/pane-a.spool" | tr -d ' ')"
pane_record pane-b
printf 'command\n' >"$spool_dir/pane-b.spool"
tick 1200; check --worktree "$wt"; assert "$rc" 0
jq -e '.progress.spoolOffset==0 and .progress.spoolPane=="pane-b" and .progress.fingerprints.command=="1"' "$file" >/dev/null
printf 'command\n' >>"$spool_dir/pane-b.spool"
tick 1250; check --worktree "$wt"; assert "$rc" 0
assert "$(field .progress.lastMaterialMono)" 1250
assert "$(field .progress.fingerprints.command)" 2
# The same pane keeps its offset after a restart.
tick 1000; begin; tick 1001; check; next transient; assert "$rc" 0
offset="$(field .progress.spoolOffset)"
assert "$offset" "$(wc -c <"$spool_dir/pane-b.spool" | tr -d ' ')"
tick 1002; check; assert "$rc" 0
assert "$(field .progress.spoolOffset)" "$offset"
# Identical pane output and an idle agent status are no input: only time passes.
tick 1000; begin; check; assert "$rc" 0
for now_tick in 1040 1080; do tick "$now_tick"; check; assert "$rc" 0; done
tick 1102; check; assert "$rc" 8
# The probe runs outside the fence lock: gh may be slow.
fake_bin="$tmp/bin"; mkdir -p "$fake_bin"
printf '%s\n' '#!/usr/bin/env bash' \
  "if [[ -d \"$(dirname "$file")/.fence.lock\" ]]; then echo locked; else echo free; fi >>\"$tmp/gh-calls\"" \
  'echo "{\"state\":\"OPEN\",\"headRefOid\":\"$(cat "'"$tmp"'/gh-head")\",\"statusCheckRollup\":[]}"' >"$fake_bin/gh"
chmod +x "$fake_bin/gh"
echo head-1 >"$tmp/gh-head"
tick 1000; begin
PATH="$fake_bin:$PATH" run "$chain" check 9 role-test --pr 5; assert "$rc" 0
echo head-2 >"$tmp/gh-head"
tick 1050; PATH="$fake_bin:$PATH" run "$chain" check 9 role-test --pr 5; assert "$rc" 0
assert "$(field .progress.lastMaterialMono)" 1050
assert "$(sort -u "$tmp/gh-calls" | tr -d '\r')" free
assert "$(last_entry | jq -r .key | tr -d '\r')" github
unset CLAUDE_ISSUE_MONOTONIC_FILE CLAUDE_ISSUE_STALL_BUDGET_SECONDS
echo 'test-role-recovery: ok'
