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
#   herdr-result.sh role    <issue|select> <ctx> --report <path> --status-key <KEY>
#                           --accept <ERE> [--blocked <ERE>] [--lines <n>]
#
# `collect` is the implementer path below; `role` (see cmd_role) reads the
# result of a non-implementer workflow role from its report file, checking the
# optional record's startedAt for freshness, and runs no git command.
#
# <ctx> is wp-<id> (package mode: the implementer committed on its package
# branch inside .claude/worktrees/issue-<n>/wp-<id>) or single (the implementer
# worked uncommitted in the main working tree). The context record of
# herdr-context.sh/herdr-agent.sh (.claude/worktrees/workflow/issue-<n>/herdr/<ctx>.json)
# names the path, the branch, the agent and the outcome of the last prompt and
# answer.
#
# Evidence, each part guarded so that a Herdr failure never hides the git
# evidence:
#   report    the file of --report: missing or stale -> reportStatus null. A
#             report is stale only when its mtime (whole epoch seconds) is
#             strictly before the record's parseable startedAt; an mtime in
#             the start second is current. Missing or invalid times keep the
#             report current. For a current report, its LAST
#             `IMPLEMENTATION_STATUS: <value>` line, where <value> must be one
#             of READY_FOR_MERGE, READY_FOR_VERIFICATION, BLOCKED (the set of
#             agents/issue-implementer.md); no such line or another value ->
#             reportStatus MALFORMED
#   worktree  `git status --porcelain` of the recorded path (dirty, untracked,
#             modified), the checked-out branch against the recorded one
#             (branchMismatch), and `git rev-list --count <base>..HEAD`
#             (commits). <base> is --base (resolved to a SHA in the main
#             working tree, where collect runs, so HEAD or a relative ref means
#             the caller's commit; evidence.base is that SHA) or, in package mode,
#             issue/<n>-integration when that branch is an ancestor of the
#             worktree's HEAD (a wave after the first), otherwise the merge
#             base of the package branch and the main working tree's HEAD.
#             In single mode the implementer never commits, so commits is
#             null unless --base is given.
#   agent     best effort: `agent get` -> agentStatus (gone when Herdr no
#             longer knows the agent, unavailable when Herdr cannot be reached,
#             unstarted when no agent was ever started); the pane text of
#             `agent read --source recent-unwrapped --lines <n>` (default 200)
#             is saved to .claude/worktrees/workflow/issue-<n>/logs/<ctx>/herdr-agent.txt
#             (outputFile). A Herdr failure is reported in evidence.herdrError
#             {code, message} and changes no status.
#
# Decision, in this order (first match wins):
#   report BLOCKED                                          -> BLOCKED
#   lastAnswer.decision cancel and the agent is gone        -> BLOCKED
#   no report file or a stale report                        -> MISSING
#   report MALFORMED                                        -> AMBIGUOUS
#   lastPrompt.outcome pending|ambiguous|unresolved         -> AMBIGUOUS
#   package mode, record commit orchestrator, report
#     READY_FOR_MERGE, dirty, commits 0, no branchMismatch  -> READY_FOR_COMMIT
#   READY_* and package mode and (dirty or commits 0)       -> INCOMPLETE
#   READY_* and branchMismatch                              -> INCOMPLETE
#   READY_FOR_MERGE / READY_FOR_VERIFICATION                -> that value
#   anything else                                           -> AMBIGUOUS
# Then: MISSING or INCOMPLETE while evidence.herdrError.code is agent_not_idle
# -> WORKING (the agent was still working; the settle was premature).
#
# The top-level `commit` field of the context record ("self" or
# "orchestrator", written by herdr-agent.sh start from the profile; absent ->
# "self") says who commits a package. With "orchestrator" the implementer
# leaves its work uncommitted and READY_FOR_COMMIT tells the orchestrator to
# commit the owned paths (work-packages.sh commit) and collect again; with
# "self" a dirty package stays INCOMPLETE. It is reported as evidence.commit.
#
# stdout: one JSON object {"status", "reportStatus", "reportFile", "mode",
# "role" (the logical workflow role of the record, null when the agent was
# started before roles existed; diagnostic only, it decides nothing),
# "fields" (the same object as `role` emits: the last value of every
# `^[A-Z][A-Z_ ]*:` line of the report, e.g. fields.BLOCKER; {} when the
# report is missing or stale; it decides nothing),
# "evidence": {"commit", "dirty", "untracked", "modified", "commits", "base", "branch",
# "branchMismatch", "reportStale", "reportMtime", "startedAt", "agentStatus",
# "herdrError", "exhausted" (true when the
# saved pane text matches the `exhausted` pattern of the record's profile,
# false when it does not, null when the profile declares none — it never
# changes the status), "usagePause" (null or the six diagnostic pause fields),
# "outputFile"}, "reasons": [...]},
# also written to .claude/worktrees/workflow/issue-<n>/herdr/<ctx>.result.json.
#
# Exit codes: 0 READY_FOR_MERGE or READY_FOR_VERIFICATION (hand over to the
# merger/verifier) or READY_FOR_COMMIT (the orchestrator commits the owned
# paths, then collects again); 3 MISSING, INCOMPLETE or AMBIGUOUS (the
# orchestrator may continue the package within CLAUDE_ISSUE_MAX_CONTINUATIONS);
# 7 BLOCKED; 8 WORKING (wait again; it is no continuation);
# 5 STALE_ATTEMPT; 6 LOCK_TIMEOUT or PUBLISH_FAILED (the current attempt could
# not publish; collect again);
# 64 usage or missing jq; 2 precondition (not the main working tree, no
# context record, worktree path missing, staged report without a chain).
#
# The script never sends keys, never prompts or starts agents and runs no git
# command that writes.
#
# Attempt fence (`role` and `collect`; scripts/attempt-fence.sh). The effective
# report is --report when it lies under attempts/<ctx>/g<k>/ of the issue's
# workflow directory; otherwise the last `REPORT:` line of herdr/<ctx>.prompt.md
# when that lies there, replacing a canonical --report; otherwise --report, and
# nothing below applies (APPROVE, the browser probe, the selector). `reportFile`
# is the effective report, `canonicalReport` the path it publishes to.
#   generation k is not the current one -> status STALE_ATTEMPT, exit 5, one
#     reject record, no publish, no status taken from the report
#   current generation, the report ends the attempt (accepted, BLOCKED) -> the
#     staged tree is published before the status returns. Publishing refused:
#     STALE_ATTEMPT, exit 5; lock timeout: LOCK_TIMEOUT, exit 6; any other
#     failure: PUBLISH_FAILED, exit 6
#   MISSING, MALFORMED and every interrupted result (WORKING, INCOMPLETE,
#     AMBIGUOUS, READY_FOR_COMMIT, a cancelled agent) publish nothing
# A refusal carries {status, reportStatus: null, reportFile, canonicalReport,
# ctx, evidence: {fence}, reasons} and never touches herdr/<ctx>.result.json:
# the result of the newer attempt stays. A stale generation is refused before
# any pane is read. A staged report without a readable chain is exit 2.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
herdr_sh="$script_dir/herdr.sh"
attempt_fence_sh="$script_dir/attempt-fence.sh"

