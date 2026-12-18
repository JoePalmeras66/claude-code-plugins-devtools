#!/usr/bin/env bash
# Push delivery (scripts/push-adapter.sh): message mapping, receipts, retry and device
# states, behind the real notification-service.sh, with a fake clock and
# tests/fixtures/push/fake-curl.sh. No network. Every case runs in its own subshell and
# directory and prints "pass: <label>" or "fail: <label>"; any failure makes the file exit
# non-zero. Assertions call die explicitly; a case never relies on errexit.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
tmp="$(fixture_tmpdir push-delivery)"
trap 'rm -rf "${tmp:?}"' EXIT
scripts="$plugin_root/scripts"
contract="$plugin_root/push-contract.json"
start=1900000000
link=https://factory.tail1234.ts.net/issues
: >"$tmp/gitconfig"
export GIT_CONFIG_GLOBAL="$tmp/gitconfig"

# The stub; afterwards an executable file `after` in FAKE_CURL_DIR runs once, so that a case
# can change the store while a pass is running.
cat >"$tmp/curl" <<SH
#!/usr/bin/env bash
rc=0
bash "$plugin_root/tests/fixtures/push/fake-curl.sh" "\$@" || rc=\$?
if [[ -f "\$FAKE_CURL_DIR/after" ]]; then
  mv "\$FAKE_CURL_DIR/after" "\$FAKE_CURL_DIR/after.ran"
  bash "\$FAKE_CURL_DIR/after.ran" >"\$FAKE_CURL_DIR/after.log" 2>&1
fi
exit "\$rc"
SH
chmod +x "$tmp/curl"
export CLAUDE_ISSUE_PUSH_CURL_BIN="$tmp/curl"

# The elapsed time of an adapter pass is fake as well, so no case depends on the speed of the
# host. The adapter reads SECONDS; unset takes away its link to the real clock. It then stays 0
# until a provider call leaves the file `used-up` (send_slow), from then on it is 13: later than
# any start the adapter allows. The trap passes this on before each command of the adapter.
cat >"$tmp/clock.sh" <<'SH'
if [[ "$0" == */push-adapter.sh ]]; then
  unset SECONDS
  SECONDS=0
  set -T
  trap '[[ ! -f "$FAKE_CURL_DIR/used-up" ]] || SECONDS=13' DEBUG
fi
SH
export BASH_ENV="$tmp/clock.sh"
# The outbox stops an adapter by the real clock: the highest value it takes.
export CLAUDE_ISSUE_NOTIFICATIONS_TIMEOUT_SECONDS=9999

die() { echo "  $*"; exit 1; }
q() { jq "$@" | tr -d '\r'; }
failures=0
run_case() {
  local label="$1" dir="$tmp/$2" rc=0
  mkdir -p "$dir/fake" "$dir/home" "$dir/repo"
  (
    cd "$dir/repo"
    git init -q . || die 'git init'
    export HOME="$dir/home" CLAUDE_ISSUE_PUSH_DIR="$dir/push" FAKE_CURL_DIR="$dir/fake"
    fake="$dir/fake" store="$dir/push"
    clock 0
    set +e
    "$2"
  ) || rc=$?
  if (( rc == 0 )); then echo "pass: $label"; else echo "fail: $label"; failures=$((failures + 1)); fi
}
clock() { export CLAUDE_ISSUE_PUSH_NOW="$((start + $1))" CLAUDE_ISSUE_NOTIFICATIONS_NOW="$((start + $1))"; }

# call <expected exit> <script> <args...>: sets out.
call() {
  local want="$1" script="$2" rc=0
  shift 2
  out="$(bash "$scripts/$script" "$@" 2>../stderr)" || rc=$?
  out="${out//$'\r'/}"
  [[ "$rc" == "$want" ]] || die "$script $*: exit $rc instead of $want: $out $(<../stderr)"
}
push() { local want="$1"; shift; call "$want" push-service.sh "$@"; }
outbox() { local want="$1"; shift; call "$want" notification-service.sh "$@"; }
has() { q -e "$1" <<<"$out" >/dev/null || die "${2:-$1}: $out"; }

