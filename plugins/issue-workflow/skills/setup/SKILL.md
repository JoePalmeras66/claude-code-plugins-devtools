---
name: setup
description: Configure the issue-workflow plugin for the current project by asking for its tech stack, verification entry point, focused-test syntax and source layout, then writing the explicit CLAUDE_ISSUE_* configuration into .claude/settings.json and a Verification section into CLAUDE.md, and finally probing the Herdr runtime the implementers need. No values are assumed; run once per project and again with --reconfigure.
argument-hint: "[--reconfigure]"
disable-model-invocation: true
model: inherit
---

# Configure issue-workflow for this project

The plugin has no built-in tech-stack profile. Every project states its build system explicitly, and the scripts and hooks refuse to run until it does. This skill gathers the facts from the user with `AskUserQuestion`, proposes values derived from the repository as options, and writes only what the user chose.

Interpret `$ARGUMENTS`:

- empty: configure when not yet configured; otherwise report the current configuration and continue with the permission step 6a and the Herdr check of step 8;
- `--reconfigure`: run the questions again and overwrite the previous values;
- anything else: stop and show the accepted syntax.

The configuration contract (all seven keys are required; `"${CLAUDE_PLUGIN_ROOT}/scripts/config.sh"` lists them):

| Key | Meaning |
|---|---|
| `CLAUDE_ISSUE_VERIFY_CMD` | the complete verification command of the project (the single full gate: run once by the verifier locally, or once as the required PR-CI check when `CLAUDE_ISSUE_CI_CHECK` is configured) |
| `CLAUDE_ISSUE_BUILD_PATTERN` | extended regex of build/test commands that must run through `run-quiet.sh` (enforced by a hook) |
| `CLAUDE_ISSUE_SIGNAL_PATTERN` | extended regex of the log lines `run-quiet.sh` surfaces from build output |
| `CLAUDE_ISSUE_SOURCE_EXT` | space-separated source file extensions without dot (`outline.sh` and the inspection hook) |
| `CLAUDE_ISSUE_SOURCE_ROOTS` | space-separated directories that hold source, tests, docs and scripts |
| `CLAUDE_ISSUE_IGNORE_DIRS` | space-separated build-output directories agents never read |
| `CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX` | one example of a focused test command (single class, file or test) |
| `CLAUDE_ISSUE_CI_CHECK` | optional exact name of the required PR-CI check |
| `CLAUDE_ISSUE_CI_WORKFLOW` | optional workflow file name (for example `ci.yml`) used by `ci-workflow.sh status|disable|enable` for the named check |
| `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD` | optional parallel full gate: in local mode the verifier runs it instead of `CLAUDE_ISSUE_VERIFY_CMD` (exactly once, through `run-quiet.sh`; a failure is `FULL_GATE: FAIL`, never retried serially); unset (`None`, the default) keeps the serial gate |

The two CI rows and the parallel row are optional; the seven preceding keys remain the required configuration contract.

## 1. Current state

1. Read `.claude/settings.json` in the repository root if it exists (create nothing yet). Collect the `env` values of the seven keys, and note whether `env` sets `CLAUDE_CODE_USE_POWERSHELL_TOOL` (a Claude Code key, not an issue-workflow key: on Windows it adds the PowerShell tool next to Bash; see step 6a).
2. If all seven are set and `--reconfigure` was not given: print them as a table, say that `/issue-workflow:setup --reconfigure` changes them, then skip steps 2-7 and continue with the permission step 6a (it runs on every setup, so an already configured project also gets its permissions) and the Herdr runtime check of step 8.

## 2. Evidence from the repository (read-only)

Run one Bash call that checks, without failing on absence: `ls` of the root; `grep -E '^[a-zA-Z_-]+:' Makefile` (targets); presence of `build.gradle`, `build.gradle.kts`, `settings.gradle*`, `pom.xml`, `package.json` (print its `"scripts"` block with `grep -A 20 '"scripts"' package.json`), `pnpm-lock.yaml`, `pyproject.toml`, `setup.cfg`, `tox.ini`, `go.mod`, `Cargo.toml`, `*.sln`, `*.csproj`; `.github/workflows/*.yml` lines containing `run:`. Also run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/stack-proposals.sh" list` and `bash "${CLAUDE_PLUGIN_ROOT}/scripts/stack-proposals.sh" detect .`.

