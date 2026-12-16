# issue-workflow.profiles — a Herdr plugin

The [issue-workflow](../../plugins/issue-workflow) Claude Code plugin knows **logical roles** only
(`issue-selector`, `issue-planner`, `work-package-planner`, `issue-implementer`,
`implementation-merger`, `acceptance-verifier`, `implementation-fixer`, `issue-close`). Which agent
kind, provider, model and execution mode a role runs on is a decision of the machine owner, not of
the workflow, so it lives here: this Herdr plugin resolves a role to a runtime, and it is the only
place in this repository that may name a provider model.

The workflow calls it through `scripts/herdr.sh profile …`, which finds it with
`herdr plugin list --json` and runs it with the configuration directory that
`herdr plugin config-dir issue-workflow.profiles` prints. A missing, disabled or unconfigured plugin
stops the workflow before the first agent start; there is no default profile and no silent fallback.

## Install (once per machine)

```
herdr plugin link <absolute path of this directory>
herdr plugin list --json
herdr plugin config-dir issue-workflow.profiles
```

Write `profiles.ini` into the directory the last command prints, then validate it:

```
bash bin/profiles.sh doctor        # with HERDR_PLUGIN_CONFIG_DIR set, or
herdr plugin action invoke issue-workflow.profiles doctor
```

`herdr plugin unlink issue-workflow.profiles` removes the link again; `herdr plugin disable` keeps it
but makes the workflow refuse to start agents (exit 64 `profile_capability_missing`).

## Commands

| Command | Output (one JSON line) | Exit codes |
|---|---|---|
| `bin/profiles.sh capabilities` | `{"plugin","protocol","resolve","respond","config"}` | 0, 64 |
| `bin/profiles.sh resolve <role>` | `{"profile","kind","model","mode","args","gates","commit","delegate","fallback","exhausted","busy","prompt","fallbackOf"}` (`commit` is never null: `self` unless the profile says `orchestrator`; `delegate` is `null` or `{"agent","mode","args":[…]}`) | 0, 3 `unknown_profile`, 4 |
| `bin/profiles.sh resolve <role> --fallback` | the same for the role's fallback profile | 0, 3 `no_fallback`/`unknown_profile`, 4 |
| `bin/profiles.sh respond <kind> approve\|reject\|cancel\|continue` | `{"kind","decision","keys":[…]}`; `continue` also returns `"safe"` | 0, 3 `dialog_unsupported`, 4 `invalid_profile`, 64 |
| `bin/profiles.sh doctor` | `{"config","profiles","dialogs","errors"}` | 0, 4 |

Every error is `{"error":{"code","message"}}` on stderr with an empty stdout. Exit 3 means "the
configuration deliberately says nothing about this" (`unknown_profile`, `dialog_unsupported`,
`no_fallback`), exit 4 "the configuration exists but cannot be trusted" (`invalid_profile`,
`env_unsupported`, `config_missing`), exit 64 a usage error or a missing `HERDR_PLUGIN_CONFIG_DIR`.

## Configuration grammar

One file, `$HERDR_PLUGIN_CONFIG_DIR/profiles.ini`. `#` and `;` start a comment, at the beginning of a
line or after whitespace at the end of a value. Keys are `key = value`; unknown keys and unknown
sections are errors, never ignored.

