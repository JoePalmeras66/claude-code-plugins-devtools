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
| `merge_failed` | `AUTO_TECHNICAL_FAILED` | auto-completion step A3 |
| `merge_repair_exhausted` | `IMPLEMENTATION_DEFECT` | develop-issue step 4b.6 |
| `merge_unconfirmed` | `AUTO_TECHNICAL_FAILED` | auto-completion step A3 |
| `merger_blocked` | `IMPLEMENTATION_DEFECT` | develop-issue step 4b.6 |
| `plan_blocked` | `AUTO_TECHNICAL_FAILED` | develop-issue step 2 |
| `plan_rejected` | `USER_DECISION` | develop-issue step 2 |
| `planner_budget_exhausted` | `AUTO_TECHNICAL_FAILED` | develop-issue step 2 |
| `preflight_failed` | `AUTO_PRECONDITION_FAILED` | develop-issue steps 0 and 3, via `auto-preflight.sh` |
| `prepare_failed` | `AUTO_TECHNICAL_FAILED` | auto-completion step A1 |
| `provider_exhausted` | `AUTO_TECHNICAL_FAILED` | develop-issue step 4e.5 via `role-recovery.sh` |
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

`max_wait_rounds` is the deterministic per-attempt wait limit. Visible progress never extends it, and reaching it never pauses for input. On a stall, record `recover <n> STALLED`, close the context, and call `role-recovery.sh next --event stalled` unconditionally; this transition takes no progress input. The chain first starts a fresh agent for the same role, then tries the fallback profile, then records `stop <n> stalled` when recovery is exhausted. Planner and implementer continuations carry `CONTINUE: yes`; a stalled merger uses the AUTO rebuild repair path. A wait budget never becomes an acceptance blocker.

In AUTO, provider exhaustion moves to the fallback profile, then records `stop <n> provider_exhausted` if no profile remains. APPROVE retains `stop <n> implementation_blocked`. A transient runtime failure gets a bounded fresh retry, then records `stop <n> runtime_failure` with signal `transient_retries_exhausted`. A runtime invariant violation or unknown runtime state records `stop <n> runtime_invariant`; the latter carries signal `unknown_runtime_state`.

When `herdr-agent.sh wait` returns a blocked outcome with `reasonCode: auto_deny_pending` and `autoDenySeconds`, run `role-recovery.sh next <n> <ctx> --event auto_deny --countdown <autoDenySeconds>`. Decision `wait` starts the next `herdr-agent.sh wait` round, never a key or `resume`; decision `fail` records `stop <n> runtime_dialog`. The auto-deny budget is the countdown plus `CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS`, bounded by `CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES`. A runtime dialog without a countdown can use `herdr-agent.sh resume` only when the active profile's dialog policy is `safe` and the safe-continue budget permits it. Permission and trust prompts are never safe. Otherwise record `stop <n> runtime_dialog`.

The recovery knobs are `CLAUDE_ISSUE_MAX_STALL_RESTARTS` (default `1`, fresh restarts before fallback), `CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES` (default `2`, fresh transient retries), `CLAUDE_ISSUE_MAX_SAFE_CONTINUES` (default `3`, safe dialog continuations), `CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS` (default `30`, seconds of grace after the auto-deny countdown), and `CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES` (default `180`, absolute deadline for the entire role recovery chain). Exceeding the deadline records `stop <n> stalled` with signal `recovery_deadline_exceeded`, regardless of remaining restart, retry, fallback, or continuation budget.

## Attempt fencing

Every `role-recovery.sh begin`, and every `next` that returns `restart` or `fallback`, mints a new generation of the execution context in `recovery/generations.json`. The generation counts per context `<ctx>`, never per role, and only ever rises, so parallel `wp-<id>` siblings do not fence each other. The token `<ctx>:<generation>:<attemptId>` identifies one attempt; `attempt-fence.sh current <issue> <ctx>` prints it without changing anything.

