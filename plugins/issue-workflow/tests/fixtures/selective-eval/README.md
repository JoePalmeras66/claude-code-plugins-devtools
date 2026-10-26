# Selective evaluation matrix

`matrix.json` contains deterministic seeded outcomes for the five shipped inventory families. `actual` is the full-suite result after each change; no stack command is run. `PASS` and `FAIL` are definite outcomes, while `FLAKY` and `MISSING` require escalation. A negative case has a real change with passing tests outside its selected domain.

`durationsMs` is a fixed per-test fixture in milliseconds. The Python, Java, Rust, and JS/TS figures are stub-run estimates for the issue #171 stack fixtures. The shell values use the recorded `test-herdr-smoke.sh` median (124 ms) and `test-issue-workflow.sh` median (236302 ms) in `timing/profile.md` as fixed low and integration-class stand-ins. These figures are deterministic modeling inputs, not fresh timing measurements. Before means all tests in an inventory run; after means only selected tests run. The full gate still runs for every case.

Each `drop_consumes:<domain>` mutation removes that domain's dependency edge from a copy of its inventory. The resulting missed seeded failure must be reported as `FAIL`. Cases and test IDs are sorted for reporting, and the generated report has no clock or machine-specific fields.
