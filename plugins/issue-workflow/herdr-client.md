# Herdr remote client decision record (#431)

Decision: `blocked`

The Claude Artifact App client for Herdr is not built. The feasibility spike
#469 ([herdr-artifact.md](herdr-artifact.md),
`herdr-artifact-contract.json`, `decision.path` = `blocked`) proved no artifact
runtime that reaches the tailnet or loopback. The live tailnet re-check is
tracked in #481. This record documents the negative path: every client
criterion is recorded as BLOCKED behind the feasibility gate (#469/#481) plus
its own dependency issues, and no alternative client is built before an
explicit user decision. The machine-readable form is
`herdr-client-contract.json`; `herdr-client.sh design-check` checks it against
this record.

## Platform matrix

Per-platform yes/no for network, authentication and interactive terminal,
taken from the `matrix` of `herdr-artifact-contract.json` (`yes` only for
`supported`; the spike status in parentheses).

| Platform | Network (tailnet/loopback) | Auth | Interactive terminal |
|---|---|---|---|
| `claude_web` | no (`blocked`) | no (`unsupported`) | no (`unsupported`) |
| `claude_desktop_windows` | no (`blocked`) | no (`unsupported`) | no (`unsupported`) |
| `claude_desktop_macos` | no (`blocked`) | no (`blocked`) | no (`blocked`) |
| `claude_ios` | no (`blocked`) | no (`blocked`) | no (`blocked`) |
| `claude_android` | no (`blocked`) | no (`blocked`) | no (`blocked`) |

## Limitations

- CSP: artifacts run on a sandboxed origin under a strict Content Security
  Policy; fetch, XHR and WebSocket calls to non-allowlisted hosts fail, so the
  page cannot reach the tailnet, loopback or the Herdr gateway.
- No listener: connectors must be publicly reachable, which the no-listener
  rule of the Herdr remote design forbids; no public endpoint is opened.
- Static pages: an artifact is a static page without terminal, shell or
  streaming; connector-backed pages can only poll.
- No signed-in runtime: the claude.ai probe and the Claude Desktop probe are
  BLOCKED on missing signed-in sessions; macOS, iOS and Android were not
  available on the tailnet.
- Tailnet PoC BLOCKED: `herdr-artifact.sh poc` stopped on an unknown tailnet
  host key and, with the host key pinned, on key authorization for the tailnet
  source address (#481).

## Criteria

Status `blocked` means the criterion waits for the gates listed (always the
feasibility gate 469, re-checked in 481, plus its dependency issues). `met`
means this record itself fulfils it; `not_triggered` means the criterion only
applies after a positive spike.

| ID | Summary | Status | Gates |
|---|---|---|---|
| AC-1 | Technical spike on availability, platforms, network/API access, auth and terminal (done in #469, result BLOCKED) | met | 469 |
| AC-2 | Graphical client for session/workspace/pane, agent status, terminal and approvals, only if the spike succeeds | not_triggered | 469, 481 |
| AC-3 | No secrets in client code; permissions enforced on the server side | met | 430, 433 |
| AC-4 | Limitations and an alternative client documented; user decision before any alternative | met | 469 |
| S-1 | Compact dashboard with independently determined VPN/SSH/gateway/Herdr status | blocked | 469, 481, 466, 468, 470 |
| S-2 | Secure connect (tailnet target, host key, auth refs, disconnect semantics) | blocked | 469, 481, 466, 468, 471 |
| S-3 | Sessions/workspaces/panes with agent status, attach/detach/create/terminate | blocked | 469, 467, 475 |
| S-4 | Interactive terminal, input block on connection loss, reconnect to the same session | blocked | 469, 468 |
| S-5 | Clear errors, redacted diagnostics, no public endpoints, unsafe fallback or secret | blocked | 469, 470, 471 |
| S-6 | Negative #469 proof leads to BLOCKED with a documented decision; no alternative without approval | met | 469 |
| D-1 | Five original views faithfully implemented | blocked | 469, 474 |
| D-2 | Dashboard four-layer path, profile, sessions, actions, log, reconnect | blocked | 469, 466, 468, 470 |
| D-3 | Session view: machine/repo/issue, agent cards, filters, tabs, target agent | blocked | 469, 475, 476, 477, 478 |
| D-4 | Real offline/connecting/reconnect/error/empty/stale states, no simulation | blocked | 469, 468, 470 |
| D-5 | Existing contracts, server ACK for decisions, no blind resend, no secrets | blocked | 469, 477, 478 |
| N-1 | New-session form (name, agent, repo, issue, task) | blocked | 469, 474, 479 |
| N-2 | Agents and repo binding from authoritative server data | blocked | 469, 467, 479 |
| N-3 | Name suggestion, validation, clear errors | blocked | 469, 479 |
| N-4 | Execution preview from the real structured start request | blocked | 469, 479 |
| N-5 | Cancel/back without server side effects | blocked | 469, 479 |
| N-6 | Start progress, no double trigger | blocked | 469, 479 |
| N-7 | Keep inputs on error; reconcile on unknown outcome | blocked | 469, 467, 479 |
| N-8 | Open the new session view after a confirmed start | blocked | 469, 467 |
| N-9 | Disable start offline or without capability or permission | blocked | 469, 471, 479 |
| N-10 | All earlier design, security and feasibility criteria stay binding (kept by this record) | met | 469 |

## Security

- No client code is shipped: no HTML, JavaScript or CSS client and no
  artifact page belong to #431.
- No secrets: this record, `herdr-client-contract.json` and every log of the
  checks hold no private key material, tokens or passwords.
- Permissions stay on the server side: any future client may only call the
  gateway v2 operations of the `herdr-gateway.sh` allowlist
  (`herdr-gateway-contract.json`, #430, `bridge.allowed_ops` of the spike
  contract), never `pane.run` or a shell; binding approvals and access
  decisions are enforced by #433, never by the client.

## Design reference preflight

The original designs (PR #480) are reference input only, never runtime. Before
any client work resumes, `herdr-client.sh design-check` verifies that both
files exist with these SHA-256 values:

| Path | SHA-256 |
|---|---|
| `docs/designs/herdr-remote/Herdr Remote Control – Software Factory UI.html` | `9158ea332b234e3953a3058800808c34ce4d7334e70b46a684d3f88159e788f4` |
| `docs/designs/herdr-remote/6-Neue-Session.html` | `0cf847decbbe86bcf97652958ad84f33599b04aa8bbb373e4a7904c63c0effe0` |

The first file name contains an en dash (U+2013).

## Alternative clients

All alternatives come from the `alternatives` of `herdr-artifact-contract.json`;
each is `needs_approval` and none is implemented.

| ID | Summary | Status |
|---|---|---|
| `desktop_local_mcp` | Claude Desktop extension (local MCP) calling `herdr-gateway.sh` over tailnet SSH; Desktop only | needs_approval |
| `mcp_tunnel` | Enterprise MCP tunnel (outbound-only) to a gateway-backed MCP server; Enterprise plan and admin setup | needs_approval |
| `installed_artifact_app` | Artifact installed as a desktop app with the admin-gated full-access tier; reach undocumented, needs a probe | needs_approval |
| `native_ssh_client` | Native SSH client per device over the tailnet running the Herdr CLI or `herdr-gateway.sh`; outside Claude apps | needs_approval |

User decision requested: choose one alternative client above (or none), or
keep #431 BLOCKED until #481 re-runs the spike. No alternative is built, and
no follow-up issue for one is opened, before this decision is recorded.

## Re-entry conditions

#431 leaves BLOCKED only when one of these holds:

- #481 (or a re-run of #469) records a `decision.path` of `native` or
  `bridge` in `herdr-artifact-contract.json`, with probe evidence that an
  artifact runtime reaches the tailnet or loopback; then AC-2 is triggered
  and the `blocked` rows are planned against their gates.
- The user approves one alternative client; it is then planned as its own
  issue against the same criteria and gates.

Prerequisites named by the spike: a known tailnet host key and an authorized
SSH key for the tailnet path, a connected Claude in Chrome extension with a
signed-in claude.ai session, a signed-in Claude Desktop, and macOS, iOS and
Android devices on the tailnet.

## Reproduce and tests

- Spike result: `jq .decision herdr-artifact-contract.json` and the commands
  under "Reproducible PoC" of [herdr-artifact.md](herdr-artifact.md).
- Record and contract: `bash scripts/herdr-client.sh design-check` checks
  `herdr-client-contract.json` against this record and the design hashes.
- Offline tests: `bash tests/test-herdr-artifact.sh` (spike) and the client
  check test added with `herdr-client.sh`.
