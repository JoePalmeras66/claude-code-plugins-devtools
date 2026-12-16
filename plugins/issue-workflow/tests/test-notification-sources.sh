#!/usr/bin/env bash
# Notification sources (scripts/notification-sources.sh): every row of the mapping table
# in notification-contract.md and its negative cases, against port stubs only. The
# paused states are the contract fixture of #418, the iw.decision-event objects that of
# #476. No network, no real queue, ledger or summary. Every case runs in its own
# subshell and prints "pass: <label>" or "fail: <label>"; any failure makes the file
# exit non-zero. Assertions call die explicitly; a case never relies on errexit.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
tmp="$(fixture_tmpdir notification-sources)"
trap 'rm -rf "${tmp:?}"' EXIT
. "$plugin_root/scripts/notification-sources.sh"

# One stub for all three ports: logs argv and the fence variable, prints $STUB_OUT and
# exits with $STUB_RC.
cat >"$tmp/port.sh" <<'EOF'
printf '%s|fence=%s\n' "$*" "${CLAUDE_ISSUE_ATTEMPT_FENCE-unset}" >>"$STUB_CALLS"
cat "$STUB_OUT"
exit "${STUB_RC:-0}"
EOF
export CLAUDE_ISSUE_NOTIFICATIONS_QUEUE="$tmp/port.sh"
export CLAUDE_ISSUE_NOTIFICATIONS_LEDGER="$tmp/port.sh"
export CLAUDE_ISSUE_NOTIFICATIONS_SUMMARY="$tmp/port.sh"
export STUB_OUT="$tmp/out" STUB_CALLS="$tmp/calls" STUB_RC=0

failures=0
die() { printf '  %s\n' "$*" >&2; exit 1; }
run_case() {
  local label="$1"
  shift
  : >"$STUB_OUT"
  : >"$STUB_CALLS"
  if ( "$@" ); then printf 'pass: %s\n' "$label"
  else printf 'fail: %s\n' "$label"; failures=$((failures + 1)); fi
}
# call <expected rc> <function> [args...]: sets out; a failure must print nothing.
call() {
  local want="$1" rc=0
  shift
  out="$("$@" 2>"$tmp/err")" || rc=$?
  [[ "$rc" == "$want" ]] || die "$1: exit $rc, expected $want: $out"
  [[ ! -s "$tmp/err" ]] || die "$1: wrote to stderr"
  [[ "$want" == 0 || -z "$out" ]] || die "$1: printed on failure: $out"
}
# check <filter> [jq args...]: the filter must hold for out.
check() {
  local filter="$1"
  shift
  jq -e "$@" "$filter" <<<"$out" >/dev/null || die "not satisfied: $filter: $out"
}
types() { check '[.candidates[].type] == $want' --argjson want "$1"; }

# Queue lines: <job> <status> <authorized> <openJobs> per argument, seq and hash derived.
queue_lines() {
  local spec job status authorized open seq=0
  : >"$STUB_OUT"
  for spec in "$@"; do
    read -r job status authorized open <<<"$spec"
    seq=$((seq + 1))
    jq -cn --argjson seq "$seq" --arg job "$job" --arg status "$status" \
      --argjson authorized "$authorized" --argjson open "$open" \
      '{schema:1, seq:$seq, at:"2026-12-15T10:00:0\($seq)Z", type:"enqueued", jobId:$job,
        repo:"o/r", issue:7, mode:"AUTO", status:$status, authorized:$authorized,
        openJobs:$open, hash:"q\($seq)"}' >>"$STUB_OUT"
  done
}
# Ledger lines: <run> <seq> <event> <prevState> <state> <finalOutcome> per argument.
ledger_lines() {
  local spec run seq event prev state outcome
  : >"$STUB_OUT"
  for spec in "$@"; do
    read -r run seq event prev state outcome <<<"$spec"
    jq -cn --arg run "$run" --argjson seq "$seq" --arg event "$event" --arg prev "$prev" \
      --arg state "$state" --arg outcome "$outcome" \
      'def n: if . == "-" then null else . end;
       {schema:1, seq:$seq, at:"2026-12-15T11:00:0\($seq)Z", event:$event, runId:$run,
        issue:7, pr:null, ctx:"implementer", attemptId:"a-1", generation:2, state:$state,
        prevState:($prev | n), finalOutcome:($outcome | n), hash:"h-\($run)-\($seq)"}' >>"$STUB_OUT"
  done
}
# summary_is <mode> <status> <stopReason|-> [jq update]
summary_is() {
  jq -cn --arg mode "$1" --arg status "$2" --arg reason "$3" \
    '{schema:2, issue:7, mode:$mode, status:$status,
      stopReason:(if $reason == "-" then null else $reason end), pr:12,
      timings:{total:{startedAt:"2026-12-15T09:00:00Z", finishedAt:"2026-12-15T12:00:00Z"}}}
     | '"${4:-.}" >"$STUB_OUT"
}
decision() {
  jq -cn '{schema:"iw.decision-event", version:1, eventId:"ev-1", repo:"o/r", issue:7,
    sessionId:"s-1", runId:"17-ab", attempt:{ctx:"planner",generation:1,attemptId:"a-1"},
    seq:3, at:"2026-12-15T10:00:00Z", type:"decision", status:"open", decisionId:"d-1"}
    | '"${1:-.}"
}
decide() { decision "$1" | nsrc_decision; }

