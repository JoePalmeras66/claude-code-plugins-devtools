# Browser runtime: Claude in Chrome from the Herdr verifier pane

This file is the runtime inventory for issue #176. It records what was observed and how to observe it again. It does not record assumptions.

Each point has one of two states:

- **proven**: a command below reproduces it.
- **unproven**: it has not been observed yet. The point names the observation that would settle it.

No secret value appears here. That covers messaging tokens, session ids, pipe or socket paths, cookies, extension ids and allowed origins. Every command prints names only, and each one redacts values before printing.

Observed on 2026-10-20 with Windows Server 2022, Git Bash, `herdr 0.9.1` and the Claude Code CLI. The commands ran inside a Herdr pane started by `herdr-agent.sh start`.

## (a) Process Herdr starts for `acceptance-verifier`

`herdr-agent.sh` builds every claude argv in one place: `claude_adapter_argv <role>` in `plugins/issue-workflow/scripts/herdr-agent.sh`. `cmd_start` passes the argv to `herdr agent start <name> --kind claude --pane <pane> --timeout <ms> -- <argv>`. It also stores the argv in the context record `.claude/worktrees/workflow/issue-<n>/herdr/<ctx>.json`, under the key `argv`.

Read the argv from a context record, with rules and paths redacted:

```bash
jq -c '[.agentKind, .role, (.argv | map(if startswith("Bash(") then "Bash(<rule>)" elif test("^[A-Za-z]:|/") then "<path>" else . end))]' \
  .claude/worktrees/workflow/issue-<n>/herdr/<ctx>.json
```

- **proven:** an implementer pane's record gives `["claude","issue-implementer",["--agent","issue-workflow:issue-implementer","--permission-mode","auto"]]`. The argv carries no `--chrome` and no browser allowlist.
- **proven, from code and test (not from a live record):** for `acceptance-verifier` the argv becomes `--agent issue-workflow:acceptance-verifier --permission-mode <mode> [--plugin-dir <path>] --chrome --allowedTools 'mcp__claude-in-chrome__*' Bash(<verify cmd>) [Bash(<parallel cmd>)] [Bash(<allow prefix>)…]`. Evidence:
  - `sed -n '/^claude_adapter_argv()/,/^}/p' plugins/issue-workflow/scripts/herdr-agent.sh`
  - the assertions in `plugins/issue-workflow/tests/test-herdr-agent.sh` (`grep -n chrome plugins/issue-workflow/tests/test-herdr-agent.sh`)
- Only `acceptance-verifier` gets `--chrome` or `mcp__claude-in-chrome__*`. No role gets a `dangerously-*` flag or a permission bypass.
- **unproven:** a live verifier context record. No verifier record with `argv` was present in this run. Re-run the `jq` above on `role-verify.json` after the next verification start.

## (b) Names of relevant env and IPC values (names only)

List the variable names in a pane:

```bash
env | cut -d= -f1 | grep -E '^(CLAUDE|HERDR)' | sort
```

- **proven:** a Herdr pane started by `herdr-agent.sh` inherits these names from the parent session.
  - Herdr: `HERDR_BIN_PATH`, `HERDR_ENV`, `HERDR_PANE_ID`, `HERDR_SOCKET_PATH`, `HERDR_TAB_ID`, `HERDR_WORKSPACE_ID`.
  - Claude session: `CLAUDECODE`, `CLAUDE_CODE_AGENT`, `CLAUDE_CODE_CHILD_SESSION`, `CLAUDE_CODE_ENTRYPOINT`, `CLAUDE_CODE_EXECPATH`, `CLAUDE_CODE_MESSAGING_SOCKET` (a named pipe), `CLAUDE_CODE_MESSAGING_TOKEN` (secret), `CLAUDE_CODE_SESSION_ATTENDED`, `CLAUDE_CODE_SESSION_ID`, `CLAUDE_PID`.
  - Workflow configuration: `CLAUDE_ISSUE_*`.
- `herdr-agent.sh` passes no environment and cleans none. The pane gets whatever the Herdr server or the pane shell inherited.

List the native messaging hosts with values omitted:

```bash
reg query 'HKCU\Software\Google\Chrome\NativeMessagingHosts' | sed 's/REG_SZ.*/REG_SZ <value omitted>/'
jq -r 'keys[]' "$APPDATA/Claude Code/ChromeNativeHost/com.anthropic.claude_code_browser_extension.json"
```

- **proven:** two host keys are registered for the current user:
  - `com.anthropic.claude_code_browser_extension`, the Claude Code CLI host
  - `com.anthropic.claude_browser_extension`
