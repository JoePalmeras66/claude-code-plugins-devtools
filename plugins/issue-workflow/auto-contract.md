# AUTO interaction contract

`failure-taxonomy.json` is authoritative for failure classes, stop reasons, technical signals, and final outcomes. This document describes how the orchestrator applies that taxonomy in `mode=AUTO`. It makes no interactive decision on dialogs, wait budgets, blocked roles, failed gates, or failed completion steps: each is classified, recovered, or stopped. The only interactive exception is the validated `ACCEPTANCE_UNFULFILLABLE` handler below. `APPROVE` is unchanged.

## Failure classes

| Class | Terminal | `finalOutcome` | AUTO handling |
|---|---|---|---|
| `ACCEPTANCE_UNFULFILLABLE` | yes | `acceptance-unfulfillable` | Validated criterion record and terminal choice below |
| `AUTO_PRECONDITION_FAILED` | yes | `precondition-failed` | Stop when capability preflight fails, configuration is invalid, or the full gate is missing |
| `AUTO_RECOVERABLE` | no | `null` | Record a bounded recovery; never stop under this class |
| `AUTO_TECHNICAL_FAILED` | yes | `technical-failed` | Stop with the specific technical reason |
| `IMPLEMENTATION_DEFECT` | yes | `technical-failed` | Stop or perform the bounded repair specified by the workflow |
| `VERIFICATION_DEFECT` | yes | `technical-failed` | Stop with the verifier or dev-server reason |
| `CI_DEFECT` | yes | `technical-failed` | Stop with the CI or gate reason |
| `RUNTIME_TRANSIENT` | yes | `technical-failed` | Stop with the runtime reason when no recovery applies |
| `STALLED` | yes | `technical-failed` | Fresh restart, fallback profile, then stop under the chain deadline |
| `USER_DECISION` | yes | `handed-off` | APPROVE only; these stop codes are refused in AUTO |

Every stop code has exactly one class. The producer column identifies the workflow text that emits or hands off the code.

