<!-- issue-workflow:verification -->
## Verification

- Stack: Bash scripts (no build tool)
- Complete verification command: `for t in plugins/issue-workflow/tests/test-*.sh; do bash "$t" || exit 1; done`
- Parallel verification command: `bash plugins/issue-workflow/scripts/parallel-gate.sh plugins/issue-workflow/tests/test-*.sh` (the verifier runs it instead of the complete verification command; serial-only files are marked `# issue-workflow: serial-only`)
- Focused test command: `bash plugins/issue-workflow/tests/test-herdr-agent.sh`
- Source roots: plugins herdr-plugins .github (extensions: sh md json toml ini yml)
- Never read build output: .claude/worktrees
- Workflow skills: `/issue-workflow:develop-issue [next|issue-number] [mode=APPROVE|mode=AUTO]`, `/issue-workflow:atomic-commits-and-open-PR <issue-number> [mode=APPROVE|mode=AUTO]`, `/issue-workflow:close-issue [issue-number] [pr-number]`, `/issue-workflow:github-issue-creator <to-do>`; runtime artifacts live under `.claude/worktrees/workflow/issue-<number>/` and worktrees under `.claude/worktrees/issue-<number>/` (both git-ignored).
<!-- /issue-workflow:verification -->
