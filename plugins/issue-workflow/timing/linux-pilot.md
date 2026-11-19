# Linux pilot

## Status and authority

This is pilot output only: kind `iw.linux-pilot`, `evidenceAuthority` `none`, `reusable` `false`. This pilot grants **NO cross-OS evidence authorization**: a Linux result never replaces Windows gate evidence. Switching the verification gate to another platform needs a separate gate approval. Windows gate commands and `.claude/settings.json` are unchanged. The pilot is opt-in only via `CLAUDE_ISSUE_LINUX_PILOT=on`.

#394 (ISSUE-211) is that separate gate approval, and the productive gate now runs via `plugins/issue-workflow/scripts/wsl-gate.sh`. Pilot results still have no evidence authority.

## Host and fingerprint

Measured 2026-11-08 on Windows Server 2022 (MINGW64/MSYS, Git Bash 5.3.9, git 2.54.0.windows.1) with an Intel Xeon E3-1270 v5 and 8 CPUs. The Linux variant ran in the WSL2 Ubuntu distro (kernel 6.18.33.2-microsoft-standard-WSL2, bash 5.3.9, git 2.53.0, jq-1.8.1, `nproc` 8). At run start, Windows recorded 42 processes and 551 Windows tasks; WSL recorded 61 processes and 428 Windows tasks.

The nine-line fingerprint record was:

```text
PILOT_FINGERPRINT: 1
HEAD: 266906a6e01a826da75e5f25f820378a843c4d92
TREE: 3bf79ad5261fa32779a46d43c94eed20b2757f4b
INVENTORY: dfff7b5a2499c9c241b7f568fe557ea7c85ea683
CONFIG_FINGERPRINT: cca2b4fbec09dcb7064a8a7741a7c7993ea9e488
TESTS: 4bf7d699a28a85a15c53edb4ce161916cc9296d2
JOBS: 8
EVIDENCE_AUTHORITY: none
FINGERPRINT: a9a9ef393cbfc17c9831447064a16d37eddd6958
```

## Host prerequisite

`jq` was missing in WSL Ubuntu and was installed inside that distro only:

```bash
wsl.exe -d Ubuntu -u root -- apt-get install -y jq
```

## Benchmark scope

The test list, in its original order, was:

```text
plugins/issue-workflow/tests/test-herdr-workflow.sh
plugins/issue-workflow/tests/test-herdr-agent.sh
plugins/issue-workflow/tests/test-herdr-answer.sh
plugins/issue-workflow/tests/test-parallel-gate.sh
plugins/issue-workflow/tests/test-full-gate-policy.sh
plugins/issue-workflow/tests/test-evidence-impact.sh
```

Both variants used 8 jobs and 3 runs. They used the unchanged `scripts/parallel-gate.sh` runner with `CLAUDE_ISSUE_RUNNER_EVENTS=off`. The Linux checkout destination was `/root/iw-pilot/<fp>` on native ext4; the WSL default user was root and had no `/home` user.

## Reproduce

Run these commands from the repository root in Git Bash. Set `<run>` to an existing run output directory and `<fp>` to the fingerprint shown above.

```bash
export CLAUDE_ISSUE_LINUX_PILOT=on MSYS2_ARG_CONV_EXCL=/root
mkdir -p plugins/issue-workflow/timing/data/linux-pilot
cat > plugins/issue-workflow/timing/data/linux-pilot/tests.txt <<'EOF'
plugins/issue-workflow/tests/test-herdr-workflow.sh
plugins/issue-workflow/tests/test-herdr-agent.sh
plugins/issue-workflow/tests/test-herdr-answer.sh
plugins/issue-workflow/tests/test-parallel-gate.sh
plugins/issue-workflow/tests/test-full-gate-policy.sh
plugins/issue-workflow/tests/test-evidence-impact.sh
EOF
bash plugins/issue-workflow/tests/timing/linux-pilot.sh fingerprint --tests plugins/issue-workflow/timing/data/linux-pilot/tests.txt --jobs 8 > <run>/fingerprint.txt
bash plugins/issue-workflow/tests/timing/linux-pilot.sh stage --fingerprint <run>/fingerprint.txt --dest /root/iw-pilot/<fp> --distro Ubuntu
wsl.exe -d Ubuntu --exec bash -c 'mkdir -p /root/iw-pilot/<fp>/plugins/issue-workflow/timing/data/linux-pilot && cat > /root/iw-pilot/<fp>/plugins/issue-workflow/timing/data/linux-pilot/tests.txt' < plugins/issue-workflow/timing/data/linux-pilot/tests.txt
bash plugins/issue-workflow/tests/timing/linux-pilot.sh run --variant windows --fingerprint <run>/fingerprint.txt --runs 3 --jobs 8 --out <run>/windows --tests plugins/issue-workflow/timing/data/linux-pilot/tests.txt
bash plugins/issue-workflow/tests/timing/linux-pilot.sh run --variant linux --fingerprint <run>/fingerprint.txt --runs 3 --jobs 8 --out <run>/linux --dest /root/iw-pilot/<fp> --distro Ubuntu --tests plugins/issue-workflow/timing/data/linux-pilot/tests.txt
bash plugins/issue-workflow/tests/timing/linux-pilot.sh report --in <run>/windows --in <run>/linux --json plugins/issue-workflow/timing/linux-pilot.json --md plugins/issue-workflow/timing/linux-pilot.md
```

