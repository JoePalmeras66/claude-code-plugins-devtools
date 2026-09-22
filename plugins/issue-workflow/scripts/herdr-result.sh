#!/usr/bin/env bash
# Result collection of one Herdr-run implementer (issue-workflow). The status
# of an implementation is derived from evidence only: the last
# `IMPLEMENTATION_STATUS:` line of the report file the implementer wrote and
# the git state of its worktree. The Herdr agent state (idle, done, gone) and
# the pane text are collected for diagnosis and never decide anything: idle or
# done never proves correctness, and prose in the pane is never a status. The
# verifier/fixer loop of the skill stays the only PASS authority; this script
# only decides whether there is something to hand to it.
#
#   herdr-result.sh collect <issue> <ctx> --report <path> [--base <ref>] [--lines <n>]
#
# <ctx> is wp-<id> (package mode: the implementer committed on its package
# branch inside .claude/worktrees/issue-<n>/wp-<id>) or single (the implementer
# worked uncommitted in the main working tree). The context record of
# herdr-context.sh/herdr-agent.sh (.claude/workflow/issue-<n>/herdr/<ctx>.json)
# names the path, the branch, the agent and the outcome of the last prompt and
# answer.
#
# Evidence, each part guarded so that a Herdr failure never hides the git
# evidence:
#   report    the file of --report: missing -> reportStatus null; its LAST
#             `IMPLEMENTATION_STATUS: <value>` line, where <value> must be one
#             of READY_FOR_MERGE, READY_FOR_VERIFICATION, BLOCKED (the set of
#             agents/issue-implementer.md); no such line or another value ->
#             reportStatus MALFORMED
#   worktree  `git status --porcelain` of the recorded path (dirty, untracked,
#             modified), the checked-out branch against the recorded one
#             (branchMismatch), and `git rev-list --count <base>..HEAD`
#             (commits). <base> is --base or, in package mode,
#             issue/<n>-integration when that branch is an ancestor of the
#             worktree's HEAD (a wave after the first), otherwise the merge
#             base of the package branch and the main working tree's HEAD.
#             In single mode the implementer never commits, so commits is
#             null unless --base is given.
#   agent     best effort: `agent get` -> agentStatus (gone when Herdr no
#             longer knows the agent, unavailable when Herdr cannot be reached,
#             unstarted when no agent was ever started); the pane text of
#             `agent read --source recent-unwrapped --lines <n>` (default 200)
#             is saved to .claude/workflow/issue-<n>/logs/<ctx>/herdr-agent.txt
#             (outputFile). A Herdr failure is reported in evidence.herdrError
#             {code, message} and changes no status.
#
# Decision, in this order (first match wins):
#   report BLOCKED                                          -> BLOCKED
#   lastAnswer.decision cancel and the agent is gone        -> BLOCKED
#   no report file                                          -> MISSING
#   report MALFORMED                                        -> AMBIGUOUS
#   lastPrompt.outcome pending|ambiguous|unresolved         -> AMBIGUOUS
#   READY_* and package mode and (dirty or commits 0)       -> INCOMPLETE
#   READY_* and branchMismatch                              -> INCOMPLETE
#   READY_FOR_MERGE / READY_FOR_VERIFICATION                -> that value
#   anything else                                           -> AMBIGUOUS
#
# stdout: one JSON object {"status", "reportStatus", "reportFile", "mode",
# "role" (the logical workflow role of the record, null when the agent was
# started before roles existed; diagnostic only, it decides nothing),
# "evidence": {"dirty", "untracked", "modified", "commits", "base", "branch",
# "branchMismatch", "agentStatus", "herdrError", "exhausted" (true when the
# saved pane text matches the `exhausted` pattern of the record's profile,
# false when it does not, null when the profile declares none — it never
# changes the status), "outputFile"}, "reasons": [...]},
# also written to .claude/workflow/issue-<n>/herdr/<ctx>.result.json.
#
# Exit codes: 0 READY_FOR_MERGE or READY_FOR_VERIFICATION (hand over to the
# merger/verifier); 3 MISSING, INCOMPLETE or AMBIGUOUS (the orchestrator may
# continue the package within CLAUDE_ISSUE_MAX_CONTINUATIONS); 7 BLOCKED;
# 64 usage or missing jq; 2 precondition (not the main working tree, no
# context record, worktree path missing).
#
# The script never sends keys, never prompts or starts agents and runs no git
# command that writes.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
herdr_sh="$script_dir/herdr.sh"

usage() {
  cat >&2 <<'USAGE'
usage: herdr-result.sh collect <issue> <ctx> --report <path> [--base <ref>] [--lines <n>]
USAGE
  exit 64
}

