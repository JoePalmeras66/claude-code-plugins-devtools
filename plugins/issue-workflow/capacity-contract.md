# Capacity contract

```text
contract: issue-workflow-capacity
version: 1
```

This contract describes the factory capacity module implemented by `scripts/factory-capacity.sh`. The machine-readable form is [`capacity-contract.json`](capacity-contract.json); both describe version 1 and must change together. A change that breaks a reader of the current version (event fields, event types, lease fields, budget fields, commands, exit codes, backpressure reasons, port shapes) requires the next version.

The capacity module is optional: nothing calls it unless a consumer opts in. The factory scheduler reaches it only through its capacity port (`CLAUDE_ISSUE_SCHEDULER_CAPACITY`, [factory-scheduler-contract.md](factory-scheduler-contract.md)); with that port unset the scheduler behaves as before and no migration is required.

## Module boundary

Capacity decides whether resources are free; it never dispatches, claims or runs anything.

| Concern | Owner |
|---|---|
| Resource budgets (CPU, RAM, I/O, provider slots, test workers), build/test/LLM slot pools, capacity leases, pressure and hysteresis state, fairness tickets, provider pause state, capacity audit | capacity module (`scripts/factory-capacity.sh`) |
| Ready set, dispatch, dispatch leases and fencing, ACKs | factory scheduler (`scripts/factory-scheduler.sh`); consults capacity only through `admit` |
| Job order, admission, claims | issue queue (`scripts/issue-queue.sh`) |
| Per-issue usage-limit recovery | `scripts/usage-pause.sh` |
| Execution of an issue run | Herdr and `/issue-workflow:develop-issue` |
| Run state and resume of an issue run | execution ledger (`issue-<n>/recovery/ledger.jsonl`) |

Capacity never calls `herdr`, never runs a mutating `gh`, never writes `recovery/ledger.jsonl`, starts no background process and has no polling loop. It changes no AUTO/APPROVE, security, CI, branch or verification gate.

## Budget

`CLAUDE_ISSUE_CAPACITY_BUDGET` names the budget file (default `<capacity dir>/budget.json`). When the file is absent the built-in defaults apply; a file is merged over the defaults, and its `providers` object replaces the default providers. An invalid budget exits 64 with `{error:"invalid_argument",field:"budget.<field>"}`. Example: [`examples/capacity/budget.json`](examples/capacity/budget.json).

| Field | Meaning | Default |
|---|---|---|
| `cpu` | cores, integer >= 1 | 8 |
| `ramMb` | MiB, integer >= 1 | 16384 |
| `io` | concurrent heavy-I/O units, integer >= 0 | 4 |
| `slots` | `{build,test,llm}`, integers >= 0, separate pools | `{build:2,test:2,llm:4}` |
| `providers` | `{<id>:{slots}}`, id `^[a-z0-9][a-z0-9_-]{0,31}$` (`claude`, `codex` as in `scripts/usage-adapters/`) | `{claude:{slots:4},codex:{slots:2}}` |
| `testWorkers` | local test workers, integer >= 0 | 4 |
| `watermarks` | `{high,low}` usage fractions, `0 < low < high <= 1` | `{high:0.85,low:0.65}` |
| `leaseTtlSeconds` | default lease TTL, integer >= 1 | 1800 |
| `perRepoShare` | fair share on/off, boolean | `true` |

A changed budget is recorded once as `budget_loaded` by the next mutating command.

## Storage

Directory `<main repo>/.claude/worktrees/workflow/capacity/` (the main repository is resolved through the git common dir), overridable with `CLAUDE_ISSUE_CAPACITY_DIR`.

| File | Role |
|---|---|
| `events.jsonl` | Source of truth: one event per line, hash-chained |
| `events-head.json` | `{schema,seq,hash}` of the last event |
| `state.json` | Cache derived by folding the events: `{schema,format,revision,seq,hash,budget,budgetHash,fence,leases,tickets,pressure,providers,adapter,violations}` |
| `.capacity.lock` | Fence lock (`scripts/attempt-fence.sh`); every transaction holds it |

Writes go to a temp file and `mv -f`; the event is appended before `events-head.json` and `state.json`. `recover` removes temp leftovers and rebuilds a missing or stale `state.json`.

## Events

