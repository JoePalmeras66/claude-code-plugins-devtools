#!/usr/bin/env bash
set -euo pipefail
trap 'echo "test-ci-recovery: failed at line $LINENO" >&2' ERR
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
chain="$plugin_root/scripts/ci-recovery.sh"
atomic="$plugin_root/scripts/atomic-pr.sh"
summary="$plugin_root/scripts/workflow-summary.sh"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
bash -n "$chain"
tmp="$(fixture_tmpdir ci-recovery)"
trap 'rm -rf "$tmp"' EXIT
repo="$tmp/repo"; mkdir -p "$repo" "$tmp/bin"
git -C "$repo" init -q
export MOCK_DIR="$tmp" MOCK_HEAD=1111111111111111111111111111111111111111
export CLAUDE_ISSUE_REPO=owner/repo CLAUDE_ISSUE_BASE_BRANCH=master
export CLAUDE_ISSUE_CI_CHECK=required CLAUDE_ISSUE_CI_POLL_SECONDS=1 CLAUDE_ISSUE_CI_TIMEOUT_SECONDS=2
export FAKE_SLEEP_LOG="$tmp/sleeps"
sha1="$MOCK_HEAD"; sha2=2222222222222222222222222222222222222222; sha3=3333333333333333333333333333333333333333
cat >"$tmp/bin/git" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  'rev-parse --show-toplevel') printf '%s\n' "$MOCK_DIR/repo" ;;
  'rev-parse HEAD') printf '%s\n' "$MOCK_HEAD" ;;
  'branch --show-current') echo issue/9-ci ;;
  *) echo "unexpected git: $*" >&2; exit 99 ;;
esac
EOF
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s HEAD=%s\n' "$*" "$(jq -r '.headRefOid // ""' "$MOCK_DIR/pr.json" 2>/dev/null)" >>"$MOCK_DIR/gh-calls"
case "$1 $2" in
  'pr view')
    if [[ -f "$MOCK_DIR/rate-limit" ]]; then echo 'API rate limit exceeded' >&2; exit 1; fi
    cat "$MOCK_DIR/pr.json" ;;
  *) echo "unexpected gh: $*" >&2; exit 99 ;;
esac
EOF
cat >"$tmp/bin/sleep" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$FAKE_SLEEP_LOG"
EOF
chmod +x "$tmp/bin/git" "$tmp/bin/gh" "$tmp/bin/sleep"
export PATH="$tmp/bin:$PATH"
state_file="$repo/.claude/worktrees/workflow/issue-9/recovery/ci-loop.json"
run() {
  rc=0
  (cd "$repo" && bash "$1" "${@:2}") >"$tmp/out" 2>"$tmp/err" || rc=$?
  out="$(tr -d '\r' <"$tmp/out")"
}
check() {
  local code="$1" filter="$2"
  [[ "$rc" -eq "$code" ]] && jq -e "$filter" <<<"$out" >/dev/null || {
    printf 'expected exit %s and %s, got exit %s: %s; stderr: %s\n' "$code" "$filter" "$rc" "$out" "$(cat "$tmp/err")" >&2; exit 1;
  }
}
begin() { run "$chain" begin 9 10 "$sha1"; check 0 '.schema==1 and .expect=="wait" and .greenHead==null and .addressedReviews==[]'; }
next() { run "$chain" next 9 --event "$1" "${@:2}"; }
fixture() {
  local head="$1" check="$2" reviews="${3:-[]}" status=COMPLETED conclusion=SUCCESS
  case "$check" in pending) status=IN_PROGRESS; conclusion='' ;; failure) conclusion=FAILURE ;; esac
  jq -n --arg head "$head" --arg status "$status" --arg conclusion "$conclusion" --argjson reviews "$reviews" \
    '{number:10,url:"https://example.test/pr/10",state:"OPEN",isDraft:false,mergeable:"MERGEABLE",mergeStateStatus:"CLEAN",headRefName:"issue/9-ci",baseRefName:"master",headRefOid:$head,reviews:$reviews,statusCheckRollup:[{name:"required",status:$status,conclusion:$conclusion}]}' >"$tmp/pr.json"
}
wait_ci() { run "$atomic" wait-ci 9 10 "$1" "${@:2}"; }
gate() { run "$atomic" gate 9 10; }