usage() {
  cat >&2 <<'USAGE'
usage: herdr-result.sh collect <issue> <ctx> --report <path> [--base <ref>] [--lines <n>]
       herdr-result.sh role    <issue|select> <ctx> --report <path> --status-key <KEY>
                               --accept <ERE> [--blocked <ERE>] [--lines <n>]
USAGE
  exit 64
}

fail() {
  local code="$1"
  shift
  echo "herdr-result.sh: $*" >&2
  exit "$code"
}

# Set report_stale and report_mtime for a report relative to its agent start.
report_staleness() {
  local report_path="$1" started_at="$2" started_epoch mtime
  report_stale=false
  report_mtime=""
  [[ -f "$report_path" && -n "$started_at" ]] || return 0
  started_epoch="$(jq -nr --arg started "$started_at" '$started | fromdateiso8601' 2>/dev/null | tr -d '\r')" || return 0
  [[ "$started_epoch" =~ ^-?[0-9]+$ ]] || return 0
  mtime="$(stat -c %Y -- "$report_path" 2>/dev/null)" || mtime="$(stat -f %m "$report_path" 2>/dev/null)" || return 0
  mtime="${mtime//$'\r'/}"
  [[ "$mtime" =~ ^-?[0-9]+$ ]] || return 0
  report_mtime="$(jq -nr --argjson epoch "$mtime" '$epoch | todateiso8601' 2>/dev/null | tr -d '\r')" || { report_mtime=""; return 0; }
  [[ -n "$report_mtime" ]] || return 0
  if (( mtime < started_epoch )); then report_stale=true; fi
}

