# selective-tasks build: jq starts (issue #337)

The legacy builder (frozen as `tests/fixtures/selective-tasks/legacy-selective-tasks.sh`) starts jq 1 + 4..6 times per selected test (O(N)); the new `scripts/selective-tasks.sh build` resolves all selected tests with one batched jq per build. The `small` scenario selects 1 test on a 2-test inventory; `full-fallback` uses `SELECTION=all` over the repo inventory `tests/inventory/test-inventory.json`. A PATH shim counts jq starts by logging one line per start and executing the real jq.

## Reproduction

Run from the repository root:

```sh
bash plugins/issue-workflow/tests/timing/selective-tasks-jq.sh
```

The script prints the table and the JQ_STARTS_NEW_MAX line. It exits non-zero if the new builder starts jq more than once.

## Measurement

Run 2026-11-09, Windows Server 2022, Git Bash, jq-1.8.2.

| Scenario | Selected | Legacy jq starts | New jq starts | Legacy ms | New ms |
|---|---:|---:|---:|---:|---:|
| small | 1 | 4 | 1 | 1422 | 1186 |
| full-fallback | 75 | 451 | 1 | 53050 | 5453 |

## Invariant

New starts are 1 independent of N: the batched builder starts exactly one jq process per build, whether 1 or 75 tests are selected.

JQ_STARTS_NEW_MAX: 1
