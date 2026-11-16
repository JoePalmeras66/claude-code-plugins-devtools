# Core gate test fixture

This fixture supplies deterministic inputs for `tests/test-core-gate.sh` and
`tests/test-core-gate-e2e.sh`. It is hermetic: it uses no network connection or
real PostgreSQL instance. The `serial-db` node is only a generic stub.

- `manifest.json` defines the `core` profile, its node commands and dependencies,
  node timeouts, and runner result patterns and exit codes.
- `runner.sh` lists node IDs and simulates each node's result.
- `README.md` documents the fixture controls.

Run `bash plugins/issue-workflow/tests/fixtures/core-gate/runner.sh <node-id>`
from the repository root. Use `--list` or `collect` in place of the node ID to
print one configured node ID per line. The default list comes from
`manifest.json`.

## Switches

- `CORE_GATE_STUB_<NODE>` chooses a behaviour for one node. Uppercase its ID and
  replace every non-alphanumeric character with `_`; for example,
  `CORE_GATE_STUB_UNIT_A=fail` controls `unit-a`.
- `CORE_GATE_STUB_FILE` names a text file with one `<node-id>=<behaviour>` entry
  per line, such as `unit-a=skip`. The first matching entry is used. An
  unreadable file is an error (exit 2).
- `CORE_GATE_STUB_NODES` replaces the `--list`/`collect` output with its
  space-separated node IDs. An empty value produces no IDs.
- `CORE_GATE_STUB_SLEEP` sets the `timeout` sleep duration in seconds; its
  default is 30, longer than the manifest's five-second node timeout.

The per-node environment variable takes precedence over the switch file. If
neither supplies a behaviour, the node passes.

| Behaviour | Output | Exit code |
| --- | --- | ---: |
| `pass` | `PASS <node>` | 0 |
| `fail` | `FAIL <node>: assertion failed` | 1 |
| `skip` | `SKIPPED <node>` | 0 |
| `timeout` | No output; sleeps, then exits | 0 |
| `dependency` | `dependency unavailable: <node>` | 75 |
| `missing` | `runner: command not found` on stderr | 127 |
| Unknown value | `runner: unknown behaviour: <value>` on stderr | 2 |

The manifest's `skipPattern` matches the `skip` output. The `dependency`
behaviour is a stand-in for an unavailable service; it does not contact one.