This is evidence for the options you offer, never a decision. Do not read source files.

`detect` prints records `DETECTED: <stack> dir=<d> family=<...>`, `EVIDENCE: <stack> dir=<d> <text>`, and `CAPABILITY: <stack> dir=<d> <cap>=<value>`; it may also print `MONOREPO: yes detected=<n>` or, for an unrecognized repository, `DETECTED: unknown` with a `NEXT:` line. Show the DETECTED/EVIDENCE/CAPABILITY lines to the user as a table titled "Detected evidence and proposed capabilities" before round 1. They are proposals only: detection never writes a value, and the user's answers and the project configuration stay authoritative.

## 3. Ask (round 1: the stack)

`AskUserQuestion` with one question: "Which build/test stack does this project use?" Offer at most four options: the stacks from `stack-proposals.sh list` whose evidence was found (put the strongest match first and mark it `(Recommended)` only when its build file exists), padded with the most common remaining stacks; the user can always answer `Other` with a free-text stack name. For `Other`, or a stack that `stack-proposals.sh` does not know, continue without proposals and ask for every value in round 2 as free text.

List the `DETECTED` stacks first in the options; use `(Recommended)` only for a `DETECTED` stack whose build file exists. When `detect` prints `MONOREPO: yes`, ask in the same call which detected directory and stack the complete verification command covers (or `Other`); the roots of the chosen directory become the source-root proposals. When `detect` prints `DETECTED: unknown`, continue without proposals and ask for every value as an explicit free-text command (the `Other` path); nothing is guessed. Never apply a Python/pytest proposal unless pytest was detected; the only parallel proposal stays the evidence-gated `stack-proposals.sh" parallel <stack> .` line.