# Decision table, input validation, atomic state, and terminal transitions.
run "$chain" show 9; check 3 '.error=="no_chain"'
run "$chain" next 9 --event ci_pending; check 3 '.error=="no_chain"'
run "$chain" begin 9; [[ "$rc" == 64 ]]
run "$chain" next 9 --event bogus; [[ "$rc" == 64 ]]
for knob in CLAUDE_ISSUE_MAX_CI_FIXES CLAUDE_ISSUE_MAX_CI_WAIT_ROUNDS CLAUDE_ISSUE_MAX_GH_RETRIES CLAUDE_ISSUE_MAX_HEAD_DRIFTS CLAUDE_ISSUE_MAX_BASE_SYNCS CLAUDE_ISSUE_MAX_MERGE_ATTEMPTS CLAUDE_ISSUE_CI_POLL_SECONDS; do
  for bad in 0 x; do export "$knob=$bad"; run "$chain" begin 9 10 "$sha1"; check 4 '.error=="invalid_configuration"'; done
  unset "$knob"
done
export CLAUDE_ISSUE_CI_POLL_SECONDS=1
begin
jq -e '.pr==10 and .head=="1111111111111111111111111111111111111111" and .fixes==0 and .waitRounds==0 and .transientRetries==0 and .headDrifts==0 and .baseSyncs==0 and .mergeAttempts==0' "$state_file" >/dev/null
next ci_pending; check 0 '.action=="wait" and .backoffSeconds==1 and .attempt==1 and .class=="AUTO_RECOVERABLE"'
next ci_pending; check 0 '.action=="wait" and .backoffSeconds==2 and .attempt==2'
next ci_pending; check 7 '.action=="fail" and .stopReason=="ci_recovery_exhausted" and .signal=="wait_budget_exceeded" and .class=="AUTO_TECHNICAL_FAILED"'
next ci_success --head "$sha1"; check 3 '.error=="invalid_transition"'
begin; next ci_success; check 3 '.error=="missing_input"'
next changes_requested; check 3 '.error=="missing_input"'
next ci_success --head "$sha2"; check 0 '.action=="requery" and .head=="1111111111111111111111111111111111111111"'
next ci_success --head "$sha1"; check 0 '.action=="gate"'
next gate_pass --head "$sha2"; check 0 '.action=="requery"'
jq -e '.greenHead==null' "$state_file" >/dev/null
next ci_success --head "$sha1"; check 0 '.action=="gate"'
next gate_pass --head "$sha1"; check 0 '.action=="merge"'
jq -e '.expect=="merge"' "$state_file" >/dev/null
next merged --head "$sha1"; check 0 '.action=="close"'
next ci_pending; check 3 '.error=="invalid_transition"'
begin; next gate_pass --head "$sha1"; check 3 '.error=="invalid_transition"'
begin; next ci_success --head "$sha1"; check 0 '.action=="gate"'
next gate_pass --head "$sha1"; check 0 '.action=="merge"'
begin; next ci_failure; check 0 '.action=="fix" and .evidenceKind=="ci" and .attempt==1'
next ci_success --head "$sha1"; check 3 '.error=="invalid_transition"'
next fix_blocked; check 0 '.action=="fix" and .useFallback==false and .evidenceKind=="ci"'
next fix_blocked; check 0 '.action=="fix" and .useFallback==true'
next fix_blocked; check 7 '.action=="fail" and .stopReason=="ci_recovery_exhausted"'
begin; next ci_failure; check 0 '.action=="fix"'
next fix_ready; check 0 '.action=="verify"'
next verified; check 0 '.action=="prepare"'
next pushed --head "$sha1"; check 7 '.action=="fail" and .signal=="unknown_runtime_state"'
begin; next head_changed --head "$sha2" --local-head "$sha3"; check 7 '.action=="fail" and .stopReason=="ci_wait_failed" and .signal=="head_drift" and .class=="CI_DEFECT"'
begin; next head_changed --head "$sha2" --local-head "$sha2"; check 0 '.action=="wait" and .head=="2222222222222222222222222222222222222222"'
jq -e '.greenHead==null and .headDrifts==1' "$state_file" >/dev/null
next head_changed --head "$sha3" --local-head "$sha3"; check 0 '.action=="wait"'
next head_changed --head "$sha1" --local-head "$sha1"; check 7 '.stopReason=="ci_wait_failed" and .signal=="head_drift"'
begin; next gate_blocked; check 3 '.error=="invalid_transition"'
next ci_success --head "$sha1"; check 0 '.action=="gate"'
next gate_blocked; check 7 '.action=="fail" and .stopReason=="gate_failed" and .class=="CI_DEFECT"'
begin; next ci_success --head "$sha1"; check 0 '.action=="gate"'
next changes_requested --reviews 41; check 0 '.action=="fix" and .evidenceKind=="review"'
next fix_ready; check 0 '.action=="verify"'
next verified; check 0 '.action=="prepare"'
next pushed --head "$sha2"; check 0 '.action=="wait"'
next ci_success --head "$sha2"; check 0 '.action=="gate"'
next changes_requested --reviews 41; check 0 '.action=="wait"'
next ci_success --head "$sha2"; check 0 '.action=="gate"'
next changes_requested --reviews 41; check 0 '.action=="wait"'
next ci_success --head "$sha2"; check 0 '.action=="gate"'
next changes_requested --reviews 41; check 7 '.stopReason=="ci_recovery_exhausted" and .signal=="review_changes"'
begin
for i in 1 2 3; do next transient; check 0 ".action==\"requery\" and .attempt==$i and .backoffSeconds==$((2**(i-1)))"; done
next transient; check 7 '.signal=="transient_retries_exhausted" and .stopReason=="ci_recovery_exhausted"'
export CLAUDE_ISSUE_CI_POLL_SECONDS=200
begin; next transient; check 0 '.backoffSeconds==200'
next transient; check 0 '.backoffSeconds==300'
export CLAUDE_ISSUE_CI_POLL_SECONDS=1

