#!/usr/bin/env bash
# Implementer agents of the issue-workflow on Herdr: one `claude` agent per
# execution context (see herdr-context.sh), started in the root pane of the
# context's workspace and loaded with the issue-implementer agent definition of
# this plugin. The script only starts and resolves agents; it never prompts
# them and never sends keys (that is ISSUE-006/ISSUE-007), and it never touches
# git.
#
#   herdr-agent.sh start   <issue> <ctx> [--timeout <ms>] [-- <agent args...>]
#   herdr-agent.sh resolve <issue> <ctx>
#
# start: the context must be live (herdr-context.sh resolve); the agent is
# named iw<issue>-<ctx> and started with `agent start` in the context's pane.
# For kind claude the argv is
#   --agent issue-workflow:issue-implementer --permission-mode <mode>
#   [--plugin-dir "$CLAUDE_PLUGIN_ROOT"] <agent args...>
# and for every other kind only the caller's <agent args...>. An agent of that
# name that already lives in the context's pane is reused (alreadyStarted);
# one in any other pane is a collision. On success (or an already started
# agent) stdout carries {"alreadyStarted", "agent", "record"}.
#
# resolve: cross-checks the recorded agent with `agent get` (same name, same
# pane) and prints {"agentName", "paneId", "status", "record"}.
#
# Record fields added to .claude/workflow/issue-<n>/herdr/<ctx>.json:
#   agentName, agentPaneId, agentKind, argv (array), startedAt, agentStatus,
#   startupError (only when Herdr reported agent_not_ready or timeout)
#
# Environment:
#   CLAUDE_ISSUE_HERDR_AGENT_KIND         Herdr agent kind (default claude)
#   CLAUDE_ISSUE_HERDR_PERMISSION_MODE    --permission-mode of the claude
#                                         implementer (default acceptEdits)
#   CLAUDE_ISSUE_HERDR_START_TIMEOUT_MS   startup timeout, 3001..300000
#                                         (default 60000; --timeout wins)
#   CLAUDE_PLUGIN_ROOT                    when set, passed as --plugin-dir so
#                                         the fresh claude process loads this
#                                         plugin's agent definition and hooks
#   plus everything scripts/herdr.sh reads (CLAUDE_ISSUE_HERDR_BIN, _SESSION).
#
# Exit codes: 64 usage or invalid name/timeout; 2 precondition (not the main
# working tree, no context record, record without an agent on resolve);
# 4 agent_name_taken (the name lives in another pane); 5 stale context,
# no_pane, startup_blocked (agent_not_ready: the agent exists but waits at a
# startup dialog; inspect it with `herdr agent read <name>`), agent_mismatch;
# 6 startup_timeout; 10 agent_gone; 65 unexpected reply shape; 1/64/65/70
# pass through from herdr.sh. startup_blocked and startup_timeout still write
# the agent fields so cleanup and inspection can find the agent; any other
# failed start leaves the record without agent fields.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
herdr_sh="$script_dir/herdr.sh"
context_sh="$script_dir/herdr-context.sh"

usage() {
  cat >&2 <<'USAGE'
usage: herdr-agent.sh start   <issue> <ctx> [--timeout <ms>] [-- <agent args...>]
       herdr-agent.sh resolve <issue> <ctx>
USAGE
  exit 64
}

fail() {
  local code="$1"
  shift
  echo "herdr-agent.sh: $*" >&2
  exit "$code"
}

# herdr_call <herdr args...>: runs the boundary; $reply holds its stdout, $rc
# its status. Only 0 (JSON result) and 1 (normalized error JSON) return here;
# every other status is a boundary failure and ends the script with it.
herdr_call() {
  set +e
  reply="$(bash "$herdr_sh" call "$@")"
  rc=$?
  set -e
  case "$rc" in
    0 | 1) ;;
    *) exit "$rc" ;;
  esac
}

