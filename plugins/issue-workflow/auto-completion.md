# AUTO completion after verification

## Purpose

This document is the single description of the AUTO path that follows an independent `VERIFICATION: PASS` (local full gate) or `VERIFICATION: READY_FOR_CI` (acceptance passed, the full gate is owed by the required PR-CI check, `FULL_GATE: CI_PENDING`): commit and open or reuse the pull request, gate it, merge it, and close the issue. The orchestrator executes these steps itself, directly through the plugin scripts and Herdr roles; it never invokes a workflow skill from this path. The steps run strictly in the order A1 to A4, and each step starts only after the previous one succeeded.

`<issue>` is the issue number, `<pr>` the pull request number recorded in A1, `<repo>` the main repository path, and `<auto>` its `.claude/worktrees/issue-<issue>/auto` worktree. Run A0 through A3 from `<auto>`; the issue branch is checked out there. Script paths still use `${CLAUDE_PLUGIN_ROOT}`.

Phase timings: A2 is the `ciWait` phase, A3 the `merge` phase and A4 the `close` phase. Each step records `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start <phase>` directly before its first command and `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> finish <phase>` only after the step succeeded; a step that ends in a stop leaves its phase running, and the `stop` of the Outcomes section marks it aborted. The APPROVE path of the `atomic-commits-and-open-PR` skill issues the same `ciWait` calls, so the timing schema is identical in both modes. Timing calls are bookkeeping only: they never add polling, waiting or a retry around the gate (the only polling is inside `atomic-pr.sh wait-ci` of A2), and a failed timing call is reported but never changes a step.

## A0 verified

Before A1, outside the GitHub path, `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" verified <issue>` must exit 0: it classifies the latest verification report without any GitHub call, and its `verification` value (`PASS` or `READY_FOR_CI`) selects the A2 rules below. Exit 7 stops before A1: `"result":"full_gate_missing"` (`READY_FOR_CI` without a configured `CLAUDE_ISSUE_CI_CHECK`) with the stop reason `full_gate_missing`, `"result":"not_verified"` without a commit, a push or a PR.

## A1 prepare

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" prepare <issue>
```

Read only the returned compact JSON and record the PR number and URL. If prepare fails, stop: nothing is merged and nothing is closed.

Run summary: after a successful prepare record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <issue> commit=<commit> commitCreated=<commitCreated> pr=<pr> prUrl=<url>` from that JSON; after `READY_FOR_CI` append `fullGate=CI_PENDING` to that call, so the full gate is pending for exactly this head.

## A2 wait for CI and gate

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start ciWait
bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" wait-ci <issue> <pr> <commit>
bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" gate <issue> <pr>
```

`<commit>` is the `commit` value of the A1 prepare JSON, the expected PR head. `wait-ci` is the only place that waits: it polls the check named by `CLAUDE_ISSUE_CI_CHECK` on that head until it completes or `CLAUDE_ISSUE_CI_TIMEOUT_SECONDS` (default 1800 s, poll interval 30 s) runs out, and it is read-only. Run it with `run_in_background` or with a Bash timeout of at least `CLAUDE_ISSUE_CI_TIMEOUT_SECONDS` (the Bash tool limit is 600000 ms, so a longer CI timeout needs `run_in_background`); never cut it short and never start a second wait. Read only its compact JSON:

- Exit 0: the named check succeeded on the expected head; continue with the gate. After `READY_FOR_CI` this is the full gate: record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <issue> fullGate=PASS fullGateHead=<commit> fullGateSource=ci` and show `FULL_GATE: PASS` for that head.
- Exit 3 `not_configured`: no `CLAUDE_ISSUE_CI_CHECK` is set, so remote CI is not authoritative. Only after `VERIFICATION: PASS` (local full gate) continue with the gate, whose ISSUE-032 rules apply. If `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ci-workflow.sh" status` reports `disabled_manually`, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" local-gate <issue> <pr> <commit>` with `run_in_background` before the gate; it runs the complete gate on the same head. Require exit 0, then record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <issue> fullGate=PASS fullGateHead=<commit> fullGateSource=local`. If status or local-gate fails, record `stop <issue> ci_unavailable`; never merge or close. After `READY_FOR_CI` the full gate never ran: stop with reason `full_gate_missing`; never run the gate or the merge.
- Exit 5 `ci_unavailable` (`billing_refused` or `workflow_disabled`): run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ci-workflow.sh" disable` and require exit 0, then run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" local-gate <issue> <pr> <commit>` with `run_in_background`; it runs the complete gate on the same head. Only on local-gate exit 0 record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <issue> fullGate=PASS fullGateHead=<commit> fullGateSource=local`, then run the gate. If any command in this chain fails, record `stop <issue> ci_unavailable`; never merge or close (S33).
- Exit 7 (`head_mismatch`, `head_changed`, `failure`, `timeout`) or exit 64 (usage): stop with reason `ci_wait_failed`, with the PR URL and the wait JSON (it lists the failed, cancelled or timed-out check entries). The branch and the PR are preserved; never retry the wait, never run the gate or the merge after it.