# pair [add options...]: an active device; sets id and topic.
pair() {
  local code
  push 0 device add --name 'My phone' --platform ios --link "$link" --consent "$@"
  id="$(q -r .id <<<"$out")"
  topic="$(q -r '.subscribe | split("/") | last' <<<"$out")"
  push 0 device challenge --id "$id"
  code="$(tail -n 1 "$fake/requests.jsonl" | q -r '.body.message | .[-6:]')"
  push 0 device confirm --id "$id" --code "$code"
  rm -f "$fake/requests.jsonl" "$fake/cache.jsonl" "$fake/argv.log"
}
# The stores with one, two and three devices paired at second 0, made once for all cases.
templates() {
  local n
  for n in 1 2 3; do
    pair
    cp -R "$store" "$tmp/store-$n"
    printf '%s %s\n' "$id" "$topic" >"$tmp/device-$n"
  done
}
# devices <n>: the first n devices; sets ids and topics, and id and topic to the first.
devices() {
  local n
  cp -R "$tmp/store-$1" "$store"
  ids=() topics=()
  for ((n = 1; n <= $1; n++)); do
    read -r id topic <"$tmp/device-$n"
    ids+=("$id") topics+=("$topic")
  done
  id="${ids[0]}" topic="${topics[0]}"
}
# note <type> <n> [second] [jq update]: one notification; sets note and nid.
note() {
  nid="n-$(printf '%032x' "$2")"
  note="$(q -cn --arg type "$1" --arg id "$nid" --argjson n "$2" --argjson at "$((start + ${3:-1}))" '
    {contract:"issue-workflow-notification", version:1, id:$id, type:$type, seq:$n, repo:"secret-owner/secret-repo",
     issue:489, jobId:"job-secret", runId:"run-secret", attempt:{ctx:"fix", generation:3, attemptId:"attempt-secret"},
     source:{name:"ledger", stream:"issue-489", seq:4, ref:"ref-secret"}, occurredAt:($at | todate),
     recordedAt:($at | todate), reason:"reason_secret", mode:"AUTO", pr:777}'" | ${4:-.}")"
}
# send <expected exit>: one direct adapter call with $note.
send() {
  local rc=0
  bash "$scripts/push-adapter.sh" <<<"$note" >../adapter.out 2>&1 || rc=$?
  [[ "$rc" == "$1" ]] || die "adapter: exit $rc instead of $1: $(<../adapter.out)"
  [[ ! -d "$store/.push.lock" ]] || die 'the adapter left the lock'
}
# send_slow: one pass, expected to exit 75, in which the first provider call uses up the whole
# time.
send_slow() {
  rm -f "$fake/after.ran"
  echo ': >"$FAKE_CURL_DIR/used-up"' >"$fake/after"
  send 75
  [[ -f "$fake/used-up" ]] || die 'no provider call used up the time'
  rm "$fake/used-up"
}
# requests [topic]: the number of messages sent.
requests() {
  [[ -f "$fake/requests.jsonl" ]] || { echo 0; return; }
  q -s --arg t "${1:-}" '[.[] | select(.method == "POST" and ($t == "" or .topic == $t))] | length' "$fake/requests.jsonl"
}
sent_is() { [[ "$(requests "${2:-}")" == "$1" ]] || die "$(requests "${2:-}") messages instead of $1 ${3:-}"; }
# receipts_are <device> <types>: the receipts of $nid in order.
receipts_are() {
  local types
  types="$(q -r --arg d "$1" --arg n "$nid" 'select(.payload.device == $d and .payload.id == $n) | .type' "$store/audit.jsonl" | paste -sd' ' -)"
  [[ "$types" == "$2" ]] || die "receipts of $1: $types instead of $2"
}
# decision <n>: records one DECISION_REQUIRED through the outbox; sets nid.
decision() {
  q -cn --argjson n "$1" '{schema:"iw.decision-event", version:1, eventId:"e\($n)", repo:"o/r", issue:7, sessionId:"s1",
    runId:"r1", attempt:null, seq:$n, at:"2026-12-15T10:00:0\($n)Z", type:"decision", status:"open", decisionId:"d\($n)"}' >../decision
  outbox 0 publish <../decision
  outbox 0 list
  nid="$(tail -n 1 <<<"$out" | q -r .id)"
}
connect() { outbox 0 init --repo o/r; push 0 enable; has '.adapter == "push" and .kind == "command" and .enabled'; }
deliver() { outbox 0 deliver; has ". == {delivered:$1, failed:$2, dead:$3, discarded:0}"; }

