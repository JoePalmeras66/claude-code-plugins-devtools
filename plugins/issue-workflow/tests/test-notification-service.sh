#!/usr/bin/env bash
# Notification service (scripts/notification-service.sh with notification-delivery.sh):
# outbox, deduplication, delivery, dead letters and recovery against source port stubs,
# with a fake clock. No network, no real queue, ledger or summary. Every case runs in its
# own subshell and repository and prints "pass: <label>" or "fail: <label>"; any failure
# makes the file exit non-zero. Assertions call die explicitly; a case never relies on
# errexit.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
tmp="$(fixture_tmpdir notification-service)"
trap 'rm -rf "${tmp:?}"' EXIT
service="$plugin_root/scripts/notification-service.sh"
delivery="$plugin_root/scripts/notification-delivery.sh"
contract="$plugin_root/notification-contract.json"

# Port stubs: queue prints queue.jsonl, ledger and summary print <name>-<issue>.json or
# exit 3. <name>.rc overrides the exit code. The file "race" makes one queue read run a
# complete concurrent on-event before it returns its older snapshot.
cat >"$tmp/queue.sh" <<'EOF'
[[ ! -f "$STUB/queue.rc" ]] || exit "$(<"$STUB/queue.rc")"
snapshot="$(cat "$STUB/queue.jsonl")"
if [[ -f "$STUB/race" ]]; then
  mv "$STUB/race" "$STUB/queue.next"
  cat "$STUB/queue.next" >>"$STUB/queue.jsonl"
  bash "$SERVICE" on-event --source queue >/dev/null || exit 1
fi
printf '%s\n' "$snapshot"
EOF
for name in ledger summary; do
  cat >"$tmp/$name.sh" <<EOF
[[ ! -f "\$STUB/$name.rc" ]] || exit "\$(<"\$STUB/$name.rc")"
[[ -f "\$STUB/$name-\$2.json" ]] || exit 3
cat "\$STUB/$name-\$2.json"
EOF
done
# Adapter: appends its stdin to received.jsonl, its argv count to argv, and exits with
# the content of adapter.rc.
cat >"$tmp/adapter.sh" <<'EOF'
echo "$#" >>"$STUB/argv"
cat >>"$STUB/received.jsonl"
echo 'adapter output must vanish'
[[ ! -f "$STUB/adapter.slow" ]] || sleep 5
exit "$(cat "$STUB/adapter.rc" 2>/dev/null || echo 0)"
EOF
export CLAUDE_ISSUE_NOTIFICATIONS_QUEUE="$tmp/queue.sh"
export CLAUDE_ISSUE_NOTIFICATIONS_LEDGER="$tmp/ledger.sh"
export CLAUDE_ISSUE_NOTIFICATIONS_SUMMARY="$tmp/summary.sh"
export SERVICE="$service"

