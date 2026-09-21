# issue-workflow – safeguard matrix

Characterization of the safety-critical behavior of the plugin as it exists today (ISSUE-002), written before the orchestration mechanics move onto Herdr (ISSUE-001). Every row maps one safeguard to the code that implements it, to the regression test that pins it, and to the child issue that must keep it intact. The contract test (`tests/test-issue-workflow.sh`) checks that every `S<n>` row below has a matching `[S<n>]` marker in the test file and vice versa, so this matrix cannot silently fall behind the tests.

Identifiers: safeguards are `S<n>`; backlog items use the `ISSUE-NNN` domain ID of this repository (GitHub #2 = ISSUE-001, #3 = ISSUE-002, … #11 = ISSUE-010). No other identifier scheme is used.

## Matrix

| ID | Safeguard | Current implementation | Regression test | Preserved by |
|---|---|---|---|---|
| S1 | Bounded planner inspection: no patch, whole file or unbounded `git log/show/diff` reaches the planner's context | `scripts/hooks/require-bounded-inspection.sh` (PreToolUse Bash hook of `issue-planner`); `scripts/outline.sh` as the bounded alternative | `[S1]` block/allow lists of the hook, planner hook registration | ISSUE-010 (planner stays a subagent; accounted for in the final architecture) |
| S2 | Build/test output isolation: every build, test or verification call runs through `run-quiet.sh`; only exit code, log path and signal lines reach an agent | `scripts/run-quiet.sh`; `scripts/hooks/require-run-quiet.sh` (PreToolUse Bash hook of `issue-planner` and `issue-implementer`) | `[S2]` run-quiet summary/log/cap tests, hook block/allow tests, implementer hook registration | ISSUE-005 + ISSUE-009 (the Herdr-started implementer must load the `issue-implementer` agent definition whose hook enforces this) |
| S3 | Planner write confinement: the planner writes only `.claude/workflow/issue-<n>/plan.md` | `scripts/hooks/restrict-plan-write.sh` (PreToolUse Write/Edit hook of `issue-planner`) | `[S3]` allow/deny paths incl. spoofed `file_path` in the body | ISSUE-010 |
| S4 | Package ID/path validation: ids match `[a-z0-9]+(-[a-z0-9]+)*`; owned paths are repository-relative, forward-slash, no `..`, no wildcards, no duplicates, no nesting across packages | `work-packages.sh waves` (awk validator), `work-packages.sh create` | `[S4]` badid/backslash/overlap manifests, `create Bad_Id` | ISSUE-004 |
| S5 | Dependency validation: unknown dependency, self-dependency and cycles are rejected; waves follow `depends` | `work-packages.sh waves` | `[S5]` cycle.ini, unknown-dep.ini, wave grouping | ISSUE-004 |
| S6 | Dirty owned-path blocking: uncommitted changes of the main working tree inside owned paths stop the split (exit 7, `dirtyOwnedPaths`) | `work-packages.sh waves` | `[S6]` dirty.ini → exit 7 | ISSUE-004 |
| S7 | Package size caps: at most `CLAUDE_ISSUE_MAX_PACKAGE_PATHS` (8) owned paths and `CLAUDE_ISSUE_MAX_PACKAGE_STEPS` (4) steps per package; invalid caps are rejected | `work-packages.sh waves` | `[S7]` many-paths/many-steps/step-range manifests, invalid cap values | ISSUE-004 |
| S8 | No merge with dirty or uncommitted work: a package worktree with uncommitted changes, a package branch without commits, or a dirty/unresolved integration worktree is refused (exit 5) | `work-packages.sh merge` (`worktree_is_clean`, `rev-list --count`) | `[S8]` merge exit 5 for no commits, dirty package worktree, unresolved integration, dirty integration worktree | ISSUE-004 |
| S9 | Integration conflict handling: a conflict stays inside the integration worktree (exit 6 with the paths), nothing is auto-resolved, a rerun refuses the unresolved state | `work-packages.sh merge` | `[S9]` conflicting wave-2 package: exit 6, `UU shared.txt`, rerun exit 5 | ISSUE-004 |
| S10 | Finalize refuses staged changes and overlapping dirty files in the main working tree (exit 7), keeps unrelated untracked files, squashes without committing | `work-packages.sh finalize` | `[S10]` staged x.txt → 7, overlapping shared.txt → 7 with `overlap`, staged result, x.txt kept | ISSUE-004 |
| S11 | Non-destructive, idempotent cleanup: dirty worktrees and unmerged branches are kept unless `--force`; a second call is a no-op; unrelated branches, worktrees, other issues' packages and untracked files are never touched | `work-packages.sh cleanup` (`remove_worktrees`, `delete_branches`) | `[S11]` kept dirty package, forced removal, cleanup twice, forced twice, `feature/keep` + external worktree + issue-10 package + x.txt survive | ISSUE-004 |
| S12 | Bounded loops: an interrupted planner/implementer is continued by a fresh agent at most `CLAUDE_ISSUE_MAX_CONTINUATIONS` (2) times; the fix loop runs at most `CLAUDE_ISSUE_MAX_FIX_ATTEMPTS` (5) times; reaching a limit is reported as a blocker, never as completion | `skills/develop-issue/SKILL.md` steps 2, 4b.3, 6; `CONTINUE: yes` protocol in `agents/issue-planner.md` and `agents/issue-implementer.md` | `[S12]` string contracts of the skill and agents (defaults, exhausted-budget blocker, never resume, fresh verifier) | ISSUE-006 (continuation on Herdr), ISSUE-008 (fix loop) |
| S13 | Verifier authority for PASS: only `acceptance-verifier` emits `VERIFICATION: PASS`, only on observed evidence and the complete verification command; implementer, merger and fixer never claim acceptance; the workflow completes only after PASS | `agents/acceptance-verifier.md` (no Edit tool, report-only writes), `skills/develop-issue/SKILL.md` steps 5–6 and Completion | `[S13]` verifier tool set, evidence and weakened-test rules, single `WORKFLOW_RESULT: PASS` trigger, no PASS in other agents | ISSUE-008 |
| S14 | Plumbing preconditions: `work-packages.sh` runs only from the main working tree, `finalize` only on the named issue branch, `create`/`merge` only on an existing base ref, unknown branches and usage errors are refused before anything is touched | `work-packages.sh` (`git-dir` = `git-common-dir` check, `symbolic-ref` check, `rev-parse --verify`) | `[S14]` linked-worktree refusal, finalize on wrong branch, usage 64, missing base ref 2, unknown branch 2, no leftovers | ISSUE-004 |
| S15 | Configuration gate: without the project's `CLAUDE_ISSUE_*` values every dependent script and hook exits 64 with a pointer to `/issue-workflow:setup`; no tech stack is ever guessed | `scripts/config.sh` (`require_config`, `require_all_config`), sourced by `run-quiet.sh`, `outline.sh`, the hooks; skill step 0 | `[S15]` `expect_unconfigured` for every consumer, gradle/npm/pytest passes | ISSUE-010 |
| S16 | Orchestrator context bounding: agents write full reports to files and return at most ten lines; the orchestrator passes paths, never contents, and never reads reports, specs, plans, diffs or logs | `skills/develop-issue/SKILL.md` preamble and step 5; report protocol of every agent | `[S16]` string contracts (paths not contents, never read reports, ten lines, no diffs) and report-path checks | ISSUE-010 |
| S17 | Agent isolation: no nested orchestration (`disallowedTools: Agent`, `permissionMode: default` everywhere), the merger never pushes or commits on the issue branch, package implementers never run `git worktree`/`git branch -D`/`git switch`/`git push` and change only owned paths; the workflow never pushes, commits or closes on its own | agent frontmatter under `agents/`, rules 5/7/8 of `agents/issue-implementer.md`, `agents/implementation-merger.md`, skill Completion | `[S17]` frontmatter of all agents, implementer/merger rule strings, skill completion rule | ISSUE-010 |

Rows S4–S11 and S14 stay in `work-packages.sh`; ISSUE-004 may only replace one of them with a Herdr-native guarantee after an equivalent regression test proves it. Blocked/approval handling has no current implementation to characterize (subagents answer permission prompts inside the harness); ISSUE-007 introduces it on Herdr and must keep S12/S13 intact while doing so.

## Not mechanically testable

The following safeguards live in orchestrator prose (`skills/develop-issue/SKILL.md`) and are executed by the model, not by a script. They are pinned as string contracts in `tests/test-issue-workflow.sh` (the exact phrases the test greps), which detects accidental deletion or rewording but cannot prove runtime behavior:

- plan approval gate: no source change before the user approved the plan; autonomous runs count as approval only with an explicit issue number (step 2);
- continuation and fix bounds and the "never call the work complete" rule (S12);
- never reading report, spec, plan or log files into the orchestrator context (S16);
- never pushing, committing, closing the issue or creating a pull request without an explicit request (S17);
- leaving worktrees in place for inspection on `IMPLEMENTATION_STATUS: BLOCKED` and printing the `status`/`cleanup` commands instead of running them (step 4b.4).

Runtime enforcement of these lines is the job of the end-to-end fixture of ISSUE-009 and of the documentation of ISSUE-010.

## Known limitations of the current safeguards

- `restrict-plan-write.sh` allows `.claude/workflow/issue-<any n>/plan.md`, not only the plan of the current issue.
- Hooks are attached per agent in the agent frontmatter; an agent definition loaded in another way (for example as the main agent of a fresh `claude` process) must be checked for the same hook registration (owner: ISSUE-005/ISSUE-009).
- `require-run-quiet.sh` matches the hook JSON as a whole against `CLAUDE_ISSUE_BUILD_PATTERN`; a command string containing `run-quiet.sh` anywhere passes.
- `work-packages.sh status` lists only branches of the given issue; a leftover worktree without its branch is only visible through `git worktree list`.
- The turn budgets (`maxTurns`) are enforced by the harness for subagents only.
