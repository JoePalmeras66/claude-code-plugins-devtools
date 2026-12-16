#!/usr/bin/env bash
# Notifications end to end: the real issue-queue.sh, execution-ledger.sh,
# workflow-summary.sh and notification-service.sh in a temporary git repository. Only gh
# and the delivery adapters are fakes. No network. Every case runs in its own subshell and
# repository and prints "pass: <label>" or "fail: <label>"; any failure makes the file exit
# non-zero. Assertions call die explicitly; a case never relies on errexit.
#
# A live path whose producer is not merged yet prints "BLOCKED_PREREQUISITE issue-<n>: ..."
# instead of "pass: ...". Such a line is a named gap, never a live pass.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
tmp="$(fixture_tmpdir notification-e2e)"
trap 'rm -rf "${tmp:?}"' EXIT
queue="$plugin_root/scripts/issue-queue.sh"
ledger="$plugin_root/scripts/execution-ledger.sh"
summary="$plugin_root/scripts/workflow-summary.sh"
service="$plugin_root/scripts/notification-service.sh"
head_sha=0123456789abcdef0123456789abcdef01234567
mkdir -p "$tmp/bin"
: >"$tmp/gitconfig"
export GIT_CONFIG_GLOBAL="$tmp/gitconfig"

# The only GitHub read of these flows is the open issue 7 of o/r.
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
filter=. previous=''
for arg in "$@"; do
  [[ "$previous" != --jq ]] || filter="$arg"
  previous="$arg"
done
case "$1 ${2:-}" in
  'issue view')
    jq -cn '{number:7,title:"Fixture",body:"Body",url:"https://example.invalid/7",state:"OPEN",
      createdAt:"c",labels:[],assignees:[]}' | jq -c "$filter" ;;
  'api repos/o/r/issues/7')
    jq -cn '{number:7,title:"Fixture",body:"Body",state:"open",state_reason:null,closed_at:null,
      locked:false}' | jq -r "$filter" ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

# Adapters: one records every notification, one always fails, one never returns.
cat >"$tmp/good.sh" <<'EOF'
cat >>"$RECEIVED"
EOF
cat >"$tmp/failing.sh" <<'EOF'
echo 'adapter noise'
echo 'adapter noise' >&2
exit 1
EOF
cat >"$tmp/hanging.sh" <<'EOF'
exec sleep 60
EOF

failures=0
die() { printf '  %s\n' "$*" >&2; exit 1; }
new_repo() {
  repo="$1"
  git init -q "$repo" || die "git init $repo"
  workflow="$repo/.claude/worktrees/workflow"
  outbox="$workflow/notifications"
  export RECEIVED="$repo/received.jsonl"
}
run_case() {
  local label="$1"
  if ( new_repo "$tmp/$label" && "case_$label" ); then
    printf 'pass: %s\n' "$label"
  else
    printf 'fail: %s\n' "$label"
    failures=$((failures + 1))
  fi
}
# run <script> <args...>: one process in the repository; sets rc and out (stdout).
run() {
  rc=0
  out="$(cd "$repo" && bash "$@" 2>"$repo/stderr")" || rc=$?
  out="${out//$'\r'/}"
}
# call <expected rc> <script> <args...>
call() {
  local want="$1"
  shift
  run "$@"
  [[ "$rc" == "$want" ]] || die "${1##*/} ${*:2}: exit $rc, expected $want: $out $(<"$repo/stderr")"
}
field() { jq -r "$1" <<<"$out" | tr -d '\r'; }
begin_run() { call 0 "$ledger" begin 7 --mode AUTO --input-head "$head_sha" --branch issue/7; }
init() { call 0 "$service" init --repo o/r; }
adapter() { call 0 "$service" adapter set --adapter "$1" --kind command --path "$tmp/$1.sh"; }
# recorded <filter> [jq args...]: the filter must hold for the list of all notifications.
recorded() {
  local filter="$1"
  shift
  call 0 "$service" list
  jq -es "$@" "$filter" <<<"$out" >/dev/null || die "not satisfied: $filter: $out"
}
# settled: two reconciles of all sources find nothing the hooks did not record.
settled() {
  local before
  call 0 "$service" list
  before="$out"
  for _ in 1 2; do
    call 0 "$service" reconcile
    [[ "$out" == '{"recorded":0,"errors":[]}' ]] || die "reconcile found something new: $out"
  done
  call 0 "$service" list
  [[ "$out" == "$before" ]] || die "reconcile changed the notifications: $out"
  jq -es '(map(.id) | unique | length) == length' <<<"$out" >/dev/null || die "duplicate id: $out"
  call 0 "$service" verify
}

