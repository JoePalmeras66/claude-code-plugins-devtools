#!/usr/bin/env bash
# AUTO role-domain matrix: all fixtures and fake services live in a temp repo.
set -euo pipefail
trap 'printf "not ok - role matrix line %s\n" "$LINENO" >&2' ERR

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
. "$plugin_root/tests/lib/interaction-sink.sh"
. "$plugin_root/tests/lib/auto-e2e.sh"

matrix="$plugin_root/tests/fixtures/auto-e2e/matrix.json"
recovery="$plugin_root/scripts/role-recovery.sh"
summary="$plugin_root/scripts/workflow-summary.sh"
verify="$plugin_root/scripts/verify-recovery.sh"
context="$plugin_root/scripts/herdr-context.sh"
agent="$plugin_root/scripts/herdr-agent.sh"
fence="$plugin_root/scripts/attempt-fence.sh"
profiles_root="$(cd "$plugin_root/../.." && pwd)/herdr-plugins/issue-workflow-profiles"
command -v jq >/dev/null
e2e_repo auto-e2e-roles
trap 'rm -rf -- "$E2E_TMP"' EXIT
e2e_fake_gh
e2e_fake_herdr
e2e_fake_sleep
cat >"$E2E_TMP/bin/date" <<'E2E_DATE'
#!/usr/bin/env bash
if [[ -n ${E2E_USAGE_NOW:-} && $* == '-u +%s' ]]; then
  printf '%s\n' "$E2E_USAGE_NOW"
else
  /usr/bin/date "$@"
fi
E2E_DATE
chmod +x "$E2E_TMP/bin/date"
printf '%s\n' \
  '[profile issue-implementer]' 'kind = claude' 'fallback = implementation-fallback' '' \
  '[profile implementation-fallback]' 'kind = claude' '' \
  '[profile implementation-fixer]' 'kind = claude' 'fallback = fixer-fallback' '' \
  '[profile fixer-fallback]' 'kind = claude' >"$E2E_TMP/profiles.ini"

