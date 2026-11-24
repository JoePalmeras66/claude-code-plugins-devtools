# Runner events contract (`iw.runner-event` version 1)

`scripts/runner-events.sh` records the timing of one run of a verification runner (`parallel-gate`, `verify-tasks` or `local-gate`) as append-only JSON lines and turns them into one `timing.json` report. The events are objective runner facts: they need no agent lifecycle event, no Herdr pane and no attempt fence, and they never decide whether a gate passed; the runner's own exit code stays authoritative.

## Library

Source the script; sourcing defines only `runner_event*` functions and `RUNNER_EVENTS_*`/`_RE_*` variables and runs nothing. Every function returns 0, never prints, starts no process on its hot path (no `jq`; builtin JSON escaping and one `printf` per line) and changes no shell option, also under `set -euo pipefail`.

| Function | Effect |
|---|---|
| `runner_events_init <dir> <runner>` | `<runner>` is `parallel-gate`, `verify-tasks` or `local-gate`. An empty `<dir>` falls back to `CLAUDE_ISSUE_RUNNER_EVENTS_DIR`. Creates `<dir>/<run_id>/` with `run_id=<runner>-<epoch ms>-<pid>`, writes `RUN_START` to `run.jsonl` and sets `RUNNER_EVENTS_RUN_DIR` (the run directory) and `RUNNER_EVENTS_RUN_ID`. Both are empty when events are disabled or the directory cannot be created; every other function is then a no-op. |
| `runner_event_queued <key> <id> <group>` | `QUEUED` |
| `runner_event_start <key> <id> <group>` | `START` |
| `runner_event_end <key> <id> <group> <exit> <status> <start_ms> [reason] [platform] [backend] [fallback_reason]` | `END`; `<exit>` `-` (or any non-integer) becomes JSON `null`, `<start_ms>` is the `t_ms` of the matching `START` (`-` when unknown). Optional `reason` is recorded only when it matches lowercase `[a-z_]+` (for example, `not_run_due_to_fail_fast`); `platform` only when `native` or `wsl`; `backend` only when `git-bash` or `wsl`; `fallback_reason` only when it matches lowercase `[a-z_]+`. Pass an empty `reason` to supply later fields without recording a reason. Invalid optional values are silently omitted. |
| `runner_event_fail_fast <trigger-id> <trigger-exit> <not-run-csv>` | `FAIL_FAST` in `run.jsonl`; `trigger` is the triggering task id, `trigger_exit` is its integer exit code, and `not_run` is an array of task ids from the comma-separated list (empty list gives `[]`) |
| `runner_events_finish <exit> [status]` | `RUN_END`; without a status, exit 0 is `PASS`, 124 `TIMEOUT`, 130 `INT`, 143 `TERM`, anything else `FAIL` |

`<key>` names the per-worker file `<run dir>/<key>.jsonl` (characters outside `A-Za-z0-9_.-` become `_`; the key `run` becomes `_run`). Each per-worker file is written only by the one worker that owns the key; `run.jsonl` only by the runner's main process. Every line is one complete `O_APPEND` write, so concurrent workers never interleave. `<group>` is `parallel` or `serial`; any other value is recorded as `null`.

Knobs: `CLAUDE_ISSUE_RUNNER_EVENTS=off` writes nothing; `CLAUDE_ISSUE_RUNNER_EVENTS_DIR` is the default events directory; `CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID` becomes `parent_run_id` (a nested runner); `CLAUDE_ISSUE_RUNNER_FAKE_CLOCK=<file>` reads the current time in milliseconds from that file (test fixtures only).

## Event line

One JSON object per line:

| Field | Value |
|---|---|
| `schema` | `"iw.runner-event"` |
| `version` | `1` |
| `event` | `RUN_START`, `QUEUED`, `START`, `END`, `FAIL_FAST`, `RUN_END`, `REPORT_END` |
| `run_id` | `<runner>-<epoch ms>-<pid>` |
| `parent_run_id` | from `CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID`, else `null` |
| `runner` | `parallel-gate`, `verify-tasks` or `local-gate` |
| `attempt` | `{ctx,generation,attemptId}` parsed from the token `<ctx>:<generation>:<attemptId>` in `CLAUDE_ISSUE_ATTEMPT_FENCE`, else `null` |
| `herdr_pane` | from `HERDR_PANE_ID`, else `null` |
| `id` | test file path or task id; `null` on run events |
| `group` | `parallel` or `serial`; `null` on run events |
| `seq` | counter of the writing process, rising within one file |
| `clock` | `epochrealtime` (bash `EPOCHREALTIME`), `date` (`date +%s`, second resolution) or `fake` |
| `t_ms` | epoch milliseconds of the event |
| `reason` | optional on `END`; lowercase `[a-z_]+` only |
| `platform` | optional on `END`; `native` or `wsl` only |
| `backend` | optional on `END`; `git-bash` or `wsl` only |
| `fallback_reason` | optional on `END`; lowercase `[a-z_]+` only |
| `trigger`, `trigger_exit`, `not_run` | on `FAIL_FAST`: triggering task id, integer exit code, array of task ids that did not run |

