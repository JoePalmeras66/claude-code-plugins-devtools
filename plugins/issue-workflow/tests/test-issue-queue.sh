#!/usr/bin/env bash
# Issue queue (scripts/issue-queue.sh): core, admission, claim lifecycle,
# recovery and audit cases against a temp git repository and a gh stub that
# logs every call and answers from fixture files. No network. Every case runs
# in its own subshell with its own queue directory, prints "pass: <label>" or
# "fail: <label>", and any failure makes the file exit non-zero. Assertions
# call die explicitly; a case never relies on errexit. Concurrency waits on
# background pids; the clock comes from CLAUDE_ISSUE_QUEUE_NOW.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
queue="$plugin_root/scripts/issue-queue.sh"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
tmp="$(fixture_tmpdir issue-queue)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/repo"
: >"$tmp/gitconfig"
: >"$tmp/excludes"
export GIT_CONFIG_GLOBAL="$tmp/gitconfig"
export GIT_CONFIG_COUNT=2
export GIT_CONFIG_KEY_0=core.autocrlf GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=core.excludesfile GIT_CONFIG_VALUE_1="$tmp/excludes"
export CLAUDE_ISSUE_QUEUE_NOW=1800000000
git -C "$tmp/repo" init -q -b main
git -C "$tmp/repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init