fail() { printf 'not ok - case %s: %s\n' "$1" "$2" >&2; exit 1; }
run_script() {
  local script="$1"; shift
  result=''; rc=0
  result="$(cd "$E2E_REPO" && bash "$script" "$@")" || rc=$?
  result="${result//$'\r'/}"
}
expect_rc() { [[ $rc -eq $2 ]] || fail "$1" "expected exit $2, got $rc: $result"; }
expect_json() {
  jq -e "$2" <<<"$result" >/dev/null || fail "$1" "unexpected JSON: $result"
}
chain_file() { printf '%s/.claude/worktrees/workflow/issue-%s/recovery/role-impl.json' "$E2E_REPO" "$1"; }
summary_file() { printf '%s/.claude/worktrees/workflow/issue-%s/workflow-summary.json' "$E2E_REPO" "$1"; }
herdr_file() { printf '%s/.claude/worktrees/workflow/issue-%s/herdr/role-impl.json' "$E2E_REPO" "$1"; }
usage_file() { printf '%s/.claude/worktrees/workflow/issue-%s/recovery/usage-pause/role-impl.json' "$E2E_REPO" "$1"; }
scenario() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$HERDR_FAKE_DIR/scenario"; }
reset_scenario() { : >"$HERDR_FAKE_DIR/scenario"; }
profile_scenario() {
  scenario 'plugin list --json' 0 "$(jq -cn --arg root "$profiles_root" '{type:"plugin_list",plugins:[{plugin_id:"issue-workflow.profiles",enabled:true,plugin_root:$root}]}')\n"
  scenario 'plugin config-dir issue-workflow.profiles' 0 "$E2E_TMP\n"
}
open_runtime() {
  local id="$1" pane="$2" ws="$3" role="$4" fallback="${5:-false}" name="iw${1}-role-impl"
  reset_scenario
  scenario 'workspace create *' 0 "$(jq -cn --arg ws "$ws" --arg pane "$pane" '{type:"workspace_created",workspace:{workspace_id:$ws},tab:{tab_id:"tab-a"},root_pane:{pane_id:$pane},already_open:false}')\n"
  run_script "$context" open "$id" role-impl
  expect_rc "$id" 0
  reset_scenario
  profile_scenario
  scenario "workspace get $ws" 0 "$(jq -cn --arg ws "$ws" '{type:"workspace_info",workspace:{workspace_id:$ws}}')\n"
  scenario 'agent list' 0 '{"type":"agent_list","agents":[]}\n'
  scenario 'agent start *' 0 "$(jq -cn --arg name "$name" --arg pane "$pane" '{type:"agent_started",agent:{name:$name,pane_id:$pane,agent_status:"idle"}}')\n"
  if [[ $fallback == true ]]; then
    run_script "$agent" start "$id" role-impl --role "$role" --fallback --timeout 3001
  else
    run_script "$agent" start "$id" role-impl --role "$role" --timeout 3001
  fi
  expect_rc "$id" 0
  jq -e --arg pane "$pane" --argjson fallback "$fallback" '.agentPaneId==$pane and .fallbackUsed==$fallback' "$(herdr_file "$id")" >/dev/null || fail "$id" 'wrong herdr runtime record'
}
close_runtime() {
  local id="$1" ws="$2"
  reset_scenario
  scenario "workspace close $ws" 0 '{"type":"ok"}\n'
  run_script "$context" close "$id" role-impl
  expect_rc "$id" 0
}
e2e_usage_prepare() {
  local id="$1" cycle="$2" now="$3" pane="pane-${id}-primary" name marker output="$E2E_TMP/usage-${id}-${cycle}.txt"
  if (( cycle == 1 )); then
    open_runtime "$id" "$pane" "ws-${id}-primary" issue-implementer
  fi
  name="$(jq -r '.agentName' "$(herdr_file "$id")")"
  if (( cycle == 1 )); then
    printf 'quota gone\n' >"$output"
    jq --arg output "$output" --argjson now "$now" \
      '.profile.exhausted="quota gone" | .exhausted={at:$now,where:"pane",pattern:"quota gone",outputFile:$output}' \
      "$(herdr_file "$id")" >"$E2E_TMP/usage-record.json"
    mv "$E2E_TMP/usage-record.json" "$(herdr_file "$id")"
  else
    marker="$(jq -r '.usageResume.marker' "$(herdr_file "$id")")"
    [[ -n $marker && $marker != null ]] || fail "$id" 'first resume marker missing'
    reset_scenario
    scenario "agent get $name" 0 "$(jq -cn --arg name "$name" --arg pane "$pane" '{type:"agent_info",agent:{name:$name,pane_id:$pane,agent_status:"idle"}}')\n"
    scenario "agent read $name *" 0 "$(jq -cn --arg marker "$marker" '{type:"pane_read",read:{text:("quota gone\n"+$marker+"\nready")}}')\n"
    run_script "$agent" observe "$id" role-impl
    expect_rc "$id" 0
    jq -e '.exhausted==null' "$(herdr_file "$id")" >/dev/null || fail "$id" 'old exhaustion re-detected after marker'
    reset_scenario
    scenario "agent get $name" 0 "$(jq -cn --arg name "$name" --arg pane "$pane" '{type:"agent_info",agent:{name:$name,pane_id:$pane,agent_status:"idle"}}')\n"
    scenario "agent read $name *" 0 "$(jq -cn --arg marker "$marker" '{type:"pane_read",read:{text:("quota gone\n"+$marker+"\nquota gone")}}')\n"
    run_script "$agent" observe "$id" role-impl
    expect_rc "$id" 11
    expect_json "$id" '.outcome=="exhausted"'
  fi
  reset_scenario
  scenario "agent read $name *" 0 '{"type":"pane_read","read":{"text":"ready"}}\n'
  scenario "agent get $name" 0 "$(jq -cn --arg name "$name" --arg pane "$pane" '{type:"agent_info",agent:{name:$name,pane_id:$pane,agent_status:"idle"}}')\n"
}
assert_restart_runtime() {
  local id="$1" role="$2" old new recorded_name
  open_runtime "$id" "pane-${id}-1" "ws-${id}-1" "$role"
  old="$(jq -r .agentPaneId "$(herdr_file "$id")")"
  if [[ $id == 26 ]]; then
    recorded_name="$(jq -r .agentName "$(herdr_file "$id")")"
    reset_scenario
    scenario "agent get $recorded_name" 0 "$(jq -cn --arg pane "$old" --arg name "$recorded_name" '{type:"agent_info",agent:{name:$name,pane_id:$pane,agent_status:"working"}}')\n"
    scenario "agent read $recorded_name *" 0 '{"type":"pane_read","read":{"text":"Thinking aloud; no report or completed work"}}\n'
    run_script "$agent" observe "$id" role-impl --lines 20
    expect_rc "$id" 0
    expect_json "$id" '.outcome=="working" and (.tail | contains("Thinking aloud"))'
  fi
  close_runtime "$id" "ws-${id}-1"
  open_runtime "$id" "pane-${id}-2" "ws-${id}-2" "$role"
  new="$(jq -r .agentPaneId "$(herdr_file "$id")")"
  [[ -n $old && -n $new && $old != "$new" ]] || fail "$id" 'restart reused the first conversation pane'
  close_runtime "$id" "ws-${id}-2"
}
assert_stalled() {
  local id="$1" before
  jq -e '.events | any(.[]; .event=="stalled" and .decision.class=="STALLED")' "$(chain_file "$id")" >/dev/null || fail "$id" 'STALLED missing from recovery chain'
  before="$(jq -r .recoveryCount "$(summary_file "$id")")"
  run_script "$summary" recover "$id" STALLED
  expect_rc "$id" 0
  jq -e --argjson count "$((before + 1))" '.status=="running" and .recoveryCount==$count' "$(summary_file "$id")" >/dev/null || fail "$id" 'recover STALLED did not update summary'
}

