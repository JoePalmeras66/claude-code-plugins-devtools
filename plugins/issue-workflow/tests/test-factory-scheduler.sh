#!/usr/bin/env bash
# Factory scheduler (scripts/factory-scheduler.sh): ready set, one run per repo,
# parallelism, fairness, health, concurrent dispatchers, crash and lease
# recovery, lost ACK and fencing, idempotent replay, tamper detection and the
# AUTO authorization gate, against a temp git repository, the real issue queue,
# a gh stub that logs every call and answers from fixture files, and executor
# and probe stubs that log every start. No network. Every case runs in its own
# subshell with its own queue, scheduler and mock directories, prints
# "pass: <label>" or "fail: <label>", and any failure makes the file exit
# non-zero. Assertions call die explicitly. The clock comes from
# CLAUDE_ISSUE_SCHEDULER_NOW and CLAUDE_ISSUE_QUEUE_NOW; concurrency waits on
# background pids; there is no sleep and no polling loop.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
sched="$plugin_root/scripts/factory-scheduler.sh"
queue="$plugin_root/scripts/issue-queue.sh"
contract="$plugin_root/factory-scheduler-contract.json"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
tmp="$(fixture_tmpdir factory-scheduler)"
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

# gh stub. Fixtures: $MOCK_DIR/issues/<owner>__<repo>__<n>.json. Every argv
# goes to $MOCK_DIR/calls.
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_DIR/calls"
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
  api\ repos/*)
    path="${2#repos/}"
    name="${path%%/issues/*}"
    file="$MOCK_DIR/issues/${name//\//__}__${path##*/issues/}.json"
    [[ -f "$file" ]] || { echo 'HTTP 404: Not Found' >&2; exit 1; }
    jq -c '{number,title,body,state:(.state | ascii_downcase),locked}' "$file" | jq -r "$filter" ;;
  *) echo 'unexpected gh call' >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

# Executor stub (`start <n> --mode M --pane P`): logs every start to $MOCK_DIR/exec
# as "start <repo dir name> <n> <mode> <pane>"; $MOCK_DIR/exec-fail makes it fail.
cat >"$tmp/stubs/executor.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'start %s %s %s %s\n' "$(basename "$CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO")" "$2" "$4" "$6" >>"$MOCK_DIR/exec"
[[ ! -f "$MOCK_DIR/exec-fail" ]] || exit 1
EOF
# Probe stub (`status <n>`): logs every call to $MOCK_DIR/probes; answers the
# status in $MOCK_DIR/probe/<repo dir name>-<n>, else "none";
# $MOCK_DIR/probe-fail makes it fail.
cat >"$tmp/stubs/probe.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
name="$(basename "$CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO")"
printf 'status %s %s\n' "$name" "$2" >>"$MOCK_DIR/probes"
[[ ! -f "$MOCK_DIR/probe-fail" ]] || exit 1
status=none
[[ ! -f "$MOCK_DIR/probe/$name-$2" ]] || status="$(cat "$MOCK_DIR/probe/$name-$2")"
printf '{"status":"%s"}\n' "$status"
EOF
# Capacity port stub (`admit --repo r --class c`, v3): logs every call to
# $MOCK_DIR/capacity; exits with the code in $MOCK_DIR/capacity-exit-<repo name>,
# else $MOCK_DIR/capacity-exit, else 0. Exit 4 prints a backpressure answer.
cat >"$tmp/stubs/capacity.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_DIR/capacity"
name="${3#owner/}" code=0
if [[ -f "$MOCK_DIR/capacity-exit-$name" ]]; then code="$(cat "$MOCK_DIR/capacity-exit-$name")"
elif [[ -f "$MOCK_DIR/capacity-exit" ]]; then code="$(cat "$MOCK_DIR/capacity-exit")"; fi
if [[ "$code" == 4 ]]; then
  printf '{"error":"backpressure","reason":"cpu","retryAfter":30,"ticket":"t-1"}\n'
elif [[ "$code" == 0 ]]; then
  printf '{"ok":true,"admitted":true}\n'
fi
exit "$code"
EOF

