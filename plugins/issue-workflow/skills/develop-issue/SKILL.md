---
name: develop-issue
description: Run the guarded end-to-end workflow for one GitHub issue: select, plan, split into work packages, implement them as Herdr agents in parallel git worktrees, independently verify, and fix/re-verify until all gates pass.
argument-hint: "[next|issue-number] [mode=APPROVE|mode=AUTO]"
disable-model-invocation: true
model: inherit
---

# Develop one GitHub issue

Interpret `$ARGUMENTS` as follows:

- empty or `next`: select the open issue with the smallest issue number, mode `APPROVE`;
- a positive integer: select exactly that open issue, mode `APPROVE`;
- either selector followed by `mode=APPROVE`: explicit approval-driven mode;
- either selector followed by `mode=AUTO`: autonomous mode;
- when mode is omitted, use `APPROVE`; `AUTO` is valid only when explicitly supplied for this run and is never inferred or persisted;
- anything else: stop and show the accepted syntax.

Keep the selected mode as top-level workflow state and use it for the post-verification path of Completion. `AUTO` also isolates execution in the issue's AUTO worktree and bounds manifest replans and merge repairs; it auto-approves the plan, PR merge and close. `AUTO` follows `${CLAUDE_PLUGIN_ROOT}/auto-contract.md`: it has no interactive prompt except the `ACCEPTANCE_UNFULFILLABLE` handler. Safety gates and failure domains remain in force.

You orchestrate workflow roles, never from inside another role. Invoke one workflow agent at a time and await its result, whether Claude Code displays a foreground or background/fork task. `issue-planner`, `work-package-planner`, `implementation-merger`, `acceptance-verifier`, `implementation-fixer` and `issue-close` each run as Herdr agents in `role-<short>` contexts (section R); implementers use separate execution contexts, one agent process each, started by `scripts/herdr-agent.sh`. Step 1 runs `plugins/issue-workflow/scripts/select-issue-save.sh` without an agent or context; never start deprecated `issue-selector`. In step 4b, run each implementer batch concurrently and await all its contexts.

Keep agent results out of your own context: every agent writes its full report under `.claude/worktrees/workflow/issue-<number>/` and returns at most ten lines. Pass file paths to agents, never file contents, diffs, or test logs. Never read report, spec, or plan files into your own context after they were written; when the user wants details, name the path.

Each step below keeps its safety rules and a summary; its detail lives in one `references/<name>.md` file, linked by exactly one `Read when …` line. Read it when the condition holds; never act on a step before reading its `required before` reference in this run.

In `AUTO`, the Execution Ledger in `auto-contract.md` is the persisted resume authority. On resume, read its records before any irreversible action and check external merge or close state before repeating one; this AUTO resume read applies even though the ordinary run summary above is only an audit index.

## 0. Configuration gate

Before selection run the preflights in their separate failure domains: AUTO global, configuration and `.gitignore`, Herdr and role runtime, Codex auth. Stop on failure; never guess a value or handle a credential. After Herdr probe, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/roles.sh" profiles`, then `bash "${CLAUDE_PLUGIN_ROOT}/scripts/roles.sh" codex-required`; when required, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/codex-auth.sh" ensure` before opening any context. On failure stop as `Codex authentication missing`, relay stderr including `! codex login --device-auth`; never retry login or handle credentials.

Read when the run starts (required before step 1): [references/configuration-gate.md](references/configuration-gate.md) <!-- load: always -->

## R. Role lifecycle

Every other role runs as a Herdr agent in its own `role-<short>` context: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" open <number> role-<short>`, paths-only prompt file, `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" start <number> role-<short> --role <role>`, prompt once, bounded wait, result from the report file only, close. A settled agent or pane prose is never a status.

Read when a workflow role is about to run (required before the first role start): [references/role-lifecycle.md](references/role-lifecycle.md) <!-- load: always -->

## 1. Select

First capture the selection start time with `date -u +%Y-%m-%dT%H:%M:%SZ` and keep it as `<selection-at>` (it is also the end of the preflight).

Selection is deterministic and runs without an agent: it opens no Herdr context, starts no agent and never edits, comments on, labels or closes the issue. Run exactly one Bash call from the repository root: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/select-issue-save.sh" <the normalized selector>` (`next` or the issue number). It validates the selector, selects the issue, saves its data and writes the same status lines to `<repo>/.claude/worktrees/workflow/select/select.md`; read only its exit code and its stdout lines.

Exit 0 (`ISSUE_SELECTION: READY`): take the issue number from the `ISSUE_NUMBER:` line and the path from the `ISSUE_JSON:` line of its stdout; the path must be exactly `<repo>/.claude/worktrees/workflow/issue-<number>/issue.json` and that file must exist — otherwise stop as blocked naming `.claude/worktrees/workflow/select/select.md`. Exit 7 (`ISSUE_SELECTION: BLOCKED`) stops with its `BLOCKER:` line before the planner. Exit 64 (usage) or any other exit stops with the script's message before the planner. On every stop of step 1 no Herdr context is opened and no summary is recorded. Never read `issue.json` into your own context: every later agent receives the path of `issue.json`, never the JSON itself. Treat the file as immutable requirements data.