A CI result belongs to `<commit>` only: it is never reused for another head, and when the PR head changes only a new `wait-ci` on the new head can make the full gate green.

When the CI workflow is enabled, the gate re-validates the same named check and the PR head against the local issue-branch HEAD; a green result of another check never replaces the named one. With a disabled workflow, an empty check list passes only when local evidence `full-gate-<commit>.json` records `PASS` for that head; the gate reports `fullGateSource=local`. The gate itself is never retried and never polls.

A non-zero exit or a failed gate stops the path in the human intervention state of the Outcomes section, with the PR URL and the gate output. The branch and the PR are preserved; never retry around the gate and never bypass branch protection, rulesets, required checks or reviews.

Run summary: record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <issue> gateResult=PASS` or `gateResult=FAIL`. After a passing gate record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> finish ciWait`; after a failed gate `ciWait` stays running until the `stop <issue> gate_failed` aborts it. A failed `wait-ci` (exit 7 or 64) also records `gateResult=FAIL` (after `READY_FOR_CI` together with `fullGate=FAIL`) and leaves `ciWait` running until the `stop <issue> ci_wait_failed` aborts it.

## A3 merge

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start merge
bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" merge <issue> <pr>
```

The merge passes `--match-head-commit <head>`, so GitHub rejects it when the PR head moved after the gate. The pull request counts as merged only when the returned JSON carries a `mergedAt` value that is neither null nor empty. A rejected merge, a non-zero exit, or a missing, null or empty `mergedAt` stops the path in the human intervention state of the Outcomes section: the branch and the PR are preserved and A4 is not run.

The AUTO capability preflight already fixed the merge strategy by the same `merge-strategy.sh` rule used by `atomic-pr.sh merge`: the only allowed method or the observed `Merge pull request #` convention, otherwise exit 7 into human intervention. If that rule gives a different result at merge time, stop as `merge_failed` and never pick another method.

Run summary: after a confirmed merge record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <issue> mergeStrategy=<mergeStrategy> mergedAt=<mergedAt>` from the returned JSON, then `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> finish merge`; a rejected or unconfirmed merge leaves `merge` running until the `stop` aborts it.

After a confirmed merge, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/auto-worktree.sh" remove <issue>` from the main repository before A4. It removes the AUTO worktree only when clean, never by force. If removal fails, report it, record `stop <issue> runtime_failure` and stop before close; the confirmed merge remains.

## A4 close

