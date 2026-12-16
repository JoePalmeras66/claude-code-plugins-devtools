#!/usr/bin/env bash
# Implementer agents of the issue-workflow on Herdr: one `claude` agent per
# execution context (see herdr-context.sh), started in the root pane of the
# context's workspace and loaded with the issue-implementer agent definition of
# this plugin. The script starts, resolves, prompts and observes agents, answers
# user decisions, and resumes only dialogs covered by a safe profile policy.
#
#   herdr-agent.sh start   <issue> <ctx> --role <role> [--fallback] [--timeout <ms>] [-- <agent args...>]
#   herdr-agent.sh resolve <issue> <ctx>
#   herdr-agent.sh prompt  <issue> <ctx> --file <path> [--wait-timeout <ms>]
#   herdr-agent.sh wait    <issue> <ctx> [--timeout <ms>]
#   herdr-agent.sh observe <issue> <ctx> [--lines <n>]
#   herdr-agent.sh answer  <issue> <ctx> --decision approve|reject|cancel --expect <text> [--lines <n>]
#   herdr-agent.sh resume  <issue> <ctx> [--lines <n>]
#
# start: the context must be live (herdr-context.sh resolve); the agent is
# named iw<issue>-<ctx> and started with `agent start` in the context's pane.
# --role names the logical workflow role the agent is started for (the ids of
# scripts/roles.sh); it is required, per call, and validated before any Herdr
# call and before any record write (64 on an unknown role). The role is the
# WHAT; the execution context (<issue>/<ctx>) and the Herdr agent name
# (iw<issue>-<ctx>) say where and which agent, and none of them is derived from
# another.
#
# The HOW — agent kind, model, execution mode and the native start arguments of
# that runtime — is resolved by Herdr alone: `herdr.sh profile resolve <role>`
# asks the Herdr plugin issue-workflow.profiles, whose owner-maintained
# profiles.ini is the only place a provider or a model is named. This script
# holds no mapping table, no default kind and no fallback to one: an unknown
# role profile (3), an invalid configuration (4) and a missing profile
# capability (64) stop the start before the first Herdr call and before any
# record write. The removed knob CLAUDE_ISSUE_HERDR_AGENT_KIND is refused with
# 64 kind_override_removed instead of being ignored silently.
#
# What this script does map is the role to its gates (roles.sh gates <role>)
# and the resolved kind to what confirms that those gates are installed: kind
# claude carries its own adapter (agents/<role>.md, whose frontmatter registers
# the gate hooks and whose body is the portable contract roles/<role>.md byte
# for byte) -> gatesEnforcedBy claude-agent. Every other kind has no adapter in
# this plugin, so the only admissible confirmation is the profile's own
# assertion `gates = hooks`: the machine owner installed that runtime's gate
# hook adapter (the Herdr profile plugin ships one per kind it supports) and
# trusted it there -> gatesEnforcedBy "profile:hooks". Without that assertion a
# gated role is refused with 64 gates_unenforceable BEFORE any Herdr call and
# any record write; a gate-free role passes through on any kind. Gate
# enforcement is confirmed, never assumed, and never worked around: this script
# passes no permission bypass and no hook-trust bypass to any runtime, ever;
# the one allowlist it passes (acceptance-verifier only: its verification
# commands and, unless plan.md says `BROWSER_REQUIRED: no`, the claude-in-chrome
# server's tools with --chrome) is scoped to those commands and that single
# read-only MCP server; no other role ever gets --chrome or a chrome tool.
# A reuse of a recorded agent whose role differs from --role is refused with
# 5 role_mismatch.
# The argv is, in this order, the adapter's own arguments (kind claude: what
# claude_adapter_argv prints, the single function of this plugin that composes
# a runtime's own flags; any other kind: none), then the profile's args as
# Herdr resolved them, then the caller's <agent args...>; the role's contract
# is delivered to an agent without an adapter through the prompt's CONTRACT:
# path.
#
# --fallback starts the role on the fallback profile its primary profile names
# (`profile resolve <role> --fallback`, 3 no_fallback when it names none). It
# is explicit, never automatic: the orchestrator passes it only after a
# `fallback` decision of role-recovery.sh (stall or blocked delegate),
# at most once per recovery chain, and the record keeps
# `fallbackUsed: true` and `profile.fallbackOf` so the run can be reported.
# The adapter and gate rules apply to the fallback's kind exactly as to a
# primary one.
#
# An agent of that name that already lives in the context's pane is reused
# (alreadyStarted); one in any other pane is a collision. On success (or an
# already started agent) stdout carries {"alreadyStarted", "agent", "record"}.
#
# resolve: cross-checks the recorded agent with `agent get` (same name, same
# pane) and prints {"agentName", "paneId", "status", "record"}.
#
# prompt: submits the text of --file (never argv) to the resolved agent with
# `agent prompt --wait`. A delivery marker `<!-- iw-delivery <issue>/<ctx>/<n> -->`
# is appended as the last line so `observe` can prove delivery from the pane
# output. Preconditions: the agent must be idle or done (blocked -> 7, nothing
# sent; working -> 5 busy; unknown -> 5 unresolved) and the previous prompt
# must be resolved: a lastPrompt whose outcome is pending, ambiguous or
# unresolved makes the next prompt exit 9 duplicate_prompt without any Herdr
# call until `observe` has decided whether it was delivered. The record gets
# lastPrompt {seq, marker, sentAt, outcome: pending} BEFORE Herdr is called,
# so a crash mid-call is treated as ambiguous later. Herdr's answer maps to
# stdout {"outcome", "status", "reason", "seq", "marker", "recorded"}:
#   agent_prompted idle|done      settled     exit 0   recorded delivered
#   agent_prompted working        working     exit 0   recorded delivered
#   agent_prompted blocked        blocked     exit 7   recorded delivered
#   agent_prompted unknown        unresolved  exit 5   recorded delivered
#   error agent_blocked           blocked     exit 7   recorded not_delivered
#   error agent_prompt_stalled    ambiguous   exit 8   recorded ambiguous
#   error timeout                 working     exit 0   recorded delivered
#   error not_found               exited      exit 10  recorded not_delivered
#   any other error/shape         (passes through)     recorded ambiguous
# `settled` means the lifecycle wait returned; it proves nothing about the
# work (idle and done never prove correctness), the report and the worktree
# do (ISSUE-008). `--wait` observes lifecycle state, not one turn.
#
# wait: one bounded round of `agent wait` (default idle|done|blocked). stdout
# {"outcome": settled|working|blocked|exited|unresolved, "status", "reason"};
# a Herdr `timeout` is `working` (exit 0), never ambiguous; blocked -> 7,
# blocked with a visible Claude Code auto-deny countdown -> 7 with
# reasonCode auto_deny_pending and autoDenySeconds after the round is spent;
# gone -> 10, unknown -> 5. An agent already idle/done/blocked is answered
# from `agent get` without waiting. An idle/done agent settles when a final
# report exists or its pane shows a lost delegate; otherwise a `busy` match
# keeps it working (see Report status, Lost delegates and Busy panes below).
# After each completed round, an existing issue workflow summary gains one
# metrics.waitRounds count; absent summaries are left absent. This best-effort
# bookkeeping does not change the wait outcome, output, or exit status.
#
# Report status: when start found a `REPORT:` line in the prompt file, the
# record holds reportPath and statusKey, and an idle/done agent settles on its
# report: a final status line (the last `<statusKey>:` line with a value other
# than IN_PROGRESS) is `settled` at once, even when the screen bottom still
# matches the `busy` pattern (the reason names the status line). A missing or
# pending report with a `busy` match stays `working`. A report whose mtime is
# older than the record's startedAt counts as missing; without startedAt the
# file is treated as before. A missing or pending
# report without one is re-read every CLAUDE_ISSUE_HERDR_BUSY_POLL_MS for up
# to CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS (default 15000, 0 disables), outside
# the round budget: a report that appears within the grace settles in the same
# call ("report status found after <n> ms"), otherwise the agent settles after
# the grace ("no final report status after the grace"). A record without
# reportPath (older records, a start without a prompt file) behaves exactly as
# without this section.
#
# Busy panes: when the profile of the record declares `busy` — an ERE that
# Herdr's configuration owns, e.g. the "1 shell still running" line of a runtime
# — an idle/done agent whose last CLAUDE_ISSUE_HERDR_BUSY_LINES pane lines match
# it ended its turn while a detached shell/task still runs: its result is
# still missing. `wait`, `prompt` and `observe` then report the outcome
# `working` with the real status (exit 0) and record .backgroundBusy {at,
# where, pattern, outputFile} (removed once not busy). `wait` spends its round
# polling (`agent get` + one pane read every CLAUDE_ISSUE_HERDR_BUSY_POLL_MS)
# until the pattern disappears (settled), the status leaves idle/done (working
# -> `agent wait` for the rest of the round, blocked -> 7) or the round is
# spent (working). Without a `busy` pattern no pane is read for it.
#
# Lost delegates: an idle/done pane showing "Background agent ... didn't finish
# before the previous session ended" settles with reasonCode delegate_lost.
# The marker is a script constant, needs no profile key, and wins over `busy`;
# a final report wins over the marker. wait uses one soft pane read shared with
# exhaustion and busy checks. The outcome uses the existing exit code 0.
#
# observe: `agent get` plus `agent read --source recent-unwrapped --lines <n>`
# (default 200; `--source visible` when the agent is blocked, as in answer); the full text goes to .claude/worktrees/workflow/issue-<n>/herdr/<ctx>.output.txt.
# stdout {"outcome", "status", "delivered": true|false|null, "seq",
# "interactive", "tail", "outputFile"}; delivered = the marker of lastPrompt is
# in the text (null without a lastPrompt); interactive = the tail looks like a
# dialog ([y/n], (y/N), Do you want, Press Enter, Esc to, a `❯ 1.` menu,
# Allow/Deny). A pending or ambiguous lastPrompt becomes delivered when the
# marker is there, not_delivered when it is missing while the agent is
# idle/done with no dialog, and stays ambiguous otherwise. Exit 0, 7 when the
# agent is blocked or a dialog is visible (outcome blocked|unresolved), 5 on
# unknown status, 10 gone. observe never sends anything.
# A lost delegate adds reasonCode and a reason starting with delegate_lost:.
#
# answer: the ONLY code path of the plugin that sends keys, and it exists for
# one purpose: carrying a decision the user has already made (the orchestrator
# shows the dialog, asks with AskUserQuestion, then calls answer) to the agent.
# It refuses to send anything when --expect, the text the user saw, is not in
# the current pane read (5 expectation_mismatch) or when the agent is neither
# blocked nor showing a dialog (5 not_interactive). Both reads of answer, the
# one before the keys and the re-read after them, use --source visible unless
# the agent is idle/done. A pre-send read Herdr refuses with agent_not_idle
# (the agent is working, not waiting at a dialog) is refused as 5
# not_interactive: stdout {"answered": false, "reason": "not_interactive",
# "status": "working", "herdrError": "agent_not_idle", "outputFile": null},
# nothing was sent — observe, then ask the user again.
# When --expect is not on screen but the agent is working and shows no dialog
# at all, the user already answered the dialog in the pane: nothing is sent,
# no lastAnswer is written, stdout {"answered": false, "resolvedInPane": true,
# "reason": "answered_in_pane", "status": "working", "expect", "outputFile"},
# exit 0 — continue with the next wait round. Another visible dialog, or any
# status other than working, stays 5 expectation_mismatch.
#
# The decision stays semantic all the way: approve|reject|cancel is what the
# user chose, and the keys that express it come from the Herdr profile of the
# recorded agent kind (`herdr.sh profile respond <kind> <decision>`). There is
# no key literal in this script and no table per agent kind: a record without a
# kind, and a kind whose dialogs the profile does not describe (resolver exit 3
# dialog_unsupported), are refused with 64 no_dialog_profile BEFORE the pane is
# read and without sending anything — that dialog is answered by hand in the
# pane. 4/64/65/70 of the resolver pass through.
#
# Exactly one `agent send-keys` per call (with every key of the decision in
# that one call); then the state is re-read after
# CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS and stdout carries {"answered": true,
# "decision", "keys", "statusBefore", "statusAfter", "stillInteractive",
# "reread", "outputFile"}: exit 0 when the agent is no longer blocked and no
# dialog is visible, 7 when it still is (ask the user again — answer never
# loops). The re-read uses --source visible unless the agent is idle/done
# (Herdr refuses the scrollback read of a non-idle agent). Once the keys are
# delivered, a refused re-read never fails the call: agent_not_idle means the
# agent works again (statusAfter "working", reread "agent_not_idle", exit 0);
# any other re-read error keeps the resolved status, prints a warning and
# reports reread "failed" (0 or 7 by that status); in both cases outputFile is
# the pre-send screen. lastAnswer.statusAfter and agentStatus are always
# written. Exit codes of answer: 0 answered, or answered_in_pane (nothing
# sent); 7 still blocked or a dialog is
# still visible; 5 expectation_mismatch/not_interactive, including a pre-send
# read refused with agent_not_idle (nothing sent);
# 64 usage/no_dialog_profile (nothing sent); 4 untrusted dialog profile;
# 10 agent_gone (before or after the key); 1 any other failed Herdr call up to
# and including `agent send-keys` (inspect the pane); 65 unexpected reply shape of the pre-send read or of
# `agent send-keys`. lastPrompt is left untouched; the context stays open in
# every path.
# resume: resolves the recorded kind's `continue` keys and safe ERE through the
# profile, then sends once only when the current dialog matches that ERE and no
# protected trust or permission prompt is visible. It never accepts a user
# decision. No policy or an unknown dialog exits 7 unknown_state; a protected
# prompt exits 7 protected_state; a noninteractive pane exits 5.
#
# Provider exhaustion (a runtime state, never a verdict on the work): when the
# profile of the record declares `exhausted` — an ERE that Herdr's configuration
# owns, e.g. a usage-limit message — `start` (after a startup failure), `prompt`,
# `wait` and `observe` match it against the pane tail they read. After a usage
# resume, the limit lines known at the pause (usageResume.known) never match:
# the kept pane still shows them. Text after the first prompt sent since the
# resume, or after the last usageResume marker, is always new. A match is the
# outcome `exhausted` with exit 11, its own failure domain next to blocked (7),
# ambiguous (8) and exited (10); nothing is sent to the pane. The orchestrator
# must pause the job (usage-pause.sh pause); never start another profile for
# exhaustion. --fallback is reserved for a `fallback` decision of
# role-recovery.sh (stall or blocked delegate).
#
# Record fields added to .claude/worktrees/workflow/issue-<n>/herdr/<ctx>.json:
#   role (the logical workflow role of --role, stored apart from agentName,
#         agentPaneId, agentKind and the context itself),
#   profile {profile, kind, model, mode, gates, commit, delegate, args,
#            exhausted, busy, prompt, fallback, fallbackOf} as Herdr resolved it (diagnostic: the
#            workflow reports and matches it, it derives no policy from it),
#   commit (self | orchestrator: the `commit` key of the profile actually
#           started, the fallback profile's when --fallback was used; default
#           self. herdr-result.sh collect reads it: orchestrator means the
#           agent leaves its work uncommitted for the orchestrator),
#   delegate (null | {agent, mode, args}: the delegated Claude-Code subagent
#             of the profile actually started, the fallback profile's when
#             --fallback was used; only a kind = claude profile has one. The
#             outer role hands the editing to it and keeps everything else),
#   resolvedBy ("issue-workflow.profiles": who resolved the runtime),
#   fallbackUsed (true when --fallback started this agent),
#   gatesEnforcedBy (claude-agent | profile:hooks | null),
#   adapter (claude-agent | none: the in-plugin adapter of this kind; `none`
#            with gatesEnforcedBy "profile:hooks" means the runtime's own hook
#            adapter, asserted by the profile),
#   gates (array: the gate ids of the role, roles.sh gates <role>),
#   agentName, agentPaneId, agentKind, argv (array), startedAt (a report older
#                  than this counts as missing; absent means prior behavior), agentStatus,
#   startupError (only when Herdr reported agent_not_ready or timeout),
#   lastPrompt {seq, marker, promptFile, sentAt, outcome, herdrResult,
#               observedAt}
#   lastAnswer {decision, keys, expect, at, statusAfter}
#   backgroundBusy {at, where, pattern, outputFile} (only while an idle/done
#                  agent's screen bottom matches the profile's `busy` pattern)
#   delegateLost {reason, at, where, outputFile} (only while an idle/done
#                  agent's screen bottom shows the lost-delegate marker)
#   reportPath, statusKey (only when the prompt file <ctx>.prompt.md held a
#                  `REPORT:` line at start: the report the role writes and
#                  the key of its final status line, roles.sh status-key;
#                  a start without one removes both)
#
# Environment:
#   CLAUDE_ISSUE_HERDR_PERMISSION_MODE    --permission-mode of the claude
#                                         adapter only (default acceptEdits)
#   CLAUDE_ISSUE_HERDR_START_TIMEOUT_MS   startup timeout, 3001..300000
#                                         (default 60000; --timeout wins)
#   CLAUDE_ISSUE_HERDR_SHELL_READY_MS     bound of start retries while Herdr
#                                         answers agent_pane_busy, 0..300000
#                                         (default 15000; 0 disables retries;
#                                         retry every 500 ms)
#   CLAUDE_ISSUE_HERDR_PROMPT_WAIT_MS     lifecycle wait of `prompt`,
#                                         5001..300000 (default 20000;
#                                         --wait-timeout wins)
#   CLAUDE_ISSUE_HERDR_WAIT_MS            one `wait` round, 1000..300000
#                                         (default 120000; --timeout wins)
#   CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS    grace of `wait` for a missing or
#                                         pending report of an idle/done
#                                         agent, 0..60000 (default 15000)
#   CLAUDE_ISSUE_HERDR_BUSY_POLL_MS       poll interval of `wait` while an
#                                         idle/done agent is busy, 100..60000
#                                         (default 5000)
#   CLAUDE_ISSUE_HERDR_BUSY_LINES         screen-bottom lines matched against
#                                         the profile's `busy` pattern,
#                                         positive integer (default 10)
#   CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS   pause between the key and the
#                                         re-read of `answer`, 0..60000
#                                         (default 2000)
#   CLAUDE_PLUGIN_ROOT                    when set, passed as --plugin-dir so
#                                         the fresh claude process loads this
#                                         plugin's agent definition and hooks
#   plus everything scripts/herdr.sh reads (CLAUDE_ISSUE_HERDR_BIN, _SESSION).
#
# Exit codes: 64 usage or invalid name/timeout/file/decision, unknown role,
# kind_override_removed, gates_unenforceable, profile_capability_missing,
# no_dialog_profile;
# 3 unknown_profile/no_fallback and 4 invalid_profile/config_missing from the
# profile resolver (passed through with the resolver's code in the message);
# 11 exhausted (the provider of the resolved profile reported no usage left;
# pause the job with usage-pause.sh pause, never start another profile);
# 2 precondition (not the main working tree, no context record, record
# without an agent); 4 agent_name_taken (the name lives in another pane);
# 5 stale context, no_pane, startup_blocked (agent_not_ready: the agent
# exists but waits at a startup dialog; inspect it with `herdr agent read
# <name>`), agent_mismatch, role_mismatch, busy, unresolved,
# expectation_mismatch, not_interactive; 6 startup_timeout, shell_not_ready
# (the pane's shell did not reach its prompt within CLAUDE_ISSUE_HERDR_SHELL_READY_MS);
# 7 blocked (or still blocked after an
# answer); 8 ambiguous delivery; 9 duplicate_prompt; 10 agent_gone/exited;
# 65 unexpected reply shape;
# 1/64/65/70 pass through from herdr.sh. startup_blocked and startup_timeout
# still write the agent fields so cleanup and inspection can find the agent;
# shell_not_ready and any other failed start leave the record without agent fields.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
herdr_sh="$script_dir/herdr.sh"
context_sh="$script_dir/herdr-context.sh"
# The canonical role ids and their validation (no provider knowledge).
source "$script_dir/roles.sh"
# load_settings_env: the verifier allowlist reads the project's CLAUDE_ISSUE_* keys.
source "$script_dir/config.sh"
# shellcheck source=usage-adapters.sh
source "$script_dir/usage-adapters.sh"

