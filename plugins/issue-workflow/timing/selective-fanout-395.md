# Issue #395 selective fanout baseline

Fixture: `plugins/issue-workflow/tests/fixtures/selective-fanout/inventory-2526747.json` and `issue-395-changes.txt`. The captured selection was **72/80** tests, **79 tasks**, `jobs=4`, and **5518623 ms** total. The five changed paths are listed in the changes fixture; `tests/test-selection-report.sh` verifies the four changed root domains and the 72/80 count.

## Reproduce the explain report

From the repository root, use the exact selector construction in `plugins/issue-workflow/tests/test-selection-report.sh` lines 36–43: write `SELECTION=selective` and `FINGERPRINT: fixture-395`; prefix each line of `issue-395-changes.txt` with `CHANGE `; sort every inventory test ID and emit `DECISION <id> selected fixture hash` when its ID appears in `resolve` output, otherwise `DECISION <id> not_selected not_impacted hash`. Generate the inputs with:

```sh
fixture=plugins/issue-workflow/tests/fixtures/selective-fanout
script=plugins/issue-workflow/scripts/test-inventory.sh
bash "$script" resolve "$fixture/inventory-2526747.json" --changes "$fixture/issue-395-changes.txt" > resolve.txt
bash "$script" trace "$fixture/inventory-2526747.json" --changes "$fixture/issue-395-changes.txt" > trace.txt
# Build selector.txt from resolve.txt as described above (test-selection-report.sh lines 36–43).
bash plugins/issue-workflow/scripts/selection-report.sh explain \
  --selection selector.txt --inventory "$fixture/inventory-2526747.json" --out explain.md
```

The following is the verbatim `selection-report.sh explain` output captured at `.claude/worktrees/workflow/issue-402/logs/wp-timing/explain-395/explain.md` in the workflow worktree:

```text
SELECTION_REPORT: 1
FINGERPRINT: fixture-395
SELECTION: selective
SELECTED: 72/80
| Test | Domain | Decision | Reason | Impact path | Fallback | Cost |
| --- | --- | --- | --- | --- | --- | --- |
| iw-atomic-pr-recovery | pr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr | conservative:release | low |
| iw-attempt-fence | herdr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr | conservative:release | low |
| iw-auto-contract | contract-tests | selected | fixture | plugins/issue-workflow/skills/develop-issue/references/implement-parallel.md > contracts > contract-tests | conservative:release | low |
| iw-auto-e2e-completion | auto-e2e | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr > auto-e2e | conservative:release | low |
| iw-auto-e2e-matrix | auto-e2e | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr > auto-e2e | conservative:release | low |
| iw-auto-e2e-pipeline | auto-e2e | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr > auto-e2e | conservative:release | low |
| iw-auto-e2e-roles | auto-e2e | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr > auto-e2e | conservative:release | low |
| iw-auto-e2e-smoke | auto-e2e | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr > auto-e2e | conservative:release | high |
| iw-auto-preflight | preflight | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr > preflight | conservative:release | low |
| iw-auto-preflight-github | preflight | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr > preflight | conservative:release | low |
| iw-auto-recovery | pr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr | conservative:release | medium |
| iw-auto-worktree | pr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr | conservative:release | low |
| iw-branch-policy | pr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr | conservative:release | low |
| iw-browser-capability | herdr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr | conservative:release | low |
| iw-browser-smoke | herdr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr | conservative:release | high |
| iw-capabilities | capabilities | not_selected | not_impacted | no path from {contracts,planning,release,workflow-contract} | conservative:release | low |
| iw-capability-adapters | capabilities | not_selected | not_impacted | no path from {contracts,planning,release,workflow-contract} | conservative:release | low |
| iw-change-impact | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | medium |
| iw-ci-recovery | pr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr | conservative:release | low |
| iw-close-reconcile | pr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr | conservative:release | low |
| iw-codex-auth | security | selected | fixture | plugins/issue-workflow/skills/develop-issue/references/implement-parallel.md > contracts > security | conservative:release | low |
| iw-compliance-matrix | audit | selected | fixture | plugins/issue-workflow/skills/develop-issue/references/implement-parallel.md > contracts > audit | conservative:release | low |
| iw-core-gate | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | medium |
| iw-core-gate-e2e | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | medium |
| iw-dev-server | preflight | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr > preflight | conservative:release | low |
| iw-evidence-impact | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | low |
| iw-evidence-reuse-contract | contract-tests | selected | fixture | plugins/issue-workflow/skills/develop-issue/references/implement-parallel.md > contracts > contract-tests | conservative:release | low |
| iw-execution-ledger | herdr-workflow | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr > herdr-workflow | conservative:release | low |
| iw-failure-taxonomy | summary | not_selected | not_impacted | no path from {contracts,planning,release,workflow-contract} | conservative:release | low |
| iw-focused-test | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | medium |
| iw-full-gate-policy | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | medium |
| iw-gate-config | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | low |
| iw-gate-dedup | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | low |
| iw-gate-docs | contract-tests | selected | fixture | plugins/issue-workflow/skills/develop-issue/references/implement-parallel.md > contracts > contract-tests | conservative:release | low |
| iw-gate-timing | timing | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection > timing | conservative:release | low |
| iw-herdr | herdr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr | conservative:release | medium |
| iw-herdr-agent | herdr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr | conservative:release | high |
| iw-herdr-answer | herdr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr | conservative:release | medium |
| iw-herdr-context | herdr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr | conservative:release | medium |
| iw-herdr-prompt | herdr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr | conservative:release | medium |
| iw-herdr-result | herdr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr | conservative:release | medium |
| iw-herdr-resume | herdr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr | conservative:release | low |
| iw-herdr-smoke | herdr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr | conservative:release | high |
| iw-herdr-workflow | herdr-workflow | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr > herdr-workflow | conservative:release | high |
| iw-issue-workflow | workflow-contract | selected | fixture | plugins/issue-workflow/tests/test-issue-workflow.sh > workflow-contract | conservative:release | high |
| iw-linux-pilot | timing | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection > timing | conservative:release | low |
| iw-material-progress | herdr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr | conservative:release | medium |
| iw-merge-reconcile | pr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr | conservative:release | medium |
| iw-neutrality-matrix | audit | selected | fixture | plugins/issue-workflow/skills/develop-issue/references/implement-parallel.md > contracts > audit | conservative:release | low |
| iw-parallel-gate | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | low |
| iw-permissions | security | selected | fixture | plugins/issue-workflow/skills/develop-issue/references/implement-parallel.md > contracts > security | conservative:release | medium |
| iw-plugin-version-bump | release | selected | fixture | plugins/issue-workflow/.claude-plugin/plugin.json > release | conservative:release | low |
| iw-profiles | profiles | not_selected | not_impacted | no path from {contracts,planning,release,workflow-contract} | conservative:release | medium |
| iw-release-pr | pr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr | conservative:release | low |
| iw-repo-inventory | planning | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning | conservative:release | medium |
| iw-repo-shadow | timing | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection > timing | conservative:release | medium |
| iw-repo-test-inventory | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | medium |
| iw-role-recovery | herdr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > herdr | conservative:release | low |
| iw-runner-events | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | low |
| iw-select-issue | planning | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning | conservative:release | low |
| iw-selective-eval | timing | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection > timing | conservative:release | low |
| iw-selective-shadow | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | medium |
| iw-selective-tasks | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | medium |
| iw-selective-verifier-contract | contract-tests | selected | fixture | plugins/issue-workflow/skills/develop-issue/references/implement-parallel.md > contracts > contract-tests | conservative:release | low |
| iw-skill-frontmatter | contract-tests | selected | fixture | plugins/issue-workflow/skills/develop-issue/references/implement-parallel.md > contracts > contract-tests | conservative:release | low |
| iw-skill-loading | contract-tests | selected | fixture | plugins/issue-workflow/skills/develop-issue/references/implement-parallel.md > contracts > contract-tests | conservative:release | low |
| iw-skill-references | contract-tests | selected | fixture | plugins/issue-workflow/skills/develop-issue/references/implement-parallel.md > contracts > contract-tests | conservative:release | low |
| iw-spawn-profile | timing | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection > timing | conservative:release | low |
| iw-stack-detect | capabilities | not_selected | not_impacted | no path from {contracts,planning,release,workflow-contract} | conservative:release | low |
| iw-stack-fixtures | capabilities | not_selected | not_impacted | no path from {contracts,planning,release,workflow-contract} | conservative:release | medium |
| iw-stack-proposals | capabilities | not_selected | not_impacted | no path from {contracts,planning,release,workflow-contract} | conservative:release | low |
| iw-test-inventory | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | low |
| iw-verify-recovery | summary | not_selected | not_impacted | no path from {contracts,planning,release,workflow-contract} | conservative:release | low |
| iw-verify-tasks | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | low |
| iw-verify-tasks-contract | contract-tests | selected | fixture | plugins/issue-workflow/skills/develop-issue/references/implement-parallel.md > contracts > contract-tests | conservative:release | low |
| iw-verify-tasks-timing | timing | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection > timing | conservative:release | low |
| iw-work-packages-rebuild | planning | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning | conservative:release | low |
| iw-workflow-benchmark | timing | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection > timing | conservative:release | low |
| iw-workflow-summary | pr | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr | conservative:release | medium |
| iw-wsl-gate | selection | selected | fixture | plugins/issue-workflow/scripts/work-packages.sh > planning > pr > selection | conservative:release | low |
MULTIPLIER audit 1 2
MULTIPLIER auto-e2e 3 5
MULTIPLIER capabilities 0 5
MULTIPLIER contract-tests 1 8
MULTIPLIER contracts 0 0
MULTIPLIER herdr 3 13
MULTIPLIER herdr-workflow 3 2
MULTIPLIER planning 2 3
MULTIPLIER pr 2 9
MULTIPLIER preflight 3 3
MULTIPLIER profiles 0 1
MULTIPLIER release 1 1
MULTIPLIER security 1 2
MULTIPLIER selection 2 16
MULTIPLIER summary 0 2
MULTIPLIER timing 2 7
MULTIPLIER workflow-contract 1 1
EST_COST low=46 medium=20 high=6
EXPLAIN_STATUS: OK
```

