#!/usr/bin/env bash
# Execution ledger: unit, restart, corruption and integration cases against a
# temp git repository and a gh stub that logs every call. No network. Every case
# runs in its own subshell with its own issue, prints "pass: <label>" or
# "fail: <label>", and any failure makes the file exit non-zero.
# A restart is a new process calling begin and resume; each `run` is one.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
ledger="$plugin_root/scripts/execution-ledger.sh"
fence="$plugin_root/scripts/attempt-fence.sh"
role="$plugin_root/scripts/role-recovery.sh"
verify="$plugin_root/scripts/verify-recovery.sh"
ci="$plugin_root/scripts/ci-recovery.sh"
atomic="$plugin_root/scripts/atomic-pr.sh"
close="$plugin_root/scripts/close-issue.sh"
packages="$plugin_root/scripts/work-packages.sh"
summary="$plugin_root/scripts/workflow-summary.sh"
taxonomy="$plugin_root/failure-taxonomy.json"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
bash -n "$ledger"
tmp="$(fixture_tmpdir execution-ledger)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
: >"$tmp/gitconfig"
: >"$tmp/excludes"
export GIT_CONFIG_GLOBAL="$tmp/gitconfig"
export GIT_CONFIG_COUNT=2
export GIT_CONFIG_KEY_0=core.autocrlf GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=core.excludesfile GIT_CONFIG_VALUE_1="$tmp/excludes"
export CLAUDE_ISSUE_REPO=owner/repo CLAUDE_ISSUE_BASE_BRANCH=main CLAUDE_ISSUE_CI_CHECK=required
export CLAUDE_ISSUE_MAX_GH_RETRIES=1 CLAUDE_ISSUE_CI_POLL_SECONDS=1 CLAUDE_ISSUE_CLOSE_RETRY_SECONDS=0

# State comes from case files in MOCK_DIR: pr-state (absent: no PR), pr-head,
# issue-state, remote-branch (present: the branch exists), fail-all, fail-issue.
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_DIR/calls"
[[ ! -f "$MOCK_DIR/fail-all" ]] || { echo 'temporary failure' >&2; exit 1; }
filter='' previous=''
for arg in "$@"; do
  [[ "$previous" != --jq ]] || filter="$arg"
  previous="$arg"
done
pr_state="$(cat "$MOCK_DIR/pr-state" 2>/dev/null || true)"
emit() { if [[ -n "$filter" ]]; then jq -r "$filter"; else jq -c .; fi | tr -d '\r'; }
pr_json() {
  jq -cn --arg state "$pr_state" --arg head "$(cat "$MOCK_DIR/pr-head")" --arg branch "$(cat "$MOCK_DIR/branch")" \
    '{number:10,url:"https://example.invalid/pr/10",state:$state,
      mergedAt:(if $state == "MERGED" then "2026-01-01T00:00:00Z" else null end),
      mergeCommit:(if $state == "MERGED" then {oid:$head} else null end),
      headRefOid:$head,headRefName:$branch,baseRefName:"main",isDraft:false,
      mergeable:"MERGEABLE",mergeStateStatus:"CLEAN",reviews:[],
      statusCheckRollup:[{name:"required",status:"COMPLETED",conclusion:"SUCCESS"}]}'
}
case "$1 $2" in
  'pr view')
    [[ -n "$pr_state" ]] || { echo 'no pull requests found' >&2; exit 1; }
    pr_json | emit ;;
  'pr list')
    if [[ -z "$pr_state" ]] || { [[ "$*" == *'--state open'* ]] && [[ "$pr_state" != OPEN ]]; }; then
      echo '[]' | emit
    else
      pr_json | jq -c '[.]' | emit
    fi ;;
  'pr create')
    printf 'OPEN\n' >"$MOCK_DIR/pr-state"
    echo 'https://example.invalid/pr/10' ;;
  'pr merge') exit 1 ;;
  'issue view')
    [[ ! -f "$MOCK_DIR/fail-issue" ]] || { echo 'temporary failure' >&2; exit 1; }
    jq -cn --arg state "$(cat "$MOCK_DIR/issue-state")" \
      '{number:1,state:$state,url:"https://example.invalid/issues/1",title:"Fixture"}' | emit ;;
  'issue close') printf 'CLOSED\n' >"$MOCK_DIR/issue-state" ;;
  'repo view')
    echo '{"mergeCommitAllowed":true,"squashMergeAllowed":false,"rebaseMergeAllowed":false}' | emit ;;
  'api --method') rm -f "$MOCK_DIR/remote-branch" ;;
  'api '*)
    [[ -f "$MOCK_DIR/remote-branch" ]] || { echo 'HTTP 404: Not Found' >&2; exit 1; } ;;
  *) printf 'unexpected gh call: %s\n' "$*" >&2; exit 99 ;;
esac
EOF
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

repo="$tmp/repo"
git init -q --bare "$tmp/origin.git"
git -C "$tmp/origin.git" symbolic-ref HEAD refs/heads/main
git clone -q "$tmp/origin.git" "$repo" 2>/dev/null
git -C "$repo" config user.name Fixture
git -C "$repo" config user.email fixture@example.invalid
git -C "$repo" checkout -q -B main
printf '.claude/\n' >"$repo/.git/info/exclude"
git -C "$repo" commit -q --allow-empty -m initial
git -C "$repo" push -q -u origin main
repo="$(cd "$repo" && pwd -P)"
H="$(git -C "$repo" rev-parse HEAD)"
H2="$(printf 'a%.0s' {1..40})"
fixture_token="ghp_$(printf 'f%.0s' {1..36})"
long_value="$(printf 'a%.0s' {1..200})"

die() { printf '%s\n' "$*" >&2; exit 1; }
run() {
  rc=0
  (cd "$repo" && bash "$@") >"$MOCK_DIR/out" 2>"$MOCK_DIR/err" || rc=$?
  out="$(tr -d '\r' <"$MOCK_DIR/out")"
  err="$(tr -d '\r' <"$MOCK_DIR/err")"
}
want() { [[ "$rc" -eq "$1" ]] || die "expected exit $1, got $rc: $out $err"; }
json() { jq -e "$1" <<<"${out##*$'\n'}" >/dev/null || die "json mismatch $1: $out"; }
check() { want "$1"; json "$2"; }

# use_issue <n>: every path of a case hangs on the issue.
use_issue() {
  issue="$1"
  MOCK_DIR="$tmp/mock-$issue"
  export MOCK_DIR
  mkdir -p "$MOCK_DIR"
  workflow="$repo/.claude/worktrees/workflow/issue-$issue"
  recovery="$workflow/recovery"
  log="$recovery/ledger.jsonl"
  head_file="$recovery/ledger-head.json"
  branch="issue/$issue-demo"
  printf '%s\n' "$branch" >"$MOCK_DIR/branch"
  printf '%s\n' "$H" >"$MOCK_DIR/pr-head"
  printf 'OPEN\n' >"$MOCK_DIR/issue-state"
  : >"$MOCK_DIR/remote-branch"
  : >"$MOCK_DIR/calls"
}
github() { # <pr-state> <issue-state> [pr-head]
  printf '%s\n' "$1" >"$MOCK_DIR/pr-state"
  printf '%s\n' "$2" >"$MOCK_DIR/issue-state"
  printf '%s\n' "${3:-$H}" >"$MOCK_DIR/pr-head"
}
calls() { # <pattern>: count of logged gh calls starting with it
  local count
  count="$(grep -c "^$1" "$MOCK_DIR/calls" || true)"
  printf '%s\n' "$count"
}
no_calls() { [[ "$(calls "$1")" -eq 0 ]] || die "unexpected gh call $1: $(cat "$MOCK_DIR/calls")"; }