```
[profile <role>]        # <role> matches ^[a-z][a-z0-9-]*$
kind      = <agent kind>        # required, ^[a-z][a-z0-9_-]*$ — the `--kind` of `herdr agent start`
model     = <model>             # optional, opaque to the workflow (recorded and shown only)
mode      = <execution mode>    # optional, opaque to the workflow; map it in `args`
args      = <native arguments>  # optional, quote-aware shell-word split, never evaluated;
                                # ${model} is expanded textually and needs a `model`
gates     = hooks               # optional, the only value today (the runtime installs the
                                # checkers of scripts/hooks/ itself)
commit    = self | orchestrator # optional, default self: who commits a work package — the
                                # implementer itself, or the workflow (`work-packages.sh commit`,
                                # owned paths only) for a runtime whose sandbox keeps .git read-only
delegate_agent = <subagent>     # optional, only with `kind = claude`, no whitespace: the Claude
                                # Code subagent the implementer/fixer hands its editing to
delegate_mode  = background | foreground # required with delegate_agent
delegate_args  = <task prefix>  # optional, only with delegate_agent; quote-aware split like
                                # `args`, never evaluated, no ${model} expansion
fallback  = <other profile>     # optional, exactly one level deep, no cycles
exhausted = <ERE>               # optional, the pane text that means "this provider has no
                                # usage or tokens left"
busy      = <ERE>               # optional, the pane text that means "a background shell of this
                                # agent is still running" (keeps `wait` from settling)
prompt    = inline | file       # optional, default inline; `file` sends one line naming the
                                # prompt file instead of its multi-line text

[dialog <kind>]         # <kind> matches ^[a-z][a-z0-9_-]*$
approve = <key names>           # space separated Herdr key names, e.g. `y enter`
reject  = <key names>
cancel  = <key names>
safe    = <ERE>                 # optional with continue; text of a safe runtime state
continue = <key names>         # optional with safe; space separated Herdr key names
```

`safe` and `continue` must appear together with nonempty values. The `safe` ERE must compile and
must not match protected permission or trust samples, including project trust, proceeding with an
action, making an edit, and command allowance prompts. A matching policy is rejected as
`invalid_profile`.

### Safe runtime states (AUTO)

An AUTO dialog may continue only when its agent kind declares a policy and its pane text matches
`safe`. For example, a Claude runtime state that says “Press Enter to continue” can use:

```
[dialog claude]
safe     = Press Enter to continue
continue = Enter
```

`profiles.sh respond claude continue` then returns the keys and the safe ERE for the caller to
check against the pane text. With no policy, every AUTO dialog remains a technical failure.
Permission and trust prompts are never continuable.

`args` is never passed through a shell: the value is split into words with `'` and `"` honoured, and
nothing but `${model}` is expanded — `$HOME`, backticks and `$(…)` stay literal. `env` is not a key:
Herdr 0.9.1 `agent start` cannot hand environment variables to an agent, so a profile that needs one
is rejected with exit 4 `env_unsupported` instead of starting an agent that silently lacks it.

## Gate adapters (`gates = hooks`)

Three roles need mechanical gates: `issue-implementer` needs `run-quiet` and `no-full-gate`,
`implementation-fixer` needs `no-full-gate`, and `issue-planner` needs `run-quiet`,
`bounded-inspection` and `plan-write` (`bash ../../plugins/issue-workflow/scripts/roles.sh gates
<role>` is authoritative). `no-full-gate` (`scripts/hooks/deny-full-gate.sh`) blocks the complete
verification command, which only `acceptance-verifier` runs; it also applies to a delegated
subagent, whose hook input carries `agent_id`/`agent_type`. On `kind = claude` the workflow plugin installs them itself through
its agent definitions. On every other kind it cannot, so `herdr-agent.sh start` refuses a gated role
with exit 64 `gates_unenforceable` unless the profile says `gates = hooks` — the machine owner's
assertion that this runtime installs the checkers of `plugins/issue-workflow/scripts/hooks/` itself.
The workflow cannot verify that assertion from the outside; asserting it without installing the
adapter runs the role unguarded, which is exactly what the refusal exists to prevent. The workflow
never passes a permission bypass or a hook-trust bypass (`--dangerously-bypass-hook-trust` and its
kin) to any runtime, so trusting the hooks once is the owner's job, not the workflow's.

### Codex

`adapters/codex/hooks.json` is the ready-made adapter:

1. Copy it to `~/.codex/hooks.json` (merge it into an existing file by hand — keep your other
   matcher groups) and replace `<ISSUE_WORKFLOW_PLUGIN_ROOT>` with the absolute path of
   `plugins/issue-workflow` of the repository you run the workflow from.
2. Start `codex` once and trust the hooks when it asks (Codex persists a trust hash per hook file
   and refuses untrusted hooks silently otherwise). Re-trust after every edit of the file.
