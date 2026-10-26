#!/usr/bin/env bash
# Test of scripts/stack-proposals.sh (issue #117): the `parallel` subcommand
# proposes CLAUDE_ISSUE_VERIFY_PARALLEL_CMD for pytest only with pytest-xdist
# evidence in the repository, never guessed; `list` includes yarn and every
# `<stack>` still emits seven keys. Fixtures live outside the repository.
# No network. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-stack-proposals.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
sp="$plugin_root/scripts/stack-proposals.sh"
[[ -x "$sp" ]] || { echo "$sp must exist and be executable" >&2; exit 1; }

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

tmp="$(fixture_tmpdir claude-stack-proposals-test)"
trap 'rm -rf "$tmp" || true' EXIT

expected_line='CLAUDE_ISSUE_VERIFY_PARALLEL_CMD=python -m pytest -n auto'

# run <args...> : sets out, err and rc.
run() {
  rc=0
  out="$(bash "$sp" "$@" 2>"$tmp/err")" || rc=$?
  err="$(cat "$tmp/err")"
}

# 1. xdist declared in pyproject.toml -> the -n auto line.
d="$tmp/pyproject"; mkdir -p "$d"
cat >"$d/pyproject.toml" <<'EOF'
[project]
name = "demo"
[project.optional-dependencies]
test = ["pytest>=8", "pytest-xdist>=3"]
EOF
run parallel pytest "$d"
[[ $rc -eq 0 && "$out" == "$expected_line" ]] || fail "pyproject xdist: rc=$rc out='$out' err='$err'"
pass "pyproject.toml with pytest-xdist proposes -n auto"

# 2. xdist declared in requirements-dev.txt (case-insensitive, underscore form).
d="$tmp/reqs"; mkdir -p "$d"
printf 'pytest==8.2.0\nPytest_Xdist==3.6.1\n' >"$d/requirements-dev.txt"
run parallel pytest "$d"
[[ $rc -eq 0 && "$out" == "$expected_line" ]] || fail "requirements-dev xdist: rc=$rc out='$out' err='$err'"
pass "requirements-dev.txt with pytest-xdist proposes -n auto"

# 2b. The repository dir defaults to the current directory.
run_cwd_rc=0
cwd_out="$(cd "$d" && bash "$sp" parallel pytest)" || run_cwd_rc=$?
[[ $run_cwd_rc -eq 0 && "$cwd_out" == "$expected_line" ]] || fail "default dir: rc=$run_cwd_rc out='$cwd_out'"
pass "repo dir defaults to ."

# 3. pytest project without xdist -> empty output, exit 0 (never guessed).
d="$tmp/noxdist"; mkdir -p "$d"
printf '[project]\nname = "demo"\ndependencies = ["pytest>=8"]\n' >"$d/pyproject.toml"
printf 'pytest==8.2.0\n' >"$d/requirements.txt"
run parallel pytest "$d"
[[ $rc -eq 0 && -z "$out" ]] || fail "no xdist: rc=$rc out='$out' err='$err'"
pass "pytest without xdist prints nothing, exit 0"

# 3b. Empty directory -> empty output, exit 0.
d="$tmp/empty"; mkdir -p "$d"
run parallel pytest "$d"
[[ $rc -eq 0 && -z "$out" ]] || fail "empty dir: rc=$rc out='$out' err='$err'"
pass "pytest in an empty dir prints nothing, exit 0"

# 4. Other known stacks print nothing, even with xdist evidence present.
run parallel npm "$tmp/pyproject"
[[ $rc -eq 0 && -z "$out" ]] || fail "parallel npm: rc=$rc out='$out' err='$err'"
while IFS= read -r stack; do
  [[ "$stack" == pytest ]] && continue
  run parallel "$stack" "$tmp/reqs"
  [[ $rc -eq 0 && -z "$out" ]] || fail "parallel $stack: rc=$rc out='$out'"
done < <(bash "$sp" list | tr -d '\r')
pass "parallel <non-pytest stack> prints nothing, exit 0"

# 5. Unknown stack and bad usage exit 64.
run parallel foo "$tmp/reqs"
[[ $rc -eq 64 && -z "$out" ]] || fail "parallel foo: rc=$rc out='$out'"
run parallel
[[ $rc -eq 64 ]] || fail "parallel without stack: rc=$rc"
run parallel pytest "$tmp/reqs" extra
[[ $rc -eq 64 ]] || fail "parallel with too many args: rc=$rc"
run parallel pytest "$tmp/does-not-exist"
[[ $rc -eq 64 ]] || fail "parallel with missing dir: rc=$rc"
run foo
[[ $rc -eq 64 ]] || fail "unknown stack: rc=$rc"
run
[[ $rc -eq 64 ]] || fail "no args: rc=$rc"
run list extra
[[ $rc -eq 64 ]] || fail "list with extra arg: rc=$rc"
pass "unknown stack and bad usage exit 64"

# 6. `list` includes yarn; every `<stack>` has seven keys and no parallel key.
run list
[[ $rc -eq 0 && "$(printf '%s' "$out" | tr -d '\r')" == $'gradle\nmaven\nnpm\npnpm\nyarn\npytest\ngo\ncargo\ndotnet' ]] \
  || fail "list changed: rc=$rc out='$out'"
run pytest
# The signal pattern ends in "E" plus three spaces (pytest's assertion lines).
three_spaces='   '
expected_pytest="CLAUDE_ISSUE_VERIFY_CMD=make verify
CLAUDE_ISSUE_BUILD_PATTERN=pytest|python -m pytest|tox|nox|make +verify
CLAUDE_ISSUE_SIGNAL_PATTERN=FAILED|ERROR|passed|failed|error:|Error:|Traceback|E$three_spaces
CLAUDE_ISSUE_SOURCE_EXT=py
CLAUDE_ISSUE_SOURCE_ROOTS=src tests docs scripts
CLAUDE_ISSUE_IGNORE_DIRS=.venv venv __pycache__ .pytest_cache .mypy_cache dist build
CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX=python -m pytest tests/test_foo.py::test_bar -q"
[[ $rc -eq 0 && "$(printf '%s' "$out" | tr -d '\r')" == "$expected_pytest" ]] || fail "pytest proposal changed: rc=$rc out='$out'"
while IFS= read -r stack; do
  run "$stack"
  [[ $rc -eq 0 ]] || fail "$stack: rc=$rc"
  [[ "$(printf '%s\n' "$out" | grep -c '=')" -eq 7 ]] || fail "$stack: not exactly seven keys"
  ! grep -q 'CLAUDE_ISSUE_VERIFY_PARALLEL_CMD' <<<"$out" || fail "$stack: contains the parallel key"
done < <(bash "$sp" list | tr -d '\r')
pass "list and <stack> unchanged, seven keys, no parallel key"

echo "PASS: test-stack-proposals.sh"
