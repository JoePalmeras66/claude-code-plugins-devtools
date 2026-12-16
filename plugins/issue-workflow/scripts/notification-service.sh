#!/usr/bin/env bash
# Notification service, contract issue-workflow-notification version 1
# (../notification-contract.md and .json): outbox, ingestion and CLI. Sourcing defines
# only notify_* functions and NOTIFY_* variables and runs nothing. Source formats live in
# notification-sources.sh (nsrc_*), delivery in notification-delivery.sh (ndel_*).
#
# Storage (CLAUDE_ISSUE_NOTIFICATIONS_DIR, else .claude/worktrees/workflow/notifications/
# of the main repository):
#   config.json       {schema,contract,version,repo,createdAt}, written by init; its
#                     presence switches the hook on. It never holds credentials.
#   events.jsonl      source of truth, hash-chained: {schema:1,seq,type,at,payload,
#                     prevHash,hash}; hash = SHA-256 of the `jq -cS 'del(.hash)'` line plus
#                     a newline, the first prevHash is "genesis"
#   events-head.json  {schema,seq,hash}, written after the log. A head exactly one event
#                     behind is an interrupted append and accepted; the next append heals it
#   state.json        fold cache of events.jsonl
#   .notifications.lock  the attempt-fence.sh lock; every append holds it. Source reads
#                     and adapter runs happen outside it.
#
# Commands (one JSON object on stdout; list, pull, log and dlq list print JSON lines):
#   init [--repo <owner/repo>] [--from-start]
#   on-event --source queue|ledger|summary [--issue <n>]   ingest, then one delivery pass
#   publish                            records one iw.decision-event from stdin; no delivery
#   reconcile                          ingests all sources; no delivery
#   deliver [--adapter <id>]           one delivery pass
#   pull --adapter <id> [--max <n>]    pending notifications of a pull adapter (default 20)
#   ack --adapter <id> --id <id>
#   dlq list [--adapter <id>] | dlq requeue --adapter <id> [--id <id>]
#   adapter set --adapter <id> --kind pull | adapter disable --adapter <id>
#   adapter set --adapter <id> --kind command --path <absolute script path>
#   list [--after-seq <n>] | status | log | verify
#   recover                            reconcile, then one delivery pass
# A new adapter starts with every recorded notification as pending.
#
# Failures print {"error":<code>}. Exits: 0 ok; 3 not found (also not_initialized);
# 4 invalid value; 5 conflict; 6 lock, write or source unavailable; 7 outbox corrupt or
# source diverged; 64 usage; 99 crash hook.
#
# Knobs: see the contract. Test only: CLAUDE_ISSUE_NOTIFICATIONS_NOW (epoch seconds) and
# CLAUDE_ISSUE_NOTIFICATIONS_CRASH_AFTER=ingested|delivery_started|adapter_succeeded.

NOTIFY_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NOTIFY_ACCESS_CONTRACT="$NOTIFY_SCRIPT_DIR/../herdr-access-contract.json"
NOTIFY_FIELDS='["contract","version","id","type","seq","repo","issue","jobId","runId","attempt","source","occurredAt","recordedAt","reason","mode","pr"]'
NOTIFY_TYPES='["DECISION_REQUIRED","APPROVAL_REQUIRED","WORKFLOW_BLOCKED","USAGE_LIMIT_REACHED","WORKFLOW_RESUMED","ISSUE_COMPLETED","QUEUE_EMPTY"]'

NOTIFY_INIT_STATE='{"schema":1,"format":"notification-state","seq":0,"hash":"genesis","repo":null,"notificationSeq":0,"cursors":{},"notifications":[],"decisions":{},"adapters":{},"deliveries":{}}'

