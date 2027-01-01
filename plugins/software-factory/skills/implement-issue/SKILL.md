---
name: implement-issue
description: Implements one issue, given by its number, in a separate git worktree - reads the spec, checks dependencies, builds it, verifies it and reports each acceptance criterion. Use when the user asks to implement an issue or ticket by number or spec file, for example "implement issue 61", "implement ISSUE-061" or "implement @specs/ISSUE-061.md". Do not use to write or refine issues.
argument-hint: <issue-number>
---

# Implement an issue in its own worktree

Issue: `$ARGUMENTS`. Accept `61`, `061`, `#61`, `ISSUE-061` or a path to the spec file. Without a number, ask for it and stop.

## 1. Find and read the issue

Look for a spec file in the repository first (`specs/ISSUE-061.md`, `docs/issues/…`, whatever the repository uses), then the tracker (`gh issue view 61`). If none exists, say so and stop.

Read the whole issue: goal, scope, non-goals, acceptance criteria, tests, dependencies. Read the project instructions (`CLAUDE.md`, `AGENTS.md`) as well; they win over this skill.

When `e2e/acceptance.json` has a `ux` block and the issue changes the user interface, also read the project's UX rules (`ux.rules`) and its design system before implementing.

Stop and report when the issue is already done, or when a dependency is not implemented in the base branch. A status of "in review" on a merged dependency counts as implemented.

## 2. Create the worktree

Never implement in the main checkout: it may hold other work.

```bash
git worktree list
git fetch origin
git worktree add .claude/worktrees/issue-061 -b feat/issue-061-<short-slug> origin/<default-branch>
```

- If a worktree or branch for this issue already exists, look at what is in it and continue there. Do not delete or reset it.
- Follow the repository's own naming for worktrees and branches if it differs.
- Make sure the worktree folder is ignored by git.
- If the spec file is not committed, copy it into the worktree.
- From here on, read and write only inside the worktree. Untracked files such as `.env` and `node_modules` are not there; install dependencies when a check needs them.

## 3. Implement

- Build what the scope and the acceptance criteria ask for, and nothing from the non-goals.
- Find the code that already does part of the job and reuse it.
- Where the issue leaves something open, pick the simplest reading and name it in the report. Ask only if the choices would lead to clearly different results.
- With a `ux` block, build user interface from the components and design tokens the project already has, and keep its UX rules.
- Write the tests the issue asks for, within the project's test rules.
- Update the documentation the issue names.

## 4. Verify

Run every command the issue and the project instructions name, inside the worktree. Fix what fails. Quote the real result; a skipped or impossible check is reported as such, not as passed.

When the issue changes the user interface and `e2e/acceptance.json` has a `ux` block, also run each of its `ux.commands`. An exit code other than 0 is a violation to fix. The full review is `software-factory:ui-ux-quality`, after the E2E run.

A run that costs money, needs credentials or sends data to an outside service: do it only when the issue asks for it and the credentials are already set up for this purpose. Otherwise say exactly which command the user has to run.

## 5. Finish

- Set the issue status the way the project says (often "in review", not "done"). Tick checkboxes only if the project lets the implementer do that.
- Commit only if the user asked for it. Never push or open a pull request without being asked.
- Keep the worktree.

Report: the worktree path and branch, what was built, each acceptance criterion with how it was checked or why it is still open, and the decisions you made where the issue was silent.
