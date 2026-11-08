# Spawn profile

## Method

Each test file runs as `bash <file>` with a private TMPDIR, stdin from /dev/null and no CLAUDE_ISSUE_* variables. Baseline runs are unprofiled; profiled runs source `tests/timing/spawn-profile-hook.sh` through BASH_ENV, which counts every bash process start and wraps common external commands to time each call. User/sys CPU is the `times` children line; wait is wall - user - sys (an estimate). Values that cannot be measured are null and listed under Measurement gaps; nothing is estimated in their place.

## Hosts and inputs

| host | platform | HEAD | tree | clean worktree | bash | jq | git | CPUs | load start/end | UTC start/end |
|---|---|---|---|---|---|---|---|---:|---|---|
| JP-Trading-Server | MINGW64_NT-10.0-20348 3.6.7-fb42d713.x86_64 x86_64 | 2b5a9f25f06d96160cf86895a4950280c8da5783 | 6764677098deb64a1d4e230e58c0ca02fc11585f | true | 5.3.9(1)-release | jq-1.8.2 | git version 2.54.0.windows.1 | 8 | 20.31/2.08 | 2026-11-07T18:56:25Z/2026-11-08T00:15:46Z |

Command: `spawn-profile.sh run --out <tmp>/s333 --runs 3 --variant both plugins/issue-workflow/tests/test-herdr-workflow.sh plugins/issue-workflow/tests/test-herdr-agent.sh plugins/issue-workflow/tests/test-herdr-answer.sh`

## Instrumentation cost

| file | baseline runs | profiled runs | baseline median ms | profiled median ms | delta ms | delta % | spread overlaps | same host |
|---|---:|---:|---:|---:|---:|---:|---|---|
| plugins/issue-workflow/tests/test-herdr-agent.sh | 3 | 3 | 1548728 | 1642876 | 94148 | 6.1 | false | true |
| plugins/issue-workflow/tests/test-herdr-answer.sh | 3 | 3 | 330244 | 382190 | 51946 | 15.7 | false | true |
| plugins/issue-workflow/tests/test-herdr-workflow.sh | 3 | 3 | 1085908 | 1275628 | 189720 | 17.5 | false | true |

## Process starts per exe class

| platform | file | class | starts (median per run) | total ms (median per run) | mean ms per start |
|---|---|---|---:|---:|---:|
| mingw64 | plugins/issue-workflow/tests/test-herdr-agent.sh | bash | 2242 | null | null (gap: exit-trap-owned) |
| mingw64 | plugins/issue-workflow/tests/test-herdr-agent.sh | coreutils | 11946 | 486377.956 | 41.148 |
| mingw64 | plugins/issue-workflow/tests/test-herdr-agent.sh | git | 876 | 38298.688 | 44.413 |
| mingw64 | plugins/issue-workflow/tests/test-herdr-agent.sh | herdr | 1338 | 33990.227 | 25.632 |
| mingw64 | plugins/issue-workflow/tests/test-herdr-agent.sh | jq | 8865 | 467183.88 | 53.917 |
| mingw64 | plugins/issue-workflow/tests/test-herdr-agent.sh | sleep | 144 | 10013.373 | 67.048 |
| mingw64 | plugins/issue-workflow/tests/test-herdr-answer.sh | bash | 935 | null | null (gap: exit-trap-owned) |
| mingw64 | plugins/issue-workflow/tests/test-herdr-answer.sh | coreutils | 3230 | 113743.008 | 35.245 |
| mingw64 | plugins/issue-workflow/tests/test-herdr-answer.sh | git | 234 | 9348.813 | 40.054 |
| mingw64 | plugins/issue-workflow/tests/test-herdr-answer.sh | herdr | 384 | 5328.279 | 13.852 |
| mingw64 | plugins/issue-workflow/tests/test-herdr-answer.sh | jq | 2537 | 116429.993 | 45.924 |
| mingw64 | plugins/issue-workflow/tests/test-herdr-answer.sh | sleep | 1 | 46.838 | 48.616 |
| mingw64 | plugins/issue-workflow/tests/test-herdr-workflow.sh | bash | 1392 | null | null (gap: exit-trap-owned) |
| mingw64 | plugins/issue-workflow/tests/test-herdr-workflow.sh | coreutils | 8774 | 378465.096 | 45.644 |
| mingw64 | plugins/issue-workflow/tests/test-herdr-workflow.sh | git | 1459 | 77306.354 | 54.255 |
| mingw64 | plugins/issue-workflow/tests/test-herdr-workflow.sh | herdr | 813 | 64128.057 | 84.816 |
| mingw64 | plugins/issue-workflow/tests/test-herdr-workflow.sh | jq | 6313 | 351128.824 | 59.659 |
| mingw64 | plugins/issue-workflow/tests/test-herdr-workflow.sh | sleep | 3 | 323.89 | 85.514 |