t_sourcing() {
  local printed
  printed="$(env -i PATH="$PATH" bash -c '. "$1"; declare -F | grep -v " nsrc_" || true' _ \
    "$plugin_root/scripts/notification-sources.sh")" || die 'sourcing failed'
  [[ -z "$printed" ]] || die "unexpected output or function: $printed"
}

t_queue_approval() {
  queue_lines 'q-a queued false 1' 'q-b queued true 2' 'q-a queued false 2' \
    'q-a held false 2' 'q-a queued false 2' 'q-a queued true 2' 'q-a claimed true 2'
  call 0 nsrc_queue null
  types '["APPROVAL_REQUIRED","APPROVAL_REQUIRED"]'
  check '[.candidates[].source.seq] == [1,5] and .cursor == {seq:7,hash:"q7"}'
  check '.candidates[0] == {type:"APPROVAL_REQUIRED", repo:"o/r", issue:7, jobId:"q-a",
    runId:null, attempt:null, source:{name:"queue",stream:"queue",seq:1,ref:"q1"},
    occurredAt:"2026-12-15T10:00:01Z", reason:null, mode:"AUTO", pr:null}'
  [[ "$(<"$STUB_CALLS")" == 'events|fence=unset' ]] || die "calls: $(<"$STUB_CALLS")"
}
t_queue_empty() {
  queue_lines 'q-a queued true 1' 'q-b queued true 2' 'q-a done true 1' \
    'q-b cancelled true 0' 'q-b cancelled true 0' 'q-c queued true 1' 'q-c done true 0'
  call 0 nsrc_queue null
  types '["QUEUE_EMPTY","QUEUE_EMPTY"]'
  check '[.candidates[].source.ref] == ["q4","q7"]'
}
t_queue_cursor() {
  queue_lines 'q-a queued false 1' 'q-a queued false 1' 'q-a cancelled false 0'
  # The events before the cursor still count: no second approval, but queue empty.
  call 0 nsrc_queue '{"seq":1,"hash":"q1"}'
  types '["QUEUE_EMPTY"]'
  call 0 nsrc_queue '{"seq":3,"hash":"q3"}'
  types '[]'
  check '.cursor == {seq:3,hash:"q3"}'
  call 7 nsrc_queue '{"seq":2,"hash":"other"}'
  call 7 nsrc_queue '{"seq":4,"hash":"q4"}'
  call 7 nsrc_queue '{"seq":0,"hash":"q1"}'
  call 7 nsrc_queue 'no json'
  : >"$STUB_OUT"
  call 0 nsrc_queue null
  check '. == {cursor:{seq:0,hash:"genesis"},candidates:[]}'
  call 0 nsrc_queue '{"seq":0,"hash":"genesis"}'
  call 7 nsrc_queue '{"seq":1,"hash":"q1"}'
}
t_queue_corrupt() {
  local change
  for change in '.seq = 2' '.schema = 2' '.hash = null' '.openJobs = -1' '.jobId = "a b"' \
      '.repo = "no-slash"' '.mode = "OTHER"' '.at = "yesterday"'; do
    queue_lines 'q-a queued false 1'
    jq -c "$change" "$STUB_OUT" >"$tmp/changed"
    cp "$tmp/changed" "$STUB_OUT"
    call 7 nsrc_queue null
  done
  echo 'no json' >"$STUB_OUT"
  call 7 nsrc_queue null
}