Every line is `{schema:1,seq,eventId,type,at,payload,prevHash,hash}`, the same line format and hashing as the scheduler: `hash` is the SHA-256 of the `jq -cS 'del(.hash)'` line plus a newline, the first `prevHash` is `genesis`, `seq` counts from 1 without gaps. `eventId` is the caller's `--event-id` or `null`.

| Event | Payload | Fold |
|---|---|---|
| `budget_loaded` | `{budget, hash, source:"defaults"\|"file"}` | sets `budget`, `budgetHash` |
| `ticket_queued` | `{ticketId, holder, class, repo, provider, reason}` | creates the ticket once (`order` = seq), refreshes `lastSeenEpoch` and `reason` |
| `lease_granted` | `{request, lease}` | adds the lease, raises `fence`, consumes the holder's ticket; a grant over budget is added to `violations` |
| `lease_renewed` | `{leaseId, fence, expiresAtEpoch}` | active lease: new `expiresAtEpoch` |
| `lease_released` | `{request, leaseId, fence}` | active lease -> `released` |
| `lease_expired` | `{leaseId, reason:"ttl"}` | active lease -> `expired` |
| `lease_reclaimed` | `{leaseId, pid, reason:"holder_dead"}` | active lease -> `reclaimed` (holder pid dead) |
| `pressure_changed` | `{state:"normal"\|"backpressure", previous, metrics, unknown, usage}` | sets `pressure` (measured and unknown metrics) |
| `provider_paused` | `{request, provider, reason}` | provider -> `paused` |
| `provider_resumed` | `{request, provider, reason}` | provider -> `active` |
| `adapter_observed` | `{configured, workers, available[, error]}` | sets `adapter` |

## Lease record

| Field | Meaning |
|---|---|
| `leaseId` | `l-<fence>` |
| `fence` | Monotonic fencing token; `renew` and `release` require it |
| `holder`, `class`, `repo`, `provider` | From the request; `provider` is required for `llm` and must be a budget provider |
| `cpu`, `ramMb`, `io`, `workers` | Reserved amounts (defaults: `cpu` 1, 0 for `llm`; `workers` 1 for `test`, else 0) |
| `ttl`, `expiresAtEpoch` | TTL seconds (default `leaseTtlSeconds`) and expiry |
| `pid` | Optional holder pid for crash release, else `null` |
| `state` | `active`, `released`, `expired` or `reclaimed` |
| `grantedAt`, `updatedAt`, `ticket` | Timestamps and the consumed ticket id or `null` |

## Commands

All commands print JSON on stdout.

| Command | Effect |
|---|---|
| `budget show` | Read-only: `{schema,source,path,hash,budget}`; writes nothing |
| `probe` | Measures the metrics and the adapter, records `budget_loaded`/`adapter_observed`/`pressure_changed` when changed, prints the pressure and the adapter |
| `reserve --holder h --class build\|test\|llm --repo r [--provider p] [--cpu n] [--ram-mb n] [--io n] [--workers n] [--ttl s] [--pid n] [--event-id id]` | Grants a lease (exit 0, the lease) or queues/refreshes a ticket (exit 4); expires leases past their TTL first |
| `renew <leaseId> --fence f` | Extends an active, unexpired lease by its TTL |
| `release <leaseId> --fence f [--event-id id]` | Releases an active lease |
| `admit --repo r --class build\|test\|llm [--provider p]` | Read-only check for the scheduler port: would a default `reserve` be granted now (exit 0 `{admit:true,...}` or exit 4); writes no event |
| `provider pause\|resume <provider> [--reason text] [--event-id id]` | Pauses or resumes new `llm` leases of one provider; `changed:false` when already in that state |
| `pressure` | Read-only: the recorded pressure state |
| `show [<leaseId>]` | Read-only: `state.json` or one lease |
| `log` | Audit: prints the event history |
| `verify` | Re-hashes the chain, checks the head and the no-overbooking invariant |
| `recover` | Removes temp leftovers, rebuilds `state.json`, expires leases past their TTL, reclaims leases whose `--pid` no longer exists |

