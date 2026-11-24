# Test inventory contract (format v1)

`scripts/test-inventory.sh` reads a repository's test inventory. The inventory describes ownership, dependency direction, and candidate tests; it does not run tests or add a test runner. The acceptance-verifier now consumes the selection in phase 1 step 3 through `selective-tasks.sh build` then `check`; other consumers still migrate under #172.

## Format

The JSON document has `format: "issue-workflow.test-inventory"`, `schemaVersion: 1`, and four arrays: `domains`, `tests`, `sharedPaths`, and `overrides`. For example:

```json
{
  "format": "issue-workflow.test-inventory",
  "schemaVersion": 1,
  "domains": [
    {"id": "core", "paths": ["src/core"], "configPaths": ["config/core.ini"], "testPaths": ["tests/core"], "interfaces": ["core.api"], "consumes": []}
  ],
  "tests": [
    {"id": "core-unit", "domain": "core", "class": "unit", "cost": "low", "adapter": "shell-internal", "command": {"capability": "verify.focused", "args": "tests/core"}}
  ],
  "sharedPaths": [{"path": "config/shared.ini", "reason": "affects every domain"}],
  "overrides": [{"path": "src/core/legacy", "domain": "core", "reason": "explicit owner"}]
}
```

Domain and test ids are nonempty strings without whitespace and unique within their respective arrays. Each domain has arrays `paths`, `configPaths`, `testPaths`, `interfaces`, and `consumes`. `interfaces` records names for consumers; `consumes` names provider domain ids. Each test refers to an existing domain. `class` is `unit`, `integration`, `contract`, or `e2e`; `cost` is `low`, `medium`, or `high`. An `adapter` is any id matching `^[a-z][a-z0-9-]*$`; `unknown` is reserved. The six documented example adapter ids are `shell-internal`, `python`, `java`, `rust`, `js-ts`, and `unknown`; the script does not restrict adapters to those ids. See [`examples/test-inventory/`](examples/test-inventory/).

`command` is exactly one of `{"capability":"<id>","args":"<opaque>"}` or `{"explicit":"<opaque command>"}`. A capability id must occur in [`capabilities.json`](capabilities.json), which the script reads with `jq`; `verify.focused` is the usual focused command template. `explicit` is opaque and is never executed by the inventory script. An `unknown` adapter needs a nonempty `explicit` command and is reported as `unknown_command` when selected. A missing explicit command for `unknown` makes the inventory invalid.

Paths are repository relative and follow the `evidence-impact.sh` `valid_path` rules: no absolute or drive path, backslash, pipe, backtick, tab, newline, trailing slash, doubled slash, or `.`/`..` segment. Matching uses segment prefixes: `src/a` owns `src/a` and `src/a/x`, but not `src/ab`. A shared path match selects every domain before owner lookup. Otherwise an override takes precedence; the longest matching override wins. Without an override, the deepest matching prefix across every domain's `paths`, `configPaths`, and `testPaths` owns the path. Two domains at that same deepest prefix yield `ambiguous_owner`. Each shared path and override needs a nonempty reason; an override also names an existing domain.

If domain A `consumes` B, the graph contains `EDGE B A`: B provides to A. A changed domain selects itself and its transitive consumers, never its providers. `SELECTION=all` conservatively includes every domain and test, mirroring the `dependency_graph` capability's `generic:all-impacted` fallback in `capabilities.json`.

## CLI and output

Run from the repository root with `jq` available:

```text
bash plugins/issue-workflow/scripts/test-inventory.sh validate <inventory.json>
bash plugins/issue-workflow/scripts/test-inventory.sh graph <inventory.json>
bash plugins/issue-workflow/scripts/test-inventory.sh resolve <inventory.json> --changes <file>
bash plugins/issue-workflow/scripts/test-inventory.sh trace <inventory.json> --changes <file>
bash plugins/issue-workflow/scripts/selection-report.sh explain --selection <selection-raw.md> --inventory <json> [--tasks <tasks.md>] [--evidence-dir <dir>] --out <file>
```

