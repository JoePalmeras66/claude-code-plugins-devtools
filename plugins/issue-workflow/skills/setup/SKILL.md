---
name: setup
description: Configure the issue-workflow plugin for the current project by asking for its tech stack, verification entry point, focused-test syntax and source layout, then writing the explicit CLAUDE_ISSUE_* configuration into .claude/settings.json and a Verification section into CLAUDE.md. No values are assumed; run once per project and again with --reconfigure.
argument-hint: "[--reconfigure]"
disable-model-invocation: true
model: inherit
---

# Configure issue-workflow for this project

The plugin has no built-in tech-stack profile. Every project states its build system explicitly, and the scripts and hooks refuse to run until it does. This skill gathers the facts from the user with `AskUserQuestion`, proposes values derived from the repository as options, and writes only what the user chose.

Interpret `$ARGUMENTS`:

- empty: configure when not yet configured; otherwise report the current configuration and stop;
- `--reconfigure`: run the questions again and overwrite the previous values;
- anything else: stop and show the accepted syntax.

The configuration contract (all seven keys are required; `"${CLAUDE_PLUGIN_ROOT}/scripts/config.sh"` lists them):

| Key | Meaning |
|---|---|
| `CLAUDE_ISSUE_VERIFY_CMD` | the complete verification command of the project (the single gate the verifier runs) |
| `CLAUDE_ISSUE_BUILD_PATTERN` | extended regex of build/test commands that must run through `run-quiet.sh` (enforced by a hook) |
| `CLAUDE_ISSUE_SIGNAL_PATTERN` | extended regex of the log lines `run-quiet.sh` surfaces from build output |
| `CLAUDE_ISSUE_SOURCE_EXT` | space-separated source file extensions without dot (`outline.sh` and the inspection hook) |
| `CLAUDE_ISSUE_SOURCE_ROOTS` | space-separated directories that hold source, tests, docs and scripts |
| `CLAUDE_ISSUE_IGNORE_DIRS` | space-separated build-output directories agents never read |
| `CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX` | one example of a focused test command (single class, file or test) |

## 1. Current state

1. Read `.claude/settings.json` in the repository root if it exists (create nothing yet). Collect the `env` values of the seven keys.
2. If all seven are set and `--reconfigure` was not given: print them as a table, say that `/issue-workflow:setup --reconfigure` changes them, and stop.

## 2. Evidence from the repository (read-only)

Run one Bash call that checks, without failing on absence: `ls` of the root; `grep -E '^[a-zA-Z_-]+:' Makefile` (targets); presence of `build.gradle`, `build.gradle.kts`, `settings.gradle*`, `pom.xml`, `package.json` (print its `"scripts"` block with `grep -A 20 '"scripts"' package.json`), `pnpm-lock.yaml`, `pyproject.toml`, `setup.cfg`, `tox.ini`, `go.mod`, `Cargo.toml`, `*.sln`, `*.csproj`; `.github/workflows/*.yml` lines containing `run:`. Also run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/stack-proposals.sh" list`.

This is evidence for the options you offer, never a decision. Do not read source files.

## 3. Ask (round 1: the stack)

`AskUserQuestion` with one question: "Which build/test stack does this project use?" Offer at most four options: the stacks from `stack-proposals.sh list` whose evidence was found (put the strongest match first and mark it `(Recommended)` only when its build file exists), padded with the most common remaining stacks; the user can always answer `Other` with a free-text stack name. For `Other`, or a stack that `stack-proposals.sh` does not know, continue without proposals and ask for every value in round 2 as free text.

If a known stack was chosen, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/stack-proposals.sh" <stack>` and keep its `KEY=value` lines as the proposals.

## 4. Ask (round 2: the facts)

`AskUserQuestion` with these four questions in one call; every question offers the stack proposal and the repository evidence as separate options (e.g. the Makefile target `make verify`, the `package.json` script `npm run verify`, the CI `run:` line), and the user may pick `Other` to type a value:

1. "Complete verification command?" → `CLAUDE_ISSUE_VERIFY_CMD`.
2. "Focused test command syntax (one class/file/test)?" → `CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX`.
3. "Source roots and source file extensions?" → `CLAUDE_ISSUE_SOURCE_ROOTS` and `CLAUDE_ISSUE_SOURCE_EXT`, shown together as `roots: src docs scripts | ext: java kt`; offer the proposal, the directories that actually exist in the root, and `Other`.
4. "Build-output directories agents must never read?" → `CLAUDE_ISSUE_IGNORE_DIRS`.

`CLAUDE_ISSUE_BUILD_PATTERN` and `CLAUDE_ISSUE_SIGNAL_PATTERN` are regular expressions; take them from the stack proposal and, when the user chose a verify command that the build pattern does not match (test with `grep -Eq`), extend the pattern with the command's first word. For an unknown stack ask for both as free text with one example each.

## 5. Confirm

Show the seven resulting values in a table and ask one `AskUserQuestion`: "Write this configuration?" with the options `Write it`, `Change a value` (then ask which one and loop back), and `Cancel`. Nothing is written before `Write it`.

## 6. Write

1. `.claude/settings.json`: create the directory and file if missing. Merge, never overwrite other keys: keep every existing top-level key and every existing `env` entry, set or replace the seven `CLAUDE_ISSUE_*` entries. Escape backslashes and double quotes in the JSON strings (`\[` becomes `"\\["`). Keep two-space indentation. Read the file back and validate it with `python -c 'import json,sys; json.load(open(sys.argv[1]))' .claude/settings.json` or, when Python is unavailable, `node -e "JSON.parse(require('fs').readFileSync('.claude/settings.json','utf8'))"`; if neither exists, re-read the file with `Read` and check it visually.
2. `.gitignore`: append the lines `.claude/workflow/` and `.claude/worktrees/` when they are missing (exact-line match with `grep -Fxq`). Do not touch other lines.
3. `CLAUDE.md`: insert or replace the block between the markers `<!-- issue-workflow:verification -->` and `<!-- /issue-workflow:verification -->`; when the markers are missing, append the block at the end of the file (create `CLAUDE.md` when it does not exist). The block:

   ```markdown
   <!-- issue-workflow:verification -->
   ## Verification

   - Stack: <stack>
   - Complete verification command: `<CLAUDE_ISSUE_VERIFY_CMD>`
   - Focused test command: `<CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX>`
   - Source roots: <CLAUDE_ISSUE_SOURCE_ROOTS> (extensions: <CLAUDE_ISSUE_SOURCE_EXT>)
   - Never read build output: <CLAUDE_ISSUE_IGNORE_DIRS>
   - Workflow skills: `/issue-workflow:develop-issue [next|issue-number]`, `/issue-workflow:close-issue <issue-number> [pr-number]`, `/issue-workflow:github-issue-creator <to-do>`; runtime artifacts live under `.claude/workflow/issue-<number>/` and worktrees under `.claude/worktrees/issue-<number>/` (both git-ignored).
   <!-- /issue-workflow:verification -->
   ```

## 7. Report

Print the written paths and the seven values, and state that the `env` block takes effect in a new session: the user must restart Claude Code (or start a new session in this directory) before `/issue-workflow:develop-issue` can run. Do not run any workflow skill yourself.