# The pure fold. Deliveries without a record are pending; `attempt` never restarts,
# `tries` counts the attempts of the current series.
# shellcheck disable=SC2016
NOTIFY_FOLD='
def put($p; $record): .deliveries[$p.adapter][$p.id] = $record;
def apply($e): $e.payload as $p | .seq = $e.seq | .hash = $e.hash
  | if $e.type == "initialized" then .repo = $p.repo | .cursors = $p.cursors
    elif $e.type == "ingested" then
      (if $p.newCursor == null then . else .cursors["\($p.source)/\($p.stream)"] = $p.newCursor end)
      | .notifications += $p.notifications
      | .notificationSeq = ([.notificationSeq, $p.notifications[].seq] | max)
      | (if $p.decision == null then . else .decisions[$p.decision.eventId] = $p.decision end)
    elif $e.type == "adapter_set" then .adapters[$p.adapter] = {kind:$p.kind, path:$p.path, enabled:$p.enabled}
    elif $e.type == "delivery_started" then
      put($p; {state:"in_flight", attempt:$p.attempt, tries:$p.tries, leaseUntil:$p.leaseUntil})
    elif $e.type == "delivery_succeeded" then put($p; {state:"delivered", attempt:$p.attempt, at:$e.at})
    elif $e.type == "delivery_failed" then
      put($p; {state:"pending", attempt:$p.attempt, tries:$p.tries, dueAt:$p.dueAt, reason:$p.reason, exitCode:$p.exitCode})
    elif $e.type == "delivery_dead" then
      put($p; {state:"dead", attempt:$p.attempt, reason:$p.reason, exitCode:$p.exitCode, at:$e.at})
    elif $e.type == "delivery_requeued" then put($p; {state:"pending", attempt:$p.attempt, tries:0, dueAt:0})
    else error("unknown event type") end;
'

notify_jq() { jq "$@" | tr -d '\r'; }

notify_usage() {
  echo 'usage: notification-service.sh init [--repo <owner/repo>] [--from-start] | on-event --source queue|ledger|summary [--issue <n>] | publish | reconcile | deliver [--adapter <id>] | pull --adapter <id> [--max <n>] | ack --adapter <id> --id <id> | dlq list [--adapter <id>] | dlq requeue --adapter <id> [--id <id>] | adapter set --adapter <id> --kind pull|command [--path <absolute path>] | adapter disable --adapter <id> | list [--after-seq <n>] | status | log | verify | recover' >&2
  exit 64
}

notify_die() { printf '{"error":"%s"}\n' "$1"; exit "$2"; }
# Names the rejected field, never its value.
notify_bad() { printf '{"error":"invalid_value","field":"%s"}\n' "$1"; exit 4; }

notify_paths() {
  local common
  NOTIFY_WORKFLOW=''
  if common="$(git rev-parse --git-common-dir 2>/dev/null)"; then
    NOTIFY_WORKFLOW="$(cd "$common/.." && pwd -P)/.claude/worktrees/workflow" || return 64
  fi
  NOTIFY_DIR="${CLAUDE_ISSUE_NOTIFICATIONS_DIR:-}"
  if [[ -z "$NOTIFY_DIR" ]]; then
    [[ -n "$NOTIFY_WORKFLOW" ]] || return 64
    NOTIFY_DIR="$NOTIFY_WORKFLOW/notifications"
  fi
  [[ -n "$NOTIFY_WORKFLOW" ]] || NOTIFY_WORKFLOW="$(dirname "$NOTIFY_DIR")"
  NOTIFY_LOG="$NOTIFY_DIR/events.jsonl"
  NOTIFY_HEAD="$NOTIFY_DIR/events-head.json"
  NOTIFY_STATE="$NOTIFY_DIR/state.json"
  NOTIFY_CONFIG="$NOTIFY_DIR/config.json"
  FENCE_RECOVERY="$NOTIFY_DIR"
  FENCE_LOCK="$NOTIFY_DIR/.notifications.lock"
}

notify_clock() { NOTIFY_NOW="${CLAUDE_ISSUE_NOTIFICATIONS_NOW:-$(date -u +%s)}"; }

notify_config() {
  NOTIFY_RETRY="${CLAUDE_ISSUE_NOTIFICATIONS_RETRY_SECONDS:-30}"
  [[ "$NOTIFY_RETRY" =~ ^[1-9][0-9]{0,4}$ ]] || notify_bad CLAUDE_ISSUE_NOTIFICATIONS_RETRY_SECONDS
  NOTIFY_MAX_ATTEMPTS="${CLAUDE_ISSUE_NOTIFICATIONS_MAX_ATTEMPTS:-5}"
  [[ "$NOTIFY_MAX_ATTEMPTS" =~ ^[1-9][0-9]{0,2}$ ]] || notify_bad CLAUDE_ISSUE_NOTIFICATIONS_MAX_ATTEMPTS
  NOTIFY_TIMEOUT="${CLAUDE_ISSUE_NOTIFICATIONS_TIMEOUT_SECONDS:-10}"
  [[ "$NOTIFY_TIMEOUT" =~ ^[1-9][0-9]{0,3}$ ]] || notify_bad CLAUDE_ISSUE_NOTIFICATIONS_TIMEOUT_SECONDS
  notify_clock
  [[ "$NOTIFY_NOW" =~ ^[1-9][0-9]{0,11}$ ]] || notify_bad CLAUDE_ISSUE_NOTIFICATIONS_NOW
  if command -v sha256sum >/dev/null 2>&1; then NOTIFY_HASH=(sha256sum)
  elif command -v shasum >/dev/null 2>&1; then NOTIFY_HASH=(shasum -a 256)
  else notify_die hash_tool_missing 6; fi
  NOTIFY_SEEN=''
}

