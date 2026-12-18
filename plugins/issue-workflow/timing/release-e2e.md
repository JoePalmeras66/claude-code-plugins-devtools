# Develop-to-master release: scenarios, rollout and E2E runbook (issue #287)

Issue PRs integrate into `develop` on local selective/acceptance evidence without any GitHub Actions run; no push and no `pull_request` event starts a workflow (dispatch-only since #502). The release PR `develop -> master` gets its check `required` only from a run the user dispatches for the exact candidate commit: `release-attest.yml` attesting a valid local full gate (reused, not rerun) or `ci.yml` running the full gate on GitHub, before the user merges it. This page maps every release scenario to the automated test that proves it, lists the read-only configuration checks, the migration and rollback steps, and the user-only manual end-to-end runbook with its evidence template. It references the existing measurement protocols and duplicates no benchmark (#191) and no change-impact mapping (#281).

## Platform scope (phase 1)

Acceptance on Windows Server 2022 is authoritative for phase 1. Linux and macOS are later target platforms. The GitHub Actions release gate runs on `ubuntu-latest` and proves the merge candidate, but it does not replace the Windows acceptance.

## Scenario matrix

Each row names one repository-relative test file and a literal needle that occurs in it; `tests/test-gate-docs.sh` checks that the file exists and still contains the needle.

| Id | Scenario | Mechanism | Evidence (test) | Needle |
|---|---|---|---|---|
| S-01 | Implementer/fixer loop runs focused tests only | `scripts/hooks/deny-full-gate.sh` blocks the complete gate | `plugins/issue-workflow/tests/test-permissions.sh` | `no-full-gate must still block the complete verification command` |
| S-02 | Develop PR without a GitHub Actions run | `wait-ci` exit 3 `not_required`, `verified` on selective evidence | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ok wait_ci_not_required` |
| S-03 | Pushes and PRs into `develop`/`master` start no run | `ci.yml` and `release-attest.yml` are dispatch-only (no `push`, no `pull_request`), scope `releaseOnly: true` | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ok repository_ci_release_only` |
| S-04 | Cross-domain or shared change | `full-gate-policy.sh decide` -> `local_required` | `plugins/issue-workflow/tests/test-full-gate-policy.sh` | `multiple_domains alpha,beta` |
| S-05 | Unmapped path | `unknown_impact` -> `local_required` | `plugins/issue-workflow/tests/test-full-gate-policy.sh` | `unknown_impact unmapped_change` |
| S-06 | Only a user dispatch for the release candidate produces `required` | `ci-release-guard.sh`, `ci-required.sh` (candidate equals the run commit) | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ok ci_release_guard_matrix` |
| S-07 | CI outage, disabled workflow | `release-gate` exit 5 `ci_unavailable` | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ci_unavailable` |
| S-08 | Missing release check | `release-gate` `full_gate_missing` | `plugins/issue-workflow/tests/test-branch-policy.sh` | `full_gate_missing` |
| S-09 | Stale check, changed merge candidate | `release-gate <pr> <head>` `head_mismatch` | `plugins/issue-workflow/tests/test-branch-policy.sh` | `head_mismatch` |
| S-10 | Wrong PR base | `wrong_base` in `gate`, `local-gate`, `merge`, `release-gate` | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ok local_gate_merge_wrong_base` |
| S-11 | Direct push to `master` | master ruleset `non_fast_forward` + `pull_request` | `plugins/issue-workflow/tests/test-branch-policy.sh` | `non_fast_forward` |
| S-12 | Rebase or HEAD drift | `base_drift`; evidence for an old HEAD is `not_verified` | `plugins/issue-workflow/tests/test-branch-policy.sh` | `base_drift` |
| S-13 | AUTO/APPROVE parity | identical gate output, no release merge in either mode | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ok release_auto_approve_parity` |
| S-14 | No release start from `develop-issue` | static negative test over every issue-run file | `plugins/issue-workflow/tests/test-release-pr.sh` | `no issue-run file (develop-issue APPROVE and AUTO` |
| S-15 | UI merge without green `required`; rollback/legacy | strict master ruleset; legacy prepare without policy | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ok rulesets_versioned` |
| S-16 | Next release after a release merge without back-sync | `release-gate` exits 7 with `base_drift`, `release-pr.sh start` with `sync_required` | `plugins/issue-workflow/tests/test-release-pr.sh` | `ok release_gate_blockade_reproduced` |
| S-17 | Second release after `finish` and a merged sync PR | `start` creates the PR, `release-gate` reports `ready:true`, the release branch is an ancestor of the integration branch | `plugins/issue-workflow/tests/test-release-pr.sh` | `ok second_release_no_base_drift` |
| S-18 | Real drift after the back-sync | a new release-branch commit still reports `base_drift` | `plugins/issue-workflow/tests/test-release-pr.sh` | `ok real_base_drift_still_reported` |
| S-19 | Local evidence reuse and `local-gate` | `release-pr.sh local-gate <sha>` records a bound PASS or FAIL; `evidence <sha>` classifies it | `plugins/issue-workflow/tests/test-release-pr.sh` | `local-gate writes bound PASS/FAIL records and evidence classifies them failed and valid` |
| S-20 | User-only dispatch | `release-pr.sh dispatch <sha> [--ci]`: `release-attest.yml` on valid evidence, `ci.yml` with `--ci`, else `full_gate_missing` | `plugins/issue-workflow/tests/test-release-pr.sh` | `dispatch runs only release-attest.yml with valid evidence, ci.yml only with --ci, nothing on --dry-run` |
| S-21 | Candidate moved after the evidence | a newer integration commit makes the evidence `stale`; `dispatch` refuses `candidate_moved` | `plugins/issue-workflow/tests/test-release-pr.sh` | `a further integration makes the old evidence stale and refuses dispatch candidate_moved` |
| S-22 | Attested check counts as local evidence | `release-gate` reports `fullGateSource` `local` for `release-attest`, `ci` for `ci.yml` | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ok release_gate_full_gate_source` |
| S-23 | Trigger matrix of both workflows | push, `pull_request` and foreign refs start no release run | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ok trigger_matrix_control` |

## Epic #283 acceptance mapping

One row per acceptance criterion of epic #283; the evidence names scenario ids of the matrix above and sections of this page and the README.

| Criterion | Short text | Evidence |
|---|---|---|
| AC-1 | Default branch is `develop`; `master` stays the stable release branch | Live record in `## Integration phase record (2026-11-04)`, rulesets in `## Configuration checklist` |
| AC-2 | Workflow, branch, PR, CI references and branch-policy rules are compatible | S-03, S-06, S-10, and the `master` audit in `## Integration phase record (2026-11-04)` |
| AC-3 | Normal develop PRs start no GitHub Actions test pipeline and meet all checks locally | S-02, S-03 |
| AC-4 | Release PRs need complete green gate evidence on the right commit; wrong base or a check gap blocks | S-07, S-08, S-09, S-10 |
| AC-5 | Positive and negative E2E incl. CI offline, HEAD drift, direct push and AUTO/APPROVE documented | S-02, S-06, S-07, S-09, S-11, S-12, S-13 |
| AC-6 | No changes to already closed issues | Closed-issue baseline in `## Integration phase record (2026-11-04)` |
| AC-7 | `develop-issue` ends after local verification, PR and authorized merge into `develop`; no automatic release | S-13, S-14 |
| AC-8 | The release is a separate, explicitly started entry point; trigger and authorization rules documented | README "Explicit release start", step 4 of `## Manual E2E runbook (user-only)` |
| AC-9 | Several independent issues integrate into `develop` without a release or full gate | `## Integration phase record (2026-11-04)`, S-02, S-03 |
| AC-10 | Release into `master` only after the required CI full gate on the exact candidate; drift or missing gate blocks | S-07, S-08, S-09, S-12, S-15 |
| AC-11 | Windows Server 2022 is authoritative for phase 1; Linux/macOS are later target platforms | `## Platform scope (phase 1)` |

## Full-gate count

- Before a develop merge: 0 full-gate runs. The verifier runs phase 1 only (`FULL_GATE: NOT_REQUIRED`) unless `full-gate-policy.sh decide --target integration` says `local_required`, which runs the complete local gate once; `wait-ci` exits 3 `not_required` and no workflow is triggered.
- Opening or updating the release PR: 0 runs (no `pull_request` trigger since #502).
- Per release candidate: exactly 1 run the user dispatches with `release-pr.sh dispatch <sha>`: `release-attest.yml` (no test job; the valid local full gate of that commit and tree is reused) or, with `--ci`, `ci.yml` (the full gate on GitHub). A new candidate voids the earlier evidence (`stale`, `candidate_moved`) and needs its own evidence and dispatch; retries of a failed run are allowed.
- After the merge into `master`: 0 runs (no `push` trigger).

## Configuration checklist

Read-only commands, run from the repository root:

| Check | Command | Expected |
|---|---|---|
| Default branch | `gh repo view --json defaultBranchRef --jq .defaultBranchRef.name` | `develop` |
| Repository variable | `gh variable get ISSUE_WORKFLOW_INTEGRATION_BRANCH` | `develop` |
| Rulesets | `bash .github/scripts/rulesets.sh check` | `"result":"ok"` |
| CI scope | `CLAUDE_ISSUE_CI_WORKFLOW=ci.yml bash plugins/issue-workflow/scripts/ci-workflow.sh scope` (also with `release-attest.yml`) | `workflowDispatch:true`, `pullRequestBranches:[]`, `push:false`, `releaseOnly:true` |
| Branch keys | `jq .env .claude/settings.json` | `CLAUDE_ISSUE_INTEGRATION_BRANCH`, `CLAUDE_ISSUE_RELEASE_BRANCH`, `CLAUDE_ISSUE_RELEASE_CI_CHECK` |

Planning-time observation (2026-11-03): default branch `develop`, variable `develop`, rulesets `ok`.

## Migration

The activation and the default-branch switch are documented once in the README, not copied here: [Branch-aware merge policy (Activation)](../README.md#branch-aware-merge-policy-integration-and-release-branch) and [Default branch migration to develop](../README.md#default-branch-migration-to-develop).

## Rollback

User-only, in this order:

1. Default branch back: `gh repo edit --default-branch master`, then `git remote set-head origin --auto` in every local clone.
2. Remove the three branch keys from `.claude/settings.json` `env` (legacy behaviour; `full_gate_mode` back to `ci`).
3. Delete the repository variable: `gh variable delete ISSUE_WORKFLOW_INTEGRATION_BRANCH` (every PR into `master` is a release run again).
4. Retarget open issue PRs: `gh pr edit <n> --base master`.
5. Keep the master ruleset.
6. Verify with the configuration checklist above.

## Measurements

Focused versus full tests, the wall-clock median and p95 for develop integration and the regression coverage come from the existing protocols only: [selective-active.md](selective-active.md) (Measurement protocol), [full-gate.md](full-gate.md) (#191) and [benchmark.md](benchmark.md) with `tests/timing/workflow-benchmark.sh`. No new benchmark and no new mapping (#191, #281).

## Manual E2E runbook (user-only)

1. Preflight: run the configuration checklist; every row shows its expected value.
2. Integrate at least two independent issues into `develop` with `/issue-workflow:develop-issue <n> mode=AUTO` or `mode=APPROVE` (selective tests plus independent acceptance verification).
3. Record 0 full-gate runs and 0 automatic release PRs: `gh run list --workflow ci.yml --limit 20`, `gh run list --workflow release-attest.yml --limit 20` and `gh pr list --base master`. Live proof of zero CI runs (#502): after the #502 merge, record that issue merges, pushes and opening the release PR started no run of either workflow; this check is a user step on the live repository, the tests prove it only on fixtures.
4. The user alone starts the release, bound to the chosen integration commit: `bash plugins/issue-workflow/scripts/release-pr.sh status`, then `bash plugins/issue-workflow/scripts/release-pr.sh start --commit <sha>` (`candidate_moved` when `origin/develop` moved).
5. The user checks the local evidence: `bash plugins/issue-workflow/scripts/release-pr.sh evidence <sha>`; on `missing`, `failed`, `incomplete` or `stale` the user runs `bash plugins/issue-workflow/scripts/release-pr.sh local-gate <sha>` (complete gate in `.claude/worktrees/release-<sha>`) or decides to run the gate on GitHub instead.
6. The user alone approves the release: `bash plugins/issue-workflow/scripts/release-pr.sh dispatch <sha> --dry-run`, then `release-pr.sh dispatch <sha>` (`attest_dispatched`, `release-attest.yml`) or `release-pr.sh dispatch <sha> --ci` (`ci_dispatched`, `ci.yml`). Every decision lands in `.claude/worktrees/workflow/release/release-log.jsonl`.
7. Gate on the exact head: `bash plugins/issue-workflow/scripts/atomic-pr.sh release-gate <pr> <head>`; the user merges only after `ready:true` (`fullGateSource` `local` or `ci`). Record exactly one dispatched run per candidate and no run after the merge.
8. After the release merge, finish the release: `bash plugins/issue-workflow/scripts/release-pr.sh finish` (`--dry-run` first if wanted). It fast-forwards the local release branch and creates or reuses the `master -> develop` sync PR. The user merges that PR with a merge commit and keeps its head branch `master`; squash or rebase leaves `base_drift`. `release-pr.sh finish` then reports `synced`.

## Evidence template

| Field | Value |
|---|---|
| Host | Windows Server 2022 (`cmd //c ver`) |
| Issue links | |
| PR links | issue PRs: ; release PR: |
| Git SHAs | develop before: ; develop after: ; release head: ; master after merge: |
| Test inventory fingerprint | `git hash-object plugins/issue-workflow/tests/inventory/test-inventory.json`: |
| Configuration fingerprint | `config_fingerprint` of `plugins/issue-workflow/scripts/config.sh`: |
| CI run IDs | |
| Full-gate runs | integration phase: ; release phase: ; after merge: |
| Timings | wall clock per issue: ; median: ; p95: |
| Result | |

## Integration phase record (2026-11-04)

Observed read-only on 2026-11-04 at HEAD 5c41554 (branch `develop`), host Windows Server 2022 (`cmd //c ver`: 10.0.20348.5256). Only the integration phase is recorded here; the release-phase fields of the evidence template stay empty.

| Check | Observation |
|---|---|
| Default branch | `develop` (`gh repo view`) |
| Repository variable | `ISSUE_WORKFLOW_INTEGRATION_BRANCH`: `develop` |
| Rulesets | `bash .github/scripts/rulesets.sh check`: `{"result":"ok","missing":[],"drift":[]}` |
| CI scope | `pullRequestBranches:["master"]`, `push:false`, `releaseGuard:true`, `releaseOnly:true` (before #502; since #502 the expected scope is `workflowDispatch:true`, `pullRequestBranches:[]`, see the configuration checklist) |
| Branch distance | `origin/master...origin/develop`: master 0 ahead, develop 10 ahead, so `master` is an ancestor of `develop` and stays the stable release branch |
| Newest `ci.yml` run | 2026-11-03T03:59:47Z (`issue/284-default-branch-migration`, into `master`, before the switch); no later run |
| Issue PRs merged into `develop` | #316, #318, #321, #323, #324 with 0 full-gate runs |
| Release PRs | 0: no PR with head `develop` into `master` so far; no release has happened yet |
| `master` audit | The only `master` occurrence in `plugins/issue-workflow/scripts/config.sh` is the comment at line 92 (`e.g. master`); the roles contain none |
| Closed-issue baseline (`updatedAt` equals `closedAt`) | #117 2026-10-15T21:54:47Z, #210 2026-10-25T17:58:49Z, #244 2026-11-02T13:06:56Z, #284 2026-11-03T04:06:23Z, #285 2026-11-02T19:18:40Z, #286 2026-10-31T05:23:04Z, #287 2026-11-03T20:41:45Z |

## Release back-sync finding (#327)

Result: the blockade is reproduced. In a real-git fixture (bare origin with an update hook that refuses direct pushes to `develop` and `master`) a release merges `develop` into `master` with a merge commit that `develop` does not contain. The next commit on `develop` opens the next release, and `atomic-pr.sh release-gate` exits 7 with `base_drift` because `master` is no ancestor of the head. The reproduction first ran against the unchanged `release-pr.sh`; `bash plugins/issue-workflow/tests/test-release-pr.sh` keeps it as `ok release_gate_blockade_reproduced` (S-16) and still prints that line on the merged code.

Solution: the back-sync goes through a pull request, because the integration branch takes no direct push. `release-pr.sh start` refuses with `sync_required` until the release branch is an ancestor of the integration branch, and `release-pr.sh finish` (user-only, runbook step 8) fast-forwards the local release branch and creates or reuses the sync PR. It neither merges nor pushes a branch. Only a merge commit makes the release branch an ancestor of the integration branch, so the user merges the sync PR with one; squash or rebase leaves `base_drift`. After that merge the second release passes `release-gate` (`ok second_release_no_base_drift`, S-17), and a real drift is still reported (`ok real_base_drift_still_reported`, S-18). `release-gate` itself is unchanged.

Limits: these results come from a local real-git fixture with a mocked `gh`. Live GitHub behaviour of the sync PR is untested: whether the rulesets accept the sync PR with `master` as head, and how it merges under them, is recorded only by a real run of runbook step 8. This section lives here because the `atomic-pr.sh prepare` PR body is a fixed template; the page is part of the PR diff.

## Safety invariants

- No issue run (APPROVE or AUTO) starts, gates green or merges a release PR; `release-pr.sh` is user-only.
- No issue run dispatches a workflow; only the user's `release-pr.sh dispatch <sha>` runs `gh workflow run`, and no push or `pull_request` event starts CI.
- Local evidence never substitutes the release check `required`; it counts only through the `required` check that the user-dispatched `release-attest.yml` posts on the exact candidate, and `release-gate` decides only on the exact head.
- Accepted risk: `release-attest.yml` checks its inputs only, so anyone who can dispatch could attest without running tests (see README "Accepted risk (#502)").
- Missing, failed, stale or drifted checks and CI offline block the release (fail closed).
- Implementer and fixer never run the complete gate.

## Open items

- The release phase (runbook steps 4 to 8) is pending, user-only, tracked in epic #297 Gate C; the integration phase is recorded in `## Integration phase record (2026-11-04)`.