If a known stack was chosen, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/stack-proposals.sh" <stack>` and keep its `KEY=value` lines as the proposals. Then, as evidence for the parallel full gate of question 8, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/stack-proposals.sh" parallel <stack> .` (read-only); keep its `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD=<command>` line as the parallel proposal only when it prints one (for `pytest` only when pytest-xdist is declared). No line means no proposal.

## 4. Ask (round 2: the facts)

`AskUserQuestion` with these four questions in one call; every question offers the stack proposal and the repository evidence as separate options (e.g. the Makefile target `make verify`, the `package.json` script `npm run verify`, the CI `run:` line), and the user may pick `Other` to type a value:

1. "Complete verification command?" → `CLAUDE_ISSUE_VERIFY_CMD`.
2. "Focused test command syntax (one class/file/test)?" → `CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX`.
3. "Source roots and source file extensions?" → `CLAUDE_ISSUE_SOURCE_ROOTS` and `CLAUDE_ISSUE_SOURCE_EXT`, shown together as `roots: src docs scripts | ext: java kt`; offer the proposal, the directories that actually exist in the root, and `Other`.
4. "Build-output directories agents must never read?" → `CLAUDE_ISSUE_IGNORE_DIRS`.

`CLAUDE_ISSUE_BUILD_PATTERN` and `CLAUDE_ISSUE_SIGNAL_PATTERN` are regular expressions; take them from the stack proposal and, when the user chose a verify command that the build pattern does not match (test with `grep -Eq`), extend the pattern with the command's first word. For an unknown stack ask for both as free text with one example each.

Unattended verification (optional keys, asked in one more `AskUserQuestion` call; they are not part of the seven and never required). The `acceptance-verifier` runs in its own Herdr pane and must finish an attempt without any approval there:

5. "Dev server for browser checks of UI criteria?" (only when the repository has a frontend — a `package.json` with a `dev`, `start` or `serve` script, an `index.html`, or a web framework; otherwise skip it) → `CLAUDE_ISSUE_DEV_SERVER_CMD` and `CLAUDE_ISSUE_DEV_SERVER_URL`, shown together as `cmd: npm run dev -- --port 5173 | url: http://localhost:5173/`; offer the evidence, `None` (no dev server) and `Other`. `scripts/dev-server.sh` starts and stops it around every verification attempt, so the command must keep running in the foreground and the URL must answer once it is up.
6. "Commands the verifier may run without asking?" → `CLAUDE_ISSUE_VERIFIER_BASH_ALLOW`: `;`-separated permission prefixes for the focused tests and other read-only checks, e.g. `npx vitest run *;git diff *;git status *`; propose the focused test syntax with its test selector replaced by `*`. The complete verification command is always allowed and needs no entry.
7. "Name of the required CI check AUTO waits for?" → `CLAUDE_ISSUE_CI_CHECK`: the exact name of the GitHub check that `atomic-pr.sh wait-ci` waits for on the PR's exact HEAD before `gate` and `merge` in `mode=AUTO`. Offer the job names found in the `.github/workflows/*.yml` evidence of step 2 as options, plus `None` and `Other`; they are evidence only — the user must pick or type the name, the plugin never guesses a check name and never picks one on its own. `None` leaves `CLAUDE_ISSUE_CI_CHECK` unset (remote CI is then no authoritative gate, `wait-ci` does not wait and the verifier keeps running the full gate locally). A configured check switches the workflow to progressive verification: the verifier runs only the acceptance and focused checks and ends with `VERIFICATION: READY_FOR_CI` (`WORKFLOW_RESULT: READY_FOR_CI`), and the full gate runs once as this required PR-CI check; only its pass on the exact PR head is `FULL_GATE: PASS` and `WORKFLOW_RESULT: PASS`. So the named check must actually run the complete verification command. Only when a check name was given, ask in the same call for the optional `CLAUDE_ISSUE_CI_TIMEOUT_SECONDS` (positive integer, default 1800) and `CLAUDE_ISSUE_CI_POLL_SECONDS` (positive integer, default 30), offering the defaults; a key the user leaves at its default is not written. None of the three keys is required, and none is part of the seven.

8. "Parallel full gate?" → `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD`: an optional parallel variant of the complete verification command, which the verifier runs in local mode instead of `CLAUDE_ISSUE_VERIFY_CMD`. Offer the parallel proposal of step 3 only when `stack-proposals.sh parallel` printed one (for example `python -m pytest -n auto`, with the note that it needs pytest-xdist and a parallel-safe suite), `None` (the default: keeps the serial gate) and `Other`. The key is optional, never written without an answer and never guessed: without an explicit command the serial gate stays.

   In question 7, also ask for `CLAUDE_ISSUE_CI_WORKFLOW`, the workflow file name for the chosen check (for example `ci.yml`); offer the matching `.github/workflows/*.yml` file as evidence, plus `None` and `Other`, and let the user pick or type it. Write it to `env` only when provided; `None` removes an existing value. It is optional, but `ci-workflow.sh status|disable|enable` exits 3 without it, so the `ci_unavailable` fallback cannot continue. Explain that `ci-workflow.sh disable` and `atomic-pr.sh local-gate` require the opt-in `ci-fallback` permission.

## 5. Confirm

Show the seven resulting values, plus `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD` when the user gave one (otherwise `None`, serial gate), in a table and ask one `AskUserQuestion`: "Write this configuration?" with the options `Write it`, `Change a value` (then ask which one and loop back), and `Cancel`. Nothing is written before `Write it`.

## 6. Write

