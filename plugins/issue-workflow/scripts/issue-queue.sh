#!/usr/bin/env bash
# Persistent transactional issue queue. CLI and library: sourcing defines only
# queue_* functions and QUEUE_* variables and runs nothing.
# Files in the queue directory (CLAUDE_ISSUE_QUEUE_DIR, else
# .claude/worktrees/workflow/queue/ of the main repository, resolved through the
# git common dir so linked worktrees reach the same files):
#   events.jsonl      append-only, hash-chained audit; every line is one event
#                     {seq,at,type,jobId,...,prevHash,hash}; hash is the SHA-256
#                     of the `jq -cS 'del(.hash)'` line plus a newline, the first
#                     prevHash is "genesis"
#   events-head.json  {seq,hash} of the last event, written after the log
#   state.json        {schema,seq,hash,jobs}, the jq fold of the events (cache)
#   .queue.lock       the lock of attempt-fence.sh (fence_lock_acquire)
# Writes go through a temp file in the same directory and `mv -f`: the log, then
# the head, then state.json. The queue only reads GitHub (select-issue.sh and GET
# `gh api`); it never changes an issue and never writes the run ledger.
#
# enqueue <repo> <issue> --mode AUTO|APPROVE [--priority P0..P3] [--depends <repo>#<n>]...
#         [--authorized-by <login>] [--issue-json <path>] [--event-id <id>]
# show <jobId> | list | log | verify
# events [--after-seq <n>]     read-only: one projected line per event with the job
#                              status, authorized and openJobs after that event;
#                              no token, login, title or body
# authorize <jobId> --mode AUTO|APPROVE --by <login> [--expect-revision <r>] [--event-id <id>]
# hold|unhold|cancel <jobId> [--expect-revision <r>] [--event-id <id>]
# prioritize <jobId> --priority P0..P3 [--expect-revision <r>] [--event-id <id>]
#                              records a prioritized event; the same priority is
#                              {jobId,revision,idempotent:true} without an event
# refresh <jobId> [--issue-json <path>]
# --expect-revision is a compare-and-swap on the job revision under the lock
# (mismatch: conflict, exit 5), checked before the hold/unhold/prioritize
# no-op short cut; --event-id replays an earlier event of the same request
# (idempotent:true) and refuses another payload (event_id_conflict).
# next                         the dispatchable job: highest priority, oldest
#                              enqueuedAt, then jobId
# ready [--repo <repo>]        read-only {schema,revision,ready,blocked}: every
#                              dispatchable job in next order plus the blocked
#                              non-terminal jobs with their admission reason
# observe <jobId> [--pr <n>]   read-only {schema,jobId,repo,issue,issueState,
#                              stateReason,closedAt,pr:null|{number,merged,
#                              mergedAt,mergeCommitSha,baseRef}} via GET gh api
# claim [<jobId>] --by <who> [--expect-revision <r>] [--lease-seconds <s>] [--event-id <id>]
# release <jobId> --token <t> [--outcome requeue|done|cancelled] [--event-id <id>]
# recover                      requeues expired leases (lease_expired), rebuilds a
#                              missing or behind state.json, removes temp leftovers
# <repo> is owner/repo, https://github.com/owner/repo[.git] or
# git@github.com:owner/repo[.git]; the canonical repo id is lower-case owner/repo.
# The jobId is q-<16 hex of sha256("<repoId>#<issue>")>, stable per issue.
# Admission (never dispatched): status not queued (status), no authorization or
# an authorization of another mode (unauthorized), held or GitHub-locked
# (locked), issue not OPEN (closed), dependency cycle (cycle), a dependency that
# is neither a done job nor CLOSED on GitHub (dependency_open), title/body
# changed since the snapshot (stale_snapshot; refresh is required).
# Exits: 0 ok; 3 {error:job_not_found|no_dispatchable_job}; 4 refused
# {error:dependency_cycle|issue_not_open|not_admissible|job_terminal|
# invalid_issue_json|invalid_configuration}; 5 {error:conflict|stale_snapshot|
# event_id_conflict|not_claimed|token_mismatch}; 6 {error:github_transient|
# lock_timeout} (nothing recorded); 7 {error:queue_corrupt,reason}; 64 usage or
# {error:invalid_argument,field}. Error lines name fields, never refused values.
# enqueue, authorize, refresh, cancel and release call the best-effort hook of
# notification-hook.sh after the write and the unlock; it changes neither stdout
# nor the exit code.
# Knobs: CLAUDE_ISSUE_QUEUE_LEASE_SECONDS=3600, CLAUDE_ISSUE_FENCE_LOCK_SECONDS=30,
# CLAUDE_ISSUE_QUEUE_NOW (epoch seconds; clock override for tests).

QUEUE_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
QUEUE_FENCE_SCRIPT="$QUEUE_SCRIPT_DIR/attempt-fence.sh"
QUEUE_SELECT_SCRIPT="$QUEUE_SCRIPT_DIR/select-issue.sh"