# Print the `fields` JSON object of a report: the last value (trimmed) of
# every `^[A-Z][A-Z_ ]*:` line, keyed by its key. Shared by `role` and
# `collect`; the caller passes only a current (existing, not stale) report and
# uses '{}' otherwise.
report_fields() {
  local report_path="$1"
  tr -d '\r' <"$report_path" | awk '
    match($0, /^[A-Z][A-Z_ ]*:/) {
      k = substr($0, 1, RLENGTH - 1)
      v = substr($0, RLENGTH + 1)
      sub(/^[ \t]+/, "", v)
      sub(/[ \t]+$/, "", v)
      printf "%s\t%s\n", k, v
    }' | jq -R -s '
      split("\n") | map(select(length > 0) | split("\t") | {(.[0]): (.[1:] | join("\t"))}) | (add // {})' | tr -d '\r'
}

# --- attempt fence --------------------------------------------------------
# Sets staged_generation and staged_canonical when <path> lies under
# attempts/<ctx>/g<k>/ of the workflow directory of <issue>.
staged_report_parts() {
  local path="${1//\\//}" issue="$2" ctx="$3" pattern
  pattern="^(.*/)?(\.claude/worktrees/workflow/issue-$issue/)attempts/$ctx/g([1-9][0-9]*)/(.+)\$"
  [[ "$path" =~ $pattern ]] || return 1
  staged_generation="${BASH_REMATCH[3]}"
  staged_canonical="${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[4]}"
  case "/$path/" in */../* | */./*) return 1 ;; esac
}

# Same reading as prompt_report_path of herdr-agent.sh: the last REPORT: line.
prompt_report_line() {
  [[ -f "$1" ]] || return 0
  tr -d '\r' <"$1" | sed -n -E 's/^REPORT:[[:space:]]*//p' | tail -n 1 | sed -E 's/[[:space:]]+$//'
}

# Ends the script with a refusal: no status from the report, no result file.
fence_refuse() {
  local status="$1" exit_code="$2" ctx="$3" fence_output="$4" reason_text="$5"
  jq -cn --arg status "$status" --arg reportFile "$effective_report" --arg canonicalReport "$canonical_report" \
    --arg ctx "$ctx" --arg fence "$fence_output" --arg reason "$reason_text" \
    '{status: $status, reportStatus: null, reportFile: $reportFile, canonicalReport: $canonicalReport, ctx: $ctx,
      evidence: {fence: ($fence | fromjson? // null)}, reasons: [$reason]}' | tr -d '\r'
  exit "$exit_code"
}

# Sets effective_report, canonical_report and, for the current generation of a
# staged report, fence_token. Refuses a generation other than the current one.
resolve_report() {
  local issue="$1" ctx="$2" given="$3" workflow_dir="$4" prompt_report entry rc=0 current output
  effective_report="$given"
  canonical_report="$given"
  fence_token=""
  [[ "$issue" != select ]] || return 0
  if staged_report_parts "$given" "$issue" "$ctx"; then
    canonical_report="$staged_canonical"
  else
    prompt_report="$(prompt_report_line "$workflow_dir/herdr/$ctx.prompt.md")"
    staged_report_parts "$prompt_report" "$issue" "$ctx" || return 0
    effective_report="$prompt_report"
  fi
  entry="$(bash "$attempt_fence_sh" current "$issue" "$ctx" 2>/dev/null)" || rc=$?
  (( rc == 0 )) || fail 2 "staged report $effective_report of $ctx, but no readable generation chain (attempt-fence.sh current: exit $rc)"
  current="$(printf '%s' "$entry" | jq -r '.generation' | tr -d '\r')"
  if [[ "$current" == "$staged_generation" ]]; then
    fence_token="$(printf '%s' "$entry" | jq -r '.token' | tr -d '\r')"
    return 0
  fi
  output="$(bash "$attempt_fence_sh" check "$issue" "$ctx" --token "$ctx:$staged_generation:superseded" --operation herdr-result 2>&1)" || rc=$?
  case "$rc" in
    5) fence_refuse STALE_ATTEMPT 5 "$ctx" "$output" "generation $staged_generation of $ctx is not the current generation $current; its report is ignored and nothing is published" ;;
    6) fence_refuse LOCK_TIMEOUT 6 "$ctx" "$output" "the fence lock timed out while rejecting generation $staged_generation of $ctx; nothing was published" ;;
    *) fail 2 "generation $staged_generation of $ctx could not be rejected (attempt-fence.sh check: exit $rc): $output" ;;
  esac
}