new_branch() { # a pushed issue branch with its own commit; H is its head
  git -C "$repo" checkout -q -B "$branch" main
  printf '%s\n' "$issue" >"$repo/issue-$issue.txt"
  git -C "$repo" add "issue-$issue.txt"
  git -C "$repo" commit -qm "issue $issue"
  git -C "$repo" push -q -u origin "$branch"
  H="$(git -C "$repo" rev-parse HEAD)"
  printf '%s\n' "$H" >"$MOCK_DIR/pr-head"
}
start_run() {
  run "$ledger" begin "$issue" --mode AUTO --input-head "$H" --branch "$branch"
  check 0 '.resumed == false'
  run_id="$(jq -r .runId <<<"$out" | tr -d '\r')"
}
restart() { # the new process of a restart: same run, nothing new
  run "$ledger" begin "$issue" --mode AUTO --input-head "$H" --branch "$branch"
  check 0 ".resumed == true and .runId == \"$run_id\""
}
mark() { run "$ledger" checkpoint "$issue" "$@"; check 0 '.recorded == true'; }
fixture_run() { start_run; mark plan_accepted; mark package_complete --key a; }
through_pr() { # a run up to a PR on head H
  start_run
  mark verifier_verdict --key PASS --head "$H"
  mark pr_created --pr 10 --head "$H"
}
through_merge() {
  through_pr
  mark ci_passed --pr 10 --head "$H"
  mark merged --pr 10 --head "$H"
}

lines() { if [[ -f "$log" ]]; then wc -l <"$log" | tr -d ' '; else echo 0; fi; }
last_record() { tail -n 1 "$log" | tr -d '\r'; }
last() { jq -e "$1" <<<"$(last_record)" >/dev/null || die "last record mismatch $1: $(last_record)"; }
freeze() { cp "$log" "$MOCK_DIR/frozen"; }
frozen() { cmp -s "$log" "$MOCK_DIR/frozen" || die "ledger changed: $1"; }
digest() { jq -cS 'del(.hash)' <<<"$1" | tr -d '\r' | sha256sum | awk '{print $1}'; }
rehash() { jq -c --arg hash "$(digest "$1")" '.hash = $hash' <<<"$1" | tr -d '\r'; }
put_line() { # <n> <line>: the file bytes of every other line stay
  { head -n "$(($1 - 1))" "$log"; printf '%s\n' "$2"; tail -n "+$(($1 + 1))" "$log"; } >"$MOCK_DIR/rewrite"
  cp "$MOCK_DIR/rewrite" "$log"
}
line_at() { sed -n "$1p" "$log" | tr -d '\r'; }
edit_raw() { put_line "$1" "$(jq -c "$2" <<<"$(line_at "$1")" | tr -d '\r')"; }
edit_hashed() { put_line "$1" "$(rehash "$(jq -c "$2" <<<"$(line_at "$1")" | tr -d '\r')")"; }
flip_hash() { edit_raw "$1" '.hash |= (if startswith("0") then "1" else "0" end + .[1:])'; }
sync_head() { jq -c '{schema:1,seq,hash}' <<<"$(last_record)" | tr -d '\r' >"$head_file"; }
tear() { printf '{"schema":1,"seq":' >>"$log"; }
expect_corrupt() { # <reason>
  run "$ledger" resume "$issue"
  check 7 ".action == \"technical_recovery\" and .stopReason == \"ledger_corrupt\" and .class == \"AUTO_TECHNICAL_FAILED\" and .reason == \"$1\""
  run "$ledger" verify "$issue"
  check 7 ".valid == false and .reason == \"$1\""
  no_calls ''
}

case_abort() {
  fixture_run
  cp "$head_file" "$MOCK_DIR/behind"
  mark package_complete --key single --head "$H"
  # A kill between the log mv and the head write leaves the head one behind.
  cp "$MOCK_DIR/behind" "$head_file"
  restart
  run "$ledger" resume "$issue"
  check 0 '.action == "resume" and .next == "verify" and .lastSafeCheckpoint == "package_complete"
    and .completed == ["plan_accepted","package_complete"] and .completedPackages == ["a","single"]'
  [[ "$(jq -r .seq "$head_file" | tr -d '\r')" -eq 3 ]] || die 'head fixture is not one behind'
  run "$ledger" transition "$issue" --phase fix
  check 0 '.recorded == true and .seq == 5'
  [[ "$(jq -r .seq "$head_file" | tr -d '\r')" -eq 5 ]] || die 'append did not repair the head'
}

case_auditable() {
  start_run
  run "$ledger" transition "$issue" --phase implementation --ctx wp-a --state recovering; want 0
  run "$ledger" transition "$issue" --state running; want 0
  mark plan_accepted
  run "$ledger" finish "$issue" technical-failed; want 0
  run "$ledger" verify "$issue"
  check 0 '.valid == true and .records == 5'
  run "$ledger" log "$issue"; want 0
  local line previous=genesis seq=0
  while IFS= read -r line; do
    seq=$((seq + 1))
    jq -e --argjson seq "$seq" --arg previous "$previous" --arg hash "$(digest "$line")" --arg run "$run_id" \
      '.seq == $seq and .prevHash == $previous and .hash == $hash and .runId == $run' <<<"$line" >/dev/null \
      || die "record $seq does not chain: $line"
    previous="$(jq -r .hash <<<"$line" | tr -d '\r')"
  done <<<"$out"
  [[ "$seq" -eq 5 ]] || die "log printed $seq records"
  jq -es 'map(.event) == ["begin","transition","transition","checkpoint","finish"]
    and map(.state) == ["running","recovering","running","running","stopped"]' <<<"$out" >/dev/null || die "audit trail: $out"
  freeze
  run "$ledger" transition "$issue" --state completed
  check 4 '.error == "invalid_value" and .field == "state"'
  run "$ledger" transition "$issue" --state nonsense
  check 4 '.field == "state"'
  frozen 'refused transition'
  restart
  last '.event == "reopen" and .state == "running" and .finalOutcome == null and .recoveryCount == 1'
}

case_paused_resume() {
  fixture_run
  run "$ledger" transition "$issue" --phase implementation --ctx wp-a --state paused
  check 0 '.recorded == true'
  last '.state == "paused" and .ctx == "wp-a"'
  freeze
  restart
  frozen 'begin on a paused run'
  last '.state == "paused" and .ctx == "wp-a"'
  run "$ledger" resume "$issue"
  check 0 '.action == "resume" and .next == "implement" and .next != "plan"
    and .paused == ["wp-a"] and .lastSafeCheckpoint == "package_complete"
    and .completed == ["plan_accepted","package_complete"] and .completedPackages == ["a"]'
  frozen 'resume on a paused run'
  run "$ledger" verify "$issue"
  check 0 '.valid == true and .records == 4'
}

case_paused_without_checkpoint() {
  start_run
  run "$ledger" transition "$issue" --phase implementation --ctx wp-a --state paused
  check 0 '.recorded == true'
  run "$ledger" resume "$issue"
  check 0 '.action == "resume" and .next == "implement" and .paused == ["wp-a"]
    and .completed == [] and .lastSafeCheckpoint == null'
}

