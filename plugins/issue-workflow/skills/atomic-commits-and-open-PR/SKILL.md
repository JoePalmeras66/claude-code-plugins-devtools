---
name: atomic-commits-and-open-PR
description: After issue-workflow verification passes, atomically commit the verified issue branch, push it, open or reuse its pull request, and optionally perform a fail-closed gated merge in AUTO mode.
argument-hint: "<issue-number> [mode=APPROVE|mode=AUTO]"
disable-model-invocation: false
model: inherit
---

# Atomic commits, push, pull request and gated merge

This skill owns the post-verification Git/GitHub write path of `issue-workflow`. It never implements or verifies source changes itself.

Interpret `$ARGUMENTS` as follows:

- `<positive integer>`: issue number, with mode `APPROVE`;
- `<positive integer> mode=APPROVE`: explicit approval-driven mode;
- `<positive integer> mode=AUTO`: autonomous merge mode;
- anything else: stop and show the accepted syntax.

`AUTO` is opt-in per invocation. Never infer, remember or persist it. When mode is omitted, use `APPROVE`.

## Preconditions

1. Run only after the issue workflow's independent verifier returned `VERIFICATION: PASS`. The caller must have the final verification report path. If invoked manually, require that `.claude/worktrees/workflow/issue-<issue>/verification-*.md` has a latest report whose last line is exactly `VERIFICATION: PASS`; otherwise stop.
2. Require the current branch to match `issue/<issue>-*`, and require it not to be the configured/default branch.
3. Require no unresolved merge conflicts and `git diff --check` to pass.
4. Never force-push, never rewrite published commits and never use a permission/protection bypass.

## 1. Commit, push and open/reuse the PR

Run:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" prepare <issue>
```

The script stages the verified working-tree result, creates one atomic implementation commit when changes are still uncommitted, pushes the current issue branch, and reuses an existing open PR for that head branch or opens one against the configured/default branch. Its PR body includes `Closes #<issue>`, which is the authoritative link used by later context resolution.

Read only the returned compact JSON. Record the PR number and URL. If prepare fails, stop without trying to merge or close anything.

If the branch already contains earlier package commits, do not rewrite or squash them locally; the repository merge strategy decides the final history.

## 2. APPROVE mode

In `APPROVE` mode:

1. Show the PR number/URL and current gate summary.
2. Stop before merge. The user merges the PR manually through GitHub.
3. Do not run the close step automatically; the user runs `close-issue` after the merge. The existing manual flow remains unchanged.

This is the default and preserves the pre-existing workflow behavior.

## 3. AUTO mode

In `AUTO` mode, automatically approve only the three workflow interventions defined by the workflow contract: plan approval (handled by `develop-issue`), PR merge here, and running the close role after a confirmed merge. It does not auto-answer unrelated agent/runtime dialogs.

Before merge run:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" gate <issue> <pr>
```

The gate must prove all of the following from the current GitHub state:

- PR is open and not draft;
- head is the current `issue/<issue>-*` branch;
- base is the configured/default branch;
- GitHub reports the PR mergeable;
- GitHub reports at least one status/check for the PR, and every reported status/check is completed with an allowed successful conclusion;
- there is no current `CHANGES_REQUESTED` review.

An empty check list (gate output with `"checks":[]`, e.g. directly after prepare, before CI has registered a run) fails the gate with exit 7. It is a **human intervention required** state: report the PR URL and the gate output, keep the branch and the PR, and do not poll, wait or retry around it.

Repository branch-protection/rulesets remain authoritative. Never bypass them. If the explicit gate fails, if GitHub rejects the merge because a required review/ruleset/check is not satisfied, or if context is ambiguous, stop in **human intervention required** state with the PR URL and gate output. Preserve the branch and PR; do not abort or restart the issue workflow.

When the gate passes run:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" merge <issue> <pr>
```

`atomic-pr.sh merge` reruns the gate and then takes the merge method from the repository settings; it applies no preference of its own:

- exactly one merge method is allowed in the repository: that method;
- several methods are allowed, merge commits are among them, and one of the last 20 commits of the base branch starts with `Merge pull request #`: `--merge`, the observed repository convention;
- otherwise it exits 7 with `multiple merge strategies are enabled and no unambiguous repository convention was detected`.

Exit 7 of `merge` is a **human intervention required** state, not an error to retry or work around: report the PR URL and the script message, keep the branch and the PR, and leave the choice of the merge method to the user. Never pass a merge method yourself.

The script requests remote branch deletion with the merge. A merge is successful only when the final PR query reports a non-null `mergedAt`.

Only after the merge JSON reports a non-empty `mergedAt`, run the `role-close` lifecycle of `${CLAUDE_PLUGIN_ROOT}/auto-completion.md` step A4 directly with the resolved `<issue>` and `<pr>`; never invoke another workflow skill:

1. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr.sh" profile resolve issue-close`;
2. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" open <issue> role-close`;
3. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" start <issue> role-close --role issue-close`, the prompt exactly once, then `wait` in bounded rounds;
4. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-result.sh" role <issue> role-close --report <close report> --status-key ISSUE_CLOSE --accept 'CLOSED|SKIPPED'`;
5. in every case `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" close <issue> role-close`.

A failed gate, an exit 7 of `merge`, a merge GitHub rejects, a missing or empty `mergedAt`, and a close result of `ISSUE_CLOSE: BLOCKED` or `ISSUE_CLOSE: SKIPPED` are each reported as **human intervention required**; the branch and the PR are kept. Never close an issue or delete a branch through an alternate path.

## Result

Always report:

- mode;
- issue number;
- branch;
- PR number and URL;
- whether a commit was created or existing commits were reused;
- merge gate result;
- in `AUTO`, merge result and close result.

Never report autonomous completion unless the PR is demonstrably merged and the close workflow has completed its own guarded path.
