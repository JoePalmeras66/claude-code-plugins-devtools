#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

plugin_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
. "$plugin_root/scripts/config.sh"

tmp="$(fixture_tmpdir selective-shadow)"
trap 'rm -rf -- "$tmp"' EXIT
repo="$tmp/repo"
mkdir -p "$repo"
git -C "$repo" init -q
git -C "$repo" config core.autocrlf false
git -C "$repo" config core.excludesfile /dev/null
printf 'commit refs/heads/master\nauthor Test <test@example.com> 1 +0000\ncommitter Test <test@example.com> 1 +0000\ndata 8\ninitial\nM 100644 inline README.md\ndata 5\ntest\n\n' | git -C "$repo" fast-import --quiet
git -C "$repo" read-tree HEAD
cd "$repo"

shadow="$plugin_root/scripts/selective-shadow.sh"
builder="$plugin_root/scripts/selective-tasks.sh"
ci="$plugin_root/../../.github/workflows/ci.yml"
die() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
line() { grep -Fqx -- "$2" "$1" || die "$3: missing $2"; }
invoke() {
  local expected="$1" rc=0; shift
  output="$("$@" 2>&1)" || rc=$?
  [[ $rc == "$expected" ]] || die "exit $rc, expected $expected: $* ($output)"
}
fp=1111111111111111111111111111111111111111
selection="$tmp/selection.md"
make_selection() {
  local id decision task evidence
  {
    printf 'SELECTION: selective\nFINGERPRINT: %s\n\n' "$fp"
    printf '| Test | Decision | Reason | Fingerprint | Task | Evidence |\n|---|---|---|---|---|---|\n'
    for id in a b c d e f; do
      case "$id" in a|b|e) decision=selected; task="SEL-$id"; evidence=executed;; *) decision=not_selected; task=-; evidence=not_selected;; esac
      printf '| %s | %s | reason | %s | %s | %s |\n' "$id" "$decision" "$(printf '%s %s' "$fp" "$id" | git hash-object --stdin)" "$task" "$evidence"
    done
  } > "$selection"
}
make_selection

unset CLAUDE_ISSUE_SELECTIVE_MODE || true
[[ $(selective_mode) == shadow ]] || die 'unset mode'
for value in '' off shadow active garbage; do
  export CLAUDE_ISSUE_SELECTIVE_MODE="$value"
  expected="$value"; case "$value" in ''|garbage) expected=shadow;; esac
  [[ $(selective_mode) == "$expected" ]] || die "mode $value"
done
unset CLAUDE_ISSUE_SELECTIVE_MODE
unset_fp="$(config_fingerprint)"
CLAUDE_ISSUE_SELECTIVE_MODE=active active_fp="$(config_fingerprint)"
[[ $unset_fp != "$active_fp" ]] || die 'mode missing from fingerprint'

actual="$tmp/actual.md"
cat > "$actual" <<'EOF'
| Test | Result |
|---|---|
| a | FAIL |
| b | PASS |
| c | PASS |
| d | FAIL |
| e | FLAKY |
EOF
out="$tmp/shadow.md"
invoke 1 bash "$shadow" compare --decisions "$selection" --actual "$actual" --full-gate FAIL --out "$out"
head="$(git rev-parse HEAD)"
cat > "$tmp/expected.md" <<EOF
SHADOW: 1
HEAD: $head
FINGERPRINT: $fp
SELECTION: selective
FULL_GATE: FAIL

| Test | Predicted | Actual | Outcome |
|---|---|---|---|
| a | selected | FAIL | caught |
| b | selected | PASS | extra |
| c | not_selected | PASS | saved |
| d | not_selected | FAIL | false_negative |
| e | selected | FLAKY | escalate |
| f | not_selected | MISSING | escalate |
TESTS: 6
SELECTED: 3
FALSE_NEGATIVES: 1
ESCALATIONS: 2
SHADOW_VERDICT: FAIL
EOF
cmp -s "$out" "$tmp/expected.md" || die 'comparison grammar or verdict precedence'
invoke 1 bash "$shadow" aggregate "$out"
grep -Fqx 'SHADOW_AGGREGATE: FAIL' <<< "$output" || die 'aggregate fail'
cp "$out" "$tmp/fail.md"