die() { printf '%s\n' "$*" >&2; exit 1; }
NOW=1800000000
# q <args...>: one queue process; s <args...>: one scheduler process. Both set
# rc, out (stdout) and err and use the injected clock $NOW.
q() {
  rc=0
  (cd "$tmp/repo" && CLAUDE_ISSUE_QUEUE_NOW="$NOW" bash "$queue" "$@") >"$MOCK_DIR/out" 2>"$MOCK_DIR/err" || rc=$?
  out="$(tr -d '\r' <"$MOCK_DIR/out")"
  err="$(tr -d '\r' <"$MOCK_DIR/err")"
}
s() {
  rc=0
  (cd "$tmp/repo" && CLAUDE_ISSUE_SCHEDULER_NOW="$NOW" CLAUDE_ISSUE_QUEUE_NOW="$NOW" bash "$sched" "$@") \
    >"$MOCK_DIR/out" 2>"$MOCK_DIR/err" || rc=$?
  out="$(tr -d '\r' <"$MOCK_DIR/out")"
  err="$(tr -d '\r' <"$MOCK_DIR/err")"
}
want() { [[ "$rc" -eq "$1" ]] || die "expected exit $1, got $rc: $out $err"; }
json() { jq -e "$1" <<<"${out##*$'\n'}" >/dev/null || die "json mismatch $1: $out"; }
check() { want "$1"; json "$2"; }
val() { jq -r "$1" <<<"${out##*$'\n'}" | tr -d '\r'; }
# Scheduler events of one type; lines of a mock log.
stype() {
  [[ -f "$CLAUDE_ISSUE_SCHEDULER_DIR/events.jsonl" ]] || { echo 0; return; }
  jq -r --arg t "$1" 'select(.type == $t) | .type' "$CLAUDE_ISSUE_SCHEDULER_DIR/events.jsonl" | grep -c '' || true
}
lines() { if [[ -f "$MOCK_DIR/$1" ]]; then grep -c '' "$MOCK_DIR/$1" || true; else echo 0; fi; }
starts_of() { if [[ -f "$MOCK_DIR/exec" ]]; then grep -c "^start $1 $2 " "$MOCK_DIR/exec" || true; else echo 0; fi; }

