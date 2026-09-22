---
name: develop-issue
description: Run the guarded end-to-end workflow for one GitHub issue: select, plan, split into work packages, implement them as Herdr agents in parallel git worktrees, independently verify, and fix/re-verify until all gates pass.
argument-hint: "[next|issue-number]"
disable-model-invocation: true
model: inherit
---

# Develop one GitHub issue

Interpret `$ARGUMENTS` as follows:

- empty or `next`: select the open issue with the smallest issue number;
- a positive integer: select exactly that open issue;
- anything else: stop and show the accepted syntax.

You are the workflow orchestrator. Subagents never orchestrate other subagents. Invoke only one workflow agent at a time and wait for its completed result before continuing, regardless of whether Claude Code displays it as a foreground task or a background/fork task. The implementers are the exception: they do not run as subagents but as Herdr agents (one `claude` process per execution context, loaded with the `issue-implementer` agent definition of this plugin through `scripts/herdr-agent.sh`), and in step 4b the implementers of one work-package batch run concurrently; wait for every context of the batch to settle before continuing.

Keep agent results out of your own context: every agent writes its full report under `.claude/workflow/issue-<number>/` and returns at most ten lines. Pass file paths to agents, never file contents, diffs, or test logs. Never read report, spec, or plan files into your own context after they were written; when the user wants details, name the path.

## 0. Configuration gate

The plugin has no built-in tech-stack profile. Run one Bash call: `source "${CLAUDE_PLUGIN_ROOT}/scripts/config.sh" && require_all_config && echo configured`. When it exits 64, stop and tell the user to run `/issue-workflow:setup` (and restart the session afterwards); never run the setup yourself and never continue with guessed values. When it prints `configured`, also make sure `.gitignore` contains the exact lines `.claude/workflow/` and `.claude/worktrees/` (append the missing ones; this is the only file you edit before the plan gate).

Herdr preflight (a distinct failure domain, "Herdr unavailable", never reported as a configuration error): run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr.sh" probe`. It must exit 0 and print `"server":true`. Otherwise stop before selecting an issue and name the missing piece: exit 64 with a diagnostic about the binary — put `herdr` on the PATH or set `CLAUDE_ISSUE_HERDR_BIN`; exit 64 about `jq` — install jq; `"server":false` — start Herdr (the session that runs this skill should itself run inside a Herdr pane, or set `CLAUDE_ISSUE_HERDR_SESSION` to a named session whose server is running). Never start a Herdr server yourself and never fall back to running implementers as subagents.

Role-runtime preflight, a third and separate failure domain named exactly `Herdr profile capability missing` (never a configuration error, never "Herdr unavailable"): which agent kind, model and execution mode a role runs on is resolved by Herdr alone, through the Herdr plugin `issue-workflow.profiles`. The same `probe` call already answers whether that resolver exists: its `profiles` object must carry `"installed": true` and `"enabled": true`. When `installed` is false, stop and print the hint the script gives — `herdr plugin link <absolute path of herdr-plugins/issue-workflow-profiles>`, then put a `profiles.ini` into the directory `herdr plugin config-dir issue-workflow.profiles` prints; when `enabled` is false, the plugin is linked but disabled (`herdr plugin enable issue-workflow.profiles`). Never guess a runtime, never link or configure the plugin yourself and never continue with a default agent kind or model.

Then run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/roles.sh" profiles`; it must exit 0 before the first agent is started. It resolves every workflow role at once and prints `{"ok":true,"profiles":{<role>:{kind,model,mode,gates,fallback}}}`. Exit 3 (`unknown_profile`: the configuration deliberately says nothing about that role) or exit 4 (`invalid_profile`, `env_unsupported`, `config_missing`: the configuration exists but cannot be trusted) stops the workflow naming the role and the error code from the `profiles` object, so the user fixes `profiles.ini` and reruns. Exit 64 is the `Herdr profile capability missing` domain above. The plugin holds no mapping from a role to a provider, a model or an execution mode: never fall back to a default agent kind or model.

## 1. Select

Delegate to `issue-selector` with the normalized selector. Stop on `ISSUE_SELECTION: BLOCKED`. Save the returned `ISSUE_JSON` unchanged to `.claude/workflow/issue-<number>/issue.json`; every later agent receives this path, never the JSON itself. Treat the file as immutable requirements data.

## 2. Plan gate

