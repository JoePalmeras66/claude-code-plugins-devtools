#!/usr/bin/env bash
set -uo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
. "$plugin_root/tests/lib/interaction-sink.sh"
. "$plugin_root/tests/lib/auto-e2e.sh"
matrix="$plugin_root/tests/fixtures/auto-e2e/matrix.json"
failures=0

fail_case() {
  printf 'not ok - %s %s: %s\n' "$1" "$2" "$3" >&2
  return 1
}

call_count() {
  local pattern="$1" calls="$2" count
  count="$(grep -c "$pattern" "$calls")" || :
  printf '%s\n' "${count:-0}"
}

run_case() (
  local id="$1" row name expected questions question_type result initial_head summary calls
  row="$(jq -c --argjson id "$id" '.[] | select(.id == $id and .domain == "completion")' "$matrix")"
  [[ -n $row ]] || { fail_case "$id" matrix 'missing completion row'; return 1; }
  name="$(jq -r '.name' <<<"$row")"
  expected="$(jq -r '.finalState' <<<"$row")"
  questions="$(jq -r '.expectedQuestions' <<<"$row")"
  question_type="$(jq -r '.questionType // empty' <<<"$row")"

  e2e_repo "auto-e2e-completion-$id" || { fail_case "$id" "$name" 'fixture setup failed'; return 1; }
  trap 'rm -rf -- "$E2E_TMP"' EXIT
  e2e_fake_gh || { fail_case "$id" "$name" 'fake GitHub setup failed'; return 1; }
  e2e_fake_sleep || { fail_case "$id" "$name" 'fake sleep setup failed'; return 1; }
  sink_init "$E2E_TMP/sink" || { fail_case "$id" "$name" 'sink setup failed'; return 1; }
  initial_head="$E2E_HEAD"
  calls="$E2E_GH_DIR/calls"
  summary="$E2E_REPO/.claude/worktrees/workflow/issue-105/workflow-summary.json"

  if [[ $id == 22 || $id == 25 ]]; then
    # The first process reaches the real merge path, then exits before close.
    if ! bash -c '
      set -euo pipefail
      cd "$E2E_REPO"
      bash "$E2E_PLUGIN_ROOT/scripts/workflow-summary.sh" start 105 AUTO >/dev/null
      bash "$E2E_PLUGIN_ROOT/scripts/workflow-summary.sh" set 105 \
        verification=READY_FOR_CI "commit=$E2E_HEAD" commitCreated=true \
        pr=10 prUrl=https://github.com/owner/repo/pull/10 \
        fullGate=PASS "fullGateHead=$E2E_HEAD" fullGateSource=ci gateResult=PASS >/dev/null
      bash "$E2E_PLUGIN_ROOT/scripts/atomic-pr.sh" merge 105 10 >/dev/null
    ' </dev/null; then
      fail_case "$id" "$name" 'pre-crash merge failed'; return 1
    fi
    [[ -f $E2E_GH_DIR/merged ]] || { fail_case "$id" "$name" 'merge flag missing before restart'; return 1; }
    [[ ! -f $E2E_GH_DIR/closed ]] || { fail_case "$id" "$name" 'issue closed before restart'; return 1; }

    # A new process receives only fixture locations and persisted fake state.
    result="$(env -i \
      PATH="$PATH" E2E_TMP="$E2E_TMP" E2E_REPO="$E2E_REPO" \
      E2E_HEAD="$E2E_HEAD" E2E_GH_DIR="$E2E_GH_DIR" E2E_PLUGIN_ROOT="$E2E_PLUGIN_ROOT" \
      GIT_CONFIG_GLOBAL="$GIT_CONFIG_GLOBAL" GIT_CONFIG_NOSYSTEM="$GIT_CONFIG_NOSYSTEM" \
      GIT_CONFIG_COUNT="$GIT_CONFIG_COUNT" GIT_CONFIG_KEY_0="$GIT_CONFIG_KEY_0" \
      GIT_CONFIG_VALUE_0="$GIT_CONFIG_VALUE_0" GIT_CONFIG_KEY_1="$GIT_CONFIG_KEY_1" \
      GIT_CONFIG_VALUE_1="$GIT_CONFIG_VALUE_1" \
      CLAUDE_ISSUE_REPO="$CLAUDE_ISSUE_REPO" CLAUDE_ISSUE_BASE_BRANCH="$CLAUDE_ISSUE_BASE_BRANCH" \
      CLAUDE_ISSUE_CI_CHECK="$CLAUDE_ISSUE_CI_CHECK" \
      CLAUDE_ISSUE_MAX_GH_RETRIES="$CLAUDE_ISSUE_MAX_GH_RETRIES" \
      CLAUDE_ISSUE_CI_POLL_SECONDS="$CLAUDE_ISSUE_CI_POLL_SECONDS" \
      CLAUDE_ISSUE_CI_TIMEOUT_SECONDS="$CLAUDE_ISSUE_CI_TIMEOUT_SECONDS" \
      CLAUDE_ISSUE_CI_CLOCK="$CLAUDE_ISSUE_CI_CLOCK" \
      bash -c '
        set -euo pipefail
        . "$E2E_PLUGIN_ROOT/tests/lib/tmpdir.sh"
        . "$E2E_PLUGIN_ROOT/tests/lib/clean-env.sh"
        . "$E2E_PLUGIN_ROOT/tests/lib/interaction-sink.sh"
        . "$E2E_PLUGIN_ROOT/tests/lib/auto-e2e.sh"
        e2e_drive_completion "$1"
      ' bash "$id" </dev/null)" || { fail_case "$id" "$name" 'resume process failed'; return 1; }
  else
    result="$(e2e_drive_completion "$id" </dev/null)" || { fail_case "$id" "$name" 'completion driver failed'; return 1; }
  fi

  [[ $result == "$expected" ]] || { fail_case "$id" "$name" "expected $expected, got $result"; return 1; }
  if [[ -n $question_type ]]; then
    sink_assert "$id" "$questions" "$question_type" || return 1
  else
    sink_assert "$id" "$questions" || return 1
  fi

  case "$id" in
    1)
      [[ -f $E2E_GH_DIR/merged && -f $E2E_GH_DIR/closed ]] || {
        fail_case "$id" "$name" 'PR or issue did not reach final state'; return 1;
      } ;;
    16)
      [[ $result == SUCCESS ]] &&
        jq -e --arg initial "$initial_head" '.fullGateHead != $initial and .fullGateHead == .commit' "$summary" >/dev/null || {
          fail_case "$id" "$name" 'CI recovery did not bind a new HEAD'; return 1;
        } ;;
    20)
      [[ $result == SUCCESS && -f $E2E_GH_DIR/merged ]] &&
        [[ $(call_count '^pr merge' "$calls") == 1 ]] || {
          fail_case "$id" "$name" 'ambiguous merge was not reconciled'; return 1;
        } ;;
    22|25)
      [[ -f $E2E_GH_DIR/closed ]] &&
        [[ $(call_count '^pr merge' "$calls") == 1 ]] &&
        [[ $(call_count '^issue close' "$calls") == 1 ]] || {
          fail_case "$id" "$name" 'restart repeated merge or close'; return 1;
        } ;;
  esac
  printf 'ok - %s %s\n' "$id" "$name"
)

# auto-e2e-case: 1
run_case 1 || failures=$((failures + 1))
# auto-e2e-case: 15
run_case 15 || failures=$((failures + 1))
# auto-e2e-case: 16
run_case 16 || failures=$((failures + 1))
# auto-e2e-case: 17
run_case 17 || failures=$((failures + 1))
# auto-e2e-case: 18
run_case 18 || failures=$((failures + 1))
# auto-e2e-case: 19
run_case 19 || failures=$((failures + 1))
# auto-e2e-case: 20
run_case 20 || failures=$((failures + 1))
# auto-e2e-case: 21
run_case 21 || failures=$((failures + 1))
# auto-e2e-case: 22
run_case 22 || failures=$((failures + 1))
# auto-e2e-case: 25
run_case 25 || failures=$((failures + 1))

(( failures == 0 ))