usage() {
  cat >&2 <<'USAGE'
usage: herdr-agent.sh start   <issue> <ctx> --role <role> [--fallback] [--timeout <ms>] [-- <agent args...>]
       herdr-agent.sh resolve <issue> <ctx>
       herdr-agent.sh prompt  <issue> <ctx> --file <path> [--wait-timeout <ms>]
       herdr-agent.sh wait    <issue> <ctx> [--timeout <ms>]
       herdr-agent.sh observe <issue> <ctx> [--lines <n>]
       herdr-agent.sh answer  <issue> <ctx> --decision approve|reject|cancel --expect <text> [--lines <n>]
       herdr-agent.sh resume  <issue> <ctx> [--lines <n>]

<ctx> is wp-<id>, single, or role-<short> for a workflow role that works in the
main working tree (its agent is named iw<issue>-<short>). <issue> is a positive
issue number or the literal `select` (only with the context role-sel), the
selection role that runs before an issue number exists.

<role> is one of the logical workflow roles (roles.sh list); it is required for
start and says nothing about the provider, model or execution mode: Herdr
resolves those from the role (herdr.sh profile resolve <role>). --fallback
starts the role on the fallback profile its profile names, only after a
`fallback` decision of role-recovery.sh (stall or blocked delegate),
and at most once per recovery chain. resume uses the profile's safe continue
policy and takes no --decision.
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
  if [[ $rc -eq 1 ]]; then load_reply_error; fi
}

load_reply_error() {
  local fields
  if ! fields="$(printf '%s' "$reply" | jq -r '[.error.code // "herdr_error", .error.message // ""] | @sh' 2>/dev/null)"; then
    reply_error_code="$(printf '%s' "$reply" | jq -r '.error.code // "herdr_error"')" || true
    reply_error_message="$(printf '%s' "$reply" | jq -r '.error.message // ""')" || true
    return 0
  fi
  fields="${fields%$'\r'}"
  eval "set -- $fields"
  reply_error_code="${1:-}"
  reply_error_message="${2:-}"
  trim_jq_newlines reply_error_code
  trim_jq_newlines reply_error_message
}
error_code() { printf '%s\n' "$reply_error_code"; }
error_message() { printf '%s\n' "$reply_error_message"; }

trim_jq_newlines() {
  local -n value="$1"
  while [[ "$value" == *$'\n' ]]; do value="${value%$'\n'}"; done
}

reply_extract() {
  local fields filter="$1"
  shift
  fields="$(printf '%s' "$reply" | jq -r "$@" "$filter | @sh" 2>/dev/null)" || return 1
  fields="${fields%$'\r'}"
  [[ -n "$fields" ]] || return 1
  eval "reply_fields=( $fields )"
  local field
  for field in "${!reply_fields[@]}"; do trim_jq_newlines "reply_fields[$field]"; done
}

pane_reply_text() {
  output_file="$workflow_dir/herdr/$ctx.output.txt"
  if ! printf '%s' "$1" | jq -r 'if .type == "pane_read" and (.read.text | type == "string") then .read.text else halt_error(1) end' 2>/dev/null | tr -d '\r' >"$output_file.tmp"; then
    rm -f "$output_file.tmp"
    return 1
  fi
}

command_name="${1:-}"
issue="${2:-}"
ctx="${3:-}"
[[ -n "$command_name" ]] || usage
[[ "$issue" =~ ^([1-9][0-9]*|select)$ ]] || usage
[[ "$ctx" =~ ^(wp-[a-z0-9]+(-[a-z0-9]+)*|single|role-[a-z]+(-[a-z]+)*)$ ]] || usage
# The literal issue `select` belongs to the selection role, which runs before an
# issue number exists; its workflow directory is .claude/worktrees/workflow/select/.
[[ "$issue" != select || "$ctx" == role-sel ]] || usage
shift 3

git_paths="$(git rev-parse --show-toplevel --git-dir --git-common-dir 2>/dev/null)" || fail 2 "not inside a git repository"
root="${git_paths%%$'\n'*}"
git_paths="${git_paths#*$'\n'}"
git_dir="${git_paths%%$'\n'*}"
git_common_dir="${git_paths#*$'\n'}"
[[ "$git_dir" == "$git_common_dir" ]] \
  || fail 2 "run herdr-agent.sh from the main working tree, not from a linked worktree"
cd "$root"
if [[ ! -v IW_HERDR_JQ_CHECKED || "$IW_HERDR_JQ_CHECKED" != "$PATH" ]]; then
  jq --version >/dev/null 2>&1 || fail 64 "jq is required by the Herdr scripts of the issue-workflow plugin"
  export IW_HERDR_JQ_CHECKED="$PATH"
fi

if [[ "$issue" == select ]]; then
  workflow_dir=".claude/worktrees/workflow/select"
else
  workflow_dir=".claude/worktrees/workflow/issue-$issue"
fi
record_file="$workflow_dir/herdr/$ctx.json"
# A role context names its agent after the role's short form (role-sel ->
# iw9-sel); a package or single context keeps the context itself (iw9-wp-a).
agent_name="iw$issue-${ctx#role-}"