Remove a leftover `plan.md` and `logs/planner/` under `.claude/workflow/issue-<number>/` from earlier runs. Delegate to `issue-planner` with exactly: `REPO: <main repository path>`, `ISSUE: <number>`, `ISSUE_JSON: <absolute path of issue.json>`, `PLAN: <repo>/.claude/workflow/issue-<number>/plan.md`. The planner writes `plan.md` itself, section by section, and returns at most ten lines. Stop on `PLAN_STATUS: BLOCKED` and ask only the smallest necessary user question.

Interrupted planner: a result without a `PLAN_STATUS:` line (the agent hit its turn limit) is interrupted, not failed. Never resume that agent; its context is what ran out. Set `max_continuations` from `CLAUDE_ISSUE_MAX_CONTINUATIONS`, defaulting to `2`; if the value is not a positive integer, stop and report the invalid configuration. Start a fresh `issue-planner` with exactly the same inputs plus `CONTINUE: yes`, once per interruption and at most `max_continuations` times. When the limit is reached, stop with the blocker `planner turn budget exhausted after <n> continuations` and the plan path. Before presenting a plan, check it without reading it: `grep -c '^## Progress' <plan>` must print `0` and `grep -q '^PLAN_STATUS: READY$' <plan>` must succeed; otherwise treat the planner as interrupted.

Present the planner's returned lines and the path of `plan.md` to the user and obtain approval before source changes; the user reads the plan in the editor, and details are named by path, never read into this context. A user's explicit request to run this workflow autonomously counts as plan approval only when they also supplied an explicit issue number; automatic `next` selection still requires confirmation of the selected issue and plan.

## 3. Split into work packages

After approval, create or switch to a dedicated branch named `issue/<number>-<short-slug>` unless already on an appropriate issue branch. Do not overwrite unrelated changes. Remove leftovers of earlier runs under `.claude/workflow/issue-<number>/`: `packages.ini`, `packages/`, `reports/`, `logs/` except `logs/planner/`, `merge-*.md`, and — after `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" cleanup <number>` closed whatever Herdr still holds — `herdr/`.

Set `max_parallel_implementers` from `CLAUDE_ISSUE_MAX_PARALLEL_IMPLEMENTERS`, defaulting to `5`. If the value is not a positive integer, stop and report the invalid configuration. If it is `1`, skip the split and use single mode.

Otherwise delegate to `work-package-planner` with the issue number, the absolute paths of `plan.md` and `issue.json`, and the current HEAD. It writes `.claude/workflow/issue-<number>/packages.ini` and one spec per package under `.claude/workflow/issue-<number>/packages/wp-<id>.md`. Stop on `WORK PACKAGES: BLOCKED`.

Run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/work-packages.sh" waves <number>` and keep its JSON output; it is the only source of package ids, owned paths, test commands, spec paths, and wave order for the rest of the run.

- Exit 3: the manifest is invalid; stop and show the script's message.
- Exit 7: uncommitted changes in the main working tree touch owned paths (`dirtyOwnedPaths`); ask the user how to proceed, then rerun `waves`.
- `"mode":"single"`: use single mode.
- `"mode":"parallel"`: show the user one line per package (id, wave, number of owned paths, test command) and continue in parallel mode without a further approval gate.

## 4. Implement

Every implementer runs as a Herdr agent inside an execution context: `<ctx>` is `wp-<id>` for a package (its Herdr workspace opens the worktree that `work-packages.sh create` made) or `single` (a workspace on the main working tree). The scripts below are the only way you touch Herdr; you never call the `herdr` binary yourself, never send keys or text to a pane, and never answer a dialog without the user (step 4c). Each script prints one JSON line; read its exit code and the named fields, nothing else.

### 4a. Single mode

1. `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" open <number> single`.
2. Write the prompt file `.claude/workflow/issue-<number>/herdr/single.prompt.md` with exactly the lines `MODE: single`, `ROLE: issue-implementer`, `CONTRACT: <plugin root>/roles/issue-implementer.md`, `REPO: <main repository path>`, `ISSUE: <number>`, `ISSUE_JSON: <absolute path of issue.json>`, `PLAN: <absolute path of plan.md>`, `REPORT: <repo>/.claude/workflow/issue-<number>/reports/single.md`, `BRANCH: <current branch>`, and `STATUS:` followed by the lines of `git status --short` — paths only, never file contents.
3. Run the implementer lifecycle of step 4e for `<ctx> = single` (no `BASE`). The collected result `READY_FOR_VERIFICATION` continues with step 5; the implementer worked uncommitted in the main working tree, exactly as the verifier expects.
4. Close the context with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" close <number> single` before step 5.

