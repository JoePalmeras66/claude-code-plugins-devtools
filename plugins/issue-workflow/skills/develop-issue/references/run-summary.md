# Run summary, phase timings and AUTO resume

Run summary: record the decisions of this run in `.claude/worktrees/workflow/issue-<number>/workflow-summary.json`, only through `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" start|ensure|set|timing|stop|complete <number> …` at the points the steps below name. It is an audit index only: never read it back for a decision (the one exception is the `ledger_corrupt` check of the Execution ledger section of `auto-contract.md`), never pass it to an agent, and never write free text into it, only enum codes, SHAs, numbers, URLs, timestamps and the script's stop reason codes. No cleanup of this workflow (step 3, `herdr-context.sh cleanup`, `work-packages.sh cleanup`) deletes it.

Phase timings: only through `bash "${CLAUDE_PLUGIN_ROOT}/scripts/workflow-summary.sh" timing <number> start|finish|skip <phase> [<attempt>] [at=<YYYY-MM-DDTHH:MM:SSZ>]`, with the phases `preflight`, `selection`, `planning`, `packagePlanning`, `implementation`, `integration`, `acceptanceVerification <attempt>` and `fix <attempt>`. `stop <number> <reason>` aborts the running phase and `complete <number>` finishes the total, so no step closes a phase on a stop path.

A summary or timing call that exits non-zero is reported (command and exit code) in the final summary and changes nothing else: never a gate, a verdict, the mode, a retry or the next step.

In the final summary, print the result of `bash "${CLAUDE_PLUGIN_ROOT}/scripts/usage-pause.sh" status <number>` so each context's usage pause and resume cycles are visible. This status is for reporting only and never decides a gate or the next step.

In `AUTO`, before the first summary call of a run and on resume, follow Ledger start and Resume in the Execution ledger section of `${CLAUDE_PLUGIN_ROOT}/auto-contract.md`. `APPROVE` makes no ledger call.