# Fixtures: $MOCK_DIR/issues/<owner>__<repo>__<n>.json; $MOCK_DIR/fail-all
# makes every call fail. Every argv goes to $MOCK_DIR/calls.
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_DIR/calls"
[[ ! -f "$MOCK_DIR/fail-all" ]] || { echo 'temporary failure' >&2; exit 1; }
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
    jq -r "$filter" "$file" ;;
  api\ repos/*)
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

die() { printf '%s\n' "$*" >&2; exit 1; }
# run <args...>: one queue process; sets rc, out (stdout) and err.
run() {
  rc=0
  (cd "$tmp/repo" && bash "$queue" "$@") >"$MOCK_DIR/out" 2>"$MOCK_DIR/err" || rc=$?
  out="$(tr -d '\r' <"$MOCK_DIR/out")"
  err="$(tr -d '\r' <"$MOCK_DIR/err")"
}
want() { [[ "$rc" -eq "$1" ]] || die "expected exit $1, got $rc: $out $err"; }
json() { jq -e "$1" <<<"${out##*$'\n'}" >/dev/null || die "json mismatch $1: $out"; }
check() { want "$1"; json "$2"; }
val() { jq -r "$1" <<<"${out##*$'\n'}" | tr -d '\r'; }
events() { if [[ -f "$CLAUDE_ISSUE_QUEUE_DIR/events.jsonl" ]]; then grep -c '' "$CLAUDE_ISSUE_QUEUE_DIR/events.jsonl"; else echo 0; fi; }
count_type() { jq -r --arg t "$1" 'select(.type == $t) | .type' "$CLAUDE_ISSUE_QUEUE_DIR/events.jsonl" | grep -c '' || true; }

# issue <repo> <n> <OPEN|CLOSED> [title] [body] [locked]
issue() {
  jq -cn --argjson n "$2" --arg state "$3" --arg title "${4:-title $2}" --arg body "${5:-body $2}" \
    --argjson locked "${6:-false}" \
    '{number:$n,title:$title,body:$body,url:"https://example.invalid/\($n)",state:$state,createdAt:"c",labels:[],assignees:[],locked:$locked}' \
    >"$MOCK_DIR/issues/${1//\//__}__$2.json"
}

# Enqueues an open, authorized AUTO job and sets job.
ready() { # <repo> <n> [extra args]
  local repo="$1" n="$2"
  shift 2
  issue "$repo" "$n" OPEN
  run enqueue "$repo" "$n" --mode AUTO --authorized-by alice "$@"
  want 0
  job="$(val .jobId)"
}

# Appends a raw event through the library (bypasses the enqueue checks).
inject() {
  (
    cd "$tmp/repo"
    set -euo pipefail
    . "$queue"
    . "$QUEUE_FENCE_SCRIPT"
    queue_hash_tool
    queue_now
    queue_paths
    fence_lock_acquire
    trap fence_lock_release EXIT
    queue_verify
    queue_append "$1"
  ) || die "inject failed"
}

case_syntax() { bash -n "$queue" || die 'bash -n failed'; [[ -x "$queue" ]] || die 'not executable'; }

case_source_inert() {
  local result
  result="$(cd "$tmp" && env -i PATH="$PATH" bash --norc --noprofile -c '
    before_f="$(declare -F | cut -d" " -f3)"; before_v="$(compgen -v)"
    . "$1"
    after_f="$(declare -F | cut -d" " -f3)"; after_v="$(compgen -v)"
    comm -13 <(sort <<<"$before_f") <(sort <<<"$after_f") | grep -v "^queue_" || true
    comm -13 <(sort <<<"$before_v") <(sort <<<"$after_v") | grep -vE "^(QUEUE_|before_|after_|BASH_|_$)" || true
    [[ -o errexit ]] && echo errexit-set
    true' _ "$queue")"
  [[ -z "$result" ]] || die "sourcing defined or ran more: $result"
  [[ ! -e "$tmp/repo/.claude" ]] || die 'sourcing created files'
}

case_repo_id() {
  local form id ids=()
  for form in owner/Repo https://github.com/Owner/repo https://github.com/owner/repo.git git@github.com:OWNER/repo.git; do
    id="$(. "$queue"; queue_repo_id "$form")" || die "refused $form"
    [[ "$id" == owner/repo ]] || die "canonical id of $form: $id"
  done
  for form in 'bad repo' 'https://gitlab.com/o/r' 'o/..' 'o/r/x'; do
    ! (. "$queue"; queue_repo_id "$form" >/dev/null) || die "accepted $form"
  done
  issue owner/repo 7 OPEN
  for form in owner/repo https://github.com/OWNER/Repo.git git@github.com:owner/repo.git; do
    run enqueue "$form" 7 --mode AUTO
    want 0
    ids+=("$(val .jobId)")
  done
  [[ "${ids[0]}" == "${ids[1]}" && "${ids[1]}" == "${ids[2]}" ]] || die "jobId not stable: ${ids[*]}"
  [[ "${ids[0]}" == "$(. "$queue"; queue_hash_tool; queue_job_id owner/repo 7)" ]] || die 'jobId differs from queue_job_id'
  [[ "${ids[0]}" =~ ^q-[0-9a-f]{16}$ ]] || die "jobId format: ${ids[0]}"
  [[ "$(events)" == 1 ]] || die 'duplicate forms added events'
}

case_fields() {
  issue owner/app 11 OPEN 'Feature X' 'Do X'
  run enqueue https://github.com/owner/app 11 --mode APPROVE --priority P1 --depends other/lib#5 \
    --depends git@github.com:Other/Lib.git#5 --depends owner/app2#3 --authorized-by alice
  check 0 '.revision == 1 and .idempotent == false'
  job="$(val .jobId)"
  run show "$job"
  check 0 '.repo == "owner/app" and .issue == 11 and .priority == "P1" and .mode == "APPROVE"
    and .status == "queued" and .revision == 1 and .held == false and .claim == null
    and .dependsOn == [{"repo":"other/lib","issue":5},{"repo":"owner/app2","issue":3}]
    and .authorization.mode == "APPROVE" and .authorization.by == "alice"
    and .snapshot.title == "Feature X" and .snapshot.body == "Do X" and (.snapshot.hash | test("^[0-9a-f]{64}$"))
    and .enqueuedAt == "2027-01-15T08:00:00Z"'
  run list
  check 0 '.jobId == "'"$job"'" and .status == "queued"'
  # A snapshot from an issue.json file (select-issue-save.sh output).
  jq -c '{number:12,title:"From file",body:"b",url:"u",state:"OPEN",createdAt:"c",labels:[],assignees:[]}' -n >"$MOCK_DIR/issue.json"
  : >"$MOCK_DIR/calls"
  run enqueue owner/app 12 --mode AUTO --issue-json "$MOCK_DIR/issue.json"
  want 0
  run show "$(val .jobId)"
  check 0 '.snapshot.title == "From file" and .authorization == null and .priority == "P2"'
  [[ ! -s "$MOCK_DIR/calls" ]] || die 'issue-json enqueue called gh'
  run enqueue owner/app 13 --mode AUTO --issue-json "$MOCK_DIR/issue.json"
  check 4 '.error == "invalid_issue_json"'
  issue owner/app 14 CLOSED
  run enqueue owner/app 14 --mode AUTO
  check 4 '.error == "issue_not_open"'
  run enqueue owner/app 15 --mode AUTO
  check 6 '.error == "github_transient"'
}

case_idempotent() {
  ready owner/app 21
  run enqueue owner/app 21 --mode AUTO --authorized-by alice
  check 0 '.idempotent == true and .jobId == "'"$job"'"'
  [[ "$(events)" == 1 ]] || die 'duplicate enqueue appended'
  issue owner/app 22 OPEN
  run enqueue owner/app 22 --mode AUTO --event-id ev-22
  check 0 '.idempotent == false'
  run enqueue owner/app 22 --mode AUTO --event-id ev-22
  check 0 '.idempotent == true'
  [[ "$(events)" == 2 ]] || die 'repeated event id appended'
  run enqueue owner/app 22 --mode AUTO --priority P0 --event-id ev-22
  check 5 '.error == "event_id_conflict"'
  run claim "$job" --by w1 --event-id c-1
  want 0
  local token
  token="$(val .token)"
  run claim "$job" --by w1 --event-id c-1
  check 0 '.idempotent == true and .token == "'"$token"'"'
  run release "$job" --token "$token" --event-id r-1
  check 0 '.status == "queued"'
  run release "$job" --token "$token" --event-id r-1
  check 0 '.idempotent == true and .outcome == "requeue"'
  [[ "$(count_type claimed)" == 1 && "$(count_type released)" == 1 ]] || die 'replays appended events'
}

case_concurrent() {
  local n=8 i pids=() wins=0 conflicts=0 code
  # The n claimers serialize on the queue lock; under parallel-gate host load
  # one claim can hold it for many seconds, so the wait budget must cover all
  # n holders (120 s timed out the last claimer with lock_timeout, exit 6).
  # The assertion stays strict: exactly one winner, every other a conflict.
  export CLAUDE_ISSUE_FENCE_LOCK_SECONDS=900
  ready owner/app 31
  for ((i = 0; i < n; i++)); do
    (cd "$tmp/repo" && bash "$queue" claim "$job" --by "w$i") >"$MOCK_DIR/c$i.out" 2>&1 &
    pids+=("$!")
  done
  for ((i = 0; i < n; i++)); do
    code=0
    wait "${pids[$i]}" || code=$?
    case "$code" in
      0) wins=$((wins + 1)) ;;
      5) conflicts=$((conflicts + 1)); grep -q '"error":"conflict"' "$MOCK_DIR/c$i.out" || die "exit 5 without conflict: $(cat "$MOCK_DIR/c$i.out")" ;;
      *) die "claim $i exit $code: $(cat "$MOCK_DIR/c$i.out")" ;;
    esac
  done
  (( wins == 1 && conflicts == n - 1 )) || die "wins=$wins conflicts=$conflicts"
  [[ "$(count_type claimed)" == 1 ]] || die 'more than one claimed event'
  run verify
  check 0 '.valid == true and .events == 2'
}

# Regression for the case_concurrent lock_timeout: a claim that finds the queue
# lock held by a live owner waits within its budget and then wins (exit 0),
# never lock_timeout; the held lock leaves the event log untouched meanwhile.
case_lock_wait() {
  local lock holder before
  export CLAUDE_ISSUE_FENCE_LOCK_SECONDS=60
  ready owner/app 32
  lock="$CLAUDE_ISSUE_QUEUE_DIR/.queue.lock"
  before="$(events)"
  mkdir "$lock"
  ( sleep 3; rm -f "$lock/owner"; rmdir "$lock" ) &
  holder="$!"
  printf '%s\n' "$holder" >"$lock/owner"
  run claim "$job" --by w1
  wait "$holder" || die 'lock holder failed'
  [[ "$err$out" != *lock_timeout* ]] || die "claim timed out on a held lock: $out $err"
  check 0 '.jobId == "'"$job"'" and (.token | length == 32) and .idempotent == false'
  [[ "$(events)" == $((before + 1)) ]] || die 'claim after the lock wait recorded not exactly one event'
  ! [[ -d "$lock" ]] || die 'lock left behind after the claim'
  run verify
  check 0 '.valid == true'
}

case_release() {
  local token
  ready owner/app 41
  run claim "$job" --by w1 --lease-seconds 600
  check 0 '.leaseDeadline == 1800000600'
  token="$(val .token)"
  run release "$job" --token 0123456789abcdef0123456789abcdef
  check 5 '.error == "token_mismatch"'
  grep -q 0123456789abcdef <<<"$out$err" && die 'refused token echoed'
  run release "$job" --token "$token"
  check 0 '.status == "queued"'
  run release "$job" --token "$token"
  check 5 '.error == "not_claimed"'
  run claim --by w2
  check 0 '.jobId == "'"$job"'"'
  token="$(val .token)"
  run show "$job"
  check 0 '.status == "claimed" and .claim.by == "w2" and (.claim | has("token") | not)'
  run claim "$job" --by w3
  check 5 '.error == "conflict"'
  run release "$job" --token "$token" --outcome done
  check 0 '.status == "done"'
  run claim "$job" --by w3
  check 4 '.error == "not_admissible" and .reason == "status"'
  run hold "$job"
  check 4 '.error == "job_terminal"'
  # Re-enqueueing a done issue reopens the same jobId.
  run enqueue owner/app 41 --mode AUTO --authorized-by alice
  check 0 '.jobId == "'"$job"'" and .idempotent == false'
  run release "$job" --token "$token" --outcome cancelled
  check 5 '.error == "not_claimed"'
  run cancel "$job"
  check 0 '.status == "cancelled"'
  run claim "$job" --by w1 --expect-revision 99
  check 5 '.error == "conflict"'
}

case_stale() {
  ready owner/app 51
  issue owner/app 51 OPEN 'title 51' 'changed body'
  run claim "$job" --by w1
  check 5 '.error == "stale_snapshot"'
  run next
  check 3 '.error == "no_dispatchable_job" and .skipped == [{"jobId":"'"$job"'","reason":"stale_snapshot"}]'
  [[ "$(events)" == 1 ]] || die 'stale claim recorded'
  run refresh "$job"
  check 0 '.revision == 2 and .status == "queued"'
  run show "$job"
  check 0 '.snapshot.body == "changed body"'
  run next
  check 0 '.jobId == "'"$job"'" and .revision == 2'
  run claim "$job" --by w1 --expect-revision 2
  check 0 '.revision == 3'
}

case_not_dispatched() {
  local closed locked held unauth mismatch depopen
  ready owner/app 61; closed="$job"
  issue owner/app 61 CLOSED
  ready owner/app 62; locked="$job"
  issue owner/app 62 OPEN 'title 62' 'body 62' true
  ready owner/app 63; held="$job"
  run hold "$held"
  check 0 '.held == true'
  issue owner/app 64 OPEN
  run enqueue owner/app 64 --mode AUTO
  unauth="$(val .jobId)"
  issue owner/app 65 OPEN
  run enqueue owner/app 65 --mode AUTO
  mismatch="$(val .jobId)"
  run authorize "$mismatch" --mode APPROVE --by bob
  check 0 '.revision == 2'
  issue owner/lib 9 OPEN
  ready owner/app 66 --depends owner/lib#9; depopen="$job"
  local pair id reason
  for pair in "$closed:closed" "$locked:locked" "$held:locked" "$unauth:unauthorized" "$mismatch:unauthorized" "$depopen:dependency_open"; do
    id="${pair%%:*}" reason="${pair#*:}"
    run claim "$id" --by w1
    check 4 '.error == "not_admissible" and .reason == "'"$reason"'"'
  done
  run next
  check 3 '.error == "no_dispatchable_job" and (.skipped | length) == 6'
  run claim --by w1
  check 3 '.error == "no_dispatchable_job"'
  [[ "$(count_type claimed)" == 0 ]] || die 'a refused job was claimed'
  run unhold "$held"
  check 0 '.held == false'
  run next
  check 0 '.jobId == "'"$held"'"'
  run authorize "$unauth" --mode AUTO --by bob
  run show "$unauth"
  check 0 '.authorization.by == "bob" and .authorization.mode == "AUTO"'
}

case_priority_order() {
  local low high early late
  ready owner/app 71 --priority P3; low="$job"
  CLAUDE_ISSUE_QUEUE_NOW=1800000100 ready owner/app 72 --priority P0; late="$job"
  ready owner/app 73 --priority P0; early="$job"
  run next
  check 0 '.jobId == "'"$early"'" and .priority == "P0"'
  run claim --by w1
  check 0 '.jobId == "'"$early"'"'
  run next
  check 0 '.jobId == "'"$late"'"'
  high="$late"
  run claim --by w1
  check 0 '.jobId == "'"$high"'"'
  run next
  check 0 '.jobId == "'"$low"'"'
}

case_cycle() {
  issue owner/a 1 OPEN
  issue other/b 2 OPEN
  run enqueue owner/a 1 --mode AUTO --authorized-by alice --depends other/b#2
  want 0
  run enqueue https://github.com/Other/b 2 --mode AUTO --authorized-by alice --depends git@github.com:owner/a.git#1
  check 4 '.error == "dependency_cycle"'
  run enqueue owner/a 3 --mode AUTO --depends owner/a#3
  check 4 '.error == "dependency_cycle"'
  [[ "$(events)" == 1 ]] || die 'refused cycle recorded'
  # A cross-repo cycle already in the log (written through the library) is never dispatched.
  local a b
  a="$(. "$queue"; queue_hash_tool; queue_job_id owner/x 1)"
  b="$(. "$queue"; queue_hash_tool; queue_job_id other/y 2)"
  issue owner/x 1 OPEN
  issue other/y 2 OPEN
  local snap='{"title":"t","body":"b","url":"u","state":"OPEN","hash":"h"}'
  inject "$(jq -cn --arg id "$a" --argjson s "$snap" '{type:"enqueued",jobId:$id,key:"owner/x#1",repo:"owner/x",issue:1,mode:"AUTO",priority:"P0",dependsOn:[{repo:"other/y",issue:2}],authorization:{mode:"AUTO",by:"a",at:"t"},snapshot:$s,request:{}}')"
  inject "$(jq -cn --arg id "$b" --argjson s "$snap" '{type:"enqueued",jobId:$id,key:"other/y#2",repo:"other/y",issue:2,mode:"AUTO",priority:"P0",dependsOn:[{repo:"owner/x",issue:1}],authorization:{mode:"AUTO",by:"a",at:"t"},snapshot:$s,request:{}}')"
  run verify
  check 0 '.events == 3'
  run claim "$a" --by w1
  check 4 '.reason == "cycle"'
  run claim "$b" --by w1
  check 4 '.reason == "cycle"'
  run next
  json '[.skipped[] | select(.reason == "cycle")] | length == 2'
}

case_cross_repo_dep() {
  local lib app token
  ready other/lib 20; lib="$job"
  ready owner/app 81 --depends other/lib#20; app="$job"
  run claim "$app" --by w1
  check 4 '.reason == "dependency_open"'
  run claim "$lib" --by w1
  token="$(val .token)"
  run release "$lib" --token "$token" --outcome done
  check 0 '.status == "done"'
  issue other/lib 20 OPEN
  run claim "$app" --by w1
  check 0 '.jobId == "'"$app"'"'
  issue other/lib 21 CLOSED
  ready owner/app 82 --depends https://github.com/other/lib#21
  run claim "$job" --by w1
  check 0 '.jobId == "'"$job"'"'
}

case_restart() {
  local token
  ready owner/app 91
  run claim "$job" --by w1 --lease-seconds 60
  want 0
  token="$(val .token)"
  # The worker process died without release; a new process later recovers.
  run recover
  check 0 '.recovered == []'
  CLAUDE_ISSUE_QUEUE_NOW=1800000061 run recover
  check 0 '.recovered == ["'"$job"'"]'
  [[ "$(count_type lease_expired)" == 1 ]] || die 'no lease_expired event'
  run show "$job"
  check 0 '.status == "queued" and .claim == null'
  CLAUDE_ISSUE_QUEUE_NOW=1800000062 run release "$job" --token "$token"
  check 5 '.error == "not_claimed"'
  # claim itself recovers an expired lease first.
  CLAUDE_ISSUE_QUEUE_NOW=1800000070 run claim "$job" --by w2 --lease-seconds 10
  want 0
  CLAUDE_ISSUE_QUEUE_NOW=1800000090 run claim "$job" --by w3
  check 0 '.jobId == "'"$job"'"'
  [[ "$(count_type lease_expired)" == 2 ]] || die 'claim did not recover'
}

case_crash_recovery() {
  local before
  ready owner/app 101
  cp "$CLAUDE_ISSUE_QUEUE_DIR/state.json" "$MOCK_DIR/old-state.json"
  run hold "$job"
  rm -f "$CLAUDE_ISSUE_QUEUE_DIR/state.json"
  run show "$job"
  check 0 '.held == true'
  run recover
  check 0 '.stateRebuilt == true'
  jq -e '.seq == 2 and .jobs["'"$job"'"].held == true' "$CLAUDE_ISSUE_QUEUE_DIR/state.json" >/dev/null || die 'state not rebuilt'
  cp "$MOCK_DIR/old-state.json" "$CLAUDE_ISSUE_QUEUE_DIR/state.json"
  run show "$job"
  check 0 '.held == true and .revision == 2'
  printf 'partial' >"$CLAUDE_ISSUE_QUEUE_DIR/.events.jsonl.4242"
  printf 'partial' >"$CLAUDE_ISSUE_QUEUE_DIR/.state.json.4243"
  printf 'partial' >"$CLAUDE_ISSUE_QUEUE_DIR/.events-head.json.4244"
  run recover
  check 0 '.stateRebuilt == true and .tempRemoved == 3'
  [[ -z "$(find "$CLAUDE_ISSUE_QUEUE_DIR" -name '.*.[0-9]*' -type f)" ]] || die 'temp files left'
  before="$(cat "$CLAUDE_ISSUE_QUEUE_DIR/state.json")"
  run unhold "$job"
  check 0 '.held == false'
  [[ "$before" != "$(cat "$CLAUDE_ISSUE_QUEUE_DIR/state.json")" ]] || die 'state.json not updated'
  run verify
  check 0 '.events == 3'
}

case_tampered() {
  local cmd log="$CLAUDE_ISSUE_QUEUE_DIR/events.jsonl" token
  ready owner/app 111
  run claim "$job" --by w1
  token="$(val .token)"
  cp "$log" "$MOCK_DIR/good.jsonl"
  sed -i 's/title 111/EVIL-VALUE/' "$log"
  run verify
  check 7 '.error == "queue_corrupt" and .reason == "hash_mismatch"'
  grep -q EVIL-VALUE <<<"$out$err" && die 'refused value echoed'
  for cmd in "enqueue owner/app 112 --mode AUTO" "authorize $job --mode AUTO --by bob" "hold $job" "unhold $job" \
    "refresh $job" "cancel $job" "next" "claim $job --by w2" "release $job --token $token" "recover" "show $job" "list" "log"; do
    issue owner/app 112 OPEN
    # shellcheck disable=SC2086
    run $cmd
    check 7 '.error == "queue_corrupt"'
  done
  cmp -s <(sed 's/title 111/EVIL-VALUE/' "$MOCK_DIR/good.jsonl") "$log" || die 'corrupt queue was written'
  head -n 1 "$MOCK_DIR/good.jsonl" >"$log"
  run verify
  check 7 '.reason == "head_mismatch"'
  rm -f "$log"
  run verify
  check 7 '.reason == "truncated"'
  cp "$MOCK_DIR/good.jsonl" "$log"
  printf 'not json\n' >>"$log"
  run verify
  check 7 '.reason == "invalid_json"'
}

case_log() {
  ready owner/app 121
  run hold "$job"
  run unhold "$job"
  run log
  want 0
  jq -se 'length == 3 and .[0].prevHash == "genesis" and ([.[].seq] == [1,2,3])
    and .[1].prevHash == .[0].hash and .[2].prevHash == .[1].hash
    and ([.[].type] == ["enqueued","held","unheld"]) and all(.[]; .hash | test("^[0-9a-f]{64}$"))' <<<"$out" >/dev/null \
    || die "log chain: $out"
  [[ "$(jq -r .hash "$CLAUDE_ISSUE_QUEUE_DIR/events-head.json")" == "$(jq -sr '.[-1].hash' <<<"$out")" ]] || die 'head differs'
}

case_transient() {
  ready owner/app 131
  : >"$MOCK_DIR/fail-all"
  run claim "$job" --by w1
  check 6 '.error == "github_transient"'
  run next
  check 6 '.error == "github_transient"'
  run refresh "$job"
  check 6 '.error == "github_transient"'
  [[ "$(events)" == 1 ]] || die 'transient failure recorded'
}

case_invalid_args() {
  run enqueue 'bad repo SECRET-X' 1 --mode AUTO
  check 64 '.error == "invalid_argument" and .field == "repo"'
  grep -q SECRET-X <<<"$out$err" && die 'refused value echoed'
  run enqueue owner/app 1 --mode SOMETIMES
  check 64 '.field == "mode"'
  run enqueue owner/app 1 --mode AUTO --depends 'nope'
  check 64 '.field == "depends"'
  run show q-SECRET
  check 64 '.field == "jobId"'
  run show q-0000000000000000
  check 3 '.error == "job_not_found"'
  run frobnicate
  want 64
  CLAUDE_ISSUE_QUEUE_LEASE_SECONDS=abc run claim --by w1
  check 4 '.error == "invalid_configuration"'
}

case_default_dir() {
  git -C "$tmp/repo" worktree add -q "$tmp/linked" -b linked-$$ >/dev/null 2>&1 || die 'worktree add failed'
  issue owner/app 141 OPEN
  (unset CLAUDE_ISSUE_QUEUE_DIR; cd "$tmp/linked" && bash "$queue" enqueue owner/app 141 --mode AUTO) >/dev/null || die 'enqueue from worktree failed'
  [[ -f "$tmp/repo/.claude/worktrees/workflow/queue/events.jsonl" ]] || die 'queue not in the main repository'
  [[ ! -e "$tmp/linked/.claude" ]] || die 'queue written into the linked worktree'
  git -C "$tmp/repo" worktree remove --force "$tmp/linked" >/dev/null 2>&1 || true
}

case_ready_set() {
  local a b locked unauth depopen claimed before
  ready owner/app 7; a="$job"
  ready other/app 7; b="$job"
  [[ "$a" != "$b" ]] || die 'same issue number in two repos shares a jobId'
  ready owner/app 151; locked="$job"
  issue owner/app 151 OPEN 'title 151' 'body 151' true
  issue owner/app 152 OPEN
  run enqueue owner/app 152 --mode AUTO
  unauth="$(val .jobId)"
  issue owner/lib 9 OPEN
  ready owner/app 153 --depends owner/lib#9; depopen="$job"
  ready owner/app 154; claimed="$job"
  run claim "$claimed" --by w1
  want 0
  before="$(events)"
  run ready
  check 0 '.schema == 1 and .revision == '"$before"' and ([.ready[].jobId] | sort) == (["'"$a"'","'"$b"'"] | sort)'
  json '[.ready[] | select(.issue == 7) | .repo] | sort == ["other/app","owner/app"]'
  json '.ready[0] | has("jobId") and has("repo") and has("issue") and has("priority") and has("mode") and has("enqueuedAt") and has("revision")'
  json '(.blocked | map({key:.jobId, value:.reason}) | from_entries) == {"'"$locked"'":"locked","'"$unauth"'":"unauthorized","'"$depopen"'":"dependency_open","'"$claimed"'":"status"}'
  json '.blocked[0] | has("jobId") and has("repo") and has("issue") and has("reason")'
  [[ "$(events)" == "$before" ]] || die 'ready recorded an event'
  run ready --repo https://github.com/Other/app.git
  check 0 '[.ready[].jobId] == ["'"$b"'"] and .blocked == []'
  run ready --repo 'bad repo SECRET-X'
  check 64 '.error == "invalid_argument" and .field == "repo"'
  grep -q SECRET-X <<<"$out$err" && die 'refused value echoed'
  run ready extra
  want 64
  [[ "$(events)" == "$before" ]] || die 'ready recorded an event'
}

case_ready_order() {
  local low late early first
  ready owner/app 161 --priority P3; low="$job"
  CLAUDE_ISSUE_QUEUE_NOW=1800000100 ready owner/app 162 --priority P0; late="$job"
  ready owner/app 163 --priority P0; early="$job"
  run ready
  check 0 '[.ready[].jobId] == ["'"$early"'","'"$late"'","'"$low"'"]'
  first="$(val '.ready[0].jobId')"
  run next
  check 0 '.jobId == "'"$first"'"'
  run claim --by w1
  run ready
  check 0 '[.ready[].jobId] == ["'"$late"'","'"$low"'"] and [.blocked[].jobId] == ["'"$early"'"]'
  run next
  check 0 '.jobId == "'"$late"'"'
}

case_ready_transient() {
  ready owner/app 171
  : >"$MOCK_DIR/fail-all"
  run ready
  check 6 '.error == "github_transient"'
  [[ "$(events)" == 1 ]] || die 'transient failure recorded'
}

# closed_issue <repo> <n> <reason>: rewrites the fixture as CLOSED with state_reason and closed_at.
closed_issue() {
  local file="$MOCK_DIR/issues/${1//\//__}__$2.json"
  jq -c --arg r "$3" '.state = "CLOSED" | .state_reason = $r | .closed_at = "2026-12-01T10:00:00Z"' "$file" >"$file.tmp"
  mv -f "$file.tmp" "$file"
}

# pull <repo> <n> <merged:true|false> [base]
pull() {
  mkdir -p "$MOCK_DIR/pulls"
  jq -cn --argjson n "$2" --argjson merged "$3" --arg base "${4:-develop}" \
    '{number:$n, merged:$merged, merged_at:(if $merged then "2026-12-01T09:00:00Z" else null end),
      merge_commit_sha:(if $merged then "abc123" else null end), base:{ref:$base}, state:"closed"}' \
    >"$MOCK_DIR/pulls/${1//\//__}__$2.json"
}

case_observe() {
  local before
  ready owner/app 181
  pull owner/app 501 true
  closed_issue owner/app 181 completed
  before="$(cat "$CLAUDE_ISSUE_QUEUE_DIR/events.jsonl")"
  : >"$MOCK_DIR/calls"
  # CLOSED issue with a merged PR.
  run observe "$job" --pr 501
  want 0
  json '.schema == 1 and .repo == "owner/app" and .issue == 181 and .issueState == "CLOSED"
    and .stateReason == "completed" and .closedAt == "2026-12-01T10:00:00Z"'
  json '.pr == {number:501, merged:true, mergedAt:"2026-12-01T09:00:00Z", mergeCommitSha:"abc123", baseRef:"develop"}'
  [[ "$(val .jobId)" == "$job" ]] || die 'observe jobId mismatch'
  # OPEN issue with a merged PR.
  issue owner/app 181 OPEN
  run observe "$job" --pr 501
  check 0 '.issueState == "OPEN" and .stateReason == null and .closedAt == null and .pr.merged == true'
  # Unmerged PR.
  pull owner/app 502 false main
  run observe "$job" --pr 502
  check 0 '.pr == {number:502, merged:false, mergedAt:null, mergeCommitSha:null, baseRef:"main"}'
  # Without --pr.
  run observe "$job"
  check 0 '.pr == null and .issueState == "OPEN"'
  # Unknown job, bad arguments.
  run observe q-0000000000000000
  check 3 '.error == "job_not_found"'
  run observe not-a-job
  check 64 '.error == "invalid_argument" and .field == "jobId"'
  run observe "$job" --pr abc
  check 64 '.error == "invalid_argument" and .field == "pr"'
  run observe "$job" --bogus 1
  want 64
  # Only GET gh api calls.
  grep -vqE '^api repos/owner/app/(issues|pulls)/[0-9]+ --jq .+$' "$MOCK_DIR/calls" && die "unexpected gh call: $(cat "$MOCK_DIR/calls")"
  grep -qE -- '(-X|--method|-f|-F|--field|--raw-field|--input) ' "$MOCK_DIR/calls" && die 'non-GET api call'
  grep -q '/pulls/501 ' "$MOCK_DIR/calls" || die 'pulls GET missing'
  # Nothing recorded.
  [[ "$(cat "$CLAUDE_ISSUE_QUEUE_DIR/events.jsonl")" == "$before" ]] || die 'observe recorded an event'
  [[ "$(events)" == 1 ]] || die 'observe changed the event count'
}

case_observe_transient() {
  local log
  ready owner/app 182
  pull owner/app 503 true
  log="$CLAUDE_ISSUE_QUEUE_DIR/events.jsonl"
  cp "$log" "$MOCK_DIR/before.jsonl"
  : >"$MOCK_DIR/fail-all"
  run observe "$job"
  check 6 '.error == "github_transient"'
  run observe "$job" --pr 503
  check 6 '.error == "github_transient"'
  rm -f "${MOCK_DIR:?}/fail-all"
  # Missing PR (404) fails closed too.
  run observe "$job" --pr 999
  check 6 '.error == "github_transient"'
  cmp -s "$MOCK_DIR/before.jsonl" "$log" || die 'events.jsonl changed on a gh failure'
}

# Runs `events` and dies unless the log, head and state stay byte-identical.
run_events() {
  local file
  rm -rf "${MOCK_DIR:?}/before"
  mkdir -p "$MOCK_DIR/before"
  for file in events.jsonl events-head.json state.json; do
    cp "$CLAUDE_ISSUE_QUEUE_DIR/$file" "$MOCK_DIR/before/$file"
  done
  run events "$@"
  for file in events.jsonl events-head.json state.json; do
    cmp -s "$MOCK_DIR/before/$file" "$CLAUDE_ISSUE_QUEUE_DIR/$file" || die "events changed $file"
  done
}
# Asserts a jq filter over all printed lines.
lines() { jq -se "$1" <<<"$out" >/dev/null || die "events mismatch $1: $out"; }

case_events_fields() {
  local first second token value
  run events
  want 0
  [[ -z "$out" && "$(events)" == 0 ]] || die 'events of an empty queue'
  issue owner/app 191 OPEN 'SECRET-TITLE' 'SECRET-BODY'
  run enqueue owner/app 191 --mode AUTO --authorized-by secret-login
  want 0
  first="$(val .jobId)"
  issue owner/lib 192 OPEN
  run enqueue owner/lib 192 --mode APPROVE --authorized-by secret-login
  want 0
  second="$(val .jobId)"
  run claim "$first" --by secret-worker
  want 0
  token="$(val .token)"
  run release "$first" --token "$token" --outcome done
  want 0
  run cancel "$second"
  want 0
  : >"$MOCK_DIR/calls"
  run_events
  want 0
  lines 'length == 5 and all(.[]; keys == (["schema","seq","at","type","jobId","repo","issue","mode","status","authorized","openJobs","hash"] | sort)
    and .schema == 1 and .at == "2027-01-15T08:00:00Z" and .authorized == true)'
  lines '[.[].seq] == [1,2,3,4,5] and [.[].type] == ["enqueued","enqueued","claimed","released","cancelled"]'
  lines '[.[].status] == ["queued","queued","claimed","done","cancelled"]'
  lines '[.[].openJobs] == [1,2,2,1,0]'
  lines '[.[].jobId] == ["'"$first"'","'"$second"'","'"$first"'","'"$first"'","'"$second"'"]'
  lines '.[0].repo == "owner/app" and .[0].issue == 191 and .[0].mode == "AUTO"
    and .[1].repo == "owner/lib" and .[1].issue == 192 and .[1].mode == "APPROVE"'
  [[ "$(jq -r .hash <<<"$out" | tr -d '\r')" == "$(jq -r .hash "$CLAUDE_ISSUE_QUEUE_DIR/events.jsonl" | tr -d '\r')" ]] \
    || die 'hashes differ from the log'
  [[ -n "$token" ]] || die 'no claim token'
  for value in "$token" SECRET-TITLE SECRET-BODY secret-login secret-worker; do
    grep -qF -- "$value" "$CLAUDE_ISSUE_QUEUE_DIR/events.jsonl" || die "fixture value missing from the log: $value"
    ! grep -qF -- "$value" <<<"$out$err" || die "events leaked $value"
  done
  [[ ! -s "$MOCK_DIR/calls" ]] || die 'events called gh'
}

case_events_after_seq() {
  local value
  ready owner/app 193
  run hold "$job"
  run unhold "$job"
  want 0
  run_events --after-seq 0
  want 0
  lines '[.[].seq] == [1,2,3]'
  # The projection folds the skipped events too.
  run_events --after-seq 1
  want 0
  lines '[.[].seq] == [2,3] and all(.[]; .repo == "owner/app" and .status == "queued" and .authorized and .openJobs == 1)'
  run_events --after-seq 3
  want 0
  [[ -z "$out" ]] || die 'events at the head printed lines'
  run_events --after-seq 4
  check 5 '.error == "conflict"'
  for value in -1 01 x-refused 1.5; do
    run_events --after-seq "$value"
    check 64 '. == {"error":"invalid_argument","field":"after-seq"}'
  done
  run_events --after-seq
  want 64
  run_events --other 1
  want 64
}

case_events_authorization() {
  issue owner/app 194 OPEN
  run enqueue owner/app 194 --mode AUTO
  want 0
  job="$(val .jobId)"
  run authorize "$job" --mode APPROVE --by bob
  want 0
  run authorize "$job" --mode AUTO --by bob
  want 0
  run_events
  want 0
  # Missing, then for another mode, then matching the job mode.
  lines '[.[].authorized] == [false,false,true] and all(.[]; .mode == "AUTO" and .status == "queued")'
}

case_events_corrupt() {
  local log="$CLAUDE_ISSUE_QUEUE_DIR/events.jsonl"
  ready owner/app 195
  run hold "$job"
  want 0
  cp "$log" "$MOCK_DIR/good.jsonl"
  sed -i 's/title 195/EVIL-VALUE/' "$log"
  run_events
  check 7 '. == {"error":"queue_corrupt","reason":"hash_mismatch"}'
  ! grep -q EVIL-VALUE <<<"$out$err" || die 'refused value echoed'
  run_events --after-seq 1
  check 7 '.error == "queue_corrupt"'
  head -n 1 "$MOCK_DIR/good.jsonl" >"$log"
  run_events
  check 7 '. == {"error":"queue_corrupt","reason":"head_mismatch"}'
}

case_no_mutation() {
  local all
  all="$(cat "$tmp"/mock-*/calls 2>/dev/null | tr -d '\r')"
  [[ -n "$all" ]] || die 'no gh calls recorded'
  if grep -vE '^(issue view [0-9]+ --repo [^ ]+ --json [^ ]+ --jq .*|api repos/[^ ]+/issues/[0-9]+ --jq \.[a-z]+|api repos/[^ ]+/issues/[0-9]+ --jq \{state: .*|api repos/[^ ]+/pulls/[0-9]+ --jq \{merged: .*)$' <<<"$all"; then
    die 'unexpected gh call'
  fi
  if grep -nE -- '(-X|--method|-f|-F|--field|--raw-field|--input) ' <<<"$all"; then die 'non-GET api call'; fi
  ! grep -nE 'herdr|ledger\.jsonl|VERIFICATION: PASS' "$queue" || die 'script names a forbidden token'
  ! grep -nE 'gh (issue (edit|close|comment|create)|pr )' "$queue" || die 'script names a mutating gh command'
}

