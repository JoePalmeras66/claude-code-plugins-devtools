#!/usr/bin/env bash
# Factory scheduler, contract issue-workflow-factory-scheduler version 3
# (../factory-scheduler-contract.md and .json). CLI and library: sourcing defines
# only sched_* functions and SCHED_* variables and runs nothing.
#
# Storage (CLAUDE_ISSUE_SCHEDULER_DIR, else .claude/worktrees/workflow/scheduler/ of
# the main repository, resolved through the git common dir):
#   events.jsonl      source of truth, hash-chained like the issue queue: every line
#                     {schema:1,seq,eventId,type,dispatchId,at,payload,prevHash,hash};
#                     hash = SHA-256 of the `jq -cS 'del(.hash)'` line plus a newline,
#                     the first prevHash is "genesis"
#   events-head.json  {schema,seq,hash} of the last event, written after the log
#   state.json        fold cache {schema,format,revision,seq,hash,mode,modeBy,modeAt,
#                     queueCursor,fence,dispatches,lastDispatchAt}
#   .scheduler.lock   the attempt-fence.sh lock; every transaction holds it
#   repos.json        input, read only: {repos:[{repo,path,branch,pane}]} (contract form)
#                     or {repos:{<repoId>:{path,branch,pane,capacity}}}; capacity is 1 in v1
#
# Event types: mode_set, queue_cursor, dispatch_started, dispatch_handed_off,
# dispatch_acked, ack_recovered, dispatch_finished, dispatch_abandoned and (v2)
# completion_observed (sets .completion={decision,reason,at}, state unchanged) and
# dispatch_isolated (active -> terminal isolated, frees capacity; finish is exit 5).
#
# Commands (JSON on stdout):
#   mode show | mode set <observe|dispatch> --by <login> [--event-id id]
#   show [<dispatchId>] | log | verify | ready
#   on-event [<source>] [--queue-seq n] [--event-id id]
#   tick [--by <who>] [--event-id id]
#   ack <dispatchId> --fence f [--by <who>] [--run-id r] [--event-id id]
#   finish <dispatchId> --fence f --outcome done|requeue|cancelled [--event-id id]
#   heartbeat <dispatchId> --fence f
#   recover
# Exits: 0 ok; 3 not_found|nothing_ready; 5 {error:conflict,reason} (stale_fence,
# claim_lost, invalid_transition, event_id_mismatch); 6 lock_timeout|queue_unavailable|
# probe_unavailable|write_failed; 7 {error:scheduler_corrupt,reason}; 64 usage or
# {error:invalid_argument,field}.
#
# Lock order: `issue-queue.sh ready` and every probe run outside the lock; then
# .scheduler.lock; then .queue.lock (only inside issue-queue.sh claim/release). The
# executor port is called after .scheduler.lock is released and its result is
# recorded in a new transaction with a fence check. There is no polling loop: every
# pass is one on-event or tick call.
#
# Knobs and ports:
#   CLAUDE_ISSUE_SCHEDULER_NOW               epoch seconds, clock override; also exported
#                                            as CLAUDE_ISSUE_QUEUE_NOW when that is unset
#   CLAUDE_ISSUE_SCHEDULER_EXECUTOR          none (default: prints the user command) |
#                                            remote-workflow (remote-workflow.sh start)
#   CLAUDE_ISSUE_SCHEDULER_MAX_ACTIVE        global capacity, default 6
#   CLAUDE_ISSUE_SCHEDULER_HEALTH_FILE       optional {state:closed|half_open|open,at}
#                                            (per repo: {repos:{<repoId>:{state}}}); absent =
#                                            health "unavailable" (does not block), unreadable =
#                                            open (fail closed)
#   CLAUDE_ISSUE_SCHEDULER_HANDOFF_GRACE_SECONDS  default 300: recover abandons a
#                                            `dispatching` record without a run only once its
#                                            lease expired or it is older than this
#   CLAUDE_ISSUE_SCHEDULER_CAPACITY          (v3) optional path of factory-capacity.sh; unset =
#                                            no capacity check (v2 behaviour); set = every
#                                            probed candidate runs `bash <path> admit --repo r
#                                            --class build` outside the lock: exit 4 skips it
#                                            as capacity_backpressure, any other failure as
#                                            capacity_unavailable (fail closed); no lease taken
# Test hooks (used verbatim by tests/test-factory-scheduler.sh):
#   CLAUDE_ISSUE_SCHEDULER_QUEUE             path of issue-queue.sh (run with bash)
#   CLAUDE_ISSUE_SCHEDULER_PROBE             path of the probe command, run as
#                                            `bash <path> status <n>` (default remote-workflow.sh)
#   CLAUDE_ISSUE_SCHEDULER_REMOTE_WORKFLOW   path of the executor command for executor
#                                            remote-workflow, run as `bash <path> start <n>
#                                            --mode M --pane P` (default remote-workflow.sh)
#   Probe and executor run with CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO=<registered repo path>.
#   CLAUDE_ISSUE_SCHEDULER_CRASH_AFTER=dispatch_started  exits 99 after dispatch_started
#                                            is recorded and the lock released, before the
#                                            executor call (crash simulation)

SCHED_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCHED_FENCE_SCRIPT="$SCHED_SCRIPT_DIR/attempt-fence.sh"
SCHED_ACTIVE='["dispatching","started","acked"]'