t_ledger_finish() {
  ledger_lines '17-ab 1 begin - running -' '17-ab 2 transition running running -' \
    '17-ab 3 finish running stopped technical-failed' '17-ab 4 reopen stopped running -' \
    '17-ab 5 heartbeat running running -' '17-ab 6 finish running completed completed'
  call 0 nsrc_ledger 7 null
  types '["WORKFLOW_BLOCKED","WORKFLOW_RESUMED","ISSUE_COMPLETED"]'
  check '[.candidates[].reason] == ["technical-failed",null,"completed"]'
  check '.cursor == {runId:"17-ab",seq:6,hash:"h-17-ab-6"}'
  check '.candidates[0] == {type:"WORKFLOW_BLOCKED", repo:null, issue:7, jobId:null,
    runId:"17-ab", attempt:{ctx:"implementer",generation:2,attemptId:"a-1"},
    source:{name:"ledger",stream:"issue-7",seq:3,ref:"h-17-ab-3"},
    occurredAt:"2026-12-15T11:00:03Z", reason:"technical-failed", mode:null, pr:null}'
  [[ "$(<"$STUB_CALLS")" == 'events 7|fence=unset' ]] || die "calls: $(<"$STUB_CALLS")"
}
# Contract fixture of #418: transition to paused and back to running.
t_ledger_paused() {
  ledger_lines '17-ab 1 begin - running -' '17-ab 2 transition running paused -' \
    '17-ab 3 heartbeat paused paused -' '17-ab 4 transition paused running -' \
    '17-ab 5 transition running running -'
  call 0 nsrc_ledger 7 null
  types '["USAGE_LIMIT_REACHED","WORKFLOW_RESUMED"]'
  check '[.candidates[].source.seq] == [2,4]'
}
t_ledger_quiet() {
  ledger_lines '17-ab 1 begin - running -' '17-ab 2 stalled running running -' \
    '17-ab 3 revoke running recovering -' '17-ab 4 reconcile recovering running -' \
    '17-ab 5 checkpoint running running -'
  call 0 nsrc_ledger 7 null
  types '[]'
}
t_ledger_cursor() {
  ledger_lines '17-ab 1 begin - running -' '17-ab 2 finish running completed completed' \
    '18-cd 1 begin - running -' '18-cd 2 finish running stopped technical-failed'
  call 0 nsrc_ledger 7 '{"runId":"17-ab","seq":1,"hash":"h-17-ab-1"}'
  types '["ISSUE_COMPLETED","WORKFLOW_BLOCKED"]'
  call 0 nsrc_ledger 7 '{"runId":"17-ab","seq":2,"hash":"h-17-ab-2"}'
  types '["WORKFLOW_BLOCKED"]'
  check '.cursor == {runId:"18-cd",seq:2,hash:"h-18-cd-2"}'
  call 0 nsrc_ledger 7 '{"runId":"18-cd","seq":2,"hash":"h-18-cd-2"}'
  types '[]'
  call 7 nsrc_ledger 7 '{"runId":"17-ab","seq":2,"hash":"other"}'
  call 7 nsrc_ledger 7 '{"runId":"19-ef","seq":2,"hash":"h-17-ab-2"}'
  call 7 nsrc_ledger 8 null
  : >"$STUB_OUT"
  call 0 nsrc_ledger 7 null
  check '. == {cursor:{runId:null,seq:0,hash:"genesis"},candidates:[]}'
}

