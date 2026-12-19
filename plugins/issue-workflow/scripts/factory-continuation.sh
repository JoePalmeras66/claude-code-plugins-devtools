#!/usr/bin/env bash
# Factory continuation: the completion-event consumer of the Scheduling module
# (contract issue-workflow-factory-scheduler version 3, ../factory-scheduler-contract.md).
# CLI and library: sourcing defines only cont_* functions and CONT_* variables (plus
# the sched_*/SCHED_* ones of the sourced factory-scheduler.sh) and runs nothing.
#
# It reads the evidence of one dispatch (probe port `remote-workflow.sh status`, the
# run summary via `workflow-summary.sh show`, GitHub only via `issue-queue.sh observe`),
# finishes or isolates the dispatch exactly once in the scheduler's events.jsonl and
# then runs exactly one sched_pass. It has no loop, no claim and no dispatch logic of
# its own, never authorizes, unholds or refreshes a job, never sets mode dispatch and
# never writes workflow-summary.json, the ledger or recovery/.
#
# Commands (JSON on stdout, the scheduler exit codes):
#   evaluate <dispatchId>                          read only:
#       {dispatchId,state,decision:completed|isolate|pending,reason,evidence}
#   complete <dispatchId> --fence f [--event-id id]
#       completed: completion_observed, queue release --outcome done
#                  --event-id <dispatchId>.finish, dispatch_finished (outcome done)
#       isolate:   completion_observed, queue hold, release --outcome requeue
#                  --event-id <dispatchId>.isolate, dispatch_isolated; policy halt also
#                  appends mode_set observe by "continuation"
#       pending:   completion_observed (event id <dispatchId>.pending.<reason>) only when
#                  (decision,reason) differs from the stored .completion; no transition
#       After a transition (and only then) the lock is released and one
#       `sched_pass continuation` runs. A terminal dispatch is {idempotent:true} with the
#       stored decision; an abandoned one is {late:true,idempotent:true}; another fence
#       is exit 5 stale_fence.
#   reconcile [--event-id id]                      restart / lost-event path:
#       sched_recover_pass, then the complete logic for every started/acked dispatch in
#       fence order with its stored fence, then one sched_pass when anything
#       transitioned. {completed,isolated,pending,dispatched,idempotent}
# Exits: 0 ok; 3 not_found; 5 {error:conflict,reason}; 6 lock_timeout|probe_unavailable|
# summary_unavailable|github_unavailable|queue_unavailable|write_failed (an evidence
# failure records nothing); 7 scheduler_corrupt; 64 usage|invalid_argument; 99 crash hook.
#
# Completion rules (rule ids of contract v2):
#   completed           probe passed + summary status completed, closeResult CLOSED,
#                       mergedAt set, pr set, fullGate PASS with a 40-hex fullGateHead or
#                       NOT_REQUIRED + observe issueState CLOSED and pr.merged true
#   pending             run_active (probe queued|running|awaiting_input|paused), no_run
#                       (probe none), close_missing (merged, issue still OPEN),
#                       merge_missing (not merged yet), evidence_incomplete (summary
#                       missing or not completed while the probe passed)
#   isolate             run_failed (probe failed), run_cancelled (probe cancelled),
#                       gate_failed (fullGate FAIL on a passed run), evidence_mismatch
#                       (closed without merge, or merged into another baseRef than the
#                       registered branch)
#
# Knobs and hooks:
#   CLAUDE_ISSUE_CONTINUATION_ON_FAILURE     continue (default) | halt
#   CLAUDE_ISSUE_CONTINUATION_SUMMARY        summary command path (run as
#                                            `bash <path> show <n>` in the repo path;
#                                            default workflow-summary.sh)
#   CLAUDE_ISSUE_CONTINUATION_CRASH_AFTER    completion_observed|queue_released: exit 99
#                                            at that point (restart tests)
#   Reused: CLAUDE_ISSUE_SCHEDULER_DIR, _QUEUE, _PROBE, _NOW (see factory-scheduler.sh).