Staged writes keep a late attempt away from the canonical files. An attempt writes into `attempts/<ctx>/g<generation>/`, the path printed by `attempt-fence.sh stage`, which mirrors the workflow directory. `attempt-fence.sh publish <issue> <ctx> --token <token>` moves that staged tree to its canonical paths under the fence lock and records `publishedGeneration` last; publishing the same generation again is idempotent. `herdr-result.sh` publishes an accepted or `BLOCKED` report before it returns, so downstream steps read canonical paths only, never `attempts/`. Without a chain, `stage` and `publish` are pass-through.

A superseded token is refused with exit 5, the JSON error `stale_attempt` (the signal in `failure-taxonomy.json`, class `AUTO_RECOVERABLE`) and the JSON reason `STALE_ATTEMPT`, and every refusal adds one record to `recovery/fence-rejects.jsonl`. The guarded operations are `publish`, the role result of `herdr-result.sh`, every writing `workflow-summary.sh` command, `work-packages.sh` `merge` and `finalize`, and `close-issue.sh`. `workflow-summary.sh`, `work-packages.sh` and `close-issue.sh` run the guard `fence_guard`, which checks `CLAUDE_ISSUE_ATTEMPT_FENCE` and is a no-op when it is unset. `CLAUDE_ISSUE_FENCE_LOCK_SECONDS` (default `30`, positive) bounds the fence lock: a lock is broken only when it is at least that old and its owner process is gone, and a waiter that gives up gets exit 6 `lock_timeout` with nothing written.

In AUTO, call `role-recovery.sh fence <issue> <ctx> --attempt <n>` before accepting any role report or result. The attempt number belongs to the agent invocation that produced the output. Exit 0 confirms the current attempt. Exit 5 with `stale_attempt` means discard the output, including any verdict or proposed action, and continue from the current persisted chain. A stale attempt is handled without seeking input; AUTO continues from the persisted chain.

The fencing has two limits. Live worktree edits are not fenced: staging covers the workflow directory only, so a zombie that still runs can change files in its worktree until its context is closed. The token is carried, not enforced: a stale merger or close role that drops the token runs with `CLAUDE_ISSUE_ATTEMPT_FENCE` unset, so its `work-packages.sh` or `close-issue.sh` call passes the no-op guard; merge and close readback under `Execution ledger` remain the check for that case.

## Execution ledger

The authoritative persisted ledger consists of the workflow summary, `recovery/*.json` role and verification chains, `recovery/circuits.json`, `recovery/generations.json` (generation, attempt and `publishedGeneration` per context), `recovery/fence-rejects.jsonl` (append-only, one record per reject with time, ctx, role, operation, requested and current generation), the CI recovery state, and merge and close readback. On resume, read these records before deciding the next action. Re-check irreversible merge and close steps through readback of the external state instead of repeating them from an uncertain local state.

## Circuit breaker

`CLAUDE_ISSUE_CIRCUIT_OPEN_MINUTES` is a positive integer (default `30`). A provider exhaustion event opens the role's circuit in `recovery/circuits.json` until the recorded UTC epoch time. While that OPEN window remains, `role-recovery.sh begin` starts the chain at `stage:"fallback"` and returns `useFallback:true`; start the agent with `herdr-agent.sh start --fallback`. An expired window is CLOSED and starts at the primary profile. A second exhaustion on the fallback still fails with `provider_exhausted`.

## AUTO E2E matrix

The harness is `plugins/issue-workflow/tests/test-auto-e2e-roles.sh`. It covers 28 cases. For every case, assert `userQuestions == 0`, except case 23, which asserts `userQuestions == 1` and that the question type is `ACCEPTANCE_UNFULFILLABLE`.

| Cases | Coverage | `userQuestions` |
|---|---|---|
| 1-7 | Role start, success, stale result, restart, fallback, open circuit, expired circuit | 0 |
| 8-14 | Stall, deadline, transient, dialog, auto-deny, invariant, provider exhaustion | 0 |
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
| `circuit_open` | `AUTO_RECOVERABLE` |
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