mapping() {
  local type n=0 expected text fields
  devices 1
  # A random topic can contain 777 like the pull request number, so it always does here.
  topic="iw-777${topic:6}"
  printf '%s' "$topic" >"$store/secrets/$id"
  while IFS= read -r type; do
    n=$((n + 1))
    note "$type" "$n"
    send 0
    text="$(q -r --arg t "$type" '.message.texts[$t]' "$contract")"
    expected="$(q -cnS --arg topic "$topic" --arg message "$text (issue #489)" --arg click "$link" --arg id "$nid" \
      '{topic:$topic, title:"Software Factory", message:$message, click:$click, sequence_id:$id}')"
    [[ "$(tail -n 1 "$fake/requests.jsonl" | q -cS .body)" == "$expected" ]] || die "$type: $(tail -n 1 "$fake/requests.jsonl")"
  done < <(q -r '.message.texts | keys[]' "$contract")
  [[ "$n" == 7 ]] || die "$n types"
  note QUEUE_EMPTY 20 1 '.issue = null'
  send 0
  tail -n 1 "$fake/requests.jsonl" | q -e '.body.message == "The issue queue is empty."' >/dev/null || die 'null issue'
  sent_is 8
  # Everything but the topic, which is random and compared above.
  fields="$(q -c 'del(.topic, .body.topic)' "$fake/requests.jsonl")"
  [[ "$(wc -l <<<"$fields")" -eq 8 ]] || die "requests without the topic: $fields"
  ! grep -qiE 'secret|777|AUTO|generation' <<<"$fields" || die 'a message holds more than allowed'
  ! grep -qF "$topic" "$fake/argv.log" "$store/audit.jsonl" ../adapter.out || die 'the topic leaked'
}

refused_input() {
  local update
  devices 1
  for update in '.contract = "other"' '.version = 2' '.type = "OTHER"' '.type = null' '.id = "n-1"' '.id += "\nx"' \
    '.id = "../x"' '.recordedAt = "yesterday"' '.recordedAt = null' '.issue = "7; id"' '.issue = -1' '.issue = 1.5' '[.]' 'empty'; do
    note DECISION_REQUIRED 1 1 "$update"
    send 65
  done
  note DECISION_REQUIRED 1; note="$note$note"; send 65
  note='not json'; send 65
  sent_is 0
  note DECISION_REQUIRED 1
  receipts_are "$id" ''
}

history() {
  outbox 0 init --repo o/r
  decision 1
  clock 100
  pair
  push 0 enable
  clock 200
  decision 2
  deliver 2 0 0
  sent_is 1
  receipts_are "$id" 'send_started sent'
  tail -n 1 "$fake/requests.jsonl" | q -e --arg n "$nid" '.body.sequence_id == $n' >/dev/null || die 'wrong notification'
  outbox 0 list
  nid="$(head -n 1 <<<"$out" | q -r .id)"
  receipts_are "$id" skipped_before_binding
}

duplicate() {
  devices 1
  note ISSUE_COMPLETED 1
  send 0; send 0; send 0
  sent_is 1
  receipts_are "$id" 'send_started sent'
  push 0 verify
}

crash_started() {
  devices 1
  connect
  decision 1
  export CLAUDE_ISSUE_PUSH_CRASH_AFTER=send_started
  deliver 0 1 0
  unset CLAUDE_ISSUE_PUSH_CRASH_AFTER
  sent_is 0
  receipts_are "$id" send_started
  clock 60
  deliver 1 0 0
  sent_is 1
  receipts_are "$id" 'send_started send_started sent'
}

crash_accepted() {
  devices 1
  connect
  decision 1
  export CLAUDE_ISSUE_PUSH_CRASH_AFTER=provider_accepted
  deliver 0 1 0
  unset CLAUDE_ISSUE_PUSH_CRASH_AFTER
  sent_is 1
  receipts_are "$id" send_started
  clock 60
  deliver 1 0 0
  sent_is 1 '' 'after the crash'
  receipts_are "$id" 'send_started sent'
}

