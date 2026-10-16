#!/usr/bin/env bash
# Audit summary of one issue-workflow run. The orchestrator records the
# decisions of a run (mode, plan approval, verification, commit/PR, gate,
# merge, close and the stop reason) so an AUTO or APPROVE run can be audited
# afterwards without reading logs.
#
#   workflow-summary.sh start    <issue> <APPROVE|AUTO>   fresh summary (all null, running)
#   workflow-summary.sh ensure   <issue> <APPROVE|AUTO>   create when absent, else set only mode
#   workflow-summary.sh set      <issue> <key>=<value>... validated values in one write
#   workflow-summary.sh stop     <issue> <reason>         status stopped with a reason
#   workflow-summary.sh complete <issue>                  status completed
#   workflow-summary.sh show     <issue>                  print the summary
#   workflow-summary.sh timing   <issue> <start|finish|skip> <phase> [<attempt>] [at=<YYYY-MM-DDTHH:MM:SSZ>]
#                                                         record the timing of one phase
#
# File: .claude/worktrees/workflow/issue-<n>/workflow-summary.json ("schema": 1),
# pretty-printed with a fixed key order, written atomically (temp file in the
# same directory + mv). Timestamps exist only inside the optional "timings"
# key; outside it the same transitions always produce the same bytes, and
# repeated timing transitions are no-ops. Free text is never accepted; every
# value is an enum, a pattern, an int or a bool, so no secret, log, diff or
# message can reach the file. Every command prints one compact JSON line.
#
# Timings: absent until the first timing call, then appended after
# closeResult as {"schema":1,"abortedPhase":null|<phase>,<phase>:{...},...}
# with the phases preflight selection planning packagePlanning implementation
# integration acceptanceVerification fix ciWait merge close total (total is
# managed by the script). Each phase is {"state","startedAt","finishedAt",
# "durationMs"}; state is not_run|skipped|running|finished|aborted, the times
# are ISO UTC or null and durationMs is an int >= 0 only when finished or
# aborted (not_run and skipped keep null, unlike a 0 ms run).
# acceptanceVerification and fix also list "attempts" (attempt, state,
# startedAt, finishedAt, durationMs); their own durationMs is the sum of the
# closed attempts. <attempt> (1..99) is required for these two phases with
# start|finish and forbidden otherwise. at= defaults to now.
# Transitions: start not_run->running (also starts total), finish
# running->finished, skip not_run->skipped; a repeat is a no-op, anything
# else is {"error":"invalid_transition"} (exit 3, nothing written).
# With timings, stop aborts every running phase (abortedPhase = the first)
# and total, and complete finishes total.
#
# Settable keys (set): planApproval manual|auto-approved;
#   route SINGLE_FAST_PATH|WORK_PACKAGE_PLANNER;
#   worktree main|auto; replans int 0..9; mergeRepairs int 0..9;
#   routeReasons <code>[,<code>]... (stored as a JSON array in the given
#   order; no empty item, no duplicate) with the codes FILES_WITHIN_LIMIT
#   COMPONENTS_WITHIN_LIMIT NO_RISK_PATH STEP_GROUPS_WITHIN_LIMIT
#   FILES_OVER_LIMIT MULTI_COMPONENT RISK_PATH_CI RISK_PATH_MIGRATION
#   RISK_PATH_SECURITY RISK_PATH_DEPENDENCY SHARED_CONTRACT_CHANGE
#   RISK_PATH_WORKFLOW INDEPENDENT_STEPS UNKNOWN_SIGNAL;
#   inventory reused|built|unavailable;
#   verification PASS|READY_FOR_CI|FAIL|BLOCKED;
#   evidenceReused non-negative int; evidenceReverified non-negative int;
#   commit 40-hex SHA;
#   commitCreated true|false; pr positive int;
#   prUrl https://github.com/<owner>/<repo>/pull/<n>; gateResult PASS|FAIL;
#   fullGate CI_PENDING|PASS|FAIL; fullGateHead 40-hex SHA;
#   fullGateSource ci|local;
#   mergeStrategy merge|squash|rebase; mergedAt YYYY-MM-DDTHH:MM:SSZ;
#   closeResult CLOSED|SKIPPED|BLOCKED|MISSING|MALFORMED.
# Stop reasons (stop): awaiting_manual_pr awaiting_manual_merge plan_rejected
#   plan_blocked planner_budget_exhausted replan_budget_exhausted
#   work_packages_blocked implementation_blocked merger_blocked
#   merge_repair_exhausted dev_server_failed verification_blocked
#   verifier_no_verdict acceptance_unfulfillable fix_blocked fix_limit_reached
#   runtime_failure user_cancelled prepare_failed gate_failed ci_wait_failed
#   merge_failed merge_unconfirmed close_skipped close_blocked close_no_verdict
#   full_gate_missing ci_unavailable.
#
# Full gate: verification PASS means the local full gate passed;
# READY_FOR_CI means only the acceptance phase passed and the full gate is the
# named PR-CI check. fullGate=PASS is accepted only together with
# fullGateHead=<sha> in the same set (the PR head the CI check passed on).
# HEAD drift: a set carrying commit different from the stored fullGateHead and
# no fullGate resets fullGate PASS to CI_PENDING, fullGateHead to null, and
# fullGateSource to null, so
# an old CI result is never reused for another head.
#
# Exit codes:
#   0   success, the summary on stdout
#   3   {"error":"invalid_value"} (nothing written) or {"error":"no_summary"}
#       or {"error":"invalid_summary"} (the existing file is not schema 1)
#       or {"error":"invalid_transition"} (timing; nothing written)
#   7   complete: {"error":"not_complete"} — neither verification PASS nor
#       verification READY_FOR_CI with fullGate PASS and fullGateHead equal to
#       commit, closeResult is not CLOSED or a timed phase is still running;
#       nothing written
#   64  usage error, not inside a git repository, jq missing
set -euo pipefail

