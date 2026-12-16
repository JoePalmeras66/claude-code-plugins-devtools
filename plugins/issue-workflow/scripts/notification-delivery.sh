#!/usr/bin/env bash
# Notification delivery, contract issue-workflow-notification version 1
# (../notification-contract.md, section Delivery): adapters, retry and dead letters.
# Library of notification-service.sh: sourcing defines ndel_* functions and NDEL_*
# variables and runs nothing; it records only through the notify_* outbox functions.
#
# State per (notification, adapter), folded from the outbox; no record means pending:
#   pending -> in_flight -> delivered | pending (retry) | dead;  dead -> pending (requeue)
#   pending -> delivered (pull: ack)
# Delivery is at least once with the stable notification id as idempotency key.
#
# Adapters: pull (the consumer reads and acknowledges) and command, run as
# `bash <absolute path>` with one notification as JSON on stdin and its output discarded.
# Exit 0 is delivered, 65 is permanent, anything else or a timeout is retryable. The
# adapter takes its credentials from its own environment or files, never from the outbox.

NDEL_MAX_ITEMS=20
NDEL_BUDGET_SECONDS=30
NDEL_RETRY_CAP=3600
NDEL_LEASE_MARGIN=30

# deliveries: one row per (notification, enabled adapter) in seq order.
# due: epoch seconds at which a row may be started; null for delivered and dead rows.
# shellcheck disable=SC2016
NDEL_DEFS='
def deliveries: . as $s
  | [$s.notifications[] as $n | $s.adapters | to_entries[] | select(.value.enabled)
     | {n:$n, adapter:.key, kind:.value.kind, path:.value.path,
        d:($s.deliveries[.key][$n.id] // {state:"pending", attempt:0, tries:0, dueAt:0})}];
def due: if .d.state == "pending" then .d.dueAt elif .d.state == "in_flight" then .d.leaseUntil else null end;
'

# Sets NDEL_RUNNER, the command prefix that bounds the adapter time.
ndel_runner() {
  if command -v timeout >/dev/null 2>&1; then NDEL_RUNNER=(timeout -k 2 "$NOTIFY_TIMEOUT")
  elif command -v gtimeout >/dev/null 2>&1; then NDEL_RUNNER=(gtimeout -k 2 "$NOTIFY_TIMEOUT")
  elif command -v perl >/dev/null 2>&1; then NDEL_RUNNER=(perl -e 'alarm shift; exec @ARGV' "$NOTIFY_TIMEOUT")
  else notify_die timeout_tool_missing 6; fi
}

# ndel_claim <adapter|''> <skipped adapters json>: records delivery_started for the next
# due row and sets NDEL_ITEM, or empties it when nothing is due. A row whose lease expired
# on its last attempt becomes dead instead (NDEL_ITEM.dead).
ndel_claim() {
  local type=delivery_started
  notify_open
  notify_clock
  # shellcheck disable=SC2016
  NDEL_ITEM="$(notify_query "$NDEL_DEFS"'
    [deliveries[] | select(.kind == "command" and ($only == "" or .adapter == $only))
     | select(.adapter as $a | $skip | index($a) | not) | select(due != null and due <= $now)][0]
    | select(. != null)
    | .dead = (.d.state == "in_flight" and .d.tries >= $max)
    | .record = ({adapter, id:.n.id} + if .dead
        then {attempt:.d.attempt, reason:"lease_expired", exitCode:null}
        else {attempt:(.d.attempt + 1), tries:(.d.tries + 1), leaseUntil:($now + $lease)} end)' \
    -c --arg only "$1" --argjson skip "$2" --argjson now "$NOTIFY_NOW" --argjson max "$NOTIFY_MAX_ATTEMPTS" \
    --argjson lease "$((NOTIFY_TIMEOUT + NDEL_LEASE_MARGIN))")"
  if [[ -n "$NDEL_ITEM" ]]; then
    [[ "$(notify_jq -r .dead <<<"$NDEL_ITEM")" != true ]] || type=delivery_dead
    notify_append "$type" "$(notify_jq -c .record <<<"$NDEL_ITEM")"
  fi
  notify_unlock
}

# ndel_result <exit code>: records the result of NDEL_ITEM. Sets NDEL_OUTCOME to delivered,
# failed, dead, or discarded when the row is no longer in flight with the same attempt.
ndel_result() {
  local rc="$1" record current
  record="$(notify_jq -c .record <<<"$NDEL_ITEM")"
  notify_open
  notify_clock
  # shellcheck disable=SC2016
  current="$(notify_query '.deliveries[$r.adapter][$r.id] | .state == "in_flight" and .attempt == $r.attempt' \
    -r --argjson r "$record")"
  if [[ "$current" != true ]]; then
    NDEL_OUTCOME=discarded
  elif (( rc == 0 )); then
    NDEL_OUTCOME=delivered
    notify_append delivery_succeeded "$(notify_jq -c '{adapter, id, attempt, exitCode:0}' <<<"$record")"
  else
    # shellcheck disable=SC2016
    record="$(notify_jq -c --argjson rc "$rc" --argjson now "$NOTIFY_NOW" --argjson max "$NOTIFY_MAX_ATTEMPTS" \
      --argjson base "$NOTIFY_RETRY" --argjson cap "$NDEL_RETRY_CAP" '
      {adapter, id, attempt, tries, exitCode:$rc}
      | if $rc == 65 then .reason = "permanent"
        elif .tries >= $max then .reason = "attempts_exhausted"
        else .reason = "retryable"
          | .dueAt = $now + (reduce range(.tries - 1) as $i ([$base, $cap] | min; [. * 2, $cap] | min)) end' <<<"$record")"
    if [[ "$(notify_jq -r .reason <<<"$record")" == retryable ]]; then
      NDEL_OUTCOME=failed
      notify_append delivery_failed "$record"
    else
      NDEL_OUTCOME=dead
      notify_append delivery_dead "$record"
    fi
  fi
  notify_unlock
}

# ndel_pass <adapter|''>: one bounded pass. Sets NDEL_SUMMARY. A failing adapter is not
# tried again in this pass and does not fail the command.
ndel_pass() {
  local skip='[]' started="$SECONDS" item rc delivered=0 failed=0 dead=0 discarded=0 adapter path
  ndel_runner
  for ((item = 0; item < NDEL_MAX_ITEMS && SECONDS - started < NDEL_BUDGET_SECONDS; item++)); do
    ndel_claim "$1" "$skip"
    [[ -n "$NDEL_ITEM" ]] || break
    if [[ "$(notify_jq -r .dead <<<"$NDEL_ITEM")" == true ]]; then dead=$((dead + 1)); continue; fi
    notify_crash delivery_started
    adapter="$(notify_jq -r .adapter <<<"$NDEL_ITEM")"
    path="$(notify_jq -r .path <<<"$NDEL_ITEM")"
    rc=0
    env -u CLAUDE_ISSUE_ATTEMPT_FENCE "${NDEL_RUNNER[@]}" bash "$path" \
      <<<"$(notify_jq -c .n <<<"$NDEL_ITEM")" >/dev/null 2>&1 || rc=$?
    (( rc != 0 )) || notify_crash adapter_succeeded
    ndel_result "$rc"
    case "$NDEL_OUTCOME" in
      delivered) delivered=$((delivered + 1)) ;;
      discarded) discarded=$((discarded + 1)) ;;
      dead) dead=$((dead + 1)) ;;
      failed) failed=$((failed + 1)) ;;
    esac
    (( rc == 0 )) || skip="$(notify_jq -c --arg a "$adapter" '. + [$a]' <<<"$skip")"
  done
  NDEL_SUMMARY="{\"delivered\":$delivered,\"failed\":$failed,\"dead\":$dead,\"discarded\":$discarded}"
}