invoke 0 bash "$shadow" compare --decisions "$selection" --full-gate PASS --out "$out"
line "$out" '| d | not_selected | PASS | saved |' 'implicit pass'
line "$out" 'SHADOW_VERDICT: PASS' 'implicit pass'
cp "$out" "$tmp/pass.md"
invoke 7 bash "$shadow" compare --decisions "$selection" --full-gate FAIL --out "$out"
line "$out" '| d | not_selected | MISSING | escalate |' 'implicit fail'
line "$out" 'SHADOW_VERDICT: ESCALATE' 'implicit fail'
cp "$out" "$tmp/escalate.md"
invoke 7 bash "$shadow" compare --decisions "$selection" --full-gate BLOCKED --out "$out"
line "$out" 'FULL_GATE: BLOCKED' 'blocked gate'
invoke 1 bash "$shadow" aggregate "$tmp/fail.md" "$tmp/pass.md" "$tmp/escalate.md" "$out"
for value in 'SHADOW_RUNS: 4' 'TESTS: 24' 'SELECTED: 12' 'NOT_SELECTED: 12' 'FALSE_NEGATIVES: 1' 'ESCALATIONS: 14' 'FULL_GATE_RUNS: 3' 'SHADOW_AGGREGATE: FAIL'; do
  grep -Fqx "$value" <<< "$output" || die "aggregate totals: $value"
done
invoke 7 bash "$shadow" aggregate "$tmp/escalate.md" "$tmp/pass.md"
grep -Fqx 'SHADOW_AGGREGATE: ESCALATE' <<< "$output" || die 'aggregate escalation'
invoke 0 bash "$shadow" aggregate "$tmp/pass.md"
invoke 64 bash "$shadow" aggregate
invoke 64 bash "$shadow" compare --decisions "$selection" --full-gate PASS
invoke 64 bash "$shadow" compare --decisions "$selection" --full-gate UNKNOWN --out "$out"

sed 's/| a | selected | reason | [0-9a-f]* |/| a | selected | reason | 0000000000000000000000000000000000000000 |/' "$selection" > "$tmp/bad.md"
invoke 3 bash "$shadow" compare --decisions "$tmp/bad.md" --full-gate PASS --out "$out"
sed 's/| Test | Decision | Reason | Fingerprint | Task | Evidence |/| Bad | Decision | Reason | Fingerprint | Task | Evidence |/' "$selection" > "$tmp/bad.md"
invoke 3 bash "$shadow" compare --decisions "$tmp/bad.md" --full-gate PASS --out "$out"
sed 's/FALSE_NEGATIVES: 1/FALSE_NEGATIVES: 2/' "$tmp/fail.md" > "$tmp/bad-shadow.md"
invoke 3 bash "$shadow" aggregate "$tmp/bad-shadow.md"

# Building selected tasks must leave the mandatory table byte-for-byte intact.
cat > "$tmp/inventory.json" <<'EOF'
{"format":"issue-workflow.test-inventory","schemaVersion":1,"domains":[{"id":"core","paths":["src"],"configPaths":[],"testPaths":[],"interfaces":[],"consumes":[]}],"tests":[{"id":"a","domain":"core","class":"unit","cost":"low","adapter":"shell-internal","command":{"explicit":"true"}}],"sharedPaths":[],"overrides":[]}
EOF
cat > "$tmp/mandatory.md" <<'EOF'
| Id | Criterion | Kind | Command | Depends | Mutates |
|---|---|---|---|---|---|
| AC-1 | AC-1 | command | true | - | no |
| ALWAYS-integrity | integrity | command | true | - | no |
EOF
cp "$tmp/mandatory.md" "$tmp/before.md"
raw="$tmp/raw-selection.md"
hash="$(printf '%s %s' "$fp" a | git hash-object --stdin)"
cat > "$raw" <<EOF
SELECTION=selective
BASE: $head
HEAD: $head
WORKTREE: excluded
FINGERPRINT: $fp
DECISION a selected reason $hash
SELECTED: 1
NOT_SELECTED: 0
EOF
invoke 0 bash "$builder" build --selection "$raw" --inventory "$tmp/inventory.json" --mandatory "$tmp/mandatory.md" --out "$tmp/shadow-tasks.md" --decisions "$tmp/built-decisions.md"
cmp -s "$tmp/mandatory.md" "$tmp/before.md" || die 'mandatory table changed'
! grep -Eq '^\| SEL-' "$tmp/mandatory.md" || die 'mandatory table gained selection row'

[[ $(grep -Ec 'test-selective-shadow.sh|test-selective-eval.sh' "$ci") == 2 ]] || die 'CI selective steps'
! grep -E '^[[:space:]]*run:' "$ci" | grep -E '(<|cat |source |\. |grep |jq |\$\{|\$\(|\$)[^#]*(selection\.md|shadow\.md|CLAUDE_ISSUE_SELECTIVE_MODE)' >/dev/null || die 'CI reads selection state'
test_count=0
for test_file in "$plugin_root"/tests/test-*.sh; do
  [[ -e $test_file ]] || continue
  ((test_count += 1))
  name="${test_file##*/}"
  name="${name##*\\}"
  if [[ $name == test-herdr*.sh && $name != test-herdr-smoke.sh ]]; then continue; fi
  grep -Fq "bash plugins/issue-workflow/tests/$name" "$ci" || die "CI does not run $name"
done
((test_count > 0)) || die 'CI coverage: no test files found'

printf 'all tests passed\n'
