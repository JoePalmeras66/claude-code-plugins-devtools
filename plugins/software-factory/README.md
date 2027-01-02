# software-factory

From an issue file to a merged, accepted change – one issue by hand with the skills, or the whole backlog with the loop.

| Skill | Does |
|---|---|
| `/software-factory:issue-creator` | turns a to-do into `specs/ISSUE-<n>.md` |
| `/software-factory:plan-issue` | plans one issue: tasks that cover every acceptance criterion |
| `/software-factory:implement-issue` | implements one issue in its own worktree |
| `/software-factory:merge-implementation` | integrates the integration branch into an issue branch before its acceptance |
| `/software-factory:e2e-acceptance-tests` | acceptance test through the user interface, with a verdict |
| `/software-factory:ui-ux-quality` | reviews the user interface against usability standards; proven violations block the merge |
| `/software-factory:atomic-commits-pr-merge-sync` | atomic commits, pull request, merge, sync |
| `/software-factory:release` | release pull request `develop` → `master` with GitHub CI, merge, sync |
| `/software-factory:factory` | runs and operates the loop below |

Install for all projects: `claude plugin install software-factory@devtools --scope user`.

The plugin uses nothing but itself, git, `gh`, the Claude Code client and, for the acceptance scripts, node.

## The loop

```
open issue → plan → implement (worktree) → integrate → verify locally → pull request into develop → merge → sync → next issue
```

`controller/` holds `factory`, a small Rust program that drives this loop for every issue in `specs/`. It decides which issue is next, starts one Claude Code session per stage with a structured handoff, keeps every state on disk, and merges only what was accepted. A person is needed only when an issue cannot meet its acceptance criteria as written.

```bash
cargo install --path plugins/software-factory/controller --locked   # once per machine
factory init && factory doctor                                      # once per project
factory start                                                       # the loop
factory status | blocked | answer <issue> "<decision>" | pause | resume | stop
factory release                                                     # develop → master, the only place GitHub CI runs
```

On Windows without the Visual Studio build tools: `cargo +stable-x86_64-pc-windows-gnu install …`.

What it guarantees, each proven by a test in `controller/tests/acceptance.rs`:

- **Usage limits of the Claude plan are a pause.** Five-hour, weekly and model limits are recognised from the client's own messages, the reset time is taken from there, and the same stage continues when the limit is gone: with `claude --resume` after a short pause, from a fresh context with a checkpoint after a weekly pause or when the session is lost. A pause uses up no retry and no fix attempt. Work that needs no model (gates, pull request, merge, sync) goes on during a limit.
- **Subscription only.** Workers never see `ANTHROPIC_API_KEY` and the like; a client that reports another sign-in or paid extra usage is stopped and the factory pauses. The switch cannot be configured.
- **Crash and reboot change nothing.** Every step is stored before it counts. A new process continues from the stored state: no stage is repeated that finished, no pull request created twice, no merge repeated.
- **Decisions without a person.** Open questions go to the `decision-resolver` agent, which may consult the specialist agents. It escalates only when no alternative meets the acceptance criteria.
- **A finite fix loop.** Three targeted fixes, one independent approach, one fix guided by the decision resolver – then the issue is blocked, with the problem, what was examined and the decision needed.
- **A blocked issue holds up only what depends on it.**
- **At most five issues in parallel.** Issues that do not depend on each other are planned and implemented at the same time, five at most (`execution.max_parallel_issues`, 1 to 5; a higher value is refused). An issue with `depends_on` waits until what it depends on is merged, and integration and acceptance stay with one issue at a time.
- **Gates cannot be weakened.** Acceptance criteria are changed by a person in the issue file only; a worker's change is undone and its acceptance does not count. "Accepted" counts only when every single criterion is proven. The verifier cannot change the product. When `develop` moves, the issue is integrated and accepted again.
- **No CI for issues.** Issue pull requests into `develop` are verified locally. GitHub CI runs for the release pull request into `master` only (`skills/release/release-ci.yml`).

Configuration is `factory.toml` in the project root (`factory init` writes the defaults): parallelism, gate commands, thresholds for the usage budget, timeouts, branches, a command to notify a person. State and audit trail are in `.claude/factory/`.

### Agents

`agents/` holds the roles the controller starts – `planner`, `implementer`, `merger`, `verifier`, `fixer`, `decision-resolver` – and six specialists the decision resolver consults on demand: architecture, backend, frontend and UX, testing, security, database. Their texts are built into the controller, so program and roles cannot drift apart.

### Limits

- State is one atomically replaced JSON file per issue plus an append-only event log. Only the running service writes; commands reach it through an inbox folder.
- Workers run through the headless Claude Code client. Other agent runtimes are not supported; `orchestration.runtime` accepts `headless` only.
- Pull requests are merged with a merge commit. The integration branch must not require status checks, because issue pull requests run none.
- The client's behaviour at a real limit was verified from its recorded messages and its documentation, and the resume interface against the installed client (`factory doctor --live`). Unknown shapes of a limit message fall back to a retry with growing pauses.

## Hooks

Three `Stop` hooks belong to the acceptance tests: request a run, clean up after it, tick off proven criteria. They do nothing in a project without `e2e/acceptance.json` (see `skills/e2e-acceptance-tests/SETUP.md`). Sessions the controller starts are not asked for a run by the hook; the controller asks for the acceptance itself, as a stage of its own.

The UI/UX review applies only to projects with a `ux` block in `e2e/acceptance.json` (see `skills/ui-ux-quality/SETUP.md`).

## Tests

```bash
node --test plugins/software-factory/tests/ux.test.mjs plugins/software-factory/tests/e2e.test.mjs
cargo test --manifest-path plugins/software-factory/controller/Cargo.toml
```

The controller's tests run the real state machine against real git repositories, a simulated client and a clock the test moves; one of them starts a stand-in client as a real process. They take a few minutes on Windows, where every git call is slow.