`--event-id` makes `reserve`, `release` and `provider` idempotent: the same id with the same request replays the stored result with `idempotent:true` and appends nothing; the same id with another request exits 5 `event_id_mismatch`.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | ok |
| 3 | `{error:"not_found"}`: unknown lease |
| 4 | `{error:"backpressure",reason,retryAfter,ticket,pressure}`: nothing granted |
| 5 | `{error:"conflict",reason}`: `stale_fence`, `event_id_mismatch`, `invalid_transition`, `lease_expired` |
| 6 | `{error:"lock_timeout"}` or `{error:"write_failed"}` |
| 7 | `{error:"capacity_corrupt",reason}`: broken chain or head (`truncated`, `head_missing`, `invalid_json`, `empty_log`, `seq_gap`, `prev_hash`, `hash_mismatch`, `head_mismatch`) or, from `verify`, `overbooking` |
| 64 | usage, or `{error:"invalid_argument",field}` |

Backpressure reasons, in the order they are checked: `class_slots`, `pressure`, `cpu`, `ram`, `io`, `provider_paused`, `provider_slots`, `test_workers`, `fifo`, `fair_share`. `retryAfter` is the seconds until the earliest relevant lease expires (at least 1; 30 when no lease is relevant).

## Rules

| Rule | Behaviour |
|---|---|
| `unknown_policy` | An unmeasurable CPU/RAM/I/O metric counts as at the high watermark: under backpressure only the per-class minimum of one slot is granted, and only while nothing of that class is held |
| `hysteresis` | Enter `backpressure` at usage >= `high`; leave only at usage <= `low` with every metric measured; `pressure_changed` is recorded only on a transition (no flapping) |
| `separate_pools` | `build`, `test` and `llm` slots are separate pools; CPU, RAM and I/O are shared by all classes |
| `fairness` | FIFO tickets per class: a request is refused (`fifo`) while the older live tickets of other holders fill the free slots; with `perRepoShare` a repo holding >= its fair share `ceil(slots / waiting repos)` is refused (`fair_share`) while another repo's older ticket waits; `llm` tickets queue per provider, so a full or paused provider never blocks another; a ticket not refreshed within `CLAUDE_ISSUE_CAPACITY_TICKET_TTL_SECONDS` (default 300) no longer waits |
| `no_overbooking` | Grants are decided under the lock; the granted sum per class and resource never exceeds the budget; `verify` folds the events and exits 7 `overbooking` on any grant over budget |
| `lease_fence` | Every lease has a TTL and a monotonic fence; a wrong fence is `stale_fence`, a non-active lease `invalid_transition`, an expired one `lease_expired` |
| `crash_release` | `recover` (and every `reserve`) expires leases past their TTL; `recover` reclaims leases whose `--pid` no longer exists |
| `provider_pause` | A paused provider blocks new `llm` leases of that provider only; existing leases and the provider id are kept, so `resume` needs no profile switch |

## Knobs and ports

| Knob | Effect |
|---|---|
| `CLAUDE_ISSUE_CAPACITY_DIR` | Storage directory |
| `CLAUDE_ISSUE_CAPACITY_BUDGET` | Budget file |
| `CLAUDE_ISSUE_CAPACITY_NOW` | Clock override, epoch seconds |
| `CLAUDE_ISSUE_CAPACITY_METRICS_FILE` | Probe override `{cpu,ram,io}` as usage fractions; a missing key or `null` is unknown |
| `CLAUDE_ISSUE_CAPACITY_TICKET_TTL_SECONDS` | Ticket lifetime without a retry, default 300 |
| `CLAUDE_ISSUE_CAPACITY_TEST_HARDWARE` | Optional test-hardware adapter port |

Without the metrics override, CPU comes from `/proc/loadavg`, RAM from `/proc/meminfo` and I/O from `/proc/pressure/io`; a source that is missing is unknown.

### Test-hardware adapter port

`CLAUDE_ISSUE_CAPACITY_TEST_HARDWARE=<path>` is run as `bash <path> capacity` and must print `{schema:1,workers:n,available:bool}`. While `available` is true its `workers` add to the local `testWorkers`. Unset means local `testWorkers` only. A failing adapter or invalid output contributes 0 workers (fail closed) and is recorded as `adapter_observed` with `error:"adapter_failed"`; it is never an error for local reservations. Example: [`examples/capacity/test-hardware-adapter.sh`](examples/capacity/test-hardware-adapter.sh). The adapter is a capacity port, not a project capability.