failures=0
die() { printf '  %s\n' "$*" >&2; exit 1; }
run_case() {
  local label="$1" repo="$tmp/$1"
  mkdir -p "$repo/stub"
  git init -q "$repo"
  : >"$repo/stub/queue.jsonl"
  if ( cd "$repo" && export STUB="$repo/stub" && at 1000000 && dir="$repo/.claude/worktrees/workflow/notifications" && "case_$label" ); then
    printf 'pass: %s\n' "$label"
  else
    printf 'fail: %s\n' "$label"
    failures=$((failures + 1))
  fi
}
at() { export CLAUDE_ISSUE_NOTIFICATIONS_NOW="$1"; }
# call <expected rc> <args...>: runs the service, sets out.
call() {
  local want="$1" rc=0
  shift
  out="$(bash "$service" "$@" 2>"$STUB/err")" || rc=$?
  [[ "$rc" == "$want" ]] || die "$*: exit $rc, expected $want: $out $(<"$STUB/err")"
}
# check <filter> [jq args...]: the filter must hold for the slurped out.
check() {
  local filter="$1"
  shift
  jq -es "$@" "$filter" <<<"$out" >/dev/null || die "not satisfied: $filter: $out"
}
# queue_job <job> <status> <authorized> <openJobs>: appends one queue event.
queue_job() {
  local seq
  seq=$(($(wc -l <"$STUB/queue.jsonl") + 1))
  jq -cn --argjson seq "$seq" --arg job "$1" --arg status "$2" --argjson authorized "$3" --argjson open "$4" \
    '{schema:1, seq:$seq, at:"2026-12-15T10:00:00Z", jobId:$job, repo:"o/r", issue:7, mode:"AUTO",
      status:$status, authorized:$authorized, openJobs:$open, hash:"q\($seq)"}' | tr -d '\r'
}
waiting_job() { queue_job "$1" queued false 1 >"$STUB/line"; cat "$STUB/line" >>"$STUB/queue.jsonl"; }
# decision <eventId> <decisionId> <status> <second> [jq update]
decision() {
  jq -cn --arg e "$1" --arg d "$2" --arg s "$3" --argjson n "$4" \
    '{schema:"iw.decision-event", version:1, eventId:$e, repo:"o/r", issue:7, sessionId:"s1", runId:"r1",
      attempt:null, seq:$n, at:"2026-12-15T10:00:0\($n)Z", type:"decision", status:$s, decisionId:$d}
     | '"${5:-.}" >"$STUB/decision"
}
publish() { call "$1" publish <"$STUB/decision"; }
init() { call 0 init --repo o/r; }
command_adapter() { call 0 adapter set --adapter hook --kind command --path "$tmp/adapter.sh"; }
received() { if [[ -f "$STUB/received.jsonl" ]]; then wc -l <"$STUB/received.jsonl" | tr -d ' '; else echo 0; fi; }
log_seq() { call 0 verify; jq .seq <<<"$out" | tr -d '\r'; }

case_offline_consumer() {
  local id
  call 3 status
  init
  call 0 adapter set --adapter phone --kind pull
  waiting_job j1
  call 0 on-event --source queue
  check '.[0].recorded == 1'
  waiting_job j2
  call 0 on-event --source queue
  # The consumer was offline far beyond every retry limit: both are still there, in order.
  at 9000000
  call 0 deliver
  call 0 pull --adapter phone
  check 'map(.jobId) == ["j1","j2"] and map(.seq) == [1,2]'
  id="$(jq -r .id <<<"$out" | head -n 1 | tr -d '\r')"
  call 0 pull --adapter phone --max 1
  check 'length == 1'
  call 0 status
  check '.[0] | .pending == 2 and .dead == 0 and .nextDueAt == null'
  call 0 ack --adapter phone --id "$id"
  check '.[0].idempotent == false'
  call 0 ack --adapter phone --id "$id"
  check '.[0].idempotent == true'
  call 0 pull --adapter phone
  check 'map(.jobId) == ["j2"]'
  call 0 dlq list
  [[ -z "$out" ]] || die "pull entered the DLQ: $out"
  call 3 ack --adapter phone --id n-00000000000000000000000000000000
  call 3 pull --adapter nobody
  call 5 deliver --adapter phone
  call 0 adapter disable --adapter phone
  call 5 pull --adapter phone
}

case_replay() {
  local before want
  # Old history is the baseline and stays silent.
  waiting_job old
  init
  call 0 on-event --source queue
  check '.[0].recorded == 0'
  waiting_job j1
  call 0 on-event --source queue
  check '.[0].recorded == 1'
  before="$(log_seq)"
  call 0 on-event --source queue
  call 0 reconcile
  check '.[0] == {recorded:0, errors:[]}'
  decision e1 d1 open 1
  publish 0
  check '.[0] | .recorded == 1 and (.idempotent | not)'
  publish 0
  check '.[0] | .recorded == 0 and .idempotent'
  [[ "$(log_seq)" == "$((before + 1))" ]] || die 'a replay appended an event'
  decision e1 d1 open 2
  publish 5
  call 0 list
  want="n-$(printf '%s' 'APPROVAL_REQUIRED|queue|queue|q2' | sha256sum | cut -c1-32)"
  check 'length == 2 and .[0].id == $want and ([.[].id] | unique | length) == 2
    and .[0].source == {name:"queue", stream:"queue", seq:2, ref:"q2"}' --arg want "$want"
  call 0 list --after-seq 1
  check 'map(.type) == ["DECISION_REQUIRED"]'
  # init is repeatable; another repo is a conflict.
  init
  call 5 init --repo o/other
  # A changed source history is refused and records nothing.
  before="$(log_seq)"
  sed -i 's/"hash":"q2"/"hash":"qx"/' "$STUB/queue.jsonl"
  call 7 on-event --source queue
  check '.[0].error == "source_diverged"'
  call 0 status
  check '.[0].sources.queue.status == "diverged"'
  echo 6 >"$STUB/queue.rc"
  call 6 on-event --source queue
  call 0 status
  check '.[0].sources.queue.status == "unavailable"'
  [[ "$(log_seq)" == "$before" ]] || die 'a failed ingest appended an event'
}