case_paused_transitions() {
  start_run
  run "$ledger" transition "$issue" --state paused; check 0 '.recorded == true'
  run "$ledger" transition "$issue" --state running; check 0 '.recorded == true'
  run "$ledger" transition "$issue" --state recovering; check 0 '.recorded == true'
  run "$ledger" transition "$issue" --state paused; check 0 '.recorded == true'
  freeze
  run "$ledger" transition "$issue" --state completed
  check 4 '.error == "invalid_value" and .field == "state"'
  frozen 'paused to completed refused'
  run "$ledger" transition "$issue" --state stopped; check 0 '.recorded == true'
  run "$ledger" transition "$issue" --state running; check 0 '.recorded == true'
  run "$ledger" transition "$issue" --state completed; check 0 '.recorded == true'
  freeze
  run "$ledger" transition "$issue" --state paused
  check 4 '.error == "invalid_value" and .field == "state"'
  frozen 'completed to paused refused'
  run "$ledger" verify "$issue"
  check 0 '.valid == true and .records == 8'
}

case_tampered() {
  fixture_run
  freeze
  edit_raw 2 '.phase = "fix"'
  run "$ledger" verify "$issue"
  check 7 '.valid == false and .reason == "hash_mismatch"'
  run "$ledger" guard "$issue" merge
  check 7 '.result == "ledger_corrupt" and .reason == "hash_mismatch"'
  cp "$MOCK_DIR/frozen" "$log"
  # A forger who rehashes the record still breaks the chain behind it.
  edit_hashed 2 '.phase = "fix"'
  run "$ledger" verify "$issue"
  check 7 '.reason == "chain_break"'
  cp "$MOCK_DIR/frozen" "$log"
  run "$ledger" verify "$issue"
  check 0 '.valid == true'
}

case_duplicate() {
  fixture_run
  freeze
  run "$ledger" checkpoint "$issue" plan_accepted
  check 0 '.recorded == false and .duplicate == true'
  run "$ledger" checkpoint "$issue" package_complete --key a
  check 0 '.recorded == false and .duplicate == true'
  frozen 'duplicate checkpoint'
  mark package_complete --key b
  [[ "$(lines)" -eq 4 ]] || die 'another key is a new checkpoint'
}

case_restart_verifier() {
  start_run
  mark plan_accepted
  mark package_complete --key single
  mark verifier_verdict --key PASS --head "$H"
  restart
  run "$ledger" resume "$issue"
  check 0 '.next == "prepare" and .lastSafeCheckpoint == "verifier_verdict"
    and (.completed | index("verifier_verdict") != null) and .skip == [] and .pr == null'
  [[ "$(lines)" -eq 4 ]] || die 'resume appended without GitHub news'
}

case_restart_pr() {
  through_pr
  github OPEN OPEN
  restart
  run "$ledger" resume "$issue"
  check 0 '.next == "ci" and .pr == 10 and .skip == ["pr_create"] and .reconciled == [] and .revoked == []'
}

case_restart_merge() {
  through_merge
  github MERGED OPEN
  restart
  run "$ledger" resume "$issue"
  check 0 '.next == "close" and (.skip | index("merge") != null) and (.skip | index("close") == null)
    and .reconciled == [] and .revoked == []'
  no_calls 'pr merge'
}

case_concurrent() {
  local first second rc_one=0 rc_two=0
  (cd "$repo" && bash "$ledger" begin "$issue" --mode AUTO --input-head "$H" --branch "$branch") >"$MOCK_DIR/one" 2>&1 &
  first=$!
  (cd "$repo" && bash "$ledger" begin "$issue" --mode AUTO --input-head "$H" --branch "$branch") >"$MOCK_DIR/two" 2>&1 &
  second=$!
  wait "$first" || rc_one=$?
  wait "$second" || rc_two=$?
  [[ "$rc_one" -eq 0 && "$rc_two" -eq 0 ]] || die "begin exits $rc_one $rc_two: $(cat "$MOCK_DIR/one" "$MOCK_DIR/two")"
  jq -es 'length == 2 and .[0].runId == .[1].runId and (map(.resumed) | sort == [false, true])' \
    "$MOCK_DIR/one" "$MOCK_DIR/two" >/dev/null || die "two runs: $(cat "$MOCK_DIR/one" "$MOCK_DIR/two")"
  [[ "$(lines)" -eq 1 ]] || die "expected one begin record, got $(lines)"
  run "$ledger" verify "$issue"
  check 0 '.valid == true'
}

case_github_ahead() {
  through_pr
  github MERGED OPEN
  run "$ledger" resume "$issue"
  check 0 '.next == "close" and .reconciled == ["merged"] and .revoked == [] and (.skip | index("merge") != null)'
  last '.event == "reconcile" and .source == "github" and .checkpoint == "merged"'
  run "$ledger" verify "$issue"
  check 0 '.valid == true'
  # No checkpoint at all: the PR is found through the branch of the run.
  use_issue "$((issue + 1))"
  start_run
  github MERGED CLOSED
  rm -f "$MOCK_DIR/remote-branch"
  run "$ledger" resume "$issue"
  check 0 '.next == "complete" and .pr == 10 and .reconciled == ["pr_created","merged","issue_closed"]'
  [[ "$(calls 'pr list')" -eq 1 ]] || die 'the PR was not looked up by branch'
}

case_ledger_ahead() {
  through_merge
  github OPEN OPEN
  run "$ledger" resume "$issue"
  check 0 '.next == "ci" and (.revoked | sort == ["ci_passed","merged"]) and .reconciled == []
    and (.skip | index("merge") == null) and (.completed | index("merged") == null)'
  last '.event == "revoke" and .source == "github"'
  no_calls 'pr merge'
  run "$ledger" guard "$issue" prepare
  check 0 '.result == "valid"'
  # A moved PR head also voids the verdict of the old head.
  use_issue "$((issue + 1))"
  through_merge
  github OPEN OPEN "$H2"
  run "$ledger" resume "$issue"
  check 0 '.next == "ci" and (.revoked | sort == ["ci_passed","merged","verifier_verdict"])'
  # A PR closed unmerged ends the run instead of trusting the ledger.
  use_issue "$((issue + 1))"
  through_merge
  github CLOSED OPEN
  run "$ledger" resume "$issue"
  check 0 '.action == "stop" and .next == "stop" and .stopReason == "merge_failed"'
}

case_repeat_resume() {
  through_pr
  github MERGED OPEN
  run "$ledger" resume "$issue"
  check 0 '.reconciled == ["merged"]'
  freeze
  run "$ledger" resume "$issue"
  check 0 '.reconciled == [] and .revoked == [] and .next == "close"'
  run "$ledger" resume "$issue"
  check 0 '.reconciled == [] and .revoked == []'
  frozen 'repeat resume after reconcile'
  use_issue "$((issue + 1))"
  through_merge
  github OPEN OPEN
  run "$ledger" resume "$issue"
  check 0 '.revoked != []'
  freeze
  run "$ledger" resume "$issue"
  check 0 '.reconciled == [] and .revoked == []'
  frozen 'repeat resume after revoke'
}

case_transient() {
  through_pr
  github MERGED OPEN
  freeze
  : >"$MOCK_DIR/fail-all"
  run "$ledger" resume "$issue"
  check 6 '.error == "github_transient"'
  rm -f "$MOCK_DIR/fail-all"
  : >"$MOCK_DIR/fail-issue"
  run "$ledger" resume "$issue"
  check 6 '.error == "github_transient"'
  frozen 'transient GitHub with a known PR'
  use_issue "$((issue + 1))"
  start_run
  freeze
  : >"$MOCK_DIR/fail-all"
  run "$ledger" resume "$issue"
  check 6 '.error == "github_transient"'
  frozen 'transient GitHub during the PR lookup'
}

