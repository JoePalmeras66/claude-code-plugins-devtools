#!/usr/bin/env bash
# Factory continuation (scripts/factory-continuation.sh): completion events,
# duplicate and late completion, merge without close, CI-fail isolation, the halt
# policy, lost events, restart after a crash, authorization and module boundaries,
# against a temp git repository, the real issue queue and scheduler, a gh stub that
# logs every call and answers issue and pull fixtures, a queue wrapper that logs
# every queue command of the scheduler and the continuation, and probe, summary and
# executor stubs. No network. Every case runs in its own subshell with its own
# queue, scheduler and mock directories, prints "pass: <label>" or "fail: <label>",
# and any failure makes the file exit non-zero. The V-1 cases carry the labels
# duplicate_completion, late_completion, merge_without_close, ci_fail_isolated,
# lost_event_reconcile and restart_after_crash. The clock comes from
# CLAUDE_ISSUE_SCHEDULER_NOW and CLAUDE_ISSUE_QUEUE_NOW; there is no sleep and no
# polling loop.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
cont="$plugin_root/scripts/factory-continuation.sh"
sched="$plugin_root/scripts/factory-scheduler.sh"
queue="$plugin_root/scripts/issue-queue.sh"
contract="$plugin_root/factory-scheduler-contract.json"
contract_md="$plugin_root/factory-scheduler-contract.md"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
tmp="$(fixture_tmpdir factory-continuation)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/repo" "$tmp/stubs"
: >"$tmp/gitconfig"
: >"$tmp/excludes"
export GIT_CONFIG_GLOBAL="$tmp/gitconfig"
export GIT_CONFIG_COUNT=2
export GIT_CONFIG_KEY_0=core.autocrlf GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=core.excludesfile GIT_CONFIG_VALUE_1="$tmp/excludes"
git -C "$tmp/repo" init -q -b main
git -C "$tmp/repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init

# gh stub. Fixtures: $MOCK_DIR/issues/<owner>__<repo>__<n>.json and
# $MOCK_DIR/pulls/<owner>__<repo>__<pr>.json. Every argv goes to $MOCK_DIR/calls;
# $MOCK_DIR/gh-fail makes every call fail.
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_DIR/calls"
[[ ! -f "$MOCK_DIR/gh-fail" ]] || { echo 'HTTP 502' >&2; exit 1; }
filter=. previous='' repo=''
for arg in "$@"; do
  [[ "$previous" != --jq ]] || filter="$arg"
  [[ "$previous" != --repo ]] || repo="$arg"
  previous="$arg"
done
case "$1 ${2:-}" in
  "issue view")
    file="$MOCK_DIR/issues/${repo//\//__}__$3.json"
    [[ -f "$file" ]] || { echo 'Could not resolve to an Issue' >&2; exit 1; }
    jq -c '{number,title,body,url,state,createdAt,labels,assignees}' "$file" | jq -c "$filter" ;;
  api\ repos/*/pulls/*)
    path="${2#repos/}"
    name="${path%%/pulls/*}"
    file="$MOCK_DIR/pulls/${name//\//__}__${path##*/pulls/}.json"
    [[ -f "$file" ]] || { echo 'HTTP 404: Not Found' >&2; exit 1; }
    jq -c "$filter" "$file" ;;
  api\ repos/*/issues/*)
    path="${2#repos/}"
    name="${path%%/issues/*}"
    file="$MOCK_DIR/issues/${name//\//__}__${path##*/issues/}.json"
    [[ -f "$file" ]] || { echo 'HTTP 404: Not Found' >&2; exit 1; }
    jq -c '{number,title,body,state:(.state | ascii_downcase),state_reason,closed_at,locked}' "$file" | jq -r "$filter" ;;
  *) echo 'unexpected gh call' >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