# The pure fold of the event list into the state.
SCHED_FOLD='reduce .[] as $e ({schema:1, format:"factory-scheduler-state", revision:0, seq:0,
  hash:"genesis", mode:"observe", modeBy:null, modeAt:null, queueCursor:0, fence:0,
  dispatches:{}, lastDispatchAt:{}};
  .seq = $e.seq | .revision = $e.seq | .hash = $e.hash | $e.payload as $p | $e.dispatchId as $d |
  if $e.type == "mode_set" then .mode = $p.mode | .modeBy = $p.by | .modeAt = $e.at
  elif $e.type == "queue_cursor" then .queueCursor = ([.queueCursor, $p.queueSeq] | max)
  elif $e.type == "dispatch_started" then .fence = ([.fence, $p.fence] | max)
    | .dispatches[$d] = {dispatchId:$d, jobId:$p.jobId, repo:$p.repo, issue:$p.issue, mode:$p.mode,
        fence:$p.fence, claimToken:$p.claimToken, leaseDeadline:$p.leaseDeadline,
        leaseDeadlineEpoch:$p.leaseDeadlineEpoch, state:"dispatching", startedAt:$e.at, updatedAt:$e.at}
    | .lastDispatchAt[$p.repo] = $e.at
  elif .dispatches[$d] == null then .
  else .dispatches[$d] |= (.updatedAt = $e.at |
    if $e.type == "dispatch_handed_off" then .state = "started" | .executor = $p.executor | .command = $p.command
    elif $e.type == "dispatch_acked" then .state = "acked" | .ackedBy = $p.by | .runId = ($p.runId // null)
    elif $e.type == "ack_recovered" then .state = "acked" | .ackedBy = "recover" | .probe = $p.probe
    elif $e.type == "dispatch_finished" then .state = "finished" | .outcome = $p.outcome
    elif $e.type == "dispatch_abandoned" then .state = "abandoned" | .reason = $p.reason
    elif $e.type == "completion_observed" then .completion = {decision:$p.decision, reason:$p.reason, at:($p.at // $e.at)}
    elif $e.type == "dispatch_isolated" then
      if (.state == "dispatching" or .state == "started" or .state == "acked")
      then .state = "isolated" | .reason = $p.reason | .isolation = $p.evidence else . end
    else . end)
  end)'

# Ready-set rules over the queue ready set: {candidates, skipped}. One candidate per
# repo (its best job in queue order), ordered by priority, least recently dispatched
# repo, then repoId; then the global capacity cut.
SCHED_RULES='[$state.dispatches[] | select(.state as $s | $active | index($s))] as $act
  | ($act | map(.repo) | unique) as $busy
  | ($act | map(($repos[.repo] // {}) | select(.path != null) | "\(.path)#\(.branch // "")")) as $branches
  | reduce $ready.ready[] as $j ({cands:[], skipped:[], seen:{}};
      $repos[$j.repo] as $r
      | ($j | {jobId, repo, issue}) as $k
      | if $r == null then .skipped += [$k + {reason:"repo_unregistered"}]
        elif $health.state == "open" or (($health.repos[$j.repo].state // "") == "open") then .skipped += [$k + {reason:"unhealthy"}]
        elif ($busy | index($j.repo)) != null or .seen[$j.repo] then .skipped += [$k + {reason:"repo_busy"}]
        elif $r.path != null and ($branches | index("\($r.path)#\($r.branch // "")")) != null then .skipped += [$k + {reason:"branch_conflict"}]
        else .seen[$j.repo] = true
          | .cands += [$j | {jobId, repo, issue, mode, priority, revision, path:$r.path, pane:($r.pane // null)}]
        end)
  | (.cands | sort_by(.priority, ($state.lastDispatchAt[.repo] // ""), .repo)) as $c
  | ($act | length) as $n
  | reduce $c[] as $x (.cands = [];
      if $n + (.cands | length) >= $max then .skipped += [$x | {jobId, repo, issue, reason:"global_capacity"}]
      else .cands += [$x] end)
  | {candidates: .cands, skipped: (.skipped + [$ready.blocked[] | {jobId, repo, issue, reason}])}'

sched_jq() { jq "$@" | tr -d '\r'; }

sched_usage() {
  echo 'usage: factory-scheduler.sh mode show | mode set <observe|dispatch> --by <login> [--event-id id] | show [<dispatchId>] | log | verify | ready | on-event [<source>] [--queue-seq n] [--event-id id] | tick [--by <who>] [--event-id id] | ack <dispatchId> --fence f [--by <who>] [--run-id r] [--event-id id] | finish <dispatchId> --fence f --outcome done|requeue|cancelled [--event-id id] | heartbeat <dispatchId> --fence f | recover' >&2
  exit 64
}

sched_die() { printf '{"error":"%s"}\n' "$1"; exit "$2"; }
sched_bad() { printf '{"error":"invalid_argument","field":"%s"}\n' "$1"; exit 64; }
sched_conflict() { printf '{"error":"conflict","reason":"%s"}\n' "$1"; exit 5; }

sched_paths() {
  local common root
  if [[ -n "${CLAUDE_ISSUE_SCHEDULER_DIR:-}" ]]; then
    SCHED_DIR="$CLAUDE_ISSUE_SCHEDULER_DIR"
  else
    common="$(git rev-parse --git-common-dir 2>/dev/null)" || return 64
    root="$(cd "$common/.." && pwd -P)" || return 64
    SCHED_DIR="$root/.claude/worktrees/workflow/scheduler"
  fi
  SCHED_LOG="$SCHED_DIR/events.jsonl"
  SCHED_HEAD="$SCHED_DIR/events-head.json"
  SCHED_STATE="$SCHED_DIR/state.json"
  SCHED_REPOS_FILE="$SCHED_DIR/repos.json"
  FENCE_RECOVERY="$SCHED_DIR"
  FENCE_LOCK="$SCHED_DIR/.scheduler.lock"
}

sched_config() {
  SCHED_NOW="${CLAUDE_ISSUE_SCHEDULER_NOW:-$(date -u +%s)}"
  [[ "$SCHED_NOW" =~ ^[1-9][0-9]*$ ]] || sched_bad CLAUDE_ISSUE_SCHEDULER_NOW
  if [[ -n "${CLAUDE_ISSUE_SCHEDULER_NOW:-}" && -z "${CLAUDE_ISSUE_QUEUE_NOW:-}" ]]; then
    export CLAUDE_ISSUE_QUEUE_NOW="$SCHED_NOW"
  fi
  SCHED_MAX="${CLAUDE_ISSUE_SCHEDULER_MAX_ACTIVE:-6}"
  [[ "$SCHED_MAX" =~ ^[1-9][0-9]{0,3}$ ]] || sched_bad CLAUDE_ISSUE_SCHEDULER_MAX_ACTIVE
  SCHED_GRACE="${CLAUDE_ISSUE_SCHEDULER_HANDOFF_GRACE_SECONDS:-300}"
  [[ "$SCHED_GRACE" =~ ^[0-9]{1,7}$ ]] || sched_bad CLAUDE_ISSUE_SCHEDULER_HANDOFF_GRACE_SECONDS
  SCHED_EXECUTOR="${CLAUDE_ISSUE_SCHEDULER_EXECUTOR:-none}"
  [[ "$SCHED_EXECUTOR" == none || "$SCHED_EXECUTOR" == remote-workflow ]] || sched_bad CLAUDE_ISSUE_SCHEDULER_EXECUTOR
  SCHED_QUEUE="${CLAUDE_ISSUE_SCHEDULER_QUEUE:-$SCHED_SCRIPT_DIR/issue-queue.sh}"
  SCHED_PROBE_CMD="${CLAUDE_ISSUE_SCHEDULER_PROBE:-$SCHED_SCRIPT_DIR/remote-workflow.sh}"
  SCHED_RW_CMD="${CLAUDE_ISSUE_SCHEDULER_REMOTE_WORKFLOW:-$SCHED_SCRIPT_DIR/remote-workflow.sh}"
  SCHED_CAPACITY_CMD="${CLAUDE_ISSUE_SCHEDULER_CAPACITY:-}"
}

sched_hash_tool() {
  if command -v sha256sum >/dev/null 2>&1; then SCHED_HASH=(sha256sum)
  elif command -v shasum >/dev/null 2>&1; then SCHED_HASH=(shasum -a 256)
  else return 1; fi
}

sched_sha() { printf '%s\n' "$1" | "${SCHED_HASH[@]}" | cut -d' ' -f1; }

sched_valid_login() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._@:/-]{0,127}(\[bot\])?$ ]]; }
sched_valid_event_id() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$ ]]; }
sched_valid_dispatch() { [[ "$1" =~ ^d-[1-9][0-9]*-q-[0-9a-f]{16}$ ]]; }
sched_valid_fence() { [[ "$1" =~ ^[1-9][0-9]{0,15}$ ]]; }

# Re-hashes the whole chain and checks the head. Sets SCHED_HEAD_SEQ, SCHED_HEAD_HASH
# and, when invalid, SCHED_REASON. Returns 0 or 7.
sched_verify() {
  local tmp i n prev expected stored seq hashes=() files=() lines=() meta=() head
  SCHED_REASON='' SCHED_HEAD_SEQ=0 SCHED_HEAD_HASH=genesis
  if [[ ! -f "$SCHED_LOG" ]]; then
    [[ ! -f "$SCHED_HEAD" ]] || { SCHED_REASON=truncated; return 7; }
    return 0
  fi
  [[ -f "$SCHED_HEAD" ]] || { SCHED_REASON=head_missing; return 7; }
  mapfile -t lines < <(sched_jq -cS 'if type == "object" then del(.hash) else error("not an object") end' "$SCHED_LOG" 2>/dev/null; echo "rc=$?")
  [[ "${lines[-1]}" == rc=0 ]] || { SCHED_REASON=invalid_json; return 7; }
  unset 'lines[-1]'
  mapfile -t meta < <(sched_jq -r '"\(.seq)\t\(.prevHash)\t\(.hash)"' "$SCHED_LOG")
  n="${#lines[@]}"
  (( n > 0 )) || { SCHED_REASON=empty_log; return 7; }
  [[ "$(grep -c '' "$SCHED_LOG")" == "$n" && "${#meta[@]}" == "$n" ]] || { SCHED_REASON=invalid_json; return 7; }
  tmp="$(mktemp -d)"
  for ((i = 0; i < n; i++)); do
    printf '%s\n' "${lines[$i]}" >"$tmp/$i"
    files+=("$i")
  done
  mapfile -t hashes < <(cd "$tmp" && "${SCHED_HASH[@]}" "${files[@]}" | cut -d' ' -f1 | tr -d '\\')
  rm -rf "${tmp:?}"
  prev=genesis
  for ((i = 0; i < n; i++)); do
    IFS=$'\t' read -r seq expected stored <<<"${meta[$i]}"
    [[ "$seq" == "$((i + 1))" ]] || { SCHED_REASON=seq_gap; return 7; }
    [[ "$expected" == "$prev" ]] || { SCHED_REASON=prev_hash; return 7; }
    [[ "$stored" == "${hashes[$i]}" ]] || { SCHED_REASON=hash_mismatch; return 7; }
    prev="$stored"
  done
  head="$(sched_jq -r '"\(.seq) \(.hash)"' "$SCHED_HEAD" 2>/dev/null)" || { SCHED_REASON=head_mismatch; return 7; }
  [[ "$head" == "$n $prev" ]] || { SCHED_REASON=head_mismatch; return 7; }
  SCHED_HEAD_SEQ="$n" SCHED_HEAD_HASH="$prev"
}

sched_verify_or_die() {
  sched_verify || { printf '{"error":"scheduler_corrupt","reason":"%s"}\n' "$SCHED_REASON"; exit 7; }
}

sched_lock() {
  fence_lock_acquire || sched_die lock_timeout 6
  sched_verify_or_die
}

sched_unlock() { fence_lock_release; }

# Reads the verified state in one short transaction into SCHED_STATE_JSON.
sched_read_state() {
  sched_lock
  SCHED_STATE_JSON="$(sched_state)"
  sched_unlock
}

sched_fold() {
  if [[ -f "$SCHED_LOG" ]]; then sched_jq -cs "$SCHED_FOLD" "$SCHED_LOG"
  else sched_jq -cn "[] | $SCHED_FOLD"; fi
}

sched_state_current() {
  [[ -f "$SCHED_STATE" ]] || return 1
  [[ "$(sched_jq -r '"\(.seq) \(.hash)"' "$SCHED_STATE" 2>/dev/null)" == "$SCHED_HEAD_SEQ $SCHED_HEAD_HASH" ]]
}

# The state of the verified events: state.json when current, else the fold.
sched_state() {
  if sched_state_current; then sched_jq -c . "$SCHED_STATE"; else sched_fold; fi
}

sched_write_file() {
  local tmp
  tmp="$(dirname "$1")/.$(basename "$1").$$"
  printf '%s\n' "$2" >"$tmp" || sched_die write_failed 6
  mv -f "$tmp" "$1" || sched_die write_failed 6
}

# Appends one event {type,dispatchId?,eventId?,payload} under the lock. The log is
# written first, then events-head.json, then state.json.
sched_append() {
  local canon hash line tmp seq=$((SCHED_HEAD_SEQ + 1))
  canon="$(sched_jq -cS --argjson seq "$seq" --arg prev "$SCHED_HEAD_HASH" --argjson now "$SCHED_NOW" \
    '{schema:1, seq:$seq, eventId:(.eventId // null), type, dispatchId:(.dispatchId // null),
      at:($now | todate), payload:(.payload // {}), prevHash:$prev}' <<<"$1")"
  hash="$(sched_sha "$canon")"
  line="$(sched_jq -cS --arg h "$hash" '. + {hash:$h}' <<<"$canon")"
  tmp="$SCHED_DIR/.events.jsonl.$$"
  { if [[ -f "$SCHED_LOG" ]]; then cat "$SCHED_LOG"; fi; printf '%s\n' "$line"; } >"$tmp" || sched_die write_failed 6
  mv -f "$tmp" "$SCHED_LOG" || sched_die write_failed 6
  SCHED_HEAD_SEQ="$seq" SCHED_HEAD_HASH="$hash"
  sched_write_file "$SCHED_HEAD" "{\"schema\":1,\"seq\":$seq,\"hash\":\"$hash\"}"
  sched_write_file "$SCHED_STATE" "$(sched_fold)"
}

# Prints the earlier event with that eventId; returns 1 when there is none.
sched_idempotent() {
  local found
  [[ -n "$1" && -f "$SCHED_LOG" ]] || return 1
  found="$(sched_jq -c --arg id "$1" 'select(.eventId == $id)' "$SCHED_LOG" | head -n 1)"
  [[ -n "$found" ]] || return 1
  printf '%s\n' "$found"
}

# Replays the stored result of the same request, or refuses another payload.
sched_replay() {
  local event="$1" request="$2" state
  [[ "$(sched_jq -cS '.payload.request' <<<"$event")" == "$(sched_jq -cS . <<<"$request")" ]] \
    || sched_conflict event_id_mismatch
  state="$(sched_state)"
  sched_jq -c --argjson s "$state" '
    if .type == "mode_set" then {mode: .payload.mode, idempotent: true}
    elif .type == "queue_cursor" then (.payload.result // {queueCursor: .payload.queueSeq}) + {idempotent: true}
    else ($s.dispatches[.dispatchId] // {}) + {idempotent: true} end' <<<"$event"
  exit 0
}

sched_dispatch() { sched_jq -c --arg id "$2" '.dispatches[$id] // empty' <<<"$1"; }

sched_require_dispatch() {
  SCHED_RECORD="$(sched_dispatch "$1" "$2")"
  [[ -n "$SCHED_RECORD" ]] || sched_die not_found 3
}

# Registered repos as {<repoId>:{repo,path,branch,pane}} (both accepted shapes).
sched_registry() {
  SCHED_REPOS='{}'
  [[ -f "$SCHED_REPOS_FILE" ]] || return 0
  SCHED_REPOS="$(sched_jq -c '(.repos // []) |
    if type == "array" then map(select(type == "object" and (.repo | type) == "string")
        | {key: (.repo | ascii_downcase), value: (. + {repo: (.repo | ascii_downcase)})}) | from_entries
    elif type == "object" then with_entries(select(.value | type == "object")
        | .key |= ascii_downcase | .value.repo = .key)
    else {} end' "$SCHED_REPOS_FILE" 2>/dev/null)" || SCHED_REPOS='{}'
  [[ -n "$SCHED_REPOS" ]] || SCHED_REPOS='{}'
}

# Health port: {state, repos}; absent = unavailable (no block), unreadable = open.
sched_health() {
  local file="${CLAUDE_ISSUE_SCHEDULER_HEALTH_FILE:-}"
  if [[ -z "$file" || ! -f "$file" ]]; then
    SCHED_HEALTH='{"state":"unavailable","repos":{}}'
    return 0
  fi
  SCHED_HEALTH="$(sched_jq -c 'if type != "object" then error("shape") else . end
    | {state: (if (.state | type) == "string" then .state else "closed" end),
       repos: ((.repos // {}) | if type == "object" then with_entries(.key |= ascii_downcase) else {} end)}' \
    "$file" 2>/dev/null)" || SCHED_HEALTH=''
  [[ -n "$SCHED_HEALTH" ]] || SCHED_HEALTH='{"state":"open","repos":{}}'
}

# Probe port: sets SCHED_PROBE to present|absent|unavailable and SCHED_PROBE_STATUS.
# Any status other than "none" (no record) means a run is present.
sched_probe() {
  local path="$1" issue="$2" out rc=0 status=''
  SCHED_PROBE=unavailable SCHED_PROBE_STATUS=''
  [[ -n "$path" && "$path" != null ]] || return 0
  out="$(CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO="$path" bash "$SCHED_PROBE_CMD" status "$issue" 2>/dev/null)" || rc=$?
  (( rc == 0 )) || return 0
  status="$(printf '%s\n' "$out" | tail -n 1 | sched_jq -r 'if (.status | type) == "string" then .status else empty end' 2>/dev/null)" || status=''
  [[ -n "$status" ]] || return 0
  SCHED_PROBE_STATUS="$status"
  if [[ "$status" == none ]]; then SCHED_PROBE=absent; else SCHED_PROBE=present; fi
}

# Capacity port (v3, opt-in): sets SCHED_CAPACITY to admitted|backpressure|unavailable.
# Port unset = admitted without a call (v2 behaviour). Runs outside .scheduler.lock as
# `bash <port> admit --repo <repo> --class build`: exit 0 admitted, exit 4 backpressure,
# anything else (or a missing port file) unavailable, fail closed for that candidate.
# The scheduler takes no lease; the dispatch decision stays with the scheduler.
sched_capacity() {
  local repo="$1" rc=0
  SCHED_CAPACITY=admitted
  [[ -n "$SCHED_CAPACITY_CMD" ]] || return 0
  SCHED_CAPACITY=unavailable
  [[ -f "$SCHED_CAPACITY_CMD" && -n "$repo" && "$repo" != null ]] || return 0
  bash "$SCHED_CAPACITY_CMD" admit --repo "$repo" --class build >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) SCHED_CAPACITY=admitted ;;
    4) SCHED_CAPACITY=backpressure ;;
  esac
}

# Runs an issue-queue.sh command; sets SCHED_QOUT (last stdout line) and SCHED_QRC.
sched_queue() {
  local out
  SCHED_QRC=0
  out="$(bash "$SCHED_QUEUE" "$@" 2>/dev/null)" || SCHED_QRC=$?
  SCHED_QOUT="$(printf '%s\n' "$out" | tail -n 1)"
}

sched_lease_expired() {
  [[ "$(sched_jq -r --argjson now "$SCHED_NOW" '(.leaseDeadlineEpoch // 0) <= $now' <<<"$1")" == true ]]
}

# Under the lock: removes temp leftovers and rebuilds a missing or stale state.json.
sched_rebuild_locked() {
  local file
  SCHED_REBUILT=false
  for file in "$SCHED_DIR"/.events.jsonl.* "$SCHED_DIR"/.state.json.* "$SCHED_DIR"/.events-head.json.*; do
    [[ -e "$file" ]] || continue
    rm -f "${file:?}"
  done
  if [[ -f "$SCHED_LOG" ]] && ! sched_state_current; then
    sched_write_file "$SCHED_STATE" "$(sched_fold)"
    SCHED_REBUILT=true
  fi
}

# Under the lock: releases a claim; a claim the queue no longer holds is ignored.
# Returns 6 when the queue is unavailable.
sched_release_quiet() {
  sched_queue release "$1" --token "$2" --outcome "$3" --event-id "$4"
  (( SCHED_QRC == 0 || SCHED_QRC == 3 || SCHED_QRC == 5 )) || return 6
}

sched_abandon_locked() {
  local record="$1" reason="$2" release="$3"
  if [[ "$release" == yes ]]; then
    sched_release_quiet "$(sched_jq -r .jobId <<<"$record")" "$(sched_jq -r .claimToken <<<"$record")" requeue \
      "$(sched_jq -r .dispatchId <<<"$record").abandon" || return 6
  fi
  sched_append "$(sched_jq -cn --argjson d "$record" --arg reason "$reason" \
    '{type:"dispatch_abandoned", dispatchId:$d.dispatchId, payload:{fence:$d.fence, reason:$reason}}')"
}

# Crash recovery. Probes run outside the lock; each result is applied in one
# transaction only when the dispatch still has the probed state and fence.
# Sets SCHED_RECOVER_SUMMARY and SCHED_PROBE_FAILED.
sched_recover_pass() {
  local state record id st path issue probes='[]' p recovered='[]' abandoned='[]' unchanged='[]' current
  local -a records=()
  SCHED_PROBE_FAILED=0
  sched_lock
  sched_rebuild_locked
  state="$(sched_state)"
  sched_unlock
  sched_registry
  mapfile -t records < <(sched_jq -c --argjson active "$SCHED_ACTIVE" \
    '[.dispatches[] | select(.state as $s | $active | index($s))] | sort_by(.fence) | .[]' <<<"$state")
  for record in "${records[@]}"; do
    [[ -n "$record" ]] || continue
    st="$(sched_jq -r .state <<<"$record")"
    [[ "$st" != acked ]] || sched_lease_expired "$record" || continue
    path="$(sched_jq -r --argjson repos "$SCHED_REPOS" '$repos[.repo].path // ""' <<<"$record")"
    issue="$(sched_jq -r .issue <<<"$record")"
    sched_probe "$path" "$issue"
    probes="$(sched_jq -c --argjson r "$record" --arg p "$SCHED_PROBE" --arg s "$SCHED_PROBE_STATUS" \
      '. + [{record:$r, probe:$p, status:$s}]' <<<"$probes")"
  done
  if [[ "$probes" != '[]' ]]; then
    sched_lock
    state="$(sched_state)"
    while IFS= read -r p; do
      [[ -n "$p" ]] || continue
      record="$(sched_jq -c .record <<<"$p")"
      id="$(sched_jq -r .dispatchId <<<"$record")"
      current="$(sched_dispatch "$state" "$id")"
      [[ "$(sched_jq -r '"\(.state) \(.fence)"' <<<"$current")" == "$(sched_jq -r '"\(.state) \(.fence)"' <<<"$record")" ]] || continue
      st="$(sched_jq -r .state <<<"$record")"
      case "$(sched_jq -r .probe <<<"$p")" in
        unavailable)
          SCHED_PROBE_FAILED=1
          unchanged="$(sched_jq -c --arg id "$id" '. + [{dispatchId:$id, reason:"probe_unavailable"}]' <<<"$unchanged")" ;;
        present)
          [[ "$st" != acked ]] || continue
          if [[ "$st" == dispatching ]]; then
            sched_append "$(sched_jq -cn --argjson d "$record" \
              '{type:"dispatch_handed_off", dispatchId:$d.dispatchId, payload:{fence:$d.fence, executor:"recovered", command:""}}')"
          fi
          sched_append "$(sched_jq -cn --argjson d "$record" --arg s "$(sched_jq -r .status <<<"$p")" \
            '{type:"ack_recovered", dispatchId:$d.dispatchId, payload:{fence:$d.fence, probe:$s}}')"
          recovered="$(sched_jq -c --arg id "$id" '. + [$id]' <<<"$recovered")" ;;
        absent)
          if sched_lease_expired "$record"; then
            sched_abandon_locked "$record" lease_expired yes || { SCHED_PROBE_FAILED=1; continue; }
          elif [[ "$st" == dispatching ]] && [[ "$(sched_jq -r --argjson now "$SCHED_NOW" --argjson g "$SCHED_GRACE" \
              '(.startedAt | fromdateiso8601) + $g <= $now' <<<"$record")" == true ]]; then
            sched_abandon_locked "$record" handoff_lost yes || { SCHED_PROBE_FAILED=1; continue; }
          else
            continue
          fi
          abandoned="$(sched_jq -c --arg id "$id" '. + [$id]' <<<"$abandoned")" ;;
      esac
    done < <(sched_jq -c '.[]' <<<"$probes")
    sched_unlock
  fi
  SCHED_RECOVER_SUMMARY="$(sched_jq -cn --argjson r "$recovered" --argjson a "$abandoned" --argjson u "$unchanged" \
    --argjson rebuilt "$SCHED_REBUILT" '{recovered:$r, abandoned:$a, unchanged:$u, rebuilt:$rebuilt}')"
}

# The ready set: queue ready set, scheduler rules, probe per candidate. Sets
# SCHED_MODE, SCHED_CANDIDATES, SCHED_SKIPPED, SCHED_STATE_JSON. Read only.
sched_ready_set() {
  local ready rules c path issue cands='[]' skipped
  sched_queue ready
  (( SCHED_QRC == 0 )) && [[ "$(sched_jq -r '(.ready | type) == "array" and (.blocked | type) == "array"' <<<"$SCHED_QOUT" 2>/dev/null)" == true ]] \
    || sched_die queue_unavailable 6
  ready="$SCHED_QOUT"
  sched_lock
  SCHED_STATE_JSON="$(sched_state)"
  sched_unlock
  SCHED_MODE="$(sched_jq -r .mode <<<"$SCHED_STATE_JSON")"
  sched_registry
  sched_health
  rules="$(sched_jq -cn --argjson ready "$ready" --argjson state "$SCHED_STATE_JSON" --argjson repos "$SCHED_REPOS" \
    --argjson health "$SCHED_HEALTH" --argjson max "$SCHED_MAX" --argjson active "$SCHED_ACTIVE" "$SCHED_RULES")"
  skipped="$(sched_jq -c .skipped <<<"$rules")"
  while IFS= read -r c; do
    [[ -n "$c" ]] || continue
    path="$(sched_jq -r '.path // ""' <<<"$c")"
    issue="$(sched_jq -r .issue <<<"$c")"
    sched_probe "$path" "$issue"
    case "$SCHED_PROBE" in
      absent)
        sched_capacity "$(sched_jq -r .repo <<<"$c")"
        case "$SCHED_CAPACITY" in
          admitted) cands="$(sched_jq -c --argjson c "$c" '. + [$c]' <<<"$cands")" ;;
          backpressure) skipped="$(sched_jq -c --argjson c "$c" '. + [$c | {jobId, repo, issue, reason:"capacity_backpressure"}]' <<<"$skipped")" ;;
          *) skipped="$(sched_jq -c --argjson c "$c" '. + [$c | {jobId, repo, issue, reason:"capacity_unavailable"}]' <<<"$skipped")" ;;
        esac ;;
      present) skipped="$(sched_jq -c --argjson c "$c" '. + [$c | {jobId, repo, issue, reason:"repo_busy"}]' <<<"$skipped")" ;;
      *) skipped="$(sched_jq -c --argjson c "$c" '. + [$c | {jobId, repo, issue, reason:"probe_unavailable"}]' <<<"$skipped")" ;;
    esac
  done < <(sched_jq -c '.candidates[]' <<<"$rules")
  SCHED_CANDIDATES="$cands" SCHED_SKIPPED="$skipped"
}