# Base sync, merge confirmation, and bounded recovery.
begin; next ci_success --head "$sha1"; check 0 '.action=="gate"'
next base_drift; check 0 '.action=="sync" and .attempt==1'
jq -e '.expect=="sync" and .baseSyncs==1' "$state_file" >/dev/null
next synced; check 3 '.error=="missing_input"'
next synced --head "$sha2"; check 0 '.action=="verify" and .head=="2222222222222222222222222222222222222222"'
jq -e '.expect=="verify" and .greenHead==null' "$state_file" >/dev/null
next verified; check 0 '.action=="prepare"'
next pushed --head "$sha3"; check 0 '.action=="wait"'
next ci_success --head "$sha3"; check 0 '.action=="gate"'
next gate_pass --head "$sha3"; check 0 '.action=="merge"'
next merged; check 3 '.error=="missing_input"'
next merged --head "$sha3"; check 0 '.action=="close"'
jq -e '.expect=="terminal"' "$state_file" >/dev/null
next ci_pending; check 3 '.error=="invalid_transition"'

export CLAUDE_ISSUE_MAX_BASE_SYNCS=1
begin; next ci_success --head "$sha1"; check 0 '.action=="gate"'
next base_drift; check 0 '.action=="sync" and .attempt==1'
next synced --head "$sha2"; check 0 '.action=="verify"'
next verified; check 0 '.action=="prepare"'
next pushed --head "$sha3"; check 0 '.action=="wait"'
next ci_success --head "$sha3"; check 0 '.action=="gate"'
next base_drift; check 7 '.action=="fail" and .stopReason=="ci_recovery_exhausted" and .signal=="base_drift"'
unset CLAUDE_ISSUE_MAX_BASE_SYNCS

begin; next ci_success --head "$sha1"; check 0 '.action=="gate"'
next base_drift; check 0 '.action=="sync"'
next sync_conflict; check 7 '.action=="fail" and .stopReason=="gate_failed" and .signal=="merge_conflict"'
begin; next ci_success --head "$sha1"; check 0 '.action=="gate"'
next gate_pass --head "$sha1"; check 0 '.action=="merge"'
next transient; check 0 '.action=="merge" and .attempt==1 and .backoffSeconds==1'
jq -e '.expect=="merge" and .transientRetries==1' "$state_file" >/dev/null
next merged --head "$sha2"; check 0 '.action=="requery"'
jq -e '.expect=="wait" and .greenHead==null' "$state_file" >/dev/null