## Hotspot ranking

Top 20 call sites by total ms over all profiled runs.

| rank | call site | function | exe | count | total ms |
|---:|---|---|---|---:|---:|
| 1 | plugins/issue-workflow/scripts/herdr.sh:96 | require_jq | jq | 8697 | 429638.419 |
| 2 | plugins/issue-workflow/scripts/herdr.sh:168 | cmd_call | jq | 7470 | 374748.547 |
| 3 | plugins/issue-workflow/scripts/herdr.sh:139 | cmd_call | mktemp | 7605 | 263905.871 |
| 4 | plugins/issue-workflow/scripts/herdr.sh:58 | main | dirname | 6522 | 227034.593 |
| 5 | plugins/issue-workflow/scripts/herdr-agent.sh:456 | load_record_fields | jq | 3813 | 201716.306 |
| 6 | plugins/issue-workflow/scripts/herdr.sh:1 | main | rm | 6333 | 193655.586 |
| 7 | plugins/issue-workflow/scripts/herdr.sh:191 | cmd_call | cat | 6384 | 183284.92 |
| 8 | plugins/issue-workflow/scripts/herdr-agent.sh:396 | reply_extract | jq | 2550 | 139893.413 |
| 9 | herdr-plugins/issue-workflow-profiles/bin/profiles.sh:460 | emit_profile | tr | 942 | 123411.532 |
| 10 | plugins/issue-workflow/scripts/herdr-agent.sh:480 | update_record | mv | 1812 | 115078.006 |
| 11 | plugins/issue-workflow/scripts/herdr-agent.sh:479 | update_record | tr | 1812 | 105754.99 |
| 12 | plugins/issue-workflow/scripts/herdr-agent.sh:479 | update_record | jq | 1812 | 104358.914 |
| 13 | plugins/issue-workflow/scripts/herdr-context.sh:123 | main | jq | 1752 | 87648.249 |
| 14 | plugins/issue-workflow/scripts/herdr-context.sh:170 | write_record | tr | 783 | 79434.92 |
| 15 | plugins/issue-workflow/scripts/herdr-context.sh:116 | main | git | 1752 | 76326.47 |
| 16 | plugins/issue-workflow/scripts/herdr-agent.sh:431 | main | jq | 1533 | 74459.679 |
| 17 | plugins/issue-workflow/tests/fakes/herdr:88 | main | jq | 957 | 70936.197 |
| 18 | plugins/issue-workflow/scripts/herdr.sh:1 | profile_call | rm | 2175 | 69862.829 |
| 19 | plugins/issue-workflow/tests/fakes/herdr:88 | main | tr | 957 | 67504.096 |
| 20 | plugins/issue-workflow/scripts/herdr-agent.sh:423 | main | git | 1536 | 65172.591 |

## Measurement gaps