1. `.claude/settings.json`: create the directory and file if missing. Merge, never overwrite other keys: keep every existing top-level key and every existing `env` entry, including Claude Code keys such as `CLAUDE_CODE_USE_POWERSHELL_TOOL` (never add, change or remove it), set or replace the seven `CLAUDE_ISSUE_*` entries and the optional keys of step 4 that have a value (remove an optional key the user set to `None`; `CLAUDE_ISSUE_CI_CHECK`, `CLAUDE_ISSUE_CI_TIMEOUT_SECONDS` and `CLAUDE_ISSUE_CI_POLL_SECONDS` are written into `env` only when the user gave them). Escape backslashes and double quotes in the JSON strings (`\[` becomes `"\\["`). Keep two-space indentation. Read the file back and validate it with `python -c 'import json,sys; json.load(open(sys.argv[1]))' .claude/settings.json` or, when Python is unavailable, `node -e "JSON.parse(require('fs').readFileSync('.claude/settings.json','utf8'))"`; if neither exists, re-read the file with `Read` and check it visually.

   Apply the same optional-key rule to `CLAUDE_ISSUE_CI_WORKFLOW`: write the selected workflow file name into `env`, or remove the key when the user chose `None`.

   Apply it to `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD` as well: write the command the user gave into `env`, or remove the key when the user chose `None`; never write it without an answer. When `CLAUDE_ISSUE_BUILD_PATTERN` does not match the parallel command (test with `grep -Eq`), extend the pattern with the command's first word, so that the command runs through `run-quiet.sh` like the complete verification command.
2. `.gitignore`: append the line `.claude/worktrees/` when it is missing (it covers the workflow artifacts under `.claude/worktrees/workflow/` and the package worktrees) (exact-line match with `grep -Fxq`). Do not touch other lines.
3. `CLAUDE.md`: insert or replace the block between the markers `<!-- issue-workflow:verification -->` and `<!-- /issue-workflow:verification -->`; when the markers are missing, append the block at the end of the file (create `CLAUDE.md` when it does not exist). The block:

   ```markdown
   <!-- issue-workflow:verification -->
   ## Verification

   - Stack: <stack>
   - Complete verification command: `<CLAUDE_ISSUE_VERIFY_CMD>`
   - Focused test command: `<CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX>`
   - Source roots: <CLAUDE_ISSUE_SOURCE_ROOTS> (extensions: <CLAUDE_ISSUE_SOURCE_EXT>)
   - Never read build output: <CLAUDE_ISSUE_IGNORE_DIRS>
   - Parallel verification command: `<CLAUDE_ISSUE_VERIFY_PARALLEL_CMD>` (only when set; the verifier runs it instead of the complete verification command)
   - Dev server for browser verification: `<CLAUDE_ISSUE_DEV_SERVER_CMD>` at `<CLAUDE_ISSUE_DEV_SERVER_URL>` (only when set; started and stopped by `scripts/dev-server.sh`)
   - Workflow skills: `/issue-workflow:develop-issue [next|issue-number] [mode=APPROVE|mode=AUTO]`, `/issue-workflow:atomic-commits-and-open-PR <issue-number> [mode=APPROVE|mode=AUTO]`, `/issue-workflow:close-issue [issue-number] [pr-number]`, `/issue-workflow:github-issue-creator <to-do>`; runtime artifacts live under `.claude/worktrees/workflow/issue-<number>/` and worktrees under `.claude/worktrees/issue-<number>/` (both git-ignored).
   <!-- /issue-workflow:verification -->
   ```

## 6a. Permissions (also when already configured)

Setup is the mandatory finalization after the plugin install. The user-scoped `/plugin install` did not change this project, and a plugin cannot ship `permissions`. So this step offers the least-privilege rules of `permissions.md` (the inventory in the plugin root) for the project's committed `.claude/settings.json`. Nothing is written without approval.

