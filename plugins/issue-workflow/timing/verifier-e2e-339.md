# Verifier end-to-end timing (issue #339)

Real, bounded end-to-end measurements of the verifier runners on this Windows
Server 2022 Git Bash host. The raw data, every run of every scenario, is in
`verifier-e2e-339.json` (schema `iw.verifier-e2e` v1). Every number in the
Results, Comparison and Parity tables is recomputed from it by
`tests/timing/verifier-e2e-check.sh`. Gains are judged on the outer real
clock (`wallMs`) only; `sumTaskMs` (sum of the isolated task times) is shown
separately and never decides a hypothesis.

HEAD: c80c446fc8ad96486a1bcba4ac5d0fad845c05ff
TREE: 22ee280dab88e2eeb25b6e05a2c0bafff15a992c
PLATFORM: MINGW64_NT-10.0-20348
DATE: 2026-11-24
RUNS_PER_VARIANT: 3

## Setup

- Host: Windows Server 2022 Standard 10.0.20348, Git Bash `MINGW64_NT-10.0-20348` (MSYS 3.6.7), 8 logical CPUs.
- Tools: GNU bash 5.3.9(1)-release, jq-1.8.2, git 2.54.0.windows.1.
- Fingerprint: one HEAD, one TREE (`full-gate-policy.sh tree`) and inventory sha `2ba91ac1f7f93d37263a44da62ff787992c83d3b` for all 32 runs; nothing in the worktree changed during the measurement.
- Load: 41-65 processes (`loadProcs`) at run start; no other gate was running.
- Selection: the 11-file real subset of `parallel-gate-sweep.md` (#338): test-skill-loading, test-capability-adapters, test-selective-verifier-contract, test-neutrality-matrix, test-selection-report, test-compliance-matrix, test-skill-frontmatter, test-stack-proposals, test-skill-budget, test-codex-auth, test-herdr-resume. As a task table they are `SEL-001`..`SEL-011` (`bash plugins/issue-workflow/tests/test-<name>.sh`); the fail-fast table adds the deterministic failing task `SEL-012` (`sleep 1; echo 'late failure'; exit 5`) as its last row. The tables and the LPT profile are archived under `inputs` in the JSON.
- Run directories: `C:/s339/<call>` (outside the repository). A real short directory is required: the harness gives every run a private `TMPDIR` under its run dir, and a long path or an NTFS junction breaks two tests of the subset (see Flakes and aborts).

## Commands

All calls from the worktree root, `verifier-e2e.sh` = `bash plugins/issue-workflow/tests/timing/verifier-e2e.sh`. Each call stays near the 10-minute tool limit, so a scenario is split into several calls; variants are interleaved inside a call (A1 B1 A2 B2 ...).

1. Warm-up (not in the results): one legacy `parallel-gate.sh --jobs 8` run of the 11 files, then `gate-order.sh build --out lpt-profile.json <its timing.json>`.
2. `verifier-e2e.sh run --scenario full-gate --variant legacy=CLAUDE_ISSUE_GATE_ORDER=legacy --variant lpt6=CLAUDE_ISSUE_GATE_ORDER=lpt,CLAUDE_ISSUE_GATE_PROFILE=C:/s339/lpt-profile.json,CLAUDE_ISSUE_GATE_MAX_JOBS=6 --runs 3 --files files.txt --jobs 8 --run-timeout 150 --profile-children --out C:/s339/fg` (legacy runs at the default 8 = nproc; `CLAUDE_ISSUE_GATE_MAX_JOBS=6` clamps lpt6 to 6 jobs, because `--jobs` is per call).
3. `verifier-e2e.sh run --scenario selective --variant base=- --variant shared=CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE=on --runs 3 --tasks tasks-selective.md --jobs 6 --run-timeout 150 --out C:/s339/sel1`
4. `verifier-e2e.sh run --scenario selective --variant rollback=- --runs 3 --tasks tasks-selective.md --jobs 6 --run-timeout 150 --profile-children --out C:/s339/sel2`
5. `verifier-e2e.sh run --scenario selective --variant shared=CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE=on --runs 3 --tasks tasks-selective.md --jobs 6 --run-timeout 150 --profile-children --out C:/s339/sel3`
6. `verifier-e2e.sh run --scenario selective --variant base=- --runs 3 --tasks tasks-selective.md --jobs 6 --run-timeout 150 --profile-children --out C:/s339/sel4`
7. `verifier-e2e.sh run --scenario fail-fast --variant off=- --variant on=CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=on --runs 3 --tasks tasks-fail-fast.md --jobs 6 --run-timeout 150 --out C:/s339/ff`
8. Optional WSL2 variant (`CLAUDE_ISSUE_VERIFY_TASK_PLATFORM=wsl`): `wsl.exe -d Ubuntu` answers, but a probe run routed 0 of 11 tasks to WSL (`platform=wsl wsl=0 native=11`), so it would measure the native path twice; recorded as `skipped: wsl_no_eligible_tasks` in `inputs.selection.wslVariant`.

`verify-tasks.sh` runs use `--jobs 6` (probe: 75 s at 6 vs 85 s at the default 4) so that a call of 6 runs fits the tool limit.

## Results

Wall = outer real clock per run (`wallMs`); critical path = `criticalPath` from the runner's own run start to the last task end (`criticalPathMs`); sum task = `sumTaskMs`; child processes = `childProcesses`, the bash process starts of the one profiled run per variant (BASH_ENV spawn hook). Profiled runs never enter the wall, critical-path or sum columns. Statistics: median, nearest-rank p95, min, max, spread = max - min.

| Scenario | Variant | Runs | Wall median ms | Wall p95 ms | Wall min ms | Wall max ms | Wall spread ms | Critical path median ms | Critical path p95 ms | Sum task median ms | Sum task p95 ms | Child processes median |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| fail-fast | off | 3 | 99120 | 109662 | 97274 | 109662 | 12388 | 86330 | 98657 | 260303 | 301117 | unavailable |
| fail-fast | on | 3 | 94048 | 130523 | 93070 | 130523 | 37453 | 82274 | 115983 | 240463 | 336896 | unavailable |
| full-gate | legacy | 3 | 65844 | 73604 | 64664 | 73604 | 8940 | 63461 | 71178 | 304988 | 345365 | 260 |
| full-gate | lpt6 | 3 | 67474 | 68531 | 63618 | 68531 | 4913 | 63967 | 66020 | 297579 | 312437 | 261 |
| selective | base | 6 | 84050 | 108357 | 74707 | 108357 | 33650 | 74442 | 97816 | 220555 | 288495 | 272 |
| selective | rollback | 3 | 74941 | 85364 | 73495 | 85364 | 11869 | 65770 | 66655 | 185752 | 190241 | 272 |
| selective | shared | 6 | 76927 | 84978 | 74049 | 84978 | 10929 | 67395 | 75479 | 191630 | 220125 | 272 |

Raw `wallMs` per run (run order):

- full-gate legacy: 73604, 64664, 65844 (profiled 89762 ms, 260 bash)
- full-gate lpt6: 67474, 63618, 68531 (profiled 87398 ms, 261 bash)
- selective base: 74707, 76710, 77199 (call 3), 108357, 101660, 90902 (call 6; profiled 115631 ms, 272 bash)
- selective shared: 74049, 74459, 75529 (call 3), 79788, 78326, 84978 (call 5; profiled 117869 ms, 272 bash)
- selective rollback: 85364, 74941, 73495 (call 4; profiled 100896 ms, 272 bash)
- fail-fast off: 109662, 97274, 99120; fail-fast on: 93070, 94048, 130523 (no profiling in this scenario, so childProcesses is unavailable)

The fail-fast and selective scenarios run one more task (12 vs 11) or the same 11 tasks under `verify-tasks.sh`; the full-gate scenario runs the same 11 files under `parallel-gate.sh` and is about 10-20 s faster per run than `verify-tasks.sh` at a similar job count.

## Comparison

| Scenario | Baseline | Candidate | Baseline wall median ms | Candidate wall median ms | Delta median ms | Delta median pct | Baseline wall p95 ms | Candidate wall p95 ms | Delta p95 ms | Baseline spread ms | Sum task delta ms | Hypothesis |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| full-gate | legacy | lpt6 | 65844 | 67474 | 1630 | 2% | 73604 | 68531 | -5073 | 8940 | -7409 | refuted |
| selective | base | shared | 84050 | 76927 | -7123 | -8% | 108357 | 84978 | -23379 | 33650 | -28925 | inconclusive |
| selective | base | rollback | 84050 | 74941 | -9109 | -10% | 108357 | 85364 | -22993 | 33650 | -34803 | inconclusive |
| fail-fast | off | on | 99120 | 94048 | -5072 | -5% | 109662 | 130523 | 20861 | 12388 | -19840 | inconclusive |

HYPOTHESIS full-gate/lpt6: refuted
HYPOTHESIS selective/shared: inconclusive
HYPOTHESIS selective/rollback: inconclusive
HYPOTHESIS fail-fast/on: inconclusive

Reading:

- full-gate lpt6 (#338 recommendation `--jobs 6` + LPT order): the median is 1.6 s slower than legacy at 8 jobs; the #338 subset gain (54.1 s vs 57.1 s) does not reproduce end to end. Refuted.
- selective shared evidence: the delta lies inside the baseline spread. In the interleaved call 3 the medians are 76710 (base) vs 74459 ms (shared), about 2 s, within noise; the 11 real tasks have no shared commands, so the flag has nothing to share. Inconclusive, no gain.
- selective rollback is the noise control: `rollback=-` is the same configuration as `base=-`, yet its median is 9.1 s (-10 %) lower, because base call 6 ran 15-30 s slower than base call 3 (host drift between calls). Any delta below about 10 s between non-interleaved calls on this host is noise.
- fail-fast on: no task was turned into `NOT_RUN` in any run (`notRun` empty). With 12 tasks and 6 jobs, the failing last task starts only when the other 11 are already running or done, so there is nothing left to skip; the -5 s median is noise (p95 +20.9 s). Inconclusive.
- `sumTaskMs` deltas are larger than the wall deltas in every pair (e.g. -28.9 s for shared vs -7.1 s wall): the sum of isolated test times is not a measure of the verifier's real duration.

## Parity

| Scenario | Baseline | Candidate | Same test list | Same fingerprint | Same verdict | Same task results | Same assertions | Same coverage |
|---|---|---|---|---|---|---|---|---|
| full-gate | legacy | lpt6 | true | true | true | true | true | true |
| selective | base | shared | true | true | true | true | true | true |
| selective | base | rollback | true | true | true | true | true | true |
| fail-fast | off | on | true | true | true | true | true | true |

- Results: every selective and full-gate run is `PASS` with all 11 tasks `PASS`; every fail-fast run is `FAIL` with only `SEL-012` failing and the other 11 `PASS`.
- Assertions: the per-task `PASS`/`ok` line counts are identical across variants (172 per selective run).
- Coverage: same task id set and same inventory sha in every run; the configuration fingerprints differ only by the variant's keys (5 configurations).
- Verdict and fingerprint: one verdict per scenario, one HEAD/TREE/inventory/platform for all 32 runs.
- Parity rules are covered by `tests/test-verifier-e2e.sh`: positive cases `positive selective: 6 complete interleaved runs, equal parity`, `positive full-gate legacy/lpt: same serial=1 (serial-only file), same results`, `positive fail-fast off/on: FAIL both, NOT_RUN only in candidate, parity accepted`, `positive summarize/compare raw-gain -> gain; checker PASS on report-gain.md`; negative cases `failed_run: ...`, `timeout: ...`, `stale_output: ...`, `orphan: ...`, `sum_only: lower sumTaskMs alone is never gain`, `drift: fingerprint drift exits 2`, `insufficient: fewer than 3 complete runs exit 3`, `mismatches: result, assertion and coverage mismatch exit 2`, `regression: ...` and the checker tamper and missing-decision cases.
- Branch-policy parity: no variant touches `full-gate-policy.sh`, `change-impact.sh` or the selective tasks builder, so unknown-impact fallback to the full gate, shared-evidence policy, browser tasks and the release CI (`ci.yml` only on PRs into master) behave as before; the measured flags only change start order, job count, evidence sharing and fail-fast inside one runner call.
- Fail-fast diagnostic breadth: when fail-fast does trigger, every not-yet-started task becomes `NOT_RUN` and its result is lost for that run (#403 fixture: 16 not-run ids); here it did not trigger. Native Windows children (e.g. `wsl.exe`, git hooks, `sh`) are not counted by the bash-only spawn hook (known gap of `childProcesses`).

## Flakes and aborts

NON_COMPLETE_RUNS: 0
FLAKY_TASKS: 0

No counted run timed out, left an orphan, reused stale output or drifted. Two earlier full-gate calls with the same variants (16 runs) are kept verbatim under `setupFaultRuns` in the JSON and are not part of the statistics, because their failures came from the measurement setup and hit baseline and candidate alike:

- out dir under the long workflow logs path: the per-run `TMPDIR` became too long, git failed with `Filename too long`, and `test-skill-budget.sh` and `test-herdr-resume.sh` failed in every run (8 runs, verdict `FAIL`);
- out dir through an NTFS junction `C:/s339`: `test-herdr-resume.sh` failed in every run (fixture paths resolved through the junction target; 8 runs, verdict `FAIL`).

Variance: the selective base runs span 74.7-108.4 s (spread 33.7 s) across two calls; within one call the spread is 2.5 s (call 3) and 17.5 s (call 6).

## Rollback

No flag default was changed by this issue; every candidate stays opt-in and returns to the baseline by unsetting its keys:

- `CLAUDE_ISSUE_GATE_ORDER` (default `legacy`), `CLAUDE_ISSUE_GATE_PROFILE` (unset), `CLAUDE_ISSUE_GATE_MAX_JOBS` (unset = 2 x CPUs): flag off = legacy order at the default jobs.
- `CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE` (default off): unset.
- `CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST` (default off): unset.
- `CLAUDE_ISSUE_VERIFY_TASK_PLATFORM` (default native): unset; `wsl-gate.sh` keeps its native fallback.

## Full-suite reference

- `full-gate.md` (#191): full suite serial median 146.5 min vs parallel 51.6 min (3 runs each) - the parallel gate is the large, already active gain.
- `wsl-tasks-401.md`: Herdr-heavy selection native median 1992 s vs require-wsl 248 s with equal results - the WSL gain exists only for Herdr-heavy tasks that are routed to WSL, which this subset does not contain.
- No multi-hour full-suite A/B was run for this issue; the 11-file subset bounds every claim above.

## Decisions

DECISION_WINDOWS: keep opt-in
Reason: no candidate shows a wall-clock gain on the native Windows Git Bash path (lpt6 refuted, shared evidence and fail-fast inconclusive with parity holding); the parallel gate stays the Windows default and every measured flag stays off.

DECISION_LINUX_PILOT: keep opt-in
Reason: WSL2 Ubuntu is available, but the bounded selection routes no task to WSL, so this measurement adds no evidence; the #401 gain applies only to Herdr-heavy tasks, and `CLAUDE_ISSUE_VERIFY_TASK_PLATFORM=wsl` / `wsl-gate.sh` stay opt-in.

DECISION_SHELL_SCHEDULER: refuted
Reason: the low-risk scheduler change (LPT order with 6 jobs) is 1.6 s slower in median than legacy at 8 jobs end to end, and shared evidence saves no measurable wall time on real tasks; no scheduler or shell default should change on this data.

Epic-level traceability: [epic-331.md](epic-331.md).
