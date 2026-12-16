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
#   workflow-summary.sh recover  <issue> <class>          count a running recovery
#   workflow-summary.sh unfulfillable <issue> AC-<k> reason=<code> evidence=<ref> detectedBy=<role> attempts=<n>
#                                                         stop for a checked acceptance criterion
#   workflow-summary.sh classify <issue> <code>           classify a taxonomy code, no summary needed
#   workflow-summary.sh complete <issue>                  status completed
#   workflow-summary.sh show     <issue>                  print the summary
#   workflow-summary.sh timing   <issue> <start|finish|skip> <phase> [<attempt>] [at=<YYYY-MM-DDTHH:MM:SSZ>]
#                                                         record the timing of one phase
#   workflow-summary.sh metric   <issue> add <counter> [<n>] | set <counter> <n>
#                                                         add or set a non-negative integer metric
#
# File: .claude/worktrees/workflow/issue-<n>/workflow-summary.json ("schema": 2),
# pretty-printed with a fixed key order, written atomically (temp file in the
# same directory + mv). Timestamps exist only inside the optional "timings"
# key; outside it the same transitions always produce the same bytes, and
# repeated timing transitions are no-ops. Free text is never accepted; every
# value is an enum, a pattern, an int or a bool, so no secret, log, diff or
# message can reach the file. Every command prints one compact JSON line.
# Schema 2 adds failureClass, finalOutcome, recoveryCount and
# acceptanceUnfulfillable after stopReason. Writes migrate schema 1, deriving
# the stop class/outcome from failure-taxonomy.json; show never writes.
#
# Execution ledger: when the issue has one, set with planApproval=auto-approved
# records the checkpoint plan_accepted, recover a transition --add-recovery, and
# stop and complete finish the ledger. These hooks run after the write and leave
# the summary bytes, the exit code and stdout alone; a hook failure is one stderr
# line. Without a ledger they cost two file tests and spawn nothing.
#
# Notifications: start, ensure, stop, unfulfillable and complete call the hook of
# notification-hook.sh last, after the write and the ledger. It is best effort under
# the same rule and does nothing without a configured outbox.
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
# Metrics: absent until the first metric call, then appended after timings
# (or closeResult) as {"schema":1,"waitRounds":0,"devServerStarts":0,
# "fullGateRuns":0,"fullGateFailures":0,"diagnosticFullGateRuns":0,"roleFullGateRuns":0,
# "focusedTestRuns":0,"usageLimitPauses":0,"usageLimitResumes":0,
# "criteriaPassed":0,"criteriaTotal":0}. add increments the first nine counters;
# set overwrites the last two. Diagnostic runs never
# increment fullGateRuns or fullGateFailures.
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
#   fullGate CI_PENDING|PASS|FAIL|NOT_REQUIRED; fullGateHead 40-hex SHA;
#   coreGate PASS|FAIL|BLOCKED; diagnosticFullGate PASS|FAIL|TIMEOUT;
#   fullGateSource ci|local|selective|core; branchTarget legacy|integration|release
#   (#286; stored after closeResult only when set). fullGate=NOT_REQUIRED with
#   fullGateSource=core is rejected for release (core_not_for_release).
#   Other fullGate=NOT_REQUIRED or fullGateSource=selective require integration
#   (in the same set or stored), else invalid_value with
#   "rule":"selective_requires_integration". Under the branch policy a
#   verify-time PASS with FULL_GATE: PASS is recorded as
#   verification=PASS branchTarget=integration;
#   mergeStrategy merge|squash|rebase; mergedAt YYYY-MM-DDTHH:MM:SSZ;
#   closeResult CLOSED|SKIPPED|BLOCKED|MISSING|MALFORMED.
# Stop reasons, recover classes, technical signals, and unfulfillable enums
# come from failure-taxonomy.json. stop requires unfulfillable for the
# acceptance_unfulfillable reason and rejects USER_DECISION in AUTO.
#
# Full gate: verification PASS means the local full gate passed;
# READY_FOR_CI means only the acceptance phase passed and the full gate is the
# named PR-CI check. fullGate=PASS is accepted only together with
# fullGateHead=<sha> in the same set (the PR head the CI check passed on),
# else invalid_value with "rule":"fullGate_requires_fullGateHead".
# HEAD drift: a set carrying commit different from the stored fullGateHead and
# no fullGate resets fullGate PASS to CI_PENDING, fullGateHead to null, and
# fullGateSource and coreGate to null, so
# an old CI result is never reused for another head.
#
# Exit codes:
#   0   success, the summary on stdout
#   3   {"error":"invalid_value"} (nothing written); set rejects with
#       {"error":"invalid_value","rule":"<rule>"} (rule one of
#       pair_requires_equals unknown_key fullGate_requires_fullGateHead
#       selective_requires_integration core_not_for_release; an unknown key is never echoed) or
#       {"error":"invalid_value","key":"<key>"} (a settable key with an
#       invalid value); or {"error":"no_summary"}
#       or {"error":"invalid_summary"} (the existing file is not schema 1/2)
#       or {"error":"invalid_transition"}, {"error":"unknown_criterion"},
#       {"error":"criterion_required"}, {"error":"user_decision_in_auto"}
#       (nothing written)
#   5   {"error":"stale_attempt","reason":"STALE_ATTEMPT",...}: the token of
#       CLAUDE_ISSUE_ATTEMPT_FENCE is not the current one (nothing written)
#   7   complete: {"error":"not_complete"} — neither verification PASS nor
#       verification READY_FOR_CI with fullGate PASS and fullGateHead equal to
#       commit, closeResult is not CLOSED or a timed phase is still running;
#       nothing written
#   64  usage error, not inside a git repository, jq/taxonomy missing or invalid
# Fence: with CLAUDE_ISSUE_ATTEMPT_FENCE set for the call, every command except
# show and classify runs attempt-fence.sh fence_guard first, with the command
# name as operation. Exit 5 above and every other refusal of the guard (3
# no_chain, 4 invalid_generations, 6 lock_timeout, 64 malformed token) write
# nothing. An unset variable changes nothing.
set -euo pipefail