- `.runs[0].ioReadBlocks`: io-unavailable-mingw64
- `.runs[0].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[0].volCtxSwitches`: io-unavailable-mingw64
- `.runs[0].invCtxSwitches`: io-unavailable-mingw64
- `.runs[1].ioReadBlocks`: io-unavailable-mingw64
- `.runs[1].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[1].volCtxSwitches`: io-unavailable-mingw64
- `.runs[1].invCtxSwitches`: io-unavailable-mingw64
- `.runs[2].ioReadBlocks`: io-unavailable-mingw64
- `.runs[2].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[2].volCtxSwitches`: io-unavailable-mingw64
- `.runs[2].invCtxSwitches`: io-unavailable-mingw64
- `.runs[3].ioReadBlocks`: io-unavailable-mingw64
- `.runs[3].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[3].volCtxSwitches`: io-unavailable-mingw64
- `.runs[3].invCtxSwitches`: io-unavailable-mingw64
- `.runs[4].ioReadBlocks`: io-unavailable-mingw64
- `.runs[4].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[4].volCtxSwitches`: io-unavailable-mingw64
- `.runs[4].invCtxSwitches`: io-unavailable-mingw64
- `.runs[5].ioReadBlocks`: io-unavailable-mingw64
- `.runs[5].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[5].volCtxSwitches`: io-unavailable-mingw64
- `.runs[5].invCtxSwitches`: io-unavailable-mingw64
- `.runs[6].ioReadBlocks`: io-unavailable-mingw64
- `.runs[6].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[6].volCtxSwitches`: io-unavailable-mingw64
- `.runs[6].invCtxSwitches`: io-unavailable-mingw64
- `.runs[7].ioReadBlocks`: io-unavailable-mingw64
- `.runs[7].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[7].volCtxSwitches`: io-unavailable-mingw64
- `.runs[7].invCtxSwitches`: io-unavailable-mingw64
- `.runs[8].ioReadBlocks`: io-unavailable-mingw64
- `.runs[8].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[8].volCtxSwitches`: io-unavailable-mingw64
- `.runs[8].invCtxSwitches`: io-unavailable-mingw64
- `.runs[9].ioReadBlocks`: io-unavailable-mingw64
- `.runs[9].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[9].volCtxSwitches`: io-unavailable-mingw64
- `.runs[9].invCtxSwitches`: io-unavailable-mingw64
- `.runs[10].ioReadBlocks`: io-unavailable-mingw64
- `.runs[10].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[10].volCtxSwitches`: io-unavailable-mingw64
- `.runs[10].invCtxSwitches`: io-unavailable-mingw64
- `.runs[11].ioReadBlocks`: io-unavailable-mingw64
- `.runs[11].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[11].volCtxSwitches`: io-unavailable-mingw64
- `.runs[11].invCtxSwitches`: io-unavailable-mingw64
- `.runs[12].ioReadBlocks`: io-unavailable-mingw64
- `.runs[12].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[12].volCtxSwitches`: io-unavailable-mingw64
- `.runs[12].invCtxSwitches`: io-unavailable-mingw64
- `.runs[13].ioReadBlocks`: io-unavailable-mingw64
- `.runs[13].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[13].volCtxSwitches`: io-unavailable-mingw64
- `.runs[13].invCtxSwitches`: io-unavailable-mingw64
- `.runs[14].ioReadBlocks`: io-unavailable-mingw64
- `.runs[14].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[14].volCtxSwitches`: io-unavailable-mingw64
- `.runs[14].invCtxSwitches`: io-unavailable-mingw64
- `.runs[15].ioReadBlocks`: io-unavailable-mingw64
- `.runs[15].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[15].volCtxSwitches`: io-unavailable-mingw64
- `.runs[15].invCtxSwitches`: io-unavailable-mingw64
- `.runs[16].ioReadBlocks`: io-unavailable-mingw64
- `.runs[16].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[16].volCtxSwitches`: io-unavailable-mingw64
- `.runs[16].invCtxSwitches`: io-unavailable-mingw64
- `.runs[17].ioReadBlocks`: io-unavailable-mingw64
- `.runs[17].ioWriteBlocks`: io-unavailable-mingw64
- `.runs[17].volCtxSwitches`: io-unavailable-mingw64
- `.runs[17].invCtxSwitches`: io-unavailable-mingw64
- `.exeClasses[0].totalMs`: exit-trap-owned
- `.exeClasses[0].meanMs`: exit-trap-owned
- `.exeClasses[6].totalMs`: exit-trap-owned
- `.exeClasses[6].meanMs`: exit-trap-owned
- `.exeClasses[12].totalMs`: exit-trap-owned
- `.exeClasses[12].meanMs`: exit-trap-owned
- `.exeClasses`: uncounted: exec <cmd>, calls by absolute path, command <name>, env -i, xargs/timeout/find -exec children and non-bash children
- `.runs[].waitMs`: estimate: wall - user - sys, floor 0

