# Notification contract

```text
contract: issue-workflow-notification
version: 1
```

This contract describes the notification outbox implemented by `scripts/notification-service.sh` with its libraries `notification-sources.sh`, `notification-delivery.sh` and `notification-hook.sh`. The machine-readable form is [`notification-contract.json`](notification-contract.json); both describe version 1 and must change together. Additive optional fields keep the version; a changed or removed field, type or exit code needs version 2.

Source modules persist their facts first and then call a best-effort hook. One `on-event` call reads new source events through read-only ports, translates them, and commits the notifications together with the source cursor in one hash-chained outbox event. It then makes one bounded delivery pass.

## Module boundary

| Concern | Owner |
|---|---|
| Job order, admission, authorization | issue queue (`scripts/issue-queue.sh`) |
| Run state and resume | execution ledger (`scripts/execution-ledger.sh`) |
| Run summary | `scripts/workflow-summary.sh` |
| Decision events | publisher of `iw.decision-event` (#476), through `publish` |
| Translation, outbox, delivery, dead letters | notifications (`scripts/notification-service.sh`) |

The outbox is a projection. The notifications module:

- **never accepts a notification as approval, authorization or instruction**; no command of this or any other module may do so. `ack` and an adapter exit 0 confirm receipt only;
- never decides a run, a gate or an approval;
- never writes the queue, the ledger or `workflow-summary.json`, and never changes the result of a source module;
- never evaluates a payload in a shell or passes it in argv;
- never sleeps, polls or loops over time.

## Notification

| Field | Meaning |
|---|---|
| `contract`, `version` | `issue-workflow-notification`, `1` |
| `id` | Stable identity and idempotency key (below) |
| `type` | One of the seven types (below) |
| `seq` | Strictly increasing outbox number |
| `repo`, `issue`, `jobId`, `runId` | Subject of the fact |
| `attempt` | `{ctx,generation,attemptId}` or `null` |
| `source` | `{name,stream,seq,ref}` |
| `occurredAt`, `recordedAt` | Time of the fact at the source / of its outbox record |
| `reason`, `mode`, `pr` | Reason enum, run mode, pull request number |

A field the source does not have is `null`, never invented.

`id` is `n-` plus the first 32 hex characters of the SHA-256 of `<type>|<source name>|<stream>|<source ref>`. `ref` is the hash of the source event for queue and ledger, the event id for decisions, and the fingerprint for summaries.

## Types

| Type | Source fact |
|---|---|
| `DECISION_REQUIRED` | decision event (#476 port) of type `decision` with status `open` |
| `APPROVAL_REQUIRED` | queue: a job becomes queued without an authorization matching its mode; summary in APPROVE: stop `awaiting_manual_pr` or `awaiting_manual_merge` |
| `WORKFLOW_BLOCKED` | ledger: event `finish` with state `stopped`; summary in APPROVE: any other stop except `user_cancelled` and `plan_rejected` |
| `USAGE_LIMIT_REACHED` | ledger: state changes to `paused` (#418). Only `AUTO` runs have a ledger, so a usage pause in `APPROVE` gives no notification yet |
| `WORKFLOW_RESUMED` | ledger: event `reopen`, or state `paused` to `running` (#418) |
| `ISSUE_COMPLETED` | ledger: `finish` with state `completed`; summary in APPROVE: status `completed` |
| `QUEUE_EMPTY` | queue: the number of jobs that are neither `done` nor `cancelled` changes from above zero to zero |

## Sources and cursors

| Source | Port | Cursor |
|---|---|---|
| `queue` | `issue-queue.sh events [--after-seq <n>]` | `{seq,hash}` |
| `ledger` | `execution-ledger.sh events <issue>` | `{runId,seq,hash}` per issue |
| `summary` | `workflow-summary.sh show <issue>` | `{epoch,status,fingerprint}` per issue |
| `decision` | `publish`, one event on stdin | none; each `eventId` is recorded once |

A cursor whose hash no longer matches the source is `source_diverged`: exit 7, nothing recorded.

The summary fingerprint is the SHA-256 over issue, mode, status, stop reason, PR, `timings.total.startedAt`/`finishedAt` and `epoch`; `epoch` rises when a stopped or completed summary is seen running again. In mode AUTO the ledger owns completed, blocked, paused and resumed, so the summary contributes nothing.

A decision event is `{schema:"iw.decision-event",version:1,eventId,repo,issue,sessionId,runId,attempt,seq,at,type,status,decisionId}`. Unknown versions, unknown types and fields that fail their pattern are refused; a description or excerpt is dropped. `problem` and `solution` events give no notification. The same `eventId` with other content is exit 5. An `open` event older than a recorded `resolved` event of the same `decisionId` is recorded as superseded and not delivered.

## Storage

The directory is `<main repo>/.claude/worktrees/workflow/notifications/`; `CLAUDE_ISSUE_NOTIFICATIONS_DIR` overrides it.

| File | Role |
|---|---|
| `config.json` | Configuration written by `init`; without it the hook does nothing |
| `events.jsonl` | Source of truth: one event per line, hash-chained |
| `events-head.json` | Head of the hash chain |
| `state.json` | Cache derived by folding the events |
| `.notifications.lock` | Fence lock, held for every append |

Outbox event types: `initialized`, `ingested`, `delivery_started`, `delivery_succeeded`, `delivery_failed`, `delivery_dead`, `delivery_requeued`, `adapter_set`. `ingested` holds source, stream, old and new cursor and the notifications in one record, so a restart neither loses nor repeats a fact.

## Delivery

State per (notification, adapter):

```text
pending -> in_flight -> delivered
   ^           |
   |           +--> pending   (retryable failure or expired lease)
   |           +--> dead      (permanent failure or attempts used up)
   +-------------- dead       (dlq requeue)
pending -> delivered          (adapter pull: ack)
```

**Guarantee:** one notification record per logical fact; delivery is at least once with the stable `id` as idempotency key. A crash between adapter success and its record repeats the same `id`, never a new one. Consumers deduplicate by `id`.

- `delivery_started` is recorded under the lock, the adapter runs outside it, and the result is accepted only for the same attempt number. `in_flight` holds a lease; an expired lease is due again.
- Retry delay: 30 seconds, doubled per attempt, capped at 3600; after 5 attempts the state is `dead`. `dlq requeue` starts a new attempt series with the same `id`.
- One pass delivers due items in `seq` order, at most 20, starts no further delivery once 30 seconds are used, and stops for an adapter after its first failure. A later hook, `deliver` or `recover` continues.

| Adapter | Behavior |
|---|---|
| `pull` | Notifications stay pending until the consumer acknowledges them; they never expire and never enter the DLQ |
| `command` | Runs a configured absolute script path as `bash <path>` with one notification as JSON on stdin. Exit 0 is delivered, 65 is permanent, anything else or a timeout is retryable. Output is discarded; only the exit code is recorded |

## Commands

| Command | Effect |
|---|---|
| `init [--repo <owner/repo>] [--from-start]` | Creates the outbox with the current source heads as baseline; `--from-start` starts at zero. Without `--repo` the id comes from the `origin` remote; unresolvable is exit 4 |
| `on-event --source queue\|ledger\|summary [--issue <n>]` | Ingests one source, then one delivery pass |
| `publish` | Records one decision event from stdin |
| `reconcile` | Ingests all sources and all `issue-<n>` directories |
| `deliver [--adapter <id>]` | One delivery pass |
| `pull --adapter <id> [--max <n>]` | Read-only: pending notifications of a pull adapter |
| `ack --adapter <id> --id <id>` | Confirms receipt of one notification |
| `dlq list\|requeue` | Shows / requeues dead deliveries |
| `adapter set\|disable` | Configures / disables an adapter |
| `list [--after-seq <n>]` | Read-only: notifications |
| `status` | Read-only: per source `ok`, `unavailable` or `diverged`, pending and dead counts, `nextDueAt` |
| `log` / `verify` | Audit: event history / hash chain check |
| `recover` | Continues interrupted work |

## Exit codes

| Exit | Meaning |
|---|---|
| `0` | ok |
| `3` | not found |
| `4` | invalid value, including `unsafe_payload` |
| `5` | conflict |
| `6` | lock, write or source unavailable |
| `7` | outbox corrupt or source diverged |
| `64` | usage |
| `99` | crash hook (tests only) |

## Knobs

| Variable | Default | Effect |
|---|---|---|
| `CLAUDE_ISSUE_NOTIFICATIONS` | unset | `off` disables the hook |
| `CLAUDE_ISSUE_NOTIFICATIONS_DIR` | see Storage | Notifications directory |
| `CLAUDE_ISSUE_NOTIFICATIONS_QUEUE`, `_LEDGER`, `_SUMMARY` | the sibling scripts | Port overrides |
| `CLAUDE_ISSUE_NOTIFICATIONS_RETRY_SECONDS` | `30` | Retry base |
| `CLAUDE_ISSUE_NOTIFICATIONS_MAX_ATTEMPTS` | `5` | Attempts before `dead` |
| `CLAUDE_ISSUE_NOTIFICATIONS_TIMEOUT_SECONDS` | `10` | Adapter timeout |
| `CLAUDE_ISSUE_NOTIFICATIONS_NOW` | unset | Test only: fixed clock |
| `CLAUDE_ISSUE_NOTIFICATIONS_CRASH_AFTER` | unset | Test only: `ingested`, `delivery_started` or `adapter_succeeded` |

## Hook

`notify_hook <workflow dir> <source> [issue]` in `scripts/notification-hook.sh` runs `on-event` once. It always returns 0 and never writes to stdout; a failure is one stderr line. It does nothing unless `config.json` exists in the notifications directory (`CLAUDE_ISSUE_NOTIFICATIONS_DIR`, else `<workflow dir>/notifications`), and nothing with `CLAUDE_ISSUE_NOTIFICATIONS=off`.

## Privacy

A notification holds only enums, ids, numbers and timestamps. It never holds a title, body, free text, path, evidence reference, login, claim token, terminal text or environment value. Before every append it must match the field allow-list and contain none of the `redaction_patterns` of [`herdr-access-contract.json`](herdr-access-contract.json); otherwise the command fails with exit 4 `unsafe_payload`, records nothing and never echoes the value.