# Last event of the log as compact JSON.
last_event() { tail -n 1 "$CLAUDE_ISSUE_QUEUE_DIR/events.jsonl" | tr -d '\r'; }

case_prioritize() {
  local a b rev n
  ready owner/app 81 --priority P2; a="$job"
  ready owner/app 82 --priority P1; b="$job"
  run list
  [[ "$(jq -sr '.[0].jobId' <<<"$out")" == "$b" ]] || die 'initial list order'
  rev="$(jq -r --arg id "$a" '.jobs[$id].revision' "$CLAUDE_ISSUE_QUEUE_DIR/state.json" | tr -d '\r')"
  run prioritize "$a" --priority P0
  check 0 '.jobId == "'"$a"'" and .priority == "P0" and .revision == '"$((rev + 1))"' and .idempotent == false'
  [[ "$(count_type prioritized)" == 1 ]] || die 'no prioritized event'
  last_event | jq -e '.priority == "P0" and .previousPriority == "P2" and (has("request") | not) and (has("eventId") | not)' >/dev/null \
    || die 'prioritized event payload'
  run list
  [[ "$(jq -sr '.[0].jobId' <<<"$out")" == "$a" ]] || die 'prioritize did not change list order'
  run next
  check 0 '.jobId == "'"$a"'" and .priority == "P0"'
  n="$(events)"
  run prioritize "$a" --priority P0
  check 0 '.idempotent == true and .revision == '"$((rev + 1))"' and (keys == ["idempotent","jobId","revision"])'
  [[ "$(events)" == "$n" ]] || die 'same priority appended'
  run events
  want 0
  [[ "$(jq -sr '.[-1].type' <<<"$out")" == prioritized ]] || die 'events projection misses prioritized'
  run cancel "$b"
  want 0
  run prioritize "$b" --priority P3
  check 4 '.error == "job_terminal"'
  run prioritize "$a" --priority P9
  check 64 '.error == "invalid_argument" and .field == "priority"'
  [[ "$out" != *P9* ]] || die 'refused value echoed'
  run prioritize "$a"
  want 64
  run prioritize "$a" --mode AUTO
  want 64
  run verify
  check 0 '.valid == true'
}

