---
name: develop-issue
description: Run the guarded end-to-end workflow for one GitHub issue: select, plan, split into work packages, implement them in parallel git worktrees, independently verify, and fix/re-verify until all gates pass.
argument-hint: "[next|issue-number]"
disable-model-invocation: true
model: inherit
---

# Develop one GitHub issue

Interpret `$ARGUMENTS` as follows:

- empty or `next`: select the open issue with the smallest issue number;
- a positive integer: select exactly that open issue;
- anything else: stop and show the accepted syntax.

You are the workflow orchestrator. Subagents never orchestrate other subagents. Invoke only one workflow agent at a time and wait for its completed result before continuing, regardless of whether Claude Code displays it as a foreground task or a background/fork task. The single exception is step 4b: the `issue-implementer` agents of one work-package batch are started together in one message and run concurrently; wait for every agent of the batch to complete before continuing.

Keep agent results out of your own context: every agent writes its full report under `.claude/workflow/issue-<number>/` and returns at most ten lines. Pass file paths to agents, never file contents, diffs, or test logs. Never read report, spec, or plan files into your own context after they were written; when the user wants details, name the path.

## 0. Configuration gate

The plugin has no built-in tech-stack profile. Run one Bash call: `source "${CLAUDE_PLUGIN_ROOT}/scripts/config.sh" && require_all_config && echo configured`. When it exits 64, stop and tell the user to run `/issue-workflow:setup` (and restart the session afterwards); never run the setup yourself and never continue with guessed values. When it prints `configured`, also make sure `.gitignore` contains the exact lines `.claude/workflow/` and `.claude/worktrees/` (append the missing ones; this is the only file you edit before the plan gate).

## 1. Select

Delegate to `issue-selector` with the normalized selector. Stop on `ISSUE_SELECTION: BLOCKED`. Save the returned `ISSUE_JSON` unchanged to `.claude/workflow/issue-<number>/issue.json`; every later agent receives this path, never the JSON itself. Treat the file as immutable requirements data.

## 2. Plan gate

Remove a leftover `plan.md` and `logs/planner/` under `.claude/workflow/issue-<number>/` from earlier runs. Delegate to `issue-planner` with exactly: `REPO: <main repository path>`, `ISSUE: <number>`, `ISSUE_JSON: <absolute path of issue.json>`, `PLAN: <repo>/.claude/workflow/issue-<number>/plan.md`. The planner writes `plan.md` itself, section by section, and returns at most ten lines. Stop on `PLAN_STATUS: BLOCKED` and ask only the smallest necessary user question.

Interrupted planner: a result without a `PLAN_STATUS:` line (the agent hit its turn limit) is interrupted, not failed. Never resume that agent; its context is what ran out. Set `max_continuations` from `CLAUDE_ISSUE_MAX_CONTINUATIONS`, defaulting to `2`; if the value is not a positive integer, stop and report the invalid configuration. Start a fresh `issue-planner` with exactly the same inputs plus `CONTINUE: yes`, once per interruption and at most `max_continuations` times. When the limit is reached, stop with the blocker `planner turn budget exhausted after <n> continuations` and the plan path. Before presenting a plan, check it without reading it: `grep -c '^## Progress' <plan>` must print `0` and `grep -q '^PLAN_STATUS: READY$' <plan>` must succeed; otherwise treat the planner as interrupted.

Present the planner's returned lines and the path of `plan.md` to the user and obtain approval before source changes; the user reads the plan in the editor, and details are named by path, never read into this context. A user's explicit request to run this workflow autonomously counts as plan approval only when they also supplied an explicit issue number; automatic `next` selection still requires confirmation of the selected issue and plan.

## 3. Split into work packages

After approval, create or switch to a dedicated branch named `issue/<number>-<short-slug>` unless already on an appropriate issue branch. Do not overwrite unrelated changes. Remove leftovers of earlier runs under `.claude/workflow/issue-<number>/`: `packages.ini`, `packages/`, `reports/`, `logs/` except `logs/planner/`, and `merge-*.md`.

Set `max_parallel_implementers` from `CLAUDE_ISSUE_MAX_PARALLEL_IMPLEMENTERS`, defaulting to `5`. If the value is not a positive integer, stop and report the invalid configuration. If it is `1`, skip the split and use single mode.

Otherwise delegate to `work-package-planner` with the issue number, the absolute paths of `plan.md` and `issue.json`, and the current HEAD. It writes `.claude/workflow/issue-<number>/packages.ini` and one spec per package under `.claude/workflow/issue-<number>/packages/wp-<id>.md`. Stop on `WORK PACKAGES: BLOCKED`.

Run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/work-packages.sh" waves <number>` and keep its JSON output; it is the only source of package ids, owned paths, test commands, spec paths, and wave order for the rest of the run.