fail() {
  local code="$1"
  shift
  echo "herdr-result.sh: $*" >&2
  exit "$code"
}

command_name="${1:-}"
issue="${2:-}"
ctx="${3:-}"
[[ "$command_name" == collect ]] || usage
[[ "$issue" =~ ^[1-9][0-9]*$ ]] || usage
[[ "$ctx" =~ ^(wp-[a-z0-9]+(-[a-z0-9]+)*|single)$ ]] || usage
shift 3

report=""
base=""
lines=200
while [[ $# -gt 0 ]]; do
  case "$1" in
    --report)
      [[ $# -ge 2 ]] || usage
      report="$2"
      shift 2
      ;;
    --report=*)
      report="${1#--report=}"
      shift
      ;;
    --base)
      [[ $# -ge 2 ]] || usage
      base="$2"
      shift 2
      ;;
    --base=*)
      base="${1#--base=}"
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
[[ -n "$report" ]] || usage
[[ "$lines" =~ ^[1-9][0-9]*$ ]] || fail 64 "--lines must be a positive integer, got '$lines'"

root="$(git rev-parse --show-toplevel 2>/dev/null)" || fail 2 "not inside a git repository"
[[ "$(git rev-parse --git-dir)" == "$(git rev-parse --git-common-dir)" ]] \
  || fail 2 "run herdr-result.sh from the main working tree, not from a linked worktree"
cd "$root"
jq --version >/dev/null 2>&1 || fail 64 "jq is required by the Herdr scripts of the issue-workflow plugin"

record_file=".claude/workflow/issue-$issue/herdr/$ctx.json"
[[ -f "$record_file" ]] || fail 2 "no context record for issue $issue/$ctx ($record_file); nothing to collect"
record="$(cat "$record_file")"
printf '%s' "$record" | jq -e '(.path | type == "string") and (.branch | type == "string")' >/dev/null 2>&1 \
  || fail 2 "context record $record_file has no path/branch"
path="$(printf '%s' "$record" | jq -r '.path')"
recorded_branch="$(printf '%s' "$record" | jq -r '.branch')"
if [[ "$ctx" == single ]]; then mode=single; else mode=package; fi
[[ -d "$path" ]] || fail 2 "the recorded working tree $path of $ctx does not exist"

reasons=()
reason() { reasons+=("$1"); }

# --- report evidence ------------------------------------------------------
# Only the last IMPLEMENTATION_STATUS line of the report counts; the values
# are the ones agents/issue-implementer.md documents. Anything else is
# MALFORMED, never guessed.
report_status=null
report_line=""
if [[ -f "$report" ]]; then
  report_line="$(tr -d '\r' <"$report" | grep -E '^IMPLEMENTATION_STATUS:[[:space:]]*[^[:space:]]' | tail -n 1 || true)"
  if [[ -z "$report_line" ]]; then
    report_status='"MALFORMED"'
    reason "report $report has no IMPLEMENTATION_STATUS line"
  else
    value="${report_line#IMPLEMENTATION_STATUS:}"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    case "$value" in
      READY_FOR_MERGE | READY_FOR_VERIFICATION | BLOCKED)
        report_status="\"$value\""
        ;;
      *)
        report_status='"MALFORMED"'
        reason "report $report carries an unknown IMPLEMENTATION_STATUS value '$value'"
        ;;
    esac
  fi
else
  reason "report file $report does not exist; the implementer wrote no result"
fi

# --- worktree evidence ----------------------------------------------------
dirty=false
untracked=0
modified=0
branch_mismatch=false
commits=null
base_used=null
current_branch="$(git -C "$path" symbolic-ref --quiet --short HEAD 2>/dev/null || git -C "$path" rev-parse HEAD 2>/dev/null || echo "")"
status_lines="$(git -C "$path" status --porcelain 2>/dev/null | tr -d '\r' || true)"
if [[ -n "$status_lines" ]]; then
  dirty=true
  untracked="$(printf '%s\n' "$status_lines" | grep -c '^??' || true)"
  modified="$(printf '%s\n' "$status_lines" | grep -vc '^??' || true)"
fi
if [[ "$current_branch" != "$recorded_branch" ]]; then
  branch_mismatch=true
  reason "the working tree $path is on '$current_branch', the record of $ctx expects '$recorded_branch'"
fi
if [[ -z "$base" && "$mode" == package ]]; then
  integration="issue/$issue-integration"
  if git rev-parse --verify --quiet "refs/heads/$integration" >/dev/null 2>&1 \
    && git -C "$path" merge-base --is-ancestor "$integration" HEAD 2>/dev/null; then
    base="$integration"
  else
    base="$(git -C "$path" merge-base "$(git rev-parse HEAD)" HEAD 2>/dev/null || true)"
    [[ -n "$base" ]] || reason "no base ref for $ctx: the package branch shares no history with the main working tree's HEAD; pass --base"
  fi
