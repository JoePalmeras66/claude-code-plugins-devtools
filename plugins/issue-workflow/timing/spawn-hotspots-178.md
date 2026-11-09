# Spawn hotspots A/B (issue #336)

## Method

`spawn-profile.sh run --runs 3 --variant both` measured the three Herdr test files at base `f7d70cd8933851e31ba19979afde02460d9584c5` and merged `60f26a9e1b1d8cee8a5928e93005673d6b2409ab`. The existing `report --json` and `report --md` outputs in `C:/s336-rep` supplied the run statistics and ranked hotspots; the profiled `.spawn.tsv` files supply call-site totals outside the top 20. Counts and `totalMs` are sums over all nine profiled runs (three runs of each file), the same basis as the hotspot ranking in `spawn-profile.json` and `spawn-profile.md`. Wall times below use the unprofiled **baseline** variant, in milliseconds. With three runs, the reported p95 is the maximum.

Both sides ran **concurrently on the same host in the same time window**, rather than in adjacent windows. Before ran 11:15:27Z–16:30:03Z and after ran 11:15:27Z–15:53:05Z on 2026-11-09 UTC. The recorded load moved from 2.04 to 4.06. Process counts per call site are load independent; elapsed millisecond values on both sides share this load and should be read with that variability in mind. Profiler instrumentation adds time, so profiled call durations and baseline wall times are separate measures.

## Host and inputs

| Side | HEAD | Raw directory | Report inputs | Host / platform | CPUs | Bash / jq / Git | Load start → end | UTC window |
|---|---|---|---|---|---:|---|---|---|
| Before | `f7d70cd8933851e31ba19979afde02460d9584c5` | `C:/s336-before` | `C:/s336-rep/before.json`, `before.md` | JP-Trading-Server / MINGW64_NT-10.0-20348 3.6.7-fb42d713.x86_64 x86_64 | 8 | 5.3.9(1)-release / jq-1.8.2 / git version 2.54.0.windows.1 | 2.04 → 4.06 | 11:15:27Z–16:30:03Z |
| After | `60f26a9e1b1d8cee8a5928e93005673d6b2409ab` | `C:/s336-after` | `C:/s336-rep/after.json`, `after.md` | JP-Trading-Server / MINGW64_NT-10.0-20348 3.6.7-fb42d713.x86_64 x86_64 | 8 | 5.3.9(1)-release / jq-1.8.2 / git version 2.54.0.windows.1 | 2.04 → 4.06 | 11:15:27Z–15:53:05Z |

## Baseline wall time by file

| Test file | Before median / p95 / spread min..max (ms) | After median / p95 / spread min..max (ms) | Median change |
|---|---:|---:|---:|
| `test-herdr-workflow.sh` | 1,127,571 / 1,153,112 / 985,012..1,153,112 | 1,029,004 / 1,038,769 / 881,706..1,038,769 | −98,567 ms |
| `test-herdr-agent.sh` | 1,488,025 / 1,527,052 / 1,397,369..1,527,052 | 1,288,341 / 1,289,010 / 1,263,803..1,289,010 | −199,684 ms |
| `test-herdr-answer.sh` | 327,763 / 350,647 / 320,859..350,647 | 321,418 / 334,223 / 316,489..334,223 | −6,345 ms |

Each after median is below its before maximum. This satisfies the wall-time bound used for the `kept` labels; concurrent load limits causal claims about the size of the speedup.

## Changed call sites

The issue #175 rank, count, and total come from `plugins/issue-workflow/timing/spawn-profile.md` (also `spawn-profile.json`). The A/B totals come from the supplied report hotspot data or the matching raw TSV rows. All totals are milliseconds across nine profiled runs. The call-site line numbers are BEFORE-state anchors at base `f7d70cd`, as named in the plan; the mapping column gives the corresponding AFTER-state (`60f26a9`) trace line when the code moved. A zero means no matching process start was recorded.