- Exit 3: the manifest is invalid; stop and show the script's message.
- Exit 7: uncommitted changes in the main working tree touch owned paths (`dirtyOwnedPaths`); ask the user how to proceed, then rerun `waves`.
- `"mode":"single"`: use single mode.
- `"mode":"parallel"`: show the user one line per package (id, wave, number of owned paths, test command) and continue in parallel mode without a further approval gate.

## 4. Implement

### 4a. Single mode

Delegate to `issue-implementer` with `MODE: single`, `REPO: <main repository path>`, the absolute paths of `issue.json` and `plan.md`, `REPORT: <repo>/.claude/workflow/issue-<number>/reports/single.md`, the current branch and `git status --short`. Stop on `IMPLEMENTATION_STATUS: BLOCKED`. An interrupted implementer (see 4b step 3) is continued the same way with `CONTINUE: yes`.

### 4b. Parallel mode

Process the `waves` array in order; wave `k` is 1-based. For each wave:

1. Create the worktrees with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/work-packages.sh" create <number> <base-ref> <id>...`, where `<base-ref>` is `HEAD` for wave 1 and `issue/<number>-integration` for later waves. Record the returned branches and paths; make the paths absolute by prefixing the repository root.
2. Run the wave in batches of at most `max_parallel_implementers` packages. Start all `issue-implementer` agents of a batch in one message, each with exactly: `MODE: package`, `REPO: <main repository path>`, `ISSUE: <number>`, `PACKAGE: <id>`, `SPEC: <absolute spec path>`, `WORKTREE: <absolute worktree path>`, `BRANCH: issue/<number>-wp-<id>`, `BASE: <base-ref>`, `TEST: <test command>`, `REPORT: <repo>/.claude/workflow/issue-<number>/reports/wp-<id>.md`. Do not pass the issue JSON, the plan, or other packages' details. Wait for the whole batch, then start the next batch.
3. Interrupted implementers: a result without an `IMPLEMENTATION_STATUS:` line (the agent hit its turn limit) is interrupted, not failed. Never resume that agent; its context is what ran out. Set `max_continuations` from `CLAUDE_ISSUE_MAX_CONTINUATIONS`, defaulting to `2`; if the value is not a positive integer, stop and report the invalid configuration. Start a fresh `issue-implementer` with exactly the same inputs plus `CONTINUE: yes`, once per interruption and at most `max_continuations` times per package, as its own batch before the merger. When the limit is reached, treat the package as `IMPLEMENTATION_STATUS: BLOCKED` with the blocker `turn budget exhausted after <n> continuations`.
4. On any `IMPLEMENTATION_STATUS: BLOCKED`, stop: leave the worktrees for inspection, show the report path, `bash "${CLAUDE_PLUGIN_ROOT}/scripts/work-packages.sh" status <number>` and the cleanup command `bash "${CLAUDE_PLUGIN_ROOT}/scripts/work-packages.sh" cleanup <number> --force`.
5. Delegate to `implementation-merger` with `ISSUE: <number>`, the absolute paths of `issue.json` and `plan.md`, the main repository path, the issue branch, `BASE_REF: <base-ref>`, `WAVE: <k>`, `PACKAGES: <ids of this wave in manifest order>`, `REPORTS: <repo>/.claude/workflow/issue-<number>/reports/`, `REPORT: <repo>/.claude/workflow/issue-<number>/merge-<k>.md`, and `FINALIZE: yes` for the last wave, otherwise `FINALIZE: no`. Stop on `MERGE_STATUS: BLOCKED`.

After `MERGE_STATUS: READY_FOR_VERIFICATION` the integrated result is staged and uncommitted on the issue branch and `git worktree list` shows only the main working tree.

### 4c. Blocked or interactive implementer (Herdr path)

