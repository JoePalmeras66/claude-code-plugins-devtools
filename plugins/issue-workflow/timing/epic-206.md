# Epic #206 – change-impact test selection traceability (ISSUE-118)

## Children

States are as of 2026-11-02.

| Number | ISSUE id | Title | State |
|---|---|---|---|
| #207 | ISSUE-119 | Deterministisches Testinventar und Domain-/Dependency-Contract definieren | CLOSED |
| #208 | ISSUE-120 | Erstlauf-fähigen Change-Impact-Selector implementieren | CLOSED |
| #209 | ISSUE-121 | Acceptance-Verifier und Task-Runner an selektive Testpläne anbinden | CLOSED |
| #210 | ISSUE-122 | Risikobasierte Full-Gate- und CI-Policy mit HEAD-Bindung einführen | CLOSED |
| #211 | ISSUE-123 | Shadow-Modus, Multi-Stack-Evals und Performance-Nachweis | CLOSED |
| #281 | – | Testinventar für issue-workflow vollständig abbilden und Impact-Abdeckung nachweisen | CLOSED |
| #282 | – | Selektive Tests für issue-workflow kontrolliert von shadow auf active umstellen | CLOSED |

Referenced, not changed: #116 (epic, wall-clock reduction, [`epic-116.md`](epic-116.md)), #120 (evidence reuse), #123 (benchmarks), #167, #169, #171 (stack neutrality, runner capability contract, multi-stack fixtures), #244 (CI reactivated), #191 (full-gate timing) and #259 (open, separate: temporary selective local verification while CI is unavailable).

## Acceptance criteria

| Criterion | Delivered by | Mechanism | Evidence (test) | Status |
|---|---|---|---|---|
| AC-1 Deterministische Testselektion für ersten Lauf plus Fix-Versuche mit unverändertem Safety-Vertrag. | #208, #209, #120 | `scripts/change-impact.sh select` selects tests for the first run from the diff (including unstaged, untracked, renamed and deleted paths); `scripts/selective-tasks.sh` turns the selection into verifier tasks; `scripts/evidence-impact.sh` limits fix attempts to invalidated evidence. | `tests/test-change-impact.sh`, `tests/test-selective-tasks.sh`, `tests/test-evidence-impact.sh` | met |
| AC-2 Cross-Domain- und Unknown-Fälle werden sicher eskaliert. | #207, #208 | `scripts/test-inventory.sh` reports inventory diagnostics; unmapped, shared or cross-domain paths widen the selection to the consumers or to `SELECTION=all`. | `tests/test-test-inventory.sh`, `tests/test-change-impact.sh`, `tests/test-repo-shadow.sh` | met |
| AC-3 Kein schwächerer Full-/Required-Gate-, Security- oder Merge-Vertrag. | #210, #209 | `scripts/full-gate-policy.sh` binds the full-gate decision to the HEAD; `ALWAYS-` tasks run on every attempt; `scripts/hooks/deny-full-gate.sh` keeps implementer and fixer on focused tests. | `tests/test-full-gate-policy.sh`, `tests/test-selective-verifier-contract.sh`, `tests/test-verify-tasks-contract.sh`, `tests/test-permissions.sh` | met |
| AC-4 Validierung in mehreren Stacks, Shadow-Modus, nachvollziehbare Coverage- und Performance-Messungen. | #211, #281, #282 | `tests/fixtures/stacks/` and `tests/timing/selective-eval.sh` evaluate several stacks; `scripts/selective-shadow.sh` runs the shadow mode; `tests/inventory/test-inventory.json` covers the repository; [`selective-active.md`](selective-active.md) records the activation evidence and the median/p95 measurement protocol. | `tests/test-selective-eval.sh`, `tests/test-selective-shadow.sh`, `tests/test-repo-test-inventory.sh` | met |
| AC-5 Alle Child-Issues abgeschlossen; keine Modifikation bereits geschlossener Issues. | #207–#211, #281, #282 | All children are `CLOSED` (table above, checked with `gh issue view`); this traceability change edits, comments on and labels no closed issue. | `tests/test-gate-docs.sh` | met |

Shadow-mode details: [`selective-shadow.md`](selective-shadow.md).

## Safety invariants

- A `not_selected` test is never reported as PASS.
- Every acceptance criterion and every `ALWAYS-` check runs on every attempt.
- Unknown, unmapped or ambiguous changes fall back conservatively to a wider selection or to the full suite.
- Implementer and fixer run focused tests only; only the acceptance-verifier runs the complete gate.
- The required gate on the exact PR HEAD is unchanged; CI is active again since #244.

## Open items

- None blocking for this epic.
- #259 stays a separate open issue.