usage() {
  echo "usage: workflow-summary.sh start|ensure <issue> <APPROVE|AUTO> | set <issue> <key>=<value>... | stop <issue> <reason> | complete|show <issue> | timing <issue> <start|finish|skip> <phase> [<attempt>] [at=<YYYY-MM-DDTHH:MM:SSZ>]" >&2
  exit 64
}

command -v jq >/dev/null 2>&1 || { echo "workflow-summary.sh: jq is required" >&2; exit 64; }

command_name="${1:-}"
issue="${2:-}"
[[ "$issue" =~ ^[1-9][0-9]{0,8}$ ]] || usage
case "$command_name" in
  start|ensure|stop) [[ $# -eq 3 ]] || usage ;;
  set) [[ $# -ge 3 ]] || usage ;;
  complete|show) [[ $# -eq 2 ]] || usage ;;
  timing) [[ $# -ge 4 && $# -le 6 ]] || usage ;;
  *) usage ;;
esac

root="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "workflow-summary.sh: not inside a git repository" >&2; exit 64; }
cd "$root"
workflow_dir=".claude/worktrees/workflow/issue-$issue"
summary="$workflow_dir/workflow-summary.json"

stop_reasons=" awaiting_manual_pr awaiting_manual_merge plan_rejected plan_blocked planner_budget_exhausted replan_budget_exhausted work_packages_blocked implementation_blocked merger_blocked merge_repair_exhausted dev_server_failed verification_blocked verifier_no_verdict acceptance_unfulfillable fix_blocked fix_limit_reached runtime_failure user_cancelled prepare_failed gate_failed ci_wait_failed merge_failed merge_unconfirmed close_skipped close_blocked close_no_verdict full_gate_missing ci_unavailable "

route_reasons=" FILES_WITHIN_LIMIT COMPONENTS_WITHIN_LIMIT NO_RISK_PATH STEP_GROUPS_WITHIN_LIMIT FILES_OVER_LIMIT MULTI_COMPONENT RISK_PATH_CI RISK_PATH_MIGRATION RISK_PATH_SECURITY RISK_PATH_DEPENDENCY SHARED_CONTRACT_CHANGE RISK_PATH_WORKFLOW INDEPENDENT_STEPS UNKNOWN_SIGNAL "

# jq helpers for the optional timings block.
defs='
def phases: ["preflight","selection","planning","packagePlanning","implementation","integration","acceptanceVerification","fix","ciWait","merge","close","total"];
def multi($p): $p == "acceptanceVerification" or $p == "fix";
def dur($a; $b): if $a != null and $b != null then ([0, ((($b | fromdateiso8601) - ($a | fromdateiso8601)) * 1000)] | max | floor) else null end;
def pblank: {state:"not_run",startedAt:null,finishedAt:null,durationMs:null};
def tblank: reduce phases[] as $p ({schema:1,abortedPhase:null}; .[$p] = (pblank + (if multi($p) then {attempts:[]} else {} end)));
def pord: {state,startedAt,finishedAt,durationMs};
def tord: . as $t | reduce phases[] as $p ({schema:1,abortedPhase:$t.abortedPhase};
  .[$p] = ($t[$p] | if has("attempts") then pord + {attempts:[.attempts[] | {attempt} + pord]} else pord end));
def close($s; $t): .state = $s | .finishedAt = $t | .durationMs = dur(.startedAt; $t);
def aderive: if (.attempts | length) == 0 then . else
  .startedAt = .attempts[0].startedAt
  | if any(.attempts[]; .state == "running") then .state = "running" | .finishedAt = null | .durationMs = null
    else (.attempts | map(select(.state != "running"))) as $closed
      | .state = .attempts[-1].state | .finishedAt = $closed[-1].finishedAt
      | .durationMs = ($closed | map(.durationMs) | add) end end;
def bad: error("invalid_transition");
def tstart($p; $n; $t):
  .[$p] |= (if $n == null then
      if .state == "running" then . elif .state == "not_run" then .state = "running" | .startedAt = $t else bad end
    elif .state == "skipped" then bad
    elif $n <= (.attempts | length) then (if .attempts[$n - 1].state == "running" then . else bad end)
    elif $n == (.attempts | length) + 1 and all(.attempts[]; .state != "running") then
      .attempts += [{attempt:$n,state:"running",startedAt:$t,finishedAt:null,durationMs:null}] | aderive
    else bad end)
  | .total |= (.startedAt = ([.startedAt, $t] | map(select(. != null)) | min)
    | if .state == "running" then . else .state = "running" | .finishedAt = null | .durationMs = null end);
def tfinish($p; $n; $t):
  def one: if .state == "finished" then . elif .state == "running" then close("finished"; $t) else bad end;
  .[$p] |= (if $n == null then one
    elif $n <= (.attempts | length) then .attempts[$n - 1] |= one | aderive
    else bad end);
def tskip($p): .[$p] |= (if .state == "skipped" then . elif .state == "not_run" then .state = "skipped" else bad end);
def running_phases: . as $t | [phases[] | select(. != "total" and $t[.].state == "running")];
def tstop($t): running_phases as $run
  | reduce $run[] as $p (.; .[$p] |= (if has("attempts")
      then .attempts |= map(if .state == "running" then close("aborted"; $t) else . end) | aderive
      else close("aborted"; $t) end))
  | (if ($run | length) > 0 then .abortedPhase = $run[0] else . end)
  | .total |= (if .state == "running" then close("aborted"; $t) else . end);
def tcomplete($t): .abortedPhase = null
  | .total |= (if .state == "finished" then . else .startedAt = (.startedAt // $t) | close("finished"; $t) end);
def nowiso: now | floor | todate;
'

# The schema in its fixed key order; missing keys become null. timings is
# appended after closeResult only when present.
order='. as $s | {schema:1,issue,mode,status,stopReason,planApproval,route,worktree,replans,mergeRepairs,routeReasons,inventory,verification,evidenceReused,evidenceReverified,commit,commitCreated,pr,prUrl,gateResult,fullGate,fullGateHead,fullGateSource,mergeStrategy,mergedAt,closeResult} + (if $s.timings then {timings: ($s.timings | tord)} else {} end)'

error() { printf '{"error":"%s"}\n' "$2"; exit "$1"; }

# value_json <key> <value>: the JSON literal of a valid value, else return 3.
value_json() {
  local key="$1" value="$2"
  case "$key" in
    planApproval) [[ "$value" == manual || "$value" == auto-approved ]] ;;
    route) [[ "$value" =~ ^(SINGLE_FAST_PATH|WORK_PACKAGE_PLANNER)$ ]] ;;
    worktree) [[ "$value" =~ ^(main|auto)$ ]] ;;
    replans|mergeRepairs) [[ "$value" =~ ^[0-9]$ ]] && { printf '%s' "$value"; return 0; } ;;
    routeReasons)
      # Comma-separated reason codes: no empty item, no duplicate, order kept.
      [[ "$value" =~ ^[A-Z_]+(,[A-Z_]+)*$ ]] || return 3
      local code seen=" " list=""
      local -a codes
      IFS=, read -r -a codes <<<"$value"
      for code in "${codes[@]}"; do
        [[ "$route_reasons" == *" $code "* && "$seen" != *" $code "* ]] || return 3
        seen+="$code "
        list+="${list:+,}\"$code\""
      done
      printf '[%s]' "$list"
      return 0
      ;;
    inventory) [[ "$value" =~ ^(reused|built|unavailable)$ ]] ;;
    verification) [[ "$value" =~ ^(PASS|READY_FOR_CI|FAIL|BLOCKED)$ ]] ;;
    evidenceReused|evidenceReverified) [[ "$value" =~ ^[0-9]+$ ]] && { printf '%s' "$value"; return 0; } ;;
    commit) [[ "$value" =~ ^[0-9a-f]{40}$ ]] ;;
    commitCreated) [[ "$value" == true || "$value" == false ]] && { printf '%s' "$value"; return 0; } ;;
    pr) [[ "$value" =~ ^[1-9][0-9]{0,8}$ ]] && { printf '%s' "$value"; return 0; } ;;
    prUrl) [[ "$value" =~ ^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[1-9][0-9]{0,8}$ ]] ;;
    gateResult) [[ "$value" =~ ^(PASS|FAIL)$ ]] ;;
    fullGate) [[ "$value" =~ ^(CI_PENDING|PASS|FAIL)$ ]] ;;
    fullGateHead) [[ "$value" =~ ^[0-9a-f]{40}$ ]] ;;
    fullGateSource) [[ "$value" =~ ^(ci|local)$ ]] ;;
    mergeStrategy) [[ "$value" =~ ^(merge|squash|rebase)$ ]] ;;
    mergedAt) [[ "$value" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ;;
    closeResult) [[ "$value" =~ ^(CLOSED|SKIPPED|BLOCKED|MISSING|MALFORMED)$ ]] ;;
    *) false ;;
  esac || return 3
  printf '"%s"' "$value"
}

