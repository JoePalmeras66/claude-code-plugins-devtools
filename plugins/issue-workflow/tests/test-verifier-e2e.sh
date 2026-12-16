#!/usr/bin/env bash
# End-to-end verifier harness and checker cases (issue #339): positive runs
# (selective, full-gate with a serial-only file, fail-fast), negative runs
# (failed_run, timeout, stale_output, orphan), the raw-negative fixtures,
# checker tampering, gate parity of full-gate-policy.sh decide under both flag
# sets (unknown impact, shared, browser, release CI) and the rollback rerun.
# Temp dirs only; the harness runs against a small temp git repo (-C).
set -euo pipefail

plugin_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 LC_ALL=C
command -v jq >/dev/null 2>&1 || { echo 'not ok - jq is required' >&2; exit 1; }

harness="$plugin_root/tests/timing/verifier-e2e.sh"
checker="$plugin_root/tests/timing/verifier-e2e-check.sh"
fx="$plugin_root/tests/fixtures/verifier-e2e"
policy="$plugin_root/scripts/full-gate-policy.sh"
repo_root="$(cd -- "$plugin_root/../.." && pwd)"

tmp="$(fixture_tmpdir verifier-e2e-test)"
cleanup() {
  local p
  if [[ -f $tmp/orphan.pids ]]; then
    while IFS= read -r p; do
      [[ $p =~ ^[0-9]+$ ]] && kill -9 "$p" 2>/dev/null || true
    done <"$tmp/orphan.pids"
  fi
  if [[ -f $tmp/orphan.sleep-pids ]]; then
    while IFS= read -r p; do
      [[ $p =~ ^[0-9]+$ ]] && kill -9 "$p" 2>/dev/null || true
    done <"$tmp/orphan.sleep-pids"
  fi
  rm -rf -- "${tmp:?}"
}
trap cleanup EXIT

fail() { echo "not ok - $*" >&2; exit 1; }
ok() { echo "ok - $* (${SECONDS}s)"; }
rc=0
harness_run() {
  rc=0
  bash "$harness" "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
  tr -d '\r' <"$tmp/out" >"$tmp/clean"
  tr -d '\r' <"$tmp/err" >"$tmp/clean-err"
}
expect_rc() { [[ $rc -eq $1 ]] || fail "$2: exit $rc, expected $1 ($(head -c 400 "$tmp/clean-err"))"; }
# jq over the run lines of DIR/runs.jsonl as one array.
runs_jq() { jq -rs "$2" "$1/runs.jsonl" | tr -d '\r'; }
first_ok() { head -1 "$tmp/clean" >"$tmp/first.json"; jq -e "$1" "$tmp/first.json" >/dev/null; }
runs_ok() { jq -es "$2" "$1/runs.jsonl" >/dev/null || fail "$3: $2"; }

# Small temp git repo: the harness fingerprints HEAD/tree there (fast, stable).
repo="$tmp/repo"; mkdir -p "$repo"
git -C "$repo" init -q -b issue/339-fixture
git -C "$repo" config core.autocrlf false
git -C "$repo" config core.excludesfile /dev/null
printf 'commit refs/heads/issue/339-fixture\nauthor Test <test@example.com> 1 +0000\ncommitter Test <test@example.com> 1 +0000\ndata 7\ninitial\n' \
  | git -C "$repo" fast-import --quiet
git -C "$repo" read-tree HEAD