# The delivery part of `status`. nextDueAt covers command adapters only: a pull adapter
# waits for its consumer, not for time.
ndel_overview() {
  # shellcheck disable=SC2016
  notify_query "$NDEL_DEFS"'
    . as $s | deliveries as $rows
    | def n($a; $state): [$rows[] | select(($a == null or .adapter == $a) and .d.state == $state)] | length;
      {pending:n(null; "pending"), inFlight:n(null; "in_flight"), dead:n(null; "dead"),
       nextDueAt:([$rows[] | select(.kind == "command") | due | select(. != null)] | min
         | if . == null then null else ([., $now] | max | todate) end),
       adapters:[$s.adapters | to_entries[] | .key as $a | {adapter:$a, kind:.value.kind, enabled:.value.enabled,
         pending:n($a; "pending"), inFlight:n($a; "in_flight"), delivered:n($a; "delivered"), dead:n($a; "dead")}]}' \
    -c --argjson now "$NOTIFY_NOW"
}

# --- Commands -------------------------------------------------------------------------

# ndel_args <allowed options> <args...>: sets NDEL_ADAPTER, NDEL_ID, NDEL_MAX, NDEL_KIND
# and NDEL_PATH.
ndel_args() {
  local allowed=" $1 "
  shift
  NDEL_ADAPTER='' NDEL_ID='' NDEL_MAX=20 NDEL_KIND='' NDEL_PATH=''
  while (( $# > 0 )); do
    [[ $# -ge 2 && "$1" != *' '* && "$allowed" == *" $1 "* ]] || notify_usage
    case "$1" in
      --adapter) notify_valid_adapter "$2" || notify_bad adapter; NDEL_ADAPTER="$2" ;;
      --id) notify_valid_id "$2" || notify_bad id; NDEL_ID="$2" ;;
      --max) [[ "$2" =~ ^[1-9][0-9]{0,3}$ ]] || notify_bad max; NDEL_MAX="$2" ;;
      --kind) [[ "$2" == pull || "$2" == command ]] || notify_bad kind; NDEL_KIND="$2" ;;
      --path) NDEL_PATH="$2" ;;
    esac
    shift 2
  done
}