notify_crash() {
  [[ "${CLAUDE_ISSUE_NOTIFICATIONS_CRASH_AFTER:-}" != "$1" ]] || exit 99
}

# Same canonical form as queue_repo_id of issue-queue.sh, but not yet in lower case: the
# redaction patterns are case-sensitive. Sets NOTIFY_REPO.
notify_repo_id() {
  local value="${1%/}" name
  case "$value" in
    https://github.com/*|http://github.com/*) value="${value#*://github.com/}" ;;
    git@github.com:*) value="${value#git@github.com:}" ;;
    ssh://git@github.com/*) value="${value#ssh://git@github.com/}" ;;
  esac
  value="${value%.git}"
  [[ "$value" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}/([A-Za-z0-9._-]{1,100})$ ]] || return 1
  name="${BASH_REMATCH[1]}"
  [[ "$name" != . && "$name" != .. ]] || return 1
  NOTIFY_REPO="$value"
}

notify_valid_issue() { [[ "$1" =~ ^[1-9][0-9]{0,8}$ ]]; }
notify_valid_adapter() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; }
notify_valid_id() { [[ "$1" =~ ^n-[0-9a-f]{32}$ ]]; }

# --- Outbox ---------------------------------------------------------------------------

# Re-hashes the whole chain and checks the head. Sets NOTIFY_SEQ, NOTIFY_SEQ_HASH,
# NOTIFY_HEALED (0 when the head lags one event) or NOTIFY_REASON. Returns 0 or 7.
notify_verify() {
  local tmp i n prev before seq expected stored head
  local -a lines=() meta=() hashes=()
  NOTIFY_REASON='' NOTIFY_SEQ=0 NOTIFY_SEQ_HASH=genesis NOTIFY_HEALED=1
  if [[ ! -f "$NOTIFY_LOG" ]]; then
    [[ ! -f "$NOTIFY_HEAD" ]] || { NOTIFY_REASON=truncated; return 7; }
    return 0
  fi
  mapfile -t lines < <(notify_jq -cS 'if type == "object" then del(.hash) else error("not an object") end' "$NOTIFY_LOG" 2>/dev/null; echo "rc=$?")
  [[ "${lines[-1]}" == rc=0 ]] || { NOTIFY_REASON=invalid_json; return 7; }
  unset 'lines[-1]'
  n="${#lines[@]}"
  (( n > 0 )) || { NOTIFY_REASON=empty_log; return 7; }
  mapfile -t meta < <(notify_jq -r '"\(.seq)\t\(.prevHash)\t\(.hash)"' "$NOTIFY_LOG")
  [[ "$(grep -c '' "$NOTIFY_LOG")" == "$n" && "${#meta[@]}" == "$n" ]] || { NOTIFY_REASON=invalid_json; return 7; }
  tmp="$(mktemp -d)" || notify_die write_failed 6
  for ((i = 0; i < n; i++)); do
    printf '%s\n' "${lines[$i]}" >"$tmp/$i" || notify_die write_failed 6
  done
  mapfile -t hashes < <(cd "$tmp" && for ((i = 0; i < n; i++)); do printf '%s\n' "$i"; done | xargs "${NOTIFY_HASH[@]}" | cut -d' ' -f1)
  rm -rf "${tmp:?}"
  prev=genesis before=genesis
  for ((i = 0; i < n; i++)); do
    IFS=$'\t' read -r seq expected stored <<<"${meta[$i]}"
    [[ "$seq" == "$((i + 1))" ]] || { NOTIFY_REASON=seq_gap; return 7; }
    [[ "$expected" == "$prev" ]] || { NOTIFY_REASON=prev_hash; return 7; }
    [[ "$stored" == "${hashes[$i]:-}" ]] || { NOTIFY_REASON=hash_mismatch; return 7; }
    before="$prev" prev="$stored"
  done
  if [[ -f "$NOTIFY_HEAD" ]]; then
    head="$(notify_jq -r '"\(.seq) \(.hash)"' "$NOTIFY_HEAD" 2>/dev/null)" || { NOTIFY_REASON=head_mismatch; return 7; }
  else head='0 genesis'; fi
  if [[ "$head" == "$((n - 1)) $before" ]]; then NOTIFY_HEALED=0
  elif [[ "$head" != "$n $prev" ]]; then NOTIFY_REASON=head_mismatch; return 7; fi
  NOTIFY_SEQ="$n" NOTIFY_SEQ_HASH="$prev"
}