case_corrupt_fixture() {
  local base="$issue"
  fixture_run
  tear
  expect_corrupt malformed_line

  use_issue "$((base + 1))"
  fixture_run
  flip_hash 2
  expect_corrupt hash_mismatch

  use_issue "$((base + 2))"
  fixture_run
  sed -i '2d' "$log"
  expect_corrupt seq_gap

  use_issue "$((base + 3))"
  fixture_run
  sed -i '3d' "$log"
  expect_corrupt truncated

  use_issue "$((base + 4))"
  fixture_run
  edit_hashed 3 '.runId = "1-abcdef"'
  sync_head
  expect_corrupt run_mismatch

  use_issue "$((base + 5))"
  fixture_run
  run "$ledger" finish "$issue" technical-failed; want 0
  local forged
  forged="$(jq -c '.seq += 1 | .prevHash = .hash | .state = "completed" | .event = "transition" | .finalOutcome = null' <<<"$(last_record)" | tr -d '\r')"
  printf '%s\n' "$(rehash "$forged")" >>"$log"
  sync_head
  expect_corrupt illegal_transition

  # Further truncation shapes: an empty log, and a head without its log.
  use_issue "$((base + 6))"
  fixture_run
  : >"$log"
  expect_corrupt truncated
  use_issue "$((base + 7))"
  fixture_run
  rm -f "$log"
  expect_corrupt truncated
}

case_corrupt_appends_nothing() {
  fixture_run
  tear
  freeze
  run "$ledger" begin "$issue" --mode AUTO --input-head "$H" --branch "$branch"
  check 7 '.error == "ledger_corrupt"'
  run "$ledger" transition "$issue" --phase fix
  check 7 '.error == "ledger_corrupt"'
  run "$ledger" checkpoint "$issue" merged --pr 10
  check 7 '.error == "ledger_corrupt"'
  run "$ledger" finish "$issue" completed
  check 7 '.error == "ledger_corrupt"'
  run "$ledger" resume "$issue"
  want 7
  frozen 'torn tail'
  # The whole chain is read by begin and resume, so a middle record stops them too.
  use_issue "$((issue + 1))"
  fixture_run
  flip_hash 2
  freeze
  run "$ledger" begin "$issue" --mode AUTO --input-head "$H" --branch "$branch"
  check 7 '.error == "ledger_corrupt" and .reason == "hash_mismatch"'
  run "$ledger" resume "$issue"
  want 7
  frozen 'flipped middle hash'
}

case_quarantine() {
  fixture_run
  run "$ledger" quarantine "$issue"
  want 3
  json '.error == "not_corrupt"'
  tear
  run "$ledger" quarantine "$issue"
  want 0
  local target="$(tail -n 1 <<<"$out")"
  [[ "$target" == "$recovery"/ledger-corrupt-*.jsonl && -f "$target" ]] || die "no quarantine file: $out"
  [[ ! -e "$log" && ! -e "$head_file" ]] || die 'the invalid ledger stayed in place'
  [[ -n "$(ls "$recovery"/ledger-corrupt-*.head.json)" ]] || die 'the head was not moved'
  run "$ledger" guard "$issue" merge
  check 0 '.result == "no_ledger"'
  run "$ledger" begin "$issue" --mode AUTO --input-head "$H" --branch "$branch"
  check 0 ".resumed == false and .runId != \"$run_id\""
  [[ "$(lines)" -eq 1 ]] || die 'the new run did not start at seq 1'
  run "$ledger" verify "$issue"
  check 0 '.valid == true and .records == 1'
}

case_secret() {
  fixture_run
  freeze
  run "$ledger" checkpoint "$issue" plan_accepted --evidence "logs/$fixture_token"
  check 4 '.error == "invalid_value" and .field == "evidenceRefs"'
  [[ "$out" != *"$fixture_token"* ]] || die 'refusal echoed the token'
  run "$ledger" checkpoint "$issue" package_complete --key "$fixture_token"
  check 4 '.field == "key"'
  [[ "$out" != *"$fixture_token"* ]] || die 'refusal echoed the token'
  frozen 'refused secret'
  # A hand-edited record passes the hash, but verify rechecks the values.
  edit_hashed 3 ".evidenceRefs = [\"logs/$fixture_token\"]"
  sync_head
  expect_corrupt invalid_value
}

case_secret_prefix() { # <prefix>: key, evidence and hand-placed record
  fixture_run
  local token="$1$(printf 'f%.0s' {1..36})"
  freeze
  run "$ledger" checkpoint "$issue" package_complete --key "$token"
  check 4 '.error == "invalid_value" and .field == "key"'
  [[ "$out" != *"$token"* ]] || die 'key refusal echoed the token'
  frozen 'refused secret key'
  run "$ledger" checkpoint "$issue" fixer_handoff --evidence "logs/$token.log"
  check 4 '.error == "invalid_value" and .field == "evidenceRefs"'
  [[ "$out" != *"$token"* ]] || die 'evidence refusal echoed the token'
  frozen 'refused secret evidence'
  edit_hashed 3 ".evidenceRefs = [\"logs/$token.log\"]"
  sync_head
  expect_corrupt invalid_value
  run "$ledger" guard "$issue" prepare
  check 7 '.result == "ledger_corrupt" and .reason == "invalid_value"'
}

case_secret_ghs() { case_secret_prefix ghs_; }
case_secret_ghu() { case_secret_prefix ghu_; }
case_secret_ghr() { case_secret_prefix ghr_; }
case_secret_glpat() { case_secret_prefix glpat-; }

case_large() {
  fixture_run
  freeze
  run "$ledger" checkpoint "$issue" merged --evidence "a$long_value"
  check 4 '.field == "evidenceRefs"'
  run "$ledger" checkpoint "$issue" merged --key "a$long_value"
  check 4 '.field == "key"'
  run "$ledger" checkpoint "$issue" merged --key 'free text'
  check 4 '.field == "key"'
  local refs=() index
  for index in {1..17}; do refs+=("logs/$index"); done
  run "$ledger" checkpoint "$issue" merged --evidence "${refs[@]}"
  check 4 '.field == "evidenceRefs"'
  # Each value fits, the record does not.
  refs=()
  for index in {1..16}; do refs+=("$long_value"); done
  run "$ledger" checkpoint "$issue" merged --key "$long_value" --evidence "${refs[@]}"
  check 4 '.field == "record"'
  [[ "$out" != *"$long_value"* ]] || die 'refusal echoed the value'
  frozen 'refused large values'
  local list
  list="$(printf '%s\n' "${refs[@]}" | jq -R . | jq -cs . | tr -d '\r')"
  edit_hashed 3 ".evidenceRefs = $list | .key = \"$long_value\""
  sync_head
  expect_corrupt invalid_value
}

case_no_secret_file() {
  fixture_run
  run "$ledger" checkpoint "$issue" plan_accepted --evidence "logs/$fixture_token"; want 4
  run "$ledger" checkpoint "$issue" package_complete --key "$fixture_token"; want 4
  run "$ledger" transition "$issue" --attempt-id "$fixture_token"; want 4
  run "$ledger" begin "$issue" --mode AUTO --input-head "$H" --branch "$fixture_token"; want 4
  (cd "$repo" && . "$ledger" && ledger_hook "$issue" checkpoint merged --key "$fixture_token") >"$MOCK_DIR/hook" 2>&1
  ! grep -qF "$fixture_token" "$MOCK_DIR/hook" || die 'the hook printed the token'
  ! grep -rqF "$fixture_token" "$recovery" || die 'the token reached the recovery directory'
  [[ -z "$(ls -A "$recovery" | grep -F '.ledger' | grep -v '^\.ledger\.lock$' || true)" ]] || die 'a temp file stayed behind'
}

