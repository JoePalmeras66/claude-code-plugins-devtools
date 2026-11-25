# Epic #331 – verifier shell acceleration traceability (ISSUE-173)

## Children

States are as of 2026-11-25.

| Number | ISSUE id | Title | State |
|---|---|---|---|
| #335 | ISSUE-177 | WSL2/Linux-Run des Verifiers mit identischem Checkout sicher pilotieren und benchmarken | CLOSED |
| #336 | ISSUE-178 | Gemessene Herdr-E2E-Prozessspawn-Hotspots ohne Assertion-Verlust optimieren | CLOSED |
| #337 | ISSUE-179 | Selektive Verifier-Tasks mit einmaliger Inventar-Auswertung erzeugen | CLOSED |
| #338 | ISSUE-180 | Parallel-Gate-Workerlimits und Laufzeit-bewusste Testreihenfolge sicher erproben | CLOSED |
| #339 | ISSUE-181 | Verifier-Shell-Beschleunigung E2E benchmarken, regressionssicher pilotieren und ausrollen | CLOSED |

Related, closed: #401 (follow-up: selective verifier tasks in WSL2, [`wsl-tasks-401.md`](wsl-tasks-401.md)) and #394 (ISSUE-211, complete verification gate in WSL2 Ubuntu, `scripts/wsl-gate.sh`).

Referenced, not changed: #116 (parent epic, wall-clock reduction, [`epic-116.md`](epic-116.md)), #117, #132, #156, #206 (epic, change-impact test selection, [`epic-206.md`](epic-206.md)) and #123 (benchmarks, [`benchmark.md`](benchmark.md)). ISSUE-172 is the issue-numbering id of the spawn hotspot base ([`spawn-profile.md`](spawn-profile.md)), not GitHub #172.

## Acceptance criteria

| Criterion | Delivered by | Mechanism | Evidence (archived report / test) | Status |
|---|---|---|---|---|
| AC-1 Jede Optimierung hat eine archivierte Before/After-Baseline mit Plattform, Commit-/Tree-/Konfigurations-Fingerprint, Testliste, Testresultaten und mindestens drei Läufen je Variante. | #335, #336, #338, #339, #401 | Every child report records platform, HEAD/tree/config fingerprint, test list, per-run results and 3 runs per variant: [`linux-pilot.md`](linux-pilot.md), [`spawn-hotspots-178.md`](spawn-hotspots-178.md), [`parallel-gate-sweep.md`](parallel-gate-sweep.md), [`verifier-e2e-339.md`](verifier-e2e-339.md), [`wsl-tasks-401.md`](wsl-tasks-401.md). The #339 and #338 numbers are recomputed from their raw JSON. #337 ([`selective-tasks-jq.md`](selective-tasks-jq.md)) is a deterministic jq-start count (451 → 1 at 75 selected tests, `JQ_STARTS_NEW_MAX: 1`), not a timing baseline; its ms values come from a single run and are informational only. | `tests/timing/verifier-e2e-check.sh`, `tests/timing/parallel-gate-sweep-check.sh`, `tests/test-verifier-e2e.sh`, `tests/test-spawn-profile.sh`, `tests/test-selective-tasks.sh` | met |
| AC-2 Bei identischen Inputs sind Acceptance-/Security-/Testintegritäts-/Regression-Coverage und PASS/FAIL/BLOCKED vor und nach Optimierung gleich; ein nicht ausgeführter Test wird nie als PASS behandelt. | #335, #336, #339 | The #339 `## Parity` table (same test list, fingerprint, verdict, task results, assertions and coverage, all `true`); the #335 parity matrix; the #336 unchanged test blobs (`git rev-parse <commit>:<path>` equal before and after). A `NOT_RUN` task is never PASS; fewer than 3 runs is `insufficient` (exit 3) and fingerprint/HEAD drift exits 2. | `tests/test-verifier-e2e.sh`, `tests/test-verify-tasks-fail-fast.sh`, `tests/test-linux-pilot.sh` | met |
| AC-3 Ein gemessener Plattform-/Prozess-/Scheduler-Vergleich entscheidet nachvollziehbar, welche Optimierungen übernommen werden; nicht verfügbare OS-Metriken bleiben als nicht verfügbar markiert. | #338, #339, #336 | [`verifier-e2e-339.md`](verifier-e2e-339.md) ends with `DECISION_WINDOWS: keep opt-in`, `DECISION_LINUX_PILOT: keep opt-in` and `DECISION_SHELL_SCHEDULER: refuted`, each with its reason; the #338 findings record the jobs/order sweep without changing a default. Metrics that were not collected stay `unavailable` (`childProcesses` in #339, block I/O and context switches in #336), never zero. | `tests/test-verifier-e2e.sh`, `tests/timing/verifier-e2e-check.sh`, `tests/test-gate-docs.sh` | met |
| AC-4 Ein Opt-in-Pilot mit dokumentiertem Rollback zeigt eine messbare Reduktion des Verifier-Kritischen-Pfads oder dokumentiert eine falsifizierte Hypothese und den verbleibenden Engpass; ungeprüfte Speedups gelten nicht als Ergebnis. | #335, #339, #401 | The #335 pilot (opt-in via `CLAUDE_ISSUE_LINUX_PILOT=on`, `## Rollback`) measured a 92.18 % median reduction on WSL2 (Windows 1,624,592 ms vs Linux 127,061 ms, 3 runs each); #401 measured native 1992 s vs require-wsl 248 s (median) for a Herdr-heavy selection. In #339 `HYPOTHESIS full-gate/lpt6: refuted` and the other three hypotheses are `inconclusive`; every flag stays opt-in and its `## Rollback` is to unset it. The remaining bottleneck is process spawning on Windows Git Bash (#338 findings, #336 hotspots). Sum-only task gains are rejected as results. | `tests/test-verifier-e2e.sh`, `tests/test-linux-pilot.sh`, `tests/test-verify-tasks-wsl.sh` | met |
| AC-5 `develop`-Integration und `master`-Release behalten ihre bisherigen fail-closed Full-Gate-/HEAD-/Tree-Evidence-Regeln; kein Cross-OS-Runner erzeugt ohne gültige Bindung autoritative Evidence. | #335, #339, #394 | `scripts/full-gate-policy.sh` keeps the full-gate decision bound to HEAD and tree; the Linux pilot writes `evidenceAuthority` `none` and grants no cross-OS evidence authorization; `scripts/wsl-gate.sh` runs on a snapshot of the working tree and falls back to the native gate; the #339 harness output has no evidence authority. CI (`required`) runs on PRs into `master`. | `tests/test-full-gate-policy.sh`, `tests/test-wsl-gate.sh`, `tests/test-linux-pilot.sh`, `tests/test-selective-verifier-contract.sh` | met |