case_expect_revision() {
  local rev n cmd
  ready owner/app 83
  rev="$(jq -r --arg id "$job" '.jobs[$id].revision' "$CLAUDE_ISSUE_QUEUE_DIR/state.json" | tr -d '\r')"
  n="$(events)"
  for cmd in "authorize $job --mode APPROVE --by bob" "hold $job" "cancel $job" "prioritize $job --priority P0"; do
    # shellcheck disable=SC2086
    run $cmd --expect-revision "$((rev + 5))"
    check 5 '.error == "conflict"'
  done
  # CAS runs before the no-op short cut: unhold of an unheld job, same priority.
  run unhold "$job" --expect-revision "$((rev + 5))"
  check 5 '.error == "conflict"'
  run prioritize "$job" --priority P2 --expect-revision "$((rev + 5))"
  check 5 '.error == "conflict"'
  [[ "$(events)" == "$n" ]] || die 'stale revision appended'
  run hold "$job" --expect-revision "$rev"
  check 0 '.held == true and .revision == '"$((rev + 1))"
  run hold "$job" --expect-revision "$rev"
  check 5 '.error == "conflict"'
  run unhold "$job" --expect-revision "$((rev + 1))"
  check 0 '.held == false and .revision == '"$((rev + 2))"
  run authorize "$job" --mode AUTO --by bob --expect-revision "$((rev + 2))"
  check 0 '.revision == '"$((rev + 3))"
  run prioritize "$job" --priority P1 --expect-revision "$((rev + 3))"
  check 0 '.priority == "P1" and .revision == '"$((rev + 4))"
  run cancel "$job" --expect-revision "$((rev + 4))"
  check 0 '.status == "cancelled" and .revision == '"$((rev + 5))"
  run hold "$job" --expect-revision 0
  check 64 '.field == "expect-revision"'
  run verify
  check 0 '.valid == true'
}