`plugins/issue-workflow/timing/data/linux-pilot/tests.txt` must be at a git-ignored, repository-relative path and copied into the staged checkout: `run --variant linux` resolves the list inside the destination. `MSYS2_ARG_CONV_EXCL=/root` prevents Git Bash from rewriting the Linux `/root/...` destination passed to `wsl.exe` as `C:/Program Files/Git/root/...`, which causes the archive to be extracted relative to the Windows working directory. `MSYS_NO_PATHCONV=1` instead breaks `git -C /c/...`.

## Generated results

FINGERPRINT: a9a9ef393cbfc17c9831447064a16d37eddd6958

| variant | runs | median | p95 | min | max | failed |
|---|---:|---:|---:|---:|---:|---:|
| windows | 3 | 1624592 | 1930654 | 1517196 | 1930654 | 0 |
| linux | 3 | 127061 | 133756 | 122315 | 133756 | 0 |

Difference: 1497531 ms (92.17889784019619%)

## Result and assertion matrix

| file | windows | linux |
|---|---|---|
| plugins/issue-workflow/tests/test-evidence-impact.sh | PASS/32, PASS/32, PASS/32 | PASS/32, PASS/32, PASS/32 |
| plugins/issue-workflow/tests/test-full-gate-policy.sh | PASS/46, PASS/46, PASS/46 | PASS/46, PASS/46, PASS/46 |
| plugins/issue-workflow/tests/test-herdr-answer.sh | PASS/0, PASS/0, PASS/0 | PASS/0, PASS/0, PASS/0 |
| plugins/issue-workflow/tests/test-herdr-workflow.sh | PASS/0, PASS/0, PASS/0 | PASS/0, PASS/0, PASS/0 |
| plugins/issue-workflow/tests/test-parallel-gate.sh | PASS/71, PASS/71, PASS/71 | PASS/71, PASS/71, PASS/71 |

PARITY

## platform-only

| file | windows | linux |
|---|---|---|
| plugins/issue-workflow/tests/test-herdr-agent.sh | PASS/0, PASS/0, PASS/0 | PASS/0, PASS/0, PASS/0 |

HYPOTHESIS: confirmed

## Results interpretation

Windows median was 1,624,592 ms (27.08 minutes) and p95 was 1,930,654 ms (32.18 minutes). Linux median was 127,061 ms (2.12 minutes) and p95 was 133,756 ms (2.23 minutes). The median difference was 1,497,531 ms, a 92.18% reduction. With full parity for the comparable tests, the hypothesis of at least a 10% median reduction was confirmed.

Per-file elapsed time in ms, in run order:

| file | windows runs 1 / 2 / 3 | linux runs 1 / 2 / 3 |
|---|---:|---:|
| test-evidence-impact.sh | 95186 / 82508 / 68024 | 3968 / 4220 / 4802 |
| test-full-gate-policy.sh | 328792 / 265554 / 214261 | 15577 / 15940 / 17423 |
| test-herdr-agent.sh | 1929232 / 1623413 / 1516041 | 122166 / 133637 / 126890 |
| test-herdr-answer.sh | 710375 / 551576 / 454942 | 34797 / 35807 / 38325 |
| test-herdr-workflow.sh | 1514450 / 1267850 / 1134982 | 91971 / 102105 / 96657 |
| test-parallel-gate.sh | 81791 / 72785 / 61132 | 14019 / 14276 / 13906 |

