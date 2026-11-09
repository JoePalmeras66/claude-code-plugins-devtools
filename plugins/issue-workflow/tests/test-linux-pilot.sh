#!/usr/bin/env bash
# Contract checks for the optional Linux pilot. All Git changes stay in a temp repo.
set -euo pipefail

plugin_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
source_root=$(cd "$plugin_root/../.." && pwd)
pilot_rel=plugins/issue-workflow/tests/timing/linux-pilot.sh
stub="$plugin_root/tests/fixtures/linux-pilot/bin/wsl.exe"
impact="$plugin_root/scripts/evidence-impact.sh"
command -v jq >/dev/null 2>&1 || { echo 'test-linux-pilot: jq is required' >&2; exit 1; }
command -v git >/dev/null 2>&1 || { echo 'test-linux-pilot: git is required' >&2; exit 1; }
[[ -f $stub ]] || { echo "test-linux-pilot: missing $stub" >&2; exit 1; }

tmp="$(fixture_tmpdir claude-linux-pilot-test)"
trap 'rm -rf -- "$tmp"' EXIT
repo="$tmp/repo"
mkdir -p "$repo/plugins/issue-workflow/scripts" "$repo/plugins/issue-workflow/tests/timing" \
  "$repo/plugins/issue-workflow/tests/fixtures/linux-pilot" "$repo/.claude" "$tmp/fake-root"