error_code() { printf '%s' "$reply" | jq -r '.error.code // "herdr_error"'; }
error_message() { printf '%s' "$reply" | jq -r '.error.message // ""'; }

command_name="${1:-}"
issue="${2:-}"
ctx="${3:-}"
[[ -n "$command_name" ]] || usage
[[ "$issue" =~ ^[1-9][0-9]*$ ]] || usage
[[ "$ctx" =~ ^(wp-[a-z0-9]+(-[a-z0-9]+)*|single)$ ]] || usage
shift 3

root="$(git rev-parse --show-toplevel 2>/dev/null)" || fail 2 "not inside a git repository"
[[ "$(git rev-parse --git-dir)" == "$(git rev-parse --git-common-dir)" ]] \
  || fail 2 "run herdr-agent.sh from the main working tree, not from a linked worktree"
cd "$root"
jq --version >/dev/null 2>&1 || fail 64 "jq is required by the Herdr path of the issue-workflow plugin"

record_file=".claude/workflow/issue-$issue/herdr/$ctx.json"
agent_name="iw$issue-$ctx"

# resolve_context: $record holds the live context record (herdr-context.sh
# resolve exits 2 without a record and 5 when Herdr no longer knows it).
resolve_context() {
  set +e
  record="$(bash "$context_sh" resolve "$issue" "$ctx")"
  rc=$?
  set -e
  [[ $rc -eq 0 ]] || fail "$rc" "context $ctx of issue $issue is not live (herdr-context.sh resolve exited $rc)"
}

# update_record <jq filter> [jq args...]: rewrites the record atomically and
# reloads $record.
update_record() {
  local filter="$1"
  shift
  jq -c "$filter" "$@" <"$record_file" | tr -d '\r' >"$record_file.tmp"
  mv "$record_file.tmp" "$record_file"
  record="$(cat "$record_file")"
}

# pane_of_context: prints the pane that hosts the agent: the recorded root pane
# or, when the context was opened without one, the only pane of the workspace.
pane_of_context() {
  local pane workspace_id tab_id panes count
  pane="$(printf '%s' "$record" | jq -r '.paneId // empty')"
  if [[ -n "$pane" ]]; then
    printf '%s\n' "$pane"
    return 0
  fi
  workspace_id="$(printf '%s' "$record" | jq -r '.workspaceId')"
  tab_id="$(printf '%s' "$record" | jq -r '.tabId // empty')"
  herdr_call pane list --workspace "$workspace_id"
  [[ $rc -eq 0 ]] || fail 5 "no_pane: the record of $ctx has no pane and \`pane list --workspace $workspace_id\` failed: $(error_code): $(error_message)"
  printf '%s' "$reply" | jq -e '.type == "pane_list" and (.panes | type == "array")' >/dev/null 2>&1 \
    || fail 65 "unexpected reply to \`pane list\`: $reply"
  panes="$(printf '%s' "$reply" | jq -c --arg tab "$tab_id" \
    '[.panes[] | select(.pane_id | type == "string") | select($tab == "" or .tab_id == $tab)]')"
  count="$(printf '%s' "$panes" | jq 'length')"
  case "$count" in
    1) printf '%s' "$panes" | jq -r '.[0].pane_id' ;;
    0) fail 5 "no_pane: workspace $workspace_id of $ctx has no pane to start the agent in; close and reopen the context" ;;
    *) fail 5 "no_pane: workspace $workspace_id of $ctx has $count panes ($(printf '%s' "$panes" | jq -r '[.[].pane_id] | join(", ")')) and the record names none; close and reopen the context" ;;
  esac
}

validate_timeout() {
  [[ "$1" =~ ^[0-9]+$ && "$1" -gt 3000 && "$1" -le 300000 ]] \
    || fail 64 "startup timeout must be an integer of milliseconds greater than 3000 and at most 300000, got '$1'"
}

