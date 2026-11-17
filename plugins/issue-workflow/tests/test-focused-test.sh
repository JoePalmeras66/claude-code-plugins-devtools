#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
. "$plugin_root/scripts/focused-adapters.sh"
tmp="$(fixture_tmpdir focused-test)"
trap 'rm -rf -- "$tmp"' EXIT
focused="$plugin_root/scripts/focused-test.sh"
builder="$plugin_root/scripts/selective-tasks.sh"
verify="$plugin_root/scripts/verify-tasks.sh"
ok() { printf 'ok - %s\n' "$1"; }
die() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
contains() { grep -Fq -- "$2" "$1" || die "$3: missing $2"; }
absent() { ! grep -Fq -- "$2" "$1" || die "$3: unexpected $2"; }
invoke() {
  local expected="$1" rc=0; shift
  output="$("$@" 2>&1)" || rc=$?
  [[ $rc == "$expected" ]] || die "expected exit $expected, got $rc: $* ($output)"
}

focused_adapter_known python || die 'python adapter'
! focused_adapter_known java || die 'unknown adapter'
for target in 'tests/test_ops.py::test_add' 'tests/test_focus.py::TestOps::test_add_method' \
  'tests/test_focus.py::test_add_param[2-3-5]'; do
  focused_target_valid python "$target" || die "valid target $target"
done
for target in '$(touch x)' '`touch x`' 'a.py::x;id' 'a.py::x&&id' 'a.py::x y' \
  'a.py::x"' $'a.py::x\ny' 'a.py::x|id' '../t.py::x' 'a/../t.py::x' \
  '/abs/t.py::x' 'C:/t.py::x' '~/t.py::x' 'a\t.py::x' 'a.py' 'a.txt::x'; do
  ! focused_target_valid python "$target" || die "unsafe target $target"
done
focused_runner_argv 'python3 -m pytest' || die 'safe runner'
[[ ${FOCUSED_ARGV[*]} == 'python3 -m pytest' ]] || die 'runner argv'
for value in '' '-m pytest' 'python3;touch x' 'python3 $(touch x)' 'python3 `touch x`' \
  'python3 && id' 'python3 | id'; do
  ! focused_runner_argv "$value" || die "unsafe runner $value"
done
ok 'adapter validates node ids and runner words'

repo="$tmp/repo"
mkdir -p "$repo/tests"
printf 'def test_one(): pass\n' > "$repo/tests/test_one.py"
stub="$tmp/stub-runner.sh"
cat > "$stub" <<'SH'
#!/usr/bin/env bash
if [[ $1 == --version ]]; then exit "${FOCUSED_STUB_PROBE_RC:-0}"; fi
exit "${FOCUSED_STUB_RC:-0}"
SH
chmod +x "$stub"
export CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER=python CLAUDE_ISSUE_FOCUSED_TEST_RUNNER="$stub"
export VERIFY_TASK_BLOCKED_FILE="$tmp/blocked-reason"
run_direct() { (cd "$repo" && bash "$focused" run "$1" "$2"); }
for rc in 0 1 4 124; do
  rm -f "$VERIFY_TASK_BLOCKED_FILE"
  FOCUSED_STUB_RC="$rc" invoke "$([[ $rc == 4 ]] && printf 78 || printf %s "$rc")" \
    run_direct python 'tests/test_one.py::test_one'
  if [[ $rc == 4 ]]; then
    contains "$VERIFY_TASK_BLOCKED_FILE" not_runnable stub_blocked
  else
    [[ ! -e $VERIFY_TASK_BLOCKED_FILE ]] || die "reason written for rc $rc"
  fi
done
FOCUSED_STUB_PROBE_RC=1 invoke 78 run_direct python 'tests/test_one.py::test_one'
contains "$VERIFY_TASK_BLOCKED_FILE" missing_runner probe_failure
unset FOCUSED_STUB_PROBE_RC
invoke 78 run_direct java 'tests/test_one.py::test_one'
contains "$VERIFY_TASK_BLOCKED_FILE" unknown_adapter unknown_adapter
CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER=java invoke 78 run_direct python 'tests/test_one.py::test_one'
contains "$VERIFY_TASK_BLOCKED_FILE" adapter_mismatch adapter_mismatch
unset CLAUDE_ISSUE_FOCUSED_TEST_RUNNER
invoke 78 run_direct python 'tests/test_one.py::test_one'
contains "$VERIFY_TASK_BLOCKED_FILE" missing_runner_config missing_config
CLAUDE_ISSUE_FOCUSED_TEST_RUNNER='definitely-missing-python -m pytest' invoke 78 run_direct python 'tests/test_one.py::test_one'
contains "$VERIFY_TASK_BLOCKED_FILE" missing_interpreter missing_interpreter
export CLAUDE_ISSUE_FOCUSED_TEST_RUNNER="$stub"
for target in 'tests/test_one.py::x;touch injected' 'tests/test_one.py::$(touch injected)' \
  '../test_one.py::x'; do
  invoke 78 run_direct python "$target"
  contains "$VERIFY_TASK_BLOCKED_FILE" invalid_target injection
done
[[ ! -e $repo/injected && ! -e injected ]] || die 'injection created a file'
unset VERIFY_TASK_BLOCKED_FILE
ok 'focused runner maps exits and writes only blocked reasons'

python_bin=''
for candidate in python3 python; do
  if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -m pytest --version >/dev/null 2>&1; then
    python_bin="$candidate"; break
  fi
done
if [[ -z $python_bin ]]; then
  printf 'skip - pytest unavailable\n'
