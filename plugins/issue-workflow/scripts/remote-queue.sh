#!/usr/bin/env bash
# Host-side queue adapter for the gateway queue.* operations. Stateless: every
# change is one hash-chained event of issue-queue.sh, run in the host workflow
# repository. Sourcing this file defines rq_* functions only.
#
# list   [--repo R]
# events [--repo R] [--after-seq n]
# enqueue    --repo R --issue N --mode APPROVE|AUTO [--priority P0..P3] --event-id E
# prioritize --repo R --job J --revision r --priority P0..P3 --event-id E
# pause|resume|cancel --repo R --job J --revision r --event-id E
#
# Repo allowlist (fail closed): canonical owner/repo ids from
# CLAUDE_ISSUE_REMOTE_QUEUE_REPOS (space separated), else $ACCESS_DIR/queue-repos
# (one per line, # comments). Only jobs in status queued are changed; a running
# job stays controllable only through the workflow operations. Remote enqueue
# never records an authorization. The adapter is no dispatch authority: it never
# starts a run, never types into a pane and never takes a job off the queue.
# Results: reads {contract,version,repo,headSeq,seq,jobs|events}; actions
# {contract,version,ack:{jobId,repo,revision,status,eventId,idempotent}}.
# Errors: {"error":"<code>"} on stderr with the gateway exit: 12 invalid_argument,
# 17 not_found, 18 herdr_error, 21 action_binding_mismatch, 29
# workflow_unconfigured, 30 repo_not_allowed, 31 stale_revision, 32 job_started,
# 33 job_terminal, 34 queue_unavailable, 35 queue_refused.
RQ_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$RQ_SCRIPT_DIR/remote-workflow.sh"
RQ_QUEUE="$RQ_SCRIPT_DIR/issue-queue.sh"
RQ_CONTRACT=issue-workflow-remote-queue

rq_fail() { rw_error "$1" "$2"; return "$2"; }

# Canonical lower-case owner/repo id; returns 1 for any other form.
rq_repo_id() {
  local value="${1,,}"
  [[ "$value" =~ ^[a-z0-9][a-z0-9-]{0,38}/[a-z0-9._-]{1,100}$ ]] || return 1
  [[ "${value#*/}" != . && "${value#*/}" != .. ]] || return 1
  printf '%s\n' "$value"
}

# Sets RQ_ALLOWED to a JSON array of canonical repo ids; empty -> 30.
rq_allowlist() {
  local raw='' entry id ids=()
  if [[ -n "${CLAUDE_ISSUE_REMOTE_QUEUE_REPOS:-}" ]]; then
    raw="${CLAUDE_ISSUE_REMOTE_QUEUE_REPOS}"
  elif [[ -f "$ACCESS_DIR/queue-repos" ]]; then
    raw="$(sed -e 's/#.*//' "$ACCESS_DIR/queue-repos" | tr -d '\r')"
  fi
  for entry in $raw; do
    id="$(rq_repo_id "$entry")" && ids+=("$id")
  done
  (( ${#ids[@]} > 0 )) || { rq_fail repo_not_allowed 30; return 30; }
  RQ_ALLOWED="$(printf '%s\n' "${ids[@]}" | jq -Rsc 'split("\n") | map(select(length > 0)) | unique')"
}

# Resolves --repo R against the allowlist. Sets RQ_REPO ("" = every allowed repo).
rq_scope() {
  local repo="$1"
  rq_allowlist || return $?
  RQ_REPO=''
  [[ -n "$repo" ]] || return 0
  RQ_REPO="$(rq_repo_id "$repo")" || { rq_fail invalid_argument 12; return 12; }
  jq -e --arg r "$RQ_REPO" 'index($r) != null' <<<"$RQ_ALLOWED" >/dev/null || { rq_fail repo_not_allowed 30; return 30; }
}

# Runs issue-queue.sh in the workflow repo. Sets RQ_OUT and RQ_RC.
rq_queue() {
  RQ_RC=0
  RQ_OUT="$(cd "$RW_REPO" && bash "$RQ_QUEUE" "$@" 2>/dev/null | tr -d '\r')" || RQ_RC=$?
}

# Maps a failed queue call (RQ_RC, RQ_OUT) to the gateway error.
rq_queue_error() {
  local code
  code="$(jq -r '.error // empty' <<<"$RQ_OUT" 2>/dev/null | tail -n 1)" || code=''
  case "$RQ_RC" in
    3) rq_fail not_found 17 ;;
    4) if [[ "$code" == job_terminal ]]; then rq_fail job_terminal 33; else rq_fail queue_refused 35; fi ;;
    5) case "$code" in
         conflict) rq_fail stale_revision 31 ;;
         event_id_conflict) rq_fail action_binding_mismatch 21 ;;
         *) rq_fail queue_refused 35 ;;
       esac ;;
    6|7) rq_fail queue_unavailable 34 ;;
    64) rq_fail invalid_argument 12 ;;
    *) rq_fail herdr_error 18 ;;
  esac
}