cmd_start() {
  local timeout_ms="${CLAUDE_ISSUE_HERDR_START_TIMEOUT_MS:-60000}" kind pane existing existing_pane
  local -a agent_args=() argv=() start_args=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --timeout)
        [[ $# -ge 2 ]] || usage
        timeout_ms="$2"
        shift 2
        ;;
      --timeout=*)
        timeout_ms="${1#--timeout=}"
        shift
        ;;
      --)
        shift
        agent_args=("$@")
        break
        ;;
      *) usage ;;
    esac
  done
  validate_timeout "$timeout_ms"
  [[ "$agent_name" =~ ^[a-z][a-z0-9_-]{0,31}$ ]] \
    || fail 64 "agent name '$agent_name' must match [a-z][a-z0-9_-]{0,31}; use a shorter package id"
  kind="${CLAUDE_ISSUE_HERDR_AGENT_KIND:-claude}"
  [[ "$kind" =~ ^[a-z][a-z0-9_-]*$ ]] || fail 64 "CLAUDE_ISSUE_HERDR_AGENT_KIND must be a Herdr agent kind, got '$kind'"
  if [[ "$kind" == "claude" ]]; then
    argv=(--agent issue-workflow:issue-implementer --permission-mode "${CLAUDE_ISSUE_HERDR_PERMISSION_MODE:-acceptEdits}")
    if [[ -n "${CLAUDE_PLUGIN_ROOT:-}" ]]; then
      argv+=(--plugin-dir "$CLAUDE_PLUGIN_ROOT")
    fi
  fi
  argv+=("${agent_args[@]}")

  resolve_context
  pane="$(pane_of_context)"

  # A live agent of that name: ours when it sits in the context's pane, a
  # collision anywhere else. Names are unique per server, so starting again
  # would fail or, worse, address a stranger.
  herdr_call agent list
  [[ $rc -eq 0 ]] || fail 1 "agent list failed: $(error_code): $(error_message)"
  printf '%s' "$reply" | jq -e '.type == "agent_list" and (.agents | type == "array")' >/dev/null 2>&1 \
    || fail 65 "unexpected reply to \`agent list\`: $reply"
  existing="$(printf '%s' "$reply" | jq -c --arg name "$agent_name" '[.agents[] | select(.name == $name)] | first // empty')"
  if [[ -n "$existing" ]]; then
    existing_pane="$(printf '%s' "$existing" | jq -r '.pane_id // ""')"
    [[ "$existing_pane" == "$pane" ]] \
      || fail 4 "agent_name_taken: an agent named $agent_name already runs in pane $existing_pane, not in pane $pane of $ctx"
    update_record '. + {agentName: $name, agentPaneId: $pane, agentKind: (.agentKind // $kind), argv: (.argv // $ARGS.positional), startedAt: (.startedAt // $now), agentStatus: $status} | del(.startupError)' \
      --arg name "$agent_name" --arg pane "$pane" --arg kind "$kind" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --arg status "$(printf '%s' "$existing" | jq -r '.agent_status // "unknown"')" --args -- "${argv[@]}"
    jq -cn --argjson agent "$existing" --argjson record "$record" '{alreadyStarted: true, agent: $agent, record: $record}' | tr -d '\r'
    return 0
  fi

  start_args=(agent start "$agent_name" --kind "$kind" --pane "$pane" --timeout "$timeout_ms")
  if [[ ${#argv[@]} -gt 0 ]]; then
    start_args+=(-- "${argv[@]}")
  fi
  herdr_call "${start_args[@]}"
  if [[ $rc -eq 0 ]]; then
    printf '%s' "$reply" | jq -e '.type == "agent_started" and (.agent.pane_id | type == "string")' >/dev/null 2>&1 \
      || fail 65 "unexpected reply to \`agent start\`: $reply"
    update_record '. + {agentName: $name, agentPaneId: $agent.pane_id, agentKind: $kind, argv: $ARGS.positional, startedAt: $now, agentStatus: ($agent.agent_status // "unknown")} | del(.startupError)' \
      --arg name "$agent_name" --arg kind "$kind" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --argjson agent "$(printf '%s' "$reply" | jq -c '.agent')" --args -- "${argv[@]}"
    jq -cn --argjson agent "$(printf '%s' "$reply" | jq -c '.agent')" --argjson record "$record" \
      '{alreadyStarted: false, agent: $agent, record: $record}' | tr -d '\r'
    return 0
  fi
  case "$(error_code)" in
    agent_not_ready)
      update_record '. + {agentName: $name, agentPaneId: $pane, agentKind: $kind, argv: $ARGS.positional, startedAt: $now, agentStatus: "blocked", startupError: "agent_not_ready"}' \
        --arg name "$agent_name" --arg pane "$pane" --arg kind "$kind" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --args -- "${argv[@]}"
      fail 5 "startup_blocked: $agent_name is waiting at a dialog during startup in pane $pane ($(error_message)); inspect it with \`herdr agent read $agent_name\` and ask the user before answering"
      ;;
    timeout)
      update_record '. + {agentName: $name, agentPaneId: $pane, agentKind: $kind, argv: $ARGS.positional, startedAt: $now, agentStatus: "unknown", startupError: "timeout"}' \
        --arg name "$agent_name" --arg pane "$pane" --arg kind "$kind" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --args -- "${argv[@]}"
      fail 6 "startup_timeout: Herdr did not detect a ready $kind agent in pane $pane within ${timeout_ms} ms ($(error_message)); inspect the pane with \`herdr agent read $agent_name\` or \`herdr pane read $pane\` before starting again"
      ;;
    *)
      fail 1 "agent start of $agent_name in pane $pane failed: $(error_code): $(error_message)"
      ;;
  esac
}