# Executor port. Sets SCHED_EXEC_RC and SCHED_EXEC_COMMAND.
sched_execute() {
  local record="$1" issue mode path pane
  issue="$(sched_jq -r .issue <<<"$record")" mode="$(sched_jq -r .mode <<<"$record")"
  path="$(sched_jq -r '.path // ""' <<<"$record")" pane="$(sched_jq -r '.pane // ""' <<<"$record")"
  SCHED_EXEC_RC=0
  SCHED_EXEC_COMMAND="/issue-workflow:develop-issue $issue mode=$mode"
  [[ "$SCHED_EXECUTOR" == remote-workflow ]] || return 0
  [[ -n "$pane" && -n "$path" ]] || { SCHED_EXEC_RC=64; return 0; }
  CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO="$path" bash "$SCHED_RW_CMD" start "$issue" --mode "$mode" --pane "$pane" \
    >/dev/null 2>&1 || SCHED_EXEC_RC=$?
}

# One scheduling pass. Sets SCHED_PASS_RESULT {mode,dispatched,skipped,queueCursor[,planned]}.
sched_pass() {
  local by="$1" state c id job_id repo mode rev fence token deadline record started=() dispatched='[]' skipped
  local active n show auth
  sched_ready_set
  skipped="$SCHED_SKIPPED"
  if [[ "$SCHED_MODE" != dispatch ]]; then
    SCHED_PASS_RESULT="$(sched_jq -cn --arg mode "$SCHED_MODE" --argjson planned "$SCHED_CANDIDATES" --argjson skipped "$skipped" \
      --argjson cursor "$(sched_jq -r .queueCursor <<<"$SCHED_STATE_JSON")" \
      '{mode:$mode, dispatched:[], planned:[$planned[] | {jobId, repo, issue, mode, priority}], skipped:$skipped, queueCursor:$cursor}')"
    return 0
  fi
  sched_lock
  state="$(sched_state)"
  if [[ "$(sched_jq -r .mode <<<"$state")" != dispatch ]]; then
    sched_unlock
    SCHED_PASS_RESULT="$(sched_jq -cn --argjson s "$state" --argjson skipped "$skipped" \
      '{mode:$s.mode, dispatched:[], skipped:$skipped, queueCursor:$s.queueCursor}')"
    return 0
  fi
  fence="$(sched_jq -r .fence <<<"$state")"
  while IFS= read -r c; do
    [[ -n "$c" ]] || continue
    job_id="$(sched_jq -r .jobId <<<"$c")" repo="$(sched_jq -r .repo <<<"$c")"
    mode="$(sched_jq -r .mode <<<"$c")" rev="$(sched_jq -r .revision <<<"$c")"
    # Re-check the scheduler rules on the state under the lock.
    active="$(sched_jq -c --argjson active "$SCHED_ACTIVE" '[.dispatches[] | select(.state as $s | $active | index($s))]' <<<"$state")"
    n="$(sched_jq -r 'length' <<<"$active")"
    if [[ "$(sched_jq -r --arg r "$repo" 'any(.[]; .repo == $r)' <<<"$active")" == true ]]; then
      skipped="$(sched_jq -c --argjson c "$c" '. + [$c | {jobId, repo, issue, reason:"repo_busy"}]' <<<"$skipped")"; continue
    fi
    if (( n >= SCHED_MAX )); then
      skipped="$(sched_jq -c --argjson c "$c" '. + [$c | {jobId, repo, issue, reason:"global_capacity"}]' <<<"$skipped")"; continue
    fi
    # AUTO only with AUTO authorization (the queue admission requires it too).
    sched_queue show "$job_id"
    auth="$(sched_jq -r '.authorization.mode // ""' <<<"$SCHED_QOUT" 2>/dev/null)" || auth=''
    if (( SCHED_QRC != 0 )) || [[ "$auth" != "$mode" ]]; then
      skipped="$(sched_jq -c --argjson c "$c" '. + [$c | {jobId, repo, issue, reason:"unauthorized"}]' <<<"$skipped")"; continue
    fi
    # The queue claim is the lease: compare-and-swap on the job revision.
    fence=$((fence + 1))
    id="d-$fence-$job_id"
    sched_queue claim "$job_id" --by "${by}:$id" --expect-revision "$rev"
    if (( SCHED_QRC != 0 )); then
      fence=$((fence - 1))
      if (( SCHED_QRC == 6 )); then show=queue_unavailable; else show=claim_conflict; fi
      skipped="$(sched_jq -c --argjson c "$c" --arg r "$show" '. + [$c | {jobId, repo, issue, reason:$r}]' <<<"$skipped")"; continue
    fi
    token="$(sched_jq -r .token <<<"$SCHED_QOUT")" deadline="$(sched_jq -r .leaseDeadline <<<"$SCHED_QOUT")"
    sched_append "$(sched_jq -cn --arg id "$id" --argjson c "$c" --argjson fence "$fence" --arg token "$token" --argjson deadline "$deadline" \
      '{type:"dispatch_started", dispatchId:$id, payload:{jobId:$c.jobId, repo:$c.repo, issue:$c.issue, mode:$c.mode,
        fence:$fence, claimToken:$token, leaseDeadline:($deadline | todate), leaseDeadlineEpoch:$deadline}}')"
    state="$(sched_state)"
    started+=("$(sched_jq -c --arg id "$id" --argjson c "$c" '.dispatches[$id] + {path:$c.path, pane:$c.pane}' <<<"$state")")
  done < <(sched_jq -c '.[]' <<<"$SCHED_CANDIDATES")
  sched_unlock
  if [[ "${CLAUDE_ISSUE_SCHEDULER_CRASH_AFTER:-}" == dispatch_started && "${#started[@]}" -gt 0 ]]; then
    exit 99
  fi
  for record in "${started[@]}"; do
    sched_execute "$record"
    id="$(sched_jq -r .dispatchId <<<"$record")"
    sched_lock
    state="$(sched_state)"
    if [[ "$(sched_jq -r --arg id "$id" '.dispatches[$id] | "\(.state) \(.fence)"' <<<"$state")" != "dispatching $(sched_jq -r .fence <<<"$record")" ]]; then
      # Fenced out: recovery already abandoned or replaced this dispatch.
      sched_unlock
      skipped="$(sched_jq -c --argjson d "$record" '. + [$d | {jobId, repo, issue, reason:"fenced"}]' <<<"$skipped")"
      continue
    fi
    if (( SCHED_EXEC_RC == 0 )); then
      sched_append "$(sched_jq -cn --argjson d "$record" --arg ex "$SCHED_EXECUTOR" --arg cmd "$SCHED_EXEC_COMMAND" \
        '{type:"dispatch_handed_off", dispatchId:$d.dispatchId, payload:{fence:$d.fence, executor:$ex, command:$cmd}}')"
      dispatched="$(sched_jq -c --arg id "$id" --argjson d "$record" --arg cmd "$SCHED_EXEC_COMMAND" --argjson s "$(sched_state)" \
        '. + [($s.dispatches[$id] | del(.claimToken)) + {command:$cmd, path:$d.path}]' <<<"$dispatched")"
    else
      sched_abandon_locked "$record" "executor_failed" yes || true
      skipped="$(sched_jq -c --argjson d "$record" '. + [$d | {jobId, repo, issue, reason:"executor_failed"}]' <<<"$skipped")"
    fi
    sched_unlock
  done
  sched_read_state
  state="$SCHED_STATE_JSON"
  SCHED_PASS_RESULT="$(sched_jq -cn --argjson s "$state" --argjson d "$dispatched" --argjson skipped "$skipped" \
    '{mode:$s.mode, dispatched:$d, skipped:$skipped, queueCursor:$s.queueCursor}')"
}

