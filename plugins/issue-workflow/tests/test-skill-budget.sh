#!/usr/bin/env bash
set -euo pipefail
set +e

plugin_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
budget="$plugin_root/scripts/skill-budget.sh"
real_fixture="$plugin_root/tests/fixtures/skill-loading/scenarios.json"
work="$(fixture_tmpdir skill-budget)" || exit 1
trap 'rm -rf -- "$work"' EXIT
failures=0
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures+1)); }
ok() { printf 'ok - %s\n' "$1"; }
expect() { if "$@"; then ok "$label"; else fail "$label"; fi; }
fill() { head -c "$2" /dev/zero | tr '\000' x > "$1"; }
fixture="$work/scenarios.json"
skills="$work/skills"
base="$work/base"
mkdir -p "$skills/develop-issue/references" "$base/develop-issue/references" "$skills/other" "$base/other"
fill "$skills/develop-issue/SKILL.md" 89439
fill "$base/develop-issue/SKILL.md" 89441
fill "$skills/develop-issue/references/implement-parallel.md" 7424
fill "$base/develop-issue/references/implement-parallel.md" 7017
fill "$skills/other/SKILL.md" 1
fill "$base/other/SKILL.md" 1
cat > "$fixture" <<'JSON'
{
  "beforeBytes": {"develop-issue":96458,"other":100},
  "scenarios": [
    {"name":"auto-packages-fix","skill":"develop-issue","mode":"AUTO","loads":["implement-parallel"],"fullLoading":false},
    {"name":"develop-auto-full","skill":"develop-issue","mode":"AUTO","loads":["implement-parallel"],"fullLoading":true},
    {"name":"other-1","skill":"other","mode":"AUTO","loads":[],"fullLoading":false},
    {"name":"other-2","skill":"other","mode":"AUTO","loads":[],"fullLoading":false},
    {"name":"other-3","skill":"other","mode":"AUTO","loads":[],"fullLoading":false},
    {"name":"other-4","skill":"other","mode":"AUTO","loads":[],"fullLoading":false},
    {"name":"other-5","skill":"other","mode":"AUTO","loads":[],"fullLoading":false},
    {"name":"other-6","skill":"other","mode":"AUTO","loads":[],"fullLoading":false}
  ]
}
JSON
real_hash_before=$(sha256sum "$real_fixture" | cut -d' ' -f1)
run_check() { bash "$budget" check --skills "$skills" --fixture "$fixture" --base-skills "$base" --skill develop-issue > "$work/output" 2>&1; }
advice='skill-loading-advice: shorten text without losing semantics or safety, load references conditionally; never raise beforeBytes or disable the test'

run_check; rc=$?
label='405-byte overrun fails with growth cause and fixed advice'
expect test "$rc" -eq 1 && expect grep -Fq 'delta=405' "$work/output" && expect grep -Fq 'implement-parallel.md change=+407' "$work/output" && expect grep -Fxq "$advice" "$work/output"

fill "$skills/develop-issue/references/implement-parallel.md" 7019
run_check; rc=$?
label='equal to beforeBytes fails'
expect test "$rc" -eq 1 && expect grep -Fq 'after=96458' "$work/output"
fill "$skills/develop-issue/references/implement-parallel.md" 7018
run_check; rc=$?
label='one byte below beforeBytes passes with zero margin'
expect test "$rc" -eq 0 && expect grep -Fq 'after=96457 delta=-1 margin=0' "$work/output"

fill "$skills/develop-issue/references/implement-parallel.md" 7424
fill "$skills/develop-issue/references/second.md" 100
fill "$base/develop-issue/references/second.md" 50
jq '(.scenarios[] | select(.skill=="develop-issue") | .loads) += ["second"]' "$fixture" > "$work/next.json" && mv "$work/next.json" "$fixture"
run_check; rc=$?
causes=$(grep '^skill-loading-cause: auto-packages-fix' "$work/output")
label='both growing references appear in descending change order'
expect test "$rc" -eq 1 && expect test "$causes" = $'skill-loading-cause: auto-packages-fix references/implement-parallel.md change=+407\nskill-loading-cause: auto-packages-fix references/second.md change=+50'

jq '(.scenarios[] | select(.name=="develop-auto-full") | .loads) = ["implement-parallel"]' "$fixture" > "$work/next.json" && mv "$work/next.json" "$fixture"
run_check; rc=$?
label='full loading requires every reference'
expect test "$rc" -eq 1 && expect grep -Fq 'full loading misses reference second' "$work/output"