cmd_resolve() {
  local recorded_name recorded_pane pane name status
  [[ $# -eq 0 ]] || usage
  [[ -f "$record_file" ]] || fail 2 "no context record for issue $issue/$ctx ($record_file); run herdr-context.sh open first"
  record="$(cat "$record_file")"
  recorded_name="$(printf '%s' "$record" | jq -r '.agentName // empty')"
  recorded_pane="$(printf '%s' "$record" | jq -r '.agentPaneId // empty')"
  [[ -n "$recorded_name" && -n "$recorded_pane" ]] || fail 2 "context $ctx of issue $issue has no started agent; run herdr-agent.sh start first"
  herdr_call agent get "$recorded_name"
  if [[ $rc -ne 0 ]]; then
    case "$(error_code)" in
      not_found | agent_not_found) fail 10 "agent_gone: Herdr no longer knows agent $recorded_name of $ctx ($(error_message)); start it again" ;;
      *) fail 1 "agent get $recorded_name failed: $(error_code): $(error_message)" ;;
    esac
  fi
  printf '%s' "$reply" | jq -e '.type == "agent_info" and (.agent.pane_id | type == "string")' >/dev/null 2>&1 \
    || fail 65 "unexpected reply to \`agent get\`: $reply"
  pane="$(printf '%s' "$reply" | jq -r '.agent.pane_id')"
  name="$(printf '%s' "$reply" | jq -r '.agent.name // ""')"
  status="$(printf '%s' "$reply" | jq -r '.agent.agent_status // "unknown"')"
  [[ "$pane" == "$recorded_pane" && "$name" == "$recorded_name" ]] \
    || fail 5 "agent_mismatch: Herdr reports agent '$name' in pane $pane, the record of $ctx expects $recorded_name in pane $recorded_pane; the pane was reused or the agent replaced"
  jq -cn --arg name "$recorded_name" --arg pane "$pane" --arg status "$status" --argjson record "$record" \
    '{agentName: $name, paneId: $pane, status: $status, record: $record}' | tr -d '\r'
}

case "$command_name" in
  start) cmd_start "$@" ;;
  resolve) cmd_resolve "$@" ;;
  *) usage ;;
esac
