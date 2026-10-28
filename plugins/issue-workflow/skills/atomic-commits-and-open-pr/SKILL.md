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

In `APPROVE` mode:

1. After `VERIFICATION: PASS` (local full gate): record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start ciWait`, determine the current gate summary once (no polling or waiting), then record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> finish ciWait` — the same `ciWait` calls as in AUTO, whatever the gate result. Show the PR number/URL and the gate summary.
1a. After `VERIFICATION: READY_FOR_CI` the full gate is still owed by the required PR-CI check: record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start ciWait`, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" wait-ci <issue> <pr> <commit>` with `<commit>` from the prepare JSON (read-only; run it as in section 3), then the gate once: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" gate <issue> <pr>`. Only `wait-ci` exit 0 followed by a passing gate records `workflow-summary.sh set <issue> fullGate=PASS fullGateHead=<commit>`, `workflow-summary.sh timing <issue> finish ciWait`, and shows `FULL_GATE: PASS` and `PR_READY_TO_MERGE: <url>`. `wait-ci` exit 7 or 64 records `workflow-summary.sh set <issue> fullGate=FAIL gateResult=FAIL`, then `workflow-summary.sh stop <issue> ci_wait_failed`, runs no gate and never shows `PR_READY_TO_MERGE`; exit 3 `not_configured` records `workflow-summary.sh stop <issue> full_gate_missing` and never shows it either. A failing gate after a green `wait-ci` shows the gate summary without `PR_READY_TO_MERGE`. The CI result belongs to `<commit>` only: a later PR head needs a new `wait-ci`.
2. Stop before merge. The user merges the PR manually through GitHub; this mode never runs `atomic-pr.sh merge`.
3. Do not run the close step automatically; the user runs `close-issue` after the merge. The existing manual flow remains unchanged.
4. Unless a stop of step 1a was already recorded, record the shown gate summary with `workflow-summary.sh set <issue> gateResult=PASS` when it reports a passing gate, `gateResult=FAIL` otherwise (leave `gateResult` unset when no gate result was determined), then `workflow-summary.sh stop <issue> awaiting_manual_merge`. A failing gate does not change this stop: the user decides the merge.

This is the default and preserves the pre-existing workflow behavior.

## 3. AUTO mode

In `AUTO` mode, automatically approve only the three workflow interventions defined by the workflow contract: plan approval (handled by `develop-issue`), PR merge here, and running the close role after a confirmed merge. It does not auto-answer unrelated agent/runtime dialogs.

Before merge run:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start ciWait
bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" wait-ci <issue> <pr> <commit>
```

`<commit>` is the `commit` value of the prepare JSON, the expected PR head. `wait-ci` is the only step that waits: read-only, it polls the check named by `CLAUDE_ISSUE_CI_CHECK` on that head until it completes or `CLAUDE_ISSUE_CI_TIMEOUT_SECONDS` (default 1800 s, poll interval 30 s) runs out. Run it with `run_in_background` or with a Bash timeout of at least `CLAUDE_ISSUE_CI_TIMEOUT_SECONDS` (the Bash tool limit is 600000 ms). Read only its compact JSON:

- exit 0: the named check succeeded on the expected head; continue with the gate. After `READY_FOR_CI` this is the full gate: record `workflow-summary.sh set <issue> fullGate=PASS fullGateHead=<commit> fullGateSource=ci` and show `FULL_GATE: PASS` for that head;
- exit 3 `not_configured`: no `CLAUDE_ISSUE_CI_CHECK` is set, remote CI is not authoritative. Only after `VERIFICATION: PASS` (local full gate) continue with the gate, whose rules below apply unchanged; if `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ci-workflow.sh" status` reports `disabled_manually`, first run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" local-gate <issue> <pr> <commit>` with `run_in_background` on the same head, require exit 0 and record `workflow-summary.sh set <issue> fullGate=PASS fullGateHead=<commit> fullGateSource=local`; a failed status or local-gate records `workflow-summary.sh stop <issue> ci_unavailable` and runs neither the gate nor the merge. After `READY_FOR_CI` the full gate never ran: a **human intervention required** state — record `workflow-summary.sh stop <issue> full_gate_missing` and run neither the gate nor the merge;
- exit 5 `ci_unavailable` (`billing_refused` or `workflow_disabled`): run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ci-workflow.sh" disable` (exit 0 required), then `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" local-gate <issue> <pr> <commit>` with `run_in_background` on the same head. Only on local-gate exit 0 record `workflow-summary.sh set <issue> fullGate=PASS fullGateHead=<commit> fullGateSource=local`, then run the gate. Any failure in this chain records `workflow-summary.sh stop <issue> ci_unavailable`; never merge or close (S33);
- exit 7 (`head_mismatch`, `head_changed`, `failure`, `timeout`) or exit 64 (usage): a **human intervention required** state — report the PR URL and the wait JSON (it lists the failed, cancelled or timed-out checks), keep the branch and the PR, never retry the wait and run neither the gate nor the merge. Record `workflow-summary.sh set <issue> gateResult=FAIL` (after `READY_FOR_CI` together with `fullGate=FAIL`), then `workflow-summary.sh stop <issue> ci_wait_failed`, which aborts the running `ciWait`.

A CI result is never reused for another head: when the PR head differs from `<commit>`, only a new `wait-ci` on the new head can make the full gate green.