fi
if [[ -n "$base" ]]; then
  if git -C "$path" rev-parse --verify --quiet "$base^{commit}" >/dev/null 2>&1; then
    commits="$(git -C "$path" rev-list --count "$base..HEAD" 2>/dev/null || echo null)"
    base_used="$(jq -cn --arg b "$base" '$b' | tr -d '\r')"
  else
    reason "base ref '$base' not found in $path; commits could not be counted"
  fi
fi

# --- agent evidence (best effort, never decisive) -------------------------
agent_status=unstarted
herdr_error=null
output_file=null
agent_name="$(printf '%s' "$record" | jq -r '.agentName // empty')"
# The logical workflow role the agent was started for (herdr-agent.sh start
# --role); diagnostic only — no status of this script depends on it, and a
# record written before roles existed simply has none (null).
role_value="$(printf '%s' "$record" | jq -c '.role // null' | tr -d '\r')"
# herdr_call: like the boundary, but no exit status ends this script; the
# failure lands in evidence.herdrError instead.
herdr_call() {
  set +e
  reply="$(bash "$herdr_sh" call "$@" 2>"$herdr_err_file")"
  rc=$?
  set -e
}
set_herdr_error() {
  if [[ "$herdr_error" == null ]]; then
    herdr_error="$(jq -cn --arg code "$1" --arg message "$2" '{code: $code, message: $message}' | tr -d '\r')"
  fi
}
herdr_err_file="$(mktemp "${TMPDIR:-/tmp}/herdr-result.XXXXXX")"
trap 'rm -f "$herdr_err_file"' EXIT
if [[ -n "$agent_name" ]]; then
  herdr_call agent get "$agent_name"
  case "$rc" in
    0)
      agent_status="$(printf '%s' "$reply" | jq -r '.agent.agent_status // "unknown"' 2>/dev/null || echo unknown)"
      ;;
    1)
      code="$(printf '%s' "$reply" | jq -r '.error.code // "herdr_error"' 2>/dev/null || echo herdr_error)"
      message="$(printf '%s' "$reply" | jq -r '.error.message // ""' 2>/dev/null || echo "")"
      case "$code" in
        not_found | agent_not_found) agent_status=gone ;;
        *)
          agent_status=unavailable
          set_herdr_error "$code" "$message"
          ;;
      esac
      ;;
    *)
      agent_status=unavailable
      set_herdr_error "boundary_exit_$rc" "$(tr -d '\r' <"$herdr_err_file" | tail -n 1)"
      ;;
  esac
  if [[ "$agent_status" != gone && "$agent_status" != unavailable ]]; then
    herdr_call agent read "$agent_name" --source recent-unwrapped --lines "$lines"
    if [[ "$rc" -eq 0 ]] && printf '%s' "$reply" | jq -e '.type == "pane_read" and (.read.text | type == "string")' >/dev/null 2>&1; then
      log_dir=".claude/workflow/issue-$issue/logs/$ctx"
      mkdir -p "$log_dir"
      printf '%s' "$reply" | jq -r '.read.text' | tr -d '\r' >"$log_dir/herdr-agent.txt.tmp"
      mv "$log_dir/herdr-agent.txt.tmp" "$log_dir/herdr-agent.txt"
      output_file="$(jq -cn --arg f "$log_dir/herdr-agent.txt" '$f' | tr -d '\r')"
    elif [[ "$rc" -eq 1 ]]; then
      set_herdr_error "$(printf '%s' "$reply" | jq -r '.error.code // "herdr_error"' 2>/dev/null || echo herdr_error)" \
        "$(printf '%s' "$reply" | jq -r '.error.message // ""' 2>/dev/null || echo "")"
    else
      set_herdr_error "boundary_exit_$rc" "$(tr -d '\r' <"$herdr_err_file" | tail -n 1)"
    fi
  fi
  if [[ "$herdr_error" != null ]]; then
    reason "Herdr could not be consulted ($(printf '%s' "$herdr_error" | jq -r '.code')); this is a runtime failure, not a verdict on the work"
  fi
else
  reason "no agent was started for $ctx"
fi
reason "agent state '$agent_status' proves nothing about the work; only the report and the worktree do"

