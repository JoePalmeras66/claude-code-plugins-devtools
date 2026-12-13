# Herdr artifact spike (#469)

Question: can a Claude artifact act as a Herdr client, reaching Herdr only over
the private tailnet SSH transport (#465/#466) and the versioned gateway
(`herdr-gateway.md`), without keys in the artifact and without a listener?

Machine-readable result: `herdr-artifact-contract.json` (contract
`herdr-artifact`, version 1). Script: `scripts/herdr-artifact.sh`. This
document and the contract must agree; `tests/test-herdr-artifact.sh` compares
the matrix table and the decision line below with the contract.

Decision: `blocked`

## Target platforms

| Platform | Client | Reachable from the host |
|---|---|---|
| `claude_web` | claude.ai in a desktop browser (Chrome) | yes, but no connected browser session (probe BLOCKED) |
| `claude_desktop_windows` | Claude Desktop for Windows | installed (package 1.46388.2.0), never signed in (probe BLOCKED) |
| `claude_desktop_macos` | Claude Desktop for macOS | no macOS device |
| `claude_ios` | Claude for iOS | no iOS device |
| `claude_android` | Claude for Android | no Android device |

Platforms not reachable from the host are `blocked` with the missing
prerequisite in the contract; they are never `supported` from docs alone.

## Capability matrix

Status means "usable by an artifact as a Herdr client within the no-listener
rule". `unsupported` cells rest on an explicit statement in a current official
source; `blocked` cells need a run that was not possible (prerequisite in the
contract field `prerequisite`). No cell is `supported`, because no artifact
runtime could be probed.

| Platform | local_network | sandbox_csp_cors | auth | streaming | terminal | lifecycle | vpn_routes |
|---|---|---|---|---|---|---|---|
| `claude_web` | blocked | unsupported | unsupported | unsupported | unsupported | blocked | unsupported |
| `claude_desktop_windows` | blocked | unsupported | unsupported | unsupported | unsupported | blocked | unsupported |
| `claude_desktop_macos` | blocked | blocked | blocked | blocked | blocked | blocked | blocked |
| `claude_ios` | blocked | blocked | blocked | blocked | blocked | blocked | blocked |
| `claude_android` | blocked | blocked | blocked | blocked | blocked | blocked | blocked |

Key findings per capability (sources below):

- local_network: no source names loopback or private addresses; the general
  CSP rule blocks every non-allowlisted fetch, XHR or WebSocket [C][D]. Only a
  probe can settle it, hence `blocked`.
- sandbox_csp_cors: artifacts run on a sandboxed `*.claudeusercontent.com`
  origin under a strict CSP; scripts only from six public CDN hosts; calls to
  your own API fail [C][D].
- auth: the page never sees credentials and cannot authenticate viewers;
  Claude and connector calls run through claude.ai with the viewer account
  [A][C]; connectors must be publicly reachable [E].
- streaming: WebSocket calls fail; connector pages only refresh on an interval
  (polling) [C].
- terminal: an artifact is a static page [C]; only installed artifact apps have
  an admin-gated "run programs" tier [F][G].
- lifecycle: private by default, optional persistent storage, unpublishing
  deletes storage; mobile apps cannot change sharing [A][B][G].
- vpn_routes: connectors are called from Anthropic infrastructure and must be
  reachable over the public internet; a server behind a VPN fails; published
  pages cannot call local MCP servers [C][E]; MCP tunnels are Enterprise-only
  research preview [I].

## Sources

All retrieved 2026-12-11 (official Anthropic pages):

- [A] https://support.claude.com/en/articles/17153992-what-are-artifacts-and-how-do-i-use-them
- [B] https://support.claude.com/en/articles/9547008-share-artifacts
- [C] https://code.claude.com/docs/en/artifacts
- [D] https://code.claude.com/docs/en/network-config
- [E] https://support.claude.com/en/articles/11175166-get-started-with-custom-connectors-using-remote-mcp
- [F] https://support.claude.com/en/articles/18516354-install-an-artifact-as-an-app
- [G] https://support.claude.com/en/articles/16994751-artifacts-admin-guide-for-team-and-enterprise-plans
- [H] https://support.claude.com/en/articles/11725091-when-to-use-desktop-and-web-connectors
- [I] https://claude.com/docs/connectors/mcp-tunnels/overview
- [J] https://support.claude.com/en/articles/10949351-getting-started-with-local-mcp-servers-on-claude-desktop

Caveat: [C] is the Claude Code artifacts page; [D] states that claude.ai and
Claude Desktop serve artifacts from the same `*.claudeusercontent.com` origins.
No claude.ai Help Center page states the chat artifact CSP directly.

## Reproducible PoC

1. Preflight (read-only, fail closed):
   `bash scripts/herdr-artifact.sh preflight --target <user>@<host>.<tailnet>.ts.net`
   reads only `tailscale status --json` and `ssh -G`; `vpn_unavailable` when
   Tailscale is missing or not `Running`, `target_not_tailnet` unless the host
   is a `*.ts.net` name, a 100.64.0.0/10 or fd7a:115c:a1e0::/48 address or a
   MagicDNS short name from the status JSON.
2. Tailnet PoC: `bash scripts/herdr-artifact.sh poc --target <tailnet target> --session <name>`
   runs the preflight, then `herdr-remote.sh poc` (override
   `CLAUDE_ISSUE_ARTIFACT_REMOTE_SCRIPT`) and prints `{case, ok, detail}` lines
   plus `{result, code, [blocker,] head, blobs, versions}`. Exit 0 only on
   PASS; remote exit 3 (auth) and 4 (Herdr/session) are `BLOCKED`. A failed
   `negative_auth` step whose SSH error names a missing transport prerequisite
   is `BLOCKED` too: unknown or changed host key -> `host_key_unverified`
   (exit 18), unreachable host -> `ssh_unreachable` (19). Everything else,
   including an SSH session that opens without authentication, is `FAIL`.
   `head` is `git rev-parse HEAD` and `blobs` maps the repository paths of
   `herdr-artifact.sh` and `herdr-remote.sh` to their `git hash-object` ids, so
   a run stays bound to the exact script content even before it is committed.
   Optional `--bridge-url http://127.0.0.1:<port>` only checks a TCP connect.
3. Live test: `CLAUDE_ISSUE_ARTIFACT_LIVE_TARGET=<tailnet target> CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION=<session> bash tests/test-herdr-artifact-live.sh`.
4. Artifact probe: `bash scripts/herdr-artifact.sh probe-page --bridge-url http://127.0.0.1:9 --tailnet-host <tailnet ip>`
   prints a self-contained HTML page; render it as an artifact (claude.ai in
   Chrome, Claude Desktop). It reports `location.origin`, CSP violations and
   the real outcome of `fetch` and `WebSocket` to the given URLs only.

On this host the target's host key was pinned from the local sshd public key
into a temporary known-hosts file through a `CLAUDE_ISSUE_SSH_BIN` wrapper;
`~/.ssh` and sshd were not changed.

## Negative tests

Offline in `tests/test-herdr-artifact.sh`, all with fakes:

- foreign Origin, suffix-extended Origin and the shipped empty `origins` list -> `origin_forbidden` (exit 10);
- missing or short nonce -> `auth_missing` (11);
- `pane.run`, `shell`, `exec`, `port_forward`, `public_bind`, unknown ops -> `unknown_operation` (12);
- closed loopback bridge port -> `bridge_unreachable` (13); non-loopback bridge URL -> `bridge_not_loopback` (17);
- Tailscale stopped or missing -> `vpn_unavailable` (14), and the remote PoC is never called;
- LAN, loopback and out-of-range 100.x targets -> `target_not_tailnet` (15);
- remote `negative_auth` failing on an unknown host key -> `BLOCKED` `host_key_unverified` (18), on an unreachable host -> `ssh_unreachable` (19); an SSH session without authentication stays `FAIL` 6;
- mutated contracts, including evidence rows without `blobs` -> `contract_invalid` (16).

## Decision matrix

| Condition | Result |
|---|---|
| A platform has `local_network` and `vpn_routes` supported with evidence | `native` |
| Native path missing, but the artifact runtime is proven to reach 127.0.0.1 | `bridge` (evaluated, loopback-only, nonce, Origin check) |
| Neither proven | `blocked` |

Observed: no platform proves `local_network`; the docs state CSP blocks and
public-only connectors. Result: `blocked`.

## Bridge evaluation

Not built. The contract `bridge` block is policy only (`evaluated: false`):
`bind` 127.0.0.1, `origins` empty (deny all), per-launch short-lived nonce
never embedded in the artifact, `allowed_ops` = gateway v2 observer operations
plus `pane.send-text`, and `forbidden` = shell, exec, `pane.run`, port forward,
public bind. `bridge-policy` evaluates a request against it without starting a
listener. A bridge only makes sense once a probe shows an artifact runtime can
reach loopback; the docs indicate it cannot.

## Evidence

All runs on 2026-12-12 at HEAD `17c097360ada6284d4b2002112f1b92779341305`
(an ancestor of the issue branch) with the spike files not yet committed; each
contract row binds the exact content it ran through `blobs`
(`git hash-object` ids per repository path):
`scripts/herdr-artifact.sh` `34815bf1755ba2dc2188f905747de76e57318ae4`,
`scripts/herdr-remote.sh` `5bc9da645d53b3553f3dcc286a4201e4057cf36e`,
`tests/test-herdr-artifact-live.sh` `3ca311ecbc40d8510f25388a7ddefcbf5a0c630e`
(live test only). Check a row with
`git hash-object plugins/issue-workflow/scripts/herdr-artifact.sh` or, once
committed, `git rev-parse <commit>:plugins/issue-workflow/scripts/herdr-artifact.sh`.

| Case | Platform | Client | Host | Result |
|---|---|---|---|---|
| `tailnet_poc` | host | herdr-artifact.sh, OpenSSH_10.3p1 | Tailscale 1.104.5, Windows Server 2022 | BLOCKED 18 `host_key_unverified` (tailnet host key not known) |
| `tailnet_poc_pinned_host_key` | host | herdr-artifact.sh, OpenSSH_10.3p1, temporary known-hosts | Tailscale 1.104.5, Windows Server 2022 | BLOCKED 3 (key refused for the tailnet source address) |
| `live_test` | host | test-herdr-artifact-live.sh | Tailscale 1.104.5 | BLOCKED `host_key_unverified` |
| `loopback_poc` | host | herdr-remote.sh poc, temporary known-hosts | Herdr 0.9.1 | PASS (session list, pane list, input, output, cleanup over loopback SSH; not a tailnet result) |
| `browser_probe_claude_web` | claude_web | Chrome, Claude in Chrome | Windows Server 2022 | BLOCKED (no browser automation in the recording run, no signed-in claude.ai) |
| `desktop_probe_windows` | claude_desktop_windows | Claude Desktop 1.46388.2.0 | Windows Server 2022 | BLOCKED (installed, never signed in) |

Logs hold no keys or pane content; `poc` keeps only request descriptions and
replaces any text matching `redaction_patterns` of
`herdr-access-contract.json` with `[redacted]`.

## BLOCKED status and alternative clients

The spike outcome is BLOCKED (valid per AC-4). Reproduce with the commands
under Reproducible PoC. Prerequisites to lift it: a known host key for the tailnet
name and an authorized SSH key for the tailnet path (user decision; this spike changes no sshd or key), a connected
Claude in Chrome extension with a signed-in claude.ai session, a signed-in
Claude Desktop, and macOS, iOS and Android devices on the tailnet.

Alternative clients, all `needs_approval` and none implemented:

- `desktop_local_mcp`: Claude Desktop extension (local MCP) calling `herdr-gateway.sh` over tailnet SSH; Desktop only.
- `mcp_tunnel`: Enterprise MCP tunnel (outbound-only) to a gateway-backed MCP server.
- `installed_artifact_app`: artifact installed as a desktop app with the admin-gated full-access tier; reach undocumented.
- `native_ssh_client`: a terminal SSH client per device over the tailnet running the Herdr CLI.

## Interface notes for #465/#466/#431

- #465 (Tailscale): `preflight` is the read-only check to reuse; it needs
  `tailscale status --json` only and never enrolls devices or edits ACLs.
- #466 (connection manager): `poc` expects an SSH target that authenticates
  over the tailnet path; today only the loopback key is authorized.
- #431 (gateway): any artifact or alternative client must use the gateway v2
  operations listed in `bridge.allowed_ops`, never `pane.run` or a shell.
- #431 decision record (BLOCKED, alternatives await a user decision): [herdr-client.md](herdr-client.md).
- Env: `CLAUDE_ISSUE_TAILSCALE_BIN`, `CLAUDE_ISSUE_ARTIFACT_REMOTE_SCRIPT`,
  `CLAUDE_ISSUE_SSH_BIN`, `CLAUDE_ISSUE_ARTIFACT_CONTRACT`.

## Tests

- `bash tests/test-herdr-artifact.sh` (offline): contract check and mutations,
  bridge policy, preflight, `poc` status mapping and redaction, probe page,
  and this document's matrix and decision against the contract.
- `bash tests/test-herdr-artifact-live.sh` (opt-in live, see Reproducible PoC).
