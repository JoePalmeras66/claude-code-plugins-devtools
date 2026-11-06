# Permission inventory and least-privilege matrix

This file lists every permission the issue-workflow needs, phase by phase. It is backed by the repository: the command shapes come from `skills/*/SKILL.md`, `roles/*.md`, `auto-completion.md` and `scripts/*.sh`, and the tool lists come from `agents/*.md`. `scripts/permissions.sh` turns the matrix into Claude Code `permissions.allow` rules (`permissions.sh list all` prints the catalogue). `/issue-workflow:setup` merges them into the project's committed `.claude/settings.json` (step `6a. Permissions`). `tests/test-permissions.sh` checks the catalogue, the merge and the gates.

## Lifecycle

- **Install** (`/plugin install issue-workflow@devtools`, user scope) makes the skills, agents and scripts available in every project. It cannot write project files, and a plugin cannot ship `permissions`, so the native install never changes a project.
- **Setup** (`/issue-workflow:setup`) is the mandatory finalization step for each project. After the `env` configuration it runs `permissions.sh plan`, shows what would change, and asks for approval. Only then does `permissions.sh apply` add the approved rules to `permissions.allow`. A rerun (also `--reconfigure`, or setup on an already configured project) adds only missing rules, never duplicates.
- **Target file:** only the project's `.claude/settings.json`. It is committed, so every package worktree and every Herdr-started claude role reads the same rules. `.claude/settings.local.json` and `~/.claude/settings.json` are never written. A broader rule from an earlier manual setup (for example `Bash(bash *.claude/plugins/cache/devtools/issue-workflow/*/scripts/*)` in user settings) is reported as `legacy` and never removed automatically.

## Tiers

| Tier / id | Rules | Default |
|---|---|---|
| `base` | one rule per orchestration script (`workflow-summary.sh`, `herdr-result.sh`, `herdr-context.sh`, `herdr-agent.sh`, `herdr.sh`, `roles.sh`, `work-packages.sh`, `select-issue-save.sh`, `select-issue.sh`, `outline.sh`, `stack-proposals.sh`, `dev-server.sh`, `repo-inventory.sh` — `repo-inventory.sh ensure` only) under the versioned cache root and the `--plugin-dir` root, quoted or unquoted; `codex-auth.sh status`; `atomic-pr.sh verified\|wait-ci\|gate`; `ci-workflow.sh status`; `Read(**/.claude/worktrees/workflow/**)`; `gh issue list\|view`, `gh repo view`, `gh pr view\|list\|checks`; `git status\|diff\|log\|rev-parse\|worktree list\|branch --show-current`; `run-quiet.sh` narrowed to the focused-test prefix (`--focused`) | offered as one group, written only after `Add them` |
| `local-git` | `git add`, `git commit`, `git switch`, `git merge` | opt-in |
| `push-pr` | `atomic-pr.sh prepare` (commit, push, open the PR) | opt-in |
| `ci-fallback` | `atomic-pr.sh local-gate` (runs the full gate on the PR head), `ci-workflow.sh disable\|enable` (changes workflow state) | opt-in |
| `merge` | `atomic-pr.sh merge` (merges the PR after its gate) | opt-in |
| `close` | `close-issue.sh` (closes the issue, deletes the merged branch); also covers its fast-forward push of `CLAUDE_ISSUE_SYNC_BRANCHES`, raw `git push` stays unprovisioned | opt-in |
| `issue-create` | `gh issue create` | opt-in |

Opt-in ids are added only when the user selects them in setup's second question, where none is preselected. Rules already in `permissions.deny` or `permissions.ask` are never added, and deny always takes precedence in Claude Code.

## Phases

Columns: role, Claude tools (`agents/<role>.md`), concrete command shapes, rule id and tier, whether a prompt remains, and where enforcement happens. "acceptEdits" means the Herdr claude adapter's `--permission-mode acceptEdits` (`CLAUDE_ISSUE_HERDR_PERMISSION_MODE`).

### Setup / configure

| Role | Claude tools | Command shapes | Rule id + tier | Interactive? | Enforcement point |
|---|---|---|---|---|---|
| main session (`/issue-workflow:setup`) | Read, Write, Edit, Bash, AskUserQuestion | `ls`, `grep`, `stack-proposals.sh list\|<stack>\|detect`, `permissions.sh plan\|apply`, `herdr.sh probe` | `stack-proposals` base, `herdr` base; `permissions.sh` none | yes: every write, `permissions.sh apply` | AskUserQuestion confirmations; `permissions.sh` exit 65 on malformed JSON |

### Select / create issue

| Role | Claude tools | Command shapes | Rule id + tier | Interactive? | Enforcement point |
|---|---|---|---|---|---|
| orchestrator (`develop-issue`) | Bash | `select-issue-save.sh`, `select-issue.sh`, `gh issue list`, `gh issue view`, `gh repo view` | `select-issue-save`, `select-issue`, `gh-read` base | no | permission rule |
| `issue-selector` | Bash | `gh issue list\|view` | `gh-read` base | no | permission rule; acceptEdits |
| main session (`github-issue-creator`) | Bash | `gh issue create` | `issue-create` opt-in | yes unless opted in | permission rule; skill confirmation |

