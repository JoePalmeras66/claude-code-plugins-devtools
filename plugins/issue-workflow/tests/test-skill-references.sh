#!/usr/bin/env bash
# Reference architecture of the issue-workflow skills (issue 110): every skill
# keeps a core SKILL.md within the size budget, links each flat reference from
# exactly one 'Read when' trigger, keeps its workflow phases and safety rules
# in the core, and names only plugin paths that exist. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-skill-references.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
. "$plugin_root/tests/lib/skill-corpus.sh"
tmp="$(fixture_tmpdir skill-references-test)"
trap 'rm -rf "${tmp:?}" || true' EXIT

failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures + 1)); }

skills="$plugin_root/skills"
develop="$skills/develop-issue"

# (a) link integrity and core budget of every skill.
for dir in "$skills"/*/; do
  dir="${dir%/}"
  name="${dir##*/}"
  if out="$(skill_reference_lint "$dir")"; then pass "reference lint: $name"
  else fail "reference lint: $name: $out"; fi
done

# (b) each lint rule detects its violation on a mutated copy of develop-issue.
negative() { # negative <rule> <mutation command...>
  local rule="$1" copy="$tmp/neg-$1/develop-issue" out
  shift
  rm -rf "${tmp:?}/neg-$rule"
  mkdir -p "$tmp/neg-$rule"
  cp -R "$develop" "$copy"
  "$@" "$copy"
  out="$(skill_reference_lint "$copy" || true)"
  if grep -Fq "skill-reference: $rule: " <<<"$out"; then pass "lint detects $rule"
  else fail "lint misses $rule: $out"; fi
}
mut_orphan() { printf '# Orphan\n\ntext\n' >"$1/references/orphan.md"; }
mut_missing() { printf 'Read when nothing applies: [references/absent.md](references/absent.md)\n' >>"$1/SKILL.md"; }
mut_duplicate() { printf 'Read when a second trigger applies: [references/verify.md](references/verify.md)\n' >>"$1/SKILL.md"; }
mut_duplicate_condition() {
  # Same condition text as the verify trigger, but linking another existing reference.
  printf '# Extra\n\ntext\n' >"$1/references/extra.md"
  grep -m 1 '^Read when .*(references/verify\.md)' "$1/SKILL.md" | sed 's/verify\.md/extra.md/g' >>"$1/SKILL.md"
}
mut_nested() { printf '\nSee references/fix-loop.md.\n' >>"$1/references/verify.md"; }
mut_heading() { printf '\n## Second level\n' >>"$1/references/verify.md"; }
mut_title() { sed -i '1s/^# /### /' "$1/references/verify.md"; }
mut_subdir() { mkdir -p "$1/references/nested"; printf '# Nested\n' >"$1/references/nested/deep.md"; }
mut_name() { printf '# Bad name\n' >"$1/references/Bad_Name.md"; }
mut_lines() { local i; for ((i = 0; i < 520; i++)); do printf 'x\n'; done >>"$1/SKILL.md"; }
mut_bytes() { head -c 21000 /dev/zero | tr '\0' 'y' >>"$1/SKILL.md"; printf '\n' >>"$1/SKILL.md"; }
negative orphan_reference mut_orphan
negative missing_reference mut_missing
negative duplicate_trigger mut_duplicate
negative duplicate_trigger mut_duplicate_condition
negative nested_reference mut_nested
negative heading_level mut_heading
negative heading_level mut_title
negative subdirectory mut_subdir
negative subdirectory mut_name
negative core_lines mut_lines
negative core_bytes mut_bytes

# A heading inside a code fence of a reference is no heading.
copy="$tmp/fence/develop-issue"
mkdir -p "$tmp/fence"
cp -R "$develop" "$copy"
printf '\n```bash\n# a shell comment\n## another\n```\n' >>"$copy/references/verify.md"
if out="$(skill_reference_lint "$copy")"; then pass 'fenced comment is no heading'
else fail "fenced comment flagged: $out"; fi

