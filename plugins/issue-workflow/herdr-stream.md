# Herdr stream v1

`herdr-stream.sh` provides a poll-only client-side stream over the existing private, key-only SSH gateway. It opens no listener, HTTP endpoint, or port forward. Without `--session-id` the stream uses gateway contract version 1. With `open --session-id SID` it sends every gateway call as contract version 2 with that gateway session ID (see [Herdr host access](herdr-access.md)). Push delivery and a rendered UI are not provided.

## Interface

The CLI and sourceable `stream_*` functions share these commands:

```text
open --target T --session S --pane P --role controller|observer [--buffer N] [--session-id SID]
poll --stream ID [--ledger-issue ISSUE]
send --stream ID --input-id ID (--text TEXT | --keys KEY,...)
resize --stream ID --input-id ID --direction left|right|up|down --amount FLOAT
read --stream ID [--after-seq N] [--ack N] [--max K]
close --stream ID
```

`open` prints an `opened` frame containing the stream ID. `--session-id` takes the gateway session ID returned by `herdr-gateway.sh connect` (safe name, at most 128 characters). The stream stores it in its state, and the `opened` frame includes it. The host then applies the identity's role, grants, approvals and replay rules to every call; the stream's own `controller`/`observer` role does not replace them. Other mutating commands print their new frames; `read` prints one JSON frame per line. `stream_sanitize` takes stdin or one argument and emits only printable text, newline, tab, and SGR escapes. `jq` and Perl are required locally. The gateway can be overridden with `CLAUDE_ISSUE_HERDR_STREAM_GATEWAY`; state defaults to `${TMPDIR:-/tmp}/herdr-stream` or `CLAUDE_ISSUE_HERDR_STREAM_DIR`.

Each frame carries `contract`, `version`, `stream_id`, `session`, `pane`, `seq`, `ts`, `type`, and `status`. `seq` begins at 1 and increases by one for every stored frame. Types are `opened`, `output`, `input_ack`, `resize`, `agent`, `workflow`, `error`, `overflow`, `gap`, and `closed`. The JSON contract lists their fields. Status is `open`, `degraded`, `resync_required`, or `closed`.

`poll` reads ANSI output and agent status through the gateway. It emits `output` only when the raw output hash changes, and emits `agent` when a pane's agent status changes. With `--ledger-issue N` and a v2 `session_id`, it reads `workflow.status` through the gateway and emits `workflow` frames containing `issue`, `run_id`, `ledger_seq`, `phase`, `state`, and `status` when the ledger sequence, phase, or status changes. Without a `session_id`, `--ledger-issue` keeps the local `execution-ledger.sh log` path and its issue, ledger sequence, phase, and state fields. A gateway failure emits `error` and changes status to `degraded`. The next successful read restores `open` unless the buffer has required resynchronization.

The `output` frame has raw ANSI `data`, sanitized `safe`, SHA-256 `hash`, and `truncated`. Raw data is capped at 64 KiB per frame. Sanitization keeps printable text, newline, tab, and SGR (`ESC[...m`), removing OSC title, hyperlink and clipboard sequences, DCS/APC/PM, other CSI, C0/C1 controls, and lone ESC. Consumers must render `safe`, not `data`.

`controller` may send input or split resize, subject to the gateway's exact action grant. `observer` may only poll and read; its input and resize return `observer_read_only` before any gateway call. Resize takes a direction and fractional amount, then reads `pane.layout`. It does not take columns or rows.

## Replay and bounds

Frames are persisted per stream with a `mkdir` lock, stale after 30 seconds, and atomic temp-file rename. `CLAUDE_ISSUE_HERDR_STREAM_BUFFER` defaults to 256 frames and is bounded at 4096; `open --buffer` overrides it. On overflow, old frames are dropped, one `overflow` frame records `dropped`, and status becomes `resync_required`. `read --ack N` frees stored frames through N. `read --after-seq N` replays newer frames; an older cursor produces `gap` with `after_seq` and `oldest_seq`. An input-ID journal keeps at most 1024 IDs and never evicts. Reusing an ID yields `input_ack` with `duplicate:true` without a gateway call. At capacity, `input_journal_full` refuses new input. IDs are reserved before transport, so an uncertain transport result cannot be replayed as a second action.

## Errors and exits

CLI errors are JSON `{ok:false,error:{code,message}}`. Exit 2 is `invalid_argument`; 3 is an unclassified stream error; 4 is `observer_read_only`; 5 is `input_journal_full`; 6 is `not_found`; 7 is `gateway_error`; 8 is `lock_timeout`. Gateway failures within a poll produce an `error` frame with the gateway error code and `retryable:true`; a failed input also produces an `error` frame. An existing gateway grant and private target check still apply to every action.

## Live evidence

On 2026-12-03, `plugins/issue-workflow/tests/test-herdr-stream-live.sh` ran against loopback `Administrator@localhost`, session `SOFTWARE_FACTORY`, and exited 0. The log contains these ten JSON evidence lines, each with `ok:true`:

| Step | Detail |
| --- | --- |
| workspace | `iw-stream-test-1796263223495205700-4028674-17904`; workspace `wQQ`; pane `wQQ:p1` |
| open | Controller `stream.1796263226284419300.4028729.28622`; observer `stream.1796263227406873900.4028750.17012` |
| input | Text and enter acknowledged on the controller stream |
| output | Standalone marker observed on the controller stream |
| reconnect | `duplicate:true`; `marker_count=1`; replay after seq 1 |
| ansi | SGR present in raw and safe; OSC absent from safe |
| resize | Split resize changed `pane.layout` |
| observer | `observer_read_only` |
| events | Agent event on the observer stream |
| close | Streams closed; workspace closes in exit trap |

A run without the live environment variables printed exactly one `SKIP` line. The log does not report a Herdr version.