The three Herdr spawn hotspots dominate elapsed time, especially `test-herdr-agent.sh` and `test-herdr-workflow.sh`. This was a WSL2 run on native ext4 with only 3 runs per variant. Windows wall time varied from 1,517,196 to 1,930,654 ms. The Herdr tests reported 0 counted assertions because their output does not use the `ok` or `PASS` prefix recognized by the counter; parity for those tests rests on result and exit status only. `test-herdr-agent.sh` is listed as platform-only because of its `cygpath` branch and is excluded from parity.

## Raw run lines

The following lines are quoted verbatim from each variant's `runs.jsonl`.

### Windows

```json
{"kind":"iw.linux-pilot","evidenceAuthority":"none","reusable":false,"variant":"windows","fingerprint":"a9a9ef393cbfc17c9831447064a16d37eddd6958","result":"PASS","run":1,"wallMs":1930654,"platform":"MINGW64_NT-10.0-20348","cpus":8,"distro":"","files":[{"file":"plugins/issue-workflow/tests/test-evidence-impact.sh","result":"PASS","exit":0,"ms":95186,"assertions":32},{"file":"plugins/issue-workflow/tests/test-full-gate-policy.sh","result":"PASS","exit":0,"ms":328792,"assertions":46},{"file":"plugins/issue-workflow/tests/test-herdr-agent.sh","result":"PASS","exit":0,"ms":1929232,"assertions":0},{"file":"plugins/issue-workflow/tests/test-herdr-answer.sh","result":"PASS","exit":0,"ms":710375,"assertions":0},{"file":"plugins/issue-workflow/tests/test-herdr-workflow.sh","result":"PASS","exit":0,"ms":1514450,"assertions":0},{"file":"plugins/issue-workflow/tests/test-parallel-gate.sh","result":"PASS","exit":0,"ms":81791,"assertions":71}]}
{"kind":"iw.linux-pilot","evidenceAuthority":"none","reusable":false,"variant":"windows","fingerprint":"a9a9ef393cbfc17c9831447064a16d37eddd6958","result":"PASS","run":2,"wallMs":1624592,"platform":"MINGW64_NT-10.0-20348","cpus":8,"distro":"","files":[{"file":"plugins/issue-workflow/tests/test-evidence-impact.sh","result":"PASS","exit":0,"ms":82508,"assertions":32},{"file":"plugins/issue-workflow/tests/test-full-gate-policy.sh","result":"PASS","exit":0,"ms":265554,"assertions":46},{"file":"plugins/issue-workflow/tests/test-herdr-agent.sh","result":"PASS","exit":0,"ms":1623413,"assertions":0},{"file":"plugins/issue-workflow/tests/test-herdr-answer.sh","result":"PASS","exit":0,"ms":551576,"assertions":0},{"file":"plugins/issue-workflow/tests/test-herdr-workflow.sh","result":"PASS","exit":0,"ms":1267850,"assertions":0},{"file":"plugins/issue-workflow/tests/test-parallel-gate.sh","result":"PASS","exit":0,"ms":72785,"assertions":71}]}
{"kind":"iw.linux-pilot","evidenceAuthority":"none","reusable":false,"variant":"windows","fingerprint":"a9a9ef393cbfc17c9831447064a16d37eddd6958","result":"PASS","run":3,"wallMs":1517196,"platform":"MINGW64_NT-10.0-20348","cpus":8,"distro":"","files":[{"file":"plugins/issue-workflow/tests/test-evidence-impact.sh","result":"PASS","exit":0,"ms":68024,"assertions":32},{"file":"plugins/issue-workflow/tests/test-full-gate-policy.sh","result":"PASS","exit":0,"ms":214261,"assertions":46},{"file":"plugins/issue-workflow/tests/test-herdr-agent.sh","result":"PASS","exit":0,"ms":1516041,"assertions":0},{"file":"plugins/issue-workflow/tests/test-herdr-answer.sh","result":"PASS","exit":0,"ms":454942,"assertions":0},{"file":"plugins/issue-workflow/tests/test-herdr-workflow.sh","result":"PASS","exit":0,"ms":1134982,"assertions":0},{"file":"plugins/issue-workflow/tests/test-parallel-gate.sh","result":"PASS","exit":0,"ms":61132,"assertions":71}]}
```