1. Derive the focused-test prefix from `CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX`: the leading words up to, but not including, the test selector (for `./gradlew test --tests 'a.b.FooTest'` it is `./gradlew test --tests `; for `bash plugins/x/tests/test-foo.sh` it is `bash plugins/x/tests/`). Then run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/permissions.sh" plan .claude/settings.json --focused '<prefix>'`. It is read-only and prints one JSON line `{file,state,add,present,skippedDeny,skippedAsk,legacy}`.
2. Exit 65: the file is not valid JSON, or its `permissions` block is malformed. Report that, change nothing, and continue with step 8. Exit 64 naming `jq`: report the missing prerequisite, write nothing, and continue with step 8.
3. Show the result as a before/after diff: the rules to add, the rules already present, the rules skipped because the user listed them in `permissions.deny` or `permissions.ask` (deny and ask always win, and such a rule is never added), and `legacy` broader issue-workflow rules (for example an old `.../issue-workflow/*/scripts/*` rule). Legacy rules are only reported, never removed.
4. `AskUserQuestion` "Add these base permissions?" with the options `Add them` and `Skip`. In the same call, ask a second multi-select question, "Allow these high-risk actions without asking?". It lists each sensitive id with its risk, and none is preselected: `local-git` (`git add|commit|switch|merge`), `push-pr` (`atomic-pr.sh prepare`: commit, push, open the PR), `merge` (`atomic-pr.sh merge`), `close` (`close-issue.sh`: close the issue, delete the merged branch), `issue-create` (`gh issue create`).
   Also list `ci-fallback` (`atomic-pr.sh local-gate` runs the full verification command on the PR head; `ci-workflow.sh disable|enable` changes workflow state) as a sensitive id with no preselection.
