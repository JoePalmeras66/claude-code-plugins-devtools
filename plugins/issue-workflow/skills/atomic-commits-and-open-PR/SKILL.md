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

1. Run only after the issue workflow's independent verifier returned `VERIFICATION: PASS` (local full gate) or `VERIFICATION: READY_FOR_CI` (acceptance passed, full gate owed by the required PR-CI check). Before anything else run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" verified <issue>`; it classifies the latest `.claude/worktrees/workflow/issue-<issue>/verification-*.md` without any GitHub call and prints one JSON line. Exit 0 continues and its `verification` value (`PASS` or `READY_FOR_CI`) selects the path below. Exit 7 stops before the prepare: `"result":"full_gate_missing"` (a `READY_FOR_CI` report while no `CLAUDE_ISSUE_CI_CHECK` is configured, so no full gate would ever run) → run `workflow-summary.sh ensure` (section Audit summary), then `workflow-summary.sh stop <issue> full_gate_missing`; `"result":"not_verified"` (no report, a `FAIL` or `BLOCKED` verdict, or an inconsistent `FULL_GATE` line) → stop without a commit, a push or a PR.
2. Require the current branch to match `issue/<issue>-*`, and require it not to be the configured/default branch.
3. Require no unresolved merge conflicts and `git diff --check` to pass.
4. Never force-push, never rewrite published commits and never use a permission/protection bypass.

## Audit summary

Every decision of this skill is recorded in `.claude/worktrees/workflow/issue-<issue>/workflow-summary.json` through `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" <subcommand> <issue> …`, the only writer of that file. Pass only the enum, SHA, number, URL and timestamp values the script accepts and a stop reason only as its enum code (`prepare_failed`, `awaiting_manual_merge`, `full_gate_missing`, `ci_wait_failed`, `ci_unavailable`, `gate_failed`, `merge_failed`, `merge_unconfirmed`, `close_skipped`, `close_blocked`, `close_no_verdict`); never free text, logs or messages. A summary call is bookkeeping only: when it fails (non-zero exit), name the error in the result and continue — it never changes a gate, a merge, a close or the reported result.

Phase timings use the same script: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start|finish <phase>` with the phases `ciWait` (the gate, in APPROVE and AUTO alike, so the timing schema is identical in both modes), `merge` and `close` (AUTO only). A phase is started directly before its first command and finished only after its step succeeded; a step that ends in a `stop` leaves its phase running and the `stop` marks it aborted. Timing calls are bookkeeping like every summary call: they add no polling, waiting or retry around the gate; in AUTO the only polling is `atomic-pr.sh wait-ci` inside `ciWait`.

## 1. Commit, push and open/reuse the PR

First run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" ensure <issue> <APPROVE|AUTO>` with the resolved mode; it creates the summary when `develop-issue` did not, and otherwise sets only the mode and keeps every earlier value.

Run:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" prepare <issue>
```

The script stages the verified working-tree result, creates one atomic implementation commit when changes are still uncommitted, pushes the current issue branch, and reuses an existing open PR for that head branch or opens one against the configured/default branch. Its PR body includes `Closes #<issue>`, which is the authoritative link used by later context resolution.

Read only the returned compact JSON. Record the PR number and URL. If prepare fails, stop without trying to merge or close anything.

After a successful prepare record its JSON values: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <issue> commit=<commit> commitCreated=<commitCreated> pr=<pr> prUrl=<url>`; after `READY_FOR_CI` append `fullGate=CI_PENDING` to that call, so the full gate is pending for exactly this head. After a failed prepare run `workflow-summary.sh stop <issue> prepare_failed`.

If the branch already contains earlier package commits, do not rewrite or squash them locally; the repository merge strategy decides the final history.

## 2. APPROVE mode

APPROVE waits for the gate summary, shows it, and stops before the merge: the user merges and closes manually.

Read when the mode is `APPROVE` (required before showing the gate result): [references/approve-mode.md](references/approve-mode.md) <!-- load: approve -->

## 3. AUTO mode

AUTO waits for the named CI check on the expected head, runs the explicit merge gate, merges only after a passed gate, and closes only after a confirmed merge. Every failed step is a human-intervention stop; nothing is bypassed.

Read when the mode is `AUTO` (required before the CI wait and the merge gate): [references/auto-mode.md](references/auto-mode.md) <!-- load: auto -->

## Result

Always report:

- mode;
- issue number;
- branch;
- PR number and URL;
- whether a commit was created or existing commits were reused;
- merge gate result;
- after `READY_FOR_CI`, the full gate state (`FULL_GATE: PASS` on `<commit>`, or the stop reason);
- in `AUTO`, merge result and close result;
- the summary path `.claude/worktrees/workflow/issue-<issue>/workflow-summary.json` and its final `status`/`stopReason`, plus any failed summary call.

Never report autonomous completion unless the PR is demonstrably merged and the close workflow has completed its own guarded path.
