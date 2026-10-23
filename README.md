# claude-code-plugins-devtools

Private Claude Code plugin marketplace `devtools`: development-workflow plugins that are meant to be installed once at user scope and used in every project on the machine.

| Plugin | Purpose |
|---|---|
| [issue-workflow](./plugins/issue-workflow/README.md) | Issue-driven development for one GitHub issue: select → plan → work packages → parallel implementation in git worktrees → independent verification → fix loop, plus guarded issue closing and implementation-ready issue creation. Tech-stack agnostic, configured per project with `/issue-workflow:setup`. Architecture diagrams: [workflow-architecture.md](./plugins/issue-workflow/workflow-architecture.md). |

## Install

```
/plugin marketplace add https://github.com/JoePalmeras66/claude-code-plugins-devtools.git
/plugin install issue-workflow@devtools
```

Update with `/plugin marketplace update devtools`; develop with `claude --plugin-dir ./plugins/issue-workflow`.

Every change to a shipped file under `plugins/issue-workflow/` (everything except `plugins/issue-workflow/tests/`) needs a semantically greater version in `plugins/issue-workflow/.claude-plugin/plugin.json`, because `claude plugin update` reuses `cache/<version>` and installed caches otherwise stay stale. `plugins/issue-workflow/tests/test-plugin-version-bump.sh` enforces this; when bumping, also update the released-version check in `plugins/issue-workflow/tests/test-issue-workflow.sh`.

## Layout

```
.claude-plugin/marketplace.json     # marketplace manifest (name devtools, plugins[])
plugins/<name>/.claude-plugin/plugin.json
plugins/<name>/{agents,skills,scripts,tests}/
.github/workflows/ci.yml            # runs every plugin's test suite
```

Only `plugin.json` lives inside a plugin's `.claude-plugin/`; component paths use forward slashes; scripts are committed executable (`git update-index --chmod=+x`).

## Verify

```
bash plugins/issue-workflow/tests/test-issue-workflow.sh
claude plugin validate ./plugins/issue-workflow --strict
```