t_summary_approve() {
  local row reason type
  for row in 'awaiting_manual_pr APPROVAL_REQUIRED' 'awaiting_manual_merge APPROVAL_REQUIRED' \
      'verification_blocked WORKFLOW_BLOCKED' 'stalled WORKFLOW_BLOCKED' \
      'provider_exhausted USAGE_LIMIT_REACHED'; do
    read -r reason type <<<"$row"
    summary_is APPROVE stopped "$reason"
    call 0 nsrc_summary 7 null
    types "[\"$type\"]"
    check '.candidates[0].reason == $r' --arg r "$reason"
  done
  for reason in user_cancelled plan_rejected; do
    summary_is APPROVE stopped "$reason"
    call 0 nsrc_summary 7 null
    types '[]'
  done
  summary_is APPROVE running -
  call 0 nsrc_summary 7 null
  types '[]'
  summary_is APPROVE completed -
  call 0 nsrc_summary 7 null
  check '(.cursor.fingerprint | test("\\A[0-9a-f]{64}\\z")) and .cursor.status == "completed"
    and .candidates == [{type:"ISSUE_COMPLETED", repo:null, issue:7, jobId:null, runId:null,
      attempt:null, source:{name:"summary",stream:"issue-7",seq:null,ref:.cursor.fingerprint},
      occurredAt:"2026-12-15T12:00:00Z", reason:null, mode:"APPROVE", pr:12}]'
  [[ "$(sort -u "$STUB_CALLS")" == 'show 7|fence=unset' ]] || die "calls: $(<"$STUB_CALLS")"
}
t_summary_auto() {
  local row
  for row in 'stopped verification_blocked' 'stopped stalled' 'completed -' 'running -'; do
    # shellcheck disable=SC2086
    summary_is AUTO $row
    call 0 nsrc_summary 7 null
    types '[]'
  done
  summary_is AUTO stopped provider_exhausted
  call 0 nsrc_summary 7 null
  types '["USAGE_LIMIT_REACHED"]'
  check '.candidates[0].mode == "AUTO"'
}
t_summary_cursor() {
  local first cursor
  summary_is APPROVE stopped stalled
  call 0 nsrc_summary 7 null
  first="$(jq -r .cursor.fingerprint <<<"$out")"
  cursor="$(jq -c .cursor <<<"$out")"
  call 0 nsrc_summary 7 "$cursor"
  types '[]'
  check '.cursor == $c' --argjson c "$cursor"
  # A field outside the fingerprint changes nothing.
  summary_is APPROVE stopped stalled '.gateResult = "x"'
  call 0 nsrc_summary 7 "$cursor"
  types '[]'
  # Seen running again, then the identical stop: epoch 1, a new fact.
  summary_is APPROVE running -
  call 0 nsrc_summary 7 "$cursor"
  types '[]'
  check '.cursor.epoch == 1'
  cursor="$(jq -c .cursor <<<"$out")"
  call 0 nsrc_summary 7 "$cursor"
  check '.cursor.epoch == 1'
  summary_is APPROVE stopped stalled
  call 0 nsrc_summary 7 "$cursor"
  types '["WORKFLOW_BLOCKED"]'
  check '.cursor.epoch == 1 and .cursor.fingerprint != $f' --arg f "$first"
  call 7 nsrc_summary 7 '{"epoch":-1,"status":"stopped","fingerprint":"x"}'
}
t_summary_fingerprint() {
  local change seen='' print
  for change in . '.mode = "AUTO"' '.status = "completed"' '.stopReason = "other"' '.pr = 13' \
      '.timings.total.startedAt = "2026-12-15T09:00:01Z"' \
      '.timings.total.finishedAt = "2026-12-15T12:00:01Z"'; do
    summary_is APPROVE stopped stalled "$change"
    call 0 nsrc_summary 7 null
    print="$(jq -r .cursor.fingerprint <<<"$out")"
    [[ "$seen" != *"$print"* ]] || die "fingerprint ignores $change"
    seen+=" $print"
  done
}
t_summary_corrupt() {
  local change
  for change in '.issue = 8' '.mode = null' '.status = "a b"' '.stopReason = "free text"' \
      '.pr = "12"' '.timings.total.finishedAt = "later"'; do
    summary_is APPROVE stopped stalled "$change"
    call 7 nsrc_summary 7 null
  done
  echo '{"error":"invalid_summary"}' >"$STUB_OUT"
  STUB_RC=3 call 7 nsrc_summary 7 null
  echo '{"error":"no_summary"}' >"$STUB_OUT"
  STUB_RC=3 call 3 nsrc_summary 7 null
}