# --- exhaustion evidence (diagnostic, never a status) ---------------------
# The profile of the record may carry an `exhausted` pattern (Herdr's
# configuration, see herdr-agent.sh): when the saved pane text matches it, the
# provider of that profile reported no usage left. That is reported here and
# changes nothing — the status still comes from the report and the worktree,
# and the decision to restart the role on its fallback profile stays with the
# orchestrator.
exhausted_evidence=null
exhausted_pattern="$(printf '%s' "$record" | jq -r '.profile.exhausted // empty')"
if [[ -n "$exhausted_pattern" ]]; then
  exhausted_evidence=false
  if [[ "$output_file" != null ]]; then
    saved_output="$(printf '%s' "$output_file" | jq -r '.')"
    if [[ -f "$saved_output" ]] && grep -Eq -- "$exhausted_pattern" "$saved_output"; then
      exhausted_evidence=true
    fi
  fi
  if [[ "$exhausted_evidence" == false ]] && printf '%s' "$record" | jq -e '.exhausted | type == "object"' >/dev/null 2>&1; then
    exhausted_evidence=true
  fi
  [[ "$exhausted_evidence" == false ]] \
    || reason "the pane of $ctx matches the exhaustion pattern of its profile; the provider reports no usage left (a runtime state, not a verdict on the work)"
fi

# --- decision (evidence only) ---------------------------------------------
last_prompt_outcome="$(printf '%s' "$record" | jq -r '.lastPrompt.outcome // empty')"
last_answer="$(printf '%s' "$record" | jq -r '.lastAnswer.decision // empty')"
report_value="$(printf '%s' "$report_status" | jq -r '.')"
status=""
if [[ "$report_value" == BLOCKED ]]; then
  status=BLOCKED
  reason "the implementer reported IMPLEMENTATION_STATUS: BLOCKED"
elif [[ "$last_answer" == cancel && "$agent_status" == gone ]]; then
  status=BLOCKED
  reason "the user cancelled the agent's dialog and the agent is gone"
elif [[ "$report_value" == null ]]; then
  status=MISSING
elif [[ "$report_value" == MALFORMED ]]; then
  status=AMBIGUOUS
elif [[ "$last_prompt_outcome" =~ ^(pending|ambiguous|unresolved)$ ]]; then
  status=AMBIGUOUS
  reason "the last prompt of $ctx is $last_prompt_outcome; run herdr-agent.sh observe before trusting the report"
elif [[ "$mode" == package && "$dirty" == true ]]; then
  status=INCOMPLETE
  reason "the package worktree has uncommitted changes ($modified modified, $untracked untracked); the merger refuses dirty worktrees"
elif [[ "$mode" == package && "$commits" == 0 ]]; then
  status=INCOMPLETE
  reason "the package branch has no commits on top of $base"
elif [[ "$branch_mismatch" == true ]]; then
  status=INCOMPLETE
else
  status="$report_value"
  case "$mode:$report_value" in
    package:READY_FOR_MERGE | single:READY_FOR_VERIFICATION) ;;
    *) reason "IMPLEMENTATION_STATUS $report_value is the status of the other mode ($mode mode expects $([[ "$mode" == package ]] && echo READY_FOR_MERGE || echo READY_FOR_VERIFICATION)); the verifier decides" ;;
  esac
fi

case "$status" in
  READY_FOR_MERGE | READY_FOR_VERIFICATION) exit_code=0 ;;
  BLOCKED) exit_code=7 ;;
  *) exit_code=3 ;;
esac

result="$(jq -cn \
  --arg status "$status" --argjson reportStatus "$report_status" --arg reportFile "$report" --arg mode "$mode" \
  --argjson dirty "$dirty" --argjson untracked "$untracked" --argjson modified "$modified" --argjson commits "$commits" \
  --argjson base "$base_used" --arg branch "$current_branch" --argjson branchMismatch "$branch_mismatch" \
  --arg agentStatus "$agent_status" --argjson herdrError "$herdr_error" --argjson outputFile "$output_file" \
  --argjson role "$role_value" --argjson exhausted "$exhausted_evidence" \
  --args '{status: $status, reportStatus: $reportStatus, reportFile: $reportFile, mode: $mode, role: $role,
    evidence: {dirty: $dirty, untracked: $untracked, modified: $modified, commits: $commits, base: $base,
      branch: $branch, branchMismatch: $branchMismatch, agentStatus: $agentStatus, herdrError: $herdrError,
      exhausted: $exhausted, outputFile: $outputFile},
    reasons: $ARGS.positional}' -- "${reasons[@]}" | tr -d '\r')"
result_file=".claude/workflow/issue-$issue/herdr/$ctx.result.json"
printf '%s\n' "$result" >"$result_file.tmp"
mv "$result_file.tmp" "$result_file"
printf '%s\n' "$result"
exit "$exit_code"
