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

Ask the four required facts in one call (verification command, focused-test syntax, source roots and extensions, build-output directories), take the two patterns from the stack proposal, then the optional unattended-verification keys in one more call. Every question offers the proposal and the repository evidence; nothing is guessed.

Read when step 4 runs, a fresh or `--reconfigure` configuration (required before its questions): [references/stack-facts.md](references/stack-facts.md) <!-- load: configure -->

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

On every setup, also when already configured, offer the least-privilege rules of `permissions.md` and write them only through `permissions.sh` after the user's choice. Never write `Bash(*)`, a `Write`/`Edit` rule or any bypass mode.

Read when step 6a runs (required before any permission change): [references/permissions.md](references/permissions.md) <!-- load: always -->

## 7. Report

Print the written paths, the seven values and the permission result of step 6a (rules added, backup path, or that nothing was written), the PowerShell note of step 6a when it applies, and state that the `env` block takes effect in a new session: the user must restart Claude Code (or start a new session in this directory) before `/issue-workflow:develop-issue` can run. Do not run any workflow skill yourself; continue with step 8.

## 8. Herdr runtime check (read-only)

`/issue-workflow:develop-issue` and `/issue-workflow:close-issue` run every one of their roles as a [Herdr](https://herdr.dev) agent, each on the runtime its own Herdr profile resolves (the roles of one workflow may therefore run on different agent kinds); Herdr is a runtime dependency, not a configuration value, so this skill never writes anything for it and never installs or starts it. After the report (also when the configuration was already complete), run one Bash call: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr.sh" probe`, and print its one JSON line `{"bin","version","jq","server","profiles"}` next to the exit code, the `profiles` object `{plugin,installed,enabled,root,config,protocol}` included. Tell the user what is missing:

Read when the probe exits non-zero, reports `"server":false` or a profiles plugin that is not installed or enabled, or the user asks for the Herdr runtime knobs or exit-code domains: [references/herdr-runtime-check.md](references/herdr-runtime-check.md) <!-- load: blocked -->