case_out_of_order() {
  init
  decision e2 d1 resolved 5
  publish 0
  check '.[0].recorded == 0'
  decision e1 d1 open 1
  publish 0
  check '.[0] | .superseded and .recorded == 0'
  # A later open event, another decision and another issue are not superseded.
  decision e3 d1 open 6
  publish 0
  check '.[0] | .recorded == 1 and (.superseded | not)'
  decision e4 d2 open 1
  publish 0
  check '.[0].recorded == 1'
  decision e5 d1 open 1 '.issue = 8'
  publish 0
  check '.[0].recorded == 1'
  decision e6 d3 open 1 '.type = "problem"'
  publish 0
  check '.[0].recorded == 0'
  call 0 list
  check 'map(.source.ref) == ["e3","e4","e5"]'
  call 0 log
  check '[.[] | select(.payload.decision.superseded) | .payload.decision.eventId] == ["e1"]'
}

case_restart() {
  local first
  init
  command_adapter
  waiting_job j1
  CLAUDE_ISSUE_NOTIFICATIONS_CRASH_AFTER=ingested call 99 on-event --source queue
  [[ "$(received)" == 0 ]] || die 'delivered before the crash'
  call 0 recover
  check '.[0] | .reconcile.recorded == 0 and .delivery.delivered == 1'
  [[ "$(received)" == 1 ]] || die 'recover did not deliver exactly once'

  # Crash before the adapter ran: the lease blocks, then expires.
  waiting_job j2
  CLAUDE_ISSUE_NOTIFICATIONS_CRASH_AFTER=delivery_started call 99 on-event --source queue
  call 0 recover
  check '.[0].delivery.delivered == 0'
  call 0 status
  check '.[0] | .inFlight == 1 and .nextDueAt != null'
  at 1000100
  call 0 recover
  check '.[0].delivery.delivered == 1'
  [[ "$(received)" == 2 ]] || die 'expired lease was not delivered once'

  # Crash after the adapter succeeded: the same id again, never a new one.
  waiting_job j3
  CLAUDE_ISSUE_NOTIFICATIONS_CRASH_AFTER=adapter_succeeded call 99 on-event --source queue
  at 1000200
  call 0 recover
  out="$(<"$STUB/received.jsonl")"
  check 'length == 4 and .[2] == .[3] and ([.[].id] | unique | length) == 3'

  # A lost cache and an append interrupted before its head are recovered from the log.
  call 0 status
  first="$out"
  rm "$dir/state.json"
  jq -c 'select(.seq == $n) | {schema, seq, hash}' --argjson n "$(($(log_seq) - 1))" "$dir/events.jsonl" >"$STUB/head"
  cp "$STUB/head" "$dir/events-head.json"
  call 0 status
  [[ "$out" == "$first" ]] || die "state changed after recovery: $out"
  waiting_job j4
  call 0 on-event --source queue
  check '.[0].recorded == 1'
  call 0 verify

  # A crash on the last attempt ends in the DLQ, not in an endless series.
  waiting_job j5
  CLAUDE_ISSUE_NOTIFICATIONS_MAX_ATTEMPTS=1 CLAUDE_ISSUE_NOTIFICATIONS_CRASH_AFTER=delivery_started \
    call 99 on-event --source queue
  at 1000300
  CLAUDE_ISSUE_NOTIFICATIONS_MAX_ATTEMPTS=1 call 0 deliver
  check '.[0].dead == 1'
  call 0 dlq list
  check '.[0].reason == "lease_expired"'
}