# Queue wrapper: logs every queue command of the scheduler and the continuation to
# $MOCK_DIR/queue-calls, then runs the real queue. The test's own q calls bypass it.
cat >"$tmp/stubs/queue.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_DIR/queue-calls"
exec bash "$REAL_QUEUE" "$@"
EOF
# Executor stub (`start <n> --mode M --pane P`): logs every start to $MOCK_DIR/exec
# as "start <repo dir name> <n> <mode> <pane>".
cat >"$tmp/stubs/executor.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'start %s %s %s %s\n' "$(basename "$CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO")" "$2" "$4" "$6" >>"$MOCK_DIR/exec"
EOF
# Probe stub (`status <n>`): answers the status in $MOCK_DIR/probe/<repo dir name>-<n>,
# else "none"; $MOCK_DIR/probe-fail makes it fail.
cat >"$tmp/stubs/probe.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
name="$(basename "$CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO")"
printf 'status %s %s\n' "$name" "$2" >>"$MOCK_DIR/probes"
[[ ! -f "$MOCK_DIR/probe-fail" ]] || exit 1
status=none
[[ ! -f "$MOCK_DIR/probe/$name-$2" ]] || status="$(cat "$MOCK_DIR/probe/$name-$2")"
printf '{"status":"%s","stopReason":null,"failureClass":null}\n' "$status"
EOF
# Summary stub (`show <n>`): prints $MOCK_DIR/summary/<repo dir name>-<n>.json, exit 3
# when it is missing; $MOCK_DIR/summary-fail makes it fail. Never writes a file.
cat >"$tmp/stubs/summary.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
name="$(basename "$CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO")"
printf 'show %s %s\n' "$name" "$2" >>"$MOCK_DIR/summaries"
[[ ! -f "$MOCK_DIR/summary-fail" ]] || exit 1
file="$MOCK_DIR/summary/$name-$2.json"
[[ -f "$file" ]] || { echo '{"error":"not_found"}'; exit 3; }
jq -c . "$file"
EOF

die() { printf '%s\n' "$*" >&2; exit 1; }
NOW=1800000000
HEAD40=0123456789abcdef0123456789abcdef01234567
# q: one queue process; s: one scheduler process; c: one continuation process. All
# set rc, out (stdout) and err and use the injected clock $NOW.
run() {
  rc=0
  (cd "$tmp/repo" && CLAUDE_ISSUE_SCHEDULER_NOW="$NOW" CLAUDE_ISSUE_QUEUE_NOW="$NOW" bash "$@") \
    >"$MOCK_DIR/out" 2>"$MOCK_DIR/err" || rc=$?
  out="$(tr -d '\r' <"$MOCK_DIR/out")"
  err="$(tr -d '\r' <"$MOCK_DIR/err")"
}
q() { run "$queue" "$@"; }
s() { run "$sched" "$@"; }
c() { run "$cont" "$@"; }
want() { [[ "$rc" -eq "$1" ]] || die "expected exit $1, got $rc: $out $err"; }
json() { jq -e "$1" <<<"${out##*$'\n'}" >/dev/null || die "json mismatch $1: $out"; }
check() { want "$1"; json "$2"; }
val() { jq -r "$1" <<<"${out##*$'\n'}" | tr -d '\r'; }
# sev <type> [dispatchId]: scheduler events of one type (of one dispatch).
sev() {
  [[ -f "$CLAUDE_ISSUE_SCHEDULER_DIR/events.jsonl" ]] || { echo 0; return; }
  jq -r --arg t "$1" --arg d "${2:-}" 'select(.type == $t and ($d == "" or .dispatchId == $d)) | .type' \
    "$CLAUDE_ISSUE_SCHEDULER_DIR/events.jsonl" | grep -c '' || true
}
# qev <type> <jobId>: queue events of one type of one job.
qev() {
  [[ -f "$CLAUDE_ISSUE_QUEUE_DIR/events.jsonl" ]] || { echo 0; return; }
  jq -r --arg t "$1" --arg j "$2" 'select(.type == $t and .jobId == $j) | .type' \
    "$CLAUDE_ISSUE_QUEUE_DIR/events.jsonl" | grep -c '' || true
}
lines() { if [[ -f "$MOCK_DIR/$1" ]]; then grep -c '' "$MOCK_DIR/$1" || true; else echo 0; fi; }
starts_of() { if [[ -f "$MOCK_DIR/exec" ]]; then grep -c "^start $1 $2 " "$MOCK_DIR/exec" || true; else echo 0; fi; }
# Byte snapshot of both event logs.
logs_snapshot() { cat "$CLAUDE_ISSUE_SCHEDULER_DIR/events.jsonl" "$CLAUDE_ISSUE_QUEUE_DIR/events.jsonl" 2>/dev/null | cksum; }

