#!/usr/bin/env bash
# Opt-in live evidence for the remote workflow operations (workflow.*) of gateway v2.
# Without CLAUDE_ISSUE_REMOTE_WORKFLOW_LIVE_TARGET it prints exactly one SKIP line and
# exits 0, so it never blocks CI or AUTO.
set -euo pipefail

if [[ -z "${CLAUDE_ISSUE_REMOTE_WORKFLOW_LIVE_TARGET:-}" ]]; then
  echo 'SKIP remote-workflow-live: CLAUDE_ISSUE_REMOTE_WORKFLOW_LIVE_TARGET unset'
  exit 0
fi

# Capture the opt-in values before clean-env.sh drops every CLAUDE_ISSUE_* variable.
target="$CLAUDE_ISSUE_REMOTE_WORKFLOW_LIVE_TARGET"
session="${CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION:-}"
issue="${CLAUDE_ISSUE_REMOTE_WORKFLOW_LIVE_ISSUE:-}"
start_pane="${CLAUDE_ISSUE_REMOTE_WORKFLOW_LIVE_START_PANE:-}"
start_mode="${CLAUDE_ISSUE_REMOTE_WORKFLOW_LIVE_START_MODE:-APPROVE}"
workflow_repo="${CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO:-}"
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
gateway="$plugin_root/scripts/herdr-gateway.sh"
remote_workflow="$plugin_root/scripts/remote-workflow.sh"
failed=0 reply='' sid=''

# Evidence contains only fixed descriptions and booleans. Never echo gateway or workflow
# output: it can contain session IDs, pane IDs, paths, or log text.
evidence() {
  local check="$1" ok="$2" detail="$3"
  [[ "$ok" == true ]] || failed=1
  jq -cn --arg check "$check" --arg detail "$detail" --argjson ok "$ok" \
    '{check:$check,detail:$detail,ok:$ok}'
}
gateway_call() {
  local rc=0
  reply="$(bash "$gateway" "$@" 2>/dev/null)" || rc=$?
  reply="${reply//$'\r'/}"
  return "$rc"
}
json_ok() { jq -e "$1" >/dev/null 2>&1 <<<"$reply"; }
json_error() { jq -e --arg code "$1" '.ok == false and .error.code == $code' >/dev/null 2>&1 <<<"$reply"; }
request() { gateway_call request --contract-version 2 --op "$1" --target "$target" --session "$session" --session-id "$sid" --request-id "live-$1" "${@:2}"; }
# Sets run_id (JSON) from workflow.status; runs in the current shell so reply stays visible.
remote_run_id() {
  run_id=''
  request workflow.status --issue "$issue" || return 1
  json_ok '.ok == true and ((.result.status // .result) | type == "object")' || return 1
  run_id="$(jq -c '(.result.status // .result).runId // null' <<<"$reply")"
}

[[ "$target" =~ ^[A-Za-z0-9._@:-]+$ ]] || { echo 'remote-workflow-live: invalid target' >&2; exit 1; }
[[ -n "$session" ]] || { echo 'remote-workflow-live: CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION unset' >&2; exit 1; }
[[ "$issue" =~ ^[1-9][0-9]{0,8}$ ]] || { echo 'remote-workflow-live: CLAUDE_ISSUE_REMOTE_WORKFLOW_LIVE_ISSUE unset or invalid' >&2; exit 1; }

if gateway_call connect --target "$target" --session "$session" &&
   json_ok '.ok == true and .version == 2 and (.result.session_id | type == "string" and length > 0)'; then
  sid="$(jq -r '.result.session_id' <<<"$reply")"
  evidence connect true 'gateway v2 session connected'
else
  evidence connect false 'gateway v2 session could not connect'
  exit "$failed"
fi

if request workflow.issues && json_ok '.ok == true and ((.result.issues // null) | type == "array")'; then
  evidence workflow.issues true 'issue list returned as an array'
else
  evidence workflow.issues false 'issue list was not returned'
fi

remote_before='' run_id=''
if remote_run_id; then
  remote_before="$run_id"
  status_reply="$reply"
  local_status=''
  if local_status="$(CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO="$workflow_repo" bash "$remote_workflow" status "$issue" 2>/dev/null)" &&
     local_run="$(jq -c '.runId // null' <<<"${local_status//$'\r'/}" 2>/dev/null)" &&
     [[ "$local_run" == "$remote_before" ]]; then
    evidence workflow.status true 'remote runId equals the local remote-workflow.sh status runId'
  else
    evidence workflow.status false 'remote runId differs from the local status or the local status failed'
  fi
else
  status_reply=''
  evidence workflow.status false 'remote workflow status was not returned'
fi

log_ref="$(jq -r '((.result.status // .result).logs // [])[0] // empty' <<<"${status_reply:-null}" 2>/dev/null || true)"
if [[ -n "$log_ref" ]]; then
  if request workflow.log --issue "$issue" --ref "$log_ref" && json_ok '.ok == true and (.result | type == "object")'; then
    evidence workflow.log true 'first listed log ref read'
  else
    evidence workflow.log false 'first listed log ref could not be read'
  fi
elif request workflow.log --issue "$issue" --ref workflow-summary.json && json_ok '.ok == true and (.result | type == "object")'; then
  evidence workflow.log true 'workflow-summary.json read (no log refs listed)'
elif json_error not_found; then
  evidence workflow.log true 'no log refs listed; missing ref refused with not_found'
else
  evidence workflow.log false 'workflow log could not be read or refused cleanly'
fi

rc=0
request workflow.cancel --issue "$issue" --action-id "live-unknown-$$" || rc=$?
if (( rc == 11 )) && json_error unknown_operation && remote_run_id && [[ -n "$remote_before" && "$run_id" == "$remote_before" ]]; then
  evidence unknown_action true 'unknown workflow action refused; status runId unchanged'
else
  evidence unknown_action false 'unknown workflow action not refused or status changed'
fi

if [[ -n "$start_pane" ]]; then
  if request workflow.start --issue "$issue" --workflow-mode "$start_mode" --pane "$start_pane" --action-id "live-start-$$-$RANDOM" &&
     json_ok '.ok == true and .result.accepted == true'; then
    evidence workflow.start true 'workflow start accepted'
  else
    evidence workflow.start false 'workflow start was not accepted'
  fi
fi

exit "$failed"