hdr='| Id | Criterion | Kind | Command | Depends | Mutates |
|---|---|---|---|---|---|'
printf '%s\n| AC-1 | AC-1 | command | echo PASS a | - | no |\n' "$hdr" >"$tmp/tasks-ok.md"
printf '%s\n| AC-1 | AC-1 | command | echo PASS a | - | no |\n| AC-1 | AC-1 | command | echo PASS a | - | no |\n' "$hdr" >"$tmp/tasks-broken.md"
printf '%s\n| AC-1 | AC-1 | command | sleep 4; echo PASS slow | - | no |\n' "$hdr" >"$tmp/tasks-slow.md"
# Small fail-fast list (the timing fixture tasks-fail-fast.md is ~10x slower on
# Git Bash); only SEL-* tasks are skippable, so with --jobs 2 the immediate
# SEL-001 failure leaves queued SEL tasks NOT_RUN under fail-fast.
{
  printf '%s\n| SEL-001 | SEL-001 | command | echo late failure; exit 5 | - | no |\n' "$hdr"
  for i in 2 3 4 5 6 7; do printf '| SEL-00%s | SEL-00%s | command | sleep 0.5; echo ok sel-%s | - | no |\n' "$i" "$i" "$i"; done
} >"$tmp/tasks-fail-fast.md"
# The backgrounded bash carries the run's private dir (via TMPDIR) in its
# command line, so the harness's orphan guard must find and kill it. Marker and
# sleep duration are unique per test run: the verifier runs this test in several
# tasks at once, and the ps survivor check below must not see another copy's
# still-running marker.
orphan_tag="$$$RANDOM"
orphan_marker="iw-e2e-orphan-marker-$orphan_tag"
orphan_sleep="3600.$orphan_tag"
# Keep the marked shell alive until the harness's orphan guard kills it. A
# short sleep can finish before the guard takes its ps snapshot under load. No
# loop: the guard kills in any order, and a shell that outlives its sleep would
# start a new one that the snapshot does not know.
{
  printf '%s\n' "$hdr"
  printf '| AC-1 | AC-1 | command | bash -c '"'"'sleep %s & echo $! >>"$2"; touch "$1"; wait $!; :'"'"' "$TMPDIR/%s" "$TMPDIR/orphan.ready" "%s" >/dev/null 2>&1 & echo $! >>"%s"; for i in $(seq 1200); do test -f "$TMPDIR/orphan.ready" && break; sleep 0.1; done; test -f "$TMPDIR/orphan.ready"; echo PASS a | - | no |\n' \
    "$orphan_sleep" "$orphan_marker" "$tmp/orphan.sleep-pids" "$tmp/orphan.pids"
} >"$tmp/tasks-orphan.md"

# ------------------------------------------------------------ positive cases
sel="$tmp/sel"
harness_run run --scenario selective --variant base=- --variant shared=CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE=on \
  --runs 3 --out "$sel" --tasks "$fx/tasks-selective.md" -C "$repo"
expect_rc 0 selective_run
runs_ok "$sel" 'length == 6 and all(.[]; .status == "complete" and .verdict == "PASS" and .profiled == false)' selective_complete
[[ "$(runs_jq "$sel" 'map("\(.variant)\(.run)") | join(" ")')" == 'base1 shared1 base2 shared2 base3 shared3' ]] \
  || fail "selective runs not interleaved: $(runs_jq "$sel" 'map("\(.variant)\(.run)") | join(" ")')"
runs_ok "$sel" '(map(.tasks) | unique | length) == 1 and (map(.assertions) | unique | length) == 1 and (.[0].tasks | length) == 6' selective_same_results
harness_run compare --in "$sel/runs.jsonl" --scenario selective --baseline base --candidate shared
expect_rc 0 selective_compare
first_ok 'select(type == "object") | .parity | all(.[]; .)' || fail "selective parity: $(head -1 "$tmp/clean")"
ok 'positive selective: 6 complete interleaved runs, equal parity'

gate="$tmp/gate"; mkdir -p "$gate"
printf '#!/usr/bin/env bash\necho ok one\n' >"$gate/t-one.sh"
printf '#!/usr/bin/env bash\nsleep 0.3\necho ok two\necho PASS two\n' >"$gate/t-two.sh"
printf '#!/usr/bin/env bash\n# issue-workflow: serial-only\necho ok three\n' >"$gate/t-three.sh"
printf '%s\n' "$gate/t-one.sh" "$gate/t-two.sh" "$gate/t-three.sh" >"$tmp/gate-files.txt"
# Profile keys are the literal file arguments; keep MSYS from rewriting them.
MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' jq -n --arg platform "$(uname -s)" --argjson now "$(date +%s)" --arg one "$gate/t-one.sh" --arg two "$gate/t-two.sh" \
  '{schema: "iw.gate-profile", version: 1, platform: $platform, created_epoch: $now, runs: 1,
    durations: {($one): 100, ($two): 900}}' >"$tmp/gate-profile.json"
fg="$tmp/fg"
harness_run run --scenario full-gate --variant legacy=CLAUDE_ISSUE_GATE_ORDER=legacy \
  --variant "lpt=CLAUDE_ISSUE_GATE_ORDER=lpt,CLAUDE_ISSUE_GATE_PROFILE=$tmp/gate-profile.json" \
  --runs 3 --out "$fg" --files "$tmp/gate-files.txt" -C "$repo"