| Candidate | Before-state anchor (base `f7d70cd`); function / exe | Issue #175 rank: count / totalMs | Before count / totalMs | After count / totalMs | Trace mapping (before → after-state `60f26a9`) | Decision |
|---:|---|---:|---:|---:|---|---|
| 4 | `herdr.sh:58` `main` / `dirname` | #4: 6,522 / 227,034.593 | 6,522 / 206,803.009 | 0 / 0 | `:58` → removed at `:58` | kept: Bash parameter expansion removed `dirname`. |
| 1 | `herdr.sh:96` `require_jq` / `jq` | #1: 8,697 / 429,638.419 | 8,697 / 444,271.774 | 0 / 0 | `:96` → probe guarded at `:96` | kept: PATH-scoped marker removed repeated version probes. |
| 3 | `herdr.sh:139` `cmd_call` / `mktemp` | #3: 7,605 / 263,905.871 | 7,605 / 250,291.594 | 0 / 0 | `:139` → Bash noclobber block at `:139` | kept: removed `mktemp -d`. |
| 2 | `herdr.sh:188` `cmd_call` / `jq` | #2: 7,470 / 374,748.547 | 7,470 / 385,894.372 | 7,470 / 455,051.971 | `:168` → `:197`; anchor `:188` | kept: unchanged anchor of candidate 2, not a removal target; class-file `cat` at `:191` fell 6,384 → 0. |
| 2 | `herdr.sh:191` `cmd_call` / `cat` | #7: 6,384 / 183,284.920 | 6,384 / 192,744.531 | 0 / 0 | `:191` → Bash reads at `:217` and `:224` | kept: removed `cat` from output paths. |
| 6 | `herdr-agent.sh:431` `main` / `jq` | #16: 1,533 / 74,459.679 | 1,533 / 79,568.996 | 1,533 / 80,408.960 | `:431` → `:432` | kept: exports `IW_HERDR_JQ_CHECKED="$PATH"`; this first check stays once per fresh agent process, while child context probes at `:123` fell 1,752 → 0. |
| 6 | `herdr-context.sh:123` `main` / `jq` | #13: 1,752 / 87,648.249 | 1,752 / 90,988.620 | 0 / 0 | `:123` → guarded at `:123` | kept: marker removed repeated context probes. |
| 5 | `herdr-agent.sh:456` `load_record_fields` / `jq` | #5: 3,813 / 201,716.306 | 3,813 / 206,145.807 | 2,001 / 112,687.594 | `:456` → `:480`; anchor `:456` | kept: update result now supplies fields, removing the reload jq calls. |
| 5 | `herdr-agent.sh:479` `update_record` / `tr` | #11: 1,812 / 105,754.990 | 1,812 / 104,241.924 | 0 / 0 | `:479` → Bash carriage-return handling at `:495` | kept: removed `tr -d '\r'`. |
| 5 | `herdr-agent.sh:480` `update_record` / `mv` | #10: 1,812 / 115,078.006 | 1,812 / 104,549.766 | 1,812 / 106,868.635 | `:480` → `:499` | kept: unchanged anchor of candidate 5, not a removal target; `tr -d '\r'` at `:479` fell 1,812 → 0 and `load_record_fields` jq at `:456` fell 3,813 → 2,001. |
| 5 | `herdr-agent.sh:482` `update_record` / `jq` | #12: 1,812 / 104,358.914 | 1,812 / 108,070.584 | 1,812 / 105,899.033 | `:479` → `:489`; anchor `:482` | kept: unchanged anchor of candidate 5, not a removal target; `tr -d '\r'` at `:479` fell 1,812 → 0 and `load_record_fields` jq at `:456` fell 3,813 → 2,001. |

## Reverted changes

None. No measured change was non-beneficial: every candidate (1-6) lowers process starts at its target call site and no file median regressed beyond the before max; call sites with unchanged counts are anchors of a candidate, not removal targets.

## Unchanged tests

`git rev-parse <commit>:<path>` gives the same blob on both sides for each measured test:

| Test | Before blob = after blob |
|---|---|
| `plugins/issue-workflow/tests/test-herdr-workflow.sh` | `971e02789da0daeae68c4b38cd6c3d4a952c96dc` |
| `plugins/issue-workflow/tests/test-herdr-agent.sh` | `558221381db7c601d082450890b354068081a76f` |
| `plugins/issue-workflow/tests/test-herdr-answer.sh` | `bf982a1713b3482223bdf4bef36ead14abddd5a4` |

For each file, all three baseline and all three profiled runs on both sides recorded `exit=0`, `marker=true`, and `logLines=1`. These fields are identical between sides. The JSON preserves the per-file blob and run fields.

## Measurement gaps

- Linux and WSL2 were not measured. The WSL2 environment lacks `jq` unless it is installed; no Linux or WSL2 result is estimated.
- The MINGW64 profiler reports block I/O and context-switch fields as unavailable. Bash process duration is `exit-trap-owned`; these fields are not used in this A/B comparison.
- The profiler cannot attribute every possible external child (`exec`, absolute-path commands, `env`, `xargs`, and non-Bash children). The table compares instrumented call sites only.

## Evidence separation

Profiler data is measurement evidence, not PASS or acceptance evidence. PASS evidence comes only from the test suite or verifier.

## Reproduce

The following commands describe the supplied measurements and report generation; they were **not rerun** for this report. Run each `run` command at its stated commit in a clean checkout. The two sides in this dataset ran concurrently.

```sh
# At f7d70cd8933851e31ba19979afde02460d9584c5:
bash plugins/issue-workflow/tests/timing/spawn-profile.sh run --out C:/s336-before --runs 3 --variant both plugins/issue-workflow/tests/test-herdr-workflow.sh plugins/issue-workflow/tests/test-herdr-agent.sh plugins/issue-workflow/tests/test-herdr-answer.sh
bash plugins/issue-workflow/tests/timing/spawn-profile.sh report --in C:/s336-before --json C:/s336-rep/before.json --md C:/s336-rep/before.md
# At 60f26a9e1b1d8cee8a5928e93005673d6b2409ab:
bash plugins/issue-workflow/tests/timing/spawn-profile.sh run --out C:/s336-after --runs 3 --variant both plugins/issue-workflow/tests/test-herdr-workflow.sh plugins/issue-workflow/tests/test-herdr-agent.sh plugins/issue-workflow/tests/test-herdr-answer.sh
bash plugins/issue-workflow/tests/timing/spawn-profile.sh report --in C:/s336-after --json C:/s336-rep/after.json --md C:/s336-rep/after.md
git rev-parse f7d70cd8933851e31ba19979afde02460d9584c5:plugins/issue-workflow/tests/test-herdr-agent.sh
git rev-parse 60f26a9e1b1d8cee8a5928e93005673d6b2409ab:plugins/issue-workflow/tests/test-herdr-agent.sh
```
