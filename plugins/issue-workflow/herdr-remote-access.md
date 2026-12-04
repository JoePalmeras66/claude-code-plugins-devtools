# Herdr remote access

## Inventory

Observed on 2026-12-02 at 14:08 UTC from Git Bash on the Windows host, using
`herdr-remote.sh inventory --target Administrator@localhost` (exit 0):

- Herdr **0.9.1**: client 0.9.1, server 0.9.1, protocol 22.
- Runtime: `MINGW64_NT-10.0-20348`, `runtime.windows: true`. WSL distros:
  `docker-desktop` and `Ubuntu`, both with Herdr `unavailable` (no `herdr` on
  the distro PATH).
- Interfaces:

| Interface | Status | Auth | Request | Response (excerpt) |
| --- | --- | --- | --- | --- |
| `cli` | available | local | `herdr.sh probe` | `"version":"0.9.1","server":true` |
| `socket_api` | available | local socket | `herdr api schema --json` | `{"protocol":22,"schema_version":1,"schemas":["error_response","event","request","subscription_event","success_response"]}` |
| `ssh_cli` | available | SSH public key | `ssh Administrator@localhost herdr --version` | `herdr 0.9.1` |
| `remote_attach` | manual | SSH public key | `herdr --remote <ssh-target>` | interactive TUI, not scripted |
| `machine_api` | unavailable | saved SSH machine | `herdr machine list` | `No saved SSH machines.` (text, no JSON) |
| `http_api` | unavailable | none | none | no HTTP/web interface identified |

The inventory records only a summary of the socket schema (the full
`api schema --json` output is about 270 KB). The local socket of the named
session lives below the Herdr data directory (`herdr session list` prints it).

## Capability matrix

Status reflects the live run above.

| Capability | Status | Interface | Auth | Evidence |
| --- | --- | --- | --- | --- |
| Session list | available | `ssh <target> herdr session list` | SSH public key | PoC `session_list` ok; `SOFTWARE_FACTORY running`. Text output, not JSON. |
| Pane list | available | `ssh <target> herdr --session <name> pane list` | SSH public key | PoC `pane_list` ok; JSON `cli:pane:list` with 3 panes. |
| Pane input (`run`/`send-text`) | available | `ssh <target> herdr --session <name> pane run <pane> <cmd>` | SSH public key | PoC `input` ok, only in the PoC's own new pane. |
| Pane output (`wait-output`/`read`) | available | `ssh <target> herdr --session <name> pane wait-output <pane> --match <text> --timeout <ms>`, `pane read <pane> --source recent` | SSH public key | PoC `output` ok; the marker line was read back. `wait-output` requires `--match` or `--regex`. |
| Workspace create/close | available | `ssh <target> herdr --session <name> workspace create/close` | SSH public key | PoC created and closed its own workspace; `cli:workspace:close` `ok`. |
| Agent status | available | `ssh <target> herdr --session <name> agent list` | SSH public key | JSON `cli:agent:list` with `agent_status`, `pane_id`, `workspace_id` per agent (3 agents). |
| Notifications | not verified | `herdr notification show` | SSH public key / local socket | Only a `show` subcommand exists; no list or push command; not exercised. |
| Interactive attach | manual | `herdr --remote <ssh-target> --session <name>` | SSH public key | Interactive TUI; not exercised by the JSON-line PoC. |
| Saved-machine API | unavailable | `herdr --machine <label> ...` | saved SSH machine | `No saved SSH machines.`; `machine add` was not run. |
| HTTP/web API | unavailable | none identified | none | Inventory reports `http_api: unavailable`. |
| WSL | unavailable | WSL `herdr` CLI | none | `Ubuntu` and `docker-desktop` have no `herdr` on the PATH. |

## Reproducible PoC

Prerequisites: a running Herdr session named `SOFTWARE_FACTORY` on the Windows
host, `jq`, key-only SSH login to `Administrator@localhost` with a trusted
loopback host key. The approved loopback key may be constrained in
`authorized_keys` with `from="127.0.0.1,::1"`; this procedure does not add keys
or change `sshd_config`, `authorized_keys`, or firewall settings.

From the repository root in Git Bash:

```bash
bash plugins/issue-workflow/scripts/herdr-remote.sh inventory --target Administrator@localhost
bash plugins/issue-workflow/scripts/herdr-remote.sh poc --target Administrator@localhost --session SOFTWARE_FACTORY
```

