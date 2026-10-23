# Test inventory contract (format v1)

`scripts/test-inventory.sh` reads a repository's test inventory. The inventory describes ownership, dependency direction, and candidate tests; it does not run tests or add a test runner. Existing consumers do not use it yet. Consumer migration is follow-up work in #206 and #172.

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
```

`validate` prints `INVENTORY: OK <domains> <tests>` on success. `graph` prints sorted `EDGE <provider> <consumer>` lines, followed by `ORDER <id>...`, a stable topological order with id ties broken lexically. A cycle is `DIAG cycle <ids>`. Both commands print sorted `DIAG <code> <subject>` lines and exit 3 when the inventory is invalid.

The change file for `resolve` contains `A <path>`, `M <path>`, `D <path>`, or `R <old> <new>` lines. A rename counts both paths; a deletion counts its path. The script does not inspect the filesystem for changed paths. Output order is `SELECTION=selective|all`, sorted `DIAG` lines, sorted `DOMAIN <id> changed|consumer|shared` lines, then sorted `TEST <id> <domain> <class> <cost>` lines. For a widened selection, all domains are printed as `changed`. Sorting uses `LC_ALL=C` and output uses LF endings.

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

This contract defines selection data only. It adds no runner, and migration of consumers remains follow-up work in #206 and #172.