# issue <repo> <n> <OPEN|CLOSED>
issue() {
  jq -cn --argjson n "$2" --arg state "$3" \
    '{number:$n,title:"title \($n)",body:"body \($n)",url:"https://example.invalid/\($n)",state:$state,createdAt:"c",labels:[],assignees:[],locked:false}' \
    >"$MOCK_DIR/issues/${1//\//__}__$2.json"
}
# register <name>...: repos owner/<name> at $tmp/repos/<name>, branch main, pane p-<name>.
# A name of the form <name>=<dir> shares the directory <dir>.
register() {
  local spec name dir entries='[]'
  for spec in "$@"; do
    name="${spec%%=*}" dir="${spec#*=}"
    entries="$(jq -c --arg r "owner/$name" --arg p "$tmp/repos/$dir" --arg pane "p-$name" \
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
# settle <dispatchId> <fence>: ACK and finish done.
settle() {
  s ack "$1" --fence "$2" --run-id "run-$2"
  check 0 '.state == "acked"'
  s finish "$1" --fence "$2" --outcome done
  check 0 '.state == "finished" and .outcome == "done"'
}
skipped_reason() { # <jobId> <reason>
  jq -e --arg j "$1" --arg r "$2" 'any(.skipped[]; .jobId == $j and .reason == $r)' <<<"${out##*$'\n'}" >/dev/null \
    || die "no skipped $1 $2: $out"
}

case_syntax() { bash -n "$sched" || die 'bash -n failed'; [[ -x "$sched" ]] || die 'not executable'; }

case_source_inert() {
  local result
  result="$(cd "$tmp" && env -i PATH="$PATH" bash --norc --noprofile -c '
    before_f="$(declare -F | cut -d" " -f3)"; before_v="$(compgen -v)"
    . "$1"
    after_f="$(declare -F | cut -d" " -f3)"; after_v="$(compgen -v)"
    comm -13 <(sort <<<"$before_f") <(sort <<<"$after_f") | grep -v "^sched_" || true
    comm -13 <(sort <<<"$before_v") <(sort <<<"$after_v") | grep -vE "^(SCHED_|before_|after_|BASH_|_$)" || true
    [[ -o errexit ]] && echo errexit-set
    true' _ "$sched")"
  [[ -z "$result" ]] || die "sourcing defined or ran more: $result"
  [[ ! -e "$tmp/repo/.claude" ]] || die 'sourcing created files'
}

case_contract() {
  local md_rules json_rules
  jq -e '.contract == "issue-workflow-factory-scheduler" and .version == 3 and (.states | index("isolated") != null)
    and (.ready_rules.ids | index("capacity_backpressure") != null and index("capacity_unavailable") != null)
    and .ports.capacity.env == "CLAUDE_ISSUE_SCHEDULER_CAPACITY" and .ports.capacity.optional == true
    and any(.module_boundary[]; .owner | startswith("Capacity module"))' \
    "$contract" >/dev/null || die 'contract name, version, isolated state or capacity port'
  grep -q '^version: 3$' "${contract%.json}.md" || die 'md not version 3'
  grep -q '^| `capacity_backpressure` |' "${contract%.json}.md" || die 'md lacks capacity_backpressure'
  grep -q '^| `capacity_unavailable` |' "${contract%.json}.md" || die 'md lacks capacity_unavailable'
  grep -q '^| Resource budgets .*| Capacity module ' "${contract%.json}.md" || die 'md lacks the Capacity boundary row'
  head -n 2 "$sched" | grep -q 'version 3$' || die 'scheduler header not version 3'
  md_rules="$(awk '/^## Continuation/{on=1; next} /^## /{on=0} on' "${contract%.json}.md" \
    | sed -nE 's/^\| `([a-z_]+)` \| `(completed|pending|isolate)` \|.*/\1/p')"
  json_rules="$(jq -r '.continuation.rules[]' "$contract" | tr -d '\r')"
  [[ -n "$md_rules" && "$md_rules" == "$json_rules" ]] || die "continuation rule ids differ: $md_rules / $json_rules"
}

case_mode_observe() {
  register a
  enq a 1
  s mode show
  check 0 '.mode == "observe"'
  s tick
  check 0 '.mode == "observe" and .dispatched == [] and (.planned | length) == 1 and .planned[0].issue == 1'
  [[ "$(lines exec)" == 0 ]] || die 'observe mode started a run'
  [[ "$(stype dispatch_started)" == 0 ]] || die 'observe mode recorded a dispatch'
  s on-event queue
  check 0 '.mode == "observe" and .dispatched == []'
  [[ "$(lines exec)" == 0 ]] || die 'observe on-event started a run'
  dispatch_mode
  s mode set observe --by alice
  check 0 '.mode == "observe"'
  s tick
  check 0 '.dispatched == []'
  [[ "$(lines exec)" == 0 ]] || die 'mode set back to observe still started a run'
  s mode show
  check 0 '.mode == "observe" and .by == "alice"'
}

case_ready_reasons() {
  local unreg dep unauth busy conflict before
  register a b c d=a
  enq a 1
  dispatch_mode
  s tick
  check 0 '(.dispatched | length) == 1'
  issue owner/zz 2 OPEN
  q enqueue owner/zz 2 --mode AUTO --authorized-by alice
  want 0; unreg="$(val .jobId)"
  issue owner/lib 9 OPEN
  enq b 3 --depends owner/lib#9; dep="$job"
  issue owner/c 4 OPEN
  q enqueue owner/c 4 --mode AUTO
  want 0; unauth="$(val .jobId)"
  enq c 5; busy="$job"
  mkdir -p "$MOCK_DIR/probe"
  printf 'running' >"$MOCK_DIR/probe/c-5"
  enq d 6; conflict="$job"
  before="$(grep -c '' "$CLAUDE_ISSUE_SCHEDULER_DIR/events.jsonl")"
  s ready
  check 0 '.mode == "dispatch" and .health == "unavailable" and .candidates == []'
  skipped_reason "$unreg" repo_unregistered
  skipped_reason "$dep" dependency_open
  skipped_reason "$unauth" unauthorized
  skipped_reason "$busy" repo_busy
  skipped_reason "$conflict" branch_conflict
  [[ "$(grep -c '' "$CLAUDE_ISSUE_SCHEDULER_DIR/events.jsonl")" == "$before" ]] || die 'ready recorded an event'
  rm -f "$MOCK_DIR/probe/c-5"
  : >"$MOCK_DIR/probe-fail"
  s ready
  check 0 '.candidates == []'
  skipped_reason "$busy" probe_unavailable
  [[ "$(lines exec)" == 1 ]] || die 'ready started a run'
}

case_one_per_repo() {
  local first second id fence
  register a
  enq a 1; first="$job"
  enq a 2; second="$job"
  dispatch_mode
  s tick
  check 0 '(.dispatched | length) == 1'
  id="$(val '.dispatched[0].dispatchId')" fence="$(val '.dispatched[0].fence')"
  json '.dispatched[0].state == "started"'
  [[ "$(val '.dispatched[0].jobId')" == "$first" || "$(val '.dispatched[0].jobId')" == "$second" ]] || die 'unknown job'
  [[ "$(val '.dispatched[0].jobId')" == "$first" ]] && job="$second" || job="$first"
  skipped_reason "$job" repo_busy
  NOW=$((NOW + 60))
  s tick
  check 0 '.dispatched == []'
  skipped_reason "$job" repo_busy
  [[ "$(lines exec)" == 1 ]] || die 'second run in the same repo'
  settle "$id" "$fence"
  NOW=$((NOW + 60))
  s tick
  check 0 '(.dispatched | length) == 1'
  [[ "$(val '.dispatched[0].jobId')" == "$job" ]] || die 'second job not dispatched after finish'
  [[ "$(lines exec)" == 2 && "$(starts_of a 1)" == 1 && "$(starts_of a 2)" == 1 ]] || die "exec log: $(cat "$MOCK_DIR/exec")"
}

case_six_repos() {
  local n
  register a b c d e f g
  for n in a b c d e f g; do enq "$n" 11; done
  dispatch_mode
  s tick
  check 0 '(.dispatched | length) == 6 and ([.dispatched[].repo] | unique | length) == 6'
  json '[.skipped[] | select(.reason == "global_capacity")] | length == 1'
  json '[.skipped[] | select(.reason == "global_capacity")][0].repo == "owner/g"'
  [[ "$(lines exec)" == 6 ]] || die 'six runs not started'
  for n in a b c d e f; do
    [[ "$(starts_of "$n" 11)" == 1 ]] || die "repo $n started $(starts_of "$n" 11) times"
    grep -q "^start $n 11 AUTO p-$n\$" "$MOCK_DIR/exec" || die "repo $n start line"
  done
  [[ "$(starts_of g 11)" == 0 ]] || die 'capacity exceeded'
}

case_global_capacity() {
  register a b c
  enq a 1; enq b 2; enq c 3
  dispatch_mode
  CLAUDE_ISSUE_SCHEDULER_MAX_ACTIVE=2 s tick
  check 0 '(.dispatched | length) == 2 and ([.skipped[] | select(.reason == "global_capacity")] | length) == 1'
  CLAUDE_ISSUE_SCHEDULER_MAX_ACTIVE=2 s tick
  check 0 '.dispatched == []'
  [[ "$(lines exec)" == 2 ]] || die 'capacity exceeded'
}

case_same_issue_two_repos() {
  local ja jb
  register a b
  enq a 7; ja="$job"
  enq b 7; jb="$job"
  [[ "$ja" != "$jb" ]] || die 'same jobId for two repos'
  dispatch_mode
  s tick
  check 0 '(.dispatched | length) == 2 and ([.dispatched[].dispatchId] | unique | length) == 2'
  jq -e --arg a "$ja" --arg b "$jb" '([.dispatched[].jobId] | sort) == ([$a, $b] | sort) and all(.dispatched[]; .issue == 7)' \
    <<<"$out" >/dev/null || die "dispatched: $out"
  [[ "$(starts_of a 7)" == 1 && "$(starts_of b 7)" == 1 ]] || die "exec log: $(cat "$MOCK_DIR/exec")"
}

case_blocked_dependency() {
  local dep
  register a
  issue owner/lib 9 OPEN
  enq a 1 --depends owner/lib#9; dep="$job"
  dispatch_mode
  s tick
  check 0 '.dispatched == []'
  skipped_reason "$dep" dependency_open
  [[ "$(lines exec)" == 0 ]] || die 'blocked job started'
  issue owner/lib 9 CLOSED
  NOW=$((NOW + 60))
  s tick
  check 0 '(.dispatched | length) == 1'
  [[ "$(val '.dispatched[0].jobId')" == "$dep" ]] || die 'unblocked job not dispatched'
}

case_health() {
  local ja jb
  register a b
  enq a 1; ja="$job"
  enq b 2; jb="$job"
  printf '{"state":"closed","repos":{"owner/b":{"state":"open"}}}\n' >"$MOCK_DIR/health.json"
  export CLAUDE_ISSUE_SCHEDULER_HEALTH_FILE="$MOCK_DIR/health.json"
  s ready
  check 0 '.health == "closed" and [.candidates[].jobId] == ["'"$ja"'"]'
  skipped_reason "$jb" unhealthy
  printf '{"state":"open"}\n' >"$MOCK_DIR/health.json"
  s ready
  check 0 '.candidates == []'
  skipped_reason "$ja" unhealthy
  skipped_reason "$jb" unhealthy
  printf 'not json' >"$MOCK_DIR/health.json"
  s ready
  check 0 '.health == "open" and .candidates == []'
  printf '{"state":"closed","repos":{"owner/b":{"state":"open"}}}\n' >"$MOCK_DIR/health.json"
  dispatch_mode
  s tick
  check 0 '[.dispatched[].jobId] == ["'"$ja"'"]'
  [[ "$(starts_of a 1)" == 1 && "$(starts_of b 2)" == 0 ]] || die 'unhealthy repo started'
  rm -f "$MOCK_DIR/health.json"
  s ready
  check 0 '.health == "unavailable" and [.candidates[].jobId] == ["'"$jb"'"]'
}

case_fairness() {
  local jc ja jb id fence
  export CLAUDE_ISSUE_SCHEDULER_MAX_ACTIVE=1
  register a b c
  enq a 1 --priority P2; ja="$job"
  enq b 2 --priority P2; jb="$job"
  enq c 3 --priority P0; jc="$job"
  dispatch_mode
  s tick
  check 0 '[.dispatched[].jobId] == ["'"$jc"'"]'
  skipped_reason "$ja" global_capacity
  id="$(val '.dispatched[0].dispatchId')" fence="$(val '.dispatched[0].fence')"
  settle "$id" "$fence"
  NOW=$((NOW + 10))
  s tick
  check 0 '[.dispatched[].jobId] == ["'"$ja"'"]'
  id="$(val '.dispatched[0].dispatchId')" fence="$(val '.dispatched[0].fence')"
  settle "$id" "$fence"
  enq a 4 --priority P2
  NOW=$((NOW + 10))
  s tick
  check 0 '[.dispatched[].jobId] == ["'"$jb"'"]'
  skipped_reason "$job" global_capacity
}

case_concurrent() {
  local n=4 i pids=() code name
  export CLAUDE_ISSUE_FENCE_LOCK_SECONDS=120
  register a b c
  enq a 1; enq b 2; enq c 3
  dispatch_mode
  for ((i = 0; i < n; i++)); do
    (cd "$tmp/repo" && CLAUDE_ISSUE_SCHEDULER_NOW="$NOW" CLAUDE_ISSUE_QUEUE_NOW="$NOW" bash "$sched" tick --by "w$i") \
      >"$MOCK_DIR/t$i.out" 2>&1 &
    pids+=("$!")
  done
  for ((i = 0; i < n; i++)); do
    code=0
    wait "${pids[$i]}" || code=$?
    (( code == 0 )) || die "tick $i exit $code: $(cat "$MOCK_DIR/t$i.out")"
  done
  [[ "$(lines exec)" == 3 ]] || die "exec log: $(cat "$MOCK_DIR/exec")"
  for name in 'a 1' 'b 2' 'c 3'; do
    [[ "$(starts_of ${name% *} ${name#* })" == 1 ]] || die "job $name not started exactly once"
  done
  [[ "$(stype dispatch_started)" == 3 && "$(stype dispatch_handed_off)" == 3 ]] || die 'dispatch events'
  [[ "$(jq -s '[.[].dispatched | length] | add' "$MOCK_DIR"/t*.out | tr -d '\r')" == 3 ]] || die 'dispatched results'
  s verify
  check 0 '.ok == true'
  q verify
  want 0
}

case_crash_before_ack() {
  local ida idb fa fb
  register a b
  enq a 1; enq b 2
  dispatch_mode
  CLAUDE_ISSUE_SCHEDULER_CRASH_AFTER=dispatch_started s tick
  want 99
  [[ "$(lines exec)" == 0 ]] || die 'executor called before crash'
  s show
  want 0
  ida="$(val '.dispatches[] | select(.repo == "owner/a") | .dispatchId')"
  idb="$(val '.dispatches[] | select(.repo == "owner/b") | .dispatchId')"
  fa="$(val '.dispatches[] | select(.repo == "owner/a") | .fence')"
  fb="$(val '.dispatches[] | select(.repo == "owner/b") | .fence')"
  json 'all(.dispatches[]; .state == "dispatching")'
  # Probe present for a (the run started before the crash), absent for b.
  mkdir -p "$MOCK_DIR/probe"
  printf 'running' >"$MOCK_DIR/probe/a-1"
  s recover
  check 0 '.recovered == ["'"$ida"'"] and .abandoned == []'
  s show "$ida"
  check 0 '.state == "acked" and .ackedBy == "recover"'
  s show "$idb"
  check 0 '.state == "dispatching"'
  s tick
  check 0 '.dispatched == []'
  [[ "$(lines exec)" == 0 ]] || die 'adopted run restarted'
  # b: absent and its lease expired: abandoned, requeued, one new start.
  NOW=$((NOW + 4000))
  s recover
  check 0 '.abandoned == ["'"$idb"'"] and .recovered == []'
  s show "$idb"
  check 0 '.state == "abandoned" and .reason == "lease_expired"'
  s tick
  check 0 '(.dispatched | length) == 1 and .dispatched[0].repo == "owner/b"'
  (( $(val '.dispatched[0].fence') > fa && $(val '.dispatched[0].fence') > fb )) || die 'fence not bumped'
  [[ "$(lines exec)" == 1 && "$(starts_of b 2)" == 1 && "$(starts_of a 1)" == 0 ]] || die "exec log: $(cat "$MOCK_DIR/exec")"
}

case_handoff_grace() {
  local id
  register a
  enq a 1
  dispatch_mode
  CLAUDE_ISSUE_SCHEDULER_CRASH_AFTER=dispatch_started s tick
  want 99
  s show
  id="$(val '.dispatches[] | .dispatchId')"
  s recover
  check 0 '.abandoned == [] and .recovered == []'
  NOW=$((NOW + 301))
  s recover
  check 0 '.abandoned == ["'"$id"'"]'
  s show "$id"
  check 0 '.state == "abandoned" and .reason == "handoff_lost"'
  : >"$MOCK_DIR/probe-fail"
  CLAUDE_ISSUE_SCHEDULER_CRASH_AFTER=dispatch_started s tick
  want 0
  [[ "$(lines exec)" == 0 ]] || die 'probe unavailable still started a run'
}

case_lease_recovery() {
  local id fence id2 fence2
  register a
  enq a 1
  dispatch_mode
  s tick
  check 0 '(.dispatched | length) == 1'
  id="$(val '.dispatched[0].dispatchId')" fence="$(val '.dispatched[0].fence')"
  s heartbeat "$id" --fence "$fence"
  check 0 '.fenceValid == true and .state == "started"'
  NOW=$((NOW + 4000))
  s recover
  check 0 '.abandoned == ["'"$id"'"]'
  s tick
  check 0 '(.dispatched | length) == 1'
  id2="$(val '.dispatched[0].dispatchId')" fence2="$(val '.dispatched[0].fence')"
  (( fence2 > fence )) && [[ "$id2" != "$id" ]] || die 'fence not bumped'
  [[ "$(starts_of a 1)" == 2 ]] || die 'not exactly one new start'
  s ack "$id2" --fence "$fence"
  check 5 '.error == "conflict" and .reason == "stale_fence"'
  s ack "$id" --fence "$fence"
  check 5 '.error == "conflict" and .reason == "invalid_transition"'
  s heartbeat "$id2" --fence "$fence"
  check 5 '.fenceValid == false'
  settle "$id2" "$fence2"
}

case_lost_ack() {
  local id fence
  register a
  enq a 1
  dispatch_mode
  s tick
  check 0 '(.dispatched | length) == 1'
  id="$(val '.dispatched[0].dispatchId')" fence="$(val '.dispatched[0].fence')"
  # The run started but its ACK was lost: the probe sees it.
  mkdir -p "$MOCK_DIR/probe"
  printf 'running' >"$MOCK_DIR/probe/a-1"
  s recover
  check 0 '.recovered == ["'"$id"'"]'
  s show "$id"
  check 0 '.state == "acked" and .probe == "running"'
  s ack "$id" --fence "$((fence + 1))"
  check 5 '.error == "conflict" and .reason == "stale_fence"'
  s finish "$id" --fence "$((fence + 1))" --outcome done
  check 5 '.reason == "stale_fence"'
  s ack "$id" --fence "$fence"
  check 0 '.idempotent == true'
  s finish "$id" --fence "$fence" --outcome done
  check 0 '.state == "finished"'
  [[ "$(starts_of a 1)" == 1 ]] || die 'lost ACK restarted the run'
}

case_idempotent() {
  local id fence count
  register a b
  enq a 1
  dispatch_mode
  s on-event queue --event-id ev-1
  check 0 '(.dispatched | length) == 1 and .idempotent == false'
  id="$(val '.dispatched[0].dispatchId')" fence="$(val '.dispatched[0].fence')"
  s on-event queue --event-id ev-1
  check 0 '.idempotent == true'
  s on-event other --event-id ev-1
  check 5 '.reason == "event_id_mismatch"'
  s on-event queue --queue-seq 0
  check 0 '.idempotent == true and .dispatched == []'
  [[ "$(lines exec)" == 1 ]] || die 'replay started a run'
  s ack "$id" --fence "$fence" --run-id r1 --event-id ack-1
  check 0 '.state == "acked" and .idempotent == false'
  count="$(stype dispatch_acked)"
  s ack "$id" --fence "$fence" --run-id r1 --event-id ack-1
  check 0 '.idempotent == true'
  s ack "$id" --fence "$fence" --run-id r2 --event-id ack-1
  check 5 '.reason == "event_id_mismatch"'
  [[ "$(stype dispatch_acked)" == "$count" ]] || die 'replayed ack recorded again'
  s mode set dispatch --by alice --event-id m-1
  check 0 '.idempotent == false'
  s mode set dispatch --by alice --event-id m-1
  check 0 '.idempotent == true'
  s mode set observe --by alice --event-id m-1
  check 5 '.reason == "event_id_mismatch"'
  s finish "$id" --fence "$fence" --outcome done
  want 0
  s finish "$id" --fence "$fence" --outcome done
  check 0 '.idempotent == true'
}

case_tamper() {
  local events
  register a
  enq a 1
  dispatch_mode
  s tick
  want 0
  s verify
  check 0 '.ok == true'
  events="$(val .seq)"
  s log
  want 0
  [[ "$(grep -c '' <<<"$out")" == "$events" ]] || die 'log does not print the history'
  jq -e -s '.[0].type == "mode_set" and .[0].prevHash == "genesis" and any(.[]; .type == "dispatch_started")' \
    <<<"$out" >/dev/null || die "log: $out"
  sed -i 's/"by":"alice"/"by":"mallory"/' "$CLAUDE_ISSUE_SCHEDULER_DIR/events.jsonl"
  s verify
  check 7 '.ok == false and .reason == "hash_mismatch"'
  s tick
  check 7 '.error == "scheduler_corrupt"'
  s show
  want 7
  [[ "$(lines exec)" == 1 ]] || die 'corrupt log started a run'
}

case_no_mutation() {
  local id fence
  register a
  enq a 1
  dispatch_mode
  s tick
  id="$(val '.dispatched[0].dispatchId')" fence="$(val '.dispatched[0].fence')"
  settle "$id" "$fence"
  s recover
  want 0
  [[ -s "$MOCK_DIR/calls" ]] || die 'gh stub not called'
  if grep -vE '^(issue view |api repos/)' "$MOCK_DIR/calls" | grep -q .; then die "non-read gh call: $(cat "$MOCK_DIR/calls")"; fi
  if grep -nE -e '(-X|--method) *(POST|PATCH|PUT|DELETE)' -e ' (create|edit|close|comment|merge|delete|reopen|lock)( |$)' "$MOCK_DIR/calls"; then
    die 'mutating gh call'
  fi
  if grep -nE -e 'gh +(issue|pr|label|release|repo) +(create|edit|close|comment|merge|delete|reopen|lock)' \
    -e 'gh +api +.*(-X|--method) *(POST|PATCH|PUT|DELETE)' "$sched"; then
    die 'mutating gh verb in the scheduler'
  fi
  if grep -nE -e 'while +(true|:)' -e 'sleep +[0-9]' "$sched"; then die 'polling loop in the scheduler'; fi
}

case_auto_authorization() {
  local auto appr
  register a b
  issue owner/a 1 OPEN
  q enqueue owner/a 1 --mode AUTO
  want 0; auto="$(val .jobId)"
  issue owner/b 2 OPEN
  q enqueue owner/b 2 --mode APPROVE --authorized-by bob
  want 0; appr="$(val .jobId)"
  dispatch_mode
  s tick
  check 0 '[.dispatched[].jobId] == ["'"$appr"'"] and .dispatched[0].mode == "APPROVE"'
  skipped_reason "$auto" unauthorized
  [[ "$(starts_of b 2)" == 1 ]] && grep -q '^start b 2 APPROVE ' "$MOCK_DIR/exec" || die 'APPROVE start'
  q authorize "$auto" --mode APPROVE --by alice
  want 0
  NOW=$((NOW + 60))
  s tick
  check 0 '.dispatched == []'
  skipped_reason "$auto" unauthorized
  [[ "$(starts_of a 1)" == 0 ]] || die 'AUTO started without AUTO authorization'
  q authorize "$auto" --mode AUTO --by alice
  want 0
  NOW=$((NOW + 60))
  s tick
  check 0 '[.dispatched[].jobId] == ["'"$auto"'"] and .dispatched[0].mode == "AUTO"'
  grep -q '^start a 1 AUTO ' "$MOCK_DIR/exec" || die 'AUTO start'
}

case_executor_failure() {
  local id
  register a
  enq a 1
  dispatch_mode
  : >"$MOCK_DIR/exec-fail"
  s tick
  check 0 '.dispatched == [] and any(.skipped[]; .reason == "executor_failed")'
  s show
  id="$(val '.dispatches[] | .dispatchId')"
  s show "$id"
  check 0 '.state == "abandoned" and .reason == "executor_failed"'
  rm -f "$MOCK_DIR/exec-fail"
  NOW=$((NOW + 60))
  s tick
  check 0 '(.dispatched | length) == 1'
  [[ "$(starts_of a 1)" == 2 ]] || die 'executor retry'
}

# v2 fold: dispatch_isolated (written by the continuation) frees capacity and a
# finish on an isolated dispatch is exit 5.
case_isolated_fold() {
  local id fence
  register a
  mkdir -p "$tmp/repos/a" "$MOCK_DIR/probe"
  printf '#!/usr/bin/env bash\nexit 3\n' >"$MOCK_DIR/summary.sh"
  enq a 1
  dispatch_mode
  s tick
  id="$(val '.dispatched[0].dispatchId')" fence="$(val '.dispatched[0].fence')"
  s ack "$id" --fence "$fence" --run-id "run-$fence"
  check 0 '.state == "acked"'
  printf 'failed' >"$MOCK_DIR/probe/a-1"
  rc=0
  (cd "$tmp/repo" && CLAUDE_ISSUE_SCHEDULER_NOW="$NOW" CLAUDE_ISSUE_QUEUE_NOW="$NOW" \
    CLAUDE_ISSUE_CONTINUATION_SUMMARY="$MOCK_DIR/summary.sh" bash "$plugin_root/scripts/factory-continuation.sh" \
    complete "$id" --fence "$fence") >"$MOCK_DIR/out" 2>"$MOCK_DIR/err" || rc=$?
  out="$(tr -d '\r' <"$MOCK_DIR/out")"
  check 0 '.state == "isolated" and .reason == "run_failed"'
  [[ "$(stype dispatch_isolated)" == 1 ]] || die 'no dispatch_isolated event'
  s show "$id"
  check 0 '.state == "isolated" and .reason == "run_failed"'
  s finish "$id" --fence "$fence" --outcome done
  check 5 '.error == "conflict" and .reason == "invalid_transition"'
  enq a 2
  s tick
  check 0 '(.dispatched | length) == 1 and .dispatched[0].issue == 2'
  [[ "$(starts_of a 1)" == 1 && "$(starts_of a 2)" == 1 ]] || die "exec log: $(cat "$MOCK_DIR/exec")"
  s verify
  check 0 '.ok == true'
}

failed=0
case_index=0
# v3 capacity port, unset: no port call, ready set as in v2; an admitting port
# leaves the same ready set.
case_capacity_unset() {
  local unset_ready
  register a b
  enq a 1; enq b 2
  dispatch_mode
  s ready
  check 0 '(.candidates | length) == 2 and ([.skipped[] | select(.reason | startswith("capacity_"))] | length) == 0'
  unset_ready="$(jq -cS '{candidates, skipped}' <<<"${out##*$'\n'}")"
  [[ "$(lines capacity)" == 0 ]] || die 'port unset but called'
  CLAUDE_ISSUE_SCHEDULER_CAPACITY="$tmp/stubs/capacity.sh" s ready
  want 0
  [[ "$(jq -cS '{candidates, skipped}' <<<"${out##*$'\n'}")" == "$unset_ready" ]] || die "admitting port changed the ready set: $out"
  [[ "$(lines capacity)" == 2 ]] || die 'port not called once per candidate'
  grep -qx 'admit --repo owner/a --class build' "$MOCK_DIR/capacity" || die "port call shape: $(cat "$MOCK_DIR/capacity")"
  s tick
  check 0 '(.dispatched | length) == 2'
  [[ "$(lines capacity)" == 2 ]] || die 'port unset but called by tick'
}

# v3 capacity port answering exit 4: capacity_backpressure, nothing claimed or started.
case_capacity_backpressure() {
  local ja before
  export CLAUDE_ISSUE_SCHEDULER_CAPACITY="$tmp/stubs/capacity.sh"
  register a
  enq a 1; ja="$job"
  dispatch_mode
  printf 4 >"$MOCK_DIR/capacity-exit"
  before="$(grep -c '' "$CLAUDE_ISSUE_SCHEDULER_DIR/events.jsonl")"
  s tick
  check 0 '.dispatched == []'
  skipped_reason "$ja" capacity_backpressure
  [[ "$(stype dispatch_started)" == 0 ]] || die 'dispatch_started under backpressure'
  [[ "$(lines exec)" == 0 ]] || die 'run started under backpressure'
  q ready
  want 0
  jq -e --arg j "$ja" 'any(.ready[]; .jobId == $j)' <<<"${out##*$'\n'}" >/dev/null || die "job claimed under backpressure: $out"
  (( "$(grep -c '' "$CLAUDE_ISSUE_SCHEDULER_DIR/events.jsonl")" <= before + 1 )) || die 'unexpected events under backpressure'
  rm -f "$MOCK_DIR/capacity-exit"
  NOW=$((NOW + 10))
  s tick
  check 0 '[.dispatched[].jobId] == ["'"$ja"'"]'
}

# v3 capacity port failure: capacity_unavailable for that candidate only (fail closed).
case_capacity_unavailable() {
  local ja jb
  export CLAUDE_ISSUE_SCHEDULER_CAPACITY="$tmp/stubs/capacity.sh"
  register a b
  enq a 1; ja="$job"
  enq b 2; jb="$job"
  dispatch_mode
  printf 1 >"$MOCK_DIR/capacity-exit-a"
  s tick
  check 0 '[.dispatched[].jobId] == ["'"$jb"'"]'
  skipped_reason "$ja" capacity_unavailable
  [[ "$(starts_of a 1)" == 0 ]] || die 'failing port still started a'
  CLAUDE_ISSUE_SCHEDULER_CAPACITY="$tmp/stubs/missing-capacity.sh" s ready
  check 0 '.candidates == []'
  skipped_reason "$ja" capacity_unavailable
}

case_body() {
  MOCK_DIR="$tmp/mock-$1"
  export MOCK_DIR
  unset CLAUDE_ISSUE_SCHEDULER_CAPACITY
  export CLAUDE_ISSUE_QUEUE_DIR="$tmp/queue-$1"
  export CLAUDE_ISSUE_SCHEDULER_DIR="$tmp/sched-$1"
  export CLAUDE_ISSUE_SCHEDULER_QUEUE="$queue"
  export CLAUDE_ISSUE_SCHEDULER_EXECUTOR=remote-workflow
  export CLAUDE_ISSUE_SCHEDULER_REMOTE_WORKFLOW="$tmp/stubs/executor.sh"
  export CLAUDE_ISSUE_SCHEDULER_PROBE="$tmp/stubs/probe.sh"
  mkdir -p "$MOCK_DIR/issues" "$CLAUDE_ISSUE_SCHEDULER_DIR"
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
t 'sourcing runs nothing' case_source_inert
t 'contract JSON valid and version 3 (capacity port, rule ids, boundary row), isolated state, continuation rules match the md' case_contract
t 'mode default observe starts nothing' case_mode_observe
t 'ready-set reasons (unregistered, dependency, unauthorized, busy, branch conflict, probe unavailable), read only' case_ready_reasons
t 'one active run per repo with two queued jobs in the same repo' case_one_per_repo
t 'six-repo parallel dispatch, seventh repo over global capacity' case_six_repos
t 'global capacity limit' case_global_capacity
t 'same issue number in two repos dispatched independently' case_same_issue_two_repos
t 'blocked dependency not dispatched until closed' case_blocked_dependency
t 'unhealthy repo skipped, unreadable health fails closed' case_health
t 'fairness order: priority, least recently dispatched repo, repoId' case_fairness
t 'concurrent dispatchers start each job exactly once' case_concurrent
t 'crash after dispatch_started before ACK: recover with probe present and absent' case_crash_before_ack
t 'crash before hand-off: abandoned after the hand-off grace, probe unavailable starts nothing' case_handoff_grace
t 'lease recovery after expiry: fence bumped, single new start, stale fence rejected' case_lease_recovery
t 'lost ACK adopted from probe, late stale-fence ACK rejected' case_lost_ack
t 'idempotent on-event, ack and mode replay; payload conflict exit 5' case_idempotent
t 'verify detects a tampered event, log prints the history' case_tamper
t 'no mutating gh call, no polling loop' case_no_mutation
t 'AUTO never dispatched without AUTO authorization' case_auto_authorization
t 'executor failure abandons and requeues' case_executor_failure
t 'dispatch_isolated frees capacity, finish on isolated is exit 5' case_isolated_fold
t 'capacity port unset: unchanged ready set, no port call (v2 behaviour)' case_capacity_unset
t 'capacity port backpressure: capacity_backpressure skip, nothing claimed' case_capacity_backpressure
t 'capacity port failure: capacity_unavailable for that candidate only' case_capacity_unavailable

if (( failed )); then
  echo 'test-factory-scheduler: failed' >&2
  exit 1
fi
echo 'test-factory-scheduler: all cases passed'
