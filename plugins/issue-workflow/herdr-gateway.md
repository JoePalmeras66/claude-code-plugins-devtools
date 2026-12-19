# Herdr remote gateway

The gateway is a versioned JSON-line boundary around the existing Herdr CLI over private SSH. It lets callers discover sessions, workspaces, panes, and agents, read pane output and layout, and perform explicitly granted actions. The [contract file](herdr-gateway-contract.json) defines the machine-readable operations and fields; [herdr-gateway.sh](scripts/herdr-gateway.sh) implements them through [herdr-remote.sh](scripts/herdr-remote.sh).

## Gaps and gateway mapping

| Finding from [remote access inventory](herdr-remote-access.md) | Gateway response |
| --- | --- |
| No HTTP API; socket API is host-local; remote attach is interactive | `ssh <target> herdr ...` through the existing remote script; no new adapter or listener |
| `session list` prints text instead of JSON | `sessions.list` parses named session objects with status |
| `machine list` prints text and requires saved machine configuration | Reused unchanged: the gateway addresses an explicit SSH target and does not use saved machines |
| `pane wait-output` needs `--match` and `--timeout` | `pane.read` returns recent text; callers poll with their own deadline |
| The remote shell is Windows `cmd.exe` | Validated target, identifiers, labels, and restricted text grammar for `pane.run` and `pane.send-text` |
| No event stream; notifications only expose `show` | [herdr-stream.md](herdr-stream.md) describes the client-side stream; `agents.list` and `pane.read` remain available for polling |
| `workspace`, `pane`, and `agent` commands already return JSON | `workspaces.list`, `panes.list`, `agents.list`, `pane.layout`, `workspace.create`, `pane.run`, and `workspace.close` reuse their CLI results, wrapping or selecting contract fields |

## Contract v1

Run `bash plugins/issue-workflow/scripts/herdr-gateway.sh capabilities [--target <private-ssh-target>]` or `request --contract-version 1 --op <operation> --target <private-ssh-target> [--session <name>] [--workspace <id>] [--pane <id>] [--label <label>] [--text <text>] [--format text|ansi] [--lines <1..2000>] [--keys <comma-list>] [--direction left|right|up|down] [--amount <0.01..0.9>] [--request-id <id>]`. Each call emits exactly one JSON object. The request ID is echoed in the response. `--workspace` and `--pane` carry workspace and pane IDs respectively; `--text` carries the command for `pane.run` or text for `pane.send-text`.

| Object | Fields |
| --- | --- |
| session | `id`, `name`, `status` |
| workspace | `id`, `label` (Herdr may include more fields) |
| pane | `id`, `workspace_id` (Herdr may include more fields) |
| agent | `pane_id`, `workspace_id`, `agent_status` (Herdr may include more fields) |
| action | `op`, `request_id`; action responses identify the affected workspace or pane |

| Operation | Required arguments | `result` fields |
| --- | --- | --- |
| `capabilities` | target optional in capabilities mode; target in request mode | `version`, `supported_versions`, `operations`, `transport` |
| `sessions.list` | target | `sessions` array |
| `workspaces.list` | target, session | `workspaces` array |
| `panes.list` | target, session | `panes` array |
| `agents.list` | target, session | `agents` array |
| `pane.read` | target, session, pane; optional format (`text` default or `ansi`) and lines (1..2000) | `pane_id`, `text`, `format` |
| `pane.layout` | target, session, pane | `pane_id`, `layout` (Herdr JSON with pane size) |
| `workspace.create` | target, session, label | `workspace`, `root_pane` |
| `pane.run` | target, session, pane, text | `pane_id`, `accepted` |
| `pane.send-text` | target, session, pane, text | `pane_id`, `accepted` |
| `pane.send-keys` | target, session, pane, keys | `pane_id`, `accepted` |
| `pane.resize` | target, session, pane, direction, amount | `pane_id`, `accepted` |
| `workspace.close` | target, session, workspace | `workspace_id`, `closed` |

Example read request and response (illustrative IDs):

```bash
bash plugins/issue-workflow/scripts/herdr-gateway.sh request --contract-version 1 --op panes.list --target Administrator@localhost --session SOFTWARE_FACTORY --request-id example-1
```

```json
{"contract":"herdr-remote-gateway","version":1,"request_id":"example-1","op":"panes.list","ok":true,"result":{"panes":[{"id":"w1:p1","workspace_id":"w1"}]}}
```

Example action request and response (requires a `workspace.create SOFTWARE_FACTORY` grant):

```bash
bash plugins/issue-workflow/scripts/herdr-gateway.sh request --contract-version 1 --op workspace.create --target Administrator@localhost --session SOFTWARE_FACTORY --label iw-gw-test-example --request-id example-2
```

```json
{"contract":"herdr-remote-gateway","version":1,"request_id":"example-2","op":"workspace.create","ok":true,"result":{"workspace":{"id":"w2","label":"iw-gw-test-example"},"root_pane":{"id":"w2:p1","workspace_id":"w2"}}}
```