# resolve_context: $record holds the live context record (herdr-context.sh
# resolve exits 2 without a record and 5 when Herdr no longer knows it).
resolve_context() {
  set +e
  record="$(bash "$context_sh" resolve "$issue" "$ctx")"
  rc=$?
  set -e
  [[ $rc -eq 0 ]] || fail "$rc" "context $ctx of issue $issue is not live (herdr-context.sh resolve exited $rc)"
  load_record_fields
}

record_fields_filter='[(.paneId // ""), .workspaceId, (.tabId // ""), (.role // ""), (.agentName // ""), (.agentPaneId // ""), (.agentKind // ""), (.statusKey // ""), (.reportPath // ""), .lastPrompt.seq, (.lastPrompt.outcome // ""), (.lastPrompt.marker // ""), (.profile.exhausted // ""), (.profile.busy // ""), (.profile.profile // ""), has("backgroundBusy"), ((.lastPrompt.seq // 0) + 1), (.startedAt // ""), has("delegateLost"), (.profile.prompt // "inline")] | @sh'

assign_record_fields() {
  local fields="$1"
  fields="${fields%$'\r'}"
  eval "set -- $fields"
  record_pane_id="${1:-}" record_workspace_id="${2:-}" record_tab_id="${3:-}" record_role="${4:-}"
  record_agent_name="${5:-}" record_agent_pane_id="${6:-}" record_agent_kind="${7:-}"
  record_status_field="${8:-}" record_report_path="${9:-}"
  if [[ $# -ge 9 ]]; then shift 9; else set --; fi
  record_last_seq="${1:-}" record_last_outcome="${2:-}" record_last_marker="${3:-}"
  record_exhausted="${4:-}" record_busy="${5:-}" record_profile_name="${6:-}"
  record_has_busy_state="${7:-false}" record_next_seq="${8:-}" record_started_at="${9:-}"
  shift 9
  record_has_delegate_lost="${1:-false}" record_prompt_mode="${2:-inline}"
  local field
  for field in record_pane_id record_workspace_id record_tab_id record_role record_agent_name record_agent_pane_id record_agent_kind record_status_field record_report_path record_last_seq record_last_outcome record_last_marker record_exhausted record_busy record_profile_name record_next_seq record_started_at record_prompt_mode; do
    trim_jq_newlines "$field"
  done
}

load_record_fields() {
  local fields
  fields="$(printf '%s' "$record" | jq -r "$record_fields_filter")"
  assign_record_fields "$fields"
}

# update_record <jq filter> [jq args...]: rewrites the record atomically and
# reloads $record.
update_record() {
  local filter="$1" line1 line2
  shift
  jq -r "($filter) | (tojson, ($record_fields_filter))" "$@" <"$record_file" >"$record_file.tmp" || return
  # @sh can contain embedded newlines; keep the complete second jq value.
  {
    IFS= read -r line1 || return
    IFS= read -r -d '' line2 || [[ -n "$line2" ]] || return
  } <"$record_file.tmp"
  line1="${line1%$'\r'}"
  line2="${line2%$'\n'}"
  line2="${line2%$'\r'}"
  printf '%s\n' "$line1" >"$record_file.tmp"
  mv "$record_file.tmp" "$record_file"
  record="$line1"
  assign_record_fields "$line2"
}

# prompt_report_path: the trimmed value of the last `REPORT:` line of the
# context's prompt file <workflow_dir>/herdr/<ctx>.prompt.md (empty when the
# file or the line is missing).
prompt_report_path() {
  local prompt_file="$workflow_dir/herdr/$ctx.prompt.md"
  [[ -f "$prompt_file" ]] || return 0
  local line found=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line//$'\r'/}"
    if [[ "$line" == REPORT:* ]]; then
      found="${line#REPORT:}"
      found="${found#"${found%%[![:space:]]*}"}"
      found="${found%"${found##*[![:space:]]}"}"
    fi
  done <"$prompt_file"
  [[ -z "$found" ]] || printf '%s\n' "$found"
}

# pane_of_context: prints the pane that hosts the agent: the recorded root pane
# or, when the context was opened without one, the only pane of the workspace.
pane_of_context() {
  local pane workspace_id tab_id panes count
  pane="$record_pane_id"
  if [[ -n "$pane" ]]; then
    printf '%s\n' "$pane"
    return 0
  fi
  workspace_id="$record_workspace_id"
  tab_id="$record_tab_id"
  herdr_call pane list --workspace "$workspace_id"
  [[ $rc -eq 0 ]] || fail 5 "no_pane: the record of $ctx has no pane and \`pane list --workspace $workspace_id\` failed: $reply_error_code: $reply_error_message"
  reply_extract '[if .type == "pane_list" and (.panes | type == "array") then "ok" else "bad" end, ([.panes[] | select(.pane_id | type == "string") | select($tab == "" or .tab_id == $tab)] | tojson)]' --arg tab "$tab_id" \
    || fail 65 "unexpected reply to \`pane list\`: $reply"
  [[ ${reply_fields[0]} == ok ]] || fail 65 "unexpected reply to \`pane list\`: $reply"
  panes="${reply_fields[1]}"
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

# claude_adapter_argv <role>: the native start arguments of the in-plugin
# adapter, NUL separated. This is the single place in the whole plugin that
# builds a runtime's own command-line arguments, and it exists only because
# agents/<role>.md is the adapter that installs the role's gates in that one
# runtime. It is reached only after the Herdr profile resolved the role to the
# kind this adapter belongs to; provider, model, execution mode and every other
# argument stay the profile's answer.
claude_adapter_argv() {
  local role="$1"
  printf '%s\0' --agent "issue-workflow:$role" \
    --permission-mode "${CLAUDE_ISSUE_HERDR_PERMISSION_MODE:-acceptEdits}"
  [[ -z "${CLAUDE_PLUGIN_ROOT:-}" ]] || printf '%s\0' --plugin-dir "$CLAUDE_PLUGIN_ROOT"
  # The verifier runs unattended: --chrome connects the claude-in-chrome server
  # in the fresh process, and the allowlist names exactly what an attempt
  # needs — that one browser server, the project's complete verification
  # command, its parallel variant CLAUDE_ISSUE_VERIFY_PARALLEL_CMD when one is
  # configured, and the command prefixes of CLAUDE_ISSUE_VERIFIER_BASH_ALLOW
  # (`;` separated, written by /issue-workflow:setup). The browser part
  # (--chrome and the chrome rule) is left out only when `browser-capability.sh
  # classification <issue>` says `no` (plan.md `BROWSER_REQUIRED: no`), so a
  # non-UI verification has no Chrome startup; yes, missing, malformed or a
  # failed classification keep it. The verification-command rules stay for
  # every attempt. It is no bypass: every other tool and command keeps the
  # permission mode above, and the browser extension keeps its own site access.
  [[ "$role" == acceptance-verifier ]] || return 0
  local rule browser=""
  local -a rules=()
  [[ ! "$issue" =~ ^[1-9][0-9]*$ ]] \
    || browser="$(bash "$script_dir/browser-capability.sh" classification "$issue" </dev/null 2>/dev/null)" \
    || browser=""
  [[ "$browser" == no ]] || rules+=('mcp__claude-in-chrome__*')
  load_settings_env CLAUDE_ISSUE_VERIFY_CMD CLAUDE_ISSUE_VERIFY_PARALLEL_CMD CLAUDE_ISSUE_VERIFIER_BASH_ALLOW
  [[ -z "${CLAUDE_ISSUE_VERIFY_CMD:-}" ]] || rules+=("Bash($CLAUDE_ISSUE_VERIFY_CMD)")
  [[ -z "${CLAUDE_ISSUE_VERIFY_PARALLEL_CMD:-}" ]] || rules+=("Bash($CLAUDE_ISSUE_VERIFY_PARALLEL_CMD)")
  while IFS= read -r -d ';' rule; do
    rule="${rule#"${rule%%[![:space:]]*}"}"
    rule="${rule%"${rule##*[![:space:]]}"}"
    [[ -z "$rule" ]] || rules+=("Bash($rule)")
  done <<<"${CLAUDE_ISSUE_VERIFIER_BASH_ALLOW:-};"
  [[ "$browser" == no ]] || printf '%s\0' --chrome
  [[ ${#rules[@]} -eq 0 ]] || printf '%s\0' --allowedTools "${rules[@]}"
}

cmd_start() {
  local timeout_ms="${CLAUDE_ISSUE_HERDR_START_TIMEOUT_MS:-60000}" role="" kind pane existing existing_pane recorded_role
  local adapter gates gates_json profile_gates use_fallback=false profile_json profile_rc profile_record adapter_arg
  local resolved_by="issue-workflow.profiles" fallback_used=false gates_enforced_json=null profile_arg
  local -a agent_args=() argv=() start_args=() profile_args=() resolve_args=() record_args=()
  local report_path report_status_field
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --role)
        [[ $# -ge 2 ]] || usage
        role="$2"
        shift 2
        ;;
      --role=*)
        role="${1#--role=}"
        shift
        ;;
      --fallback)
        use_fallback=true
        fallback_used=true
        shift
        ;;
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
  local shell_ready_ms="${CLAUDE_ISSUE_HERDR_SHELL_READY_MS:-15000}"
  validate_ms CLAUDE_ISSUE_HERDR_SHELL_READY_MS "$shell_ready_ms" 0 300000
  [[ "$agent_name" =~ ^[a-z][a-z0-9_-]{0,31}$ ]] \
    || fail 64 "agent name '$agent_name' must match [a-z][a-z0-9_-]{0,31}; use a shorter package id"
  # The role is decided before anything is called or written: an unknown role
  # never reaches Herdr and never lands in a record.
  [[ -n "$role" ]] || fail 64 "start requires --role <role>; known workflow roles: ${ISSUE_WORKFLOW_ROLES[*]}"
  require_role "$role"
  # The runtime of the role is Herdr's answer, never this script's: kind, model,
  # execution mode and the native start arguments all come from the profile and
  # are resolved before the first Herdr call of the start and before any record
  # write. There is no default kind to fall back to, so the removed override is
  # refused instead of ignored.
  [[ -z "${CLAUDE_ISSUE_HERDR_AGENT_KIND+x}" ]] \
    || fail 64 "kind_override_removed: CLAUDE_ISSUE_HERDR_AGENT_KIND is set, but the agent kind of a role is resolved by the Herdr plugin $resolved_by; unset the variable and configure the role's profile there"
  resolve_args=(profile resolve "$role")
  [[ "$use_fallback" == false ]] || resolve_args+=(--fallback)
  set +e
  profile_json="$(bash "$herdr_sh" "${resolve_args[@]}")"
  profile_rc=$?
  set -e
  case "$profile_rc" in
    0) ;;
    3 | 4)
      fail "$profile_rc" "$(printf '%s' "$profile_json" | jq -r '.error.code // "profile_error"'): Herdr resolves no runtime for role '$role'$([[ "$use_fallback" == true ]] && printf ' (--fallback)' || true); $(printf '%s' "$profile_json" | jq -r '.error.message // ""')"
      ;;
    *) exit "$profile_rc" ;;
  esac
  kind="$(printf '%s' "$profile_json" | jq -r '.kind')"
  [[ "$kind" =~ ^[a-z][a-z0-9_-]*$ ]] || fail 65 "the profile of role '$role' resolved to the invalid agent kind '$kind'"
  while IFS= read -r -d '' profile_arg; do
    profile_args+=("$profile_arg")
  done < <(printf '%s' "$profile_json" | jq -j '.args[] + "\u0000"')
  profile_record="$(printf '%s' "$profile_json" \
    | jq -c '{profile, kind, model, mode, gates, commit: (.commit // "self"), delegate: (.delegate // null), args, exhausted, busy: (.busy // null), prompt: (.prompt // "inline"), fallback, fallbackOf}' | tr -d '\r')"
  # The gates of the role (scripts/roles.sh) are the mechanical checkers its
  # contract relies on. Something must install them in the runtime, and this
  # script starts a gated role only when it can name that something: kind
  # claude has the in-plugin adapter (the agent frontmatter of agents/<role>.md,
  # loaded through --agent), any other kind has the profile's `gates = hooks`
  # assertion and nothing else. Unconfirmed gates refuse the start before Herdr
  # is called instead of running the role unguarded.
  gates="$(role_gates "$role")"
  if [[ -z "$gates" ]]; then
    gates_json='[]'
  else
    gates_json="[$(printf '"%s",' $gates)"
    gates_json="${gates_json%,}]"
  fi
  if [[ "$kind" == "claude" ]]; then
    # Claude Code adapter: the wrapper agents/<role>.md carries the frontmatter
    # that installs the role's gates as PreToolUse hooks, and its body is the
    # portable contract (roles/<role>.md) byte for byte.
    adapter="claude-agent"
    gates_enforced_json='"claude-agent"'
    while IFS= read -r -d '' adapter_arg; do
      argv+=("$adapter_arg")
    done < <(claude_adapter_argv "$role")
  else
    # No in-plugin adapter for this kind. The profile's `gates = hooks` is the
    # machine owner's assertion that the runtime installs the checkers of
    # scripts/hooks/ itself (its hook adapter is installed and trusted there);
    # this script cannot verify that from the outside, but it can refuse to
    # start a gated role without it.
    adapter="none"
    gates_enforced_json=null
    if [[ -n "$gates" ]]; then
      profile_gates="$(printf '%s' "$profile_json" | jq -r '.gates // empty' | tr -d '\r')"
      [[ "$profile_gates" == "hooks" ]] \
        || fail 64 "gates_unenforceable: role '$role' needs the gates ($gates) enforced mechanically, and nothing confirms that agent kind $kind installs them; install the gate hook adapter the Herdr profile plugin ships for that kind, trust its hooks once in that runtime, then assert it in the role's profile with 'gates = hooks' — or run the role on a kind whose adapter this plugin ships (scripts/hooks/*.sh also run standalone: --command '<cmd>', --path '<file>')"
      gates_enforced_json='"profile:hooks"'
    fi
  fi
  # Adapter arguments first, then what Herdr's profile resolved, then the
  # caller's own: the runtime's own contract, the owner's configuration, the
  # call site — in that order and never mixed.
  argv+=(${profile_args[@]+"${profile_args[@]}"})
  argv+=("${agent_args[@]}")
  # The report the role writes its final status line into (the last REPORT:
  # line of the prompt file the orchestrator wrote before start) and the
  # role's status key: `wait` settles only on a final status in that report.
  report_path="$(prompt_report_path)"
  report_status_field="$(role_status_key "$role")"
  record_args=(--argjson profile "$profile_record" --arg resolvedBy "$resolved_by"
    --argjson fallbackUsed "$fallback_used" --argjson gatesEnforcedBy "$gates_enforced_json"
    --arg reportPath "$report_path" --arg statusKey "$report_status_field")

  resolve_context
  pane="$(pane_of_context)"

  # A live agent of that name: ours when it sits in the context's pane, a
  # collision anywhere else. Names are unique per server, so starting again
  # would fail or, worse, address a stranger.
  herdr_call agent list
  [[ $rc -eq 0 ]] || fail 1 "agent list failed: $reply_error_code: $reply_error_message"
  reply_extract '[if .type == "agent_list" and (.agents | type == "array") then "ok" else "bad" end, ([.agents[] | select(.name == $name)] | first // empty | tojson)]' --arg name "$agent_name" \
    || fail 65 "unexpected reply to \`agent list\`: $reply"
  [[ ${reply_fields[0]} == ok ]] || fail 65 "unexpected reply to \`agent list\`: $reply"
  existing="${reply_fields[1]:-}"
  if [[ -n "$existing" ]]; then
    existing_pane="$(printf '%s' "$existing" | jq -r '.pane_id // ""')"
    [[ "$existing_pane" == "$pane" ]] \
      || fail 4 "agent_name_taken: an agent named $agent_name already runs in pane $existing_pane, not in pane $pane of $ctx"
    recorded_role="$record_role"
    [[ -z "$recorded_role" || "$recorded_role" == "$role" ]] \
      || fail 5 "role_mismatch: the agent $agent_name of $ctx was started for role $recorded_role, not for $role; close the context or start the other role in its own context"
    update_record '. + {role: $role, agentName: $name, agentPaneId: $pane, agentKind: (.agentKind // $kind), adapter: $adapter, gates: $gates, profile: $profile, commit: ($profile.commit // "self"), delegate: $profile.delegate, resolvedBy: $resolvedBy, fallbackUsed: $fallbackUsed, gatesEnforcedBy: $gatesEnforcedBy, argv: (.argv // $ARGS.positional), startedAt: (.startedAt // $now), agentStatus: $status} | del(.startupError, .delegateLost) | (if $reportPath != "" and $statusKey != "" then .reportPath = $reportPath | .statusKey = $statusKey else del(.reportPath, .statusKey) end)' \
      --arg role "$role" --arg adapter "$adapter" --argjson gates "$gates_json" --arg name "$agent_name" --arg pane "$pane" --arg kind "$kind" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --arg status "$(printf '%s' "$existing" | jq -r '.agent_status // "unknown"')" "${record_args[@]}" --args -- "${argv[@]}"
    jq -cn --argjson agent "$existing" --argjson record "$record" '{alreadyStarted: true, agent: $agent, record: $record}' | tr -d '\r'
    return 0
  fi

  start_args=(agent start "$agent_name" --kind "$kind" --pane "$pane" --timeout "$timeout_ms")
  if [[ ${#argv[@]} -gt 0 ]]; then
    start_args+=(-- "${argv[@]}")
  fi
  local spent=0 step shell_ready_poll_ms=500
  herdr_call "${start_args[@]}"
  while [[ $rc -eq 1 && "$reply_error_code" == agent_pane_busy ]] && ((spent < shell_ready_ms)); do
    step=$((shell_ready_ms - spent))
    ((step <= shell_ready_poll_ms)) || step=$shell_ready_poll_ms
    sleep "$(printf '%d.%03d' $((step / 1000)) $((step % 1000)))"
    spent=$((spent + step))
    herdr_call "${start_args[@]}"
  done
  if [[ $rc -eq 0 ]]; then
    reply_extract '[if .type == "agent_started" and (.agent.pane_id | type == "string") then "ok" else "bad" end, (.agent | tojson)]' \
      || fail 65 "unexpected reply to \`agent start\`: $reply"
    [[ ${reply_fields[0]} == ok ]] || fail 65 "unexpected reply to \`agent start\`: $reply"
    update_record '. + {role: $role, agentName: $name, agentPaneId: $agent.pane_id, agentKind: $kind, adapter: $adapter, gates: $gates, profile: $profile, commit: ($profile.commit // "self"), delegate: $profile.delegate, resolvedBy: $resolvedBy, fallbackUsed: $fallbackUsed, gatesEnforcedBy: $gatesEnforcedBy, argv: $ARGS.positional, startedAt: $now, agentStatus: ($agent.agent_status // "unknown")} | del(.startupError, .delegateLost, .usageResume, .exhausted) | (if $reportPath != "" and $statusKey != "" then .reportPath = $reportPath | .statusKey = $statusKey else del(.reportPath, .statusKey) end)' \
      --arg role "$role" --arg adapter "$adapter" --argjson gates "$gates_json" --arg name "$agent_name" --arg kind "$kind" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --argjson agent "${reply_fields[1]}" "${record_args[@]}" --args -- "${argv[@]}"
    jq -cn --argjson agent "${reply_fields[1]}" --argjson record "$record" \
      '{alreadyStarted: false, agent: $agent, record: $record}' | tr -d '\r'
    return 0
  fi
  case "$reply_error_code" in
    agent_not_ready)
      update_record '. + {role: $role, agentName: $name, agentPaneId: $pane, agentKind: $kind, adapter: $adapter, gates: $gates, profile: $profile, commit: ($profile.commit // "self"), delegate: $profile.delegate, resolvedBy: $resolvedBy, fallbackUsed: $fallbackUsed, gatesEnforcedBy: $gatesEnforcedBy, argv: $ARGS.positional, startedAt: $now, agentStatus: "blocked", startupError: "agent_not_ready"} | del(.delegateLost, .usageResume, .exhausted) | (if $reportPath != "" and $statusKey != "" then .reportPath = $reportPath | .statusKey = $statusKey else del(.reportPath, .statusKey) end)' \
        --arg role "$role" --arg adapter "$adapter" --argjson gates "$gates_json" --arg name "$agent_name" --arg pane "$pane" --arg kind "$kind" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${record_args[@]}" --args -- "${argv[@]}"
      recorded_name="$agent_name"
      agent_status=blocked
      check_exhausted startup
      fail 5 "startup_blocked: $agent_name is waiting at a dialog during startup in pane $pane ($reply_error_message); inspect it with \`herdr agent read $agent_name\` and ask the user before answering"
      ;;
    timeout)
      update_record '. + {role: $role, agentName: $name, agentPaneId: $pane, agentKind: $kind, adapter: $adapter, gates: $gates, profile: $profile, commit: ($profile.commit // "self"), delegate: $profile.delegate, resolvedBy: $resolvedBy, fallbackUsed: $fallbackUsed, gatesEnforcedBy: $gatesEnforcedBy, argv: $ARGS.positional, startedAt: $now, agentStatus: "unknown", startupError: "timeout"} | del(.delegateLost, .usageResume, .exhausted) | (if $reportPath != "" and $statusKey != "" then .reportPath = $reportPath | .statusKey = $statusKey else del(.reportPath, .statusKey) end)' \
        --arg role "$role" --arg adapter "$adapter" --argjson gates "$gates_json" --arg name "$agent_name" --arg pane "$pane" --arg kind "$kind" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${record_args[@]}" --args -- "${argv[@]}"
      recorded_name="$agent_name"
      agent_status=unknown
      check_exhausted startup
      fail 6 "startup_timeout: Herdr did not detect a ready $kind agent in pane $pane within ${timeout_ms} ms ($reply_error_message); inspect the pane with \`herdr agent read $agent_name\` or \`herdr pane read $pane\` before starting again"
      ;;
    agent_pane_busy)
      fail 6 "shell_not_ready: the shell of pane $pane did not reach its interactive prompt within ${shell_ready_ms} ms (Herdr: agent_pane_busy: $reply_error_message); inspect it with \`herdr pane read $pane\`, then close and reopen the context before starting again"
      ;;
    *)
      fail 1 "agent start of $agent_name in pane $pane failed: $reply_error_code: $reply_error_message"
      ;;
  esac
}

# load_agent_record: $record, $recorded_name and $recorded_pane from the
# record file, without any Herdr call (2 when there is no record or no agent).
load_agent_record() {
  [[ -f "$record_file" ]] || fail 2 "no context record for issue $issue/$ctx ($record_file); run herdr-context.sh open first"
  record="$(<"$record_file")"
  load_record_fields
  recorded_name="$record_agent_name"
  recorded_pane="$record_agent_pane_id"
  [[ -n "$recorded_name" && -n "$recorded_pane" ]] || fail 2 "context $ctx of issue $issue has no started agent; run herdr-agent.sh start first"
}

# resolve_agent: load_agent_record plus a fresh `agent get` cross-checked by
# name and pane; $agent_status holds the current status. 10 when Herdr no
# longer knows the agent, 5 when the pane holds another agent.
resolve_agent() {
  local pane name
  load_agent_record
  herdr_call agent get "$recorded_name"
  if [[ $rc -ne 0 ]]; then
    case "$reply_error_code" in
      not_found | agent_not_found) fail 10 "agent_gone: Herdr no longer knows agent $recorded_name of $ctx ($reply_error_message); start it again" ;;
      *) fail 1 "agent get $recorded_name failed: $reply_error_code: $reply_error_message" ;;
    esac
  fi
  reply_extract '[if .type == "agent_info" and (.agent.pane_id | type == "string") then "ok" else "bad" end, .agent.pane_id, (.agent.name // ""), (.agent.agent_status // "unknown")]' \
    || fail 65 "unexpected reply to \`agent get\`: $reply"
  [[ ${reply_fields[0]} == ok ]] || fail 65 "unexpected reply to \`agent get\`: $reply"
  pane="${reply_fields[1]}"
  name="${reply_fields[2]}"
  agent_status="${reply_fields[3]}"
  [[ "$pane" == "$recorded_pane" && "$name" == "$recorded_name" ]] \
    || fail 5 "agent_mismatch: Herdr reports agent '$name' in pane $pane, the record of $ctx expects $recorded_name in pane $recorded_pane; the pane was reused or the agent replaced"
}

cmd_resolve() {
  [[ $# -eq 0 ]] || usage
  resolve_agent
  jq -cn --arg name "$recorded_name" --arg pane "$recorded_pane" --arg status "$agent_status" --argjson record "$record" \
    '{agentName: $name, paneId: $pane, status: $status, record: $record}' | tr -d '\r'
}

now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# validate_ms <what> <value> <min> <max>
validate_ms() {
  [[ "$2" =~ ^[0-9]+$ && "$2" -ge "$3" && "$2" -le "$4" ]] \
    || fail 64 "$1 must be an integer of milliseconds between $3 and $4, got '$2'"
}

# emit_outcome <outcome> <status> <reason> [extra jq object]: one JSON line on stdout.
emit_outcome() {
  jq -cn --arg outcome "$1" --arg status "$2" --arg reason "$3" --argjson extra "${4:-{\}}" \
    '{outcome: $outcome, status: $status, reason: $reason} + $extra' | tr -d '\r'
}

# --- provider exhaustion ---------------------------------------------------
# The pattern is Herdr's, not this script's: it comes from the `exhausted` key
# of the profile the role was started with and lives in the record. Without a
# pattern no pane is read and no exhaustion exists; with one, a match is the
# outcome `exhausted` (exit 11) and nothing is ever sent to the pane.
exhaustion_pattern() { printf '%s\n' "$record_exhausted"; }

# read_pane_soft <lines> [source]: like read_pane, but a Herdr failure only returns
# non-zero instead of ending the script — an exhaustion check must never turn a
# diagnosis into a new failure.
read_pane_soft() {
  local soft_reply soft_rc
  set +e
  soft_reply="$(bash "$herdr_sh" call agent read "$recorded_name" --source "${2:-recent-unwrapped}" --lines "$1" 2>/dev/null)"
  soft_rc=$?
  set -e
  pane_read_done=1
  pane_read_failed=1
  text="" tail=""
  [[ $soft_rc -eq 0 ]] || return 1
  pane_reply_text "$soft_reply" || return 1
  mv "$output_file.tmp" "$output_file"
  text="$(cat "$output_file")"
  tail="$(printf '%s\n' "$text" | tail -n 20)"
  pane_read_failed=0
  return 0
}

# pane_read_done: 1 once read_pane or read_pane_soft holds a fresh read in
# $text/$tail for the current agent state, so exhaustion, lost-delegate and busy checks share
# one pane read. Every caller that re-resolves the agent resets it to 0.
pane_read_done=0
pane_read_failed=0

# check_exhausted <where> [pane-already-read]: exits 11 when the pane tail, or
# after a usage resume the text that is new since then, matches the pattern.
# The caller passes a second argument when $tail already holds a fresh read.
check_exhausted() {
  local pattern marker prompt_marker known match_tail where="$1" reuse="${2:-}"
  pattern="$(exhaustion_pattern)"
  [[ -n "$pattern" ]] || return 0
  if [[ -z "$reuse" && "$pane_read_done" != 1 ]]; then
    read_pane_soft 200 || return 0
  fi
  match_tail="$tail"
  marker="$(printf '%s' "$record" | jq -r '.usageResume.marker // empty' | tr -d '\r')"
  if [[ -n "$marker" ]]; then
    # A missing marker has scrolled out: the complete read is newer.
    match_tail="$text"
    if [[ "$text" == *"$marker"* ]]; then
      # ## removes through the last literal marker, including older limit text.
      match_tail="${text##*"$marker"}"
    else
      known="$(printf '%s' "$record" | jq -c '.usageResume.known // []' | tr -d '\r')"
      # A prompt sent since the resume separates old from new text as well.
      prompt_marker="$(printf '%s' "$record" | jq -r 'if .usageResume.lastSeq != null and (.lastPrompt.seq // 0) > .usageResume.lastSeq then .lastPrompt.marker // empty else empty end' | tr -d '\r')"
      if [[ -n "$prompt_marker" && "$text" == *"$prompt_marker"* ]]; then
        match_tail="${text##*"$prompt_marker"}"
      elif [[ "$known" != '[]' ]]; then
        match_tail="$(usage_strip_known "$text" "$pattern" "$known")"
      fi
    fi
  fi
  if ! grep -Eq -- "$pattern" <<<"$match_tail"; then
    # Known lines that scrolled out must not hide an equal message after this prompt.
    if [[ "$where" == prompt && -n "${known:-}" && "$known" != '[]' ]]; then
      update_record '.usageResume.known = $known' --argjson known "$(usage_known_limits "$text" "$pattern")"
    fi
    return 0
  fi
  update_record '.agentStatus = $status | .exhausted = {at: $now, where: $where, pattern: $pattern, outputFile: $file}' \
    --arg status "${agent_status:-unknown}" --arg now "$(now)" --arg where "$where" --arg pattern "$pattern" --arg file "$output_file"
  emit_outcome exhausted "${agent_status:-unknown}" \
    "the pane of $recorded_name matches the exhaustion pattern of its profile ($where): the provider reports no usage left; nothing was sent — pause the job (usage-pause.sh pause); never start another profile" \
    "$(jq -cn --arg file "$output_file" --arg tail "$tail" --arg profile "$record_profile_name" \
      '{outputFile: $file, tail: $tail, profile: $profile}' | tr -d '\r')"
  exit 11
}

# --- busy panes (profile `busy`) --------------------------------------------
# An agent can end its turn (idle/done) while a detached shell or task it
# started still runs; its result is then still missing. The text that shows it
# is Herdr's, not this script's: it comes from the `busy` key of the profile
# the role was started with. Without a pattern no pane is read and nothing is
# ever busy; with one, an idle/done agent whose screen bottom (the last
# CLAUDE_ISSUE_HERDR_BUSY_LINES lines, never older scrollback) matches it is
# reported `working`, never `settled`.
busy_pattern() { printf '%s\n' "$record_busy"; }

# busy_reason: the reason of a `working` outcome for a busy idle/done agent.
busy_reason() {
  printf 'the agent is %s but its pane shows a still running detached shell/task (profile `busy` pattern); its result is still missing — wait again' "${agent_status:-unknown}"
}

# clear_busy: removes .backgroundBusy from the record when it is there.
clear_busy() {
  if [[ "$record_has_busy_state" == true ]]; then
    update_record 'del(.backgroundBusy)'
  fi
}

# check_busy <where> [pane-already-read]: returns 0 (busy) only when the
# profile has a `busy` pattern, $agent_status is idle|done and the last
# CLAUDE_ISSUE_HERDR_BUSY_LINES lines of the pane read match it; records
# .backgroundBusy then and removes it otherwise. The pane is read (soft, a
# failed read counts as not busy) unless the caller passes a second argument
# or pane_read_done says $text is already fresh.
check_busy() {
  local pattern where="$1" reuse="${2:-}" lines bottom
  pattern="$(busy_pattern)"
  [[ -n "$pattern" ]] || return 1
  case "${agent_status:-}" in
    idle | done) ;;
    *)
      clear_busy
      return 1
      ;;
  esac
  lines="${CLAUDE_ISSUE_HERDR_BUSY_LINES:-10}"
  [[ "$lines" =~ ^[1-9][0-9]*$ ]] || fail 64 "CLAUDE_ISSUE_HERDR_BUSY_LINES must be a positive integer, got '$lines'"
  if [[ -z "$reuse" && "$pane_read_done" != 1 ]]; then
    if ! read_pane_soft 200; then
      clear_busy
      return 1
    fi
  fi
  if [[ "$pane_read_failed" == 1 ]]; then clear_busy; return 1; fi
  bottom="$(printf '%s\n' "$text" | tail -n "$lines")"
  if grep -Eq -- "$pattern" <<<"$bottom"; then
    update_record '.backgroundBusy = {at: $now, where: $where, pattern: $pattern, outputFile: $file}' \
      --arg now "$(now)" --arg where "$where" --arg pattern "$pattern" --arg file "$output_file"
    return 0
  fi
  clear_busy
  return 1
}

# --- lost delegates --------------------------------------------------------
delegate_lost_pattern() { printf '%s\n' 'Background agent .*didn.{1,3}t finish before the previous session ended'; }

delegate_lost_reason() {
  printf "delegate_lost: the agent is %s and its pane shows that a background agent didn't finish before the previous session ended; the delegate is gone and no result will come — collect and continue (evidence still required)" "${agent_status:-unknown}"
}

clear_delegate_lost() {
  if [[ "$record_has_delegate_lost" == true ]]; then
    update_record 'del(.delegateLost)'
  fi
}

# check_delegate_lost <where> [pane-already-read]: a failed soft read is not lost.
check_delegate_lost() {
  local where="$1" reuse="${2:-}" lines bottom
  case "${agent_status:-}" in
    idle | done) ;;
    *) clear_delegate_lost; return 1 ;;
  esac
  lines="${CLAUDE_ISSUE_HERDR_BUSY_LINES:-10}"
  [[ "$lines" =~ ^[1-9][0-9]*$ ]] || fail 64 "CLAUDE_ISSUE_HERDR_BUSY_LINES must be a positive integer, got '$lines'"
  if [[ -z "$reuse" && "$pane_read_done" != 1 ]]; then
    if ! read_pane_soft 200; then
      clear_delegate_lost
      return 1
    fi
  fi
  if [[ "$pane_read_failed" == 1 ]]; then clear_delegate_lost; return 1; fi
  bottom="$(printf '%s\n' "$text" | tail -n "$lines")"
  if grep -Eq -- "$(delegate_lost_pattern)" <<<"$bottom"; then
    update_record '.delegateLost = {reason: "delegate_lost", at: $now, where: $where, outputFile: $file}' \
      --arg now "$(now)" --arg where "$where" --arg file "$output_file"
    return 0
  fi
  clear_delegate_lost
  return 1
}

