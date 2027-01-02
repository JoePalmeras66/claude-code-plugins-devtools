---
name: factory
description: Runs and operates the software factory loop - the controller that plans, implements, verifies and merges every open issue one after the other, continues by itself after a usage limit of the Claude plan, and asks a person only when an issue cannot meet its acceptance criteria. Use when the user asks to start, stop, check or set up the loop, for example "start the factory", "work through the backlog", "what is the factory doing", "why is issue 84 blocked" or "answer the blocked issue". Do not use to implement a single issue by hand; that is implement-issue.
argument-hint: "[start|status|blocked|answer|pause|resume|stop|release|doctor]"
---

# The factory loop

`factory` is the controller of this plugin: a small program that decides what runs, keeps every state on disk and starts one Claude Code session per stage. Models do the work of a stage. Which issue is next, what counts as accepted and what is merged is decided by the program, never by a model.

```
open issue → plan → implement (worktree) → integrate → verify locally → pull request into develop → merge → sync → next issue
```

Requested: `$ARGUMENTS`. Without an argument, run `factory status` and say what the factory is doing.

## 1. Once per machine: build the controller

It is built from the plugin's `controller/` folder and needs Rust 1.89 or newer.

```bash
cargo install --path "${CLAUDE_PLUGIN_ROOT}/controller" --locked
factory version
```

On Windows without the Visual Studio build tools, use the GNU toolchain: `rustup toolchain install stable-x86_64-pc-windows-gnu`, then `cargo +stable-x86_64-pc-windows-gnu install --path … --locked`.

## 2. Once per project

```bash
factory init      # writes factory.toml with the defaults
factory doctor    # git, gh, Claude Code, node, branches, configuration
factory doctor --live   # also one tiny real Claude Code session and its resume
```

The project needs an integration branch (`develop`) and a release branch (`master`) on the remote, `gh` signed in, and issue files in `specs/` as `software-factory:issue-creator` writes them. Put the commands that must be green before anything is merged into `[gates] commands` of `factory.toml`; a project with `e2e/acceptance.json` gets the end-to-end acceptance and the UI/UX review as gates without further setup.

## 3. Run

```bash
factory start          # the loop, in the foreground; it never ends by itself
factory start --once   # ends when nothing is left that it can do without a person
```

Start it in a terminal of its own or as a service ([service/README.md](service/README.md)), not inside a Claude Code session: it starts those sessions itself. One service per project.

| Command | Does |
|---|---|
| `factory status [--json]` | every issue with its stage, what it waits for and until when; usage limits; service |
| `factory blocked` | the issues that need a person, each with the problem, what was examined and the decision needed |
| `factory answer <issue> "<decision>"` | gives that decision; the issue goes on in the stage it stopped in |
| `factory retry <issue>` | tries a failed issue again |
| `factory pause` / `factory resume` | stops starting stages / goes on |
| `factory resume --now` | also tries the model before a known reset time |
| `factory stop [--graceful]` | ends the service; `--graceful` lets the running stages finish |
| `factory release` | the release pipeline, see `software-factory:release` |

## 4. What it guarantees

- **Order.** Started work before new work, then priority, then issue number. An issue starts only when everything in its `depends_on` is merged.
- **Usage limits.** A five-hour, weekly or model limit of the Claude plan is a pause, not a failure: the stage keeps its state, the reset time is taken from the client, and the same stage continues when the limit is gone – with `claude --resume` after a short pause, from a fresh context with a checkpoint after a weekly one or when the session is gone. Builds, gates, pull requests and merges that need no model go on during a limit. It never switches to an API key or to paid extra usage.
- **Crash and reboot.** Every step is stored before it counts. A new process continues from the stored state; no pull request is created twice, no merge repeated.
- **Decisions.** A worker never asks a person. Open questions go to the `decision-resolver`, which may consult the specialist agents. A person is asked only when no solution meets the acceptance criteria as written, a permission or device is missing, or a functional change is needed.
- **Fixes.** A failed acceptance gets three targeted fixes, then one independent approach, then one fix guided by the decision resolver – then the issue is blocked. Every limit is finite.
- **Blocked issues.** A blocked issue holds up only what depends on it. Everything else goes on.
- **Parallel work.** Issues that do not depend on each other are worked on at the same time, five at most (`execution.max_parallel_issues` in `factory.toml`, 1 to 5; a higher value is refused). Integration and acceptance stay with one issue at a time, and close to a usage limit only one issue is worked on.
- **Gates.** Only the product state that was accepted is merged. When `develop` moves, the issue is integrated and accepted again. Acceptance criteria are changed by a person in the issue file only; a worker's change to them is undone and its acceptance does not count.

## 5. When an issue is blocked

`factory blocked` names the decision. Two ways to give it:

- `factory answer <issue> "<decision>"`: a hint or a choice; it reaches the next worker as a settled decision.
- Edit the issue file when the acceptance criteria themselves have to change. The factory sees the change and plans the issue again.

Everything the factory knows about an issue is in `.claude/factory/issues/<issue>/`: the plan, every decision, every verdict, the logs of each session, and `BLOCKED.md` while it waits for a person. `.claude/factory/events.jsonl` is the audit trail.
