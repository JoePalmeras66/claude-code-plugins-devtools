# Push contract

```text
contract: issue-workflow-push
version: 1
```

This contract describes push delivery of workflow notifications to the user's own devices. The machine-readable form is [`push-contract.json`](push-contract.json); both describe `contract` `issue-workflow-push`, `version` `1`, and must change together. The compatibility rule is that of the [notification contract](notification-contract.md): additive optional fields keep the version; a changed or removed field, type or exit code needs version 2.

Push sits behind the notification outbox as one `command` adapter. It maps a notification to a fixed, redacted message, sends it to every active bound device through a provider port, and keeps receipts per device in its own audit. **A push is never an approval and never an instruction.**

## Module boundary

The JSON key is `boundary`.

| Concern | Owner |
|---|---|
| Outbox facts, retry, dead letters | notifications ([`notification-contract.md`](notification-contract.md)) |
| Devices, consent, message mapping, receipts, provider calls | push |
| Approvals | #477 and #376 |

The input is one `issue-workflow-notification` version 1 on stdin. All traffic is outbound HTTPS from the host; nothing listens.

## Device

A `device` is a binding owned by the host user.

| Field | Meaning |
|---|---|
| `id`, `name` | Identity and display name of the device |
| `platform` | One of the `platforms`: `ios`, `windows`, `macos` |
| `provider`, `server` | Push provider and its server |
| `link` | Link that a tap on the message opens (see Link) |
| `state` | One of the `states` below |
| `consent` | `{version, at}`: the accepted consent text version and the time of consent |
| `createdAt`, `activatedAt`, `expiresAt` | Times of creation, activation and expiry |

| State | Allowed `transitions` |
|---|---|
| `pending` | `active`, `revoked` |
| `active` | `blocked`, `revoked` |
| `blocked` | `active`, `revoked` |
| `revoked` | none (final) |

`expired` is derived from `expiresAt` and is never a stored state. `lifetime_days`: `default` is `90`, `max` is `365`.

## Message

The `message` object has the `fields` `topic`, `title`, `message`, `click` and `sequence_id`.

| Field | Value |
|---|---|
| `topic` | Provider address of the device; never part of `title`, `message` or `click` |
| `title` | `Software Factory` |
| `message` | The fixed text of the notification type, plus the issue number |
| `click` | The `link` of the device |
| `sequence_id` | The `id` of the notification |

There is exactly one fixed text per notification type (`texts`):

| Type | Text |
|---|---|
| `DECISION_REQUIRED` | `A decision is required.` |
| `APPROVAL_REQUIRED` | `An approval is required.` |
| `WORKFLOW_BLOCKED` | `A workflow is blocked.` |
| `USAGE_LIMIT_REACHED` | `A usage limit was reached.` |
| `WORKFLOW_RESUMED` | `A workflow was resumed.` |
| `ISSUE_COMPLETED` | `An issue was completed.` |
| `QUEUE_EMPTY` | `The issue queue is empty.` |

The issue number is appended as ` (issue #<n>)` and left out when `issue` is `null`. The visible content never holds a repo name, reason text, run id, PR, topic, login, code or command, and none of the `redaction_patterns` of [`herdr-access-contract.json`](herdr-access-contract.json).

## Link

| Rule of `link` | Value |
|---|---|
| Scheme | `https` or `ssh` |
| Host | `*.ts.net`, an address in `100.64.0.0/10`, or a single-label tailnet name |
| Port | optional |
| User name | `ssh` only |
| Forbidden | password, query, fragment |

The link opens the client, which authenticates by itself. A link never authorizes.

## Receipts

`receipts` are recorded per (device, notification id):

| Receipt | Meaning |
|---|---|
| `send_started` | Recorded before the provider call |
| `sent` | The provider accepted the message; this confirms neither display nor reading |
| `send_failed` | Retryable failure |
| `send_rejected` | Permanent failure |
| `skipped_before_binding` | The notification is older than the device binding, so it is not sent |

## Audit

The `audit` is hash-chained, holds one event per line, and belongs to push. Device changes are recorded as `device_events`: `device_added`, `device_challenged`, `device_challenge_failed`, `device_activated`, `device_blocked`, `device_unblocked`, `device_renewed`, `device_revoked`.

## Exit codes

`exits` has two sets. The `adapter` exit is read by the outbox, which owns retry and dead letters:

| Exit | Meaning |
|---|---|
| `0` | every active device sent or skipped |
| `75` | at least one retryable |
| `65` | otherwise |

The `cli` exits have the same meaning as those of `notification-service.sh`:

| Exit | Meaning |
|---|---|
| `0` | ok |
| `3` | not found |
| `4` | invalid value |
| `5` | conflict |
| `6` | lock, write or provider unavailable |
| `7` | audit corrupt |
| `64` | usage |
| `99` | crash hook |

## Knobs

| Variable (`knobs`) | Default | Effect |
|---|---|---|
| `CLAUDE_ISSUE_PUSH_DIR` | `$HOME/.claude/issue-workflow-push` | Push directory (devices, receipts and audit) |
| `CLAUDE_ISSUE_PUSH_CURL_BIN` | `curl` | curl program of the provider port |
| `CLAUDE_ISSUE_PUSH_NOW` | unset | Test only: fixed clock in epoch seconds |
| `CLAUDE_ISSUE_PUSH_CRASH_AFTER` | unset | Test only: exit 99 after `send_started` or `provider_accepted` |

## Never

The `never` list. Push never:

- accepts an approval;
- sends an executable token;
- opens a listener;
- writes queue, ledger, summary or outbox;
- reads an answer from the provider as an instruction.