`validate` prints `INVENTORY: OK <domains> <tests>` on success. `graph` prints sorted `EDGE <provider> <consumer>` lines, followed by `ORDER <id>...`, a stable topological order with id ties broken lexically. A cycle is `DIAG cycle <ids>`. Both commands print sorted `DIAG <code> <subject>` lines and exit 3 when the inventory is invalid.

The change file for `resolve` contains `A <path>`, `M <path>`, `D <path>`, or `R <old> <new>` lines. A rename counts both paths; a deletion counts its path. The script does not inspect the filesystem for changed paths. Output order is `SELECTION=selective|all`, sorted `DIAG` lines, sorted `DOMAIN <id> changed|consumer|shared` lines, then sorted `TEST <id> <domain> <class> <cost>` lines. For a widened selection, all domains are printed as `changed`. Sorting uses `LC_ALL=C` and output uses LF endings.

`trace` uses the same change input and ownership rules as `resolve`. It prints `MAP <path> <domain> changed|shared` for an owned path, `MAP <path> * shared` for a shared path, and `MAP <path> - unmapped` when no owner exists. `VIA <consumer> <from> <depth>` records propagation to a consuming domain. A widened selection includes `FALLBACK all:<diag code>`.

`selection-report.sh explain` is report-only: it explains an existing selector result using the inventory trace and may annotate tasks and evidence, but never writes `selection-raw.md`, `selection.md`, or `tasks.md` and never narrows the selection. Its consistency guard compares the selector decisions with traced impact. Exit 0 writes `EXPLAIN_STATUS: OK`; exit 3 writes `EXPLAIN_STATUS: INCONSISTENT <test>`; exit 64 is a usage error. Conservative fallback classes are `shared`, `unknown`, `security`, `release`, `runner`, and `multi-domain`. An inconsistent explanation is diagnostic; it does not change tasks or the verifier verdict.

Valid requests exit 0, including a selective result with `unknown_command` and a result widened by an unmapped path or malformed change line. An invalid inventory exits 3; unreadable inventory or change input also exits 3. Wrong arguments or missing `jq` or capability contract exit 64. An unreadable change file prints `SELECTION=all` and `DIAG invalid_change changes`. A readable but invalid inventory during `resolve` prints `SELECTION=all` with diagnostics, all domains and tests, and exits 3. An unreadable inventory instead prints `DIAG format inventory` and exits 3 before resolution.

## Diagnostics and conservative consequence

The following codes are the closed set emitted by the script. All inventory validation codes make `validate` and `graph` exit 3; during `resolve` they widen to every domain and test and exit 3. Change mapping codes widen selection to all but ordinarily leave `resolve` at exit 0.

| Code | Meaning and consequence |
|---|---|
| `schema_version` | Unsupported schema version; invalid inventory, select all. |
| `format` | Wrong format or malformed structure/input; invalid inventory, select all. |
| `duplicate_id` | Repeated domain or test id; invalid inventory, select all. |
| `unknown_domain` | A consumed or override domain is absent; invalid inventory, select all. |
| `unknown_test_domain` | A test names an absent domain; invalid inventory, select all. |
| `unknown_capability` | A command references an id absent from `capabilities.json`; invalid inventory, select all. |
| `invalid_path` | An inventory path violates the repository path rules; invalid inventory, select all. |
| `ambiguous_owner` | Two domains claim the deepest prefix; invalid inventory or ambiguous change ownership, select all. |
| `override_reason_missing` | Override reason is empty; invalid inventory, select all. |
| `shared_reason_missing` | Shared path reason is empty; invalid inventory, select all. |
| `unknown_command` | A selected test has adapter `unknown`; with a nonempty explicit command, keep selective selection and exit 0. Without it, the inventory is invalid and selection widens to all with exit 3. |
| `missing_command` | Test command is missing or has an unsupported shape; invalid inventory, select all. |
| `invalid_class` | Test class is outside the allowed set; invalid inventory, select all. |
| `invalid_cost` | Test cost is outside the allowed set; invalid inventory, select all. |
| `invalid_adapter` | Adapter id violates the pattern; invalid inventory, select all. |
| `cycle` | Domain dependency graph has a cycle; invalid inventory, select all. |
| `unmapped_path` | No owner matches a changed path; select all. |
| `invalid_change` | Change input is unreadable or a line has invalid syntax/path; select all. An unreadable change file exits 3. |