<!-- Everything above is generated by `spawn-profile.sh report` and left unchanged; the sections below are written by hand. -->

## Linux platform

No Linux results. The only Linux host available, WSL2 Ubuntu (kernel 6.18, bash 5.3.9, git present), has no `jq`, which the measured tests and the Herdr scripts require. Installing it is a system change outside this measurement. Every file × exe class therefore has `gap: linux-host-unavailable` for Linux. The same 18 entries (3 files × 6 classes: bash, coreutils, git, herdr, jq, sleep) are appended to `.gaps` in `spawn-profile.json`, with the reason `linux-host-unavailable`:

| platform | file | class | starts | total ms |
|---|---|---|---|---|
| linux | plugins/issue-workflow/tests/test-herdr-workflow.sh | bash, coreutils, git, herdr, jq, sleep | gap: linux-host-unavailable | gap: linux-host-unavailable |
| linux | plugins/issue-workflow/tests/test-herdr-agent.sh | bash, coreutils, git, herdr, jq, sleep | gap: linux-host-unavailable | gap: linux-host-unavailable |
| linux | plugins/issue-workflow/tests/test-herdr-answer.sh | bash, coreutils, git, herdr, jq, sleep | gap: linux-host-unavailable | gap: linux-host-unavailable |

## Reproduce

Run from a clean checkout of the measured HEAD `2b5a9f25f06d96160cf86895a4950280c8da5783`, with no other suite running. On Windows keep `--out` short: under a long TMPDIR path the tests' git repositories fail with `Filename too long` (exit 128). The measured run used `C:/s333`, outside the repository.

```bash
bash plugins/issue-workflow/scripts/run-quiet.sh <logs>/spawn-profile-run.log \
  bash plugins/issue-workflow/tests/timing/spawn-profile.sh run --out C:/s333 --runs 3 --variant both \
  plugins/issue-workflow/tests/test-herdr-workflow.sh plugins/issue-workflow/tests/test-herdr-agent.sh plugins/issue-workflow/tests/test-herdr-answer.sh
bash plugins/issue-workflow/tests/timing/spawn-profile.sh report --in C:/s333 \
  --json plugins/issue-workflow/timing/spawn-profile.json --md plugins/issue-workflow/timing/spawn-profile.md
jq '.gaps += [.exeClasses | map({file, class}) | unique[] | {path: ".exeClasses[platform=linux,file=\(.file),class=\(.class)]", reason: "linux-host-unavailable"}]' \
  plugins/issue-workflow/timing/spawn-profile.json > spawn-profile.json.tmp && mv spawn-profile.json.tmp plugins/issue-workflow/timing/spawn-profile.json
```

The run interleaves B1 P1 B2 P2 B3 P3 per file and took 2026-11-07T18:56:25Z to 2026-11-08T00:15:46Z (about 5 h 20 min). Raw logs and the run directory stay outside the repository.

## Evidence separation