# set_prompt_outcome <outcome> <herdr result>: records how the last prompt ended.
set_prompt_outcome() {
  update_record '.lastPrompt.outcome = $outcome | .lastPrompt.herdrResult = $result | .agentStatus = $status' \
    --arg outcome "$1" --arg result "$2" --arg status "$agent_status"
}

cmd_prompt() {
  local file="" wait_ms="${CLAUDE_ISSUE_HERDR_PROMPT_WAIT_MS:-20000}" prompt_text seq marker last_outcome
  local prompt_out prompt_err
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --file)
        [[ $# -ge 2 ]] || usage
        file="$2"
        shift 2
        ;;
      --file=*)
        file="${1#--file=}"
        shift
        ;;
      --wait-timeout)
        [[ $# -ge 2 ]] || usage
        wait_ms="$2"
        shift 2
        ;;
      --wait-timeout=*)
        wait_ms="${1#--wait-timeout=}"
        shift
        ;;
      *) usage ;;
    esac
  done
  [[ -n "$file" ]] || usage
  validate_ms "prompt wait timeout" "$wait_ms" 5001 300000
  [[ -f "$file" ]] || fail 64 "prompt file '$file' does not exist"
  # Not $text: check_exhausted reads the pane into the global $text, which
  # would replace the prompt with the agent's screen (#434).
  prompt_text="$(tr -d '\r' <"$file")"
  [[ -n "${prompt_text//[[:space:]]/}" ]] || fail 64 "prompt file '$file' is empty"

  # The duplicate guard reads only the record: an unresolved previous prompt
  # is never resent, and no Herdr call happens before the guard.
  load_agent_record
  last_outcome="$record_last_outcome"
  case "$last_outcome" in
    pending | ambiguous | unresolved)
      fail 9 "duplicate_prompt: the previous prompt #$record_last_seq of $ctx is $last_outcome; run \`herdr-agent.sh observe $issue $ctx\` to decide whether it was delivered before prompting again"
      ;;
  esac

  resolve_agent
  # Before anything is sent: a provider that ran out of usage gets no prompt.
  check_exhausted prompt
  case "$agent_status" in
    idle | done) ;;
    blocked)
      update_record '.agentStatus = $status' --arg status "$agent_status"
      emit_outcome blocked "$agent_status" "the agent is waiting at a dialog; nothing was sent — inspect it with observe and ask the user"
      exit 7
      ;;
    working)
      update_record '.agentStatus = $status' --arg status "$agent_status"
      emit_outcome busy "$agent_status" "the agent is still working; nothing was sent — wait for it to settle"
      exit 5
      ;;
    *)
      update_record '.agentStatus = $status' --arg status "$agent_status"
      emit_outcome unresolved "$agent_status" "the agent state is unknown; nothing was sent — run observe"
      exit 5
      ;;
  esac

  seq="$record_next_seq"
  marker="<!-- iw-delivery $issue/$ctx/$seq -->"
  if [[ "$record_prompt_mode" == file ]]; then
    # Profile key `prompt = file`: some runtimes corrupt a long multi-line first prompt
    # (typed, not pasted, while their TUI is still starting). Send one line naming the file.
    prompt_text="Your complete task input is the file $file - read it fully and follow it exactly. $marker"
  else
    prompt_text="$prompt_text"$'\n'"$marker"
  fi
  update_record '.lastPrompt = {seq: ($seq | tonumber), marker: $marker, promptFile: $file, sentAt: $now, outcome: "pending"}' \
    --arg seq "$seq" --arg marker "$marker" --arg file "$file" --arg now "$(now)"

  # The boundary exit codes other than 0/1 (65 malformed, 70 unexpected exit)
  # leave the delivery unknown: record ambiguous, then pass the code through.
  set +e
  reply="$(bash "$herdr_sh" call agent prompt "$recorded_name" "$prompt_text" --wait --timeout "$wait_ms")"
  rc=$?
  set -e
  case "$rc" in
    0 | 1) ;;
    *)
      set_prompt_outcome ambiguous "boundary_exit_$rc"
      fail "$rc" "agent prompt of $ctx ended with herdr.sh exit $rc; the delivery of prompt #$seq is unknown — run observe before prompting again"
      ;;
  esac
  local extra
  extra="$(jq -cn --arg seq "$seq" --arg marker "$marker" '{seq: ($seq | tonumber), marker: $marker}')"
  if [[ $rc -eq 0 ]]; then
    if ! reply_extract '[if .type == "agent_prompted" and (.agent | type == "object") then "ok" else "bad" end, (.agent.agent_status // "unknown")]' || [[ ${reply_fields[0]:-} != ok ]]; then
      set_prompt_outcome ambiguous unexpected_reply
      fail 65 "unexpected reply to \`agent prompt\`: $reply"
    fi
    agent_status="${reply_fields[1]}"
    set_prompt_outcome delivered agent_prompted
    extra="$(printf '%s' "$extra" | jq -c '. + {recorded: "delivered"}')"
    case "$agent_status" in
      idle | done)
        # The pane read of the exhaustion check predates the prompt: re-read.
        pane_read_done=0
        if check_busy prompt; then
          emit_outcome working "$agent_status" "the prompt was submitted; $(busy_reason)" "$extra"
          return 0
        fi
        emit_outcome settled "$agent_status" "the lifecycle wait returned $agent_status — evidence (report, worktree) still required, this proves nothing about the work" "$extra"
        return 0
        ;;
      working)
        emit_outcome working "$agent_status" "the prompt was submitted and the agent is still working; continue with wait" "$extra"
        return 0
        ;;
      blocked)
        emit_outcome blocked "$agent_status" "the prompt was submitted and the agent now waits at a dialog; inspect it with observe and ask the user" "$extra"
        exit 7
        ;;
      *)
        emit_outcome unresolved "$agent_status" "the prompt was submitted but the agent state is $agent_status; run observe" "$extra"
        exit 5
        ;;
    esac
  fi
  local code
  load_reply_error
  code="$reply_error_code"
  case "$code" in
    agent_blocked)
      agent_status=blocked
      set_prompt_outcome not_delivered "$code"
      emit_outcome blocked blocked "Herdr rejected the prompt because the agent waits at a dialog; nothing was sent ($reply_error_message)" "$(printf '%s' "$extra" | jq -c '. + {recorded: "not_delivered"}')"
      exit 7
      ;;
    agent_prompt_stalled)
      agent_status=unknown
      set_prompt_outcome ambiguous "$code"
      emit_outcome ambiguous unknown "no agent activity within Herdr's stall window; the text may or may not have been delivered ($reply_error_message) — run observe, never resend blindly" "$(printf '%s' "$extra" | jq -c '. + {recorded: "ambiguous"}')"
      exit 8
      ;;
    timeout)
      agent_status=working
      set_prompt_outcome delivered "$code"
      emit_outcome working working "the prompt was submitted and activity was observed, but no settled state within ${wait_ms} ms; continue with wait ($reply_error_message)" "$(printf '%s' "$extra" | jq -c '. + {recorded: "delivered"}')"
      return 0
      ;;
    not_found | agent_not_found)
      agent_status=unknown
      set_prompt_outcome not_delivered "$code"
      emit_outcome exited unknown "Herdr no longer knows agent $recorded_name; nothing was sent ($reply_error_message)" "$(printf '%s' "$extra" | jq -c '. + {recorded: "not_delivered"}')"
      exit 10
      ;;
    *)
      agent_status=unknown
      set_prompt_outcome ambiguous "$code"
      fail 1 "agent prompt of $ctx failed: $code: $reply_error_message; the delivery of prompt #$seq is unknown — run observe before prompting again"
      ;;
  esac
}