# Identifies the log this process verified last, so one call verifies the chain once
# unless another process appended in between.
notify_mark() {
  [[ -f "$NOTIFY_LOG" && -f "$NOTIFY_HEAD" ]] || return 0
  printf '%s %s\n' "$(wc -c <"$NOTIFY_LOG")" "$(<"$NOTIFY_HEAD")"
}

# Takes the lock and loads the verified state into NOTIFY_STATE_JSON.
notify_lock() {
  local cached
  [[ -d "$NOTIFY_DIR" ]] || notify_die not_initialized 3
  fence_lock_acquire || notify_die lock_timeout 6
  [[ -z "$NOTIFY_SEEN" || "$(notify_mark)" != "$NOTIFY_SEEN" ]] || return 0
  notify_verify || { printf '{"error":"outbox_corrupt","reason":"%s"}\n' "$NOTIFY_REASON"; exit 7; }
  NOTIFY_STATE_JSON=''
  if [[ -f "$NOTIFY_STATE" ]]; then
    cached="$(notify_jq -c 'select(.format == "notification-state")' "$NOTIFY_STATE" 2>/dev/null)" || cached=''
    [[ -z "$cached" || "$(notify_jq -r '"\(.seq) \(.hash)"' <<<"$cached")" != "$NOTIFY_SEQ $NOTIFY_SEQ_HASH" ]] \
      || NOTIFY_STATE_JSON="$cached"
  fi
  if [[ -z "$NOTIFY_STATE_JSON" ]]; then
    NOTIFY_STATE_JSON="$({ printf '%s\n' "$NOTIFY_INIT_STATE"; [[ ! -f "$NOTIFY_LOG" ]] || cat "$NOTIFY_LOG"; } \
      | notify_jq -cs "$NOTIFY_FOLD"' .[0] as $init | reduce .[1:][] as $e ($init; apply($e))' 2>/dev/null)" \
      || { printf '{"error":"outbox_corrupt","reason":"invalid_event"}\n'; exit 7; }
  fi
  NOTIFY_SEEN=''
  (( ! NOTIFY_HEALED )) || NOTIFY_SEEN="$(notify_mark)"
}

notify_unlock() { fence_lock_release; }

# The lock plus the check that init has run.
notify_open() {
  notify_lock
  (( NOTIFY_SEQ > 0 )) || notify_die not_initialized 3
}

notify_read_state() { notify_open; notify_unlock; }

# notify_query <filter> [jq args...]: reads the loaded state.
notify_query() {
  local filter="$1"
  shift
  notify_jq "$@" "$filter" <<<"$NOTIFY_STATE_JSON"
}

notify_write_file() {
  local tmp
  tmp="$(dirname "$1")/.$(basename "$1").$$"
  { printf '%s\n' "$2" >"$tmp" && mv -f "$tmp" "$1"; } || notify_die write_failed 6
}

# Appends one event <type> <payload json> under the lock: log, head, then state.
notify_append() {
  local canon hash line tmp seq=$((NOTIFY_SEQ + 1)) state
  canon="$(notify_jq -cS --argjson seq "$seq" --arg type "$1" --arg prev "$NOTIFY_SEQ_HASH" --argjson now "$NOTIFY_NOW" \
    '{schema:1, seq:$seq, type:$type, at:($now | todate), payload:., prevHash:$prev}' <<<"$2")" || notify_die write_failed 6
  hash="$(printf '%s\n' "$canon" | "${NOTIFY_HASH[@]}" | cut -d' ' -f1)" || notify_die write_failed 6
  line="$(notify_jq -cS --arg h "$hash" '. + {hash:$h}' <<<"$canon")" || notify_die write_failed 6
  # Folded before the write, so an event that cannot be folded is never recorded.
  state="$(printf '%s\n%s\n' "$NOTIFY_STATE_JSON" "$line" \
    | notify_jq -cs "$NOTIFY_FOLD"' .[1] as $e | .[0] | apply($e)')" || notify_die write_failed 6
  tmp="$NOTIFY_DIR/.events.jsonl.$$"
  { { [[ ! -f "$NOTIFY_LOG" ]] || cat "$NOTIFY_LOG"; } && printf '%s\n' "$line"; } >"$tmp" || notify_die write_failed 6
  mv -f "$tmp" "$NOTIFY_LOG" || notify_die write_failed 6
  NOTIFY_SEQ="$seq" NOTIFY_SEQ_HASH="$hash" NOTIFY_STATE_JSON="$state"
  notify_write_file "$NOTIFY_HEAD" "{\"schema\":1,\"seq\":$seq,\"hash\":\"$hash\"}"
  notify_write_file "$NOTIFY_STATE" "$state"
  NOTIFY_SEEN="$(notify_mark)"
}