# ndel_require_adapter [kind]: under the lock, NDEL_ADAPTER must exist; with <kind> it
# must also have that kind and be enabled.
ndel_require_adapter() {
  local found
  # shellcheck disable=SC2016
  found="$(notify_query '.adapters[$a] // empty | "\(.kind) \(.enabled)"' -r --arg a "$NDEL_ADAPTER")"
  [[ -n "$found" ]] || notify_die adapter_not_found 3
  [[ -n "${1:-}" ]] || return 0
  [[ "${found% *}" == "$1" ]] || notify_die adapter_kind_mismatch 5
  [[ "${found#* }" == true ]] || notify_die adapter_disabled 5
}

ndel_cmd_deliver() {
  ndel_args '--adapter' "$@"
  notify_open
  [[ -z "$NDEL_ADAPTER" ]] || ndel_require_adapter command
  notify_unlock
  ndel_pass "$NDEL_ADAPTER"
  printf '%s\n' "$NDEL_SUMMARY"
}

ndel_cmd_pull() {
  ndel_args '--adapter --max' "$@"
  [[ -n "$NDEL_ADAPTER" ]] || notify_usage
  notify_open
  ndel_require_adapter pull
  notify_unlock
  # shellcheck disable=SC2016
  notify_query "$NDEL_DEFS"'[deliveries[] | select(.adapter == $a and .d.state == "pending") | .n][:$max][]' \
    -c --arg a "$NDEL_ADAPTER" --argjson max "$NDEL_MAX"
}

# Confirms receipt only; it never approves or authorizes anything.
ndel_cmd_ack() {
  local state idempotent=true
  ndel_args '--adapter --id' "$@"
  [[ -n "$NDEL_ADAPTER" && -n "$NDEL_ID" ]] || notify_usage
  notify_open
  ndel_require_adapter pull
  # shellcheck disable=SC2016
  state="$(notify_query 'if any(.notifications[]; .id == $id) then (.deliveries[$a][$id].state // "pending") else empty end' \
    -r --arg a "$NDEL_ADAPTER" --arg id "$NDEL_ID")"
  [[ -n "$state" ]] || notify_die notification_not_found 3
  if [[ "$state" != delivered ]]; then
    idempotent=false
    notify_append delivery_succeeded "{\"adapter\":\"$NDEL_ADAPTER\",\"id\":\"$NDEL_ID\",\"attempt\":0,\"exitCode\":null}"
  fi
  notify_unlock
  printf '{"adapter":"%s","id":"%s","state":"delivered","idempotent":%s}\n' "$NDEL_ADAPTER" "$NDEL_ID" "$idempotent"
}

ndel_cmd_dlq() {
  local action="${1:-}"
  [[ "$action" == list || "$action" == requeue ]] || notify_usage
  shift
  "ndel_dlq_$action" "$@"
}