5. On `Skip` with no sensitive id selected, write nothing. Otherwise run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/permissions.sh" apply .claude/settings.json --focused '<prefix>' --sensitive '<approved ids, comma-separated>'` with exactly the approved ids. When the user chose `Skip` for the base rules but selected sensitive ids, run `apply .claude/settings.json --no-base --sensitive '<ids>'` instead, so that only the approved ids are added. `apply` appends only missing rules to `permissions.allow` and keeps `env`, `allow`, `ask`, `deny`, `enabledPlugins`, `hooks` and every other key unchanged. It writes a backup `<file>.bak-<timestamp>` before a change. A rerun adds no duplicates (`"changed":false`, no write, no backup). Print the backup path and the result.
6. State explicitly:
   - the native install did not change the project;
   - `permissions.allow` (every claude role in the project and its worktrees) is not `CLAUDE_ISSUE_VERIFIER_BASH_ALLOW` (only the `acceptance-verifier`'s `--allowedTools`);
   - the rules take effect after a restart, and running Herdr agents keep the old rules until they are restarted;
   - `.claude/settings.json` must be committed so that worktrees read it;
   - Herdr profiles of another agent kind (for example Codex) need their own runtime grants and gate hook adapter;
   - only when step 1 found `CLAUDE_CODE_USE_POWERSHELL_TOOL`: the workflow scripts are bash scripts and must be run through the Bash tool. Every provisioned rule is a `Bash(...)` rule and every role gate matches `Bash`, so a `PowerShell` call of the same script matches no rule and prompts. The roles' tool lists hold no PowerShell tool, so their gates still apply.

Never write `Bash(*)`, a whole `scripts/*` rule, a `Write`/`Edit` rule or any bypass mode; `permissions.sh` contains none.

## 7. Report

Print the written paths, the seven values and the permission result of step 6a (rules added, backup path, or that nothing was written), the PowerShell note of step 6a when it applies, and state that the `env` block takes effect in a new session: the user must restart Claude Code (or start a new session in this directory) before `/issue-workflow:develop-issue` can run. Do not run any workflow skill yourself; continue with step 8.

## 8. Herdr runtime check (read-only)

`/issue-workflow:develop-issue` and `/issue-workflow:close-issue` run every one of their roles as a [Herdr](https://herdr.dev) agent, each on the runtime its own Herdr profile resolves (the roles of one workflow may therefore run on different agent kinds); Herdr is a runtime dependency, not a configuration value, so this skill never writes anything for it and never installs or starts it. After the report (also when the configuration was already complete), run one Bash call: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr.sh" probe`, and print its one JSON line `{"bin","version","jq","server","profiles"}` next to the exit code, the `profiles` object `{plugin,installed,enabled,root,config,protocol}` included. Tell the user what is missing:

- exit 64 naming the binary: install Herdr 0.9.1 or later and put `herdr` on the PATH of the Claude Code session, or set `CLAUDE_ISSUE_HERDR_BIN` to the executable (session environment or the `env` block of `.claude/settings.json`; never a hard-coded install path in the plugin);
- exit 64 naming `jq`: install `jq` and put it on the PATH (hard prerequisite of the Herdr scripts; the pre-existing scripts and hooks stay jq-free);
- exit 70: the binary did not answer `--version` — it is not a Herdr binary;
- `"server":false`: no Herdr server runs for this session — start Claude Code inside a Herdr pane, or start a named server (`herdr --session <name> server`) and set `CLAUDE_ISSUE_HERDR_SESSION=<name>`;
- `"profiles":{"installed":false}` or `"enabled":false`: the Herdr plugin `issue-workflow.profiles` — the only resolver of a role's agent kind, model and execution mode — is not linked or is disabled, so `develop-issue` stops before the first agent with exit 64 `profile_capability_missing`. This skill never links or configures it; show the user the commands and let them run them:

  ```
  herdr plugin link <absolute path of herdr-plugins/issue-workflow-profiles>
  herdr plugin config-dir issue-workflow.profiles       # the directory profiles.ini belongs in
  bash <plugin root>/bin/profiles.sh doctor             # or: herdr plugin action invoke issue-workflow.profiles doctor
  ```

  When a role that declares mechanical gates (`bash "${CLAUDE_PLUGIN_ROOT}/scripts/roles.sh" gates <role>` lists them: `issue-implementer` and `issue-planner` today) resolves to an agent kind other than `claude`, say so and name the three steps the machine owner has to take before `develop-issue` will start it — install that kind's gate hook adapter from `herdr-plugins/issue-workflow-profiles/adapters/<kind>/hooks.json` into the runtime's own hook configuration with the absolute plugin root substituted, trust those hooks once in that runtime, then add `gates = hooks` to the role's `[profile]` section as the assertion that both happened. Until then the start is refused with exit 64 `gates_unenforceable`, which is correct: the workflow never runs a gated role unguarded, and it never passes a permission bypass or a hook-trust bypass to work around it. Do not install, edit or trust anything for the user here — this skill stays read-only about the runtime.

  The grammar of `profiles.ini` (one `[profile <role>]` section per role with `kind`, `model`, `mode`, `args`, `gates`, `fallback` and `exhausted`, plus `[dialog <kind>]` with `approve`/`reject`/`cancel`) and a worked example are in the plugin's own `README.md` under `herdr-plugins/issue-workflow-profiles/`; `fallback` and `exhausted` belong together, because the workflow starts a fallback profile only after the pane matched that profile's `exhausted` pattern, and `doctor` validates the whole file. Suggest `busy = · [0-9]+ shells? ·|[0-9]+ shells? still running` for every `kind = claude` profile: an `idle`/`done` agent whose pane bottom matches `busy` (a background shell still runs) is reported `working`, never `settled`. The old pattern matched `Ran 1 shell command`. For long test suites suggest raising `BASH_DEFAULT_TIMEOUT_MS` / `BASH_MAX_TIMEOUT_MS` (defaults 120 s / 600 s) above the suite's duration in the `env` block of `~/.claude/settings.json` or the project's `.claude/settings.json` — `env` is not a profile key, Herdr cannot pass it to an agent.

Optional runtime knobs (session environment or the same `env` block; none is required): `CLAUDE_ISSUE_HERDR_SESSION`, `CLAUDE_ISSUE_HERDR_TRUST_REPOSITORY`, `CLAUDE_ISSUE_HERDR_PERMISSION_MODE` (`acceptEdits`; the `--permission-mode` of the Claude adapter only, and a permission bypass is never passed), `CLAUDE_ISSUE_HERDR_START_TIMEOUT_MS`, `CLAUDE_ISSUE_HERDR_SHELL_READY_MS` (15000; the bound of `start`'s retry while the new pane's shell is not at its prompt, 0 disables), `CLAUDE_ISSUE_HERDR_PROMPT_WAIT_MS`, `CLAUDE_ISSUE_HERDR_WAIT_MS` (120000), `CLAUDE_ISSUE_HERDR_MAX_WAIT_ROUNDS` (15), `CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS` (15000; the grace of `wait` for a missing report), `CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS`, `CLAUDE_ISSUE_HERDR_BUSY_POLL_MS` (5000; the poll interval of `wait` while the `busy` pattern matches), `CLAUDE_ISSUE_HERDR_BUSY_LINES` (10; the pane lines matched against `busy`). The README of the plugin lists their defaults. These knobs describe the runtime, never the work: which work an agent does is its logical role (`bash "${CLAUDE_PLUGIN_ROOT}/scripts/roles.sh" list`, passed per start as `--role <role>`), and the plugin carries no list of providers, models or execution modes and no mapping from a role to one — that resolution belongs to Herdr, so a new provider or model is configured there and never in this plugin. Which agent kind, model and execution mode a role runs on is therefore a `[profile <role>]` section of the `profiles.ini` above and nothing this skill writes; nothing here is a fallback for it, and a role that Herdr resolves no `[profile]` section for stops the workflow instead of starting on a guessed runtime. Remind the user to commit `.claude/settings.json`: the implementer's process reads it from the worktree it runs in, and an unconfigured worktree fails closed (every build command is blocked with exit 64).

A failing probe is the failure domain "Herdr unavailable", which `develop-issue` reports apart from the configuration gate; the workflow has no fallback to subagent implementers. When the user later asks what a failure of the workflow means, use the exit codes of the plugin scripts:

| Domain | Where | Exit codes |
|---|---|---|
| workflow / configuration / policy rejection | `config.sh`, `work-packages.sh`, usage of every `herdr-*.sh` | 64 (unconfigured, usage), 2 (precondition), 3 (invalid manifest), 7 (dirty owned paths) |
| Herdr unavailable / runtime failure | `herdr.sh` | 64 (binary or `jq` missing), 1 (Herdr error), 65 (malformed reply), 70 (unexpected exit), 2 (CLI syntax) |
| role runtime resolution | `herdr.sh profile`, `roles.sh profiles`, `herdr-agent.sh start` | 64 (`profile_capability_missing`: the plugin is not linked or disabled; `kind_override_removed`), 3 (`unknown_profile`, `no_fallback`), 4 (`invalid_profile`, `env_unsupported`, `config_missing`) |
| provider exhausted | `herdr-agent.sh start`, `prompt`, `wait`, `observe` | 11 (`exhausted`: the pane matched the profile's `exhausted` pattern; one `--fallback` start, then BLOCKED) |
| agent startup failure | `herdr-agent.sh start` | 4 (`agent_name_taken`), 5 (`startup_blocked`, `no_pane`, `stale_context`), 6 (`startup_timeout`, `shell_not_ready`) |
| agent blocked / interactive | `herdr-agent.sh prompt`, `wait`, `observe`, `answer` | 7 (`blocked`, visible dialog), 5 (`expectation_mismatch`, `not_interactive`) |
| prompt delivery ambiguity | `herdr-agent.sh prompt` | 8 (`ambiguous`), 9 (`duplicate_prompt`) |
| agent execution failure / exited | `herdr-agent.sh` | 10 (`agent_gone`, `exited`) |
| implementation not ready | `herdr-result.sh collect` | 3 (`MISSING`, `INCOMPLETE`, `AMBIGUOUS`), 7 (`BLOCKED`) |
| package / merge / finalize safety | `work-packages.sh` | 4 (exists), 5 (not ready), 6 (merge conflict), 7 (main working tree changes) |
| verifier failure | `acceptance-verifier` | none — `VERIFICATION: PASS`, `READY_FOR_CI` (only with `CLAUDE_ISSUE_CI_CHECK`), `FAIL` or `BLOCKED` |
