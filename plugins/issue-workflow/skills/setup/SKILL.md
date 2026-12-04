---
name: setup
description: Configures the issue-workflow plugin for the current project by asking for its stack, verification command, focused-test syntax and source layout, then writes the CLAUDE_ISSUE_* settings and a CLAUDE.md Verification section and probes the Herdr runtime. Use when issue-workflow is first used in a project, its scripts refuse to run for missing CLAUDE_ISSUE_* configuration, or with --reconfigure.
argument-hint: "[--reconfigure]"
disable-model-invocation: true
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
| `CLAUDE_ISSUE_INTEGRATION_BRANCH` | optional integration branch issue PRs target (e.g. `develop`); set = branch-aware merge policy: issue PRs merge on local selective/acceptance evidence without CI |
| `CLAUDE_ISSUE_RELEASE_BRANCH` | release branch, required with the policy (e.g. `master`), never inferred from the default branch; only the integration branch merges into it |
| `CLAUDE_ISSUE_RELEASE_CI_CHECK` | optional exact name of the required release check (e.g. `required`) `atomic-pr.sh release-gate` requires green on the release PR head; never guessed |
| `CLAUDE_ISSUE_SYNC_BRANCHES` | optional space-separated branch names `close-issue.sh` fast-forwards to the merged base after a merge (origin first, then local), reported as `syncBranches`; unset = nothing changes |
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

7a. "Integration branch for issue PRs?" → `CLAUDE_ISSUE_INTEGRATION_BRANCH` (optional, e.g. `develop`; leave unset to keep the single-branch flow) and, when set, `CLAUDE_ISSUE_RELEASE_BRANCH` (required with the policy, e.g. `master`; never inferred from the default branch, so always ask for it explicitly) and `CLAUDE_ISSUE_RELEASE_CI_CHECK` (the exact release check name, e.g. `required`; offer the `.github/workflows` job names as evidence only). Point the user to branch protection on the release branch (require the check `required`) and to the repository variable `ISSUE_WORKFLOW_INTEGRATION_BRANCH`, and verify with `ci-workflow.sh scope` that the CI workflow is release-only. Follow-up: "Branches to fast-forward after a merge?" → `CLAUDE_ISSUE_SYNC_BRANCHES` (optional, space-separated; never written without an answer, never guessed). A ruleset that refuses the push shows as status `push-rejected` in `syncBranches`; the close itself still succeeds.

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
   - Workflow skills: `/issue-workflow:develop-issue [next|issue-number] [mode=APPROVE|mode=AUTO]`, `/issue-workflow:atomic-commits-and-open-pr <issue-number> [mode=APPROVE|mode=AUTO]`, `/issue-workflow:close-issue [issue-number] [pr-number]`, `/issue-workflow:github-issue-creator <to-do>`; runtime artifacts live under `.claude/worktrees/workflow/issue-<number>/` and worktrees under `.claude/worktrees/issue-<number>/` (both git-ignored).
   <!-- /issue-workflow:verification -->
   ```

## 6a. Permissions (also when already configured)

Step 6a offers the least-privilege rules of `permissions.md` through `permissions.sh`, shows them as a before/after diff and writes them only after the user confirms; deny and ask rules always win. Never write `Bash(*)`, a whole `scripts/*` rule, a `Write`/`Edit` rule or any bypass mode.
Read when you reach step 6a, before the first `permissions.sh` call: [references/permissions.md](references/permissions.md)

## 7. Report

Print the written paths, the seven values and the permission result of step 6a (rules added, backup path, or that nothing was written), the PowerShell note of step 6a when it applies, and state that the `env` block takes effect in a new session: the user must restart Claude Code (or start a new session in this directory) before `/issue-workflow:develop-issue` can run. Do not run any workflow skill yourself; continue with step 8.

## 8. Herdr runtime check (read-only)

Step 8 is read-only: it probes the Herdr binary, server and the `issue-workflow.profiles` plugin and reports each missing piece with its fix.
Optional runtime knobs (session environment or the same `env` block; none is required): `CLAUDE_ISSUE_HERDR_SESSION`, `CLAUDE_ISSUE_HERDR_BIN`, `CLAUDE_ISSUE_HERDR_TRUST_REPOSITORY`, `CLAUDE_ISSUE_HERDR_PERMISSION_MODE`, `CLAUDE_ISSUE_HERDR_START_TIMEOUT_MS`, `CLAUDE_ISSUE_HERDR_SHELL_READY_MS`, `CLAUDE_ISSUE_HERDR_PROMPT_WAIT_MS`, `CLAUDE_ISSUE_HERDR_WAIT_MS`, `CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS`, `CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS`, `CLAUDE_ISSUE_HERDR_BUSY_POLL_MS`, `CLAUDE_ISSUE_HERDR_BUSY_LINES`, `CLAUDE_ISSUE_HERDR_REMOTE_BIN`, `CLAUDE_ISSUE_HERDR_REMOTE_TIMEOUT_S` (15; timeout in seconds of the `herdr-remote.sh` probes), `CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS` (readable file of exact `<operation> <session>` lines authorizing `herdr-gateway.sh` actions; unset denies actions), `CLAUDE_ISSUE_HERDR_STREAM_BUFFER`, `CLAUDE_ISSUE_HERDR_STREAM_DIR`, `CLAUDE_ISSUE_HERDR_STREAM_GATEWAY`, `CLAUDE_ISSUE_HERDR_ACCESS_DIR` (host state of `herdr-access.sh`/`herdr-host.sh`, default `~/.claude/herdr-access`), `CLAUDE_ISSUE_HERDR_ACCESS_LOCK_SECONDS` (30; age from which an ownerless access-state lock may be broken).
Read when you reach step 8, before the first Herdr probe: [references/herdr-runtime-check.md](references/herdr-runtime-check.md)
