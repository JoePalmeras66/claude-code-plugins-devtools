# Stack reference fixtures

## Purpose

These are minimal stack reference projects for issue-workflow. `plugins/issue-workflow/tests/test-stack-fixtures.sh` exercises them with stub runners in temporary directories; its runner helper is `plugins/issue-workflow/tests/lib/stack-runner-stub.sh`.

## Fixture schema

Each fixture lives in `plugins/issue-workflow/tests/fixtures/stacks/<id>/` and has a `fixture.json`:

- `id` names the fixture. `stack` is the corresponding `plugins/issue-workflow/scripts/stack-proposals.sh` stack ID, or `custom`. `family` identifies the language family.
- `env` maps `CLAUDE_ISSUE_*` names to values. For the five known stacks, values match `stack-proposals.sh <stack>`, except that `CLAUDE_ISSUE_SOURCE_ROOTS` and `CLAUDE_ISSUE_TEST_ROOTS` are fixed to the project layout below. `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD` appears only where `stack-proposals.sh parallel` emits it. `custom-runner` has explicit values because `custom` is not a proposal stack ID.
- `commands.focused` selects a passing test; `commands.failing` focuses the intentional failing test; `commands.parallel` appears only for a stack with a parallel command. No command contains `|`.
- `runners` lists executables replaced by the stub. It is empty for `custom-runner`, which uses its own `verify.sh`.
- For toolchain fixtures, `stub` supplies `pass` and `fail` output lines for `full`, `focused`, and `failing`, plus `parallel` when supported. The lines use that stack's real log format and match its `CLAUDE_ISSUE_SIGNAL_PATTERN`. `custom-runner` has no `stub` field because `verify.sh` itself emits `CHECK PASS`, `CHECK FAIL`, `VERIFY OK`, and `VERIFY FAILED` lines matching its signal pattern.

| Fixture | SOURCE_ROOTS | TEST_ROOTS | Reason it differs from the proposal |
| --- | --- | --- | --- |
| python-pytest | `src tests` | `tests` | The proposal's generic roots are pinned to this fixture's `src/` and `tests/` layout. |
| spring-boot-gradle | `src` | `src/test` | The proposal's generic roots are pinned to this fixture's `src/` and `src/test/` layout. |
| spring-boot-maven | `src` | `src/test` | The proposal's generic roots are pinned to this fixture's `src/` and `src/test/` layout. |
| rust-cargo | `src tests` | `tests` | The proposal's generic roots are pinned to this fixture's `src/` and `tests/` layout. |
| js-ts-jest | `src test` | `test` | The proposal's generic roots are pinned to this fixture's `src/` and `test/` layout. |
| custom-runner | `lib checks` | `checks` | There is no custom proposal; these explicit roots match the fixture's `lib/` and `checks/` layout. |

The intentional failing test is skipped by default. With `ISSUE_WORKFLOW_FIXTURE_FAIL=1`, it fails in both the real project and the stubbed run.

The Python fixture's `tests/test_focus.py` supports direct runs by focused node id; set `ISSUE_WORKFLOW_FIXTURE_MARKER` to a file path to append each selected test's pytest node id (for example, `tests/test_focus.py::TestOps::test_marker`) on one line.

## Stub contract

`STACK_STUB_FIXTURE` points to the copied `fixture.json`. `STACK_STUB_LOG` is a file to which the stub appends `argv0 args` for each call. The recognized modes are `full`, `focused`, `parallel`, and `failing`, where supported by the fixture. With `ISSUE_WORKFLOW_FIXTURE_FAIL=1`, the stub prints the matching fail line and exits 1; unknown argv exits 127. The custom fixture runs `verify.sh` directly and has no replaced executable.

## Stub and real toolchains

This suite uses stubs locally and in `.github/workflows/ci.yml`. Real-toolchain CI matrix runs and the aggregate required gate are owned by issue #241.

## Adding a stack

1. Create a new directory under `plugins/issue-workflow/tests/fixtures/stacks/`.
2. Add a `fixture.json` following the schema above, including only supported commands and stub modes.
3. Add a minimal project with an intentional failing test guarded by `ISSUE_WORKFLOW_FIXTURE_FAIL`.
4. Add its actual source and test roots to the table above.

Each stack is added through its fixture; no core file needs a per-stack patch. A plugin version bump is unnecessary because these changes are confined to `tests/`.