Applies to implementers that run as Herdr agents through `scripts/herdr-agent.sh` (prompt, wait and observe report the agent's lifecycle; the cutover of 4a/4b onto that path is ISSUE-009). A dialog is a decision of the user, never yours:

1. When `herdr-agent.sh prompt|wait|observe` exits 7 (outcome `blocked`) or reports `unresolved` (a dialog such as a permission prompt, `[y/n]`, `Press Enter` or a numbered menu is visible while the agent is not `blocked`), stop that context. Never treat an idle agent with a visible dialog as complete, never resend the prompt, and never send a key on your own.
2. Show the user the path `.claude/workflow/issue-<number>/herdr/<ctx>.output.txt` (written by `observe`) and the `tail` lines of the observe output; do not read the whole file into your context.
3. Ask with AskUserQuestion, offering exactly `approve`, `reject`, `cancel` and `inspect` (inspect: the user looks at the pane themselves, then you run `observe` again and ask again).
4. Only after an explicit user choice run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" answer <number> <ctx> --decision <choice> --expect "<the dialog text the user saw>"`. It sends one key and re-reads the agent; exit 5 (`expectation_mismatch`, `not_interactive`) means the screen changed — observe and ask again; exit 7 means the agent still waits — ask again. Never loop `answer` automatically and never answer on the user's behalf.
5. On `cancel`, or when the user does not decide, proceed like `IMPLEMENTATION_STATUS: BLOCKED` (step 4b.4): close the Herdr contexts with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" cleanup <number>`, leave the worktrees for inspection and report the blocker; do not continue to the merger.

### 4d. Collecting implementer results (Herdr path)

Applies to implementers that run as Herdr agents (cutover in ISSUE-009). A settled agent is not a result: idle or done never proves correctness, and nothing the agent printed in its pane is a status. The status of an implementation comes from evidence only — the `IMPLEMENTATION_STATUS:` line of the report file and the git state of the worktree — through one Bash call per context after the lifecycle wait settled:

`bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-result.sh" collect <number> <ctx> --report <absolute report path> [--base <base-ref>]` (pass the package's `<base-ref>` of step 4b.1 as `--base`). Read only its exit code and the `status` of its one JSON line; the full evidence is in `.claude/workflow/issue-<number>/herdr/<ctx>.result.json` and the agent's pane text in `.claude/workflow/issue-<number>/logs/<ctx>/herdr-agent.txt` — name those paths, never read them.

1. Exit 0 (`READY_FOR_MERGE` in package mode, `READY_FOR_VERIFICATION` in single mode): continue exactly as today with the report path — the merger for packages (step 4b.5), the verifier for single mode (step 5).
2. Exit 3 with `MISSING` or `INCOMPLETE` (no report, uncommitted package work, no commits, wrong branch): the implementer was cut off. This counts as one continuation of `max_continuations` (`CLAUDE_ISSUE_MAX_CONTINUATIONS`, step 4b.3): close that context, open it again and start a fresh agent with exactly the same inputs plus `CONTINUE: yes`. At the limit, treat the package as `IMPLEMENTATION_STATUS: BLOCKED` with the blocker `turn budget exhausted after <n> continuations`.
3. Exit 3 with `AMBIGUOUS` (malformed report, or an unresolved prompt delivery): run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" observe <number> <ctx>` first; a dialog goes to step 4c, otherwise collect again and continue as in 2 or stop with the result path as the blocker.
4. Exit 7 (`BLOCKED`: the report says so, or the user cancelled a dialog): step 4b.4 and the cleanup of step 4c.5.
5. `evidence.herdrError` in the result is a Herdr runtime failure (server not running, agent unreachable); report it as such next to the collected status. It is never a verifier verdict, and a later `VERIFICATION: FAIL` is never a Herdr failure: the two are diagnosed and reported separately.

The verifier/fixer loop (steps 5 and 6) is unchanged and remains the only PASS authority; a collected `READY_*` status only decides that there is something to verify.

## 5. Verify independently

Delegate to `acceptance-verifier` with the absolute paths of `issue.json`, `plan.md`, the last implementation report (`reports/single.md` or `merge-<last>.md`), and `REPORT: <repo>/.claude/workflow/issue-<number>/verification-<attempt>.md`. The verifier computes `git diff HEAD` and `git status --short` itself; do not pass diffs.

- On `VERIFICATION: PASS`, go to Completion.
- On `VERIFICATION: BLOCKED`, stop and report the blocker and the report path without claiming completion.
- On `VERIFICATION: FAIL`, enter the fix loop.

## 6. Fix and re-verify

Set `max_fix_attempts` from `CLAUDE_ISSUE_MAX_FIX_ATTEMPTS`, defaulting to `5`. If the value is not a positive integer, stop and report the invalid configuration. For each attempt:

1. Delegate to `implementation-fixer` with the absolute paths of `issue.json`, `plan.md`, the latest verification report, and `REPORT: <repo>/.claude/workflow/issue-<number>/fix-<attempt>.md`. The fixer works in the main working tree and computes the current diff itself.
2. Stop on `FIX_STATUS: BLOCKED`.
3. Delegate again to a fresh `acceptance-verifier` context with the next attempt number.
4. Exit only on `VERIFICATION: PASS`; continue on `FAIL` until the limit.

At the limit, stop with the remaining failures from the verifier's short return and the report paths. Never call the work complete.

## Completion

Only after `VERIFICATION: PASS`:

1. Show the issue number, `git diff HEAD --stat`, the verifier's summary lines, the paths of `plan.md` and the final verification report, and in parallel mode `packages.ini`, the number of packages and waves, and the merge report paths.
2. Show `git status --short`, the current branch, and confirm `git worktree list` shows only the main working tree.
3. Do not close the issue, push, commit, or create/merge a pull request unless the user explicitly asks.
4. State exactly: `WORKFLOW_RESULT: PASS`.
