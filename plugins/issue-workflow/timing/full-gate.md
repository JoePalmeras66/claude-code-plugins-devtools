# Full gate: serial vs. parallel (issue #191)

Measured with [`gate-timing.sh`](../tests/timing/gate-timing.sh): three runs of `bash plugins/issue-workflow/tests/timing/gate-timing.sh --json plugins/issue-workflow/timing/data/issue-191/run-<i>.json`, executed in the main session of the main worktree (no workflow role may run the full gate). Each run times the serial gate once, then the parallel gate once, each with its own `TMPDIR`; times are wall-clock milliseconds. The raw files `run-1.json` to `run-3.json` are local measurement inputs and are not committed; their lines are quoted verbatim under [Raw data](#raw-data). Every number below is recomputed from them with jq by [`full-gate-check.sh`](../tests/timing/full-gate-check.sh): `bash plugins/issue-workflow/tests/timing/full-gate-check.sh` (exit 0 and `full-gate-check: PASS` when the report matches).

Machine: Windows Server 2022 Standard 10.0.20348, Intel Xeon E3-1270 v5 @ 3.60 GHz (8 logical CPUs), Git Bash / MSYS2 `MINGW64_NT-10.0-20348` (the `platform` field of every run). Process spawning is expensive on this host, which is why the absolute numbers are far above a Linux CI runner; the ratio is what matters.

- Date: 2026-11-01; run 1 09:53:09Z–13:14:04Z, run 2 13:14:04Z–16:46:20Z, run 3 16:46:20Z–19:56:54Z (UTC, from the local `measure.log`)
- HEAD: `c7f7b61e3e467a95db3429ca42a55ea3e904d5a1` (master)
- Serial command (`CLAUDE_ISSUE_VERIFY_CMD`): `for t in plugins/issue-workflow/tests/test-*.sh; do bash "$t" || exit 1; done`
- Parallel command (`CLAUDE_ISSUE_VERIFY_PARALLEL_CMD`): `bash plugins/issue-workflow/scripts/parallel-gate.sh plugins/issue-workflow/tests/test-*.sh`
- `--jobs`: not passed, so `parallel-gate.sh` uses its default, the CPU count (`nproc` = 8); every parallel run ended with `parallel-gate: files=68 parallel=64 serial=4 failed=0 jobs=8`
- serial gate: 3 runs
- parallel gate: 3 runs

## Results

The median is the middle of the three sorted values; the speedup is the serial median divided by the parallel median, rounded to two decimals.

| gate | runs | median ms | min ms | max ms | failed runs |
|---|---:|---:|---:|---:|---:|
| serial | 3 | 8787633 | 8335467 | 9879736 | 0 |
| parallel | 3 | 3098594 | 2855634 | 3267097 | 0 |

Speedup: 2.84

Serial median 8787633 ms (146.5 min), parallel median 3098594 ms (51.6 min): the parallel full gate saves about 95 min per run on this host.

| run | serial ms | serial exit | parallel ms | parallel exit |
|---:|---:|---:|---:|---:|
| 1 | 8787633 | 0 | 3267097 | 0 |
| 2 | 9879736 | 0 | 2855634 | 0 |
| 3 | 8335467 | 0 | 3098594 | 0 |

Serial run 2 is about 12 % above the serial median; `measure.log` records 19 running processes at its start against 11 for runs 1 and 3. This is reported as observed host variance; no number is adjusted or dropped. An earlier series (`with-orphans/`) was discarded because orphan processes loaded the host, and is not evaluated here.

## Raw data

```
{"platform":"MINGW64_NT-10.0-20348","serial":{"ms":8787633,"exit":0},"parallel":{"ms":3267097,"exit":0}}
{"platform":"MINGW64_NT-10.0-20348","serial":{"ms":9879736,"exit":0},"parallel":{"ms":2855634,"exit":0}}
{"platform":"MINGW64_NT-10.0-20348","serial":{"ms":8335467,"exit":0},"parallel":{"ms":3098594,"exit":0}}
```

## Flakes

None observed: the evaluated parallel runs had 0 failed tests (every parallel run exit 0, `failed=0`), and every serial run exit 0. No new serial-only entry was needed; the existing entries keep their reasons.

## Serial-only list

The files that `parallel-gate.sh` runs one at a time after the parallel group (the `# issue-workflow: serial-only` marker), identical to the entries of [`tests/serial-only.txt`](../tests/serial-only.txt):

- test-auto-e2e-smoke.sh: disposable AUTO completion smoke with real git and a scenario gh (opt-in private GitHub repository)
- test-browser-smoke.sh: drives a real Herdr server, claude and Chrome
- test-herdr-smoke.sh: drives a real Herdr server
- test-verify-tasks-timing.sh: wall-clock saving assertion; parallel-gate load skews it