sched_cmd_mode() {
  local sub="${1:-}" mode='' by='' eid='' request existing state
  case "$sub" in
    show)
      (( $# == 1 )) || sched_usage
      sched_lock
      sched_state | sched_jq -c '{mode, by:.modeBy, at:.modeAt}' ;;
    set)
      (( $# >= 2 )) || sched_usage
      [[ "$2" == observe || "$2" == dispatch ]] || sched_bad mode
      mode="$2"
      shift 2
      while (( $# )); do
        (( $# >= 2 )) || sched_usage
        case "$1" in
          --by) sched_valid_login "$2" || sched_bad by; by="$2" ;;
          --event-id) sched_valid_event_id "$2" || sched_bad event-id; eid="$2" ;;
          *) sched_usage ;;
        esac
        shift 2
      done
      [[ -n "$by" ]] || sched_usage
      request="$(sched_jq -cnS --arg mode "$mode" --arg by "$by" '{cmd:"mode_set", mode:$mode, by:$by}')"
      sched_lock
      if existing="$(sched_idempotent "$eid")"; then sched_replay "$existing" "$request"; fi
      sched_append "$(sched_jq -cn --arg mode "$mode" --arg by "$by" --arg eid "$eid" --argjson request "$request" \
        '{type:"mode_set", payload:{mode:$mode, by:$by, request:$request}} + (if $eid == "" then {} else {eventId:$eid} end)')"
      sched_jq -cn --arg mode "$mode" '{mode:$mode, idempotent:false}' ;;
    *) sched_usage ;;
  esac
}

sched_cmd_ack() {
  local id="$1" fence='' by='' run='' eid='' request existing state st
  sched_valid_dispatch "$id" || sched_bad dispatchId
  shift
  while (( $# )); do
    (( $# >= 2 )) || sched_usage
    case "$1" in
      --fence) sched_valid_fence "$2" || sched_bad fence; fence="$2" ;;
      --by) sched_valid_login "$2" || sched_bad by; by="$2" ;;
      --run-id) sched_valid_event_id "$2" || sched_bad run-id; run="$2" ;;
      --event-id) sched_valid_event_id "$2" || sched_bad event-id; eid="$2" ;;
      *) sched_usage ;;
    esac
    shift 2
  done
  [[ -n "$fence" ]] || sched_usage
  [[ -n "$by" ]] || by="${run:-anonymous}"
  request="$(sched_jq -cnS --arg id "$id" --argjson fence "$fence" --arg by "$by" --arg run "$run" \
    '{cmd:"ack", dispatchId:$id, fence:$fence, by:$by, runId:$run}')"
  sched_lock
  if existing="$(sched_idempotent "$eid")"; then sched_replay "$existing" "$request"; fi
  state="$(sched_state)"
  sched_require_dispatch "$state" "$id"
  [[ "$(sched_jq -r .fence <<<"$SCHED_RECORD")" == "$fence" ]] || sched_conflict stale_fence
  st="$(sched_jq -r .state <<<"$SCHED_RECORD")"
  if [[ "$st" == acked ]]; then
    sched_jq -c '. + {idempotent:true}' <<<"$SCHED_RECORD"
    exit 0
  fi
  [[ "$st" == started ]] || sched_conflict invalid_transition
  sched_append "$(sched_jq -cn --arg id "$id" --argjson fence "$fence" --arg by "$by" --arg run "$run" --arg eid "$eid" \
    --argjson request "$request" \
    '{type:"dispatch_acked", dispatchId:$id, payload:({fence:$fence, by:$by, request:$request}
      + (if $run == "" then {} else {runId:$run} end))} + (if $eid == "" then {} else {eventId:$eid} end)')"
  sched_state | sched_jq -c --arg id "$id" '.dispatches[$id] + {idempotent:false}'
}