- These profiler runs are measurement data only. They are not PASS, acceptance or CI evidence for any test; the suite gate and CI stay the only pass/fail evidence.
- Instrumentation cost compares baseline and profiled runs of the same file on the same host in the same interleaved window (`same host = true`). That delta is the cost of the hook (`instrumentation`), not a speedup.
- No cross-host speedup is claimed. The medians here are not comparable with `profile-132.md` or other hosts: the load average at the start was 20.31 because other work-package agents ran focused tests on the same 8-CPU host, and the baseline medians are 1.05x (answer), 1.28x (workflow) and 2.96x (agent) the latest `profile-132.md` Windows medians. Use the counts and the relative ranking, not the absolute ms, as input for optimization.
- All ms in the hotspot ranking and in the candidates below are profiled-run values: totals over the 9 profiled runs (3 files × 3 runs), including hook overhead.

## Optimization candidates

Ranked by total ms in the hotspot ranking (profiled-run values, summed over all 9 profiled runs). Each callsite exists at the measured HEAD.

1. `plugins/issue-workflow/scripts/herdr.sh:96 require_jq` — exe `jq` (`jq --version` probe on every wrapper call), 8697 starts, 429638 ms. Probe once per process tree (e.g. an exported marker variable) instead of on every `herdr.sh` invocation. Target: ISSUE-178; the evaluate-once-and-reuse pattern also applies to ISSUE-179.
2. `plugins/issue-workflow/scripts/herdr.sh:168 cmd_call` — exe `jq` (`jq -s -r` on each call's output), 7470 starts, 374749 ms. Merge with the other per-call jq/cat steps (rank 7, `herdr.sh:191 cmd_call`, `cat`, 6384 starts, 183285 ms) into one jq pass. Target: ISSUE-178.
3. `plugins/issue-workflow/scripts/herdr.sh:139 cmd_call` — exe `mktemp` (`mktemp -d` per call), 7605 starts, 263906 ms; together with the EXIT-trap `rm` (`herdr.sh:1 main`, 6333 starts, 193656 ms). Reuse one call directory per process or use a bash-only unique name. Target: ISSUE-178.
4. `plugins/issue-workflow/scripts/herdr.sh:58 main` — exe `dirname` (`script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"`), 6522 starts, 227035 ms. Replace it with the parameter expansion `${BASH_SOURCE[0]%/*}`, which starts no process. Target: ISSUE-178.
5. `plugins/issue-workflow/scripts/herdr-agent.sh:456 load_record_fields` — exe `jq`, 3813 starts, 201716 ms; plus `plugins/issue-workflow/scripts/herdr-agent.sh:479 update_record` (`jq` + `tr` and `mv` at :480, 1812 starts each, 325192 ms together). Read and update the record with fewer jq runs, and drop the `tr -d '\r'` pipe stage. Target: ISSUE-178.
6. `plugins/issue-workflow/scripts/herdr-context.sh:123 main` — exe `jq` (`jq --version` probe), 1752 starts, 87648 ms. Same one-time probe as candidate 1. Target: ISSUE-178 / ISSUE-179.

## Unchanged tests

- Measured HEAD `2b5a9f25f06d96160cf86895a4950280c8da5783`, tree `6764677098deb64a1d4e230e58c0ca02fc11585f`. `meta.json` recorded `worktreeClean: true`, and HEAD and tree equal the measured ones.
- Test file hashes (`git hash-object` of the working file = blob at HEAD = `testSha` of every run):
  - `plugins/issue-workflow/tests/test-herdr-workflow.sh` `971e02789da0daeae68c4b38cd6c3d4a952c96dc`
  - `plugins/issue-workflow/tests/test-herdr-agent.sh` `558221381db7c601d082450890b354068081a76f`
  - `plugins/issue-workflow/tests/test-herdr-answer.sh` `bf982a1713b3482223bdf4bef36ead14abddd5a4`
- `plugins/issue-workflow/tests/fakes` tree `9e9262fc8198da6c6caa37516f4139587bfd616c`. `git diff --stat 2b5a9f25f06d96160cf86895a4950280c8da5783 -- plugins/issue-workflow/tests/test-herdr-*.sh plugins/issue-workflow/tests/fakes` is empty.
- Per file and variant, every one of the 3 baseline and 3 profiled runs has `exit=0 marker=true logLines=1` (the `checks passed` marker), identical between the variants. No fixture or assertion was changed.