3. Only then add `gates = hooks` to `[profile issue-implementer]` and `[profile
   implementation-fixer]` when they run on Codex (and to any other gated role you run on Codex).

**Migration:** `implementation-fixer` is a gated role now (`no-full-gate`). A fixer profile whose
`kind` is not `claude` and that lacks `gates = hooks` is refused by `herdr-agent.sh start` with exit
64 `gates_unenforceable`; install or re-install this adapter (it gained the `deny-full-gate.sh` hook,
so re-trust it) and add `gates = hooks`. A `kind = claude` fixer with `delegate_agent` (for example
`codex:codex-rescue`) stays valid unchanged: it is gated by the Claude adapter of the workflow
plugin, and the checker also blocks the delegated subagent's calls.

The hooks are one `PreToolUse` matcher group for the shell tool (`shell_command`) with two commands,
each with a 10 s timeout: `bash <plugin root>/scripts/hooks/require-run-quiet.sh` (`run-quiet`) and
`bash <plugin root>/scripts/hooks/deny-full-gate.sh` (`no-full-gate`). Codex passes the same hook input
as Claude Code (`tool_name`, `tool_input`, `cwd`, …) and treats exit 2 as "blocked, show stderr to
the agent", which is what the checkers return; the checkers themselves are jq-free and read the project's
`CLAUDE_ISSUE_*` values from `<repo>/.claude/settings.json` when the process has no Claude session.
**Assumption** (verified against the strings of `codex-cli 0.147.0`, not against a live hook run):
the shell tool's `tool_name` is `shell_command`. If your Codex build names it differently, change the
`matcher` — the checkers match the whole hook input, so it blocks correctly either way, but a
matcher that never fires means no gate at all. `codex --help` documents no hook listing command, so
verify with a throw-away build call in a scratch repository before trusting the setup.

The adapter also carries one `PostToolUse` matcher group for the same `shell_command` tool with one
command and a 10 s timeout: `bash <plugin root>/scripts/hooks/record-tool-progress.sh`. It is not a
gate: it records a finished shell call as the tool signal of the agent's material progress, prints
nothing and always exits 0, so it can never block a call. An install without this hook (an older copy
of the adapter, or a merge that dropped it) loses only the tool signal, not the file, test and
checkpoint signals; `gates = hooks` stays valid, because it asserts the `PreToolUse` checkers alone.
Re-install and re-trust the adapter to gain the signal.

`mode` is opaque to the workflow and is mapped by `args` alone: for Codex, `mode = background` is
documentation for the human and `args = -m ${model} --profile background` is what actually starts a
background profile (`codex -p <name>` layers `$CODEX_HOME/<name>.config.toml` on the base config).
Nothing in the workflow reads `mode`; it is recorded and reported only.

`exhausted` detects a provider usage limit from the agent pane. The workflow pauses that context and resumes the same role and profile when capacity returns. It does not choose `fallback` for exhaustion. A configured `fallback` is available for a stalled role or blocked delegate after the recovery chain selects it. An exhaustion message the pattern does not match looks like an ordinary exit or block; the workflow never guesses a usage limit.


`busy` keeps `wait` from settling while the bottom of the agent's pane shows a running background
shell. Herdr reports an agent `idle` as soon as its prompt is back, even when a long test suite still
runs in a background shell of that agent; when the last `CLAUDE_ISSUE_HERDR_BUSY_LINES` pane lines
(default 10) match `busy`, the workflow treats the agent as `working` (the real Herdr status is kept
and recorded as `.backgroundBusy` with the matched pattern), never as `settled`, and polls again every
`CLAUDE_ISSUE_HERDR_BUSY_POLL_MS` (default 5000) within the same wait round. Recommended for every
`kind = claude` profile:

```ini
busy = · [0-9]+ shells? ·|[0-9]+ shells? still running
```

