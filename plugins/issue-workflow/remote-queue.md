# Remote issue queue

The [remote queue contract](remote-queue-contract.json) (`issue-workflow-remote-queue`, version 1) adds seven queue operations to [Herdr gateway v2](herdr-gateway.md#contract-v2): `queue.list`, `queue.events`, `queue.enqueue`, `queue.prioritize`, `queue.pause`, `queue.resume` and `queue.cancel`. They let an authorized remote user see the [issue queue](issue-queue-contract.md) and change jobs that have not started yet. The host-side adapter `scripts/remote-queue.sh` translates each operation into one `issue-queue.sh` command in the host workflow repository (`CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO`). It keeps no state: every change becomes one hash-chained queue event. All changes are additive. The gateway contract stays at `version: 2`, and the new operations are marked `versions: [2]`. The queue keeps `contractVersion: 1`.

The CLI comes first. A GUI client is optional and depends on #481 (the tailnet client environment). The CLI contract described here does not need it.

## Module boundaries

| Concern | Owner | Remote queue role |
|---|---|---|
| Queue state, revisions, hash-chained events | `issue-queue.sh` | Called once per operation; never written directly |
| Dispatch (claim, lease, release, start of a run) | `factory-scheduler.sh` | None. The adapter never claims, releases, authorizes or ticks the scheduler |
| Running runs (pause/resume of a started workflow) | `remote-workflow.sh` (`workflow.*`) | None. A claimed job is refused with `job_started` |
| Identity, roles, grants, replay, audit | `herdr-host.sh`, `herdr-access.sh` | Applied before the adapter runs |
| Translation of `queue.*` to queue commands | `remote-queue.sh` | The only responsibility of the adapter |

A remote enqueue never records an authorization. A job only becomes dispatchable after a local `issue-queue.sh authorize`, so no approval is weakened.

## Operations

Connect with `herdr-gateway.sh connect --target T --session S`, then call `herdr-gateway.sh request --contract-version 2 --op queue.<name> --target T --session S --session-id SID --request-id R` with the operation's options. Actions also need a unique `--action-id A`.

| Operation | Kind | Options | Queue command |
|---|---|---|---|
| `queue.list` | read | `[--repo R]` | `verify` + `list`, filtered to the allowlist |
| `queue.events` | read | `[--repo R] [--after-seq n]` | `events --after-seq n`; `n` greater than the head is `stale_revision` |
| `queue.enqueue` | action | `--repo R --issue N --workflow-mode APPROVE\|AUTO [--priority P0..P3]` (default `P2`) | `enqueue R N --mode M --priority P --event-id E` |
| `queue.prioritize` | action | `--repo R --job-id J --revision r --priority P0..P3` | `prioritize J --priority P --expect-revision r --event-id E` |
| `queue.pause` | action | `--repo R --job-id J --revision r` | `hold J --expect-revision r --event-id E` |
| `queue.resume` | action | `--repo R --job-id J --revision r` | `unhold J --expect-revision r --event-id E` |
| `queue.cancel` | action | `--repo R --job-id J --revision r` | `cancel J --expect-revision r --event-id E` |

Reads return `{contract,version,repo,headSeq,seq,jobs|events}`. Pause, resume, cancel and prioritize change only jobs in status `queued`, as a compare-and-swap on the job `revision`. A `claimed` job returns `job_started` and can be controlled only through `workflow.pause`/`workflow.resume` under their existing mode and gate rules ([remote workflow](remote-workflow.md)). A `done` or `cancelled` job returns `job_terminal`. Gateway v1 rejects `queue.*` with `unknown_operation` (exit 11).

## Roles, grants and binding

| Role | Queue operations |
|---|---|
| `observer` | `queue.list`, `queue.events` |
| `operator` | Observer operations plus `queue.pause`, `queue.resume`, `queue.prioritize` |
| `admin` | Operator operations plus `queue.enqueue`, `queue.cancel` |

Each action needs an exact `<operation> <session>` line in `CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS`. The binding hashes `session`, `repo` and either `issue`, `mode`, `priority` (enqueue) or `job_id`, `revision` (plus `priority` for prioritize). The same action ID with the same binding returns the recorded result with `duplicate: true`. A changed binding fails with `action_binding_mismatch`.

Repository allowlist: canonical lower-case `owner/repo` ids come from `CLAUDE_ISSUE_REMOTE_QUEUE_REPOS` (space separated), or else from `$CLAUDE_ISSUE_HERDR_ACCESS_DIR/queue-repos` (one per line, `#` comments). An empty or missing allowlist fails closed with `repo_not_allowed`. Reads without `--repo` are filtered to the allowlisted repositories, and a job of another repository is refused.

## ACK, lost ACK and reconnect

Every successful action returns `{contract:"issue-workflow-remote-queue",version:1,ack:{jobId,repo,revision,status,eventId,idempotent}}`. The `eventId` is `rq-<first 40 hex of sha256("<identity>\n<action_id>\n")>`, so a retried action replays the same queue event and never appends a second one.

- **Lost ACK**: the host applied the action but the reply was lost. The client gets `herdr_unavailable` (exit 16, `retryable: true`, `action_id`). Retrying with the same action ID returns `duplicate: true` and the recorded ACK, so there is still exactly one queue event.
- **Client disconnect**: the request never reached the host. The client gets exit 16, and there is no event and no reservation. `connect --resume SID` keeps the session. `queue.events --after-seq <last seen seq>` returns the events the client missed. Retry with fresh revisions from `queue.list`.
- **`action_uncertain` (exit 24)**: the host has a reservation for the action ID but no recorded result, for example after a crash between reserve and finish. Do not send a new action ID blindly. Resolve it by reading `queue.list` (the job's current `revision`, `held`, `priority` and `status`) and `queue.events --after-seq <last seen seq>`. Search the events for the computed `eventId` of the action. If the event is present, the action took effect. If it is absent, resend with a new action ID and the current revision.

## Errors and exits

The gateway keeps its v2 envelope `{contract,version,request_id,op,ok,result|error}`. Queue-specific errors:

| Exit | Code | Meaning |
|---:|---|---|
| 30 | `repo_not_allowed` | Repository not allowlisted, no allowlist, or job of another repository. |
| 31 | `stale_revision` | Revision does not match the job (compare-and-swap conflict), or `after_seq` is beyond the head. |
| 32 | `job_started` | The job is claimed (running); use the workflow operations. |
| 33 | `job_terminal` | The job is done or cancelled. |
| 34 | `queue_unavailable` | The queue is locked, corrupt or GitHub is temporarily unavailable; nothing was recorded. |
| 35 | `queue_refused` | The queue refused the change (for example, issue not open). |

The reused errors are `invalid_argument` (12), `unauthorized` (14), `not_found` (17), `action_binding_mismatch` (21) and `action_uncertain` (24). Identity, session, revocation and expiry errors of the [host access](herdr-access.md) still apply.

## Audit linkage

Every queue allow, deny and duplicate decision is a record in the hash-chained access audit (`herdr-access.sh audit verify`), with `identity`, `op` and `action_id`. Every remote change is one event in the hash-chained queue log (`issue-queue.sh verify`), whose `eventId` can be recomputed from identity and action ID. Together the two chains trace each queue change back to an SSH key identity and an action.

## Tests

`tests/test-remote-queue.sh` is the offline end-to-end test through `herdr-gateway.sh` -> fake ssh -> `herdr-host.sh` -> `remote-queue.sh` -> `issue-queue.sh`. It covers contract consistency, the happy paths, unauthorized access, wrong repository, stale revision, double click, lost ACK, client disconnect and reconnect, running job, v1, no second dispatch authority, and audit. `tests/test-remote-queue-live.sh` is opt-in with `CLAUDE_ISSUE_REMOTE_QUEUE_LIVE_TARGET`, `CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION`, `CLAUDE_ISSUE_REMOTE_QUEUE_LIVE_REPO` and `CLAUDE_ISSUE_REMOTE_QUEUE_LIVE_ISSUE`. The host must use an isolated `CLAUDE_ISSUE_QUEUE_DIR`. Without the target variable, the live test prints one `SKIP` line.

## Live evidence

- HEAD=50e496a26cf403866af03e8ce9cd5a64b833f808 (plus the uncommitted remote-queue-e2e package tree), 2026-12-19, target: loopback key on the Herdr host.
- Result: BLOCKED: no SSH identity with the `herdr-host.sh` forced command is installed on the host (no `authorized_keys` entry), so there is no queue grant, allowlist or isolated `CLAUDE_ISSUE_QUEUE_DIR` for the loopback key. The host setup issues #471/#473 are still open. Offline results do not establish live transport behavior.
