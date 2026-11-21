# Skill budget precheck timing

## Setup

Measured 2026-11-21 on `HEAD` `f5bcd13` of `issue/404-wp-inventory-docs`, Windows Server 2022, with three runs per case in Git Bash and WSL2 Ubuntu. WSL used `wsl.exe -d Ubuntu --cd <repo> --exec bash <script>`, with `GIT_DIR` and `GIT_WORK_TREE` set because WSL Git cannot follow the worktree's Windows gitdir.

Precheck ran `skill-budget.sh precheck --out F --changes C`. For the all-skills case, `C` listed `plugins/issue-workflow/tests/fixtures/skill-loading/scenarios.json`; for the no-skill-change case, it listed only `plugins/issue-workflow/README.md`. The precheck evidence records `ELAPSED_MS`; the command prints `elapsed_ms`.

The A/B fixture was the 72-row fixture of `tests/test-verify-tasks-fail-fast.sh`: 72 passing `SEL-nnn` rows, failing `SEL-iw-skill-loading` at row 73, and `AC-MANDATORY`. Both modes used `CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=on` and `--jobs 4`. The with-precheck mode supplied a FAIL precheck for `SEL-iw-skill-loading` with the current `HEAD` and `TREE`; the other mode omitted `--precheck`. `first_fail_ms` is the `END` event `t_ms` of `SEL-iw-skill-loading` minus the earliest event `t_ms` of that run. `total_ms` is the verify-tasks run's wall clock. Raw logs exist outside the repository.

## Measurements

| Environment | Precheck change | Result | Run 1 ELAPSED_MS | Run 2 ELAPSED_MS | Run 3 ELAPSED_MS | Median ELAPSED_MS |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| Git Bash | All skills | PASS (`atomic-commits-and-open-pr,develop-issue,setup`) | 9,712 | 8,878 | 9,396 | 9,396 |
| Git Bash | No skill change | SKIPPED | 435 | 425 | 485 | 435 |
| WSL2 Ubuntu | All skills | PASS | 13,334 | 9,341 | 12,447 | 12,447 |
| WSL2 Ubuntu | No skill change | SKIPPED | 8,706 | 10,420 | 6,915 | 8,706 |

WSL on `/mnt/c` pays Git index and tree cost even for a skipped precheck.

| Environment | Verify mode | Run 1 first_fail_ms / total_ms | Run 2 first_fail_ms / total_ms | Run 3 first_fail_ms / total_ms | Median first_fail_ms | Median total_ms | FAIL_FAST_NOT_RUN |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Git Bash | With `--precheck` (`precheck=first`) | 482 / 73,408 | 485 / 73,420 | 335 / 73,490 | 482 | 73,420 | 72 |
| Git Bash | Without `--precheck` | 10,399 / 82,519 | 7,572 / 64,963 | 9,356 / 66,215 | 9,356 | 66,215 | 0 |
| WSL2 Ubuntu | With `--precheck` | 114 / 27,735 | 89 / 27,336 | 124 / 31,875 | 114 | 27,735 | 72 |
| WSL2 Ubuntu | Without `--precheck` | 2,402 / 12,967 | 3,127 / 13,978 | 2,386 / 14,629 | 2,402 | 13,978 | 0 |

All A/B runs exited with `rc=1`.

## Verdict and diagnostic breadth

The first FAIL became visible about 20 times earlier with precheck: the median `first_fail_ms` fell from 9,356 to 482 in Git Bash and from 2,402 to 114 in WSL2. The median total wall clock was not shorter with precheck: 73,420 versus 66,215 ms in Git Bash, and 27,735 versus 13,978 ms in WSL2. The 72 not-run rows still get BLOCKED evidence written. The fixture's passing rows are trivial, so runner bookkeeping dominates total time.