### Linux

```json
{"kind":"iw.linux-pilot","evidenceAuthority":"none","reusable":false,"variant":"linux","fingerprint":"a9a9ef393cbfc17c9831447064a16d37eddd6958","result":"PASS","run":1,"wallMs":122315,"platform":"Linux","cpus":8,"distro":"","files":[{"file":"plugins/issue-workflow/tests/test-evidence-impact.sh","result":"PASS","exit":0,"ms":3968,"assertions":32},{"file":"plugins/issue-workflow/tests/test-full-gate-policy.sh","result":"PASS","exit":0,"ms":15577,"assertions":46},{"file":"plugins/issue-workflow/tests/test-herdr-agent.sh","result":"PASS","exit":0,"ms":122166,"assertions":0},{"file":"plugins/issue-workflow/tests/test-herdr-answer.sh","result":"PASS","exit":0,"ms":34797,"assertions":0},{"file":"plugins/issue-workflow/tests/test-herdr-workflow.sh","result":"PASS","exit":0,"ms":91971,"assertions":0},{"file":"plugins/issue-workflow/tests/test-parallel-gate.sh","result":"PASS","exit":0,"ms":14019,"assertions":71}]}
{"kind":"iw.linux-pilot","evidenceAuthority":"none","reusable":false,"variant":"linux","fingerprint":"a9a9ef393cbfc17c9831447064a16d37eddd6958","result":"PASS","run":2,"wallMs":133756,"platform":"Linux","cpus":8,"distro":"","files":[{"file":"plugins/issue-workflow/tests/test-evidence-impact.sh","result":"PASS","exit":0,"ms":4220,"assertions":32},{"file":"plugins/issue-workflow/tests/test-full-gate-policy.sh","result":"PASS","exit":0,"ms":15940,"assertions":46},{"file":"plugins/issue-workflow/tests/test-herdr-agent.sh","result":"PASS","exit":0,"ms":133637,"assertions":0},{"file":"plugins/issue-workflow/tests/test-herdr-answer.sh","result":"PASS","exit":0,"ms":35807,"assertions":0},{"file":"plugins/issue-workflow/tests/test-herdr-workflow.sh","result":"PASS","exit":0,"ms":102105,"assertions":0},{"file":"plugins/issue-workflow/tests/test-parallel-gate.sh","result":"PASS","exit":0,"ms":14276,"assertions":71}]}
{"kind":"iw.linux-pilot","evidenceAuthority":"none","reusable":false,"variant":"linux","fingerprint":"a9a9ef393cbfc17c9831447064a16d37eddd6958","result":"PASS","run":3,"wallMs":127061,"platform":"Linux","cpus":8,"distro":"","files":[{"file":"plugins/issue-workflow/tests/test-evidence-impact.sh","result":"PASS","exit":0,"ms":4802,"assertions":32},{"file":"plugins/issue-workflow/tests/test-full-gate-policy.sh","result":"PASS","exit":0,"ms":17423,"assertions":46},{"file":"plugins/issue-workflow/tests/test-herdr-agent.sh","result":"PASS","exit":0,"ms":126890,"assertions":0},{"file":"plugins/issue-workflow/tests/test-herdr-answer.sh","result":"PASS","exit":0,"ms":38325,"assertions":0},{"file":"plugins/issue-workflow/tests/test-herdr-workflow.sh","result":"PASS","exit":0,"ms":96657,"assertions":0},{"file":"plugins/issue-workflow/tests/test-parallel-gate.sh","result":"PASS","exit":0,"ms":13906,"assertions":71}]}
```

## CI

No CI benchmark was run or is claimed. CI runs only the deterministic fixture test.

## Rollback

Unset `CLAUDE_ISSUE_LINUX_PILOT` (default off); there is nothing else to revert in the repository or settings. Remove the staged checkout with `wsl.exe -d Ubuntu -- rm -rf /root/iw-pilot/<fp>`. Delete the run directories and `plugins/issue-workflow/timing/data/linux-pilot`. Optionally run `wsl.exe -d Ubuntu -u root -- apt-get remove jq` inside the distro.