# wait_outcome <status> <reason>: maps a settled status to outcome + exit.
wait_outcome() {
  update_record '.agentStatus = $status' --arg status "$1"
  agent_status="$1"
  if [[ "$1" != idle && "$1" != done ]]; then clear_delegate_lost; fi
  check_exhausted wait
  case "$1" in
    idle | done)
      check_report
      case "$report_state" in
        final)
          clear_delegate_lost
          clear_busy
          emit_outcome settled "$1" "$2; the report shows the final status line $report_status_name: $report_value — evidence (report, worktree) still required"
          return 0
          ;;
      esac
      if check_delegate_lost wait; then
        clear_busy
        emit_outcome settled "$1" "$(delegate_lost_reason)$(report_stale_reason)" '{"reasonCode":"delegate_lost"}'
        return 0
      fi
      case "$report_state" in
        missing | pending)
          if check_busy wait; then
            emit_outcome working "$1" "$(busy_reason)$(report_stale_reason)"
            return 0
          fi
          wait_report_grace "$1" "$2"
          return 0
          ;;
      esac
      if check_busy wait; then
        emit_outcome working "$1" "$(busy_reason)"
        return 0
      fi
      emit_outcome settled "$1" "$2 — evidence (report, worktree) still required, this proves nothing about the work"
      return 0
      ;;
    blocked)
      emit_outcome blocked "$1" "$2 — the agent waits at a dialog; inspect it with observe and ask the user"
      exit 7
      ;;
    working)
      emit_outcome working "$1" "$2"
      return 0
      ;;
    *)
      emit_outcome unresolved "$1" "$2 — run observe"
      exit 5
      ;;
  esac
}