# Publishes the staged tree of the current generation; a no-op for a canonical
# report. Returns only when the tree is published. The caller decides that the
# attempt ended.
publish_attempt() {
  local issue="$1" ctx="$2" output rc=0
  [[ -n "$fence_token" ]] || return 0
  output="$(bash "$attempt_fence_sh" publish "$issue" "$ctx" --token "$fence_token" 2>&1)" || rc=$?
  if (( rc == 0 )) && printf '%s' "$output" | jq -e '.published == true' >/dev/null 2>&1; then return 0; fi
  case "$rc" in
    5) fence_refuse STALE_ATTEMPT 5 "$ctx" "$output" "a newer generation of $ctx superseded this attempt before it published; nothing was published" ;;
    6) fence_refuse LOCK_TIMEOUT 6 "$ctx" "$output" "the fence lock timed out while publishing $ctx; nothing was published, collect again" ;;
    *) fence_refuse PUBLISH_FAILED 6 "$ctx" "$output" "publishing the attempt of $ctx failed (exit $rc); its status is withheld, collect again" ;;
  esac
}

# --- role results (ISSUE-017) ---------------------------------------------
# `role` is the result reader of the non-implementer workflow roles (selector,
# planner, work-package planner, ...). They own no worktree, so there is no git
# evidence to weigh: the status comes from the report file the role wrote,
# subject to the record's startedAt freshness check. This command runs no git
# command at all, sends nothing to
# a pane and never derives a status from the agent state or the pane text.
#
#   herdr-result.sh role <issue|select> <ctx> --report <path> --status-key <KEY>
#                        --accept <ERE> [--blocked <ERE>] [--lines <n>]
#
# The LAST line of the report whose prefix is exactly `<KEY>:` decides (the key
# may contain spaces, e.g. `WORK PACKAGES`). Its value, trimmed:
#   matches --blocked (default BLOCKED)  -> that value, exit 7
#   matches --accept                     -> that value, exit 0
#   anything else, or no such line       -> MALFORMED, exit 3
#   no report file, or a report older than the record's startedAt -> MISSING, exit 3
# `fields` carries the last value of every `^[A-Z][A-Z_ ]*:` line of the report
# so the orchestrator reads named values instead of the file. The agent
# evidence (`agent get`, `agent read`) is best effort and decides nothing: a
# Herdr failure lands in evidence.herdrError and changes no status.
cmd_role() {
  local issue ctx report="" status_key="" accept="" blocked="BLOCKED" lines=200
  issue="${1:-}"
  ctx="${2:-}"
  [[ "$issue" =~ ^([1-9][0-9]*|select)$ ]] || usage
  [[ "$ctx" =~ ^(wp-[a-z0-9]+(-[a-z0-9]+)*|single|role-[a-z]+(-[a-z]+)*)$ ]] || usage
  [[ "$issue" != select || "$ctx" == role-sel ]] || usage
  shift 2
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --report) [[ $# -ge 2 ]] || usage; report="$2"; shift 2 ;;
      --report=*) report="${1#--report=}"; shift ;;
      --status-key) [[ $# -ge 2 ]] || usage; status_key="$2"; shift 2 ;;
      --status-key=*) status_key="${1#--status-key=}"; shift ;;
      --accept) [[ $# -ge 2 ]] || usage; accept="$2"; shift 2 ;;
      --accept=*) accept="${1#--accept=}"; shift ;;
      --blocked) [[ $# -ge 2 ]] || usage; blocked="$2"; shift 2 ;;
      --blocked=*) blocked="${1#--blocked=}"; shift ;;
      --lines) [[ $# -ge 2 ]] || usage; lines="$2"; shift 2 ;;
      --lines=*) lines="${1#--lines=}"; shift ;;
      *) usage ;;
    esac
  done
  [[ -n "$report" && -n "$status_key" && -n "$accept" ]] || usage
  [[ "$status_key" =~ ^[A-Z][A-Z_\ ]*$ ]] || fail 64 "--status-key must match [A-Z][A-Z_ ]*, got '$status_key'"
  [[ "$lines" =~ ^[1-9][0-9]*$ ]] || fail 64 "--lines must be a positive integer, got '$lines'"

  local root
  root="$(git rev-parse --show-toplevel 2>/dev/null)" || fail 2 "not inside a git repository"
  [[ "$(git rev-parse --git-dir)" == "$(git rev-parse --git-common-dir)" ]] \
    || fail 2 "run herdr-result.sh from the main working tree, not from a linked worktree"
  cd "$root"
  jq --version >/dev/null 2>&1 || fail 64 "jq is required by the Herdr scripts of the issue-workflow plugin"

  local workflow_dir
  if [[ "$issue" == select ]]; then workflow_dir=".claude/worktrees/workflow/select"; else workflow_dir=".claude/worktrees/workflow/issue-$issue"; fi

  local reasons=()
  role_reason() { reasons+=("$1"); }

  # Read the optional record before the report, but emit its reason after the
  # report reason to preserve the existing diagnostic order.
  local agent_status=unstarted herdr_error=null output_file=null record="" record_file agent_name role_value=null started_at="" record_reason=""
  record_file="$workflow_dir/herdr/$ctx.json"
  if [[ -f "$record_file" ]]; then
    record="$(cat "$record_file")"
    agent_name="$(printf '%s' "$record" | jq -r '.agentName // empty' 2>/dev/null || echo "")"
    role_value="$(printf '%s' "$record" | jq -c '.role // null' 2>/dev/null | tr -d '\r' || echo null)"
    started_at="$(printf '%s' "$record" | jq -r '.startedAt | if type == "string" then . else empty end' 2>/dev/null | tr -d '\r' || true)"
  else
    agent_name=""
    record_reason="no context record for $ctx ($record_file); the report is the whole evidence"
  fi

  # --- report evidence (the only decisive input) ---------------------------
  resolve_report "$issue" "$ctx" "$report" "$workflow_dir"
  report="$effective_report"
  local status="" report_status=null fields='{}' line value prefix
  prefix="$status_key:"
  report_staleness "$report" "$started_at"
  if [[ "$report_stale" == true ]]; then
    status=MISSING
    role_reason "report $report predates the agent's start at $started_at (mtime $report_mtime); it is the result of a previous attempt and is ignored"
  elif [[ -f "$report" ]]; then
    line="$(tr -d '\r' <"$report" | awk -v p="$prefix" 'index($0, p) == 1' | tail -n 1 || true)"
    fields="$(report_fields "$report")"
    if [[ -z "$line" ]]; then
      status=MALFORMED
      role_reason "report $report has no '$status_key:' line"
    else
      value="${line#"$prefix"}"
      value="${value#"${value%%[![:space:]]*}"}"
      value="${value%"${value##*[![:space:]]}"}"
      report_status="$(jq -cn --arg v "$value" '$v' | tr -d '\r')"
      if [[ -z "$value" ]]; then
        status=MALFORMED
        role_reason "the '$status_key:' line of $report carries no value"
      elif grep -Eq -- "^($blocked)\$" <<<"$value"; then
        status="$value"
        role_reason "the role reported $status_key: $value"
      elif grep -Eq -- "^($accept)\$" <<<"$value"; then
        status="$value"
      else
        status=MALFORMED
        role_reason "the '$status_key:' line of $report carries the unexpected value '$value'"
      fi
    fi
  else
    status=MISSING
    role_reason "report file $report does not exist; the role wrote no result"
  fi

  # --- agent evidence (best effort, never decisive) ------------------------
  [[ -z "$record_reason" ]] || role_reason "$record_reason"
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
      0) agent_status="$(printf '%s' "$reply" | jq -r '.agent.agent_status // "unknown"' 2>/dev/null || echo unknown)" ;;
      1)
        code="$(printf '%s' "$reply" | jq -r '.error.code // "herdr_error"' 2>/dev/null || echo herdr_error)"
        message="$(printf '%s' "$reply" | jq -r '.error.message // ""' 2>/dev/null || echo "")"
        case "$code" in
          not_found | agent_not_found) agent_status=gone ;;
          *) agent_status=unavailable; set_herdr_error "$code" "$message" ;;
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
        local log_dir="$workflow_dir/logs/$ctx"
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
      role_reason "Herdr could not be consulted ($(printf '%s' "$herdr_error" | jq -r '.code')); this is a runtime failure, not a verdict on the work"
    fi
  fi
  role_reason "agent state '$agent_status' proves nothing about the work; only the report does"

  local exit_code
  case "$status" in
    MISSING | MALFORMED) exit_code=3 ;;
    *)
      if grep -Eq -- "^($blocked)\$" <<<"$status"; then exit_code=7; else exit_code=0; fi
      publish_attempt "$issue" "$ctx"
      ;;
  esac

  local result result_file
  result="$(jq -cn \
    --arg status "$status" --argjson reportStatus "$report_status" --arg reportFile "$report" \
    --arg canonicalReport "$canonical_report" --arg ctx "$ctx" --arg statusKey "$status_key" --argjson role "$role_value" --argjson fields "$fields" \
    --arg agentStatus "$agent_status" --argjson herdrError "$herdr_error" --argjson outputFile "$output_file" \
    --argjson reportStale "$report_stale" --arg reportMtime "$report_mtime" --arg startedAt "$started_at" \
    --args '{status: $status, reportStatus: $reportStatus, reportFile: $reportFile, canonicalReport: $canonicalReport, ctx: $ctx,
      statusKey: $statusKey, role: $role, fields: $fields,
      evidence: {agentStatus: $agentStatus, herdrError: $herdrError, outputFile: $outputFile,
        reportStale: $reportStale, reportMtime: (if $reportMtime == "" then null else $reportMtime end),
        startedAt: (if $startedAt == "" then null else $startedAt end)},
      reasons: $ARGS.positional}' -- "${reasons[@]}" | tr -d '\r')"
  result_file="$workflow_dir/herdr/$ctx.result.json"
  mkdir -p "$(dirname "$result_file")"
  printf '%s\n' "$result" >"$result_file.tmp"
  mv "$result_file.tmp" "$result_file"
  printf '%s\n' "$result"
  exit "$exit_code"
}