The PoC emits JSON lines for `negative_auth`, `version`, `session_list`,
`pane_list`, `input`, `output`, and `cleanup`, then `{"result":"PASS","code":0}`.
It creates its own `iw-remote-poc-<nonce>` workspace, runs `echo <marker>` only
in that workspace's new pane, waits with `pane wait-output --match <marker>`,
requires the marker as a line of its own in `pane read` (the echoed command
line alone does not count), and closes the workspace. Afterwards
`herdr --session SOFTWARE_FACTORY workspace list` must show no
`iw-remote-poc-` workspace. Exit codes: 3 authentication failed, 4 Herdr or
session unavailable, 5 input/output or cleanup failed, 6 unauthenticated login
was accepted.

## Evidence

Live PoC, 2026-12-02 14:08:54–14:08:59 UTC, exit 0 (`pane list` response
reduced to its pane count; agent session values are omitted):

```json
{"step":"negative_auth","request":"ssh with public key, password and keyboard auth disabled","response":"Administrator@localhost: Permission denied (publickey,keyboard-interactive).","ok":true}
{"step":"version","request":"herdr --version","response":"herdr 0.9.1","ok":true}
{"step":"session_list","request":"herdr session list","response":"... SOFTWARE_FACTORY     running ...","ok":true}
{"step":"pane_list","request":"herdr --session SOFTWARE_FACTORY pane list","response":"{\"id\":\"cli:pane:list\",\"result\":{\"panes\":[3 panes]}}","ok":true}
{"step":"input","request":"herdr --session SOFTWARE_FACTORY pane run wPW:p1 echo IW_REMOTE_POC_1796220536830228291","response":"","ok":true}
{"step":"output","request":"herdr --session SOFTWARE_FACTORY pane read wPW:p1 --source recent","response":"PS C:\\...> echo IW_REMOTE_POC_1796220536830228291\nIW_REMOTE_POC_1796220536830228291\nPS C:\\...>","ok":true}
{"step":"cleanup","request":"herdr --session SOFTWARE_FACTORY workspace close wPW","response":"{\"id\":\"cli:workspace:close\",\"result\":{\"type\":\"ok\"}}","ok":true}
{"result":"PASS","code":0}
```

After the run, `herdr --session SOFTWARE_FACTORY workspace list` contained no
`iw-remote-poc-` workspace. The unauthenticated attempt (public key, password
and keyboard-interactive disabled) was rejected with SSH exit 255.

## Gaps

- No HTTP/web API exists. The socket API is host-local; remote consumers reach
  it only through `ssh <target> herdr ...`.
- `--remote` is an interactive attach interface only. `--machine` requires a
  saved machine; `machine add` writes user configuration and was not exercised.
- `session list` and `machine list` print text, not JSON; `pane list`,
  `agent list` and workspace commands print JSON.
- `pane wait-output` needs `--match` or `--regex`; without `--timeout` it waits
  indefinitely. The Windows OpenSSH remote shell is `cmd.exe`, so `^`, `&`,
  `|` and quotes in arguments are unsafe; the script passes validated
  arguments only and therefore uses `--match`, not a regex.
- Herdr is not installed in the WSL distros. No SSH push or event stream was
  identified; remote consumers must poll (`agent list`, `pane read`).
- Notifications offer only `notification show`; listing or subscribing
  remotely was not found.

## Adapter decision

R02–R05 use plain `ssh <target> herdr ...` through the existing script. No new
adapter is needed; the cmd.exe argument and SSH authentication constraints
still apply.

The [Herdr remote gateway](herdr-gateway.md) uses that script for the gaps
listed in its mapping table: structured session discovery, bounded pane reads,
polling, and explicitly granted actions. It is limited to those gaps and does
not replace the Herdr CLI or provide a general remote adapter.

Forced-command adapter: for per-identity access, the operator installs an
`authorized_keys` line from `herdr-access.sh key-line`. The line carries
`restrict,command="... herdr-host.sh --identity <id>"`, so that key can reach
only gateway contract v2 and no shell, forward or PTY. The host-side script runs
`herdr-remote.sh exec --target local` through the gateway; the client still
uses plain SSH. This adds no listener and changes neither `sshd_config` nor the
firewall; installing the key line remains a manual operator step. See
[Herdr host access](herdr-access.md).