case_simple_event_id() {
  local rev n
  ready owner/app 84
  rev="$(jq -r --arg id "$job" '.jobs[$id].revision' "$CLAUDE_ISSUE_QUEUE_DIR/state.json" | tr -d '\r')"
  run prioritize "$job" --priority P0 --expect-revision "$rev" --event-id remote:a1
  check 0 '.idempotent == false and .revision == '"$((rev + 1))"
  last_event | jq -e '.eventId == "remote:a1" and .request == {cmd:"prioritize", jobId:"'"$job"'", priority:"P0", expectRevision:"'"$rev"'"}' >/dev/null \
    || die 'prioritized event lacks canonical request'
  n="$(events)"
  # A lost ACK retries with the now stale revision: replay, not conflict.
  run prioritize "$job" --priority P0 --expect-revision "$rev" --event-id remote:a1
  check 0 '.idempotent == true and .jobId == "'"$job"'" and .revision == '"$((rev + 1))"
  run prioritize "$job" --priority P1 --expect-revision "$rev" --event-id remote:a1
  check 5 '.error == "event_id_conflict"'
  run hold "$job" --event-id remote:a1
  check 5 '.error == "event_id_conflict"'
  [[ "$(events)" == "$n" ]] || die 'replay appended'
  run hold "$job" --event-id remote:h1
  check 0 '.held == true and .idempotent == false'
  run hold "$job" --event-id remote:h1
  check 0 '.idempotent == true and .revision == '"$((rev + 2))"
  run unhold "$job" --event-id remote:u1
  want 0
  run authorize "$job" --mode APPROVE --by bob --event-id remote:z1
  want 0
  run authorize "$job" --mode APPROVE --by bob --event-id remote:z1
  check 0 '.idempotent == true'
  run authorize "$job" --mode AUTO --by bob --event-id remote:z1
  check 5 '.error == "event_id_conflict"'
  run cancel "$job" --event-id remote:c1
  check 0 '.status == "cancelled"'
  run cancel "$job" --event-id remote:c1
  check 0 '.idempotent == true and .revision == '"$((rev + 5))"
  [[ "$(count_type cancelled)" == 1 && "$(count_type held)" == 1 && "$(count_type authorized)" == 1 ]] || die 'replays appended events'
  run cancel "$job" --event-id 'bad id'
  check 64 '.field == "event-id"'
  run verify
  check 0 '.valid == true'
}

