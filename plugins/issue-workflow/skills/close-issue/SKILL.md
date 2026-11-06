---
name: close-issue
description: Closes one GitHub issue after its pull request was merged into the default branch, deletes the merged feature branch and fast-forwards the local default branch. Use when the user asks to close or clean up an issue whose pull request is already merged.
argument-hint: "[issue-number] [pr-number]"
disable-model-invocation: true
---

# Close one GitHub issue

Interpret `$ARGUMENTS` as follows:

- empty: resolve both issue and pull request from the current repository/workflow context;
- a positive integer: use that issue and resolve the pull request from context;
- a positive integer followed by a second positive integer: explicit override; use exactly that issue and pull request;
- anything else: stop and show the accepted syntax.

Explicit arguments always win. Automatic resolution is fail-closed:

1. Resolve the current repository with `gh repo view --json nameWithOwner`.
2. Resolve the current branch with `git branch --show-current`.
3. Resolve the pull request in this precedence order:
   - the unique PR whose head is the current branch (`gh pr list --state all --head <branch>`);
   - when running from an issue-workflow completion that supplied a PR number, that propagated PR number;
   - otherwise stop if none or more than one candidate remains. Never choose the newest candidate as a guess.
4. Resolve the issue in this precedence order:
   - a closing reference in the resolved PR body (`Closes #<n>`, `Fixes #<n>`, or `Resolves #<n>`, case-insensitive); exactly one distinct issue number must result;
   - the current branch prefix `issue/<n>-`;
   - the unique active workflow directory `.claude/worktrees/workflow/issue-<n>/` associated with the resolved branch/PR;
   - otherwise stop on ambiguity.
5. Cross-check all resolved evidence before any write: the PR head must be `issue/<issue>-*`, its base must be the configured/default branch, and a supplied/derived issue number must agree with any closing reference. A mismatch is human intervention required, never something to repair automatically.

This keeps `close-issue <issue-number> <pr-number>` fully backward-compatible while making the zero-argument form safe for the autonomous workflow.

You are the workflow orchestrator. `issue-close` is not a subagent: it runs exactly once as a Herdr agent, in the role context `role-close` on the repository root.

Resolve its runtime first, before any context is opened: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr.sh" profile resolve issue-close`. Which agent kind, model and execution mode the role runs on is Herdr's answer alone; this plugin holds no mapping from a role to a provider, a model or an execution mode, and you never name one. Exit 64 is the `Herdr profile capability missing` domain (the Herdr plugin `issue-workflow.profiles` is not linked or not enabled — print the hint the script gives and stop); exit 3 (`unknown_profile`) and exit 4 (`invalid_profile`, `env_unsupported`, `config_missing`) stop naming the role and the resolver's code, so the user fixes `profiles.ini` and reruns. Never guess a runtime and never fall back to a default agent kind or model.

Then run the role through the lifecycle of section R of the `develop-issue` skill, with `<number>` = the issue number and `<short> = close`. Directly before step 1 record the start of the `close` phase in the run's audit summary, when one exists: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <number> start close`. Exit 3 `{"error":"no_summary"}` means no workflow run recorded a summary: ignore it, create none and skip every later timing call; any other failure is named to the user and changes nothing.

1. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" open <number> role-close`.
2. Write `.claude/worktrees/workflow/issue-<number>/herdr/role-close.prompt.md` with exactly the lines `ROLE: issue-close`, `CONTRACT: <plugin root>/roles/issue-close.md`, `REPO: <main repository path>`, `ISSUE: <resolved number>`, `PR: <resolved number>` whenever a PR was resolved or explicitly supplied, `REPORT: <repo>/.claude/worktrees/workflow/issue-<number>/close.md`, `CLOSE_JSON: <repo>/.claude/worktrees/workflow/issue-<number>/close.json`. Paths only — never the text of a contract, an issue or a report.
3. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" start <number> role-close --role issue-close`, then `prompt … --file <prompt file>` exactly once, then `wait` in bounded rounds — the rules of section R and step 4e apply unchanged.
4. Read the result with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-result.sh" role <number> role-close --report <repo>/.claude/worktrees/workflow/issue-<number>/close.md --status-key ISSUE_CLOSE --accept 'CLOSED|SKIPPED'`. Exit 0 is the accepted `status`; exit 7 is `ISSUE_CLOSE: BLOCKED` with `fields.BLOCKER`; exit 3 (`MISSING` or `MALFORMED`) is a runtime failure, not a close verdict — stop and name the report path and the pane path `.claude/worktrees/workflow/issue-<number>/logs/role-close/herdr-agent.txt`, and never assume the issue was closed or left open.
5. Close the context in every case: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" close <number> role-close`.
6. Record the result in the run's audit summary, when one exists: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <number> closeResult=<CLOSED|SKIPPED|BLOCKED>` from the status of step 4, or `closeResult=<MISSING|MALFORMED>` on its exit 3. For a close verdict (`CLOSED`, `SKIPPED` or `BLOCKED`) then record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <number> finish close`; on `MISSING` or `MALFORMED` the `close` phase stays running and the `stop` below aborts it. Then `CLOSED` → `workflow-summary.sh complete <number>`; `SKIPPED` → `workflow-summary.sh stop <number> close_skipped`; `BLOCKED` → `workflow-summary.sh stop <number> close_blocked`; `MISSING` or `MALFORMED` → `workflow-summary.sh stop <number> close_no_verdict`. Exit 3 `{"error":"no_summary"}` means no workflow run recorded a summary for this issue: ignore it and create none. Stop reasons are these enum codes only, never free text. A summary call is bookkeeping only: any other failure is named to the user and never changes the close result or the report below.

The role changes state only through `bash "${CLAUDE_PLUGIN_ROOT}/scripts/close-issue.sh"`, whose JSON it writes to the `CLOSE_JSON` path; name that path to the user and never read its contents into this context. Normally the skill resolves and supplies the PR number before starting the role. The underlying script still retains its backward-compatible fallback: without a PR number, it matches pull requests whose head branch starts with `issue/<number>-`. The issue is closed only when such a pull request is merged into the default branch; the merged feature branch is deleted remotely and, when it matches its pushed state, locally. Afterwards the local default branch is fast-forwarded to its remote counterpart; a diverged local default branch is kept untouched. An issue that GitHub already closed on merge is left as is and only its branch is cleaned up.

Report to the user:

1. The path of the `CLOSE_JSON` file the role wrote, when it exists.
2. On `ISSUE_CLOSE: CLOSED` (exit 0): the pull request, the base branch, whether the issue was closed now or was already closed (`action`), whether the local and remote feature branches were deleted, kept, or already absent, and whether the local default branch was updated, already up to date, or kept (`localBaseBranch`; on `kept`, include the reason), and, when the JSON carries `syncBranches`, the status of each sync branch (`updated`, `up-to-date`, `diverged`, `dirty`, `push-rejected`, `invalid`, `skipped`, `failed`, `missing`, or `local-failed`), each from the `fields` of the result and from the report's short lines.
3. On `ISSUE_CLOSE: SKIPPED` (exit 0): state that the issue stays open and name the pull requests found with their states. `SKIPPED` is the correct outcome whenever no pull request whose head branch starts with `issue/<number>-` is merged into the default branch; it is never an error to work around.
4. On `ISSUE_CLOSE: BLOCKED` (exit 7): the exact cause from `fields.BLOCKER`.

Never close the issue, delete a branch, or comment on the issue yourself as a fallback.
