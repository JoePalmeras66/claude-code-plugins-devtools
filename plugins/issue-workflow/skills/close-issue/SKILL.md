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

You are the workflow orchestrator. `issue-close` is not a subagent: it runs exactly once as a Herdr agent, in the role context `role-close` on the repository root.

Resolve its runtime first, before any context is opened: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr.sh" profile resolve issue-close`. Which agent kind, model and execution mode the role runs on is Herdr's answer alone; this plugin holds no mapping from a role to a provider, a model or an execution mode, and you never name one. Exit 64 is the `Herdr profile capability missing` domain (the Herdr plugin `issue-workflow.profiles` is not linked or not enabled — print the hint the script gives and stop); exit 3 (`unknown_profile`) and exit 4 (`invalid_profile`, `env_unsupported`, `config_missing`) stop naming the role and the resolver's code, so the user fixes `profiles.ini` and reruns. Never guess a runtime and never fall back to a default agent kind or model.

Then run the role through the lifecycle of section R of the `develop-issue` skill, with `<number>` = the issue number and `<short> = close`:

1. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" open <number> role-close`.
2. Write `.claude/worktrees/workflow/issue-<number>/herdr/role-close.prompt.md` with exactly the lines `ROLE: issue-close`, `CONTRACT: <plugin root>/roles/issue-close.md`, `REPO: <main repository path>`, `ISSUE: <number>`, `PR: <number>` only when the user supplied one, `REPORT: <repo>/.claude/worktrees/workflow/issue-<number>/close.md`, `CLOSE_JSON: <repo>/.claude/worktrees/workflow/issue-<number>/close.json`. Paths only — never the text of a contract, an issue or a report.
3. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" start <number> role-close --role issue-close`, then `prompt … --file <prompt file>` exactly once, then `wait` in bounded rounds — the rules of section R and step 4e apply unchanged.
4. Read the result with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-result.sh" role <number> role-close --report <repo>/.claude/worktrees/workflow/issue-<number>/close.md --status-key ISSUE_CLOSE --accept 'CLOSED|SKIPPED'`. Exit 0 is the accepted `status`; exit 7 is `ISSUE_CLOSE: BLOCKED` with `fields.BLOCKER`; exit 3 (`MISSING` or `MALFORMED`) is a runtime failure, not a close verdict — stop and name the report path and the pane path `.claude/worktrees/workflow/issue-<number>/logs/role-close/herdr-agent.txt`, and never assume the issue was closed or left open.
5. Close the context in every case: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" close <number> role-close`.

The role changes state only through `bash "${CLAUDE_PLUGIN_ROOT}/scripts/close-issue.sh"`, whose JSON it writes to the `CLOSE_JSON` path; name that path to the user and never read its contents into this context. Without an explicit pull request number, the script matches pull requests whose head branch starts with `issue/<number>-`. The issue is closed only when such a pull request is merged into the default branch; the merged feature branch is deleted remotely and, when it matches its pushed state, locally. Afterwards the local default branch is fast-forwarded to its remote counterpart; a diverged local default branch is kept untouched. An issue that GitHub already closed on merge is left as is and only its branch is cleaned up.

Report to the user:

1. The path of the `CLOSE_JSON` file the role wrote, when it exists.
2. On `ISSUE_CLOSE: CLOSED` (exit 0): the pull request, the base branch, whether the issue was closed now or was already closed (`action`), whether the local and remote feature branches were deleted, kept, or already absent, and whether the local default branch was updated, already up to date, or kept (`localBaseBranch`; on `kept`, include the reason), each from the `fields` of the result and from the report's short lines.
3. On `ISSUE_CLOSE: SKIPPED` (exit 0): state that the issue stays open and name the pull requests found with their states. `SKIPPED` is the correct outcome whenever no pull request whose head branch starts with `issue/<number>-` is merged into the default branch; it is never an error to work around.
4. On `ISSUE_CLOSE: BLOCKED` (exit 7): the exact cause from `fields.BLOCKER`.

Never close the issue, delete a branch, or comment on the issue yourself as a fallback.