CONT_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=factory-scheduler.sh
. "$CONT_SCRIPT_DIR/factory-scheduler.sh"

cont_usage() {
  echo 'usage: factory-continuation.sh evaluate <dispatchId> | complete <dispatchId> --fence f [--event-id id] | reconcile [--event-id id]' >&2
  exit 64
}

cont_config() {
  CONT_POLICY="${CLAUDE_ISSUE_CONTINUATION_ON_FAILURE:-continue}"
  [[ "$CONT_POLICY" == continue || "$CONT_POLICY" == halt ]] || sched_bad CLAUDE_ISSUE_CONTINUATION_ON_FAILURE
  CONT_SUMMARY_CMD="${CLAUDE_ISSUE_CONTINUATION_SUMMARY:-$CONT_SCRIPT_DIR/workflow-summary.sh}"
  CONT_CRASH="${CLAUDE_ISSUE_CONTINUATION_CRASH_AFTER:-}"
  [[ -z "$CONT_CRASH" || "$CONT_CRASH" == completion_observed || "$CONT_CRASH" == queue_released ]] \
    || sched_bad CLAUDE_ISSUE_CONTINUATION_CRASH_AFTER
}

cont_crash() { [[ "$CONT_CRASH" != "$1" ]] || exit 99; }

# Summary port: sets CONT_SUMMARY (compact JSON, or null when the run has none).
# Returns 6 when the command fails otherwise.
cont_summary() {
  local path="$1" issue="$2" out rc=0
  CONT_SUMMARY=null
  out="$(cd "$path" 2>/dev/null && CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO="$path" bash "$CONT_SUMMARY_CMD" show "$issue" 2>/dev/null)" || rc=$?
  (( rc == 3 )) && return 0
  (( rc == 0 )) || return 6
  CONT_SUMMARY="$(printf '%s\n' "$out" | tail -n 1 | sched_jq -c 'if type == "object" then . else error("shape") end' 2>/dev/null)" \
    || return 6
  [[ -n "$CONT_SUMMARY" ]] || return 6
}