# --- Ingestion ------------------------------------------------------------------------

# Reads one source outside the lock into NOTIFY_READ = {cursor,candidates}.
notify_source_read() {
  local source="$1" issue="$2" cursor="$3" rc=0
  case "$source" in
    queue) NOTIFY_READ="$(nsrc_queue "$cursor")" || rc=$? ;;
    ledger) NOTIFY_READ="$(nsrc_ledger "$issue" "$cursor")" || rc=$? ;;
    summary) NOTIFY_READ="$(nsrc_summary "$issue" "$cursor")" || rc=$? ;;
  esac
  return "$rc"
}

# True when the JSON value on stdin contains no redaction pattern.
notify_safe() {
  local patterns
  patterns="$(notify_jq -ce '.redaction_patterns | select(type == "array" and length > 0)' "$NOTIFY_ACCESS_CONTRACT" 2>/dev/null)" \
    || notify_die redaction_patterns_unavailable 6
  # shellcheck disable=SC2016
  jq -e --argjson patterns "$patterns" \
    '[.. | strings, (objects | keys[])] | all(.[]; . as $s | all($patterns[]; . as $p | $s | contains($p) | not))' \
    >/dev/null 2>&1
}

# notify_record <source> <stream> <old cursor> <new cursor> <candidates> [decision]
# Under the lock: turns the candidates into notifications, checks them and appends one
# ingested event. Sets NOTIFY_RECORDED. Returns 4 for an unsafe payload, nothing recorded.
notify_record() {
  local keys key ids='[]' sha payload
  keys="$(notify_jq -r '.[] | "\(.type)|\(.source.name)|\(.source.stream)|\(.source.ref)"' <<<"$5")" || return 4
  if [[ -n "$keys" ]]; then
    ids=''
    while IFS= read -r key; do
      sha="$(nsrc_sha256 "$key")" || notify_die hash_failed 6
      ids+="${ids:+,}\"n-${sha:0:32}\""
    done <<<"$keys"
    ids="[$ids]"
  fi
  # shellcheck disable=SC2016
  payload="$(printf '%s\n' "$NOTIFY_STATE_JSON" "$5" "$ids" "$3" "$4" "${6:-null}" \
    | notify_jq -cs --arg source "$1" --arg stream "$2" --argjson now "$NOTIFY_NOW" \
      --argjson fields "$NOTIFY_FIELDS" --argjson types "$NOTIFY_TYPES" "$NSRC_DEFS"'
    . as [$state, $candidates, $ids, $old, $new, $decision]
    | reduce range($candidates | length) as $i (
        {seen:([$state.notifications[] | {key:.id, value:true}] | from_entries), seq:$state.notificationSeq, out:[]};
        $ids[$i] as $id | if .seen[$id] then . else
          .seen[$id] = true | .seq += 1
          | .out += [{contract:"issue-workflow-notification", version:1, id:$id, seq:.seq,
              recordedAt:($now | todate)} + $candidates[$i]
              | .repo = (.repo // $state.repo)] end)
    | .out
    | need(all(.[]; . as $n | (keys == ($fields | sort)) and ($types | index($n.type)) != null
        and (.repo | nullor(repo)) and (.issue | nullor(positive)) and (.jobId | nullor(id))
        and (.runId | nullor(id))
        and (.attempt | nullor(attempt and keys == ["attemptId","ctx","generation"]))
        and (.source | keys == ["name","ref","seq","stream"] and (.name | word) and (.stream | id)
          and (.seq | nullor(count)) and (.ref | id))
        and (.occurredAt | nullor(iso)) and (.reason | nullor(word))
        and (.mode | nullor(. == "AUTO" or . == "APPROVE")) and (.pr | nullor(positive))))
    | {source:$source, stream:$stream, oldCursor:$old, newCursor:$new, notifications:.}
      + (if $decision == null then {} else {decision:$decision} end)
  ' 2>/dev/null)" || return 4
  notify_safe <<<"$payload" || return 4
  NOTIFY_RECORDED="$(notify_jq '.notifications | length' <<<"$payload")"
  notify_append ingested "$payload"
}

# notify_ingest <source> <issue|''>: reads outside the lock, then compares the cursor and
# appends under it. A lost race rereads once. Sets NOTIFY_RECORDED; returns 0, 3, 4, 5, 6, 7.
notify_ingest() {
  local source="$1" issue="$2" stream=queue key old current new candidates round rc
  [[ "$source" == queue ]] || stream="issue-$issue"
  key="$source/$stream"
  NOTIFY_RECORDED=0
  for round in 1 2; do
    notify_read_state
    old="$(notify_query '.cursors[$k] // null' -cS --arg k "$key")"
    rc=0
    if [[ "$old" == '{"baseline":true}' ]]; then notify_source_read "$source" "$issue" null || rc=$?
    else notify_source_read "$source" "$issue" "$old" || rc=$?; fi
    (( rc == 0 )) || return "$rc"
    new="$(notify_jq -cS .cursor <<<"$NOTIFY_READ")"
    candidates="$(notify_jq -c .candidates <<<"$NOTIFY_READ")"
    # A source that init could not read starts at its first readable head.
    [[ "$old" != '{"baseline":true}' ]] || candidates='[]'
    notify_open
    current="$(notify_query '.cursors[$k] // null' -cS --arg k "$key")"
    if [[ "$current" == "$new" ]]; then notify_unlock; return 0; fi
    if [[ "$current" == "$old" ]]; then
      notify_clock
      notify_record "$source" "$stream" "$old" "$new" "$candidates" || rc=$?
      notify_unlock
      (( rc == 0 )) || return "$rc"
      notify_crash ingested
      return 0
    fi
    notify_unlock
  done
  return 5
}

notify_ingest_error() {
  case "$1" in
    3) printf 'not_found' ;;
    4) printf 'unsafe_payload' ;;
    5) printf 'conflict' ;;
    7) printf 'source_diverged' ;;
    *) printf 'source_unavailable' ;;
  esac
}

