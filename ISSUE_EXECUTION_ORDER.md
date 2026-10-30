# Execution order of open issues — performance-first

Updated: **2026-10-29**. Source: [open GitHub issues](https://github.com/JoePalmeras66/claude-code-plugins-devtools/issues?q=is%3Aissue+is%3Aopen). Optimize **end-to-end issue → integration → release wall-clock**, not issue priority labels or individual test runtimes. This queue is a **recommendation**, not measured speedup or automatic issue scheduling.

## Highest-return execution lane

| Rank | Issue(s) | Why / start conditions |
| --- | --- | --- |
| 1 | [#281](../issues/281) inventory coverage | Unlocks reliable focused tests in this repository. Infrastructure #207–#211 is closed; mapping is the practical remaining blocker. |
| 2 | [#286](../issues/286) branch-aware verifier/merge policy | Build and test alongside inventory. Prevent duplicate per-issue full regressions but keep mandatory focused, acceptance and security evidence. Existing ISSUE-122 is closed. |
| 3 | [#282](../issues/282) shadow → active | **After #281** and successful real full-suite shadow comparisons; rollback to shadow on false negatives or incomplete mappings. |
| 4 | [#284](../issues/284) branch/default migration preparation | Audit and prepare deterministic issue→develop and release→master bases now; **do not switch GitHub default** until policies, CI and E2E validation succeed. |
| 5 | [#244](../issues/244) restore GitHub Actions | Externally dependent on spending/billing resolution. Track as a critical unblocker, not a task that software changes alone can finish. |
| 6 | [#285](../issues/285) release-only CI and branch protection | Requires #244 for live activation; implement/test configuration early. Gate only valid develop→master release PR, on exact merge candidate, fail closed. |
| 7 | [#287](../issues/287) branch/release E2E and controlled rollout | Finish after #281/#282/#284/#285/#286 plus restored CI. Assert no Actions test pipeline for develop PRs or pushes, one full required release gate, no bypass. Only then switch default to develop. |
| 8 | [#202](../issues/202) queue/barrier timing | Run **in parallel from day one** to locate the actual coordination bottleneck, reusing the established #123 performance harness. |
| 9 | [#150](../issues/150) (ISSUE-083) → [#151](../issues/151) (ISSUE-084) | Attempt fencing and resumable ledger; prerequisites to async scheduling and event-driven verifier. Parent #149 (ISSUE-082) remains open but is tracking, not itself executable child work. |
| 10 | [#152](../issues/152) (085) → [#156](../issues/156) (089), and [#153](../issues/153) (086) → [#154](../issues/154) (087) | Objective progress/stall detection, bounded recovery and event-driven tests. #156 requires #150/#151/#152. |
| 11 | [#203](../issues/203) (115) + [#204](../issues/204) (116) → [#205](../issues/205) (117) | After #202 and required runtime fencing/ledger and existing package ownership contracts. Pilot dependency-aware scheduling and eliminate redundant Herdr observations, then benchmark/roll out. |
| 12 | [#164](../issues/164) (091), [#191](../issues/191) (107), [#197](../issues/197) (110) | Measure remaining planner and full-gate cost / establish baseline-relative bounds before further tuning. |

**Important:** these ranks express likely *leverage*, not precise benchmarked ROI or an unconditional serial execution order. Prioritize **ready issues** by (measured time saved per run × run frequency × reachable downstream impact) / implementation risk and effort. There are no verified quantitative gains yet. Do not claim that shifting full-gate verification to release preserves exactly the same detection latency: regressions may be caught later. Keep all mandatory checks and an explicit release-blocking full gate.

## Execution concurrency and blockers

- **Lane A — biggest recurring verification win:** #281 → #282; #286 and preparatory #284 in parallel; #244 is an external gate → #285 → #287 → finish #284 default-branch migration. Track [#206](../issues/206) (ISSUE-118) and [#283](../issues/283) as epics. Never disable required checks merely to achieve speed.
- **Lane B — agent/scheduler wall-clock:** #202 alongside #150 → #151 → #152; then #156 and #203/#204 → #205; #153 → #154 in parallel after its prerequisites. Track #201 as the performance epic.
- **Lane C — emergency and usability:** [#259](../issues/259) temporary selective-local gate is opt-in and **does not authorize unattended/AUTO merges**; [#254](../issues/254), [#255](../issues/255), [#198](../issues/198), [#195](../issues/195), [#196](../issues/196), [#280](../issues/280) are pull-forward fixes only when the exact defect blocks throughput. #259 is not the permanent selector. [#239](../issues/239)/[#240](../issues/240) real browser verification require a connected environment; [#241](../issues/241)/[#242](../issues/242) CI-only cases wait on #244.
- **Lane D — token overhead:** [#108](../issues/108) (052) → [#109](../issues/109) (053) → [#110](../issues/110) (054), plus [#112](../issues/112) (056) after #108 → [#131](../issues/131) (068). Follow remaining modernization [#111](../issues/111), [#113](../issues/113), [#114](../issues/114), [#115](../issues/115) as dependencies allow.
- **Lane E — portability/governance:** [#167](../issues/167), [#172](../issues/172), [#173](../issues/173) → [#174](../issues/174); [#138](../issues/138) → [#139](../issues/139) → [#140](../issues/140) → [#141](../issues/141)/[#142](../issues/142) → [#143](../issues/143)/[#144](../issues/144) → [#146](../issues/146), with [#145](../issues/145) on its own dependencies. Follow exact issue dependency metadata. Parent epics aren't a blocker.
- **Separate product/feature lane, not core workflow performance:** Gitea [#273](../issues/273) → [#274](../issues/274) → [#275](../issues/275) → [#276](../issues/276) → [#277](../issues/277) → [#278](../issues/278); REA research-to-issue [#220](../issues/220) onward through [#235](../issues/235) following its dependency graph. Track associated epics [#272](../issues/272), [#215](../issues/215)–[#219](../issues/219). [#267](../issues/267) is policy/attribution, not measured performance improvement.

## Measurement and safety requirements

1. Benchmark on comparable fixed workloads, record **end-to-end median/p95, verifier time, CI duration, full-gate frequency per release, selected test count/coverage, false negatives, agent queue/barrier idle time, Herdr calls/waits, token preload and rollback rate**.
2. Compare *both* per-issue latency and **cumulative time per release**. The new develop→master approach may batch full gates rather than reduce their runtime; state savings only after measured evidence.
3. Keep selected/not-selected/reused evidence distinct, exact HEAD/merge-candidate and config/dependency fingerprints, always-on acceptance/security checks, risk-based fallback, independent verifier authority, safe ownership and attempt fencing.
4. No release merge without valid required full CI check. CI-spending-limit #244 is an external blocker; do not treat skipped/absent CI as a pass.
5. Refresh the ready queue when an issue closes, a dependency changes or benchmarks identify a different dominant bottleneck. **Do not reopen or alter closed issues** simply to implement this plan.