usage() {
  echo "usage: workflow-summary.sh start|ensure <issue> <APPROVE|AUTO> | set <issue> <key>=<value>... | stop <issue> <reason> | recover <issue> <class> | unfulfillable <issue> AC-<k> reason=<code> evidence=<ref> detectedBy=<role> attempts=<n> | classify <issue> <code> | complete|show <issue> | timing <issue> <start|finish|skip> <phase> [<attempt>] [at=<YYYY-MM-DDTHH:MM:SSZ>] | metric <issue> add <waitRounds|devServerStarts|fullGateRuns|fullGateFailures|diagnosticFullGateRuns|roleFullGateRuns|focusedTestRuns|usageLimitPauses|usageLimitResumes> [<n>] | metric <issue> set <criteriaPassed|criteriaTotal> <n>" >&2
  exit 64
}

command -v jq >/dev/null 2>&1 || { echo "workflow-summary.sh: jq is required" >&2; exit 64; }
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
taxonomy_file="$script_dir/../failure-taxonomy.json"
taxonomy="$(jq -cse 'if length == 1 and (.[0] | type == "object" and (.classes | type == "object") and (.stopReasons | type == "object")) then .[0] else empty end' "$taxonomy_file" 2>/dev/null | tr -d '\r')" || { echo "workflow-summary.sh: failure taxonomy missing or invalid" >&2; exit 64; }
[[ -n "$taxonomy" ]] || { echo "workflow-summary.sh: failure taxonomy missing or invalid" >&2; exit 64; }