# issue <repo> <n> <OPEN|CLOSED>
issue() {
  jq -cn --argjson n "$2" --arg state "$3" \
    '{number:$n,title:"title \($n)",body:"body \($n)",url:"https://example.invalid/\($n)",state:$state,createdAt:"c",
      labels:[],assignees:[],locked:false,
      state_reason:(if $state == "CLOSED" then "completed" else null end),
      closed_at:(if $state == "CLOSED" then "2027-01-15T08:00:00Z" else null end)}' \
    >"$MOCK_DIR/issues/${1//\//__}__$2.json"
}
# pull <repo> <pr> <true|false> [baseRef]
pull() {
  jq -cn --argjson n "$2" --argjson merged "$3" --arg base "${4:-main}" \
    '{number:$n, merged:$merged, merged_at:(if $merged then "2027-01-15T07:59:00Z" else null end),
      merge_commit_sha:(if $merged then "fedcba9876543210fedcba9876543210fedcba98" else null end), base:{ref:$base}}' \
    >"$MOCK_DIR/pulls/${1//\//__}__$2.json"
}
probe() { printf '%s' "$3" >"$MOCK_DIR/probe/$1-$2"; }
# summary <name> <n> <jq object expression>
summary() { jq -cn "$3" >"$MOCK_DIR/summary/$1-$2.json"; }
# done_evidence <name> <n> <pr>: a passed, merged and closed run with a green gate.
done_evidence() {
  probe "$1" "$2" passed
  summary "$1" "$2" '{status:"completed", finalOutcome:"merged", pr:'"$3"', fullGate:"PASS", fullGateHead:"'"$HEAD40"'",
    mergedAt:"2027-01-15T07:59:00Z", closeResult:"CLOSED"}'
  issue "owner/$1" "$2" CLOSED
  pull "owner/$1" "$3" true
}
# register <name>...: repos owner/<name> at $tmp/repos/<name>, branch main, pane p-<name>.
register() {
  local name entries='[]'
  for name in "$@"; do
    mkdir -p "$tmp/repos/$name"
    entries="$(jq -c --arg r "owner/$name" --arg p "$tmp/repos/$name" --arg pane "p-$name" \
      '. + [{repo:$r, path:$p, branch:"main", pane:$pane}]' <<<"$entries")"
  done
  jq -cn --argjson e "$entries" '{repos:$e}' >"$CLAUDE_ISSUE_SCHEDULER_DIR/repos.json"
}
# enq <name> <n> [extra args]: an open, AUTO-authorized job of owner/<name>; sets job.
enq() {
  local name="$1" n="$2"
  shift 2
  issue "owner/$name" "$n" OPEN
  q enqueue "owner/$name" "$n" --mode AUTO --authorized-by alice "$@"
  want 0
  job="$(val .jobId)"
}
dispatch_mode() { s mode set dispatch --by alice; check 0 '.mode == "dispatch"'; }
# tick_one <name>: one tick; sets id and fence of the dispatch of owner/<name> and ACKs it.
tick_one() {
  s tick
  want 0
  id="$(val '.dispatched[] | select(.repo == "owner/'"$1"'") | .dispatchId')"
  fence="$(val '.dispatched[] | select(.repo == "owner/'"$1"'") | .fence')"
  [[ -n "$id" && -n "$fence" ]] || die "no dispatch of owner/$1: $out"
  s ack "$id" --fence "$fence" --run-id "run-$fence"
  check 0 '.state == "acked"'
}
# One logical transition: exactly one finished/isolated event of the dispatch and one
# queue release of the job.
one_transition() { # <event type> <dispatchId> <jobId>
  [[ "$(sev "$1" "$2")" == 1 ]] || die "expected one $1 of $2, got $(sev "$1" "$2")"
  [[ "$(qev released "$3")" == 1 ]] || die "expected one queue release of $3, got $(qev released "$3")"
}

case_syntax() { bash -n "$cont" || die 'bash -n failed'; [[ -x "$cont" ]] || die 'not executable'; }

case_source_inert() {
  local result
  result="$(cd "$tmp" && env -i PATH="$PATH" bash --norc --noprofile -c '
    before_f="$(declare -F | cut -d" " -f3)"; before_v="$(compgen -v)"
    . "$1"
    after_f="$(declare -F | cut -d" " -f3)"; after_v="$(compgen -v)"
    comm -13 <(sort <<<"$before_f") <(sort <<<"$after_f") | grep -vE "^(cont_|sched_)" || true
    comm -13 <(sort <<<"$before_v") <(sort <<<"$after_v") | grep -vE "^(CONT_|SCHED_|before_|after_|BASH_|_$)" || true
    [[ -o errexit ]] && echo errexit-set
    true' _ "$cont")"
  [[ -z "$result" ]] || die "sourcing defined or ran more: $result"
  [[ ! -e "$tmp/repo/.claude" ]] || die 'sourcing created files'
}

