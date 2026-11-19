<!-- issue-workflow:verification -->
## Verification

- Stack: Bash scripts (no build tool)
- Complete verification command: `for t in plugins/issue-workflow/tests/test-*.sh; do bash "$t" || exit 1; done`
- Parallel verification command: `bash plugins/issue-workflow/scripts/wsl-gate.sh` (the verifier runs it instead of the complete verification command; it runs `parallel-gate.sh` over `plugins/issue-workflow/tests/test-*.sh` in WSL2 `Ubuntu` (`CLAUDE_ISSUE_WSL_DISTRO`) on a snapshot of the working tree and falls back to the native `parallel-gate.sh`; serial-only files are marked `# issue-workflow: serial-only`)
- Focused test command: `bash plugins/issue-workflow/tests/test-herdr-agent.sh`
- Source roots: plugins herdr-plugins .github (extensions: sh md json toml ini yml)
- Never read build output: .claude/worktrees
- Test inventory: plugins/issue-workflow/tests/inventory/test-inventory.json (CLAUDE_ISSUE_TEST_INVENTORY; selective mode active, rollback: shadow, evidence in plugins/issue-workflow/timing/selective-active.md; coverage-checked by tests/test-repo-test-inventory.sh)
- Workflow skills: `/issue-workflow:develop-issue [next|issue-number] [mode=APPROVE|mode=AUTO]`, `/issue-workflow:atomic-commits-and-open-pr <issue-number> [mode=APPROVE|mode=AUTO]`, `/issue-workflow:close-issue [issue-number] [pr-number]`, `/issue-workflow:github-issue-creator <to-do>`; runtime artifacts live under `.claude/worktrees/workflow/issue-<number>/` and worktrees under `.claude/worktrees/issue-<number>/` (both git-ignored).
<!-- /issue-workflow:verification -->

## Releasing issue-workflow

Every change to a shipped file under `plugins/issue-workflow/` (everything except `plugins/issue-workflow/tests/`) requires a semantically greater version in `plugins/issue-workflow/.claude-plugin/plugin.json`. `claude plugin update` reuses `cache/<version>`, so installed caches otherwise stay stale. `plugins/issue-workflow/tests/test-plugin-version-bump.sh` enforces this rule. When bumping the version, also update the released-version check in `plugins/issue-workflow/tests/test-issue-workflow.sh`.
