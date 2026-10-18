# Workflow benchmark (issue #123)

Measures workflow phase durations and counters with [`workflow-benchmark.sh`](../tests/timing/workflow-benchmark.sh). The committed JSON sets are deterministic fixtures for validating the tool; real before/after measurements are pending.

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

**Real measurements: pending.** At least three real runs per scenario and set are deferred to a follow-up issue. No real-run result is inferred from the fixtures.

| Scenario | Before runs | After runs | Median delta ms | p95 delta ms | Status |
|---|---:|---:|---:|---:|---|
| S1-single-no-browser | pending | pending | pending | pending | **pending** |
| S2-multi-package | pending | pending | pending | pending | **pending** |
| S3-browser | pending | pending | pending | pending | **pending** |
| S4-fix-loop | pending | pending | pending | pending | **pending** |
| S5-ci-wait | pending | pending | pending | pending | **pending** |
| S6-failure-recovery | pending | pending | pending | pending | **pending** |

Epic-level traceability: [epic-116.md](epic-116.md).