for id in 2 3 4 5 6 13 24 26 27 28; do
  expected="$(jq -er --argjson id "$id" '.[] | select(.id==$id and .domain=="roles") | .expectedQuestions' "$matrix")"
  question_type="$(jq -r --argjson id "$id" '.[] | select(.id==$id) | .questionType // empty' "$matrix")"
  final_state="$(jq -er --argjson id "$id" '.[] | select(.id==$id) | .finalState' "$matrix")"
  sink_init "$E2E_TMP/sink-$id"
  state="$(e2e_drive_role "$id" "$id")" || fail "$id" 'role driver failed'
  [[ $state == "$final_state" ]] || fail "$id" "expected $final_state, got $state"
  if [[ -n $question_type ]]; then sink_assert "$id" "$expected" "$question_type" || fail "$id" 'question type mismatch'
  else sink_assert "$id" "$expected" || fail "$id" 'question count mismatch'; fi

  case "$id" in
    # auto-e2e-case: 2
    2) jq -e '.attempt==1 and .safeContinues==1 and .lastEvent.decision.action=="resume"' "$(chain_file "$id")" >/dev/null || fail "$id" 'safe continue did not resume in place' ;;
    # auto-e2e-case: 3
    3) assert_stalled "$id"; jq -e '.attempt==2 and .stallRestarts==1 and .stage=="primary"' "$(chain_file "$id")" >/dev/null || fail "$id" 'stall did not restart'; assert_restart_runtime "$id" issue-implementer ;;
    # auto-e2e-case: 4
    4)
      jq -e '.stage=="primary" and .fallbackUsed==false and .pauseCycles==1 and .paused==null and .lastEvent.decision.action=="resume"' "$(chain_file "$id")" >/dev/null || fail "$id" 'usage pause did not resume the primary role'
      jq -e '.state=="RUNNING" and .cycles==1 and .resumeMode=="session" and .fallbackUsed==false and (.history|length)==1' "$(usage_file "$id")" >/dev/null || fail "$id" 'usage pause record did not complete one cycle'
      jq -e '.exhausted==null and .usageResume.marker!=null and .fallbackUsed==false' "$(herdr_file "$id")" >/dev/null || fail "$id" 'same profile was not ready after resume'
      close_runtime "$id" "ws-${id}-primary"
      ;;
    # auto-e2e-case: 5
    5) jq -e '.attempt==1 and .safeContinues==1 and .lastEvent.decision.action=="resume"' "$(chain_file "$id")" >/dev/null || fail "$id" 'known safe dialog was not resumed' ;;
    # auto-e2e-case: 6
    6) jq -e '.lastEvent.decision.action=="fail" and .lastEvent.decision.stopReason=="runtime_dialog" and .lastEvent.decision.signal=="unknown_runtime_state"' "$(chain_file "$id")" >/dev/null || fail "$id" 'unknown dialog did not fail technically' ;;
    # auto-e2e-case: 13
    13)
      assert_stalled "$id"
      assert_restart_runtime "$id" implementation-fixer
      workflow="$E2E_REPO/.claude/worktrees/workflow/issue-$id"
      mkdir -p "$workflow/plan"
      jq -cn '{body:"## Acceptance Criteria\n- [ ] AC-1 Fixture criterion\n"}' >"$workflow/issue.json"
      printf '%s\n' 'AC-1: fixture criterion' >"$workflow/plan/acceptance-matrix.md"
      run_script "$verify" begin "$id"; expect_rc "$id" 0
      run_script "$verify" next "$id" --event fail; expect_rc "$id" 0
      expect_json "$id" '.action=="fix" and .class=="AUTO_RECOVERABLE" and .stopReason==null'
      jq -e '.events | all(.[]; .event!="stalled")' "$workflow/recovery/verify-loop.json" >/dev/null || fail "$id" 'functional failure entered stall path'
      ;;
    # auto-e2e-case: 24
    24)
      chain="$(chain_file "$id")"
      before="$(cat "$chain")"
      workflow="$E2E_REPO/.claude/worktrees/workflow/issue-$id"
      report="$workflow/role-report.json"
      rejects="$workflow/recovery/fence-rejects.jsonl"
      run_script "$fence" current "$id" role-impl; expect_rc "$id" 0
      expect_json "$id" '.generation==2'
      token_g2="$(jq -r '.token' <<<"$result")"
      token_g1="role-impl:1:$(jq -r '.runId' "$chain" | tr -d '\r')-role-impl-g1"
      # The zombie of generation 1 stages through the real script, into its own directory.
      CLAUDE_ISSUE_ATTEMPT_FENCE="$token_g1" run_script "$fence" stage "$id" role-impl "$report"; expect_rc "$id" 0
      staged_g1="$result"
      [[ $staged_g1 == *"/attempts/role-impl/g1/"* ]] || fail "$id" "late attempt staged outside g1: $staged_g1"
      jq -cn '{attempt:1,result:"READY"}' >"$staged_g1"
      run_script "$recovery" fence "$id" role-impl --attempt 1; expect_rc "$id" 5
      expect_json "$id" '.error=="stale_attempt" and .current==2'
      [[ "$(cat "$chain")" == "$before" ]] || fail "$id" 'stale report changed chain'
      run_script "$fence" publish "$id" role-impl --token "$token_g1"; expect_rc "$id" 5
      expect_json "$id" '.error=="stale_attempt" and .reason=="STALE_ATTEMPT" and .generation==1 and .current==2'
      [[ ! -e $report ]] || fail "$id" 'stale report became authoritative'
      jq -se 'map(select(.operation=="publish" and .requested==1 and .current==2 and .ctx=="role-impl")) | length==1' "$rejects" >/dev/null || fail "$id" 'stale publish not audited'
      run_script "$recovery" fence "$id" role-impl --attempt 2; expect_rc "$id" 0
      expect_json "$id" '.fence=="current" and .attempt==2'
      # Generation 2 stages and publishes; the canonical report is its own.
      run_script "$fence" stage "$id" role-impl "$report"; expect_rc "$id" 0
      staged_g2="$result"
      [[ $staged_g2 == *"/attempts/role-impl/g2/"* ]] || fail "$id" "current attempt staged outside g2: $staged_g2"
      jq -cn '{attempt:2,result:"READY"}' >"$staged_g2"
      run_script "$fence" publish "$id" role-impl --token "$token_g2"; expect_rc "$id" 0
      expect_json "$id" '.published==true and .generation==2'
      jq -e '.attempt==2 and .result=="READY"' "$report" >/dev/null || fail "$id" 'generation 2 report not authoritative'
      # A second late publish changes nothing that generation 2 published.
      run_script "$fence" publish "$id" role-impl --token "$token_g1"; expect_rc "$id" 5
      jq -e '.attempt==2 and .result=="READY"' "$report" >/dev/null || fail "$id" 'late publish overwrote generation 2'
      [[ "$(cat "$chain")" == "$before" ]] || fail "$id" 'fence changed chain'
      sink_assert "$id" 0 || fail "$id" 'fenced late write raised a question'
      ;;
    # auto-e2e-case: 26
    26) assert_stalled "$id"; assert_restart_runtime "$id" issue-implementer ;;
    # auto-e2e-case: 27
    27) jq -e '.transientRetries==2 and .lastEvent.decision.action=="fail" and .lastEvent.decision.signal=="transient_retries_exhausted"' "$(chain_file "$id")" >/dev/null || fail "$id" 'transient budget did not terminate'; jq -e '.status=="stopped" and .finalOutcome=="technical-failed"' "$(summary_file "$id")" >/dev/null || fail "$id" 'technical failure not summarized' ;;
    # auto-e2e-case: 28
    28)
      jq -e '.stage=="primary" and .fallbackUsed==false and .pauseCycles==2 and .paused==null and ([.events[].event]==["exhausted","capacity_restored","exhausted","capacity_restored"])' "$(chain_file "$id")" >/dev/null || fail "$id" 'second exhaustion did not resume the primary role'
      jq -e '.state=="RUNNING" and .cycles==2 and .resumeMode=="session" and .fallbackUsed==false and (.history|length)==2 and (.history[0].cycle==1) and (.history[1].cycle==2)' "$(usage_file "$id")" >/dev/null || fail "$id" 'usage pause record did not complete two cycles'
      jq -e '.exhausted==null and .usageResume.marker!=null and .fallbackUsed==false' "$(herdr_file "$id")" >/dev/null || fail "$id" 'second resume changed the profile'
      close_runtime "$id" "ws-${id}-primary"
      ;;
  esac
  printf 'ok - auto e2e role case %s\n' "$id"
