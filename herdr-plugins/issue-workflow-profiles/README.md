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
| `bin/profiles.sh resolve <role>` | `{"profile","kind","model","mode","args","gates","commit","fallback","exhausted","fallbackOf"}` (`commit` is never null: `self` unless the profile says `orchestrator`) | 0, 3 `unknown_profile`, 4 |
| `bin/profiles.sh resolve <role> --fallback` | the same for the role's fallback profile | 0, 3 `no_fallback`/`unknown_profile`, 4 |
| `bin/profiles.sh respond <kind> approve\|reject\|cancel` | `{"kind","decision","keys":[…]}` | 0, 3 `dialog_unsupported`, 64 |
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
fallback  = <other profile>     # optional, exactly one level deep, no cycles
exhausted = <ERE>               # optional, the pane text that means "this provider has no
                                # usage or tokens left"

[dialog <kind>]         # <kind> matches ^[a-z][a-z0-9_-]*$
approve = <key names>           # space separated Herdr key names, e.g. `y enter`
reject  = <key names>
cancel  = <key names>
```

`args` is never passed through a shell: the value is split into words with `'` and `"` honoured, and
nothing but `${model}` is expanded — `$HOME`, backticks and `$(…)` stay literal. `env` is not a key:
Herdr 0.9.1 `agent start` cannot hand environment variables to an agent, so a profile that needs one
is rejected with exit 4 `env_unsupported` instead of starting an agent that silently lacks it.

## Gate adapters (`gates = hooks`)

Two roles need mechanical gates: `issue-implementer` needs `run-quiet`, `issue-planner` needs
`run-quiet`, `bounded-inspection` and `plan-write` (`bash ../../plugins/issue-workflow/scripts/roles.sh
gates <role>` is authoritative). On `kind = claude` the workflow plugin installs them itself through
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
3. Only then add `gates = hooks` to `[profile issue-implementer]` (and to any other gated role you
   run on Codex).

The hook is a `PreToolUse` matcher group for the shell tool (`shell_command`) with a 10 s timeout
that calls `bash <plugin root>/scripts/hooks/require-run-quiet.sh`. Codex passes the same hook input
as Claude Code (`tool_name`, `tool_input`, `cwd`, …) and treats exit 2 as "blocked, show stderr to
the agent", which is what the checker returns; the checker itself is jq-free and reads the project's
`CLAUDE_ISSUE_*` values from `<repo>/.claude/settings.json` when the process has no Claude session.
**Assumption** (verified against the strings of `codex-cli 0.147.0`, not against a live hook run):
the shell tool's `tool_name` is `shell_command`. If your Codex build names it differently, change the
`matcher` — the checker matches the whole hook input, so it blocks correctly either way, but a
matcher that never fires means no gate at all. `codex --help` documents no hook listing command, so
verify with a throw-away build call in a scratch repository before trusting the setup.

`mode` is opaque to the workflow and is mapped by `args` alone: for Codex, `mode = background` is
documentation for the human and `args = -m ${model} --profile background` is what actually starts a
background profile (`codex -p <name>` layers `$CODEX_HOME/<name>.config.toml` on the base config).
Nothing in the workflow reads `mode`; it is recorded and reported only.

`fallback` and `exhausted` belong together: the workflow starts the fallback profile only after it
saw `exhausted` in the agent's pane, only once per attempt, and it records and reports that it did.
An exhaustion message this pattern does not match looks like an ordinary exit or block and is
handled by those paths — the workflow never guesses a fallback.

### Commit delegation (`commit = orchestrator`)

Codex runs its agents in a `workspace-write` sandbox that keeps `.git` read-only, so an implementer
there cannot commit in its package worktree (`index.lock` is denied). `commit = orchestrator` tells
the workflow so: the implementer gets `COMMIT: orchestrator`, leaves its owned paths uncommitted and
writes a `COMMIT_MESSAGE:` line into its report, and the workflow commits exactly the owned paths
with `work-packages.sh commit` outside the sandbox (a changed path outside them blocks the package).
With `commit = self` (the default) nothing changes: the implementer commits itself. Other values are
exit 4 `invalid_profile`.

### Codex update prompts

Set `check_for_update_on_startup = false` in the Codex profile the workflow uses
(`$CODEX_HOME/<profile>.config.toml`, or `config.toml`): with several agents starting at once, each
one otherwise shows its own update dialog. **Never answer a Codex update dialog with `approve`** —
its highlighted choice is "Update now", so every agent would run its own `npm install -g` in
parallel. Pick "Skip" in the pane by hand (the workflow's `inspect`) and fix the config.

## Example `profiles.ini`

```ini
[profile issue-implementer]
kind      = codex
model     = gpt-6-astra
mode      = background
args      = -m ${model} --profile background
gates     = hooks        # owner installed adapters/codex/hooks.json and trusted it (ISSUE-018)
commit    = orchestrator # the Codex sandbox keeps .git read-only; the workflow commits
exhausted = usage limit|quota|rate limit|no available tokens
fallback  = implementer-sonnet

[profile implementation-fixer]
kind      = codex
model     = gpt-6-astra
mode      = background
args      = -m ${model} --profile background
exhausted = usage limit|quota|rate limit|no available tokens
fallback  = fixer-sonnet

[profile implementer-sonnet]
kind  = claude
model = sonnet
args  = --model ${model}

[profile fixer-sonnet]
kind  = claude
model = sonnet
args  = --model ${model}

[profile issue-selector]
kind = claude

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

## Tests

`bash ../../plugins/issue-workflow/tests/test-profiles.sh` runs `bin/profiles.sh` against a temporary
configuration directory (no Herdr server, no linked plugin): the shape of every command, the
argument splitting and `${model}` expansion, the fallback and exhaustion keys, and every error code.
