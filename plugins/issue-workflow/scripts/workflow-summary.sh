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
#
# File: .claude/worktrees/workflow/issue-<n>/workflow-summary.json ("schema": 1),
# pretty-printed with a fixed key order, written atomically (temp file in the
# same directory + mv), without timestamps of its own: the same transitions
# always produce the same bytes. Free text is never accepted; every value is
# an enum, a pattern, an int or a bool, so no secret, log, diff or message
# can reach the file. Every command prints one compact JSON line.
#
# Settable keys (set): planApproval manual|auto-approved;
#   verification PASS|FAIL|BLOCKED; commit 40-hex SHA; commitCreated true|false;
#   pr positive int; prUrl https://github.com/<owner>/<repo>/pull/<n>;
#   gateResult PASS|FAIL; mergeStrategy merge|squash|rebase;
#   mergedAt YYYY-MM-DDTHH:MM:SSZ; closeResult CLOSED|SKIPPED|BLOCKED|MISSING|MALFORMED.
#
# Exit codes:
#   0   success, the summary on stdout
#   3   {"error":"invalid_value"} (nothing written) or {"error":"no_summary"}
#       or {"error":"invalid_summary"} (the existing file is not schema 1)
#   7   complete: {"error":"not_complete"} — verification is not PASS or
#       closeResult is not CLOSED; nothing written
#   64  usage error, not inside a git repository, jq missing
set -euo pipefail

usage() {
  echo "usage: workflow-summary.sh start|ensure <issue> <APPROVE|AUTO> | set <issue> <key>=<value>... | stop <issue> <reason> | complete|show <issue>" >&2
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
  *) usage ;;
esac

root="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "workflow-summary.sh: not inside a git repository" >&2; exit 64; }
cd "$root"
workflow_dir=".claude/worktrees/workflow/issue-$issue"
summary="$workflow_dir/workflow-summary.json"

stop_reasons=" awaiting_manual_pr awaiting_manual_merge plan_rejected plan_blocked planner_budget_exhausted work_packages_blocked implementation_blocked merger_blocked dev_server_failed verification_blocked verifier_no_verdict fix_blocked fix_limit_reached runtime_failure user_cancelled prepare_failed gate_failed merge_failed merge_unconfirmed close_skipped close_blocked close_no_verdict "

# The schema in its fixed key order; missing keys become null.
order='{schema:1,issue,mode,status,stopReason,planApproval,verification,commit,commitCreated,pr,prUrl,gateResult,mergeStrategy,mergedAt,closeResult}'

error() { printf '{"error":"%s"}\n' "$2"; exit "$1"; }

# value_json <key> <value>: the JSON literal of a valid value, else return 3.
value_json() {
  local key="$1" value="$2"
  case "$key" in
    planApproval) [[ "$value" == manual || "$value" == auto-approved ]] ;;
    verification) [[ "$value" =~ ^(PASS|FAIL|BLOCKED)$ ]] ;;
    commit) [[ "$value" =~ ^[0-9a-f]{40}$ ]] ;;
    commitCreated) [[ "$value" == true || "$value" == false ]] && { printf '%s' "$value"; return 0; } ;;
    pr) [[ "$value" =~ ^[1-9][0-9]{0,8}$ ]] && { printf '%s' "$value"; return 0; } ;;
    prUrl) [[ "$value" =~ ^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[1-9][0-9]{0,8}$ ]] ;;
    gateResult) [[ "$value" =~ ^(PASS|FAIL)$ ]] ;;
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
  if ! jq "$@" "$filter | $order" <<<"$current" | tr -d '\r' >"$tmp"; then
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
    require_summary
    write '. + $patch' --argjson patch "$patch"
    ;;
  stop)
    reason="$3"
    [[ "$reason" =~ ^[a-z_]+$ && "$stop_reasons" == *" $reason "* ]] || error 3 invalid_value
    require_summary
    write '.status = "stopped" | .stopReason = $reason' --arg reason "$reason"
    ;;
  complete)
    require_summary
    jq -e '.verification == "PASS" and .closeResult == "CLOSED"' "$summary" >/dev/null || error 7 not_complete
    write '.status = "completed" | .stopReason = null'
    ;;
  show)
    require_summary
    show
    ;;
esac
