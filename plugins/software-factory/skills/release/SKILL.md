---
name: release
description: Releases the integration branch - opens the release pull request from develop into master, waits for GitHub CI, runs the local release gate, merges and syncs. The only place in the factory where GitHub CI runs. Use when the user asks to release, for example "release develop", "ship develop to master" or "make a release". Do not use for an issue's pull request into develop; that is atomic-commits-pr-merge-sync or the factory loop.
---

# Release: develop → master

A release is started on purpose, by a person. The issue loop never releases.

```
develop → release pull request into master → GitHub CI → release gate → merge → sync
```

Issue pull requests into `develop` are verified locally and run no CI. The release pull request is where the whole product is tested again on a clean machine.

## 1. Once per project: the release workflow

GitHub CI must run for pull requests from `develop` into `master`, and for nothing else. Copy [`release-ci.yml`](release-ci.yml) to `.github/workflows/release-ci.yml` and put the project's full regression into its marked step. Check the other workflows of the project: none may be triggered by a push or a pull request to `develop`.

A workflow cannot keep other branches from opening a pull request into `master`. That is the job of a branch ruleset on `master` (required status check of the release workflow, pull request required).

## 2. Release

With the controller (see `software-factory:factory`):

```bash
factory release              # pull request, wait for CI, release gate, merge, sync
factory release --no-wait    # open the pull request and return while CI runs
factory release --no-merge   # stop when every gate is green
```

It looks at what is there first: an open release pull request is reused, a merged one is only synced. Run it again after an interruption; nothing is done twice.

Without the controller, by hand:

```bash
git fetch origin --prune
git log --oneline origin/master..origin/develop        # nothing listed: nothing to release
gh pr list --head develop --base master --state open   # reuse an open one
gh pr create --base master --head develop --title "Release: develop → master (<date>)" --body "<what is included>"
gh pr checks <number> --watch
gh pr merge <number> --merge
git fetch origin --prune
```

## 3. The gate

Merge only when all of this holds:

- GitHub CI of the release pull request is green, for the commit that will be merged. No run reported is not green.
- The local release gate is green: the commands of `[release] commands` in `factory.toml`, run on exactly the release candidate.
- `develop` did not move while the release was judged. If it did, judge the new state.

Never `gh pr merge --admin`, never a force push, never a direct push to `master`. A red CI is fixed through an issue on `develop`, then the release is started again.

## 4. Report

The pull request, the CI result, the gate results, the merge commit, and which local branches were updated.