case_contract() {
  local md_rules json_rules
  jq -e '.contract == "issue-workflow-factory-scheduler" and .version == 2 and (.states | index("isolated") != null)
    and (.continuation.commands == ["evaluate","complete","reconcile"])
    and ([.continuation.rules_by_decision[][]] | sort) == (.continuation.rules | sort)' "$contract" >/dev/null \
    || die 'contract name, version, states or continuation shape'
  md_rules="$(awk '/^## Continuation/{on=1; next} /^## /{on=0} on' "$contract_md" \
    | sed -nE 's/^\| `([a-z_]+)` \| `(completed|pending|isolate)` \|.*/\1/p')"
  json_rules="$(jq -r '.continuation.rules[]' "$contract" | tr -d '\r')"
  [[ -n "$md_rules" && "$md_rules" == "$json_rules" ]] || die "md rule ids differ: $md_rules / $json_rules"
  grep -q '^Version 2\|version 2' "$contract_md" || die 'md not version 2'
}

case_completion() {
  local first second
  register a
  enq a 1; first="$job"
  dispatch_mode
  tick_one a
  enq a 2; second="$job"
  s tick
  check 0 '.dispatched == []'
  probe a 1 running
  c evaluate "$id"
  check 0 '.decision == "pending" and .reason == "run_active"'
  done_evidence a 1 10
  local before; before="$(logs_snapshot)"
  c evaluate "$id"
  check 0 '.decision == "completed" and .reason == "completed" and .evidence.github.pr.merged == true'
  [[ "$(logs_snapshot)" == "$before" ]] || die 'evaluate wrote an event'
  c complete "$id" --fence "$fence"
  check 0 '.state == "finished" and .decision == "completed" and .transition == true
    and (.pass.dispatched | length) == 1 and .pass.dispatched[0].jobId == "'"$second"'"'
  one_transition dispatch_finished "$id" "$first"
  q show "$first"
  check 0 '.status == "done"'
  [[ "$(sev completion_observed "$id")" == 1 ]] || die 'completion_observed count'
  [[ "$(starts_of a 2)" == 1 && "$(starts_of a 1)" == 1 ]] || die "exec log: $(cat "$MOCK_DIR/exec")"
  s tick
  check 0 '.dispatched == []'
  [[ "$(starts_of a 2)" == 1 ]] || die 'next job dispatched twice'
}

case_duplicate() {
  local first
  register a
  enq a 1; first="$job"
  dispatch_mode
  tick_one a
  enq a 2
  done_evidence a 1 10
  c complete "$id" --fence "$fence" --event-id done-1
  check 0 '.state == "finished" and .transition == true'
  local before; before="$(logs_snapshot)"
  c complete "$id" --fence "$fence" --event-id done-1
  want 0
  [[ "$(logs_snapshot)" == "$before" ]] || die 'same event id replay wrote an event'
  c complete "$id" --fence "$fence" --event-id done-2
  check 0 '.idempotent == true and .decision == "completed"'
  c complete "$id" --fence "$fence"
  check 0 '.idempotent == true'
  [[ "$(logs_snapshot)" == "$before" ]] || die 'duplicate completion wrote an event'
  c reconcile
  check 0 '.completed == 0 and .dispatched == 0'
  # The reconcile records the pending no_run of the next dispatch, nothing for this one.
  [[ "$(sev dispatch_finished)" == 1 && "$(sev completion_observed "$id")" == 1 ]] || die 'reconcile after completion transitioned again'
  one_transition dispatch_finished "$id" "$first"
  [[ "$(starts_of a 2)" == 1 ]] || die 'duplicate completion dispatched again'
}

case_late() {
  local first old_id old_fence before
  register a
  enq a 1; first="$job"
  dispatch_mode
  s tick
  old_id="$(val '.dispatched[0].dispatchId')" old_fence="$(val '.dispatched[0].fence')"
  NOW=$((NOW + 4000))
  s recover
  check 0 '.abandoned == ["'"$old_id"'"]'
  tick_one a
  (( fence > old_fence )) || die 'fence not bumped'
  done_evidence a 1 10
  before="$(logs_snapshot)"
  c complete "$old_id" --fence "$old_fence"
  check 0 '.late == true and .idempotent == true and .state == "abandoned"'
  c complete "$id" --fence "$old_fence"
  check 5 '.error == "conflict" and .reason == "stale_fence"'
  [[ "$(logs_snapshot)" == "$before" ]] || die 'late completion wrote an event'
  [[ "$(sev dispatch_finished)" == 0 ]] || die 'late completion finished a dispatch'
  c complete "$id" --fence "$fence"
  check 0 '.state == "finished"'
  [[ "$(sev dispatch_finished "$id")" == 1 && "$(sev dispatch_finished "$old_id")" == 0 ]] || die 'finish count'
  [[ "$(jq -r --arg j "$first" 'select(.type == "released" and .jobId == $j and .outcome == "done") | .type' \
    "$CLAUDE_ISSUE_QUEUE_DIR/events.jsonl" | grep -c '')" == 1 ]] || die 'queue done count'
}