sched_cmd_finish() {
  local id="$1" fence='' outcome='' eid='' request existing state st
  sched_valid_dispatch "$id" || sched_bad dispatchId
  shift
  while (( $# )); do
    (( $# >= 2 )) || sched_usage
    case "$1" in
      --fence) sched_valid_fence "$2" || sched_bad fence; fence="$2" ;;
      --outcome) [[ "$2" == done || "$2" == requeue || "$2" == cancelled ]] || sched_bad outcome; outcome="$2" ;;
      --event-id) sched_valid_event_id "$2" || sched_bad event-id; eid="$2" ;;
      *) sched_usage ;;
    esac
    shift 2
  done
  [[ -n "$fence" && -n "$outcome" ]] || sched_usage
  request="$(sched_jq -cnS --arg id "$id" --argjson fence "$fence" --arg outcome "$outcome" \
    '{cmd:"finish", dispatchId:$id, fence:$fence, outcome:$outcome}')"
  sched_lock
  if existing="$(sched_idempotent "$eid")"; then sched_replay "$existing" "$request"; fi
  state="$(sched_state)"
  sched_require_dispatch "$state" "$id"
  [[ "$(sched_jq -r .fence <<<"$SCHED_RECORD")" == "$fence" ]] || sched_conflict stale_fence
  st="$(sched_jq -r .state <<<"$SCHED_RECORD")"
  if [[ "$st" == finished && "$(sched_jq -r .outcome <<<"$SCHED_RECORD")" == "$outcome" ]]; then
    sched_jq -c '. + {idempotent:true}' <<<"$SCHED_RECORD"
    exit 0
  fi
  [[ "$st" == isolated ]] && sched_conflict invalid_transition
  [[ "$st" == acked ]] || sched_conflict invalid_transition
  sched_queue release "$(sched_jq -r .jobId <<<"$SCHED_RECORD")" --token "$(sched_jq -r .claimToken <<<"$SCHED_RECORD")" \
    --outcome "$outcome" --event-id "$id.finish"
  case "$SCHED_QRC" in
    0) ;;
    3|5)
      sched_abandon_locked "$SCHED_RECORD" claim_lost no
      sched_conflict claim_lost ;;
    *) sched_die queue_unavailable 6 ;;
  esac
  sched_append "$(sched_jq -cn --arg id "$id" --argjson fence "$fence" --arg outcome "$outcome" --arg eid "$eid" \
    --argjson request "$request" \
    '{type:"dispatch_finished", dispatchId:$id, payload:{fence:$fence, outcome:$outcome, request:$request}}
      + (if $eid == "" then {} else {eventId:$eid} end)')"
  sched_state | sched_jq -c --arg id "$id" '.dispatches[$id] + {idempotent:false}'
}