# report_staleness <path>: a report written before this agent started is missing.
# An absent/invalid startedAt or an unreadable mtime preserves prior behavior.
report_staleness() {
  local path="$1" mtime
  report_stale=no
  report_mtime_iso=""
  if [[ "${report_cached_started_at+x}" != x || "${report_cached_started_at-}" != "$record_started_at" ]]; then
    report_cached_started_at="$record_started_at"
    report_cached_started_epoch=""
    if [[ -n "$record_started_at" ]]; then
      report_cached_started_epoch="$(jq -nr --arg started "$record_started_at" '$started | fromdateiso8601' 2>/dev/null)" || report_cached_started_epoch=""
    fi
  fi
  [[ "$report_cached_started_epoch" =~ ^[0-9]+$ ]] || return 0
  mtime="$(stat -c %Y -- "$path" 2>/dev/null)" || mtime="$(stat -f %m "$path" 2>/dev/null)" || return 0
  [[ "$mtime" =~ ^[0-9]+$ ]] || return 0
  if ((mtime < report_cached_started_epoch)); then
    report_stale=yes
    if [[ "${report_cached_mtime_epoch:-}" != "$mtime" ]]; then
      report_cached_mtime_epoch="$mtime"
      report_cached_mtime_iso="$(jq -nr --argjson epoch "$mtime" '$epoch | todateiso8601')"
    fi
    report_mtime_iso="$report_cached_mtime_iso"
  fi
}

report_stale_reason() {
  if [[ "$report_stale" == yes ]]; then
    printf '; the report %s predates this agent (mtime %s < startedAt %s) and is ignored' "$record_report_path" "$report_mtime_iso" "$record_started_at"
  fi
}

# check_report: sets $report_state from the record's reportPath/statusKey —
# none (no reportPath or statusKey: the record predates them), missing (no
# file or stale file), pending (no `<statusKey>:` line, an empty value or IN_PROGRESS) or
# final — and $report_status_name/$report_value (the last such line's value).
check_report() {
  local path
  report_status_name="$record_status_field"
  path="$record_report_path"
  report_value=""
  report_stale=no
  report_mtime_iso=""
  if [[ -z "$path" || -z "$report_status_name" ]]; then
    report_state=none
    return 0
  fi
  if [[ ! -f "$path" ]]; then
    report_state=missing
    return 0
  fi
  report_staleness "$path"
  if [[ "$report_stale" == yes ]]; then
    report_state=missing
    return 0
  fi
  report_value="$(tr -d '\r' <"$path" | awk -v prefix="$report_status_name:" 'index($0, prefix) == 1 { v = substr($0, length(prefix) + 1) } END { gsub(/^[ \t]+|[ \t]+$/, "", v); print v }')"
  case "$report_value" in
    "" | IN_PROGRESS) report_state=pending ;;
    *) report_state=final ;;
  esac
}

# wait_report_grace <status> <reason>: an idle/done agent without a busy match
# whose report is missing or pending: re-reads the report every
# CLAUDE_ISSUE_HERDR_BUSY_POLL_MS for up to CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS
# (not counted in the round budget), then settles either way.
wait_report_grace() {
  local spent=0 step
  while [[ "$report_state" != final ]] && ((spent < report_grace_ms)); do
    step=$((report_grace_ms - spent))
    ((step <= busy_poll_ms)) || step=$busy_poll_ms
    sleep "$(printf '%d.%03d' $((step / 1000)) $((step % 1000)))"
    spent=$((spent + step))
    check_report
  done
  if [[ "$report_state" == final ]]; then
    emit_outcome settled "$1" "$2; report status found after ${spent} ms: $report_status_name: $report_value — evidence (report, worktree) still required"
    return 0
  fi
  emit_outcome settled "$1" "$2; no final report status after the grace of ${report_grace_ms} ms ($report_state)$(report_stale_reason) — evidence (report, worktree) still required, this proves nothing about the work"
}

record_wait_round() {
  if [[ -f "$workflow_dir/workflow-summary.json" ]]; then
    bash "$script_dir/workflow-summary.sh" metric "$issue" add waitRounds >/dev/null 2>&1 || true
  fi
}

cmd_wait() {
  local wait_ms="${CLAUDE_ISSUE_HERDR_WAIT_MS:-120000}" status
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --timeout)
        [[ $# -ge 2 ]] || usage
        wait_ms="$2"
        shift 2
        ;;
      --timeout=*)
        wait_ms="${1#--timeout=}"
        shift
        ;;
      *) usage ;;
    esac
  done
  validate_ms "wait timeout" "$wait_ms" 1000 300000
  busy_poll_ms="${CLAUDE_ISSUE_HERDR_BUSY_POLL_MS:-5000}"
  validate_ms CLAUDE_ISSUE_HERDR_BUSY_POLL_MS "$busy_poll_ms" 100 60000
  report_grace_ms="${CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS:-15000}"
  validate_ms CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS "$report_grace_ms" 0 60000
  wait_spent=0
  resolve_agent
  trap 'record_wait_round' EXIT
  case "$agent_status" in
    idle | done | blocked)
      wait_settle "$agent_status" "the agent is already $agent_status"
      return 0
      ;;
  esac
  wait_round
}

# wait_settle <status> <reason>: the outcome of a status that ended (or
# skipped) the lifecycle wait. An idle/done agent whose pane shows the profile's
# `busy` pattern is polled every CLAUDE_ISSUE_HERDR_BUSY_POLL_MS (one `agent
# get` and one pane read per poll, exhaustion checked on every read) until the
# pattern disappears (settled), the status leaves idle/done (working -> `agent
# wait` for the rest of the round, blocked -> 7) or the round is spent
# (working, exit 0). The round budget counts the poll sleeps (wait_spent), so
# the number of polls per round is fixed.
wait_settle() {
  local reason="$2" step
  case "$1" in
    idle | done) ;;
    blocked)
      wait_blocked "$reason"
      return 0
      ;;
    *)
      wait_outcome "$1" "$2"
      return 0
      ;;
  esac
  agent_status="$1"
  pane_read_done=0
  check_exhausted wait
  # A final report status ends the busy polling at once (wait_outcome settles).
  while check_report && [[ "$report_state" != final ]] && ! check_delegate_lost wait && check_busy wait; do
    if ((wait_spent >= wait_ms)); then
      update_record '.agentStatus = $status' --arg status "$agent_status"
      emit_outcome working "$agent_status" "$(busy_reason) (polled ${wait_spent} ms)$(report_stale_reason)"
      return 0
    fi
    step=$((wait_ms - wait_spent))
    ((step <= busy_poll_ms)) || step=$busy_poll_ms
    sleep "$(printf '%d.%03d' $((step / 1000)) $((step % 1000)))"
    wait_spent=$((wait_spent + step))
    resolve_agent
    pane_read_done=0
    case "$agent_status" in
      idle | done)
        check_exhausted wait
        reason="the agent is $agent_status and its pane no longer shows a running detached shell/task"
        ;;
      working)
        clear_busy
        if ((wait_spent >= wait_ms)); then
          wait_outcome working "the agent resumed working after its detached shell/task; the round of ${wait_ms} ms is spent — wait again"
          return 0
        fi
        wait_round
        return 0
        ;;
      *)
        wait_outcome "$agent_status" "the agent became $agent_status while its detached shell/task ran"
        return 0
        ;;
    esac
  done
  wait_outcome "$agent_status" "$reason"
}