command_name="${1:-}"
if [[ "$command_name" == role ]]; then
  shift
  cmd_role "$@"
fi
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

record_file=".claude/worktrees/workflow/issue-$issue/herdr/$ctx.json"
[[ -f "$record_file" ]] || fail 2 "no context record for issue $issue/$ctx ($record_file); nothing to collect"
record="$(cat "$record_file")"
started_at="$(printf '%s' "$record" | jq -r '.startedAt | if type == "string" then . else empty end' 2>/dev/null | tr -d '\r' || true)"
printf '%s' "$record" | jq -e '(.path | type == "string") and (.branch | type == "string")' >/dev/null 2>&1 \
  || fail 2 "context record $record_file has no path/branch"
path="$(printf '%s' "$record" | jq -r '.path')"
recorded_branch="$(printf '%s' "$record" | jq -r '.branch')"
if [[ "$ctx" == single ]]; then mode=single; else mode=package; fi
[[ -d "$path" ]] || fail 2 "the recorded working tree $path of $ctx does not exist"

reasons=()
reason() { reasons+=("$1"); }

# --- report evidence ------------------------------------------------------
resolve_report "$issue" "$ctx" "$report" ".claude/worktrees/workflow/issue-$issue"
report="$effective_report"
# Only the last IMPLEMENTATION_STATUS line of the report counts; the values
# are the ones agents/issue-implementer.md documents. Anything else is
# MALFORMED, never guessed.
report_status=null
report_line=""
report_fields_json='{}'
report_staleness "$report" "$started_at"
if [[ "$report_stale" == true ]]; then
  reason "report $report predates the agent's start at $started_at (mtime $report_mtime); it is the result of a previous attempt and is ignored"