# Head sequence of the verified queue log. Sets RQ_HEAD.
rq_head() {
  rq_queue verify
  (( RQ_RC == 0 )) || { rq_queue_error; return $?; }
  RQ_HEAD="$(jq -r '.events' <<<"$RQ_OUT")"
  [[ "$RQ_HEAD" =~ ^[0-9]+$ ]] || { rq_fail queue_unavailable 34; return 34; }
}

rq_list() {
  local jobs
  rq_head || return $?
  rq_queue list
  (( RQ_RC == 0 )) || { rq_queue_error; return $?; }
  jobs="$(jq -sc --arg r "$RQ_REPO" --argjson allowed "$RQ_ALLOWED" \
    'map(select(if $r == "" then (.repo as $x | $allowed | index($x) != null) else .repo == $r end))' <<<"$RQ_OUT")" \
    || { rq_fail queue_unavailable 34; return 34; }
  jq -cn --arg c "$RQ_CONTRACT" --arg r "$RQ_REPO" --argjson head "$RQ_HEAD" --argjson jobs "$jobs" \
    '{contract:$c,version:1,repo:(if $r == "" then null else $r end),headSeq:$head,seq:$head,jobs:$jobs}'
}

rq_events() {
  local after="$1" events
  [[ "$after" =~ ^(0|[1-9][0-9]{0,8})$ ]] || { rq_fail invalid_argument 12; return 12; }
  rq_head || return $?
  (( 10#$after <= RQ_HEAD )) || { rq_fail stale_revision 31; return 31; }
  rq_queue events --after-seq "$after"
  (( RQ_RC == 0 )) || { rq_queue_error; return $?; }
  events="$(jq -sc --arg r "$RQ_REPO" --argjson allowed "$RQ_ALLOWED" \
    'map(select(if $r == "" then (.repo as $x | $allowed | index($x) != null) else .repo == $r end))' <<<"$RQ_OUT")" \
    || { rq_fail queue_unavailable 34; return 34; }
  jq -cn --arg c "$RQ_CONTRACT" --arg r "$RQ_REPO" --argjson head "$RQ_HEAD" --argjson events "$events" \
    '{contract:$c,version:1,repo:(if $r == "" then null else $r end),headSeq:$head,seq:$head,events:$events}'
}

# Prints the ACK from the queue result RQ_OUT and the known status.
rq_ack() {
  local status="$1" eid="$2"
  jq -c --arg c "$RQ_CONTRACT" --arg r "$RQ_REPO" --arg status "$status" --arg eid "$eid" \
    '{contract:$c,version:1,ack:{jobId,repo:$r,revision,status:(.status // $status),eventId:$eid,idempotent:(.idempotent == true)}}' <<<"$RQ_OUT" \
    || { rq_fail herdr_error 18; return 18; }
}

rq_enqueue() {
  local issue="$1" mode="$2" priority="$3" eid="$4" result status
  [[ "$issue" =~ ^[1-9][0-9]{0,8}$ && ( "$mode" == AUTO || "$mode" == APPROVE ) && "$priority" =~ ^P[0-3]$ && -n "$eid" ]] \
    || { rq_fail invalid_argument 12; return 12; }
  rq_queue enqueue "$RQ_REPO" "$issue" --mode "$mode" --priority "$priority" --event-id "$eid"
  (( RQ_RC == 0 )) || { rq_queue_error; return $?; }
  result="$RQ_OUT"
  rq_queue show "$(jq -r '.jobId' <<<"$result")"
  status="$(jq -r '.status // empty' <<<"$RQ_OUT" 2>/dev/null)" || status=''
  RQ_OUT="$result"
  rq_ack "${status:-queued}" "$eid"
}

# pause/resume/cancel/prioritize of one queued job of RQ_REPO, compare-and-swap
# on its revision.
rq_job_action() {
  local action="$1" job="$2" revision="$3" priority="$4" eid="$5" job_json status cmd extra=()
  [[ "$job" =~ ^q-[0-9a-f]{16}$ && "$revision" =~ ^[1-9][0-9]{0,8}$ && -n "$eid" ]] || { rq_fail invalid_argument 12; return 12; }
  rq_queue show "$job"
  (( RQ_RC == 0 )) || { rq_queue_error; return $?; }
  job_json="$RQ_OUT"
  [[ "$(jq -r '.repo' <<<"$job_json")" == "$RQ_REPO" ]] || { rq_fail repo_not_allowed 30; return 30; }
  status="$(jq -r '.status' <<<"$job_json")"
  case "$status" in
    queued) ;;
    claimed) rq_fail job_started 32; return 32 ;;
    done|cancelled) rq_fail job_terminal 33; return 33 ;;
    *) rq_fail queue_refused 35; return 35 ;;
  esac
  [[ "$(jq -r '.revision' <<<"$job_json")" == "$revision" ]] || { rq_fail stale_revision 31; return 31; }
  case "$action" in
    pause) cmd=hold ;;
    resume) cmd=unhold ;;
    cancel) cmd=cancel ;;
    prioritize)
      [[ "$priority" =~ ^P[0-3]$ ]] || { rq_fail invalid_argument 12; return 12; }
      cmd=prioritize; extra=(--priority "$priority") ;;
  esac
  rq_queue "$cmd" "$job" "${extra[@]}" --expect-revision "$revision" --event-id "$eid"
  (( RQ_RC == 0 )) || { rq_queue_error; return $?; }
  rq_ack "$status" "$eid"
}

