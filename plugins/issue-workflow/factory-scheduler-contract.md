# Factory scheduler contract

```text
contract: issue-workflow-factory-scheduler
version: 3
```

This contract describes the factory scheduler implemented by `scripts/factory-scheduler.sh`. The machine-readable form is [`factory-scheduler-contract.json`](factory-scheduler-contract.json); both describe version 3 and must change together. A change that breaks a reader of the current version (event fields, event types, dispatch fields, states, commands, exit codes, ready-set rule ids, port shapes) requires the next version. Version 2 adds the terminal state `isolated`, the event types `completion_observed` and `dispatch_isolated`, and the continuation (below); version 1 events fold unchanged. Version 3 adds the optional capacity port `CLAUDE_ISSUE_SCHEDULER_CAPACITY` and the ready-set rule ids `capacity_backpressure` and `capacity_unavailable` (see [Capacity port](#capacity-port)); with the port unset the ready set and the events are identical to version 2, and version 2 events fold unchanged (version 3 adds no event type).

The scheduler consumes two versioned interfaces and, since version 3, optionally the capacity port:

| Interface | Version | Used for |
|---|---|---|
| `issue-workflow.queue` ([issue-queue-contract.md](issue-queue-contract.md)) | `contractVersion: 1` | `issue-queue.sh ready`, `claim`, `release`, `verify`, `observe`, `hold` |
| `issue-workflow-remote` ([remote-workflow-contract.json](remote-workflow-contract.json)) | `version: 1` | executor port (`remote-workflow.sh start`) and probe port (`remote-workflow.sh status`) |
| capacity port ([capacity-contract.md](capacity-contract.md), optional) | version 1 | `factory-capacity.sh admit --repo <repo> --class build` (only when `CLAUDE_ISSUE_SCHEDULER_CAPACITY` is set) |

## Module boundary

The scheduler is its own bounded context between the queue and the execution of a run. It owns only **scheduling**.

| Concern | Owner |
|---|---|
| Job order, admission, claims, queue audit | issue queue (`scripts/issue-queue.sh`) |
| Ready set, capacity, fairness, dispatch leases, fencing tokens, ACKs, scheduler audit | factory scheduler (`scripts/factory-scheduler.sh`) |
| Resource budgets (CPU/RAM/I/O/provider/test workers), build/test/LLM slots, capacity leases, backpressure | Capacity module (`scripts/factory-capacity.sh`, [capacity-contract.md](capacity-contract.md)), reached only through the capacity port |
| Execution of an issue run | Herdr and `/issue-workflow:develop-issue` (reached only through `scripts/remote-workflow.sh`) |
| Remote queue management | `scripts/remote-queue.sh` ([remote queue](remote-queue.md)), no dispatch: changes queued jobs only through `issue-queue.sh` events and never claims, releases, ticks the scheduler or starts a run |
| Run state and resume of an issue run | execution ledger (`scripts/execution-ledger.sh`, `issue-<n>/recovery/ledger.jsonl`) |

The scheduler:

- never calls `herdr` directly; execution goes only through the executor port;
- never runs a mutating `gh` command; GitHub is read only through the queue;
- never writes `recovery/ledger.jsonl` or any other execution ledger file; run state is read only through the probe port;
- never starts a run in mode `observe`;
- never dispatches an `AUTO` job unless the queue authorization is `AUTO` (`authorization.mode == "AUTO"`);
- changes no AUTO/APPROVE, security, CI, branch or verification gate.

The dispatch lease is the queue claim: `leaseDeadline` comes from `issue-queue.sh claim` (`CLAUDE_ISSUE_QUEUE_LEASE_SECONDS`, default `3600`). The scheduler keeps no second lease or admission authority.

## Modes

| Mode | Effect |
|---|---|
| `observe` (default) | `on-event`/`tick` compute the ready set and record the queue cursor; nothing is claimed or started |
| `dispatch` | `on-event`/`tick` claim ready candidates and hand them to the executor port |

`mode set <observe\|dispatch> --by <login>` records the event `mode_set`; `mode show` prints the current mode with `by` and `at`.

## Storage

The scheduler directory is `<main repo>/.claude/worktrees/workflow/scheduler/`, where `<main repo>` is resolved through the git common dir. `CLAUDE_ISSUE_SCHEDULER_DIR` overrides it.

| File | Role |
|---|---|
| `events.jsonl` | Source of truth: one event per line, hash-chained |
| `events-head.json` | `{schema,seq,hash}` of the last event |
| `state.json` | Cache derived by folding the events: `{schema,format,revision,mode,queueCursor,fence,dispatches:{<dispatchId>:dispatch},lastDispatchAt:{<repo>:at}}` |
| `.scheduler.lock` | Fence lock; every mutating command holds it for its transaction |
| `repos.json` | Input, read only: registered repos `{repos:[{repo,path,branch}]}` |

Event line fields: `schema` (`1`), `seq`, `eventId`, `type`, `dispatchId` (`null` for `mode_set` and `queue_cursor`), `at`, `payload`, `prevHash`, `hash`. Hashing, `genesis`, temp files (`.events.jsonl.*`, `.state.json.*`) and `mv -f` follow the issue queue exactly; the event is appended before `events-head.json` and `state.json` are updated.

Event types (at least): `mode_set`, `queue_cursor`, `dispatch_started`, `dispatch_handed_off`, `dispatch_acked`, `ack_recovered`, `dispatch_finished`, `dispatch_abandoned`, `completion_observed`, `dispatch_isolated`.

| Event (v2) | Payload | Fold |
|---|---|---|
| `completion_observed` | `{dispatchId, decision:"completed"\|"isolate"\|"pending", reason:<rule id>, at}` | sets `completion = {decision,reason,at}` on the dispatch; `state` unchanged |
| `dispatch_isolated` | `{dispatchId, reason:<rule id>, evidence:<object>}` | active dispatch -> `isolated` with `reason` and `isolation = evidence` |

## Dispatch record

| Field | Meaning |
|---|---|
| `dispatchId` | `d-<fence>-<jobId>` |
| `jobId`, `repo`, `issue`, `mode` | Copied from the claimed queue job |
| `fence` | Fencing token (below) |
| `claimToken` | The queue claim `token` |
| `leaseDeadline` | The queue claim `leaseDeadline` |
| `state` | `dispatching`, `started`, `acked`, `finished`, `abandoned` or `isolated` |
| `completion` | Optional: the last `completion_observed` `{decision,reason,at}` |
| `isolation` | Optional: the evidence of `dispatch_isolated` |

## State machine

```text
dispatching -> started -> acked -> finished
     \            \          \
      +------------+----------+--> abandoned
                    \          \
                     +----------+--> isolated
```

| Event | Transition |
|---|---|
| `dispatch_started` | (new) -> `dispatching`: queue claim taken, fence assigned |
| `dispatch_handed_off` | `dispatching` -> `started`: the executor port accepted the run (executor `none`: the user command was printed) |
| `dispatch_acked` | `started` -> `acked`: `ack <dispatchId> --fence f --by <who>` |
| `ack_recovered` | `started` -> `acked`: `recover` found the run present through the probe port |
| `dispatch_finished` | `acked` -> `finished`: `finish ... --outcome done\|requeue\|cancelled`, which releases the queue claim with that outcome |
| `dispatch_abandoned` | any active state -> `abandoned`: lease expired without a run, executor failure, or claim lost |
| `completion_observed` | no transition: records the continuation decision on the dispatch |
| `dispatch_finished` (completion) | `acked` -> `finished`: the continuation found the `completed` evidence and finished with outcome `done` |
| `dispatch_isolated` | `started`\|`acked` -> `isolated`: the continuation found an isolate rule |

`finished`, `abandoned` and `isolated` are terminal. `isolated` is not an active state (`dispatching`, `started`, `acked` stay the active states), so it frees repo and global capacity; `finish` on an `isolated` dispatch is exit 5 `invalid_transition`. Any other transition is exit 5 `conflict`.

## Commands

| Command | Effect |
|---|---|
| `mode show` / `mode set <observe\|dispatch> --by <login> [--event-id id]` | Read / set the mode |
| `show [<dispatchId>]` | Read-only: `state.json` or one dispatch record |
| `log` | Audit: prints the event history |
| `verify` | Audit: checks the hash chain against `events-head.json`; fails closed with exit 7 |
| `ready` | Read-only: `{mode,health,candidates,skipped}` with the rule id of every skipped job |
| `on-event [--queue-seq n] [--event-id id]` | One scheduling pass triggered by a queue event; records `queue_cursor` |
| `tick [--event-id id]` | One scheduling pass without a queue sequence; never loops |
| `ack <dispatchId> --fence f --by <who> [--event-id id]` | `started` -> `acked` |
| `finish <dispatchId> --fence f --outcome done\|requeue\|cancelled [--event-id id]` | `acked` -> `finished`, releases the queue claim |
| `heartbeat <dispatchId> --fence f` | Read-only: `{dispatchId,state,leaseDeadline,fenceValid}` |
| `recover` | Crash recovery (below) |
| `factory-continuation.sh evaluate\|complete\|reconcile` | Continuation (below): records `completion_observed`, `dispatch_finished`, `dispatch_isolated` |

Scheduling is event-driven: `on-event` keeps a cursor on the queue event `seq`. There is no polling loop.

Executor port (`CLAUDE_ISSUE_SCHEDULER_EXECUTOR`): `none` (default) prints `/issue-workflow:develop-issue <n> mode=<mode>` for the user and starts nothing; `remote-workflow` calls `remote-workflow.sh start <n> --mode APPROVE|AUTO --pane <id>`. Health port: the optional file `CLAUDE_ISSUE_SCHEDULER_HEALTH_FILE` with `{state:"closed|half_open|open",at}`; a missing file reports `health:"unavailable"` and does not block, `open` blocks. Probe port: `remote-workflow.sh status <n>`; any status other than `none` (no record) means a run is present.

## Exit codes

| Exit | Meaning |
|---|---|
| `0` | ok |
| `3` | `not_found` or `nothing_ready` |
| `5` | `conflict`: stale fence, claim token mismatch, invalid transition, or `eventId` payload mismatch |
| `6` | `lock_timeout`, `queue_unavailable`, `probe_unavailable` or `write_failed`; nothing is recorded |
| `7` | `scheduler_corrupt` |
| `64` | usage or `invalid_argument` |

## Ready set

`ready` starts from `issue-queue.sh ready` (admission stays in the queue; its reasons `unauthorized`, `closed`, `locked`, `cycle`, `dependency_open`, `stale_snapshot` are passed through unchanged) and then skips a job when a scheduler rule applies:

| Rule id | Rule |
|---|---|
| `repo_unregistered` | The job repo is not in `repos.json` |
| `repo_busy` | The repo has an active dispatch or a run present per the probe port (capacity 1 per repo in v1) |
| `branch_conflict` | Another active dispatch targets the same repo branch |
| `unhealthy` | The health port reports `open` |
| `global_capacity` | Active dispatches >= `CLAUDE_ISSUE_SCHEDULER_MAX_ACTIVE` (default `6`) |
| `probe_unavailable` | The probe port failed; fail closed for that repo |
| `capacity_backpressure` | (v3, capacity port set) `admit --repo <repo> --class build` answered exit 4 (backpressure); nothing is claimed |
| `capacity_unavailable` | (v3, capacity port set) The capacity port failed (any other non-zero exit, or the port file is missing); fail closed for that candidate only |

### Capacity port

`CLAUDE_ISSUE_SCHEDULER_CAPACITY` is the optional path of `scripts/factory-capacity.sh`. Unset: no capacity check, the ready set and the events are those of version 2. Set: `sched_ready_set` runs `bash <port> admit --repo <repo> --class build` for every candidate whose probe answered `absent`, next to the probe and outside `.scheduler.lock`. Exit `0` keeps the candidate, exit `4` (`{error:"backpressure",reason,retryAfter,ticket}`) skips it as `capacity_backpressure`, any other result skips it as `capacity_unavailable`. A port failure affects only that candidate. The scheduler takes no capacity lease itself and keeps the dispatch decision; leases, budgets and slots belong to the Capacity module.

## Fencing

Every dispatch gets a fencing token `fence`: the monotonic scheduler sequence, `+1` per dispatch and never reused. `ack`, `finish` and `heartbeat` carry `--fence`; a fence that differs from the record is exit 5 `conflict` (`heartbeat` reports `fenceValid:false`). A late executor or a stale caller therefore cannot advance a dispatch that recovery already abandoned or replaced.

Lock order: `issue-queue.sh ready` runs before `.scheduler.lock` is taken; then `.scheduler.lock`, then `.queue.lock` (only inside `issue-queue.sh claim`/`release`). The executor port is called after `.scheduler.lock` is released, and its result is recorded in a new transaction (`dispatch_handed_off` or `dispatch_abandoned`).

## Fairness

At most one candidate per repo per pass. Candidates are ordered by priority (`P0` first), then the least recently dispatched repo (`lastDispatchAt`), then `repoId`. Capacity is 1 per repo in v1 and `CLAUDE_ISSUE_SCHEDULER_MAX_ACTIVE` (default `6`) globally.

## Crash recovery

`recover` (also run at the start of `on-event` and `tick`):

- `dispatching` without a run: `dispatch_abandoned` and the queue claim is released with `requeue`;
- `started` with a run present per the probe port: `ack_recovered`;
- an active dispatch whose `leaseDeadline` has passed and with no run present: `dispatch_abandoned` (the queue's own `recover` requeues the claim);
- a probe failure leaves the dispatch unchanged (fail closed, exit 6 `probe_unavailable`);
- rebuilds a missing or stale `state.json` from `events.jsonl` and removes orphaned temp files.

Resuming an interrupted run is not scheduler work; it stays with the execution ledger.

## Continuation

`scripts/factory-continuation.sh` (`evaluate`, `complete`, `reconcile`) is the lifecycle consumer of the scheduler. It sources `factory-scheduler.sh` as a library and reuses its lock, `events.jsonl`, fencing, idempotency and `sched_pass` as the only dispatch logic; it has no loop and no claim logic of its own. It reads completion evidence only through these ports:

| Port | Mechanism |
|---|---|
| queue | `issue-queue.sh observe` (read-only GitHub view: `issueState`, `pr.merged`, `pr.baseRef`) |
| probe | `remote-workflow.sh status <n>` (`workflow.status`: `status`, `pr`, `finalOutcome`, `stopReason`, `failureClass`, `verification`) |
| summary | `workflow-summary.sh show <n>` (`status`, `finalOutcome`, `pr`, `fullGate`, `fullGateHead`, `mergedAt`, `closeResult`) |

Decisions are `completed`, `isolate` and `pending`. Completion rule ids:

| Rule id | Decision | Rule |
|---|---|---|
| `completed` | `completed` | probe `passed`, summary `status=completed`, `closeResult=CLOSED`, non-empty `mergedAt`, `pr` set, and `fullGate=PASS` with a 40-hex `fullGateHead` or `fullGate=NOT_REQUIRED`, plus queue `observe` `issueState=CLOSED` and `pr.merged=true` |
| `run_active` | `pending` | probe `queued`, `running`, `awaiting_input` or `paused` |
| `no_run` | `pending` | probe `none` |
| `close_missing` | `pending` | merged, issue still `OPEN` |
| `merge_missing` | `pending` | summary not yet merged |
| `evidence_incomplete` | `pending` | summary not completed while the probe passed |
| `run_failed` | `isolate` | probe `failed`, including the CI fail stop reasons; recorded with `stopReason`/`failureClass` |
| `run_cancelled` | `isolate` | probe `cancelled` |
| `gate_failed` | `isolate` | `fullGate=FAIL` on a passed run |
| `evidence_mismatch` | `isolate` | GitHub contradicts the summary: closed without merge or merged into another `baseRef` |

`completed` moves `acked` -> `finished` (outcome `done`), `isolate` moves `started`\|`acked` -> `isolated`, `pending` makes no transition. A probe, summary or `gh` failure is exit 6 and records nothing.

Derived event ids: `<dispatchId>.finish` (completed), `<dispatchId>.isolate` (isolate), `<dispatchId>.pending.<reason>` (pending), so a repeated evaluation replays instead of writing a second event.

Policy `CLAUDE_ISSUE_CONTINUATION_ON_FAILURE=continue|halt` (default `continue`): after an isolation, `continue` lets the next ready job be dispatched through `sched_pass`; `halt` dispatches nothing further.

The continuation never calls `authorize`, `unhold`, `refresh` or `mode set dispatch`, and never auto-approves `AUTO`: dispatch still requires the queue authorization `AUTO`. It inherits every rule of the module boundary (no `herdr`, no mutating `gh`, no ledger writes).

## Idempotency

Mutating commands accept `--event-id <id>`: same id + same payload replays the stored result with `idempotent:true` and writes no event; same id + other payload is exit 5 `conflict`. A repeated `on-event` for an already recorded queue sequence dispatches nothing new.

## Audit

`events.jsonl` is the traceable audit evidence: every mode change and dispatch transition is one `schema:1` event with `eventId`, `type`, `dispatchId`, `at` and `payload`, chained by `prevHash`/`hash`. `verify` fails closed with exit 7 `scheduler_corrupt` on a broken chain or a head mismatch; `log` prints the history. The queue claim/release of every dispatch is additionally audited in the queue's own `events.jsonl`.
