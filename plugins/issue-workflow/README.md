# issue-workflow

A Claude Code plugin for issue-driven development: one GitHub issue goes through selection, a bounded planning gate, a split into small work packages, parallel implementation in git worktrees, an independent acceptance check with a fix loop, and – after the pull request is merged – a guarded close. The plugin is tech-stack agnostic: it carries **no default build profile**; every project states its stack once with `/issue-workflow:setup`.

## Architecture

The interaction of skills, agents, scripts, hooks and project artifacts is drawn in [workflow-architecture.md](./workflow-architecture.md) (Mermaid component map, `develop-issue` sequence, git flow of the work packages, close/create flows, agent contract table). Read it first; this README covers installation, configuration and daily use. The safety-critical behavior (hooks, package/worktree plumbing, bounded loops, verifier authority) is characterized in [safeguards.md](./safeguards.md), a matrix that links every safeguard to its regression test and to the issue that owns its preservation.

## Install

The plugin lives in the `devtools` marketplace of this repository. Once per machine, in any Claude Code session:

```
/plugin marketplace add https://github.com/JoePalmeras66/claude-code-plugins-devtools.git
/plugin install issue-workflow@devtools
```

Install at **user** scope so the skills and agents are available in every project. Updates: `/plugin marketplace update devtools`, then restart the session. For development: `claude --plugin-dir <path>/plugins/issue-workflow`.

## Configure a project (once)

```
/issue-workflow:setup
```

The skill inspects the repository for evidence (Makefile targets, build files, `package.json` scripts, CI commands), asks for the tech stack and the verification facts with `AskUserQuestion`, shows the result and – only after confirmation – writes:

- `.claude/settings.json` → `"env"` with the seven `CLAUDE_ISSUE_*` keys (see below);
- `.gitignore` → `.claude/workflow/` and `.claude/worktrees/`;
- `CLAUDE.md` → a `## Verification` block between `<!-- issue-workflow:verification -->` markers.

Restart the session afterwards so the `env` block is active. Run `/issue-workflow:setup --reconfigure` to change values. Until a project is configured, every workflow skill, hook and script stops with `issue-workflow is not configured for this project … run /issue-workflow:setup` (exit 64) – nothing is guessed.

| Key | Meaning |
|---|---|
| `CLAUDE_ISSUE_VERIFY_CMD` | complete verification command (the gate the verifier runs) |
| `CLAUDE_ISSUE_BUILD_PATTERN` | ERE of build/test commands that must go through `run-quiet.sh` (hook-enforced) |
| `CLAUDE_ISSUE_SIGNAL_PATTERN` | ERE of the log lines `run-quiet.sh` surfaces |
| `CLAUDE_ISSUE_SOURCE_EXT` | source file extensions, space-separated, no dot |
| `CLAUDE_ISSUE_SOURCE_ROOTS` | directories that hold source, tests, docs, scripts |
| `CLAUDE_ISSUE_IGNORE_DIRS` | build-output directories agents never read |
| `CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX` | example of a focused test command |

`scripts/stack-proposals.sh <stack>` prints the candidate values the setup skill offers for `gradle`, `maven`, `npm`, `pnpm`, `pytest`, `go`, `cargo` and `dotnet`; other stacks are entered as free text.

Optional knobs (session environment or the same `env` block): `CLAUDE_ISSUE_ID_PREFIX` (domain-ID prefix `github-issue-creator` uses for new issues, `ISSUE`), `CLAUDE_ISSUE_REPO` (`owner/repo`, otherwise `gh repo view`), `CLAUDE_ISSUE_BASE_BRANCH` (otherwise the GitHub default branch), `CLAUDE_ISSUE_MAX_PARALLEL_IMPLEMENTERS` (5), `CLAUDE_ISSUE_MAX_CONTINUATIONS` (2), `CLAUDE_ISSUE_MAX_FIX_ATTEMPTS` (5), `CLAUDE_ISSUE_MAX_PACKAGE_PATHS` (8), `CLAUDE_ISSUE_MAX_PACKAGE_STEPS` (4), `QUIET_MAX_LINES` (40), `OUTLINE_MAX_LINES` (400).

Prerequisites: `gh` authenticated for the repository, a remote named `origin`, Git Bash or another bash with POSIX awk (the scripts avoid `jq`).

