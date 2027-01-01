---
name: merge-implementation
description: Integrates the current integration branch (develop, else the default branch) into an issue's branch inside its worktree, resolves conflicts so that the intent of both sides is kept, and says which evidence has to be produced again. Use when the user asks to integrate or update an issue branch before its acceptance, for example "merge develop into issue 61" or "bring the issue branch up to date". Do not use to merge a pull request; that is atomic-commits-pr-merge-sync.
argument-hint: <issue-number>
---

# Integrate the integration branch into an issue branch

Issue: `$ARGUMENTS`. This is the integration stage of the factory loop (`software-factory:factory`), by hand for one issue. It runs before the acceptance, so that what is accepted is what will be merged.

The **integration branch** is the one the project instructions name, else `develop` if `origin/develop` exists, else the default branch. Below it is `<integration>`.

## 1. Look

Work in the issue's worktree (`.claude/worktrees/issue-<n>`), never in the main checkout.

```bash
git status --short
git fetch origin --prune
git log --oneline HEAD..origin/<integration>
```

Commit or keep what lies uncommitted first; a merge must not mix with unfinished edits. If `origin/<integration>` has nothing new, say so and stop: existing evidence stays valid.

## 2. Merge

```bash
git merge --no-edit origin/<integration>
```

Never rebase a pushed branch, never force push, never `git merge -X ours|theirs` over a whole merge, never `git checkout --ours|--theirs` without reading both sides.

For each conflict: read what each side wanted (`git log --merge -p -- <file>`), then write the version that keeps both intents. When the two intents exclude each other, the issue's acceptance criteria and the project's architecture decide; consult the `decision-resolver` subagent when they do not. Stage each resolved file and finish with `git commit --no-edit`.

## 3. Check

Run the project's build and tests for what the merge touched. A red result after the merge is fixed here, in the issue branch.

## 4. Say what is outdated

An acceptance proves one product state. After a merge that changed product files, every acceptance of the issue is outdated and has to be run again before the pull request is merged: `software-factory:e2e-acceptance-tests`, and `software-factory:ui-ux-quality` where the project has a `ux` block. Only a merge that changed nothing but issue files and acceptance records leaves the evidence valid.

Report: the commits that came in, each conflict with how it was resolved and why, the check results, and which evidence is now outdated.