case_stale_attempt() {
  fixture_run
  run "$role" begin "$issue" wp-a --role issue-implementer; want 0
  run "$fence" current "$issue" wp-a; want 0
  local stale current
  stale="$(jq -r .token <<<"$out" | tr -d '\r')"
  run "$role" next "$issue" wp-a --event stalled; want 0
  run "$fence" current "$issue" wp-a; want 0
  current="$(jq -r .token <<<"$out" | tr -d '\r')"
  [[ "$stale" != "$current" ]] || die 'no new generation'
  freeze
  export CLAUDE_ISSUE_ATTEMPT_FENCE="$stale"
  run "$ledger" checkpoint "$issue" plan_accepted --key late
  check 5 '.error == "stale_attempt"'
  run "$ledger" transition "$issue" --phase fix
  check 5 '.error == "stale_attempt"'
  run "$ledger" finish "$issue" completed
  check 5 '.error == "stale_attempt"'
  run "$ledger" begin "$issue" --mode AUTO --input-head "$H" --branch "$branch"
  check 5 '.error == "stale_attempt"'
  frozen 'stale attempt'
  export CLAUDE_ISSUE_ATTEMPT_FENCE="$current"
  run "$ledger" transition "$issue" --phase fix
  check 0 '.recorded == true'
  unset CLAUDE_ISSUE_ATTEMPT_FENCE
}

case_prepare_after_merge() {
  new_branch
  through_merge
  github MERGED OPEN
  git -C "$repo" commit -q --allow-empty -m 'late local work'
  local remote
  remote="$(git -C "$tmp/origin.git" rev-parse "refs/heads/$branch")"
  run "$atomic" prepare "$issue"
  check 7 '.result == "already_merged"'
  no_calls 'pr create'
  [[ "$(git -C "$tmp/origin.git" rev-parse "refs/heads/$branch")" == "$remote" ]] || die 'prepare pushed after the merge'
}

case_prepare_reuses_pr() {
  new_branch
  through_pr
  github OPEN OPEN
  freeze
  restart
  run "$atomic" prepare "$issue"
  check 0 ".pr == 10 and .commit == \"$H\" and .commitCreated == false"
  no_calls 'pr create'
  frozen 'prepare on a recorded PR'
}

case_merge_not_repeated() {
  new_branch
  through_merge
  github MERGED OPEN
  freeze
  restart
  run "$atomic" merge "$issue" 10
  check 0 '.merged == true and .reconciled == true'
  no_calls 'pr merge'
  frozen 'reconciled merge'
  # A merge the ledger missed is recorded from the readback, again without a call.
  use_issue "$((issue + 1))"
  new_branch
  through_pr
  github MERGED OPEN
  run "$atomic" merge "$issue" 10
  check 0 '.merged == true and .reconciled == true'
  no_calls 'pr merge'
  last '.event == "checkpoint" and .checkpoint == "merged" and .pr == 10'
}

case_close_not_repeated() {
  new_branch
  through_merge
  github MERGED OPEN
  run "$close" "$issue" 10
  check 0 '.action == "closed"'
  [[ "$(calls 'issue close')" -eq 1 ]] || die 'the first close did not happen'
  last '.checkpoint == "issue_closed" and .pr == 10'
  freeze
  : >"$MOCK_DIR/calls"
  restart
  run "$close" "$issue" 10
  check 0 '.action == "branch-cleanup"'
  no_calls 'issue close'
  frozen 'repeated close'
}

case_corrupt_blocks_merge() {
  new_branch
  through_pr
  github OPEN OPEN
  flip_hash 2
  run "$atomic" merge "$issue" 10
  check 7 '.result == "ledger_corrupt" and .reason == "hash_mismatch"'
  no_calls 'pr merge'
}

case_corrupt_blocks_close() {
  new_branch
  through_merge
  github MERGED OPEN
  flip_hash 2
  run "$close" "$issue" 10
  check 7 '.result == "ledger_corrupt"'
  no_calls 'issue close'
  no_calls 'api --method'
}

case_merged_readback() {
  new_branch
  through_pr
  github MERGED OPEN
  tear
  freeze
  run "$atomic" merge "$issue" 10
  check 0 '.merged == true and .reconciled == true'
  no_calls 'pr merge'
  [[ "$err" == *'execution-ledger: checkpoint of issue'* ]] || die "no hook line: $err"
  frozen 'corrupt ledger after a merged readback'
}

case_recovery_feed() {
  start_run
  mkdir -p "$workflow/plan"
  jq -cn --arg body $'## Acceptance criteria\n- [ ] One\n- [ ] Two' '{body:$body}' >"$workflow/issue.json"
  printf '%s\n' '| Criterion | Test |' '| AC-1 | check |' >"$workflow/plan/acceptance-matrix.md"
  run "$role" begin "$issue" wp-a --role issue-implementer; want 0
  last '.event == "transition" and .ctx == "wp-a" and .phase == "implementation" and .role == "issue-implementer"
    and (.attemptId | type == "string") and .generation == 1 and .state == "running"
    and (.stallDeadline | type == "string") and .profile.stage == "primary"'
  run "$role" next "$issue" wp-a --event stalled; want 0
  last '.state == "recovering" and .generation == 2'
  run "$role" begin "$issue" role-verify --role acceptance-verifier; want 0
  last '.state == "running" and .phase == "acceptanceVerification" and .ctx == "role-verify"'
  run "$verify" begin "$issue"; want 0
  run "$verify" next "$issue" --event fail --criteria 1/1/0; want 0
  last '.checkpoint == "verifier_verdict" and .key == "FAIL"'
  run "$verify" next "$issue" --event fix_ready; want 0
  last '.checkpoint == "fixer_handoff"'
  run "$verify" next "$issue" --event pass --criteria 2/0/0; want 0
  last '.checkpoint == "verifier_verdict" and .key == "PASS"'
  run "$ci" begin "$issue" 10 "$H"; want 0
  run "$ci" next "$issue" --event ci_success --head "$H"
  check 0 '.action == "gate"'
  last ".checkpoint == \"ci_passed\" and .pr == 10 and .inputHeadSha == \"$H\""
  github OPEN OPEN
  run "$ledger" verify "$issue"
  check 0 '.valid == true'
}

case_summary_feed() {
  start_run
  run "$summary" start "$issue" AUTO; want 0
  run "$summary" set "$issue" planApproval=auto-approved; want 0
  last '.event == "checkpoint" and .checkpoint == "plan_accepted"'
  local class outcome
  class="$(jq -r '.recoverClasses[0]' "$taxonomy" | tr -d '\r')"
  run "$summary" recover "$issue" "$class"; want 0
  last '.event == "transition" and .recoveryCount == 1'
  run "$summary" stop "$issue" ledger_corrupt; want 0
  outcome="$(jq -r .finalOutcome <<<"$out" | tr -d '\r')"
  last ".event == \"finish\" and .state == \"stopped\" and .finalOutcome == \"$outcome\""
  restart
  run "$summary" start "$issue" AUTO; want 0
  run "$summary" set "$issue" verification=PASS closeResult=CLOSED; want 0
  run "$summary" complete "$issue"; want 0
  last '.event == "finish" and .state == "completed" and .finalOutcome == "completed"'
  run "$ledger" resume "$issue"
  check 0 '.action == "done"'
}