# The pure fold of the event list into the state: start value and one step.
QUEUE_FOLD_DEFS='def queue_start: {schema:1, seq:0, hash:"genesis", jobs:{}};
def queue_step($e):
  .seq = $e.seq | .hash = $e.hash | $e.jobId as $id |
  if $e.type == "enqueued" then
    .jobs[$id] = {jobId:$id, repo:$e.repo, issue:$e.issue, key:$e.key, mode:$e.mode,
      priority:$e.priority, dependsOn:$e.dependsOn, authorization:$e.authorization,
      snapshot:$e.snapshot, status:"queued", held:false,
      revision:((.jobs[$id].revision // 0) + 1), enqueuedAt:$e.at, updatedAt:$e.at, claim:null}
  elif .jobs[$id] == null then .
  else
    .jobs[$id] |= (.revision += 1 | .updatedAt = $e.at |
      if $e.type == "authorized" then .authorization = {mode:$e.mode, by:$e.by, at:$e.at}
      elif $e.type == "held" then .held = true
      elif $e.type == "unheld" then .held = false
      elif $e.type == "prioritized" then .priority = $e.priority
      elif $e.type == "refreshed" then .snapshot = $e.snapshot | .status = "queued" | .claim = null
      elif $e.type == "cancelled" then .status = "cancelled" | .claim = null
      elif $e.type == "claimed" then .status = "claimed"
        | .claim = {by:$e.by, token:$e.token, leaseDeadline:$e.leaseDeadline, claimedAt:$e.at}
      elif $e.type == "released" then
        .status = (if $e.outcome == "requeue" then "queued" else $e.outcome end) | .claim = null
      elif $e.type == "lease_expired" then .status = "queued" | .claim = null
      else . end)
  end;'
QUEUE_FOLD="$QUEUE_FOLD_DEFS"' reduce .[] as $e (queue_start; queue_step($e))'

# Graph helpers: the dependency graph over all non-cancelled jobs.
QUEUE_GRAPH_DEFS='def qkey: "\(.repo)#\(.issue)";
  def graph($skip): [.jobs[] | select(.status != "cancelled" and .key != $skip)
    | {key: .key, value: [.dependsOn[] | qkey]}] | from_entries;
  def reach($g; $start): {seen: {}, stack: $start}
    | until(.stack | length == 0; .stack[0] as $k | .stack |= .[1:]
      | if .seen[$k] then . else .seen[$k] = true | .stack += ($g[$k] // []) end)
    | .seen;'

queue_jq() { jq "$@" | tr -d '\r'; }

queue_usage() {
  echo 'usage: issue-queue.sh enqueue <repo> <issue> --mode AUTO|APPROVE [--priority P0..P3] [--depends <repo>#<n>]... [--authorized-by <login>] [--issue-json <path>] [--event-id <id>] | show <jobId> | list | log | verify | authorize <jobId> --mode M --by <login> [--expect-revision <r>] [--event-id <id>] | hold|unhold|cancel <jobId> [--expect-revision <r>] [--event-id <id>] | prioritize <jobId> --priority P0..P3 [--expect-revision <r>] [--event-id <id>] | refresh <jobId> [--issue-json <path>] | next | ready [--repo <repo>] | observe <jobId> [--pr <n>] | claim [<jobId>] --by <who> [--expect-revision <r>] [--lease-seconds <s>] [--event-id <id>] | release <jobId> --token <t> [--outcome requeue|done|cancelled] [--event-id <id>] | recover' >&2
  exit 64
}

queue_die() { printf '{"error":"%s"}\n' "$1"; exit "$2"; }
queue_bad() { printf '{"error":"invalid_argument","field":"%s"}\n' "$1"; exit 64; }
queue_refuse() { printf '{"error":"%s","reason":"%s"}\n' "$1" "$2"; exit "$3"; }

# Sets the QUEUE_* paths and points the fence lock at the queue directory.
queue_paths() {
  local common root
  if [[ -n "${CLAUDE_ISSUE_QUEUE_DIR:-}" ]]; then
    QUEUE_DIR="$CLAUDE_ISSUE_QUEUE_DIR"
  else
    common="$(git rev-parse --git-common-dir 2>/dev/null)" || return 64
    root="$(cd "$common/.." && pwd -P)" || return 64
    QUEUE_DIR="$root/.claude/worktrees/workflow/queue"
  fi
  QUEUE_LOG="$QUEUE_DIR/events.jsonl"
  QUEUE_HEAD="$QUEUE_DIR/events-head.json"
  QUEUE_STATE="$QUEUE_DIR/state.json"
  FENCE_RECOVERY="$QUEUE_DIR"
  FENCE_LOCK="$QUEUE_DIR/.queue.lock"
}

queue_hash_tool() {
  if command -v sha256sum >/dev/null 2>&1; then QUEUE_HASH=(sha256sum)
  elif command -v shasum >/dev/null 2>&1; then QUEUE_HASH=(shasum -a 256)
  else return 4; fi
}

queue_sha() { printf '%s\n' "$1" | "${QUEUE_HASH[@]}" | cut -d' ' -f1; }

# Canonical repo id of the three accepted forms; returns 1 otherwise.
queue_repo_id() {
  local value="$1" owner name
  value="${value%/}"
  case "$value" in
    https://github.com/*|http://github.com/*) value="${value#*://github.com/}" ;;
    git@github.com:*) value="${value#git@github.com:}" ;;
    ssh://git@github.com/*) value="${value#ssh://git@github.com/}" ;;
  esac
  value="${value%.git}"
  [[ "$value" =~ ^([A-Za-z0-9][A-Za-z0-9-]{0,38})/([A-Za-z0-9._-]{1,100})$ ]] || return 1
  owner="${BASH_REMATCH[1]}" name="${BASH_REMATCH[2]}"
  [[ "$name" != . && "$name" != .. ]] || return 1
  printf '%s/%s\n' "${owner,,}" "${name,,}"
}

queue_job_id() { printf 'q-%s\n' "$(queue_sha "$1#$2" | cut -c1-16)"; }

queue_valid_issue() { [[ "$1" =~ ^[1-9][0-9]{0,8}$ ]]; }
queue_valid_job() { [[ "$1" =~ ^q-[0-9a-f]{16}$ ]]; }
QUEUE_LOGIN_RE='^[A-Za-z0-9][A-Za-z0-9._@:/-]{0,127}(\[bot\])?$'
queue_valid_login() { [[ "$1" =~ $QUEUE_LOGIN_RE ]]; }
queue_valid_event_id() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$ ]]; }

# Re-hashes the whole chain and checks the head. Sets QUEUE_HEAD_SEQ,
# QUEUE_HEAD_HASH, QUEUE_EVENTS and, when invalid, QUEUE_REASON. Returns 0 or 7.
queue_verify() {
  local tmp i n prev expected stored seq hashes=() files=() lines=() meta=() head
  QUEUE_REASON='' QUEUE_HEAD_SEQ=0 QUEUE_HEAD_HASH=genesis QUEUE_EVENTS=0
  if [[ ! -f "$QUEUE_LOG" ]]; then
    [[ ! -f "$QUEUE_HEAD" ]] || { QUEUE_REASON=truncated; return 7; }
    return 0
  fi
  [[ -f "$QUEUE_HEAD" ]] || { QUEUE_REASON=head_missing; return 7; }
  mapfile -t lines < <(queue_jq -cS 'if type == "object" then del(.hash) else error("not an object") end' "$QUEUE_LOG" 2>/dev/null; echo "rc=$?")
  [[ "${lines[-1]}" == rc=0 ]] || { QUEUE_REASON=invalid_json; return 7; }
  unset 'lines[-1]'
  mapfile -t meta < <(queue_jq -r '"\(.seq)\t\(.prevHash)\t\(.hash)"' "$QUEUE_LOG")
  n="${#lines[@]}"
  (( n > 0 )) || { QUEUE_REASON=empty_log; return 7; }
  [[ "$(grep -c '' "$QUEUE_LOG")" == "$n" && "${#meta[@]}" == "$n" ]] || { QUEUE_REASON=invalid_json; return 7; }
  tmp="$(mktemp -d)"
  for ((i = 0; i < n; i++)); do
    printf '%s\n' "${lines[$i]}" >"$tmp/$i"
    files+=("$i")
  done
  mapfile -t hashes < <(cd "$tmp" && "${QUEUE_HASH[@]}" "${files[@]}" | cut -d' ' -f1 | tr -d '\\')
  rm -rf "${tmp:?}"
  prev=genesis
  for ((i = 0; i < n; i++)); do
    IFS=$'\t' read -r seq expected stored <<<"${meta[$i]}"
    [[ "$seq" == "$((i + 1))" ]] || { QUEUE_REASON=seq_gap; return 7; }
    [[ "$expected" == "$prev" ]] || { QUEUE_REASON=prev_hash; return 7; }
    [[ "$stored" == "${hashes[$i]}" ]] || { QUEUE_REASON=hash_mismatch; return 7; }
    prev="$stored"
  done
  head="$(queue_jq -r '"\(.seq) \(.hash)"' "$QUEUE_HEAD" 2>/dev/null)" || { QUEUE_REASON=head_mismatch; return 7; }
  [[ "$head" == "$n $prev" ]] || { QUEUE_REASON=head_mismatch; return 7; }
  QUEUE_HEAD_SEQ="$n" QUEUE_HEAD_HASH="$prev" QUEUE_EVENTS="$n"
}

queue_verify_or_die() {
  queue_verify || { printf '{"error":"queue_corrupt","reason":"%s"}\n' "$QUEUE_REASON"; exit 7; }
}

queue_lock() {
  fence_lock_acquire || queue_die lock_timeout 6
  queue_verify_or_die
}

queue_unlock() { fence_lock_release; }

queue_fold() {
  if [[ -f "$QUEUE_LOG" ]]; then queue_jq -cs "$QUEUE_FOLD" "$QUEUE_LOG"
  else queue_jq -cn "[] | $QUEUE_FOLD"; fi
}

# True when state.json matches the verified head.
queue_state_current() {
  [[ -f "$QUEUE_STATE" ]] || return 1
  [[ "$(queue_jq -r '"\(.seq) \(.hash)"' "$QUEUE_STATE" 2>/dev/null)" == "$QUEUE_HEAD_SEQ $QUEUE_HEAD_HASH" ]]
}

# Prints the state of the verified events: state.json when current, else the fold.
queue_state() {
  if queue_state_current; then queue_jq -c . "$QUEUE_STATE"; else queue_fold; fi
}

queue_write_file() {
  local tmp
  tmp="$(dirname "$1")/.$(basename "$1").$$"
  printf '%s\n' "$2" >"$tmp"
  mv -f "$tmp" "$1"
}

# Appends one event under the lock after queue_lock. Sets QUEUE_LAST_EVENT.
queue_append() {
  local canon hash line tmp seq=$((QUEUE_HEAD_SEQ + 1))
  canon="$(queue_jq -cS --argjson seq "$seq" --arg prev "$QUEUE_HEAD_HASH" --argjson now "$QUEUE_NOW" \
    '. + {seq:$seq, prevHash:$prev, at:($now | todate)}' <<<"$1")"
  hash="$(queue_sha "$canon")"
  line="$(queue_jq -cS --arg h "$hash" '. + {hash:$h}' <<<"$canon")"
  tmp="$QUEUE_DIR/.events.jsonl.$$"
  { if [[ -f "$QUEUE_LOG" ]]; then cat "$QUEUE_LOG"; fi; printf '%s\n' "$line"; } >"$tmp"
  mv -f "$tmp" "$QUEUE_LOG"
  QUEUE_HEAD_SEQ="$seq" QUEUE_HEAD_HASH="$hash"
  queue_write_file "$QUEUE_HEAD" "{\"seq\":$seq,\"hash\":\"$hash\"}"
  queue_write_file "$QUEUE_STATE" "$(queue_fold)"
  QUEUE_LAST_EVENT="$line"
}

# Prints the earlier event with that eventId; returns 1 when there is none.
queue_idempotent() {
  local found
  [[ -n "$1" && -f "$QUEUE_LOG" ]] || return 1
  found="$(queue_jq -c --arg id "$1" 'select(.eventId == $id)' "$QUEUE_LOG" | head -n 1)"
  [[ -n "$found" ]] || return 1
  printf '%s\n' "$found"
}

# Replays an earlier event of the same request, or refuses another payload.
queue_replay() {
  local event="$1" request="$2" state
  [[ "$(queue_jq -cS '.request' <<<"$event")" == "$(queue_jq -cS . <<<"$request")" ]] || queue_die event_id_conflict 5
  state="$(queue_state)"
  queue_jq -c --argjson s "$state" '{jobId, revision: ($s.jobs[.jobId].revision), idempotent: true}
    + (if .type == "claimed" then {token, leaseDeadline} elif .type == "released" then {outcome} else {} end)' <<<"$event"
  exit 0
}

queue_job() { queue_jq -c --arg id "$2" '.jobs[$id] // empty' <<<"$1"; }

queue_require_job() {
  QUEUE_JOB="$(queue_job "$1" "$2")"
  [[ -n "$QUEUE_JOB" ]] || queue_die job_not_found 3
}

queue_terminal() { [[ "$(queue_jq -r '.status' <<<"$1")" == done || "$(queue_jq -r '.status' <<<"$1")" == cancelled ]]; }

queue_now() {
  QUEUE_NOW="${CLAUDE_ISSUE_QUEUE_NOW:-$(date -u +%s)}"
  [[ "$QUEUE_NOW" =~ ^[1-9][0-9]*$ ]]
}

queue_issue_hash() { queue_sha "$(queue_jq -cS '{title, body: (.body // "")}' <<<"$1")"; }

# Reads the issue through select-issue.sh. Sets QUEUE_ISSUE. Returns 0, 4 (not
# open or missing) or 6 (GitHub failure).
queue_fetch_issue() {
  local rc=0
  QUEUE_ISSUE="$(CLAUDE_ISSUE_REPO="$1" bash "$QUEUE_SELECT_SCRIPT" "$2" 2>/dev/null | tr -d '\r')" || rc=$?
  (( rc == 0 )) || { (( rc == 4 )) && return 4; return 6; }
  queue_jq -e 'type == "object" and (.title | type) == "string"' <<<"$QUEUE_ISSUE" >/dev/null 2>&1 || return 6
}

# Prints the snapshot JSON of an issue document.
queue_snapshot() {
  queue_jq -c --arg hash "$(queue_issue_hash "$1")" \
    '{title, body: (.body // ""), url: (.url // ""), state, hash: $hash}' <<<"$1"
}

# Snapshot of <repo> <issue> [<issue-json path>]. Sets QUEUE_SNAPSHOT or dies.
queue_take_snapshot() {
  local doc rc=0
  if [[ -n "$3" ]]; then
    [[ -f "$3" ]] || queue_die invalid_issue_json 4
    doc="$(tr -d '\r' <"$3")"
    queue_jq -e --argjson n "$2" 'type == "object" and .number == $n and (.title | type) == "string"
      and ((.body // "") | type) == "string"' <<<"$doc" >/dev/null 2>&1 || queue_die invalid_issue_json 4
    [[ "$(queue_jq -r '.state // "OPEN"' <<<"$doc")" == OPEN ]] || queue_die issue_not_open 4
  else
    queue_fetch_issue "$1" "$2" || rc=$?
    (( rc != 4 )) || queue_die issue_not_open 4
    (( rc == 0 )) || queue_die github_transient 6
    doc="$QUEUE_ISSUE"
  fi
  QUEUE_SNAPSHOT="$(queue_snapshot "$doc")"
}

# GET of one issue field through gh api; returns 6 on a failure.
queue_gh_field() {
  local out
  out="$(gh api "repos/$1/issues/$2" --jq "$3" 2>/dev/null | tr -d '\r')" || return 6
  [[ -n "$out" ]] || return 6
  printf '%s\n' "$out"
}

# GET of one GitHub resource (<api path> <jq filter>) as a compact JSON object;
# returns 6 on a failure or a non-object result. Read only, like queue_gh_field.
queue_gh_doc() {
  local out
  out="$(gh api "$1" --jq "$2" 2>/dev/null | tr -d '\r')" || return 6
  out="$(queue_jq -c 'select(type == "object")' <<<"$out" 2>/dev/null)" || return 6
  [[ -n "$out" ]] || return 6
  printf '%s\n' "$out"
}

# Admission of <jobId> against <state>. Sets QUEUE_REASON ('' when dispatchable)
# and QUEUE_ADMIT_REVISION. Returns 0 dispatchable, 1 refused, 6 GitHub failure.
queue_admit() {
  local state="$1" id="$2" info status authorized held cycle revision repo issue hash deps=() dep rc=0 value
  QUEUE_REASON=''
  info="$(queue_jq -r --arg id "$id" "$QUEUE_GRAPH_DEFS"' .jobs[$id] as $j | graph("") as $g
    | [$j.status, (if $j.authorization == null or $j.authorization.mode != $j.mode then "no" else "yes" end),
       ($j.held | tostring), (reach($g; $g[$j.key] // []) | has($j.key) | tostring),
       $j.revision, $j.repo, $j.issue, $j.snapshot.hash] | @tsv' <<<"$state")"
  IFS=$'\t' read -r status authorized held cycle revision repo issue hash <<<"$info"
  QUEUE_ADMIT_REVISION="$revision"
  [[ "$status" == queued ]] || { QUEUE_REASON=status; return 1; }
  [[ "$authorized" == yes ]] || { QUEUE_REASON=unauthorized; return 1; }
  [[ "$held" == false ]] || { QUEUE_REASON=locked; return 1; }
  [[ "$cycle" == false ]] || { QUEUE_REASON=cycle; return 1; }
  queue_fetch_issue "$repo" "$issue" || rc=$?
  (( rc != 4 )) || { QUEUE_REASON=closed; return 1; }
  (( rc == 0 )) || return 6
  value="$(queue_gh_field "$repo" "$issue" .locked)" || return 6
  [[ "$value" == false ]] || { QUEUE_REASON=locked; return 1; }
  mapfile -t deps < <(queue_jq -r --arg id "$id" '.jobs as $jobs | .jobs[$id].dependsOn[]
    | "\(.repo)#\(.issue)" as $k
    | select(([$jobs[] | select(.key == $k and .status == "done")] | length) == 0)
    | "\(.repo)\t\(.issue)"' <<<"$state")
  for dep in "${deps[@]}"; do
    [[ -n "$dep" ]] || continue
    value="$(queue_gh_field "${dep%%$'\t'*}" "${dep#*$'\t'}" .state)" || return 6
    [[ "${value,,}" == closed ]] || { QUEUE_REASON=dependency_open; return 1; }
  done
  [[ "$(queue_issue_hash "$QUEUE_ISSUE")" == "$hash" ]] || { QUEUE_REASON=stale_snapshot; return 1; }
  return 0
}

# Queued jobs in dispatch order.
queue_candidates() {
  queue_jq -r '[.jobs[] | select(.status == "queued")] | sort_by(.priority, .enqueuedAt, .jobId) | .[].jobId' <<<"$1"
}

# First dispatchable job of <state>. Sets QUEUE_PICK and QUEUE_SKIPPED.
queue_pick() {
  local id rc
  QUEUE_PICK='' QUEUE_SKIPPED='[]'
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    rc=0
    queue_admit "$1" "$id" || rc=$?
    (( rc != 6 )) || queue_die github_transient 6
    if (( rc == 0 )); then QUEUE_PICK="$id"; return 0; fi
    QUEUE_SKIPPED="$(queue_jq -c --arg id "$id" --arg r "$QUEUE_REASON" '. + [{jobId:$id, reason:$r}]' <<<"$QUEUE_SKIPPED")"
  done < <(queue_candidates "$1")
  return 1
}

# Under the lock: requeue expired leases, rebuild state.json, remove temp files.
queue_recover_locked() {
  local state ids=() id removed=0 rebuilt=false file
  for file in "$QUEUE_DIR"/.events.jsonl.* "$QUEUE_DIR"/.state.json.* "$QUEUE_DIR"/.events-head.json.*; do
    [[ -e "$file" ]] || continue
    rm -f "$file"
    removed=$((removed + 1))
  done
  if [[ -f "$QUEUE_LOG" ]] && ! queue_state_current; then
    queue_write_file "$QUEUE_STATE" "$(queue_fold)"
    rebuilt=true
  fi
  state="$(queue_state)"
  mapfile -t ids < <(queue_jq -r --argjson now "$QUEUE_NOW" \
    '[.jobs[] | select(.status == "claimed" and .claim.leaseDeadline <= $now)] | sort_by(.jobId) | .[].jobId' <<<"$state")
  for id in "${ids[@]}"; do
    [[ -n "$id" ]] || continue
    queue_append "$(queue_jq -cn --arg id "$id" '{type:"lease_expired", jobId:$id}')"
  done
  QUEUE_RECOVERED="$(printf '%s\n' "${ids[@]}" | queue_jq -Rsc 'split("\n") | map(select(length > 0))')"
  QUEUE_RECOVER_SUMMARY="{\"recovered\":$QUEUE_RECOVERED,\"stateRebuilt\":$rebuilt,\"tempRemoved\":$removed}"
}

queue_cmd_enqueue() {
  local repo issue mode='' priority=P2 by='' json='' eid='' dep deps=() depjson request key id state existing
  (( $# >= 2 )) || queue_usage
  repo="$(queue_repo_id "$1")" || queue_bad repo
  queue_valid_issue "$2" || queue_bad issue
  issue="$2"
  shift 2
  while (( $# )); do
    (( $# >= 2 )) || queue_usage
    case "$1" in
      --mode) [[ "$2" == AUTO || "$2" == APPROVE ]] || queue_bad mode; mode="$2" ;;
      --priority) [[ "$2" =~ ^P[0-3]$ ]] || queue_bad priority; priority="$2" ;;
      --depends)
        [[ "$2" == *'#'* ]] || queue_bad depends
        dep="$(queue_repo_id "${2%'#'*}")" || queue_bad depends
        queue_valid_issue "${2##*#}" || queue_bad depends
        deps+=("$dep#${2##*#}") ;;
      --authorized-by) queue_valid_login "$2" || queue_bad authorized-by; by="$2" ;;
      --issue-json) json="$2" ;;
      --event-id) queue_valid_event_id "$2" || queue_bad event-id; eid="$2" ;;
      *) queue_usage ;;
    esac
    shift 2
  done
  [[ -n "$mode" ]] || queue_usage
  key="$repo#$issue"
  id="$(queue_job_id "$repo" "$issue")"
  depjson="$(printf '%s\n' "${deps[@]}" | queue_jq -Rsc 'split("\n") | map(select(length > 0)
    | capture("^(?<repo>.*)#(?<issue>[0-9]+)$") | .issue |= tonumber) | unique_by("\(.repo)#\(.issue)")')"
  request="$(queue_jq -cnS --arg repo "$repo" --argjson issue "$issue" --arg mode "$mode" --arg priority "$priority" \
    --argjson deps "$depjson" --arg by "$by" \
    '{cmd:"enqueue", repo:$repo, issue:$issue, mode:$mode, priority:$priority, dependsOn:$deps, authorizedBy:$by}')"
  # Pass 1 (pre-check), GitHub read outside the lock, pass 2 (transaction).
  local pass
  for pass in 1 2; do
    queue_lock
    if existing="$(queue_idempotent "$eid")"; then queue_replay "$existing" "$request"; fi
    state="$(queue_state)"
    existing="$(queue_job "$state" "$id")"
    if [[ -n "$existing" ]] && ! queue_terminal "$existing"; then
      queue_jq -c '{jobId, revision, idempotent: true}' <<<"$existing"
      exit 0
    fi
    [[ "$(queue_jq -r --arg key "$key" --argjson deps "$depjson" "$QUEUE_GRAPH_DEFS"' ($deps | map(qkey)) as $d
      | (graph($key) + {($key): $d}) as $g | reach($g; $d) | has($key)' <<<"$state")" == false ]] \
      || queue_die dependency_cycle 4
    if (( pass == 1 )); then
      queue_unlock
      queue_take_snapshot "$repo" "$issue" "$json"
    fi
  done
  queue_append "$(queue_jq -cn --arg id "$id" --arg key "$key" --argjson request "$request" \
    --argjson snapshot "$QUEUE_SNAPSHOT" --arg eid "$eid" --argjson now "$QUEUE_NOW" \
    '$request | {type:"enqueued", jobId:$id, key:$key, repo, issue, mode, priority, dependsOn,
      authorization: (if .authorizedBy == "" then null else {mode, by: .authorizedBy, at: ($now | todate)} end),
      snapshot:$snapshot, request:$request} + (if $eid == "" then {} else {eventId:$eid} end)')"
  queue_jq -c --arg id "$id" '{jobId:$id, revision:(.jobs[$id].revision), idempotent:false}' "$QUEUE_STATE"
}

# Job commands without a GitHub read: authorize, hold, unhold, cancel, prioritize.
# Optional --expect-revision (compare-and-swap under the lock, before the no-op
# short cut) and --event-id (replay of the same request, else event_id_conflict).
# Without them the event and the output are those of the plain command.
queue_cmd_simple() {
  local cmd="$1" id="$2" mode='' by='' priority='' expect='' eid='' event state existing request current
  queue_valid_job "$id" || queue_bad jobId
  shift 2
  while (( $# )); do
    (( $# >= 2 )) || queue_usage
    case "$cmd $1" in
      'authorize --mode') [[ "$2" == AUTO || "$2" == APPROVE ]] || queue_bad mode; mode="$2" ;;
      'authorize --by') queue_valid_login "$2" || queue_bad by; by="$2" ;;
      'prioritize --priority') [[ "$2" =~ ^P[0-3]$ ]] || queue_bad priority; priority="$2" ;;
      *' --expect-revision') [[ "$2" =~ ^[1-9][0-9]*$ ]] || queue_bad expect-revision; expect="$2" ;;
      *' --event-id') queue_valid_event_id "$2" || queue_bad event-id; eid="$2" ;;
      *) queue_usage ;;
    esac
    shift 2
  done
  [[ "$cmd" != authorize || ( -n "$mode" && -n "$by" ) ]] || queue_usage
  [[ "$cmd" != prioritize || -n "$priority" ]] || queue_usage
  request="$(queue_jq -cnS --arg cmd "$cmd" --arg id "$id" --arg mode "$mode" --arg by "$by" \
    --arg priority "$priority" --arg expect "$expect" \
    '{cmd:$cmd, jobId:$id, expectRevision:$expect}
      + (if $cmd == "authorize" then {mode:$mode, by:$by} else {} end)
      + (if $cmd == "prioritize" then {priority:$priority} else {} end)')"
  queue_lock
  if existing="$(queue_idempotent "$eid")"; then queue_replay "$existing" "$request"; fi
  state="$(queue_state)"
  queue_require_job "$state" "$id"
  ! queue_terminal "$QUEUE_JOB" || queue_die job_terminal 4
  [[ -z "$expect" || "$(queue_jq -r '.revision' <<<"$QUEUE_JOB")" == "$expect" ]] || queue_die conflict 5
  case "$cmd" in
    authorize) event="$(queue_jq -cn --arg id "$id" --arg mode "$mode" --arg by "$by" '{type:"authorized", jobId:$id, mode:$mode, by:$by}')" ;;
    hold|unhold)
      if [[ "$(queue_jq -r '.held' <<<"$QUEUE_JOB")" == "$([[ "$cmd" == hold ]] && echo true || echo false)" ]]; then
        queue_jq -c '{jobId, revision, idempotent: true}' <<<"$QUEUE_JOB"
        exit 0
      fi
      event="$(queue_jq -cn --arg id "$id" --arg type "$([[ "$cmd" == hold ]] && echo held || echo unheld)" '{type:$type, jobId:$id}')" ;;
    cancel) event="$(queue_jq -cn --arg id "$id" '{type:"cancelled", jobId:$id}')" ;;
    prioritize)
      current="$(queue_jq -r '.priority' <<<"$QUEUE_JOB")"
      if [[ "$current" == "$priority" ]]; then
        queue_jq -c '{jobId, revision, idempotent: true}' <<<"$QUEUE_JOB"
        exit 0
      fi
      event="$(queue_jq -cn --arg id "$id" --arg priority "$priority" --arg from "$current" \
        '{type:"prioritized", jobId:$id, priority:$priority, previousPriority:$from}')" ;;
  esac
  if [[ -n "$eid" ]]; then
    event="$(queue_jq -c --argjson request "$request" --arg eid "$eid" '. + {request:$request, eventId:$eid}' <<<"$event")"
  fi
  queue_append "$event"
  if [[ "$cmd" == prioritize ]]; then
    queue_jq -c --arg id "$id" '.jobs[$id] | {jobId, revision, status, priority, idempotent: false}' "$QUEUE_STATE"
  else
    queue_jq -c --arg id "$id" '.jobs[$id] | {jobId, revision, status, held, idempotent: false}' "$QUEUE_STATE"
  fi
}

queue_cmd_refresh() {
  local id="$1" json='' state repo issue
  queue_valid_job "$id" || queue_bad jobId
  shift
  while (( $# )); do
    (( $# >= 2 )) || queue_usage
    case "$1" in --issue-json) json="$2" ;; *) queue_usage ;; esac
    shift 2
  done
  queue_lock
  state="$(queue_state)"
  queue_require_job "$state" "$id"
  ! queue_terminal "$QUEUE_JOB" || queue_die job_terminal 4
  repo="$(queue_jq -r '.repo' <<<"$QUEUE_JOB")" issue="$(queue_jq -r '.issue' <<<"$QUEUE_JOB")"
  queue_unlock
  queue_take_snapshot "$repo" "$issue" "$json"
  queue_lock
  state="$(queue_state)"
  queue_require_job "$state" "$id"
  ! queue_terminal "$QUEUE_JOB" || queue_die job_terminal 4
  queue_append "$(queue_jq -cn --arg id "$id" --argjson snapshot "$QUEUE_SNAPSHOT" '{type:"refreshed", jobId:$id, snapshot:$snapshot}')"
  queue_jq -c --arg id "$id" '.jobs[$id] | {jobId, revision, status, idempotent: false}' "$QUEUE_STATE"
}

queue_cmd_next() {
  local state
  (( $# == 0 )) || queue_usage
  queue_lock
  queue_recover_locked
  state="$(queue_state)"
  queue_unlock
  if queue_pick "$state"; then
    queue_jq -c --arg id "$QUEUE_PICK" --argjson skipped "$QUEUE_SKIPPED" \
      '.jobs[$id] | {jobId, revision, repo, issue, mode, priority, skipped:$skipped}' <<<"$state"
  else
    printf '{"error":"no_dispatchable_job","skipped":%s}\n' "$QUEUE_SKIPPED"
    exit 3
  fi
}

# Read-only: the whole dispatchable set and the blocked jobs with their reasons.
# Records no event and runs no recovery; GitHub reads happen outside the lock.
queue_cmd_ready() {
  local repo='' state id rc ready='[]' blocked='[]'
  while (( $# )); do
    (( $# >= 2 )) || queue_usage
    case "$1" in
      --repo) repo="$(queue_repo_id "$2")" || queue_bad repo ;;
      *) queue_usage ;;
    esac
    shift 2
  done
  queue_lock
  state="$(queue_state)"
  queue_unlock
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    [[ -z "$repo" || "$(queue_jq -r --arg id "$id" '.jobs[$id].repo' <<<"$state")" == "$repo" ]] || continue
    rc=0
    queue_admit "$state" "$id" || rc=$?
    (( rc != 6 )) || queue_die github_transient 6
    if (( rc == 0 )); then
      ready="$(queue_jq -c --arg id "$id" '. + [$id]' <<<"$ready")"
    else
      blocked="$(queue_jq -c --arg id "$id" --arg r "$QUEUE_REASON" '. + [{jobId:$id, reason:$r}]' <<<"$blocked")"
    fi
  done < <(queue_candidates "$state")
  # Claimed jobs are non-terminal but not queued: blocked by status, no GitHub read.
  blocked="$(queue_jq -c --arg repo "$repo" --argjson b "$blocked" '$b + ([.jobs[]
    | select(.status == "claimed" and ($repo == "" or .repo == $repo))]
    | sort_by(.priority, .enqueuedAt, .jobId) | map({jobId, reason:"status"}))' <<<"$state")"
  queue_jq -c --argjson ready "$ready" --argjson blocked "$blocked" '.jobs as $jobs
    | {schema:1, revision:.seq,
       ready: [$ready[] | $jobs[.] | {jobId, repo, issue, priority, mode, enqueuedAt, revision}],
       blocked: [$blocked[] | . as $b | $jobs[$b.jobId] | {jobId, repo, issue, reason:$b.reason}]}' <<<"$state"
}

queue_cmd_claim() {
  local id='' by='' expect='' lease="${CLAUDE_ISSUE_QUEUE_LEASE_SECONDS:-3600}" eid='' state existing request rc token revision status
  [[ "$lease" =~ ^[1-9][0-9]*$ ]] || queue_die invalid_configuration 4
  if (( $# )) && [[ "$1" != --* ]]; then queue_valid_job "$1" || queue_bad jobId; id="$1"; shift; fi
  while (( $# )); do
    (( $# >= 2 )) || queue_usage
    case "$1" in
      --by) queue_valid_login "$2" || queue_bad by; by="$2" ;;
      --expect-revision) [[ "$2" =~ ^[1-9][0-9]*$ ]] || queue_bad expect-revision; expect="$2" ;;
      --lease-seconds) [[ "$2" =~ ^[1-9][0-9]{0,7}$ ]] || queue_bad lease-seconds; lease="$2" ;;
      --event-id) queue_valid_event_id "$2" || queue_bad event-id; eid="$2" ;;
      *) queue_usage ;;
    esac
    shift 2
  done
  [[ -n "$by" ]] || queue_usage
  request="$(queue_jq -cnS --arg id "$id" --arg by "$by" --arg expect "$expect" --arg lease "$lease" \
    '{cmd:"claim", jobId:$id, by:$by, expectRevision:$expect, leaseSeconds:$lease}')"
  queue_lock
  if existing="$(queue_idempotent "$eid")"; then queue_replay "$existing" "$request"; fi
  queue_recover_locked
  state="$(queue_state)"
  queue_unlock
  if [[ -n "$id" ]]; then
    queue_require_job "$state" "$id"
    status="$(queue_jq -r '.status' <<<"$QUEUE_JOB")"
    [[ "$status" != claimed ]] || queue_die conflict 5
    [[ -z "$expect" || "$(queue_jq -r '.revision' <<<"$QUEUE_JOB")" == "$expect" ]] || queue_die conflict 5
    rc=0
    queue_admit "$state" "$id" || rc=$?
    (( rc != 6 )) || queue_die github_transient 6
    if (( rc != 0 )); then
      [[ "$QUEUE_REASON" != stale_snapshot ]] || queue_die stale_snapshot 5
      queue_refuse not_admissible "$QUEUE_REASON" 4
    fi
  else
    queue_pick "$state" || { printf '{"error":"no_dispatchable_job","skipped":%s}\n' "$QUEUE_SKIPPED"; exit 3; }
    id="$QUEUE_PICK"
    [[ -z "$expect" || "$QUEUE_ADMIT_REVISION" == "$expect" ]] || queue_die conflict 5
  fi
  revision="$QUEUE_ADMIT_REVISION"
  # Compare-and-swap under the lock: any change since the read bumps revision.
  queue_lock
  if existing="$(queue_idempotent "$eid")"; then queue_replay "$existing" "$request"; fi
  state="$(queue_state)"
  [[ "$(queue_jq -r --arg id "$id" '.jobs[$id] | "\(.revision) \(.status)"' <<<"$state")" == "$revision queued" ]] \
    || queue_die conflict 5
  token="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n\r')"
  [[ "$token" =~ ^[0-9a-f]{32}$ ]] || queue_die invalid_configuration 4
  queue_append "$(queue_jq -cn --arg id "$id" --arg by "$by" --arg token "$token" --argjson deadline "$((QUEUE_NOW + lease))" \
    --argjson request "$request" --arg eid "$eid" \
    '{type:"claimed", jobId:$id, by:$by, token:$token, leaseDeadline:$deadline, request:$request}
      + (if $eid == "" then {} else {eventId:$eid} end)')"
  queue_jq -c --arg id "$id" --arg token "$token" \
    '.jobs[$id] | {jobId, revision, token:$token, leaseDeadline:.claim.leaseDeadline, idempotent:false}' "$QUEUE_STATE"
}

queue_cmd_release() {
  local id="$1" token='' outcome=requeue eid='' state existing request
  queue_valid_job "$id" || queue_bad jobId
  shift
  while (( $# )); do
    (( $# >= 2 )) || queue_usage
    case "$1" in
      --token) [[ "$2" =~ ^[0-9a-f]{1,64}$ ]] || queue_bad token; token="$2" ;;
      --outcome) [[ "$2" == requeue || "$2" == done || "$2" == cancelled ]] || queue_bad outcome; outcome="$2" ;;
      --event-id) queue_valid_event_id "$2" || queue_bad event-id; eid="$2" ;;
      *) queue_usage ;;
    esac
    shift 2
  done
  [[ -n "$token" ]] || queue_usage
  request="$(queue_jq -cnS --arg id "$id" --arg token "$token" --arg outcome "$outcome" \
    '{cmd:"release", jobId:$id, token:$token, outcome:$outcome}')"
  queue_lock
  if existing="$(queue_idempotent "$eid")"; then queue_replay "$existing" "$request"; fi
  state="$(queue_state)"
  queue_require_job "$state" "$id"
  [[ "$(queue_jq -r '.status' <<<"$QUEUE_JOB")" == claimed ]] || queue_die not_claimed 5
  [[ "$(queue_jq -r '.claim.token' <<<"$QUEUE_JOB")" == "$token" ]] || queue_die token_mismatch 5
  queue_append "$(queue_jq -cn --arg id "$id" --arg outcome "$outcome" --argjson request "$request" --arg eid "$eid" \
    '{type:"released", jobId:$id, outcome:$outcome, request:$request} + (if $eid == "" then {} else {eventId:$eid} end)')"
  queue_jq -c --arg id "$id" '.jobs[$id] | {jobId, revision, status, idempotent:false}' "$QUEUE_STATE"
}

# Read-only: the GitHub issue state of a job and, with --pr, the merge state of a
# pull request. Records no event and runs no recovery; the job is read under the
# lock, GitHub (GET only) outside it.
queue_cmd_observe() {
  local id="$1" pr='' repo issue doc prdoc='null'
  queue_valid_job "$id" || queue_bad jobId
  shift
  while (( $# )); do
    (( $# >= 2 )) || queue_usage
    case "$1" in
      --pr) queue_valid_issue "$2" || queue_bad pr; pr="$2" ;;
      *) queue_usage ;;
    esac
    shift 2
  done
  queue_lock
  queue_require_job "$(queue_state)" "$id"
  queue_unlock
  repo="$(queue_jq -r '.repo' <<<"$QUEUE_JOB")" issue="$(queue_jq -r '.issue' <<<"$QUEUE_JOB")"
  doc="$(queue_gh_doc "repos/$repo/issues/$issue" \
    '{state: .state, stateReason: .state_reason, closedAt: .closed_at}')" || queue_die github_transient 6
  doc="$(queue_jq -c 'select((.state | type) == "string" and ((.state | ascii_upcase) == "OPEN" or (.state | ascii_upcase) == "CLOSED"))
    | {issueState: (.state | ascii_upcase), stateReason, closedAt}' <<<"$doc" 2>/dev/null)" || queue_die github_transient 6
  [[ -n "$doc" ]] || queue_die github_transient 6
  if [[ -n "$pr" ]]; then
    prdoc="$(queue_gh_doc "repos/$repo/pulls/$pr" \
      '{merged: .merged, mergedAt: .merged_at, mergeCommitSha: .merge_commit_sha, baseRef: .base.ref}')" || queue_die github_transient 6
    prdoc="$(queue_jq -c --argjson n "$pr" 'select((.merged | type) == "boolean" and (.baseRef | type) == "string")
      | {number: $n, merged, mergedAt, mergeCommitSha, baseRef}' <<<"$prdoc" 2>/dev/null)" || queue_die github_transient 6
    [[ -n "$prdoc" ]] || queue_die github_transient 6
  fi
  queue_jq -c --argjson d "$doc" --argjson pr "$prdoc" \
    '{schema: 1, jobId, repo, issue} + $d + {pr: $pr}' <<<"$QUEUE_JOB"
}

# Read-only: the verified events above --after-seq, projected with the values
# after each event. Records nothing and runs no recovery.
queue_cmd_events() {
  local after=0
  while (( $# )); do
    (( $# >= 2 )) || queue_usage
    case "$1" in
      --after-seq) [[ "$2" =~ ^(0|[1-9][0-9]{0,8})$ ]] || queue_bad after-seq; after="$2" ;;
      *) queue_usage ;;
    esac
    shift 2
  done
  queue_lock
  (( after <= QUEUE_HEAD_SEQ )) || queue_die conflict 5
  [[ -f "$QUEUE_LOG" ]] || return 0
  queue_jq -cn --argjson after "$after" "$QUEUE_FOLD_DEFS"'
    foreach inputs as $e (queue_start; queue_step($e);
      select($e.seq > $after) | .jobs[$e.jobId] as $job
      | {schema:1, seq:$e.seq, at:$e.at, type:$e.type, jobId:$e.jobId,
         repo:$job.repo, issue:$job.issue, mode:$job.mode, status:$job.status,
         authorized:($job.authorization != null and $job.authorization.mode == $job.mode),
         openJobs:([.jobs[] | select(.status != "done" and .status != "cancelled")] | length),
         hash:$e.hash})' "$QUEUE_LOG"
}

# Best-effort notification after the event is durable. The lock is released first:
# the service reads `events`, which takes the same lock. Never fails.
queue_notify() {
  local common root=''
  fence_lock_release
  [[ -f "$QUEUE_SCRIPT_DIR/notification-hook.sh" ]] || return 0
  if common="$(git rev-parse --git-common-dir 2>/dev/null)"; then
    root="$(cd "$common/.." 2>/dev/null && pwd -P)" || root=''
  fi
  [[ -n "$root" || -n "${CLAUDE_ISSUE_NOTIFICATIONS_DIR:-}" ]] || return 0
  # shellcheck source=notification-hook.sh
  . "$QUEUE_SCRIPT_DIR/notification-hook.sh" || return 0
  notify_hook "$root/.claude/worktrees/workflow" queue || return 0
}

queue_main() {
  local cmd="${1:-}" state
  command -v jq >/dev/null 2>&1 || queue_usage
  [[ -n "$cmd" ]] || queue_usage
  shift
  # shellcheck source=attempt-fence.sh
  . "$QUEUE_FENCE_SCRIPT"
  fence_lock_seconds_valid || queue_die invalid_configuration 4
  queue_hash_tool || queue_die invalid_configuration 4
  queue_now || queue_die invalid_configuration 4
  queue_paths || queue_usage
  mkdir -p "$QUEUE_DIR"
  trap fence_lock_release EXIT
  case "$cmd" in
    enqueue) queue_cmd_enqueue "$@" ;;
    authorize|hold|unhold|cancel|prioritize) (( $# >= 1 )) || queue_usage; queue_cmd_simple "$cmd" "$@" ;;
    refresh) (( $# >= 1 )) || queue_usage; queue_cmd_refresh "$@" ;;
    next) queue_cmd_next "$@" ;;
    ready) queue_cmd_ready "$@" ;;
    observe) (( $# >= 1 )) || queue_usage; queue_cmd_observe "$@" ;;
    claim) queue_cmd_claim "$@" ;;
    release) (( $# >= 1 )) || queue_usage; queue_cmd_release "$@" ;;
    show)
      (( $# == 1 )) || queue_usage
      queue_valid_job "$1" || queue_bad jobId
      queue_lock
      queue_require_job "$(queue_state)" "$1"
      queue_jq -c '.claim |= (if . == null then . else del(.token) end)' <<<"$QUEUE_JOB" ;;
    list)
      (( $# == 0 )) || queue_usage
      queue_lock
      queue_state | queue_jq -c '[.jobs[]] | sort_by(.priority, .enqueuedAt, .jobId) | .[]
        | {jobId, repo, issue, status, priority, mode, held, revision}' ;;
    log)
      (( $# == 0 )) || queue_usage
      queue_lock
      [[ ! -f "$QUEUE_LOG" ]] || queue_jq -c '{seq, at, type, jobId, prevHash, hash}' "$QUEUE_LOG" ;;
    events) queue_cmd_events "$@" ;;
    verify)
      (( $# == 0 )) || queue_usage
      queue_lock
      printf '{"valid":true,"events":%s,"head":"%s"}\n' "$QUEUE_EVENTS" "$QUEUE_HEAD_HASH" ;;
    recover)
      (( $# == 0 )) || queue_usage
      queue_lock
      queue_recover_locked
      printf '%s\n' "$QUEUE_RECOVER_SUMMARY" ;;
    *) queue_usage ;;
  esac
  case "$cmd" in
    enqueue|authorize|refresh|cancel|release) queue_notify ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  queue_main "$@"
fi
