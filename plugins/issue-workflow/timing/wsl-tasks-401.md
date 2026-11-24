# Issue 401 WSL task A/B evidence

The real Ubuntu A/B run was executed on this host on 2026-11-23
(12:23:40Z-14:19:10Z) on HEAD `2674958` plus the issue-401 working tree
(tree `f93b365`), after the `setsid --wait` log-transfer fix and the
windows-only reason-form fix. Every task of every run on both sides was
`PASS`, so the WSL medians and critical path below measure successful
completion of the same work.

RUNS_PER_SIDE: 3
NATIVE_MEDIAN_MS: 1992071
WSL_MEDIAN_MS: 247753
NATIVE_P95_MS: 2146169
WSL_P95_MS: 258149
CRITICAL_PATH_BEFORE_MS: 1988117
CRITICAL_PATH_AFTER_MS: 202519
HERDR_HOTSPOTS: iw-herdr, iw-herdr-agent, iw-herdr-result, iw-herdr-smoke, iw-browser-smoke (fixed selection)
PLATFORM_WSL_TASKS: 4
EQUAL: yes
MISMATCH: 0
WINDOWS_ONLY_IN_WSL: 0
DRIFT_CASE: BLOCKED wsl_snapshot_drift

## Run results

The `wsl-tasks-ab.md` and `wsl-tasks-ab.json` output reports these total wall
times, phase-1 critical paths, and outcomes:

| Side | Run 1 wall ms | Run 2 wall ms | Run 3 wall ms | Critical path ms (runs 1/2/3) | Outcomes |
|---|---:|---:|---:|---|---|
| Native | 1992071 | 1950662 | 2146169 | 1988117 / 1947622 / 2143739 | PASS, PASS, PASS (exit 0 each) |
| require-wsl | 258149 | 247753 | 230993 | 220052 / 202519 / 191682 | PASS, PASS, PASS (exit 0 each) |

Each require-wsl run reported `platform=require-wsl wsl=4 native=2
fallback=0 wsl_blocked=0 distro=Ubuntu`.

| Task | Native | WSL | Equal | Native active median ms | WSL active median ms | WSL platform |
|---|---|---|---|---:|---:|---|
| iw-browser-smoke | PASS | PASS | true | 158 | 230 | native |
| iw-herdr | PASS | PASS | true | 138285 | 35347 | wsl |
| iw-herdr-agent | PASS | PASS | true | 1987137 | 201637 | wsl |
| iw-herdr-result | PASS | PASS | true | 537204 | 65512 | wsl |
| iw-herdr-smoke | PASS | PASS | true | 189 | 418 | native |
| iw-herdr-workflow | PASS | PASS | true | 1576849 | 159891 | wsl |

The per-run verdict and per-task results were equal in all three run pairs.
The two Windows-only tasks (`iw-browser-smoke`, `iw-herdr-smoke`) ran on
platform `native` under require-wsl. The phase-1 critical path (median)
dropped from 1988117 ms to 202519 ms. In both cases it was `iw-herdr-agent`.

An earlier run at `738df76` (before the log-transfer fix) had four WSL tasks
`BLOCKED` with `wsl_log_transfer_failed` and two Windows-only tasks on `wsl`.
That run is superseded by the run above.

## Inputs and reproduction

- Host: Windows, distro `Ubuntu`; run date: 2026-11-23.
- HEAD: `2674958` plus the issue-401 working tree (tree `f93b365`).
- Selection source: `plugins/issue-workflow/timing/selective-fanout-395.md`.
  The fixed bounded selection used for both sides is below.

| Id | Criterion | Kind | Command | Depends | Mutates |
|---|---|---|---|---|---|
| iw-herdr | Herdr | test | bash plugins/issue-workflow/tests/test-herdr.sh | - | no |
| iw-herdr-agent | Herdr agent | test | bash plugins/issue-workflow/tests/test-herdr-agent.sh | - | no |
| iw-herdr-result | Herdr result | test | bash plugins/issue-workflow/tests/test-herdr-result.sh | - | no |
| iw-herdr-smoke | Herdr smoke | test | bash plugins/issue-workflow/tests/test-herdr-smoke.sh | - | no |
| iw-browser-smoke | Browser smoke | test | bash plugins/issue-workflow/tests/test-browser-smoke.sh | - | no |
| iw-herdr-workflow | Herdr workflow | test | bash plugins/issue-workflow/tests/test-herdr-workflow.sh | - | no |
- Run: `bash plugins/issue-workflow/tests/timing/wsl-tasks-ab.sh run --tasks
  fixed-tasks.md --out ab-out --runs 3 --jobs 4`.
- Drift case: rerun on 2026-11-23 in real Ubuntu on a disposable clone of the
  working tree (HEAD `2674958` plus the staged issue-401 changes) with
  `WSL_TASKS_AB_DRIFT_FIXTURE=1` and the one-task list `iw-herdr`
  (`wsl-tasks-ab.sh drift --jobs 1`). The task started in WSL; the probe edit
  to a tracked shell file made the runner report `Reason: wsl_snapshot_drift`.
  The tool exited 0 with `DRIFT_CASE: BLOCKED wsl_snapshot_drift`.
- The tool emits `wsl-tasks-ab.json` and `wsl-tasks-ab.md` with wall times,
  medians, p95, critical paths, task platforms, and a result equality table.

## Windows-only audit copied from wp-markers

The markers audit marked `test-herdr-smoke.sh` (real Herdr server on Windows),
`test-browser-smoke.sh` (real Herdr pane on Windows), and `test-wsl-gate.sh`
(Windows-to-WSL stub behavior). It left `test-herdr.sh`,
`test-herdr-result.sh`, `test-spawn-profile.sh`, and `test-linux-pilot.sh`
unmarked after static review. The two Herdr tests use fake executables,
`cygpath -m` has a fallback in spawn-profile, and linux-pilot uses a WSL stub.
The unmarked tests were not executed in Ubuntu during that audit.
`test-wsl-tasks.sh` and `test-verify-tasks-wsl.sh` are now marked windows-only
because their Windows-host `wsl.exe` stubs failed in real Ubuntu.

The runner accepts the marker line `# issue-workflow: windows-only` with an
optional parenthesized explanation, which is the form the audited markers use.
In the A/B run above, `iw-browser-smoke` and `iw-herdr-smoke` ran on platform
`native`, so `WINDOWS_ONLY_IN_WSL: 0`.

## Enable and rollback

For a controlled run, set `CLAUDE_ISSUE_VERIFY_TASK_PLATFORM=require-wsl` in
the invocation environment after the marker and event contracts are aligned.
Use `CLAUDE_ISSUE_VERIFY_TASK_PLATFORM=wsl` to allow native fallback, or unset
the variable (equivalent to `native`) to roll back. Repository settings were
not changed.
