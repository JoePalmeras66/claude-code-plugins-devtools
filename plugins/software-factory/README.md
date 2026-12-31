# software-factory

| Skill | Does |
|---|---|
| `/software-factory:issue-creator` | turns a to-do into `specs/ISSUE-<n>.md` |
| `/software-factory:implement-issue` | implements one issue in its own worktree |
| `/software-factory:e2e-acceptance-tests` | acceptance test through the user interface, with a verdict |
| `/software-factory:atomic-commits-pr-merge-sync` | atomic commits, pull request, merge, sync |

Install for all projects: `claude plugin install software-factory@devtools --scope user`.

Three `Stop` hooks belong to the acceptance tests: request a run, clean up after it, tick off proven criteria. They do nothing in a project without `e2e/acceptance.json` (see `skills/e2e-acceptance-tests/SETUP.md`).

Tests: `node --test plugins/software-factory/tests/e2e.test.mjs`
