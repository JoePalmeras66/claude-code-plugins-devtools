# Usage-limit pause contract

Usage exhaustion pauses the affected Herdr context in both `APPROVE` and `AUTO`. Exit 11 (`exhausted`) from `herdr-agent.sh start`, `prompt`, `wait`, or `observe` is a capacity observation, not a role verdict. Keep the agent session and all dependent work suspended; independent contexts may continue. A pause consumes no continuation, fix, stall, or wait budget. The profile's `exhausted` ERE identifies the observation; a missing pattern is not guessed.

## Record and event lifecycle

Each context has `.claude/worktrees/workflow/issue-<n>/recovery/usage-pause/<ctx>.json` (schema 1). The record contains `jobId` (execution-ledger `runId`), `issue`, `ctx`, `role`, `state` (`RUNNING` or `PAUSED_USAGE_LIMIT`), `provider` (profile kind), `model`, `profile`, `fallbackUsed`, `worktree`, `agentName`, `agentPaneId`, `attempt`, `generation`, `attemptId`, `reason` (`usage_limit`), `pausedAt`, `resetAt` (UTC epoch or `null`), `resetSource` (`native_event`, `reset_timestamp`, `retry_after`, or `adaptive_backoff`), `wake` (`{id,dueAt,source,armedAt,consumedAt}`), `knownLimits` (the limit lines the pane showed at the pause, each with up to two lines of context), `wakeDecision` (`resume` once a wake decided it), `probe` (that decision was made without proof of capacity), `resumedAt`, `resumeMode` (`session` or `checkpoint`), `cycles`, `backoffStep`, and `history[]`. Writes use a same-directory temporary file and atomic `mv` under the attempt-fence lock.

The record holds one pending wake event per paused context. Consumed event ids append to `recovery/usage-pause/events.jsonl`; consuming an id twice changes nothing. A timer waits once until `dueAt`, never at an interval. A new, earlier source replaces the pending timer event, and a late timer cannot resume the context after replacement. In particular, a native capacity event supersedes a pending timer when a provider supports one. Repeated exhaustion starts a new cycle in the same context record.

The lifecycle is `usage-pause.sh pause <issue> <ctx>` after exit 11, `await <issue>` for one blocking one-shot wait for the earliest pending event of the issue, `wake <issue> <ctx> --event <id>` for idempotent consumption and a capacity check, then `resume <issue> <ctx>` only when capacity is available. `wake` may return `wait` or `rescheduled` when capacity remains exhausted; arm one new event and await again. A wake that decided `resume` stays in `pending` and `await` with `action:"resume"` until `resume` ran, so a restart in between loses nothing. `pending <issue>` and `status <issue> [<ctx>]` reconcile state after interruption, `await` exit 9 (timeout), or exit 3 (`no_pending_event`). A native capacity signal may call `wake` with `--source native`. The wake action is not itself a role verdict.

In `AUTO`, `role-recovery.sh next <issue> <ctx> --event exhausted` returns `pause`, and recovery after capacity returns uses `capacity_restored`. `resumeMode:session` continues the kept agent with `herdr-agent.sh prompt`. If its pane is gone, `resumeMode:checkpoint` starts a fresh agent of the same role from the saved checkpoint with `CONTINUE: yes`; exhaustion never changes the chosen profile or sets `--fallback`. Normal attempt fencing and staged report rules still apply.

## Adapter observations and wake source order

`scripts/usage-adapters.sh native-events|reset-at|capacity <claude|codex> [--pane-file <path>] [--now <epoch>]` loads the provider adapter. `native-events` returns `{supported,evidence}`; `reset-at` returns `{resetAt,resetSource}` with a UTC epoch and `reset_timestamp` or `retry_after`, or both values `null`; `capacity` returns `available`, `exhausted`, or `unknown`. Its exhaustion expression comes from `USAGE_EXHAUSTED_ERE`, the active profile's ERE. Nothing is sent to a paused agent, so its kept pane still shows the old limit text. Only a limit line that is not in `knownLimits` proves exhaustion; known text alone is `unknown`. At a due timer or a native event, `unknown` resumes the same agent as a probe. A provider that is still exhausted reports its limit again, and that starts the next pause.

After `resume`, `herdr-agent.sh` ignores the same known lines (`usageResume.known` in the context record) until new limit text appears.

Reset times are zone-qualified timestamps, durations, or clock times such as `try again at 3:39 PM` and `resets 3pm (Europe/Berlin)`. A clock time uses the named zone, or the host zone when no zone is named or the host has no data for it. It counts only when its next occurrence is at most 12 hours away; otherwise the message is probably old. A date (`Dec 20th, 2026 3:39 PM`) is taken as written. A reset that is not in the future counts as no reset information, and after a probe that met the limit again (`probeRepeats`), no source wakes the context earlier than the backoff.

The current `usage_native_events` evidence is:

| Provider | Native recovery event for the interactive CLI | Adapter evidence |
|---|---|---|
| Claude Code | `supported:false` | `Claude Code hooks document StopFailure rate_limit, but no CLI usage-recovery event: https://code.claude.com/docs/en/hooks#stopfailure` |
| Codex | `supported:false` | `Codex app-server documents account/rateLimits/updated, but no interactive CLI usage-recovery event: https://learn.chatgpt.com/docs/app-server#rate-limits-chatgpt` |

Choose a wake-up source in this order: native event when the active provider actually exposes one, then an explicit reset timestamp, then a retry-after duration, then bounded adaptive backoff. The current two interactive CLI adapters therefore use a parsed reset timestamp or retry-after when present. Do not infer native support from an exhaustion notification or an app-server API that the interactive CLI does not expose.

Adaptive backoff is the **last resort** when neither a supported native event nor usable reset information is available. Without any such signal, one-shot probes are unavoidable to discover recovery. Start at `CLAUDE_ISSUE_USAGE_BACKOFF_MINUTES` (default 5 minutes), double after an exhausted recheck or a probe that met the limit again within the maximum backoff time, and cap at `CLAUDE_ISSUE_USAGE_BACKOFF_MAX_MINUTES` (default 60 minutes). These bounds prevent rapid polling while ensuring another check is eventually scheduled.