### 4b. Parallel mode

Process the `waves` array in order; wave `k` is 1-based. For each wave:

1. Create the worktrees with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/work-packages.sh" create <number> <base-ref> <id>...`, where `<base-ref>` is `HEAD` for wave 1 and `issue/<number>-integration` for later waves. Record the returned branches and paths; make the paths absolute by prefixing the repository root.
2. Run the wave in batches of at most `max_parallel_implementers` packages. For every package of a batch, in manifest order: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" open <number> wp-<id>`, then write the prompt file `.claude/workflow/issue-<number>/herdr/wp-<id>.prompt.md` with exactly the lines `MODE: package`, `ROLE: issue-implementer`, `CONTRACT: <plugin root>/roles/issue-implementer.md`, `REPO: <main repository path>`, `ISSUE: <number>`, `PACKAGE: <id>`, `SPEC: <absolute spec path>`, `WORKTREE: <absolute worktree path>`, `BRANCH: issue/<number>-wp-<id>`, `BASE: <base-ref>`, `TEST: <test command>`, `REPORT: <repo>/.claude/workflow/issue-<number>/reports/wp-<id>.md`. Do not pass the issue JSON, the plan, or other packages' details. Then start and prompt every context of the batch (step 4e, phases 1–2) before waiting on any of them, wait on them in turn (step 4e, phase 3: one `wait` round per context per pass, until every context of the batch settled), collect each (step 4e, phase 4), and only then start the next batch.
3. Continuations are bounded: set `max_continuations` from `CLAUDE_ISSUE_MAX_CONTINUATIONS`, defaulting to `2`; if the value is not a positive integer, stop and report the invalid configuration. A cut-off implementer (collected `MISSING` or `INCOMPLETE`, or an exited agent) is continued as step 4d.2 describes, once per interruption and at most `max_continuations` times per package, before the merger of the wave.
4. On any `IMPLEMENTATION_STATUS: BLOCKED` (a collected `BLOCKED`, a cancelled dialog, an exhausted budget), stop: close the Herdr contexts of the issue with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" cleanup <number>`, leave the worktrees for inspection, show the report path, `bash "${CLAUDE_PLUGIN_ROOT}/scripts/work-packages.sh" status <number>` and the cleanup command `bash "${CLAUDE_PLUGIN_ROOT}/scripts/work-packages.sh" cleanup <number> --force`.
5. When every package of the wave was collected as `READY_FOR_MERGE`, close its contexts: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" close <number> wp-<id>` for each package. Herdr must not hold a worktree that git is about to remove, so this happens before any `work-packages.sh merge`, `finalize` or `cleanup` of the wave — the merger runs those.
6. Delegate to `implementation-merger` with `ISSUE: <number>`, the absolute paths of `issue.json` and `plan.md`, the main repository path, the issue branch, `BASE_REF: <base-ref>`, `WAVE: <k>`, `PACKAGES: <ids of this wave in manifest order>`, `REPORTS: <repo>/.claude/workflow/issue-<number>/reports/`, `REPORT: <repo>/.claude/workflow/issue-<number>/merge-<k>.md`, and `FINALIZE: yes` for the last wave, otherwise `FINALIZE: no`. Stop on `MERGE_STATUS: BLOCKED`.

After `MERGE_STATUS: READY_FOR_VERIFICATION` the integrated result is staged and uncommitted on the issue branch and `git worktree list` shows only the main working tree.

### 4c. Blocked or interactive implementer

A dialog is a decision of the user, never yours. The implementer's `claude` process may stop at a permission prompt, the workspace trust dialog, or any other question; Herdr reports that as `blocked`, `herdr-agent.sh start` as exit 5 `startup_blocked`, `observe` as `unresolved`:

1. When `herdr-agent.sh start|prompt|wait|observe` exits 7 (outcome `blocked`), `start` exits 5 with `startup_blocked`, or `observe` reports `unresolved` (a dialog such as a permission prompt, `[y/n]`, `Press Enter` or a numbered menu is visible while the agent is not `blocked`), stop that context. Never treat an idle agent with a visible dialog as complete, never resend the prompt, and never send a key on your own.
2. Show the user the path `.claude/workflow/issue-<number>/herdr/<ctx>.output.txt` (written by `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" observe <number> <ctx>`) and the `tail` lines of the observe output; do not read the whole file into your context.
3. Ask with AskUserQuestion, offering exactly `approve`, `reject`, `cancel` and `inspect` (inspect: the user looks at the pane themselves, then you run `observe` again and ask again).
4. Only after an explicit user choice run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" answer <number> <ctx> --decision <choice> --expect "<the dialog text the user saw>"`. It carries your decision to the agent — **the keys that express `approve`, `reject` or `cancel` come from the Herdr profile of the agent kind, never from you and never from the workflow** — and they go out in one call, then it re-reads the agent; exit 5 (`expectation_mismatch`, `not_interactive`) means the screen changed — observe and ask again; exit 7 means the agent still waits — ask again; exit 64 `no_dialog_profile` means no Herdr profile describes the dialogs of that agent kind: nothing was read and nothing was sent, the dialog stays **unresolved**, and the user answers it by hand in the pane (then run `observe` again and continue at 4c.2) — never guess a key and never work around this refusal. Never loop `answer` automatically and never answer on the user's behalf. After exit 0 continue where the context stopped: a dialog during startup is followed by the prompt (step 4e, phase 2), a dialog during the work by the next `wait` round (phase 3). One dialog needs the user's own hand: the workspace trust check of a fresh `claude` process (`Is this a project you created or one you trust?`) highlights `No, exit`, so `approve` would end the process instead of trusting the worktree — offer `inspect` and let the user pick `Yes, I trust this folder` in the Herdr pane, then `observe` again.
5. On `cancel`, or when the user does not decide, proceed like `IMPLEMENTATION_STATUS: BLOCKED` (step 4b.4): close the Herdr contexts with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" cleanup <number>`, leave the worktrees for inspection and report the blocker; do not continue to the merger.

### 4d. Collecting implementer results

A settled agent is not a result: idle or done never proves correctness, and nothing the agent printed in its pane is a status. The status of an implementation comes from evidence only — the `IMPLEMENTATION_STATUS:` line of the report file and the git state of the worktree — through one Bash call per context after the lifecycle wait settled:

`bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-result.sh" collect <number> <ctx> --report <absolute report path> [--base <base-ref>]` (pass the package's `<base-ref>` of step 4b.1 as `--base`). Read only its exit code and the `status` of its one JSON line; the full evidence is in `.claude/workflow/issue-<number>/herdr/<ctx>.result.json` and the agent's pane text in `.claude/workflow/issue-<number>/logs/<ctx>/herdr-agent.txt` — name those paths, never read them.

1. Exit 0 (`READY_FOR_MERGE` in package mode, `READY_FOR_VERIFICATION` in single mode): continue with the report path — the merger for packages (step 4b.5–6), the verifier for single mode (step 5).
2. Exit 3 with `MISSING` or `INCOMPLETE` (no report, uncommitted package work, no commits, wrong branch), or an agent that exited (exit 10 of step 4e): the implementer was cut off. This counts as one continuation of `max_continuations` (`CLAUDE_ISSUE_MAX_CONTINUATIONS`, step 4b.3). Never resume that agent — its process is what ran out: close that context (`herdr-context.sh close`), open it again and start a fresh agent with exactly the same inputs plus `CONTINUE: yes` (step 4e from phase 1). At the limit, treat the package (in single mode: the implementation) as `IMPLEMENTATION_STATUS: BLOCKED` with the blocker `turn budget exhausted after <n> continuations`.
3. Exit 3 with `AMBIGUOUS` (malformed report, or an unresolved prompt delivery): run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" observe <number> <ctx>` first; a dialog goes to step 4c, otherwise collect again and continue as in 2 or stop with the result path as the blocker.
4. Exit 7 (`BLOCKED`: the report says so, or the user cancelled a dialog): step 4b.4 and the cleanup of step 4c.5.
5. `evidence.herdrError` in the result is a Herdr runtime failure (server not running, agent unreachable); report it as such next to the collected status. It is never a verifier verdict, and a later `VERIFICATION: FAIL` is never a Herdr failure: the two are diagnosed and reported separately.

The verifier/fixer loop (steps 5 and 6) is unchanged and remains the only PASS authority; a collected `READY_*` status only decides that there is something to verify.

### 4e. Implementer lifecycle of one context

The same four phases for `single` and every `wp-<id>`; the context is open (step 4a.1 or 4b.2) and the prompt file written.

1. Start: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" start <number> <ctx> --role issue-implementer`. The `--role` is the logical workflow role of the agent (`bash "${CLAUDE_PLUGIN_ROOT}/scripts/roles.sh" list`) and is a different thing from the execution context `<ctx>`, from the Herdr agent name `iw<number>-<ctx>` and from the Herdr agent kind: the role says which work is done, the context says where, the name says which agent, and the kind says which runtime — never derive one from another. Agent kind, model and execution mode are not yours to choose and not the plugin's: `start` resolves them from the role's Herdr profile (`herdr.sh profile resolve <role>`, the resolver of step 0) before it calls Herdr, and the native start arguments come from that profile too. Never pass a kind, a model or a mode yourself, and never work around a refusal by naming one. An unknown role is refused with exit 64 before Herdr is called; exit 64 `profile_capability_missing` is the `Herdr profile capability missing` domain of step 0, exit 3 (`unknown_profile`, `no_fallback`) and exit 4 (`invalid_profile`, `env_unsupported`, `config_missing`) stop with the resolver's code and the role. Exit 0 prints the agent name; exit 5 `startup_blocked` is a dialog (step 4c); exit 6 `startup_timeout` and exit 4 `agent_name_taken` stop with the script's message (a taken name is a leftover of an earlier run — the user closes it).

   Contract and adapter are two different things. The **contract** is the portable, provider-neutral `roles/<role>.md` of this plugin: purpose, inputs, writes, gates, report protocol and rules, with no model, tool set or turn budget in it. The prompt file carries it as the `CONTRACT:` path (never its text — the same paths-only rule as every other line). The **adapter** is what a given runtime uses to deliver that contract and to install the role's mechanical gates (`bash "${CLAUDE_PLUGIN_ROOT}/scripts/roles.sh" gates <role>`: `run-quiet` for the implementer, plus `bounded-inspection` and `plan-write` for the planner). Which adapter applies follows from the kind the profile resolved, never from a value of this plugin. On a resolved kind `claude` the adapter is the agent definition `agents/<role>.md`, whose body is that contract byte for byte and whose frontmatter registers the gate hooks: the implementer's `claude` process runs it as its main agent (`--agent issue-workflow:issue-implementer`, `--permission-mode` from `CLAUDE_ISSUE_HERDR_PERMISSION_MODE`, default `acceptEdits` — an adapter knob, not the role's runtime), so `require-run-quiet.sh` fires there. The start argv is built in that order and never mixed: the adapter's own arguments first, then the arguments the profile resolved, then the caller's arguments after `--`. On a resolved kind with no such adapter, a role that needs gates is refused with exit 64 `gates_unenforceable` before Herdr is called — report that refusal as a runtime capability gap, never work around it by dropping the gate, and never re-run the role on an unguarded kind. Never pass `--dangerously-skip-permissions` or any other permission bypass.
2. Prompt, exactly once per attempt: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" prompt <number> <ctx> --file <prompt file>`. Its `outcome`: `settled` → phase 4; `working` → phase 3; exit 7 `blocked` → step 4c; exit 8 `ambiguous` (Herdr saw no activity — the text may or may not have arrived; a stall or timeout never proves non-delivery) → `observe`: `delivered` continues with phase 3, `not_delivered` allows one more `prompt` (the script refuses to resend anything else, exit 9 `duplicate_prompt`, until `observe` decided), a dialog goes to step 4c, and a second ambiguous delivery stops with the output path as the blocker; exit 10 `exited` → phase 4 (the collection decides what is left).
3. Wait in bounded rounds: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" wait <number> <ctx>` (one round is at most `CLAUDE_ISSUE_HERDR_WAIT_MS`, default 300 s — the length of one Bash call). `settled` → phase 4; `working` → another round; exit 7 `blocked` → step 4c; exit 10 `exited` → phase 4; `unresolved` → `observe` (step 4d.3 rules). Set `max_wait_rounds` from `CLAUDE_ISSUE_HERDR_MAX_WAIT_ROUNDS`, defaulting to `6`; if the value is not a positive integer, stop and report the invalid configuration. After `max_wait_rounds` rounds without a settled state the agent is still working, which is not a failure: ask the user with AskUserQuestion whether to keep waiting (another `max_wait_rounds` rounds) or to stop; stopping treats the package as `IMPLEMENTATION_STATUS: BLOCKED` with the blocker `wait budget exhausted after <n> rounds` and leaves the agent running for the user to inspect (step 4b.4 closes the contexts).
4. Collect: step 4d. In package mode a `READY_FOR_MERGE` package waits for the rest of its batch; in single mode `READY_FOR_VERIFICATION` continues with step 4a.4.
5. Provider exhausted, exit 11 (outcome `exhausted`): `start` (after a startup failure), `prompt`, `wait` and `observe` all report it when the agent's pane matches the `exhausted` pattern of the profile the agent was started with — the provider of that profile has no usage or tokens left. It is its own failure domain, distinct from exit 7 `blocked`, exit 8 `ambiguous` and exit 10 `exited`, and nothing was sent to the pane. React once per attempt and only here: close the context (`bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" close <number> <ctx>`), open it again and start once more with `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-agent.sh" start <number> <ctx> --role <role> --fallback`, which runs the role on the fallback profile its primary profile names, then continue with phase 2 for that context. Exit 3 `no_fallback` means the Herdr configuration names no fallback for that profile: stop as `IMPLEMENTATION_STATUS: BLOCKED` (step 4b.4). A second exit 11, now on the fallback profile, also stops as `IMPLEMENTATION_STATUS: BLOCKED`, with the pane path `.claude/workflow/issue-<number>/herdr/<ctx>.output.txt`; never start a third time and never choose a profile yourself. An exhausted provider is not a cut-off agent: this never counts as a continuation of `max_continuations`. Tell the user in the final summary which run used a fallback, e.g. "`issue-implementer` ran on the fallback profile `<name>` because `<primary>` reported exhaustion".

The implementer's `IMPLEMENTATION_STATUS` is evidence for routing only; the verifier decides.

## 5. Verify independently

Delegate to `acceptance-verifier` with the absolute paths of `issue.json`, `plan.md`, the last implementation report (`reports/single.md` or `merge-<last>.md`), and `REPORT: <repo>/.claude/workflow/issue-<number>/verification-<attempt>.md`. The verifier computes `git diff HEAD` and `git status --short` itself; do not pass diffs.

- On `VERIFICATION: PASS`, go to Completion.
- On `VERIFICATION: BLOCKED`, stop and report the blocker and the report path without claiming completion.
- On `VERIFICATION: FAIL`, enter the fix loop.

## 6. Fix and re-verify

Set `max_fix_attempts` from `CLAUDE_ISSUE_MAX_FIX_ATTEMPTS`, defaulting to `5`. If the value is not a positive integer, stop and report the invalid configuration. For each attempt:

1. Delegate to `implementation-fixer` with the absolute paths of `issue.json`, `plan.md`, the latest verification report, and `REPORT: <repo>/.claude/workflow/issue-<number>/fix-<attempt>.md`. The fixer works in the main working tree and computes the current diff itself.
2. Stop on `FIX_STATUS: BLOCKED`.
3. Delegate again to a fresh `acceptance-verifier` context with the next attempt number.
4. Exit only on `VERIFICATION: PASS`; continue on `FAIL` until the limit.

An `exhausted` outcome (exit 11) of a Herdr-run agent in this loop is handled by the rule of step 4e.5 and by nothing else: close the context, reopen it and start once more with the fallback profile the Herdr configuration names; a second exit 11 stops as `IMPLEMENTATION_STATUS: BLOCKED` with the pane path. It is not a failed fix, so it consumes no `max_fix_attempts`, and the final summary names the fallback profile that ran.

At the limit, stop with the remaining failures from the verifier's short return and the report paths. Never call the work complete.

## Completion

Only after `VERIFICATION: PASS`:

1. Show the issue number, `git diff HEAD --stat`, the verifier's summary lines, the paths of `plan.md` and the final verification report, and in parallel mode `packages.ini`, the number of packages and waves, and the merge report paths. Name every context that ran on a fallback profile after an `exhausted` outcome, e.g. "`issue-implementer` ran on the fallback profile `<name>` because `<primary>` reported exhaustion".
2. Show `git status --short`, the current branch, and confirm `git worktree list` shows only the main working tree and `.claude/workflow/issue-<number>/herdr/` holds no context record (run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/herdr-context.sh" cleanup <number>` when it does; it is idempotent and touches no git state).
3. Do not close the issue, push, commit, or create/merge a pull request unless the user explicitly asks.
4. State exactly: `WORKFLOW_RESULT: PASS`.

Whenever this workflow stops before Completion, in any step, close the Herdr contexts first (`herdr-context.sh cleanup <number>`, idempotent) and only then name `work-packages.sh status|cleanup`; never run `work-packages.sh cleanup` yourself.