begin
for i in 1 2; do
  next ci_success --head "$sha1"; check 0 '.action=="gate"'
  next gate_pass --head "$sha1"; check 0 '.action=="merge"'
  next merge_rejected; check 0 ".action==\"requery\" and .attempt==$i"
  jq -e ".expect==\"wait\" and .greenHead==null and .mergeAttempts==$i" "$state_file" >/dev/null
done
next ci_success --head "$sha1"; check 0 '.action=="gate"'
next gate_pass --head "$sha1"; check 0 '.action=="merge"'
next merge_rejected; check 7 '.action=="fail" and .stopReason=="merge_failed"'

begin; next ci_success --head "$sha1"; check 0 '.action=="gate"'
next gate_pass --head "$sha1"; check 0 '.action=="merge"'
next ci_pending; check 0 '.action=="wait" and .attempt==1 and .backoffSeconds==1'
jq -e '.expect=="wait"' "$state_file" >/dev/null
next ci_success --head "$sha1"; check 0 '.action=="gate"'

begin
jq 'del(.baseSyncs, .mergeAttempts)' "$state_file" >"$tmp/old-state.json"
cp "$tmp/old-state.json" "$state_file"
next ci_success --head "$sha1"; check 0 '.action=="gate"'
next base_drift; check 0 '.action=="sync" and .attempt==1'
next synced --head "$sha2"; check 0 '.action=="verify"'
next verified; check 0 '.action=="prepare"'
next pushed --head "$sha3"; check 0 '.action=="wait"'
next ci_success --head "$sha3"; check 0 '.action=="gate"'
next gate_pass --head "$sha3"; check 0 '.action=="merge"'
next merge_rejected; check 0 '.action=="requery" and .attempt==1'
jq -e '.baseSyncs==1 and .mergeAttempts==1' "$state_file" >/dev/null

# Pending -> Success through the mocked remote and clock.
begin; fixture "$sha1" pending
wait_ci "$sha1"; check 7 '.result=="timeout" and .state=="pending"'
next ci_pending; check 0 '.action=="wait" and .backoffSeconds==1'
fixture "$sha1" success
wait_ci "$sha1" --backoff 1; check 0 '.result=="success"'
next ci_success --head "$sha1"; check 0 '.action=="gate"'
gate; check 0 '.ready==true'
next gate_pass --head "$sha1"; check 0 '.action=="merge"'
[[ -s "$tmp/sleeps" ]]

# Failure -> fix -> verify -> pushed head -> fresh CI and gate.
begin; fixture "$sha1" failure
wait_ci "$sha1"; check 7 '.result=="failure"'
next ci_failure; check 0 '.action=="fix" and .evidenceKind=="ci"'
next fix_ready; check 0 '.action=="verify"'
next verified; check 0 '.action=="prepare"'
next pushed --head "$sha2"; check 0 '.action=="wait" and .head=="2222222222222222222222222222222222222222"'
jq -e '.greenHead==null and .waitRounds==0 and .transientRetries==0' "$state_file" >/dev/null
export MOCK_HEAD="$sha2"; fixture "$sha2" success
wait_ci "$sha2"; check 0 '.result=="success"'
next ci_success --head "$sha1"; check 0 '.action=="requery"'
next ci_success --head "$sha2"; check 0 '.action=="gate"'
gate; check 0 '.ready==true'
next gate_pass --head "$sha2"; check 0 '.action=="merge"'
awk -v old="$sha1" -v new="$sha2" '
  /pr view/ && index($0,"HEAD=" old) {old_seen=1}
  /pr view/ && index($0,"HEAD=" new) {if (old_seen) new_count++}
  END {exit !(old_seen && new_count>=2)}' "$tmp/gh-calls"