cp "$plugin_root/scripts/"{config.sh,dependency-manifests.txt,full-gate-policy.sh,parallel-gate.sh,progress-note.sh,runner-events.sh} "$repo/plugins/issue-workflow/scripts/"
cp "$plugin_root/tests/timing/linux-pilot.sh" "$repo/$pilot_rel"
cp "$plugin_root/tests/fixtures/linux-pilot/"{test-ok.sh,test-mutates.sh} "$repo/plugins/issue-workflow/tests/fixtures/linux-pilot/"
cp "$plugin_root/tests/fixtures/linux-pilot/test-ok.sh" "$repo/plugins/issue-workflow/tests/fixtures/linux-pilot/test-platform-only.sh"
cp "$plugin_root/tests/timing/linux-pilot-platform-only.txt" "$repo/plugins/issue-workflow/tests/timing/"
printf '%s\n' 'test-platform-only.sh: platform-branch fixture row' >>"$repo/plugins/issue-workflow/tests/timing/linux-pilot-platform-only.txt"
printf '%s\n' 'fixture' >"$repo/README.md"
printf '%s\n' '{"env":{"CLAUDE_ISSUE_TEST_INVENTORY":"inventory.json"}}' >"$repo/.claude/settings.json"
printf '%s\n' '{"tests":[]}' >"$repo/inventory.json"
tests="$repo/pilot-tests.txt"
printf '%s\n' 'plugins/issue-workflow/tests/fixtures/linux-pilot/test-ok.sh' >"$tests"
printf '%s\n' 'plugins/issue-workflow/tests/fixtures/linux-pilot/test-platform-only.sh' >>"$tests"
git -C "$repo" init -q
git -C "$repo" add -A
export CLAUDE_ISSUE_LINUX_PILOT_WSL="$stub" IW_PILOT_FAKE_ROOT="$tmp/fake-root"
export PATH="${stub%/*}:$PATH"
unset IW_PILOT_FAKE_NO_JQ IW_PILOT_FAKE_DISTRO || true
pilot="$repo/$pilot_rel"
failures=0
checks=0
fail() { printf 'FAIL: %s\n' "$*" >&2; failures=$((failures+1)); }
pass() { checks=$((checks+1)); }
run() { rc=0; output=$(cd "$repo" && bash "$pilot" "$@" 2>&1) || rc=$?; output=${output//$'\r'/}; }
expect_code() {
  local name=$1 want=$2
  if [[ $rc -eq $want ]]; then pass; else fail "$name: exit $rc, expected $want: $output"; fi
}
expect_unsupported() {
  local name=$1 reason=$2
  if [[ $rc -eq 5 && $output == *"PILOT: UNSUPPORTED $reason"* ]]; then pass
  else fail "$name: exit $rc, expected UNSUPPORTED $reason: $output"; fi
}
no_reusable_pass() {
  local path=$1
  [[ ! -f $path ]] || ! jq -e 'select(.result == "PASS" and .reusable == true)' "$path" >/dev/null 2>&1
}
expect_drift() {
  local name=$1 records=${2:-}
  if [[ $rc -eq 3 && $output == *'PILOT: DRIFT'* ]] && { [[ -z $records ]] || no_reusable_pass "$records"; }; then pass
  else fail "$name: exit $rc, expected PILOT: DRIFT and no reusable PASS: $output"; fi
}
fingerprint() {
  local target=$1 jobs=${2:-2} list=${3:-$tests}
  run fingerprint -C "$repo" --tests "$list" --jobs "$jobs"
  if [[ $rc -eq 0 && $output == *'FINGERPRINT: '* ]]; then printf '%s\n' "$output" >"$target"; return 0; fi
  fail "fingerprint: exit $rc: $output"; return 1
}
hash_of() { sed -n 's/^FINGERPRINT: //p' "$1"; }
changed() {
  local name=$1 old=$2 new=$3
  if [[ $(hash_of "$old") != "$(hash_of "$new")" ]]; then pass
  else fail "$name: fingerprint did not change"; fi
}
run_variant() {
  local variant=$1 fp=$2 out=$3 list=${4:-$tests} jobs=${5:-2}
  local -a args=(run --variant "$variant" --fingerprint "$fp" --runs 3 --jobs "$jobs" --out "$out" --tests "$list")
  [[ $variant != linux ]] || args+=(--dest /pilot-copy)
  run "${args[@]}"
}
valid_records() {
  local dir=$1
  jq -e '.kind == "iw.linux-pilot" and .evidenceAuthority == "none" and .reusable == false' "$dir/meta.json" >/dev/null 2>&1 &&
    jq -se 'length == 3 and all(.[]; .kind == "iw.linux-pilot" and .evidenceAuthority == "none" and .reusable == false and .result == "PASS")' "$dir/runs.jsonl" >/dev/null 2>&1
}

unset CLAUDE_ISSUE_LINUX_PILOT || true
run run --variant windows --fingerprint "$tmp/no-fingerprint" --runs 3 --jobs 2 --out "$tmp/disabled-unset" --tests "$tests"
[[ $rc -eq 6 && $output == *'PILOT: DISABLED'* && ! -e $tmp/disabled-unset ]] && pass || fail "unset flag: exit $rc, output '$output'"
export CLAUDE_ISSUE_LINUX_PILOT=off
run run --variant windows --fingerprint "$tmp/no-fingerprint" --runs 3 --jobs 2 --out "$tmp/disabled-off" --tests "$tests"
[[ $rc -eq 6 && $output == *'PILOT: DISABLED'* && ! -e $tmp/disabled-off ]] && pass || fail "off flag: exit $rc, output '$output'"
export CLAUDE_ISSUE_LINUX_PILOT=on

fingerprint "$tmp/fp0" || exit 1
fingerprint "$tmp/fp-stable" || exit 1
[[ $(hash_of "$tmp/fp0") == "$(hash_of "$tmp/fp-stable")" ]] && pass || fail 'identical inputs changed fingerprint'
printf '%s\n' new >"$repo/untracked.txt"
fingerprint "$tmp/fp-untracked" || exit 1
changed 'new untracked file' "$tmp/fp0" "$tmp/fp-untracked"
printf '%s\n' staged >>"$repo/README.md"
git -C "$repo" add README.md
fingerprint "$tmp/fp-staged" || exit 1
changed 'staged change' "$tmp/fp-untracked" "$tmp/fp-staged"
printf '%s\n' unstaged >>"$repo/README.md"
fingerprint "$tmp/fp-unstaged" || exit 1
changed 'unstaged change' "$tmp/fp-staged" "$tmp/fp-unstaged"
printf '%s\n' '{"tests":["changed"]}' >"$repo/inventory.json"
fingerprint "$tmp/fp-inventory" || exit 1
changed 'inventory change' "$tmp/fp-unstaged" "$tmp/fp-inventory"
printf '%s\n' '{"env":{"CLAUDE_ISSUE_TEST_INVENTORY":"inventory.json","CLAUDE_ISSUE_VERIFY_CMD":"true"}}' >"$repo/.claude/settings.json"
fingerprint "$tmp/fp-settings" || exit 1
changed 'settings change' "$tmp/fp-inventory" "$tmp/fp-settings"
printf '%s\n' 'plugins/issue-workflow/tests/fixtures/linux-pilot/test-mutates.sh' >>"$tests"
fingerprint "$tmp/fp-tests" || exit 1
changed 'test list change' "$tmp/fp-settings" "$tmp/fp-tests"
fingerprint "$tmp/fp-jobs" 3 || exit 1
changed 'jobs change' "$tmp/fp-tests" "$tmp/fp-jobs"
printf '%s\n' 'plugins/issue-workflow/tests/fixtures/linux-pilot/test-ok.sh' >"$tests"
printf '%s\n' 'plugins/issue-workflow/tests/fixtures/linux-pilot/test-platform-only.sh' >>"$tests"

fingerprint "$tmp/fp-before-untracked" || exit 1
printf '%s\n' drift >"$repo/drift-untracked.txt"
run_variant windows "$tmp/fp-before-untracked" "$tmp/drift-untracked"
expect_drift 'untracked after fingerprint' "$tmp/drift-untracked/runs.jsonl"
rm "$repo/drift-untracked.txt"
fingerprint "$tmp/fp-before-staged" || exit 1
printf '%s\n' staged-again >>"$repo/README.md"
git -C "$repo" add README.md
run_variant windows "$tmp/fp-before-staged" "$tmp/drift-staged"
expect_drift 'staged after fingerprint' "$tmp/drift-staged/runs.jsonl"

fingerprint "$tmp/fp-current" || exit 1
run stage --fingerprint "$tmp/fp-current" --dest /pilot-copy
expect_code 'stage copy' 0
dest="$tmp/fake-root/pilot-copy"
[[ -f $dest/README.md ]] && pass || fail 'staged copy missing README.md'
printf '%s\n' changed-in-copy >>"$dest/README.md"
run_variant linux "$tmp/fp-current" "$tmp/drift-copy"
if [[ $output == *'PILOT: DRIFT before'* ]]; then expect_drift 'modified destination before run' "$tmp/drift-copy/runs.jsonl"
else fail "modified destination: exit $rc, expected DRIFT before: $output"; fi
run stage --fingerprint "$tmp/fp-current" --dest /pilot-copy
expect_code 'restage copy' 0

mutating="$tmp/mutating-tests.txt"
printf '%s\n' 'plugins/issue-workflow/tests/fixtures/linux-pilot/test-mutates.sh' >"$mutating"
fingerprint "$tmp/fp-mutating" 2 "$mutating" || exit 1
run_variant windows "$tmp/fp-mutating" "$tmp/mutating-run" "$mutating"
expect_drift 'mutating fixture' "$tmp/mutating-run/runs.jsonl"
if [[ -f $tmp/mutating-run/runs.jsonl ]] && jq -se 'length == 1 and .[0].result == "DRIFT" and .[0].reusable == false and .[0].evidenceAuthority == "none"' "$tmp/mutating-run/runs.jsonl" >/dev/null; then pass
else fail 'mutating fixture did not record one nonreusable DRIFT'; fi

fingerprint "$tmp/fp-after-mutation" || exit 1
run_variant windows "$tmp/fp-after-mutation" "$tmp/windows"
expect_code 'three Windows fixture runs' 0
valid_records "$tmp/windows" && pass || fail 'Windows run records invalid'
run stage --fingerprint "$tmp/fp-after-mutation" --dest /pilot-copy
expect_code 'stage for Linux runs' 0
run_variant linux "$tmp/fp-after-mutation" "$tmp/linux"
expect_code 'three Linux fixture runs' 0
valid_records "$tmp/linux" && pass || fail 'Linux run records invalid'

run report --in "$tmp/windows" --in "$tmp/linux" --json "$tmp/report.json" --md "$tmp/report.md"
expect_code 'report' 0
if [[ -f $tmp/report.json && -f $tmp/report.md ]] && jq -e '
  .kind == "iw.linux-pilot" and .evidenceAuthority == "none" and .reusable == false and
  (.variants | length == 2 and all(.[]; .runs == 3 and (.medianMs | type) == "number" and (.p95Ms | type) == "number")) and
  (.matrix | length == 2) and .parity == "PARITY" and (.platformOnly | (length == 1 and (.[0].file | endswith("test-platform-only.sh")))) and
  (.hypothesis == "confirmed" or .hypothesis == "negative")' "$tmp/report.json" >/dev/null &&
  grep -q '^## Result and assertion matrix$' "$tmp/report.md" &&
  grep -q '^## platform-only$' "$tmp/report.md" &&
  grep -q '^| plugins/issue-workflow/tests/fixtures/linux-pilot/test-platform-only.sh |' "$tmp/report.md" &&
  grep -q '^HYPOTHESIS:' "$tmp/report.md"; then pass
else fail 'report lacks statistics, matrix, platform-only table, or hypothesis'; fi

fingerprint "$tmp/fp-other" 3 || exit 1
mkdir -p "$tmp/mixed"
jq --arg fp "$(hash_of "$tmp/fp-other")" '.fingerprint=$fp' "$tmp/linux/meta.json" >"$tmp/mixed/meta.json"
cp "$tmp/linux/runs.jsonl" "$tmp/mixed/runs.jsonl"
run report --in "$tmp/windows" --in "$tmp/mixed" --json "$tmp/mixed.json" --md "$tmp/mixed.md"
expect_drift 'mixed report fingerprints' "$tmp/mixed/runs.jsonl"
[[ ! -e $tmp/mixed.json && ! -e $tmp/mixed.md ]] && pass || fail 'mixed report wrote outputs'

CLAUDE_ISSUE_LINUX_PILOT_WSL="$tmp/no-wsl-launcher.exe" run stage --fingerprint "$tmp/fp-after-mutation" --dest /pilot-copy
expect_unsupported 'missing launcher' missing_launcher
run stage --fingerprint "$tmp/fp-after-mutation" --dest /pilot-copy --distro Unknown
expect_unsupported 'unknown distro' unknown_distro
IW_PILOT_FAKE_NO_JQ=1 run stage --fingerprint "$tmp/fp-after-mutation" --dest /pilot-copy
expect_unsupported 'missing jq in WSL' missing_jq
run stage --fingerprint "$tmp/fp-after-mutation" --dest /mnt/pilot-copy
expect_unsupported '/mnt destination' dest_not_native
run run --variant windows --fingerprint "$tmp/fp-after-mutation" --runs 2 --jobs 2 --out "$tmp/too-few" --tests "$tests"
expect_unsupported 'fewer than three runs' runs_lt_3
[[ ! -e $tmp/too-few ]] && pass || fail 'runs < 3 created output directory'

bash "$impact" -C "$source_root" snapshot --out "$tmp/evidence-snapshot.md"
for evidence in "$tmp/windows/meta.json" "$tmp/windows/runs.jsonl" "$tmp/linux/meta.json" "$tmp/linux/runs.jsonl"; do
  rc=0
  (cd "$repo" && bash "$impact" resolve --evidence "$evidence" --snapshot "$tmp/evidence-snapshot.md" >/dev/null 2>&1) || rc=$?
  [[ $rc -eq 3 ]] && pass || fail "evidence-impact accepted ${evidence##*/}: exit $rc"
done
if ! grep -Eh '^(HEAD:|TREE:|FULL_GATE_POLICY)' "$tmp/windows/"{meta.json,runs.jsonl} "$tmp/linux/"{meta.json,runs.jsonl} "$tmp/report.json" "$tmp/report.md" >/dev/null; then pass
else fail 'pilot output contains a gate authority line'; fi
if ! grep -Ri -q 'linux-pilot' "$source_root/plugins/issue-workflow/scripts" "$source_root/.claude/settings.json"; then pass
else fail 'real scripts or settings reference linux-pilot'; fi

if ((failures)); then printf 'test-linux-pilot: %d failed, %d passed\n' "$failures" "$checks" >&2; exit 1; fi
printf 'test-linux-pilot: %d checks passed\n' "$checks"