# Gathers the evidence of one dispatch record outside the lock. Sets CONT_DECISION,
# CONT_REASON and CONT_EVIDENCE; on a failure sets CONT_ERROR and returns 6.
cont_gather() {
  local record="$1" repo path branch issue job s obs='null' pr rule
  CONT_ERROR='' CONT_DECISION='' CONT_REASON='' CONT_EVIDENCE='{}' CONT_SUMMARY=null
  repo="$(sched_jq -r .repo <<<"$record")" issue="$(sched_jq -r .issue <<<"$record")" job="$(sched_jq -r .jobId <<<"$record")"
  path="$(sched_jq -r --arg r "$repo" '.[$r].path // ""' <<<"$SCHED_REPOS")"
  branch="$(sched_jq -r --arg r "$repo" '.[$r].branch // ""' <<<"$SCHED_REPOS")"
  sched_probe "$path" "$issue"
  [[ "$SCHED_PROBE" != unavailable ]] || { CONT_ERROR=probe_unavailable; return 6; }
  case "$SCHED_PROBE_STATUS" in
    none) CONT_DECISION=pending CONT_REASON=no_run ;;
    queued|running|awaiting_input|paused) CONT_DECISION=pending CONT_REASON=run_active ;;
    failed|cancelled|passed)
      cont_summary "$path" "$issue" || { CONT_ERROR=summary_unavailable; return 6; }
      s="$CONT_SUMMARY"
      if [[ "$SCHED_PROBE_STATUS" == failed ]]; then CONT_DECISION=isolate CONT_REASON=run_failed
      elif [[ "$SCHED_PROBE_STATUS" == cancelled ]]; then CONT_DECISION=isolate CONT_REASON=run_cancelled
      else
        rule="$(sched_jq -r 'if . == null or .status != "completed" then "pending evidence_incomplete"
          elif .fullGate == "FAIL" then "isolate gate_failed"
          elif ((.mergedAt // "") | tostring) == "" then "pending merge_missing"
          elif (.pr | type) != "number" then "pending evidence_incomplete"
          elif (.fullGate == "NOT_REQUIRED" or (.fullGate == "PASS" and ((.fullGateHead // "") | tostring | test("^[0-9a-f]{40}$")))) | not
            then "pending evidence_incomplete"
          else "observe \(.pr)" end' <<<"$s")"
        if [[ "$rule" == observe\ * ]]; then
          pr="${rule#observe }"
          sched_queue observe "$job" --pr "$pr"
          (( SCHED_QRC == 0 )) || { CONT_ERROR=github_unavailable; return 6; }
          obs="$(sched_jq -c 'if (.issueState | type) == "string" then . else error("shape") end' <<<"$SCHED_QOUT" 2>/dev/null)" \
            || { CONT_ERROR=github_unavailable; return 6; }
          [[ -n "$obs" ]] || { CONT_ERROR=github_unavailable; return 6; }
          rule="$(sched_jq -r --argjson s "$s" --arg branch "$branch" '
            if (.pr.merged // false) != true then
              (if .issueState == "CLOSED" then "isolate evidence_mismatch" else "pending merge_missing" end)
            elif $branch != "" and (.pr.baseRef // "") != $branch then "isolate evidence_mismatch"
            elif .issueState != "CLOSED" then "pending close_missing"
            elif $s.closeResult != "CLOSED" then "pending close_missing"
            else "completed completed" end' <<<"$obs")"
        fi
        CONT_DECISION="${rule%% *}" CONT_REASON="${rule#* }"
      fi ;;
    *) CONT_ERROR=probe_unavailable; return 6 ;;
  esac
  CONT_EVIDENCE="$(sched_jq -cn --arg probe "$SCHED_PROBE_STATUS" --argjson s "$CONT_SUMMARY" --argjson gh "$obs" '
    {probe:$probe,
     summary:(if $s == null then null else $s | {status, finalOutcome, pr, fullGate, fullGateHead, mergedAt,
       closeResult, stopReason, failureClass} end),
     github:$gh}')"
}

# The decision stored for a terminal dispatch.
cont_stored() {
  sched_jq -c '. as $d | if .state == "finished" then {decision:"completed", reason:(.completion.reason // "completed")}
    elif .state == "isolated" then {decision:"isolate", reason:(.reason // .completion.reason)}
    elif .state == "abandoned" then {decision:null, reason:.reason}
    else {decision:(.completion.decision // null), reason:(.completion.reason // null)} end' <<<"$1"
}

# Appends completion_observed unless the stored .completion has the same decision and
# reason. $2 is an optional event id.
cont_observe_locked() {
  local current="$1" eid="$2"
  [[ "$(sched_jq -r '"\(.completion.decision // "") \(.completion.reason // "")"' <<<"$current")" != "$CONT_DECISION $CONT_REASON" ]] \
    || return 0
  if [[ -n "$eid" ]] && sched_idempotent "$eid" >/dev/null; then eid=''; fi
  sched_append "$(sched_jq -cn --argjson d "$current" --arg dec "$CONT_DECISION" --arg reason "$CONT_REASON" \
    --argjson ev "$CONT_EVIDENCE" --arg eid "$eid" \
    '{type:"completion_observed", dispatchId:$d.dispatchId, payload:{fence:$d.fence, decision:$dec, reason:$reason, evidence:$ev}}
      + (if $eid == "" then {} else {eventId:$eid} end)')"
}

# Applies the gathered decision to dispatch $1 with fence $2 in one transaction (CAS on
# state and fence). $3 request JSON, $4 optional event id. Sets CONT_RESULT and
# CONT_TRANSITION (0|1); returns 0, 3 (not found), 5 (CONT_CONFLICT) or 6 (CONT_ERROR).
cont_apply() {
  local id="$1" fence="$2" request="$3" eid="$4" state current st job token
  CONT_TRANSITION=0 CONT_RESULT='' CONT_CONFLICT='' CONT_ERROR=''
  sched_lock
  state="$(sched_state)"
  current="$(sched_dispatch "$state" "$id")"
  [[ -n "$current" ]] || { sched_unlock; return 3; }
  st="$(sched_jq -r .state <<<"$current")"
  if [[ "$st" == abandoned ]]; then
    sched_unlock
    CONT_RESULT="$(sched_jq -c '{dispatchId, state, reason, late:true, idempotent:true}' <<<"$current")"
    return 0
  fi
  [[ "$(sched_jq -r .fence <<<"$current")" == "$fence" ]] || { sched_unlock; CONT_CONFLICT=stale_fence; return 5; }
  if [[ "$st" == finished || "$st" == isolated ]]; then
    sched_unlock
    CONT_RESULT="$(sched_jq -c --argjson s "$(cont_stored "$current")" '(del(.claimToken)) + $s + {idempotent:true}' <<<"$current")"
    return 0
  fi
  [[ "$st" == started || "$st" == acked ]] || { sched_unlock; CONT_CONFLICT=invalid_transition; return 5; }
  job="$(sched_jq -r .jobId <<<"$current")" token="$(sched_jq -r .claimToken <<<"$current")"
  case "$CONT_DECISION" in
    pending)
      cont_observe_locked "$current" "${eid:-$id.pending.$CONT_REASON}" ;;
    completed)
      cont_observe_locked "$current" ''
      cont_crash completion_observed
      sched_queue release "$job" --token "$token" --outcome done --event-id "$id.finish"
      case "$SCHED_QRC" in
        0) ;;
        3|5)
          sched_abandon_locked "$current" claim_lost no
          sched_unlock
          CONT_CONFLICT=claim_lost
          return 5 ;;
        *) sched_unlock; CONT_ERROR=queue_unavailable; return 6 ;;
      esac
      cont_crash queue_released
      sched_append "$(sched_jq -cn --arg id "$id" --argjson fence "$fence" --arg eid "$eid" --argjson request "$request" \
        '{type:"dispatch_finished", dispatchId:$id, payload:{fence:$fence, outcome:"done", decision:"completed", request:$request}}
          + (if $eid == "" then {} else {eventId:$eid} end)')"
      CONT_TRANSITION=1 ;;
    isolate)
      cont_observe_locked "$current" ''
      cont_crash completion_observed
      # Hold first: the requeued job then fails admission with "locked" (no silent retry).
      sched_queue hold "$job"
      (( SCHED_QRC == 0 || SCHED_QRC == 3 || SCHED_QRC == 4 )) || { sched_unlock; CONT_ERROR=queue_unavailable; return 6; }
      sched_queue release "$job" --token "$token" --outcome requeue --event-id "$id.isolate"
      case "$SCHED_QRC" in
        0) ;;
        3|5) CONT_EVIDENCE="$(sched_jq -c '. + {release:"claim_lost"}' <<<"$CONT_EVIDENCE")" ;;
        *) sched_unlock; CONT_ERROR=queue_unavailable; return 6 ;;
      esac
      cont_crash queue_released
      sched_append "$(sched_jq -cn --arg id "$id" --argjson fence "$fence" --arg reason "$CONT_REASON" --argjson ev "$CONT_EVIDENCE" \
        --arg eid "$eid" --argjson request "$request" \
        '{type:"dispatch_isolated", dispatchId:$id, payload:{fence:$fence, reason:$reason, evidence:$ev, request:$request}}
          + (if $eid == "" then {} else {eventId:$eid} end)')"
      if [[ "$CONT_POLICY" == halt && "$(sched_jq -r .mode <<<"$(sched_state)")" != observe ]]; then
        sched_append '{"type":"mode_set","payload":{"mode":"observe","by":"continuation"}}'
      fi
      CONT_TRANSITION=1 ;;
  esac
  current="$(sched_dispatch "$(sched_state)" "$id")"
  sched_unlock
  CONT_RESULT="$(sched_jq -c --arg dec "$CONT_DECISION" --arg reason "$CONT_REASON" --argjson ev "$CONT_EVIDENCE" \
    --argjson t "$([[ "$CONT_TRANSITION" == 1 ]] && echo true || echo false)" \
    'del(.claimToken) + {decision:$dec, reason:$reason, evidence:$ev, transition:$t, idempotent:false}' <<<"$current")"
}

cont_fail() {
  case "$1" in
    3) sched_die not_found 3 ;;
    5) sched_conflict "$CONT_CONFLICT" ;;
    *) sched_die "$CONT_ERROR" 6 ;;
  esac
}

cont_cmd_evaluate() {
  local id="$1" record st
  (( $# == 1 )) || cont_usage
  sched_valid_dispatch "$id" || sched_bad dispatchId
  sched_read_state
  sched_require_dispatch "$SCHED_STATE_JSON" "$id"
  record="$SCHED_RECORD"
  st="$(sched_jq -r .state <<<"$record")"
  case "$st" in
    finished|isolated|abandoned)
      sched_jq -c --argjson s "$(cont_stored "$record")" \
        '{dispatchId, state, decision:$s.decision, reason:$s.reason, evidence:(.isolation // {})}' <<<"$record"
      return 0 ;;
  esac
  sched_registry
  cont_gather "$record" || sched_die "$CONT_ERROR" 6
  sched_jq -cn --argjson d "$record" --arg dec "$CONT_DECISION" --arg reason "$CONT_REASON" --argjson ev "$CONT_EVIDENCE" \
    '{dispatchId:$d.dispatchId, state:$d.state, decision:$dec, reason:$reason, evidence:$ev}'
}

cont_cmd_complete() {
  local id="$1" fence='' eid='' request existing record st rc=0
  sched_valid_dispatch "$id" || sched_bad dispatchId
  shift
  while (( $# )); do
    (( $# >= 2 )) || cont_usage
    case "$1" in
      --fence) sched_valid_fence "$2" || sched_bad fence; fence="$2" ;;
      --event-id) sched_valid_event_id "$2" || sched_bad event-id; eid="$2" ;;
      *) cont_usage ;;
    esac
    shift 2
  done
  [[ -n "$fence" ]] || cont_usage
  request="$(sched_jq -cnS --arg id "$id" --argjson fence "$fence" '{cmd:"complete", dispatchId:$id, fence:$fence}')"
  sched_lock
  if existing="$(sched_idempotent "$eid")"; then sched_replay "$existing" "$request"; fi
  sched_require_dispatch "$(sched_state)" "$id"
  sched_unlock
  record="$SCHED_RECORD"
  st="$(sched_jq -r .state <<<"$record")"
  # Evidence only for an active dispatch with this fence; everything else is decided
  # by cont_apply under the lock without reading evidence.
  if [[ "$st" == started || "$st" == acked ]] && [[ "$(sched_jq -r .fence <<<"$record")" == "$fence" ]]; then
    sched_registry
    cont_gather "$record" || sched_die "$CONT_ERROR" 6
  fi
  cont_apply "$id" "$fence" "$request" "$eid" || rc=$?
  (( rc == 0 )) || cont_fail "$rc"
  if [[ "$CONT_TRANSITION" == 1 ]]; then
    sched_pass continuation
    sched_jq -c --argjson p "$SCHED_PASS_RESULT" '. + {pass:$p}' <<<"$CONT_RESULT"
  else
    printf '%s\n' "$CONT_RESULT"
  fi
}

cont_cmd_reconcile() {
  local eid='' request existing record id fence rc completed=0 isolated=0 pending=0 dispatched=0 failed=0 result state
  local -a records=()
  while (( $# )); do
    (( $# >= 2 )) || cont_usage
    case "$1" in
      --event-id) sched_valid_event_id "$2" || sched_bad event-id; eid="$2" ;;
      *) cont_usage ;;
    esac
    shift 2
  done
  request="$(sched_jq -cnS '{cmd:"reconcile"}')"
  sched_lock
  if existing="$(sched_idempotent "$eid")"; then sched_replay "$existing" "$request"; fi
  sched_unlock
  sched_recover_pass
  sched_read_state
  sched_registry
  mapfile -t records < <(sched_jq -c '[.dispatches[] | select(.state == "started" or .state == "acked")] | sort_by(.fence) | .[]' \
    <<<"$SCHED_STATE_JSON")
  for record in "${records[@]}"; do
    [[ -n "$record" ]] || continue
    id="$(sched_jq -r .dispatchId <<<"$record")" fence="$(sched_jq -r .fence <<<"$record")"
    cont_gather "$record" || { failed=$((failed + 1)); continue; }
    rc=0
    cont_apply "$id" "$fence" "$(sched_jq -cnS --arg id "$id" --argjson f "$fence" '{cmd:"complete", dispatchId:$id, fence:$f}')" '' || rc=$?
    case "$rc" in
      0)
        if [[ "$CONT_TRANSITION" == 1 && "$CONT_DECISION" == completed ]]; then completed=$((completed + 1))
        elif [[ "$CONT_TRANSITION" == 1 ]]; then isolated=$((isolated + 1))
        elif [[ "$(sched_jq -r '.decision // ""' <<<"$CONT_RESULT")" == pending ]]; then pending=$((pending + 1)); fi ;;
      6) failed=$((failed + 1)) ;;
      *) ;;
    esac
  done
  if (( completed + isolated > 0 )); then
    sched_pass continuation
    dispatched="$(sched_jq -r '.dispatched | length' <<<"$SCHED_PASS_RESULT")"
  fi
  result="$(sched_jq -cn --argjson c "$completed" --argjson i "$isolated" --argjson p "$pending" --argjson d "$dispatched" \
    '{completed:$c, isolated:$i, pending:$p, dispatched:$d}')"
  if (( failed > 0 )); then
    sched_jq -c --argjson f "$failed" '{error:"evidence_unavailable", unavailable:$f} + . + {idempotent:false}' <<<"$result"
    exit 6
  fi
  if [[ -n "$eid" ]]; then
    # The event id is recorded on a queue_cursor event that keeps the cursor and stores
    # the result, so a replay prints it (sched_replay).
    sched_lock
    if existing="$(sched_idempotent "$eid")"; then sched_replay "$existing" "$request"; fi
    state="$(sched_state)"
    sched_append "$(sched_jq -cn --argjson q "$(sched_jq -r .queueCursor <<<"$state")" --arg eid "$eid" \
      --argjson request "$request" --argjson result "$result" \
      '{type:"queue_cursor", eventId:$eid, payload:{queueSeq:$q, source:"continuation", request:$request, result:$result}}')"
    sched_unlock
  fi
  sched_jq -c '. + {idempotent:false}' <<<"$result"
}

cont_main() {
  local cmd="${1:-}"
  command -v jq >/dev/null 2>&1 || cont_usage
  [[ -n "$cmd" ]] || cont_usage
  shift
  # shellcheck source=attempt-fence.sh
  . "$SCHED_FENCE_SCRIPT"
  fence_lock_seconds_valid || sched_bad CLAUDE_ISSUE_FENCE_LOCK_SECONDS
  sched_hash_tool || sched_die write_failed 6
  sched_config
  cont_config
  sched_paths || cont_usage
  mkdir -p "$SCHED_DIR" || sched_die write_failed 6
  trap fence_lock_release EXIT
  case "$cmd" in
    evaluate) (( $# >= 1 )) || cont_usage; cont_cmd_evaluate "$@" ;;
    complete) (( $# >= 1 )) || cont_usage; cont_cmd_complete "$@" ;;
    reconcile) cont_cmd_reconcile "$@" ;;
    *) cont_usage ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  cont_main "$@"
fi