rm "$skills/develop-issue/references/second.md" "$base/develop-issue/references/second.md"
jq '(.scenarios[] | select(.name=="auto-packages-fix") | .loads) = ["implement-parallel"]' "$fixture" > "$work/next.json" && mv "$work/next.json" "$fixture"
fill "$skills/develop-issue/references/implement-parallel.md" 7018
run_check; lf_rc=$?
grep '^skill-loading:' "$work/output" > "$work/lf-lines"
mkdir -p "$work/crlf-skills/develop-issue/references" "$work/crlf-base/develop-issue/references" "$work/crlf-skills/other" "$work/crlf-base/other"
for file in SKILL.md references/implement-parallel.md; do
  mkdir -p "$work/crlf-skills/develop-issue/$(dirname "$file")" "$work/crlf-base/develop-issue/$(dirname "$file")"
  awk '{printf "%s\r\n",$0}' "$skills/develop-issue/$file" > "$work/crlf-skills/develop-issue/$file"
  awk '{printf "%s\r\n",$0}' "$base/develop-issue/$file" > "$work/crlf-base/develop-issue/$file"
done
# Compare equivalent LF and CRLF files, each with one line ending per file.
for file in SKILL.md references/implement-parallel.md; do
  printf '\n' >> "$skills/develop-issue/$file"
  printf '\n' >> "$base/develop-issue/$file"
done
cp "$skills/other/SKILL.md" "$work/crlf-skills/other/SKILL.md"
cp "$base/other/SKILL.md" "$work/crlf-base/other/SKILL.md"
bash "$budget" check --skills "$skills" --fixture "$fixture" --base-skills "$base" --skill develop-issue > "$work/lf-output" 2>&1; lf_rc=$?
bash "$budget" check --skills "$work/crlf-skills" --fixture "$fixture" --base-skills "$work/crlf-base" --skill develop-issue > "$work/crlf-output" 2>&1; crlf_rc=$?
grep '^skill-loading:' "$work/lf-output" > "$work/lf-lines"
grep '^skill-loading:' "$work/crlf-output" > "$work/crlf-lines"
label='LF and CRLF give identical budget lines and verdict'
expect test "$lf_rc" -eq "$crlf_rc" && expect cmp -s "$work/lf-lines" "$work/crlf-lines"

repo="$work/repo"
mkdir -p "$repo"
git -C "$repo" init -q
empty_tree=$(git -C "$repo" write-tree)
empty_commit=$(printf 'fixture\n' | git -C "$repo" -c user.name=Test -c user.email=test@example.invalid commit-tree "$empty_tree")
git -C "$repo" update-ref HEAD "$empty_commit"
printf 'M plugins/issue-workflow/scripts/skill-budget.sh\n' > "$work/changes"
(cd "$repo" && bash "$budget" precheck --out "$work/evidence" --base-rev HEAD --changes "$work/changes" --skills "$skills" --fixture "$fixture" --base-skills "$base") > "$work/precheck-output" 2>&1; rc=$?
label='precheck skips when no skill changed'
expect test "$rc" -eq 0 && expect grep -Fxq 'RESULT: SKIPPED' "$work/evidence" && expect grep -Fxq 'reason: no_skill_change' "$work/evidence"
fill "$skills/develop-issue/references/implement-parallel.md" 7424
printf 'M plugins/issue-workflow/skills/develop-issue/references/implement-parallel.md\n' > "$work/changes"
(cd "$repo" && bash "$budget" precheck --out "$work/evidence" --base-rev HEAD --changes "$work/changes" --skills "$skills" --fixture "$fixture" --base-skills "$base") > "$work/precheck-output" 2>&1; rc=$?
label='precheck records FAIL and HEAD, TREE, and elapsed time'
expect test "$rc" -eq 1 && expect grep -Fxq 'RESULT: FAIL' "$work/evidence" && expect grep -Eq '^HEAD: [0-9a-f]{40}$' "$work/evidence" && expect grep -Eq '^TREE: [0-9a-f]{40}$' "$work/evidence" && expect grep -Eq '^ELAPSED_MS: [0-9]+$' "$work/evidence"

real_hash_after=$(sha256sum "$real_fixture" | cut -d' ' -f1)
label='real fixture remains unchanged and baseline is 96458'
expect test "$real_hash_before" = "$real_hash_after" && expect test "$(jq -r '.beforeBytes["develop-issue"]' "$real_fixture" | tr -d '\r')" = 96458
bash "$budget" check > "$work/real-output" 2>&1; rc=$?
label='real default budget check passes'
expect test "$rc" -eq 0

if (( failures )); then printf 'test-skill-budget: %d failure(s)\n' "$failures" >&2; exit 1; fi
printf 'test-skill-budget: all tests passed\n'