case_simple_unchanged() {
  ready owner/app 85
  run hold "$job"
  check 0 'keys == ["held","idempotent","jobId","revision","status"] and .held == true'
  last_event | jq -e 'keys == ["at","hash","jobId","prevHash","seq","type"]' >/dev/null || die 'plain hold event changed'
  run hold "$job"
  check 0 'keys == ["idempotent","jobId","revision"]'
  run authorize "$job" --mode APPROVE --by bob
  check 0 'keys == ["held","idempotent","jobId","revision","status"]'
  last_event | jq -e 'keys == ["at","by","hash","jobId","mode","prevHash","seq","type"]' >/dev/null || die 'plain authorize event changed'
  run cancel "$job"
  check 0 '.status == "cancelled" and (keys == ["held","idempotent","jobId","revision","status"])'
  run cancel "$job"
  check 4 '.error == "job_terminal"'
  run hold "$job" extra
  want 64
  run authorize "$job" --mode AUTO
  want 64
}

failed=0
case_index=0
case_body() {
  MOCK_DIR="$tmp/mock-$1"
  export MOCK_DIR
  export CLAUDE_ISSUE_QUEUE_DIR="$tmp/queue-$1"
  mkdir -p "$MOCK_DIR/issues"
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
t 'repo id canonicalisation and stable jobId' case_repo_id
t 'enqueue and show fields (priority, cross-repo dependsOn, mode, snapshot, status, revision)' case_fields
t 'duplicate enqueue and repeated event id are idempotent' case_idempotent
t 'concurrent claims: exactly one winner' case_concurrent
t 'claim waits for a lock held by a live owner, no lock_timeout' case_lock_wait
t 'release requeue/done with right and wrong token' case_release
t 'stale snapshot refused until refresh' case_stale
t 'closed, GitHub-locked, held, unauthorized, mode mismatch and open dependency never dispatched' case_not_dispatched
t 'next orders by priority, enqueuedAt, jobId' case_priority_order
t 'cycle refused at enqueue and a cross-repo cycle never dispatched' case_cycle
t 'cross-repo dependency satisfied by a done job and a CLOSED issue' case_cross_repo_dep
t 'restart: expired lease recovered by a new process' case_restart
t 'crash recovery: missing or stale state.json and temp leftovers' case_crash_recovery
t 'tampered events exit 7 on verify and every command' case_tampered
t 'log shows the hash-chained audit' case_log
t 'github failure is fail-closed exit 6, nothing recorded' case_transient
t 'invalid arguments name the field, never the value' case_invalid_args
t 'default queue directory is in the main repository' case_default_dir
t 'ready lists two repos with the same issue number, blocked reasons, records no event' case_ready_set
t 'ready orders like next (priority, enqueuedAt, jobId)' case_ready_order
t 'ready github failure is fail-closed exit 6' case_ready_transient
t 'observe: closed/open issue, merged/unmerged PR, unknown job, GET only, records no event' case_observe
t 'observe github failure is fail-closed exit 6, events.jsonl byte-identical' case_observe_transient
t 'events: projected fields, openJobs reaches zero, no token/title/body/login, files byte-identical' case_events_fields
t 'events --after-seq: later events only, above the head is a conflict, invalid values refused' case_events_after_seq
t 'events: missing and mismatching authorization is not authorized' case_events_authorization
t 'events: corrupt chain exits 7, nothing written' case_events_corrupt
t 'no GitHub mutation, no second orchestration' case_no_mutation
t 'prioritize changes list/next order, bumps revision, same priority is a no-op, terminal refused' case_prioritize
t 'expect-revision on authorize/hold/unhold/cancel/prioritize: stale is conflict 5, no event, before the no-op short cut' case_expect_revision
t 'event-id on authorize/hold/unhold/cancel/prioritize: replay idempotent with the same revision, other payload event_id_conflict' case_simple_event_id
t 'authorize/hold/unhold/cancel without the new options: output and event unchanged' case_simple_unchanged

if (( failed )); then
  echo 'test-issue-queue: failed' >&2
  exit 1
fi
echo 'test-issue-queue: all cases passed'