done

# Standalone case (no matrix id): a delegate-blocked implementer is restarted once
# with a fresh attempt and the run continues to step 5 without a user question.
id=29
case_name=delegate-blocked
sink_init "$E2E_TMP/sink-$case_name"
workflow="$E2E_REPO/.claude/worktrees/workflow/issue-$id"
run_script "$summary" start "$id" AUTO; expect_rc "$case_name" 0
run_script "$recovery" begin "$id" role-impl --role issue-implementer; expect_rc "$case_name" 0
open_runtime "$id" "pane-${id}-1" "ws-${id}-1" issue-implementer
first_pane="$(jq -r .agentPaneId "$(herdr_file "$id")")"
mkdir -p "$workflow/reports"
single_report="$workflow/reports/single.md"
printf '%s\n' '# Report single' '' 'IMPLEMENTATION_STATUS: BLOCKED' \
  'BLOCKER: delegate codex:codex-rescue failed before any change' >"$single_report"
status_line="$(grep -E '^IMPLEMENTATION_STATUS: ' "$single_report" | tail -n 1 | tr -d '\r')"
blocker="$(sed -n 's/^BLOCKER: //p' "$single_report" | tr -d '\r')"
[[ $status_line == 'IMPLEMENTATION_STATUS: BLOCKED' ]] || fail "$case_name" "implementer not blocked: $status_line"
[[ $blocker == 'delegate '* ]] || fail "$case_name" "blocker is not a delegate blocker: $blocker"
[[ $blocker != 'delegate codex auth lost'* && $blocker != 'delegate args '* ]] || fail "$case_name" "blocker must not be auth-lost or args: $blocker"
close_runtime "$id" "ws-${id}-1"
run_script "$recovery" next "$id" role-impl --event delegate_blocked; expect_rc "$case_name" 0
expect_json "$case_name" '.action=="restart" and .attempt==2'
jq -e '.attempt==2 and .delegateRetries==1 and .lastEvent.event=="delegate_blocked"' "$(chain_file "$id")" >/dev/null || fail "$case_name" 'delegate_blocked restart not recorded in chain'
before="$(jq -r .recoveryCount "$(summary_file "$id")")"
run_script "$summary" recover "$id" AUTO_RECOVERABLE; expect_rc "$case_name" 0
jq -e --argjson count "$((before + 1))" '.status=="running" and .recoveryCount==$count' "$(summary_file "$id")" >/dev/null || fail "$case_name" 'recover AUTO_RECOVERABLE did not update summary'
# The fresh attempt runs in a new conversation pane and finishes ready for verification.
open_runtime "$id" "pane-${id}-2" "ws-${id}-2" issue-implementer
second_pane="$(jq -r .agentPaneId "$(herdr_file "$id")")"
[[ -n $first_pane && -n $second_pane && $first_pane != "$second_pane" ]] || fail "$case_name" 'fresh attempt reused the first conversation pane'
printf '%s\n' '# Report single' '' 'IMPLEMENTATION_STATUS: READY_FOR_VERIFICATION' >"$single_report"
close_runtime "$id" "ws-${id}-2"
status_line="$(grep -E '^IMPLEMENTATION_STATUS: ' "$single_report" | tail -n 1 | tr -d '\r')"
[[ $status_line == 'IMPLEMENTATION_STATUS: READY_FOR_VERIFICATION' ]] || fail "$case_name" "fresh attempt not ready: $status_line"
# Step 5: verification begins on the fixture issue and acceptance matrix.
mkdir -p "$workflow/plan"
jq -cn '{body:"## Acceptance Criteria\n- [ ] AC-1 Fixture criterion\n"}' >"$workflow/issue.json"
printf '%s\n' 'AC-1: fixture criterion' >"$workflow/plan/acceptance-matrix.md"
run_script "$verify" begin "$id"; expect_rc "$case_name" 0
jq -e '.status=="running" and .stopReason==null' "$(summary_file "$id")" >/dev/null || fail "$case_name" 'summary not running after step 5 entry'
sink_assert "$case_name" 0 || fail "$case_name" 'delegate-blocked recovery raised a user question'
printf 'ok - auto e2e role case %s\n' "$case_name"