sched_cmd_heartbeat() {
  local id="$1" fence='' valid
  sched_valid_dispatch "$id" || sched_bad dispatchId
  shift
  (( $# == 2 )) && [[ "$1" == --fence ]] || sched_usage
  sched_valid_fence "$2" || sched_bad fence
  fence="$2"
  sched_lock
  sched_require_dispatch "$(sched_state)" "$id"
  valid="$(sched_jq -r --argjson f "$fence" '.fence == $f' <<<"$SCHED_RECORD")"
  sched_jq -c --argjson v "$valid" '{dispatchId, state, leaseDeadline, fenceValid:$v}' <<<"$SCHED_RECORD"
  [[ "$valid" == true ]] || exit 5
}

# on-event and tick: one scheduling pass, never a loop.
sched_cmd_pass() {
  local kind="$1" qseq='' eid='' source='' by=scheduler request existing state cursor
  shift
  if [[ "$kind" == on-event ]] && (( $# )) && [[ "$1" != --* ]]; then
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._:/-]{0,127}$ ]] || sched_bad source
    source="$1"
    shift
  fi
  while (( $# )); do
    (( $# >= 2 )) || sched_usage
    case "$1" in
      --queue-seq) [[ "$kind" == on-event && "$2" =~ ^[0-9]{1,12}$ ]] || sched_bad queue-seq; qseq="$2" ;;
      --by) [[ "$kind" == tick ]] && sched_valid_login "$2" || sched_bad by; by="$2" ;;
      --event-id) sched_valid_event_id "$2" || sched_bad event-id; eid="$2" ;;
      *) sched_usage ;;
    esac
    shift 2
  done
  request="$(sched_jq -cnS --arg kind "$kind" --arg q "$qseq" --arg source "$source" --arg by "$by" \
    '{cmd:$kind, queueSeq:$q, source:$source, by:$by}')"
  sched_lock
  if existing="$(sched_idempotent "$eid")"; then sched_replay "$existing" "$request"; fi
  sched_unlock
  if [[ "$kind" == on-event && -z "$qseq" ]]; then
    sched_queue verify
    (( SCHED_QRC == 0 )) || sched_die queue_unavailable 6
    qseq="$(sched_jq -r '.events // empty' <<<"$SCHED_QOUT" 2>/dev/null)" || qseq=''
    [[ "$qseq" =~ ^[0-9]+$ ]] || sched_die queue_unavailable 6
  fi
  sched_recover_pass
  if [[ "$kind" == on-event ]]; then
    sched_read_state
    state="$SCHED_STATE_JSON"
    cursor="$(sched_jq -r .queueCursor <<<"$state")"
    if (( qseq <= cursor )); then
      sched_jq -c '{mode, dispatched:[], skipped:[], queueCursor, idempotent:true}' <<<"$state"
      return 0
    fi
  fi
  sched_pass "$by"
  if [[ "$kind" == on-event || -n "$eid" ]]; then
    sched_lock
    if existing="$(sched_idempotent "$eid")"; then sched_replay "$existing" "$request"; fi
    state="$(sched_state)"
    [[ -n "$qseq" ]] || qseq="$(sched_jq -r .queueCursor <<<"$state")"
    SCHED_PASS_RESULT="$(sched_jq -c --argjson q "$qseq" --argjson s "$state" \
      '.queueCursor = ([$q, $s.queueCursor] | max)' <<<"$SCHED_PASS_RESULT")"
    sched_append "$(sched_jq -cn --argjson q "$qseq" --arg source "$source" --arg eid "$eid" --argjson request "$request" \
      --argjson result "$SCHED_PASS_RESULT" \
      '{type:"queue_cursor", payload:{queueSeq:$q, source:$source, request:$request, result:$result}}
        + (if $eid == "" then {} else {eventId:$eid} end)')"
    sched_unlock
  fi
  sched_jq -c '. + {idempotent:false}' <<<"$SCHED_PASS_RESULT"
}

sched_main() {
  local cmd="${1:-}"
  command -v jq >/dev/null 2>&1 || sched_usage
  [[ -n "$cmd" ]] || sched_usage
  shift
  # shellcheck source=attempt-fence.sh
  . "$SCHED_FENCE_SCRIPT"
  fence_lock_seconds_valid || sched_bad CLAUDE_ISSUE_FENCE_LOCK_SECONDS
  sched_hash_tool || sched_die write_failed 6
  sched_config
  sched_paths || sched_usage
  mkdir -p "$SCHED_DIR" || sched_die write_failed 6
  trap fence_lock_release EXIT
  case "$cmd" in
    mode) sched_cmd_mode "$@" ;;
    show)
      (( $# <= 1 )) || sched_usage
      sched_lock
      if (( $# == 1 )); then
        sched_valid_dispatch "$1" || sched_bad dispatchId
        sched_require_dispatch "$(sched_state)" "$1"
        printf '%s\n' "$SCHED_RECORD"
      else
        sched_state
      fi ;;
    log)
      (( $# == 0 )) || sched_usage
      sched_lock
      [[ ! -f "$SCHED_LOG" ]] || sched_jq -c . "$SCHED_LOG" ;;
    verify)
      (( $# == 0 )) || sched_usage
      fence_lock_acquire || sched_die lock_timeout 6
      if sched_verify; then
        printf '{"ok":true,"seq":%s,"hash":"%s"}\n' "$SCHED_HEAD_SEQ" "$SCHED_HEAD_HASH"
      else
        printf '{"ok":false,"error":"scheduler_corrupt","reason":"%s"}\n' "$SCHED_REASON"
        exit 7
      fi ;;
    ready)
      (( $# == 0 )) || sched_usage
      sched_ready_set
      sched_jq -cn --arg mode "$SCHED_MODE" --argjson h "$SCHED_HEALTH" --argjson c "$SCHED_CANDIDATES" --argjson s "$SCHED_SKIPPED" \
        '{mode:$mode, health:$h.state, candidates:[$c[] | {jobId, repo, issue, mode, priority}], skipped:$s}' ;;
    on-event|tick) sched_cmd_pass "$cmd" "$@" ;;
    ack) (( $# >= 1 )) || sched_usage; sched_cmd_ack "$@" ;;
    finish) (( $# >= 1 )) || sched_usage; sched_cmd_finish "$@" ;;
    heartbeat) (( $# >= 1 )) || sched_usage; sched_cmd_heartbeat "$@" ;;
    recover)
      (( $# == 0 )) || sched_usage
      sched_recover_pass
      if (( SCHED_PROBE_FAILED )); then
        sched_jq -c '{error:"probe_unavailable"} + .' <<<"$SCHED_RECOVER_SUMMARY"
        exit 6
      fi
      printf '%s\n' "$SCHED_RECOVER_SUMMARY" ;;
    *) sched_usage ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  sched_main "$@"
fi