expect_rc 0 full_gate_run
runs_ok "$fg" 'length == 6 and all(.[]; .status == "complete") and (map(.tasks) | unique | length) == 1 and (map(.assertions) | unique | length) == 1' full_gate_parity
for d in "$fg"/runs/full-gate-*; do
  grep -Eq 'parallel-gate: files=3 parallel=2 serial=1 failed=0' "$d/runner.log" || fail "serial-only: $d/runner.log lacks serial=1"
  case "$d" in
    *-lpt-*) grep -q 'order=lpt reason=ok' "$d/runner.log" || fail "lpt order not active in $d" ;;
    *) grep -q 'order=legacy reason=' "$d/runner.log" || fail "legacy order missing in $d" ;;
  esac
done
harness_run compare --in "$fg/runs.jsonl" --scenario full-gate --baseline legacy --candidate lpt
expect_rc 0 full_gate_compare
ok 'positive full-gate legacy/lpt: same serial=1 (serial-only file), same results'

ff="$tmp/ff"
harness_run run --scenario fail-fast --variant off=- --variant on=CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=on \
  --runs 3 --jobs 2 --out "$ff" --tasks "$tmp/tasks-fail-fast.md" -C "$repo"
expect_rc 0 fail_fast_run
runs_ok "$ff" 'length == 6 and all(.[]; .status == "complete" and .verdict == "FAIL")' fail_fast_verdict
runs_ok "$ff" 'all(.[] | select(.variant == "off"); .notRun == [] and (.tasks | all(.[]; . != "NOT_RUN")))' fail_fast_baseline_runs_all
runs_ok "$ff" 'all(.[] | select(.variant == "on"); (.notRun | length) >= 1 and .tasks["SEL-001"] == "FAIL" and all(.notRun[]; startswith("SEL-")))' fail_fast_candidate_not_run
harness_run compare --in "$ff/runs.jsonl" --scenario fail-fast --baseline off --candidate on
expect_rc 0 fail_fast_compare
ok 'positive fail-fast off/on: FAIL both, NOT_RUN only in candidate, parity accepted'

harness_run summarize --in "$fx/raw-gain.json"
expect_rc 0 summarize_gain
harness_run compare --in "$fx/raw-gain.json" --scenario selective --baseline baseline --candidate wsl-tasks
expect_rc 0 compare_gain
first_ok 'select(type == "object") | .hypothesis == "gain"' || fail "raw-gain hypothesis: $(head -1 "$tmp/clean")"
rc=0; out="$(bash "$checker" "$fx/report-gain.md" "$fx/raw-gain.json" 2>&1)" || rc=$?
[[ $rc -eq 0 && ${out%$'\r'} == 'verifier-e2e-check: PASS' ]] || fail "checker on report-gain.md: exit $rc $out"
ok 'positive summarize/compare raw-gain -> gain; checker PASS on report-gain.md'

# ------------------------------------------------------------ negative runs
harness_run run --scenario selective --variant base=- --runs 3 --out "$tmp/broken" --tasks "$tmp/tasks-broken.md" -C "$repo"
expect_rc 0 failed_run_run
runs_ok "$tmp/broken" 'length == 3 and all(.[]; .status == "failed_run" and .verdict != "PASS")' failed_run
harness_run summarize --in "$tmp/broken/runs.jsonl"
expect_rc 3 failed_run_summarize
ok 'failed_run: runner failure is failed_run, never PASS (summarize insufficient_runs)'

command -v timeout >/dev/null 2>&1 || fail 'timeout(1) is required for the timeout case'
harness_run run --scenario selective --variant base=- --runs 3 --run-timeout 1 --out "$tmp/slow" --tasks "$tmp/tasks-slow.md" -C "$repo"
expect_rc 0 timeout_run
runs_ok "$tmp/slow" 'length == 3 and all(.[]; .status == "timeout" and .verdict != "PASS")' timeout
ok 'timeout: --run-timeout 1 on a sleeping task is timeout'

stale="$tmp/stale"
for i in 1 2 3; do
  mkdir -p "$stale/runs/selective-base-$i/out"
  printf 'TASKS_VERDICT: PASS\n' >"$stale/runs/selective-base-$i/out/aggregate.md"
done
harness_run run --scenario selective --variant base=- --runs 3 --out "$stale" --tasks "$tmp/tasks-ok.md" -C "$repo"
expect_rc 0 stale_run
runs_ok "$stale" 'length == 3 and all(.[]; .status == "stale_output" and .verdict == null and .tasks == {})' stale_output
for i in 1 2 3; do
  [[ "$(tr -d '\r' <"$stale/runs/selective-base-$i/out/aggregate.md")" == 'TASKS_VERDICT: PASS' ]] || fail "stale aggregate $i was touched"
  [[ ! -e $stale/runs/selective-base-$i/out/timing.json ]] || fail "stale run $i executed the runner"
