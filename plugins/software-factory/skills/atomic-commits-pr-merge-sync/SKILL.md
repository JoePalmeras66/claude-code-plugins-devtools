---
name: atomic-commits-pr-merge-sync
description: Ships finished work into the integration branch (develop, else the default branch) - atomic commits, push, open a pull request, merge it, then sync the local and remote branch. Use when the user asks for the whole chain, for example "atomic commits, push, PR, merge, sync", "ship this" or "get this into develop/main". Do not use when the user only asks to commit, only to push or only to open a PR, because this skill merges.
---

# Atomic commits, PR, merge, sync

Asking for this skill is the permission to commit, push, open the PR and merge it into the target branch. It is not permission to force push, rewrite pushed history, delete branches or get around a branch protection (`gh pr merge --admin`). If one of those seems necessary, stop and ask.

## 1. Look before staging

The **target branch** is the one the user names, else the one the project instructions name, else `develop` if `origin/develop` exists, else the default branch (`git symbolic-ref --short refs/remotes/origin/HEAD`). Below it is `<target>`.

```bash
git status --short
git diff && git diff --cached
git fetch origin --prune
git log --oneline origin/<target>..HEAD
git worktree list
```

Decide which changes belong to the work being shipped. The checkout often holds files that are someone else's: untracked folders, local experiments, changes from another task. Leave them where they are and name them in the final report. Never use `git add -A` or `git add .`.

Do not commit secrets or local output (`.env`, keys, certificates, build and test output). If nothing is left to commit and the branch has no commits beyond `origin/<target>`, say so and stop.

## 2. Branch

Never commit straight to `<target>`. On `<target>`, create a branch first; uncommitted changes and unpushed commits come along:

```bash
git switch -c <type>/<short-topic>
```

`<type>` is `feat`, `fix`, `docs`, `test`, `refactor` or `chore`. Follow the repository's branch naming if it differs, for example with an issue number (`feat/issue-030-reply-drafts`). If a feature branch is already checked out, possibly in a worktree, stay on it and run the git commands there. If its PR is already merged, start a new branch.

## 3. Verify

Run the checks the project names for the parts that changed (`AGENTS.md`, `CLAUDE.md`, README, CI workflows, or the scripts in `package.json`, `Cargo.toml` and the like), before committing, so that a failure is fixed before it reaches a PR. Follow project rules about issue status or checklists too. If the project names no checks, say so in the PR.

Changes to specs or docs alone need no run. If a check fails, stop and report the output; do not merge around it. A check that already passed in this session on exactly this code need not run again, but say that in the PR.

**UI/UX release.** Only when `e2e/acceptance.json` has a `ux` block:

```bash
node "${CLAUDE_SKILL_DIR}/../ui-ux-quality/scripts/ux.mjs" status
```

Exit code 0 releases the current product state. Otherwise the result is missing, outdated or `rejected`: do not merge. Report the reasons and name `software-factory:ui-ux-quality`, which also records that a change without user interface needs no review. Put everything it lists under `review` into the PR's **Open** section; it does not block.

## 4. Atomic commits

One commit is one reason to change, and the tree should build after each of them. Order them so that a commit only depends on earlier ones, for example backend, then frontend, then emulator and E2E test, then docs.

- Stage by path. When one file holds two reasons, write the wanted hunks to a patch file and apply it with `git apply --cached`; `git add -p` is interactive and does not work here.
- Check `git diff --cached --stat` before each commit.
- Message: follow the style and language `git log` shows, including issue references. Without a clear style, use `type(scope): subject`. Add a body only when the reason is not obvious from the subject.
- End each message with the attribution lines the session asks for.

## 5. Push and open the PR

```bash
git push -u origin HEAD
gh pr list --head "$(git branch --show-current)" --state open
gh pr create --base <target> --title "<type>: <what changes>" --body-file <file>
```

Reuse an open PR for the branch instead of creating a second one. Write the body to a file in the scratchpad, with these sections:

- **Summary**: what changes and why.
- **Before deploying**: migrations, new permissions or settings. Leave it out if there is nothing.
- **Verification**: the commands that ran, with their results. List only what really ran.
- **Open**: what was not checked or not done.

End with the attribution line the session asks for.

## 6. Merge

```bash
gh pr view <nr> --json mergeable,mergeStateStatus
gh pr checks <nr>          # "no checks reported" is fine
gh pr merge <nr> --merge
```

Use a merge commit, not squash or rebase, so the atomic commits stay visible in `<target>`. Keep the branch.

With a `ux` block, run the UI/UX `status` of step 3 again right before `gh pr merge`, with everything committed: a conflict resolution or a later fix takes the release back. Merge only on exit code 0.

- **Checks still running:** wait with `gh pr checks <nr> --watch`.
- **Checks failed or a review is required:** do not merge. Report it.
- **Conflicts:** `git merge origin/<target>` on the branch, resolve, run the checks again and push. When resolving would mean throwing away one side's intent, ask.

## 7. Sync the target branch

```bash
git switch <target>
git pull --ff-only origin <target>
git rev-parse <target> origin/<target>
git status --short
```

Both hashes must be equal. If the branch lives in a worktree, run this in the main checkout, where `<target>` is. If `--ff-only` fails or local changes block the switch or the pull, do not reset or overwrite anything: report what is in the way.

## Report

A few lines: the commits (hash and subject), the PR link, the merge commit, that local and remote `<target>` are at the same hash, and whatever was left uncommitted or unchecked.