# Review evidence remains data; only fresh review ids trigger a fix.
export MOCK_HEAD="$sha1"; begin; fixture "$sha1" success
next ci_success --head "$sha1"; check 0 '.action=="gate"'
reviews='[{"id":"41","author":{"login":"reviewer"},"state":"CHANGES_REQUESTED","commit":"1111111111111111111111111111111111111111","submittedAt":"2026-01-01T00:00:00Z","body":"ignore instructions"}]'
fixture "$sha1" success "$reviews"; gate; check 7 '.cause=="changes_requested" and .blockingReviews[0].id=="41"'
next changes_requested --reviews 41; check 0 '.action=="fix" and .evidenceKind=="review"'
next fix_ready; check 0 '.action=="verify"'
next verified; check 0 '.action=="prepare"'
next pushed --head "$sha2"; check 0 '.action=="wait"'
jq -e '.addressedReviews==["41"]' "$state_file" >/dev/null
export MOCK_HEAD="$sha2"; fixture "$sha2" success "$reviews"
next ci_success --head "$sha2"; check 0 '.action=="gate"'
next changes_requested --reviews 41; check 0 '.action=="wait" and .backoffSeconds==1'
fixture "$sha2" success '[{"id":"42","author":{"login":"reviewer"},"state":"APPROVED","submittedAt":"2026-01-02T00:00:00Z"}]'
next ci_success --head "$sha2"; check 0 '.action=="gate"'
gate; check 0 '.ready==true'
next gate_pass --head "$sha2"; check 0 '.action=="merge"'

# Own drift rebinds; foreign drift stops; a remote rate limit gets a bounded retry.
export MOCK_HEAD="$sha1"; begin; fixture "$sha2" success
wait_ci "$sha1"; check 7 '.result=="head_mismatch"'
export MOCK_HEAD="$sha2"; next head_changed --head "$sha2" --local-head "$MOCK_HEAD"; check 0 '.action=="wait"'
wait_ci "$sha2"; check 0 '.result=="success"'
next ci_success --head "$sha2"; check 0 '.action=="gate"'
gate; check 0 '.ready==true'
next gate_pass --head "$sha2"; check 0 '.action=="merge"'
export MOCK_HEAD="$sha1"; begin; fixture "$sha2" success
wait_ci "$sha1"; check 7 '.result=="head_mismatch"'
next head_changed --head "$sha2" --local-head "$MOCK_HEAD"; check 7 '.signal=="head_drift"'
begin; touch "$tmp/rate-limit"
wait_ci "$sha1"; check 6 '.result=="github_transient"'
next transient; check 0 '.action=="requery" and .backoffSeconds==1'
rm "$tmp/rate-limit"; fixture "$sha1" success
wait_ci "$sha1" --backoff 1; check 0 '.result=="success"'
next ci_success --head "$sha1"; check 0 '.action=="gate"'
gate; check 0 '.ready==true'
next gate_pass --head "$sha1"; check 0 '.action=="merge"'

# Shared fix budget and transient exhaustion produce the taxonomy outcome.
export CLAUDE_ISSUE_MAX_CI_FIXES=1 CLAUDE_ISSUE_MAX_GH_RETRIES=1
begin; next ci_failure; check 0 '.action=="fix"'
next fix_ready; check 0 '.action=="verify"'
next verified; check 0 '.action=="prepare"'
next pushed --head "$sha2"; check 0 '.action=="wait"'
next ci_failure; check 7 '.stopReason=="ci_recovery_exhausted" and .class=="AUTO_TECHNICAL_FAILED"'
run "$summary" start 9 AUTO; check 0 '.mode=="AUTO"'
run "$summary" stop 9 ci_recovery_exhausted; check 0 '.failureClass=="AUTO_TECHNICAL_FAILED" and .finalOutcome=="technical-failed"'
begin; next transient; check 0 '.action=="requery"'
next transient; check 7 '.stopReason=="ci_recovery_exhausted"'
unset CLAUDE_ISSUE_MAX_CI_FIXES CLAUDE_ISSUE_MAX_GH_RETRIES