t_port_codes() {
  local row rc want
  for row in '3 3' '7 7' '1 6' '4 6' '5 6' '6 6' '64 6' '127 6'; do
    read -r rc want <<<"$row"
    export STUB_RC="$rc"
    call "$want" nsrc_queue null
    call "$want" nsrc_ledger 7 null
    call "$want" nsrc_summary 7 null
  done
  export STUB_RC=0
  CLAUDE_ISSUE_NOTIFICATIONS_QUEUE="$tmp/missing.sh" call 6 nsrc_queue null
}
t_arguments() {
  local issue
  for issue in '' 0 07 -1 x '7;id' ../7; do
    call 4 nsrc_ledger "$issue" null
    call 4 nsrc_summary "$issue" null
  done
  [[ ! -s "$STUB_CALLS" ]] || die 'a port ran for an invalid issue'
}
t_fence_and_writes() {
  local before
  export CLAUDE_ISSUE_ATTEMPT_FENCE=fenced
  queue_lines 'q-a queued false 1'
  mkdir "$tmp/cwd"
  cd "$tmp/cwd" || die cd
  before="$(<"$STUB_OUT")"
  call 0 nsrc_queue null
  ledger_lines '17-ab 1 begin - running -'
  call 0 nsrc_ledger 7 null
  summary_is APPROVE stopped stalled
  call 0 nsrc_summary 7 null
  call 0 decide .
  [[ -n "$before" && -z "$(ls -A .)" ]] || die 'the library wrote a file'
  ! grep -v 'fence=unset$' "$STUB_CALLS" || die 'the fence reached a port'
}

# Contract fixture of #476.
t_decision_open() {
  call 0 decide .
  check '.event == $e' --argjson e "$(decision .)"
  check '.candidates == [{type:"DECISION_REQUIRED", repo:"o/r", issue:7, jobId:null,
    runId:"17-ab", attempt:{ctx:"planner",generation:1,attemptId:"a-1"},
    source:{name:"decision",stream:"issue-7",seq:3,ref:"ev-1"},
    occurredAt:"2026-12-15T10:00:00Z", reason:null, mode:null, pr:null}]'
  call 0 decide '.sessionId = null | .runId = null | .attempt = null'
  types '["DECISION_REQUIRED"]'
  check '.candidates[0] | .runId == null and .attempt == null'
}
t_decision_quiet() {
  local change
  for change in '.status = "resolved"' '.type = "problem"' '.type = "solution"' \
      '.type = "problem" | .decisionId = null'; do
    call 0 decide "$change"
    types '[]'
    check '.event.eventId == "ev-1"'
  done
}
t_decision_refused() {
  local change
  for change in '.schema = "other"' 'del(.schema)' '.version = 2' '.version = "1"' \
      '.type = "other"' 'del(.type)' '.eventId = null' '.eventId = "a b"' '.eventId = "ev-1\n"' \
      '.eventId = "ghp_abc"' '.repo = "r"' '.repo = null' '.issue = 0' '.issue = "7"' \
      '.issue = 1.5' '.sessionId = "/home/x"' '.runId = 5' '.attempt = "a"' \
      '.attempt.ctx = "free text"' '.attempt.generation = -1' '.attempt.attemptId = {}' \
      '.seq = null' '.seq = -1' '.at = "now"' '.at = null' '.status = "Free text"' \
      '.status = null' '.decisionId = null' '.decisionId = "$(id)"' '[.]'; do
    call 4 decide "$change"
  done
  call 4 nsrc_decision </dev/null
  call 4 nsrc_decision <<<'no json'
  call 4 nsrc_decision <<<"$(decision .)$(decision .)"
}

