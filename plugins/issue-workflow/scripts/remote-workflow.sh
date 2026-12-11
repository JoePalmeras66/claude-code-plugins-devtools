#!/usr/bin/env bash
# Host-side workflow operations. Sourcing this file defines rw_* functions only.
RW_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$RW_SCRIPT_DIR/herdr-access.sh"

rw_error() { jq -cn --arg code "$1" '{error:$code}' >&2; return "$2"; }
rw_issue() { [[ "$1" =~ ^[1-9][0-9]{0,8}$ ]]; }
rw_pane() { [[ "$1" =~ ^[A-Za-z0-9._@:-]{1,128}$ ]]; }
rw_jq() { jq -c "$@" | tr -d '\r'; }
rw_repo() {
  local candidate="${CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO:-}" top
  if [[ -z "$candidate" && -f "$ACCESS_DIR/workflow-repo" ]]; then
    IFS= read -r candidate <"$ACCESS_DIR/workflow-repo"
  fi
  [[ "$candidate" == /* && -d "$candidate" ]] || { rw_error workflow_unconfigured 29; return 29; }
  top="$(git -C "$candidate" rev-parse --show-toplevel 2>/dev/null)" || { rw_error workflow_unconfigured 29; return 29; }
  [[ "$(cd "$candidate" && pwd -P)" == "$(cd "$top" && pwd -P)" ]] || { rw_error workflow_unconfigured 29; return 29; }
  RW_REPO="$top"
}
rw_data() {
  RW_LEDGER='null' RW_SUMMARY='null'
  RW_FLOW="$RW_REPO/.claude/worktrees/workflow/issue-$1"
  RW_LEDGER="$(cd "$RW_REPO" && bash "$RW_SCRIPT_DIR/execution-ledger.sh" show "$1" 2>/dev/null)" || RW_LEDGER='null'
  RW_SUMMARY="$(cd "$RW_REPO" && bash "$RW_SCRIPT_DIR/workflow-summary.sh" show "$1" 2>/dev/null)" || RW_SUMMARY='null'
  [[ "$RW_LEDGER" == \{* ]] || RW_LEDGER='null'
  [[ "$RW_SUMMARY" == \{* ]] || RW_SUMMARY='null'
  RW_PACKAGES='[]'
  if [[ -f "$RW_FLOW/packages.ini" ]]; then
    RW_PACKAGES="$(sed -nE 's/^\[([a-z][a-z0-9-]*)\]$/\1/p' "$RW_FLOW/packages.ini" | jq -Rsc 'split("\n") | map(select(length > 0))')"
  fi
  RW_LOGS='[]'
  if [[ -d "$RW_FLOW/logs" ]]; then
    local file relative
    while IFS= read -r file; do
      relative="${file#"$RW_FLOW"/}"
      [[ "$relative" =~ ^logs/[A-Za-z0-9._/-]+\.log$ && "$relative" != *..* ]] || continue
      RW_LOGS="$(jq -c --arg ref "$relative" '. + [$ref]' <<<"$RW_LOGS")"
    done < <(find "$RW_FLOW/logs" -type f -name '*.log' -print 2>/dev/null)
  fi
  RW_EVIDENCE='[]'
  if [[ "$RW_LEDGER" != null ]]; then
    RW_EVIDENCE="$(cd "$RW_REPO" && bash "$RW_SCRIPT_DIR/execution-ledger.sh" log "$1" 2>/dev/null | jq -sc '[.[].evidenceRefs[]?] | unique')" || RW_EVIDENCE='[]'
  fi
}
rw_agents() {
  local file row ctx
  RW_AGENTS='[]'
  [[ -d "$RW_FLOW/herdr" ]] || return 0
  for file in "$RW_FLOW"/herdr/*.json; do
    [[ -f "$file" && "$file" != *.result.json ]] || continue
    ctx="${file##*/}"; ctx="${ctx%.json}"
    [[ "$ctx" =~ ^[a-z][a-z0-9-]{0,63}$ ]] || continue
    row="$(jq -c --arg ctx "$ctx" '{ctx:$ctx,role:(.role // null),runtime:(if (.agentKind // .profile.agentKind // .profile.kind // "other") == "claude" then "claude" elif (.agentKind // .profile.agentKind // .profile.kind // "other") == "codex" then "codex" else "other" end),profile:(.profile // null),paneId:(.paneId // .pane_id // null),outcome:(.outcome // null)}' "$file" 2>/dev/null)" || continue
    if [[ -f "$RW_FLOW/herdr/$ctx.result.json" ]]; then
      row="$(jq -c --argjson result "$(cat "$RW_FLOW/herdr/$ctx.result.json")" '.outcome = ($result.outcome // $result.status // .outcome)' <<<"$row" 2>/dev/null)" || continue
    fi
    RW_AGENTS="$(jq -c --argjson row "$row" '. + [$row]' <<<"$RW_AGENTS")"
  done
}
rw_agent_list() {
  RW_HERDR_AGENTS="$(bash "$RW_SCRIPT_DIR/herdr-remote.sh" exec --target local -- agent list 2>/dev/null)" || RW_HERDR_AGENTS='{}'
  RW_HERDR_AGENTS="$(jq -c 'if type == "object" then .result.agents // .agents // [] else [] end' <<<"$RW_HERDR_AGENTS" 2>/dev/null)" || RW_HERDR_AGENTS='[]'
}
rw_pane_status() {
  local pane="$1"
  [[ -n "$pane" ]] || { RW_AGENT_STATUS=unknown; return; }
  RW_AGENT_STATUS="$(jq -r --arg pane "$pane" '[.[] | select((.pane_id // .paneId // "") == $pane) | (.agent_status // .agentStatus // "unknown")][0] // "unknown"' <<<"$RW_HERDR_AGENTS" 2>/dev/null)" || RW_AGENT_STATUS=unknown
}
rw_status() {
  local issue="$1" starts pane
  rw_issue "$issue" || { rw_error invalid_argument 12; return 12; }
  rw_repo || return $?
  rw_data "$issue"; rw_agents; rw_agent_list
  starts="$(access_read workflow-starts)"
  pane="$(jq -r --arg issue "$issue" '.[$issue].paneId // empty' <<<"$starts" 2>/dev/null)"
  [[ -n "$pane" ]] || pane="$(jq -r '[.[] | select(.role == "orchestrator") | .paneId][0] // empty' <<<"$RW_AGENTS")"
  rw_pane_status "$pane"
  jq -cn --argjson issue "$issue" --argjson ledger "$RW_LEDGER" --argjson summary "$RW_SUMMARY" \
    --argjson agents "$RW_AGENTS" --argjson packages "$RW_PACKAGES" --argjson logs "$RW_LOGS" --argjson evidence "$RW_EVIDENCE" --argjson start "$(jq -c --arg issue "$issue" '.[$issue] // null' <<<"$starts")" \
    --arg pane "$pane" --arg agentStatus "$RW_AGENT_STATUS" '
    ($ledger.state // null) as $ls | ($summary.status // null) as $ss |
    (if $ss == "completed" then "passed"
     elif $ss == "stopped" and ($summary.failureClass // "") == "USER_DECISION" then "cancelled"
     elif $ss == "stopped" then "failed"
     elif $agentStatus == "blocked" then "awaiting_input"
     elif $ls != null and ($ls == "stopped" or $ls == "recovering" or (($agentStatus == "idle" or $agentStatus == "done") and $ls == "running")) then "paused"
     elif $ss == "running" and $agentStatus == "working" then "running"
     elif $ls != null or $ss == "running" or $start != null then "queued" else "none" end) as $status |
    {contract:"issue-workflow-status",version:1,issue:$issue,runId:($ledger.runId // null),mode:($summary.mode // $start.mode // (if $ls != null then "AUTO" else null end)),status:$status,
     phase:($ledger.phase // null),role:($ledger.role // null),ctx:($ledger.ctx // null),ledgerSeq:($ledger.seq // null),pr:($ledger.pr // $summary.pr // null),verification:($summary.verification // null),
     verifyFix:{verifyAttempts:(($summary.timings.acceptanceVerification.attempts // [])|length),fixAttempts:(($summary.timings.fix.attempts // [])|length),lastVerdict:($summary.verification // null)},
     failureClass:($summary.failureClass // null),stopReason:($summary.stopReason // null),finalOutcome:($summary.finalOutcome // $ledger.finalOutcome // null),
     orchestrator:{paneId:(if $pane == "" then null else $pane end),agentStatus:$agentStatus},
     packages:(($ledger.completedPackages // []) as $done | $packages | map(. as $id | {id:$id,state:(if $done | index($id) then "complete" else "pending" end)})),
     agents:$agents,evidence:$evidence,logs:$logs}' | tr -d '\r'
}
rw_issues() {
  rw_repo || return $?
  local raw
  raw="$(cd "$RW_REPO" && "${CLAUDE_ISSUE_GH_BIN:-gh}" issue list --state open --json number,title --limit 100 2>/dev/null)" || { rw_error herdr_error 18; return 18; }
  printf '%s' "$raw" | tr -d '\000-\010\013\014\016-\037\177' | access_redact | jq -c '{issues:[.[] | {number,title}]}' 2>/dev/null || { rw_error herdr_error 18; return 18; }
}
rw_log() {
  local issue="$1" ref="$2" lines="${3:-200}" path root count text
  rw_issue "$issue" && [[ "$lines" =~ ^[1-9][0-9]*$ ]] && (( lines <= 2000 )) || { rw_error invalid_argument 12; return 12; }
  [[ "$ref" != /* && "$ref" != *..* && "$ref" != *\\* ]] || { rw_error invalid_argument 12; return 12; }
  [[ "$ref" == plan.md || "$ref" == workflow-summary.json || "$ref" =~ ^plan/[A-Za-z0-9._-]+\.md$ || "$ref" =~ ^verification-[1-9][0-9]*\.md$ || "$ref" =~ ^logs/[A-Za-z0-9._/-]+\.log$ ]] || { rw_error invalid_argument 12; return 12; }
  rw_repo || return $?
  root="$RW_REPO/.claude/worktrees/workflow/issue-$issue"
  path="$root/$ref"
  [[ -f "$path" ]] || { rw_error not_found 17; return 17; }
  [[ "$(realpath "$path" 2>/dev/null)" == "$(realpath "$root" 2>/dev/null)"/* ]] || { rw_error invalid_argument 12; return 12; }
  count="$(wc -l <"$path")"; count="${count//[[:space:]]/}"
  text="$(tail -n "$lines" "$path" | tr -d '\000-\010\013\014\016-\037\177' | access_redact)"
  jq -cn --argjson issue "$issue" --arg ref "$ref" --arg text "$text" --argjson truncated "$((count > lines))" '{issue:$issue,ref:$ref,text:$text,truncated:($truncated == 1)}'
}
rw_action_locked() {
  local action="$1" issue="$2" pane="$3" mode="$4" start state summary_status run text starts updated
  rw_data "$issue"; rw_agent_list; rw_pane_status "$pane"
  starts="$(access_read workflow-starts)"
  start="$(jq -c --arg issue "$issue" '.[$issue] // null' <<<"$starts")"
  state="$(jq -r '.state // ""' <<<"$RW_LEDGER")"
  summary_status="$(jq -r '.status // ""' <<<"$RW_SUMMARY")"
  run="$(jq -r '.runId // ""' <<<"$RW_LEDGER")"
  if [[ "$action" == start ]]; then
    if [[ "$state" == running || "$state" == recovering || "$summary_status" == running || ( "$start" != null && "$summary_status" != completed && "$summary_status" != stopped && "$state" != completed ) ]]; then
      jq -cn --arg runId "$run" '{error:"workflow_active",runId:(if $runId == "" then null else $runId end)}' >&2; return 25
    fi
    [[ "$RW_AGENT_STATUS" != working && "$RW_AGENT_STATUS" != blocked ]] || { rw_error orchestrator_busy 28; return 28; }
    updated="$(jq -c --arg issue "$issue" --arg mode "$mode" --arg pane "$pane" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '.[$issue]={mode:$mode,paneId:$pane,at:$at}' <<<"$starts")"
    access_write workflow-starts "$updated" || { rw_error invalid_state 6; return 6; }
  else
    [[ "$RW_LEDGER" != null ]] && [[ "$(jq -r '.mode // "AUTO"' <<<"$RW_SUMMARY")" == AUTO ]] || { rw_error unsupported_in_mode 27; return 27; }
    [[ "$state" != completed ]] || { rw_error workflow_not_active 26; return 26; }
    if [[ "$action" == pause ]]; then
      [[ "$state" == running || "$state" == recovering ]] || { rw_error workflow_not_active 26; return 26; }
    else
      [[ "$RW_AGENT_STATUS" != working && "$RW_AGENT_STATUS" != blocked ]] || { rw_error orchestrator_busy 28; return 28; }
    fi
  fi
  if [[ "$action" == pause ]]; then
    bash "$RW_SCRIPT_DIR/herdr-remote.sh" exec --target local -- pane send-keys "$pane" esc >/dev/null 2>&1 || { rw_error herdr_error 18; return 18; }
    jq -cn --argjson issue "$issue" --arg runId "$run" '{issue:$issue,runId:$runId,paused:true}'
  else
    text="/issue-workflow:develop-issue $issue mode=$mode"
    bash "$RW_SCRIPT_DIR/herdr-remote.sh" exec --target local -- pane send-text "$pane" "$text" >/dev/null 2>&1 || { rw_error herdr_error 18; return 18; }
    bash "$RW_SCRIPT_DIR/herdr-remote.sh" exec --target local -- pane send-keys "$pane" enter >/dev/null 2>&1 || { rw_error herdr_error 18; return 18; }
    if [[ "$action" == start ]]; then
      jq -cn --argjson issue "$issue" --arg mode "$mode" --arg pane "$pane" '{issue:$issue,mode:$mode,pane_id:$pane,accepted:true,status:"queued"}'
    else
      jq -cn --argjson issue "$issue" --arg runId "$run" '{issue:$issue,runId:$runId,resumed:true}'
    fi
  fi
}
rw_action() {
  local action="$1" issue="$2" pane="$3" mode="$4"
  rw_issue "$issue" && rw_pane "$pane" || { rw_error invalid_argument 12; return 12; }
  [[ "$action" != start || "$mode" == APPROVE || "$mode" == AUTO ]] || { rw_error invalid_argument 12; return 12; }
  rw_repo || return $?
  [[ "$action" != resume ]] || mode=AUTO
  access_locked rw_action_locked "$action" "$issue" "$pane" "$mode"
}
rw_main() {
  local cmd="${1:-}" issue pane mode='' lines=200
  shift || true
  case "$cmd" in
    issues) (( $# == 0 )) || { rw_error invalid_argument 12; return 12; }; rw_issues ;;
    status) (( $# == 1 )) || { rw_error invalid_argument 12; return 12; }; rw_status "$1" ;;
    log) (( $# == 2 || $# == 4 )) || { rw_error invalid_argument 12; return 12; }; issue="$1"; pane="$2"; shift 2
      if (( $# )); then [[ "$1" == --lines ]] || { rw_error invalid_argument 12; return 12; }; lines="$2"; fi
      rw_log "$issue" "$pane" "$lines" ;;
    start) (( $# == 5 )) && [[ "$2" == --mode && "$4" == --pane ]] || { rw_error invalid_argument 12; return 12; }
      rw_action start "$1" "$5" "$3" ;;
    pause|resume) (( $# == 3 )) && [[ "$2" == --pane ]] || { rw_error invalid_argument 12; return 12; }
      rw_action "$cmd" "$1" "$3" AUTO ;;
    *) rw_error invalid_argument 12 ;;
  esac
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  rw_main "$@"
fi