# Prints "<source> <issue>" for the queue and every issue-<n> directory.
notify_streams() {
  local dir issue
  echo 'queue '
  for dir in "$NOTIFY_WORKFLOW"/issue-*/; do
    [[ -d "$dir" ]] || continue
    dir="${dir%/}" issue="${dir##*/issue-}"
    notify_valid_issue "$issue" || continue
    printf 'ledger %s\nsummary %s\n' "$issue" "$issue"
  done
}

# Ingests every source. One failing source does not stop the others. Sets
# NOTIFY_RECONCILE (JSON) and NOTIFY_RECONCILE_RC (the first failure, 7 before others).
notify_reconcile() {
  local source issue rc total=0 errors=''
  local -a streams
  NOTIFY_RECONCILE_RC=0
  mapfile -t streams < <(notify_streams)
  for source in "${streams[@]}"; do
    issue="${source#* }" source="${source%% *}" rc=0
    notify_ingest "$source" "$issue" || rc=$?
    total=$((total + NOTIFY_RECORDED))
    (( rc != 0 && rc != 3 )) || continue
    errors+="${errors:+,}{\"source\":\"$source\",\"issue\":${issue:-null},\"error\":\"$(notify_ingest_error "$rc")\"}"
    (( NOTIFY_RECONCILE_RC != 0 && rc != 7 )) || NOTIFY_RECONCILE_RC="$rc"
  done
  NOTIFY_RECONCILE="{\"recorded\":$total,\"errors\":[$errors]}"
}

# --- Commands -------------------------------------------------------------------------