command_name="${1:-}"
issue="${2:-}"
[[ "$issue" =~ ^[1-9][0-9]{0,8}$ ]] || usage
case "$command_name" in
  start|ensure|stop|recover|classify) [[ $# -eq 3 ]] || usage ;;
  unfulfillable) [[ $# -ge 3 ]] || usage ;;
  set) [[ $# -ge 3 ]] || usage ;;
  complete|show) [[ $# -eq 2 ]] || usage ;;
  timing) [[ $# -ge 4 && $# -le 6 ]] || usage ;;
  metric) [[ $# -ge 4 && $# -le 5 ]] || usage ;;
  *) usage ;;
esac

root="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "workflow-summary.sh: not inside a git repository" >&2; exit 64; }
cd "$root"
workflow_dir=".claude/worktrees/workflow/issue-$issue"
summary="$workflow_dir/workflow-summary.json"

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
def migrate($tax):
  if .schema == 1 then
    .recoveryCount = (.recoveryCount // 0)
    | .failureClass = (if .status == "stopped" then $tax.stopReasons[.stopReason] else null end)
    | .finalOutcome = (if .status == "completed" then "completed" elif .status == "stopped" then $tax.classes[$tax.stopReasons[.stopReason]].finalOutcome else null end)
    | .acceptanceUnfulfillable = (.acceptanceUnfulfillable // null)
  else . end;
'

# The schema in its fixed key order; missing keys become null. timings is
# appended after closeResult only when present, followed by metrics if present.
order='. as $s | {schema:2,issue,mode,status,stopReason,failureClass,finalOutcome,recoveryCount,acceptanceUnfulfillable,planApproval,route,worktree,replans,mergeRepairs,routeReasons,inventory,verification,evidenceReused,evidenceReverified,commit,commitCreated,pr,prUrl,gateResult,fullGate,fullGateHead,fullGateSource,coreGate,diagnosticFullGate,mergeStrategy,mergedAt,closeResult} + (if $s.branchTarget then {branchTarget: $s.branchTarget} else {} end) + (if $s.timings then {timings: ($s.timings | tord)} else {} end) + (if $s.metrics then {metrics: ($s.metrics | {schema:1,waitRounds,devServerStarts,fullGateRuns,fullGateFailures,diagnosticFullGateRuns,roleFullGateRuns,focusedTestRuns,usageLimitPauses:(.usageLimitPauses // 0),usageLimitResumes:(.usageLimitResumes // 0),criteriaPassed,criteriaTotal})} else {} end)'

error() { printf '{"error":"%s"}\n' "$2"; exit "$1"; }
# reject_set rule|key <id>: a set rejection naming the violated rule or the
# offending settable key; exit 3, nothing written. Only set uses it.
reject_set() { printf '{"error":"invalid_value","%s":"%s"}\n' "$1" "$2"; exit 3; }

# The keys set accepts (the cases of value_json); padded for word matching.
settable_keys=" planApproval route worktree replans mergeRepairs routeReasons inventory verification evidenceReused evidenceReverified commit commitCreated pr prUrl gateResult fullGate fullGateHead fullGateSource coreGate diagnosticFullGate branchTarget mergeStrategy mergedAt closeResult "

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
    fullGate) [[ "$value" =~ ^(CI_PENDING|PASS|FAIL|NOT_REQUIRED)$ ]] ;;
    fullGateHead) [[ "$value" =~ ^[0-9a-f]{40}$ ]] ;;
    fullGateSource) [[ "$value" =~ ^(ci|local|selective|core)$ ]] ;;
    coreGate) [[ "$value" =~ ^(PASS|FAIL|BLOCKED)$ ]] ;;
    diagnosticFullGate) [[ "$value" =~ ^(PASS|FAIL|TIMEOUT)$ ]] ;;
    branchTarget) [[ "$value" =~ ^(legacy|integration|release)$ ]] ;;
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
  if ! jq --argjson taxonomy "$taxonomy" "$@" "$defs migrate(\$taxonomy) | $filter | $order" <<<"$current" | tr -d '\r' >"$tmp"; then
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
  jq -e --argjson issue "$issue" '(.schema == 1 or .schema == 2) and .issue == $issue' "$summary" >/dev/null 2>&1 || error 3 invalid_summary
}

fresh='{issue:$issue,mode:$mode,status:"running",recoveryCount:0}'

# A stale attempt holding its token writes nothing, so the guard runs before
# the dispatch. show and classify read only; complete is the completion marker.
case "$command_name" in
  show|classify) ;;
  *)
    # shellcheck source=attempt-fence.sh
    source "$script_dir/attempt-fence.sh"
    fence_guard "$issue" "$command_name" || exit $?
    ;;