case_delivery_failure() {
  local now=1000000 delay attempt=1
  init
  command_adapter
  waiting_job j1
  waiting_job j2
  echo 1 >"$STUB/adapter.rc"
  # The first failure stops the adapter for this pass; a failure is no command failure.
  call 0 on-event --source queue
  check '.[0] | .recorded == 2 and .delivery == {delivered:0, failed:1, dead:0, discarded:0}'
  [[ "$(received)" == 1 ]] || die 'the pass went on after a failure'
  call 0 status
  check '.[0].pending == 2'
  call 0 log
  check '.[-1].payload | .dueAt == 1000030 and .exitCode == 1'
  # The second notification is isolated, so only the retries of the first one count.
  echo 0 >"$STUB/adapter.rc"
  call 0 deliver
  check '.[0].delivered == 1'
  call 0 deliver
  check '.[0].delivered == 0'
  echo 1 >"$STUB/adapter.rc"
  for delay in 30 60 120; do
    at $((now + delay - 1))
    call 0 deliver
    check '.[0].failed == 0'
    now=$((now + delay)) attempt=$((attempt + 1))
    at "$now"
    call 0 deliver
    check '.[0].failed == 1'
    call 0 log
    check '.[-1].payload | .attempt == $a and .dueAt == $now + $d' \
      --argjson a "$attempt" --argjson now "$now" --argjson d $((delay * 2))
  done
  now=$((now + 240))
  at "$now"
  call 0 deliver
  check '.[0].dead == 1'
  call 0 dlq list
  check 'length == 1 and (.[0] | .attempt == 5 and .reason == "attempts_exhausted" and .exitCode == 1)'
  # The cap: one long base delay is limited to an hour.
  waiting_job j3
  CLAUDE_ISSUE_NOTIFICATIONS_RETRY_SECONDS=9999 call 0 on-event --source queue
  call 0 log
  check '.[-1].payload.dueAt == $now + 3600' --argjson now "$now"
  # A timeout is retryable.
  waiting_job j4
  touch "$STUB/adapter.slow"
  CLAUDE_ISSUE_NOTIFICATIONS_TIMEOUT_SECONDS=1 call 0 on-event --source queue
  check '.[0].delivery.failed == 1'
  rm "$STUB/adapter.slow"
  # The payload reaches stdin only, the output is not recorded.
  [[ "$(sort -u "$STUB/argv")" == 0 ]] || die 'the adapter got arguments'
  ! grep -q 'must vanish' "$dir"/* || die 'adapter output was recorded'
}

case_dlq_requeue() {
  local id
  init
  command_adapter
  waiting_job j1
  echo 65 >"$STUB/adapter.rc"
  call 0 on-event --source queue
  check '.[0].delivery.dead == 1'
  call 0 dlq list --adapter hook
  check 'length == 1 and (.[0] | .attempt == 1 and .reason == "permanent" and .exitCode == 65)'
  id="$(jq -r .id <<<"$out" | tr -d '\r')"
  at 5000000
  call 0 deliver
  [[ "$(received)" == 1 ]] || die 'a dead delivery was retried'
  call 3 dlq requeue --adapter hook --id n-00000000000000000000000000000000
  call 0 dlq requeue --adapter hook --id "$id"
  check '.[0].requeued == 1'
  call 5 dlq requeue --adapter hook --id "$id"
  echo 1 >"$STUB/adapter.rc"
  call 0 deliver
  call 0 log
  # A new series: the retry delay restarts, the attempt number does not.
  check '.[-1].payload | .attempt == 2 and .tries == 1 and .dueAt == 5000030'
  at 5000030
  echo 0 >"$STUB/adapter.rc"
  call 0 deliver
  check '.[0].delivered == 1'
  out="$(<"$STUB/received.jsonl")"
  check 'length == 3 and (map(.id) | unique) == [$id]' --arg id "$id"
  call 0 dlq requeue --adapter hook
  check '.[0].requeued == 0'
}

case_concurrent_ingest() {
  local pid pids=() n
  init
  waiting_job j1
  for n in 1 2 3; do
    bash "$service" on-event --source queue >"$STUB/out$n" 2>&1 &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do wait "$pid" || die "a concurrent on-event failed: $(cat "$STUB"/out?)"; done
  call 0 list
  check 'length == 1'
  call 0 verify
  # A race lost between read and append: the loser rereads and records nothing twice.
  waiting_job j2
  queue_job j3 queued false 1 >"$STUB/race"
  call 0 on-event --source queue
  check '.[0].recorded == 0'
  call 0 list
  check 'map(.jobId) == ["j1","j2","j3"] and map(.seq) == [1,2,3]'
  # A result of an older attempt is discarded.
  command_adapter
  cat >"$STUB/nested.sh" <<'EOF'
cat >/dev/null
[[ ! -f "$STUB/nested" ]] || exit 0
touch "$STUB/nested"
CLAUDE_ISSUE_NOTIFICATIONS_NOW=2000000 bash "$SERVICE" deliver --adapter slow >"$STUB/inner"
EOF
  call 0 adapter disable --adapter hook
  call 0 adapter set --adapter slow --kind command --path "$STUB/nested.sh"
  # The adapter runs a complete pass itself, which can take longer than the default adapter
  # timeout on a slow host. The timeout is not under test here (see delivery_failure).
  CLAUDE_ISSUE_NOTIFICATIONS_TIMEOUT_SECONDS=300 call 0 deliver
  [[ -s "$STUB/inner" ]] || die 'the nested delivery did not finish within the adapter timeout'
  check '.[0] | .discarded == 1 and .delivered == 0'
  check '$inner[0].delivered == 3' --slurpfile inner "$STUB/inner"
}

case_corrupt_outbox() {
  init
  waiting_job j1
  call 0 on-event --source queue
  call 0 verify
  check '.[0] | .ok and .seq == 2'
  cp "$dir/events.jsonl" "$STUB/good"
  sed -i 's/"jobId":"j1"/"jobId":"j9"/' "$dir/events.jsonl"
  call 7 verify
  check '.[0].reason == "hash_mismatch"'
  for command in list status log reconcile deliver recover; do call 7 "$command"; done
  call 7 on-event --source queue
  head -n 1 "$STUB/good" >"$dir/events.jsonl"
  call 7 verify
  check '.[0].reason == "head_mismatch"'
  rm "$dir/events.jsonl"
  call 7 verify
  check '.[0].reason == "truncated"'
  cp "$STUB/good" "$dir/events.jsonl"
  echo '{broken' >>"$dir/events.jsonl"
  call 7 verify
  cp "$STUB/good" "$dir/events.jsonl"
  call 0 verify
}

case_redaction() {
  local before secret=AKIA1234567890
  init
  before="$(log_seq)"
  # The source pattern accepts a secret inside a word; the outbox check refuses it.
  waiting_job "x$secret"
  call 4 on-event --source queue
  check '.[0].error == "unsafe_payload"'
  [[ "$out$(<"$STUB/err")" != *"$secret"* ]] || die 'the value was echoed'
  decision "e$secret" d1 open 1
  publish 4
  [[ "$out$(<"$STUB/err")" != *"$secret"* ]] || die 'the value was echoed'
  decision e1 d1 open 1 '.decisionId = "free text"'
  publish 4
  [[ "$(log_seq)" == "$before" ]] || die 'an unsafe payload was recorded'
  # Free text of a valid event is dropped.
  decision e2 d1 open 1 '.description = "hidden words" | .excerpt = "hidden words"'
  publish 0
  ! grep -rqE "$secret|hidden words" "$dir" || die 'private text is stored'
  call 4 init --repo "o/x$secret"
  git remote add origin "https://user:ghp_abc@example.com/o/r.git"
  call 4 init
  [[ "$out$(<"$STUB/err")" != *ghp_abc* ]] || die 'the remote was echoed'
  check '.[0] == {error:"invalid_value", field:"repo"}'
  git remote set-url origin git@github.com:O/R.git
  call 0 init
  check '.[0].repo == "o/r"'
  out="$(<"$dir/config.json")"
  check '.[0] | keys == ["contract","createdAt","repo","schema","version"]'
}

case_contract_sync() {
  local actual
  out="$(<"$contract")"
  check '.[0] | .contract == "issue-workflow-notification" and .version == 1'
  . "$service"
  check '.[0] | .notification.fields == $f and .types == $t' --argjson f "$NOTIFY_FIELDS" --argjson t "$NOTIFY_TYPES"
  actual="$(sed -n '/^  case "\$cmd" in/,/^  esac/s/^    \([a-z-]*\)).*/\1/p' "$service" | jq -Rsc 'split("\n") | map(select(. != ""))')"
  check '(.[0].commands | map(.name) | sort) == ($a | sort)' --argjson a "$actual"
  actual="$(printf '%s\n' "$NOTIFY_FOLD" | grep -oE 'type == "[a-z_]+"' | cut -d'"' -f2 | jq -Rsc 'split("\n") | map(select(. != ""))')"
  check '(.[0].outbox_event_types | sort) == ($a | sort)' --argjson a "$actual"
  actual="$({ echo 0; grep -hoE '(exit|notify_die [a-z_]+) [0-9]+' "$service" "$delivery" | grep -oE '[0-9]+$'; } \
    | sort -u | jq -Rsc 'split("\n") | map(select(. != ""))')"
  check '(.[0].exit_codes | keys) == ($a | sort)' --argjson a "$actual"
  . "$delivery"
  check '.[0].delivery | .pass.max_items == $n and .pass.budget_seconds == $b and .retry.cap_seconds == $c' \
    --argjson n "$NDEL_MAX_ITEMS" --argjson b "$NDEL_BUDGET_SECONDS" --argjson c "$NDEL_RETRY_CAP"
  # Every documented knob is read, and a recorded notification has exactly the fields.
  while read -r actual; do
    grep -q "$actual" "$service" "$plugin_root/scripts/notification-sources.sh" || [[ "$actual" == CLAUDE_ISSUE_NOTIFICATIONS ]] \
      || die "knob $actual is not read"
  done < <(jq -r '.knobs | keys[]' "$contract" | tr -d '\r')
  init
  waiting_job j1
  call 0 on-event --source queue
  call 0 list
  check '.[0] | keys == ($f | sort) and .contract == "issue-workflow-notification" and .version == 1
    and (.source | keys) == ["name","ref","seq","stream"] and .recordedAt == "1970-01-12T13:46:40Z"
    and .runId == null and .attempt == null' --argjson f "$NOTIFY_FIELDS"
  call 64
  call 64 unknown
  call 64 on-event --source ledger
  call 4 on-event --source other
}