t_privacy() {
  local add='. + {title:"SECRETTEXT", body:"SECRETTEXT", excerpt:"SECRETTEXT",
    description:"SECRETTEXT", claimToken:"SECRETTEXT", evidenceRefs:["SECRETTEXT"]}'
  queue_lines 'q-a queued false 1' 'q-a done false 0'
  jq -c "$add" "$STUB_OUT" >"$tmp/changed" && cp "$tmp/changed" "$STUB_OUT"
  call 0 nsrc_queue null
  types '["APPROVAL_REQUIRED","QUEUE_EMPTY"]'
  [[ "$out" != *SECRETTEXT* ]] || die 'queue leaks'
  ledger_lines '17-ab 1 finish running stopped technical-failed'
  jq -c "$add" "$STUB_OUT" >"$tmp/changed" && cp "$tmp/changed" "$STUB_OUT"
  call 0 nsrc_ledger 7 null
  types '["WORKFLOW_BLOCKED"]'
  [[ "$out" != *SECRETTEXT* ]] || die 'ledger leaks'
  summary_is APPROVE stopped stalled "$add"
  call 0 nsrc_summary 7 null
  types '["WORKFLOW_BLOCKED"]'
  [[ "$out" != *SECRETTEXT* ]] || die 'summary leaks'
  call 0 decide "$add | .attempt.note = \"SECRETTEXT\""
  types '["DECISION_REQUIRED"]'
  [[ "$out" != *SECRETTEXT* ]] || die 'decision leaks'
}
# The candidate fields and the seven types are those of the contract.
t_contract() {
  local contract="$plugin_root/notification-contract.json" seen
  call 0 decide .
  seen="$(jq -c '[.candidates[0] | keys[]] | sort' <<<"$out")"
  jq -e --argjson seen "$seen" \
    '(.notification.fields - ["contract","version","id","seq","recordedAt"] | sort) == $seen' \
    "$contract" >/dev/null || die "candidate fields: $seen"
  jq -r '.types[]' "$contract" | tr -d '\r' >"$tmp/types"
  [[ "$(wc -l <"$tmp/types")" -eq 7 ]] || die 'contract does not list seven types'
  while read -r seen; do
    grep -q "types '.*\"$seen\"" "${BASH_SOURCE[0]}" || grep -q " $seen'" "${BASH_SOURCE[0]}" \
      || die "no case for $seen"
  done <"$tmp/types"
}

run_case 'sourcing defines only nsrc_ functions and runs nothing' t_sourcing
run_case 'queue: APPROVAL_REQUIRED when a job becomes queued without authorization' t_queue_approval
run_case 'queue: QUEUE_EMPTY only when the open jobs change to zero' t_queue_empty
run_case 'queue: cursor continues, diverged cursor is 7' t_queue_cursor
run_case 'queue: corrupt events are 7' t_queue_corrupt
run_case 'ledger: finish and reopen' t_ledger_finish
run_case 'ledger: paused and paused to running (#418 fixture)' t_ledger_paused
run_case 'ledger: other events give nothing' t_ledger_quiet
run_case 'ledger: cursor across archived runs, diverged cursor is 7' t_ledger_cursor
run_case 'summary APPROVE: every mapping row' t_summary_approve
run_case 'summary AUTO: only provider_exhausted' t_summary_auto
run_case 'summary: fingerprint dedupe and epoch' t_summary_cursor
run_case 'summary: fingerprint covers every listed field' t_summary_fingerprint
run_case 'summary: invalid is 7, missing is 3' t_summary_corrupt
run_case 'port exit codes are normalized' t_port_codes
run_case 'invalid issue arguments are 4 and reach no port' t_arguments
run_case 'no attempt fence for ports, no file written' t_fence_and_writes
run_case 'decision: open gives DECISION_REQUIRED (#476 fixture)' t_decision_open
run_case 'decision: resolved, problem and solution give nothing' t_decision_quiet
run_case 'decision: every refusal is 4' t_decision_refused
run_case 'titles, bodies and excerpts never pass' t_privacy
run_case 'candidates match the contract fields and types' t_contract

(( failures == 0 )) || { printf '%s case(s) failed\n' "$failures" >&2; exit 1; }
echo 'notification sources: ok'
