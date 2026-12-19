# Remote issue workflow

The [remote workflow contract](remote-workflow-contract.json) exposes the existing `/issue-workflow:develop-issue [next|issue-number] [mode=APPROVE|mode=AUTO]` command through [Herdr gateway v2](herdr-gateway.md#contract-v2). The gateway sends input to the orchestrator pane; the slash command remains the only workflow orchestrator. The host uses `CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO` to locate the repository and `CLAUDE_ISSUE_GH_BIN` for issue discovery. No listener or new agent scheduler is added.

Connect with `herdr-gateway.sh connect --target T --session S`, then use `herdr-gateway.sh request --contract-version 2 --op workflow.<name> --target T --session S --session-id SID` with the operation's options. Status, log, start, pause and resume require `--issue N`; issues does not. Actions also require a unique `--action-id A`; start supplies `--workflow-mode APPROVE|AUTO`, and log supplies `--ref REF` (optionally `--lines 1..2000`). Start, pause and resume address the orchestrator pane. On the host, `remote-workflow.sh issues|status|log|start|pause|resume` implements the workflow-specific operations. Gateway v1 rejects `workflow.*` with `unknown_operation` (exit 11).

## Roles, grants and actions

| Role | Workflow operations | Additional check |
|---|---|---|
| `observer` | `workflow.issues`, `workflow.status`, `workflow.log` | Read-only identity bound to one Herdr session |
| `operator` | Observer operations plus `workflow.pause`, `workflow.resume` | Exact action grant and action ID |
| `admin` | Operator operations plus `workflow.start` | Exact action grant and action ID |

Each action needs an exact `<operation> <session>` line in `CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS`. The forced-command host checks the SSH-key identity, session, role, grant, and replay binding before execution. `workflow.start` binds `session`, `issue`, `mode`, and `pane_id`; `workflow.pause` and `workflow.resume` bind `session`, `issue`, and `pane_id`. A repeated action ID with the same binding returns the recorded result; a changed binding fails with `action_binding_mismatch`. See [Herdr host access](herdr-access.md#action-binding-and-replay).

| Operation | Existing action and result |
|---|---|
| `workflow.issues` | `gh issue list --state open --json number,title --limit 100`; returns `{issues:[{number,title}]}`. |
| `workflow.status` | Reads the Execution Ledger, workflow summary, Herdr context records and agent list; returns the [status object](#status-and-427). |
| `workflow.log` | Returns a bounded, redacted tail as `{issue,ref,text,truncated}`. Allowed refs are `plan.md`, `plan/<name>.md`, `verification-<k>.md`, `workflow-summary.json`, and `logs/<safe path>.log`. |
| `workflow.start` | Sends `/issue-workflow:develop-issue <n> mode=<APPROVE|AUTO>` and Enter to the orchestrator pane; returns `{issue,mode,pane_id,accepted:true,status:"queued"}`. |
| `workflow.pause` | AUTO only: sends `esc` to the orchestrator pane and leaves the ledger resumable; returns `{issue,runId,paused:true}`. |
| `workflow.resume` | AUTO only: sends `/issue-workflow:develop-issue <n> mode=AUTO` and Enter to the orchestrator pane; returns `{issue,runId,resumed:true}`. The ledger's `begin` reuses the runId. |

Start is accepted once for an active issue. A second start while the ledger or summary is active, or while the recorded start has not finished, fails with `workflow_active`; it does not open another workflow. Pause requires a running or recovering AUTO ledger. Resume uses the same slash command and existing ledger recovery path. APPROVE workflows cannot be paused or resumed through these operations (`unsupported_in_mode`).

In APPROVE mode, the remote user answers the orchestrator's questions in its pane through the [stream controller](herdr-stream.md); there is no `workflow.approve` operation, and requesting one returns `unknown_operation`. The host-access approvals for `pane.run` and `workspace.close` remain local-only. Remote control does not bypass the skill's configuration, plan, test, verification, branch, or permission gates. AUTO keeps its existing `ACCEPTANCE_UNFULFILLABLE` question and safety stops.

## Status and #427

`workflow.status` returns `issue-workflow-status` version 1 with `issue`, `runId`, `mode`, `status`, `phase`, `role`, `ctx`, `ledgerSeq`, `pr`, `verification`, `verifyFix`, `failureClass`, `stopReason`, `finalOutcome`, `orchestrator`, `packages`, `agents`, `evidence`, and `logs`. `runId` is the remote job ID for #427. The shared lifecycle values include `queued`, `running`, `failed`, `passed`, and `cancelled`; the contract also reports `none`, `awaiting_input`, and `paused`. `logs` and `evidence` are artifact references, read through `workflow.log` where allowed. This maps workflow progress to #427 without Apple-specific fields. #419 is not a prerequisite.

Status is derived from existing records: a start record before workflow data is `queued`; a working orchestrator and running summary are `running`; a blocked orchestrator is `awaiting_input`; an idle orchestrator with a resumable AUTO ledger is `paused`; a completed summary is `passed`; a user-decision stop is `cancelled`; other stops are `failed`. Consumers should use `ledgerSeq` and the run ID to track changes rather than infer state from pane text.

## Errors and exits

The gateway keeps its v2 response envelope `{contract,version,request_id,op,ok,result|error}`. In addition to the [base gateway errors](herdr-gateway.md#errors-and-exit-codes), workflow errors are:

| Exit | Code | Meaning |
|---:|---|---|
| 25 | `workflow_active` | A workflow for the issue is already active. |
| 26 | `workflow_not_active` | Pause or resume has no applicable active workflow. |
| 27 | `unsupported_in_mode` | Pause or resume was requested for APPROVE. |
| 28 | `orchestrator_busy` | The orchestrator pane is working or blocked and cannot accept this action. |
| 29 | `workflow_unconfigured` | The host has no usable workflow repository configuration. |

All six `workflow.*` operations require gateway v2. Identity, grant, session, and action-replay errors still apply. Unknown operations, including `workflow.approve`, exit 11. The CLI's `workflow.log` rejects paths outside its allowlist and caps reads at 2000 lines.

## Remote queue

Jobs that wait in the issue queue are managed separately through the gateway v2 `queue.*` operations and the host adapter `scripts/remote-queue.sh`; see [remote queue](remote-queue.md) and [Herdr gateway v2](herdr-gateway.md#contract-v2). The adapter changes only `queued` jobs and never starts a run: the factory scheduler stays the only dispatch authority. Running runs are controlled only through `workflow.*` here; a queue action on a claimed (running) job fails with `job_started` (exit 32).

## Tests

The offline contract and behavior tests are `tests/test-remote-workflow.sh`, `tests/test-herdr-workflow.sh`, and `tests/test-remote-workflow-e2e.sh`; access behavior is covered by `tests/test-herdr-access.sh`. `tests/test-remote-workflow-live.sh` is opt-in with `CLAUDE_ISSUE_REMOTE_WORKFLOW_LIVE_TARGET`, `CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION`, `CLAUDE_ISSUE_REMOTE_WORKFLOW_LIVE_ISSUE`, and `CLAUDE_ISSUE_REMOTE_WORKFLOW_LIVE_START_PANE`.

## Live evidence

Pending an opt-in live run against an installed remote identity and orchestrator pane. Record the target, issue, checks, and result here after the run; offline test results do not establish live transport behavior.