- **proven:** the CLI host manifest lies in `%APPDATA%/Claude Code/ChromeNativeHost/`. It has the keys `allowed_origins`, `description`, `name`, `path` and `type`. Their values are not recorded here, because `allowed_origins` contains the extension id.
- Both host keys are per user (`HKCU`). They bind to the Windows user account, not to a pane or a terminal.

## (c) Does `--chrome` alone suffice?

```bash
claude --help | grep -i chrome
```

- **proven:** the CLI offers `--chrome` ("Enable Claude in Chrome integration") and `--no-chrome`.
- **unproven:** whether `--chrome` alone connects in a fresh pane process. It also needs a running Chrome with the extension installed and signed in, and a native host the browser can start. A verifier run would settle it, using `ToolSearch` discovery of `mcp__claude-in-chrome__*` followed by `tabs_context_mcp`. This inventory did not use the browser tools, because only `acceptance-verifier` may (AC-7).

## (d) Binding of the extension

- **proven:** the native host registration is per Windows user (see (b)).
- **unproven:** the binding to a Chrome profile and to a Claude account. The extension runs in one Chrome profile and is signed in to one Claude account. A CLI session of a different account, or a Chrome profile without the extension, cannot reach it.
- **unproven:** the binding to a desktop session. Chrome must run in an interactive desktop session of the same user.

Count the running Chrome processes:

```bash
tasklist //FI "IMAGENAME eq chrome.exe" //NH | grep -c chrome.exe
```

- **proven:** this count was `0` at inventory time. No Chrome was running, so no extension was reachable from any terminal at that moment.

## (e) Main terminal vs Herdr pane reachability

- **proven:** a Herdr pane is a child of the Herdr server. It is not a child of the user's terminal.
- **proven:** the pane inherits `CLAUDE_CODE_*` names from the parent session. Among them, `CLAUDE_CODE_CHILD_SESSION` marks the pane as a child session.
- **unproven:** whether the inherited parent-session variables change how `--chrome` connects in the pane. The candidates are `CLAUDE_CODE_MESSAGING_SOCKET`, `CLAUDE_CODE_MESSAGING_TOKEN`, `CLAUDE_CODE_SESSION_ID` and `CLAUDE_CODE_CHILD_SESSION`.
- **unproven:** whether a pane reaches the extension that the main terminal reaches. Settle both with the same probe, run once in the main terminal and once in a Herdr pane while Chrome runs with the extension. The probe is a verifier start that records the browser capability, and its result is one reason code below.

## (f) Root cause of an unreachable pane

- **unproven:** no failing pane was reproduced while Chrome was running. When the probe of (e) fails in the pane but succeeds in the main terminal, record the result as `CHROME_EXTENSION_UNREACHABLE_FROM_HERDR_PANE`. Then record the differing variable names here, without their values.

## Reason codes

These are exactly the codes in `browserReasons` of `plugins/issue-workflow/failure-taxonomy.json`, in the same order.

| Code | Detection | Remedy |
|---|---|---|
| `CHROME_EXTENSION_NOT_INSTALLED` | the host key `com.anthropic.claude_code_browser_extension` or its manifest is missing, or Chrome reports no Claude extension | install the Claude in Chrome extension in the profile used for verification, then start Chrome once |
| `CHROME_EXTENSION_UNREACHABLE_FROM_HERDR_PANE` | the same probe reaches the extension from the main terminal but not from the Herdr pane | start Herdr from the user's interactive desktop session, then compare the variable names of (b) between terminal and pane |
| `CHROME_TOOL_DISCOVERY_FAILED` | `--chrome` is in the argv, but `ToolSearch` finds no `mcp__claude-in-chrome__*` tool | check that the agent was started with `--chrome` (context record `argv`), then restart the verifier |
| `CHROME_SITE_ACCESS_BLOCKED` | the tools load, but navigating to the target site is refused by the extension's site access | the user grants site access in the extension; the workflow never changes it |
| `CHROME_PROFILE_SESSION_MISMATCH` | the extension answers for another Chrome profile, desktop session or Claude account than the CLI session | open the Chrome profile signed in to the same Claude account as the CLI, in the same desktop session |
| `BROWSER_RUNTIME_UNSUPPORTED` | the runtime cannot run Claude in Chrome at all (no Chrome, no GUI session, or a non-claude agent kind) | run the verifier as a claude agent on a host with an interactive Chrome, or mark the criterion as not browser-verifiable |