case_merge_without_close() {
  local first second
  register a
  enq a 1; first="$job"
  dispatch_mode
  tick_one a
  enq a 2; second="$job"
  done_evidence a 1 10
  issue owner/a 1 OPEN
  summary a 1 '{status:"completed", pr:10, fullGate:"PASS", fullGateHead:"'"$HEAD40"'", mergedAt:"2027-01-15T07:59:00Z", closeResult:"OPEN"}'
  c complete "$id" --fence "$fence"
  check 0 '.decision == "pending" and .reason == "close_missing" and .transition == false and .state == "acked"'
  c complete "$id" --fence "$fence"
  check 0 '.decision == "pending" and .transition == false'
  [[ "$(sev completion_observed "$id")" == 1 ]] || die 'pending observed twice'
  s tick
  check 0 '.dispatched == []'
  [[ "$(starts_of a 2)" == 0 ]] || die 'capacity not held while pending'
  [[ "$(qev released "$first")" == 0 ]] || die 'pending released the job'
  issue owner/a 1 CLOSED
  summary a 1 '{status:"completed", pr:10, fullGate:"PASS", fullGateHead:"'"$HEAD40"'", mergedAt:"2027-01-15T07:59:00Z", closeResult:"CLOSED"}'
  c complete "$id" --fence "$fence"
  check 0 '.state == "finished" and .pass.dispatched[0].jobId == "'"$second"'"'
  one_transition dispatch_finished "$id" "$first"
  c complete "$id" --fence "$fence"
  check 0 '.idempotent == true'
  one_transition dispatch_finished "$id" "$first"
}

case_ci_fail() {
  local first other
  register a b
  enq a 1; first="$job"
  dispatch_mode
  tick_one a
  enq b 2; other="$job"
  probe a 1 failed
  summary a 1 '{status:"stopped", finalOutcome:"stopped", pr:10, fullGate:"FAIL", fullGateHead:"'"$HEAD40"'",
    stopReason:"gate_failed", failureClass:"ci"}'
  c complete "$id" --fence "$fence"
  check 0 '.state == "isolated" and .decision == "isolate" and .reason == "run_failed"
    and .evidence.summary.fullGate == "FAIL" and .pass.dispatched[0].jobId == "'"$other"'"'
  one_transition dispatch_isolated "$id" "$first"
  [[ "$(qev held "$first")" == 1 ]] || die 'isolated job not held'
  q show "$first"
  check 0 '.held == true and .status == "queued"'
  s show "$id"
  check 0 '.state == "isolated" and .reason == "run_failed"'
  s finish "$id" --fence "$fence" --outcome done
  want 5
  NOW=$((NOW + 60))
  s tick
  check 0 '.dispatched == []'
  [[ "$(starts_of a 1)" == 1 ]] || die 'isolated job re-dispatched'
  [[ "$(starts_of b 2)" == 1 ]] || die 'other repo job not dispatched exactly once'
  c complete "$id" --fence "$fence"
  check 0 '.idempotent == true and .decision == "isolate"'
  one_transition dispatch_isolated "$id" "$first"
}

case_isolate_rules() {
  local n
  register a b c d
  for n in a b c d; do enq "$n" 1; done
  dispatch_mode
  s tick
  check 0 '(.dispatched | length) == 4'
  probe a 1 cancelled
  probe b 1 passed
  summary b 1 '{status:"completed", pr:11, fullGate:"FAIL", fullGateHead:"'"$HEAD40"'", mergedAt:"2027-01-15T07:59:00Z", closeResult:"CLOSED"}'
  done_evidence c 1 12
  pull owner/c 12 false
  done_evidence d 1 13
  pull owner/d 13 true release
  c reconcile
  check 0 '.isolated == 4 and .completed == 0 and .dispatched == 0'
  s show
  check 0 '[.dispatches[] | select(.state == "isolated") | {repo, reason}] | sort_by(.repo)
    == [{repo:"owner/a",reason:"run_cancelled"},{repo:"owner/b",reason:"gate_failed"},
        {repo:"owner/c",reason:"evidence_mismatch"},{repo:"owner/d",reason:"evidence_mismatch"}]'
  [[ "$(sev dispatch_isolated)" == 4 && "$(sev dispatch_finished)" == 0 ]] || die 'isolation counts'
}

