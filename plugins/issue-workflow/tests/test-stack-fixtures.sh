#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
command -v jq >/dev/null || { echo 'jq is required' >&2; exit 1; }
unset GIT_DIR GIT_WORK_TREE
repo_root="$(git rev-parse --show-toplevel)"
fixtures="$plugin_root/tests/fixtures/stacks"
scripts="$plugin_root/scripts"
stub="$plugin_root/tests/lib/stack-runner-stub.sh"
tmp="$(fixture_tmpdir stack-fixtures)"
trap 'rm -rf "$tmp"' EXIT
now_ms() { if [[ -n ${EPOCHREALTIME:-} ]]; then local t=${EPOCHREALTIME/[.,]/}; printf '%s\n' "$((10#$t / 1000))"; else printf '%s\n' "$(( $(date +%s) * 1000 ))"; fi; }
start_ms="$(now_ms)"
fail() { printf 'FAIL stack-fixtures: %s\n' "$*" >&2; exit 1; }
ok() { printf 'ok %s %s\n' "$1" "$2"; }
clean() { tr -d '\r'; }
core_hashes() { sha256sum "$scripts"/*.sh "$scripts"/hooks/*.sh "$plugin_root/capabilities.json" "$plugin_root/failure-taxonomy.json" | clean; }
before_hashes="$(core_hashes)"

expected_ids='custom-runner js-ts-jest python-pytest rust-cargo spring-boot-gradle spring-boot-maven'
actual_ids="$(find "$fixtures" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | LC_ALL=C sort | paste -sd ' ' -)"
[[ $actual_ids == "$expected_ids" ]] || fail "fixture set: $actual_ids"

schema=$(cat <<'JQ'
. as $f |
type == "object" and
(.id | type == "string" and length > 0) and
(.stack | type == "string") and
(.family | type == "string") and
(.env | type == "object") and
(.commands | type == "object") and
(.runners | type == "array" and all(.[]; type == "string")) and
(["CLAUDE_ISSUE_VERIFY_CMD", "CLAUDE_ISSUE_BUILD_PATTERN", "CLAUDE_ISSUE_SIGNAL_PATTERN",
  "CLAUDE_ISSUE_SOURCE_EXT", "CLAUDE_ISSUE_SOURCE_ROOTS", "CLAUDE_ISSUE_TEST_ROOTS",
  "CLAUDE_ISSUE_IGNORE_DIRS", "CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX"] |
  all(.[]; $f.env[.] | type == "string" and length > 0)) and
(.commands.focused | type == "string" and length > 0) and
(.commands.failing | type == "string" and length > 0) and
(if .stack == "custom" then .runners == []
 else (.stub | type == "object") and
      (["full", "focused", "failing"] |
       all(.[]; . as $mode |
           ($f.stub[$mode].pass | type == "string") and
           ($f.stub[$mode].fail | type == "string")))
 end)
JQ
)

snapshot() { (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | clean); }
value() { jq -r "$2" "$1" | clean; }
assert_eq() { [[ $1 == "$2" ]] || fail "$3: expected '$2', got '$1'"; }
run_quiet() {
  local copy=$1 log=$2 cmd=$3 output rc=0
  output="$(cd "$copy" && bash "$scripts/run-quiet.sh" "$log" bash -c "$cmd" | clean)" || rc=$?
  printf '%s\n' "$output"
  return "$rc"
}
table_header() { printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n|---|---|---|---|---|---|\n'; }
table_row() { printf '| %s | %s | test | %s | - | no |\n' "$1" "$1" "$2"; }

run_fixture() (
  id=$1
  source_dir="$fixtures/$id"
  json="$source_dir/fixture.json"
  jq -e "$schema" "$json" >/dev/null || fail "$id schema"
  assert_eq "$(value "$json" .id)" "$id" "$id id"
  stack="$(value "$json" .stack)"
  family="$(value "$json" .family)"
  full="$(value "$json" .env.CLAUDE_ISSUE_VERIFY_CMD)"
  focused="$(value "$json" .commands.focused)"
  failing="$(value "$json" .commands.failing)"
  parallel="$(value "$json" '.env.CLAUDE_ISSUE_VERIFY_PARALLEL_CMD // empty')"
  [[ $parallel == "$(value "$json" '.commands.parallel // empty')" ]] || fail "$id parallel command mismatch"

  read -r -a source_roots <<< "$(value "$json" .env.CLAUDE_ISSUE_SOURCE_ROOTS)"
  read -r -a test_roots <<< "$(value "$json" .env.CLAUDE_ISSUE_TEST_ROOTS)"
  for kind in source test; do
    if [[ $kind == source ]]; then roots=("${source_roots[@]}"); else roots=("${test_roots[@]}"); fi
    for root in "${roots[@]}"; do
      [[ -d "$source_dir/$root" ]] || fail "$id missing $kind root $root"
      tracked="$(cd "$repo_root" && git ls-files -- "plugins/issue-workflow/tests/fixtures/stacks/$id/$root" | clean)"
      [[ -n $tracked ]] || fail "$id empty tracked $kind root $root"
    done
  done
  for root in "${test_roots[@]}"; do
    inside=false
    for parent in "${source_roots[@]}"; do
      [[ $root == "$parent" || $root == "$parent/"* ]] && inside=true
    done
    [[ $inside == true ]] || fail "$id test root outside source roots: $root"
  done

  if [[ $stack != custom ]]; then
    proposals="$(bash "$scripts/stack-proposals.sh" "$stack" | clean)"
    while IFS= read -r line; do
      key=${line%%=*}
      expected=${line#*=}
      [[ $key != CLAUDE_ISSUE_SOURCE_ROOTS && $key != CLAUDE_ISSUE_TEST_ROOTS ]] || continue
      assert_eq "$(jq -r --arg key "$key" '.env[$key] // empty' "$json" | clean)" "$expected" "$id proposal $key"
    done <<< "$proposals"
    [[ $(printf '%s\n' "$proposals" | wc -l) -eq 7 ]] || fail "$id proposal line count"
  fi
  proposal_parallel=''
  if [[ $stack != custom ]]; then proposal_parallel="$(bash "$scripts/stack-proposals.sh" parallel "$stack" "$source_dir" | clean)"; fi
  if [[ -n $parallel ]]; then
    assert_eq "$proposal_parallel" "CLAUDE_ISSUE_VERIFY_PARALLEL_CMD=$parallel" "$id parallel proposal"
  else
    [[ -z $proposal_parallel ]] || fail "$id unexpected parallel proposal"
  fi

  copy="$tmp/$id"
  mkdir -p "$copy" "$tmp/$id-bin"
  cp -R "$source_dir/." "$copy/"
  (cd "$copy" && git init -q)
  mkdir -p "$copy/.claude"
  jq '{env: .env}' "$json" > "$copy/.claude/settings.json"
  while IFS= read -r runner; do
    [[ -n $runner ]] || continue
    if [[ $runner == gradlew || $runner == mvnw ]]; then dest="$copy/$runner"; else dest="$tmp/$id-bin/$runner"; fi
    cp "$stub" "$dest"
    chmod +x "$dest"
  done < <(jq -r '.runners[]' "$json" | clean)
  export PATH="$tmp/$id-bin:$PATH"
  export STACK_STUB_FIXTURE="$copy/fixture.json" STACK_STUB_LOG="$tmp/$id-stub.log"
  : > "$STACK_STUB_LOG"
  before="$(snapshot "$copy")"
  detected="$(bash "$scripts/stack-proposals.sh" detect "$copy" | clean)"
  after="$(snapshot "$copy")"
  assert_eq "$after" "$before" "$id detect changed copy"
  if [[ $stack == custom ]]; then
    [[ $detected == *'DETECTED: unknown dir=. family=unknown'* ]] || fail "$id detection: $detected"
    ok "$id" unknown-detect
  else
    [[ $detected == *"DETECTED: $stack dir=. family=$family"* ]] || fail "$id detection: $detected"
  fi
  ok "$id" detect

  for cap in verify.full verify.parallel test_roots; do
    resolved="$(cd "$copy" && bash "$scripts/capabilities.sh" resolve "$cap" | clean)" || fail "$id resolve $cap"
    got="$(printf '%s\n' "$resolved" | sed -n 's/^VALUE=//p')"
    case $cap in
      verify.full) expected=$full ;;
      verify.parallel) expected=${parallel:-$full} ;;
      test_roots) expected="$(value "$json" .env.CLAUDE_ISSUE_TEST_ROOTS)" ;;
    esac
    assert_eq "$got" "$expected" "$id resolve $cap"
  done
  gate="$(cd "$copy" && source "$scripts/config.sh" && full_gate_command | clean)"
  assert_eq "$gate" "${parallel:-$full}" "$id full_gate_command"
  ok "$id" resolve
  if [[ -n $parallel ]]; then ok "$id" parallel; else ok "$id" parallel-fallback; fi

  out="$(run_quiet "$copy" "$tmp/$id-full.log" "$full")" || fail "$id positive full: $out"
  [[ $out == *"$(value "$json" '.stub.full.pass // "VERIFY OK"')"* ]] || fail "$id full signal: $out"
  ok "$id" full
  out="$(run_quiet "$copy" "$tmp/$id-focused.log" "$focused")" || fail "$id positive focused: $out"
  [[ $out == *"$(value "$json" '.stub.focused.pass // "VERIFY OK"')"* ]] || fail "$id focused signal: $out"
  ok "$id" focused
  if [[ -n $parallel ]]; then
    out="$(run_quiet "$copy" "$tmp/$id-parallel.log" "$parallel")" || fail "$id positive parallel: $out"
    [[ $out == *"$(value "$json" .stub.parallel.pass)"* ]] || fail "$id parallel signal: $out"
  fi
  for mode in full failing; do
    if [[ $mode == full ]]; then cmd=$full; else cmd=$failing; fi
    rc=0
    out="$(ISSUE_WORKFLOW_FIXTURE_FAIL=1 run_quiet "$copy" "$tmp/$id-$mode-fail.log" "$cmd")" || rc=$?
    [[ $rc -ne 0 && $out == *"$(value "$json" ".stub.$mode.fail // \"VERIFY FAILED\"")"* ]] || fail "$id negative $mode: $out"
  done

  {
    table_header
    table_row full "$full"
    table_row focused "$focused"
    table_row failing "ISSUE_WORKFLOW_FIXTURE_FAIL=1 $failing"
  } > "$tmp/$id-tasks.md"
  rc=0
  (cd "$copy" && CLAUDE_ISSUE_VERIFY_TASK_JOBS=1 bash "$scripts/verify-tasks.sh" run --tasks "$tmp/$id-tasks.md" --out-dir "$tmp/$id-evidence" >/dev/null) || rc=$?
  [[ $rc -eq 1 ]] || fail "$id verify-tasks run exit $rc"
  grep -Eq '^\| failing \|.*\| [1-9][0-9]* \| [0-9]+ \| FAIL \|' "$tmp/$id-evidence/tasks/failing.md" || fail "$id failing evidence"
  rc=0
  (cd "$copy" && CLAUDE_ISSUE_VERIFY_TASK_JOBS=1 bash "$scripts/verify-tasks.sh" aggregate --tasks "$tmp/$id-tasks.md" --out-dir "$tmp/$id-evidence" >/dev/null) || rc=$?
  [[ $rc -eq 1 ]] || fail "$id aggregate exit $rc"
  grep -Fqx 'TASKS_VERDICT: FAIL' "$tmp/$id-evidence/aggregate.md" || fail "$id aggregate verdict"
  {
    table_header
    table_row full "$full"
    table_row focused "$focused"
  } > "$tmp/$id-pass-tasks.md"
  (cd "$copy" && CLAUDE_ISSUE_VERIFY_TASK_JOBS=1 bash "$scripts/verify-tasks.sh" run --tasks "$tmp/$id-pass-tasks.md" --out-dir "$tmp/$id-pass-evidence" >/dev/null) || fail "$id pass tasks"
  (cd "$copy" && CLAUDE_ISSUE_VERIFY_TASK_JOBS=1 bash "$scripts/verify-tasks.sh" aggregate --tasks "$tmp/$id-pass-tasks.md" --out-dir "$tmp/$id-pass-evidence" >/dev/null) || fail "$id pass aggregate"
  grep -Fqx 'TASKS_VERDICT: PASS' "$tmp/$id-pass-evidence/aggregate.md" || fail "$id pass verdict"
  ok "$id" failing-evidence

  if [[ $stack == custom ]]; then
    (cd "$copy" && bash "$scripts/test-inventory.sh" validate test-inventory.json >/dev/null) || fail "$id inventory"
    ok "$id" inventory
  else
    [[ -s $STACK_STUB_LOG ]] || fail "$id empty stub log"
    for cmd in "$full" "$focused" "$failing"; do
      normalized=${cmd//\'/}
      grep -Fqx -- "$normalized" "$STACK_STUB_LOG" || fail "$id missing stub call: $cmd"
    done
    if [[ -n $parallel ]]; then grep -Fqx -- "$parallel" "$STACK_STUB_LOG" || fail "$id missing parallel stub call"; fi
  fi
)

# Fixtures are independent (own copy, bin dir, stub log, evidence dir), so they run
# concurrently to stay well below the budget; output is replayed in fixture order.
declare -A pids=()
for id in $expected_ids; do
  run_fixture "$id" > "$tmp/$id.out" 2>&1 &
  pids[$id]=$!
done
failed=''
for id in $expected_ids; do
  rc=0
  wait "${pids[$id]}" || rc=$?
  cat "$tmp/$id.out"
  [[ $rc -eq 0 ]] || failed+=" $id"
done
[[ -z $failed ]] || fail "fixtures failed:$failed"
assert_eq "$(core_hashes)" "$before_hashes" 'core files changed'
elapsed=$(( $(now_ms) - start_ms ))
budget=${STACK_FIXTURES_BUDGET_MS:-120000}
[[ $budget =~ ^[0-9]+$ ]] || fail 'invalid STACK_FIXTURES_BUDGET_MS'
(( elapsed <= budget )) || fail "budget exceeded: ${elapsed}ms > ${budget}ms"
printf 'stack-fixtures: fixtures=6 ms=%s\n' "$elapsed"