# write <jq filter> [jq args...]: applies the filter to the current summary
# (or null) and replaces the file atomically with the ordered result.
write() {
  local filter="$1" tmp current="null"
  shift
  mkdir -p "$workflow_dir"
  [[ -f "$summary" ]] && current="$(cat "$summary")"
  tmp="$(mktemp "$workflow_dir/.workflow-summary.json.XXXXXX")"
  if ! jq "$@" "$defs $filter | $order" <<<"$current" | tr -d '\r' >"$tmp"; then
    rm -f "$tmp"
    echo "workflow-summary.sh: could not write $summary" >&2
    exit 64
  fi
  mv -f "$tmp" "$summary"
  show
}

show() { jq -c . "$summary" | tr -d '\r'; }

require_summary() {
  [[ -f "$summary" ]] || error 3 no_summary
  jq -e --argjson issue "$issue" '.schema == 1 and .issue == $issue' "$summary" >/dev/null 2>&1 || error 3 invalid_summary
}

fresh='{issue:$issue,mode:$mode,status:"running"}'

case "$command_name" in
  start|ensure)
    mode="$3"
    [[ "$mode" == APPROVE || "$mode" == AUTO ]] || error 3 invalid_value
    if [[ "$command_name" == start || ! -f "$summary" ]]; then
      write "$fresh" --argjson issue "$issue" --arg mode "$mode"
    else
      require_summary
      write '.mode = $mode' --arg mode "$mode"
    fi
    ;;
  set)
    shift 2
    # Validate every pair before anything is written.
    patch="{"
    for pair in "$@"; do
      [[ "$pair" == *=* ]] || error 3 invalid_value
      key="${pair%%=*}"
      literal="$(value_json "$key" "${pair#*=}" 2>/dev/null)" || error 3 invalid_value
      [[ "$patch" == "{" ]] || patch+=","
      patch+="\"$key\":$literal"
    done
    patch+="}"
    # fullGate=PASS is bound to the head it passed on, in the same call.
    jq -e 'if .fullGate == "PASS" then has("fullGateHead") else true end' <<<"$patch" >/dev/null || error 3 invalid_value
    require_summary
    # HEAD drift: a new commit without a fresh fullGate invalidates the old one.
    write '. as $old | . + $patch
      | if ($patch | has("commit")) and ($patch | has("fullGate") | not) and $patch.commit != $old.fullGateHead
        then (if .fullGate == "PASS" then .fullGate = "CI_PENDING" else . end) | .fullGateHead = null | .fullGateSource = null
        else . end' --argjson patch "$patch"
    ;;
  stop)
    reason="$3"
    [[ "$reason" =~ ^[a-z_]+$ && "$stop_reasons" == *" $reason "* ]] || error 3 invalid_value
    require_summary
    write '.status = "stopped" | .stopReason = $reason | if .timings then .timings |= tstop(nowiso) else . end' --arg reason "$reason"
    ;;
  complete)
    require_summary
    jq -e '(.verification == "PASS" or (.verification == "READY_FOR_CI" and .fullGate == "PASS" and .fullGateHead != null and .fullGateHead == .commit)) and .closeResult == "CLOSED"' "$summary" >/dev/null || error 7 not_complete
    jq -e "$defs"' .timings == null or (.timings | running_phases | length) == 0' "$summary" >/dev/null || error 7 not_complete
    write '.status = "completed" | .stopReason = null | if .timings then .timings |= tcomplete(nowiso) else . end'
    ;;
  timing)
    action="$3" phase="$4" attempt="" at=""
    shift 4
    for arg in "$@"; do
      if [[ "$arg" == at=* && -z "$at" ]]; then
        at="${arg#at=}"
        [[ "$at" =~ ^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]Z$ ]] || error 3 invalid_value
      elif [[ "$arg" =~ ^[1-9][0-9]?$ && -z "$attempt" && -z "$at" ]]; then
        attempt="$arg"
      else
        error 3 invalid_value
      fi
    done
    [[ "$action" =~ ^(start|finish|skip)$ ]] || error 3 invalid_value
    [[ "$phase" =~ ^(preflight|selection|planning|packagePlanning|implementation|integration|acceptanceVerification|fix|ciWait|merge|close)$ ]] || error 3 invalid_value
    if [[ "$action" != skip && ( "$phase" == acceptanceVerification || "$phase" == fix ) ]]; then
      [[ -n "$attempt" ]] || error 3 invalid_value
    else
      [[ -z "$attempt" ]] || error 3 invalid_value
    fi
    require_summary
    case "$action" in
      start) transition='tstart($p; $n; $t)' ;;
      finish) transition='tfinish($p; $n; $t)' ;;
      skip) transition='tskip($p)' ;;
    esac
    filter='(if $at == "" then nowiso else $at end) as $t | ($attempt | if . == "" then null else tonumber end) as $n | .timings = ((.timings // tblank) | '"$transition"')'
    jq "$defs $filter" --arg p "$phase" --arg attempt "$attempt" --arg at "$at" "$summary" >/dev/null 2>&1 || error 3 invalid_transition
    write "$filter" --arg p "$phase" --arg attempt "$attempt" --arg at "$at"
    ;;
  show)
    require_summary
    show
    ;;
esac
