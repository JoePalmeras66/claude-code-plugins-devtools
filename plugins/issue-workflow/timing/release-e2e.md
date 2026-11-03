# Develop-to-master release: scenarios, rollout and E2E runbook (issue #287)

Issue PRs integrate into `develop` on local selective/acceptance evidence without any GitHub Actions run; only the release PR `develop -> master` runs the full gate (`required`) on its current merge candidate before the user merges it. This page maps every release scenario to the automated test that proves it, lists the read-only configuration checks, the migration and rollback steps, and the user-only manual end-to-end runbook with its evidence template. It references the existing measurement protocols and duplicates no benchmark (#191) and no change-impact mapping (#281).

## Scenario matrix

Each row names one repository-relative test file and a literal needle that occurs in it; `tests/test-gate-docs.sh` checks that the file exists and still contains the needle.

| Id | Scenario | Mechanism | Evidence (test) | Needle |
|---|---|---|---|---|
| S-01 | Implementer/fixer loop runs focused tests only | `scripts/hooks/deny-full-gate.sh` blocks the complete gate | `plugins/issue-workflow/tests/test-permissions.sh` | `no-full-gate must still block the complete verification command` |
| S-02 | Develop PR without a GitHub Actions run | `wait-ci` exit 3 `not_required`, `verified` on selective evidence | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ok wait_ci_not_required` |
| S-03 | Pushes to `develop`/`master` start no run | `ci.yml` has no `push` trigger, release-only scope | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ok repository_ci_release_only` |
| S-04 | Cross-domain or shared change | `full-gate-policy.sh decide` -> `local_required` | `plugins/issue-workflow/tests/test-full-gate-policy.sh` | `multiple_domains alpha,beta` |
| S-05 | Unmapped path | `unknown_impact` -> `local_required` | `plugins/issue-workflow/tests/test-full-gate-policy.sh` | `unknown_impact unmapped_change` |
| S-06 | Only the release PR `develop -> master` runs the full gate | `ci-release-guard.sh`, `ci-required.sh` | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ok ci_release_guard_matrix` |
| S-07 | CI outage, disabled workflow | `release-gate` exit 5 `ci_unavailable` | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ci_unavailable` |
| S-08 | Missing release check | `release-gate` `full_gate_missing` | `plugins/issue-workflow/tests/test-branch-policy.sh` | `full_gate_missing` |
| S-09 | Stale check, changed merge candidate | `release-gate <pr> <head>` `head_mismatch` | `plugins/issue-workflow/tests/test-branch-policy.sh` | `head_mismatch` |
| S-10 | Wrong PR base | `wrong_base` in `gate`, `local-gate`, `merge`, `release-gate` | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ok local_gate_merge_wrong_base` |
| S-11 | Direct push to `master` | master ruleset `non_fast_forward` + `pull_request` | `plugins/issue-workflow/tests/test-branch-policy.sh` | `non_fast_forward` |
| S-12 | Rebase or HEAD drift | `base_drift`; evidence for an old HEAD is `not_verified` | `plugins/issue-workflow/tests/test-branch-policy.sh` | `base_drift` |
| S-13 | AUTO/APPROVE parity | identical gate output, no release merge in either mode | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ok release_auto_approve_parity` |
| S-14 | No release start from `develop-issue` | static negative test over every issue-run file | `plugins/issue-workflow/tests/test-release-pr.sh` | `no issue-run file (develop-issue APPROVE and AUTO` |
| S-15 | UI merge without green `required`; rollback/legacy | strict master ruleset; legacy prepare without policy | `plugins/issue-workflow/tests/test-branch-policy.sh` | `ok rulesets_versioned` |

## Full-gate count

- Before a develop merge: 0 full-gate runs. The verifier runs phase 1 only (`FULL_GATE: NOT_REQUIRED`) unless `full-gate-policy.sh decide --target integration` says `local_required`, which runs the complete local gate once; `wait-ci` exits 3 `not_required` and no workflow is triggered.
- Per unchanged release head: exactly 1 regular `required` run (`pull_request` `synchronize` per head). A new head voids the earlier evidence and runs once more; retries of a failed run are allowed.
- After the merge into `master`: 0 runs (no `push: master` trigger).

## Configuration checklist

Read-only commands, run from the repository root:

| Check | Command | Expected |
|---|---|---|
| Default branch | `gh repo view --json defaultBranchRef --jq .defaultBranchRef.name` | `develop` |
| Repository variable | `gh variable get ISSUE_WORKFLOW_INTEGRATION_BRANCH` | `develop` |
| Rulesets | `bash .github/scripts/rulesets.sh check` | `"result":"ok"` |
| CI scope | `CLAUDE_ISSUE_CI_WORKFLOW=ci.yml bash plugins/issue-workflow/scripts/ci-workflow.sh scope` | `releaseOnly: true` |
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
3. Record 0 full-gate runs and 0 automatic release PRs: `gh run list --workflow ci.yml --limit 20` and `gh pr list --base master`.
4. The user alone starts the release: `bash plugins/issue-workflow/scripts/release-pr.sh status`, then `bash plugins/issue-workflow/scripts/release-pr.sh start`.
5. Gate on the exact head: `bash plugins/issue-workflow/scripts/atomic-pr.sh release-gate <pr> <head>`; the user merges only after `ready:true`.
6. Record exactly one `required` run per unchanged head and no run after the merge.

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

## Safety invariants

- No issue run (APPROVE or AUTO) starts, gates green or merges a release PR; `release-pr.sh` is user-only.
- Local evidence never substitutes the release check `required`; `release-gate` decides only on the exact head.
- Missing, failed, stale or drifted checks and CI offline block the release (fail closed).
- Implementer and fixer never run the complete gate.

## Open items

- Manual E2E evidence pending: user-only after the merge, recorded in the evidence template (epic #283/#297).