notify_cmd_init() {
  local repo='' from_start=0 cursors='{}' source issue key rc cursor payload
  local -a streams
  while (( $# > 0 )); do
    case "$1" in
      --repo) (( $# >= 2 )) || notify_usage; repo="$2"; shift 2 ;;
      --from-start) from_start=1; shift ;;
      *) notify_usage ;;
    esac
  done
  [[ -n "$repo" ]] || repo="$(git remote get-url origin 2>/dev/null)" || notify_bad repo
  notify_repo_id "$repo" || notify_bad repo
  notify_safe <<<"\"$NOTIFY_REPO\"" || notify_die unsafe_payload 4
  NOTIFY_REPO="${NOTIFY_REPO,,}"
  mkdir -p "$NOTIFY_DIR" || notify_die write_failed 6
  notify_lock
  notify_unlock
  if (( NOTIFY_SEQ == 0 && ! from_start )); then
    mapfile -t streams < <(notify_streams)
    for source in "${streams[@]}"; do
      issue="${source#* }" source="${source%% *}" rc=0
      key="$source/${issue:+issue-}${issue:-queue}"
      notify_source_read "$source" "$issue" null || rc=$?
      case "$rc" in
        0) cursor="$(notify_jq -c .cursor <<<"$NOTIFY_READ")" ;;
        3) continue ;;
        *) [[ "$source" != queue ]] || notify_die "$(notify_ingest_error "$rc")" "$rc"
          cursor='{"baseline":true}' ;;
      esac
      cursors="$(printf '%s\n%s\n' "$cursors" "$cursor" | notify_jq -cs --arg k "$key" '.[0] + {($k):.[1]}')"
    done
  fi
  notify_lock
  if (( NOTIFY_SEQ == 0 )); then
    payload="$(notify_jq -c --arg repo "$NOTIFY_REPO" '{repo:$repo, cursors:.}' <<<"$cursors")"
    notify_safe <<<"$payload" || notify_die unsafe_payload 4
    notify_append initialized "$payload"
  elif [[ "$(notify_query .repo -r)" != "$NOTIFY_REPO" ]]; then
    notify_die repo_mismatch 5
  fi
  # Written last: the hook stays off until the outbox exists.
  [[ -f "$NOTIFY_CONFIG" ]] || notify_write_file "$NOTIFY_CONFIG" \
    "$(notify_jq -cn --arg repo "$NOTIFY_REPO" --argjson now "$NOTIFY_NOW" \
      '{schema:1, contract:"issue-workflow-notification", version:1, repo:$repo, createdAt:($now | todate)}')"
  notify_query '{initialized:true, repo, unreadable:[.cursors | to_entries[] | select(.value.baseline) | .key]}' -c
  notify_unlock
}

notify_cmd_on_event() {
  local source='' issue='' rc=0 recorded
  while (( $# > 0 )); do
    (( $# >= 2 )) || notify_usage
    case "$1" in
      --source) source="$2" ;;
      --issue) issue="$2" ;;
      *) notify_usage ;;
    esac
    shift 2
  done
  case "$source" in
    queue) issue='' ;;
    ledger|summary)
      [[ -n "$issue" ]] || notify_usage
      notify_valid_issue "$issue" || notify_bad issue ;;
    '') notify_usage ;;
    *) notify_bad source ;;
  esac
  notify_ingest "$source" "$issue" || rc=$?
  (( rc == 0 )) || notify_die "$(notify_ingest_error "$rc")" "$rc"
  recorded="$NOTIFY_RECORDED"
  ndel_pass ''
  printf '{"source":"%s","recorded":%s,"delivery":%s}\n' "$source" "$recorded" "$NDEL_SUMMARY"
}

notify_cmd_publish() {
  local result event digest known decision candidates
  result="$(nsrc_decision)" || notify_die invalid_decision_event 4
  event="$(notify_jq -cS .event <<<"$result")"
  digest="$(nsrc_sha256 "$event")" || notify_die hash_failed 6
  notify_open
  known="$(notify_query '.decisions[$e.eventId] // empty' -c --argjson e "$event")"
  if [[ -n "$known" ]]; then
    [[ "$(notify_jq -r .digest <<<"$known")" == "$digest" ]] || notify_die event_id_mismatch 5
    notify_unlock
    notify_jq -c '{eventId, recorded:0, superseded, idempotent:true}' <<<"$known"
    return 0
  fi
  # shellcheck disable=SC2016
  decision="$(notify_query '
    ([.decisions[] | select($e.decisionId != null and .decisionId == $e.decisionId and .repo == $e.repo
        and .issue == $e.issue and .status == "resolved" and [.at, .seq] > [$e.at, $e.seq])] | length > 0) as $late
    | $e | {eventId, repo, issue, at, seq, type, status, decisionId, digest:$digest,
        superseded:(.status == "open" and $late)}' -c --argjson e "$event" --arg digest "$digest")"
  candidates="$(printf '%s\n%s\n' "$result" "$decision" \
    | notify_jq -cs 'if .[1].superseded then [] else .[0].candidates end')"
  notify_record decision "$(notify_jq -r '"issue-\(.issue)"' <<<"$event")" null null "$candidates" "$decision" \
    || notify_die unsafe_payload 4
  notify_unlock
  notify_crash ingested
  notify_jq -c --argjson n "$NOTIFY_RECORDED" '{eventId, recorded:$n, superseded, idempotent:false}' <<<"$decision"
}

