# Core gate contract (format v1)

This contract specifies an opt-in core gate. `scripts/core-gate.sh` and `full-gate-policy.sh core-decide` are supplied by later packages; this document and the [generic example manifest](examples/core-gate/manifest.json) do not activate them. The core gate is narrower than the complete gate: `CLAUDE_ISSUE_VERIFY_CMD` and `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD` continue to mean the complete verification gate.

## Configuration and manifest

`CLAUDE_ISSUE_CORE_GATE_MODE` is `off` (default), `shadow`, or `active`; any other value is `off`. `CLAUDE_ISSUE_CORE_GATE_MANIFEST` names a repository-relative JSON file. Missing, unreadable, or invalid manifest data is `core_invalid` in the decision layer. A manifest has `format: "issue-workflow.core-gate"`, `schemaVersion: 1`, and these fields:

| Field | Contract |
|---|---|
| `profiles[]` | Each profile has a unique nonempty `id`, a nonempty `nodes[]`, and may have `collect`, a shell command that prints node ids, one per line. The collected set must match declared node ids for that profile; drift, an empty list, or repeated ids blocks the core gate. |
| `profiles[].nodes[]` | Each node has a unique nonempty `id`, nonempty shell `command`, positive integer `timeoutSeconds`, boolean `serialOnly`, boolean `mutates`, and `requires[]` of existing node ids. Dependencies must be acyclic. A node runs only after its requirements pass; mutation and serial-only constraints govern scheduling. |
| `runner` | `skipPattern` is the runner's skip marker pattern. `assertionExitCodes` and `dependencyExitCodes` are arrays of integer exit codes used to classify observed failures. Exit codes cannot belong to both arrays. |

The manifest and collected ids are validated before execution. Commands in the [example](examples/core-gate/manifest.json) are inert stubs, not project tests. `core-gate.sh validate` validates the manifest and returns its `MANIFEST_FINGERPRINT:`; `tasks` resolves profiles and node order; `exec` records each scheduled node; `evaluate` classifies the evidence and writes `core-gate.md`; `verdict` is the pure final-state mapping below. The runner uses a repository-relative manifest path from `CLAUDE_ISSUE_CORE_GATE_MANIFEST` and never treats a missing manifest as a pass.

## Result and evidence