esac

# The ledger lives in the main repository, so inside a linked worktree (.git is
# a file) only ledger_hook can tell; the summary path decides everywhere else.
has_ledger() { [[ -f "$workflow_dir/recovery/ledger.jsonl" || -f .git ]]; }

# feed_ledger <command> [args...]: one ledger hook, after the summary write.
feed_ledger() {
  has_ledger || return 0
  # shellcheck source=execution-ledger.sh
  source "$script_dir/execution-ledger.sh"
  ledger_hook "$issue" "$@"
}

# One best-effort notification hook; the outbox lives in the main repository.
notify_summary() {
  local base
  [[ -f "$script_dir/notification-hook.sh" ]] || return 0
  base="$(fence_paths "$issue" && printf '%s' "${FENCE_WORKFLOW%/*}")" || return 0
  # shellcheck source=notification-hook.sh
  source "$script_dir/notification-hook.sh" || return 0
  notify_hook "$base" summary "$issue" || return 0
}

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
    notify_summary
    ;;
  set)
    shift 2
    # Validate every pair before anything is written.
    patch="{" plan_approval=""
    for pair in "$@"; do
      [[ "$pair" == *=* ]] || reject_set rule pair_requires_equals
      key="${pair%%=*}"
      # Only a key from the fixed list is ever echoed; an unknown key is not.
      [[ "$key" =~ ^[A-Za-z]+$ && "$settable_keys" == *" $key "* ]] || reject_set rule unknown_key
      literal="$(value_json "$key" "${pair#*=}" 2>/dev/null)" || reject_set key "$key"
      [[ "$key" != planApproval ]] || plan_approval="${pair#*=}"
      [[ "$patch" == "{" ]] || patch+=","
      patch+="\"$key\":$literal"
    done
    patch+="}"
    # fullGate=PASS is bound to the head it passed on, in the same call.
    jq -e 'if .fullGate == "PASS" then has("fullGateHead") else true end' <<<"$patch" >/dev/null || reject_set rule fullGate_requires_fullGateHead
    require_summary
    # Core-only evidence cannot replace the release CI gate.
    jq -e --argjson patch "$patch" '(. + $patch) as $n
      | if ($patch | has("fullGate") or has("fullGateSource") or has("branchTarget"))
          and $n.fullGate == "NOT_REQUIRED" and $n.fullGateSource == "core"
        then $n.branchTarget != "release" else true end' "$summary" >/dev/null || reject_set rule core_not_for_release
    # Selective evidence without a full gate exists only for the integration target.
    jq -e --argjson patch "$patch" '(. + $patch) as $n
      | if ($patch | has("fullGate") or has("fullGateSource") or has("branchTarget"))
          and (($n.fullGate == "NOT_REQUIRED" and $n.fullGateSource != "core") or $n.fullGateSource == "selective")
        then $n.branchTarget == "integration" else true end' "$summary" >/dev/null || reject_set rule selective_requires_integration
    # HEAD drift: a new commit without a fresh fullGate invalidates the old one.
    write '. as $old | . + $patch
      | if ($patch | has("commit")) and ($patch | has("fullGate") | not) and $patch.commit != $old.fullGateHead
        then (if .fullGate == "PASS" then .fullGate = "CI_PENDING" else . end) | .fullGateHead = null | .fullGateSource = null | .coreGate = null
        else . end' --argjson patch "$patch"
    [[ "$plan_approval" != auto-approved ]] || feed_ledger checkpoint plan_accepted
    ;;
  metric)
    action="$3" counter="$4" n="${5-1}"
    case "$action" in
      add)
        [[ $# -eq 4 || $# -eq 5 ]] || usage
        [[ "$counter" =~ ^(waitRounds|devServerStarts|fullGateRuns|fullGateFailures|diagnosticFullGateRuns|roleFullGateRuns|focusedTestRuns|usageLimitPauses|usageLimitResumes)$ ]] || usage
        ;;
      set)
        [[ $# -eq 5 ]] || usage
        [[ "$counter" =~ ^(criteriaPassed|criteriaTotal)$ ]] || usage
        ;;
      *) usage ;;
    esac
    [[ "$n" =~ ^[0-9]+$ ]] || usage
    require_summary
    blank_metrics='{schema:1,waitRounds:0,devServerStarts:0,fullGateRuns:0,fullGateFailures:0,diagnosticFullGateRuns:0,roleFullGateRuns:0,focusedTestRuns:0,usageLimitPauses:0,usageLimitResumes:0,criteriaPassed:0,criteriaTotal:0}'
    if [[ "$action" == add ]]; then
      write '.metrics = ((.metrics // '$blank_metrics') | .[$counter] += ($n | tonumber))' --arg counter "$counter" --arg n "$n"
    else
      write '.metrics = ((.metrics // '$blank_metrics') | .[$counter] = ($n | tonumber))' --arg counter "$counter" --arg n "$n"
    fi
    ;;
  stop)
    reason="$3"
    [[ "$reason" =~ ^[a-z_]+$ ]] || error 3 invalid_value
    failure_class="$(jq -rn --argjson tax "$taxonomy" --arg code "$reason" '$tax.stopReasons[$code] // empty' | tr -d '\r')"
    [[ -n "$failure_class" ]] || error 3 invalid_value
    require_summary
    [[ "$reason" != acceptance_unfulfillable ]] || error 3 criterion_required
    if [[ "$failure_class" == USER_DECISION ]] && jq -e '.mode == "AUTO"' "$summary" >/dev/null; then
      error 3 user_decision_in_auto
    fi
    write '.status = "stopped" | .stopReason = $reason | .failureClass = $taxonomy.stopReasons[$reason]
      | .finalOutcome = $taxonomy.classes[.failureClass].finalOutcome
      | if .timings then .timings |= tstop(nowiso) else . end' --arg reason "$reason"
    if has_ledger; then
      # A stop without a terminal class has no outcome and finishes nothing.
      final_outcome="$(jq -r '.finalOutcome // empty' "$summary" | tr -d '')" || final_outcome=""
      [[ -z "$final_outcome" ]] || feed_ledger finish "$final_outcome"
    fi
    notify_summary
    ;;
  recover)
    recovery_class="$3"
    jq -e --arg class "$recovery_class" '.recoverClasses | index($class) != null' <<<"$taxonomy" >/dev/null || error 3 invalid_value
    require_summary
    jq -e '.status == "running"' "$summary" >/dev/null || error 3 invalid_transition
    jq -e '(.recoveryCount // 0) | type == "number" and . < 99' "$summary" >/dev/null || error 3 invalid_value
    write '.recoveryCount += 1'
    feed_ledger transition --add-recovery
    ;;
  unfulfillable)
    criterion="$3"
    [[ "$criterion" =~ ^AC-(0|[1-9][0-9]*)$ ]] || error 3 invalid_value
    reason="" evidence="" detected_by="" attempts=""
    declare -A seen=()
    for pair in "${@:4}"; do
      [[ "$pair" == *=* ]] || error 3 invalid_value
      key="${pair%%=*}" value="${pair#*=}"
      [[ "$key" == reason || "$key" == evidence || "$key" == detectedBy || "$key" == attempts ]] || error 3 invalid_value
      [[ ! -v seen[$key] ]] || error 3 invalid_value
      seen[$key]=1
      case "$key" in
        reason) reason="$value" ;;
        evidence) evidence="$value" ;;
        detectedBy) detected_by="$value" ;;
        attempts) attempts="$value" ;;
      esac
    done
    [[ ${#seen[@]} -eq 4 ]] || error 3 invalid_value
    jq -e --arg reason "$reason" '.unfulfillableReasons | index($reason) != null' <<<"$taxonomy" >/dev/null || error 3 invalid_value
    jq -e --arg reason "$reason" '.technicalSignals | has($reason) | not' <<<"$taxonomy" >/dev/null || error 3 invalid_value
    [[ "$evidence" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]] || error 3 invalid_value
    IFS=/ read -r -a evidence_parts <<<"$evidence"
    for part in "${evidence_parts[@]}"; do [[ "$part" != . && "$part" != .. ]] || error 3 invalid_value; done
    [[ -f "$workflow_dir/$evidence" ]] || error 3 invalid_value
    resolved_dir="$(realpath "$workflow_dir")" || error 3 invalid_value
    resolved_evidence="$(realpath "$workflow_dir/$evidence")" || error 3 invalid_value
    [[ "$resolved_evidence" == "$resolved_dir/"* ]] || error 3 invalid_value
    jq -e --arg role "$detected_by" '.detectedBy | index($role) != null' <<<"$taxonomy" >/dev/null || error 3 invalid_value
    [[ "$attempts" =~ ^[1-9][0-9]?$ ]] || error 3 invalid_value
    require_summary
    issue_file="$workflow_dir/issue.json"
    [[ -f "$issue_file" ]] || error 3 unknown_criterion
    criterion_count="$(jq -er '.body | strings' "$issue_file" 2>/dev/null | awk '
      BEGIN { found=0; active=0; count=0 }
      tolower($0) ~ /^#{2,3} +(akzeptanzkriterien|acceptance criteria)[[:space:]]*$/ { if (!found) { found=1; active=1; next } }
      active && /^#{1,3} / { active=0 }
      # Keep this count in sync with verify-recovery.sh criteria_count.
      active && /^[[:space:]]*[-*] (\[[ xX]\] |AC-[0-9]+)/ { count++ }
      END { if (found && count > 0) print count; else exit 1 }
    ' | tr -d '\r')" || error 3 unknown_criterion
    criterion_number="${criterion#AC-}"
    (( ${#criterion_number} <= ${#criterion_count} )) || error 3 unknown_criterion
    (( criterion_number >= 1 && criterion_number <= criterion_count )) || error 3 unknown_criterion
    write '.acceptanceUnfulfillable = {criterion:$criterion,reason:$reason,evidence:$evidence,detectedBy:$detectedBy,attempts:$attempts}
      | .status = "stopped" | .stopReason = "acceptance_unfulfillable"
      | .failureClass = "ACCEPTANCE_UNFULFILLABLE" | .finalOutcome = "acceptance-unfulfillable"
      | if .timings then .timings |= tstop(nowiso) else . end' \
      --arg criterion "$criterion" --arg reason "$reason" --arg evidence "$evidence" --arg detectedBy "$detected_by" --argjson attempts "$attempts"
    notify_summary
    ;;
  classify)
    code="$3"
    [[ "$code" =~ ^[a-z_]+$ ]] || error 3 invalid_value
    classification="$(jq -nc --argjson tax "$taxonomy" --arg code "$code" '
      if $tax.stopReasons | has($code) then {code:$code,kind:"stopReason",class:$tax.stopReasons[$code]}
      elif $tax.technicalSignals | has($code) then {code:$code,kind:"technicalSignal",class:$tax.technicalSignals[$code]}
      else empty end' | tr -d '\r')"
    [[ -n "$classification" ]] || error 3 invalid_value
    printf '%s\n' "$classification"
    ;;
  complete)
    require_summary
    jq -e '(.verification == "PASS" or (.verification == "READY_FOR_CI" and .fullGate == "PASS" and .fullGateHead != null and .fullGateHead == .commit)) and .closeResult == "CLOSED"' "$summary" >/dev/null || error 7 not_complete
    jq -e "$defs"' .timings == null or (.timings | running_phases | length) == 0' "$summary" >/dev/null || error 7 not_complete
    write '.status = "completed" | .stopReason = null | .failureClass = null | .finalOutcome = "completed" | if .timings then .timings |= tcomplete(nowiso) else . end'
    feed_ledger finish completed
    notify_summary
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
