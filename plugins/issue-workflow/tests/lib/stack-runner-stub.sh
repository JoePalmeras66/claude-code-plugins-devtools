#!/usr/bin/env bash
# Deterministic fixture runner. STACK_STUB_FIXTURE names the copied fixture.json;
# STACK_STUB_LOG records argv0 and args. Known commands emit fixture stub signals,
# and ISSUE_WORKFLOW_FIXTURE_FAIL=1 makes every mode fail without running toolchains.
set -euo pipefail

fixture=${STACK_STUB_FIXTURE:?}
log=${STACK_STUB_LOG:?}
runner=${0##*/}
[[ $runner != gradlew && $runner != mvnw ]] || runner="./$runner"
actual="$runner"
for arg in "$@"; do actual+=" $arg"; done
printf '%s\n' "$actual" >> "$log"

normalize() { printf '%s' "${1//\'/}"; }
mode=''
for candidate in full focused failing parallel; do
  if [[ $candidate == full ]]; then
    expected=$(jq -r '.env.CLAUDE_ISSUE_VERIFY_CMD' "$fixture")
  else
    expected=$(jq -r --arg key "$candidate" '.commands[$key] // empty' "$fixture")
  fi
  [[ -n $expected ]] || continue
  if [[ $actual == "$(normalize "$expected")" ]]; then mode=$candidate; break; fi
done
if [[ -z $mode ]]; then
  printf 'stack-runner-stub: unexpected command\n' >&2
  exit 127
fi

if [[ $mode == focused || $mode == failing ]]; then
  target=''
  case "$(jq -r '.stack' "$fixture")" in
    pytest)
      for arg in "$@"; do [[ $arg != tests/* ]] || target=${arg%%::*}; done ;;
    cargo)
      while (( $# > 1 )); do
        if [[ $1 == --test ]]; then target="tests/$2.rs"; break; fi
        shift
      done ;;
    npm)
      while (( $# > 1 )); do
        if [[ $1 == --testPathPattern ]]; then target="$2.test.ts"; break; fi
        shift
      done ;;
    gradle)
      while (( $# > 1 )); do
        if [[ $1 == --tests ]]; then target="src/test/java/${2//.//}.java"; break; fi
        shift
      done ;;
    maven)
      for arg in "$@"; do
        if [[ $arg == -Dtest=* ]]; then target="src/test/java/com/example/demo/${arg#-Dtest=}.java"; break; fi
      done ;;
  esac
  if [[ -z $target || ! -f $target ]]; then
    printf 'stack-runner-stub: missing test target: %s\n' "$target" >&2
    exit 127
  fi
fi

result=pass
if [[ ${ISSUE_WORKFLOW_FIXTURE_FAIL:-} == 1 ]]; then result=fail; fi
jq -r --arg mode "$mode" --arg result "$result" '.stub[$mode][$result]' "$fixture"
[[ $result == pass ]]