elif [[ -f "$report" ]]; then
  report_fields_json="$(report_fields "$report")"
  [[ -n "$report_fields_json" ]] || report_fields_json='{}'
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
base_given=false
[[ -z "$base" ]] || base_given=true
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
if [[ "$base_given" == true ]]; then
  # A passed --base is a ref of the caller, who runs in the main working tree
  # (so does this script): resolve it here, not in the package worktree, where
  # HEAD or a relative ref would mean something else. The object database is
  # shared, so the SHA counts in the worktree.
  base_sha="$(git rev-parse --verify --quiet "$base^{commit}" 2>/dev/null | tr -d '\r' || true)"
  if [[ -n "$base_sha" ]]; then
    commits="$(git -C "$path" rev-list --count "$base_sha..HEAD" 2>/dev/null | tr -d '\r' || true)"
    [[ -n "$commits" ]] || commits=null
    base_used="$(jq -cn --arg b "$base_sha" '$b' | tr -d '\r')"
    [[ "$base" == "$base_sha" ]] || reason "--base '$base' was resolved in the main working tree to $base_sha"
    base="$base_sha"
  else
    reason "base ref '$base' not found in the main working tree; commits could not be counted"
  fi
elif [[ -n "$base" ]]; then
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
      log_dir=".claude/worktrees/workflow/issue-$issue/logs/$ctx"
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
# changes nothing — the status still comes from the report and the worktree.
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