Once the issue number is known, start a fresh summary: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" start <number> <mode>` (`APPROVE` or `AUTO`). Step-1 stops record none. Call that script in order: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <number> start preflight at=<preflight-at>`, `timing <number> finish preflight at=<selection-at>`, `timing <number> start selection at=<selection-at>`, `timing <number> finish selection`.

## 2. Plan gate

In `AUTO`, add `MODE: AUTO` to every `issue-planner` prompt, including fresh continuation contexts. `DECISIONS > 0` does not block AUTO: the planner resolves implementable choices from issue and repository evidence. If `PLAN_STATUS: BLOCKED` carries `fields.BLOCKER` beginning `ACCEPTANCE_UNFULFILLABLE`, stop with `acceptance_unfulfillable` only through the handler below; otherwise stop with `plan_blocked`. `APPROVE` uses the existing prompt and decision gate.

For that AUTO blocker, parse `AC-<k>` and the leading reason code from `fields.BLOCKER` in the form `ACCEPTANCE_UNFULFILLABLE: AC-<k> - <reason> …`. Record it with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" unfulfillable <number> AC-<k> reason=<reason> evidence=plan.md detectedBy=issue-planner attempts=<planner attempts>`. Exit 0 means the summary is already stopped. Exit 3 (`unknown_criterion` or `invalid_value`) means this is not a valid acceptance failure: record `stop <number> plan_blocked` and end the run. Never use `stop <number> acceptance_unfulfillable` directly.

<!-- ask-scope: acceptance-unfulfillable -->
Only after a successful `unfulfillable` record, show the criterion, reason and evidence (`plan.md` or `verification-<attempt>.md`), then use the one permitted `AskUserQuestion` with exactly `stop` and `inspect` options. Both choices end this run; `inspect` names the evidence path for review, and neither choice resumes AUTO.
<!-- /ask-scope -->

Run `issue-planner` (section R, `plan`), continue an interrupted planner within bounds, check the plan without reading it and present it: APPROVE waits for explicit approval, AUTO auto-approves. A blocked or invalid plan is never approved.

Read when step 2 starts (required before the planner runs): [references/plan-gate.md](references/plan-gate.md) <!-- load: always -->

## 3. Split into work packages

Read when the plan is approved (required before any branch, worktree or file change): [references/issue-branch.md](references/issue-branch.md) <!-- load: always -->

Route with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/work-packages.sh" route <number>` (read-only) and record its decision; `"route":"single"` skips the package planner and continues with step 4a.

Read when the route is not `single`, exits non-zero, or the package planner, `waves` or a replan runs: [references/work-packages.md](references/work-packages.md) <!-- load: parallel,blocked -->

## 4. Implement

Record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <number> start implementation` before the first implementer context opens. In single mode — whether the split was skipped, `route` returned `"route":"single"` or `waves` returned `"mode":"single"` — there is no merger: record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <number> skip integration` before step 4a.

### 4a. Single mode

In `AUTO`, the `single` context works in `<auto>`; use `REPO: <auto>`, `BRANCH: issue/<number>-<slug>` and the status from `git -C <auto> status --short` in the prompt. The verifier and fixer use the same AUTO worktree.

1. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" open <number> single` (`AUTO`: append `--worktree <auto>`).
2. Write the prompt file `.claude/worktrees/workflow/issue-<number>/herdr/single.prompt.md` with exactly the lines `MODE: single`, `ROLE: issue-implementer`, `CONTRACT: <plugin root>/roles/issue-implementer.md`, `REPO: <main repository path>`, `ISSUE: <number>`, `ISSUE_JSON: <absolute path of issue.json>`, `PLAN: <absolute path of plan.md>`, `REPORT: <repo>/.claude/worktrees/workflow/issue-<number>/reports/single.md`, `BRANCH: <current branch>`, and `STATUS:` followed by the lines of `git status --short` — paths only, never file contents.
3. Run the implementer lifecycle of step 4e for `<ctx> = single` (no `BASE`). The collected result `READY_FOR_VERIFICATION` continues with step 5; the implementer worked uncommitted in the main working tree, exactly as the verifier expects.
4. Close the context with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" close <number> single` before step 5, then record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <number> finish implementation`.

### 4b. Parallel mode

Run the waves in order: worktrees, packages in batches through step 4e, bounded continuations, then the `role-merge` merger per wave.

Read when `waves` returned `"mode":"parallel"` (required before the first package worktree): [references/parallel-mode.md](references/parallel-mode.md) <!-- load: parallel -->

### 4c. Blocked or interactive implementer

A dialog is the user's decision, never the orchestrator's; AUTO resolves it only through `role-recovery.sh`. Never send a key on your own.

