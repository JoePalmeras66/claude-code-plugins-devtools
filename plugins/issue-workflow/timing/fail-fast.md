# Fail-fast timing

## Setup

Measured 2026-11-20 on Windows Server 2022 with MINGW64/Git Bash 5.3.9 and 8 CPUs. The fixture has 79 tasks: `AC-1`, `ALWAYS-integrity`, and 77 `SEL-` sleep tasks. `SEL-059` sleeps and then fails with exit 5 at queue position 61 of 79, modeling the late failure in issue #395 (about 70.6 minutes into a 91.9-minute run). The harness uses `--jobs 4` and the default `--unit-ms 2000`.

```bash
bash plugins/issue-workflow/tests/timing/fail-fast-ab.sh --runs 3 --json plugins/issue-workflow/timing/fail-fast.json
```

The measurements below come from `fail-fast.json`. `off` is today's behavior; `on` enables fail-fast.

## Measurements

| Mode | Run | total_wall_ms | parallel_span_ms | serial_ms | critical path (ms) |
| --- | ---: | ---: | ---: | ---: | ---: |
| off | 1 | 70,740 | 45,133 | 4,131 | 49,264 |
| off | 2 | 70,583 | 45,083 | 4,133 | 49,216 |
| off | 3 | 70,964 | 45,434 | 4,133 | 49,567 |
| on | 1 | 62,483 | 36,502 | 4,127 | 40,629 |
| on | 2 | 62,361 | 36,088 | 4,135 | 40,223 |
| on | 3 | 62,053 | 36,412 | 4,131 | 40,543 |

| Mode | total wall median (ms) | total wall p95 (ms) |
| --- | ---: | ---: |
| off | 70,740 | 70,964 |
| on | 62,361 | 62,483 |

The **critical path** column is `parallel_span_ms + serial_ms` for each run. It describes the measured parallel span plus serial work, while `total_wall_ms` also includes other elapsed overhead. The median wall-time saving is **8,379 ms (11.84%)**. An off run took about 70 seconds on this host, versus the roughly 40-second design target, because per-task process overhead on Git Bash adds elapsed time.

## Verdict and diagnostic breadth

Both modes produced `TASKS_VERDICT: FAIL` in every run, and the JSON reports `verdict_equal: true`. Fail-fast reduced diagnostic breadth by leaving these tasks unrun:

| On run | Not-run IDs | Count |
| --- | --- | ---: |
| 1 | `SEL-063`, `SEL-064`, `SEL-065`, `SEL-066`, `SEL-067`, `SEL-068`, `SEL-069`, `SEL-070`, `SEL-071`, `SEL-072`, `SEL-073`, `SEL-074`, `SEL-075`, `SEL-076`, `SEL-077` | 15 |
| 2 | `SEL-062`, `SEL-063`, `SEL-064`, `SEL-065`, `SEL-066`, `SEL-067`, `SEL-068`, `SEL-069`, `SEL-070`, `SEL-071`, `SEL-072`, `SEL-073`, `SEL-074`, `SEL-075`, `SEL-076`, `SEL-077` | 16 |
| 3 | `SEL-063`, `SEL-064`, `SEL-065`, `SEL-066`, `SEL-067`, `SEL-068`, `SEL-069`, `SEL-070`, `SEL-071`, `SEL-072`, `SEL-073`, `SEL-074`, `SEL-075`, `SEL-076`, `SEL-077` | 15 |

The union is 16 IDs (`SEL-062` through `SEL-077`). Only `CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=on` enables fail-fast; set `CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=off` or unset it to restore today's behavior.

## Issue #395 extrapolation

The failure in issue #395 appeared at about 70.6 of 91.9 minutes. Stopping the queue at that point could save up to the roughly 21.2-minute tail, bounded by the time needed for already in-flight tasks to finish. This is an extrapolation from the failure position, not a measured saving for that issue.
