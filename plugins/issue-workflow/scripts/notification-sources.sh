#!/usr/bin/env bash
# Notification sources: the anti-corruption layer between the source modules and the
# Notifications module (contract issue-workflow-notification version 1,
# ../notification-contract.md, section Types). All knowledge about the event formats of
# queue, ledger, summary, the usage pause (#418) and decision events (#476) lives here.
# Library only: sourcing defines nsrc_* functions and NSRC_* variables and runs nothing.
# It reads the ports below, prints, and writes nothing.
#
# nsrc_queue <cursor|null>              cursor {seq,hash}
# nsrc_ledger <issue> <cursor|null>     cursor {runId,seq,hash}
# nsrc_summary <issue> <cursor|null>    cursor {epoch,status,fingerprint}
#   Print one object {cursor,candidates}: the new cursor and the new facts in source
#   order. A null cursor starts at zero; a source without events has seq 0, hash genesis.
# nsrc_decision                         one iw.decision-event on stdin
#   Prints {event,candidates}: the validated event reduced to its contract fields. The
#   caller dedupes on eventId and supersedes by decisionId.
#
# A candidate is a contract notification without contract, version, id, seq and
# recordedAt. It holds enums, ids, numbers and timestamps only; a field the source does
# not have is null.
#
# Returns (never exits, prints nothing on failure): 0 ok; 3 source does not exist;
# 4 invalid decision event or invalid argument; 6 source unavailable; 7 source diverged
# or corrupt.
#
# Ports (overrides): CLAUDE_ISSUE_NOTIFICATIONS_QUEUE (issue-queue.sh),
# CLAUDE_ISSUE_NOTIFICATIONS_LEDGER (execution-ledger.sh),
# CLAUDE_ISSUE_NOTIFICATIONS_SUMMARY (workflow-summary.sh).

NSRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# \A and \z instead of ^ and $: no value passes with a trailing newline.
NSRC_DEFS='
def deny: test("(\\A|[/._:-])(ghp_|gho_|ghs_|ghu_|ghr_|github_pat_|glpat-|sk-|xox|AKIA|Bearer)");
def pat($re): type == "string" and test($re) and (deny | not);
def nullor(f): . == null or f;
def count: type == "number" and . >= 0 and . == floor and . <= 9007199254740991;
def positive: count and . > 0;
def id: pat("\\A[A-Za-z0-9][A-Za-z0-9._:-]{0,199}\\z");
def word: pat("\\A[A-Za-z][A-Za-z0-9_-]{0,63}\\z");
def repo: pat("\\A[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}\\z");
def iso: type == "string" and test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z");
def attempt: type == "object" and (.ctx | nullor(id)) and (.generation | nullor(count))
  and (.attemptId | nullor(id));
def attempt_of: {ctx, generation, attemptId} | if all(.[]; . == null) then null else . end;
def need(f): if f then . else error("invalid") end;
def candidate($type; $name; $stream):
  {type:$type, repo:(.repo // null), issue:(.issue // null), jobId:(.jobId // null),
   runId:(.runId // null), attempt:(.attempt // null),
   source:{name:$name, stream:$stream, seq:.seq, ref:.ref},
   occurredAt:(.at // null), reason:(.reason // null), mode:(.mode // null), pr:(.pr // null)}
  | need((.repo | nullor(repo)) and (.issue | nullor(positive)) and (.jobId | nullor(id))
      and (.runId | nullor(id)) and (.attempt | nullor(attempt))
      and (.source.seq | nullor(count)) and (.source.ref | id)
      and (.occurredAt | nullor(iso)) and (.reason | nullor(word))
      and (.mode | nullor(. == "AUTO" or . == "APPROVE")) and (.pr | nullor(positive)));
def start: {seq:0, hash:"genesis"};
def events: need(all(.[]; type == "object" and .schema == 1 and (.seq | positive) and (.hash | id)));
'

# nsrc_port <source> <args...>: runs one port, sets NSRC_OUT, normalizes its exit code.
nsrc_port() {
  local source="$1" port rc=0
  shift
  case "$source" in
    queue) port="${CLAUDE_ISSUE_NOTIFICATIONS_QUEUE:-$NSRC_DIR/issue-queue.sh}" ;;
    ledger) port="${CLAUDE_ISSUE_NOTIFICATIONS_LEDGER:-$NSRC_DIR/execution-ledger.sh}" ;;
    *) port="${CLAUDE_ISSUE_NOTIFICATIONS_SUMMARY:-$NSRC_DIR/workflow-summary.sh}" ;;
  esac
  NSRC_OUT="$(env -u CLAUDE_ISSUE_ATTEMPT_FENCE bash "$port" "$@" </dev/null 2>/dev/null)" || rc=$?
  NSRC_OUT="${NSRC_OUT//$'\r'/}"
  case "$rc" in
    0|7) return "$rc" ;;
    3) [[ "$NSRC_OUT" != *'"invalid_summary"'* ]] || return 7
      return 3 ;;
    *) return 6 ;;
  esac
}

