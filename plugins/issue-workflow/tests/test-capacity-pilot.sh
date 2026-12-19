#!/usr/bin/env bash
# Offline checks for the capacity pilot harness (tests/timing/capacity-pilot.sh)
# and its committed evidence (timing/capacity-pilot.json and .md). The dry run uses
# stub builds over throwaway git repos in a temp dir; nothing touches a user repo.
set -euo pipefail

plugin_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
clean_claude_issue_env
pilot="$plugin_root/tests/timing/capacity-pilot.sh"
evidence="$plugin_root/timing/capacity-pilot.json"
evidence_md="$plugin_root/timing/capacity-pilot.md"
command -v jq >/dev/null 2>&1 || { echo 'test-capacity-pilot: jq is required' >&2; exit 1; }
command -v git >/dev/null 2>&1 || { echo 'test-capacity-pilot: git is required' >&2; exit 1; }

tmp="$(fixture_tmpdir claude-capacity-pilot-test)"
trap 'rm -rf -- "$tmp"' EXIT
failures=0 checks=0
fail() { printf 'FAIL: %s\n' "$*" >&2; failures=$((failures+1)); }
pass() { checks=$((checks+1)); }
check() { local msg=$1; shift; if "$@"; then pass; else fail "$msg"; fi; }
jtrue() { [[ $(jq -r "$1" "$2" | tr -d '\r') == true ]]; }

# Six throwaway repos: five rust, one nextjs app in a subdirectory.
mkrepo() {
  mkdir -p "$tmp/src/$1/$2"
  printf '%s\n' "$1" >"$tmp/src/$1/$2/README"
  git -C "$tmp/src/$1" init -q
  git -C "$tmp/src/$1" add -A
  git -C "$tmp/src/$1" -c user.name=t -c user.email=t@example.invalid commit -qm init
}
for r in r1 r2 r3 r4 r5; do mkrepo "$r" .; done
mkrepo web frontend
jq -n --arg s "$tmp/src" '{schema:1, repos:([range(1;6) | {name:"r\(.)", kind:"rust", source:"\($s)/r\(.)", dir:".", build:"cargo build"}]
  + [{name:"web", kind:"nextjs", source:"\($s)/web", dir:"frontend", build:"npm ci && npx next build"}])}' >"$tmp/repos.json"
printf '%s\n' '{"cpu":0.1,"ram":0.1,"io":0.1}' >"$tmp/metrics.json"
export CLAUDE_ISSUE_CAPACITY_PILOT_STUB_SECONDS=8

# Evidence check shared by the dry run and the committed real-run evidence.
check_evidence() { # file mode
  local f=$1 mode=$2 fp
  fp=$(bash "$pilot" --print-fingerprint | tr -d '\r')
  jq -e --arg mode "$mode" --arg fp "$fp" '
    .kind == "iw.capacity-pilot" and .evidenceAuthority == "none" and .reusable == false and .mode == $mode
    and .result == "PASS" and .overbooked == false
    and (.head | type == "string" and test("^[0-9a-f]{40}$"))
    and .fingerprint == $fp
    and .fingerprintFiles == ["plugins/issue-workflow/scripts/factory-capacity.sh","plugins/issue-workflow/capacity-contract.md","plugins/issue-workflow/capacity-contract.json"]
    and (.repos | length >= 5 and length <= 6)
    and ([.repos[].kind] | index("rust") != null and index("nextjs") != null)
    and ([.scenarios[].name] == ["overload","crash","usage_limit"])
    and all(.scenarios[]; .result == "PASS" and .overbooked == false and (.maxConcurrentBuild | type == "number")
      and .maxConcurrentBuild <= .budget and .budget == 2)
    and (.scenarios[0] | .backpressure > 0 and (.builds | length) == ($r | length) and all(.builds[]; .exit == 0))
    and (.scenarios[1] | (.reclaimed | length) >= 1 and .waitingRefused == 1 and all(.builds[]; .exit == 0))
    and (.scenarios[2] | .pausedReason == "provider_paused" and .resumedProvider == "claude"
      and .heldLeaseSurvived == true and .otherProviderAdmitted == true)
  ' --argjson r "$(jq -c .repos "$f")" "$f" >/dev/null
}

