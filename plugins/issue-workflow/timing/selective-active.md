# Selective tests in this repository: activation evidence (issue #282)

This repository runs the issue-workflow verifier with `CLAUDE_ISSUE_SELECTIVE_MODE=active`
(`.claude/settings.json`) against the project inventory
`plugins/issue-workflow/tests/inventory/test-inventory.json`. This page holds the evidence for that
decision, the reproduction commands, the measurement protocol, the invariants and the rollback.

## Selection evidence (generated, select phase)

The block below is the output of `tests/timing/repo-shadow.sh report --format md` after a fresh
`select` run on the shipped matrix; `tests/test-repo-shadow.sh` fails when it is stale.

<!-- repo-shadow:start -->
| Scenario | Class | Selection | Selected/Total | Reasons | Missing | Oracle misses | Verdict |
|---|---|---|---|---|---|---|---|
| ci-workflow | ci | all | 117/117 | DIAG repo_shared_path,unmapped_path | - | - | PASS |
| config-settings | config | all | 117/117 | DIAG repo_shared_path,unmapped_path | - | - | PASS |
| contracts-issue-planner | contracts | selective | 66/117 | changed contracts; consumers audit,auto-e2e,contract-tests,herdr,herdr-workflow,notification,preflight,queue,scheduler,security,workflow-contract | - | - | PASS |
| cross-domain-herdr-summary | cross-domain | selective | 107/117 | changed herdr,summary; consumers audit,auto-e2e,contract-tests,herdr-workflow,notification,pr,preflight,queue,scheduler,security,selection,timing,workflow-contract | - | - | PASS |
| isolated-atomic-pr | isolated | selective | 52/117 | changed pr; consumers auto-e2e,herdr-workflow,preflight,security,selection,timing,workflow-contract | - | - | PASS |
| isolated-work-packages | isolated | selective | 108/117 | changed planning; consumers audit,auto-e2e,contract-tests,herdr,herdr-workflow,notification,pr,preflight,queue,scheduler,security,selection,timing,workflow-contract | - | - | PASS |
| runner-run-quiet | runner | all | 117/117 | DIAG shared_change | - | - | PASS |
| security-hook | security | all | 117/117 | DIAG shared_change | - | - | PASS |
| shared-test-lib | shared | all | 117/117 | DIAG shared_change | - | - | PASS |
| unmapped-new-dir | unmapped | all | 117/117 | DIAG unmapped_path | - | - | PASS |

SCENARIOS: 10
SELECTIVE_FEWER_THAN_ALL: 4
CONSERVATIVE_ALL: 6
ORACLE_MISSES: 0
REPO_SHADOW_SELECT: PASS
<!-- repo-shadow:end -->

## Critical matrix

`tests/fixtures/selective-eval/repo-shadow-matrix.json` lists real repository paths, one scenario per
change class:

| Class | What it proves |
|---|---|
| `isolated` (2) | a single script change stays selective, runs fewer than all tests and keeps every transitive consumer test |
| `cross-domain` | two owners at once select the union of both closures |
| `contracts` | a role contract change selects its consumers (herdr, audit, contract tests, security, workflow contract) |
| `shared` | a test library change widens to `SELECTION=all` (`DIAG shared_change`) |
| `unmapped` | a path no domain owns widens to all (`DIAG unmapped_path`) |
| `security` | a tool-call hook widens to all (`DIAG shared_change`) |
| `runner` | `run-quiet.sh` widens to all (`DIAG shared_change`) |
| `config` | `.claude/settings.json` widens to all (`DIAG repo_shared_path`) |
| `ci` | `.github/workflows/ci.yml` widens to all (`DIAG repo_shared_path`) |

`mustSelect` of every selective scenario is the test list of the owning domains plus every
transitive consumer domain, derived from `scripts/test-inventory.sh graph` (an `EDGE a b` line means
`b` consumes `a`), never guessed. The matrix changes together with the inventory.

The reference oracle of `select` greps every `tests/test-*.sh` for the basename of each changed file;
a test naming it must be selected, otherwise the scenario reports a `false_negative`. The matrix's
`oracleExclude` lists tests that only use those names as fixture data, each with its reason
(`iw-repo-test-inventory`: dummy file names of its temp repositories). The oracle found two real
gaps in the inventory before activation; both are fixed in the inventory:

- `test-workflow-summary.sh` runs `atomic-pr.sh`: the test moved from domain `summary` to `pr`
  (`pr` consumes `summary`, so every summary change still selects it);
- `test-full-gate-policy.sh` runs `atomic-pr.sh`: domain `selection` consumes `pr`.

`timing` consumes `selection` because the timing tools call the selection scripts.

## Activation decision and evidence rule

Activation is valid only while all of these hold on the same HEAD and configuration:

1. `repo-shadow.sh select` gives `REPO_SHADOW_SELECT: PASS` (block above): every expectation met,
   zero oracle misses.
2. The acceptance verifier runs the complete suite with `parallel-gate.sh` on the PR HEAD, then
   `repo-shadow.sh compare --gate-log <that log>` gives `SHADOW_AGGREGATE: PASS` with
   `FALSE_NEGATIVES: 0`. A `FAIL` (exit 1) or `ESCALATE` (exit 7, a missing or flaky test) blocks
   the activation: roll back to `shadow` or fix the inventory, never ignore it.

On a green HEAD every test passes, so the gate comparison can only surface missing or flaky tests;
the detection power for regressions comes from the oracle and from the negative cases of
`tests/test-repo-shadow.sh` (a dropped `consumes` edge and an unsatisfiable `mustSelect` id fail).
`FULL_GATE_RUNS` of the aggregate counts one per scenario although all scenarios share the one gate
log.

## Reproduction

```bash
bash plugins/issue-workflow/tests/timing/repo-shadow.sh select --out-dir /tmp/repo-shadow
bash plugins/issue-workflow/tests/timing/repo-shadow.sh report --out-dir /tmp/repo-shadow --format md
# verifier only (the complete suite; implementer and fixer never run it):
bash plugins/issue-workflow/scripts/parallel-gate.sh plugins/issue-workflow/tests/test-*.sh > /tmp/gate.log
bash plugins/issue-workflow/tests/timing/repo-shadow.sh compare --out-dir /tmp/repo-shadow --gate-log /tmp/gate.log
bash plugins/issue-workflow/tests/timing/repo-shadow.sh report --out-dir /tmp/repo-shadow --format md
```

`select` builds one temporary git repository per scenario (dummy files at the real paths, two
commits) and runs `scripts/change-impact.sh` and `scripts/selective-tasks.sh build`; it runs no test
file. The report has no clock or host fields, so two runs on the same HEAD are byte-identical.

## Measurement protocol

- Before = all tests, after = the selected tests of a scenario, both taken from the per-test
  durations (`PASS <file> exit=0 <ms>ms`) of the same gate log; `compare` records the sum, median
  and p95 (nearest rank) per scenario in `compare.json`, `report` prints median/p95.
- Verifier-phase median/p95 and `fullGateRuns` across real workflow runs come from
  `tests/timing/workflow-benchmark.sh` per `timing/benchmark.md` (at least three runs per side; raw
  runs stay local). One PR cannot provide them; no value here is estimated.

## Invariants

- Implementer and fixer run focused tests only; `scripts/hooks/deny-full-gate.sh` blocks the
  complete gate for them.
- While `CLAUDE_ISSUE_CI_CHECK` is empty, `full-gate-policy.sh decide --mode local` stays
  `local_required`: the local full gate runs before every merge. With PR-CI it is the CI run.
- Every acceptance criterion and every `ALWAYS-` check runs; selection only removes `SEL-` rows.
- `not_selected` is never `PASS`: `selection.md` records evidence `not_selected`, the shadow outcome
  of an unselected passing test is `saved`.
- Conservative fallbacks: unknown, unmapped, shared, security, runner, config and CI paths select all.

## Rollback

Set `CLAUDE_ISSUE_SELECTIVE_MODE` to `shadow` in `.claude/settings.json`; nothing else changes
(inventory, tests and docs stay). `off` disables selection completely. The mode is part of
`config_fingerprint`, so switching it invalidates evidence reuse once (`config_changed`).

Epic-level traceability: [epic-206.md](epic-206.md).