These examples show the shape of the contract, not live evidence. The gateway preserves additional Herdr fields in returned workspace and pane objects.

## Contract v2

The contract file lists `supported_versions:[1,2]`. Version 2 adds per-identity access through the host's forced command [`herdr-host.sh`](herdr-access.md). The SSH key selects the identity; the request cannot.

- `connect --target T --session S [--resume SID]` sends `session.connect` and returns `{session_id, identity, role, resumed}`.
- `request --contract-version 2 --op OP --target T --session S --session-id SID [--action-id A] [operation options]` sends one operation. Every action operation needs `--action-id`. `--resume` is valid only with `connect`, and `--session-id` and `--action-id` only with `request`. `session.connect` is unknown in version 1.
- The client encodes the envelope `{version:2, op, session, session_id, action_id, request_id, args}` as one base64url word. It runs `herdr-remote.sh exec --target T -- v2 <word>`, so the host's forced command receives `<bin> v2 <word>`. The host checks identity, session, role, grant, approval and replay, then dispatches validated Herdr operations through `herdr-gateway.sh request --contract-version 1 --target local` and workflow operations through `remote-workflow.sh`.
- Responses carry `version:2`. A replayed action returns the recorded result with `duplicate:true`. When the SSH transport fails without a JSON reply, the client returns `herdr_unavailable` with `retryable:true` and the `action_id`.

Contract v2 also exposes `workflow.issues`, `workflow.status`, `workflow.log`, `workflow.start`, `workflow.pause`, and `workflow.resume` through the existing [remote issue workflow](remote-workflow.md). Status, log, start, pause and resume use `--issue N`; issues omits it. Start adds `--workflow-mode APPROVE|AUTO`, log adds `--ref REF` and optional `--lines N`, and actions address the orchestrator pane and require `--action-id`. Version 1 rejects `workflow.*` as `unknown_operation` (exit 11). The gateway uses the host's configured workflow repository and delegates workflow control to `/issue-workflow:develop-issue`.

Contract v2 also exposes the issue queue through `queue.list`, `queue.events`, `queue.enqueue`, `queue.prioritize`, `queue.pause`, `queue.resume`, and `queue.cancel`, each marked `versions:[2]`; version 1 rejects `queue.*` as `unknown_operation` (exit 11). The host dispatches them to the stateless adapter `scripts/remote-queue.sh` (see [remote queue](remote-queue.md)), which changes the queue only through `issue-queue.sh` events and never starts a run. The client accepts these queue options, each at most once, with `request --contract-version 2` only, and validates them before transport:

| Option | Envelope arg | Format | Used by |
| --- | --- | --- | --- |
| `--repo R` | `repo` | `owner/repo` | all `queue.*`; optional for `queue.list` and `queue.events`, required otherwise |
| `--issue N` | `issue` | decimal issue number | `queue.enqueue` |
| `--workflow-mode APPROVE\|AUTO` | `mode` | `APPROVE` or `AUTO` | `queue.enqueue` |
| `--priority P` | `priority` | `P0`..`P3` | `queue.enqueue` (optional, default `P2`), `queue.prioritize` (required) |
| `--job-id J` | `job` | `q-` plus 16 hex digits | `queue.prioritize`, `queue.pause`, `queue.resume`, `queue.cancel` |
| `--revision r` | `revision` | positive decimal | `queue.prioritize`, `queue.pause`, `queue.resume`, `queue.cancel` (compare-and-swap on the job revision) |
| `--after-seq n` | `after_seq` | non-negative decimal | `queue.events` |

Queue actions require `--action-id`; the host derives the queue event ID from the SSH identity and the action ID, so a replayed action is idempotent. `queue.pause`, `queue.resume`, `queue.cancel` and `queue.prioritize` change only jobs in status `queued`; a running job fails with `job_started` and stays controllable only through `workflow.pause` and `workflow.resume`. Remote enqueue never authorizes a job. Only repositories on the host's allowlist (`CLAUDE_ISSUE_REMOTE_QUEUE_REPOS`, else `queue-repos` in the access directory) are visible or changeable; an empty allowlist fails closed with `repo_not_allowed`.

Roles, approvals, revocation, the action binding, reconnect and the audit chain are described in [Herdr host access](herdr-access.md).

## Errors and exit codes

Errors use `{"contract":"herdr-remote-gateway","version":1,"request_id":"...","op":"...","ok":false,"error":{"code":"...","message":"..."}}`. A successful call exits 0. The stable error codes and exits are:

| Exit | Error code | Meaning |
| ---: | --- | --- |
| 10 | `unsupported_version` | Requested contract version is unknown |
| 11 | `unknown_operation` | Operation is absent from the contract |
| 12 | `invalid_argument` | Missing, unexpected, or unsafe argument |
| 13 | `unauthenticated` | SSH authentication failed |
| 14 | `unauthorized` | Action lacks an explicit grant |
| 15 | `private_transport_required` | Target is not private or explicitly granted |
| 16 | `herdr_unavailable` | SSH or Herdr could not service the request |
| 17 | `not_found` | Herdr reports a missing resource |
| 18 | `herdr_error` | Other Herdr error or malformed response |
| 19 | `access_revoked` | v2: the identity was revoked |
| 20 | `access_expired` | v2: the identity's expiry has passed |
| 21 | `action_binding_mismatch` | v2: a known action ID arrived with different content |
| 22 | `approval_required` | v2: the action needs a local one-time approval |
| 23 | `session_mismatch` | v2: the gateway session ID belongs to another identity or Herdr session |
| 24 | `action_uncertain` | v2: the action ID is still reserved; its outcome is unknown |
| 25 | `workflow_active` | v2: another workflow for this issue is active |
| 26 | `workflow_not_active` | v2: no applicable workflow is active |
| 27 | `unsupported_in_mode` | v2: pause or resume requires AUTO mode |
| 28 | `orchestrator_busy` | v2: the orchestrator pane cannot accept the action |
| 29 | `workflow_unconfigured` | v2: the workflow repository is unavailable |
| 30 | `repo_not_allowed` | v2: the repository is not on the host's queue allowlist, or the allowlist is empty |
| 31 | `stale_revision` | v2: the job revision (or `after_seq`) does not match the current queue state |
| 32 | `job_started` | v2: the job is already claimed (running); use `workflow.*` |
| 33 | `job_terminal` | v2: the job is done or cancelled |
| 34 | `queue_unavailable` | v2: the queue log could not be read or verified |
| 35 | `queue_refused` | v2: the queue refused the change |

The gateway checks the contract version and operation before transport or action. Unknown versions therefore cannot open SSH or create a workspace.

## Capabilities

`capabilities` returns the supported contract versions, all operation names, and `transport:"ssh-key-private"`. With `--target`, it also probes `herdr --version` through the private transport; the Herdr version is checked for availability but is not a response field. Without a target, capability discovery stays local and does not open SSH. The contract supports versions `1` and `2`; callers must discover versions and send `--contract-version 1` or `2` for requests.

## Security

Transport is SSH with a key-only, batch-mode login to a private target. The gateway and remote script open no listening socket, HTTP endpoint, or SSH port forward. Loopback and private addresses are accepted; a named host requires an exact `host <name>` line in the grants file. Arguments are validated before they reach the Windows remote shell.

Actions are deny by default. Set `CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS` to a readable file containing exact `<operation> <session>` lines, such as `workspace.create SOFTWARE_FACTORY`, `pane.run SOFTWARE_FACTORY`, `workspace.close SOFTWARE_FACTORY`, `pane.send-text SOFTWARE_FACTORY`, `pane.send-keys SOFTWARE_FACTORY`, and `pane.resize SOFTWARE_FACTORY`. Read operations do not require action grants. The gateway authenticates before sending a mutating Herdr command. Text uses the same restricted grammar as `pane.run` and cannot contain a newline. Keys are a comma list from `enter,esc,tab,backspace,up,down,left,right,ctrl-c`; resize amount is decimal from 0.01 through 0.9. Contract v2 adds per-identity roles, revocation and expiry, local approvals for `pane.run` and `workspace.close`, replay protection through action IDs bound to the request content, and a hash-chained, redacted audit log; see [Herdr host access](herdr-access.md).

## Workflow control

The [remote workflow interface](remote-workflow.md) delegates issue workflow control to the existing `/issue-workflow:develop-issue` slash command in the orchestrator pane. That command retains its role, context, work-package, approval, and verification rules. Queued jobs are managed through the `queue.*` operations and the [remote queue](remote-queue.md) adapter `scripts/remote-queue.sh`; the factory scheduler stays the only dispatch authority, and running runs are controlled only through `workflow.*`.

## Tests

From the repository root, run the fake SSH contract test with `bash plugins/issue-workflow/tests/test-herdr-gateway.sh`. Run the live contract test with `bash plugins/issue-workflow/tests/test-herdr-gateway-live.sh`; without `CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_TARGET` it exits 0 after exactly one `SKIP` line. To exercise a running session and loopback SSH key:

```bash
CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_TARGET=Administrator@localhost CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION=SOFTWARE_FACTORY bash plugins/issue-workflow/tests/test-herdr-gateway-live.sh
```

The live test uses only the gateway, creates a unique `iw-gw-test-<nonce>` workspace, runs an echo in its root pane, verifies a standalone marker line, and closes the workspace through an exit cleanup trap. Its negative cases compare workspace lists before and after each rejected request.

## Live evidence

Pending the live run against `SOFTWARE_FACTORY` and the loopback SSH key. For the host-access transport evidence of contract v2, see [Herdr host access](herdr-access.md#live-evidence).
