# Issue queue contract

```text
contractVersion: 1
format: issue-workflow.issue-queue
```

This contract describes the issue queue implemented by `scripts/issue-queue.sh`. A change that breaks a reader of version 1 (event fields, job fields, commands, exit codes, admission reasons) requires `contractVersion: 2`.

## Module boundary

The queue is its own bounded context. It owns only **job order** and **dispatch admission**.

| Concern | Owner |
|---|---|
| Job order, admission, claims, queue audit | issue queue (`scripts/issue-queue.sh`) |
| Run state of an issue run | execution ledger (`scripts/execution-ledger.sh`, `issue-<n>/recovery/ledger.jsonl`) |
| Orchestration of an issue run | `/issue-workflow:develop-issue` |

The queue:

- never writes `recovery/ledger.jsonl` or any other ledger file;
- never calls `herdr`;
- never starts a skill or a role;
- never runs a mutating `gh` command; its only GitHub access is `scripts/select-issue.sh` and `gh api` GET reads;
- changes no AUTO/APPROVE, security, CI, branch or verification gate.

A claim admits a job; it does not run it. Running it stays a user-started `/issue-workflow:develop-issue <n> mode=<mode>`.

## Storage

The queue directory is `<main repo>/.claude/worktrees/workflow/queue/`, where `<main repo>` is resolved through the git common dir (so every worktree of a repository shares one queue). `CLAUDE_ISSUE_QUEUE_DIR` overrides it.

| File | Role |
|---|---|
| `events.jsonl` | Source of truth: one event per line, hash-chained |
| `events-head.json` | `{schema,seq,hash}` of the last event |
| `state.json` | Cache derived by folding the events: `{schema,format,revision,jobs:{<jobId>:job}}` |
| `.queue.lock` | Fence lock; every mutating command holds it for its transaction |

Event line fields: `schema` (`1`), `seq`, `eventId`, `type`, `jobId`, `at`, `payload`, `prevHash`, `hash`. The first event has `prevHash` = `genesis`; every later event has `prevHash` = the `hash` of the previous line. `hash` is the SHA-256 of the line without `hash` (`jq -cS 'del(.hash)'`) plus a newline, mirroring the execution ledger. Writes go to a temp file (`.events.jsonl.*`, `.state.json.*`) followed by `mv -f`; the event is appended before `events-head.json` and `state.json` are updated. `state.json` can always be rebuilt from `events.jsonl`.

## Job record

| Field | Meaning |
|---|---|
| `jobId` | Stable id: `q-` + the first 16 hex characters of SHA-256 of `<repoId>#<issue>` |
| `repo` | Canonical repo id `github.com/<owner>/<repo>`, lower case; accepted inputs are `owner/repo`, `https://github.com/owner/repo` (optionally `.git`) and `git@github.com:owner/repo.git` |
| `issue` | Issue number |
| `priority` | `0`..`3`, from the labels `P0`..`P3`; default `2`; changed later only by `prioritize` (event `prioritized`) |
| `dependsOn` | List of `{repo,issue}`; cross-repo dependencies are allowed |
| `mode` | `AUTO` or `APPROVE` |
| `authorization` | `null` or `{mode,by,at}` |
| `requirementsSnapshot` | `{sha256, title, requirementIds, capturedAt}`; `sha256` is the SHA-256 of `jq -cS '{title,body}'` of the issue |
| `status` | `queued`, `claimed`, `held`, `done` or `cancelled` |
| `revision` | Per job; `+1` on every change |
| `claim` | `null` or `{token,by,at,leaseDeadline}` |
| `enqueuedAt` | Time the job was enqueued |

## Commands

Besides enqueueing and reading jobs, `scripts/issue-queue.sh` provides the admission and claim lifecycle:

| Command | Effect |
|---|---|
| `authorize <jobId> --mode M --by <login> [--expect-revision r] [--event-id id]` | Sets `authorization` to `{mode,by,at}` |
| `hold <jobId>` / `unhold <jobId>` `[--expect-revision r] [--event-id id]` | Sets the job `held` / back to `queued` |
| `prioritize <jobId> --priority P0..P3 [--expect-revision r] [--event-id id]` | Sets `priority` (event `prioritized`, `revision + 1`); reorders `next`, `ready` and `list` |
| `refresh <jobId> [--issue-json p]` | Takes a new requirements snapshot, `revision + 1`, requeues the job |
| `cancel <jobId> [--expect-revision r] [--event-id id]` | Sets the job `cancelled` |
| `next` | Read-only: the dispatchable job of highest priority, then oldest `enqueuedAt`, then `jobId` |
| `ready [--repo <repo>]` | Read-only: the whole dispatchable set and the blocked jobs (output below) |
| `observe <jobId> [--pr <n>]` | Read-only: the GitHub issue state of the job and, with `--pr`, the merge state of a pull request (output below) |
| `claim [<jobId>] --by <who> [--expect-revision r] [--lease-seconds s] [--event-id id]` | Admits and claims a job; returns the claim `token` |
| `release <jobId> --token t [--outcome requeue\|done\|cancelled] [--event-id id]` | Ends a claim with the given outcome |
| `recover` | Crash recovery (below) |
| `verify` | Audit: checks the hash chain of `events.jsonl` against `events-head.json`; fails closed |
| `log` | Audit: prints the event history |
| `events [--after-seq <n>]` | Read-only: one projected line per event (output below) |

The lease defaults to `CLAUDE_ISSUE_QUEUE_LEASE_SECONDS=3600`.

`authorize`, `hold`, `unhold`, `cancel` and `prioritize` (additive to version 1; without the new options every call
keeps its output, event and exit code):

- `--expect-revision r` is a compare-and-swap on the job `revision`, checked under the lock after the `--event-id`
  replay and the `job_terminal` check and before the no-op short cut; a mismatch is exit 5 `conflict` and records
  nothing.
- `hold` of a held job, `unhold` of an unheld job and `prioritize` to the current priority record no event and print
  `{jobId,revision,idempotent:true}`.
- A done or cancelled job is exit 4 `job_terminal`.
- Success prints `{jobId,revision,status,held,idempotent:false}`; `prioritize` prints
  `{jobId,revision,status,priority,idempotent:false}`.
- `prioritize` and `hold`/`unhold` call no notification hook.

`ready` records no event and runs no recovery; it reads the verified state under the lock and evaluates every
non-terminal job with the admission rules outside the lock. Exit 0 prints one JSON line:

```json
{"schema":1,"revision":<seq>,"ready":[{"jobId","repo","issue","priority","mode","enqueuedAt","revision"}],
 "blocked":[{"jobId","repo","issue","reason"}]}
```

`revision` is the `seq` of the evaluated state. `ready` is ordered exactly like `next` (priority, `enqueuedAt`,
`jobId`), so `ready[0]` is the job `next` returns. `blocked` lists the queued jobs that fail admission in the same
order with the admission reason id (`unauthorized`, `locked`, `closed`, `cycle`, `dependency_open`,
`stale_snapshot`), then the claimed jobs with `reason:"status"`; `done` and `cancelled` jobs are omitted.
`--repo` (any accepted repo form) limits both lists to that canonical repo id; dependencies are still evaluated
against every job. A GitHub failure is exit 6 `github_transient`, an invalid argument exit 64.

`observe` is read only and additive to version 1: it records no event and runs no recovery. It reads the job from
the verified state under the lock, then outside the lock does a GET of `gh api repos/<owner>/<repo>/issues/<n>`
(`.state`, `.state_reason`, `.closed_at`) and, with `--pr <n>`, of `gh api repos/<owner>/<repo>/pulls/<n>`
(`.merged`, `.merged_at`, `.merge_commit_sha`, `.base.ref`); it never calls a mutating `gh` command. Exit 0 prints
one JSON line:

```json
{"schema":1,"jobId":"q-…","repo":"<owner>/<repo>","issue":<n>,"issueState":"OPEN"|"CLOSED",
 "stateReason":<string|null>,"closedAt":<string|null>,
 "pr":null|{"number":<n>,"merged":<bool>,"mergedAt":<string|null>,"mergeCommitSha":<string|null>,"baseRef":"<branch>"}}
```

`stateReason`, `closedAt`, `mergedAt` and `mergeCommitSha` are passed through from GitHub unchanged (GitHub may
report a `mergeCommitSha` for an unmerged pull request; `merged` is authoritative). An unknown job is exit 3
`job_not_found`; a GitHub failure or an unexpected GitHub response is exit 6 `github_transient` (fail closed,
`events.jsonl` unchanged); an invalid `jobId` or `--pr` is exit 64.

`events` is read only and additive to version 1: it records no event, runs no recovery and reads no GitHub state.
Under the lock and after the chain check it prints one JSON line per event with `seq` above `--after-seq`
(default `0`), in `seq` order:

```json
{"schema":1,"seq":<n>,"at":"<ISO UTC>","type":"<event type>","jobId":"q-…","repo":"<owner>/<repo>","issue":<n>,
 "mode":"AUTO"|"APPROVE","status":"<job status>","authorized":<bool>,"openJobs":<n>,"hash":"<event hash>"}
```

`status`, `authorized` (an authorization exists and its mode matches the job mode) and `openJobs` (the number of
jobs that are neither `done` nor `cancelled`) are the values after that event. The output never holds a claim
token, login, title or body. `--after-seq` equal to the head prints nothing; above the head it is exit 5
`conflict`; an invalid value is exit 64; a broken chain is exit 7 `queue_corrupt`.

## Notification hook

After `enqueue`, `authorize`, `refresh`, `cancel` and `release` the queue calls the best-effort hook of
`scripts/notification-hook.sh` ([`notification-contract.md`](notification-contract.md)). It runs after the event is
durable and the lock is released, does nothing without a configured outbox, and changes neither stdout, the exit
code nor the queue files. The queue never reads a notification; a missed hook is caught up from `events`.

## Exit codes

| Exit | Meaning |
|---|---|
| `0` | ok |
| `3` | `not_found` or `nothing_dispatchable` |
| `4` | `invalid_value` |
| `5` | `conflict`: stale revision, claim token mismatch, `stale_snapshot`, or `eventId` payload mismatch |
| `6` | `lock_timeout`, `github_transient` or `write_failed`; nothing is recorded |
| `7` | `queue_corrupt` |
| `64` | usage |

Queue errors are CLI error codes, not AUTO stop reasons; `failure-taxonomy.json` is not extended.

## Admission

A job is never dispatched (by `next` or `claim`) when any rule below applies; the reason is reported:

| Reason | Rule |
|---|---|
| (status) | `status` is not `queued` |
| `unauthorized` | `authorization == null` or `authorization.mode != mode` |
| `closed` | The issue is not OPEN per `select-issue.sh` |
| `locked` | The GitHub conversation is locked (`gh api repos/<owner>/<repo>/issues/<n> --jq .locked`) or the job is `held` |
| `cycle` | The job is on a dependency cycle in the DAG |
| `dependency_open` | A dependency is neither a `done` job in the queue nor CLOSED on GitHub |
| `stale_snapshot` | The current `{title,body}` hash differs from `requirementsSnapshot.sha256`; exit 5 on an explicit claim; `refresh` is required |

GitHub reads happen outside the lock. The transaction then re-checks `revision` under the lock (compare-and-swap), so two concurrent claims yield exactly one winner and one exit 5 `conflict`. A `gh` failure is fail-closed: exit 6 `github_transient`, nothing recorded.

## Idempotency

Mutating commands accept `--event-id <id>`:

- same id + same payload: the stored result is replayed with `idempotent:true` and no new event is written;
- same id + other payload: exit 5 `conflict`.

The event of a call with `--event-id` stores the id and the canonical request it is compared against. For `authorize`,
`hold`, `unhold`, `cancel` and `prioritize` the request is `{cmd,jobId,expectRevision}` plus `{mode,by}` for
`authorize` and `{priority}` for `prioritize`; `expectRevision` is the given value as a string or `""`. The replay runs
before the `--expect-revision` check, so a retry after a lost acknowledgement replays instead of reporting a
conflict; it prints `{jobId,revision,idempotent:true}` with the current revision of the job. A no-op `hold`, `unhold`
or `prioritize` stores nothing, so its retry is the same no-op.

## Crash recovery

`recover` (also run at the start of `claim` and `next`):

- requeues every claim whose `leaseDeadline` has passed and records the event `lease_expired`;
- rebuilds a missing `state.json`, or one whose revision is behind the events, by folding `events.jsonl`;
- removes orphaned `.events.jsonl.*` and `.state.json.*` temp files.

Because the event is appended before the derived files, a crash leaves either no event (nothing recorded) or an event whose cache `recover` rebuilds.

## Audit

`events.jsonl` is the traceable audit evidence: every change is one `schema:1` event with its `eventId`, `type`, `jobId`, `at` and `payload`, chained by `prevHash`/`hash`. `verify` fails closed with exit 7 `queue_corrupt` on a broken chain or a head mismatch; `log` prints the history.

Event types: `enqueued`, `authorized`, `held`, `unheld`, `prioritized` (`priority`, `previousPriority`), `refreshed`,
`cancelled`, `claimed`, `released`, `lease_expired`. Every event bumps the job `revision`; `events` projects
`prioritized` like every other type.
