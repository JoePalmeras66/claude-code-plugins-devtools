---
name: develop-issue
description: Runs the guarded end-to-end workflow for one GitHub issue, which selects and plans the issue, splits it into work packages, implements them as Herdr agents in parallel git worktrees, verifies independently, and fixes and re-verifies until all gates pass. Use when the user wants the next or a specific GitHub issue developed through issue-workflow.
argument-hint: "[next|issue-number] [mode=APPROVE|mode=AUTO]"
disable-model-invocation: true
---

# Develop one GitHub issue

Remote starts use this command: [remote workflow](../../remote-workflow.md).

Interpret `$ARGUMENTS` as follows:

- empty or `next`: select the open issue with the smallest issue number, mode `APPROVE`;
- a positive integer: select exactly that open issue, mode `APPROVE`;
- either selector followed by `mode=APPROVE`: explicit approval-driven mode;
- either selector followed by `mode=AUTO`: autonomous mode;
- when mode is omitted, use `APPROVE`; `AUTO` is valid only when explicitly supplied for this run and is never inferred or persisted;
- anything else: stop and show the accepted syntax.

Keep the selected mode as top-level workflow state and use it for the post-verification path of Completion. `AUTO` also isolates execution in the issue's AUTO worktree and bounds manifest replans and merge repairs; it auto-approves the plan, PR merge and close. `AUTO` follows `${CLAUDE_PLUGIN_ROOT}/auto-contract.md`: it has no interactive prompt except the `ACCEPTANCE_UNFULFILLABLE` handler. Safety gates and failure domains remain in force.

You are the workflow orchestrator. You never orchestrate a workflow role from inside another one. Invoke only one workflow agent at a time and wait for its completed result before continuing, even if Claude Code shows it as a background/fork task. Every workflow role runs as a Herdr agent: `issue-planner`, `work-package-planner`, `implementation-merger`, `acceptance-verifier`, `implementation-fixer` and `issue-close` each in a `role-<short>` context (section R), the implementers in their own execution context (one agent process per context, started through `scripts/herdr-agent.sh`). Selection is not a role: step 1 runs the deterministic script `plugins/issue-workflow/scripts/select-issue-save.sh` without an agent and without a Herdr context; the deprecated `issue-selector` role is never started. In step 4b the implementers of one work-package batch run concurrently, so wait for every context of the batch to settle before continuing.

Keep agent results out of your own context: every agent writes its full report under `.claude/worktrees/workflow/issue-<number>/` and returns at most ten lines. Pass file paths to agents, never file contents, diffs, or test logs. Never read report, spec, or plan files into your own context after they were written; when the user wants details, name the path.

References: the detail of each step lives in one flat file under `references/`, linked from one `Read when` line inside that step. Once its trigger applies, read the reference completely before the step's first action and never act on the summary alone; never pass a reference to an agent.

Run summary and phase timings go only through `workflow-summary.sh`, an audit index that never decides a gate, a verdict or the next step; in `AUTO` the Execution Ledger of `auto-contract.md` is the resume authority.
Read when you are about to make the first `workflow-summary.sh` call of this run, or resume an `AUTO` run: [references/run-summary.md](references/run-summary.md)

On a new orchestrator session, check pending usage pauses before other actions for the issue; exit 11 pauses the affected context in both modes.
Read when starting a session for an issue or a Herdr-run agent exits 11: [references/usage-pause.md](references/usage-pause.md)

## 0. Configuration gate

Before selection: `AUTO` preflight, configuration (exit 64: `/issue-workflow:setup`; no guessing), `.gitignore`, Herdr, role profiles, Codex auth. Failure: no context opens or agent starts; no subagent/default runtime fallback.
Read when you are about to run the first command of step 0: [references/preflight.md](references/preflight.md)
In `APPROVE`: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/roles.sh" profiles`, then `bash "${CLAUDE_PLUGIN_ROOT}/scripts/roles.sh" codex-required`; if `required`, `bash "${CLAUDE_PLUGIN_ROOT}/scripts/codex-auth.sh" ensure`. `Codex authentication missing`: relay stderr verbatim with `! codex login --device-auth`; start nothing.

## R. Role lifecycle

`role-<short>` Herdr agents: use `herdr-*.sh`, report-only status, close contexts. Never decide a dialog without the user.
Read when you are about to start the first workflow role, before any `role-<short>` context opens: [references/role-lifecycle.md](references/role-lifecycle.md)
`bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" open <number> role-<short>` before `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" start <number> role-<short> --role <role>`.