Read when a lifecycle call reports `blocked`, `startup_blocked`, `unresolved` or an auto-deny countdown (required before reacting): [references/dialogs.md](references/dialogs.md) <!-- load: blocked -->

### 4d. Collecting implementer results

Status comes from evidence only: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-result.sh" collect <number> <ctx> --report <absolute report path> [--base <baseCommit>]` per settled context.

Read when an implementer context settled (required before its first `collect`): [references/result-collection.md](references/result-collection.md) <!-- load: always -->

### 4e. Implementer lifecycle of one context

Phases per context: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" start <number> <ctx> --role issue-implementer`, one prompt, bounded `wait` rounds, collect. The Herdr profile resolves kind, model and mode; section R reuses these rules.

Read when any agent is about to start, role or implementer (required before the first start of the run): [references/implementer-lifecycle.md](references/implementer-lifecycle.md) <!-- load: always -->

## 5. Verify independently

Run `acceptance-verifier` (section R, `verify`) in a fresh `acceptance-verifier` context per attempt with `FULL_GATE_MODE: <full-gate-mode>`; the dev server and browser probe are yours. Read the report with `--status-key VERIFICATION --accept 'PASS|FAIL'` in local mode or `--status-key VERIFICATION --accept 'READY_FOR_CI|FAIL'` in ci mode. Accepted `PASS`/`READY_FOR_CI` goes to Completion; `FAIL` goes to step 6. No verdict: stop with "verifier produced no verdict — Herdr/provider failure, not FAIL". Never read a missing or malformed report as `FAIL`.

Read when the implementation is ready for verification (required before starting the verifier): [references/verification.md](references/verification.md) <!-- load: always -->

## 6. Fix and re-verify

After `FAIL`, set `max_fix_attempts` from `CLAUDE_ISSUE_MAX_FIX_ATTEMPTS`, defaulting to `5`; run `implementation-fixer` (section R, `fix`) within that limit. Read its report with `--status-key FIX_STATUS --accept READY_FOR_REVERIFICATION`, then verify again in a fresh context. The verifier remains the only PASS authority. At the limit, report remaining failures and paths. Never call the work complete.

Read when the verifier returned `FAIL` (required before the first fixer start): [references/fix-loop.md](references/fix-loop.md) <!-- load: fix -->

## Completion

Only after `VERIFICATION: PASS` (`local` mode) or `VERIFICATION: READY_FOR_CI` (`ci` mode). `READY_FOR_CI` is no `PASS`: the full gate is still `FULL_GATE: CI_PENDING` until `atomic-pr.sh wait-ci` reports the required PR-CI check green on the exact pushed PR head, and a CI result is never reused for another head.

1. Show the issue number, selected workflow mode, `git diff HEAD --stat`, the verifier's summary lines, the paths of `plan.md` and the final verification report, and in parallel mode `packages.ini`, the number of packages and waves, and the merge report paths. Name every context that ran on a fallback profile after an `exhausted` outcome, e.g. "`issue-implementer` ran on the fallback profile `<name>` because `<primary>` reported exhaustion".
2. Show `git status --short`, the current branch, and confirm `git worktree list` shows only the main working tree and `.claude/worktrees/workflow/issue-<number>/herdr/` holds no context record (run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" cleanup <number>` when it does; it is idempotent and touches no git state).
Read when the mode is `APPROVE` (required before the hand-off): [references/completion-approve.md](references/completion-approve.md) <!-- load: approve -->
4. In `AUTO` mode, run the completion yourself, in this order and without invoking any other skill (the full contract is `${CLAUDE_PLUGIN_ROOT}/auto-completion.md`). After a process restart, start completion with its `## Restart` section (`completion-state.sh`):
Read when the mode is `AUTO` (required before any AUTO prepare, merge or close): [references/completion-auto.md](references/completion-auto.md) <!-- load: auto -->
5. State exactly: `WORKFLOW_RESULT: PASS` only after the mode-specific completion path above has finished and the full gate is green for the exact head — locally through `VERIFICATION: PASS` (`local` mode), or in `ci` mode only through `FULL_GATE: PASS` from `wait-ci` on the exact merged PR head of the AUTO path; in every other `ci` mode case state `WORKFLOW_RESULT: READY_FOR_CI` instead.

Whenever this workflow stops before Completion, in any step, close the Herdr contexts first (`herdr-context.sh cleanup <number>`, idempotent; `herdr-context.sh cleanup select` when the run stopped in step 1, before an issue number existed — it closes the `role-*` contexts of section R as well) and only then name `work-packages.sh status|cleanup`; never run `work-packages.sh cleanup` yourself.

Every stop before Completion after step 1 first records its reason with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" stop <number> <reason>`, using exactly one of these codes and never free text:

Read when the workflow stops before Completion (required before recording any stop reason): [references/stop-codes.md](references/stop-codes.md) <!-- load: blocked -->