notify_cmd_reconcile() {
  (( $# == 0 )) || notify_usage
  notify_reconcile
  printf '%s\n' "$NOTIFY_RECONCILE"
  return "$NOTIFY_RECONCILE_RC"
}

notify_cmd_recover() {
  (( $# == 0 )) || notify_usage
  notify_reconcile
  ndel_pass ''
  printf '{"reconcile":%s,"delivery":%s}\n' "$NOTIFY_RECONCILE" "$NDEL_SUMMARY"
  return "$NOTIFY_RECONCILE_RC"
}

notify_cmd_list() {
  local after=0
  if (( $# > 0 )); then
    [[ $# == 2 && "$1" == --after-seq ]] || notify_usage
    [[ "$2" =~ ^(0|[1-9][0-9]{0,14})$ ]] || notify_bad after-seq
    after="$2"
  fi
  notify_read_state
  notify_query '.notifications[] | select(.seq > $after)' -c --argjson after "$after"
}

# Read-only: probes every source with its stored cursor and records nothing.
notify_cmd_status() {
  local source issue rc word cursor sources=''
  local -a streams
  (( $# == 0 )) || notify_usage
  notify_read_state
  mapfile -t streams < <(notify_streams)
  for source in "${streams[@]}"; do
    issue="${source#* }" source="${source%% *}" rc=0
    cursor="$(notify_query '.cursors[$k] // null | if .baseline? then null else . end' -c \
      --arg k "$source/${issue:+issue-}${issue:-queue}")"
    notify_source_read "$source" "$issue" "$cursor" || rc=$?
    case "$rc" in 0|3) word=ok ;; 7) word=diverged ;; *) word=unavailable ;; esac
    sources+="{\"source\":\"$source\",\"issue\":${issue:-null},\"status\":\"$word\"}"$'\n'
  done
  # shellcheck disable=SC2016
  { printf '%s\n' "$NOTIFY_STATE_JSON" "$(ndel_overview)"; printf '%s' "$sources"; } | notify_jq -cs '
    def worst: if any(.[]; . == "diverged") then "diverged" elif any(.[]; . == "unavailable") then "unavailable" else "ok" end;
    .[0] as $state | .[1] as $delivery | .[2:] as $all
    | {repo:$state.repo, seq:$state.seq, notifications:($state.notifications | length),
       sources:(reduce ("queue", "ledger", "summary") as $s ({};
         [$all[] | select(.source == $s)] as $mine
         | .[$s] = {status:($mine | map(.status) | worst),
             failing:[$mine[] | select(.status != "ok" and .issue != null) | {issue, status}]}))}
      + $delivery'
}

notify_cmd_verify() {
  (( $# == 0 )) || notify_usage
  [[ -d "$NOTIFY_DIR" ]] || notify_die not_initialized 3
  fence_lock_acquire || notify_die lock_timeout 6
  if ! notify_verify; then
    printf '{"ok":false,"error":"outbox_corrupt","reason":"%s"}\n' "$NOTIFY_REASON"
    exit 7
  fi
  printf '{"ok":true,"seq":%s,"hash":"%s"}\n' "$NOTIFY_SEQ" "$NOTIFY_SEQ_HASH"
}

notify_main() {
  local cmd="${1:-}"
  command -v jq >/dev/null 2>&1 || notify_usage
  [[ -n "$cmd" ]] || notify_usage
  shift
  # shellcheck source=attempt-fence.sh
  . "$NOTIFY_SCRIPT_DIR/attempt-fence.sh"
  # shellcheck source=notification-sources.sh
  . "$NOTIFY_SCRIPT_DIR/notification-sources.sh"
  # shellcheck source=notification-delivery.sh
  . "$NOTIFY_SCRIPT_DIR/notification-delivery.sh"
  fence_lock_seconds_valid || notify_bad CLAUDE_ISSUE_FENCE_LOCK_SECONDS
  notify_config
  notify_paths || notify_usage
  trap fence_lock_release EXIT
  case "$cmd" in
    init) notify_cmd_init "$@" ;;
    on-event) notify_cmd_on_event "$@" ;;
    publish) (( $# == 0 )) || notify_usage; notify_cmd_publish ;;
    reconcile) notify_cmd_reconcile "$@" ;;
    deliver) ndel_cmd_deliver "$@" ;;
    pull) ndel_cmd_pull "$@" ;;
    ack) ndel_cmd_ack "$@" ;;
    dlq) ndel_cmd_dlq "$@" ;;
    adapter) ndel_cmd_adapter "$@" ;;
    list) notify_cmd_list "$@" ;;
    status) notify_cmd_status "$@" ;;
    log)
      (( $# == 0 )) || notify_usage
      notify_open
      notify_jq -c . "$NOTIFY_LOG" ;;
    verify) notify_cmd_verify "$@" ;;
    recover) notify_cmd_recover "$@" ;;
    *) notify_usage ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  notify_main "$@"
fi
