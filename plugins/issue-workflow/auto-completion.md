# AUTO completion after verification

## Purpose

This document is the single description of the AUTO path that follows an independent `VERIFICATION: PASS` (local full gate) or `VERIFICATION: READY_FOR_CI` (acceptance passed, the full gate is owed by the required PR-CI check, `FULL_GATE: CI_PENDING`): commit and open or reuse the pull request, gate it, merge it, and close the issue. The orchestrator executes these steps itself, directly through the plugin scripts and Herdr roles; it never invokes a workflow skill from this path. The steps run strictly in the order A1 to A4, and each step starts only after the previous one succeeded.

`<issue>` is the issue number, `<pr>` the pull request number recorded in A1, `<repo>` the main repository path, and `<auto>` its `.claude/worktrees/issue-<issue>/auto` worktree. Run A0 through A3 from `<auto>`; the issue branch is checked out there. Script paths still use `${CLAUDE_PLUGIN_ROOT}`.

Phase timings: A2 is the `ciWait` phase, A3 the `merge` phase and A4 the `close` phase. Each step records `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start <phase>` directly before its first command and `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> finish <phase>` only after the step succeeded; a step that ends in a stop leaves its phase running, and the `stop` of the Outcomes section marks it aborted. The APPROVE path of the `atomic-commits-and-open-pr` skill issues the same `ciWait` calls, so the timing schema is identical in both modes. Timing calls are bookkeeping only: they never add polling, waiting or a retry around the gate outside `ci-recovery.sh` (the polling of each wait is inside `atomic-pr.sh wait-ci`), and a failed timing call is reported but never changes a step.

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
bash "${CLAUDE_PLUGIN_ROOT}/scripts/ci-recovery.sh" begin <issue> <pr> <commit>
bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" wait-ci <issue> <pr> <commit>
bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" gate <issue> <pr>
```

`<commit>` is the A1 prepare JSON's expected PR head. `ci-recovery.sh` binds the AUTO loop to that head. Follow the event/action table in `auto-contract.md` under “CI, review and gate repair loop”; feed each result to `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ci-recovery.sh" next <issue> --event <e> ...` and act only on its returned action. Record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" recover <issue> AUTO_RECOVERABLE` for each nonterminal action. On `fail`, record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" stop <issue> <stopReason>` and stop with the PR URL and failing output; `ci_wait_failed` and `gate_failed` remain terminal causes. Exit 64 is a usage error and stops as `ci_wait_failed` for `wait-ci` or `gate_failed` for `gate`.

Run `wait-ci` on the loop's bound head with `run_in_background` or a Bash timeout of at least `CLAUDE_ISSUE_CI_TIMEOUT_SECONDS` (default 1800 s; the Bash tool limit is 600000 ms). It polls only the named `CLAUDE_ISSUE_CI_CHECK` and is read-only. Map exit 0 to `ci_success --head <head>`; exit 7 `timeout` to `ci_pending`, `failure` to `ci_failure`, and `head_mismatch` or `head_changed` to `head_changed --head <head> --local-head <git rev-parse HEAD>`; exit 6 to `transient`. Pending or missing CI is a wait with backoff, never a prompt, until `CLAUDE_ISSUE_MAX_CI_WAIT_ROUNDS` is exhausted. After `READY_FOR_CI`, `ci_success` is the full gate: record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <issue> fullGate=PASS fullGateHead=<commit> fullGateSource=ci` and show `FULL_GATE: PASS` for that head. A CI result is never reused for another head.