case_no_poll_loop() {
  local n
  ! grep -nE '^[^#]*\b(sleep|while (true|:)|until)\b' "$service" "$delivery" || die 'found a wait loop'
  ! grep -nE '^[^#]*(ledger\.jsonl|queue/events\.jsonl|herdr-agent|gh (api|issue|pr))' "$service" "$delivery" \
    || die 'found a direct source access'
  init
  for n in {1..21}; do waiting_job "j$n"; done
  command_adapter
  # Issue directories are found by reconcile; a run without a ledger is no error.
  mkdir -p "$dir/../issue-7" "$dir/../issue-x"
  jq -cn '{schema:2, issue:7, mode:"APPROVE", status:"completed", stopReason:null, pr:12, timings:{total:{}}}' \
    >"$STUB/summary-7.json"
  call 0 reconcile
  check '.[0] == {recorded:22, errors:[]}'
  [[ "$(received)" == 0 ]] || die 'reconcile delivered'
  # One call is one pass of at most 20 items, in order.
  call 0 deliver
  check '.[0].delivered | . >= 1 and . <= 20'
  n="$(jq '.delivered' <<<"$out" | tr -d '\r')"
  [[ "$(received)" == "$n" ]] || die "one pass delivered $n"
  out="$(<"$STUB/received.jsonl")"
  check 'map(.seq) == [range(1; $n + 1)]' --argjson n "$n"
}

for label in offline_consumer replay out_of_order restart delivery_failure dlq_requeue \
  concurrent_ingest corrupt_outbox redaction contract_sync no_poll_loop; do
  run_case "$label"
done
(( failures == 0 )) || { echo "$failures case(s) failed" >&2; exit 1; }
echo 'notification service: ok'
