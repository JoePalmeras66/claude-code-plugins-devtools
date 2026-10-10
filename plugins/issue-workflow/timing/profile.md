# Test runtime profile (issue #119)

Measured with [`profile-tests.sh`](../tests/timing/profile-tests.sh): every test file runs sequentially, each run in its own `TMPDIR`; times are wall-clock milliseconds, p95 is the nearest rank, `failed runs` is the flake count. Raw data: [`baseline.json`](baseline.json) and [`after.json`](after.json); the deltas come from `profile-tests.sh --compare baseline.json after.json`.

Machine (before and after, same host, same session): Windows Server 2022 Standard 10.0.20348, Intel Xeon E3-1270 v5 @ 3.60 GHz (8 logical CPUs), Git Bash / MSYS2 `MINGW64_NT-10.0-20348 3.6.7`, GNU bash 5.3.9, jq 1.8.2. Process spawning is expensive on this host, which is why the absolute numbers are far above a Linux CI runner; the deltas are what matters.

## Before

- Date: 2026-10-09/10 (finished 2026-10-10 01:46 UTC)
- HEAD: `0d78cef6a7c707faef6bf792d5beb0d6ea4608f6` (master before issue #119; the unchanged tests, exported with `git archive` into a temporary repository outside this one, executable bits restored, with the new `profile-tests.sh` copied in)
- Command: `bash plugins/issue-workflow/tests/timing/profile-tests.sh --runs 3 --json baseline.json`
- Baseline flake rate: 0 failed runs of 39 (13 files x 3 runs)

| file | runs | median ms | p95 ms | min ms | max ms | failed runs |
|---|---:|---:|---:|---:|---:|---:|
| test-herdr-workflow.sh | 3 | 1121359 | 1125467 | 1119007 | 1125467 | 0 |
| test-herdr-agent.sh | 3 | 709875 | 753992 | 634973 | 753992 | 0 |
| test-herdr-answer.sh | 3 | 402562 | 403360 | 401303 | 403360 | 0 |
| test-issue-workflow.sh | 3 | 236302 | 236311 | 234269 | 236311 | 0 |
| test-herdr-result.sh | 3 | 202269 | 215488 | 201916 | 215488 | 0 |
| test-herdr-prompt.sh | 3 | 179560 | 179746 | 179389 | 179746 | 0 |
| test-workflow-summary.sh | 3 | 155714 | 157014 | 155298 | 157014 | 0 |
| test-profiles.sh | 3 | 68882 | 68991 | 68355 | 68991 | 0 |
| test-herdr.sh | 3 | 55461 | 55644 | 54953 | 55644 | 0 |
| test-herdr-context.sh | 3 | 45782 | 46154 | 45529 | 46154 | 0 |
| test-dev-server.sh | 3 | 19253 | 19547 | 18964 | 19547 | 0 |
| test-codex-auth.sh | 3 | 9199 | 9787 | 7836 | 9787 | 0 |
| test-herdr-smoke.sh | 3 | 124 | 127 | 101 | 127 | 0 |

Sum of medians: 3206342 ms (53.4 min). Critical path: 1121359 ms (test-herdr-workflow.sh).

## After

- Date: 2026-10-10 (started 01:46 UTC, directly after the baseline, same host)
- HEAD: `523a23caed37302d59e312e45f2e5e3b8542c667` (`issue/119-integration` with every test and script change of issue #119)
- Command: `bash plugins/issue-workflow/tests/timing/profile-tests.sh --runs 3 --json after.json`
- Flake rate: 0 failed runs of 39 (13 files x 3 runs); every `tests/test-*.sh` passed three times

| file | runs | median ms | p95 ms | min ms | max ms | failed runs |
|---|---:|---:|---:|---:|---:|---:|
| test-herdr-workflow.sh | 3 | 1153271 | 1155927 | 1151293 | 1155927 | 0 |
| test-herdr-agent.sh | 3 | 651713 | 653631 | 650423 | 653631 | 0 |
| test-herdr-answer.sh | 3 | 426469 | 430138 | 424734 | 430138 | 0 |
| test-issue-workflow.sh | 3 | 242999 | 245011 | 242221 | 245011 | 0 |
| test-herdr-result.sh | 3 | 205246 | 207085 | 201852 | 207085 | 0 |
| test-herdr-prompt.sh | 3 | 183784 | 184052 | 183575 | 184052 | 0 |
| test-workflow-summary.sh | 3 | 159073 | 159631 | 158385 | 159631 | 0 |
| test-profiles.sh | 3 | 70289 | 70532 | 69760 | 70532 | 0 |
| test-herdr.sh | 3 | 57924 | 58342 | 57776 | 58342 | 0 |
| test-herdr-context.sh | 3 | 48547 | 48766 | 47841 | 48766 | 0 |
| test-dev-server.sh | 3 | 19342 | 19507 | 19033 | 19507 | 0 |
| test-codex-auth.sh | 3 | 8025 | 8664 | 7997 | 8664 | 0 |
| test-herdr-smoke.sh | 3 | 137 | 139 | 122 | 139 | 0 |

Sum of medians: 3226819 ms (53.8 min). Critical path: 1153271 ms (test-herdr-workflow.sh).

## Comparison

Output of `profile-tests.sh --compare baseline.json after.json`:

| file | before median ms | after median ms | delta ms | delta % |
|---|---:|---:|---:|---:|
| test-herdr-workflow.sh | 1121359 | 1153271 | 31912 | 2.8% |
| test-herdr-agent.sh | 709875 | 651713 | -58162 | -8.2% |
| test-herdr-answer.sh | 402562 | 426469 | 23907 | 5.9% |
| test-issue-workflow.sh | 236302 | 242999 | 6697 | 2.8% |
| test-herdr-result.sh | 202269 | 205246 | 2977 | 1.5% |
| test-herdr-prompt.sh | 179560 | 183784 | 4224 | 2.4% |
| test-workflow-summary.sh | 155714 | 159073 | 3359 | 2.2% |
| test-profiles.sh | 68882 | 70289 | 1407 | 2% |
| test-herdr.sh | 55461 | 57924 | 2463 | 4.4% |
| test-herdr-context.sh | 45782 | 48547 | 2765 | 6% |
| test-dev-server.sh | 19253 | 19342 | 89 | 0.5% |
| test-codex-auth.sh | 9199 | 8025 | -1174 | -12.8% |
| test-herdr-smoke.sh | 124 | 137 | 13 | 10.5% |

Sum of medians: 3206342 ms -> 3226819 ms (delta 20477 ms, 0.6%). Critical path: 1121359 ms -> 1153271 ms (delta 31912 ms, 2.8%), test-herdr-workflow.sh in both.

The four changed tests (test-herdr-workflow, test-herdr-agent, test-herdr-answer, test-issue-workflow):

| measure | before ms | after ms | delta ms |
|---|---:|---:|---:|
| summed median, raw | 2470098 | 2474452 | +4354 (+0.2%) |
| summed baseline spread (p95 - median) | 49032 | - | - |
| summed median, drift-corrected (x 1.0219, see below) | 2524190 | 2474452 | -49738 (-2.0%) |

Reading of the numbers:

- **No measurable raw drop on this host.** The raw summed median of the four changed tests is 4.4 s higher, well inside the 49 s baseline spread. The expected saving of ~10 s (wait-ci ~7 s, busy poll ~3 s, settle 1.5 s, `startedAt` ~1 s) is smaller than the run-to-run noise of a ~41 min sequential block on this machine.
- **The host got slower between the two measurements.** The nine unchanged tests serve as a control group: their summed median rose from 736244 ms to 752367 ms (+2.19%) although none of their files changed; every process-bound unchanged test is 1.5-6% slower. Scaling the baseline of the changed tests by the same factor gives a drift-corrected delta of -49.7 s (-2.0%). That is just above the summed baseline spread, so it is not a robust result.
- **test-herdr-agent.sh** shows the clearest gain: -58 s raw (-8.2%), -74 s drift-corrected, with a much tighter spread (650-654 s instead of 635-754 s), because the busy-poll block no longer sleeps.
- **test-herdr-answer.sh** is slower (+24 s raw, +15 s drift-corrected) although the 1.5 s settle sleep is gone: the test now runs a second full `answer` scenario (`settle_case 0`, the zero-pause assertion), and one scenario (fake Herdr setup plus `herdr-agent.sh answer`) costs far more process spawning on this host than the 1.5 s that was saved.
- **test-issue-workflow.sh** (+6.7 s raw, +1.5 s drift-corrected) and **test-herdr-workflow.sh** (+32 s raw, +7 s drift-corrected) also gained new assertions (the tooling self-test, the defaults contract, the exact wait-ci sleep logs, `wait_clock_past`); their saved waits (about 7 s and 0.5 s) are below the noise.
- On this host the runtime of the suite is dominated by process spawning (`bash`, `jq`, `git` and the fakes under MSYS2), not by waits. The wait-time savings of this issue are real per wait site (see the wait inventory) but they do not show as a reliable drop in the summed medians here.

## Flake stress

- Date: 2026-10-10, 04:28-08:13 UTC, HEAD `523a23c` (the after state), same host
- Command, once per file: `bash plugins/issue-workflow/tests/timing/profile-tests.sh --runs 10 plugins/issue-workflow/tests/<file>`
- The five invocations ran concurrently, so every run executed under the load of the four others (stricter than a sequential run; the times below are therefore not comparable with `## Before` / `## After`). Each run still had its own `TMPDIR`.

| file | runs | median ms | p95 ms | min ms | max ms | failed runs |
|---|---:|---:|---:|---:|---:|---:|
| test-herdr-workflow.sh | 10 | 1273521 | 1741798 | 1156574 | 1741798 | 0 |
| test-herdr-agent.sh | 10 | 824266 | 1007150 | 730645 | 1007150 | 0 |
| test-herdr-answer.sh | 10 | 605167 | 661759 | 535899 | 661759 | 0 |
| test-issue-workflow.sh | 10 | 343404 | 370943 | 339891 | 370943 | 0 |
| test-dev-server.sh | 10 | 26762 | 27482 | 25974 | 27482 | 0 |

| measure | baseline | after |
|---|---:|---:|
| failed runs / total, the five stressed files | 0 / 15 (3 runs each, `## Before`) | 0 / 50 (10 runs each, concurrent) + 0 / 15 (`## After`) |
| failed runs / total, whole suite | 0 / 39 | 0 / 39 |

The flake rate did not rise: no failed run before or after, including the real-timing control `test-dev-server.sh` (whose 1.5 s failure timeout held under parallel load) and `wait_clock_past` in `test-herdr-workflow.sh` (never hit its 3 s bound).

## Wait inventory

Every place where a script or test of the suite waits, its category and what this issue did with it. Production defaults are unchanged and pinned by the contract test in `test-issue-workflow.sh` (`herdr-agent.sh` 120000/5000/2000 ms plus the report grace of 15000 ms — the wait round was lowered from 300000 ms deliberately by issue #134 —, `atomic-pr.sh` 1800/30 s, `dev-server.sh` 60000 ms).

| wait site | category | replacement |
|---|---|---|
| `scripts/atomic-pr.sh` `wait-ci`: `sleep "$ci_poll"` between `gh pr view` snapshots | GitHub polling mock (in the test) | `test-issue-workflow.sh` runs the wait-ci cases on the clock shim `tests/fakes/clock/sleep`; `wait-ci` counts elapsed time as `max(SECONDS - start, slept)`, so the timeout path stays exact without waiting, and the intervals are asserted from `FAKE_SLEEP_LOG`. One case is kept on the real clock (`# REAL TIMING:`) |
| `scripts/herdr-agent.sh` busy poll (`sleep` of the busy-poll step) | fake Herdr wait | the `run_agent wait` block of `test-herdr-agent.sh` runs on the clock shim and asserts the exact number of `0.100` s sleeps |
| `scripts/herdr-agent.sh answer` settle pause (`CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS`, default 2000) | real sleep | `test-herdr-answer.sh` runs `answer` on the clock shim and asserts exactly one `sleep 1.500` (and no sleep for 0) instead of waiting 1.5 s |
| `test-herdr-workflow.sh` `sleep 1` before the second start (a new `startedAt` second) | real sleep | `wait_clock_past`: polls the wall clock every 0.05 s until its ISO second differs from the previous `startedAt`, bounded to 3 s, then fails |
| `scripts/herdr-agent.sh wait` / `prompt --wait-timeout` against the fake Herdr | fake Herdr wait | unchanged: `test-herdr-prompt.sh` only passes timing knobs to `tests/fakes/herdr`; no real wait |
| `test-workflow-summary.sh` wait-ci cases | GitHub polling mock | unchanged: every case is decided on the first poll, no sleep |
| `scripts/dev-server.sh` `cmd_start` readiness loop (`curl --max-time 2`, then `sleep 0.5`, deadline `CLAUDE_ISSUE_DEV_SERVER_TIMEOUT_MS`) | dev-server readiness / network wait | unchanged: already condition-based, returns as soon as the URL answers |
| `scripts/dev-server.sh` `stop_pid` (up to 10 x `sleep 0.3`, then KILL) | subprocess timeout | unchanged: returns as soon as the process is gone |
| `test-dev-server.sh` stop check (up to 10 x `sleep 0.5`) | dev-server readiness | unchanged: condition-based |
| `test-dev-server.sh` `CLAUDE_ISSUE_DEV_SERVER_TIMEOUT_MS=1500` with a `sleep 30` server | deliberate failure timeout | unchanged: see below |
| `test-herdr-smoke.sh` `sleep 1` (l.72, l.113) and the 60-120 s `start`/`prompt`/`wait` timeouts | network wait against a real Herdr | unchanged: opt-in, see below |
| browser waits | network/browser wait | none in the suite (the dev-server tests use `curl` only) |

The remaining runtime of `test-codex-auth.sh`, `test-herdr.sh`, `test-herdr-context.sh`, `test-herdr-result.sh`, `test-herdr-prompt.sh` and `test-profiles.sh` is process spawning (`bash`, `jq`, `git` and the fakes), not waiting.

## Tests that keep real timing

- `test-dev-server.sh`: starts a real `python -m http.server` on a real port; readiness and stop are real process/port events that no fake clock can produce. The failure case deliberately uses `CLAUDE_ISSUE_DEV_SERVER_TIMEOUT_MS=1500`, just above the 1000 ms floor that `dev-server.sh` enforces, with a `sleep 30` server that never answers, so the timeout path is exercised against the real deadline (>= 1.5 s plus `stop_pid`). The test stays the real-timing control of the flake stress.
- `test-herdr-smoke.sh`: opt-in (`CLAUDE_ISSUE_HERDR_SMOKE=1`), talks to a real Herdr session server and real agent panes; its `sleep 1` and 60-120 s timeouts wait for a real external process. It skips otherwise (also on CI), which is why it measures ~0.1 s here.
- The wait-ci case marked `# REAL TIMING:` in `test-issue-workflow.sh`: one pending -> success case runs without the clock shim, so the wall-clock half of `elapsed = max(SECONDS - start, slept)` stays covered by one real 1 s `sleep`.
- `wait_clock_past` in `test-herdr-workflow.sh`: the second agent start must carry a later `startedAt` (ISO seconds of the wall clock), so the test waits for the real clock, but only until the second changes (on average 0.5 s instead of a fixed 1 s), bounded to 3 s.