# Without the cache the message is repeated with the same sequence id: at least once.
crash_no_cache() {
  devices 1
  note WORKFLOW_BLOCKED 1
  export CLAUDE_ISSUE_PUSH_CRASH_AFTER=provider_accepted
  send 99
  unset CLAUDE_ISSUE_PUSH_CRASH_AFTER
  echo offline >"$fake/mode"
  send 75
  rm "$fake/mode" "$fake/cache.jsonl"
  send 0
  receipts_are "$id" 'send_started send_started send_failed send_started sent'
  q -es '[.[] | select(.method == "POST") | .body.sequence_id] | unique | length == 1' "$fake/requests.jsonl" >/dev/null || die 'sequence id changed'
}

offline() {
  devices 1
  connect
  decision 1
  echo offline >"$fake/mode"
  deliver 0 1 0
  receipts_are "$id" 'send_started send_failed'
  rm "$fake/mode"
  deliver 0 0 0
  clock 60
  deliver 1 0 0
  receipts_are "$id" 'send_started send_failed send_started sent'
  outbox 0 dlq list
  [[ -z "$out" ]] || die "dead letters: $out"
}

one_fails() {
  local a ta b tb
  devices 2
  a="${ids[0]}" ta="${topics[0]}" b="${ids[1]}" tb="${topics[1]}"
  note APPROVAL_REQUIRED 1
  echo 503 >"$fake/mode.$ta"
  send 75
  receipts_are "$a" 'send_started send_failed'
  receipts_are "$b" 'send_started sent'
  echo 403 >"$fake/mode.$ta"
  send 65
  receipts_are "$a" 'send_started send_failed send_started send_rejected'
  rm "$fake/mode.$ta"
  send 0
  sent_is 1 "$tb" 'to the healthy device'
  sent_is 3 "$ta"
}

# A hanging device uses up the time of a whole pass. The devices with the fewest attempts go
# first, so every device gets its first attempt before a hanging one gets its second.
hanging() {
  local a b c tc
  devices 3
  a="${ids[0]}" b="${ids[1]}" c="${ids[2]}" tc="${topics[2]}"
  echo hang >"$fake/mode.${topics[0]}"
  echo hang >"$fake/mode.${topics[1]}"
  note DECISION_REQUIRED 1
  send_slow
  receipts_are "$a" 'send_started send_failed'
  receipts_are "$b" ''
  send_slow
  receipts_are "$a" 'send_started send_failed'
  receipts_are "$b" 'send_started send_failed'
  sent_is 0 "$tc" 'after the time was used up'
  send 75
  receipts_are "$c" 'send_started sent'
  [[ "$(q -r .topic "$fake/requests.jsonl" | head -n 3 | paste -sd' ' -)" == "${topics[*]}" ]] || die 'wrong order of the first attempts'
}

# The cache read of an interrupted device uses up the time of one pass, not of every pass.
hanging_cache() {
  devices 1
  note DECISION_REQUIRED 1
  export CLAUDE_ISSUE_PUSH_CRASH_AFTER=send_started
  send 99
  unset CLAUDE_ISSUE_PUSH_CRASH_AFTER
  echo hang >"$fake/mode"
  send_slow
  sent_is 0
  receipts_are "$id" 'send_started send_failed'
  rm "$fake/mode"
  send 0
  sent_is 1
}

inactive() {
  devices 3
  push 0 device block --id "${ids[0]}"
  push 0 device revoke --id "${ids[1]}"
  pair --days 1
  push 0 device add --name Pending --platform macos --link "$link" --consent
  clock 86400
  note DECISION_REQUIRED 1 86400
  send 0
  sent_is 1 "${topics[2]}"
  sent_is 1 '' 'in total'
}

revoked_in_pass() {
  local a b
  devices 2
  a="${ids[0]}" b="${ids[1]}"
  echo "bash '$scripts/push-service.sh' device revoke --id $b" >"$fake/after"
  note DECISION_REQUIRED 1
  send 0
  q -e '.state == "revoked"' "$fake/after.log" >/dev/null || die "revoke: $(<"$fake/after.log")"
  sent_is 1
  receipts_are "$a" 'send_started sent'
  receipts_are "$b" ''
}

no_active() {
  devices 1
  connect
  decision 1
  push 0 device block --id "$id"
  deliver 0 0 1
  sent_is 0
  outbox 0 dlq list
  has '.adapter == "push" and .reason == "permanent" and .exitCode == 65'
  push 0 device unblock --id "$id"
  outbox 0 dlq requeue --adapter push
  deliver 1 0 0
  sent_is 1
}