## Verification items

| Item | Issue checkbox | Evidence (test / check) |
|---|---|---|
| T-1 | Identische Fixture-Testmatrix auf Windows, Linux/WSL2 (wo verfügbar) mit negativen HEAD-/Worktree-Drift-Fällen und dokumentiertem Fallback. | `tests/test-linux-pilot.sh` (stale/drift negatives), `tests/test-wsl-gate.sh` (native fallback), `tests/test-verify-tasks-wsl.sh` |
| T-2 | A/B-Profile mit mindestens drei Läufen je Variante und kontrollierten Worker-Limits; p95 und Streuung im Report kenntlich. | [`parallel-gate-sweep.md`](parallel-gate-sweep.md) (jobs 2/4/6/8, `tests/timing/parallel-gate-sweep-check.sh`), [`verifier-e2e-339.md`](verifier-e2e-339.md) (p95 and spread columns, `tests/timing/verifier-e2e-check.sh`), `tests/test-verifier-e2e.sh` (`insufficient` exit 3), `tests/test-parallel-gate.sh` |
| T-3 | Contract-/Security-Tests für Serial-only, Mutates, Task-Dependencies, Selection Unknown, Browser und Gate-Entscheidungen. | `tests/test-parallel-gate.sh`, `tests/test-selective-tasks.sh`, `tests/test-verify-tasks-contract.sh`, `tests/test-selective-verifier-contract.sh`, `tests/test-verify-tasks.sh`, `tests/test-full-gate-policy.sh` |
| T-4 | Alle hinzugefügten oder geänderten Tests bestehen. | `tests/test-gate-docs.sh` (pins this document), `tests/test-plugin-version-bump.sh`, `tests/test-issue-workflow.sh` |
| T-5 | Alle bestehenden relevanten Tests bestehen. | The tests named in the acceptance criteria above and in T-1 to T-3. |
| T-6 | `for t in plugins/issue-workflow/tests/test-*.sh; do bash "$t" || exit 1; done` endet mit Exit-Code 0. | The complete verification gate, run by the acceptance-verifier only (`scripts/wsl-gate.sh` with the native `parallel-gate.sh` fallback). |
| T-7 | Alle für den Merge erforderlichen GitHub-Checks sind grün. | The aggregate CI check `required` (`.github/scripts/ci-required.sh`) on the exact PR HEAD. |

## Safety invariants

- A `NOT_RUN` or not-selected test is never reported as PASS.
- Every acceptance criterion and every `ALWAYS-` check runs on every attempt.
- A comparison with fewer than 3 runs per variant or with fingerprint/HEAD drift is refused, not reported.
- Unmeasured OS metrics stay `unavailable`, never zero; unverified or sum-only speedups do not count.
- No flag default changed: the Linux pilot, shared evidence, fail-fast, lpt order and the WSL task platform stay opt-in, and the rollback is to unset the flag.
- No cross-OS runner creates authoritative evidence; the full gate stays bound to HEAD and tree.
- Implementer and fixer run focused tests only; only the acceptance-verifier runs the complete gate.

## Open items

- None blocking for this epic.
- Not measured: no multi-hour full-suite A/B was run for #339 (its 11-file subset bounds every claim); WSL2/Linux was not measured for #336; the #337 jq timing is a single run (only the jq-start count is an invariant).