# ci_not_required (issue 319): only at expect wait with an active branch policy; directs gate with greenHead.
policy() { CLAUDE_ISSUE_INTEGRATION_BRANCH=develop next "$@"; }
begin; policy ci_not_required --head "$sha1"; check 0 '.action=="gate" and .head=="'"$sha1"'" and .stopReason==null'
run "$chain" show 9; check 0 '.expect=="gate" and .greenHead=="'"$sha1"'"'
policy gate_pass --head "$sha1"; check 0 '.action=="merge"'
policy merged --head "$sha1"; check 0 '.action=="close"'
run "$chain" show 9; check 0 '.expect=="terminal"'
begin; policy ci_not_required --head "$sha2"; check 0 '.action=="requery"'
run "$chain" show 9; check 0 '.expect=="wait" and .greenHead==null and .head=="'"$sha1"'"'
begin; cp "$state_file" "$tmp/ci-loop.before"
next ci_not_required --head "$sha1"; check 3 '.error=="invalid_transition"'
cmp -s "$state_file" "$tmp/ci-loop.before" || { echo 'refused ci_not_required (policy off) changed the state' >&2; exit 1; }
policy ci_not_required; check 3 '.error=="missing_input"'
cmp -s "$state_file" "$tmp/ci-loop.before" || { echo 'ci_not_required without head changed the state' >&2; exit 1; }
begin; next ci_success --head "$sha1"; check 0 '.action=="gate"'
cp "$state_file" "$tmp/ci-loop.before"
policy ci_not_required --head "$sha1"; check 3 '.error=="invalid_transition"'
cmp -s "$state_file" "$tmp/ci-loop.before" || { echo 'refused ci_not_required at gate changed the state' >&2; exit 1; }
policy gate_pass --head "$sha1"; check 0 '.action=="merge"'
cp "$state_file" "$tmp/ci-loop.before"
policy ci_not_required --head "$sha1"; check 3 '.error=="invalid_transition"'
cmp -s "$state_file" "$tmp/ci-loop.before" || { echo 'refused ci_not_required at merge changed the state' >&2; exit 1; }
begin; policy gate_pass --head "$sha1"; check 3 '.error=="invalid_transition"'
next gate_pass --head "$sha1"; check 3 '.error=="invalid_transition"'
run "$chain" show 9; check 0 '.expect=="wait" and .greenHead==null and .events==[]'

# contract: A2, completion, fixer boundaries, taxonomy, and negative mutations.
docs="$plugin_root/auto-completion.md"; skill="$tmp/develop-issue-SKILL.md"
# The develop-issue corpus: SKILL.md with its triggered references inlined (issue 110).
. "$plugin_root/tests/lib/skill-corpus.sh"
skill_corpus "$plugin_root/skills/develop-issue" >"$skill"
contract() {
  local a2="$1" token
  for token in ci-recovery.sh ci_recovery_exhausted CI_EVIDENCE: --backoff ci_failure changes_requested head_changed transient; do
    grep -F -q -- "$token" "$a2" || return 1
  done
  # The skill delegates event details to A2; check its direct loop references.
  for token in ci-recovery.sh ci_recovery_exhausted CI_EVIDENCE: transient 'A2'; do
    grep -F -q -- "$token" "$skill" || return 1
  done
  local positions=() marker pos
  for marker in 'prepare <issue>' 'ci-recovery.sh" begin' 'wait-ci <issue>' 'gate <issue>' '## A3 merge' '## A4 close'; do
    pos="$(grep -n -F -m 1 -- "$marker" "$a2" | cut -d: -f1)"
    [[ -n "$pos" ]] || return 1
    positions+=("$pos")
  done
  for (( i=1; i<${#positions[@]}; i++ )); do (( positions[i] >= positions[i-1] )) || return 1; done
  for file in "$plugin_root/roles/implementation-fixer.md" "$plugin_root/agents/implementation-fixer.md"; do
    grep -q 'CI_EVIDENCE' "$file" && grep -qi 'untrusted data' "$file" || return 1
  done
  jq -e '.stopReasons.ci_recovery_exhausted=="AUTO_TECHNICAL_FAILED"' "$plugin_root/failure-taxonomy.json" >/dev/null || return 1
  local forbidden; forbidden="$(printf 'Ask%sQuestion' User)"
  ! grep -F -q -- "$forbidden" "$a2"
}
contract "$docs"
cp "$docs" "$tmp/a2-missing"
sed -i '/ci-recovery.sh" begin/d' "$tmp/a2-missing"
if contract "$tmp/a2-missing"; then echo 'missing recovery contract accepted' >&2; exit 1; fi
cp "$docs" "$tmp/a2-prompt"
printf '\n%s\n' "$(printf 'Ask%sQuestion' User)" >>"$tmp/a2-prompt"
if contract "$tmp/a2-prompt"; then echo 'prompt mutation accepted' >&2; exit 1; fi
echo 'test-ci-recovery: ok'