case_halt() {
  local first
  register a b
  enq a 1; first="$job"
  dispatch_mode
  tick_one a
  enq b 2
  probe a 1 failed
  CLAUDE_ISSUE_CONTINUATION_ON_FAILURE=halt c complete "$id" --fence "$fence"
  check 0 '.state == "isolated" and .pass.dispatched == []'
  one_transition dispatch_isolated "$id" "$first"
  s mode show
  check 0 '.mode == "observe" and .by == "continuation"'
  s tick
  check 0 '.dispatched == []'
  [[ "$(starts_of b 2)" == 0 ]] || die 'halt policy dispatched another job'
  CLAUDE_ISSUE_CONTINUATION_ON_FAILURE=bogus c complete "$id" --fence "$fence"
  want 64
}

case_lost_event() {
  local first second res
  register a
  enq a 1; first="$job"
  dispatch_mode
  tick_one a
  enq a 2; second="$job"
  done_evidence a 1 10
  # The completion event was never delivered: nobody called complete.
  c reconcile --event-id rec-1
  check 0 '.completed == 1 and .dispatched == 1 and .pending == 0'
  res="$out"
  one_transition dispatch_finished "$id" "$first"
  [[ "$(starts_of a 2)" == 1 ]] || die 'next job not dispatched once'
  local before; before="$(logs_snapshot)"
  c reconcile --event-id rec-1
  want 0
  [[ "$(jq -cS 'del(.idempotent)' <<<"${out##*$'\n'}")" == "$(jq -cS 'del(.idempotent)' <<<"$res")" ]] || die "replay differs: $out / $res"
  [[ "$(logs_snapshot)" == "$before" ]] || die 'reconcile replay wrote an event'
  probe a 2 running
  c reconcile
  check 0 '.completed == 0 and .pending == 1 and .dispatched == 0'
  one_transition dispatch_finished "$id" "$first"
  [[ "$(starts_of a 2)" == 1 && "$(qev released "$second")" == 0 ]] || die 'reconcile redispatched'
}

case_restart() {
  local ja jb ida idb fa fb
  register a b
  enq a 1; ja="$job"
  enq b 2; jb="$job"
  dispatch_mode
  s tick
  ida="$(val '.dispatched[] | select(.repo == "owner/a") | .dispatchId')" fa="$(val '.dispatched[] | select(.repo == "owner/a") | .fence')"
  idb="$(val '.dispatched[] | select(.repo == "owner/b") | .dispatchId')" fb="$(val '.dispatched[] | select(.repo == "owner/b") | .fence')"
  s ack "$ida" --fence "$fa" --run-id r1; want 0
  s ack "$idb" --fence "$fb" --run-id r2; want 0
  done_evidence a 1 10
  done_evidence b 2 20
  CLAUDE_ISSUE_CONTINUATION_CRASH_AFTER=queue_released c complete "$ida" --fence "$fa"
  want 99
  CLAUDE_ISSUE_CONTINUATION_CRASH_AFTER=completion_observed c complete "$idb" --fence "$fb"
  want 99
  [[ "$(sev dispatch_finished)" == 0 ]] || die 'crash still finished'
  [[ "$(qev released "$ja")" == 1 && "$(qev released "$jb")" == 0 ]] || die 'crash points'
  c reconcile
  check 0 '.completed == 2'
  one_transition dispatch_finished "$ida" "$ja"
  one_transition dispatch_finished "$idb" "$jb"
  q show "$ja"; check 0 '.status == "done"'
  q show "$jb"; check 0 '.status == "done"'
  c reconcile
  check 0 '.completed == 0 and .isolated == 0 and .dispatched == 0'
  one_transition dispatch_finished "$ida" "$ja"
  one_transition dispatch_finished "$idb" "$jb"
  [[ "$(starts_of a 1)" == 1 && "$(starts_of b 2)" == 1 ]] || die 'restart restarted a run'
}

case_authorization() {
  local appr_only unauth approve
  register a b c
  enq a 1
  dispatch_mode
  tick_one a
  issue owner/a 2 OPEN
  q enqueue owner/a 2 --mode AUTO
  want 0; appr_only="$(val .jobId)"
  q authorize "$appr_only" --mode APPROVE --by alice
  want 0
  issue owner/b 3 OPEN
  q enqueue owner/b 3 --mode AUTO
  want 0; unauth="$(val .jobId)"
  issue owner/c 4 OPEN
  q enqueue owner/c 4 --mode APPROVE --authorized-by bob
  want 0; approve="$(val .jobId)"
  NOW=$((NOW + 60))
  done_evidence a 1 10
  c complete "$id" --fence "$fence"
  check 0 '.state == "finished" and [.pass.dispatched[].jobId] == ["'"$approve"'"] and .pass.dispatched[0].mode == "APPROVE"'
  grep -q '^start c 4 APPROVE ' "$MOCK_DIR/exec" || die 'APPROVE start'
  [[ "$(starts_of a 2)" == 0 ]] || die 'APPROVE-authorized job dispatched as AUTO'
  [[ "$(starts_of b 3)" == 0 ]] || die 'unauthorized job dispatched'
  if grep -q ' AUTO ' <(grep -E '^start (a 2|b 3) ' "$MOCK_DIR/exec" || true); then die 'AUTO without AUTO authorization'; fi
  q show "$appr_only"; check 0 '.mode == "AUTO" and .status == "queued"'
  q show "$unauth"; check 0 '.status == "queued"'
}

case_boundaries() {
  register a b
  enq a 1
  enq b 2
  dispatch_mode
  s tick
  want 0
  local ida fa idb fb
  ida="$(val '.dispatched[] | select(.repo == "owner/a") | .dispatchId')" fa="$(val '.dispatched[] | select(.repo == "owner/a") | .fence')"
  idb="$(val '.dispatched[] | select(.repo == "owner/b") | .dispatchId')" fb="$(val '.dispatched[] | select(.repo == "owner/b") | .fence')"
  done_evidence a 1 10
  probe b 2 failed
  : >"$MOCK_DIR/calls"
  c complete "$ida" --fence "$fa"; want 0
  c complete "$idb" --fence "$fb"; want 0
  c reconcile; want 0
  c evaluate "$ida"; want 0
  [[ -s "$MOCK_DIR/calls" ]] || die 'gh stub not called'
  if grep -vE '^api repos/[^ ]+/(issues|pulls)/[0-9]+ --jq ' "$MOCK_DIR/calls" | grep -q .; then
    die "non-GET gh call: $(cat "$MOCK_DIR/calls")"
  fi
  if grep -nE -e '(-X|--method|-f|-F|--field|--raw-field|--input)( |=)' "$MOCK_DIR/calls"; then die 'gh call with a body or method'; fi
  [[ -s "$MOCK_DIR/queue-calls" ]] || die 'queue wrapper not called'
  if grep -nE '^(authorize|unhold|refresh|enqueue|cancel)( |$)' "$MOCK_DIR/queue-calls"; then die 'continuation authorized, unheld or refreshed'; fi
  if grep -nE -e 'gh +(issue|pr|label|release|repo) +(create|edit|close|comment|merge|delete|reopen|lock)' \
    -e 'gh +api +.*(-X|--method) *(POST|PATCH|PUT|DELETE)' -e '\bherdr\b' -e 'execution-ledger' \
    -e 'queue +(authorize|unhold|refresh)' -e 'mode set dispatch' "$cont"; then
    die 'forbidden call in the continuation'
  fi
  if grep -nE -e 'while +(true|:)' -e 'sleep +[0-9]' "$cont"; then die 'polling loop in the continuation'; fi
  [[ -z "$(find "$tmp" \( -name workflow-summary.json -o -name recovery \) -print)" ]] \
    || die "summary or recovery file written: $(find "$tmp" \( -name workflow-summary.json -o -name recovery \) -print)"
  [[ "$(lines exec)" == "$(grep -cE '^start [a-z]+ [0-9]+ (AUTO|APPROVE) p-[a-z]+$' "$MOCK_DIR/exec")" ]] || die 'executor called outside the port'
}

case_fail_closed() {
  local before
  register a
  enq a 1
  dispatch_mode
  tick_one a
  done_evidence a 1 10
  before="$(logs_snapshot)"
  : >"$MOCK_DIR/probe-fail"
  c complete "$id" --fence "$fence"
  check 6 '.error == "probe_unavailable"'
  c evaluate "$id"
  want 6
  rm -f "$MOCK_DIR/probe-fail"
  : >"$MOCK_DIR/summary-fail"
  c complete "$id" --fence "$fence"
  check 6 '.error == "summary_unavailable"'
  rm -f "$MOCK_DIR/summary-fail"
  : >"$MOCK_DIR/gh-fail"
  c complete "$id" --fence "$fence"
  check 6 '.error == "github_unavailable"'
  [[ "$(logs_snapshot)" == "$before" ]] || die 'an evidence failure changed a log'
  rm -f "$MOCK_DIR/gh-fail"
  c complete "$id" --fence "$fence"
  check 0 '.state == "finished"'
  c complete nope --fence 1
  want 64
  c complete "${id%?}x" --fence "$fence"
  [[ "$rc" == 3 || "$rc" == 64 ]] || die "unknown dispatch exit $rc"
}

case_verify() {
  register a b
  enq a 1
  enq b 2
  dispatch_mode
  tick_one a
  done_evidence a 1 10
  c complete "$id" --fence "$fence"; want 0
  probe b 2 failed
  c reconcile; check 0 '.isolated == 1'
  s verify
  check 0 '.ok == true'
  q verify
  want 0
  [[ "$(jq -r '.ok // .valid // true' <<<"${out##*$'\n'}")" != false ]] || die "queue verify: $out"
}

failed=0
case_index=0
case_body() {
  MOCK_DIR="$tmp/mock-$1"
  export MOCK_DIR
  export CLAUDE_ISSUE_QUEUE_DIR="$tmp/queue-$1"
  export CLAUDE_ISSUE_SCHEDULER_DIR="$tmp/sched-$1"
  export REAL_QUEUE="$queue"
  export CLAUDE_ISSUE_SCHEDULER_QUEUE="$tmp/stubs/queue.sh"
  export CLAUDE_ISSUE_SCHEDULER_EXECUTOR=remote-workflow
  export CLAUDE_ISSUE_SCHEDULER_REMOTE_WORKFLOW="$tmp/stubs/executor.sh"
  export CLAUDE_ISSUE_SCHEDULER_PROBE="$tmp/stubs/probe.sh"
  export CLAUDE_ISSUE_CONTINUATION_SUMMARY="$tmp/stubs/summary.sh"
  unset CLAUDE_ISSUE_CONTINUATION_ON_FAILURE CLAUDE_ISSUE_CONTINUATION_CRASH_AFTER
  mkdir -p "$MOCK_DIR/issues" "$MOCK_DIR/pulls" "$MOCK_DIR/probe" "$MOCK_DIR/summary" "$CLAUDE_ISSUE_SCHEDULER_DIR"
  : >"$MOCK_DIR/calls"
  "$2"
}
t() {
  local status=0
  case_index=$((case_index + 1))
  ( case_body "$case_index" "$2" ) || status=$?
  if (( status == 0 )); then
    echo "pass: $1"
  else
    echo "fail: $1"
    failed=1
  fi
}

t 'bash -n and executable' case_syntax
t 'sourcing defines only cont_/CONT_ and sched_/SCHED_ and runs nothing' case_source_inert
t 'contract v2: isolated state, continuation rules match the md rule ids' case_contract
t 'completion: finished, queue done, next authorized job dispatched exactly once' case_completion
t 'duplicate_completion: same and other event id, no second event or dispatch' case_duplicate
t 'late_completion: abandoned dispatch is late, stale fence exit 5, no transition' case_late
t 'merge_without_close: pending, capacity held, then closed and completed once' case_merge_without_close
t 'ci_fail_isolated: isolated, job held, not re-dispatched, other repo dispatched' case_ci_fail
t 'isolate rules: run_cancelled, gate_failed, evidence_mismatch (no merge, other base)' case_isolate_rules
t 'policy halt: isolation sets mode observe, nothing dispatched' case_halt
t 'lost_event_reconcile: reconcile completes a lost event, replay by event id' case_lost_event
t 'restart_after_crash: reconcile yields one dispatch_finished and one queue done' case_restart
t 'APPROVE-authorized job never dispatched as AUTO, unauthorized never dispatched' case_authorization
t 'boundaries: only GET gh api, no authorize/unhold/refresh, no summary or recovery file' case_boundaries
t 'probe, summary or gh failure fails closed with exit 6, logs byte-identical' case_fail_closed
t 'verify of both hash chains passes' case_verify

if (( failed )); then
  echo 'test-factory-continuation: failed' >&2
  exit 1
fi
echo 'test-factory-continuation: all cases passed'
