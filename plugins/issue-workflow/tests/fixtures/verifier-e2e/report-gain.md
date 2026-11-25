# Verifier end-to-end timing evidence (fixture)

Template and fixture for `tests/timing/verifier-e2e-check.sh`: a valid report
over `raw-gain.json`. Every number below is recomputed by the checker from the
raw runs: only `complete` runs count, `profiled` runs are excluded from the
wall, critical-path and sum columns, missing values read `unavailable`. The
hypothesis is decided from `wallMs` (outer real clock) only; `sumTaskMs` is
shown separately and never drives a gain.

HEAD: 1111111
TREE: 2222222
PLATFORM: MINGW64_NT-10.0-20348
DATE: 2026-11-24
RUNS_PER_VARIANT: 3

## Results

| Scenario | Variant | Runs | Wall median ms | Wall p95 ms | Wall min ms | Wall max ms | Wall spread ms | Critical path median ms | Critical path p95 ms | Sum task median ms | Sum task p95 ms | Child processes median |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| selective | baseline | 3 | 61000 | 62000 | 60000 | 62000 | 2000 | 58000 | 59000 | 150000 | 151000 | 40 |
| selective | wsl-tasks | 3 | 40500 | 41500 | 40000 | 41500 | 1500 | 38000 | 39000 | 151000 | 152000 | 36 |

## Comparison

| Scenario | Baseline | Candidate | Baseline wall median ms | Candidate wall median ms | Delta median ms | Delta median pct | Baseline wall p95 ms | Candidate wall p95 ms | Delta p95 ms | Baseline spread ms | Sum task delta ms | Hypothesis |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| selective | baseline | wsl-tasks | 61000 | 40500 | -20500 | -33% | 62000 | 41500 | -20500 | 2000 | 1000 | gain |

HYPOTHESIS selective/wsl-tasks: gain

## Parity

| Scenario | Baseline | Candidate | Same test list | Same fingerprint | Same verdict | Same task results | Same assertions | Same coverage |
|---|---|---|---|---|---|---|---|---|
| selective | baseline | wsl-tasks | true | true | true | true | true | true |

## Flakes and aborts

NON_COMPLETE_RUNS: 0
FLAKY_TASKS: 0

No run timed out, left an orphan, reused stale output or drifted.

## Rollback

Every candidate stays opt-in: unset the variant's environment keys (here
`CLAUDE_ISSUE_VERIFY_TASK_PLATFORM`) to return to the baseline. No flag default
was changed.

## Decisions

DECISION_WINDOWS: recommend opt-in
DECISION_LINUX_PILOT: keep opt-in
DECISION_SHELL_SCHEDULER: refuted