This matches only the status-line forms `· 1 shell ·` and `1 shell still running`.
The old unanchored `[0-9]+ shells?( still running)?` also matched the transcript line
`Ran 1 shell command`, so every idle agent that recently ran a shell counted as busy.
Update your own `profiles.ini` with the new pattern.
An idle/done agent whose pane bottom shows `Background agent "…" didn't finish before the previous
session ended` settles with reason code `delegate_lost` regardless of `busy`; a final report still wins.

Without `busy` an idle agent with a running background shell settles exactly as before.

`prompt = file` changes how the workflow delivers a prompt to the agent: instead of typing the whole
multi-line prompt file into the pane, it sends one line, `Your complete task input is the file <path> -
read it fully and follow it exactly.`, followed by the delivery marker. Use it for runtimes that corrupt
a long multi-line first prompt typed while their TUI is still starting (seen with Codex on Windows):

```ini
[profile issue-implementer]
kind   = codex
prompt = file
```

Without `prompt` (or with `prompt = inline`) the whole prompt file is sent as before.

### Long test suites

A suite that runs longer than the Bash tool's timeout is killed or pushed to the background by Claude
Code itself. Herdr cannot pass environment variables to an agent (`env` is not a key, see above), so
raise the timeouts in the `env` block of `~/.claude/settings.json` or of the project's
`.claude/settings.json`, above the suite's duration (defaults: `BASH_DEFAULT_TIMEOUT_MS` 120000 ms =
120 s, `BASH_MAX_TIMEOUT_MS` 600000 ms = 600 s):

```json
{
  "env": {
    "BASH_DEFAULT_TIMEOUT_MS": "900000",
    "BASH_MAX_TIMEOUT_MS": "1800000"
  }
}
```

A suite that still ends up in a background shell is covered by `busy`.

### Permission prompts

`mode` is opaque: it is recorded, but only `args` reaches the agent's argv. A role that should run in
Claude Code's `auto` mode therefore needs both keys in its own profile section:

```ini
[profile issue-implementer]
kind = claude
mode = auto
args = --permission-mode auto
```