rq_main() {
  local cmd="${1:-}" repo='' issue='' mode='' priority='' job='' revision='' eid='' after=0 has_priority=0
  shift || true
  case "$cmd" in
    list|events|enqueue|prioritize|pause|resume|cancel) ;;
    *) rq_fail invalid_argument 12; return 12 ;;
  esac
  while (( $# )); do
    (( $# >= 2 )) || { rq_fail invalid_argument 12; return 12; }
    case "$cmd $1" in
      *' --repo') repo="$2" ;;
      'events --after-seq') after="$2" ;;
      'enqueue --issue') issue="$2" ;;
      'enqueue --mode') mode="$2" ;;
      'enqueue --priority'|'prioritize --priority') priority="$2"; has_priority=1 ;;
      'prioritize --job'|'pause --job'|'resume --job'|'cancel --job') job="$2" ;;
      'prioritize --revision'|'pause --revision'|'resume --revision'|'cancel --revision') revision="$2" ;;
      'enqueue --event-id'|'prioritize --event-id'|'pause --event-id'|'resume --event-id'|'cancel --event-id') eid="$2" ;;
      *) rq_fail invalid_argument 12; return 12 ;;
    esac
    shift 2
  done
  [[ -z "$eid" || "$eid" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$ ]] || { rq_fail invalid_argument 12; return 12; }
  case "$cmd" in
    list|events) ;;
    *) [[ -n "$repo" ]] || { rq_fail invalid_argument 12; return 12; } ;;
  esac
  [[ "$cmd" != prioritize || "$has_priority" == 1 ]] || { rq_fail invalid_argument 12; return 12; }
  [[ "$cmd" != enqueue || "$has_priority" == 1 ]] || priority=P2
  rw_repo || return $?
  rq_scope "$repo" || return $?
  case "$cmd" in
    list) rq_list ;;
    events) rq_events "$after" ;;
    enqueue) rq_enqueue "$issue" "$mode" "$priority" "$eid" ;;
    *) rq_job_action "$cmd" "$job" "$revision" "$priority" "$eid" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  rq_main "$@"
fi