- Exit 3 `not_configured`: no `CLAUDE_ISSUE_CI_CHECK` is set, so remote CI is not authoritative. Only after `VERIFICATION: PASS` (local full gate) continue with the gate, whose ISSUE-032 rules apply. If `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ci-workflow.sh" status` reports `disabled_manually`, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" local-gate <issue> <pr> <commit>` with `run_in_background` before the gate; it runs the complete gate on the same head. Require exit 0, then record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <issue> fullGate=PASS fullGateHead=<commit> fullGateSource=local`. Feed `ci_success --head <commit>` for the proven local full gate before running the gate. If status or local-gate fails, record `stop <issue> ci_unavailable`; never merge or close. After `READY_FOR_CI` the full gate never ran: stop with reason `full_gate_missing`; never run the gate or the merge.
- Exit 5 `ci_unavailable` (`billing_refused` or `workflow_disabled`): run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ci-workflow.sh" disable` and require exit 0, then run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" local-gate <issue> <pr> <commit>` with `run_in_background`; it runs the complete gate on the same head. Only on local-gate exit 0 record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <issue> fullGate=PASS fullGateHead=<commit> fullGateSource=local`; feed `ci_success --head <commit>` to the loop, then run the gate. If any command in this chain fails, record `stop <issue> ci_unavailable`; never merge or close (S33).

For either fallback, a passing `local-gate` on the bound head feeds `ci_success --head <commit>` before the gate. TV-9: while the CI workflow is `disabled_manually`, `atomic-pr.sh local-gate` supplies local full-gate evidence `full-gate-<commit>.json` with `PASS` for that head. The gate accepts an empty check list only with that evidence and reports `fullGateSource=local`; when CI is enabled it re-validates the named check and the PR head against local HEAD. Never bypass branch protection, rulesets, required checks or reviews.

Map gate exit 0 to `gate_pass --head <head>`; exit 7 by JSON `cause`: `head_mismatch` to `head_changed --head <head> --local-head <git rev-parse HEAD>`, `base_drift` to `base_drift`, `blocked` to `gate_blocked`, `changes_requested` to `changes_requested --reviews <comma-separated blockingReviews ids>`, `ci_failure` to `ci_failure`, and `ci_pending` to `ci_pending`; exit 6 to `transient`. Record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <issue> gateResult=PASS` only for a passing gate; record `gateResult=FAIL` for a terminal failure (with `fullGate=FAIL` after `READY_FOR_CI`). `wait-ci` and the gate are never retried outside `ci-recovery.sh`.

For `wait` or `requery` while expecting `wait`, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" wait-ci <issue> <pr> <head> --backoff <backoffSeconds>` on the bound head, then run the gate when directed; a `requery` while expecting `sync` reruns sync after backoff, and one while expecting `merge` reruns A3 after backoff. For `gate`, run the gate. For `fix`, first run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" evidence <issue> <pr> <head> <evidenceKind>` and put `CI_EVIDENCE: <file>` in the `<auto>` block of a fresh `role-fix` prompt; feed its result as `fix_ready` or `fix_blocked`. For `sync`, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" sync-base <issue> <pr>` from `<auto>`; it never pushes. Exit 0 `synced` feeds `synced --head <head>`; exit 0 `up_to_date` or exit 6 `github_transient` feeds `transient`; exit 7 `conflict` or `dirty` feeds `sync_conflict`. For `verify`, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/verify-recovery.sh" begin <issue>` and a fresh full step-5 verifier chain; its own `fail` stops with its own reason, otherwise feed `verified`. For `prepare`, rerun A1 prepare and feed `pushed --head <commit>`; a new head resets wait and transient counters and requires full `wait-ci` and gate evaluation. Thus sync proceeds through `verify`, `prepare`, `pushed`, `wait-ci` and `gate` on the new head, including a fresh full gate and CI run. For `merge`, enter A3. A passing gate records `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> finish ciWait`; a terminal failure leaves `ciWait` running until `stop` aborts it.

## A2b integration target and release PRs (#286)

Active only when `CLAUDE_ISSUE_INTEGRATION_BRANCH` is set (`config.sh` `branch_policy_active`); otherwise A0-A4 above are unchanged (`legacy`). The integration path is the same in `APPROVE` and `AUTO`:

- A0: `verified` exits 0 for `VERIFICATION: PASS` with `FULL_GATE: PASS`, or with `FULL_GATE: NOT_REQUIRED` only when the report carries `BRANCH_TARGET: integration` and its `.d/full-gate.md` says `FULL_GATE_DECISION: selective_only` for the local HEAD. `READY_FOR_CI` is `not_verified` under the policy.
- A1: prepare opens the PR into the integration branch (`effective_base_branch`; `base_conflict` exits 2).
- A2: `wait-ci` exits 3 with `{"result":"not_required","branchTarget":"integration"}` and no gh call; feed `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ci-recovery.sh" next <issue> --event ci_not_required --head <commit>` with the bound head, which directs `gate` (`expect` `gate`, `greenHead` = that head; a foreign head directs `requery`, and without the active policy or at another `expect` it exits 3 `invalid_transition` with the state unchanged). Then run the gate and map exit 0 to `gate_pass --head <head>` and every other exit as in A2. The gate ignores CI checks (none run), requires the PR head to equal the local HEAD (`head_mismatch`) and `verified` evidence (`integration_evidence_missing`), and refuses every other base (`wrong_base`, exit 7). Record `fullGate=NOT_REQUIRED fullGateSource=selective branchTarget=integration` for selective evidence.
- Safe states: unknown impact, a stale, malformed or `SELECTION=all` selection, a missing or incomplete inventory, shared/ci/runner/security changes or a selective mode other than `active` make the verifier run the complete local gate once (`local_required`, `FULL_GATE: PASS`); unavailable CI never blocks an integration merge.
- Release PR (integration -> `CLAUDE_ISSUE_RELEASE_BRANCH`, default the default branch): `bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" release-gate <pr> [<head>]` is read-only and needs the exact `CLAUDE_ISSUE_RELEASE_CI_CHECK` green on the PR head, the release branch an ancestor of that head and no `BEHIND`; disabled or unreadable CI is `ci_unavailable` (exit 5) with no local substitute. No `full-gate-*.json`, `local-gate` run, `CI_PENDING` or `FULL_GATE_MODE=ci` satisfies a release. AUTO never merges a release PR, and `merge` refuses a PR whose base is the release branch.
- Release start (#285): only the user creates or reuses the release PR, with the explicit release start `release-pr.sh start [--dry-run]` (`status` is read-only). It is user-only and never a step of an issue run: neither A0-A4 nor `APPROVE` executes it. It prints one JSON line `{result,pr,head,created,branchTarget:"release",ciCheck}` (exit 0 `created`/`reused`/`would_create`, 3 `nothing_to_release`, 6 `github_transient`, 7 `release_unconfigured`/`release_pr_ambiguous`); it never merges and never dispatches a workflow. A new head voids every earlier gate evidence for another head; the release check runs on the PR itself, and only `atomic-pr.sh release-gate <pr> <head>` decides for that exact head. CI on that PR tests GitHub's `refs/pull/<n>/merge` commit, which equals the real merge result only while the strict master ruleset requires the branch to be up to date; `release-gate` therefore still refuses `base_drift` (release branch not an ancestor of the head, or `BEHIND`).
- Release finish (#327): after the release merge only the user runs `release-pr.sh finish [--dry-run]`. It fast-forwards the local release branch when possible and creates or reuses the sync PR from the release branch into the integration branch, which the user merges with a merge commit; it prints one JSON line with `branchTarget:"integration"` and `localRelease` (exit 0 `synced`/`sync_pr_created`/`sync_pr_reused`/`would_create_sync`, 6 `github_transient`, 7 `release_unconfigured`/`release_pr_ambiguous`). Like the release start it is user-only and never a step of an issue run: neither A0-A4 nor `APPROVE` executes it. Until that sync PR is merged, the release start refuses with `sync_required` (exit 7), because the release branch is then no ancestor of the integration branch and `release-gate` could only answer `base_drift`.

## A3 merge

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start merge
bash "${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh" merge <issue> <pr>
```

The merge passes `--match-head-commit <head>`, so GitHub rejects it when the PR head moved after the gate. A confirmed `mergedAt` always wins over a command error. Exit 0 with `merged:true` feeds `merged --head <head>` to `ci-recovery.sh`, including when `reconciled:true` confirms a prior merge. Exit 6 `merge_state_unknown` or `github_transient` feeds `transient`; on a returned `merge` action rerun `atomic-pr.sh merge`, which re-reads the PR state first, never a blind merge. Exit 7 with a gate `cause` maps to the A2 gate events and returns to that loop. Exit 7 `merge_rejected` feeds `merge_rejected`; exit 7 `closed_unmerged` or a merge strategy error stops as `merge_failed`. A missing, null or empty `mergedAt` cannot confirm a merge.

The AUTO capability preflight already fixed the merge strategy by the same `merge-strategy.sh` rule used by `atomic-pr.sh merge`: the only allowed method or the observed `Merge pull request #` convention, otherwise exit 7 into human intervention. If that rule gives a different result at merge time, stop as `merge_failed` and never pick another method.

Run summary: after a confirmed merge record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <issue> mergeStrategy=<mergeStrategy> mergedAt=<mergedAt>` from the returned JSON, then `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> finish merge`; a rejected or unconfirmed merge leaves `merge` running until the `stop` aborts it.

After a confirmed merge, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/auto-worktree.sh" remove <issue>` from the main repository before A4. It removes the AUTO worktree only when clean, never by force. Worktree cleanup is best effort: on failure rerun removal once, report a second failure and continue with A4 without asking the user. The confirmed merge remains authoritative.

## A4 close

Run this step only after A3 confirmed the merge. First record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> start close`. Resolve the role runtime first: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr.sh" profile resolve issue-close`. Exit 64 is the `Herdr profile capability missing` domain (print the script's hint and stop); exit 3 (`unknown_profile`) and exit 4 (`invalid_profile`, `env_unsupported`, `config_missing`) stop naming the role and the resolver's code. Never guess a runtime and never fall back to a default agent kind or model.

Then run the `role-close` lifecycle of section R of the `develop-issue` skill with `<short> = close`:

1. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" open <issue> role-close`.
2. Write `.claude/worktrees/workflow/issue-<issue>/herdr/role-close.prompt.md` with exactly the lines `ROLE: issue-close`, `CONTRACT: <plugin root>/roles/issue-close.md`, `REPO: <repo>`, `ISSUE: <issue>`, `PR: <pr>`, `REPORT: <repo>/.claude/worktrees/workflow/issue-<issue>/close.md`, `CLOSE_JSON: <repo>/.claude/worktrees/workflow/issue-<issue>/close.json`. Paths only — never the text of a contract, an issue or a report.
3. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" start <issue> role-close --role issue-close`, then `prompt … --file <prompt file>` exactly once, then `wait` in bounded rounds under the rules of section R.
4. Read the result with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-result.sh" role <issue> role-close --report <repo>/.claude/worktrees/workflow/issue-<issue>/close.md --status-key ISSUE_CLOSE --accept 'CLOSED|SKIPPED'`.
5. Close the context in every case: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" close <issue> role-close`.

The role changes state only through `bash "${CLAUDE_PLUGIN_ROOT}/scripts/close-issue.sh"`, which writes its JSON to the `CLOSE_JSON` path; name that path and never read its contents into the orchestrator's context.

A `syncBranches` status never changes `ISSUE_CLOSE`: the mapping stays the script's exit code, and even `diverged`, `push-rejected` or `failed` leaves a confirmed close `CLOSED`. A branch that was not moved is reported, not repaired; the orchestrator neither retries A4 for it nor pushes the branch itself.

On `ISSUE_CLOSE: BLOCKED` with `EXIT: 6`, or `MISSING` or `MALFORMED`, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/completion-state.sh" <issue> <pr>` from the main repository. Its JSON `next` is `gate|stop|close|cleanup|done`; exit 6 `github_transient` uses the bounded GitHub retry budget. While `next` is `close`, rerun the entire role-close lifecycle above in a fresh context, up to `CLAUDE_ISSUE_MAX_GH_RETRIES` attempts, checking completion state after each retry. `done` and `cleanup` count as `CLOSED`; `cleanup` also requests best-effort worktree and Herdr cleanup. `stop` means `merge_failed`; `gate` returns to A1 prepare (idempotent) and A2 before another merge. If the close retry budget is exhausted with the issue still open, stop as `close_blocked` for `BLOCKED` or `close_no_verdict` for a missing verdict. Herdr context cleanup is best effort: report a failure and continue toward the authoritative close result.

Run summary: record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" set <issue> closeResult=<status>` with the read status (`CLOSED`, `SKIPPED`, `BLOCKED`, `MISSING` or `MALFORMED`). Record `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <issue> finish close` for a final `CLOSED`, `SKIPPED` or `BLOCKED` verdict, before `complete` or `stop`; a final `MISSING` or `MALFORMED`, or a runtime or profile refusal, leaves `close` running until `stop` aborts it.

## Restart

In AUTO, on resume between merge and close, read the Execution Ledger in `auto-contract.md` before any irreversible step, then confirm external merge and close state before repeating either action. For a resumed `role-close` attempt, use `--fallback` on the first `herdr-agent.sh start` when `role-recovery.sh begin` returns `useFallback:true`; before accepting its report or result, run `role-recovery.sh fence <issue> role-close --attempt <attempt>`. Exit 5 means discard the stale output and await the current attempt without asking the user.

After a process abort, first run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/execution-ledger.sh" resume <issue> --pr <pr>` from the main repository, omitting `--pr` while no PR number is known. `resume` runs before any prepare, because `guard prepare` knows only recorded or reconciled merges; it calls `completion-state.sh` itself, reconciles the ledger with GitHub, and its `next` alone decides the step. On exit 6 (`github_transient` or `lock_timeout`), retry within `CLAUDE_ISSUE_MAX_GH_RETRIES`; never infer completion from a failed query. On exit 7, `ledger_corrupt`, record `stop <issue> ledger_corrupt` and stop. On exit 3 `no_ledger` the run has no ledger: run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/completion-state.sh" <issue> <pr>` under the same retry rule and act on its `next` (`gate` as `prepare` below, then the rest as below, its `done` as `complete`).

Never repeat a step listed in `skip`. `pr` and `head` of the JSON are `<pr>` and `<commit>` of the steps below.

| `next` | Step |
|---|---|
| `prepare` | A0, then A1 |
| `ci` | A2 |
| `gate` | the A2 gate with its event mapping, then A3 |
| `close` | A4 |
| `cleanup` | best-effort worktree and Herdr cleanup, then `complete <issue>` |
| `complete` | `complete <issue>` |
| `done` | nothing: the run already completed |
| `stop` | stop as `merge_failed` |
| `plan`, `implement`, `fix`, `verify` | the step of the `develop-issue` skill with that purpose; this path starts again at A0 after its `VERIFICATION` result |

## Outcomes

The close step is started only after a non-empty `mergedAt`; without it the path ends at A3.

In AUTO, every "human intervention required" outcome below is a classified, non-interactive stop. Its failure class comes from `failure-taxonomy.json` under the interaction rules of `auto-contract.md`; the orchestrator never prompts the user on this path.

- `ISSUE_CLOSE: CLOSED` (exit 0): the AUTO path is complete. Report the PR, the merge result and the close result.
- `ISSUE_CLOSE: SKIPPED` (exit 0 with status `SKIPPED`): human intervention required; the issue stays open.
- `ISSUE_CLOSE: BLOCKED` with `EXIT: 6`, or `MISSING` or `MALFORMED`: inspect completion state and retry A4 in a fresh context when it says `close`; stop only after its retry budget is exhausted. Other `BLOCKED` verdicts (exit 7) require human intervention with the cause from `fields.BLOCKER`.
- A terminal CI wait or gate failure, unavailable CI (`wait-ci` exit 5 or failed fallback), `ci_recovery_exhausted` (A2), or a terminal merge failure (A3): human intervention required, with the PR URL and script output; the branch and PR are preserved.
- `execution-ledger.sh guard` refusal `ledger_corrupt`: A1 `prepare` or A3 `merge` exit 7 with `"result":"ledger_corrupt"`, or A4 `ISSUE_CLOSE: BLOCKED` with `EXIT: 7` and `ledger_corrupt` in `fields.BLOCKER`. The repository, the PR and the issue are untouched: human intervention required, with `ledger_corrupt` instead of `prepare_failed`, `merge_failed` or `close_blocked`. Never repair the ledger by hand; `quarantine` is the explicit recovery of a later rerun (`auto-contract.md`).
- A1 `prepare` exit 7 with `"result":"already_merged"`: the ledger holds `merged`, so no commit, push or second PR happened. This is neither a stop nor `prepare_failed`: run `execution-ledger.sh resume` as under Restart and follow its `next`, which leads to A4 for a merged PR and back to A1 once `resume` has revoked a `merged` that GitHub does not confirm.
- Worktree or Herdr cleanup failure after a confirmed merge: report the failure and continue to the close result or completion. A confirmed `mergedAt` is authoritative.

Never close the issue, delete a branch or comment on the issue through an alternate path. Never report autonomous completion unless the PR is demonstrably merged and either the `issue-close` role finished with `ISSUE_CLOSE: CLOSED` or `completion-state.sh` confirms the issue is closed.

Run summary of each outcome, written to `.claude/worktrees/workflow/issue-<issue>/workflow-summary.json` through `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh"`: after `CLOSED` run `complete <issue>`; every human-intervention outcome runs `stop <issue> <reason>` with exactly one reason code — failed prepare `prepare_failed`, a corrupt ledger `ledger_corrupt`, terminal CI wait `ci_wait_failed`, unavailable CI or failed fallback `ci_unavailable`, missing full gate (`wait-ci` exit 3 after `READY_FOR_CI`, or `verified` exit 7 `full_gate_missing`) `full_gate_missing`, terminal gate `gate_failed`, exhausted CI, review or gate repair `ci_recovery_exhausted`, rejected merge `merge_failed`, missing `mergedAt` `merge_unconfirmed`, `SKIPPED` `close_skipped`, `BLOCKED` `close_blocked`, exit 3 of the close report `close_no_verdict`, an unresolved runtime or profile refusal `runtime_failure`. The summary is an audit index only: it is never read for a decision, a failed summary write is reported but never changes a gate, a verdict or the outcome, and no cleanup deletes it.

| Outcome | Reason |
|---|---|
| Prepare fails | `prepare_failed` |
| Prepare, merge or close is refused by a corrupt ledger, or `resume` exits 7 | `ledger_corrupt` |
| Prepare reports `already_merged` | no stop reason: `resume` decides the next step |
| CI wait fails | `ci_wait_failed` |
| CI is unavailable or its fallback fails | `ci_unavailable` |
| Required full gate is missing | `full_gate_missing` |
| Gate fails | `gate_failed` |
| CI, review or gate repair budget is exhausted | `ci_recovery_exhausted` |
| Merge is rejected | `merge_failed` |
| Merge has no confirmed `mergedAt` | `merge_unconfirmed` |
| Close is skipped | `close_skipped` |
| Close is blocked | `close_blocked` |
| Close report has no verdict | `close_no_verdict` |
| Runtime or profile cannot be resolved | `runtime_failure` |

No stop on this path is `ACCEPTANCE_UNFULFILLABLE`. In AUTO, the loop repairs CI failure and review changes within its budget; terminal `CI_DEFECT` signals such as `head_drift` remain. Merge conflict is `IMPLEMENTATION_DEFECT`; close failure is `AUTO_TECHNICAL_FAILED`. These technical signals use the same taxonomy as the stop reasons.

## APPROVE is unaffected

This document applies only to an explicit `mode=AUTO` run. In `APPROVE` mode, the default, the workflow stops before the merge with the PR for the user to merge manually; neither A3 nor A4 runs and the close workflow is not invoked automatically.