# An AUTO issue from the queue to its end, driven as the workflow drives it.
auto_flow() {
  local job token
  call 0 "$queue" enqueue o/r 7 --mode AUTO
  job="$(field .jobId)"
  call 0 "$queue" authorize "$job" --mode AUTO --by alice
  call 0 "$queue" claim "$job" --by alice
  token="$(field .token)"
  begin_run
  call 0 "$summary" start 7 AUTO
  call 0 "$summary" stop 7 verification_blocked
  begin_run
  [[ "$(field .resumed)" == true ]] || die "the stopped run was not resumed: $out"
  call 0 "$summary" start 7 AUTO
  call 0 "$summary" set 7 verification=PASS closeResult=CLOSED
  call 0 "$summary" complete 7
  call 0 "$queue" release "$job" --token "$token" --outcome done
}

case_auto_run() {
  init
  adapter good
  auto_flow
  # Before any reconcile: the hooks alone delivered every fact, in order.
  recorded 'map([.type, .source.name]) == [["APPROVAL_REQUIRED","queue"],["WORKFLOW_BLOCKED","ledger"],
      ["WORKFLOW_RESUMED","ledger"],["ISSUE_COMPLETED","ledger"],["QUEUE_EMPTY","queue"]]
    and all(.[]; .repo == "o/r" and .issue == 7) and (map(.seq) == [1,2,3,4,5])
    and (map(.runId) | .[1] != null and .[1] == .[2] and .[2] == .[3])'
  settled
  call 0 "$service" list
  [[ "$(tr -d '\r' <"$RECEIVED")" == "$out" ]] || die "the adapter received: $(<"$RECEIVED")"
}

case_manual_merge() {
  init
  call 0 "$summary" start 7 APPROVE
  call 0 "$summary" set 7 pr=12
  call 0 "$summary" stop 7 awaiting_manual_merge
  recorded 'length == 1 and (.[0] | .type == "APPROVAL_REQUIRED" and .source.name == "summary"
    and .reason == "awaiting_manual_merge" and .mode == "APPROVE" and .issue == 7 and .pr == 12)'
  settled
}

# In AUTO the stop is two facts: the summary knows the usage limit, the ledger the stop.
case_provider_exhausted() {
  init
  begin_run
  call 0 "$summary" start 7 AUTO
  call 0 "$summary" stop 7 provider_exhausted
  recorded 'length == 2 and (map([.type, .source.name]) | sort) == [["USAGE_LIMIT_REACHED","summary"],["WORKFLOW_BLOCKED","ledger"]]
    and (map(select(.source.name == "summary")) | .[0].reason) == "provider_exhausted"'
  settled
}

# The hooks of finish and of the next begin are lost, so only the archive has the fact.
case_lost_finish() {
  local first
  init
  begin_run
  first="$(field .runId)"
  export CLAUDE_ISSUE_NOTIFICATIONS=off
  call 0 "$ledger" finish 7 completed
  begin_run
  [[ "$(field .resumed)" == false && "$(field .runId)" != "$first" ]] || die "no new run: $out"
  unset CLAUDE_ISSUE_NOTIFICATIONS
  [[ -f "$workflow/issue-7/recovery/ledger-$first.jsonl" ]] || die 'the first run was not archived'
  recorded 'length == 0'
  call 0 "$service" reconcile
  [[ "$out" == '{"recorded":1,"errors":[]}' ]] || die "recovery: $out"
  # shellcheck disable=SC2016
  recorded 'length == 1 and (.[0] | .type == "ISSUE_COMPLETED" and .runId == $run and .reason == "completed")' --arg run "$first"
  settled
}

# Masks the values that differ between any two runs of the ledger: run id, clock, hashes.
mask() {
  tr -d '\r' | sed -E 's/[0-9]{10}-[0-9a-f]{8}/RUN/g; s/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z/TIME/g; s/"[0-9a-f]{64}"/"HASH"/g'
}
# Runs one source command and appends its exit code and stdout to $repo/calls.
record() {
  run "$@"
  printf '%s %s\n' "$rc" "$out" >>"$repo/calls"
}
# The same successful and refused calls of the three source scripts for every repository.
source_calls() {
  local job
  record "$queue" enqueue o/r 7 --mode AUTO
  job="$(field .jobId)"
  record "$queue" authorize "$job" --mode AUTO --by alice
  record "$queue" cancel "$job"
  record "$queue" cancel no-such-job
  record "$ledger" begin 7 --mode AUTO --input-head "$head_sha" --branch issue/7
  record "$ledger" finish 7 no-such-outcome
  record "$summary" start 7 AUTO
  record "$summary" stop 7 no_such_reason
  record "$summary" stop 7 verification_blocked
  record "$ledger" begin 7 --mode AUTO --input-head "$head_sha" --branch issue/7
  record "$summary" complete 7
}