`END` adds `start_ms`, `duration_ms`, `exit` and `status`, and may add `reason`, `platform`, `backend` and `fallback_reason` when each value is valid. Invalid optional values are omitted independently. `FAIL_FAST` adds `trigger`, `trigger_exit` and `not_run`; `RUN_END` adds `exit` and `status`. Statuses are `PASS`, `FAIL`, `BLOCKED`, `TERM`, `INT` and `TIMEOUT`; the report adds `NOT_STARTED` and `MISSING_END`. Only `PASS` is a pass: `FAIL`, `BLOCKED`, `TERM`, `INT`, `TIMEOUT`, `NOT_STARTED` and `MISSING_END` are never PASS. A not-run task is never PASS. A duration that did not run is `null`, never 0: `NOT_STARTED`, `MISSING_END`, and a `BLOCKED` task that never started have `duration_ms`/`active_ms` `null`; a non-PASS status never reports `0`. A task that starts and self-reports `BLOCKED` through `VERIFY_TASK_BLOCKED_FILE` instead has a real `START` and measured `duration_ms`/`active_ms`. Its task evidence records `Exit: -` and measured `Ms`; its runner `END` records the actual process exit code.

## Privacy

No command, argument or stdout/stderr content or length is ever copied into an event or the report, and no environment value other than the listed ids (`CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID`, `CLAUDE_ISSUE_ATTEMPT_FENCE`, `HERDR_PANE_ID`). A runner passes only task ids, the key, the group, exit codes, status and the constrained optional END fields.

## Report

`bash scripts/runner-events.sh report <run dir> [--out FILE]` (uses `jq`) reads `run.jsonl` and every `<key>.jsonl` of the run directory, orders the events by `t_ms` and `seq`, prints the report and writes it atomically (mktemp + mv) to `FILE`, by default `<run dir>/timing.json`, then appends `REPORT_END` to `run.jsonl`.

| Field | Meaning |
|---|---|
| `schema`, `version` | `"iw.runner-timing"`, `1` |
| `status` | the `RUN_END` status, `MISSING_END` without `RUN_END` |
| `pass` | true only when `status` is `PASS`, every task is `PASS`, `invalid_lines` is 0 and `fail_fast` is `null` |
| `fail_fast` | `null` without `FAIL_FAST`; otherwise `trigger`, `trigger_exit` and `not_run` from the last `FAIL_FAST` event of the run |
| `total_wall_ms` | `RUN_END − RUN_START`, never a sum of task spans; `null` without `RUN_END` |
| `queue_wait_ms` | per id: `START − QUEUED`, `null` when either is missing |
| `active_ms` | per id: the task duration, `null` when it did not run |
| `platforms` | counts tasks with each recorded `platform` (`native` and/or `wsl`); `{}` when none have a platform |
| `parallel_span_ms`, `serial_ms` | union of the spans of the `parallel` respectively `serial` tasks, so overlapping spans are not summed; `null` when none ran |
| `report_end_ms` | time of the report |
| `tasks` | per id: `id`, `group`, `status`, `exit`, `reason`, `platform`, `backend`, `fallback_reason` (each from `END`, or `null` when absent), `queued_ms`, `start_ms`, `end_ms`, `queue_wait_ms`, `active_ms` |
| `missing`, `aborted` | ids with `START` but no `END`, status `MISSING_END`; `aborted` when the `RUN_END` status is `TERM` or `INT`, otherwise `missing` |
| `not_started` | ids with `QUEUED` but no `START`, status `NOT_STARTED` |
| `invalid_lines` | torn or unparseable lines; they never become PASS |
| `correlation` | `run_id`, `parent_run_id`, `runner`, `attempt`, `herdr_pane`, `clock` of `RUN_START` |

Each id has at most one `START` and one `END`; the first of each counts. An `END` status outside the status set is reported as `FAIL`.

Stale guard (as `attempt-fence.sh`): when this run carries an attempt and `FILE` already holds a report of the same `ctx` with a higher `attempt.generation`, the report exits 5 with `{"error":"stale_attempt"}` and leaves `FILE` byte-identical; a stale generation never overwrites the current one. Without attempt data (no fence) the report is written as usual.

Exits: 0 ok, 3 `{"error":"malformed"}` (no run directory, no `run.jsonl` or no `RUN_START`, `jq` missing), 5 `{"error":"stale_attempt"}`, 64 usage.