The other way is the version-free allow rules that `/issue-workflow:setup` writes into
`permissions.allow` of the project's committed `.claude/settings.json` (step `6a. Permissions`). They are described in
[Avoiding routine permission prompts](../../plugins/issue-workflow/README.md#avoiding-routine-permission-prompts)
and inventoried in [permissions.md](../../plugins/issue-workflow/permissions.md).

Provider boundary:

- Those project rules reach only profiles with `kind = claude`, because only Claude Code reads `.claude/settings.json`.
- A profile with another kind (for example Codex) needs its own grants in that runtime's configuration, plus the gate hook adapter from `adapters/<kind>/hooks.json`, trusted once in that runtime, and `gates = hooks` in the role's profile. This plugin and setup configure none of it.
- The workflow never passes a permission bypass or a hook-trust bypass to any kind.
- Settings and grants are read when the agent process starts. After a change, restart the agent; Herdr agents that are already running keep the old rules.

### Commit delegation (`commit = orchestrator`)

Codex runs its agents in a `workspace-write` sandbox that keeps `.git` read-only, so an implementer
there cannot commit in its package worktree (`index.lock` is denied). `commit = orchestrator` tells
the workflow so: the implementer gets `COMMIT: orchestrator`, leaves its owned paths uncommitted and
writes a `COMMIT_MESSAGE:` line into its report, and the workflow commits exactly the owned paths
with `work-packages.sh commit` outside the sandbox (a changed path outside them blocks the package).
With `commit = self` (the default) nothing changes: the implementer commits itself. Other values are
exit 4 `invalid_profile`.

### Delegated subagent (`delegate_agent`)

Some providers cannot be started reliably by Herdr directly but are available as a Claude Code
plugin subagent. `delegate_agent` nests such a subagent inside a `kind = claude` workflow role:

```text
Herdr runtime
  → outer Claude workflow role
      → optional delegated Claude-Code subagent
```

Herdr still starts the outer Claude role (`kind = claude`); `resolve` reports the delegate as
`"delegate": {"agent","mode","args":[…]}` (else `null`), `herdr-agent.sh` stores it as `.delegate` in
the context record and `roles.sh profiles` shows it. The workflow appends `DELEGATE_AGENT:`,
`DELEGATE_MODE:` and `DELEGATE_ARGS:` to the prompt of `issue-implementer` and `implementation-fixer`
only; other roles ignore a delegate. The outer role then starts exactly that subagent through its
subagent tool — `background` means the tool's real background execution followed by waiting for its
result, `foreground` a blocking call — with `delegate_args` as the prefix of a task limited to the
allowed scope. Afterwards the outer role itself checks `git status` against the scope, runs the
focused tests through `run-quiet.sh`, writes the report and sets the status.

The delegate is not a Herdr agent and has no authority: it sets no status, gives no verifier PASS,
does not drive the `work-packages.sh` lifecycle and does no git worktree, branch, commit, push, PR or
issue action; anything it writes as a status or report is ignored. A missing or failed delegate makes
the role `BLOCKED` — the outer role never silently implements the change itself.

This is the recommended way to run Codex today: Herdr cannot yet start Codex reliably as a workflow
role, so the Claude role delegates to `codex:codex-rescue` (see below). The alternative — a provider
Herdr starts directly (`kind = codex`), running as the workflow role itself with its own gate adapter
(`gates = hooks`) and, because its sandbox keeps `.git` read-only, `commit = orchestrator` — is only
for when Herdr supports Codex directly. With a delegate the workflow role stays a Claude role, so its
gates are those of `kind = claude`, and `commit` is whatever the profile sets.

`delegate_agent`, `delegate_mode` and `delegate_args` on a profile whose `kind` is not `claude`, a
`delegate_mode`/`delegate_args` without `delegate_agent`, a missing or unknown `delegate_mode`, a
`delegate_agent` with whitespace or an unbalanced quote in `delegate_args` are exit 4
`invalid_profile`. `delegate_args` follows the `args` splitting rules but nothing is expanded in it,
not even `${model}`.

### Codex through `codex:codex-rescue` (ISSUE-026)

Herdr → Claude `issue-implementer` / `implementation-fixer` → `codex:codex-rescue` in the background →
local Codex. Every existing gate stays: plan gate, owned paths, `run-quiet.sh`, `commit =
orchestrator`, the independent verifier and the bounded fix loop.

Prerequisites, once per machine, inside Claude Code:

```text
/plugin marketplace add openai/codex-plugin-cc
/plugin install codex@openai-codex
/reload-plugins
/codex:setup
```

and the ChatGPT Codex login must pass the develop-issue step-0 preflight (ISSUE-025, `codex-auth.sh
ensure`). The workflow never logs in by itself.

Rules for `delegate_agent = codex:codex-rescue` (the resolver enforces the first two, exit 4
`invalid_profile`, matching whole split elements and their `--flag=value` form):

- `delegate_args` must contain `--fresh`. Every rescue call — also an automated continuation after
  `CONTINUE: yes` — is a fresh Codex task that rebuilds its state from the spec, `## Progress`, the
  worktree and the tests; parallel packages must never continue one shared implicit "latest" rescue
  thread.
- `--resume`, `--resume-last`, `--background` and `--wait` are refused. `--resume*` would reattach to
  that shared thread; codex-rescue's own `--background` returns immediately, while the role has to
  wait for the result — it does so through the subagent tool's background execution
  (`delegate_mode = background`), which makes `--wait` pointless too.
- `--model` and `--effort` are free text; the resolver sets no default. `high` and `medium` are both
  valid — the example picks `high` for the implementer and `medium` for the fixer; both on `high` or
  both on `medium` is equally fine. The explicit arguments win over any default in
  `.codex/config.toml`, so the role choice never depends on a global Codex default.
- No API key or access token is ever configured; authentication comes only from the ChatGPT Codex
  login the ISSUE-025 preflight checked.
- `fallback` covers recovery after a stall or blocked delegate. An outer agent that runs out of usage (exit 11) pauses and later resumes the same profile. A missing or failed delegate, or a Codex login lost mid-run, makes the role `BLOCKED`; the blocked-delegate recovery rule decides whether a configured fallback applies, excluding a lost Codex login and invalid delegate arguments. The outer role never re-logs in or implements the change itself.
- `commit` only matters for the implementer; it has no effect on `implementation-fixer`.

A `kind = codex` role, a Codex fallback profile and a `codex:` delegate (for example
`delegate_agent = codex:codex-rescue`) all need a Codex CLI logged in with ChatGPT (`codex login`);
the develop-issue step-0 preflight (`roles.sh codex-required`, `codex-auth.sh ensure`) ensures this
before any agent starts. Nothing in `profiles.ini` ever holds a Codex key, token or username.

### Codex update prompts

Set `check_for_update_on_startup = false` in the Codex profile the workflow uses
(`$CODEX_HOME/<profile>.config.toml`, or `config.toml`): with several agents starting at once, each
one otherwise shows its own update dialog. **Never answer a Codex update dialog with `approve`** —
its highlighted choice is "Update now", so every agent would run its own `npm install -g` in
parallel. Pick "Skip" in the pane by hand (the workflow's `inspect`) and fix the config.

## Example `profiles.ini`

The recommended ISSUE-026 setup: Codex through `codex:codex-rescue`, a plain Claude implementer as
the configured fallback for a stalled outer role or blocked delegate; usage exhaustion pauses the role.

```ini
[profile issue-implementer]
kind           = claude
delegate_agent = codex:codex-rescue
delegate_mode  = background
delegate_args  = --fresh --model gpt-6-astra --effort high
commit         = orchestrator
fallback       = implementer-claude
busy           = · [0-9]+ shells? ·|[0-9]+ shells? still running

[profile implementation-fixer]
kind           = claude
delegate_agent = codex:codex-rescue
delegate_mode  = background
delegate_args  = --fresh --model gpt-6-astra --effort medium
busy           = · [0-9]+ shells? ·|[0-9]+ shells? still running

[profile implementer-claude]
kind   = claude
commit = self
busy   = · [0-9]+ shells? ·|[0-9]+ shells? still running

[profile issue-selector]
kind = claude
busy = · [0-9]+ shells? ·|[0-9]+ shells? still running

[dialog claude]
approve = enter
reject  = esc
cancel  = esc
```

Alternative, not recommended: only when Herdr supports Codex directly, a `kind = codex` role runs
Codex as the workflow role itself (it then also needs a `[dialog codex]` section):

```ini
[profile issue-implementer]
kind      = codex
model     = gpt-6-astra
mode      = background
args      = -m ${model} --profile background
gates     = hooks        # owner installed adapters/codex/hooks.json and trusted it (ISSUE-018)
commit    = orchestrator # the Codex sandbox keeps .git read-only; the workflow commits
# Usage exhaustion pauses this role until capacity returns.
exhausted = hit your usage limit|usage limit reached|exceeded your (current )?quota|rate limit reached|no available tokens
# The fallback is used for a stall or blocked delegate.
fallback  = implementer-sonnet

[profile implementer-sonnet]
kind  = claude
model = sonnet
args  = --model ${model}
busy  = · [0-9]+ shells? ·|[0-9]+ shells? still running

[dialog codex]
approve = y enter
reject  = n enter
cancel  = esc

[dialog claude]
approve = enter
reject  = esc
cancel  = esc
```

A role without a `[profile <role>]` section is refused with exit 3 `unknown_profile`; the workflow
stops there instead of starting a default agent.

## Remote access

See [Herdr remote access](../../plugins/issue-workflow/herdr-remote-access.md) for the live inventory, SSH PoC, capability matrix, and gaps. Profiles need no remote-specific configuration.

## Tests

`bash ../../plugins/issue-workflow/tests/test-profiles.sh` runs `bin/profiles.sh` against a temporary
configuration directory (no Herdr server, no linked plugin): the shape of every command, the
argument splitting and `${model}` expansion, the fallback and exhaustion keys, the `busy` key, the delegate keys, and every error
code.
