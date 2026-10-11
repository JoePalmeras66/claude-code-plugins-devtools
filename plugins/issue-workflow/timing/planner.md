# Planner wall-clock (issue #121)

Measures whether the repository inventory (`scripts/repo-inventory.sh`, passed to `issue-planner` as `INVENTORY`) lowers the median planner wall-clock. The tool is [`planner-timing.sh`](../tests/timing/planner-timing.sh): it reads `timings.planning.durationMs` of each `workflow-summary.json` (only a planning phase in state `finished` counts) and prints the median per set; `--compare` prints `deltaMs = after.medianMs - before.medianMs` and `deltaPct`. A negative delta means the planner got faster.

## Protocol

1. **Same host, same session.** Record the machine (OS, CPU, shell, `jq` version) once; run every before and after run on it. Numbers are not transferable across hosts.
2. **Same issue set.** Pick at least three comparable issues (similar size and scope) and plan each of them once in `before` and once in `after`. Use the same Herdr profile for `issue-planner` in both sets.
3. **`before`** = the HEAD before this change (no `repo-inventory.sh`, no `INVENTORY` input). **`after`** = the HEAD with the inventory. Record both commit SHAs below.
4. Run `/issue-workflow:develop-issue <n> mode=APPROVE` per issue and stop after the plan (the planning phase must be `finished`). After each run copy its `.claude/worktrees/workflow/issue-<n>/workflow-summary.json` locally to `plugins/issue-workflow/timing/planner-before/<n>.json` or `plugins/issue-workflow/timing/planner-after/<n>.json`. These copies are raw measurement inputs and are not committed.
5. In the `after` set, note per run whether the inventory was reused: a reused inventory is visible as `inventory: reused` in the summary (`jq -r .inventory <file>`), a fresh build as `inventory: built`, a failed one as `inventory: unavailable`. Report the counts; a run with `unavailable` measured the old path and should be repeated.
6. Compare from the repository root:

   ```bash
   bash plugins/issue-workflow/tests/timing/planner-timing.sh --compare \
     plugins/issue-workflow/timing/planner-before plugins/issue-workflow/timing/planner-after
   ```

   Exit 3 (`too_few_values`) means a set has fewer than three finished planning phases; add runs instead of lowering the threshold.
7. Copy the JSON output verbatim into the table below. The success criterion `deltaMs < 0` is evaluated in the follow-up measurement issue.

Only real `planner-timing.sh --compare` output goes into the table; no value is estimated or extrapolated.

## Results

Status: **pending** — the real before/after measurement (at least three comparable runs per side) is delegated to a follow-up issue; issue #121 only delivers the tool and this protocol.

- Machine: pending
- `before` HEAD: pending
- `after` HEAD: pending
- Issues: pending
- `after` inventory states: reused pending / built pending / unavailable pending

| set | runs | median ms | values ms |
|---|---:|---:|---|
| before | pending | pending | pending |
| after | pending | pending | pending |

| delta ms | delta % |
|---:|---:|
| pending | pending |

Raw `--compare` output:

```json
pending
```