# A store that cannot be used is retryable and sends nothing.
store_failure() {
  devices 1
  note DECISION_REQUIRED 1
  q -c '.payload.device = "d-0000000000000000"' "$store/audit.jsonl" >../tampered
  cp "$store/audit.jsonl" ../good
  cp ../tampered "$store/audit.jsonl"
  send 75
  sent_is 0
  cp ../good "$store/audit.jsonl"
  export CLAUDE_ISSUE_PUSH_DIR="$PWD/push"
  send 75
  sent_is 0
}

hashes() { find .claude/worktrees/workflow -type f "$@" -exec sha256sum {} + | sort -k 2; }

# The sources are the real queue, ledger and summary; a push changes none of their bytes,
# and a direct adapter call changes no byte of the outbox either.
sources_unchanged() {
  local before job
  devices 1
  connect
  cat >../gh <<'SH'
#!/usr/bin/env bash
filter=. previous=''
for arg in "$@"; do [[ "$previous" != --jq ]] || filter="$arg"; previous="$arg"; done
jq -cn '{number:7,title:"Fixture",body:"Body",url:"https://example.invalid/7",state:"OPEN",createdAt:"c",labels:[],assignees:[]}' | jq -c "$filter"
SH
  mkdir ../bin && mv ../gh ../bin/gh && chmod +x ../bin/gh
  export PATH="$(cd ../bin && pwd):$PATH" CLAUDE_ISSUE_NOTIFICATIONS=off
  call 0 issue-queue.sh enqueue o/r 7 --mode AUTO
  job="$(q -r .jobId <<<"$out")"
  call 0 execution-ledger.sh begin 7 --mode AUTO --input-head 0123456789abcdef0123456789abcdef01234567 --branch issue/7
  call 0 workflow-summary.sh start 7 AUTO
  call 0 workflow-summary.sh stop 7 verification_blocked
  unset CLAUDE_ISSUE_NOTIFICATIONS
  before="$(hashes -not -path '*/notifications/*')"
  for file in queue/events.jsonl recovery/ledger.jsonl workflow-summary.json; do
    [[ "$before" == *"$file"* ]] || die "no $file: $before"
  done
  outbox 0 reconcile
  [[ "$(requests)" != 0 ]] || outbox 0 deliver
  [[ "$(requests)" != 0 ]] || die 'nothing was sent'
  [[ "$(hashes -not -path '*/notifications/*')" == "$before" ]] || die 'a push changed a source file'
  # The job still waits for its permission: a delivered push grants nothing.
  call 0 issue-queue.sh show "$job"
  has '.status == "queued" and .authorization == null'
  before="$(hashes)"
  note APPROVAL_REQUIRED 99
  send 0
  [[ "$(hashes)" == "$before" ]] || die 'the adapter changed the outbox'
}

no_permission_command() {
  ! grep -nE 'authorize|approve' "$scripts"/push-*.sh || die 'permission command'
  ! grep -nE 'issue-queue|execution-ledger|workflow-summary|notification-service' "$scripts/push-adapter.sh" || die 'the adapter calls another module'
  [[ "$(q -c '.never' "$contract")" == *'accepts an approval'*'sends an executable token'* ]] || die 'never list'
}

run_case 'pairing of the devices' templates
run_case 'message of every type holds only the allowed fields' mapping
run_case 'refused input' refused_input
run_case 'no history after binding' history
run_case 'duplicate delivery' duplicate
run_case 'hanging cache' hanging_cache
run_case 'crash after send_started' crash_started
run_case 'crash after the provider accepted' crash_accepted
run_case 'crash with an unreachable cache' crash_no_cache
run_case 'offline provider and recovery' offline
run_case 'one device fails, the other is sent' one_fails
run_case 'hanging devices do not starve the others' hanging
run_case 'blocked, revoked, expired and pending devices' inactive
run_case 'revocation during a pass' revoked_in_pass
run_case 'no active device ends in the dead letters' no_active
run_case 'unusable store' store_failure
run_case 'queue, ledger, summary and outbox unchanged' sources_unchanged
run_case 'no permission command' no_permission_command

(( failures == 0 )) || { echo "$failures case(s) failed"; exit 1; }
echo 'push delivery: all cases passed'
