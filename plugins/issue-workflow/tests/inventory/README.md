# Repository test inventory (issue-workflow)

`test-inventory.json` maps every `plugins/issue-workflow/tests/test-*.sh` of this repository to a domain, records which domains consume which, and names the paths whose change must widen selection to the whole suite. The format is described in [`test-inventory-contract.md`](../../test-inventory-contract.md); the inventory is read by `scripts/test-inventory.sh` and `scripts/change-impact.sh`.

- Path: `plugins/issue-workflow/tests/inventory/test-inventory.json`, configured in `.claude/settings.json` as `CLAUDE_ISSUE_TEST_INVENTORY`.
- Mode: `CLAUDE_ISSUE_SELECTIVE_MODE=active` since issue #282. The verifier runs the selected tests plus every mandatory check (acceptance criteria and `ALWAYS-` rows); the local full gate still runs before merge. Evidence, reproduction and invariants: [timing/selective-active.md](../../timing/selective-active.md) (`tests/timing/repo-shadow.sh`, matrix `tests/fixtures/selective-eval/repo-shadow-matrix.json`). Rollback: set the mode back to `shadow` in `.claude/settings.json`.
- Guard: `tests/test-repo-test-inventory.sh` fails when a test file is missing from the inventory, listed twice or stale, has the wrong adapter or command, or is not owned by its own domain. It also fails when a tracked file under `plugins/` or `herdr-plugins/` has no owner, or when the settings no longer point here.

Every test entry has the id `iw-<name>` (from `test-<name>.sh`), `adapter: shell-internal`, and `command: {capability: verify.focused, args: <test path>}`. The selective verifier runs `bash <args>`. `class` and `cost` follow these rules:

- `contract` is for doc and contract greps, `e2e` for the AUTO end-to-end, smoke and Herdr workflow tests, `integration` for tests that build temporary git repositories, and `unit` for everything else.
- `high` cost is `test-issue-workflow`, `test-herdr-workflow`, `test-herdr-agent` and the smoke tests. `medium` is files over 20 KB and integration tests. Everything else is `low`.

## Domains

Ownership follows explicit file paths; a domain consumes the domains it calls or reads, so a change selects the changed domain and its transitive consumers, never its providers.

| Domain | Owns | Consumes | Why it is a separate domain |
|---|---|---|---|
| contracts | agents, roles, skills, README and architecture/contract docs | – | prompt and contract text; no test of its own |
| profiles | `herdr-plugins/issue-workflow-profiles` | – | Herdr profile plugin, tested by `test-profiles.sh` |
| planning | work-packages, repo-inventory, outline, select-issue scripts | – | planning helpers without workflow dependencies |
| summary | workflow-summary, verify-recovery, completion-state | – | run summary and recovery state |
| capabilities | capabilities/stack-proposals scripts, capability contract, stack and capability fixtures | – | stack detection and capability mapping |
| selection | runner, selection and gate scripts, inventory contract and examples, tests/lib, this inventory | – | owns the runner paths; every one of them is also a shared path, so a change selects all |
| security | hooks, permissions, codex-auth, roles.sh, safeguards | contracts, herdr, pr | gates the tool calls of every role; all owned paths are shared |
| pr | atomic-pr, merge-strategy, CI and close scripts, auto-worktree | planning, summary | pull request and merge lifecycle |
| herdr | herdr, herdr-agent, herdr-context, herdr-result, role-recovery, browser-capability, browser fixtures, fakes | contracts, planning, summary, profiles | one domain because the Herdr scripts call each other (herdr-agent.sh calls role-recovery.sh and browser-capability.sh); splitting them would create a cycle |
| herdr-workflow | `test-herdr-workflow.sh` | herdr, pr | end-to-end Herdr workflow test |
| preflight | auto-preflight, dev-server | herdr, pr, summary | AUTO preflight checks |
| auto-e2e | AUTO e2e tests and fixtures | herdr, pr, summary | AUTO pipeline end to end |
| audit | compliance/neutrality matrices, `audit/` | contracts, herdr | compliance audits over contracts and Herdr |
| contract-tests | skill, gate-doc and contract tests | contracts, herdr, audit | greps over contract text |
| timing | `timing/`, tests/timing, benchmark and selective-eval fixtures | – | timing and benchmark tooling |
| release | `.claude-plugin` | – | version bump rule |
| workflow-contract | `test-issue-workflow.sh` | every other domain | the 296 KB cross-cutting contract test; any change selects it |