# The pause record is diagnostic evidence. Only the six named fields leave it;
# a wake is pending only while its armed event has not been consumed.
usage_pause_evidence=null
usage_pause_file=".claude/worktrees/workflow/issue-$issue/recovery/usage-pause/$ctx.json"
if [[ -f "$usage_pause_file" ]]; then
  usage_pause_evidence="$(jq -c '{state,cycles,pausedAt,resetAt,nextWakeAt:(if .wake.armedAt != null and .wake.consumedAt == null then .wake.dueAt else null end),resumedAt}' "$usage_pause_file" 2>/dev/null || true)"
  [[ -n "$usage_pause_evidence" ]] || usage_pause_evidence=null
fi

# --- decision (evidence only) ---------------------------------------------
last_prompt_outcome="$(printf '%s' "$record" | jq -r '.lastPrompt.outcome // empty')"
last_answer="$(printf '%s' "$record" | jq -r '.lastAnswer.decision // empty')"
report_value="$(printf '%s' "$report_status" | jq -r '.')"
# Who commits the package: the implementer (self, the default and every record
# written before the key existed) or the orchestrator (herdr-agent.sh start
# records the profile's `commit = orchestrator`).
commit_mode="$(printf '%s' "$record" | jq -r '.commit // "self"' | tr -d '\r')"
[[ "$commit_mode" == orchestrator ]] || commit_mode=self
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
elif [[ "$mode" == package && "$commit_mode" == orchestrator && "$report_value" == READY_FOR_MERGE \
  && "$dirty" == true && "$commits" == 0 && "$branch_mismatch" == false ]]; then
  status=READY_FOR_COMMIT
  reason "the record delegates the commit to the orchestrator: the implementer left its READY_FOR_MERGE work uncommitted; commit it with work-packages.sh commit, then collect again"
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

