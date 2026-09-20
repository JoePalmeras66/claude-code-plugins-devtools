---
name: close-issue
description: Close one GitHub issue after its pull request was merged into the default branch, delete the merged feature branch, and fast-forward the local default branch.
argument-hint: "<issue-number> [pr-number]"
disable-model-invocation: true
model: inherit
---

# Close one GitHub issue

Interpret `$ARGUMENTS` as follows:

- a positive integer: the issue to close;
- a positive integer followed by a second positive integer: the issue and the pull request to use instead of auto-detection;
- anything else: stop and show the accepted syntax.

You are the workflow orchestrator. Delegate exactly once to `issue-close` with the issue number and, if given, the pull request number. Wait for its completed result.

Without an explicit pull request number, the agent matches pull requests whose head branch starts with `issue/<number>-`. The issue is closed only when such a pull request is merged into the default branch; the merged feature branch is deleted remotely and, when it matches its pushed state, locally. Afterwards the local default branch is fast-forwarded to its remote counterpart; a diverged local default branch is kept untouched. An issue that GitHub already closed on merge is left as is and only its branch is cleaned up.

Report to the user:

1. The `CLOSE_JSON` block returned by the agent, when present.
2. On `ISSUE_CLOSE: CLOSED`: the pull request, the base branch, whether the issue was closed now or was already closed (`action`), whether the local and remote feature branches were deleted, kept, or already absent, and whether the local default branch was updated, already up to date, or kept (`localBaseBranch`; on `kept`, include the reason reported by the agent).
3. On `ISSUE_CLOSE: SKIPPED`: state that the issue stays open and list the pull requests found with their states.
4. On `ISSUE_CLOSE: BLOCKED`: the exact cause.

Never close the issue, delete a branch, or comment on the issue yourself as a fallback.