done
harness_run summarize --in "$stale/runs.jsonl"
expect_rc 3 stale_summarize
ok 'stale_output: pre-seeded aggregate.md with TASKS_VERDICT: PASS is stale_output, never PASS'

harness_run run --scenario selective --variant base=- --runs 3 --out "$tmp/orphan" --tasks "$tmp/tasks-orphan.md" -C "$repo"
expect_rc 0 orphan_run
runs_ok "$tmp/orphan" 'length == 3 and all(.[]; .status == "orphan" and .orphanCount >= 1)' orphan
[[ -s $tmp/orphan.pids && $(wc -l <"$tmp/orphan.pids") -eq 3 ]] || fail 'orphan: marker pids not recorded'
while IFS= read -r p; do
  ! kill -0 "$p" 2>/dev/null || fail "orphan: marker process $p survived"
done <"$tmp/orphan.pids"
ps_now="$(ps -ef 2>/dev/null || true)"
! grep -Fq "$orphan_marker" <<<"$ps_now" || fail 'orphan: a marked process survived in ps'
! grep -Eq "sleep ${orphan_sleep//./\\.}([[:space:]]|\$)" <<<"$ps_now" || fail 'orphan: the marker sleep survived in ps'
ok 'orphan: backgrounded marker sleep is orphan, no survivor in ps'

# --------------------------------------------------- raw-negative fixtures
neg_case() {
  jq '.cases[$c]' --arg c "$1" "$fx/raw-negative.json" >"$tmp/case-$1.json"
  harness_run compare --in "$tmp/case-$1.json" --scenario selective --baseline baseline --candidate candidate "${@:2}"
}
neg_case sum_only
[[ $rc -eq 0 || $rc -eq 2 ]] || fail "sum_only: exit $rc"
first_ok 'select(type == "object") | .hypothesis != "gain"' || fail "sum_only became gain"
ok 'sum_only: lower sumTaskMs alone is never gain'
neg_case drift; expect_rc 2 drift; ok 'drift: fingerprint drift exits 2'
neg_case insufficient; expect_rc 3 insufficient; ok 'insufficient: fewer than 3 complete runs exit 3'
for c in result_mismatch assertion_mismatch coverage_mismatch; do
  neg_case "$c"; expect_rc 2 "$c"
done
ok 'mismatches: result, assertion and coverage mismatch exit 2'
neg_case regression; expect_rc 0 regression
grep -q '^verifier-e2e: warn ' "$tmp/clean" || fail 'regression: no warn line'
neg_case regression --strict; expect_rc 4 regression_strict
ok 'regression: warns with exit 0, exit 4 only under --strict'

# ------------------------------------------------------- checker tampering
tr -d '\r' <"$fx/report-gain.md" >"$tmp/report.md"
awk 'BEGIN{done=0} /^\| selective \| baseline \| 3 \| / && !done { sub(/\| 3 \| [0-9]+ \|/, "| 3 | 61001 |"); done=1 } {print}' \
  "$tmp/report.md" >"$tmp/report-tampered.md"
! cmp -s "$tmp/report.md" "$tmp/report-tampered.md" || fail 'checker tamper: fixture row not found'
rc=0; bash "$checker" "$tmp/report-tampered.md" "$fx/raw-gain.json" >"$tmp/chk" 2>&1 || rc=$?
[[ $rc -eq 1 ]] && grep -q '^verifier-e2e-check: FAIL' "$tmp/chk" || fail "checker tamper: exit $rc"
grep -v '^DECISION_LINUX_PILOT:' "$tmp/report.md" >"$tmp/report-nodecision.md"
rc=0; bash "$checker" "$tmp/report-nodecision.md" "$fx/raw-gain.json" >"$tmp/chk" 2>&1 || rc=$?
[[ $rc -eq 1 ]] || fail "checker missing decision line: exit $rc"
ok 'checker tamper: changed number and missing decision line exit 1'