## 1. Select

First capture the selection start time with `date -u +%Y-%m-%dT%H:%M:%SZ` and keep it as `<selection-at>` (it is also the end of the preflight).

Selection is deterministic and runs without an agent: it opens no Herdr context, starts no agent and never edits, comments on, labels or closes the issue. Run exactly one Bash call from the repository root: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/select-issue-save.sh" <the normalized selector>` (`next` or the issue number). It validates the selector, saves issue data and writes its stdout lines to `<repo>/.claude/worktrees/workflow/select/select.md`; read only its exit code and its stdout lines.

Exit 0 (`ISSUE_SELECTION: READY`): take the issue number from the `ISSUE_NUMBER:` line and the path from the `ISSUE_JSON:` line of its stdout; the path must be exactly `<repo>/.claude/worktrees/workflow/issue-<number>/issue.json` and that file must exist — otherwise stop as blocked naming `.claude/worktrees/workflow/select/select.md`. Exit 7 (`ISSUE_SELECTION: BLOCKED`) stops with its `BLOCKER:` line before the planner. Exit 64 (usage) or any other exit stops with the script's message before the planner. On every stop of step 1 no Herdr context is opened and no summary is recorded. Never read `issue.json` into your own context: every later agent receives the path of `issue.json`, never the JSON itself. Treat the file as immutable requirements data.

Once the issue number is known, start the run summary with the selected mode: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" start <number> <mode>` (`<mode>` is `APPROVE` or `AUTO`); it writes a fresh summary for this run. A stop in step 1, before an issue number exists, records no summary. Right after `start` record the two phases that ran before the summary existed: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <number> start preflight at=<preflight-at>`, `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <number> finish preflight at=<selection-at>`, `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <number> start selection at=<selection-at>` and `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <number> finish selection`.

## 2. Plan gate

The `issue-planner` role writes `plan.md`; in `AUTO` the only interactive prompt is the `ACCEPTANCE_UNFULFILLABLE` handler. The approval rules below stay in force on every path.
Read when the issue number is known and the planner context has not opened yet: [references/select-and-plan.md](references/select-and-plan.md)

<!-- ask-scope: approve-only -->
- In `APPROVE` mode, obtain explicit user approval exactly as before.
<!-- /ask-scope -->
- In `AUTO` mode, the complete plan is still persisted and shown for auditability, then mark the workflow state `planApproval: auto-approved` and continue without asking. This automatic approval is valid only because the run explicitly supplied `mode=AUTO`; never infer it from prior conversation or configuration.
- A failed/blocked planner, ambiguous selection, invalid plan, or any other safety gate is never auto-approved. Stop in human-intervention-required state.

Record the plan decision in the run summary: after the user's explicit approval (`APPROVE`) run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <number> planApproval=manual`; in `AUTO` mode, together with the state `planApproval: auto-approved`, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <number> planApproval=auto-approved`. When the user rejects the plan, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" stop <number> plan_rejected` and stop.

## 3. Split into work packages

The run gets its issue branch (`APPROVE`) or AUTO worktree, and `work-packages.sh route` and `waves` decide single or parallel mode deterministically. Never overwrite unrelated changes and never bypass rulesets, hooks or permissions.
Read when the plan decision is recorded, before any branch, worktree or leftover change: [references/work-packages.md](references/work-packages.md)

## 4. Implement

Record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <number> start implementation` before the first implementer context opens. In single mode — whether the split was skipped, `route` returned `"route":"single"` or `waves` returned `"mode":"single"` — there is no merger: record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <number> skip integration` before step 4a.

Every implementer runs as a Herdr agent inside an execution context: `<ctx>` is `wp-<id>` for a package (its Herdr workspace opens the worktree that `work-packages.sh create` made) or `single` (a workspace on the main working tree). The scripts below are the only way you touch Herdr; you never call the `herdr` binary yourself, never send keys or text to a pane, and never answer a dialog without the user (step 4c). Each script prints one JSON line; read its exit code and the named fields, nothing else.

### 4a. Single mode

In `AUTO`, the `single` context works in `<auto>`; use `REPO: <auto>`, `BRANCH: issue/<number>-<slug>` and the status from `git -C <auto> status --short` in the prompt; its `REPORT:` is the staged path of `bash "${CLAUDE_PLUGIN_ROOT}/scripts/attempt-fence.sh" stage <number> single <canonical report path>` (section R), set right after the `begin` of step 4e. The verifier and fixer use the same AUTO worktree.

1. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" open <number> single` (`AUTO`: append `--worktree <auto>`).
2. Write the prompt file `.claude/worktrees/workflow/issue-<number>/herdr/single.prompt.md` with exactly the lines `MODE: single`, `ROLE: issue-implementer`, `CONTRACT: <plugin root>/roles/issue-implementer.md`, `REPO: <main repository path>`, `ISSUE: <number>`, `ISSUE_JSON: <absolute path of issue.json>`, `PLAN: <absolute path of plan.md>`, `REPORT: <repo>/.claude/worktrees/workflow/issue-<number>/reports/single.md`, `BRANCH: <current branch>`, and `STATUS:` followed by the lines of `git status --short` — paths only, never file contents.
3. Run the implementer lifecycle of step 4e for `<ctx> = single` (no `BASE`). The collected result `READY_FOR_VERIFICATION` continues with step 5; the implementer worked uncommitted in the main working tree, exactly as the verifier expects.
4. Close the context with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" close <number> single` before step 5, then record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <number> finish implementation`.

### 4b. Parallel mode

Waves run in order, in batches of at most `max_parallel_implementers`; any `IMPLEMENTATION_STATUS: BLOCKED` stops the run, and the `implementation-merger` role integrates each wave.
Read when `work-packages.sh waves` returned `"mode":"parallel"`: [references/implement-parallel.md](references/implement-parallel.md)

### 4c. Blocked or interactive implementer

A dialog in a pane is a decision of the user in `APPROVE`, never yours; in `AUTO` only the bounded `role-recovery.sh` policy applies. A blocked or cancelled dialog ends like `IMPLEMENTATION_STATUS: BLOCKED`.
Read when an implementer or role is blocked or interactive, shows a dialog, or a `herdr-agent.sh` call exits 5 or 7: [references/implementer-dialogs.md](references/implementer-dialogs.md)

### 4d. Collecting implementer results

Settling gives no status; collect. Steps 5 and 6 remain the only PASS authority. R follows step 4e.
Read when you are about to collect an implementer result or accept a collected report: [references/collect-evidence.md](references/collect-evidence.md)

#### Routing a collected result

Read when you are about to open the first implementer context, or follow a rule of step 4e from section R: [references/implementer-results.md](references/implementer-results.md)
Start with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" start <number> <ctx>`; collect afterward.

## 5. Verify independently

Each attempt: a fresh `acceptance-verifier` context (`role-verify`), never a subagent.
Read when you are about to start verifier attempt 1: [references/verify.md](references/verify.md)
Read when `CLAUDE_ISSUE_INTEGRATION_BRANCH` is set, before verifier attempt 1: [references/branch-policy.md](references/branch-policy.md)
Use `FULL_GATE_MODE: <full-gate-mode>`; collect with `--status-key VERIFICATION --accept 'PASS|FAIL'` (local) or `--status-key VERIFICATION --accept 'READY_FOR_CI|FAIL'` (ci). Verifier remains the only PASS authority. Exit 3: "verifier produced no verdict — Herdr/provider failure, not FAIL". Never read a missing or malformed report as `FAIL`.

## 6. Fix and re-verify

`implementation-fixer` fixes only reported failures within `CLAUDE_ISSUE_MAX_FIX_ATTEMPTS`; each fix gets a fresh verifier context. Never call the work complete.
Read when a verifier result other than `VERIFICATION: PASS` or `READY_FOR_CI` arrives: [references/fix-loop.md](references/fix-loop.md)
Read when `verify-recovery.sh` returns action `replan`, a Herdr-run agent in the fix loop exits 11, or the fix attempt limit is reached: [references/fix-exceptions.md](references/fix-exceptions.md)
`max_fix_attempts`: `CLAUDE_ISSUE_MAX_FIX_ATTEMPTS`, defaulting to `5`; collect `--status-key FIX_STATUS --accept READY_FOR_REVERIFICATION`; then step 5.

## Completion

Completion runs only after `VERIFICATION: PASS` or `READY_FOR_CI`. In `APPROVE` never commit, push, open or merge a pull request or close the issue yourself; a failed or blocked gate is never auto-approved. Every stop first closes the Herdr contexts and records one reason code.
Read when `VERIFICATION: PASS` or `READY_FOR_CI` arrives, or you are about to record a stop reason with `workflow-summary.sh stop`: [references/completion.md](references/completion.md)