## Impact edge audit

The fixture's `domains[].consumes` entries assert every edge below. `plugins/issue-workflow/scripts/test-inventory.sh` expands those edges; `plugins/issue-workflow/tests/test-selection-report.sh` lines 49–63 verifies that the reported paths exist in `consumes`. That is a graph proof, not proof that removing any edge preserves behavior. The #395 changes include `scripts/work-packages.sh` and `skills/develop-issue/references/implement-parallel.md`; those are mutation evidence for the planning and contracts roots, but no isolated coverage result proves an edge can be removed.

| Edge | Repository evidence and remaining proof gap |
| --- | --- |
| planning → pr | `scripts/work-packages.sh` implements branch/worktree lifecycle; `skills/develop-issue/references/implement-parallel.md` directs merger through it. `tests/test-merge-reconcile.sh` and `tests/test-auto-recovery.sh` cover PR lifecycle. No mutation test proves this edge removable. |
| planning → herdr | `implement-parallel.md` directs `work-packages.sh create` before `herdr-context.sh open`; `tests/test-herdr-workflow.sh` exercises that chain. No narrowing proof. |
| pr → selection | `scripts/test-inventory.sh` and `scripts/selection-report.sh` are selection logic; `tests/test-selection-report.sh` checks graph consistency, but a runtime call from every PR path is unproven. No narrowing proof. |
| selection → timing | `tests/test-verify-tasks-timing.sh` and `tests/test-selective-eval.sh` are timing coverage of selection behavior; no isolated mutation and coverage proof for removing this edge. |
| contracts → security | `skills/develop-issue/references/implement-parallel.md` names role contracts; `tests/test-permissions.sh` and `tests/test-codex-auth.sh` cover security. Direct effect of the changed contract text is unproven. |
| contracts → herdr | `implement-parallel.md` explicitly calls `herdr-context.sh`, `herdr-agent.sh`, and `herdr-result.sh`; `tests/test-herdr-workflow.sh` covers the chain. No narrowing proof. |
| contracts → audit | `scripts/compliance-matrix.sh`, `scripts/neutrality-matrix.sh`, and their tests inspect workflow rules; effect of the changed contract is unproven. |
| contracts → contract-tests | `tests/test-auto-contract.sh`, `tests/test-skill-references.sh`, and `tests/test-verify-tasks-contract.sh` are contract checks; no isolated mutation and coverage proof for dropping this edge. |
| herdr → herdr-workflow | `tests/test-herdr-workflow.sh` explicitly exercises `herdr-context.sh` → `herdr-agent.sh` → `herdr-result.sh`; no narrowing proof. |
| herdr → preflight | `tests/test-auto-preflight.sh` configures `tests/fakes/herdr` and runs `scripts/auto-preflight.sh`; no narrowing proof. |
| herdr → auto-e2e | `tests/test-auto-e2e-pipeline.sh` and `tests/test-auto-e2e-roles.sh` cover the Herdr driven AUTO path; isolated dependency proof is unproven. |
| herdr → security | `scripts/permissions.sh`, `scripts/roles.sh`, and `tests/test-permissions.sh` cover permission boundaries; direct mutation and coverage proof is unproven. |
| herdr → audit | `scripts/compliance-matrix.sh` and `tests/test-compliance-matrix.sh` cover audit behavior; direct mutation and coverage proof is unproven. |
| herdr → contract-tests | `tests/test-auto-contract.sh` and `tests/test-evidence-reuse-contract.sh` cover shared workflow contracts; isolated dependency proof is unproven. |
| pr → herdr-workflow | `tests/test-herdr-workflow.sh` exercises `work-packages.sh merge/finalize/cleanup`; no narrowing proof. |
| pr → preflight | `scripts/auto-preflight.sh` and `tests/test-auto-preflight-github.sh` cover PR readiness checks; isolated mutation proof is unproven. |
| pr → auto-e2e | `tests/test-auto-e2e-completion.sh` and `tests/test-auto-e2e-pipeline.sh` cover PR completion; isolated mutation proof is unproven. |
| pr → security | `scripts/permissions.sh` and `tests/test-permissions.sh` cover permission boundaries; isolated mutation proof is unproven. |
| audit → contract-tests | `tests/test-auto-contract.sh` and `tests/test-gate-docs.sh` cover contract documents; direct consumption of audit output is unproven. |

DECISION: no-narrowing

No edge has the full positive dependency, isolated mutation, and coverage proof needed to remove it safely. The 72/80 selection is therefore documented as not safely optimizable here. Keep the inventory `consumes` and `sharedPaths` mappings unchanged. The duplicate AC-1..AC-4 command is handled separately by `CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE` in `scripts/verify-tasks.sh`, with parity measured by `tests/timing/shared-evidence-ab.sh`.
