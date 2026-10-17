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
| `STALLED` | yes | `technical-failed` | Fresh context under the restart budget, then stop |
| `USER_DECISION` | yes | `handed-off` | APPROVE only; these stop codes are refused in AUTO |

Every stop code has exactly one class. The producer column identifies the workflow text that emits or hands off the code.

| Stop reason | Class | Producer |
|---|---|---|
| `acceptance_unfulfillable` | `ACCEPTANCE_UNFULFILLABLE` | develop-issue step 2, via `unfulfillable` |
| `awaiting_manual_merge` | `USER_DECISION` | `atomic-commits-and-open-PR` |
| `awaiting_manual_pr` | `USER_DECISION` | develop-issue Completion |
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
| `replan_budget_exhausted` | `AUTO_TECHNICAL_FAILED` | develop-issue step 3 |
| `runtime_dialog` | `AUTO_TECHNICAL_FAILED` | develop-issue step 4c |
| `runtime_failure` | `RUNTIME_TRANSIENT` | develop-issue lifecycle or auto-completion step A4 |
| `stalled` | `STALLED` | develop-issue step 4e.3 |
| `user_cancelled` | `USER_DECISION` | develop-issue step 4c or 4e.3, APPROVE only |
| `verification_blocked` | `VERIFICATION_DEFECT` | develop-issue step 5 |
| `verifier_no_verdict` | `RUNTIME_TRANSIENT` | develop-issue step 5 |
| `work_packages_blocked` | `AUTO_TECHNICAL_FAILED` | develop-issue step 3 |

## Capability preflight

In AUTO, `auto-preflight.sh global` runs in develop-issue step 0 before selection. After the plan gate auto-approves the plan, `auto-preflight.sh issue <number>` runs in step 3 before `auto-worktree.sh ensure`, the first repository or worktree change. Each stage must return PASS (exit 0) before the workflow makes the repository or worktree change it guards. Exit 7 is `AUTO_PRECONDITION_FAILED`; its JSON `failed` field names the failure codes. Exit 64 is a usage error. The script is read-only and writes no file.

AUTO never runs a login or setup command and never asks a question to resolve a failed preflight. The user fixes prerequisites interactively outside AUTO and reruns. Neither stage bypasses rulesets, hooks or permissions. Browser verification is required only when the plan requires it. The merge strategy is fixed before work starts.

## Recovery and stalls

`AUTO_RECOVERABLE` is recorded only through `workflow-summary.sh recover <n> AUTO_RECOVERABLE`: planner and implementer continuations, manifest replans, and merge repairs each record one recovery. It is never a stop reason or final outcome.

Exceeding `max_wait_rounds` is `STALLED`: record `recover <n> STALLED`, close the context, and start a fresh agent for the same attempt. Planner and implementer continuations carry `CONTINUE: yes`; a stalled merger uses the AUTO rebuild repair path. `CLAUDE_ISSUE_MAX_STALL_RESTARTS` is a positive integer, default `1`, limiting fresh starts per context. After the budget is exhausted, clean up and record `stop <n> stalled`. A wait budget never becomes an acceptance blocker.

## Technical signals

Signals are diagnostic classifications, never `ACCEPTANCE_UNFULFILLABLE`. They cannot be used as an `unfulfillable` reason.

| Signal | Class |
|---|---|
| `runtime_missing` | `RUNTIME_TRANSIENT` |
| `provider_outage` | `RUNTIME_TRANSIENT` |
| `timeout` | `STALLED` |
| `wait_budget_exceeded` | `STALLED` |
| `stall_budget_exceeded` | `STALLED` |
| `ci_failure` | `CI_DEFECT` |
| `review_changes` | `CI_DEFECT` |
| `merge_conflict` | `IMPLEMENTATION_DEFECT` |
| `close_failure` | `AUTO_TECHNICAL_FAILED` |

## Acceptance-unfulfillable handler

Only a planner blocker `ACCEPTANCE_UNFULFILLABLE: AC-<k> - <reason> …` enters this handler. `AC-<k>` names a real checkbox in the issue's acceptance criteria. The reason must be a code from `unfulfillableReasons`, followed by the planner's explanation. Record criterion, reason code, evidence reference `plan.md`, `detectedBy=issue-planner`, and planner attempt count only with `workflow-summary.sh unfulfillable <n> AC-<k> reason=<reason> evidence=plan.md detectedBy=issue-planner attempts=<attempts>`. Exit 3 `unknown_criterion` or `invalid_value` does not establish acceptance failure; stop as `plan_blocked` instead. Exit 0 already sets the summary to stopped with `failureClass=ACCEPTANCE_UNFULFILLABLE` and `finalOutcome=acceptance-unfulfillable`.

<!-- ask-scope: acceptance-unfulfillable -->
Only after that successful record may the orchestrator use `AskUserQuestion`. Show the criterion, reason, and evidence path. Offer exactly `stop` and `inspect`. Both end the run; `inspect` lets the user review the evidence and never resumes AUTO.
<!-- /ask-scope -->

The workflow summary records `failureClass`, `recoveryCount`, and `finalOutcome`. Each `recover` increments `recoveryCount` while the run remains active; `stop`, `unfulfillable`, and `complete` set the terminal outcome through the taxonomy. APPROVE is unchanged.
