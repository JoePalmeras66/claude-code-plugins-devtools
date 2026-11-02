#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
repo_root="$(cd "$plugin_root/../.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
. "$plugin_root/tests/lib/skill-frontmatter.sh"
tmp="$(fixture_tmpdir skill-frontmatter)"
trap 'rm -rf -- "$tmp"' EXIT

fail() { echo "not ok - $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

# Prints the top-level frontmatter keys of a SKILL.md, one per line.
frontmatter_keys() {
  awk 'NR == 1 { next } /^---\r?$/ { exit } /^[^[:space:]#][^:]*:/ { sub(/:.*/, ""); print }' "$1"
}

new_name='atomic-commits-and-open-pr'
skills=(atomic-commits-and-open-pr close-issue develop-issue github-issue-creator setup)

# (a) committed skills lint, count and key set
shopt -s nullglob
committed=("$plugin_root"/skills/*/SKILL.md)
shopt -u nullglob
[[ ${#committed[@]} -eq 5 ]] || fail "expected 5 skills, found ${#committed[@]}"
for file in "${committed[@]}"; do
  skill_frontmatter_lint "$file" > "$tmp/lint.out" || fail "lint $(cat "$tmp/lint.out")"
  while IFS= read -r key; do
    case "$key" in
      name|description|argument-hint|disable-model-invocation) ;;
      *) fail "unexpected key '$key' in $file" ;;
    esac
  done < <(frontmatter_keys "$file")
done
pass 'committed skills pass skill_frontmatter_lint with only name, description, argument-hint, disable-model-invocation'

# (b) invocation contract for the five named skills
for skill in "${skills[@]}"; do
  file="$plugin_root/skills/$skill/SKILL.md"
  [[ -f $file ]] || fail "missing skill $skill"
  frontmatter="$(awk 'NR == 1 { next } /^---\r?$/ { exit } { print }' "$file" | tr -d '\r')"
  grep -Fxq 'disable-model-invocation: true' <<< "$frontmatter" || fail "$skill lacks disable-model-invocation: true"
  if grep -Eq '^user-invocable:[[:space:]]*false' <<< "$frontmatter"; then
    fail "$skill sets user-invocable: false"
  fi
done
pass 'all five skills carry disable-model-invocation: true and stay user-invocable'

# (c) negative fixtures in a tmpdir
fixture() {
  local dir="$1" frontmatter="$2" body="${3:-Body text.}"
  mkdir -p "$tmp/skills/$dir"
  printf -- '---\n%s\n---\n\n%s\n' "$frontmatter" "$body" > "$tmp/skills/$dir/SKILL.md"
  printf '%s' "$tmp/skills/$dir/SKILL.md"
}
good_description='description: Does a thing for the test. Use when the test needs it.'
negative() {
  local label="$1" rule="$2" file="$3" rc=0
  skill_frontmatter_lint "$file" > "$tmp/bad.out" 2>&1 || rc=$?
  [[ $rc == 1 ]] || fail "$label exit $rc"
  grep -Fxq "skill-frontmatter: $rule: $file" "$tmp/bad.out" || fail "$label rule $rule"
}

valid="$(fixture valid-skill "name: valid-skill
$good_description
disable-model-invocation: true" 'Runs git push.')"
skill_frontmatter_lint "$valid" > "$tmp/valid.out" || fail "valid fixture $(cat "$tmp/valid.out")"
pass 'valid fixture passes'

negative 'uppercase name' name "$(fixture Upper-Skill "name: Upper-Skill
$good_description")"
negative 'name/directory mismatch' name "$(fixture dir-name "name: other-name
$good_description")"
negative 'unknown field' unknown_field "$(fixture unknown-field "name: unknown-field
$good_description
foo: bar")"
negative 'imperative description' description "$(fixture imperative "name: imperative
description: Do a thing for the test. Use when the test needs it.")"
negative 'missing description' description "$(fixture no-description 'name: no-description')"
negative 'description with angle brackets' description "$(fixture angle "name: angle
description: Does a <x> thing. Use when the test needs it.")"
negative 'model-invocable merge' invocation_policy "$(fixture auto-merge "name: auto-merge
$good_description
disable-model-invocation: false" 'Then run gh pr merge --squash.')"
negative 'hidden push skill' invocation_policy "$(fixture hidden-push "name: hidden-push
$good_description
disable-model-invocation: true
user-invocable: false" 'Then run git push origin HEAD.')"
negative 'non-boolean invocation value' invocation_value "$(fixture bad-value "name: bad-value
$good_description
disable-model-invocation: yes")"
mkdir -p "$tmp/skills/no-frontmatter"
printf 'name: no-frontmatter\n' > "$tmp/skills/no-frontmatter/SKILL.md"
negative 'missing frontmatter' frontmatter "$tmp/skills/no-frontmatter/SKILL.md"
pass 'negative fixtures fail with their rules'

# (d) stale-name search; the old name is concatenated so this file is no hit.
old="atomic-commits-and-open-"'PR'
rc=0
git -C "$repo_root" grep --untracked -nF -- "$old" -- . ':!.claude' > "$tmp/stale.out" || rc=$?
[[ $rc == 0 || $rc == 1 ]] || fail "git grep exit $rc"
readme_lines=0
while IFS= read -r hit; do
  path="${hit%%:*}"
  case "$path" in
    plugins/issue-workflow/audit/neutrality-matrix.json|plugins/issue-workflow/audit/neutrality-matrix.md) ;;
    README.md|*/README.md)
      [[ $hit == *"$new_name"* ]] || fail "stale name in $hit"
      readme_lines=$((readme_lines + 1))
      ;;
    *) fail "stale name in $hit" ;;
  esac
done < "$tmp/stale.out"
(( readme_lines >= 1 )) || fail 'no README migration line with old and new name'
pass 'stale skill name only in historical neutrality matrix and README migration line'

pass 'skill frontmatter tests'
