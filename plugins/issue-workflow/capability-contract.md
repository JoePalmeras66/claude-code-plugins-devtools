# Capability contract

The issue workflow names the work it needs as capabilities. Project commands, URLs and paths enter through configuration; the core treats their values as opaque. The machine-readable contract is `capabilities.json`, and `scripts/capabilities.sh` resolves it. This document describes that interface. Existing consumers are migrated in ISSUE-097 (#172); defining this contract does not change their current execution path.

## Capabilities

The order below is the contract order used by `list` and `map`. A missing or empty configured value takes the stated fallback.

| Capability | Kind | Config key(s) | Required | Fallback when missing/empty |
|---|---|---|---|---|
| `verify.full` | command | `CLAUDE_ISSUE_VERIFY_CMD` | yes | none: exit 64 with the setup hint from `require_config` |
| `verify.focused` | command-template | `CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX` | yes | `verify.full` |
| `verify.parallel` | command | `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD` | no | `verify.full` (serial) |
| `build` | command | `CLAUDE_ISSUE_BUILD_CMD` (new, optional) | no | none: `unconfigured` |
| `lint` | command | `CLAUDE_ISSUE_LINT_CMD` (new, optional) | no | none: `unconfigured` |
| `format` | command | `CLAUDE_ISSUE_FORMAT_CMD` (new, optional) | no | none: `unconfigured` |
| `dev_server.start` | command | `CLAUDE_ISSUE_DEV_SERVER_CMD` | no | none: `unconfigured` |
| `dev_server.ready` | url | `CLAUDE_ISSUE_DEV_SERVER_URL` | no | none: `unconfigured` |
| `source_roots` | paths | `CLAUDE_ISSUE_SOURCE_ROOTS` (`CLAUDE_ISSUE_SOURCE_EXT` is only an optional filter) | yes | none: exit 64 |
| `test_roots` | paths | `CLAUDE_ISSUE_TEST_ROOTS` (new, optional) | no | `source_roots` |
| `dependency_graph` | command | `CLAUDE_ISSUE_DEPENDENCY_GRAPH_CMD` (new, optional) | no | `generic:all-impacted` (every component counts as affected) |
| `changed_components` | command | `CLAUDE_ISSUE_CHANGED_COMPONENTS_CMD` (new, optional) | no | `generic:path-depth` (`CLAUDE_ISSUE_SINGLE_MODE_COMPONENT_DEPTH`, default 2) |
| `verify.focused.adapter` | adapter-id | `CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER` | no | none: `unconfigured` |
| `verify.focused.runner` | argv | `CLAUDE_ISSUE_FOCUSED_TEST_RUNNER` | no | none: `unconfigured` |

## Direct focused runner

`scripts/focused-adapters.sh` holds the direct runner's adapter data; it currently recognizes only `python`. The adapter id and runner argv prefix are configuration values, never core defaults. For example, a project may configure `CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER=python` and `CLAUDE_ISSUE_FOCUSED_TEST_RUNNER=python -m pytest`; these are example values, not values supplied by the workflow. `CLAUDE_ISSUE_FOCUSED_TEST_TIMEOUT` optionally sets a positive integer timeout in seconds. The direct runner does not use `CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX`.

For a selected non-`shell-internal` `verify.focused` inventory entry, `selective-tasks.sh build` makes a direct `test` task only when the adapter is known, matches the configured adapter, the configured runner argv is safe, and the target is valid. Unknown or unconfigured cases retain a `subagent` task with `capability:<test-id> <args>`. See [test-inventory-contract.md](./test-inventory-contract.md) for target and execution details.

## Resolver CLI

From the plugin directory, call `scripts/capabilities.sh list`, `describe <cap>`, `resolve <cap>`, or `map`. `list` prints capability ids in the table order. `describe <cap>` prints its kind, keys, required status and fallback. `map` reads `KEY=value` lines on standard input in the format emitted by `scripts/stack-proposals.sh`. It prints `<capability>=<value>` for each capability whose config key occurs, in contract order, and ignores unknown keys.

`resolve <cap>` reads values only from the process environment or `.claude/settings.json` `env`, through `load_settings_env` in `scripts/config.sh`. It prints exactly three lines:

```text
CAPABILITY=<id>
SOURCE=config:<KEY>|fallback:<id>|generic:<name>|unconfigured
VALUE=<value>
```

`SOURCE` contains one of the alternatives shown, not the literal pipe characters. `VALUE=` is empty for `unconfigured`. A configured value uses `config:<KEY>`; a capability fallback uses `fallback:<id>`; a generic fallback uses `generic:<name>`.

Exit 0 means the capability resolved from configuration, a capability fallback or a generic fallback. Exit 3 means an optional capability has no value and no fallback: its consumer skips that operation. Exit 64 means bad usage, an unknown capability or a missing required capability. An invalid fallback chain, including a cycle or unknown target, also fails with exit 64. `verify.parallel` falling back to `verify.full` means serial execution; a failed parallel gate is never retried serially.

## Fail-closed rules

- The resolver does not infer values from repository files, stack ids or file extensions. A missing or empty value follows only the fallback in the contract.
- Required capabilities without a usable value stop with exit 64. Optional capabilities without a fallback return `unconfigured` and exit 3; consumers skip them rather than inventing a command, URL or path.
- The conservative `dependency_graph` fallback counts every component as affected. The `changed_components` fallback uses path depth, not a language-specific dependency model.
- `CLAUDE_ISSUE_SOURCE_EXT` may filter configured roots, but extensions alone do not establish source or test roots. `test_roots` falls back to configured `source_roots`.

### Not allowed in the core

- `pytest -n auto`
- Gradle-specific worker flags
- Maven Surefire-specific flags
- `cargo test`-specific options
- Jest, Vitest or Playwright-specific worker flags
- Language-specific file extensions as the sole way to identify source or tests

These details belong in project configuration or a setup adapter. They are examples of prohibited core assumptions, not values the resolver supplies.

## Test inventory

The shared test inventory format v1 is defined in [test-inventory-contract.md](./test-inventory-contract.md). Its `command.capability` references existing ids in `capabilities.json`, commonly `verify.focused`; an explicit command remains opaque. An inventory `SELECTION=all` mirrors the existing `dependency_graph` fallback `generic:all-impacted`. The inventory script does not execute tests; the selective task builder can use the configured direct focused runner as described above.

## Setup adapter and examples

`scripts/stack-proposals.sh` is a setup-time adapter. It maps a selected stack to candidate `CLAUDE_ISSUE_*` key values for the user to review or edit. Its `KEY=value` output can be piped to `scripts/capabilities.sh map` to show the corresponding capability names. The resolver does not call the adapter at run time, and these examples are adapter or documentation examples only, never core behavior or defaults.

`scripts/stack-proposals.sh detect [<repo dir>]` inspects the given directory (default `.`) for project markers and prints proposal records:

- `DETECTED: <stack> dir=<d> family=<...>` names a detected stack, its directory relative to the given repository (`.` for the root), and its family (`java`, `js-ts`, `python`, `go`, `rust` or `dotnet`). The known stacks are `gradle`, `maven`, `npm`, `pnpm`, `yarn`, `pytest`, `go`, `cargo` and `dotnet`.
- `EVIDENCE: <stack> dir=<d> <text>` gives the marker or project clue. A nested member with the same stack as an ancestor is represented as `EVIDENCE: <stack> dir=<ancestor> module <rel subdir>` before that ancestor's capability records, rather than as another detection.
- `CAPABILITY: <stack> dir=<d> <cap>=<value>` maps the stack's candidate keys through `capabilities.sh map`. A failed mapping instead prints `CAPABILITY: <stack> dir=<d> unavailable`. Pytest also gets `verify.parallel=python -m pytest -n auto (proposal, requires a parallel-safe suite)` only when `pyproject.toml`, `setup.cfg`, `setup.py`, `tox.ini`, `Pipfile`, `poetry.lock` or `requirements*.txt` declares pytest-xdist.
- `MONOREPO: yes detected=<n>` appears when more than one distinct stack and directory pair is detected; nested same-stack members folded into their ancestor do not increase `<n>`.

Detection checks marker files in the repository root and directories through depth 3, skipping generated and dependency directories. Gradle markers are `build.gradle`, `build.gradle.kts`, `settings.gradle` or `settings.gradle.kts`; Maven uses `pom.xml`; Cargo uses `Cargo.toml`; Go uses `go.mod`; .NET uses `*.sln` or `*.csproj`. A Java detection reports whether `gradlew` or `mvnw` is present. Gradle evidence includes `spring-boot` when its build or settings files contain `org.springframework.boot`, and `junit-platform` when they contain `useJUnitPlatform`. Maven evidence includes `spring-boot` for `spring-boot-starter-parent`, `spring-boot-maven-plugin` or `org.springframework.boot`; `surefire` and `failsafe` for their Maven plugin names; and `junit` for `junit-jupiter` or `<artifactId>junit</artifactId>` in `pom.xml`.

For JS/TS, a `package.json` or npm, pnpm or yarn lockfile triggers detection. Lockfiles take precedence in the order `pnpm-lock.yaml`, `yarn.lock`, `package-lock.json`; without one, `packageManager` in `package.json` selects `pnpm`, `yarn` or `npm`, falling back to `npm`. Evidence includes `jest`, `vitest` or `playwright` when `jest.config.*`, `vitest.config.*` or `playwright.config.*` exists, respectively, or `package.json` names `"jest"`, `"vitest"` or `"@playwright/test"`. It also notes a missing lockfile, `tsconfig.json`, `pnpm-workspace.yaml` or `package.json` workspaces, and `verify` or `test` scripts where present. Python requires pytest evidence in `pytest.ini`, `conftest.py` or a recognized manifest; a manifest without it emits `EVIDENCE: pytest dir=<d> python manifest without pytest` without detecting pytest.

If no stack is detected, the output starts with `DETECTED: unknown dir=. family=unknown`, includes any Python-manifest evidence, Makefile `verify`, `test` or `check` targets, `scripts/verify.sh` and up to five `.github/workflows/*.yml` `run:` lines found at the root, then ends with `NEXT: unknown dir=. explicit commands required: enter every CLAUDE_ISSUE_* value as free text`. A nonexistent repository directory or extra `detect` arguments exit 64.

| Adapter/doc example | Setup proposal and capability mapping |
|---|---|
| Python (`pytest`) | `stack-proposals.sh pytest` proposes `CLAUDE_ISSUE_VERIFY_CMD=make verify` and focused syntax such as `python -m pytest tests/test_foo.py::test_bar -q`. If dependency files show pytest-xdist, `stack-proposals.sh parallel pytest <repo dir>` may propose `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD=python -m pytest -n auto`, which maps to `verify.parallel`. |
| Java (`gradle` or `maven`) | The adapter proposes `./gradlew --console=plain build` or `./mvnw --batch-mode verify` for `CLAUDE_ISSUE_VERIFY_CMD`; both map to `verify.full`. Worker options, if a project needs them, remain configured values. |
| Rust (`cargo`) | The adapter proposes `CLAUDE_ISSUE_VERIFY_CMD=cargo test --all-targets`, which maps to `verify.full`; any runner options stay in the project value. |
| JS/TS (`npm`, `pnpm` or `yarn`) | The adapter proposes `npm run verify`, `pnpm run verify` or `yarn run verify` for `CLAUDE_ISSUE_VERIFY_CMD`, mapping to `verify.full`. Test worker options stay in project configuration. |

To add a stack, supply explicit commands, roots and other needed keys in the session environment or `.claude/settings.json` `env`. A setup adapter may offer candidates, but the user chooses the values. `map` and `resolve` work from keys without a stack id, so neither the contract nor core orchestration needs a new stack branch. Detection supplies evidence and candidate values for setup questions only; the user chooses every value. No parallel command is proposed beyond the evidence-gated pytest-xdist proposal above.

## Migration map

The rows identify existing configuration and the capabilities that can represent it. Consumer migration is follow-up ISSUE-097 (#172); these mappings do not claim that current consumers already call the resolver.

| Existing issue | Capabilities | Current keys | Migration |
|---|---|---|---|
| ISSUE-061 (#117) | `verify.parallel` | `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD` | Preserve the opt-in parallel full gate and serial `verify.full` fallback. Follow-up: ISSUE-097 (#172). |
| ISSUE-064 (#120) | `changed_components`, `dependency_graph` | `CLAUDE_ISSUE_IMPACT_SHARED_PATHS`, `CLAUDE_ISSUE_IMPACT_UI_PATHS`, `CLAUDE_ISSUE_EVIDENCE_REUSE` | Keep conservative impact and evidence invalidation when project-specific graph data is absent. Follow-up: ISSUE-097 (#172). |
| ISSUE-066 (#122) | `verify.parallel`, `dependency_graph` | `CLAUDE_ISSUE_VERIFY_TASK_PARALLEL`, `CLAUDE_ISSUE_VERIFY_TASK_JOBS` | Keep task concurrency controls and dependency ordering when verification tasks migrate. Follow-up: ISSUE-097 (#172). |