case_events() {
  run "$ledger" events "$issue"
  check 3 '.error == "no_ledger"'
  fixture_run
  run "$ledger" transition "$issue" --phase fix --state recovering --ctx fix-1 --attempt-id a1 --generation 2
  want 0
  run "$ledger" finish "$issue" technical-failed
  want 0
  restart
  freeze
  local head_before files_before
  head_before="$(cat "$head_file")"
  files_before="$(ls -A "$recovery")"
  run "$ledger" events "$issue"
  want 0
  jq -se --slurpfile raw "$log" --argjson issue "$issue" '
    (map(keys_unsorted) | unique) == [["schema","seq","at","event","runId","issue","pr","ctx","attemptId","generation","state","prevState","finalOutcome","hash"]]
    and map(.event) == ["begin","checkpoint","checkpoint","transition","finish","reopen"]
    and map(.state) == ["running","running","running","recovering","stopped","running"]
    and map(.prevState) == [null,"running","running","running","recovering","stopped"]
    and map([.seq,.hash,.runId,.at]) == ($raw | map([.seq,.hash,.runId,.at]))
    and all(.[]; .schema == 1 and .issue == $issue)
    and .[3].ctx == "fix-1" and .[3].attemptId == "a1" and .[3].generation == 2
    and .[4].finalOutcome == "technical-failed"' <<<"$out" >/dev/null || die "projection: $out"
  [[ "$out" != *"$branch"* ]] || die 'events printed the branch'
  frozen events
  [[ "$(cat "$head_file")" == "$head_before" && "$(ls -A "$recovery")" == "$files_before" ]] || die 'events changed the recovery files'
  run "$ledger" events "$issue" extra
  want 64
}

case_events_archived() {
  local ids=() archive i
  for i in 1 2; do
    start_run
    ids+=("$run_id")
    run "$ledger" finish "$issue" completed
    want 0
  done
  start_run
  ids+=("$run_id")
  # A quarantined file is never read.
  printf 'broken\n' >"$recovery/ledger-corrupt-1.jsonl"
  run "$ledger" events "$issue"
  want 0
  jq -se --arg a "${ids[0]}" --arg b "${ids[1]}" --arg c "${ids[2]}" '
    map([.runId,.seq,.event,.prevState]) == [[$a,1,"begin",null],[$a,2,"finish","running"],
      [$b,1,"begin",null],[$b,2,"finish","running"],[$c,1,"begin",null]]' <<<"$out" >/dev/null || die "archived: $out"
  # A corrupt archived run stops the command before the first line.
  archive="$recovery/ledger-${ids[0]}.jsonl"
  cp "$archive" "$MOCK_DIR/archive"
  jq -c 'if .seq == 1 then .key = "other" else . end' "$MOCK_DIR/archive" | tr -d '\r' >"$archive"
  run "$ledger" events "$issue"
  check 7 '.error == "ledger_corrupt" and .reason == "hash_mismatch"'
  [[ "$(wc -l <<<"$out")" -eq 1 ]] || die "events before the corrupt archive: $out"
  head -n 1 "$MOCK_DIR/archive" >"$archive"
  run "$ledger" events "$issue"
  check 7 '.error == "ledger_corrupt" and .reason == "truncated"'
  cp "$MOCK_DIR/archive" "$archive"
  run "$ledger" events "$issue"
  want 0
}

case_events_corrupt() {
  fixture_run
  flip_hash 2
  freeze
  run "$ledger" events "$issue"
  check 7 '.error == "ledger_corrupt" and .reason == "hash_mismatch"'
  [[ "$(wc -l <<<"$out")" -eq 1 ]] || die "events of a corrupt ledger: $out"
  frozen 'events of a corrupt ledger'
}

