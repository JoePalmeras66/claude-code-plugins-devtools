---
name: atomic-commits-and-open-pr
description: "Commits a verified issue-workflow branch atomically, pushes it, opens or reuses its pull request and, only with explicit mode=AUTO, merges it behind fail-closed GitHub gates. Use when an issue-workflow run reported VERIFICATION: PASS or READY_FOR_CI and the user wants the branch committed, pushed and turned into a pull request."
argument-hint: "<issue-number> [mode=APPROVE|mode=AUTO]"
disable-model-invocation: true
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
   For `VERIFICATION: PASS` with `FULL_GATE: PASS`, `verified` requires a bound `verification-<n>.d/full-gate-run.md` and matching `local_required` decision, unchanged HEAD/TREE/config fingerprint across the run, `PASS` with exit code 0, the current config fingerprint, and either the verified HEAD and working-tree snapshot or prepare's single atomic commit of that exact tree. If exit 7 reports `"result":"not_verified"` with `fullGateBinding:"<cause>"`, show that cause and the stderr `atomic-pr.sh: full gate evidence not bound: <cause>`; stop before prepare. Causes are `run_missing`, `run_malformed`, `run_unavailable`, `run_drift`, `run_not_pass`, `decision_mismatch`, `config_drift`, `tree_mismatch`, `parent_mismatch` (another first parent), and `head_mismatch` (no first parent).
2. Require the current branch to match `issue/<issue>-*`, and require it not to be the configured/default branch.
3. Require no unresolved merge conflicts and `git diff --check` to pass.
4. Never force-push, never rewrite published commits and never use a permission/protection bypass.