The inventory script defines selection data and does not execute tests. Selected entries may become direct runner tasks through `selective-tasks.sh build` as described below; other consumers still migrate under #172.

## Change-impact selector

`scripts/change-impact.sh` uses the inventory resolver to choose candidate tests for a first run. Run it with `jq` available from the repository root, or use `-C repo` to change to another repository before reading the inventory:

```text
change-impact.sh [-C repo] select --inventory <file> [--base <rev>] [--head <rev>] [--no-worktree] [--out <file>]
```

`--head` defaults to `HEAD`; `--base` defaults to the resolved head, so an omitted base gives an empty committed diff. The selector reads the committed `base..head` diff with Git rename detection. Unless `--no-worktree` is set, it also reads staged, unstaged, and untracked changes **when the resolved head equals the repository's current `HEAD`**; otherwise `WORKTREE: excluded` and those changes are omitted. `.claude/worktrees` and its descendants are excluded from change collection. The selector keeps Git `A` as `A`, `M` as `M`, and `D` as `D`, converts `T` to `M`, and converts detected `R` or `C` statuses to `R <old> <new>`. For a rename or copy crossing the excluded boundary it records only the included side as `D` or `A`. A rename counts both paths for ownership and fingerprinting. Change records are deduplicated and sorted.

The selector passes those records to `test-inventory.sh resolve`. It also escalates for these conditions:

| Code | Condition |
|---|---|
| `repo_shared_path` | A changed root-level path or a path under a repository-wide shared prefix: `CLAUDE.md`, `.claude/settings.json`, `.github`, or a configured `CLAUDE_ISSUE_IMPACT_SHARED_PATHS` prefix. |
| `untracked_path` | A valid, included untracked path; it is also recorded as an `A` change. |
| `unresolved_ref` | The requested base or head cannot be resolved to a commit. |
| `git_failure` | A Git diff or untracked-file query fails, or a changed-path blob cannot be hashed. |
| `shared_change` | A changed path matches an inventory `sharedPaths` prefix. |
| Resolver codes | Every `DIAG` from `test-inventory.sh resolve` is passed through, including inventory validation and change-mapping codes in the table above. |

Any `DIAG` makes `SELECTION=all` and selects every listed test. The decision reason is `escalated:<first code>`, where the first code comes from the sorted, deduplicated diagnostic lines; if that code is `shared_change`, each test instead gets `shared_change:<domain>`. A resolver result of `SELECTION=all` also widens selection. Without escalation, a changed domain selects its tests and its transitive consumers' tests; other tests are `not_selected`.

Output goes to stdout and, with `--out <file>`, is also copied to that file. Its ordered, LF-terminated grammar is:

```text
SELECTION=selective|all
BASE: <40-hex commit or zero hash>
HEAD: <40-hex commit or zero hash>
WORKTREE: included|excluded
FINGERPRINT: <40 hex>
DIAG <code> <subject>                         # zero or more
CHANGE A|M|D <path> | CHANGE R <old> <new>    # zero or more
DOMAIN <id> changed|consumer|shared           # zero or more, from the resolver
DECISION <test-id> selected|not_selected <reason> <test-fingerprint>
SELECTED: <n>
NOT_SELECTED: <n>
```

`DECISION` has one line per distinct inventory test id/domain pair where both are strings. Its reasons are `not_impacted`, `domain_changed:<domain>`, `consumer_of_changed:<domain>`, `shared_change:<domain>`, or `escalated:<code>`. `DOMAIN` lines are passed through from the resolver; an additional selector diagnostic can widen decisions without changing those domain lines. `not_selected` is never a PASS.

The 40-hex `FINGERPRINT` is `git hash-object` of a canonical LF-terminated record: the inventory file's blob hash (or a zero hash if unavailable), resolved base, resolved head, worktree mode, then each sorted change record (`A|M|D <path>` or `R <old> <new>`, without the output's `CHANGE ` prefix) followed by a space and the blob hash of its first path or `deleted`; a rename has one further `<new> <blob-or-deleted>` line. In included worktree mode blobs come from current files; in excluded mode they come from the selected head. Each test fingerprint is `git hash-object` of `<fingerprint> <test-id>` without a trailing newline.