### Plan / work-package plan

| Role | Claude tools | Command shapes | Rule id + tier | Interactive? | Enforcement point |
|---|---|---|---|---|---|
| `issue-planner` | Read, Grep, Glob, Bash, Write, Edit | `outline.sh`, `git log\|diff --stat`, Write of `plan.md`/`plan/*.md`, Read of `INVENTORY` (`.claude/worktrees/workflow/inventory/inventory.md`) | `outline`, `git-read`, `artifact-read` base (the `INVENTORY` read goes through `artifact-read`) | Write: no (acceptEdits) | PreToolUse gates `plan-write` (`restrict-plan-write.sh`), `run-quiet`, bounded inspection |
| `work-package-planner` | Read, Grep, Glob, Bash, Write, Agent | `work-packages.sh waves\|route`, Read of `.claude/worktrees/workflow/**` | `work-packages`, `artifact-read` base | no | permission rule; script validation (exit 3) |
| orchestrator | Bash | `workflow-summary.sh set\|timing\|start\|stop`, `herdr-agent.sh start\|prompt\|wait\|observe\|answer`, `herdr-context.sh`, `herdr-result.sh`, `herdr.sh profile`, `roles.sh`, `repo-inventory.sh ensure` (step 2, before the planner; never reads the inventory) | the matching script ids (`repo-inventory` for the inventory), base | no | permission rule; APPROVE plan gate |

### Implement (single and packages)

| Role | Claude tools | Command shapes | Rule id + tier | Interactive? | Enforcement point |
|---|---|---|---|---|---|
| `issue-implementer` | Read, Edit, Write, Grep, Glob, Bash, Agent | `run-quiet.sh <log> <focused test>`, `git status --short`, `git diff --stat`, `git log --oneline`, Read of spec/report under `.claude/worktrees/workflow/` | `focused-test`, `git-read`, `artifact-read` base; `git add\|commit` = `local-git` opt-in | Edit/Write: no (acceptEdits); commit: yes unless opted in | PreToolUse gates `run-quiet`, `no-full-gate`; `work-packages.sh commit` owned-path check |
| orchestrator | Bash | `work-packages.sh create\|status\|commit\|merge\|finalize\|cleanup` (git worktrees, local branches only, never push) | `work-packages` base | no | script preconditions (exit 4/5/6/7) |
| delegate `codex:*` | via subagent | `codex-auth.sh status` | `codex-auth-status` base | `codex-auth.sh ensure`: yes, never provisioned | role contract; Codex runtime grants |

### Integrate and fix

| Role | Claude tools | Command shapes | Rule id + tier | Interactive? | Enforcement point |
|---|---|---|---|---|---|
| `implementation-merger` | Read, Edit, Write, Grep, Glob, Bash, Agent | `work-packages.sh merge\|finalize`, `git status\|diff`, focused tests via `run-quiet.sh` | `work-packages`, `git-read`, `focused-test` base; `git merge` = `local-git` opt-in | conflict edits: no (acceptEdits) | script exit 6 on conflicts |
| `implementation-fixer` | Read, Edit, Write, Grep, Glob, Bash, Agent | `run-quiet.sh <log> <focused test>`, `git diff --stat` | `focused-test`, `git-read` base | no | PreToolUse gates `run-quiet`, `no-full-gate` |

### Verify

| Role | Claude tools | Command shapes | Rule id + tier | Interactive? | Enforcement point |
|---|---|---|---|---|---|
| `acceptance-verifier` | Read, Grep, Glob, Bash, Write, Agent, ToolSearch, 14 `mcp__claude-in-chrome__*` tools | the complete verification command, focused tests, `dev-server.sh start\|stop`, browser checks and the one browser probe before attempt 1 (`role-browser-probe`, same role; only when `BROWSER_REQUIRED` is not `no`) | `dev-server`, `focused-test`, `git-read` base; the full gate and `mcp__claude-in-chrome__*` come from `--allowedTools`, not from `permissions.allow` | no | adapter `--allowedTools` (`claude_adapter_argv`): `Bash(<CLAUDE_ISSUE_VERIFY_CMD>)`, `CLAUDE_ISSUE_VERIFIER_BASH_ALLOW` prefixes, and `--chrome` plus the chrome tools only when `browser-capability.sh classification <issue>` is not `no` (yes, missing or malformed keep them) |

### PR, CI, merge, close