# The corpus equals the core with each reference body inlined after its trigger.
corpus="$(skill_corpus "$develop")"
for ref in "$develop"/references/*.md; do
  body="$(tail -n +2 "$ref" | tr -d '\r')"
  if [[ $corpus == *"$body"* ]]; then pass "corpus inlines ${ref##*/}"
  else fail "corpus misses ${ref##*/}"; fi
done

# (c) every ${CLAUDE_PLUGIN_ROOT}/<path> named by a skill exists in the plugin.
mapfile -t named < <(cat "$skills"/*/SKILL.md "$skills"/*/references/*.md 2>/dev/null | tr -d '\r' \
  | grep -oE '\$\{CLAUDE_PLUGIN_ROOT\}/[A-Za-z0-9_./-]+' | sed -E 's#^\$\{CLAUDE_PLUGIN_ROOT\}/##; s#[.]+$##' | LC_ALL=C sort -u)
(( ${#named[@]} > 0 )) || fail 'no ${CLAUDE_PLUGIN_ROOT} path found'
for path in "${named[@]}"; do
  if [[ -e "$plugin_root/$path" ]]; then pass "plugin path exists: $path"
  else fail "plugin path missing: $path"; fi
done

# (d) phase coverage: the headings of the unsplit skills stay in the core.
core_has() { # core_has <skill> <exact line>
  if tr -d '\r' <"$skills/$1/SKILL.md" | grep -Fx -- "$2" >/dev/null; then pass "$1 core keeps: $2"
  else fail "$1 core lost: $2"; fi
}
for heading in '## 0. Configuration gate' '## R. Role lifecycle' '## 1. Select' '## 2. Plan gate' \
  '## 3. Split into work packages' '## 4. Implement' '### 4a. Single mode' '### 4b. Parallel mode' \
  '### 4c. Blocked or interactive implementer' '### 4d. Collecting implementer results' \
  '## 5. Verify independently' '## 6. Fix and re-verify' '## Completion'; do
  core_has develop-issue "$heading"
done
if grep -Fxq '### 4e. Implementer lifecycle of one context' <<<"$corpus"; then pass 'develop-issue corpus keeps step 4e'
else fail 'develop-issue corpus lost step 4e'; fi
for heading in '## 1. Current state' '## 2. Evidence from the repository (read-only)' '## 3. Ask (round 1: the stack)' \
  '## 4. Ask (round 2: the facts)' '## 5. Confirm' '## 6. Write' '## 6a. Permissions (also when already configured)' \
  '## 7. Report' '## 8. Herdr runtime check (read-only)'; do
  core_has setup "$heading"
done
for heading in '## Preconditions' '## Audit summary' '## 1. Commit, push and open/reuse the PR' '## 2. APPROVE mode' \
  '## 3. AUTO mode' '## Result'; do
  core_has atomic-commits-and-open-pr "$heading"
done

# (e) safety-critical rules stay visible in the develop-issue core itself.
for pin in \
  '`AUTO` is valid only when explicitly supplied for this run and is never inferred or persisted' \
  'Invoke only one workflow agent at a time' \
  'Keep agent results out of your own context' \
  '`AUTO` follows `${CLAUDE_PLUGIN_ROOT}/auto-contract.md`' \
  'Safety gates and failure domains remain in force.' \
  'In `APPROVE` mode, obtain explicit user approval exactly as before.' \
  'never infer it from prior conversation or configuration' \
  'any other safety gate is never auto-approved' \
  'never pass a reference to an agent' \
  'never act on the summary alone' \
  'Never decide a dialog without the user' \
  'remain the only PASS authority' \
  'Never call the work complete.' \
  'a failed or blocked gate is never auto-approved'; do
  if tr -d '\r' <"$develop/SKILL.md" | grep -F -- "$pin" >/dev/null; then pass "develop-issue core pins: $pin"
  else fail "develop-issue core lost: $pin"; fi
done

# Each develop-issue trigger stands in the section whose text it guards, before
# any step text: at most one summary line separates it from the section heading
# (the run-summary trigger closes the introduction).
declare -A trigger_section=(
  [run-summary]='# Develop one GitHub issue'
  [preflight]='## 0. Configuration gate'
  [role-lifecycle]='## R. Role lifecycle'
  [select-and-plan]='## 2. Plan gate'
  [work-packages]='## 3. Split into work packages'
  [implement-parallel]='### 4b. Parallel mode'
  [implementer-dialogs]='### 4c. Blocked or interactive implementer'
  [collect-evidence]='### 4d. Collecting implementer results'
  [implementer-results]='#### Routing a collected result'
  [verify]='## 5. Verify independently'
  [fix-loop]='## 6. Fix and re-verify'
  [completion]='## Completion'
)
for ref in "${!trigger_section[@]}"; do
  [[ -f "$develop/references/$ref.md" ]] || { fail "missing develop-issue reference $ref.md"; continue; }
  placement="$(tr -d '\r' <"$develop/SKILL.md" | awk -v ref="references/$ref.md" '
    /^#+ / { heading = $0; text = 0; next }
    /^Read when / && index($0, "(" ref ")") { print heading "\t" text; exit }
    /[^[:space:]]/ { text++ }
  ')"
  section="${placement%%$'\t'*}"
  lines_before="${placement##*$'\t'}"
  if [[ $section != "${trigger_section[$ref]}" ]]; then
    fail "trigger of $ref.md stands in '$section', expected '${trigger_section[$ref]}'"
  elif [[ $ref != run-summary ]] && (( lines_before > 1 )); then
    fail "trigger of $ref.md follows $lines_before lines of step text"
  else
    pass "trigger of $ref.md guards ${trigger_section[$ref]}"
  fi
done

# (f) exactly one acceptance-unfulfillable scope, in references/select-and-plan.md.
count="$(grep -c 'ask-scope: acceptance-unfulfillable' <<<"$corpus" || true)"
[[ $count == 1 ]] && pass 'corpus holds one acceptance-unfulfillable scope' || fail "acceptance-unfulfillable scopes in corpus: $count"
if grep -q 'ask-scope: acceptance-unfulfillable' "$develop/references/select-and-plan.md" \
  && ! grep -q 'ask-scope: acceptance-unfulfillable' "$develop/SKILL.md"; then
  pass 'acceptance-unfulfillable scope lives in references/select-and-plan.md'
else
  fail 'acceptance-unfulfillable scope must live in references/select-and-plan.md'
fi

# The collection command must follow the lifecycle wait and precede its outcomes.
fence_line="$(grep -n -F 'before accepting a collected implementer report' <<<"$corpus" | sed -n 1p | cut -d: -f1 || true)"
wait_line="$(grep -n -F 'through one Bash call per context after the lifecycle wait settled:' <<<"$corpus" | sed -n 1p | cut -d: -f1 || true)"
collect_line="$(grep -n -F '`bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-result.sh" collect' <<<"$corpus" | awk -F: '!done && $2 ~ /^`bash / { print $1; done = 1 }' || true)"
exit_line="$(grep -n -F '1. Exit 0 (`READY_FOR_MERGE`' <<<"$corpus" | awk -F: '!done && $2 ~ /^1[.] Exit 0 / { print $1; done = 1 }' || true)"
if [[ -n $fence_line && -n $wait_line && -n $collect_line && -n $exit_line ]] \
  && (( fence_line < wait_line && wait_line < collect_line && collect_line < exit_line )); then
  pass 'develop-issue corpus keeps step 4d collect order'
else
  fail 'develop-issue corpus keeps step 4d collect order'
fi

if (( failures > 0 )); then
  printf 'test-skill-references: %d failure(s)\n' "$failures" >&2
  exit 1
fi
printf 'test-skill-references: all tests passed\n'
