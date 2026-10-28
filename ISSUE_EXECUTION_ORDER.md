# Execution order for open GitHub issues

Snapshot: 2026-10-27. Source of truth: [open issues](https://github.com/JoePalmeras66/claude-code-plugins-devtools/issues?q=is%3Aissue+is%3Aopen). At this snapshot the repository has **76 open issues**. Primary scheduling goal: minimize **end-to-end issue-workflow wall-clock time** without reducing acceptance coverage, correctness, AUTO safety, provider neutrality, or required CI/security gates.

This is a **dependency-aware execution queue**, not a renumbering of issue priorities. Parent epics are coordination/tracking containers and do not by themselves block executable child work. Within a wave, independent issues may run in parallel only when their concrete dependencies, worktree ownership and integration gates permit it.

## Current critical-path assessment

The earlier performance foundation has materially advanced: ISSUE-061, ISSUE-064, ISSUE-065, ISSUE-066, ISSUE-067, ISSUE-069 and the permanent selective-verification implementation issues ISSUE-119–ISSUE-123 are no longer open. The dominant remaining performance work is therefore:

1. **AUTO/runtime safety needed for deterministic asynchronous execution** — ISSUE-083 → ISSUE-084 → ISSUE-085/086 → ISSUE-087.
2. **Event-driven verifier lifecycle** — ISSUE-089 after ISSUE-083–085.
3. **Package queue/barrier and Herdr handoff idle time** — ISSUE-114 → ISSUE-115/116 → ISSUE-117.
4. **Measurement of remaining planner/full-gate cost** — ISSUE-091 and ISSUE-107.
5. **Token/preload overhead** — ISSUE-052/053/054/056 → ISSUE-068.
6. **CI/browser environment gaps** — ISSUE-146 is externally blocked by GitHub spending/billing; ISSUE-144/145 require a machine with a connected Claude-in-Chrome extension.

## Recommended execution waves

| Wave | GitHub issues (ordered tie-breaker) | Critical outcome / release gate |
| --- | --- | --- |
| **0 — Immediate unblockers / current incidents** | [#259](../issues/259) temporary selective local verification while CI is unavailable; [#254](../issues/254) (ISSUE-150); [#255](../issues/255) (ISSUE-151); [#267](../issues/267) (ISSUE-153) | Keep current development usable while GitHub CI is externally unavailable; eliminate Windows worktree/process-lock failures; fix browser-probe/worktree path defects. #259 is explicitly temporary and must not masquerade as the permanent full-gate contract. |
| **1 — Runtime fencing and persistent state** | [#150](../issues/150) (ISSUE-083) → [#151](../issues/151) (ISSUE-084); in parallel start [#202](../issues/202) (ISSUE-114) | Establish attempt/generation fencing and resumable authoritative state before more asynchronous scheduling. ISSUE-114 can instrument queue/barrier time immediately and should align with the ledger once available. |
| **2 — Deterministic liveness and bounded recovery** | [#152](../issues/152) (ISSUE-085) and [#153](../issues/153) (ISSUE-086) after #151; then [#154](../issues/154) (ISSUE-087) | Replace subjective “still working” semantics with material-progress/STALLED events, bound all recovery loops, then add provider/profile circuit breaking. |
| **3 — Event-driven verifier lifecycle** | [#156](../issues/156) (ISSUE-089) | Highest remaining verifier-runtime optimization: foreground verification lifecycle events and Stop/SubagentStop guards replace Busy-Pane polling on the normal Claude path. Requires ISSUE-083–085. Polling remains only a bounded portability fallback. |
| **4 — Coordination critical path** | [#203](../issues/203) (ISSUE-115) and [#204](../issues/204) (ISSUE-116) after [#202](../issues/202) (ISSUE-114); then [#205](../issues/205) (ISSUE-117) | Remove global package-wave idle time where dependencies permit, and reduce redundant Herdr get/read/wait/handoff work. ISSUE-117 is the E2E proof/rollout gate. Track parent [#201](../issues/201) (ISSUE-113) only as the coordination epic. |
| **5 — Performance measurements / remaining bottleneck proof** | [#164](../issues/164) (ISSUE-091), [#191](../issues/191) (ISSUE-107), then close/refresh tracking in [#116](../issues/116) (ISSUE-060) and [#206](../issues/206) (ISSUE-118) as appropriate | Measure whether planner inventory and parallel Full Gate actually reduce wall-clock on the current host. Do not optimize based on old estimates once these measurements exist. |
| **6 — AUTO end-to-end closure** | [#106](../issues/106) (ISSUE-050) after runtime-safety cases from ISSUE-083–087 are implementable/testable; track [#96](../issues/96) (ISSUE-042) and [#149](../issues/149) (ISSUE-082) as epics | Prove zero user intervention except genuine ACCEPTANCE_UNFULFILLABLE, including zombie-attempt fencing, resume, STALLED, recovery-budget and circuit-breaker cases. |
| **7 — Browser verification path** | [#255](../issues/255) (ISSUE-151) → [#239](../issues/239) (ISSUE-144) → [#240](../issues/240) (ISSUE-145) | First remove probe/path inconsistencies, then prove real Claude-in-Chrome reachability from the Herdr verifier pane, then prove the browser check in a real verifier run with Dev Server + APP_URL. Requires a machine with the extension connected. |
| **8 — CI restoration / authoritative remote gate** | [#244](../issues/244) (ISSUE-146); related CI-only validations [#241](../issues/241) and [#242](../issues/242) | **Externally blocked** until GitHub billing/spending limit is resolved. Once unblocked, reactivate CI, prove the aggregate required gate, then execute pending CI-only portability/authoring validations. Remove the temporary #259 exception after permanent CI/selective-verification policy is authoritative. |
| **9 — Token/preload performance and Anthropic modernization prerequisite path** | [#108](../issues/108) (ISSUE-052) → [#109](../issues/109) (ISSUE-053) → [#110](../issues/110) (ISSUE-054); [#112](../issues/112) (ISSUE-056) may proceed after #108; then [#131](../issues/131) (ISSUE-068) | Unlock the P0 preload-token reduction with only the prerequisite modernization work needed for it. Track [#107](../issues/107) (ISSUE-051) as the parent epic. |
| **10 — Remaining Anthropic modernization** | [#111](../issues/111) (ISSUE-055); [#113](../issues/113) (ISSUE-057); [#114](../issues/114) (ISSUE-058) plus CI-only [#242](../issues/242); then [#115](../issues/115) (ISSUE-059) | Finish authoring/eval modernization after the token-critical path is unlocked. CI-only validation waits for CI restoration where required. |
| **11 — Authoring governance** | [#138](../issues/138) (ISSUE-073) track only; [#139](../issues/139) (074) → [#140](../issues/140) (075) → [#141](../issues/141) (076) / [#142](../issues/142) (077) → [#143](../issues/143) (078) / [#144](../issues/144) (079); [#145](../issues/145) (080); finally [#146](../issues/146) (081) | Enforce the stabilized Anthropic rules mechanically and semantically. Do not pull hard-gate rollout ahead of the eval/modernization prerequisites. |
| **12 — Portability closure** | Track [#167](../issues/167) (ISSUE-092); [#172](../issues/172) (097) and [#173](../issues/173) (098) in parallel where ready; then [#174](../issues/174) (099); CI-only [#241](../issues/241) after CI restoration | Core capability/adapter groundwork is largely complete; finish migration, historical multi-stack regressions and permanent language-neutrality guardrails. |
| **13 — Small orchestration/reliability follow-ups** | [#195](../issues/195) (108), [#196](../issues/196) (109), [#197](../issues/197) (110), [#198](../issues/198) (111), [#199](../issues/199) (112) | Pull individual items forward when they block an active wave. ISSUE-150 is the stronger current fix for real worktree process locks; ISSUE-111 remains the reporting/recovery follow-up. |
| **14 — Independent REA / reverse-engineering product track** | Start with [#220](../issues/220) (128) → [#221](../issues/221) (129); then [#222](../issues/222) (130), [#223](../issues/223) (131), [#224](../issues/224) (132); next [#225](../issues/225) (133) → [#226](../issues/226) (134) → [#227](../issues/227) (135); domain branch [#228](../issues/228) (136) → [#229](../issues/229) (137) → [#230](../issues/230) (138) → [#231](../issues/231) (139); integration [#232](../issues/232) (140) → [#233](../issues/233) (141) / [#234](../issues/234) (142) → [#235](../issues/235) (143) | This is a separate reusable-reverse-engineering product stream. It should not consume the critical issue-workflow performance lane unless capacity is available. Parent epics [#215](../issues/215)/[#216](../issues/216) (both titled ISSUE-124), [#217](../issues/217) (125), [#218](../issues/218) (126), [#219](../issues/219) (127) are tracking containers. |

## Recommended critical-path sequence if performance is the overriding priority

```text
ISSUE-083
  ↓
ISSUE-084
  ├──────────────→ ISSUE-086 → ISSUE-087
  ↓
ISSUE-085
  ↓
ISSUE-089

in parallel:
ISSUE-114
  ├→ ISSUE-115 ─┐
  └→ ISSUE-116 ─┴→ ISSUE-117

measure:
ISSUE-091 + ISSUE-107
```

Practical priority within the ready set:

1. **ISSUE-083** — fencing is the safety prerequisite for fresh restarts and asynchronous coordination.
2. **ISSUE-084** — persistent ledger/checkpoints are the common state foundation.
3. **ISSUE-114** — measure queue/barrier/Herdr idle time immediately; safe to develop alongside the runtime-safety foundation.
4. **ISSUE-085** — deterministic STALLED/material-progress semantics.
5. **ISSUE-089** — event-driven verifier test lifecycle; remove polling from the normal path.
6. **ISSUE-086 / ISSUE-087** — bound recovery and avoid repeatedly selecting unhealthy runtimes.
7. **ISSUE-115 / ISSUE-116** — remove package barriers and redundant Herdr lifecycle calls.
8. **ISSUE-117** — E2E benchmark and controlled activation.
9. **ISSUE-091 / ISSUE-107** — quantify residual planner/full-gate cost and decide the next optimization from data.

## Blocked / environment-dependent lane

- **ISSUE-146 (#244)**: cannot complete until the GitHub Actions spending/billing limitation is resolved.
- **CI-only #241 and #242**: execute after CI is operational.
- **ISSUE-144 (#239) / ISSUE-145 (#240)**: require a host with the Claude-in-Chrome extension connected and usable from the Herdr verifier pane.
- **#259 temporary selective-local verification**: temporary mitigation while CI is unavailable; it must remain explicitly non-authoritative and be removed/migrated once the permanent remote gate is restored.

## Queue policy

1. **Ready before rank.** Start only when all non-epic open predecessors are satisfied. Closed predecessors are existing contracts, not tasks to rerun.
2. **Performance critical path first.** Prefer work that removes recurring verifier/test/Herdr/package-barrier wall-clock over documentation-only or one-time governance work.
3. **Epics coordinate; children implement.** Do not block a child merely because its parent epic remains open.
4. **Measure rather than assume.** Record median/p95, critical path, queue/barrier idle time, test count/coverage, full-gate count, Herdr calls/waits, polling fallbacks and preload tokens where applicable.
5. **Fail closed.** Acceptance criteria, always-security checks, Git ownership, attempt fencing, independent verifier authority, exact-HEAD required CI and safe fallbacks remain mandatory.
6. **Provider and stack neutrality.** Core orchestration must remain language/build-system/provider neutral; stack/provider specifics belong in adapters/configuration.
7. **No duplicate scope.** Reuse existing selective-verification, evidence-impact, parallel runner, runtime ledger, benchmark and multi-stack contracts.
8. **Closed issues stay closed.** New findings from closed work become follow-up issues rather than edits/reopens unless explicitly decided otherwise.
9. **Keep fresh.** Regenerate this queue after material issue closures, new P0 incidents, CI restoration, or benchmark results that change the observed bottleneck.

> GitHub's default issue ordering is not an execution scheduler. This document is the recommended dependency-aware queue for the current repository state; original issue priorities and issue numbers remain unchanged.
