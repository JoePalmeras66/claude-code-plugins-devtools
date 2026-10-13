# Test runtime profile (issue #132)

Before and after timing profile for the lean herdr E2E tests. Raw data: [`baseline-132.json`](baseline-132.json) and [`after-132.json`](after-132.json); times are wall-clock milliseconds, and p95 uses nearest rank.

## Method

The current after-worktree [`profile-tests.sh`](../tests/timing/profile-tests.sh) harness was used on both sides with `--runs 3`, sequential execution, and all `CLAUDE_ISSUE_*` environment variables unset:

- Baseline: `bash plugins/issue-workflow/tests/timing/profile-tests.sh --runs 3 --json baseline-132.json`
- After: `bash plugins/issue-workflow/tests/timing/profile-tests.sh --runs 3 --json after-132.json`

**Scope deviation:** The harness ran the full `test-*.sh` set (16 files), a superset of the planned 10 files: seven affected herdr tests plus the controls `test-profiles.sh`, `test-dev-server.sh`, and `test-codex-auth.sh`. No files or runs were cherry-picked.

## Baseline (before)

- Platform: MINGW64_NT-10.0-20348 3.5.4-395fda67.x86_64 x86_64; bash 5.2.37(1)-release; jq-1.8.2; 8 CPUs
- Runs per file: 3
- Host: Windows Server 2022, Git Bash
- HEAD: `75cedc3` (master before #132), detached worktree
- Full run: 2026-10-12 22:30:54Z to 2026-10-13 01:11:01Z (160 min)

| file | runs | median ms | p95 ms | min ms | max ms | failed runs |
|---|---:|---:|---:|---:|---:|---:|
| test-herdr-workflow.sh | 3 | 1028805 | 1036746 | 1025883 | 1036746 | 0 |
| test-herdr-agent.sh | 3 | 668414 | 668563 | 666001 | 668563 | 0 |
| test-herdr-answer.sh | 3 | 397741 | 399565 | 397272 | 399565 | 0 |
| test-issue-workflow.sh | 3 | 382242 | 384315 | 364464 | 384315 | 0 |
| test-permissions.sh | 3 | 270266 | 271492 | 268109 | 271492 | 0 |
| test-herdr-result.sh | 3 | 183321 | 184155 | 183290 | 184155 | 0 |
| test-herdr-prompt.sh | 3 | 161610 | 162599 | 160654 | 162599 | 0 |
| test-workflow-summary.sh | 3 | 155651 | 156988 | 155003 | 156988 | 0 |
| test-profiles.sh | 3 | 62630 | 62908 | 62614 | 62908 | 0 |
| test-herdr.sh | 3 | 50279 | 50619 | 49472 | 50619 | 0 |
| test-repo-inventory.sh | 3 | 45619 | 48363 | 44652 | 48363 | 0 |
| test-herdr-context.sh | 3 | 42546 | 42664 | 42127 | 42664 | 0 |
| test-dev-server.sh | 3 | 17941 | 18075 | 17227 | 18075 | 0 |
| test-codex-auth.sh | 3 | 7711 | 7835 | 7595 | 7835 | 0 |
| test-select-issue.sh | 3 | 5815 | 5935 | 5758 | 5935 | 0 |
| test-herdr-smoke.sh | 3 | 106 | 138 | 105 | 138 | 0 |

Sum of medians: 3480697 ms. Critical path: 1028805 ms (`test-herdr-workflow.sh`).

## After

- Platform: MINGW64_NT-10.0-20348 3.5.4-395fda67.x86_64 x86_64; bash 5.2.37(1)-release; jq-1.8.2; 8 CPUs
- Runs per file: 3
- Host: Windows Server 2022, Git Bash
- HEAD: `31f660a` (integration branch after waves 1+2), this worktree
- Full run: 2026-10-13 01:11:01Z to 03:27:33Z (136 min)

| file | runs | median ms | p95 ms | min ms | max ms | failed runs |
|---|---:|---:|---:|---:|---:|---:|
| test-herdr-workflow.sh | 3 | 846533 | 852461 | 845449 | 852461 | 0 |
| test-herdr-agent.sh | 3 | 522438 | 523002 | 521801 | 523002 | 0 |
| test-issue-workflow.sh | 3 | 411163 | 411901 | 397687 | 411901 | 0 |
| test-herdr-answer.sh | 3 | 315076 | 317074 | 314758 | 317074 | 0 |
| test-permissions.sh | 3 | 284049 | 284238 | 283953 | 284238 | 0 |
| test-herdr-result.sh | 3 | 165452 | 165825 | 164630 | 165825 | 0 |
| test-workflow-summary.sh | 3 | 158689 | 159148 | 157093 | 159148 | 0 |
| test-herdr-prompt.sh | 3 | 111217 | 112554 | 111169 | 112554 | 0 |
| test-profiles.sh | 3 | 64435 | 65056 | 64407 | 65056 | 0 |
| test-herdr.sh | 3 | 46419 | 46521 | 46353 | 46521 | 0 |
| test-repo-inventory.sh | 3 | 43452 | 44155 | 43279 | 44155 | 0 |
| test-herdr-context.sh | 3 | 36256 | 36279 | 36188 | 36279 | 0 |
| test-dev-server.sh | 3 | 18292 | 19177 | 18069 | 19177 | 0 |
| test-codex-auth.sh | 3 | 7342 | 7607 | 7306 | 7607 | 0 |
| test-select-issue.sh | 3 | 6022 | 6296 | 5668 | 6296 | 0 |
| test-herdr-smoke.sh | 3 | 119 | 152 | 108 | 152 | 0 |

Sum of medians: 3036954 ms. Critical path: 846533 ms (`test-herdr-workflow.sh`).

### Detached-launch deviation

In the detached launch, `test-issue-workflow.sh` failed 3/3 on **both** sides at the same check (line 1685): `grep` was killed with "Aborted" after about 100 s. The check passes interactively, indicating a detached-launch environment fault rather than a code fault. With the user's approval, only this file was rerun three times per side from the Claude Code session (2026-10-13 08:12Z–08:51Z; zero failed runs), and only its entry was replaced in each JSON file. Its timings therefore come from a different launch environment than the other 15 files. It belongs to neither the affected seven nor the control group.

## Comparison

Output of `profile-tests.sh --compare plugins/issue-workflow/timing/baseline-132.json plugins/issue-workflow/timing/after-132.json`:

| file | before median ms | after median ms | delta ms | delta % |
|---|---:|---:|---:|---:|
| test-herdr-workflow.sh | 1028805 | 846533 | -182272 | -17.7% |
| test-herdr-agent.sh | 668414 | 522438 | -145976 | -21.8% |
| test-issue-workflow.sh | 382242 | 411163 | 28921 | 7.6% |
| test-herdr-answer.sh | 397741 | 315076 | -82665 | -20.8% |
| test-permissions.sh | 270266 | 284049 | 13783 | 5.1% |
| test-herdr-result.sh | 183321 | 165452 | -17869 | -9.7% |
| test-workflow-summary.sh | 155651 | 158689 | 3038 | 2% |
| test-herdr-prompt.sh | 161610 | 111217 | -50393 | -31.2% |
| test-profiles.sh | 62630 | 64435 | 1805 | 2.9% |
| test-herdr.sh | 50279 | 46419 | -3860 | -7.7% |
| test-repo-inventory.sh | 45619 | 43452 | -2167 | -4.8% |
| test-herdr-context.sh | 42546 | 36256 | -6290 | -14.8% |
| test-dev-server.sh | 17941 | 18292 | 351 | 2% |
| test-codex-auth.sh | 7711 | 7342 | -369 | -4.8% |
| test-select-issue.sh | 5815 | 6022 | 207 | 3.6% |
| test-herdr-smoke.sh | 106 | 119 | 13 | 12.3% |

sum of medians: 3480697 ms -> 3036954 ms (delta -443743 ms, -12.7%)
critical path: 1028805 ms -> 846533 ms (delta -182272 ms, -17.7%)

## Affected files and verdict

The seven affected files are `test-herdr.sh`, `test-herdr-agent.sh`, `test-herdr-answer.sh`, `test-herdr-context.sh`, `test-herdr-prompt.sh`, `test-herdr-result.sh`, and `test-herdr-workflow.sh`. Their summed median fell from 2532716 to 2043391 ms (delta -489325 ms, -19.3%). The critical path, `test-herdr-workflow.sh`, fell from 1028805 to 846533 ms (delta -182272 ms, -17.7%). The summed baseline spread, Σ(p95 − median), is 12195 ms across the seven; the workflow test's own spread is 7941 ms.

The control group (`test-profiles.sh`, `test-dev-server.sh`, `test-codex-auth.sh`) rose from 88282 to 90069 ms (+1787 ms, +2.0%), indicating host drift. Drift-corrected after = after / (90069 / 88282): `2043391 / (90069 / 88282) = 2002849 ms` (rounded), a -529867 ms (-20.9%) change against the 2532716 ms baseline.

**Criterion 1 met.** Both the raw and drift-corrected drop exceed the 12195 ms summed baseline spread by far. The 182272 ms critical-path drop exceeds its 7941 ms baseline spread, and the affected drop exceeds the control-group drift (~2%). Outside the issue's scope, `test-issue-workflow.sh` rose 7.6% (with a different launch environment) and `test-permissions.sh` rose 5.1%; these increases are shown above and are not part of the verdict.

## CI (Linux)

GitHub Actions runs on Linux ([`.github/workflows/ci.yml`](../../../.github/workflows/ci.yml)), with one herdr test per job, so the CI critical path is the slowest job. CI run durations should be taken from the PR checks page once the PR exists (link pending). These Windows measurements make no claim of a CI speedup.
