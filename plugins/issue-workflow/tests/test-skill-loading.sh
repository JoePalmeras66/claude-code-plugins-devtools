#!/usr/bin/env bash
# Dry-run comparison of the instructions a skill run loads before and after the
# reference split (issue 110). For each scenario of
# tests/fixtures/skill-loading/scenarios.json the loaded text is the core
# SKILL.md plus the named references (CR stripped); 'before' is the size of the
# unsplit SKILL.md at the fixture's baseline commit. A scenario that does not
# load every reference must load less than before. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-skill-loading.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
command -v jq >/dev/null 2>&1 || { echo 'test-skill-loading: jq required' >&2; exit 1; }
fixture="$plugin_root/tests/fixtures/skill-loading/scenarios.json"
skills="$plugin_root/skills"

failures=0
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures + 1)); }
# jq on Windows may print CRLF; strip it from every raw value.
jqr() { jq "$@" | tr -d '\r'; }
bytes() { tr -d '\r' <"$1" | wc -c | tr -d ' '; }

count="$(jqr '.scenarios | length' "$fixture")"
(( count >= 8 )) || fail "expected at least 8 scenarios, found $count"
for required in approve-plan-rejected approve-single-pass auto-single-pass auto-packages-fix develop-auto-full \
  atomic-approve atomic-auto-full setup-full; do
  jq -e --arg n "$required" '.scenarios | any(.name == $n)' "$fixture" >/dev/null || fail "missing scenario $required"
done

for ((i = 0; i < count; i++)); do
  name="$(jqr -r ".scenarios[$i].name" "$fixture")"
  skill="$(jqr -r ".scenarios[$i].skill" "$fixture")"
  mode="$(jqr -r ".scenarios[$i].mode" "$fixture")"
  full="$(jqr -r ".scenarios[$i].fullLoading" "$fixture")"
  before="$(jqr -r --arg s "$skill" '.beforeBytes[$s] // empty' "$fixture")"
  mapfile -t loads < <(jqr -r ".scenarios[$i].loads[]" "$fixture")
  [[ $mode == APPROVE || $mode == AUTO ]] || fail "$name: invalid mode $mode"
  [[ -n $before ]] || { fail "$name: no beforeBytes for $skill"; continue; }
  [[ -f "$skills/$skill/SKILL.md" ]] || { fail "$name: unknown skill $skill"; continue; }

  after="$(bytes "$skills/$skill/SKILL.md")"
  declare -A loaded=()
  for ref in "${loads[@]}"; do
    file="$skills/$skill/references/$ref.md"
    if [[ ! -f $file ]]; then fail "$name: loads missing reference $ref"; continue; fi
    loaded[$ref]=1
    after=$((after + $(bytes "$file")))
  done

  if [[ $full == true ]]; then
    for file in "$skills/$skill"/references/*.md; do
      [[ -f $file ]] || continue
      ref="${file##*/}"; ref="${ref%.md}"
      [[ -n ${loaded[$ref]:-} ]] || fail "$name: full loading misses reference $ref"
    done
  elif (( after >= before )); then
    fail "$name: loads $after bytes, not less than the unsplit $before"
  fi
  unset loaded
  printf 'skill-loading: %s %s before=%d after=%d delta=%d\n' "$name" "$mode" "$before" "$after" $((after - before))
done

if (( failures > 0 )); then
  printf 'test-skill-loading: %d failure(s)\n' "$failures" >&2
  exit 1
fi
printf 'test-skill-loading: all tests passed\n'