# A copy of the scripts with a stub service: the hook runs after the write and the
# unlock (the stub reads events, which takes the lock) and changes no result.
case_notification_hook() {
  local copy="$MOCK_DIR/plugin" hooks="$MOCK_DIR/hooks" plain
  mkdir -p "$copy/scripts" "$MOCK_DIR/notifications"
  cp "$plugin_root"/scripts/*.sh "$copy/scripts/"
  cp "$plugin_root"/*.json "$copy/"
  cat >"$copy/scripts/notification-service.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$MOCK_DIR/hooks"
if [[ "$3" == ledger ]]; then
  CLAUDE_ISSUE_FENCE_LOCK_SECONDS=1 bash "${BASH_SOURCE[0]%/*}/execution-ledger.sh" events "$5" | tail -n 1 | jq -r .event >>"$MOCK_DIR/hooks"
fi
echo noise
exit 9
EOF
  export CLAUDE_ISSUE_NOTIFICATIONS_DIR="$MOCK_DIR/notifications"
  ledger="$copy/scripts/execution-ledger.sh"
  summary="$copy/scripts/workflow-summary.sh"
  start_run
  [[ ! -e "$hooks" ]] || die 'the hook ran without a configuration'
  echo '{}' >"$MOCK_DIR/notifications/config.json"
  run "$ledger" transition "$issue" --phase fix
  check 0 '. == {"recorded":true,"seq":2}'
  [[ "$(wc -l <<<"$out")" -eq 1 && "$err" == *notification-hook* ]] || die "hook output: $out $err"
  mark plan_accepted
  run "$ledger" finish "$issue" completed
  check 0 '. == {"recorded":true,"seq":4}'
  run "$ledger" finish "$issue" no-such-outcome
  want 4
  [[ "$(tr -d '\r' <"$hooks")" == "on-event --source ledger --issue $issue
transition
on-event --source ledger --issue $issue
finish" ]] || die "ledger hooks: $(cat "$hooks")"
  # The summary has the same bytes, stdout and exit code with and without the hook.
  rm -f "$hooks"
  CLAUDE_ISSUE_NOTIFICATIONS=off run "$summary" start "$issue" APPROVE
  want 0
  plain="$out$(cat "$workflow/workflow-summary.json")"
  [[ ! -e "$hooks" ]] || die 'the disabled hook ran'
  run "$summary" start "$issue" APPROVE
  want 0
  [[ "$out$(cat "$workflow/workflow-summary.json")" == "$plain" ]] || die "summary changed by the hook: $out"
  run "$summary" set "$issue" route=SINGLE_FAST_PATH
  want 0
  run "$summary" stop "$issue" awaiting_manual_pr
  want 0
  [[ "$(grep -c '^on-event --source summary' "$hooks")" -eq 2 ]] || die "summary hooks: $(cat "$hooks")"
}

summary_stdout() { # the APPROVE path; the issue number is the only difference
  local class
  class="$(jq -r '.recoverClasses[0]' "$taxonomy" | tr -d '\r')"
  : >"$MOCK_DIR/summary"
  run "$summary" start "$issue" APPROVE; want 0; printf '%s\n' "$out" >>"$MOCK_DIR/summary"
  run "$summary" set "$issue" planApproval=manual; want 0; printf '%s\n' "$out" >>"$MOCK_DIR/summary"
  run "$summary" recover "$issue" "$class"; want 0; printf '%s\n' "$out" >>"$MOCK_DIR/summary"
  run "$summary" stop "$issue" verification_blocked; want 0; printf '%s\n' "$out" >>"$MOCK_DIR/summary"
  sed -i "s/\"issue\":$issue/\"issue\":0/" "$MOCK_DIR/summary"
}

case_no_ledger() {
  local fed="$MOCK_DIR" stem="$issue"
  start_run
  summary_stdout
  use_issue "$((stem + 1))"
  summary_stdout
  cmp -s "$fed/summary" "$MOCK_DIR/summary" || die 'a ledger changed the summary stdout'
  [[ -z "$err" ]] || die "summary stderr without a ledger: $err"
  new_branch
  github OPEN OPEN
  run "$role" begin "$issue" wp-a --role issue-implementer; want 0
  run "$ci" begin "$issue" 10 "$H"; want 0
  run "$ci" next "$issue" --event ci_success --head "$H"; want 0
  run "$ledger" guard "$issue" merge
  check 0 '.result == "no_ledger"'
  run "$ledger" resume "$issue"
  check 3 '.error == "no_ledger"'
  use_issue "$((stem + 2))"
  new_branch
  run "$atomic" prepare "$issue"
  check 0 '.pr == 10 and .commitCreated == false'
  [[ "$(calls 'pr create')" -eq 1 ]] || die 'prepare without a ledger did not create the PR'
  printf 'MERGED\n' >"$MOCK_DIR/pr-state"
  run "$atomic" merge "$issue" 10
  check 0 '.merged == true'
  [[ -z "$err" ]] || die "merge stderr without a ledger: $err"
  run "$close" "$issue" 10
  check 0 '.action == "closed"'
  [[ "$err" != *execution-ledger* ]] || die "close stderr without a ledger: $err"
  local n
  for n in 1 2; do
    [[ -z "$(find "$repo/.claude/worktrees/workflow/issue-$((stem + n))" -name '*ledger*' 2>/dev/null)" ]] \
      || die 'a ledger file appeared on the APPROVE path'
  done
}

case_package_feed() {
  new_branch
  start_run
  mkdir -p "$workflow/packages"
  cat >"$workflow/packages.ini" <<INI
mode = parallel
issue = $issue
[alpha]
goal = Alpha
owns = alpha.txt
test = test-alpha
[beta]
goal = Beta
owns = beta.txt
test = test-beta
INI
  printf 'Package\n' >"$workflow/packages/wp-alpha.md"
  printf 'Package\n' >"$workflow/packages/wp-beta.md"
  run "$packages" create "$issue" "$branch" alpha beta; want 0
  local id worktree
  for id in alpha beta; do
    worktree="$repo/.claude/worktrees/issue-$issue/wp-$id"
    printf '%s\n' "$id" >"$worktree/$id.txt"
    git -C "$worktree" add "$id.txt"
    git -C "$worktree" commit -qm "$id"
  done
  run "$packages" merge "$issue" "$branch" "issue/$issue-wp-alpha" "issue/$issue-wp-beta"; want 0
  local merged
  merged="$(jq -r .head <<<"${out##*$'\n'}" | tr -d '\r')"
  last ".checkpoint == \"merge_complete\" and .key == \"$merged\" and .inputHeadSha == \"$merged\""
  run "$packages" finalize "$issue" "$branch"; want 0
  last ".checkpoint == \"merge_complete\" and .key == \"final\" and .inputHeadSha == \"$merged\""
  git -C "$repo" reset -q --hard
  run "$ledger" resume "$issue"
  check 0 '.next == "verify"'
}

failed=0
issue_cursor=100
beat() { # <attempt> <kind>
  run "$ledger" heartbeat "$issue" --ctx wp-a --attempt-id "$1" --generation 1 --kind "$2" --stall-deadline 2030-01-01T00:00:00Z
}
stall() { run "$ledger" stalled "$issue" --ctx wp-a --attempt-id "$1" --generation 1; }
age_progress() { # the last record claims an old material progress; the chain stays intact
  edit_hashed "$(lines)" '.lastMaterialProgressAt = "2020-01-01T00:00:00Z"'
  sync_head
}

case_heartbeat() {
  fixture_run
  age_progress
  run "$ledger" transition "$issue" --phase fix
  check 0 '.recorded == true'
  last '.lastMaterialProgressAt == "2020-01-01T00:00:00Z"'
  beat wp-a-1-x commit
  check 0 '.recorded == true'
  last '.event == "heartbeat" and .key == "commit" and .ctx == "wp-a" and .attemptId == "wp-a-1-x"
    and .generation == 1 and .stallDeadline == "2030-01-01T00:00:00Z" and .schema == 1 and .checkpoint == null
    and .lastMaterialProgressAt == .at'
  # An epoch deadline is normalised as in transition.
  run "$ledger" heartbeat "$issue" --ctx wp-a --attempt-id wp-a-1-x --generation 1 --kind diff --stall-deadline 1893456000
  check 0 '.recorded == true'
  last '.stallDeadline == "2030-01-01T00:00:00Z" and .key == "diff"'
  run "$ledger" verify "$issue"
  check 0 '.valid == true'
  run "$ledger" show "$issue"
  check 0 '.completed == ["plan_accepted","package_complete"] and .lastSafeCheckpoint == "package_complete" and .event == "heartbeat"'
}

case_liveness_refused() {
  start_run
  freeze
  run "$ledger" heartbeat "$issue" --ctx wp-a --attempt-id a --generation 1 --kind commit
  want 64
  run "$ledger" heartbeat "$issue" --ctx wp-a --attempt-id a --generation 1 --stall-deadline 1893456000
  want 64
  run "$ledger" stalled "$issue" --ctx wp-a --attempt-id a
  want 64
  run "$ledger" stalled "$issue" --ctx wp-a --attempt-id a --generation 1 --kind commit
  want 64
  beat wp-a '../kind'
  check 4 '.field == "key"'
  beat 'bad attempt' commit
  check 4 '.field == "attemptId"'
  run "$ledger" stalled "$issue" --ctx 'Bad Ctx' --attempt-id a --generation 1
  check 4 '.field == "ctx"'
  run "$ledger" heartbeat "$issue" --ctx wp-a --attempt-id a --generation x --kind commit --stall-deadline 1893456000
  check 4 '.field == "generation"'
  run "$ledger" heartbeat "$issue" --ctx wp-a --attempt-id a --generation 1 --kind commit --stall-deadline soon
  check 4 '.field == "stallDeadline"'
  frozen 'refused liveness event'
}

case_stalled_once() {
  fixture_run
  age_progress
  stall wp-a-1-x
  check 0 '.recorded == true'
  last '.event == "stalled" and .key == "stall_budget_exceeded" and .attemptId == "wp-a-1-x"
    and .lastMaterialProgressAt == "2020-01-01T00:00:00Z"'
  freeze
  stall wp-a-1-x
  check 0 '.recorded == false and .duplicate == true'
  frozen 'repeated stalled'
  [[ "$(grep -c '"event":"stalled"' "$log")" -eq 1 ]] || die 'stalled twice'
  # A bad value stays refused on a repeat.
  run "$ledger" stalled "$issue" --ctx 'Bad Ctx' --attempt-id wp-a-1-x --generation 1
  check 4 '.field == "ctx"'
  frozen 'refused repeat'
  # A heartbeat in between changes nothing; a new attempt stalls on its own.
  beat wp-a-2-y commit
  check 0 '.recorded == true'
  stall wp-a-1-x
  check 0 '.duplicate == true'
  stall wp-a-2-y
  check 0 '.recorded == true'
  run "$ledger" verify "$issue"
  check 0 '.valid == true'
}

case_stalled_forged() {
  fixture_run
  stall wp-a-1-x
  check 0 '.recorded == true'
  # A correctly chained copy of the stalled record: only the rule can catch it.
  rehash "$(jq -c '.seq += 1 | .prevHash = .hash' <<<"$(last_record)" | tr -d '\r')" >>"$log"
  sync_head
  run "$ledger" verify "$issue"
  check 7 '.valid == false and .reason == "illegal_transition"'
  run "$ledger" guard "$issue" merge
  check 7 '.result == "ledger_corrupt" and .reason == "illegal_transition"'
  expect_corrupt illegal_transition
}

case_liveness_values_forged() {
  fixture_run
  stall wp-a-1-x
  check 0 '.recorded == true'
  freeze
  # The chain holds, the value does not: verify rejects what the CLI never writes.
  edit_hashed 4 '.key = "other"'
  sync_head
  run "$ledger" verify "$issue"
  check 7 '.reason == "invalid_value"'
  cp "$MOCK_DIR/frozen" "$log"
  edit_hashed 4 '.attemptId = null'
  sync_head
  run "$ledger" verify "$issue"
  check 7 '.reason == "invalid_value"'
}

case_old_ledger_valid() {
  # A ledger without either event keeps schema 1 and the same keys, and stays valid.
  fixture_run
  mark verifier_verdict --key PASS --head "$H"
  run "$ledger" verify "$issue"
  check 0 '.valid == true and .records == 4'
  beat wp-a-1-x commit
  check 0 '.recorded == true'
  jq -es 'all(.[]; .schema == 1 and (keys_unsorted | length) == 28)' "$log" >/dev/null || die 'schema changed'
  jq -es 'map(keys_unsorted) | unique | length == 1' "$log" >/dev/null || die 'key order changed'
}

case_resume_ignores_liveness() {
  through_pr
  github OPEN OPEN
  run "$ledger" resume "$issue" --pr 10
  want 0
  local plain="$out"
  beat wp-a-1-x commit
  check 0 '.recorded == true'
  stall wp-a-1-x
  check 0 '.recorded == true'
  run "$ledger" resume "$issue" --pr 10
  want 0
  jq -e --argjson plain "$plain" '. == $plain' <<<"$out" >/dev/null || die "resume changed: $plain / $out"
}

case_liveness_hook() {
  fixture_run
  (
    . "$ledger"
    cd "$repo"
    ledger_hook "$issue" heartbeat --ctx wp-a --attempt-id a --generation 1 --kind commit --stall-deadline 1893456000
    ledger_hook "$issue" stalled --ctx wp-a --attempt-id a --generation 1
    ledger_hook "$issue" stalled --ctx wp-a --attempt-id a --generation 1
    # A refused value fails only its own record, never the caller.
    ledger_hook "$issue" stalled --ctx 'Bad Ctx' --attempt-id b --generation 1 2>/dev/null
    ledger_hook $((issue + 1)) stalled --ctx wp-a --attempt-id a --generation 1
  )
  [[ "$(lines)" -eq 5 ]] || die "hook records: $(lines)"
  [[ ! -e "$workflow/../issue-$((issue + 1))/recovery/ledger.jsonl" ]] || die 'hook created a ledger'
}

next_issue() { issue_cursor=$((issue_cursor + 10)); }
case_body() { # <issue> <function>
  set -eE
  trap 'echo "test-execution-ledger: failed at line $LINENO" >&2' ERR
  use_issue "$1"
  "$2"
}
report() { # <label> <status> [output file]
  if [[ -n "${3:-}" ]]; then cat "$3" >&2; fi
  if (( $2 == 0 )); then
    printf 'pass: %s\n' "$1"
  else
    printf 'fail: %s\n' "$1"
    failed=1
  fi
}
# Cases that never touch the working tree of the fixture repository share it,
# so a slow process start does not multiply by the case count: at most four run
# at a time, reported in their listed order.
run_batch() { # <label> <function> pairs
  local labels=() pids=() outputs=() index status
  while (( $# )); do
    next_issue
    index=${#pids[@]}
    ( case_body "$issue_cursor" "$2" ) >"$tmp/case-$issue_cursor" 2>&1 &
    labels[index]="$1"
    pids[index]=$!
    outputs[index]="$tmp/case-$issue_cursor"
    shift 2
  done
  for index in "${!pids[@]}"; do
    status=0
    wait "${pids[index]}" || status=$?
    report "${labels[index]}" "$status" "${outputs[index]}"
  done
}
# new_branch switches the fixture repository, so these run one at a time.
run_case() {
  local status=0
  next_issue
  ( case_body "$issue_cursor" "$2" ) || status=$?
  report "$1" "$status"
}

run_batch \
  'last safe checkpoint after abort' case_abort \
  'state transitions auditable' case_auditable \
  'tampered record detected' case_tampered \
  'duplicate checkpoint not appended' case_duplicate
run_batch \
  'paused resume preserves checkpoints' case_paused_resume \
  'paused resume does not return to plan' case_paused_without_checkpoint \
  'paused state transitions' case_paused_transitions
run_batch \
  'restart after verifier PASS' case_restart_verifier \
  'restart after PR create' case_restart_pr \
  'restart after merge before close' case_restart_merge \
  'duplicate process resumes same run' case_concurrent
run_batch \
  'GitHub ahead reconciled' case_github_ahead \
  'ledger ahead re-evaluated' case_ledger_ahead \
  'repeat resume appends nothing' case_repeat_resume \
  'transient GitHub changes nothing' case_transient
run_batch \
  'corrupt ledger fixture' case_corrupt_fixture \
  'corrupt ledger appends nothing' case_corrupt_appends_nothing \
  'quarantine then new run' case_quarantine \
  'secret refused' case_secret
run_batch \
  'ghs secret refused' case_secret_ghs \
  'ghu secret refused' case_secret_ghu \
  'ghr secret refused' case_secret_ghr \
  'glpat secret refused' case_secret_glpat
run_batch \
  'large value refused' case_large \
  'no secret in ledger file' case_no_secret_file \
  'stale attempt refused' case_stale_attempt \
  'recovery scripts feed ledger' case_recovery_feed
run_batch \
  'heartbeat recorded' case_heartbeat \
  'liveness values refused' case_liveness_refused \
  'stalled once per attempt' case_stalled_once \
  'forged second stalled rejected' case_stalled_forged
run_batch \
  'forged liveness values rejected' case_liveness_values_forged \
  'old ledger stays valid' case_old_ledger_valid \
  'resume ignores liveness events' case_resume_ignores_liveness \
  'hook writes liveness events' case_liveness_hook
run_batch \
  'events projection' case_events \
  'events archived runs' case_events_archived \
  'events corrupt ledger' case_events_corrupt \
  'notification hook changes no result' case_notification_hook
run_batch 'summary feeds ledger' case_summary_feed
run_case 'prepare refused after merge' case_prepare_after_merge
run_case 'prepare reuses PR after restart' case_prepare_reuses_pr
run_case 'merge not repeated' case_merge_not_repeated
run_case 'close not repeated' case_close_not_repeated
run_case 'corrupt ledger blocks merge' case_corrupt_blocks_merge
run_case 'corrupt ledger blocks close' case_corrupt_blocks_close
run_case 'merged PR readback survives corrupt ledger' case_merged_readback
run_case 'package merge feeds ledger' case_package_feed
run_case 'no ledger no-op' case_no_ledger

if (( failed )); then
  echo 'test-execution-ledger: failed' >&2
  exit 1
fi
echo 'test-execution-ledger: all cases passed'