5. Branch policy (#286, active when `CLAUDE_ISSUE_INTEGRATION_BRANCH` is set): the issue PR base is the integration branch (`CLAUDE_ISSUE_INTEGRATION_BRANCH`, e.g. `develop`) in `APPROVE` and `AUTO` alike, and the release PR base is `CLAUDE_ISSUE_RELEASE_BRANCH` (e.g. `master`), which is required with the policy and never inferred from the default branch; an open PR for the issue branch on any other base is `wrong_base` and is never retargeted or reused; `verified` also accepts `VERIFICATION: PASS` with `FULL_GATE: NOT_REQUIRED` (selective evidence on the exact HEAD), `wait-ci` exits 3 `not_required` (no CI pipeline) and `gate` reports `fullGateSource=selective`. `gate`, `local-gate` and `merge` refuse any other base (`wrong_base`). A release PR (integration -> release branch) is checked only by `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" release-gate <pr>` — the exact `CLAUDE_ISSUE_RELEASE_CI_CHECK` green on the PR head — and this skill never merges it; no `full-gate-*.json`, `local-gate` evidence, `CI_PENDING` or `FULL_GATE_MODE=ci` can satisfy a release.

`local-gate <issue> <pr> <commit>` refuses with `dirty_worktree` before running when the working-tree snapshot, including untracked files, differs from `<commit>^{tree}`. After running, it refuses `head_changed`, `tree_changed` (snapshot changed during the run), or `config_changed` (config fingerprint changed); a refusal writes no `full-gate-<commit>.json` evidence. When the run completes without these refusals, its evidence adds `tree`, `treeAfter`, `configFingerprint`, and `configFingerprintAfter`.

In legacy local mode, `gate` accepts `full-gate-<head>.json` only when its `tree` equals `<head>^{tree}`, `treeAfter` equals `tree`, both config fingerprints equal the current config fingerprint, and the current working-tree snapshot equals `<head>^{tree}`.

## Audit summary

Every decision of this skill is recorded in `.claude/worktrees/workflow/issue-<issue>/workflow-summary.json` through `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" <subcommand> <issue> …`, the only writer of that file. Pass only the enum, SHA, number, URL and timestamp values the script accepts and a stop reason only as its enum code (`prepare_failed`, `awaiting_manual_merge`, `full_gate_missing`, `ci_wait_failed`, `ci_unavailable`, `gate_failed`, `merge_failed`, `merge_unconfirmed`, `close_skipped`, `close_blocked`, `close_no_verdict`); never free text, logs or messages. A summary call is bookkeeping only: when it fails (non-zero exit), name the error in the result and continue — it never changes a gate, a merge, a close or the reported result.

Phase timings use the same script: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start|finish <phase>` with the phases `ciWait` (the gate, in APPROVE and AUTO alike, so the timing schema is identical in both modes), `merge` and `close` (AUTO only). A phase is started directly before its first command and finished only after its step succeeded; a step that ends in a `stop` leaves its phase running and the `stop` marks it aborted. Timing calls are bookkeeping like every summary call: they add no polling, waiting or retry around the gate; in AUTO the only polling is `atomic-pr.sh wait-ci` inside `ciWait`.

## 1. Commit, push and open/reuse the PR

First run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" ensure <issue> <APPROVE|AUTO>` with the resolved mode; it creates the summary when `develop-issue` did not, and otherwise sets only the mode and keeps every earlier value.

Run:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" prepare <issue>
```

The script stages the verified working-tree result, creates one atomic implementation commit when changes are still uncommitted, pushes the current issue branch, and reuses an existing open PR for that head branch or opens one against the configured/default branch — under the branch policy (Preconditions step 5) against the integration branch, and an existing open PR on another base stops prepare with `wrong_base`. Its PR body includes `Closes #<issue>`, which is the authoritative link used by later context resolution.

Read only the returned compact JSON. Record the PR number and URL. If prepare fails, stop without trying to merge or close anything.

After a successful prepare record its JSON values: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <issue> commit=<commit> commitCreated=<commitCreated> pr=<pr> prUrl=<url>`; after `READY_FOR_CI` append `fullGate=CI_PENDING` to that call, so the full gate is pending for exactly this head. After a failed prepare run `workflow-summary.sh stop <issue> prepare_failed`.

If the branch already contains earlier package commits, do not rewrite or squash them locally; the repository merge strategy decides the final history.

## 2. APPROVE mode

In `APPROVE` mode:

1. After `VERIFICATION: PASS` (local full gate): record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start ciWait`, determine the current gate summary once (no polling or waiting), then record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> finish ciWait` — the same `ciWait` calls as in AUTO, whatever the gate result. Show the PR number/URL and the gate summary.
1a. After `VERIFICATION: READY_FOR_CI` the full gate is still owed by the required PR-CI check: record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start ciWait`, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" wait-ci <issue> <pr> <commit>` with `<commit>` from the prepare JSON (read-only; run it as in section 3), then the gate once: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" gate <issue> <pr>`. Only `wait-ci` exit 0 followed by a passing gate records `workflow-summary.sh set <issue> fullGate=PASS fullGateHead=<commit>`, `workflow-summary.sh timing <issue> finish ciWait`, and shows `FULL_GATE: PASS` and `PR_READY_TO_MERGE: <url>`. `wait-ci` exit 7 or 64 records `workflow-summary.sh set <issue> fullGate=FAIL gateResult=FAIL`, then `workflow-summary.sh stop <issue> ci_wait_failed`, runs no gate and never shows `PR_READY_TO_MERGE`; exit 3 `not_configured` records `workflow-summary.sh stop <issue> full_gate_missing` and never shows it either. A failing gate after a green `wait-ci` shows the gate summary without `PR_READY_TO_MERGE`. The CI result belongs to `<commit>` only: a later PR head needs a new `wait-ci`.
2. Stop before merge. The user merges the PR manually through GitHub; this mode never runs `atomic-pr.sh merge`.
3. Do not run the close step automatically; the user runs `close-issue` after the merge. The existing manual flow remains unchanged.
4. Unless a stop of step 1a was already recorded, record the shown gate summary with `workflow-summary.sh set <issue> gateResult=PASS` when it reports a passing gate, `gateResult=FAIL` otherwise (leave `gateResult` unset when no gate result was determined), then `workflow-summary.sh stop <issue> awaiting_manual_merge`. A failing gate does not change this stop: the user decides the merge.

This is the default and preserves the pre-existing workflow behavior.

## 3. AUTO mode

Read when the mode is `AUTO`, before its first step: [references/auto-mode.md](references/auto-mode.md)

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
