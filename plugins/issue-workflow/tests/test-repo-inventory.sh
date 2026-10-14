#!/usr/bin/env bash
# Integration test of scripts/repo-inventory.sh and tests/timing/planner-timing.sh
# (issue #121): the HEAD-bound repository inventory of the planner and the
# planner wall-clock median tool. A temporary git repository under mktemp -d is
# the working directory; every CLAUDE_ISSUE_* of the session is unset first, so
# the real repository's inventory is never read or written. No network. Run
# from anywhere:
#   bash plugins/issue-workflow/tests/test-repo-inventory.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
inv_sh="$plugin_root/scripts/repo-inventory.sh"
wp_sh="$plugin_root/scripts/work-packages.sh"
timing_sh="$plugin_root/tests/timing/planner-timing.sh"
[[ -x "$inv_sh" ]] || { echo "$inv_sh must exist and be executable" >&2; exit 1; }
[[ -x "$timing_sh" ]] || { echo "$timing_sh must exist and be executable" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

fail() { echo "FAIL: $*" >&2; exit 1; }

while IFS= read -r var; do unset "$var"; done < <(compgen -v CLAUDE_ISSUE_ || true)

tmp="$(fixture_tmpdir claude-repo-inventory-test)"
trap 'rm -rf "$tmp" || true' EXIT
repo="$tmp/repo"
mkdir -p "$repo"
cd "$repo"
git init -q
git config core.autocrlf false
git config user.email test@example.invalid
git config user.name test

top="$(git rev-parse --show-toplevel | tr -d '\r')"
inventory="${top//\\//}/.claude/worktrees/workflow/inventory/inventory.md"
marker="SOURCE-MARKER-LINE-121"

# run <args...> : sets out and rc.
run() {
  rc=0
  out="$(bash "$inv_sh" "$@" 2>"$tmp/err")" || rc=$?
  out="$(printf '%s' "$out" | tr -d '\r')"
}
field() { printf '%s' "$out" | jq -r ".$1" | tr -d '\r'; }
head_sha() { git rev-parse HEAD | tr -d '\r'; }
file_line() { grep -m 1 "^$1: " "$inventory" | tr -d '\r' | sed "s/^$1: //"; }
expect_ensure() { # <state> <reason> <message>
  run ensure
  [[ $rc -eq 0 ]] || fail "$3: ensure exit $rc"
  [[ "$(field state)" == "$1" ]] || fail "$3: state $(field state), expected $1"
  [[ "$(field reason)" == "$2" ]] || fail "$3: reason $(field reason), expected $2"
  [[ "$(field head)" == "$(head_sha)" ]] || fail "$3: head mismatch"
  [[ "$(tail -n 1 "$inventory" | tr -d '\r')" == "INVENTORY_STATUS: COMPLETE" ]] || fail "$3: file must end with INVENTORY_STATUS: COMPLETE"
}
expect_check_invalid() { # <reason> <message>
  run check
  [[ $rc -eq 3 ]] || fail "$2: check exit $rc, expected 3"
  [[ "$out" == "{\"valid\":false,\"reason\":\"$1\"}" ]] || fail "$2: check printed $out"
}

# Usage errors and a repository without HEAD.
export CLAUDE_ISSUE_SOURCE_ROOTS="src tests" CLAUDE_ISSUE_SOURCE_EXT="sh md" CLAUDE_ISSUE_IGNORE_DIRS="build"
run; [[ $rc -eq 64 ]] || fail "no argument must exit 64"
run rebuild; [[ $rc -eq 64 ]] || fail "unknown mode must exit 64"
run ensure; [[ $rc -eq 5 ]] || fail "no HEAD must exit 5, got $rc"
[[ ! -e "$inventory" ]] || fail "no HEAD must write nothing"

# Fixture: sources, tests, an ignore dir, secrets, config and instruction files.
mkdir -p src tests build .github/workflows plugins/p/skills/s plugins/p/scripts
printf '#!/bin/sh\necho %s\n' "$marker" >src/a.sh
printf 'echo second-source-line-121\n' >src/b.sh
printf 'echo test-line-121\n' >tests/t.sh
printf 'echo build-output-121\n' >build/out.sh
printf 'API_KEY=dotenv-secret-121\n' >.env
printf '{"password":"json-secret-121"}\n' >src/secrets.json
printf '{}\n' >package.json
printf 'name: ci\n' >.github/workflows/ci.yml
printf 'claude\n' >CLAUDE.md
printf 'skill\n' >plugins/p/skills/s/SKILL.md
printf 'tool\n' >plugins/p/scripts/tool.sh
git add -A
git commit -qm initial
printf 'untracked log line 121\n' >run.log

# (a) unconfigured -> exit 64, nothing written.
( unset CLAUDE_ISSUE_SOURCE_ROOTS; rc=0; bash "$inv_sh" ensure >/dev/null 2>&1 || rc=$?; [[ $rc -eq 64 ]] ) \
  || fail "(a) a missing CLAUDE_ISSUE_SOURCE_ROOTS must exit 64"
[[ ! -e "$inventory" ]] || fail "(a) unconfigured must write nothing"

# check on a missing inventory is read-only.
expect_check_invalid missing "(b) check before the first build"
[[ ! -e "$inventory" ]] || fail "(b) check must not write"

# (b) first ensure builds.
expect_ensure built missing "(b) first ensure"
[[ "$(field inventory)" == "$inventory" ]] || fail "(b) inventory path $(field inventory)"
[[ "$(head -n 1 "$inventory" | tr -d '\r')" == "INVENTORY_SCHEMA: 1" ]] || fail "(b) line 1 must be INVENTORY_SCHEMA: 1"
[[ "$(file_line HEAD)" == "$(head_sha)" ]] || fail "(b) HEAD line must equal the repository HEAD"
[[ "$(file_line FINGERPRINT)" =~ ^[0-9a-f]{40}$ ]] || fail "(b) FINGERPRINT line missing"
[[ "$(file_line GENERATED)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] || fail "(b) GENERATED line missing"
[[ "$(file_line TRUNCATED)" == no ]] || fail "(b) TRUNCATED must be no"
for section in Verification "Source roots" "Test roots" "Instruction files" "Build and config files" "Plugin components" "Path index"; do
  grep -qx "## $section" "$inventory" || fail "(b) section $section missing"
done
grep -qx -- '- src/a.sh ([0-9]* B)' "$inventory" || fail "(b) path index must list src/a.sh with its size"
grep -qx -- '- tests ([0-9]* files)' "$inventory" || fail "(b) test root tests missing"
grep -qx -- '- CLAUDE.md' "$inventory" || fail "(b) instruction file CLAUDE.md missing"
grep -qx -- '- package.json' "$inventory" || fail "(b) build file package.json missing"
grep -qx -- '- .github/workflows/ci.yml' "$inventory" || fail "(b) workflow file missing"
grep -qx -- '- plugins/p/skills/s/SKILL.md' "$inventory" || fail "(b) plugin skill missing"
grep -qx -- '- plugins/p/scripts/tool.sh' "$inventory" || fail "(b) plugin script missing"
run check
[[ $rc -eq 0 && "$(field valid)" == true && "$(field head)" == "$(head_sha)" ]] || fail "(b) check after build must be valid: $out"

# (c) same-HEAD reuse: no write at all.
before_sum="$(cksum <"$inventory")"
before_time="$(stat -c %y "$inventory")"
expect_ensure reused fresh "(c) second ensure on the same HEAD"
[[ "$(cksum <"$inventory")" == "$before_sum" ]] || fail "(c) reuse must not change the file"
[[ "$(stat -c %y "$inventory")" == "$before_time" ]] || fail "(c) reuse must not touch the file"

# (d) new-HEAD invalidation.
old_head="$(head_sha)"
printf 'echo third-121\n' >src/c.sh
git add src/c.sh
git commit -qm second
expect_check_invalid stale_head "(d) new commit"
expect_ensure built stale_head "(d) ensure after a new commit"
[[ "$(file_line HEAD)" == "$(head_sha)" && "$(head_sha)" != "$old_head" ]] || fail "(d) HEAD line must be the new HEAD"

# (e) fingerprint drift: a changed setting, then a modified tracked file.
export CLAUDE_ISSUE_SOURCE_ROOTS="src"
expect_check_invalid stale_fingerprint "(e) changed CLAUDE_ISSUE_SOURCE_ROOTS"
expect_ensure built stale_fingerprint "(e) ensure after a changed setting"
printf 'echo modified-121\n' >>src/b.sh
expect_check_invalid stale_fingerprint "(e) modified tracked file"
expect_ensure built stale_fingerprint "(e) ensure after a modified tracked file"
git checkout -q -- src/b.sh
export CLAUDE_ISSUE_SOURCE_ROOTS="src tests"
expect_ensure built stale_fingerprint "(e) ensure after restoring"

# (f) corrupt inventory: truncated, garbage, wrong schema.
sed -i '$d' "$inventory"
expect_check_invalid malformed "(f) truncated inventory"
expect_ensure built malformed "(f) rebuild of a truncated inventory"
printf 'garbage\n\x01\x02 not an inventory\n' >"$inventory"
expect_check_invalid malformed "(f) garbage inventory"
expect_ensure built malformed "(f) rebuild of a garbage inventory"
sed -i '1s/.*/INVENTORY_SCHEMA: 2/' "$inventory"
expect_check_invalid schema "(f) wrong schema"
expect_ensure built schema "(f) rebuild of a wrong schema"
sed -i 's/^HEAD: .*/HEAD: not-a-sha/' "$inventory"
expect_check_invalid malformed "(f) broken HEAD line"
expect_ensure built malformed "(f) rebuild of a broken HEAD line"
expect_ensure reused fresh "(f) rebuilt inventory is reused"
[[ -z "$(find "$(dirname "$inventory")" -name 'inventory.*.md')" ]] || fail "(f) no temp file may remain"

# (g) content hygiene.
for needle in .env dotenv-secret-121 secrets.json json-secret-121 build/out.sh build-output-121 run.log "untracked log line" "$marker"; do
  ! grep -qF -- "$needle" "$inventory" || fail "(g) inventory must not contain $needle"
done
while IFS= read -r path; do
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    ! grep -qF -- "$line" "$inventory" || fail "(g) inventory must not contain a line of $path: $line"
  done < <(git show "HEAD:$path" | tr -d '\r')
done < <(git ls-files src tests build | tr -d '\r')

# (h) path index cap and an invalid cap.
CLAUDE_ISSUE_INVENTORY_MAX_PATHS=2 bash "$inv_sh" ensure >/dev/null || fail "(h) ensure with a cap of 2"
[[ "$(file_line TRUNCATED)" == yes ]] || fail "(h) a cap of 2 must set TRUNCATED: yes"
[[ "$(sed -n '/^## Path index$/,$p' "$inventory" | grep -c ' B)$')" -eq 2 ]] || fail "(h) the path index must hold exactly 2 entries"
for bad in 0 -3 abc 1.5; do
  rc=0
  CLAUDE_ISSUE_INVENTORY_MAX_PATHS="$bad" bash "$inv_sh" check >/dev/null 2>&1 || rc=$?
  [[ $rc -eq 64 ]] || fail "(h) CLAUDE_ISSUE_INVENTORY_MAX_PATHS=$bad must exit 64, got $rc"
done
expect_ensure built stale_fingerprint "(h) the default cap invalidates the capped inventory"

# (i) small-plan fast path stays single and leaves the inventory untouched.
plan_dir="$repo/.claude/worktrees/workflow/issue-9"
mkdir -p "$plan_dir/plan"
printf '# Plan\n\nSTEPS: 1\nFILES: 1\nPLAN_STATUS: READY\n' >"$plan_dir/plan.md"
printf '# CHANGED FILES\n\n| Path | Steps |\n|---|---|\n| `src/a.sh` | 1 |\n' >"$plan_dir/plan/files.md"
printf 'Step 1 changes `src/a.sh`.\n' >"$plan_dir/plan/steps.md"
cp "$inventory" "$tmp/inventory.before"
route="$(bash "$wp_sh" route 9 | tr -d '\r')" || fail "(i) route exited non-zero"
[[ "$route" == *'"route":"single"'* ]] || fail "(i) a small plan must route single: $route"
cmp -s "$inventory" "$tmp/inventory.before" || fail "(i) route must leave the inventory byte-identical"
run check
[[ $rc -eq 0 ]] || fail "(i) inventory must stay valid after routing: $out"

# (j) planner-timing.sh median tool.
mkdir -p "$tmp/before" "$tmp/after"
summary() { printf '{"timings":{"schema":1,"planning":{"state":"%s","durationMs":%s}}}\n' "$2" "$3" >"$1"; }
summary "$tmp/before/1.json" finished 400
summary "$tmp/before/2.json" finished 100
summary "$tmp/before/3.json" finished 300
summary "$tmp/before/4.json" finished 200
summary "$tmp/before/5.json" aborted 9999
summary "$tmp/after/1.json" finished 90
summary "$tmp/after/2.json" finished 50
summary "$tmp/after/3.json" finished 70
got="$(bash "$timing_sh" "$tmp/after/1.json" "$tmp/after/2.json" "$tmp/after/3.json" | tr -d '\r')"
[[ "$got" == '{"runs":3,"medianMs":70,"values":[50,70,90]}' ]] || fail "(j) odd median: $got"
got="$(bash "$timing_sh" "$tmp"/before/*.json | tr -d '\r')"
[[ "$got" == '{"runs":4,"medianMs":250,"values":[100,200,300,400]}' ]] || fail "(j) even median, unfinished skipped: $got"
rc=0
bash "$timing_sh" "$tmp/after/1.json" "$tmp/after/2.json" >/dev/null || rc=$?
[[ $rc -eq 3 ]] || fail "(j) two values must exit 3, got $rc"
got="$(bash "$timing_sh" --compare "$tmp/before" "$tmp/after" | tr -d '\r')"
[[ "$(jq -r '.deltaMs' <<<"$got" | tr -d '\r')" == -180 ]] || fail "(j) compare deltaMs: $got"
[[ "$(jq -r '.deltaPct' <<<"$got" | tr -d '\r')" == -72 ]] || fail "(j) compare deltaPct: $got"
[[ "$(jq -r '.before.medianMs, .after.medianMs' <<<"$got" | tr -d '\r' | paste -sd,)" == 250,70 ]] || fail "(j) compare medians: $got"
rc=0
bash "$timing_sh" --compare "$tmp/before" >/dev/null 2>&1 || rc=$?
[[ $rc -eq 64 ]] || fail "(j) --compare with one directory must exit 64, got $rc"

# Invalid summaries are skipped without changing the valid values or comparison.
expected_compare="$got"
printf 'not json {\n' >"$tmp/after/4.json"
summary "$tmp/after/5.json" finished '"60"'
summary "$tmp/after/6.json" finished -5
printf '{"timings":{"schema":1}}\n' >"$tmp/after/7.json"
: >"$tmp/after/8.json"
rc=0
got="$(bash "$timing_sh" "$tmp"/after/*.json | tr -d '\r')" || rc=$?
[[ $rc -eq 0 ]] || fail "(j) invalid summaries must be skipped, got exit $rc"
[[ "$got" == '{"runs":3,"medianMs":70,"values":[50,70,90]}' ]] || fail "(j) invalid summaries must not change the median: $got"
rc=0
got="$(bash "$timing_sh" --compare "$tmp/before" "$tmp/after" | tr -d '\r')" || rc=$?
[[ $rc -eq 0 ]] || fail "(j) compare must skip invalid summaries, got exit $rc"
[[ "$got" == "$expected_compare" ]] || fail "(j) invalid summaries must not change the comparison (deltaMs -180): $got"
mkdir -p "$tmp/few"
summary "$tmp/few/1.json" finished 50
summary "$tmp/few/2.json" finished 70
printf 'not json {\n' >"$tmp/few/3.json"
rc=0
got="$(bash "$timing_sh" --compare "$tmp/before" "$tmp/few" | tr -d '\r')" || rc=$?
[[ $rc -eq 3 ]] || fail "(j) compare with two valid summaries must exit 3, got $rc"
[[ "$got" == '{"error":"too_few_values","runs":2}' ]] || fail "(j) compare must count only valid summaries: $got"
rc=0
got="$(bash "$timing_sh" "$tmp"/after/*.json "$tmp/nonexistent.json" | tr -d '\r')" || rc=$?
[[ $rc -eq 0 ]] || fail "(j) a nonexistent summary must be skipped, got exit $rc"
[[ "$got" == '{"runs":3,"medianMs":70,"values":[50,70,90]}' ]] || fail "(j) a nonexistent summary must not change the median: $got"
rc=0
got="$(bash "$timing_sh" "$tmp/nonexistent.json" | tr -d '\r')" || rc=$?
[[ $rc -eq 3 ]] || fail "(j) a nonexistent summary alone must exit 3, got $rc"
[[ "$got" == '{"error":"too_few_values","runs":0}' ]] || fail "(j) a nonexistent summary must not count as a value: $got"

echo "test-repo-inventory: OK"