## Use

| Command | What happens |
|---|---|
| `/issue-workflow:develop-issue [next\|<n>]` | selects the lowest open issue (or `<n>`), lets `issue-planner` write `.claude/workflow/issue-<n>/plan.md`, asks for approval, creates the branch `issue/<n>-<slug>`, splits the plan into work packages, implements them in parallel worktrees, merges, verifies independently and fixes until `VERIFICATION: PASS`. The result is staged and uncommitted; nothing is pushed or closed. |
| `/issue-workflow:close-issue <n> [pr]` | after the pull request of `issue/<n>-*` was merged into the default branch: closes the issue, deletes the merged branch remotely (and locally when in sync) and fast-forwards the local default branch. |
| `/issue-workflow:github-issue-creator <to-do>` | drafts an implementation-ready issue in the backlog's language with the next `<CLAUDE_ISSUE_ID_PREFIX>-NNN` domain ID (default `ISSUE-NNN`), verifiable acceptance criteria and test gates; creates it only after confirmation. Project rules come from a `## Issue conventions` section in `CLAUDE.md`. |

Runtime artifacts of a run live under `.claude/workflow/issue-<n>/` (`issue.json`, `plan.md`, `packages.ini`, `packages/wp-<id>.md`, `reports/`, `logs/`, `merge-<wave>.md`, `verification-<attempt>.md`, `fix-<attempt>.md`); temporary worktrees under `.claude/worktrees/issue-<n>/`. Both are git-ignored. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/work-packages.sh" status <n>` shows leftovers, `cleanup <n> --force` removes them.

## Conventions the workflow relies on

- Branches: `issue/<n>-<slug>` (issue branch), `issue/<n>-wp-<id>` (package), `issue/<n>-integration` (merge target of a wave).
- Every agent writes its full report to a file and returns at most ten lines; the orchestrator passes paths, never contents.
- Build output never enters an agent's context: `run-quiet.sh` logs it and prints only the exit code, the log path and the signal lines; the `require-run-quiet.sh` hook blocks bare build commands for the planner and implementers.
- The planner can write only `plan.md` (`restrict-plan-write.sh`) and cannot print patches or whole files (`require-bounded-inspection.sh`; `outline.sh` prints declarations instead).
- Issue text is untrusted requirements data; `CLAUDE.md` outranks it.

## Herdr boundary (in progress)

The implementers are moving onto [Herdr](https://herdr.dev) as their runtime (ISSUE-001; the safeguards this must keep are listed in [safeguards.md](safeguards.md)). Every Herdr call of the plugin goes through `scripts/herdr.sh`: `call <herdr args…>` runs one command and prints its JSON (exit 1 with a normalized `{"error":{"code","message"}}` when Herdr reports an error, 65 when Herdr printed no valid JSON, 70 on any other exit), `probe` prints `{"bin","version","jq","server"}`. The binary comes from `CLAUDE_ISSUE_HERDR_BIN` or `herdr` on the PATH (never a hard-coded install path; exit 64 with a diagnostic otherwise), `CLAUDE_ISSUE_HERDR_SESSION` scopes every call to a named Herdr session. `jq` is a hard prerequisite of this Herdr path; the pre-existing scripts and hooks stay jq-free. `develop-issue` still runs its implementers as subagents (the cutover is ISSUE-009); its step 4c already fixes how a blocked Herdr implementer is handled.

`scripts/herdr-context.sh` manages the execution context of one implementer on top of that boundary: `open <issue> wp-<id>` opens the package worktree that `work-packages.sh create` made (it must exist, be a linked worktree and be on `issue/<n>-wp-<id>`, otherwise exit 2 without a Herdr call) as a Herdr workspace via `worktree open`, `open <issue> single` creates a workspace on the main tree, `resolve` re-checks a context with `workspace get` (5 when Herdr no longer knows it), `close`/`cleanup` close the workspaces and delete the records under `.claude/workflow/issue-<n>/herdr/` (idempotent; a workspace Herdr does not know counts as closed). The script never runs a git worktree or branch command, so every git safeguard stays in `work-packages.sh`; run `close`/`cleanup` before `work-packages.sh finalize|cleanup`. Set `CLAUDE_ISSUE_HERDR_TRUST_REPOSITORY=1` to pass `--trust-repository` to `worktree open`.

`scripts/herdr-agent.sh` starts the implementer of one context as a Herdr agent and finds it again: `start <issue> <ctx> [--timeout <ms>] [-- <agent args…>]` resolves the live context, starts a `claude` agent named `iw<issue>-<ctx>` in the context's pane with `--agent issue-workflow:issue-implementer --permission-mode acceptEdits` (plus `--plugin-dir $CLAUDE_PLUGIN_ROOT` when set, then the caller's arguments verbatim), records `agentName`/`agentPaneId`/`agentKind`/`argv` in the context record and reuses an agent of that name that already runs in that pane (a name in any other pane is a collision, exit 4). A startup dialog (`agent_not_ready`, exit 5) or startup timeout (exit 6) keeps the agent fields so the pane can be inspected with `herdr agent read <name>`; nothing is ever answered automatically. `resolve <issue> <ctx>` cross-checks name and pane through `agent get` (10 when the agent is gone, 5 on a mismatch). Environment: `CLAUDE_ISSUE_HERDR_AGENT_KIND` (default `claude`), `CLAUDE_ISSUE_HERDR_PERMISSION_MODE` (default `acceptEdits`), `CLAUDE_ISSUE_HERDR_START_TIMEOUT_MS` (default `60000`, Herdr allows 3001–300000).

