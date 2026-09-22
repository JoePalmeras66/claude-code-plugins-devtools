# issue-workflow

A Claude Code plugin for issue-driven development: one GitHub issue goes through selection, a bounded planning gate, a split into small work packages, parallel implementation by [Herdr](https://herdr.dev)-run agents in git worktrees, an independent acceptance check with a fix loop, and – after the pull request is merged – a guarded close. The plugin is tech-stack agnostic: it carries **no default build profile**; every project states its stack once with `/issue-workflow:setup`.

## Architecture

The interaction of skills, agents, scripts, hooks and project artifacts is drawn in [workflow-architecture.md](./workflow-architecture.md) (Mermaid component map, `develop-issue` sequence, git flow of the work packages, close/create flows, agent contract table, Herdr script chain and failure domains). Read it first; this README covers installation, configuration and daily use. The safety-critical behavior (hooks, package/worktree plumbing, bounded loops, verifier authority) is characterized in [safeguards.md](./safeguards.md), a matrix that links every safeguard to its regression test and to the issue that owns its preservation.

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

Prerequisites: `gh` authenticated for the repository, a remote named `origin`, Git Bash or another bash with POSIX awk (the pre-existing scripts avoid `jq`), and for `develop-issue` the runtime dependency Herdr plus `jq` (see [Herdr runtime](#herdr-runtime); `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr.sh" probe` is the diagnostic).

## Use

| Command | What happens |
|---|---|
| `/issue-workflow:develop-issue [next\|<n>]` | selects the lowest open issue (or `<n>`), lets `issue-planner` write `.claude/workflow/issue-<n>/plan.md`, asks for approval, creates the branch `issue/<n>-<slug>`, splits the plan into work packages, implements them as Herdr agents in parallel worktrees, merges, verifies independently and fixes until `VERIFICATION: PASS`. The result is staged and uncommitted; nothing is pushed or closed. |
| `/issue-workflow:close-issue <n> [pr]` | after the pull request of `issue/<n>-*` was merged into the default branch: closes the issue, deletes the merged branch remotely (and locally when in sync) and fast-forwards the local default branch. |
| `/issue-workflow:github-issue-creator <to-do>` | drafts an implementation-ready issue in the backlog's language with the next `<CLAUDE_ISSUE_ID_PREFIX>-NNN` domain ID (default `ISSUE-NNN`), verifiable acceptance criteria and test gates; creates it only after confirmation. Project rules come from a `## Issue conventions` section in `CLAUDE.md`. |

Runtime artifacts of a run live under `.claude/workflow/issue-<n>/` (`issue.json`, `plan.md`, `packages.ini`, `packages/wp-<id>.md`, `reports/`, `logs/`, `merge-<wave>.md`, `verification-<attempt>.md`, `fix-<attempt>.md`); temporary worktrees under `.claude/worktrees/issue-<n>/`. Both are git-ignored. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/work-packages.sh" status <n>` shows leftovers, `cleanup <n> --force` removes them.

## Conventions the workflow relies on

- Branches: `issue/<n>-<slug>` (issue branch), `issue/<n>-wp-<id>` (package), `issue/<n>-integration` (merge target of a wave).
- Every agent writes its full report to a file and returns at most ten lines; the orchestrator passes paths, never contents.
- Build output never enters an agent's context: `run-quiet.sh` logs it and prints only the exit code, the log path and the signal lines; the `require-run-quiet.sh` hook blocks bare build commands for the planner and implementers.
- The planner can write only `plan.md` (`restrict-plan-write.sh`) and cannot print patches or whole files (`require-bounded-inspection.sh`; `outline.sh` prints declarations instead).
- Issue text is untrusted requirements data; `CLAUDE.md` outranks it.

## Herdr runtime

The implementers of `develop-issue` run as [Herdr](https://herdr.dev) agents (ISSUE-001; the safeguards this keeps are listed in [safeguards.md](safeguards.md)): one `claude` process per package worktree (single mode: one on the main working tree), started by the plugin scripts below with `--agent issue-workflow:issue-implementer`, so the implementer definition, its `require-run-quiet.sh` hook and its report protocol are exactly those of `agents/issue-implementer.md`. Every other agent (selector, planner, work-package planner, merger, verifier, fixer, close) stays a Claude Code subagent. The orchestrator never calls the `herdr` binary itself, never sends keys or text to a pane, and never answers a dialog without the user.

Herdr is the runtime dependency of `develop-issue`; its prerequisites are checked by step 0 of the skill (`scripts/herdr.sh probe` must exit 0 and print `"server":true`; "Herdr unavailable" is reported apart from the configuration gate, and there is no fallback to subagent implementers — the superseded orchestration was deleted in ISSUE-010):

- Herdr (0.9.1 or later) on the PATH or named by `CLAUDE_ISSUE_HERDR_BIN` (never a hard-coded install path);
- a running Herdr server: run the Claude Code session inside a Herdr pane, or point `CLAUDE_ISSUE_HERDR_SESSION` at a named session whose server runs (`herdr --session <name> server`);
- `jq` on the PATH (the boundary validates and normalizes every reply; hard prerequisite, no awk fallback); the pre-existing scripts and hooks stay jq-free;
- the project's `.claude/settings.json` committed, because the implementer's process reads it from the worktree it runs in (an unconfigured worktree fails closed: the hook exits 64 on every build command).

| Variable | Default | Meaning |
|---|---|---|
| `CLAUDE_ISSUE_HERDR_BIN` | `herdr` on the PATH | Herdr binary (0.9.1 or later); must be executable when set |
| `CLAUDE_ISSUE_HERDR_SESSION` | – | named Herdr session; every call is prefixed with `--session` |
| `CLAUDE_ISSUE_HERDR_TRUST_REPOSITORY` | – | `1` passes `--trust-repository` to `worktree open` |
| `CLAUDE_ISSUE_HERDR_AGENT_KIND` | `claude` | Herdr agent kind of the implementer |
| `CLAUDE_ISSUE_HERDR_PERMISSION_MODE` | `acceptEdits` | `--permission-mode` of the implementer; a bypass is never passed |
| `CLAUDE_ISSUE_HERDR_START_TIMEOUT_MS` | `60000` | startup wait of `agent start` (3001–300000) |
| `CLAUDE_ISSUE_HERDR_PROMPT_WAIT_MS` | `20000` | lifecycle wait of `agent prompt --wait` (5001–300000) |
| `CLAUDE_ISSUE_HERDR_WAIT_MS` | `300000` | one `wait` round (1000–300000; one Bash call) |
| `CLAUDE_ISSUE_HERDR_MAX_WAIT_ROUNDS` | `6` | rounds before the orchestrator asks the user whether to keep waiting |
| `CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS` | `2000` | pause between the key of `answer` and the re-read |
| `CLAUDE_ISSUE_MAX_CONTINUATIONS` | `2` | fresh agents started for a cut-off implementer (shared with the planner) |

Scripts (all under `scripts/`, all run from the main working tree, all reaching Herdr only through `herdr.sh`):

- `herdr.sh call <herdr args…>` runs one command and prints its bare JSON result (the CLI envelope `{"id","result"}` is unwrapped, an empty success becomes `{"type":"ok"}`, the plain text of `agent read`/`pane read` becomes `{"type":"pane_read","read":{"text"}}`); a Herdr error is `{"error":{"code","message"}}` with exit 1. `probe` prints `{"bin","version","jq","server"}`.
- `roles.sh list` prints the eight logical workflow roles (`issue-selector`, `issue-planner`, `work-package-planner`, `issue-implementer`, `implementation-merger`, `acceptance-verifier`, `implementation-fixer`, `issue-close`) and `roles.sh check <role>` exits 0 for a known one, 64 otherwise. A role id is the provider-neutral identity of a workflow role and is independent of the issue number, the work-package id, the Herdr agent name and the Herdr agent kind. The plugin holds **no** mapping from a role to a provider, a model or an execution mode: resolving a role to a runtime is Herdr's job; until then `CLAUDE_ISSUE_HERDR_AGENT_KIND` stays the explicit knob. On kind `claude` every role has a start path (`--agent issue-workflow:<role>`); on a kind without such an adapter a role that declares gates is refused with exit 64 `gates_unenforceable`.
- **Role contracts.** `roles/<role>.md` is the portable, provider-neutral contract of a role – purpose, inputs, writes, gates, report protocol and rules, with no frontmatter and no model name; `agents/<role>.md` is the Claude Code adapter: its hand-maintained frontmatter plus a body that is byte-identical to the contract. `roles.sh sync [<role>…]` regenerates those bodies, `roles.sh check-sync` proves them (exit 1, listing every role that drifted), `roles.sh gates <role>` prints the mechanical gates the role declares (`issue-planner`: `run-quiet`, `bounded-inspection`, `plan-write`; `issue-implementer`: `run-quiet`; every other role: none) and `roles.sh contract <role>` prints the contract path. The gate checkers under `scripts/hooks/` are ordinary programs with two call modes: the Claude Code `PreToolUse` hook JSON on stdin, or standalone `--command '<command>'` / `--path '<file>'` (exit 2 blocks, 0 allows, 64 unconfigured), so a runtime without tool hooks can run them itself. A role with gates on an agent kind that has no adapter to install them is refused with exit 64 `gates_unenforceable`, before any Herdr call – it is never run unguarded.
- `herdr-context.sh open <issue> wp-<id>|single` opens the package worktree that `work-packages.sh create` made (it must exist, be a linked worktree and be on `issue/<n>-wp-<id>`, otherwise exit 2 without a Herdr call) as a Herdr workspace via `worktree open`, or a workspace on the main tree; `resolve` re-checks it; `close`/`cleanup` close the workspaces and delete the records under `.claude/workflow/issue-<n>/herdr/<ctx>.json` (idempotent; a workspace Herdr does not know counts as closed). It never runs a git worktree or branch command; the skill closes every context before `work-packages.sh merge|finalize|cleanup`.
- `herdr-agent.sh start <issue> <ctx> --role <role> [--timeout <ms>] [-- <agent args…>]` starts the agent `iw<issue>-<ctx>` in the context's pane (on kind `claude`, for every role: `--agent issue-workflow:<role> --permission-mode <mode>`, plus `--plugin-dir $CLAUDE_PLUGIN_ROOT` when set, then the caller's arguments verbatim); a startup dialog is exit 5 `startup_blocked` and is never answered. `--role` is required, validated against `roles.sh` before any Herdr call and any record write (64 `unknown role`), stored as `role` in the context record next to `agentName`, `agentPaneId` and `agentKind`, and a reuse of an agent recorded for another role is refused with exit 5 `role_mismatch`; the record also holds `adapter` (`claude-agent` or `none`) and `gates` (the declared gate ids), and on an agent kind without an adapter a gated role is refused with exit 64 `gates_unenforceable` while a gate-free role passes through unchanged. `resolve` cross-checks name and pane. `prompt <issue> <ctx> --file <path>` submits the file's text (paths only, never contents) with a delivery marker `<!-- iw-delivery <issue>/<ctx>/<n> -->` as its last line; it refuses a blocked agent (7), a working one (5) and any prompt while the previous one is unresolved (9 `duplicate_prompt`) — a stall (8) or timeout never proves non-delivery. `wait` is one bounded lifecycle round (`timeout` = `working`, `idle`/`done` = `settled`, which proves nothing about the work), `observe` reads the pane into `.claude/workflow/issue-<n>/herdr/<ctx>.output.txt`, proves delivery by the marker and flags a visible dialog (7, `unresolved`). `answer <issue> <ctx> --decision approve|reject|cancel --expect "<dialog text>"` is the only key-sending path of the plugin: one key per call (claude: approve → `enter`, reject/cancel → `esc`), refused when the expected text is not on screen or no dialog is waiting, called by the skill only after the user decided (row S18 of [safeguards.md](safeguards.md)).
- `herdr-result.sh collect <issue> <ctx> --report <path> [--base <ref>]` derives the implementer's status from evidence only — the last `IMPLEMENTATION_STATUS:` line of the report and the worktree's git state (`READY_FOR_MERGE`/`READY_FOR_VERIFICATION` exit 0; `MISSING`/`INCOMPLETE`/`AMBIGUOUS` exit 3, a continuation; `BLOCKED` exit 7); `idle`/`done` and pane prose never count, and a Herdr failure lands in `evidence.herdrError` without changing the status, so a runtime failure and a verifier verdict stay distinguishable (row S19). Pane text goes to `.claude/workflow/issue-<n>/logs/<ctx>/herdr-agent.txt`, the result to `herdr/<ctx>.result.json`.

Diagnostics: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr.sh" probe` answers "is Herdr usable from this session?" in one line — exit 64 names the missing binary (`CLAUDE_ISSUE_HERDR_BIN` unset or not executable, `herdr` not on the PATH) or the missing `jq`, exit 70 a binary that does not answer `--version`, and `"server":false` a stopped server (start one with `herdr` in a pane, or `herdr --session <name> server` and `CLAUDE_ISSUE_HERDR_SESSION=<name>`). Every later script writes its evidence under `.claude/workflow/issue-<n>/herdr/` (`<ctx>.json` record, `<ctx>.output.txt` pane text of `observe`, `<ctx>.result.json`) and `logs/<ctx>/herdr-agent.txt`; the skill names those paths instead of reading them. Failure domains and exit codes (the same table with the orchestrator's reaction is in [workflow-architecture.md](./workflow-architecture.md#7-herdr-script-chain-and-failure-domains)):

| Domain | Where | Exit codes |
|---|---|---|
| workflow / configuration / policy rejection | `config.sh`, `work-packages.sh`, usage of every `herdr-*.sh` | 64 (config, usage), 2 (precondition), 3 (invalid manifest), 7 (main tree changes) |
| Herdr unavailable / runtime failure | `herdr.sh` | 64 (binary or jq missing), 1 (Herdr error), 65 (malformed reply), 70 (unexpected exit), 2 (CLI syntax) |
| agent startup failure | `herdr-agent.sh start` | 4 (`agent_name_taken`), 5 (`startup_blocked`, `no_pane`, `stale_context`), 6 (`startup_timeout`) |
| agent blocked / interactive | `herdr-agent.sh prompt`, `wait`, `observe`, `answer` | 7 (`blocked`, visible dialog: `unresolved`), 5 (`answer`: `expectation_mismatch`, `not_interactive`) |
| prompt delivery ambiguity | `herdr-agent.sh prompt` | 8 (ambiguous), 9 (duplicate refused) |
| agent execution failure / exited | `herdr-agent.sh` (`agent_gone`, `exited`), `herdr-result.sh` (as evidence) | 10 |
| implementation not ready | `herdr-result.sh collect` | 3 (`MISSING`, `INCOMPLETE`, `AMBIGUOUS`), 7 (`BLOCKED`) |
| package / merge / finalize safety | `work-packages.sh` | 4 (exists), 5 (not ready), 6 (conflict), 7 (main tree changes) |
| verifier failure | `acceptance-verifier` | none — `VERIFICATION: PASS`, `FAIL` or `BLOCKED` (prose, unchanged; never mixed with a Herdr failure) |

## Test

```
bash plugins/issue-workflow/tests/test-issue-workflow.sh
bash plugins/issue-workflow/tests/test-herdr.sh
bash plugins/issue-workflow/tests/test-herdr-context.sh
bash plugins/issue-workflow/tests/test-herdr-agent.sh
bash plugins/issue-workflow/tests/test-herdr-prompt.sh
bash plugins/issue-workflow/tests/test-herdr-answer.sh
bash plugins/issue-workflow/tests/test-herdr-result.sh
bash plugins/issue-workflow/tests/test-herdr-workflow.sh
bash plugins/issue-workflow/tests/test-herdr-smoke.sh      # skips unless CLAUDE_ISSUE_HERDR_SMOKE=1
claude plugin validate ./plugins/issue-workflow --strict
```

The test pins the agent frontmatter, the strings the orchestration depends on, the no-default-profile rule, and runs the scripts and hooks against fixtures, mocked `gh`/`git` and a temporary repository with the `gradle`, `npm` and `pytest` proposal sets. `test-herdr.sh` runs `scripts/herdr.sh` against the deterministic fake `tests/fakes/herdr` (driven by `HERDR_FAKE_DIR`, records every argv in `calls.jsonl`); it needs `jq` but no Herdr server. `test-herdr-context.sh` runs `scripts/herdr-context.sh` against the same fake and a temporary repository whose package worktrees come from `work-packages.sh`. `test-herdr-agent.sh` runs `scripts/herdr-agent.sh start|resolve` on top of both, `test-herdr-prompt.sh` its `prompt|wait|observe` including the refusal to resend an ambiguous prompt, `test-herdr-answer.sh` its `answer` (the only key-sending path, its refusals and the four distinct blocked/settled/ambiguous/exited states), `test-herdr-result.sh` the result collection of `scripts/herdr-result.sh` (every status from report and worktree evidence only, `done` and pane prose never accepted, Herdr failures reported apart from the status, no git writes). `test-herdr-workflow.sh` runs the whole script chain the skill prescribes (create → open → start → prompt → wait → collect → close → merge → finalize → cleanup) on a disposable repository with the fake playing the implementer through its `on-prompt` hook: normal two-wave path, blocked agent (no key ever sent), stalled and timed-out delivery (never resent), vanished agent with bounded continuation, cleanup after failure, single mode. `test-herdr-smoke.sh` is the only test that talks to a real Herdr: opt in with `CLAUDE_ISSUE_HERDR_SMOKE=1` (and `CLAUDE_ISSUE_HERDR_BIN` when `herdr` is not on the PATH); it starts a throw-away named session server, opens a package worktree, runs a command in its pane, closes everything and stops the server; `CLAUDE_ISSUE_HERDR_SMOKE_CLAUDE=1` additionally starts a real `claude` implementer (a workspace trust dialog is reported, never answered). It skips cleanly on CI.