# auto_deny_seconds: parse the visible Claude Code countdown from $tail.
auto_deny_seconds() {
  local countdown_re='will automatically deny this request in ([0-9]+):([0-5][0-9])'
  [[ "$tail" =~ $countdown_re ]] || return 1
  printf '%s\n' "$((10#${BASH_REMATCH[1]} * 60 + 10#${BASH_REMATCH[2]}))"
}

# A visible auto-deny countdown may clear without input. Poll only within the
# remaining round; never answer the prompt.
wait_blocked() {
  local reason="$1" seconds step
  if ! read_pane_soft 40 visible || ! seconds="$(auto_deny_seconds)"; then
    wait_outcome blocked "$reason"
    return 0
  fi
  while ((wait_spent < wait_ms)); do
    step=$((wait_ms - wait_spent))
    ((step <= busy_poll_ms)) || step=$busy_poll_ms
    sleep "$(printf '%d.%03d' $((step / 1000)) $((step % 1000)))"
    wait_spent=$((wait_spent + step))
    resolve_agent
    if [[ "$agent_status" != blocked ]]; then
      case "$agent_status" in
        working)
          if ((wait_spent < wait_ms)); then wait_round
          else wait_outcome working "the agent resumed working after its auto-deny countdown; the round of ${wait_ms} ms is spent — wait again"; fi
          ;;
        *) wait_settle "$agent_status" "the agent became $agent_status while its auto-deny countdown ran" ;;
      esac
      return 0
    fi
    if ! read_pane_soft 40 visible || ! seconds="$(auto_deny_seconds)"; then
      wait_outcome blocked "$reason"
      return 0
    fi
  done
  update_record '.agentStatus = $status' --arg status blocked
  clear_delegate_lost
  emit_outcome blocked blocked "Claude Code will auto-deny this prompt in $seconds s; nothing was sent" \
    "$(jq -cn --argjson seconds "$seconds" '{reasonCode: "auto_deny_pending", autoDenySeconds: $seconds}')"
  exit 7
}

# wait_round: one `agent wait` for the rest of the round (wait_ms - wait_spent).
wait_round() {
  local status remaining=$((wait_ms - wait_spent))
  herdr_call agent wait "$recorded_name" --timeout "$remaining"
  if [[ $rc -eq 0 ]]; then
    # herdr 0.9.1 answers `agent_info` when the agent is already in a settled
    # state at the time of the call, `wait_matched` when a state change ended
    # the wait.
    reply_extract '[if .type == "agent_info" and (.agent.agent_status | type == "string") then "info" elif .type == "wait_matched" then "matched" else "bad" end, (.agent.agent_status // ""), (.event.data.type // ""), (.event.data.agent_status // "")]' \
      || fail 65 "unexpected reply to \`agent wait\`: $reply"
    if [[ ${reply_fields[0]} == info ]]; then
      status="${reply_fields[1]}"
      wait_settle "$status" "the agent is already $status"
      return 0
    fi
    [[ ${reply_fields[0]} == matched ]] || fail 65 "unexpected reply to \`agent wait\`: $reply"
    if [[ ${reply_fields[2]} == pane_exited || ${reply_fields[2]} == pane_closed ]]; then
      update_record '.agentStatus = "unknown"'
      emit_outcome exited unknown "the pane of $recorded_name exited or closed while waiting"
      exit 10
    fi
    status="${reply_fields[3]}"
    if [[ -z "$status" ]]; then
      resolve_agent
      status="$agent_status"
    fi
    wait_settle "$status" "the agent reached $status"
    return 0
  fi
  case "$reply_error_code" in
    timeout)
      wait_outcome working "no settled state within ${wait_ms} ms; the agent is still working — wait again ($reply_error_message)"
      return 0
      ;;
    not_found | agent_not_found)
      update_record '.agentStatus = "unknown"'
      emit_outcome exited unknown "Herdr no longer knows agent $recorded_name ($reply_error_message)"
      exit 10
      ;;
    *) fail 1 "agent wait of $ctx failed: $reply_error_code: $reply_error_message" ;;
  esac
}

# pane_source <status>: Herdr refuses the scrollback read of a blocked agent
# (agent_not_idle) and its dialog is on the visible screen, so a blocked agent
# is read from visible; every other status keeps recent-unwrapped.
pane_source() {
  case "$1" in
    blocked) echo visible ;;
    *) echo recent-unwrapped ;;
  esac
}

# read_pane <lines> [source]: `agent read` of the resolved agent (source
# default recent-unwrapped); the text is written to $output_file and held in
# $text, its last 20 lines in $tail. 10 when the agent is gone, 65 on an
# unexpected reply.
read_pane() {
  herdr_call agent read "$recorded_name" --source "${2:-recent-unwrapped}" --lines "$1"
  if [[ $rc -ne 0 ]]; then
    case "$reply_error_code" in
      not_found | agent_not_found) fail 10 "agent_gone: Herdr no longer knows agent $recorded_name ($reply_error_message)" ;;
      *) fail 1 "agent read $recorded_name failed: $reply_error_code: $reply_error_message" ;;
    esac
  fi
  pane_reply_text "$reply" \
    || fail 65 "unexpected reply to \`agent read\`: $reply"
  mv "$output_file.tmp" "$output_file"
  text="$(cat "$output_file")"
  tail="$(printf '%s\n' "$text" | tail -n 20)"
  pane_read_done=1
}

# answer_read_source <status>: the source of both reads of `answer`, the one
# before the keys and the re-read after them. Herdr refuses the scrollback read
# of any non-idle agent (agent_not_idle), a dialog is on the visible screen, and
# right after a key the agent is usually working, so only an idle/done agent is
# read from recent-unwrapped; every other status (blocked, working, unknown, …)
# is read from visible.
answer_read_source() {
  case "$1" in
    idle | done) echo recent-unwrapped ;;
    *) echo visible ;;
  esac
}

# read_pane_before_answer <lines> <source>: the read of `answer` before any key
# is sent. Same read and same writes as read_pane, except that a read Herdr
# refuses with agent_not_idle (the agent is working, not waiting at a dialog)
# returns 3 and writes nothing, so cmd_answer can refuse with not_interactive.
# 10 when the agent is gone, 1 on any other Herdr error, 65 on an unexpected
# reply; nothing was sent in every case.
read_pane_before_answer() {
  herdr_call agent read "$recorded_name" --source "$2" --lines "$1"
  if [[ $rc -ne 0 ]]; then
    case "$reply_error_code" in
      not_found | agent_not_found) fail 10 "agent_gone: Herdr no longer knows agent $recorded_name ($reply_error_message); nothing was sent" ;;
      agent_not_idle) return 3 ;;
      *) fail 1 "agent read $recorded_name failed: $reply_error_code: $reply_error_message; nothing was sent" ;;
    esac
  fi
  pane_reply_text "$reply" \
    || fail 65 "unexpected reply to \`agent read\`: $reply; nothing was sent"
  mv "$output_file.tmp" "$output_file"
  text="$(cat "$output_file")"
  tail="$(printf '%s\n' "$text" | tail -n 20)"
  pane_read_done=1
  return 0
}

# read_pane_after_answer <lines> <source>: the re-read of `answer` after the
# keys were delivered. Same read and same writes as read_pane, but it never
# ends the script for a refused or broken read, because the decision has
# already reached the agent: 0 read ok; 3 when Herdr refuses the read with
# agent_not_idle (the agent works again); 4 on any other Herdr error or an
# unexpected reply ($text/$tail stay empty). An agent Herdr no longer knows
# still ends with 10 agent_gone.
read_pane_after_answer() {
  herdr_call agent read "$recorded_name" --source "$2" --lines "$1"
  if [[ $rc -ne 0 ]]; then
    case "$reply_error_code" in
      not_found | agent_not_found) fail 10 "agent_gone: Herdr no longer knows agent $recorded_name after the keys were sent ($reply_error_message)" ;;
      agent_not_idle) return 3 ;;
      *)
        text=""
        tail=""
        return 4
        ;;
    esac
  fi
  if ! pane_reply_text "$reply"; then
    load_reply_error
    text=""
    tail=""
    return 4
  fi
  mv "$output_file.tmp" "$output_file"
  text="$(cat "$output_file")"
  tail="$(printf '%s\n' "$text" | tail -n 20)"
  pane_read_done=1
  return 0
}

# looks_interactive <tail>: true when the screen tail looks like a dialog
# ([y/n], (y/N), Do you want, Press Enter, Esc to, a `❯ 1.` menu, Allow/Deny).
# Such a screen is never treated as settled; the orchestrator must ask the user.
looks_interactive() {
  printf '%s\n' "$1" | grep -E '\[y/n\]|\(y/N\)|\(Y/n\)|Do you want|Press Enter|Esc to|^[[:space:]]*❯[[:space:]]*[0-9]+\.' >/dev/null \
    || { printf '%s\n' "$1" | grep 'Allow' >/dev/null && printf '%s\n' "$1" | grep 'Deny' >/dev/null; }
}

cmd_observe() {
  local lines=200 text output_file tail delivered=null seq=null marker interactive=false last_outcome new_outcome outcome reason_code="" reason=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --lines)
        [[ $# -ge 2 ]] || usage
        lines="$2"
        shift 2
        ;;
      --lines=*)
        lines="${1#--lines=}"
        shift
        ;;
      *) usage ;;
    esac
  done
  [[ "$lines" =~ ^[1-9][0-9]*$ ]] || fail 64 "--lines must be a positive integer, got '$lines'"
  resolve_agent
  # A blocked agent shows a dialog: Herdr refuses the scrollback read of a
  # non-idle agent (agent_not_idle), and the dialog is on the visible screen.
  read_pane "$lines" "$(pane_source "$agent_status")"
  # The pane is already in $tail: an exhausted provider is decided from it
  # before anything else, and observe never sends anything anyway.
  check_exhausted observe pane-already-read
  # A dialog on screen: the orchestrator must ask the user (answer).
  if looks_interactive "$tail"; then interactive=true; fi
  marker="$record_last_marker"
  if [[ -n "$marker" ]]; then
    seq="$record_last_seq"
    if printf '%s\n' "$text" | grep -F -- "$marker" >/dev/null; then delivered=true; else delivered=false; fi
    last_outcome="$record_last_outcome"
    new_outcome="$last_outcome"
    case "$last_outcome" in
      pending | ambiguous | unresolved)
        if [[ "$delivered" == true ]]; then
          new_outcome=delivered
        elif [[ "$agent_status" =~ ^(idle|done)$ && "$interactive" == false ]]; then
          new_outcome=not_delivered
        else
          new_outcome=ambiguous
        fi
        ;;
    esac
    update_record '.lastPrompt.outcome = $outcome | .lastPrompt.observedAt = $now | .agentStatus = $status' \
      --arg outcome "$new_outcome" --arg now "$(now)" --arg status "$agent_status"
  else
    update_record '.agentStatus = $status' --arg status "$agent_status"
  fi
  if [[ "$agent_status" == blocked ]]; then
    outcome=blocked
  elif [[ "$interactive" == true ]]; then
    outcome=unresolved
  else
    case "$agent_status" in
      idle | done)
        # A detached shell/task still running on the screen bottom: the
        # result is still missing, so never settled (same pane read).
        if check_delegate_lost observe pane-already-read; then
          clear_busy
          outcome=settled
          reason_code=delegate_lost
          reason="$(delegate_lost_reason)"
        elif check_busy observe pane-already-read; then outcome=working; else outcome=settled; fi
        ;;
      working) outcome=working ;;
      *) outcome=unresolved ;;
    esac
  fi
  if [[ "$agent_status" != idle && "$agent_status" != done ]]; then clear_delegate_lost; fi
  jq -cn --arg outcome "$outcome" --arg status "$agent_status" --argjson delivered "$delivered" --argjson seq "$seq" \
    --argjson interactive "$interactive" --arg tail "$tail" --arg file "$output_file" --arg reason_code "$reason_code" --arg reason "$reason" \
    '{outcome: $outcome, status: $status, delivered: $delivered, seq: $seq, interactive: $interactive, tail: $tail, outputFile: $file} + (if $reason_code != "" then {reasonCode: $reason_code, reason: $reason} else {} end)' | tr -d '\r'
  case "$outcome" in
    blocked | unresolved)
      if [[ "$agent_status" == blocked || "$interactive" == true ]]; then exit 7; fi
      exit 5
      ;;
  esac
}