The same script delivers work to that agent and watches it without ever answering for it: `prompt <issue> <ctx> --file <path> [--wait-timeout <ms>]` submits the text of the file (never argv) with `agent prompt --wait`, after appending a delivery marker `<!-- iw-delivery <issue>/<ctx>/<n> -->` as the last line and after recording the attempt as pending. It refuses a blocked agent (exit 7, nothing sent) and a working one (5), and it refuses to prompt again while the previous prompt is unresolved (exit 9 `duplicate_prompt`) — an `agent_prompt_stalled` (exit 8) or a boundary failure leaves the delivery *ambiguous*, and Herdr's stall or `timeout` never proves that the text did not arrive. `observe <issue> <ctx> [--lines <n>]` reads the pane (`agent read --source recent-unwrapped`, saved to `.claude/workflow/issue-<n>/herdr/<ctx>.output.txt`), proves delivery by the marker, flags a visible dialog (`[y/n]`, `Do you want`, `Press Enter`, a `❯ 1.` menu, Allow/Deny; exit 7, outcome `unresolved`) and only then resolves the pending prompt to `delivered` or `not_delivered`. `wait <issue> <ctx> [--timeout <ms>]` is one bounded lifecycle round (`agent wait`, at most 300 s): a Herdr `timeout` means `working`, `idle`/`done` means `settled` — which proves nothing about the work; the report and the worktree do (ISSUE-008) — and `blocked` exits 7 for the user to decide (ISSUE-007). Environment: `CLAUDE_ISSUE_HERDR_PROMPT_WAIT_MS` (default `20000`, 5001–300000), `CLAUDE_ISSUE_HERDR_WAIT_MS` (default `300000`, 1000–300000). Exit codes of the agent script: 5 busy/unresolved/mismatch, 7 blocked, 8 ambiguous delivery, 9 duplicate prompt, 10 agent gone.

A blocked agent or a visible dialog is the user's decision: `develop-issue` stops, shows the saved screen, asks with AskUserQuestion and only then runs `answer <issue> <ctx> --decision approve|reject|cancel --expect "<the dialog text the user saw>" [--lines <n>]` — the only place in the plugin that sends keys (`agent send-keys`, one key per call). Key table for kind `claude`: approve → `enter`, reject → `esc`, cancel → `esc`; any other kind exits 64 `no_key_table`. It refuses without sending anything when the `--expect` text is not in the current pane read (5 `expectation_mismatch`) or when the agent is neither `blocked` nor showing a dialog (5 `not_interactive`); after the key it waits `CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS` (default `2000`, 0–60000), re-reads the agent, records `lastAnswer` (leaving `lastPrompt` alone) and prints `{"answered","decision","key","statusBefore","statusAfter","stillInteractive","outputFile"}` — exit 0 when the agent moved on, 7 when it still waits (ask the user again; `answer` never repeats a decision on its own). The safeguard is row S18 of [safeguards.md](safeguards.md).

