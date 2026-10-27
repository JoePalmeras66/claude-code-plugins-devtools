#!/usr/bin/env bash
set -euo pipefail

test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
plugin_root="$(cd "$test_dir/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
. "$plugin_root/tests/lib/interaction-sink.sh"
. "$plugin_root/tests/lib/auto-e2e.sh"

matrix="$test_dir/fixtures/auto-e2e/matrix.json"
taxonomy="$plugin_root/failure-taxonomy.json"
fixture_dirs=()
cleanup() {
  local dir
  for dir in "${fixture_dirs[@]}"; do
    [[ -n $dir && -d $dir && $dir == */auto-e2e-pipeline.* ]] && rm -rf -- "$dir"
  done
}
trap cleanup EXIT
fail() { printf 'not ok - case %s: %s\n' "$1" "$2" >&2; exit 1; }

new_case() {
  local id="$1"
  e2e_repo auto-e2e-pipeline || fail "$id" 'fixture repository failed'
  fixture_dirs+=("$E2E_TMP")
  e2e_fake_gh || fail "$id" 'fake gh failed'
  e2e_fake_herdr || fail "$id" 'fake herdr failed'
  e2e_fake_sleep || fail "$id" 'fake sleep failed'
  sink_init "$E2E_TMP/sink" || fail "$id" 'sink initialization failed'
}

check_case() {
  local id="$1" state="$2" row expected type final
  row="$(jq -ce --argjson id "$id" '.[] | select(.id == $id and .domain == "pipeline")' "$matrix")" \
    || fail "$id" 'matrix row missing'
  expected="$(jq -r '.expectedQuestions' <<<"$row")"
  type="$(jq -r '.questionType // empty' <<<"$row")"
  final="$(jq -r '.finalState' <<<"$row")"
  [[ $state == SUCCESS || $state == AUTO_TECHNICAL_FAILED || $state == STALLED_STOP ]] \
    || fail "$id" "driver returned an invalid state: $state"
  [[ $state == "$final" ]] || fail "$id" "expected $final, got $state"
  sink_assert "$id" "$expected" || fail "$id" 'question count differs from matrix'
  if [[ -n $type ]]; then
    sink_assert "$id" "$expected" "$type" || fail "$id" 'question type differs from matrix'
  fi
  printf 'ok - case %s\n' "$id"
}

drive_case() {
  local id="$1" state
  new_case "$id"
  state="$(e2e_drive_pipeline "$id" 105 </dev/null)" || fail "$id" 'pipeline driver failed'
  check_case "$id" "$state"
}

command -v jq >/dev/null 2>&1 || fail setup 'jq required'

# auto-e2e-case: 7
new_case 7
printf 'main workspace dirt\n' >"$E2E_REPO/local-untracked.txt"
before="$(git -C "$E2E_REPO" status --porcelain --untracked-files=all)" || fail 7 'status before isolation failed'
[[ $before == *local-untracked.txt* ]] || fail 7 'main workspace is not dirty'
auto_result="$(cd "$E2E_REPO" && bash "$plugin_root/scripts/auto-worktree.sh" ensure 105 issue/105-auto "$E2E_HEAD" </dev/null)" \
  || fail 7 'AUTO worktree isolation failed'
auto_path="$(jq -r '.path // empty' <<<"$auto_result")"
[[ -n $auto_path && -d $auto_path ]] || fail 7 'AUTO worktree missing'
jq -e '.state == "created" and .dirty == false' <<<"$auto_result" >/dev/null \
  || fail 7 'AUTO worktree was not cleanly created'
after="$(git -C "$E2E_REPO" status --porcelain --untracked-files=all)" || fail 7 'status after isolation failed'
[[ $after == "$before" && -f "$E2E_REPO/local-untracked.txt" ]] || fail 7 'main workspace changed'
state="$(e2e_drive_pipeline 7 105 </dev/null)" || fail 7 'pipeline driver failed'
check_case 7 "$state"

# auto-e2e-case: 8
drive_case 8

# auto-e2e-case: 9
drive_case 9

# auto-e2e-case: 10
drive_case 10

# auto-e2e-case: 11
new_case 11
state="$(e2e_drive_pipeline 11 105 </dev/null)" || fail 11 'pipeline driver failed'
verify_state="$E2E_REPO/.claude/worktrees/workflow/issue-105/recovery/verify-loop.json"
jq -e '.verifierRetries == 1 and ([.events[] | select(.event == "no_verdict")] | length) == 1' "$verify_state" >/dev/null \
  || fail 11 'missing verifier retry'
check_case 11 "$state"

# auto-e2e-case: 12
new_case 12
state="$(e2e_drive_pipeline 12 105 </dev/null)" || fail 12 'pipeline driver failed'
verify_state="$E2E_REPO/.claude/worktrees/workflow/issue-105/recovery/verify-loop.json"
jq -e '.envRecoveries == 1 and ([.events[] | select(.event == "blocked")] | length) == 1' "$verify_state" >/dev/null \
  || fail 12 'missing environment recovery'
check_case 12 "$state"

# auto-e2e-case: 14
new_case 14
export CLAUDE_ISSUE_MAX_FIX_ATTEMPTS=1 CLAUDE_ISSUE_MAX_FIX_REPLANS=1
state="$(e2e_drive_pipeline 14 105 </dev/null)" || fail 14 'pipeline driver failed'
verify_state="$E2E_REPO/.claude/worktrees/workflow/issue-105/recovery/verify-loop.json"
jq -e '.fixReplans == 1 and ([.events[] | select(.event == "replan_ready")] | length) == 1' "$verify_state" >/dev/null \
  || fail 14 'missing bounded replan'
unset CLAUDE_ISSUE_MAX_FIX_ATTEMPTS CLAUDE_ISSUE_MAX_FIX_REPLANS
check_case 14 "$state"

# auto-e2e-case: 23
new_case 23
state="$(e2e_drive_pipeline 23 105 </dev/null)" || fail 23 'pipeline driver failed'
jq -es --slurpfile tax "$taxonomy" '
  length == 1 and
  .[0].type == "ACCEPTANCE_UNFULFILLABLE" and
  (.[0].criterion | test("^AC-[1-9][0-9]*$")) and
  (.[0].reason as $reason | $tax[0].unfulfillableReasons | index($reason) != null) and
  (.[0].evidence | type == "string" and length > 0)
' "$SINK_JSONL" >/dev/null || fail 23 'invalid acceptance sink record'
evidence="$(jq -r '.[0].evidence' < <(jq -s '.' "$SINK_JSONL"))"
[[ -f "$E2E_REPO/.claude/worktrees/workflow/issue-105/$evidence" ]] \
  || fail 23 'evidence path does not exist'
check_case 23 "$state"