Exit 0 means selection completed, including an escalation that did not fail Git or the resolver. Exit 3 means an unresolved ref, Git failure, or resolver failure; selection output is still written. Exit 64 means usage or prerequisites are invalid. Reuse/reverify of `evidence-impact.sh` stays separate from first-run selection. The acceptance-verifier consumes this selection in phase 1 step 3 through `selective-tasks.sh build` then `check`; other consumers still migrate under #172.

## Selective verifier tasks

`CLAUDE_ISSUE_TEST_INVENTORY` names the test-inventory JSON and is resolved by `test_inventory_path()`. In phase 1 step 3, the acceptance-verifier runs `selective-tasks.sh build` then `check`:

```text
selective-tasks.sh build --selection <file> --inventory <json> --mandatory <tasks table> --out <tasks.md> --decisions <selection.md>
selective-tasks.sh check --tasks <tasks.md> --out-dir <dir> --criteria-count <n> [--decisions <selection.md>] [--reused AC-<k>[,AC-<k>]...]
```

`build` exits 0 on success, 3 for an input or inventory problem, and 64 for a usage error. `check` exits 0/1/7 for its verdict, 3 for an input or inventory problem, and 64 for a usage error.

`build` reads the inventory with one `jq` process per run, resolves only the selected ids, and fails closed with exit 3 (`malformed inventory`) on a missing, duplicate, non-object or invalid selected entry, an unreadable inventory, or a truncated/mismatched batch result; outputs are unchanged from before.

After `build` in either shadow or active mode, once `tasks.md` exists, the verifier runs `selection-report.sh explain --selection <REPORT .d>/selection-raw.md --inventory <inv> --tasks <REPORT .d>/tasks.md --out <REPORT .d>/selection-report.md`. This explanation is diagnostic only: record exit 3 in `commands.md` without changing tasks or the verdict.

`CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE` is off by default; only `on` enables shared evidence through `verify_task_shared_evidence_enabled`. Unset, `off`, or any other value rolls back to per-task execution. Sharing is eligible only for duplicate-command `AC-<k>` tasks (including a task suffix) of kind `test` or `command` that declare no mutation, have no dependencies or dependents, and are not marked mutating or serial-only. The runner excludes mutation-like commands and scripts marked `# issue-workflow: serial-only`. It fingerprints HEAD, the worktree tree, configuration, the command, and sorted `CLAUDE_ISSUE_` environment before and after the leader runs. The leader evidence has `Shared-Members: <ids>` and `Fingerprint: <fp>`; each member's own `tasks/AC-<k>.md` has `Shared: <leader-id>` and `Fingerprint: <fp>` and points to the leader log. A changed fingerprint blocks members with `shared_fingerprint_drift`; a blocked leader blocks members with `shared_leader_blocked`. `BLOCKED shared_*` is never PASS. The runner prints `verify-tasks: shared_evidence=on groups=<g> members=<m>` or `verify-tasks: shared_evidence=off`, and `aggregate.md` records `SHARED: <members>` when members were shared. `evidence.md` still has one row per AC referencing its own `tasks/AC-<k>.md`; a shared result proves only the command outcome. An AC passes only when its own planned expected result is observed in the shared log.

### Task platform

`CLAUDE_ISSUE_VERIFY_TASK_PLATFORM` selects `native` (default), `wsl`, or `require-wsl`; `verify-tasks.sh run` also accepts the platform mode. Roll back by unsetting the knob or setting `native`. In `wsl` and `require-wsl`, only a `test` task declaring `Mutates: no`, not classified as a mutating command, with a command exactly `bash <repo-relative path>.sh` to an existing script without `..` segments, is WSL eligible. A script line `# issue-workflow: windows-only (<why>)` makes it ineligible. Other tasks run natively with platform reason `kind`, `mutates`, `ineligible_command`, or `windows_only`.

Eligible tasks run in `CLAUDE_ISSUE_WSL_DISTRO` (default `Ubuntu`) against a staged snapshot of HEAD, the worktree tree, and configuration. The runner checks the snapshot again after each WSL task; a mismatch is `BLOCKED wsl_snapshot_drift`, and `aggregate.md` records `WSL_DRIFT: <n>` when drift occurred. If staging is unavailable, `wsl` falls back to native with `Fallback-Reason: <reason>` in task evidence; `require-wsl` instead records `BLOCKED wsl_<reason>` (for example, `wsl_staging_failed`).