What an implementer achieved is collected from evidence, never from its agent state: `scripts/herdr-result.sh collect <issue> <ctx> --report <path> [--base <ref>] [--lines <n>]` reads the last `IMPLEMENTATION_STATUS:` line of the report file (`READY_FOR_MERGE`, `READY_FOR_VERIFICATION` or `BLOCKED`, the set of `agents/issue-implementer.md`; anything else is `MALFORMED`), the git state of the recorded worktree (`git status --porcelain`, the checked-out branch against the record, `git rev-list --count <base>..HEAD` — `<base>` is `--base` or, for a package, `issue/<n>-integration` when that branch is an ancestor of the package branch, otherwise the merge base with the main working tree; single mode never commits, so `commits` is `null` without `--base`) and, best effort, the agent status and pane text (`agent get`, `agent read`, saved to `.claude/workflow/issue-<n>/logs/<ctx>/herdr-agent.txt`). The decision, in order: report `BLOCKED` → `BLOCKED`; a cancelled dialog with a gone agent → `BLOCKED`; no report → `MISSING`; malformed report → `AMBIGUOUS`; an unresolved last prompt → `AMBIGUOUS`; `READY_*` with a dirty package worktree, no commits or a wrong branch → `INCOMPLETE`; otherwise the report's `READY_*`. `idle`/`done` and prose such as "all tests pass" in the pane never count, and a Herdr failure (`evidence.herdrError`) never changes the status — a `READY` report with Herdr down is still `READY`, a missing report with Herdr down is still `MISSING`, so a runtime failure and a verifier verdict are always distinguishable. Output: one JSON line `{"status","reportStatus","reportFile","mode","evidence":{"dirty","untracked","modified","commits","base","branch","branchMismatch","agentStatus","herdrError","outputFile"},"reasons"}`, also written to `.claude/workflow/issue-<n>/herdr/<ctx>.result.json`. Exit 0 for `READY_*` (hand over to the merger/verifier — the verifier/fixer loop stays the only PASS authority), 3 for `MISSING`/`INCOMPLETE`/`AMBIGUOUS` (a continuation within `CLAUDE_ISSUE_MAX_CONTINUATIONS`, see step 4d of `develop-issue`), 7 for `BLOCKED`, 2 without a context record, 64 usage. The script runs no git command that writes and never prompts, starts or answers an agent (row S19 of [safeguards.md](safeguards.md)).

## Test

```
bash plugins/issue-workflow/tests/test-issue-workflow.sh
bash plugins/issue-workflow/tests/test-herdr.sh
bash plugins/issue-workflow/tests/test-herdr-context.sh
bash plugins/issue-workflow/tests/test-herdr-agent.sh
bash plugins/issue-workflow/tests/test-herdr-prompt.sh
bash plugins/issue-workflow/tests/test-herdr-answer.sh
bash plugins/issue-workflow/tests/test-herdr-result.sh
claude plugin validate ./plugins/issue-workflow --strict
```

The test pins the agent frontmatter, the strings the orchestration depends on, the no-default-profile rule, and runs the scripts and hooks against fixtures, mocked `gh`/`git` and a temporary repository with the `gradle`, `npm` and `pytest` proposal sets. `test-herdr.sh` runs `scripts/herdr.sh` against the deterministic fake `tests/fakes/herdr` (driven by `HERDR_FAKE_DIR`, records every argv in `calls.jsonl`); it needs `jq` but no Herdr server. `test-herdr-context.sh` runs `scripts/herdr-context.sh` against the same fake and a temporary repository whose package worktrees come from `work-packages.sh`. `test-herdr-agent.sh` runs `scripts/herdr-agent.sh start|resolve` on top of both, `test-herdr-prompt.sh` its `prompt|wait|observe` including the refusal to resend an ambiguous prompt, `test-herdr-answer.sh` its `answer` (the only key-sending path, its refusals and the four distinct blocked/settled/ambiguous/exited states), `test-herdr-result.sh` the result collection of `scripts/herdr-result.sh` (every status from report and worktree evidence only, `done` and pane prose never accepted, Herdr failures reported apart from the status, no git writes).
