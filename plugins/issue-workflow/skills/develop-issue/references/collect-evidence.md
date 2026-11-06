# Collecting implementer results

In `AUTO`, before accepting a collected implementer report or result, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/role-recovery.sh" fence <number> <ctx> --attempt <attempt>` with the attempt that produced it. Exit 5 discards that output; await the current attempt without asking the user. The same holds for `herdr-result.sh collect` exit 5 `STALE_ATTEMPT`; its exit 6 means collect again. Downstream steps read the canonical report path only (section R).

A settled agent is not a result: idle or done never proves correctness, and nothing the agent printed in its pane is a status. The status of an implementation comes from evidence only — the `IMPLEMENTATION_STATUS:` line of the report file and the git state of the worktree — through one Bash call per context after the lifecycle wait settled:

`bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-result.sh" collect <number> <ctx> --report <absolute report path> [--base <baseCommit>]` (pass the package's `baseCommit` of step 4b.1 as `--base`; it resolves in the main repository). Read only its exit code and the `status` of its one JSON line; the full evidence is in `.claude/worktrees/workflow/issue-<number>/herdr/<ctx>.result.json` and the agent's pane text in `.claude/worktrees/workflow/issue-<number>/logs/<ctx>/herdr-agent.txt` — name those paths, never read them.

In `AUTO`, after an accepted implementer result, record `checkpoint package_complete` (Execution ledger section of `auto-contract.md`).