# nsrc_jq <program> [jq args...]: slurps NSRC_OUT; any failure is 7.
nsrc_jq() {
  local program="$1" out
  shift
  out="$(jq -cs "$@" "$NSRC_DEFS$program" <<<"$NSRC_OUT" 2>/dev/null)" || return 7
  [[ -n "$out" ]] || return 7
  printf '%s\n' "${out//$'\r'/}"
}

nsrc_issue() { [[ "${1:-}" =~ ^[1-9][0-9]{0,14}$ ]]; }

# Reads the whole event list, not only the part after the cursor: whether a job becomes
# queued and whether the queue becomes empty depend on the events before it.
nsrc_queue() {
  local cursor="${1:-null}"
  nsrc_port queue events || return $?
  # shellcheck disable=SC2016
  nsrc_jq '
    def waits: .status == "queued" and .authorized != true;
    events
    | need([.[].seq] == [range(1; length + 1)])
    | need(all(.[]; (.jobId | id) and (.status | word) and (.openJobs | count)))
    | ($cursor // start) as $c
    | need(if $c.seq == 0 then $c.hash == "genesis"
        else ($c.seq | positive) and .[$c.seq - 1].hash == $c.hash end)
    | . as $all
    | reduce .[] as $e ({waits:{}, open:0, candidates:[]};
        (if $e.seq <= $c.seq then []
         else ($e | {repo, issue, jobId, seq, ref:.hash, at, mode}) as $fact
           | (if ($e | waits) and (.waits[$e.jobId] != true)
              then [$fact | candidate("APPROVAL_REQUIRED"; "queue"; "queue")] else [] end)
           + (if .open > 0 and $e.openJobs == 0
              then [$fact | candidate("QUEUE_EMPTY"; "queue"; "queue")] else [] end)
         end) as $new
        | .candidates += $new | .waits[$e.jobId] = ($e | waits) | .open = $e.openJobs)
    | {cursor: ($all | if length == 0 then start else .[-1] | {seq, hash} end), candidates}
  ' --argjson cursor "$cursor"
}

# The ledger exists for AUTO runs only. It stores no stop reason, so reason is the final
# outcome. State paused is the usage pause of #418.
nsrc_ledger() {
  local issue="${1:-}" cursor="${2:-null}"
  nsrc_issue "$issue" || return 4
  nsrc_port ledger events "$issue" || return $?
  # shellcheck disable=SC2016
  nsrc_jq '
    def type_of:
      if .event == "finish" and .state == "stopped" then "WORKFLOW_BLOCKED"
      elif .event == "finish" and .state == "completed" then "ISSUE_COMPLETED"
      elif .event == "reopen" then "WORKFLOW_RESUMED"
      elif .state == "paused" and .prevState != "paused" then "USAGE_LIMIT_REACHED"
      elif .state == "running" and .prevState == "paused" then "WORKFLOW_RESUMED"
      else null end;
    events
    | need(all(.[]; .issue == $issue and (.runId | id) and (.event | word) and (.state | word)))
    | ($cursor // ({runId:null} + start)) as $c
    | (if $c.seq == 0 then need($c.hash == "genesis") | -1
       else ([range(length) as $i | select(.[$i] | .runId == $c.runId and .seq == $c.seq
           and .hash == $c.hash) | $i] | need(length == 1) | .[0]) end) as $at
    | {cursor: (if length == 0 then {runId:null} + start else .[-1] | {runId, seq, hash} end),
       candidates: [.[$at + 1:][] | type_of as $type | select($type != null)
         | {issue, runId, pr, seq, ref:.hash, at, attempt:attempt_of, reason:.finalOutcome}
         | candidate($type; "ledger"; "issue-\($issue)")]}
  ' --argjson issue "$issue" --argjson cursor "$cursor"
}

# SHA-256 of one string, or 6 without a hash tool.
nsrc_sha256() {
  local out
  if command -v sha256sum >/dev/null 2>&1; then out="$(printf '%s' "$1" | sha256sum)" || return 6
  else out="$(printf '%s' "$1" | shasum -a 256 2>/dev/null)" || return 6; fi
  [[ "${out%% *}" =~ ^[0-9a-f]{64}$ ]] || return 6
  printf '%s\n' "${out%% *}"
}

# The summary has no sequence: source.seq is null and the fingerprint is the ref. In
# mode AUTO the ledger owns completed, blocked and resumed.
nsrc_summary() {
  local issue="${1:-}" cursor="${2:-null}" facts canon fingerprint
  nsrc_issue "$issue" || return 4
  nsrc_port summary show "$issue" || return $?
  # shellcheck disable=SC2016
  facts="$(nsrc_jq '
    def ended: . == "stopped" or . == "completed";
    need(length == 1) | .[0]
    | need(type == "object" and .issue == $issue and (.mode == "AUTO" or .mode == "APPROVE")
        and (.status | word) and (.stopReason | nullor(word)) and (.pr | nullor(positive)))
    | need($cursor == null or (($cursor.epoch | count) and ($cursor.status | word)
        and ($cursor.fingerprint | id)))
    | {issue, mode, status, stopReason, pr, startedAt:(.timings.total.startedAt // null),
       finishedAt:(.timings.total.finishedAt // null),
       epoch:(($cursor.epoch // 0)
         + (if ($cursor.status | ended) and (.status | ended | not) then 1 else 0 end))}
  ' --argjson issue "$issue" --argjson cursor "$cursor")" || return $?
  canon="$(jq -c '[.issue, .mode, .status, .stopReason, .pr, .startedAt, .finishedAt, .epoch]' \
    <<<"$facts")" || return 7
  fingerprint="$(nsrc_sha256 "${canon//$'\r'/}")" || return $?
  NSRC_OUT="$facts"
  # shellcheck disable=SC2016
  nsrc_jq '
    def type_of:
      if .status == "stopped" and .stopReason == "provider_exhausted" then "USAGE_LIMIT_REACHED"
      elif .mode == "AUTO" then null
      elif .status == "completed" then "ISSUE_COMPLETED"
      elif .status != "stopped" then null
      elif .stopReason == "awaiting_manual_pr" or .stopReason == "awaiting_manual_merge"
        then "APPROVAL_REQUIRED"
      elif .stopReason == "user_cancelled" or .stopReason == "plan_rejected" then null
      else "WORKFLOW_BLOCKED" end;
    .[0]
    | {cursor: {epoch, status, fingerprint:$fingerprint},
       candidates: (if $cursor.fingerprint == $fingerprint then []
         else type_of as $type
           | if $type == null then []
             else [{issue, mode, pr, reason:.stopReason, at:.finishedAt, seq:null, ref:$fingerprint}
               | candidate($type; "summary"; "issue-\($issue)")] end
         end)}
  ' --argjson issue "$issue" --argjson cursor "$cursor" --arg fingerprint "$fingerprint"
}

# Contract iw.decision-event version 1 (#476). Unlisted fields such as a description or
# an excerpt are dropped; a listed field that fails its pattern refuses the event.
nsrc_decision() {
  NSRC_OUT="$(cat)" || return 4
  # shellcheck disable=SC2016
  nsrc_jq '
    need(length == 1) | .[0]
    | need(type == "object" and .schema == "iw.decision-event" and .version == 1)
    | need((.eventId | id) and (.repo | repo) and (.issue | positive)
        and (.sessionId | nullor(id)) and (.runId | nullor(id)) and (.attempt | nullor(attempt))
        and (.seq | count) and (.at | iso)
        and (.type == "decision" or .type == "problem" or .type == "solution")
        and (.status | pat("\\A[a-z][a-z_]{0,31}\\z"))
        and (if .type == "decision" then .decisionId | id else .decisionId | nullor(id) end))
    | {schema, version, eventId, repo, issue, sessionId, runId,
       attempt:(.attempt | if . == null then null else attempt_of end),
       seq, at, type, status, decisionId}
    | {event:., candidates: (if .type == "decision" and .status == "open"
        then [. + {ref:.eventId} | candidate("DECISION_REQUIRED"; "decision"; "issue-\(.issue)")]
        else [] end)}
  ' || return 4
}