Task evidence records `Platform: native|wsl` and `Backend: git-bash | wsl:<distro>`, plus `Snapshot: head=<h> tree=<t> config=<c> attempt=<a>` for WSL tasks and `Fallback-Reason: <reason>` only on fallback. Outside `native` mode, the runner prints `verify-tasks: platform=<mode> wsl=<n> native=<n> fallback=<n> wsl_blocked=<n> distro=<d|->`. `BLOCKED wsl_*` and `Fallback-Reason` are never PASS; a WSL PASS counts only with a matching `Snapshot:` line.

### Direct focused tasks

For a selected `verify.focused` entry, `shell-internal` keeps its `test` task with `bash <args>`. For another adapter, `build` uses `scripts/focused-adapters.sh` to check the adapter, target, and configured runner. Only `python` is currently known. When `CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER=python`, `CLAUDE_ISSUE_FOCUSED_TEST_RUNNER` supplies a safe argv prefix, and the target is valid, the row is a `test` task running `bash <quoted focused-test.sh path> run python <args>`. The runner value is configuration, not a core default. Unknown adapters, missing or mismatched configuration, unsafe runner argv, and invalid targets conservatively keep a `subagent` row with `capability:<test-id> <args>`; other capability entries also stay subagent tasks.

For `python`, `<args>` is one pytest node id matching `^[A-Za-z0-9_][A-Za-z0-9_./-]*\.py(::[A-Za-z_][A-Za-z0-9_]*){1,2}(\[[A-Za-z0-9_.,+=-]*\])?$`: a repository-relative `.py` path, one or two `::` identifiers, and an optional bracketed parameter id. The path cannot be absolute, drive-prefixed, tilde-prefixed, contain a doubled slash, backslash, or `..` segment. At execution, `focused-test.sh run <adapter> <target>` also requires the target to be a regular, non-symlink file inside the repository. It checks the configured runner command and its `--version` probe before passing the node id as one argument.

The direct runner exits 78 and reports `BLOCKED <reason>` for `unknown_adapter`, `adapter_mismatch`, `missing_runner_config`, `unsafe_runner`, `invalid_target`, `target_missing`, `missing_interpreter`, `missing_runner`, `invalid_timeout`, `not_runnable`, or `timeout`. `invalid_timeout` means a configured `CLAUDE_ISSUE_FOCUSED_TEST_TIMEOUT` is not a positive integer; `timeout` means the optional timeout command returned 124. Python runner exits 2 through 5 become `not_runnable`; other exits propagate. When `VERIFY_TASK_BLOCKED_FILE` is set, the runner writes the reason there for `verify-tasks.sh` to record as BLOCKED.

`selection.md` contains these lines and table header:

```text
SELECTION: <mode>
FINGERPRINT: <fp>
| Test | Decision | Reason | Fingerprint | Task | Evidence |
```

`selection-check.md` contains this table header and these lines:

```text
| Check | Subject | Result |
NOT_SELECTED: <n>
SELECTION_VERDICT: PASS|FAIL|BLOCKED
```

## Full-gate policy

After selection, the verifier runs `full-gate-policy.sh decide --mode ci|local (--selection <selection-raw.md> | --no-selection <reason-token>) --out <full-gate.md>`. It writes `full-gate.md` on every attempt, including attempts whose phase 1 fails. The record has this format:

```text
FULL_GATE_POLICY: 1
HEAD: <git commit>
CONFIG_FINGERPRINT: <40-hex hash or unavailable>
FULL_GATE_MODE: ci|local
RISK: isolated|domain|cross-domain|full
TRIGGER: <code> <subject>                   # one or more, sorted and unique
FULL_GATE_DECISION: local_required|deferred_to_ci
REASON: no_required_ci|required_ci_on_head|required_ci_unreliable:<code>
```