## sharedPaths

A change to a shared path selects every domain (`DIAG shared_change`, `SELECTION=all`). The list mirrors the runner and security risk paths of `config.sh`'s `risk_paths()`:

- Runner and selection pipeline: `scripts/config.sh`, `run-quiet.sh`, `parallel-gate.sh`, `verify-tasks.sh`, `selective-tasks.sh`, `change-impact.sh`, `test-inventory.sh`, `full-gate-policy.sh`, `evidence-impact.sh`, and `tests/lib`. A fault in any of them can hide the failure of any test.
- Security: `scripts/hooks`, `scripts/permissions.sh`, `permissions.md`, `safeguards.md`, `scripts/codex-auth.sh`, and `scripts/roles.sh` (the role and permission registry).
- Shared contracts: `capabilities.json`, `failure-taxonomy.json`, `test-inventory-contract.md`, and `scripts/dependency-manifests.txt` (an input of the gate fingerprint).
- `tests/fakes`: fake `gh`, `herdr` and clock binaries used by the herdr, pr, preflight and workflow-contract tests.
- `tests/inventory`: this inventory. Any edit can re-map every test.

Changes to `CLAUDE.md`, `.claude/settings.json`, `.github` or any other root-level path always escalate in `change-impact.sh` (`repo_shared_path`). Unmapped paths and untracked files escalate too (`unmapped_path`, `untracked_path`).

## Overrides

`overrides` is empty. Every owner follows from an explicit file or directory path, and no path lies under another domain's prefix while belonging to a different domain.

## Adding a test

1. Add `tests/test-<name>.sh`.
2. Add a `tests[]` entry with id `iw-<name>`, its domain, class, cost, `adapter: shell-internal` and `command: {capability: verify.focused, args: plugins/issue-workflow/tests/test-<name>.sh}`.
3. Add the path to that domain's `testPaths`.
4. If the test exercises a new script, give the script an owner (`paths`) and add any `consumes` edge.
5. Run `bash plugins/issue-workflow/scripts/test-inventory.sh validate plugins/issue-workflow/tests/inventory/test-inventory.json` and `bash plugins/issue-workflow/tests/test-repo-test-inventory.sh`. The latter fails while any test file is missing from the inventory.

## Mapping evidence

The excerpts below are `change-impact.sh select --no-worktree` output (SELECTION, DIAG, DOMAIN and count lines) for committed changes in a temporary repository, using this inventory (66 tests). `tests/test-repo-test-inventory.sh` asserts the same results.

Isolated change to `plugins/issue-workflow/scripts/herdr-agent.sh`:

```text
SELECTION=selective
DOMAIN audit consumer
DOMAIN auto-e2e consumer
DOMAIN contract-tests consumer
DOMAIN herdr changed
DOMAIN herdr-workflow consumer
DOMAIN preflight consumer
DOMAIN security consumer
DOMAIN workflow-contract consumer
SELECTED: 33
NOT_SELECTED: 33
```

Shared contract change to `plugins/issue-workflow/failure-taxonomy.json`:

```text
SELECTION=all
DIAG shared_change plugins/issue-workflow/failure-taxonomy.json
DOMAIN audit shared
... (all 17 domains shared)
DOMAIN workflow-contract shared
SELECTED: 66
NOT_SELECTED: 0
```

Mixed change to `scripts/herdr-agent.sh`, `scripts/atomic-pr.sh` and `roles/issue-planner.md`:

```text
SELECTION=selective
DOMAIN audit consumer
DOMAIN auto-e2e consumer
DOMAIN contract-tests consumer
DOMAIN contracts changed
DOMAIN herdr changed
DOMAIN herdr-workflow consumer
DOMAIN pr changed
DOMAIN preflight consumer
DOMAIN security consumer
DOMAIN workflow-contract consumer
SELECTED: 39
NOT_SELECTED: 27
```

Adding an unmapped path such as `plugins/issue-workflow/new-dir/x.md` to the mixed change widens it to `SELECTION=all` (`DIAG unmapped_path`). `not_selected` is a decision, never a PASS. Under `active` the verifier runs selected tests plus mandatory checks; the local full gate still runs before merge.