| Stop reason | Class | Producer |
|---|---|---|
| `acceptance_unfulfillable` | `ACCEPTANCE_UNFULFILLABLE` | develop-issue step 2, via `unfulfillable` |
| `awaiting_manual_merge` | `USER_DECISION` | `atomic-commits-and-open-pr` |
| `awaiting_manual_pr` | `USER_DECISION` | develop-issue Completion |
| `ci_recovery_exhausted` | `AUTO_TECHNICAL_FAILED` | auto-completion step A2 via `ci-recovery.sh` |
| `ci_unavailable` | `CI_DEFECT` | auto-completion step A2 |
| `ci_wait_failed` | `CI_DEFECT` | auto-completion step A2 |
| `close_blocked` | `AUTO_TECHNICAL_FAILED` | auto-completion step A4 |
| `close_no_verdict` | `AUTO_TECHNICAL_FAILED` | auto-completion step A4 |
| `close_skipped` | `AUTO_TECHNICAL_FAILED` | auto-completion step A4 |
| `dev_server_failed` | `VERIFICATION_DEFECT` | develop-issue step 5 |
| `fix_blocked` | `IMPLEMENTATION_DEFECT` | develop-issue step 6 |
| `fix_limit_reached` | `IMPLEMENTATION_DEFECT` | develop-issue step 6 |
| `full_gate_missing` | `AUTO_PRECONDITION_FAILED` | auto-completion step A0 or A2 |
| `gate_failed` | `CI_DEFECT` | auto-completion step A2 |
| `implementation_blocked` | `IMPLEMENTATION_DEFECT` | develop-issue step 4 |
| `integration_evidence_missing` | `AUTO_PRECONDITION_FAILED` | auto-completion step A2b: `gate` finds no `verified` selective or local evidence for the exact PR head of an integration PR (#286) |
| `invalid_configuration` | `AUTO_PRECONDITION_FAILED` | develop-issue steps 2, 3, 4b.3, 4e.3, 6 |
| `ledger_corrupt` | `AUTO_TECHNICAL_FAILED` | `execution-ledger.sh resume` or `guard` |
| `merge_failed` | `AUTO_TECHNICAL_FAILED` | auto-completion step A3 |
| `merge_repair_exhausted` | `IMPLEMENTATION_DEFECT` | develop-issue step 4b.6 |
| `merge_unconfirmed` | `AUTO_TECHNICAL_FAILED` | auto-completion step A3 |
| `merger_blocked` | `IMPLEMENTATION_DEFECT` | develop-issue step 4b.6 |
| `plan_blocked` | `AUTO_TECHNICAL_FAILED` | develop-issue step 2 |
| `plan_rejected` | `USER_DECISION` | develop-issue step 2 |
| `planner_budget_exhausted` | `AUTO_TECHNICAL_FAILED` | develop-issue step 2 |
| `preflight_failed` | `AUTO_PRECONDITION_FAILED` | develop-issue steps 0 and 3, via `auto-preflight.sh` |
| `prepare_failed` | `AUTO_TECHNICAL_FAILED` | auto-completion step A1 |
| `replan_budget_exhausted` | `AUTO_TECHNICAL_FAILED` | develop-issue step 3 |
| `runtime_dialog` | `AUTO_TECHNICAL_FAILED` | develop-issue step 4c |
| `runtime_failure` | `RUNTIME_TRANSIENT` | develop-issue lifecycle or auto-completion step A4 |
| `runtime_invariant` | `AUTO_TECHNICAL_FAILED` | develop-issue section R/4e.1 via `role-recovery.sh` |
| `stalled` | `STALLED` | develop-issue step 4e.3 |
| `user_cancelled` | `USER_DECISION` | develop-issue step 4c or 4e.3, APPROVE only |
| `verification_blocked` | `VERIFICATION_DEFECT` | develop-issue step 5 |
| `verifier_no_verdict` | `RUNTIME_TRANSIENT` | develop-issue step 5 |
| `work_packages_blocked` | `AUTO_TECHNICAL_FAILED` | develop-issue step 3 |
| `wrong_base` | `AUTO_PRECONDITION_FAILED` | develop-issue step 5 (`full-gate-policy.sh target` exit 7) and auto-completion step A2b (`gate`, `local-gate` or `merge` refuse a release or foreign base; an issue run never merges into the release branch, #286) |

## Capability preflight

In AUTO, `auto-preflight.sh global` runs in develop-issue step 0 before selection. After the plan gate auto-approves the plan, `auto-preflight.sh issue <number>` runs in step 3 before `auto-worktree.sh ensure`, the first repository or worktree change. Each stage must return PASS (exit 0) before the workflow makes the repository or worktree change it guards. Exit 7 is `AUTO_PRECONDITION_FAILED`; its JSON `failed` field names the failure codes. Exit 64 is a usage error. The script is read-only and writes no file.

AUTO never runs a login or setup command and never pauses for input to resolve a failed preflight. The user fixes prerequisites interactively outside AUTO and reruns. Neither stage bypasses rulesets, hooks or permissions. Browser verification is required only when the plan requires it. The merge strategy is fixed before work starts.

## Recovery and stalls

`AUTO_RECOVERABLE` is recorded only through `workflow-summary.sh recover <n> AUTO_RECOVERABLE`: planner and implementer continuations, manifest replans, and merge repairs each record one recovery. It is never a stop reason or final outcome.

`role-recovery.sh check <n> <ctx> [--worktree <path>] [--pr <number>]` runs before each wait round and is the only AUTO stall authority. `max_wait_rounds` is not an AUTO limit and keeps its APPROVE meaning. The stall deadline rests on the last material progress, in monotonic seconds, against the role's stall budget `CLAUDE_ISSUE_STALL_BUDGET_SECONDS_<ROLE>`, else `CLAUDE_ISSUE_STALL_BUDGET_SECONDS` (default `1800`).

Material progress is exactly one of these seven kinds, read by `material-progress.sh`: a new tool call with a successful result (`tool`), a completed command (`command`), a new test or verification result (`test`), a relevant file change (`file`), a new structured role checkpoint (`checkpoint`), new evidence (`evidence`), and defined GitHub or PR state progress (`github`). Identical tool calls count once per attempt.

Not material progress, and never an extension of the deadline: repeated status messages, identical observe output, a `working` or `still thinking` status, and pure token or text production. Pane text and agent status are never an input.

`check` exits as follows:

| Exit | Meaning | AUTO handling |
|---|---|---|
| 0 | No stall; prints nothing | Start the next wait round |
| 8 | Stalled; the printed decision is `restart` or `fallback` | Record `recover <n> STALLED`, close the context, act on the printed `action` |
| 7 | The printed decision is `fail`: recovery is exhausted or the absolute deadline passed | Record `stop <n> stalled`, with the printed `signal` |
| 4 | Invalid configuration or no monotonic clock | Record `stop <n> runtime_invariant` |

An attempt stalls once: a budget overrun moves it to `STALLED` exactly once per attempt, and that attempt's ledger holds at most one `stalled` event. A repeat, from `check` or from `role-recovery.sh next --event stalled`, replays the recorded decision with `replayed:true` and changes nothing. After exit 8 the transition has already happened, so never also call `next --event stalled`. Outside the `check` flow that call remains available without a budget test: it stalls the current attempt.

The chain first starts a fresh agent for the same role, then tries the fallback profile, then records `stop <n> stalled` when recovery is exhausted. Planner and implementer continuations carry `CONTINUE: yes`; a stalled merger uses the AUTO rebuild repair path. A wait budget never becomes an acceptance blocker.

In AUTO, provider exhaustion returns the `pause` decision and suspends the affected context under the [usage-limit pause contract](usage-pause-contract.md). After capacity returns, `capacity_restored` continues the same role and profile; it does not consume the stall or fallback chain. APPROVE also pauses on exit 11. An implementer `BLOCKED` with a `delegate ` blocker (except `delegate codex auth lost` and `delegate args`) goes through `role-recovery.sh next <n> <ctx> --event delegate_blocked`: one fresh attempt, then the fallback profile, then `stop <n> implementation_blocked`; APPROVE is unchanged. A transient runtime failure gets a bounded fresh retry, then records `stop <n> runtime_failure` with signal `transient_retries_exhausted`. A runtime invariant violation or unknown runtime state records `stop <n> runtime_invariant`; the latter carries signal `unknown_runtime_state`.

| Role recovery event | Decision | Effect |
|---|---|---|
| `exhausted` | `pause` | Persist `PAUSED_USAGE_LIMIT` and await capacity without changing the profile or attempt budget |
| `capacity_restored` | resume | Continue the kept session, or start the same role from its checkpoint if the pane is gone |

When `herdr-agent.sh wait` returns a blocked outcome with `reasonCode: auto_deny_pending` and `autoDenySeconds`, run `role-recovery.sh next <n> <ctx> --event auto_deny --countdown <autoDenySeconds>`. Decision `wait` starts the next `herdr-agent.sh wait` round, never a key or `resume`; decision `fail` records `stop <n> runtime_dialog`. The auto-deny budget is the countdown plus `CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS`, bounded by `CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES`. A runtime dialog without a countdown can use `herdr-agent.sh resume` only when the active profile's dialog policy is `safe` and the safe-continue budget permits it. Permission and trust prompts are never safe. Otherwise record `stop <n> runtime_dialog`.

The recovery knobs are `CLAUDE_ISSUE_STALL_BUDGET_SECONDS` and `CLAUDE_ISSUE_STALL_BUDGET_SECONDS_<ROLE>` (default `1800`, seconds without material progress; `<ROLE>` is uppercase with `-` as `_`), `CLAUDE_ISSUE_MAX_STALL_RESTARTS` (default `1`, fresh restarts before fallback), `CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES` (default `2`, fresh transient retries), `CLAUDE_ISSUE_MAX_SAFE_CONTINUES` (default `3`, safe dialog continuations), `CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS` (default `30`, seconds of grace after the auto-deny countdown), and `CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES` (default `180`, absolute deadline for the entire role recovery chain). Exceeding the deadline records `stop <n> stalled` with signal `recovery_deadline_exceeded`, regardless of remaining restart, retry, fallback, or continuation budget.

## Attempt fencing

Every `role-recovery.sh begin`, and every `next` that returns `restart` or `fallback`, mints a new generation of the execution context in `recovery/generations.json`. The generation counts per context `<ctx>`, never per role, and only ever rises, so parallel `wp-<id>` siblings do not fence each other. The token `<ctx>:<generation>:<attemptId>` identifies one attempt; `attempt-fence.sh current <issue> <ctx>` prints it without changing anything.

Staged writes keep a late attempt away from the canonical files. An attempt writes into `attempts/<ctx>/g<generation>/`, the path printed by `attempt-fence.sh stage`, which mirrors the workflow directory. `attempt-fence.sh publish <issue> <ctx> --token <token>` moves that staged tree to its canonical paths under the fence lock and records `publishedGeneration` last; publishing the same generation again is idempotent. `herdr-result.sh` publishes an accepted or `BLOCKED` report before it returns, so downstream steps read canonical paths only, never `attempts/`. Without a chain, `stage` and `publish` are pass-through.

A superseded token is refused with exit 5, the JSON error `stale_attempt` (the signal in `failure-taxonomy.json`, class `AUTO_RECOVERABLE`) and the JSON reason `STALE_ATTEMPT`, and every refusal adds one record to `recovery/fence-rejects.jsonl`. The guarded operations are `publish`, the role result of `herdr-result.sh`, every writing `workflow-summary.sh` command, `work-packages.sh` `merge` and `finalize`, `close-issue.sh`, and every appending `execution-ledger.sh` command. `workflow-summary.sh`, `work-packages.sh`, `close-issue.sh` and `execution-ledger.sh` run the guard `fence_guard`, which checks `CLAUDE_ISSUE_ATTEMPT_FENCE` and is a no-op when it is unset. `CLAUDE_ISSUE_FENCE_LOCK_SECONDS` (default `30`, positive) bounds the fence lock: a lock is broken only when it is at least that old and its owner process is gone, and a waiter that gives up gets exit 6 `lock_timeout` with nothing written.

In AUTO, call `role-recovery.sh fence <issue> <ctx> --attempt <n>` before accepting any role report or result. The attempt number belongs to the agent invocation that produced the output. Exit 0 confirms the current attempt. Exit 5 with `stale_attempt` means discard the output, including any verdict or proposed action, and continue from the current persisted chain. A stale attempt is handled without seeking input; AUTO continues from the persisted chain.

The fencing has two limits. Live worktree edits are not fenced: staging covers the workflow directory only, so a zombie that still runs can change files in its worktree until its context is closed. The token is carried, not enforced: a stale merger or close role that drops the token runs with `CLAUDE_ISSUE_ATTEMPT_FENCE` unset, so its `work-packages.sh` or `close-issue.sh` call passes the no-op guard; merge and close readback under `Execution ledger` remain the check for that case.

## Execution ledger

The develop-issue ledger preamble and Resume procedure follow. In `AUTO`, the Execution Ledger is the persisted resume authority, even though the ordinary run summary is only an audit index. The orchestrator makes exactly these ledger calls: `begin`, `resume`, `quarantine` (below) and `checkpoint package_complete` (develop-issue step 4d). The scripts feed every other record through their hooks. `APPROVE` makes no ledger call.

Ledger start, before the first summary call of an `AUTO` run, from the main repository:

1. Quarantine, only when the previous run of this issue stopped with `ledger_corrupt`: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" show <number>` reports `stopReason` `ledger_corrupt` (a non-zero exit means no previous stop). This is the only read of the summary for a decision, and it uses only that field. Then the explicit first ledger call of this run is `bash "${CLAUDE_PLUGIN_ROOT}/scripts/execution-ledger.sh" quarantine <number>`. Exit 0 continues with `begin`, and so does exit 3 (`no_ledger`, `not_corrupt`). Any other exit stops as `runtime_failure`. Never quarantine for any other reason, and never repair the ledger by hand.
2. Begin: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/execution-ledger.sh" begin <number> --mode AUTO --input-head <git rev-parse HEAD> --branch issue/<number>-<short-slug>`, using the same branch name as the later `auto-worktree.sh ensure`. It prints `{runId,resumed}`.
3. Summary: on `resumed:false` run `start` as usual. On `resumed:true` run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" ensure <number> AUTO` instead of `start`, so the summary of the interrupted run survives, then continue with Resume below.

Exit 7 of `begin`, `resume` or a `guard` (`result:"ledger_corrupt"`) stops the run without a question: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" ensure <number> AUTO`, then `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" stop <number> ledger_corrupt`, whose reason the next run reads in preamble step 1. Exit 7 of `guard prepare` with `result:"already_merged"` is no corruption: run Resume instead of prepare. Any other non-zero exit of `begin` stops as `runtime_failure`.

Resume: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/execution-ledger.sh" resume <number> [--pr <n>]` reconciles with GitHub and prints `{runId,action,next,lastSafeCheckpoint,completed,completedPackages,pr,head,reconciled,revoked,skip,class}`. Act only on `next`, never on the summary, a report or a memory of the earlier run. Exit 6 (`github_transient`, `lock_timeout`) never counts as state: rerun `resume` within `CLAUDE_ISSUE_MAX_GH_RETRIES`, then stop as `runtime_failure`. Never repeat a step that `skip` lists (`pr_create`, `merge`, `close`).

In this `next` table, numbered steps and Completion steps (A0–A4) mean the develop-issue steps:

| `next` | Continue with |
|---|---|
| `plan` | step 2 |
| `implement` | step 3, then step 4 without the packages in `completedPackages` |
| `verify` | step 5 |
| `fix` | step 6 |
| `prepare` | Completion, always `atomic-pr.sh verified` (A0) first, then prepare (A1) |
| `ci` | Completion, wait for CI (A2) |
| `gate` | Completion, gate (A2) |
| `close` | Completion, close (A4) |
| `cleanup` | best-effort worktree and Herdr cleanup, then `complete <number>` |
| `complete`, `done` | `complete <number>` |
| `stop` | `stop <number> <stopReason>` of the output (`merge_failed`) |

Develop-issue step 4d, in `AUTO`, after an accepted implementer result (exit 0; for `READY_FOR_COMMIT` only after `work-packages.sh commit` succeeded) run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/execution-ledger.sh" checkpoint <number> package_complete --key <ctx> --commit <commit>`. `<commit>` is `git rev-parse issue/<number>-wp-<id>` in the main repository for a package and `git -C <auto> rev-parse HEAD` for `single`. A repeat appends nothing. A non-zero exit is reported in the final summary like a summary call and never changes the result or the next step; a corrupt ledger is refused by the next `guard`.

`recovery/ledger.jsonl` is the resume authority of an AUTO run. `execution-ledger.sh` is its only writer; `recovery/ledger-head.json` (`{schema,seq,hash}`) is written after the log. The supporting records are the `recovery/*.json` role and verification chains, `recovery/usage-pause/<ctx>.json`, `recovery/generations.json` (generation, attempt and `publishedGeneration` per context), `recovery/fence-rejects.jsonl` (append-only, one record per reject with time, ctx, role, operation, requested and current generation), the CI recovery state, and merge and close readback. They keep their own rules; on resume none of them overrides the ledger, and the workflow summary stays an audit index.

Each line is one full snapshot with the fixed key order `schema`, `seq`, `at`, `event`, `checkpoint`, `key`, `source`, `runId`, `issue`, `pr`, `phase`, `role`, `ctx`, `attemptId`, `generation`, `startedAt`, `updatedAt`, `lastMaterialProgressAt`, `stallDeadline`, `state`, `inputHeadSha`, `outputCommitSha`, `evidenceRefs`, `recoveryCount`, `profile` (`stage`, `useFallback`), `finalOutcome`, `prevHash`, `hash`. `event` is `begin`, `transition`, `checkpoint`, `reconcile`, `revoke`, `reopen`, `finish`, `heartbeat` or `stalled`; `state` is `running`, `recovering`, `stopped` or `completed`; `source` is `local` or `github`. The legal state moves are `running` to and from `recovering`, `running` or `recovering` to `stopped` or `completed`, and `stopped` to `running`.

The checkpoints are `plan_accepted`, `package_complete`, `merge_complete`, `verifier_verdict`, `fixer_handoff`, `pr_created`, `ci_passed`, `merged` and `issue_closed`. A repeat of the same checkpoint, `key` and head while it is not revoked appends nothing. `key` is the package id for `package_complete`, the merge head or `final` for `merge_complete`, and the verdict `PASS`, `READY_FOR_CI` or `FAIL` for `verifier_verdict`.

Hash chain: `hash` is the SHA-256 over `jq -cS` of the record without `hash`; `prevHash` is the `hash` of the preceding record, and the first record carries `genesis`. An append is atomic (a same-directory temp file, then `mv -f`, then the head file), so a kill leaves no torn line. A head exactly one record behind the log is the legal crash window and is repaired on the next append; a head ahead of the log, or an equal `seq` with another hash, is `truncated`. `execution-ledger.sh verify <issue>` checks the whole chain and every field; `begin`, `resume` and `guard` run it.

No free text and no secrets: every value is an enum, integer, SHA, role, ctx, `key` pattern or an `evidenceRefs` path. `evidenceRefs` holds at most 16 paths relative to the workflow directory, without `..` and without credential prefixes. A record over 4096 bytes is refused. A refusal is exit 4 `invalid_value` naming the field, writes nothing and never echoes the value; a secret placed by hand makes the ledger corrupt.

- `execution-ledger.sh begin <issue> --mode AUTO --input-head <sha> --branch <branch>` creates the run under the lock. An open ledger returns the same `runId` with `resumed:true`; a `stopped` ledger appends `reopen`, raises `recoveryCount` by one and also returns `resumed:true`; a `completed` ledger is archived as `recovery/ledger-<runId>.jsonl` and a new run starts.
- `execution-ledger.sh checkpoint <issue> <name> [--key --pr --head --commit --evidence <ref>...]` records a checkpoint and updates `lastMaterialProgressAt`. `transition`, `finish`, and the read-only `show` and `log` cover the rest of the run.
- `execution-ledger.sh heartbeat <issue> --ctx <ctx> --attempt-id <id> --generation <n> --kind <kind> --stall-deadline <iso|epoch>` records material progress of the attempt with `<kind>` as `key`, and updates `lastMaterialProgressAt` and `stallDeadline`. `role-recovery.sh check` appends one heartbeat with the first changed kind, and `material-progress.sh event <issue> <ctx> --kind <kind>` appends one for the current attempt, which refuses every kind outside the seven material kinds with exit 4. Pure liveness never writes a heartbeat.
- `execution-ledger.sh stalled <issue> --ctx <ctx> --attempt-id <id> --generation <n>` records `stall_budget_exceeded` once per `attemptId`; a repeat appends nothing and prints `{"recorded":false,"duplicate":true}`. `role-recovery.sh` is its caller, for both `check` and `next --event stalled`.
- `execution-ledger.sh resume <issue> [--pr <n>]` reconciles and derives the next action. Without a ledger it exits 3.
- `execution-ledger.sh guard <issue> <prepare|merge|close>` runs before an irreversible step. It exits 0 without a ledger or when the ledger is valid, and exit 7 with `result:"ledger_corrupt"` when it is invalid; for `prepare` it also exits 7 with `result:"already_merged"` when `merged` is held.
- `execution-ledger.sh quarantine <issue>` moves an invalid log and its head to `recovery/ledger-corrupt-<epoch>.jsonl` and `.head.json` and prints the path; on a valid ledger it exits 3 `not_corrupt`. It is the explicit technical recovery of the following rerun, never automatic.

GitHub wins for external state. `resume` takes the PR from `--pr`, the ledger, or the highest-numbered PR of the branch, then runs `completion-state.sh` and reconciles one record per difference with `source:"github"`. A failed query never counts as state: exit 6 ends `resume` with nothing appended. GitHub ahead: a PR without `pr_created`, a MERGED PR without `merged`, or a CLOSED issue without `issue_closed` is adopted by `reconcile`. Ledger ahead: `merged` on an OPEN PR revokes `merged` and `ci_passed`; `issue_closed` on an OPEN issue revokes it; `ci_passed` on another head than the PR head revokes it; `verifier_verdict` `PASS` or `READY_FOR_CI` on another head than an OPEN PR head revokes it. A repeated `resume` appends nothing.

The decision order takes the first match:

1. PR CLOSED unmerged: `stop` with `merge_failed`.
2. `finalOutcome` completed: `done`.
3. `merged` held: the `next` of `completion-state.sh`, mapped to `close`, `cleanup` or `complete`.
4. `ci_passed` held: `gate`.
5. `pr_created` held: `ci`.
6. Latest verdict `PASS` or `READY_FOR_CI`: `prepare`.
7. Latest of verdict `FAIL` and `fixer_handoff`: `fix` for the verdict, `verify` for the handoff.
8. `merge_complete` with key `final` or `package_complete` with key `single`: `verify`.
9. Any other `package_complete` or `merge_complete`, or `plan_accepted`: `implement`.
10. Otherwise `plan`.

The output names `runId`, `action`, `next`, `lastSafeCheckpoint`, `completed`, `completedPackages`, `pr`, `head`, `reconciled`, `revoked`, `skip` and `class:"AUTO_RECOVERABLE"`. `skip` lists the irreversible steps not to repeat (`pr_create`, `merge`, `close`). Re-check irreversible merge and close steps through this readback of the external state instead of repeating them from an uncertain local state.

A corrupt or inconsistent ledger fails closed. `verify` reports one of `malformed_line`, `schema`, `seq_gap`, `hash_mismatch`, `chain_break`, `run_mismatch`, `illegal_transition`, `invalid_value` or `truncated`. `resume` then exits 7 with `action:"technical_recovery"`, `stopReason:"ledger_corrupt"` and `class:"AUTO_TECHNICAL_FAILED"` and appends nothing; `guard` refuses prepare, merge and close the same way. The run records `stop <n> ledger_corrupt`, never continues blindly, and never repairs the ledger by hand.

A ledger hook failure never changes a gate. The library call `ledger_hook` returns at once without a ledger and otherwise runs after the external step already happened: on failure it prints one stderr line and returns 0, and the next `resume` reconciles the gap. Only `guard` refuses a step, and only on an invalid ledger; `ledger_guard` returns 0 without a ledger.

Exit codes of `execution-ledger.sh`: 0 success, 3 `no_ledger` (or `not_corrupt`), 4 `invalid_value` or `invalid_configuration`, 5 `stale_attempt`, 6 `lock_timeout` or `github_transient`, 7 `ledger_corrupt`, 64 usage.

## Usage-limit pause

Exit 11 records `PAUSED_USAGE_LIMIT` per context under `recovery/usage-pause/<ctx>.json`. `usage-pause.sh pause|await|wake|resume` keeps the same role and profile, uses a one-shot wake event, checks capacity, and resumes only when it is available. `role-recovery.sh` uses decisions `pause` and `capacity_restored`; neither selects a fallback. See [usage-pause-contract.md](usage-pause-contract.md) for the schema, source order, adapter evidence, and bounded last-resort backoff.

## AUTO E2E matrix

The harness is `plugins/issue-workflow/tests/test-auto-e2e-roles.sh`. It covers 28 cases. For every case, assert `userQuestions == 0`, except case 23, which asserts `userQuestions == 1` and that the question type is `ACCEPTANCE_UNFULFILLABLE`.

| Cases | Coverage | `userQuestions` |
|---|---|---|
| 1-7 | Role start, success, stale result, restart, stall fallback, usage pause, capacity restored | 0 |
| 8-14 | Stall, deadline, transient, dialog, auto-deny, invariant, repeated usage pause | 0 |
| 15-21 | Verifier, fixer, environment, replan, CI wait, CI fix, review repair | 0 |
| 22 | Merge readback after resume | 0 |
| 23 | Validated acceptance unfulfillable | 1 `ACCEPTANCE_UNFULFILLABLE` |
| 24-28 | Close readback, head drift, base sync, gate failure, terminal recovery | 0 |

## Verifier and fixer loop

`verify-recovery.sh begin <issue>` records `criteriaCount` and `acceptanceDigest`: SHA-256 of the issue's acceptance-criteria and tests/verification sections plus `plan/acceptance-matrix.md`. Before every `next` decision the digest is recomputed. A mismatch fails with `verification_blocked`, signal `acceptance_integrity_violation`; no changed criterion can be silently accepted. `next <issue> --event <event> [--criteria <p>/<f>/<b>] [--blocker-type <T>] [--criterion AC-<k>] [--reason <code>]` returns `action`, `attempt`, `useFallback`, `replan`, `criterion`, `reason`, `stopReason`, `signal`, and `class`. Exit 0 covers nonterminal actions, `complete`, and `escalate`; exit 7 is `fail`; exit 3 is `no_chain` or `invalid_transition` after an escalation or terminal action; exit 4 is `invalid_configuration`; exit 64 is usage. Nonterminal actions have class `AUTO_RECOVERABLE`, `escalate` has class `ACCEPTANCE_UNFULFILLABLE`, and terminal actions have the stop reason's taxonomy class.

`verificationBlockerTypes` in `failure-taxonomy.json` assigns `ENVIRONMENT` and `DEPENDENCY` to `VERIFICATION_DEFECT`, `RUNTIME` to `RUNTIME_TRANSIENT`, and `ACCEPTANCE_UNFULFILLABLE` to `ACCEPTANCE_UNFULFILLABLE`. The blocker type comes from `fields.BLOCKER_TYPE`; criterion and reason come from `fields.BLOCKER`. A malformed, absent, or unknown type takes the runtime path. The reason for an acceptance blocker must be in `unfulfillableReasons`, and `AC-<k>` must be between 1 and `criteriaCount`.

| Event | Action and bound |
|---|---|
| `pass --criteria <p>/<f>/<b>` while expecting verify | `complete` only for a verifier `PASS` or `READY_FOR_CI` with `f=0`, `b=0`, and `p >= criteriaCount`; otherwise `fail` with `verification_blocked` and `acceptance_integrity_violation` |
| `fail` while expecting verify | `fix` while fix attempts remain; then `replan` while replans remain; then `fail` with `fix_limit_reached` |
| `no_verdict` while expecting verify | `verify` in a fresh context while verifier retries remain; then `fail` with `verifier_no_verdict` and `transient_retries_exhausted` |
| `blocked` with `ENVIRONMENT` or `DEPENDENCY` | `recover_environment` while environment recoveries remain; then `fail` with `verification_blocked` |
| `blocked` with `RUNTIME`, missing, or unknown type | Fresh `verify` retries as for `no_verdict`; on exhaustion `fail` with `verification_blocked` |
| `blocked` with valid `ACCEPTANCE_UNFULFILLABLE` criterion and reason | `escalate` once per chain; an invalid or missing criterion or reason takes the `RUNTIME` path |
| `dev_server_failed` | `recover_environment` while environment recoveries remain; then `fail` with `dev_server_failed` |
| `fix_ready` while expecting fix | `verify` in a fresh verifier context; in any other state, `invalid_transition` |
| `fix_blocked` while expecting fix | First `fix` in a fresh context, then `fix` with `useFallback:true`, then `replan` while replans remain, then `fail` with `fix_blocked` |
| `replan_ready` | `fix` with `replan:<r>` and reset fix attempts and fixer retries |
| `replan_blocked` | Valid acceptance blocker: `escalate`; otherwise `fail` with `plan_blocked` |

The bounds are `CLAUDE_ISSUE_MAX_VERIFIER_RETRIES` (default `2`), `CLAUDE_ISSUE_MAX_ENV_RECOVERIES` (default `2`), `CLAUDE_ISSUE_MAX_FIX_REPLANS` (default `1`), and `CLAUDE_ISSUE_MAX_FIX_ATTEMPTS` (default `5`). Record `recover <n> AUTO_RECOVERABLE` for each fresh verify retry, environment recovery, fixer retry, and replan. Environment recovery stops the dev server and starts it again in the next attempt. A replan supplies a fresh fixer; every fix or replan is followed by a fresh verifier. The verifier alone authorizes PASS. A verifier or fixer stall goes through `role-recovery.sh` for `role-verify` or `role-fix`: restart in a fresh context without `CONTINUE: yes`, use the profile fallback when directed, then stop `stalled` when recovery fails. AUTO never prompts on a blocked verdict, missing verdict, dev-server failure, or fix limit.

## CI, review and gate repair loop

`scripts/ci-recovery.sh begin <issue> <pr> <head>` atomically writes `.claude/worktrees/workflow/issue-<n>/recovery/ci-loop.json` with schema `1`, `pr`, bound `head`, `greenHead:null`, `expect:"wait"`, counters `fixes`, `fixRetries`, `waitRounds`, `transientRetries`, `headDrifts`, `baseSyncs`, and `mergeAttempts` initialized to `0`, plus `addressedReviews:[]` and `events:[]`. `show <issue>` displays that state. `next <issue> --event <e> [--head <sha>] [--local-head <sha>] [--reviews <id,...>]` atomically advances it, using the same state-write discipline as `verify-recovery.sh`, and prints `action`, `head`, `attempt`, `useFallback`, `backoffSeconds`, `evidenceKind`, `stopReason`, `signal`, and `class`. Exit `0` returns an action, exit `7` returns `fail`, exit `3` means `no_chain`, `invalid_transition`, or `missing_input`, exit `4` means `invalid_configuration`, and exit `64` means usage. Nonterminal actions have class `AUTO_RECOVERABLE`; failures take their class from `failure-taxonomy.json`.

All six limits are positive integers: `CLAUDE_ISSUE_MAX_CI_FIXES` (default `3`, shared by CI and review fixes), `CLAUDE_ISSUE_MAX_CI_WAIT_ROUNDS` (default `2`), `CLAUDE_ISSUE_MAX_GH_RETRIES` (default `3`), `CLAUDE_ISSUE_MAX_HEAD_DRIFTS` (default `2`), `CLAUDE_ISSUE_MAX_BASE_SYNCS` (default `2`), and `CLAUDE_ISSUE_MAX_MERGE_ATTEMPTS` (default `2`). Wait and transient requery backoff is `CLAUDE_ISSUE_CI_POLL_SECONDS * 2^(n-1)`, capped at `300` seconds. Budget exhaustion ends as `AUTO_TECHNICAL_FAILED` without escalation.

| Event | Action and bound |
|---|---|
| `ci_success --head H` | `gate` and set `greenHead=H` only when H equals the bound head |
| `ci_not_required --head H` (only while expecting `wait` and with `branch_policy_active`) | `gate` (expect `gate`) and set `greenHead=H` when H equals the bound head; a foreign head `requery`; without active branch policy or at another expect `invalid_transition` (exit 3), state unchanged |
| Any evidence event with `--head H` where H differs from the bound head | `requery` and clear `greenHead`; old-head evidence cannot advance the loop. The explicit `head_changed` and `pushed` transitions below handle rebinding. |
| `ci_pending` | `wait` with backoff while wait rounds remain; otherwise `fail` with `ci_recovery_exhausted`, signal `wait_budget_exceeded` |
| `ci_failure` | `fix` with `evidenceKind:"ci"` while the shared fix budget remains; otherwise `fail` with `ci_recovery_exhausted`, signal `ci_failure` |
| `changes_requested --reviews <id,...>` | `fix` with `evidenceKind:"review"` for unaddressed IDs while fixes remain; if those fixes are exhausted, `fail` with `ci_recovery_exhausted`, signal `review_changes`. If every ID was addressed by a pushed fix, `wait` within the wait budget, then `fail` with `ci_recovery_exhausted`, signal `review_changes` |
| `head_changed --head H --local-head L` | If H equals L and head drifts remain, rebind to H, clear `greenHead`, and `wait`; for a foreign head or exhausted drift budget, `fail` with `ci_wait_failed`, signal `head_drift` |
| `base_drift` (gate event, also accepted while expecting `merge`) | `sync` while base syncs remain; otherwise `fail` with `ci_recovery_exhausted`, signal `base_drift` |
| `transient` | `requery` with backoff while GitHub retries remain; otherwise `fail` with `ci_recovery_exhausted`, signal `transient_retries_exhausted` |
| `gate_pass --head H` | `merge (expect merge)` only when H equals both the bound head and `greenHead`; otherwise `requery` |
| `gate_blocked` | `fail` with `gate_failed` |
| `fix_ready` | `verify` |
| `fix_blocked` | First `fix` in a fresh context, then `fix` with `useFallback:true`, then `fail` with `ci_recovery_exhausted` |
| `verified` | `prepare` |
| `pushed --head H` | If H differs from the bound head, rebind to H, clear `greenHead`, reset `waitRounds` and `transientRetries`, mark the fix's review IDs addressed, then `wait`; if H equals the bound head, `fail` with `ci_recovery_exhausted`, signal `unknown_runtime_state` |
| `synced --head H` while expecting `sync` | `verify` |
| `sync_conflict` while expecting `sync` | `fail` with `gate_failed`, signal `merge_conflict` |
| `transient` while expecting `sync` | `requery` |
| `merged --head H` while expecting `merge` | `close` (terminal) when H equals the bound head; otherwise `requery` |
| `merge_rejected` while expecting `merge` | `requery` while merge attempts remain; otherwise `fail` with `merge_failed` |
| `transient` while expecting `merge` | `merge` with backoff while retries remain; otherwise `fail` with `ci_recovery_exhausted`, signal `transient_retries_exhausted` |
| `ci_pending`, `ci_failure`, `changes_requested`, `head_changed`, `gate_blocked`, or `base_drift` while expecting `merge` | Apply the corresponding gate event action above |

Expected actions include `sync` and `merge`; for example, `base_drift->sync->synced->verify->verified->prepare->pushed->wait->...->merge->merged->close`.

`close` and every `fail` are terminal. A later `next` returns `invalid_transition`.

## Technical signals

Signals are diagnostic classifications, never `ACCEPTANCE_UNFULFILLABLE`. They cannot be used as an `unfulfillable` reason.

| Signal | Class |
|---|---|
| `stale_attempt` | `AUTO_RECOVERABLE` |
| `runtime_missing` | `RUNTIME_TRANSIENT` |
| `provider_outage` | `RUNTIME_TRANSIENT` |
| `github_transient` | `RUNTIME_TRANSIENT` |
| `transient_retries_exhausted` | `RUNTIME_TRANSIENT` |
| `timeout` | `STALLED` |
| `wait_budget_exceeded` | `STALLED` |
| `stall_budget_exceeded` | `STALLED` |
| `recovery_deadline_exceeded` | `STALLED` |
| `ci_failure` | `CI_DEFECT` |
| `head_drift` | `CI_DEFECT` |
| `base_drift` | `CI_DEFECT` |
| `review_changes` | `CI_DEFECT` |
| `merge_conflict` | `IMPLEMENTATION_DEFECT` |
| `acceptance_integrity_violation` | `VERIFICATION_DEFECT` |
| `close_failure` | `AUTO_TECHNICAL_FAILED` |
| `unknown_runtime_state` | `AUTO_TECHNICAL_FAILED` |

## Acceptance-unfulfillable handler

Only two validated producers enter this handler. A planner blocker `ACCEPTANCE_UNFULFILLABLE: AC-<k> - <reason> …` uses `workflow-summary.sh unfulfillable <n> AC-<k> reason=<reason> evidence=plan.md detectedBy=issue-planner attempts=<attempts>`. A verifier blocker with `BLOCKER_TYPE: ACCEPTANCE_UNFULFILLABLE` and `BLOCKER: ACCEPTANCE_UNFULFILLABLE: AC-<k> - <reason> …` enters only after `verify-recovery.sh` returned `escalate`; record it with `workflow-summary.sh unfulfillable <n> AC-<k> reason=<reason> evidence=verification-<attempt>.md detectedBy=acceptance-verifier attempts=<attempt>`. In both cases `AC-<k>` names a real checkbox in the issue's acceptance criteria and the reason is a code from `unfulfillableReasons` followed by the producer's explanation. Exit 3 `unknown_criterion` or `invalid_value` never establishes acceptance failure: stop as `plan_blocked` for a planner or `verification_blocked` for a verifier. Exit 0 sets the summary to stopped with `failureClass=ACCEPTANCE_UNFULFILLABLE` and `finalOutcome=acceptance-unfulfillable`.

<!-- ask-scope: acceptance-unfulfillable -->
Only after that successful record may the orchestrator use `AskUserQuestion`. Show the criterion, reason, and evidence path. Offer exactly `stop` and `inspect`. Both end the run; `inspect` lets the user review the evidence and never resumes AUTO.
<!-- /ask-scope -->

The workflow summary records `failureClass`, `recoveryCount`, and `finalOutcome`. Each `recover` increments `recoveryCount` while the run remains active; `stop`, `unfulfillable`, and `complete` set the terminal outcome through the taxonomy. APPROVE is unchanged.
