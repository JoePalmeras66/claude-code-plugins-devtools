# Shared-evidence timing

## Setup

This A/B measures `CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE` (default off) for four AC rows with the identical command `bash plugins/issue-workflow/tests/test-work-packages-rebuild.sh`: the issue #395 AC-1 through AC-4 duplicate. The harness is `plugins/issue-workflow/tests/timing/shared-evidence-ab.sh`.

Measured on JP-Trading-Server (Windows, Git Bash) at snapshot HEAD `1c0bc0fada87ba572967b85e437d646a6cf449ab`, with `dirty=true`. The only uncommitted files at measurement time were this package's new timing script, doc, and test; `verify-tasks.sh` and the measured test were unchanged. Jobs: 4.

Runs per mode: 3

```bash
bash plugins/issue-workflow/tests/timing/shared-evidence-ab.sh --runs 3 --jobs 4 --out <json> [--keep-dir <dir>]
```

Runs alternate off/on within each pair on the same snapshot and host. The measurements below come from `shared-evidence.json`.

## Measurements

| Mode | runs_ms | median_ms | p95_ms (nearest rank) | executions | task_ms_sums |
| --- | --- | ---: | ---: | ---: | --- |
| off | 198,391; 190,378; 185,401 | 190,378 | 198,391 | 4 | 765,185; 740,113; 719,537 |
| on | 137,249; 138,434; 136,483 | 137,249 | 138,434 | 1 | 508,264; 506,800; 505,188 |

The wall-clock median gain is **53,129 ms (27.9%)**; p95 falls by **59,957 ms (30.2%)**. With `--jobs 4`, the four duplicate commands already run in parallel, so the wall-clock gain is not 4x. Removing three concurrent CPU-heavy copies reduces contention: each off run sums about 720–765 seconds of task Ms across four executions, versus one execution in on mode. The on-mode `task_ms_sums` count the leader's Ms again in the three member evidence files (`Shared: AC-1`), so they do not represent four executions; the real on-mode CPU work is about one execution.

## Parity and earlier attempt

Every off/on pair had `TASKS_VERDICT: PASS` and identical per-AC `Result`. The on-mode `aggregate.md` shows `SHARED: 3`.

PARITY: ok

An earlier real attempt on the same snapshot reported `incomplete off run 1 (exit=7)` and `PARITY: drift`: `verify-tasks` was BLOCKED, and the script then deleted its work directory, losing the evidence. Its partial wall times were off 231,969/243,544 ms and on 146,744/148,119/145,786 ms. It coincided with a concurrent agent session in the same worktree and was not reproduced. This is an unreproduced flake, not part of the measurement above. The script now provides `--keep-dir` and reason diagnostics.

## Rollback and decision

Unset `CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE` or set it to `off` (the default).

DECISION: keep default off; enable CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE=on for identical read-only AC commands
