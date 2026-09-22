# issue-workflow – architecture

How the skills, agents, scripts, hooks and project artifacts of the plugin interact. The diagrams are Mermaid and render inline on GitHub. The contract test (`tests/test-issue-workflow.sh`) checks that this file names every agent, skill and Herdr script, the script chain of section 7 and every failure domain, so it cannot silently fall behind the code.

## 1. Component map

Skills are what the user invokes (`/issue-workflow:<skill>`); they orchestrate and never do the work themselves. Agents are the eight logical workflow roles with a fixed tool set, model and turn budget; they call the bundled scripts and write their full reports to files under the project's `.claude/workflow/issue-<n>/`, returning at most ten lines to the orchestrator. Since ISSUE-019 every one of them runs on [Herdr](https://herdr.dev) and none is a Claude Code subagent any more: the selector, the planner and the work-package planner in their `role-<short>` contexts, `issue-implementer` (one fresh process per execution context), `implementation-merger` (context `role-merge`), and `acceptance-verifier`, `implementation-fixer` and `issue-close` (contexts `role-verify`, `role-fix` and `role-close`). Each of them is started, prompted and observed through the `herdr-*.sh` scripts, and which runtime it gets — agent kind, model, execution mode, start arguments and, on a non-`claude` kind, the `gates = hooks` assertion that confirms its mechanical gates — comes from the role's Herdr profile, never from this plugin. Their results are collected from their report files and (for the implementer) the worktree, never from a terminal state.

```mermaid
flowchart LR
    subgraph user["User"]
        U([developer])
    end

    subgraph skills["Skills (user-invoked)"]
        S0["/issue-workflow:setup"]
        S1["/issue-workflow:develop-issue"]
        S2["/issue-workflow:close-issue"]
        S3["/issue-workflow:github-issue-creator"]
    end

    subgraph agents["Roles on Herdr (role-&lt;short&gt; contexts)"]
        A1["issue-selector<br/>role-sel"]
        A2["issue-planner<br/>role-plan"]
        A3["work-package-planner<br/>role-wpp"]
        A6["acceptance-verifier<br/>role-verify · one context per attempt"]
        A7["implementation-fixer<br/>role-fix"]
        A8["issue-close<br/>role-close"]
    end

    subgraph herdr["Herdr runtime (per execution context)"]
        HW["workspace on worktree wp-id<br/>(herdr-context.sh)"]
        A4["issue-implementer ×N<br/>kind · model · mode from the profile<br/>(herdr-agent.sh)"]
        A5["implementation-merger<br/>role-merge · kind from the profile<br/>(herdr-agent.sh)"]
    end

    subgraph scripts["Scripts & hooks (plugin scripts/)"]
        C0["config.sh<br/>require CLAUDE_ISSUE_*"]
        C7["herdr.sh<br/>call · probe"]
        C8["herdr-context.sh<br/>open · resolve · close · cleanup"]
        C9["herdr-agent.sh<br/>start · prompt · wait · observe · answer"]
        C10["herdr-result.sh<br/>collect"]
        C1["stack-proposals.sh"]
        C2["select-issue.sh"]
        C3["work-packages.sh<br/>waves · create · merge · finalize · cleanup · status"]
        C4["run-quiet.sh"]
        C5["outline.sh"]
        C6["close-issue.sh"]
        H1["hook require-run-quiet.sh"]
        H2["hook require-bounded-inspection.sh"]
        H3["hook restrict-plan-write.sh"]
    end

    subgraph project["Project (per repository)"]
        P0[".claude/settings.json → env CLAUDE_ISSUE_*<br/>CLAUDE.md ## Verification"]
        P1[".claude/workflow/issue-n/<br/>issue.json · plan.md · packages.ini · packages/wp-id.md<br/>reports/ · logs/ · merge-k.md · verification-k.md · fix-k.md"]
        P2[".claude/worktrees/issue-n/wp-id<br/>branches issue/n-wp-id · issue/n-integration"]
        P3["issue branch issue/n-slug<br/>(staged, uncommitted result)"]
    end

    subgraph github["GitHub (gh CLI)"]
        G1[(issues)]
        G2[(pull requests / branches)]
    end

    U --> S0 & S1 & S2 & S3
    S0 -- AskUserQuestion --> U
    S0 --> C1
    S0 -- probe --> C7
    S0 -- writes --> P0
    S1 -- gate --> C0
    C0 -. reads .-> P0
    S1 --> A1 --> A2 --> A3
    S1 -- probe --> C7
    S1 --> C8 --> HW
    S1 --> C9 --> A4
    S1 --> C10
    A4 -. report + commits .-> C10
    C10 -- READY_* --> A5 --> A6
    A6 -- FAIL --> A7 --> A6
    C8 & C9 & C10 --> C7
    HW --- A4
    S1 --> C3
    A1 --> C2 --> G1
    A2 --> C5 & C4
    A3 --> C3
    A4 --> C4
    A5 --> C3
    A2 -.- H1 & H2 & H3
    A4 -.- H1
    A1 -- issue.json --> P1
    A2 -- plan.md --> P1
    A3 -- packages.ini, specs --> P1
    A4 -- reports, commits --> P1 & P2
    A5 -- merge-k.md --> P1
    A5 -- finalize --> P3
    A6 -- verification-k.md --> P1
    A7 -- fix-k.md --> P1
    C3 -- worktrees --> P2
    S2 -- profile resolve --> C7
    S2 --> C8 & C9
    S2 --> A8 --> C6 --> G1 & G2
    S1 --> A6 & A7
    S3 --> G1

    classDef haiku fill:#e8f4ff,stroke:#5b9bd5,color:#000
    classDef sonnet fill:#fff4e0,stroke:#e0a030,color:#000
    classDef opus fill:#f3e8ff,stroke:#9b5de5,color:#000
    classDef herdr fill:#e8fff0,stroke:#2f9e5f,color:#000
    class A1,A2,A3,A6,A7,A8 herdr
    class A4,A5,HW herdr
```