Then run:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" gate <issue> <pr>
```

The gate must prove all of the following from the current GitHub state:

- PR is open and not draft;
- head is the current `issue/<issue>-*` branch;
- base is the configured/default branch;
- GitHub reports the PR mergeable;
- GitHub reports at least one status/check for the PR unless local `full-gate-<commit>.json` records `PASS` for the head, and every reported status/check is completed with an allowed successful conclusion;
- when `CLAUDE_ISSUE_CI_CHECK` is set and the workflow is enabled: the named check completed with `SUCCESS` on the PR head equal to the local issue-branch HEAD; other green checks never replace it;
- there is no current `CHANGES_REQUESTED` review.

An empty check list (gate output with `"checks":[]`, e.g. directly after prepare, before CI has registered a run) fails the gate with exit 7 unless local evidence `<main repo>/.claude/worktrees/workflow/issue-<issue>/full-gate-<commit>.json` records `PASS` for the same PR head. With that evidence the gate passes with `fullGateSource=local`. Otherwise it is a **human intervention required** state: report the PR URL and the gate output, keep the branch and the PR, and never retry the gate; waiting happens only in `wait-ci`, never around the gate.

Repository branch-protection/rulesets remain authoritative. Never bypass them. If the explicit gate fails, if GitHub rejects the merge because a required review/ruleset/check is not satisfied, or if context is ambiguous, stop in **human intervention required** state with the PR URL and gate output. Preserve the branch and PR; do not abort or restart the issue workflow.

Record the gate: exit 0 → `workflow-summary.sh set <issue> gateResult=PASS`, then `workflow-summary.sh timing <issue> finish ciWait`; a failed gate (exit 7 included) → `workflow-summary.sh set <issue> gateResult=FAIL`, then `workflow-summary.sh stop <issue> gate_failed`, which aborts the running `ciWait`.

When the gate passes run:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start merge
bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" merge <issue> <pr>
```

`atomic-pr.sh merge` reruns the gate and then takes the merge method from the repository settings; it applies no preference of its own:

- exactly one merge method is allowed in the repository: that method;
- several methods are allowed, merge commits are among them, and one of the last 20 commits of the base branch starts with `Merge pull request #`: `--merge`, the observed repository convention;
- otherwise it exits 7 with `multiple merge strategies are enabled and no unambiguous repository convention was detected`.

Exit 7 of `merge` is a **human intervention required** state when the result is `merge_rejected`, `closed_unmerged`, or an ambiguous merge method: report the PR URL and the script message, and keep the branch and the PR. An unmet gate, including `base_drift`, returns to A2. Never pass a merge method yourself.

The script merges with `--match-head-commit <head>`, so GitHub rejects the merge when the PR head moved after the gate. It requests remote branch deletion with the merge. A non-null `mergedAt` wins, including exit 0 with `reconciled:true` when the PR was already merged. On exit 6 (`merge_state_unknown` or `github_transient`), rerun `merge` to re-read PR state first; never blindly re-merge.

Record the merge: on a confirmed merge `workflow-summary.sh set <issue> mergeStrategy=<mergeStrategy> mergedAt=<mergedAt>` from the merge JSON, then `workflow-summary.sh timing <issue> finish merge`; an exit 7 `merge_rejected`, `closed_unmerged`, or ambiguous merge method → `workflow-summary.sh stop <issue> merge_failed`; a missing or empty `mergedAt` after reconciliation → `workflow-summary.sh stop <issue> merge_unconfirmed`.

Only after the merge JSON reports a non-empty `mergedAt`, run the `role-close` lifecycle of `${CLAUDE_PLUGIN_ROOT}/auto-completion.md` step A4 directly with the resolved `<issue>` and `<pr>`; never invoke another workflow skill. First record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start close`, then:

1. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr.sh" profile resolve issue-close`;
2. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" open <issue> role-close`;
3. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" start <issue> role-close --role issue-close`, the prompt exactly once, then `wait` in bounded rounds;
4. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-result.sh" role <issue> role-close --report <close report> --status-key ISSUE_CLOSE --accept 'CLOSED|SKIPPED'`;
5. in every case `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" close <issue> role-close`.

A failed gate after A2, exit 7 `merge_rejected`, `closed_unmerged`, or ambiguous merge method, a missing or empty `mergedAt` after reconciliation, and a close result of `ISSUE_CLOSE: BLOCKED` after its bounded rerun or `ISSUE_CLOSE: SKIPPED` are each reported as **human intervention required**; the branch and the PR are kept. The role runs `close-issue.sh` once; on exit 6 `github_transient`, rerun that idempotent script once with the same arguments after its bounded retries, then use the new verdict. Local sync is best effort (`localSync:failed` does not undo `CLOSED`); on cleanup errors, rerun cleanup once, report any remaining error, and continue without a user question. Never close an issue or delete a branch through an alternate path.

Record the close after step 4 and any bounded rerun: `workflow-summary.sh set <issue> closeResult=<CLOSED|SKIPPED|BLOCKED>` from the final status, or `closeResult=<MISSING|MALFORMED>` on exit 3. For a close verdict (`CLOSED`, `SKIPPED` or `BLOCKED`) record `workflow-summary.sh timing <issue> finish close` next; on `MISSING` or `MALFORMED` `close` stays running and the `stop` aborts it. Then `CLOSED` → `workflow-summary.sh complete <issue>`; `SKIPPED` → `workflow-summary.sh stop <issue> close_skipped`; `BLOCKED` → `workflow-summary.sh stop <issue> close_blocked`; `MISSING` or `MALFORMED` → `workflow-summary.sh stop <issue> close_no_verdict`.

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