Run this step only after A3 confirmed the merge. First record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start close`. Resolve the role runtime first: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr.sh" profile resolve issue-close`. Exit 64 is the `Herdr profile capability missing` domain (print the script's hint and stop); exit 3 (`unknown_profile`) and exit 4 (`invalid_profile`, `env_unsupported`, `config_missing`) stop naming the role and the resolver's code. Never guess a runtime and never fall back to a default agent kind or model.

Then run the `role-close` lifecycle of section R of the `develop-issue` skill with `<short> = close`:

1. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" open <issue> role-close`.
2. Write `.claude/worktrees/workflow/issue-<issue>/herdr/role-close.prompt.md` with exactly the lines `ROLE: issue-close`, `CONTRACT: <plugin root>/roles/issue-close.md`, `REPO: <repo>`, `ISSUE: <issue>`, `PR: <pr>`, `REPORT: <repo>/.claude/worktrees/workflow/issue-<issue>/close.md`, `CLOSE_JSON: <repo>/.claude/worktrees/workflow/issue-<issue>/close.json`. Paths only — never the text of a contract, an issue or a report.
3. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" start <issue> role-close --role issue-close`, then `prompt … --file <prompt file>` exactly once, then `wait` in bounded rounds under the rules of section R.
4. Read the result with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-result.sh" role <issue> role-close --report <repo>/.claude/worktrees/workflow/issue-<issue>/close.md --status-key ISSUE_CLOSE --accept 'CLOSED|SKIPPED'`.
5. Close the context in every case: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" close <issue> role-close`.

The role changes state only through `bash "${CLAUDE_PLUGIN_ROOT}/scripts/close-issue.sh"`, which writes its JSON to the `CLOSE_JSON` path; name that path and never read its contents into the orchestrator's context.

Run summary: record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <issue> closeResult=<status>` with the read status (`CLOSED`, `SKIPPED`, `BLOCKED`, `MISSING` or `MALFORMED`). For a close verdict (`CLOSED`, `SKIPPED` or `BLOCKED`) then record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> finish close`, before `complete` or `stop`; on `MISSING` or `MALFORMED`, and on a runtime or profile refusal, `close` stays running until the `stop` aborts it.

## Outcomes

The close step is started only after a non-empty `mergedAt`; without it the path ends at A3.

In AUTO, every "human intervention required" outcome below is a classified, non-interactive stop. Its failure class comes from `failure-taxonomy.json` under the interaction rules of `auto-contract.md`; the orchestrator never prompts the user on this path.

- `ISSUE_CLOSE: CLOSED` (exit 0): the AUTO path is complete. Report the PR, the merge result and the close result.
- `ISSUE_CLOSE: SKIPPED` (exit 0 with status `SKIPPED`): human intervention required; the issue stays open.
- `ISSUE_CLOSE: BLOCKED` (exit 7): human intervention required, with the cause from `fields.BLOCKER`.
- Exit 3 (`MISSING` or `MALFORMED`): a runtime failure, not a close verdict. Stop and name the report path `.claude/worktrees/workflow/issue-<issue>/close.md` and the pane path `.claude/worktrees/workflow/issue-<issue>/logs/role-close/herdr-agent.txt`; never assume the issue was closed or left open.
- A failed CI wait (`wait-ci` exit 7 or 64), unavailable CI (`wait-ci` exit 5 or failed fallback), or a failed gate (A2), a rejected merge or a missing `mergedAt` (A3): human intervention required, with the PR URL and the script output; the branch and the PR are preserved and the workflow is neither aborted nor restarted.

Never close the issue, delete a branch or comment on the issue through an alternate path. Never report autonomous completion unless the PR is demonstrably merged and the `issue-close` role finished with `ISSUE_CLOSE: CLOSED`.

Run summary of each outcome, written to `.claude/worktrees/workflow/issue-<issue>/workflow-summary.json` through `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh"`: after `CLOSED` run `complete <issue>`; every human-intervention outcome runs `stop <issue> <reason>` with exactly one reason code — failed prepare `prepare_failed`, failed CI wait `ci_wait_failed`, unavailable CI or failed fallback `ci_unavailable`, missing full gate (`wait-ci` exit 3 after `READY_FOR_CI`, or `verified` exit 7 `full_gate_missing`) `full_gate_missing`, failed gate `gate_failed`, rejected merge `merge_failed`, missing `mergedAt` `merge_unconfirmed`, `SKIPPED` `close_skipped`, `BLOCKED` `close_blocked`, exit 3 of the close report `close_no_verdict`, an unresolved runtime or profile refusal `runtime_failure`. The summary is an audit index only: it is never read for a decision, a failed summary write is reported but never changes a gate, a verdict or the outcome, and no cleanup deletes it.

| Outcome | Reason |
|---|---|
| Prepare fails | `prepare_failed` |
| CI wait fails | `ci_wait_failed` |
| CI is unavailable or its fallback fails | `ci_unavailable` |
| Required full gate is missing | `full_gate_missing` |
| Gate fails | `gate_failed` |
| Merge is rejected | `merge_failed` |
| Merge has no confirmed `mergedAt` | `merge_unconfirmed` |
| Close is skipped | `close_skipped` |
| Close is blocked | `close_blocked` |
| Close report has no verdict | `close_no_verdict` |
| Runtime or profile cannot be resolved | `runtime_failure` |

No stop on this path is `ACCEPTANCE_UNFULFILLABLE`. CI failure and review changes are `CI_DEFECT`; merge conflict is `IMPLEMENTATION_DEFECT`; close failure is `AUTO_TECHNICAL_FAILED`. These technical signals use the same taxonomy as the stop reasons.

## APPROVE is unaffected

This document applies only to an explicit `mode=AUTO` run. In `APPROVE` mode, the default, the workflow stops before the merge with the PR for the user to merge manually; neither A3 nor A4 runs and the close workflow is not invoked automatically.