Legend: green = Herdr runtime (its kind, model and execution mode come from the role's Herdr profile, never from this plugin). Dotted lines are hooks attached to an agent's `PreToolUse`; every hook and every script that depends on the tech stack refuses to run (exit 64) until `/issue-workflow:setup` has written the project's `CLAUDE_ISSUE_*` values. `herdr.sh` is the only place that talks to the `herdr` binary; the implementer runtime additionally needs `jq` and a running Herdr server (`herdr.sh probe` in step 0), reported as its own failure domain (section 7).

## 2. `develop-issue` sequence

```mermaid
sequenceDiagram
    autonumber
    actor U as User
    participant O as develop-issue (orchestrator)
    participant SEL as issue-selector (role-sel on Herdr)
    participant PL as issue-planner (role-plan on Herdr)
    participant WP as work-package-planner (role-wpp on Herdr)
    participant H as Herdr (herdr-*.sh)
    participant IMPL as issue-implementer ×N (on Herdr)
    participant MRG as implementation-merger (role-merge on Herdr)
    participant VER as acceptance-verifier (role-verify on Herdr)
    participant FIX as implementation-fixer (role-fix on Herdr)
    participant GH as GitHub

    U->>O: /issue-workflow:develop-issue [next|n]
    O->>O: 0. config gate: require_all_config (exit 64 → "run /issue-workflow:setup")
    O->>H: 0. herdr.sh probe → "server":true (else stop: Herdr unavailable)
    O->>H: 1. context open select role-sel → agent start --role issue-selector → prompt → wait
    H->>SEL: SELECTOR, WORKFLOW_DIR, REPORT (prompt file, paths only)
    SEL->>GH: select-issue.sh (gh issue list/view)
    SEL->>SEL: saves issue.json + select/select.md
    O->>H: herdr-result.sh role select role-sel --status-key ISSUE_SELECTION --accept READY
    H-->>O: exit 0 + fields.ISSUE_NUMBER / ISSUE_JSON (7 BLOCKED, 3 MISSING|MALFORMED) → context close
    O->>H: 2. context open n role-plan → agent start --role issue-planner → prompt → wait
    H->>PL: REPO, ISSUE, ISSUE_JSON, PLAN, REPORT (= PLAN)
    Note over PL: writes plan.md section by section<br/>gates: run-quiet · bounded inspection · plan-only writes<br/>PLAN_STATUS is the last line of plan.md
    O->>H: herdr-result.sh role n role-plan --status-key PLAN_STATUS --accept READY
    H-->>O: exit 0 READY (7 BLOCKED) → context close
    alt exit 3 MISSING|MALFORMED (turn budget hit)
        O->>H: close + reopen role-plan, fresh agent, same inputs + CONTINUE: yes (≤ CLAUDE_ISSUE_MAX_CONTINUATIONS)
    end
    O->>U: plan path + summary
    U-->>O: approve
    O->>O: branch issue/n-slug
    O->>H: 3. context open n role-wpp → agent start --role work-package-planner → prompt → wait
    H->>WP: ISSUE, ISSUE_JSON, PLAN, HEAD, REPORT (reports/packages.md)
    WP->>WP: work-packages.sh waves (validates packages.ini)
    O->>H: herdr-result.sh role n role-wpp --status-key 'WORK PACKAGES' --accept 'single|k packages in w waves'
    H-->>O: exit 0 + fields (7 BLOCKED, 3 MISSING|MALFORMED) → context close
    O->>O: work-packages.sh waves → JSON (ids, owns, test, waves)
    loop each wave
        O->>O: work-packages.sh create n base-ref ids…
        par batch ≤ CLAUDE_ISSUE_MAX_PARALLEL_IMPLEMENTERS
            O->>H: herdr-context.sh open n wp-id (worktree open)
            O->>H: herdr-agent.sh start n wp-id (claude --agent issue-implementer)
            H->>IMPL: process in the worktree pane
            O->>H: herdr-agent.sh prompt --file herdr/wp-id.prompt.md (MODE, SPEC, WORKTREE, BRANCH, BASE, TEST, REPORT + marker)
            Note over IMPL: commits on issue/n-wp-id<br/>builds via run-quiet.sh (hook enforced)
            O->>H: herdr-agent.sh wait (≤ CLAUDE_ISSUE_HERDR_MAX_WAIT_ROUNDS rounds)
            H-->>O: settled | working | blocked (7) | exited (10)
            O->>H: herdr-result.sh collect --report --base
            H-->>O: READY_FOR_MERGE | MISSING | INCOMPLETE | AMBIGUOUS | BLOCKED (from report + worktree only)
        end
        opt blocked or dialog (7 / unresolved)
            O->>U: observe output path + AskUserQuestion approve|reject|cancel|inspect
            U-->>O: decision
            O->>H: herdr-agent.sh answer --decision --expect (one call, the profile's keys, only now)
        end
        opt cut-off implementer (MISSING | INCOMPLETE | exited)
            O->>H: close context, open again, fresh start + prompt with CONTINUE: yes (≤ CLAUDE_ISSUE_MAX_CONTINUATIONS)
        end
        O->>H: herdr-context.sh close n wp-id (before any merge/finalize)
        O->>H: herdr-context.sh open n role-merge → agent start --role implementation-merger → prompt → wait
        H->>MRG: ISSUE_JSON, PLAN, REPO, ISSUE_BRANCH, BASE_REF, WAVE, PACKAGES, REPORTS, REPORT, FINALIZE yes|no
        MRG->>MRG: work-packages.sh merge → issue/n-integration
        MRG->>MRG: focused tests, conflict resolution, finalize (squash, staged)
        MRG->>MRG: writes merge-k.md with MERGE_STATUS
        O->>H: herdr-result.sh role n role-merge --status-key MERGE_STATUS --accept READY_FOR_VERIFICATION|READY_FOR_NEXT_WAVE
        H-->>O: exit 0 (7 BLOCKED, 3 MISSING|MALFORMED → stop, no continuation) → context close
    end
    O->>H: 5. context open n role-verify → agent start --role acceptance-verifier → prompt → wait
    H->>VER: REPO, ISSUE, ISSUE_JSON, PLAN, IMPLEMENTATION_REPORT, REPORT verification-1.md
    VER->>VER: git diff HEAD · focused tests · complete verification command
    VER->>VER: writes verification-1.md with VERIFICATION as its last line
    O->>H: herdr-result.sh role n role-verify --status-key VERIFICATION --accept 'PASS|FAIL'
    H-->>O: exit 0 PASS|FAIL (7 BLOCKED → stop; 3 MISSING|MALFORMED or an exited agent → runtime failure, never FAIL) → context close
    loop until PASS, ≤ CLAUDE_ISSUE_MAX_FIX_ATTEMPTS
        O->>H: 6. context open n role-fix → agent start --role implementation-fixer → prompt → wait
        H->>FIX: REPO, ISSUE, ISSUE_JSON, PLAN, VERIFICATION_REPORT, REPORT fix-k.md
        O->>H: herdr-result.sh role n role-fix --status-key FIX_STATUS --accept READY_FOR_REVERIFICATION
        H-->>O: exit 0 (7 BLOCKED, 3 MISSING|MALFORMED → stop, no continuation) → context close
        O->>H: context open n role-verify again → fresh verifier, verification-(k+1).md
        H-->>O: VERIFICATION: … → context close
    end
    O->>U: WORKFLOW_RESULT: PASS (diff --stat, report paths – nothing pushed or closed)
```

Single mode (`mode = single` or `CLAUDE_ISSUE_MAX_PARALLEL_IMPLEMENTERS=1`) skips the work-package planner, worktrees and merger: one `issue-implementer` runs on a Herdr workspace of the main working tree (`herdr-context.sh open n single`), works uncommitted there and writes `reports/single.md` with `IMPLEMENTATION_STATUS: READY_FOR_VERIFICATION`, which `herdr-result.sh collect` hands to the verifier. Since ISSUE-019 the verifier and the fixer are Herdr roles too (`role-verify`, `role-fix`), each opened, prompted and closed per attempt, so every re-verification runs in a fresh verifier context. In both modes a settled Herdr agent is never a result: `idle`/`done` and the pane text prove nothing; the report line and the worktree do, and the verifier/fixer loop stays the only PASS authority.

## 3. Git flow of the work packages

```mermaid
flowchart LR
    H["issue/n-slug @ HEAD"] -- "create n HEAD a b" --> WA["worktree wp-a<br/>branch issue/n-wp-a"]
    H -- "create n HEAD a b" --> WB["worktree wp-b<br/>branch issue/n-wp-b"]
    WA -- "merge n HEAD …" --> INT["worktree integration<br/>branch issue/n-integration"]
    WB -- "merge n HEAD …" --> INT
    INT -- "create n issue/n-integration c" --> WC["worktree wp-c (wave 2)<br/>branch issue/n-wp-c"]
    WC -- "merge n issue/n-integration …" --> INT
    INT -- "finalize n issue/n-slug<br/>(squash, staged, no commit;<br/>removes worktrees + temp branches)" --> ST["issue/n-slug<br/>staged changes"]
    ST -- "user commits + pushes" --> PR["pull request<br/>head issue/n-slug → default branch"]
    PR -- "merge on GitHub" --> DEF["default branch"]
    DEF -- "/issue-workflow:close-issue n" --> CL["close-issue.sh: close issue,<br/>delete issue/n-* branches,<br/>fast-forward local default branch"]
```

Exit codes of `work-packages.sh` that the agents react to: 3 invalid manifest, 5 package not ready (dirty worktree, no commits, unresolved merge), 6 merge conflict (resolved by the merger inside the integration worktree), 7 main working tree has staged or overlapping changes.

## 4. `close-issue` and `github-issue-creator`

```mermaid
flowchart TD
    subgraph close["/issue-workflow:close-issue n [pr]"]
        C1[close-issue skill] --> C0["herdr.sh profile resolve issue-close"] --> C2["issue-close (role-close on Herdr)"] --> C3["close-issue.sh > CLOSE_JSON"]
        C3 --> C4{PR with head issue/n-*<br/>MERGED into default branch?}
        C4 -- no --> C5["exit 3 or 5 → ISSUE_CLOSE: SKIPPED<br/>(names the candidates)"]
        C4 -- yes --> C6["delete remote branch<br/>delete local branch only if it equals origin"]
        C6 --> C7["gh issue close (unless already closed)"]
        C7 --> C8["fast-forward local default branch<br/>(never rewrite a diverged one)"]
        C8 --> C9["ISSUE_CLOSE: CLOSED (close.md) + CLOSE_JSON path"]
    end
    subgraph closeread["result"]
        C9 --> C10["herdr-result.sh role n role-close<br/>--status-key ISSUE_CLOSE --accept 'CLOSED|SKIPPED'<br/>(7 BLOCKED, 3 MISSING|MALFORMED = runtime failure)"] --> C11["herdr-context.sh close n role-close"]
        C5 --> C10
    end
```

```mermaid
flowchart TD
    subgraph creator["/issue-workflow:github-issue-creator <to-do>"]
        I1["gh repo view → repository"] --> I2["env CLAUDE_ISSUE_ID_PREFIX (default ISSUE)<br/>gh issue list → language, width"]
        I2 --> I3["CLAUDE.md ## Issue conventions<br/>## Verification (verify command)"]
        I3 --> I4["max(PREFIX-NNN) over issues + PRs → next ID"]
        I4 --> I5["draft: title + sections in backlog language"]
        I5 --> I6{AskUserQuestion:<br/>create as shown?}
        I6 -- adjust --> I5
        I6 -- yes --> I7["re-check ID free → gh issue create --body-file"]
        I7 --> I8["gh issue view → report ID, #number, URL"]
    end
```

## 5. Setup flow (once per project)

```mermaid
flowchart LR
    S1["/issue-workflow:setup"] --> S2["evidence: Makefile targets, build files,<br/>package.json scripts, CI run: lines"]
    S2 --> S3["AskUserQuestion: stack<br/>(options = stack-proposals.sh list + evidence)"]
    S3 --> S4["stack-proposals.sh <stack> → proposals"]
    S4 --> S5["AskUserQuestion ×4: verify cmd, focused test,<br/>roots + extensions, ignore dirs"]
    S5 --> S6{"AskUserQuestion:<br/>write this configuration?"}
    S6 -- change --> S5
    S6 -- write --> S7[".claude/settings.json env CLAUDE_ISSUE_*<br/>.gitignore entries<br/>CLAUDE.md ## Verification block"]
    S7 --> S8["restart session"]
    S8 --> S9["herdr.sh probe (read-only):<br/>bin · version · jq · server"]
```

No value is applied without the user choosing it; the proposals are options, not defaults. The Herdr runtime is probed, never configured or started, by the setup skill: a failing probe is reported with the missing piece (binary, `jq`, server) and the workflow later stops at the same probe in step 0 of `develop-issue`.

## 6. Agent contract

### 6a. Portable role contracts (roles/)

| Role | Inputs | Writes | Gates | Status line |
|---|---|---|---|---|
| `issue-selector` | `SELECTOR` (`next` or a positive issue number), `WORKFLOW_DIR`, `REPORT` | `issue-<n>/issue.json` (the command's JSON, unchanged) and `REPORT` (`select/select.md`) | – | `ISSUE_SELECTION:` |
| `issue-planner` | `REPO`, `ISSUE`, `ISSUE_JSON`, `PLAN`, `REPORT` (= `PLAN`), optionally `CONTINUE: yes` | `plan.md` only (`PLAN_STATUS:` is its last line) | run-quiet, bounded-inspection, plan-write | `PLAN_STATUS:` |
| `work-package-planner` | `ISSUE`, paths of `plan.md` and `issue.json`, `HEAD`, `REPORT` (`reports/packages.md`) | `packages.ini`, one spec per package under `packages/`, `REPORT` | – | `WORK PACKAGES:` |
| `issue-implementer` | `MODE`, `REPO`, `SPEC` or `plan.md`, `WORKTREE`, `BRANCH`, `BASE`, `TEST`, `REPORT`, optionally `CONTINUE: yes` | owned paths inside the worktree (single mode: the plan's scope in the main working tree), `REPORT`, logs | run-quiet | `IMPLEMENTATION_STATUS:` |
| `implementation-merger` | `ISSUE`, paths of `issue.json` and `plan.md`, `BASE_REF`, `WAVE`, `PACKAGES`, `REPORTS`, `REPORT`, `FINALIZE` | conflict resolutions and commits inside the integration worktree, `REPORT` | – | `MERGE_STATUS:` |
| `acceptance-verifier` | `REPO`, `ISSUE` and the paths `ISSUE_JSON`, `PLAN`, `IMPLEMENTATION_REPORT`, `REPORT` | `REPORT` only | – | `VERIFICATION:` |
| `implementation-fixer` | `REPO`, `ISSUE` and the paths `ISSUE_JSON`, `PLAN`, `VERIFICATION_REPORT`, `REPORT` | the source and test files the reported failures require, `REPORT` | – | `FIX_STATUS:` |
| `issue-close` | `REPO`, `ISSUE`, optionally `PR`, and the paths `REPORT` and `CLOSE_JSON` | `REPORT` and `CLOSE_JSON` only | – | `ISSUE_CLOSE:` |

`roles/<role>.md` is the portable contract of a workflow role: purpose, inputs, writes, gates and report protocol, in that fixed order, followed by the role's rules. It is what any runtime can deliver – it carries no frontmatter, names no model and no tool set, and says nothing about turn budgets (the orchestrator bounds an agent by wait rounds and continuations instead). The `Gates` column names the mechanical checkers that `bash scripts/roles.sh gates <role>` prints – `run-quiet`, `bounded-inspection`, `plan-write`, or `–` for a role that needs none. A checker is an ordinary program with two call modes (hook JSON on stdin, or `--command`/`--path` on the argv), so a host without tool-call hooks can run it before each command itself; a host that can install none of a role's gates must not run that role.

### 6b. Claude Code adapter (agents/)

| Agent | Runtime today | Model | maxTurns | Tools | Hooks (PreToolUse) | Writes | Returns |
|---|---|---|---|---|---|---|---|
| `issue-selector` | Herdr (`role-sel`, kind from the profile) | haiku | 6 | Bash | – | – | `ISSUE_JSON` block, `ISSUE_SELECTION: BLOCKED` on error |
| `issue-planner` | Herdr (`role-plan`, kind from the profile) | opus | 60 | Read, Grep, Glob, Bash, Write, Edit | require-run-quiet, require-bounded-inspection, restrict-plan-write | `plan.md` only | `PLAN_STATUS: READY \| BLOCKED` |
| `work-package-planner` | Herdr (`role-wpp`, kind from the profile) | opus | 40 | Read, Grep, Glob, Bash, Write | – | `packages.ini`, `packages/wp-<id>.md` | `WORK PACKAGES: single \| k packages in w waves \| BLOCKED` |
| `issue-implementer` | Herdr (`single`/`wp-<id>`, kind from the profile) | sonnet | 60 (subagent budget; on Herdr bounded by wait rounds and continuations instead) | Read, Edit, Write, Grep, Glob, Bash | require-run-quiet (fires in the `--agent` main session too) | worktree commits, `reports/wp-<id>.md` or `reports/single.md`, logs | `IMPLEMENTATION_STATUS: READY_FOR_MERGE \| READY_FOR_VERIFICATION \| BLOCKED` — read by `herdr-result.sh collect` from the report file |
| `implementation-merger` | Herdr (`role-merge`, kind from the profile) | sonnet | 40 | Read, Edit, Write, Grep, Glob, Bash | – | integration commits, staged issue branch, `merge-<wave>.md` | `MERGE_STATUS: READY_FOR_VERIFICATION \| READY_FOR_NEXT_WAVE \| BLOCKED` |
| `acceptance-verifier` | Herdr (`role-verify`, kind from the profile) | sonnet | 60 | Read, Grep, Glob, Bash, Write | – | `verification-<attempt>.md` only | `VERIFICATION: PASS \| FAIL \| BLOCKED` |
| `implementation-fixer` | Herdr (`role-fix`, kind from the profile) | sonnet | 60 | Read, Edit, Write, Grep, Glob, Bash | – | source fixes, `fix-<attempt>.md` | `FIX_STATUS: READY_FOR_REVERIFICATION \| BLOCKED` |
| `issue-close` | Herdr (`role-close`, kind from the profile) | haiku | 6 | Bash | – | `close.md`, `close.json` | `CLOSE_JSON` block, `ISSUE_CLOSE: CLOSED \| SKIPPED \| BLOCKED` |

`agents/<role>.md` is the Claude Code adapter of the contract of section 6a: hand-maintained frontmatter plus a body that is byte-identical to `roles/<role>.md`, generated by `bash scripts/roles.sh sync` and proven by `bash scripts/roles.sh check-sync` (exit 1, listing every role whose adapter body drifted from its contract). The adapter is where the provider choices live – `model`, `maxTurns`, `tools`, `disallowedTools`, `permissionMode` and the `PreToolUse` registrations of the role's gates; the contract never names a model and never carries one of those keys.

Role ID = agent name: since ISSUE-013 every row of this table has exactly one stable, provider-neutral role id, and it is the name in the first column. The canonical list lives in `scripts/roles.sh` (`roles.sh list`, `roles.sh check <role>`, `roles.sh contract <role>`, `roles.sh gates <role>`), not in `agents/`, which is the Claude Code adapter of those roles. A role says which work is done; the execution context (`<issue>/<ctx>`), the Herdr agent name (`iw<issue>-<ctx>`) and the agent kind (resolved by the role's Herdr profile) are separate fields, and `herdr-agent.sh start` takes the role as a required `--role <role>` and records it as `role`. The plugin maps no role to a provider, a model or an execution mode — that resolution is Herdr's. On agent kind `claude` every role has a start path, and it is the same one for all of them: `--agent issue-workflow:<role> --permission-mode <mode>`, which loads the role's adapter and with it the gates of section 6a. On any other kind the gates of a role are confirmed by one thing only: the `gates = hooks` assertion of its profile, with which the machine owner states that the runtime's own hook adapter (shipped by the Herdr profile plugin under `adapters/<kind>/`) is installed and trusted there. Without it a role that declares gates is refused with exit 64 `gates_unenforceable` before any Herdr call and before any record write – unconfirmed gates never run unguarded; a gate-free role passes through unchanged. The context record therefore carries `adapter` (`claude-agent` or `none`), `gatesEnforcedBy` (`claude-agent`, `profile:hooks` or `null`) and `gates` (the declared gate ids) next to `role`, `agentName`, `agentPaneId` and `agentKind`. The plugin passes no permission bypass and no hook-trust bypass to any runtime.

Roles on Herdr today: all eight — issue-selector, issue-planner, work-package-planner (ISSUE-017, in their `role-<short>` contexts), issue-implementer and implementation-merger (ISSUE-018, context `role-merge`), acceptance-verifier, implementation-fixer and issue-close (ISSUE-019, contexts `role-verify`, `role-fix` and `role-close`). Claude Code subagents today: none. A Herdr role is a separate agent process that `scripts/herdr-agent.sh start` asks Herdr to run on the kind the role's profile resolves; on kind `claude` that process loads the same agent definition through `--agent`, which is why the adapter frontmatter below still describes the Claude runtime. Section 8 lists every place where this coupling to Claude lives.

Every agent has `permissionMode: default` and `disallowedTools: Agent` (no nested orchestration). The values mirror the agent frontmatter under `agents/`; `tests/test-issue-workflow.sh` pins the turn budgets and hook registrations, and since ISSUE-012 the exact `model`, `maxTurns`, `tools` and `hooks` values of every agent file, so that a change of the coupling is a visible test failure, never a silent drift. The implementer's Herdr process is started with `--permission-mode acceptEdits` (`CLAUDE_ISSUE_HERDR_PERMISSION_MODE`), never with a permission bypass; a dialog it shows is answered only through `herdr-agent.sh answer` after the user decided (safeguards S18 and S24), whose keys are not the plugin's but come from the Herdr profile of the agent kind (`herdr.sh profile respond <kind> <decision>`), and `tests/test-herdr-workflow.sh` runs the whole script chain of the sequence above against a disposable repository.

## 7. Herdr script chain and failure domains

The selection and planning roles (`role-sel`, `role-plan`, `role-wpp`) and the implementers run outside the Claude Code session. Everything the orchestrator does with them goes through one fixed chain of plugin scripts; the skill never calls the `herdr` binary, never sends keys or text to a pane and never answers a dialog without the user. Each script prints one JSON line and a fixed exit code, and every script reaches Herdr only through `herdr.sh`, so binary resolution (`CLAUDE_ISSUE_HERDR_BIN`, then `herdr` on the PATH), session scoping (`CLAUDE_ISSUE_HERDR_SESSION`) and reply validation exist exactly once.

```mermaid
flowchart LR
    P["herdr.sh probe<br/>(step 0: bin, version, jq, server, profiles)"] --> RP["roles.sh profiles<br/>(step 0: herdr.sh profile resolve for every role)"]
    RP --> WPC["work-packages.sh create<br/>(worktree + branch per package)"]
    WPC --> O["herdr-context.sh open<br/>(workspace on the worktree, record herdr/ctx.json)"]
    O --> ST["herdr-agent.sh start --role<br/>(the role's adapter: claude --agent issue-workflow:issue-implementer)"]
    ST --> PR["herdr-agent.sh prompt --file<br/>(once per attempt, delivery marker)"]
    PR --> W["herdr-agent.sh wait<br/>(bounded rounds)"]
    W -- "blocked / unresolved / ambiguous" --> OB["herdr-agent.sh observe<br/>(pane → ctx.output.txt)"]
    OB -- "user decided" --> AN["herdr-agent.sh answer<br/>(one call, the profile's keys, --expect)"]
    AN --> W
    OB -- "delivered" --> W
    W -- "settled / exited" --> CO["herdr-result.sh collect<br/>(report line + worktree evidence)"]
    CO --> CL["herdr-context.sh close<br/>(before any git worktree removal)"]
    CL --> M["work-packages.sh merge · finalize · cleanup<br/>(implementation-merger)"]
    M --> V["acceptance-verifier ⇄ implementation-fixer<br/>(role-verify / role-fix on Herdr,<br/>unchanged PASS authority)"]
```

The chain is `herdr.sh probe → roles.sh profiles → work-packages.sh create → herdr-context.sh open → herdr-agent.sh start → prompt → wait (→ observe → answer) → herdr-result.sh collect → herdr-context.sh close → work-packages.sh merge/finalize/cleanup`; the selection and planning roles run the same chain without `work-packages.sh` and with `herdr-result.sh role` in place of `collect` (`herdr-context.sh open <n|select> role-<short> → herdr-agent.sh start --role <role> → prompt → wait → herdr-result.sh role … --status-key <KEY> --accept <ERE> → herdr-context.sh close`, the close also on every failure path); single mode opens the workspace on the main working tree and skips `create`, `merge` and `finalize`. `tests/test-herdr-workflow.sh` runs exactly this chain against a disposable repository and the fake Herdr and pins the argv sequence per context; `tests/test-herdr-smoke.sh` runs the same chain against a real Herdr on explicit opt-in. `herdr.sh probe` and `roles.sh profiles` are both step 0: the first says whether Herdr and the role-runtime resolver exist, the second resolves every role through `herdr.sh profile resolve <role>` so that a missing capability (64), an unknown profile (3) or an invalid configuration (4) is seen before the first agent instead of in the middle of a wave. `herdr-agent.sh start --role` therefore no longer knows an agent kind at all: it asks `herdr.sh profile resolve <role>` before the first Herdr call and takes kind, model, execution mode and the native start arguments from that answer, so no mapping from a role to a provider, a model or a mode exists anywhere in the plugin. It is given the logical role (`--role <role>`) and resolves its adapter from the resolved kind: on agent kind `claude` it builds `--agent issue-workflow:<role> --permission-mode <mode>` for every role, so the role's contract and its gates come from the adapter `agents/<role>.md`; on any other kind it refuses a role that declares gates with exit 64 `gates_unenforceable` before the first Herdr call and passes a gate-free role through unchanged.

Every failure has one domain, so that a Herdr outage, a dialog, an undelivered prompt and a failed verification are never confused with one another. The exit codes are fixed by the scripts (`tests/test-herdr*.sh` pin them):

| Domain | Where | Exit codes | Orchestrator reaction |
|---|---|---|---|
| workflow / configuration / policy rejection | `config.sh`, `work-packages.sh`, usage and preconditions of every `herdr-*.sh` | 64 (unconfigured project, usage, invalid value), 2 (precondition: not the main working tree, missing record or worktree), 3 (invalid manifest), 7 (`waves`: dirty owned paths) | stop; point at `/issue-workflow:setup` or show the script's message |
| Herdr unavailable / runtime failure | `herdr.sh` (passed through by every `herdr-*.sh`) | 64 (binary or `jq` missing), 1 (Herdr reported an error), 65 (malformed reply), 70 (unexpected exit, not a Herdr binary), 2 (CLI syntax) | stop before the first agent (`probe`), otherwise report next to the collected status — never as a configuration error, never as a verifier verdict |
| role runtime resolution | `herdr.sh profile`, `roles.sh profiles`, `herdr-agent.sh start` | 64 (`profile_capability_missing`: the Herdr plugin `issue-workflow.profiles` is not linked or disabled; also `kind_override_removed`), 3 (`unknown_profile`, `no_fallback`), 4 (`invalid_profile`, `env_unsupported`, `config_missing`) | stop before the first agent, name the role and the resolver's code, print the `herdr plugin link` hint; never guess a runtime and never start on a default kind or model |
| provider exhausted | `herdr-agent.sh start`, `prompt`, `wait`, `observe` (`herdr-result.sh collect` records it as `evidence.exhausted`) | 11 (`exhausted`: the pane matched the `exhausted` pattern of the record's profile; nothing was sent to the pane) | close the context, reopen it, start once with `--fallback` on the profile the configuration names, report it to the user; a second exit 11 or `no_fallback` stops as `IMPLEMENTATION_STATUS: BLOCKED` |
| agent startup failure | `herdr-agent.sh start` | 4 (`agent_name_taken`), 5 (`startup_blocked`, `no_pane`, `stale_context`), 6 (`startup_timeout`) | `startup_blocked` is a dialog (user decides); the others stop with the message |
| agent blocked / interactive | `herdr-agent.sh prompt`, `wait`, `observe`, `answer` | 7 (`blocked`, or a visible dialog: `unresolved`), 5 (`answer`: `expectation_mismatch`, `not_interactive`; `observe`: unknown status), 64 (`answer`: `no_dialog_profile`, the agent kind has no dialog profile — nothing read, nothing sent) | show the pane text path, ask the user (approve, reject, cancel, inspect), carry the user's decision through `answer` only (its keys come from the Herdr profile); on `no_dialog_profile` the dialog stays unresolved and the user answers it by hand in the pane |
| prompt delivery ambiguity | `herdr-agent.sh prompt` | 8 (`ambiguous`: stall or timeout, never proof of non-delivery), 9 (`duplicate_prompt`: refused until `observe` decided) | `observe` first; one more `prompt` only after `not_delivered`; a second ambiguous delivery stops |
| agent execution failure / exited | `herdr-agent.sh` (`agent_gone`, `exited`); `herdr-result.sh` records it as evidence | 10 | collect what is left; `MISSING`/`INCOMPLETE` consume one continuation |
| implementation not ready | `herdr-result.sh collect` | 3 (`MISSING`, `INCOMPLETE`, `AMBIGUOUS`), 7 (`BLOCKED`) | continuation within `CLAUDE_ISSUE_MAX_CONTINUATIONS`, `observe` for `AMBIGUOUS`, stop on `BLOCKED` |
| role result not ready | `herdr-result.sh role` (selector, planner, work-package planner) | 3 (`MISSING`: no report file, `MALFORMED`: no `<KEY>:` line or an unexpected value), 7 (the blocked value of the role's status key) | the planner is continued with a fresh agent within `CLAUDE_ISSUE_MAX_CONTINUATIONS`; the selector and the work-package planner stop with the report path; `BLOCKED` always stops |
| package / merge / finalize safety | `work-packages.sh create`, `merge`, `finalize` | 4 (branch or path exists), 5 (not ready: dirty worktree, no commits, unresolved integration), 6 (merge conflict, left inside the integration worktree), 7 (main working tree has staged or overlapping changes) | the merger resolves conflicts in the integration worktree; everything else stops with the message |
| verifier failure | `acceptance-verifier` (role context `role-verify`) | none — `VERIFICATION: PASS`, `FAIL` or `BLOCKED` as the last line of `verification-<attempt>.md`, read by `herdr-result.sh role` (0 / 0 / 7) | `FAIL` enters the fix loop (≤ `CLAUDE_ISSUE_MAX_FIX_ATTEMPTS`), `BLOCKED` stops; a missing or malformed report and an exited agent are exit 3 and belong to the Herdr/runtime domain above ("verifier produced no verdict — Herdr/provider failure, not FAIL"), never to this one |

What Herdr owns after the migration: terminal, pane and agent lifecycle (workspace on a worktree, process start and readiness detection, prompt submission, lifecycle wait, blocked detection, screen reads). What stays in the plugin: eligibility and configuration gates, package ownership, dependency and dirty-tree checks, merge/finalize safety, non-destructive cleanup, bounded continuations and fix attempts, the refusal to auto-answer dialogs or to resend an ambiguous prompt, result collection from evidence, and the verifier as the only PASS authority. Nothing of the former subagent-implementer orchestration remains as a fallback: without Herdr, `develop-issue` stops at step 0 with the probe's diagnostic.

## 8. Provider-specific surface (baseline, ISSUE-012)

Everything that ties the workflow to Claude Code as a provider — agent kinds, model pins, `claude` start arguments, dialog keys, hook JSON — lives in the places below. ISSUE-012 freezes this list and its regression pins as the baseline of the provider-neutral migration (ISSUE-013 ff.); no production path changes with it. One bullet per location, with the value that is pinned today and the test that pins it. The baseline text itself is never rewritten, so that what was frozen stays readable; where a migration step has since changed a location, the bullet carries a trailing **ISSUE-NNN:** note saying what moved:

- `agents/*.md` (all eight files) – the Claude Code adapter of `roles/*.md`: hand-maintained frontmatter plus a body that is byte-identical to the role's contract (`roles.sh sync` writes it, `roles.sh check-sync` proves it, exit 1 on drift). The provider-specific part is the frontmatter: `model` — `haiku` for `issue-selector` and `issue-close`, `opus` for `issue-planner` and `work-package-planner`, `sonnet` for `issue-implementer`, `implementation-merger`, `acceptance-verifier` and `implementation-fixer`; `maxTurns` — 6 (selector, close), 40 (work-package-planner, merger), 60 (planner, implementer, verifier, fixer); `tools` and `disallowedTools` as in the table of section 6; `permissionMode: default` everywhere; `hooks:` (PreToolUse, `type: command`) only in `issue-planner` (three: `require-run-quiet.sh`, `require-bounded-inspection.sh` on `Bash`, `restrict-plan-write.sh` on `Write|Edit`) and `issue-implementer` (one: `require-run-quiet.sh` on `Bash`). Pinned exactly, per agent, by `tests/test-issue-workflow.sh` (block "Baseline of the Claude-specific surface").
- `roles/*.md` (all eight files, provider-neutral by construction): the portable role contracts – first line `# Role: <role>`, then `## Purpose`, `## Inputs`, `## Writes`, `## Gates`, `## Report protocol`, then the role's rules. No frontmatter, no `model`, `tools`, `maxTurns`, `permissionMode` or `hooks` key, and no model name anywhere; turn budgets are adapter metadata, so the contract bounds an agent by wait rounds and continuations instead. This is the file a non-Claude runtime is handed; the skill passes its path (`CONTRACT: <plugin root>/roles/issue-implementer.md`), never its text.
- `scripts/roles.sh` (ISSUE-013, provider-neutral by construction): the canonical eight role ids, `is_role`/`require_role` and the CLI `list|check <role>|contract <role>|gates <role>|render <role>|sync [<role>…]|check-sync`. `gates` prints the mechanical gate ids of a role (`issue-planner`: run-quiet, bounded-inspection, plan-write; `issue-implementer`: run-quiet; every other role: nothing), `contract` the contract path, `sync` the adapter bodies and `check-sync` their equality with the contracts; an unknown role stays exit 64. It contains no provider, model or mode and no mapping to one; `tests/test-issue-workflow.sh` ([S21]) pins the list, its order, the equality with `agents/*.md` and the absence of any model or provider name under `scripts/`. **ISSUE-014:** `roles.sh profiles` was added as the step-0 preflight — it resolves every role through `herdr.sh profile resolve` and prints the result per role (exit 0, 3 unknown, 4 invalid, 64 capability missing); it still decides nothing itself.
- `scripts/herdr-agent.sh` `cmd_start`: the logical role is a required `--role <role>`, validated through `roles.sh` before any Herdr call and any record write and stored as the record field `role` next to `agentName`, `agentPaneId` and `agentKind`; on kind `claude` every role has a start path and it is the same one for all of them, and reusing an agent recorded for another role is exit 5 `role_mismatch`. On any other kind a role that declares gates (`roles.sh gates <role>`) is refused with exit 64 `gates_unenforceable` before any Herdr call and any record write, because that kind has no adapter that installs the checkers; a gate-free role passes through unchanged. The record therefore also holds `adapter` (`claude-agent` or `none`) and `gates` (the declared gate ids). The agent kind defaults to Claude (`kind="${CLAUDE_ISSUE_HERDR_AGENT_KIND:-claude}"`) and is passed to Herdr as `agent start <name> --kind <kind>`; only for `kind == claude` the script builds the claude argv `--agent issue-workflow:<role> --permission-mode "${CLAUDE_ISSUE_HERDR_PERMISSION_MODE:-acceptEdits}"` plus `--plugin-dir "$CLAUDE_PLUGIN_ROOT"` when the plugin root is known; any other kind gets no argv of its own and only the pass-through arguments after `--`. The kind is stored as `agentKind` in the context record. Pinned by `tests/test-herdr-agent.sh` (static contracts: kind default, exact argv line, plugin-dir line, exactly one `claude` branch; live: `--kind claude` with `--permission-mode acceptEdits` by default, the `CLAUDE_ISSUE_HERDR_PERMISSION_MODE` and `CLAUDE_PLUGIN_ROOT` overrides, another kind with only the pass-through arguments; the "no permission bypass" rule of the skill is [S20] of `tests/test-issue-workflow.sh`). **ISSUE-014:** `cmd_start` no longer knows an agent kind. It resolves the role's profile first (`herdr.sh profile resolve <role>`, the Herdr plugin `issue-workflow.profiles`) and takes kind, model, execution mode and the native start arguments from that answer; the argv is the adapter's arguments, then the profile's, then the caller's. `CLAUDE_ISSUE_HERDR_AGENT_KIND` is gone from the production path and survives only as the refusal `kind_override_removed` (exit 64) for a variable that is still set; `CLAUDE_ISSUE_HERDR_PERMISSION_MODE` stays, as an argument of the Claude adapter alone. Pinned by [S23] of `tests/test-issue-workflow.sh` and by `tests/test-herdr-agent.sh`.
- `scripts/herdr-agent.sh` `cmd_answer` dialog keys (**ISSUE-015:** no longer a provider-specific location): `cmd_answer` holds no dialog-key knowledge at all. The semantic decision `approve`/`reject`/`cancel` goes to `herdr.sh profile respond <kind> <decision>` with the agent kind of the context record, and the keys come back from the owner's `profiles.ini` (`[dialog <kind>]`), so a new provider's dialogs are described in the Herdr configuration, never here; every key of one decision then goes out in exactly one `agent send-keys` call. An agent kind without a `[dialog <kind>]` section — and a record that names no kind at all — is refused with exit 64 `no_dialog_profile` before anything is read or sent, so that dialog stays unresolved and is answered by hand in the pane. What stays Claude-Code-shaped here is `looks_interactive`, which recognizes the Claude Code TUI (`[y/n]`, `(y/N)`, `(Y/n)`, `Do you want`, `Press Enter`, `Esc to`, a highlighted numbered option `❯ 1.`, `Allow` + `Deny`) and is shared by `observe` and `answer`. Pinned by `tests/test-herdr-answer.sh`.
- `scripts/hooks/require-run-quiet.sh`, `require-bounded-inspection.sh`, `restrict-plan-write.sh`: mechanical checkers with two call modes – the Claude Code PreToolUse hook JSON on stdin (`tool_input.command`, `tool_input.file_path`) and the host-neutral argv form `--command '<command>'` or `--path '<file>'`, which synthesises the same JSON shape so the matching code exists exactly once. Both block with exit 2, allow with exit 0 and stay unconfigured with exit 64, and both stay jq-free. The Claude Code `PreToolUse` registration in the adapter frontmatter above is one adapter for them (it fires for the Herdr-run implementer because `--agent` loads that frontmatter); a runtime without tool hooks runs the same checker itself, and a kind whose adapter can install none of a role's gates is refused with `gates_unenforceable` instead of running the role unguarded. Pinned by `tests/test-issue-workflow.sh` ([S1], [S2], [S3]).
- `skills/develop-issue/SKILL.md` step 4e.1: names the `claude` process, `--agent issue-workflow:<role>`, `--permission-mode` from `CLAUDE_ISSUE_HERDR_PERMISSION_MODE` (default `acceptEdits`) and the rule never to pass `--dangerously-skip-permissions`, and explains contract versus adapter – `roles/<role>.md` is what the role is, `agents/<role>.md` is how Claude Code runs it, and a kind without such an adapter is refused for a gated role with exit 64 `gates_unenforceable`. The prompt files of steps 4a.2 and 4b.2 carry the line `CONTRACT: <plugin root>/roles/issue-implementer.md` (the path only, never the text); step 4c names the workspace trust dialog of a fresh `claude` process. Pinned by `tests/test-issue-workflow.sh` ([S18], [S20]) and `tests/test-herdr-agent.sh`. **ISSUE-014:** step 4e.1 now states that kind, model and mode come from the role's Herdr profile and that the adapter follows from the resolved kind; the agent-kind variable is named nowhere in the skill any more, step 0 gained the profile preflight (`roles.sh profiles`, failure domain `Herdr profile capability missing`) and step 4e.5 the `exhausted`/`--fallback` rule.
- `README.md` environment table: `CLAUDE_ISSUE_HERDR_AGENT_KIND` (default `claude`) and `CLAUDE_ISSUE_HERDR_PERMISSION_MODE` (default `acceptEdits`, "a bypass is never passed"). Pinned by `tests/test-issue-workflow.sh` (every `CLAUDE_ISSUE_HERDR_*` variable the scripts read must be documented there). **ISSUE-014:** the agent-kind row was removed from the table — the knob no longer exists, so the documentation loop of the test skips exactly that variable; the README documents the Herdr plugin `issue-workflow.profiles` under "Profiles" instead, and the permission-mode row says "claude adapter only".
- `skills/setup/SKILL.md` runtime knobs: the same two variables with their defaults, next to the other `CLAUDE_ISSUE_HERDR_*` knobs, and the reminder that the implementer's `claude` process reads `.claude/settings.json` from its worktree. Pinned by `tests/test-issue-workflow.sh` (the setup skill must name every `CLAUDE_ISSUE_HERDR_*` variable). **ISSUE-014:** the agent-kind knob is gone from that list too; step 8 prints the probe's `profiles` object and the `herdr plugin link`/`config-dir`/`doctor` commands, and states that a role's kind, model and mode are configured in Herdr, never here.
- This document, sections 6 and 8, and `safeguards.md` (section "Provider-neutral migration: capability dependencies"): the `Runtime today` column, the "Roles on Herdr today" sentence and the per-safeguard capability dependencies are pinned by `tests/test-issue-workflow.sh` so that the baseline text and the tests move together.