ndel_dlq_list() {
  ndel_args '--adapter' "$@"
  notify_open
  [[ -z "$NDEL_ADAPTER" ]] || ndel_require_adapter
  notify_unlock
  # shellcheck disable=SC2016
  notify_query '. as $s | .notifications[] as $n | $s.deliveries | to_entries[]
    | select(($a == "" or .key == $a) and .value[$n.id].state == "dead")
    | .value[$n.id] as $d | {adapter:.key, id:$n.id, seq:$n.seq, type:$n.type, attempt:$d.attempt,
        reason:$d.reason, exitCode:$d.exitCode, deadAt:$d.at}' -c --arg a "$NDEL_ADAPTER"
}

ndel_dlq_requeue() {
  local rows id attempt count=0
  ndel_args '--adapter --id' "$@"
  [[ -n "$NDEL_ADAPTER" ]] || notify_usage
  notify_open
  ndel_require_adapter
  # shellcheck disable=SC2016
  if [[ -n "$NDEL_ID" && "$(notify_query 'any(.notifications[]; .id == $id)' -r --arg id "$NDEL_ID")" != true ]]; then
    notify_die notification_not_found 3
  fi
  # shellcheck disable=SC2016
  rows="$(notify_query '(.deliveries[$a] // {}) | to_entries[]
    | select(.value.state == "dead" and ($id == "" or .key == $id))
    | "\(.key) \(.value.attempt)"' -r --arg a "$NDEL_ADAPTER" --arg id "$NDEL_ID")"
  [[ -n "$rows" || -z "$NDEL_ID" ]] || notify_die not_dead 5
  while read -r id attempt; do
    [[ -n "$id" ]] || continue
    notify_append delivery_requeued "{\"adapter\":\"$NDEL_ADAPTER\",\"id\":\"$id\",\"attempt\":$attempt}"
    count=$((count + 1))
  done <<<"$rows"
  notify_unlock
  printf '{"adapter":"%s","requeued":%s}\n' "$NDEL_ADAPTER" "$count"
}

ndel_cmd_adapter() {
  local action="${1:-}" old wanted
  [[ "$action" == set || "$action" == disable ]] || notify_usage
  shift
  if [[ "$action" == set ]]; then
    ndel_args '--adapter --kind --path' "$@"
    [[ -n "$NDEL_ADAPTER" && -n "$NDEL_KIND" ]] || notify_usage
    if [[ "$NDEL_KIND" == command ]]; then
      [[ -n "$NDEL_PATH" ]] || notify_usage
      [[ "$NDEL_PATH" =~ ^(/|[A-Za-z]:/) && "$NDEL_PATH" != *[[:cntrl:]]* && -f "$NDEL_PATH" ]] || notify_bad path
    else
      [[ -z "$NDEL_PATH" ]] || notify_usage
    fi
  else
    ndel_args '--adapter' "$@"
    [[ -n "$NDEL_ADAPTER" ]] || notify_usage
  fi
  notify_open
  # shellcheck disable=SC2016
  old="$(notify_query '.adapters[$a] // null' -c --arg a "$NDEL_ADAPTER")"
  if [[ "$action" == disable ]]; then
    ndel_require_adapter
    wanted="$(notify_jq -c '.enabled = false' <<<"$old")"
  else
    [[ "$old" == null || "$(notify_jq -r .kind <<<"$old")" == "$NDEL_KIND" ]] || notify_die adapter_kind_mismatch 5
    # The path goes through stdin: Git Bash would rewrite it as an argument of jq.
    # shellcheck disable=SC2016
    wanted="$(printf '%s' "$NDEL_PATH" | notify_jq -Rsc --arg kind "$NDEL_KIND" \
      '{kind:$kind, path:(if . == "" then null else . end), enabled:true}')"
  fi
  # shellcheck disable=SC2016
  [[ "$old" == "$wanted" ]] \
    || notify_append adapter_set "$(notify_jq -c --arg a "$NDEL_ADAPTER" '{adapter:$a} + .' <<<"$wanted")"
  notify_unlock
  # shellcheck disable=SC2016
  notify_jq -c --arg a "$NDEL_ADAPTER" '{adapter:$a, kind, enabled}' <<<"$wanted"
}
