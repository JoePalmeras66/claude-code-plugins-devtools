# AUTO mode

In `AUTO` mode, automatically approve only the three workflow interventions defined by the workflow contract: plan approval (handled by `develop-issue`), PR merge here, and running the close role after a confirmed merge. It does not auto-answer unrelated agent/runtime dialogs.

Branch policy (#286): with `CLAUDE_ISSUE_INTEGRATION_BRANCH` set, AUTO follows exactly the APPROVE integration path up to the merge: `wait-ci` exit 3 `not_required` continues to the gate without waiting, the gate needs `verified` evidence for the exact PR head (`fullGateSource=selective` or `local`), and only then AUTO merges into the integration branch. `wrong_base` stops as `wrong_base`, missing evidence as `integration_evidence_missing`. AUTO never merges a release PR; `atomic-pr.sh release-gate <pr>` only reports whether a human may merge it.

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

Execution ledger (`${CLAUDE_PLUGIN_ROOT}/auto-contract.md`), only with an existing ledger of the issue: `prepare`, an unmerged `merge` and `close-issue.sh` first run `execution-ledger.sh guard`.

- `ledger_corrupt` (exit 7 with `"result":"ledger_corrupt"`, for the close `ISSUE_CLOSE: BLOCKED` with `EXIT: 7` and that cause in `BLOCKER`): a **human intervention required** state, nothing was changed. Keep the branch and the PR, record `workflow-summary.sh stop <issue> ledger_corrupt` instead of the stop of the failed step, and never repair the ledger by hand.
- `already_merged` (`prepare` exit 7 with `"result":"already_merged"`): the ledger holds `merged`, and no commit, push or second PR happened. It is no stop reason and no failed prepare: run `execution-ledger.sh resume <issue>` as under `## Restart` of `${CLAUDE_PLUGIN_ROOT}/auto-completion.md` and follow its `next`.