# ------------------------------------------------------------- gate parity
# full-gate-policy.sh decide must not change under the candidate flag set.
# CONFIG_FINGERPRINT hashes the flags by design and is the only excluded line.
flagset() {
  if [[ $1 == candidate ]]; then
    env CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE=on CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=on \
      CLAUDE_ISSUE_GATE_ORDER=lpt CLAUDE_ISSUE_GATE_PROFILE="$tmp/gate-profile.json" \
      CLAUDE_ISSUE_VERIFY_TASK_PLATFORM=require-wsl "${@:2}"
  else
    env "${@:2}"
  fi
}
head_sha="$(git -C "$repo" rev-parse HEAD | tr -d '\r')"
selection="$tmp/selection.md"
decide_parity() {
  local name="$1" mode out_base out_cand; shift
  for mode in local ci; do
    out_base="$(flagset baseline bash "$policy" -C "$repo" decide --mode "$mode" "$@" | tr -d '\r')" || fail "$name baseline $mode exit"
    out_cand="$(flagset candidate bash "$policy" -C "$repo" decide --mode "$mode" "$@" | tr -d '\r')" || fail "$name candidate $mode exit"
    [[ "$(grep -v '^CONFIG_FINGERPRINT: ' <<<"$out_base")" == "$(grep -v '^CONFIG_FINGERPRINT: ' <<<"$out_cand")" ]] \
      || fail "$name $mode decision differs: $out_base // $out_cand"
    grep -q '^FULL_GATE_DECISION: ' <<<"$out_base" || fail "$name $mode no decision"
    decided="$out_base"
  done
}
decided=''
decide_parity unknown_impact --no-selection unknown_impact
grep -Fqx 'TRIGGER: unknown_impact unknown_impact' <<<"$decided" || fail "unknown_impact trigger missing: $decided"
ok 'unknown_impact: identical decide under both flag sets'
printf 'SELECTION=selective\nHEAD: %s\nDIAG shared_change plugins/issue-workflow/scripts/config.sh\nCHANGE M plugins/issue-workflow/scripts/config.sh\nDOMAIN alpha changed\n' "$head_sha" >"$selection"
decide_parity shared --selection "$selection"
grep -q '^TRIGGER: shared_change ' <<<"$decided" || fail "shared trigger missing: $decided"
ok 'shared: identical decide under both flag sets'
printf 'SELECTION=selective\nHEAD: %s\nCHANGE M web/ui/App.tsx\nDOMAIN ui changed\nDOMAIN browser consumer\n' "$head_sha" >"$selection"
decide_parity browser --selection "$selection"
ok 'browser: UI-path selection identical decide under both flag sets'
decide_parity release_ci --target release --selection "$selection"
grep -Fqx 'FULL_GATE_DECISION: release_ci_required' <<<"$decided" || fail "release: $decided"
decide_parity release_ci_no_selection --target release --no-selection unknown_impact
grep -Fqx 'FULL_GATE_DECISION: release_ci_required' <<<"$decided" || fail "release no selection: $decided"
ok 'release CI: release_ci_required under both flag sets'
ci_yml="$repo_root/.github/workflows/ci.yml"
if [[ -f $ci_yml ]]; then
  # CI runs this deterministic fixture test (every tests/test-*.sh is wired),
  # but never the real timing harness or its checker: no timing CI blocker.
  grep -Fq 'bash plugins/issue-workflow/tests/test-verifier-e2e.sh' "$ci_yml" || fail 'ci.yml does not run test-verifier-e2e.sh'
  ! grep -Eq 'tests/timing/verifier-e2e(-check)?\.sh' "$ci_yml" || fail 'ci.yml runs the verifier-e2e timing harness (no CI blocker allowed)'
  ok 'ci.yml runs the fixture test but never the timing harness (no CI blocker)'
else
  ok 'ci.yml not present outside the repository checkout (no CI blocker)'
fi

# ------------------------------------------------------------------ rollback
# Flag off again after the candidate (fail-fast on) ran into the same --out.
harness_run run --scenario fail-fast --variant rollback=- --runs 3 --jobs 2 --out "$ff" --tasks "$tmp/tasks-fail-fast.md" -C "$repo"
expect_rc 0 rollback_run
runs_ok "$ff" '(map(select(.variant == "rollback")) | length == 3 and all(.[]; .status == "complete" and .verdict == "FAIL" and .notRun == []))' rollback_complete
runs_ok "$ff" '(map(select(.variant == "off" and .run == 1))[0]) as $b
  | all(.[] | select(.variant == "rollback"); .tasks == $b.tasks and .assertions == $b.assertions)' rollback_equal_baseline
runs_ok "$ff" 'all(.[]; .status != "stale_output") and all(.[]; .verdict != "PASS")' rollback_no_stale_pass
harness_run compare --in "$ff/runs.jsonl" --scenario fail-fast --baseline off --candidate rollback
expect_rc 0 rollback_compare
ok 'rollback: baseline rerun after the candidate equals the first baseline, no stale PASS'