| Role | Claude tools | Command shapes | Rule id + tier | Interactive? | Enforcement point |
|---|---|---|---|---|---|
| main session (`atomic-commits-and-open-pr`) | Bash | `atomic-pr.sh verified\|wait-ci\|gate`, `gh pr view\|checks` | `atomic-pr-read`, `gh-read` base | no | permission rule; APPROVE/AUTO gate |
| same | Bash | `ci-workflow.sh status` | `ci-workflow-status` base | no | reads the configured workflow state |
| same | Bash | `ci-workflow.sh disable\|enable` | `ci-fallback` opt-in | yes unless opted in | changes the configured workflow state |
| same | Bash | `atomic-pr.sh local-gate <issue> <pr> <commit>` | `ci-fallback` opt-in | yes unless opted in | runs the full verification command on the PR head and writes evidence |
| same | Bash | `atomic-pr.sh prepare` (commit + push + PR) | `push-pr` opt-in | yes unless opted in | `atomic-pr.sh verified` precondition |
| same | Bash | `atomic-pr.sh merge` | `merge` opt-in | yes unless opted in | `atomic-pr.sh gate` (CI on exact head) |
| `issue-close` / `close-issue` | Bash | `close-issue.sh` (`gh issue close`, branch cleanup after merge) | `close` opt-in | yes unless opted in | script checks the PR is merged; the fast-forward push of `CLAUDE_ISSUE_SYNC_BRANCHES` runs only inside `close-issue.sh`, so `close` covers it, `permissions.sh` needs no change and raw `git push` stays unprovisioned |

## Claude tool permissions vs `CLAUDE_ISSUE_VERIFIER_BASH_ALLOW`

- Project `permissions.allow` (written by setup) applies to every claude role in the project and its worktrees, and to the main session.
- `CLAUDE_ISSUE_VERIFIER_BASH_ALLOW` is an `env` key. `claude_adapter_argv` in `scripts/herdr-agent.sh` passes it only to `acceptance-verifier`, as `--allowedTools` next to `Bash(<CLAUDE_ISSUE_VERIFY_CMD>)` and, unless `plan.md` says `BROWSER_REQUIRED: no`, the chrome tools.
- `--chrome` and `mcp__claude-in-chrome__*` are never given to any other role, and no browser step adds a permission-bypass flag or changes the extension's site access; site access stays the user's setting. The `main-probe` diagnosis of `browser-capability.sh` is a one-tool `claude -p --chrome` call by the orchestrator, not a role.
- They are separate mechanisms and neither replaces the other. Keep them consistent: a focused-test prefix that the verifier may run should also be the `--focused` prefix of `permissions.sh`.

## Never provisioned

These stay interactive, or are blocked by a gate. No tier contains them:

- `Bash(*)`, `Bash(bash *)`, a whole `scripts/*` directory, any `Write(...)` or `Edit(...)` rule;
- `run-quiet.sh` with an arbitrary command (it runs its argv, so a blanket rule would equal `Bash(*)`);
- raw `git push`, `git push --delete`, `git branch -D`, `git reset --hard`, `git clean`, `gh pr merge`, `gh issue close`;
- `codex-auth.sh ensure` (may start an interactive `codex login`);
- `bypassPermissions` or any `--dangerously-*` flag. The workflow never passes a permission bypass or a hook-trust bypass to any runtime.

## Not safely expressible

- `run-quiet.sh <log> <command...>`: a rule can only narrow it to "the argv contains the focused-test prefix after a `.log` argument". The PreToolUse gates `run-quiet` and `no-full-gate` still run before the permission check, so the full gate stays blocked for implementer and fixer.
- `git diff --output=<file>` writes a file, but `Bash(git diff*)` cannot exclude it. That is accepted because the command is local and needs explicit arguments.
- `git -C <dir> <sub>` forms are not provisioned: `Bash(git -C * status*)` would also match `git -C x commit -m status`. They stay interactive or run under acceptEdits rules of the runtime.
- Rules are pattern rules, not parsers. `permissions.sh match` models the documented Claude Code semantics for the tests; check the effective rules with `/permissions` in a session.

## Herdr / provider boundary

- Project `.claude/settings.json` reaches only roles whose Herdr profile resolves to `kind = claude`.
- Codex and other agent kinds read their own runtime configuration. They need their own grants, plus the gate hook adapter from `herdr-plugins/issue-workflow-profiles/adapters/<kind>/hooks.json`, trusted once in that runtime, and `gates = hooks` in the role's profile. Setup configures none of this.
- Herdr profiles may add `args = --permission-mode auto`. That is the machine owner's choice; the provisioned rules work without it.

## PowerShell tool

- `CLAUDE_CODE_USE_POWERSHELL_TOOL` is a Claude Code `env` key, not an issue-workflow key. On Windows it adds a `PowerShell` tool next to `Bash`. Setup keeps the key when it merges `env` and never adds, changes or removes it.
- Every rule in the catalogue is a `Bash(...)` rule, and every PreToolUse gate in `agents/*.md` matches `Bash` (`Write|Edit` for `plan-write`). The workflow scripts are bash scripts, so the main session must run them through the Bash tool. A `PowerShell` call of the same script matches no rule and prompts. It is also not covered by any gate.
- The role tool lists (`agents/*.md`) hold no `PowerShell` tool, so Herdr-started claude roles and subagents keep using `Bash` and their gates. `permissions.sh` writes no `PowerShell(...)` rule.

## Reload

Claude Code reads settings at process start. After `permissions.sh apply`, restart the session. Herdr agents that are already running keep the old rules until they are restarted. Commit `.claude/settings.json` so that package worktrees see the same rules.