`core-gate.md` has exactly one `CORE_GATE: PASS|FAIL|BLOCKED` summary. Every node has one evidence record with its id, profile, command, start and finish times, exit code or timeout, skip marker observation, output artifact reference, and class. The record binds the manifest and results with `HEAD:`, `TREE:`, `CONFIG_FINGERPRINT:`, and `MANIFEST_FINGERPRINT:`; it also records the selected profile and sorted collected node ids. `TREE:` is the same verified index-plus-worktree snapshot used by the [full-gate policy](test-inventory-contract.md#full-gate-policy). Duplicate node evidence, missing evidence for a selected node, or a changed collected set cannot be inferred as a pass.

| Node class | Meaning | Core result |
|---|---|---|
| `pass` | The command passed with required evidence. | `PASS` if every node passes. |
| `assertion_failure` | A declared assertion exit code. | `FAIL` |
| `timeout` | The command exceeded `timeoutSeconds`. | `BLOCKED` |
| `unexpected_skip` | The runner reported a skip matching `skipPattern`. | `BLOCKED` |
| `runner_missing` | The declared runner or command cannot start. | `BLOCKED` |
| `dependency_missing` | A required node or dependency is unavailable, or a declared dependency exit code occurred. | `BLOCKED` |
| `test_set_drift` | Collected node ids differ from the manifest or bound evidence. | `BLOCKED` |
| `empty_test_list` | A profile collects no nodes. | `BLOCKED` |
| `duplicate_evidence` | More than one result claims a node. | `BLOCKED` |
| `lost_evidence` | A selected node has no complete result. | `BLOCKED` |
| `invalid_config` | Manifest or runner configuration is invalid. | `BLOCKED` |
| `error` | Any other execution or evaluation failure, including an unclassified nonzero exit. | `BLOCKED` |

**Contract:** `assertion_failure` maps to `CORE_GATE: FAIL`; every other non-`pass` class maps to `CORE_GATE: BLOCKED`. `PASS` requires every selected node to be `pass`. `FAIL` takes precedence over `BLOCKED` if both classes occur: an observed assertion failure stays a gating failure and can never be turned into a pass by an escalated full gate. The record identifies the blocking reason for `core_blocked:<reason>`.

`gating_failure` means a failed check that can determine `VERIFICATION: FAIL`; `diagnostic_full_gate_result` is the observed result of one complete-gate run made only for diagnosis. A diagnostic result is recorded separately and cannot turn `CORE_GATE: FAIL` into a pass. An escalation runs the complete gate as a gating check, not as a diagnostic one.

## Core decision after phase 1

`full-gate-policy.sh core-decide --policy full-gate.md --core core-gate.md --phase1 PASS|FAIL|BLOCKED --out core-decision.md` runs after phase 1. It writes `core-decision.md` atomically and never rewrites `full-gate.md`. The base decision remains authoritative for CI and release requirements. The following table is evaluated top to bottom; the first match wins.

| Condition | `FULL_GATE_DECISION` | `REASON` |
|---|---|---|
| Core mode `off`, unset, or any unknown value | `policy` | `core_inactive` |
| Manifest missing or invalid | `policy` | `core_invalid` |
| Core mode `shadow` | `policy` | `core_shadow` |
| Base decision `release_ci_required` or `deferred_to_ci` | `policy` | Base reason retained. |
| Policy record, core record, and current worktree disagree on `HEAD`, `TREE`, or `CONFIG_FINGERPRINT`; or core `MANIFEST_FINGERPRINT` differs from a fresh `core-gate.sh validate` | `escalate_full_gate` | `core_drift` |
| `CORE_GATE: FAIL` and base `FULL_GATE_MODE: local` | `diagnostic_full_gate` | `core_assertion_failure` |
| `CORE_GATE: BLOCKED` | `escalate_full_gate` | `core_blocked:<reason>` |
| `CORE_GATE: PASS`, phase 1 `PASS`, `RISK: isolated|domain`, no CI, runner, security, unknown-impact, shared-change, or other full-risk trigger, and either base `local_required` with `REASON: no_required_ci` or base `selective_only` | `core_gate_only` | `core_pass` |
| Everything else | `policy` | Base reason retained. |

`core_gate_only` yields `FULL_GATE: NOT_REQUIRED`. `diagnostic_full_gate` runs the complete gate once and leaves the verdict `FAIL` even if that run passes. `escalate_full_gate` runs the complete gate as a conservative gating check and never yields `NOT_REQUIRED`. `policy` follows existing behaviour. A phase-1 failure never gains a pass from any decision.

The atomic `core-decision.md` record contains:

```text
FULL_GATE_CORE: 1
HEAD: <git commit>
TREE: <verified tree>
CONFIG_FINGERPRINT: <configuration fingerprint>
MANIFEST_FINGERPRINT: <manifest fingerprint or unavailable>
BASE_DECISION: <decision from full-gate.md>
RISK: isolated|domain|cross-domain|full
CORE_GATE: PASS|FAIL|BLOCKED|INACTIVE
FULL_GATE_DECISION: core_gate_only|diagnostic_full_gate|escalate_full_gate|policy
REASON: <reason token>
```

## Verdict mapping

`core-gate.sh verdict --core PASS|FAIL|BLOCKED|INACTIVE --phase1 PASS|FAIL|BLOCKED --decision <core-decision> --full-gate PASS|FAIL|TIMEOUT|NONE` is pure: it reads its arguments and decision, then prints `VERIFICATION:`, `FULL_GATE:`, `DIAGNOSTIC_FULL_GATE:`, and `GATING_FAILURE:`. `DIAGNOSTIC_FULL_GATE` is `PASS|FAIL|TIMEOUT|NOT_RUN`; `NONE` maps to `NOT_RUN`. `GATING_FAILURE` is `yes` for a failed phase-1, core assertion, or gating full gate, and `no` otherwise. `BLOCKED` is not a failure assertion. In shadow or off mode, pass `INACTIVE` to preserve existing policy. Rows are evaluated top to bottom; `*` means any value.

| Core | Phase 1 | Decision | `--full-gate` | `VERIFICATION` | `FULL_GATE` | `DIAGNOSTIC_FULL_GATE` | `GATING_FAILURE` |
|---|---|---|---|---|---|---|---|
| `FAIL` | * | * | * | `FAIL` | `SKIPPED` | Input, or `NOT_RUN` for `NONE` | `yes` |
| * | `FAIL` | * | `NONE` | `FAIL` | `SKIPPED` | `NOT_RUN` | `yes` |
| * | `BLOCKED` | * | `NONE` | `BLOCKED` | `SKIPPED` | `NOT_RUN` | `no` |
| `BLOCKED` | `PASS` | `escalate_full_gate` | `PASS` | `BLOCKED` | `PASS` | `NOT_RUN` | `no` |
| `BLOCKED` | `PASS` | `escalate_full_gate` | `FAIL` | `FAIL` | `FAIL` | `NOT_RUN` | `yes` |
| `BLOCKED` | `PASS` | `escalate_full_gate` | `TIMEOUT|NONE` | `BLOCKED` | `BLOCKED` | `NOT_RUN` | `no` |
| `PASS` | `PASS` | `core_gate_only` | `NONE` | `PASS` | `NOT_REQUIRED` | `NOT_RUN` | `no` |
| `PASS|INACTIVE` | `PASS` | `escalate_full_gate` | `PASS|FAIL|TIMEOUT|NONE` | `PASS|FAIL|BLOCKED|BLOCKED`, respectively | `PASS|FAIL|BLOCKED|BLOCKED`, respectively | `NOT_RUN` | `no|yes|no|no`, respectively |
| `PASS|BLOCKED|INACTIVE` | `PASS` | `policy` | * | Existing policy verdict | Existing policy full-gate status | `NOT_RUN` | Existing policy failure status |

`INACTIVE` with `policy` preserves the existing verifier behaviour, including `READY_FOR_CI` and `CI_PENDING` where applicable. The same policy mapping applies when the core result is `PASS` or `BLOCKED` but the decision is `policy`; the core record does not relax that policy. `core_gate_only` with any `--full-gate` value except `NONE` is a usage error before table evaluation. An incompatible decision/result pair or a run that cannot be reconciled with the decision is a usage error or `BLOCKED`, never a pass. A core `FAIL` never prints `VERIFICATION: PASS`.

## Rollout and existing boundaries

Keep the feature off by default. `shadow` records core evidence and a `core_shadow` decision while the existing full-gate policy controls verification. Compare that evidence with complete-gate outcomes before choosing `active`. Roll back immediately with `CLAUDE_ISSUE_CORE_GATE_MODE=off` or by unsetting it; do not change the complete verification commands. Productive activation waits for the real firmenkontakte #422 manifest. This repository's own settings keep the core gate off.

This contract complements the temporary selective-local lane in [#259](../../ISSUE_EXECUTION_ORDER.md), without extending its merge authority. It uses the existing [branch-aware `selective_only` and release policy](roles/acceptance-verifier.md) from #341, the [full-gate risk and snapshot policy](test-inventory-contract.md#full-gate-policy) from #367, and the [complete/parallel gate commands](README.md) from #368. Those behaviours remain defined in their linked contracts; the core decision only consumes their records.