# A read refused with agent_not_idle means the agent was still working when
# collect ran: the report is missing or unfinished because the settle was
# premature, not because the work failed. That is WORKING (exit 8), so the
# orchestrator waits again instead of spending a continuation.
herdr_error_code="$(printf '%s' "$herdr_error" | jq -r '.code? // empty' | tr -d '\r')"
if [[ ( "$status" == MISSING || "$status" == INCOMPLETE ) && "$herdr_error_code" == agent_not_idle ]]; then
  status=WORKING
  reason "agent still working; settled was premature (Herdr refused the read with agent_not_idle)"
fi

case "$status" in
  READY_FOR_MERGE | READY_FOR_VERIFICATION | READY_FOR_COMMIT) exit_code=0 ;;
  BLOCKED) exit_code=7 ;;
  WORKING) exit_code=8 ;;
  *) exit_code=3 ;;
esac

# The attempt ended only when the report itself carries the final status: a
# cancelled agent, READY_FOR_COMMIT and every incomplete result publish nothing.
case "$status" in
  READY_FOR_MERGE | READY_FOR_VERIFICATION | BLOCKED)
    if [[ "$status" == "$report_value" ]]; then publish_attempt "$issue" "$ctx"; fi
    ;;
esac

result="$(jq -cn \
  --arg status "$status" --argjson reportStatus "$report_status" --arg reportFile "$report" \
  --arg canonicalReport "$canonical_report" --arg mode "$mode" \
  --argjson dirty "$dirty" --argjson untracked "$untracked" --argjson modified "$modified" --argjson commits "$commits" \
  --argjson base "$base_used" --arg branch "$current_branch" --argjson branchMismatch "$branch_mismatch" \
  --arg agentStatus "$agent_status" --argjson herdrError "$herdr_error" --argjson outputFile "$output_file" \
  --argjson reportStale "$report_stale" --arg reportMtime "$report_mtime" --arg startedAt "$started_at" \
  --argjson role "$role_value" --argjson exhausted "$exhausted_evidence" --argjson usagePause "$usage_pause_evidence" --arg commitMode "$commit_mode" \
  --argjson fields "$report_fields_json" \
  --args '{status: $status, reportStatus: $reportStatus, reportFile: $reportFile, canonicalReport: $canonicalReport, mode: $mode, role: $role,
    fields: $fields,
    evidence: {commit: $commitMode, dirty: $dirty, untracked: $untracked, modified: $modified, commits: $commits, base: $base,
      branch: $branch, branchMismatch: $branchMismatch, agentStatus: $agentStatus, herdrError: $herdrError,
      reportStale: $reportStale, reportMtime: (if $reportMtime == "" then null else $reportMtime end),
      startedAt: (if $startedAt == "" then null else $startedAt end),
      exhausted: $exhausted, usagePause: $usagePause, outputFile: $outputFile},
    reasons: $ARGS.positional}' -- "${reasons[@]}" | tr -d '\r')"
result_file=".claude/worktrees/workflow/issue-$issue/herdr/$ctx.result.json"
printf '%s\n' "$result" >"$result_file.tmp"
mv "$result_file.tmp" "$result_file"
printf '%s\n' "$result"
exit "$exit_code"