# cmd_answer: carries one user decision, or a policy-checked resume, to a
# dialog-showing agent. The only place in the plugin that sends keys.
cmd_answer() {
  local decision="" expect="" lines=200 settle_ms="${CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS:-2000}"
  local kind respond_json respond_rc keys_json status_before status_after still_interactive=false text output_file tail refusal reread reread_rc pre_rc safe=""
  local resume_mode="${resume_mode:-false}" safe_count safe_tmp
  local keys=() dialog_key
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --decision)
        [[ $# -ge 2 ]] || usage
        decision="$2"
        shift 2
        ;;
      --decision=*)
        decision="${1#--decision=}"
        shift
        ;;
      --expect)
        [[ $# -ge 2 ]] || usage
        expect="$2"
        shift 2
        ;;
      --expect=*)
        expect="${1#--expect=}"
        shift
        ;;
      --lines)
        [[ $# -ge 2 ]] || usage
        lines="$2"
        shift 2
        ;;
      --lines=*)
        lines="${1#--lines=}"
        shift
        ;;
      *) usage ;;
    esac
  done
  [[ -n "$decision" ]] || usage
  if [[ "$resume_mode" == true ]]; then
    [[ "$decision" == continue ]] || usage
  else
    [[ "$decision" =~ ^(approve|reject|cancel)$ ]] || fail 64 "--decision must be approve, reject or cancel, got '$decision'"
    [[ -n "${expect//[[:space:]]/}" ]] || fail 64 "--expect must carry the dialog text the user saw; answer never sends blindly"
  fi
  [[ "$lines" =~ ^[1-9][0-9]*$ ]] || fail 64 "--lines must be a positive integer, got '$lines'"
  validate_ms "answer settle time" "$settle_ms" 0 60000

  # How the semantic decision is expressed is Herdr's answer, never this
  # script's: the recorded agent kind goes to the profile resolver and the keys
  # come back from there. This happens before anything is read, so a kind whose
  # dialogs no profile describes costs neither a pane read nor a key.
  load_agent_record
  kind="$record_agent_kind"
  [[ -n "$kind" ]] \
    || fail 64 "no_dialog_profile: the record of $ctx names no agent kind, so no Herdr profile can say how '$decision' is expressed; nothing was read and nothing was sent — answer the dialog by hand in the pane"
  set +e
  respond_json="$(bash "$herdr_sh" profile respond "$kind" "$decision")"
  respond_rc=$?
  set -e
  case "$respond_rc" in
    0) ;;
    3)
      if [[ "$resume_mode" == true ]]; then fail 7 "unknown_state: no safe continue policy for agent kind '$kind'; nothing was sent"; fi
      fail 64 "no_dialog_profile: Herdr's profile for agent kind '$kind' says nothing about '$decision' ($(printf '%s' "$respond_json" | jq -r '.error.message // ""')); nothing was read and nothing was sent — answer the dialog by hand in the pane, or describe the dialog of '$kind' in the resolver's profiles.ini"
      ;;
    4)
      fail 4 "$(printf '%s' "$respond_json" | jq -r '.error.code // "profile_error"'): the dialog configuration of agent kind '$kind' cannot be trusted; $(printf '%s' "$respond_json" | jq -r '.error.message // ""'); nothing was sent"
      ;;
    *) exit "$respond_rc" ;;
  esac
  while IFS= read -r -d '' dialog_key; do
    keys+=("$dialog_key")
  done < <(printf '%s' "$respond_json" | jq -j '.keys[] + "\u0000"')
  [[ ${#keys[@]} -gt 0 ]] || fail 65 "the profile of agent kind '$kind' resolved '$decision' to no key at all: $respond_json"
  keys_json="$(printf '%s' "$respond_json" | jq -c '.keys' | tr -d '\r')"
  if [[ "$resume_mode" == true ]]; then
    safe="$(printf '%s' "$respond_json" | jq -r '.safe' | tr -d '\r')"
  fi

  # Both refusals send nothing: the user's expectation must be on screen and
  # the agent must actually be waiting for input.
  resolve_agent
  status_before="$agent_status"
  # Herdr refuses to read a working agent (agent_not_idle): it is not waiting
  # at a dialog, so nothing is sent and the refusal is not_interactive.
  # `||` and not `set +e`: herdr_call re-enables errexit inside the helper.
  pre_rc=0
  read_pane_before_answer "$lines" "$(answer_read_source "$status_before")" || pre_rc=$?
  if [[ "$pre_rc" -eq 3 ]]; then
    [[ "$status_before" == blocked ]] || status_before=working
    update_record '.agentStatus = $status' --arg status "$status_before"
    jq -cn --arg reason not_interactive --arg status "$status_before" \
      '{answered: false, reason: $reason, status: $status, herdrError: "agent_not_idle", outputFile: null}' | tr -d '\r'
    fail 5 "not_interactive: Herdr refused to read $recorded_name (agent_not_idle: it is working, not waiting at a dialog); nothing was sent — observe, then ask the user again"
  fi
  if [[ "$resume_mode" == true ]]; then
    if [[ "$status_before" != blocked ]] && ! looks_interactive "$tail"; then
      fail 5 "not_interactive: $recorded_name is $status_before and shows no dialog; nothing was sent"
    fi
    if ! printf '%s\n' "$tail" | grep -E -- "$safe" >/dev/null; then
      fail 7 "unknown_state: the pane tail of $recorded_name does not match the safe continue policy; nothing was sent"
    fi
    if printf '%s\n' "$tail" | grep -Ei 'Is this a project you created or one you trust\?|Yes, I trust this folder|Do you want to proceed\?|Do you want to make this edit|Always allow|Allow command\?|(^|[[:space:]])Allow([[:space:]]|$)' >/dev/null; then
      fail 7 "protected_state: $recorded_name shows a trust or permission prompt; nothing was sent"
    fi
  else
  if ! printf '%s\n' "$text" | grep -F -- "$expect" >/dev/null; then
    # The dialog is gone and the agent works again with no other dialog on
    # screen: the user already answered it in the pane. Nothing is sent and
    # nothing is a failure; any other mismatch stays expectation_mismatch.
    if [[ "$status_before" == working ]] && ! looks_interactive "$tail"; then
      update_record '.agentStatus = $status' --arg status "$status_before"
      jq -cn --arg status "$status_before" --arg file "$output_file" --arg expect "$expect" \
        '{answered: false, resolvedInPane: true, reason: "answered_in_pane", status: $status, expect: $expect, outputFile: $file}' | tr -d '\r'
      echo "answered in pane: the dialog of $recorded_name is gone and the agent is working again; nothing was sent — continue with the next wait round" >&2
      exit 0
    fi
    update_record '.agentStatus = $status' --arg status "$status_before"
    jq -cn --arg reason expectation_mismatch --arg status "$status_before" --arg file "$output_file" --arg expect "$expect" \
      '{answered: false, reason: $reason, status: $status, expect: $expect, outputFile: $file}' | tr -d '\r'
    fail 5 "expectation_mismatch: the expected dialog text is not on the screen of $recorded_name (see $output_file); nothing was sent — show the user the current screen and ask again"
  fi
  if [[ "$status_before" != blocked ]] && ! looks_interactive "$tail"; then
    update_record '.agentStatus = $status' --arg status "$status_before"
    jq -cn --arg reason not_interactive --arg status "$status_before" --arg file "$output_file" \
      '{answered: false, reason: $reason, status: $status, outputFile: $file}' | tr -d '\r'
    fail 5 "not_interactive: $recorded_name is $status_before and shows no dialog (see $output_file); nothing was sent"
  fi
  fi

  herdr_call agent send-keys "$recorded_name" "${keys[@]}"
  if [[ $rc -ne 0 ]]; then
    case "$reply_error_code" in
      not_found | agent_not_found) fail 10 "agent_gone: Herdr no longer knows agent $recorded_name ($reply_error_message); nothing was sent" ;;
      *) fail 1 "agent send-keys $recorded_name ${keys[*]} failed: $reply_error_code: $reply_error_message; inspect the pane before deciding again" ;;
    esac
  fi
  if [[ "$resume_mode" != true ]]; then
    update_record '.lastAnswer = {decision: $decision, keys: $keys, expect: $expect, at: $now, statusAfter: null}' \
      --arg decision "$decision" --argjson keys "$keys_json" --arg expect "$expect" --arg now "$(now)"
  fi
  printf '%s' "$reply" | jq -e '.type == "ok"' >/dev/null 2>&1 \
    || fail 65 "unexpected reply to \`agent send-keys\`: $reply; the key may have been delivered — inspect the pane with observe"
  if [[ "$resume_mode" == true ]]; then
    safe_tmp="$(mktemp "${record_file}.XXXXXX")"
    if ! jq -c '.safeContinues = ((.safeContinues // 0) + 1)' <"$record_file" | tr -d '\r' >"$safe_tmp"; then
      rm -f "$safe_tmp"
      fail 1 "could not record safe continue for $recorded_name"
    fi
    mv "$safe_tmp" "$record_file"
    safe_count="$(jq -r '.safeContinues' "$record_file" | tr -d '\r')"
  fi

  # Let the agent react, then re-read: the decision is never repeated here.
  if [[ "$settle_ms" -gt 0 ]]; then
    sleep "$((settle_ms / 1000)).$(printf '%03d' $((settle_ms % 1000)))"
  fi
  resolve_agent
  status_after="$agent_status"
  # The keys are delivered: a refused or broken re-read never turns that into
  # a failure. agent_not_idle means the agent works again; any other read
  # error keeps the resolved status and is reported as reread "failed".
  # `||` and not `set +e`: herdr_call re-enables errexit inside the helper.
  reread_rc=0
  read_pane_after_answer "$lines" "$(answer_read_source "$status_after")" || reread_rc=$?
  case "$reread_rc" in
    0)
      reread=ok
      if looks_interactive "$tail"; then still_interactive=true; fi
      ;;
    3)
      reread=agent_not_idle
      [[ "$status_after" == blocked ]] || status_after=working
      ;;
    *)
      reread=failed
      echo "herdr-agent.sh: re-read of $recorded_name after the $decision input failed: $reply_error_code: $reply_error_message; the keys were delivered; inspect with observe" >&2
      ;;
  esac
  if [[ "$resume_mode" == true ]]; then
    update_record '.agentStatus = $status' --arg status "$status_after"
    jq -cn --arg name "$recorded_name" --argjson keys "$keys_json" --argjson count "$safe_count" \
      '{outcome: "continued", agent: $name, keys: $keys, safeContinues: $count}' | tr -d '\r'
    return 0
  fi
  update_record '.lastAnswer.statusAfter = $status | .agentStatus = $status' --arg status "$status_after"
  jq -cn --arg decision "$decision" --argjson keys "$keys_json" --arg before "$status_before" --arg after "$status_after" \
    --argjson still "$still_interactive" --arg file "$output_file" --arg reread "$reread" \
    '{answered: true, decision: $decision, keys: $keys, statusBefore: $before, statusAfter: $after, stillInteractive: $still, reread: $reread, outputFile: $file}' | tr -d '\r'
  if [[ "$status_after" == blocked || "$still_interactive" == true ]]; then
    echo "herdr-agent.sh: $recorded_name is still ${status_after} after the $decision input (see $output_file); ask the user again — answer never repeats a decision on its own" >&2
    exit 7
  fi
}

cmd_resume() {
  local lines=200 resume_mode=true pre_rc=0 text output_file tail
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --lines)
        [[ $# -ge 2 ]] || usage
        lines="$2"
        shift 2
        ;;
      --lines=*)
        lines="${1#--lines=}"
        shift
        ;;
      *) usage ;;
    esac
  done
  [[ "$lines" =~ ^[1-9][0-9]*$ ]] || fail 64 "--lines must be a positive integer, got '$lines'"
  load_agent_record
  [[ -n "$record_agent_kind" ]] || fail 64 "no_dialog_profile: the record of $ctx names no agent kind; nothing was sent"
  resolve_agent
  read_pane_before_answer "$lines" "$(answer_read_source "$agent_status")" || pre_rc=$?
  if [[ "$pre_rc" -eq 3 ]] || { [[ "$agent_status" != blocked ]] && ! looks_interactive "$tail"; }; then
    fail 5 "not_interactive: $recorded_name is not waiting at a dialog; nothing was sent"
  fi
  cmd_answer --decision continue --lines "$lines"
}

case "$command_name" in
  start) cmd_start "$@" ;;
  resolve) cmd_resolve "$@" ;;
  prompt) cmd_prompt "$@" ;;
  wait) cmd_wait "$@" ;;
  observe) cmd_observe "$@" ;;
  answer) cmd_answer "$@" ;;
  resume) cmd_resume "$@" ;;
  *) usage ;;
esac