| Risk | Trigger codes | Meaning |
|---|---|---|
| `isolated` | `no_changes`, `single_domain` | No changed paths, or one changed domain with no consumers. |
| `domain` | `consumer_domains` | One changed domain also affects consumer domains. |
| `cross-domain` | `multiple_domains` | More than one changed domain. |
| `full` | `shared_change`, `stale_selection`, `selection_all`, `unknown_impact`, `ci_config_change`, `runner_change`, `security_change` | Shared paths, stale/widened/malformed or unavailable selection, unmapped changes, or a matched CI, runner or security path. `unknown_impact` subjects include `risk_paths_malformed`, `malformed_selection`, `unmapped_change`, or the supplied no-selection reason token. |

| Mode and condition | Decision | Reason |
|---|---|---|
| `local`, any risk | `local_required` | `no_required_ci` |
| `ci`, no `ci_config_change`, `runner_change`, or `unknown_impact risk_paths_malformed` trigger | `deferred_to_ci` | `required_ci_on_head` |
| `ci`, one of those unreliable-CI triggers | `local_required` | `required_ci_unreliable:ci_config_change`, `required_ci_unreliable:runner_change`, or `required_ci_unreliable:risk_paths_malformed` (in that precedence) |

`CLAUDE_ISSUE_RISK_PATHS` adds `;`-separated `ci|runner|security=<glob>` entries to the built-in path patterns; malformed entries cause `unknown_impact risk_paths_malformed`. `full-gate.md` binds the decision to `HEAD:` and `CONFIG_FINGERPRINT:`. Before writing the report, the verifier compares its `HEAD:` with `git rev-parse HEAD` and reruns a stale decision. A failed or unreadable decision fails closed to `local_required`. Evidence reuse separately requires an unchanged snapshot `CONFIG:` fingerprint; `evidence-impact.sh` marks changed configuration `config_changed` for reverification. Reuse never skips a new full-gate decision.

In ci mode, `deferred_to_ci` leaves `FULL_GATE: CI_PENDING`. If the decision is `local_required` and phase 1 passes, the verifier runs the local full gate exactly once; a pass adds `LOCAL_FULL_GATE: PASS` while `FULL_GATE: CI_PENDING` and `VERIFICATION: READY_FOR_CI` remain. A failed local gate is `FULL_GATE: FAIL` and `VERIFICATION: FAIL`. Both `commands.md` and the report index carry `FULL_GATE_DECISION: <decision> | risk: <RISK> | reason: <REASON>` even when phase 1 fails and the gate is skipped. The required PR-CI check on the exact head remains required in every ci-mode case: there is no bypass.

## Full-gate deduplication

`CLAUDE_ISSUE_GATE_DEDUP=on` opts active selection into `scripts/gate-dedup.sh`; unset, `off`, or any other value disables it (default `off`). After `full-gate-policy.sh decide`, `prove --selection <selection-raw.md> --inventory <inventory.json> --tasks <tasks.md> --full-gate <full-gate.md> --out <dedup.md>` checks that `SELECTION=all`, the decision is `local_required`, and the configured parallel gate command is provably equivalent to every selected `SEL-` test. It checks the current `HEAD`, verified `TREE`, and `CONFIG_FINGERPRINT`, inventory coverage, command equivalence, and the parallel gate's `--list` partition. `GATE_DEDUP: on reason=shared_gate` permits `apply --tasks <tasks.md> --dedup <dedup.md>`; `GATE_DEDUP: off reason=<code>` keeps all selected tasks. Off reasons include `disabled`, `selection_not_all`, `decision_not_local`, `release_target`, `head_drift`, `tree_drift`, `config_drift`, `gate_command_unprovable`, `coverage_mismatch`, `dynamic_collection`, and `command_not_equivalent`. `selective_only` and `release_ci_required` remain unchanged.