# 1. Dry run with stub builds passes every scenario without overbooking.
rc=0
bash "$pilot" --dry-run --repos "$tmp/repos.json" --work "$tmp/work" --out "$tmp/out" --metrics "$tmp/metrics.json" >"$tmp/dry.out" 2>&1 || rc=$?
check "dry run exits 0 (got $rc): $(tail -5 "$tmp/dry.out" | tr '\n' ' ')" test "$rc" -eq 0
check 'dry run prints PILOT: PASS' grep -q '^PILOT: PASS ' "$tmp/dry.out"
check 'dry-run evidence has the required schema and all scenarios PASS' check_evidence "$tmp/out/capacity-pilot.json" dry-run
check 'dry-run never exceeds 2 concurrent builds' jtrue '[.scenarios[].maxConcurrentBuild] | max <= 2' "$tmp/out/capacity-pilot.json"
check 'dry-run markdown names every scenario' grep -q '| usage_limit | PASS |' "$tmp/out/capacity-pilot.md"
check 'repos were cloned into the work dir' test -f "$tmp/work/repos/web/frontend/README"
check 'dry run leaves the source repos clean' test -z "$(git -C "$tmp/src/r1" status --porcelain)"

# 2. A missing repository is a BLOCKED prerequisite (exit 2).
jq --arg s "$tmp/src/missing" '.repos[0].source = $s' "$tmp/repos.json" >"$tmp/repos-missing.json"
rc=0
bash "$pilot" --dry-run --repos "$tmp/repos-missing.json" --work "$tmp/work2" --out "$tmp/out2" >"$tmp/missing.out" 2>&1 || rc=$?
check "missing repo exits 2 (got $rc)" test "$rc" -eq 2
check 'missing repo prints BLOCKED: missing_repo' grep -q '^BLOCKED: missing_repo r1' "$tmp/missing.out"

# 3. A missing toolchain blocks a real run before any build and keeps BLOCKED evidence.
rc=0
CLAUDE_ISSUE_CAPACITY_PILOT_TOOLS='no-such-toolchain-xyz' CLAUDE_ISSUE_CAPACITY_PILOT_NETWORK=off \
  bash "$pilot" --repos "$tmp/repos.json" --work "$tmp/work3" --out "$tmp/out3" >"$tmp/tool.out" 2>&1 || rc=$?
check "missing toolchain exits 2 (got $rc)" test "$rc" -eq 2
check 'missing toolchain prints BLOCKED' grep -q '^BLOCKED: missing_toolchain no-such-toolchain-xyz' "$tmp/tool.out"
check 'BLOCKED evidence is written, never PASS' jtrue '.result == "BLOCKED" and .blocker == "missing_toolchain no-such-toolchain-xyz" and .evidenceAuthority == "none"' "$tmp/out3/capacity-pilot.json"
check 'no clone happens after a BLOCKED prerequisite' test ! -d "$tmp/work3/repos"

# 4. Usage errors.
rc=0; bash "$pilot" --bogus >/dev/null 2>&1 || rc=$?
check "unknown option exits 64 (got $rc)" test "$rc" -eq 64
check '--help documents the scenarios' bash -c "bash '$pilot' --help | grep -q usage_limit"

# 5. The committed real-run evidence is current.
check 'committed evidence exists' test -f "$evidence"
check 'committed markdown exists' test -f "$evidence_md"
if [[ -f $evidence ]]; then
  check 'committed evidence: real run, 5-6 repos (rust + nextjs), all scenarios PASS, no overbooking, current fingerprint' check_evidence "$evidence" real
  check 'committed evidence names a fingerprint in the markdown' grep -qF "$(jq -r .fingerprint "$evidence" | tr -d '\r')" "$evidence_md"
  # Stale evidence (fingerprint of other module files) fails the same check.
  jq '.fingerprint = "0000000000000000000000000000000000000000000000000000000000000000"' "$evidence" >"$tmp/stale.json"
  if check_evidence "$tmp/stale.json" real; then fail 'stale evidence accepted'; else pass; fi
fi

if ((failures > 0)); then printf 'test-capacity-pilot: %d failure(s), %d passed\n' "$failures" "$checks" >&2; exit 1; fi
printf 'test-capacity-pilot: %d checks passed\n' "$checks"
