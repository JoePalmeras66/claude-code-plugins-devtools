#!/usr/bin/env bash
# Candidate configuration values per known tech stack, used only by
# `/issue-workflow:setup` to propose options in its questions. Nothing here is
# a default: the user picks or edits every value, and no script reads this file
# at run time.
#
#   stack-proposals.sh list            prints the known stack ids, one per line
#   stack-proposals.sh <stack>         prints KEY=value lines for every config key
#   stack-proposals.sh parallel <stack> [<repo dir>]
#                                      prints the optional line
#                                      CLAUDE_ISSUE_VERIFY_PARALLEL_CMD=<command>
#                                      only when the repository (default .)
#                                      shows evidence for it, else nothing.
#                                      Only pytest has a proposal, `python -m
#                                      pytest -n auto`, when pytest-xdist is
#                                      declared in pyproject.toml, setup.cfg,
#                                      setup.py, tox.ini, Pipfile, poetry.lock
#                                      or requirements*.txt. Never guessed.
#
# Exit code: 0; 64 on usage errors or an unknown stack.
set -u

usage() { echo "usage: stack-proposals.sh list | <stack> | parallel <stack> [<repo dir>]" >&2; exit 64; }

stacks=(gradle maven npm pnpm pytest go cargo dotnet)

known_stack() { # <stack>
  local s
  for s in "${stacks[@]}"; do [[ "$1" == "$s" ]] && return 0; done
  return 1
}

has_xdist() { # <dir>: 0 when a dependency file in <dir> declares pytest-xdist
  local f
  shopt -s nullglob
  for f in "$1"/pyproject.toml "$1"/setup.cfg "$1"/setup.py "$1"/tox.ini \
           "$1"/Pipfile "$1"/poetry.lock "$1"/requirements*.txt; do
    [[ -f "$f" ]] && grep -qiE 'pytest[-_]xdist' "$f" && return 0
  done
  return 1
}

if [[ $# -ge 1 && "$1" == "parallel" ]]; then
  [[ $# -eq 2 || $# -eq 3 ]] || usage
  known_stack "$2" || { echo "unknown stack '$2'; known: ${stacks[*]}" >&2; exit 64; }
  dir="${3:-.}"
  [[ -d "$dir" ]] || { echo "not a directory: $dir" >&2; exit 64; }
  if [[ "$2" == "pytest" ]] && has_xdist "$dir"; then
    printf 'CLAUDE_ISSUE_VERIFY_PARALLEL_CMD=%s\n' 'python -m pytest -n auto'
  fi
  exit 0
fi

[[ $# -eq 1 ]] || usage

if [[ "$1" == "list" ]]; then
  printf '%s\n' "${stacks[@]}"
  exit 0
fi

emit() { # <verify> <build-pattern> <signal-pattern> <ext> <roots> <ignore> <focused-syntax>
  printf 'CLAUDE_ISSUE_VERIFY_CMD=%s\n' "$1"
  printf 'CLAUDE_ISSUE_BUILD_PATTERN=%s\n' "$2"
  printf 'CLAUDE_ISSUE_SIGNAL_PATTERN=%s\n' "$3"
  printf 'CLAUDE_ISSUE_SOURCE_EXT=%s\n' "$4"
  printf 'CLAUDE_ISSUE_SOURCE_ROOTS=%s\n' "$5"
  printf 'CLAUDE_ISSUE_IGNORE_DIRS=%s\n' "$6"
  printf 'CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX=%s\n' "$7"
}

case "$1" in
  gradle)
    emit './gradlew --console=plain build' \
      'gradlew|make +verify|scripts/verify\.sh' \
      'BUILD SUCCESSFUL|BUILD FAILED|What went wrong|Execution failed|> Task .* FAILED|tests completed|FAILED$|error:|warning:|\[ant:checkstyle\]|SpotBugs|Caused by:|^e: |[A-Za-z0-9_.$]+(Exception|Error): ' \
      'java kt' \
      'src docs scripts' \
      'build .gradle' \
      "./gradlew test --tests 'a.b.FooTest'" ;;
  maven)
    emit './mvnw --batch-mode verify' \
      'mvnw|mvn |make +verify|scripts/verify\.sh' \
      'BUILD SUCCESS|BUILD FAILURE|\[ERROR\]|Tests run:.*Failures: [1-9]|Tests run:.*Errors: [1-9]|Caused by:|[A-Za-z0-9_.$]+(Exception|Error): ' \
      'java kt' \
      'src docs scripts' \
      'target' \
      "./mvnw --batch-mode test -Dtest=FooTest" ;;
  npm)
    emit 'npm run verify' \
      'npm (run|test|ci)|npx (jest|vitest|tsc|eslint)|make +verify' \
      'npm ERR!|error TS[0-9]+|ERROR|FAIL |✕|✖|Tests: .*failed|Test Suites: .*failed|Error:|error:' \
      'ts tsx js jsx mjs cjs' \
      'src test tests docs scripts' \
      'node_modules dist build coverage .next' \
      "npm test -- --testPathPattern 'src/foo' -t 'does x'" ;;
  pnpm)
    emit 'pnpm run verify' \
      'pnpm (run|test|exec)|npx (jest|vitest|tsc|eslint)|make +verify' \
      'ERR_PNPM|error TS[0-9]+|ERROR|FAIL |✕|✖|Tests: .*failed|Test Files .*failed|Error:|error:' \
      'ts tsx js jsx mjs cjs' \
      'src test tests docs scripts' \
      'node_modules dist build coverage .next' \
      "pnpm test -- src/foo.test.ts -t 'does x'" ;;
  pytest)
    emit 'make verify' \
      'pytest|python -m pytest|tox|nox|make +verify' \
      'FAILED|ERROR|passed|failed|error:|Error:|Traceback|E   ' \
      'py' \
      'src tests docs scripts' \
      '.venv venv __pycache__ .pytest_cache .mypy_cache dist build' \
      "python -m pytest tests/test_foo.py::test_bar -q" ;;
  go)
    emit 'go vet ./... && go test ./...' \
      'go (build|test|vet)|golangci-lint|make +verify' \
      '^--- FAIL|^FAIL|^ok |panic:|cannot |undefined:|error:|Error:' \
      'go' \
      'cmd internal pkg docs scripts' \
      'bin vendor' \
      "go test ./internal/foo -run 'TestBar'" ;;
  cargo)
    emit 'cargo test --all-targets' \
      'cargo (build|test|clippy|check)|make +verify' \
      'error(\[E[0-9]+\])?:|warning:|test result:|FAILED|panicked at|failures:' \
      'rs' \
      'src tests benches docs scripts' \
      'target' \
      "cargo test foo::bar_test" ;;
  dotnet)
    emit 'dotnet test' \
      'dotnet (build|test|restore)|make +verify' \
      'error [A-Z]+[0-9]+|warning [A-Z]+[0-9]+|Build succeeded|Build FAILED|Failed!|Passed!|Failed [A-Za-z0-9_.]+ \[' \
      'cs fs vb' \
      'src test tests docs scripts' \
      'bin obj' \
      "dotnet test --filter 'FullyQualifiedName~FooTests'" ;;
  *)
    echo "unknown stack '$1'; known: ${stacks[*]}" >&2
    exit 64 ;;
esac
exit 0