`apply` removes only proven duplicate `SEL-` rows and writes `deferred.md`; `ALWAYS-` and `AC-` tasks, including security, browser, and test-integrity checks, are never deferred. Phase 1 runs the remaining tasks, then `selective-tasks.sh check --deferred <dedup.md>` reports `SELECTION_VERDICT: PENDING_FULL_GATE` (exit 5) when all executed work passes. That pending verdict allows phase 2 to run but is never a final pass. Phase 2 runs the parallel gate exactly once through `run-quiet.sh`; `reconcile --dedup <dedup.md> --gate-log <run-quiet log> --full-gate-result PASS|FAIL|SKIPPED --out <dedup-evidence.md>` binds each deferred result to `HEAD`, `TREE`, `CONFIG_FINGERPRINT`, and `SET_HASH`. The final `selective-tasks.sh check --deferred <dedup-evidence.md>` must report `SELECTION_VERDICT: PASS` before `VERIFICATION: PASS`; the local full gate must also be `FULL_GATE: PASS`. If phase 1 fails or blocks, the gate stays skipped and deferred rows become `BLOCKED not_executed`, never `PASS`; missing or drifted evidence cannot pass. To roll back, set `CLAUDE_ISSUE_GATE_DEDUP=off` (the default).

## Core integration gate

The opt-in [core integration gate contract](core-gate-contract.md) defines the repository-relative manifest, core evidence, phase-1 decision matrix, and verdict mapping. `full-gate-policy.sh core-decide` writes `core-decision.md` after phase 1 without rewriting `full-gate.md`. The complete gate remains `CLAUDE_ISSUE_VERIFY_CMD` or `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD`; release PRs still require their exact-head CI check.

## Shadow mode and rollout

`selective_mode()` in `scripts/config.sh` reads `CLAUDE_ISSUE_SELECTIVE_MODE`. `off` runs no selection and keeps the pre-#208 behaviour. `shadow` is the default: selection is computed and compared, but the full gate still decides verification. Only the explicit value `active` activates task selection. Unset or any other value is treated as `shadow`. In shadow mode, the verifier writes selection decisions to `selection.md` and the unexecuted selected task table to `shadow-tasks.md`; it keeps the planned focused tests in `tasks.md`.

`scripts/selective-shadow.sh compare --decisions FILE [--actual FILE] --full-gate PASS|FAIL|BLOCKED --out FILE` writes `shadow.md` with this exact layout (the rows are sorted by test ID):

```text
SHADOW: 1
HEAD: <40-hex commit>
FINGERPRINT: <40-hex hash>
SELECTION: selective|all
FULL_GATE: PASS|FAIL|BLOCKED

| Test | Predicted | Actual | Outcome |
|---|---|---|---|
| <test-id> | selected|not_selected | PASS|FAIL|FLAKY|MISSING | caught|extra|saved|false_negative|escalate |
TESTS: <n>
SELECTED: <n>
FALSE_NEGATIVES: <n>
ESCALATIONS: <n>
SHADOW_VERDICT: PASS|FAIL|ESCALATE
```

With `--actual FILE`, actual results come from that file; an absent test result is `MISSING`. Without it, a passing full gate gives every test `PASS`, while a failed or blocked full gate gives `MISSING`. Per row, `FAIL` + `selected` is `caught`, `PASS` + `selected` is `extra`, `PASS` + `not_selected` is `saved`, and `FAIL` + `not_selected` is `false_negative`; every other valid combination is `escalate`. The verdict is `FAIL` if any row is a false negative, otherwise `ESCALATE` if any row escalates, otherwise `PASS`.

`scripts/selective-shadow.sh aggregate SHADOW...` validates and sums one or more `shadow.md` files, then prints:

```text
SHADOW_RUNS: <n>
TESTS: <n>
SELECTED: <n>
NOT_SELECTED: <n>
FALSE_NEGATIVES: <n>
ESCALATIONS: <n>
FULL_GATE_RUNS: <n>
SHADOW_AGGREGATE: PASS|FAIL|ESCALATE
```

`FULL_GATE_RUNS` counts records whose `FULL_GATE` is `PASS` or `FAIL`. The aggregate verdict uses the same false-negative, escalation, then pass precedence. Both commands exit 0 for `PASS`, 1 for `FAIL`, 7 for `ESCALATE`, 3 for malformed input, and 64 for usage errors. Keep the default at `shadow`; opt in with `CLAUDE_ISSUE_SELECTIVE_MODE=active` only after your own shadow runs produce `SHADOW_AGGREGATE: PASS` and exit 0 from `selective-shadow.sh aggregate`. To roll back, set the mode to `shadow` or `off`.
