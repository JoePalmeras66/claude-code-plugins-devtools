# Epic #116 – wall-clock reduction traceability (ISSUE-060)

## Children

States are as of 2026-10-17.

| Number | ISSUE id | Title | State |
|---|---|---|---|
| #77 | ISSUE-034 | GitHub-CI ohne Coverage-Verlust parallelisieren und einen stabilen Required-Gate-Job einführen | CLOSED |
| #78 | ISSUE-035 | Acceptance-Verifier vor dem vollständigen Regression-Gate fail-fast machen | CLOSED |
| #80 | ISSUE-037 | Progressive Verification einführen und den vollständigen Regression-Gate nur einmal in PR-CI ausführen | CLOSED |
| #82 | ISSUE-039 | Kleine Pläne anhand des bestehenden FILES-Felds direkt im Single-Mode ausführen | CLOSED |
| #83 | ISSUE-040 | Laufzeiten pro Workflow-Phase im bestehenden workflow-summary.json erfassen | CLOSED |
| #84 | ISSUE-041 | Dev-Server nur für tatsächlich browserpflichtige Acceptance-Kriterien starten | CLOSED |
| #117 | ISSUE-061 | Lokale Full-Gate-Testparallelisierung und pytest-xdist-Capability unterstützen | CLOSED |
| #118 | ISSUE-062 | Implementer und Fixer mechanisch auf fokussierte Tests begrenzen | CLOSED |
| #119 | ISSUE-063 | Langsame E2E-Tests und Timeout-/Real-Wait-Patterns systematisch eliminieren | CLOSED |
| #120 | ISSUE-064 | Delta-aware Reverification mit sicherer Evidence-Wiederverwendung einführen | CLOSED |
| #121 | ISSUE-065 | Planner-Laufzeit durch wiederverwendbares Repository-Inventar und Fast-Path reduzieren | CLOSED |
| #122 | ISSUE-066 | Unabhängige Verifier-/Analysearbeit parallelisieren, ohne Safety-Abhängigkeiten zu verletzen | CLOSED |
| #123 | ISSUE-067 | Performance-Budgets und reproduzierbare Before/After-Benchmarks für Issue-Workflow etablieren | CLOSED |
| #131 | ISSUE-068 | Skill-/Subagent-Preload-Tokenbudget messen und deutlich reduzieren | OPEN |
| #156 | ISSUE-089 | Verifier-Test-Lifecycle eventgetrieben machen und Detached-Shell-Polling aus dem Normalpfad entfernen | OPEN |
| #201 | ISSUE-113 | Orchestrierungs-Leerlauf und Critical-Path-Latenz im Issue-Workflow systematisch reduzieren | OPEN |

## Acceptance criteria

| Criterion | Delivered by | Mechanism | Evidence (test) | Status |
|---|---|---|---|---|
| Der vollständige Regression Gate läuft bei konfiguriertem Remote-CI gemäß ISSUE-037 auf einem erfolgreichen unveränderten PR-HEAD höchstens einmal autoritativ. | #77, #80 | `.github/workflows/ci.yml` aggregates parallel jobs into the single `required` check for the PR HEAD; the local full gate covers CI unavailability. | `tests/test-issue-workflow.sh` | met |
| Implementer und Fixer führen standardmäßig ausschließlich fokussierte Tests aus. | #118 | `scripts/hooks/deny-full-gate.sh` blocks complete and parallel gates for those roles. | `tests/test-permissions.sh` | met |
| Projekte mit parallelisierbarer Testsuite können Testparallelisierung explizit konfigurieren. | #117 | `scripts/parallel-gate.sh` runs the opt-in parallel gate. | `tests/test-parallel-gate.sh` | met |
| Kein Parallelisierungs-, Cache- oder Evidence-Reuse-Pfad überspringt Acceptance Criteria oder Required Tests. | #117, #120, #122 | `scripts/parallel-gate.sh` runs each selected test once; `scripts/evidence-impact.sh` invalidates reused evidence when inputs or HEAD change; `scripts/verify-tasks.sh` preserves safety dependencies. | `tests/test-parallel-gate.sh`, `tests/test-evidence-reuse-contract.sh`, `tests/test-verify-tasks-contract.sh` | met |
| Fix-Loops müssen unveränderte teure Evidenz nicht blind vollständig neu erzeugen. | #120 | `scripts/evidence-impact.sh` reuses evidence only for unchanged inputs and HEAD. | `tests/test-evidence-reuse-contract.sh` | met |
| Lange statische Sleeps/Timeouts werden durch condition-based waits, fakes oder deterministische clocks ersetzt, wo technisch möglich. | #119 | `tests/fakes/clock/sleep` replaces real waits in tests; `timing/profile.md` records the wait inventory and intentional real timing. | `timing/profile.md`, `tests/test-herdr-agent.sh` | met |
| Planner-/Verifier-/Fixer-/CI-Timings sind mit ISSUE-040 messbar. | #83, #123 | `scripts/workflow-summary.sh` records phase durations and counters. | `tests/test-workflow-summary.sh` | met |
| Ein Before/After-Benchmark verwendet dieselben repräsentativen Szenarien und dokumentiert Median sowie p95. | #123 | `tests/timing/workflow-benchmark.sh` reports, compares and trends the S1–S6 scenarios with median and p95; real measurements remain pending. | `tests/test-workflow-benchmark.sh` | tooling met, real runs pending |
| Alle bestehenden Safety-/Regression-Tests bleiben grün. | #77, #78, #80, #117–#123 | The final full gate remains required for the PR HEAD, with local full-gate execution while CI is disabled. | `tests/test-issue-workflow.sh`, `tests/test-gate-docs.sh` | met |

## Performance target

For representative runs with at least one fix loop, the target is a ≥40% reduction in median wall-clock time from a measured baseline, or measured and justified documentation of each remaining dominant critical path. Only fixture data exists: S4 shows −51% on fixtures, not a measurement. Real-run results in [`benchmark.md`](benchmark.md) are pending; real runs pending. No value is inferred from fixtures.

## Open items

- Real before/after runs: follow the [`benchmark.md`](benchmark.md) protocol to establish measured median and p95 values for the same scenarios.
- #131: preload token budget measurement and reduction remain open.
- #156: event-driven verifier test lifecycle and removal of normal-path detached-shell polling remain open.
- #191: measured serial versus parallel full-gate wall-clock results remain open.
- #201 (#202–#205): coordination idle time and critical-path latency remain open in the follow-on epic and its children.

## Safety invariants

- Keine Reduktion fachlicher Acceptance Criteria.
- Kein Entfernen des finalen Full Gates.
- Kein unsicheres Test-Caching über geänderte Inputs oder HEADs hinweg.
- Keine Parallelisierung von Schritten mit echten State-/Safety-Abhängigkeiten nur um Laufzeit zu sparen.

CI was disabled from 2026-10-15 because of the Actions spending limit; the local full gate replaced it as an exception. CI is active again since ISSUE-146 (#244).
