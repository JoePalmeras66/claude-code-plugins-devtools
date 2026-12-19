# Herdr host access

`herdr-access.sh` holds identity, role, session, action and audit state on the Herdr host. `herdr-host.sh` is the forced command that every remote gateway v2 request enters through. Together they serve [gateway contract v2](herdr-gateway.md#contract-v2) to several SSH identities. The [access contract](herdr-access-contract.json) lists the roles, the operations that need an approval, the action binding fields, the audit fields and the redaction patterns.

## No listener

Nothing in this layer opens a listening socket, HTTP endpoint, named pipe, port or SSH forward. The only way in is the host's existing sshd with key-only login. Every key that the access layer issues carries `restrict`, which disables port, agent and X11 forwarding and PTY allocation. Herdr's own socket and pipe stay host-local and are reached only by the `herdr` CLI that runs on the host.

## Threat model

- A client controls only data. It can choose the request envelope but cannot pick the command that runs. sshd starts `herdr-host.sh --identity <id>` from the `authorized_keys` line, and the `<id>` comes from the key itself, never from the request.
- The request travels as one base64url word in `SSH_ORIGINAL_COMMAND` (`<bin> v2 <base64url>`, at most 16 KiB). It is decoded and validated as JSON with a fixed key set, and every value is checked against the `safe_*` grammar. Text is never evaluated through a shell. The host passes values to `herdr-gateway.sh request --target local` as separate arguments, and the cmd.exe argument constraints of the [gateway](herdr-gateway.md#security) still apply.
- A stolen or leaked key is contained by its role, its single Herdr session, its expiry and revocation. Destructive actions additionally need a local approval.
- Replays and retries are bound to the action ID and the action content (see [Action binding and replay](#action-binding-and-replay)).
- Reports and audit records never contain tokens, gateway session IDs, Herdr session names, pipe or socket paths (see [Audit and redaction](#audit-and-redaction)).

## Identities and roles

An identity is a name (`[A-Za-z0-9._@-]`, at most 128 characters) with exactly one role, one Herdr session and an optional expiry. State lives in `CLAUDE_ISSUE_HERDR_ACCESS_DIR` (default `~/.claude/herdr-access`). All mutating calls serialize under a lock directory there (`CLAUDE_ISSUE_HERDR_ACCESS_LOCK_SECONDS`, default 30, is the age after which an ownerless lock may be broken).

| Role | Operations |
|---|---|
| `observer` | `capabilities`, `sessions.list`, `workspaces.list`, `panes.list`, `agents.list`, `pane.read`, `pane.layout`, `workflow.issues`, `workflow.status`, `workflow.log`, `queue.list`, `queue.events` |
| `operator` | observer operations plus `pane.send-text`, `pane.send-keys`, `pane.resize`, `workflow.pause`, `workflow.resume`, `queue.pause`, `queue.resume`, `queue.prioritize` |
| `admin` | operator operations plus `workspace.create`, `pane.run`, `workspace.close`, `workflow.start`, `queue.enqueue`, `queue.cancel` |

A request also needs the gateway's action grant (`CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS`, exact `<operation> <session>` lines on the host). Its Herdr session must match the identity's session. Role, grant and session are all checked before anything reaches Herdr.

For [remote workflow actions](remote-workflow.md), `workflow.start` binds `session`, `issue`, `mode`, and `pane_id` to its action ID; `workflow.pause` and `workflow.resume` bind `session`, `issue`, and `pane_id`. Each needs its own exact action grant. The `approval_required` list stays `pane.run` and `workspace.close`: those approvals are issued locally on the host, while APPROVE workflow questions are answered by the user in the orchestrator pane through the stream controller. There is no `workflow.approve` operation.

For [remote queue actions](remote-queue.md), `queue.enqueue` binds `session`, `repo`, `issue`, `mode`, and `priority`; `queue.prioritize` binds `session`, `repo`, `job_id`, `revision`, and `priority`; `queue.pause`, `queue.resume`, and `queue.cancel` bind `session`, `repo`, `job_id`, and `revision`. Each needs its own exact action grant. The host derives the queue event ID (`rq-` plus 40 hex digits) from the identity and the action ID, so a replayed action cannot append a second queue event. No `queue.*` operation is on the `approval_required` list: remote enqueue never authorizes a job, so the local queue authorization stays the approval.

```bash
bash plugins/issue-workflow/scripts/herdr-access.sh identity add --id phone --role observer --session SOFTWARE_FACTORY [--expires 2026-12-31T00:00:00Z|EPOCH]
```

## Operator install of the forced-command key

The client creates its own key pair. The host operator prints the `authorized_keys` line for the public key:

```bash
bash plugins/issue-workflow/scripts/herdr-access.sh key-line --id phone --pubkey phone.pub
```

The output is `restrict,command="<bash> <plugin>/scripts/herdr-host.sh --identity phone" <key>`. Only `ssh-ed25519`, `ssh-rsa` and `ecdsa-sha2-nistp*` keys are accepted. The operator appends this line to the host's `authorized_keys`, or to `administrators_authorized_keys` for an administrator account on Windows OpenSSH. Neither the scripts nor the procedure change `sshd_config`, `authorized_keys` or the firewall: installing the line is a deliberate manual step. The client then calls the gateway with a target whose SSH configuration selects that key.

## Revocation and expiry

```bash
bash plugins/issue-workflow/scripts/herdr-access.sh revoke --id phone
```

Revocation and expiry take effect on the next request, including `session.connect` and resumes: a revoked identity fails with `access_revoked` (exit 19), an expired one with `access_expired` (exit 20). Neither needs an sshd restart. A revoked identity cannot be re-added under the same ID (`identity_exists`). Removing the `authorized_keys` line also ends SSH access.

## Approvals

`pane.run` and `workspace.close` (`approval_required` in the access contract) need a one-time approval for the exact action ID and binding hash. Without it they fail with `approval_required` (exit 22) before Herdr runs.

```bash
bash plugins/issue-workflow/scripts/herdr-access.sh approve --id phone --action-id run-1 --binding <sha256>
```

`approve` refuses to run inside an SSH session (`SSH_CONNECTION` or `SSH_ORIGINAL_COMMAND` set, error `local_approval_required`), so a remote identity cannot approve its own action. The approval is consumed by the first matching request.

## Action binding and replay

Every action carries an `action_id` (`[A-Za-z0-9._:-]`, at most 128 characters). The binding is the SHA-256 of the canonical (`jq -cS`) JSON of the fields listed under `binding_fields` for that operation, followed by a newline. Command and text values appear only in that hash input. The host records each action per identity as `reserved` before it calls Herdr and as `done` or `failed` afterwards:

- The same `action_id` with the same binding returns the recorded result with `duplicate:true` and does not run Herdr again (audit decision `duplicate`).
- The same `action_id` with a different binding fails with `action_binding_mismatch` (exit 21).
- An action still `reserved`, for example after a dropped connection mid-call, fails with `action_uncertain` (exit 24). The client must inspect the pane instead of retrying blindly.

## Connection loss and reconnect

A client first calls `herdr-gateway.sh connect --target T --session S`. The host returns `{session_id, identity, role, resumed:false}` with a fresh random gateway session ID. Every later v2 request sends that ID (`request --contract-version 2 --session-id SID ...`, `herdr-stream.sh open --session-id SID`). A request whose session ID belongs to another identity or another Herdr session fails with `session_mismatch` (exit 23). After a lost connection, `connect --resume SID` returns the same ID with `resumed:true`, and repeated action IDs are answered by the replay rules above. Another identity cannot resume a foreign session ID.

## Audit and redaction

Every decision of `herdr-host.sh` (`allow`, `deny`, `duplicate`) appends one line to `audit.jsonl` in the access directory. Each line has the fields `seq`, `ts`, `identity`, `session_id`, `herdr_session`, `op`, `action_id`, `binding`, `decision`, `code`, `prevHash`, `hash`. The lines form a hash chain: each `hash` is the SHA-256 of the canonical line without `hash`, and `prevHash` links to the previous line (`genesis` for the first). `audit-head.json` pins the last sequence and hash. `session_id` and `herdr_session` are always written as `[REDACTED]`.

```bash
bash plugins/issue-workflow/scripts/herdr-access.sh audit verify   # exit 0, or exit 7 {"error":"audit_tampered"}
bash plugins/issue-workflow/scripts/herdr-access.sh audit show     # verify, then print the lines
```

`access_redact` masks secret-looking text in audit lines and gateway replies: the contract's `redaction_patterns` (`cc-msg-`, `sk-`, `ghp_`, `gho_`, `github_pat_`, `AKIA`, PEM headers, `token=`, `password=`, `secret=`), gateway session IDs (`sess-<hex>`), Unix socket paths and Windows named-pipe paths.

## Tests

`bash plugins/issue-workflow/tests/test-herdr-access.sh` checks the access CLI, the forced command and the redaction offline, using fake sshd and Herdr fixtures. `test-herdr-access-live.sh` is opt-in and read-only. Without `CLAUDE_ISSUE_HERDR_ACCESS_LIVE_TARGET` it prints one `SKIP` line and exits 0. With a target it prints JSON evidence lines `{check, detail, ok}` for the host's transport: no Herdr TCP listener, an sshd listener on its configured port, and a refused key-less login. When `CLAUDE_ISSUE_HERDR_ACCESS_LIVE_IDENTITY_A`, `CLAUDE_ISSUE_HERDR_ACCESS_LIVE_IDENTITY_B` (SSH targets of two installed identities, B without admin actions) and `CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION` are set, it also checks the following through gateway v2: forwarding refusal, connect, reads, B's denied administrative action and its repeated action ID, reconnect, and cross-identity resume. The evidence carries fixed descriptions only, never SSH or gateway output.

## Live evidence

Run on 2026-12-04 against the Herdr host with the loopback key:

```bash
CLAUDE_ISSUE_HERDR_ACCESS_LIVE_TARGET=Administrator@localhost bash plugins/issue-workflow/tests/test-herdr-access-live.sh
```

```text
{"check":"herdr_tcp_listener","detail":"no Herdr process owns a TCP LISTENING endpoint","ok":true}
{"check":"sshd_listener","detail":"sshd owns a TCP listener on its configured port","ok":true}
{"check":"keyless_ssh","detail":"SSH refused a connection with all key and password authentication disabled","ok":true}
{"check":"identities","detail":"identity targets unset","skipped":true,"ok":true}
```

The run exited 0. The host runs Windows in a German locale; the probe recognizes listening TCP rows by their unspecified foreign address (`0.0.0.0:0`, `[::]:0`) rather than the localized state column, so it does not depend on the locale. The identity checks were not run because no identity targets were installed.