else
  fixture="$plugin_root/tests/fixtures/stacks/python-pytest"
  pyrepo="$tmp/python-repo"
  cp -R "$fixture" "$pyrepo"
  git -C "$pyrepo" init -q
  inventory="$tmp/inventory.json"
  selection="$tmp/selection.raw"
  mandatory="$tmp/mandatory.md"
  tasks="$tmp/tasks.md"
  decisions="$tmp/decisions.md"
  out_dir="$tmp/evidence"
  cat > "$mandatory" <<'TABLE'
| Id | Criterion | Kind | Command | Depends | Mutates |
|---|---|---|---|---|---|
| AC-1 | AC-1 | command | true | - | no |
| ALWAYS-integrity | integrity | command | true | - | no |
TABLE
  fp="$(printf 'focused fixture' | git hash-object --stdin)"
  export CLAUDE_ISSUE_FOCUSED_TEST_RUNNER="$python_bin -m pytest"
  export ISSUE_WORKFLOW_FIXTURE_MARKER="$tmp/selected-nodes"
  run_case() {
    local target="$1" expected="$2" check_rc="$3" name="${4:-focused}"
    local hash command
    hash="$(printf '%s %s' "$fp" focused | git hash-object --stdin)"
    cat > "$selection" <<EOF
SELECTION=selective
BASE: $fp
HEAD: $fp
WORKTREE: included
FINGERPRINT: $fp
DECISION focused selected fixture $hash
SELECTED: 1
NOT_SELECTED: 0
EOF
    printf '{"tests":[{"id":"focused","adapter":"python","command":{"capability":"verify.focused","args":"%s"}}]}\n' "$target" > "$inventory"
    invoke 0 bash "$builder" build --selection "$selection" --inventory "$inventory" \
      --mandatory "$mandatory" --out "$tasks" --decisions "$decisions"
    printf -v command '%q' "$(cd "$plugin_root/scripts" && pwd)/focused-test.sh"
    command="bash $command run python $target"
    grep -Fq -- "| SEL-focused | selected:fixture | test | $command | - | no |" "$tasks" \
      || die "$name build: $(grep -F '| SEL-focused |' "$tasks")"
    rm -rf "$out_dir"
    mkdir -p "$out_dir"
    : > "$ISSUE_WORKFLOW_FIXTURE_MARKER"
    invoke "$expected" bash -c 'cd "$1" && bash "$2" run --tasks "$3" --out-dir "$4" --jobs 2' \
      _ "$pyrepo" "$verify" "$tasks" "$out_dir"
    contains "$out_dir/tasks/SEL-focused.md" "| SEL-focused | selected:fixture | test | $command |" "$name evidence command"
    invoke "$check_rc" bash "$builder" check --tasks "$tasks" --out-dir "$out_dir" \
      --criteria-count 1 --decisions "$decisions"
  }
  for target in 'tests/test_ops.py::test_add' \
    'tests/test_focus.py::test_add_param[2-3-5]' \
    'tests/test_focus.py::TestOps::test_add_method'; do
    run_case "$target" 0 0 "$target"
    contains "$out_dir/tasks/SEL-focused.md" '| 0 |' "$target exit"
    contains "$out_dir/logs/SEL-focused.log" '1 passed' "$target log"
    contains "$out_dir/selection-check.md" 'SELECTION_VERDICT: PASS' "$target verdict"
    if [[ $target == tests/test_focus.py* ]]; then
      [[ $(wc -l < "$ISSUE_WORKFLOW_FIXTURE_MARKER") == 1 ]] || die "$target marker count"
      contains "$ISSUE_WORKFLOW_FIXTURE_MARKER" "$target" "$target marker"
      absent "$ISSUE_WORKFLOW_FIXTURE_MARKER" test_not_selected "$target marker"
      absent "$ISSUE_WORKFLOW_FIXTURE_MARKER" test_marker "$target marker"
      absent "$ISSUE_WORKFLOW_FIXTURE_MARKER" '0-0-0' "$target marker"
    fi
  done
  ISSUE_WORKFLOW_FIXTURE_FAIL=1 run_case 'tests/test_intentional_failure.py::test_intentional_failure' 1 1 failure
  contains "$out_dir/tasks/SEL-focused.md" '| 1 |' failure_exit
  contains "$out_dir/selection-check.md" 'SELECTION_VERDICT: FAIL' failure_verdict
  run_case 'tests/test_ops.py::test_nope' 7 7 not_runnable
  contains "$out_dir/tasks/SEL-focused.md" 'Reason: not_runnable' no_match_reason
  contains "$out_dir/tasks/SEL-focused.md" '| - |' no_match_exit
  contains "$out_dir/selection-check.md" 'SELECTION_VERDICT: BLOCKED' no_match_verdict
  CLAUDE_ISSUE_FOCUSED_TEST_RUNNER='definitely-missing-python -m pytest' \
    run_case 'tests/test_ops.py::test_add' 7 7 missing_interpreter
  contains "$out_dir/tasks/SEL-focused.md" 'Reason: missing_interpreter' missing_interpreter_reason
  printf '{"tests":[{"id":"focused","adapter":"python","command":{"capability":"verify.focused","args":"tests/test_ops.py"}}]}\n' > "$inventory"
  invoke 0 bash "$builder" build --selection "$selection" --inventory "$inventory" \
    --mandatory "$mandatory" --out "$tasks" --decisions "$decisions"
  contains "$tasks" '| SEL-focused | selected:fixture | subagent | capability:focused tests/test_ops.py | - | no |' file_only
  ok 'pytest node ids run through build, verification and check'
fi