case_adapter_isolation() {
  local plain="$repo/plain" broken="$repo/broken" base=.claude/worktrees/workflow file
  export CLAUDE_ISSUE_QUEUE_NOW=1800000000
  # One attempt per notification and adapter: no retry becomes due during the case.
  export CLAUDE_ISSUE_NOTIFICATIONS_TIMEOUT_SECONDS=1 CLAUDE_ISSUE_NOTIFICATIONS_RETRY_SECONDS=3600
  new_repo "$plain"
  source_calls
  [[ ! -e "$outbox" ]] || die 'the control run created an outbox'
  new_repo "$broken"
  init
  adapter failing
  adapter hanging
  source_calls
  # Both adapters really ran and really failed: exit 1 and the timeout exit 124.
  call 0 "$service" log
  jq -es '[.[] | select(.type == "delivery_failed") | .payload | [.adapter, .exitCode]] | unique == [["failing",1],["hanging",124]]' \
    <<<"$out" >/dev/null || die "deliveries: $out"
  recorded 'map(.type) == ["APPROVAL_REQUIRED","QUEUE_EMPTY","WORKFLOW_BLOCKED","WORKFLOW_RESUMED"]'
  diff <(mask <"$plain/calls") <(mask <"$broken/calls") >&2 || die 'stdout or an exit code changed'
  for file in queue/events.jsonl queue/state.json issue-7/workflow-summary.json; do
    cmp "$plain/$base/$file" "$broken/$base/$file" >&2 || die "the bytes of $file changed"
  done
  diff <(mask <"$plain/$base/issue-7/recovery/ledger.jsonl") <(mask <"$broken/$base/issue-7/recovery/ledger.jsonl") >&2 \
    || die 'the ledger changed'
}

case_not_configured() {
  auto_flow
  [[ ! -e "$outbox" ]] || die "created without config.json: $(ls -A "$outbox")"
}

# The usage pause of #418 in the real ledger.
case_usage_pause() {
  init
  begin_run
  call 0 "$ledger" transition 7 --state paused
  recorded 'map(.type) == ["USAGE_LIMIT_REACHED"]'
  call 0 "$ledger" transition 7 --state running
  recorded 'map([.type, .source.name]) == [["USAGE_LIMIT_REACHED","ledger"],["WORKFLOW_RESUMED","ledger"]]'
  settled
}
# Prints yes or no: does the real ledger accept the state paused? Any other answer than
# success or the refusal of exactly this value is an error.
ledger_pauses() {
  new_repo "$tmp/probe"
  begin_run
  run "$ledger" transition 7 --state paused
  if (( rc == 0 )); then echo yes
  elif (( rc == 4 )) && [[ "$out" == '{"error":"invalid_value","field":"state"}' ]]; then echo no
  else die "probe of state paused: exit $rc: $out"; fi
}

run_case auto_run
run_case manual_merge
run_case provider_exhausted
run_case lost_finish
run_case adapter_isolation
run_case not_configured

pauses="$(ledger_pauses)" || pauses=error
case "$pauses" in
  yes) run_case usage_pause ;;
  no) echo 'BLOCKED_PREREQUISITE issue-418: execution-ledger.sh has no state paused; only the fixture of test-notification-sources.sh covers it' ;;
  *) echo 'fail: usage_pause probe'; failures=$((failures + 1)) ;;
esac

# The decision port has no producer until a script outside the Notifications module writes
# iw.decision-event. Then this file needs a live case, so it fails instead of staying silent.
producers="$(grep -l 'iw\.decision-event' "$plugin_root"/scripts/*.sh | grep -v '/notification-[a-z]*\.sh$' || true)"
if [[ -z "$producers" ]]; then
  echo 'BLOCKED_PREREQUISITE issue-476: no script produces iw.decision-event; only fixtures cover the decision port'
else
  printf 'fail: decision producer without a live case: %s\n' "$producers"
  failures=$((failures + 1))
fi

(( failures == 0 )) || { printf '%s case(s) failed\n' "$failures" >&2; exit 1; }
echo 'notification e2e: all runnable cases passed'
