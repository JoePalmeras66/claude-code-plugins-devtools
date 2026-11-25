# Workflow benchmark (issue #123)

Measures workflow phase durations and counters with [`workflow-benchmark.sh`](../tests/timing/workflow-benchmark.sh). The committed JSON sets are deterministic fixtures for validating the tool; real before/after workflow measurements are pending. Verifier measurements are in [Verifier timings](#verifier-timings).

## Protocol

1. Use the same host, shell, tool versions, Herdr profile and scenario fixtures for the before and after sets. Record the host details and both commit SHAs with the results.
2. Run every scenario at least three times per set. Keep the scenario conditions from [`scenarios.json`](../tests/fixtures/benchmark/scenarios.json) the same on both sides. Never estimate a missing run or extrapolate a duration.
3. After each real run, copy its `.claude/worktrees/workflow/issue-<number>/workflow-summary.json` to `plugins/issue-workflow/timing/<set>/<scenario-id>/<run>.json`, where `<set>` is `before` or `after` and `<run>` is a unique run number. Keep these raw measurements local; do not commit them.
4. From the repository root, inspect each set and compare it:

   ```bash
   bash plugins/issue-workflow/tests/timing/workflow-benchmark.sh report plugins/issue-workflow/timing/before
   bash plugins/issue-workflow/tests/timing/workflow-benchmark.sh report plugins/issue-workflow/timing/after
   bash plugins/issue-workflow/tests/timing/workflow-benchmark.sh compare plugins/issue-workflow/timing/before plugins/issue-workflow/timing/after
   bash plugins/issue-workflow/tests/timing/workflow-benchmark.sh trend plugins/issue-workflow/timing/before plugins/issue-workflow/timing/after
   ```

   `--scenarios <file>` selects a scenario manifest; `--budget <file>` selects a budget for compare or trend. For phase durations, a report reads only `timings.<phase>.durationMs` where the phase state is `finished`; for recorded counters, it reads `metrics`. The tool derives attempt counts from the summary's attempt arrays and excludes incomplete runs. Exit 3 (`too_few_values`) means a scenario needs more completed runs.

## Scenarios

| ID | Scenario | Browser | Fix loop | CI wait |
|---|---|---|---|---|
| S1-single-no-browser | Single package without browser work | No | No | No |
| S2-multi-package | Multiple packages | No | No | No |
| S3-browser | Browser-facing UI | Yes | No | No |
| S4-fix-loop | Acceptance fix loop | No | Yes | No |
| S5-ci-wait | PR CI verification wait | No | No | Yes |
| S6-failure-recovery | Workflow failure recovery | No | No | No |

The report covers `total`, `preflight`, `planning`, `packagePlanning`, `implementation`, `integration`, `acceptanceVerification`, `fix`, `ciWait`, `verifierAttempts`, `fixerAttempts`, `waitRounds`, `devServerStarts`, `fullGateRuns`, `unnecessaryFullGateRuns`, `roleFullGateRuns`, `focusedTestRuns` and `criteriaPassed`. The workflow summary also records `fullGateFailures` and `criteriaTotal` for audit and derived checks.

## Budget

[`benchmark-budget.json`](benchmark-budget.json) requires at least three completed runs per scenario. It sets a 25% median and 50% p95 regression threshold, with a 60,000 ms minimum increase for phase durations. The S4 fix-loop target is a 40% reduction. `roleFullGateRuns`, `unnecessaryFullGateRuns` and non-UI `devServerStarts` must stay at zero.

The trend gate is warning-only: a regression prints warnings but exits 0. `trend ... --strict` exits 4 on a regression for local investigation. No absolute CI time limit is a merge blocker. CI runs only the deterministic fixture test, `test-workflow-benchmark.sh`.

## Results

**Fixture validation only.** The following values come from the committed `baseline.json` and `after.json` fixtures, not from a real workflow measurement. Run from the repository root:

```bash
bash plugins/issue-workflow/tests/timing/workflow-benchmark.sh compare plugins/issue-workflow/tests/fixtures/benchmark/baseline.json plugins/issue-workflow/tests/fixtures/benchmark/after.json
bash plugins/issue-workflow/tests/timing/workflow-benchmark.sh trend plugins/issue-workflow/tests/fixtures/benchmark/baseline.json plugins/issue-workflow/tests/fixtures/benchmark/after.json
```

Selected `compare` output for total duration (the output also contains every metric and its median and p95 deltas):

| Scenario | Median delta ms | Median delta % | p95 delta ms | p95 delta % |
|---|---:|---:|---:|---:|
| S1-single-no-browser | -448000 | -24.6 | -504000 | -26.3 |
| S2-multi-package | -680000 | -22.2 | -715000 | -22.2 |
| S3-browser | -713000 | -21.9 | -751000 | -21.9 |
| S4-fix-loop | -2221000 | -51 | -2333000 | -51.1 |
| S5-ci-wait | -707000 | -21.6 | -742000 | -21.6 |
| S6-failure-recovery | -1012000 | -28.5 | -1063000 | -28.6 |

The `compare.checks` fixture output is:

```json
{"fixLoop":{"deltaPct":-51,"met":true,"dominantPhase":null},"fullGateMinimum":true,"roleFullGateZero":true,"noDevServerNonUi":true,"noFewerChecks":true}
```

The `trend` fixture output is:

```json
{"trend":"ok","warnings":[]}
```

**Real workflow measurements: pending.** At least three real runs per scenario and set are deferred to a follow-up issue. No real workflow result is inferred from the fixtures; the separate verifier measurement is in [Verifier timings](#verifier-timings).

| Scenario | Before runs | After runs | Median delta ms | p95 delta ms | Status |
|---|---:|---:|---:|---:|---|
| S1-single-no-browser | pending | pending | pending | pending | **pending** |
| S2-multi-package | pending | pending | pending | pending | **pending** |
| S3-browser | pending | pending | pending | pending | **pending** |
| S4-fix-loop | pending | pending | pending | pending | **pending** |
| S5-ci-wait | pending | pending | pending | pending | **pending** |
| S6-failure-recovery | pending | pending | pending | pending | **pending** |

Epic-level traceability: [epic-116.md](epic-116.md).

## Verifier timings

### Data model and protocol

Each benchmark run may have an optional `verifier` key. Its value is `{"schema":"iw.verifier-bench","version":1,"timing":<iw.runner-timing v1 report|null>,"spawn":{"childProcesses":<number|null>,"userMs":<number|null>,"sysMs":<number|null>,"profilerOverheadPct":<number|null>}|null,"waitMode":"event"|"polling"|null,"head":<40-hex SHA|null>,"configFingerprint":<string|null>}`. The workflow-summary schema remains 2; the verifier data is attached to the benchmark run object, not to that summary.

From the repository root, attach a timing report with:

```text
workflow-benchmark.sh attach <run.json|-> [--timing file] [--spawn-profile file --spawn-file test-path] [--wait-mode event|polling] [--config fingerprint] [--head sha]
```

`-` starts with a completed base run; a JSON file supplies an existing run. `attach` writes the augmented run to standard output. The timing file is `verification-<attempt>.d/timing.json` from verify-tasks or `<events dir>/<run id>/timing.json` from parallel-gate. The optional spawn profile is `plugins/issue-workflow/timing/spawn-profile.json` produced by `tests/timing/spawn-profile.sh`; supply both `--spawn-profile` and `--spawn-file` to select a test path. Without a supplied timing or spawn profile, the corresponding field is `null`.

The report derives these values from `timing`; all timing values are integer milliseconds:

| Field | Definition |
|---|---|
| `wallMs` | `total_wall_ms`, from `RUN_START` to `RUN_END`. |
| `queueWaitMs` | Length of the union of task `[queued_ms,start_ms]` intervals. |
| `workerBusyMs` | Length of the union of task `[start_ms,end_ms]` intervals, capped at `wallMs` (always `<= wallMs`). |
| `reportTailMs` | `report_end_ms - run_end_ms`. |
| `criticalPathMs` | `max(end_ms) - run_start_ms`; `criticalTest` is the id of that task, with the smallest id breaking ties. |
| `cpuMs` | `spawn.userMs + spawn.sysMs`, only when both are numbers. |
| `childProcesses`, `profilerOverheadPct` | Copied from `spawn` when numeric. |

Overlapping intervals are merged as a union and never summed. A run is `unavailable` without `timing`; it is `incomplete` when `run_end_ms` is null, status is `MISSING_END`, `missing`, `aborted`, or `not_started` is non-empty, or `invalid_lines > 0`; otherwise it is `complete`. Report statistics use complete runs. Every missing value is the string `"unavailable"`, never `0`.

The verifier budget is `{"decision":"warn","medianPct":25,"p95Pct":50,"minDeltaMs":5000,"childProcessesMin":10}`. `trend` warns when an available verifier metric rises by more than 25% at the median or 50% at p95, with an increase of at least 5,000 ms for fields ending in `Ms`, or at least 10 for `childProcesses`; other metrics use the percentage threshold alone. This is a warn/pilot budget, never a CI failure. The committed `warn` decision also keeps verifier warnings non-failing under local `trend --strict`; a `pilot` decision would make them exit 4 with `--strict`.

### Reproducible comparison

**Fixture comparison.** From the repository root, with `bench` and `F` defined as below:

```bash
bench() { bash plugins/issue-workflow/tests/timing/workflow-benchmark.sh "$@"; }
F=plugins/issue-workflow/tests/fixtures/benchmark
bench report "$F/verifier-before.json" --scenarios "$F/verifier-scenarios.json"
bench report "$F/verifier-after.json" --scenarios "$F/verifier-scenarios.json"
bench compare "$F/verifier-before.json" "$F/verifier-after.json" --scenarios "$F/verifier-scenarios.json"
```

Scenario `V1-verifier-gate` has three complete `PASS` runs per set, test list `[A,B]`, critical test `B`, fixture head `aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa`, and config `verifier-fixture-v1`. The before set uses `polling`; the after set uses `event`.

| Metric | Before raw values | Before median | Before p95 | After raw values | After median | After p95 |
|---|---|---:|---:|---|---:|---:|
| `wallMs` | [11000,12000,13000] | 12000 | 13000 | [8500,9000,9500] | 9000 | 9500 |
| `queueWaitMs` | [400,400,400] | 400 | 400 | [400,400,400] | 400 | 400 |
| `workerBusyMs` | [1500,1500,1500] | 1500 | 1500 | [1500,1500,1500] | 1500 | 1500 |
| `reportTailMs` | [200,200,200] | 200 | 200 | [200,200,200] | 200 | 200 |
| `criticalPathMs` | [1500,1500,1500] | 1500 | 1500 | [1500,1500,1500] | 1500 | 1500 |
| `cpuMs` | [1200,1235,1270] | 1235 | 1270 | [1200,1235,1270] | 1235 | 1270 |
| `childProcesses` | [22,24,26] | 24 | 26 | [10,12,14] | 12 | 14 |
| `profilerOverheadPct` | [2.5,2.5,2.5] | 2.5 | 2.5 | [2.5,2.5,2.5] | 2.5 | 2.5 |

The `wallMs` median delta is -3000 ms (-25%) and p95 delta is -3500 ms (-26.9%); `childProcesses` median delta is -12 (-50%) and p95 delta is -12 (-46.2%). `criticalPathMs`, `queueWaitMs`, `workerBusyMs`, `reportTailMs`, `cpuMs`, and `profilerOverheadPct` have zero deltas. `compare` exits 0 with `sameTestList=true` and `sameVerifierResult=true`.

**Real local measurement (2026-11-08).** Host: Windows Server 2022 Standard 10.0.20348, Git Bash, `nproc` 8 (parallel-gate default jobs 8). All six runs used HEAD `049f4e109619abbffb3d41a44ad765d71c69d4e9`, config `parallel-gate-jobs8`, wait mode `event`, and this fixed test list in the same order:

1. `plugins/issue-workflow/tests/test-runner-events.sh`
2. `plugins/issue-workflow/tests/test-selective-verifier-contract.sh`
3. `plugins/issue-workflow/tests/test-workflow-benchmark.sh`

For each run, the recorded procedure was `bash plugins/issue-workflow/scripts/parallel-gate.sh --log-dir <tmp> --events-dir <tmp> <the 3 files>`, followed by `bench attach <base run.json> --timing <events>/<run id>/timing.json --wait-mode event --config parallel-gate-jobs8 --head <HEAD>`. Three attached runs per set were collected as `{"V1-verifier-gate":[run,run,run]}` outside the repository. The sets were inspected with `bench report <set> --scenarios "$F/verifier-scenarios.json"` and compared with `bench compare <before> <after> --scenarios "$F/verifier-scenarios.json"`. No spawn profile was taken.

| Metric | Before raw values | Before median | Before p95 | Before spread | After raw values | After median | After p95 | After spread |
|---|---|---:|---:|---:|---|---:|---:|---:|
| `wallMs` | [28431,32836,36205] | 32836 | 36205 | 7774 | [27870,29308,29595] | 29308 | 29595 | 1725 |
| `queueWaitMs` | [309,478,628] | 478 | 628 | 319 | [304,364,371] | 364 | 371 | 67 |
| `workerBusyMs` | [28239,32506,35920] | 32506 | 35920 | 7681 | [27680,29045,29412] | 29045 | 29412 | 1732 |
| `reportTailMs` | [16,18,26] | 18 | 26 | 10 | [18,20,23] | 20 | 23 | 5 |
| `criticalPathMs` | [28409,32786,36185] | 32786 | 36185 | 7776 | [27850,29275,29569] | 29275 | 29569 | 1719 |
| `cpuMs` | `"unavailable"` | `"unavailable"` | `"unavailable"` | `"unavailable"` | `"unavailable"` | `"unavailable"` | `"unavailable"` | `"unavailable"` |
| `childProcesses` | `"unavailable"` | `"unavailable"` | `"unavailable"` | `"unavailable"` | `"unavailable"` | `"unavailable"` | `"unavailable"` | `"unavailable"` |
| `profilerOverheadPct` | `"unavailable"` | `"unavailable"` | `"unavailable"` | `"unavailable"` | `"unavailable"` | `"unavailable"` | `"unavailable"` | `"unavailable"` |

| Set | Critical test |
|---|---|
| Before | `test-workflow-benchmark.sh` |
| After | `test-workflow-benchmark.sh` |

All three files passed in every run (exit 0); both sets had three complete `PASS` runs, and `compare` exited 0 with `sameTestList=true` and `sameVerifierResult=true`. The `wallMs` median delta was -3528 ms (-10.7%) and p95 delta was -6610 ms (-18.3%); the `criticalPathMs` median delta was -3511 ms (-10.7%) and p95 delta was -6616 ms (-18.3%). With the same code, HEAD, and test list, the difference is run-to-run noise (before `wallMs` spread 7774 ms versus after 1725 ms). This shows reproducibility and unchanged results and test coverage, not a speedup.

### End-to-end verifier comparison (#339)

`tests/timing/verifier-e2e.sh` measures the complete verifier path per scenario (`selective`, `full-gate`, `fail-fast`) and variant. `run` executes every variant at least three times, interleaved per run index, each run in its own directory and `TMPDIR` with stdin `/dev/null` and every `CLAUDE_ISSUE_*` variable unset except the variant's keys (`NAME=-` is the unset baseline). Each run appends one raw object (schema `iw.verifier-e2e` v1) to `runs.jsonl`. Guards mark a run `stale_output`, `timeout`, `orphan` or `fingerprint_drift` (HEAD, tree or inventory changed); no guard turns a non-complete run into `PASS`. `--profile-children` adds one extra profiled run per variant for `childProcesses`; profiled runs never enter wall statistics.

`summarize` and `compare` use complete, non-profiled runs only: median, nearest-rank p95 and spread (`max - min`); a missing value is `"unavailable"`, never `0`. A hypothesis is judged from the outer `wallMs` only: `gain` needs parity (same test list, fingerprint, verdict, task results, assertions and coverage) and a candidate median lower by more than both the baseline spread and `minDeltaMs` with a p95 not higher; `refuted` when the candidate median is not lower; otherwise `inconclusive`. Exit codes: 0 ok (also with warnings), 2 parity failure or fingerprint drift, 3 insufficient runs, 4 warnings under `--strict` (local only), 64 usage, 69 `jq` missing.

The `verifierE2e` budget in [`benchmark-budget.json`](benchmark-budget.json) is `{"decision":"warn","minRuns":3,"medianPct":10,"p95Pct":25,"minDeltaMs":2000,"noiseRule":"spread"}`. It is warn-only: thresholds print warnings and never fail CI; only a local `compare --strict` exits 4.

`tests/timing/verifier-e2e-check.sh <report.md> <raw.json>` recomputes every published number, parity row and `HYPOTHESIS` line of a report from its raw archive and prints `verifier-e2e-check: PASS` or the first mismatch (exit 1). A report records each decision only as `recommend opt-in`, `keep opt-in` or `refuted`; the harness changes no flag default and has no evidence authority.

Rollback flags (rollback = leave the variable unset, which restores the default): `CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE`, `CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST`, `CLAUDE_ISSUE_VERIFY_TASK_PLATFORM`, `CLAUDE_ISSUE_GATE_ORDER` and `CLAUDE_ISSUE_GATE_PROFILE`.

The measured report and its raw runs are [`verifier-e2e-339.md`](verifier-e2e-339.md) and `verifier-e2e-339.json`.
