#!/usr/bin/env bash
# Candidate configuration values per known tech stack, used only by
# `/issue-workflow:setup` to propose options in its questions. Nothing here is
# a default: the user picks or edits every value, and no script reads this file
# at run time.
#
#   stack-proposals.sh list            prints the known stack ids, one per line
#   stack-proposals.sh <stack>         prints KEY=value lines for every config key
#   stack-proposals.sh detect [<repo dir>]
#                                      reads project markers and prints detected
#                                      stacks, evidence, and mapped capabilities.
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

usage() { echo "usage: stack-proposals.sh list | <stack> | parallel <stack> [<repo dir>] | detect [<repo dir>]" >&2; exit 64; }

stacks=(gradle maven npm pnpm yarn pytest go cargo dotnet)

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

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

detect() { # <repo dir>: read project markers, emit evidence and proposals
  local root="$1" rel path file stack family ancestor parent candidate mapped line i
  local manifest python_manifest python_pytest pm count=0 depth
  local -a dirs=() records=() evidence=() candidates=() files=()
  local -A seen_dirs=() detected=()

  # Files at find depth 4 belong to directories at depth 3.
  mapfile -t files < <(LC_ALL=C find "$root" \
    \( -type d \( -name .git -o -name .claude -o -name node_modules -o -name target -o -name build -o -name dist -o -name out -o -name .gradle -o -name .venv -o -name venv -o -name __pycache__ -o -name vendor -o -name bin -o -name obj -o -name coverage -o -name .next \) -prune \) -o \
    \( -type f -maxdepth 4 -print \) | LC_ALL=C sort)
  for file in "${files[@]}"; do
    rel="${file#"$root"/}"
    [[ "$file" == "$root"/* ]] || rel="${file#"$root"}"
    rel="${rel#/}"
    [[ "$rel" == */* ]] && rel="${rel%/*}" || rel=.
    seen_dirs["$rel"]=1
  done
  # Ancestors must be handled before their modules, regardless of spelling.
  for depth in 0 1 2 3; do
    mapfile -t candidates < <(for rel in "${!seen_dirs[@]}"; do
      candidate="${rel//[^\/]/}"
      [[ "$rel" == . ]] && candidate=''
      [[ ${#candidate} -eq $depth ]] && printf '%s\n' "$rel"
    done | LC_ALL=C sort)
    dirs+=("${candidates[@]}")
  done

  for rel in "${dirs[@]}"; do
    [[ -n "$rel" ]] || continue
    path="$root"; [[ "$rel" == . ]] || path="$root/$rel"
    candidates=()
    [[ -f "$path/build.gradle" || -f "$path/build.gradle.kts" || -f "$path/settings.gradle" || -f "$path/settings.gradle.kts" ]] && candidates+=(gradle)
    [[ -f "$path/pom.xml" ]] && candidates+=(maven)
    [[ -f "$path/Cargo.toml" ]] && candidates+=(cargo)
    [[ -f "$path/go.mod" ]] && candidates+=(go)
    if [[ -f "$path/package.json" || -f "$path/pnpm-lock.yaml" || -f "$path/yarn.lock" || -f "$path/package-lock.json" ]]; then
      if [[ -f "$path/pnpm-lock.yaml" ]]; then pm=pnpm
      elif [[ -f "$path/yarn.lock" ]]; then pm=yarn
      elif [[ -f "$path/package-lock.json" ]]; then pm=npm
      else
        pm="$(sed -nE 's/.*"packageManager"[[:space:]]*:[[:space:]]*"(pnpm|yarn|npm)@[^\"]*".*/\1/p' "$path/package.json" | head -n 1)"
        pm="${pm:-npm}"
      fi
      candidates+=("$pm")
    fi
    shopt -s nullglob
    local dotnet_files=("$path"/*.sln "$path"/*.csproj)
    ((${#dotnet_files[@]})) && candidates+=(dotnet)
    python_manifest=0; python_pytest=0
    local python_files=("$path"/pyproject.toml "$path"/setup.cfg "$path"/setup.py "$path"/tox.ini "$path"/Pipfile "$path"/requirements*.txt "$path"/pytest.ini "$path"/conftest.py)
    for manifest in "${python_files[@]}"; do
      [[ -f "$manifest" ]] || continue
      python_manifest=1
      case "${manifest##*/}" in
        pytest.ini|conftest.py) python_pytest=1 ;;
        *) grep -qiE 'pytest|\[tool\.pytest' "$manifest" && python_pytest=1 ;;
      esac
    done
    (( python_pytest )) && candidates+=(pytest)

    for stack in "${candidates[@]}"; do
      ancestor=''; parent="$rel"
      while [[ "$parent" != . ]]; do
        [[ "$parent" == */* ]] && parent="${parent%/*}" || parent=.
        if [[ -n "${detected[$stack|$parent]:-}" ]]; then ancestor="$parent"; break; fi
      done
      if [[ -n "$ancestor" ]]; then
        for ((i = 0; i < ${#records[@]}; i++)); do
          if [[ "${records[$i]}" == "CAPABILITY: $stack dir=$ancestor "* ]]; then
            records=("${records[@]:0:i}" "EVIDENCE: $stack dir=$ancestor module $rel" "${records[@]:i}")
            break
          fi
        done
        continue
      fi
      detected["$stack|$rel"]=1
      count=$((count + 1))
      evidence=()
      case "$stack" in
        pytest)
          family=python
          evidence+=("pytest evidence")
          ;;
        gradle)
          family=java
          [[ -f "$path/gradlew" ]] && evidence+=("gradle wrapper gradlew present") || evidence+=("gradle wrapper gradlew missing")
          grep -lq 'org\.springframework\.boot' "$path"/build.gradle* "$path"/settings.gradle* 2>/dev/null && evidence+=(spring-boot)
          grep -lq 'useJUnitPlatform' "$path"/build.gradle* "$path"/settings.gradle* 2>/dev/null && evidence+=(junit-platform)
          ;;
        maven)
          family=java
          [[ -f "$path/mvnw" ]] && evidence+=("maven wrapper mvnw present") || evidence+=("maven wrapper mvnw missing")
          grep -qE 'spring-boot-starter-parent|spring-boot-maven-plugin|org\.springframework\.boot' "$path/pom.xml" && evidence+=(spring-boot)
          grep -q 'maven-surefire-plugin' "$path/pom.xml" && evidence+=(surefire)
          grep -q 'maven-failsafe-plugin' "$path/pom.xml" && evidence+=(failsafe)
          grep -qE 'junit-jupiter|<artifactId>junit</artifactId>' "$path/pom.xml" && evidence+=(junit)
          ;;
        cargo)
          family=rust
          grep -q '\[workspace\]' "$path/Cargo.toml" && evidence+=("cargo workspace")
          ;;
        npm|pnpm|yarn)
          family=js-ts
          [[ ! -f "$path/pnpm-lock.yaml" && ! -f "$path/yarn.lock" && ! -f "$path/package-lock.json" ]] && evidence+=("no lockfile")
          [[ -f "$path/tsconfig.json" ]] && evidence+=(typescript)
          local jest_files=("$path"/jest.config.*) vitest_files=("$path"/vitest.config.*) playwright_files=("$path"/playwright.config.*)
          if ((${#jest_files[@]})) || { [[ -f "$path/package.json" ]] && grep -q '"jest"' "$path/package.json"; }; then evidence+=(jest); fi
          if ((${#vitest_files[@]})) || { [[ -f "$path/package.json" ]] && grep -q '"vitest"' "$path/package.json"; }; then evidence+=(vitest); fi
          if ((${#playwright_files[@]})) || { [[ -f "$path/package.json" ]] && grep -q '"@playwright/test"' "$path/package.json"; }; then evidence+=(playwright); fi
          if [[ -f "$path/pnpm-workspace.yaml" ]] || { [[ -f "$path/package.json" ]] && grep -q '"workspaces"' "$path/package.json"; }; then evidence+=(workspaces); fi
          if [[ -f "$path/package.json" ]]; then
            grep -qE '"verify"[[:space:]]*:' "$path/package.json" && evidence+=("scripts verify")
            grep -qE '"test"[[:space:]]*:' "$path/package.json" && evidence+=("scripts test")
          fi
          ;;
        go) family=go ;;
        dotnet) family=dotnet ;;
      esac
      records+=("DETECTED: $stack dir=$rel family=$family")
      for line in "${evidence[@]}"; do records+=("EVIDENCE: $stack dir=$rel $line"); done
      if mapped="$(bash "$script_dir/stack-proposals.sh" "$stack" | bash "$script_dir/capabilities.sh" map)"; then
        while IFS= read -r line; do [[ -n "$line" ]] && records+=("CAPABILITY: $stack dir=$rel $line"); done <<<"$mapped"
      else
        records+=("CAPABILITY: $stack dir=$rel unavailable")
      fi
      if [[ "$stack" == pytest ]] && has_xdist "$path"; then
        records+=("CAPABILITY: pytest dir=$rel verify.parallel=python -m pytest -n auto (proposal, requires a parallel-safe suite)")
      fi
    done
    if (( python_manifest && !python_pytest )); then records+=("EVIDENCE: pytest dir=$rel python manifest without pytest"); fi
  done

  if (( count == 0 )); then
    printf 'DETECTED: unknown dir=. family=unknown\n'
    ((${#records[@]})) && printf '%s\n' "${records[@]}"
    if [[ -f "$root/Makefile" ]]; then
      for line in verify test check; do
        grep -qE "^$line[[:space:]]*:" "$root/Makefile" && printf 'EVIDENCE: unknown dir=. Makefile target %s\n' "$line"
      done
    fi
    [[ -f "$root/scripts/verify.sh" ]] && printf 'EVIDENCE: unknown dir=. scripts/verify.sh\n'
    local workflows=("$root"/.github/workflows/*.yml)
    for file in "${workflows[@]}"; do
      while IFS= read -r line; do
        line="${line#*run:}"
        line="$(printf '%s' "$line" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
        [[ -n "$line" ]] && printf 'EVIDENCE: unknown dir=. workflow run: %s\n' "$line"
        count=$((count + 1)); (( count >= 5 )) && break 2
      done < <(grep 'run:' "$file" || true)
    done
    printf 'NEXT: unknown dir=. explicit commands required: enter every CLAUDE_ISSUE_* value as free text\n'
  else
    printf '%s\n' "${records[@]}"
    (( count > 1 )) && printf 'MONOREPO: yes detected=%s\n' "$count"
  fi
}

if [[ $# -ge 1 && "$1" == detect ]]; then
  [[ $# -le 2 ]] || usage
  dir="${2:-.}"
  [[ -d "$dir" ]] || { echo "not a directory: $dir" >&2; exit 64; }
  detect "$dir"
  exit 0
fi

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
  yarn)
    emit 'yarn run verify' \
      'yarn (run|test|exec)?|npx (jest|vitest|tsc|eslint)|make +verify' \
      'error TS[0-9]+|ERROR|FAIL |✕|✖|Tests: .*failed|Test Files .*failed|Error:|error:' \
      'ts tsx js jsx mjs cjs' \
      'src test tests docs scripts' \
      'node_modules dist build coverage .next' \
      "yarn test src/foo.test.ts -t 'does x'" ;;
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
