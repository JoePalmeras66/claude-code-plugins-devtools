# Parallel gate sweep (issue #338)

Jobs x start-order sweep of [`parallel-gate.sh`](../scripts/parallel-gate.sh), measured with [`parallel-gate-sweep.sh`](../tests/timing/parallel-gate-sweep.sh). Raw data, both sets in one file: [`parallel-gate-sweep.json`](parallel-gate-sweep.json) (`iw.gate-sweep` v1). [`parallel-gate-sweep-check.sh`](../tests/timing/parallel-gate-sweep-check.sh) recomputes every median/p95 from the raw runs and checks them against the JSON and the real-subset table.

## Setup

- Machine: Windows Server 2022 Standard 10.0.20348, Intel Xeon E3-1270 v5 @ 3.60 GHz (8 logical CPUs, `nproc` = 8), Git Bash / MSYS2 `MINGW64_NT-10.0-20348 3.6.7`, GNU bash 5.3.9, jq 1.8.2.
- HEAD: `327a01c` (`327a01ccfc19b348ed0306eaacb28a07dc02269c`, issue #338 integration after wave 3; scripts unchanged by this report).
- Date: 2026-11-24, 09:22-10:05 UTC, same host and session, no other gate running.
- Variants: `--order legacy` (flag off, `reason=flag_off`) and `--order lpt` (longest processing time first from a profile, `reason=ok`) x `--jobs` 2, 4, 6, 8; 3 runs per variant; jobs cap 16 (never reached, effective jobs = requested jobs).
- Isolation: every run is one `parallel-gate.sh` call with identical inputs, its own log directory, events directory and `TMPDIR`; stdin closed.
- Metrics per variant: median and nearest-rank p95 of total wall ms, queue wait (sum over files) ms and CPU ms; peak concurrency (max overlapping start..end intervals) and median utilisation % (sum of parallel active ms / (effective jobs x parallel span)).
- CPU ms is the user+sys of waited-for children from the bash `times` builtin. Under Git Bash / MSYS2 `times` reports 0 for the children, so every CPU value on this host is 0; process load is evidenced by peak concurrency and utilisation instead (a Linux host fills the CPU columns).

## Real subset (`set` = `real`)

11 repository test files with mixed durations (about 7-56 s each in the profile), chosen so one legacy run at `--jobs 2` stays under ~3 min (median 104 s); a full-suite sweep (8 variants x 3 runs at ~50 min each, about 20 h) is infeasible. `test-selective-eval.sh` (~526 s alone) and `test-plugin-version-bump.sh` (fails on a package branch without the release bump) were probed and excluded; no serial-only file is in the subset.

1. `plugins/issue-workflow/tests/test-skill-loading.sh`
2. `plugins/issue-workflow/tests/test-capability-adapters.sh`
3. `plugins/issue-workflow/tests/test-selective-verifier-contract.sh`
4. `plugins/issue-workflow/tests/test-neutrality-matrix.sh`
5. `plugins/issue-workflow/tests/test-selection-report.sh`
6. `plugins/issue-workflow/tests/test-compliance-matrix.sh`
7. `plugins/issue-workflow/tests/test-skill-frontmatter.sh`
8. `plugins/issue-workflow/tests/test-stack-proposals.sh`
9. `plugins/issue-workflow/tests/test-skill-budget.sh`
10. `plugins/issue-workflow/tests/test-codex-auth.sh`
11. `plugins/issue-workflow/tests/test-herdr-resume.sh`

Profile: `gate-order.sh build --out real-profile.json <timing.json x3>` from 3 legacy `--jobs 4` runs of the same subset (wall 93.6 / 88.4 / 100.6 s); its durations are stored in the JSON under `profile`.

Commands (one sweep call per variant, so each call stays within a 10-minute tool timeout; the 8 calls ran back to back in the order legacy 2, lpt 2, legacy 4, lpt 4, legacy 6, lpt 6, legacy 8, lpt 8, and their runs were merged with the sweep's own statistics definitions):

```
bash plugins/issue-workflow/tests/timing/parallel-gate-sweep.sh --runs 3 --jobs-list <J> --orders <O> \
  --profile real-profile.json --json real-<O>-<J>.json <the 11 files above>
```

| order | jobs | jobs effective | jobs cap | reason | runs | failed | wall median ms | wall p95 ms | queue median ms | queue p95 ms | cpu median ms | cpu p95 ms | peak concurrency | utilisation median % |
|---|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| legacy | 2 | 2 | 16 | flag_off | 3 | 0 | 104387 | 111597 | 420693 | 434165 | 0 | 0 | 2 | 97 |
| legacy | 4 | 4 | 16 | flag_off | 3 | 0 | 66921 | 70758 | 159305 | 181613 | 0 | 0 | 4 | 72 |
| legacy | 6 | 6 | 16 | flag_off | 3 | 0 | 59802 | 64060 | 93800 | 103021 | 0 | 0 | 6 | 64 |
| legacy | 8 | 8 | 16 | flag_off | 3 | 0 | 57134 | 58592 | 45995 | 47120 | 0 | 0 | 8 | 60 |
| lpt | 2 | 2 | 16 | ok | 3 | 0 | 105106 | 108038 | 639143 | 666097 | 0 | 0 | 2 | 98 |
| lpt | 4 | 4 | 16 | ok | 3 | 0 | 62503 | 67333 | 300827 | 319948 | 0 | 0 | 4 | 95 |
| lpt | 6 | 6 | 16 | ok | 3 | 0 | 54114 | 55380 | 150854 | 157342 | 0 | 0 | 6 | 79 |
| lpt | 8 | 8 | 16 | ok | 3 | 0 | 59848 | 64049 | 83754 | 92433 | 0 | 0 | 8 | 67 |

All 24 real runs passed (exit 0). The queue sum is higher under lpt because the long files take the first slots and the many short files wait behind them; the wall time is what the gate user sees.

## Synthetic set (`set` = `synthetic`)

Deterministic fixture: six 1-unit files followed by one 6-unit file (slow file last), unit 1000 ms, profile from one legacy warm-up run (not in the results). One interleaved sweep call (orders outer, jobs inner, per run index):

```
bash plugins/issue-workflow/tests/timing/parallel-gate-sweep.sh --synthetic --unit-ms 1000 --runs 3 \
  --jobs-list 2,4,6,8 --orders legacy,lpt --json synthetic.json
```

The data is in the JSON under `synthetic_set` (its own `runs`, each tagged `set` = `synthetic`, and `variants`). The table has a leading `set` column, so the default check (which reads the real-subset rows) does not mix the two sets; the synthetic set is checked by extracting `synthetic_set` into its own JSON and this table (without the `set` column) into a report, then running `parallel-gate-sweep-check.sh <report> <data>` (PASS).

| set | order | jobs | jobs effective | jobs cap | reason | runs | failed | wall median ms | wall p95 ms | queue median ms | queue p95 ms | cpu median ms | cpu p95 ms | peak concurrency | utilisation median % |
|---|---|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| synthetic | legacy | 2 | 2 | 16 | flag_off | 3 | 0 | 10185 | 10211 | 13073 | 13445 | 0 | 0 | 2 | 66 |
| synthetic | legacy | 4 | 4 | 16 | flag_off | 3 | 0 | 8010 | 8356 | 6508 | 6632 | 0 | 0 | 4 | 42 |
| synthetic | legacy | 6 | 6 | 16 | flag_off | 3 | 0 | 7571 | 7994 | 3462 | 4987 | 0 | 0 | 6 | 29 |
| synthetic | legacy | 8 | 8 | 16 | flag_off | 3 | 0 | 6937 | 7528 | 3229 | 5295 | 0 | 0 | 7 | 24 |
| synthetic | lpt | 2 | 2 | 16 | ok | 3 | 0 | 8079 | 8360 | 23234 | 25766 | 0 | 0 | 2 | 88 |
| synthetic | lpt | 4 | 4 | 16 | ok | 3 | 0 | 6859 | 6861 | 9387 | 9843 | 0 | 0 | 4 | 53 |
| synthetic | lpt | 6 | 6 | 16 | ok | 3 | 0 | 6812 | 7007 | 6728 | 8217 | 0 | 0 | 6 | 35 |
| synthetic | lpt | 8 | 8 | 16 | ok | 3 | 0 | 6846 | 7526 | 7351 | 13625 | 0 | 0 | 7 | 27 |

The synthetic lpt median wall is at or below legacy for every jobs value (2: 8079 <= 10185, 4: 6859 <= 8010, 6: 6812 <= 7571, 8: 6846 <= 6937); the critical path falls toward the 6-unit slow file once it starts first.

## Findings

- Slow tail: with a slow file late in the input order, lpt removes the tail (synthetic: -21 % at jobs 2, -14 % at jobs 4, -10 % at jobs 6, about equal at jobs 8, where all seven files start at once anyway).
- Real subset: lpt is about equal at jobs 2 (+0.7 %, within the p95 spread), faster at jobs 4 (-6.6 %) and jobs 6 (-9.5 %), and slower at jobs 8 (+4.7 %). Jobs 6 lpt is the fastest variant measured (median 54.1 s, p95 55.4 s).
- Scaling: on this 8-CPU Git Bash host the legacy wall gain flattens after jobs 6 (59.8 s -> 57.1 s at jobs 8) while utilisation drops (64 % -> 60 %); process spawning, not test count, is the bottleneck above 6 jobs.

## Rollback (flag off)

`legacy` is the flag-off path: without `--order`/`CLAUDE_ISSUE_GATE_ORDER` (or with `--order legacy`) the gate keeps the input order and logs `reason=flag_off`; every legacy row above is that path and all its runs passed with the same PASS/FAIL results as lpt. Rolling back means unsetting `CLAUDE_ISSUE_GATE_ORDER` (or passing `--order legacy`); no other change is needed.

## Jobs recommendation (Windows Git Bash)

Measured on this host: `--jobs 6` with `--order lpt` gives the best real-subset wall (54.1 s vs 57.1 s for legacy at the current default of 8 = `nproc`), and jobs 8 brings no further gain. Recommendation for Windows Git Bash hosts with 8 logical CPUs: `--jobs 6` with lpt ordering when a profile is available; keep 8 for legacy. This report does not change any default; the gate's default jobs value and order stay as they are. The subset is small (11 files, 3 runs per variant), so the jobs 6 vs 8 difference (about 3-6 s) should be confirmed on the full suite before a default is changed.
