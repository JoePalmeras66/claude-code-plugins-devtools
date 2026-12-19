# issue-workflow – architecture

How the skills, agents, scripts, hooks and project artifacts of the plugin interact. The diagrams are Mermaid and render inline on GitHub. The contract test (`tests/test-issue-workflow.sh`) checks that this file names every agent, skill and Herdr script, the script chain of section 7 and every failure domain, so it cannot silently fall behind the code.

## 1. Component map

<!-- ask-scope: approve-only -->

Skills are what the user invokes (`/issue-workflow:<skill>`); they orchestrate and never do the work themselves. Roles are the eight logical units of work, each defined by its gates, its writes, its status key and its report file — never by a provider, a model or an execution mode. Each role calls the bundled scripts and writes its full report to a file under the project's `.claude/worktrees/workflow/issue-<n>/`, returning at most ten lines to the orchestrator. Every one of them runs on [Herdr](https://herdr.dev): the selector, the planner and the work-package planner in their `role-<short>` contexts, `issue-implementer` (one fresh process per execution context), `implementation-merger` (context `role-merge`), and `acceptance-verifier`, `implementation-fixer` and `issue-close` (contexts `role-verify`, `role-fix` and `role-close`). Each of them is started, prompted and observed through the `herdr-*.sh` scripts, and which runtime it gets — agent kind, model, execution mode, start arguments and, on a kind this plugin ships no adapter for, the `gates = hooks` assertion that confirms its mechanical gates — is resolved by the role's Herdr profile alone, never by this plugin. One workflow may therefore mix kinds across its roles. Their results are collected from their report files and (for the implementer) the worktree, never from a terminal state.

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
        S4["/issue-workflow:atomic-commits-and-open-pr"]
    end

    subgraph agents["Roles on Herdr (role-&lt;short&gt; contexts)"]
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
        C11["select-issue-save.sh<br/>deterministic selection, no agent<br/>exit 0 READY · 7 BLOCKED · 64 usage"]
        C2["select-issue.sh"]
        C3["work-packages.sh<br/>waves · create · merge · finalize · cleanup · status"]
        C4["run-quiet.sh"]
        C12["evidence-impact.sh<br/>snapshot · resolve"]
        C13["verify-tasks.sh<br/>classify · run · aggregate · wait"]
        C5["outline.sh"]
        C6["close-issue.sh"]
        C7["atomic-pr.sh<br/>prepare · gate · merge"]
        H1["hook require-run-quiet.sh"]
        H2["hook require-bounded-inspection.sh"]
        H3["hook restrict-plan-write.sh"]
    end

    subgraph project["Project (per repository)"]
        P0[".claude/settings.json → env CLAUDE_ISSUE_*<br/>CLAUDE.md ## Verification"]
        P1[".claude/worktrees/workflow/issue-n/<br/>issue.json · plan.md · plan/*.md · packages.ini · packages/wp-id.md · packages/wp-id/<br/>reports/ · reports/*.d/ · logs/ · merge-k.md · merge-k.d/<br/>verification-k.md · verification-k.d/ · fix-k.md · fix-k.d/ · dev-server.pid · dev-server.log"]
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
    S1 --> C11 --> A2 --> A3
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
    C11 --> C2 --> G1
    A2 --> C5 & C4
    A3 --> C3
    A4 --> C4
    A5 --> C3
    A2 -.- H1 & H2 & H3
    A4 -.- H1
    C11 -- issue.json + select/select.md --> P1
    A2 -- plan.md + plan/*.md --> P1
    A3 -- packages.ini, specs --> P1
    A4 -- reports, commits --> P1 & P2
    A5 -- merge-k.md --> P1
    A5 -- finalize --> P3
    A6 -- verification-k.md --> P1
    A6 --> C12 --> P1
    A6 --> C13 --> P1
    A7 -- fix-k.md --> P1
    C3 -- worktrees --> P2
    S2 -- profile resolve --> C7
    S2 --> C8 & C9
    S2 --> A8 --> C6 --> G1 & G2
    S1 --> A6 & A7
    S3 --> G1

    classDef herdr fill:#e8fff0,stroke:#2f9e5f,color:#000
    class A2,A3,A6,A7,A8 herdr
    class A4,A5,HW herdr
```

Legend: green = Herdr runtime (its kind, model and execution mode come from the role's Herdr profile, never from this plugin). Dotted lines are hooks attached to an agent's `PreToolUse`; every hook and every script that depends on the tech stack refuses to run (exit 64) until `/issue-workflow:setup` has written the project's `CLAUDE_ISSUE_*` values. `herdr.sh` is the only place that talks to the `herdr` binary; the implementer runtime additionally needs `jq` and a running Herdr server (`herdr.sh probe` in step 0), reported as its own failure domain (section 7).

## 2. `develop-issue` sequence

<!-- /ask-scope -->
<!-- ask-scope: approve-only -->

```mermaid
sequenceDiagram
    autonumber
    actor U as User
    participant O as develop-issue (orchestrator)
    participant PL as issue-planner (role-plan on Herdr)
    participant WP as work-package-planner (role-wpp on Herdr)
    participant H as Herdr (herdr-*.sh)
    participant IMPL as issue-implementer ×N (on Herdr)
    participant MRG as implementation-merger (role-merge on Herdr)
    participant VER as acceptance-verifier (role-verify on Herdr)
    participant FIX as implementation-fixer (role-fix on Herdr)
    participant GH as GitHub

    U->>O: /issue-workflow:develop-issue [next|n] [mode=APPROVE|mode=AUTO]
    O->>O: 0. config gate: require_all_config (exit 64 → "run /issue-workflow:setup")
    O->>H: 0. herdr.sh probe → "server":true (else stop: Herdr unavailable)
    O->>GH: 1. select-issue-save.sh next|n (select-issue.sh → gh issue list/view)
    O->>O: issue-n/issue.json + select/select.md (exit 0 READY, 7 BLOCKED)
    Note over O: deterministic selection, no Herdr agent and no role context;<br/>ISSUE_NUMBER / ISSUE_JSON from select/select.md, exit 64 = usage error
    O->>O: 2. repo-inventory.sh ensure → INVENTORY (inventory/inventory.md, state reused|built)
    O->>O: workflow-summary.sh set n inventory=reused|built|unavailable
    O->>H: 2. context open n role-plan → agent start --role issue-planner → prompt → wait
    H->>PL: REPO, ISSUE, ISSUE_JSON, PLAN, REPORT (= PLAN), optionally INVENTORY
    Note over PL: writes each section to plan/*.md, indexes it in plan.md<br/>gates: run-quiet · bounded inspection · plan-only writes<br/>PLAN_STATUS is the last line of plan.md
    O->>H: herdr-result.sh role n role-plan --status-key PLAN_STATUS --accept READY
    H-->>O: exit 0 READY (7 BLOCKED) → context close
    alt exit 3 MISSING|MALFORMED (turn budget hit)
        O->>H: close + reopen role-plan, fresh agent, same inputs + CONTINUE: yes (≤ CLAUDE_ISSUE_MAX_CONTINUATIONS)
    end
    O->>U: plan path + summary
    U-->>O: approve
    O->>O: branch issue/n-slug
    O->>O: 3. work-packages.sh route n → FILES vs CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES (5) (exit 2 invalid config → stop)
    Note over O: all predicates, always evaluated, agent-free (plan.md FILES/STEPS + plan/files.md + plan/steps.md):<br/>files ≤ MAX_FILES (5) · components ≤ MAX_COMPONENTS (1) at COMPONENT_DEPTH (2)<br/>no RISK_PATHS match · step groups ≤ MAX_STEP_GROUPS (3) · signal consistent (else UNKNOWN_SIGNAL)
    O->>O: workflow-summary.sh set n route=DECISION routeReasons=CODE,CODE… (from the route JSON)
    alt route single · decision SINGLE_FAST_PATH (every predicate passes)
        O->>O: timing skip packagePlanning · no role-wpp, no packages.ini → single mode (4a), same verification (5)
    else route packages · decision WORK_PACKAGE_PLANNER (reasons = failing codes, e.g. FILES_OVER_LIMIT, MULTI_COMPONENT, RISK_PATH_*, SHARED_CONTRACT_CHANGE, INDEPENDENT_STEPS, UNKNOWN_SIGNAL)
        O->>H: context open n role-wpp → agent start --role work-package-planner → prompt → wait
        H->>WP: ISSUE, ISSUE_JSON, PLAN, HEAD, REPORT (reports/packages.md)
        WP->>WP: work-packages.sh waves (validates packages.ini)
        O->>H: herdr-result.sh role n role-wpp --status-key 'WORK PACKAGES' --accept 'single|k packages in w waves'
        H-->>O: exit 0 + fields (7 BLOCKED, 3 MISSING|MALFORMED) → context close
        O->>O: work-packages.sh waves → JSON (ids, owns, test, waves)
    end
    loop each wave
        O->>O: work-packages.sh create n base-ref ids…
        par batch ≤ CLAUDE_ISSUE_MAX_PARALLEL_IMPLEMENTERS
            O->>H: herdr-context.sh open n wp-id (worktree open)
            O->>H: herdr-agent.sh start n wp-id (claude --agent issue-implementer)
            H->>IMPL: process in the worktree pane
            O->>H: herdr-agent.sh prompt --file herdr/wp-id.prompt.md (MODE, SPEC, WORKTREE, BRANCH, BASE, TEST, REPORT + marker)
            Note over IMPL: commit = self: commits on issue/n-wp-id<br/>commit = orchestrator (prompt COMMIT: orchestrator): leaves owned paths uncommitted + COMMIT_MESSAGE<br/>builds via run-quiet.sh (hook enforced)
            Note over IMPL: record delegate ≠ null (prompt DELEGATE_AGENT/MODE/ARGS): IMPL starts exactly that Claude Code subagent<br/>(background = real background run, then waits); afterwards IMPL itself checks git status/scope,<br/>runs focused tests via run-quiet.sh, writes REPORT + status; missing/failed subagent → BLOCKED
            O->>H: herdr-agent.sh wait (APPROVE: ≤ CLAUDE_ISSUE_HERDR_MAX_WAIT_ROUNDS rounds; AUTO: role-recovery.sh check before each round)
            H-->>O: settled | working | blocked (7) | exited (10)
            Note over O,H: idle + busy pattern → working: idle/done while the last CLAUDE_ISSUE_HERDR_BUSY_LINES pane lines<br/>match the profile's busy ERE is never settled; wait polls every CLAUDE_ISSUE_HERDR_BUSY_POLL_MS within its round<br/>and records .backgroundBusy (at, where, pattern, outputFile), the real status kept<br/>final report status (reportPath + statusKey of the record) → settled even with a busy match;<br/>missing/IN_PROGRESS report without a busy match → grace of CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS, then settled
            Note over O,H: final report > delegate_lost > busy: idle/done + delegate-loss pane text → settled (exit 0), even with a busy match
            O->>H: herdr-result.sh collect --report --base
            H-->>O: READY_FOR_MERGE | READY_FOR_COMMIT | WORKING (8) | MISSING | INCOMPLETE | AMBIGUOUS | BLOCKED (from report + worktree only)
            opt READY_FOR_COMMIT (record commit = orchestrator)
                O->>O: work-packages.sh commit n id --report --trailer (owned paths only; 7 outOfScopePaths → BLOCKED)
                O->>H: herdr-result.sh collect again → READY_FOR_MERGE
            end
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
    opt BROWSER_REQUIRED not no and dev-server url (once per run, before attempt 1)
        O->>H: browser-capability.sh probe-prompt n --url → context open n role-browser-probe → agent start --role acceptance-verifier → prompt → wait
        VER->>VER: BROWSER_PROBE: yes · drives the browser once → browser-probe.md (BROWSER_READY|BLOCKED, BROWSER_CAPABILITY, BROWSER_REASON code only)
        O->>H: herdr-result.sh role n role-browser-probe --accept BROWSER_READY → context close → browser-capability.sh result n (main-probe once on pane discovery/extension failure)
        H-->>O: READY → attempt 1 · UNAVAILABLE → stop VERIFICATION: BLOCKED, BLOCKER: browser automation unavailable · exit 3 → no verdict
    end
    O->>H: 5. context open n role-verify → agent start --role acceptance-verifier → prompt → wait
    H->>VER: REPO, ISSUE, ISSUE_JSON, PLAN, IMPLEMENTATION_REPORT, REPORT verification-1.md, FULL_GATE_MODE ci|local (config.sh full_gate_mode)
    VER->>VER: phase 1: git diff HEAD · acceptance, focused and browser checks to completion
    VER->>VER: phase 1 step 3: selective-tasks.sh build → check → selection.md and selection-check.md; CLAUDE_ISSUE_SELECTIVE_MODE off/shadow/active; in shadow, selective-shadow.sh compare records selection in shadow.md after the full-gate result is known, while the full gate decides; full-gate-policy.sh decide → full-gate.md (HEAD, risk, FULL_GATE_DECISION)
    VER->>VER: phase 2: phase-1 failure → FULL_GATE: SKIPPED; local_required → local gate exactly once; deferred_to_ci → FULL_GATE: CI_PENDING
    Note over VER: In ci mode, a required local gate PASS adds LOCAL_FULL_GATE: PASS but keeps FULL_GATE: CI_PENDING and READY_FOR_CI; the exact-head required PR-CI check remains owed
    Note over VER: verify-tasks.sh runs independent tasks in parallel → aggregate.md → central verdict; browser, full gate and Git state tasks run serially
    VER->>VER: writes verification-1.md with VERIFICATION as its last line
    O->>H: herdr-result.sh role n role-verify --status-key VERIFICATION --accept 'PASS|READY_FOR_CI|FAIL'
    H-->>O: exit 0 PASS|READY_FOR_CI|FAIL (7 BLOCKED → stop; 3 MISSING|MALFORMED or an exited agent → runtime failure, never FAIL) → context close
    loop until PASS or READY_FOR_CI, ≤ CLAUDE_ISSUE_MAX_FIX_ATTEMPTS
        O->>H: 6. context open n role-fix → agent start --role implementation-fixer → prompt → wait
        H->>FIX: REPO, ISSUE, ISSUE_JSON, PLAN, VERIFICATION_REPORT, REPORT fix-k.md
        O->>H: herdr-result.sh role n role-fix --status-key FIX_STATUS --accept READY_FOR_REVERIFICATION
        H-->>O: exit 0 (7 BLOCKED, 3 MISSING|MALFORMED → stop, no continuation) → context close
        O->>H: context open n role-verify again → fresh verifier, verification-(k+1).md
        H->>VER: PREVIOUS_VERIFICATION (previous verifier report), FIX_REPORT (fixer report with fix-k.d/changed-paths.md)
        VER->>VER: evidence-impact.sh resolve on previous evidence.md and snapshot.md plus changed-paths.md → confirm reuse rows against git diff HEAD --stat
        Note over O,VER: Re-run test-integrity and Always: yes rows; final full gate remains mandatory (local or CI_PENDING)
        H-->>O: VERIFICATION: … → context close
    end
    O->>U: WORKFLOW_RESULT: PASS (local) or WORKFLOW_RESULT: READY_FOR_CI (ci) (diff --stat, report paths – nothing pushed or closed)
    Note over O,U: ci only: READY_FOR_CI → PR → atomic-pr.sh wait-ci on the pushed PR head (the required check CLAUDE_ISSUE_CI_CHECK runs the full gate once) → FULL_GATE: PASS → WORKFLOW_RESULT: PASS
    Note over O,U: wait-ci exit 5 ci_unavailable → ci-workflow.sh disable → atomic-pr.sh local-gate on the PR head → atomic-pr.sh gate with fullGateSource=local; any failed fallback step stops with ci_unavailable
    alt wait-ci exit 5 ci_unavailable
        O->>O: ci-workflow.sh disable (CLAUDE_ISSUE_CI_WORKFLOW)
        O->>O: atomic-pr.sh local-gate issue pr commit (evidence for the PR head)
        O->>O: atomic-pr.sh gate (fullGateSource=local)
        Note over O,U: any fallback failure stops before merge or close with ci_unavailable
    end
```

On re-verification after a fix, `develop-issue` passes `PREVIOUS_VERIFICATION` (the previous verifier report) and `FIX_REPORT` (the fixer report) to the fresh `acceptance-verifier`. The fixer's `.d/changed-paths.md` lists one ``- `<path>` `` line per changed repository path. The verifier runs `evidence-impact.sh resolve` and reuses only rows it confirms against its own `git diff HEAD --stat`; the final full gate remains mandatory.

The shared test inventory and `test-inventory.sh` selection CLI are defined in [test-inventory-contract.md](./test-inventory-contract.md); no test runner is added. The first-run selector `scripts/change-impact.sh` reads Git changes. The acceptance-verifier now consumes its selection in phase 1 step 3: `selective-tasks.sh build` writes `tasks.md` and `selection.md`, then `selective-tasks.sh check` writes `selection-check.md`. Other consumers still migrate under #172.

Progressive verification (ISSUE-080): the orchestrator decides once per run with `config.sh` `full_gate_mode` where the full gate runs and passes `FULL_GATE_MODE: ci|local` to every verifier attempt. `local` (`CLAUDE_ISSUE_CI_CHECK` unset, the fail-closed default and today's behaviour) keeps phase 2 inside the verifier: `FULL_GATE: PASS` and `VERIFICATION: PASS`. `ci` (`CLAUDE_ISSUE_CI_CHECK` configured) runs phase 1 only and ends with `FULL_GATE: CI_PENDING` and `VERIFICATION: READY_FOR_CI`, which is no PASS: the run reports `WORKFLOW_RESULT: READY_FOR_CI`, the full gate runs exactly once as the named required PR-CI check, and only `atomic-pr.sh wait-ci` observing that check green on the exact pushed PR head turns it into `FULL_GATE: PASS` and `WORKFLOW_RESULT: PASS`. `atomic-pr.sh verified` accepts `PASS` with `FULL_GATE: PASS`, or `READY_FOR_CI` with `FULL_GATE: CI_PENDING` and a configured check; everything else is exit 7 (`not_verified`, `full_gate_missing`). `workflow-summary.json` records `fullGate` (`CI_PENDING|PASS|FAIL`) and `fullGateHead`; under `READY_FOR_CI`, `complete` refuses unless `fullGate` is `PASS` and `fullGateHead` equals the recorded `commit`.

The `CLAUDE_ISSUE_CI_WORKFLOW` key names the workflow file (for example `ci.yml`). If every failed job in the configured check has a refused-start annotation, `atomic-pr.sh wait-ci` exits 5 with `"result":"ci_unavailable"` and `cause` `billing_refused` or `workflow_disabled`. It parses check-run ids from rollup `detailsUrl` and reads annotations with `gh api repos/<repo>/check-runs/<id>/annotations`; an unparseable id, `StatusContext`, or `gh` error cannot establish refusal. `ci-workflow.sh status|disable|enable` reports or changes the configured workflow state; unset configuration exits 3 without a `gh` call, and a `gh` failure exits 7 without a state change. `atomic-pr.sh local-gate <issue> <pr> <commit>` runs the full verification command locally on the PR head and records evidence. An empty check list passes `atomic-pr.sh gate` only with `disabled_manually` workflow state and passing evidence for that head commit; its output includes `fullGateSource` (`ci` or `local`) and `evidence`.

Single mode (`mode = single` or `CLAUDE_ISSUE_MAX_PARALLEL_IMPLEMENTERS=1`) skips the work-package planner, worktrees and merger: one `issue-implementer` runs on a Herdr workspace of the main working tree (`herdr-context.sh open n single`), works uncommitted there and writes `reports/single.md` with `IMPLEMENTATION_STATUS: READY_FOR_VERIFICATION`, which `herdr-result.sh collect` hands to the verifier. Since ISSUE-019 the verifier and the fixer are Herdr roles too (`role-verify`, `role-fix`), each opened, prompted and closed per attempt, so every re-verification runs in a fresh verifier context. In both modes a settled Herdr agent is never a result: `idle`/`done` and the pane text prove nothing; `settled` means `idle`/`done` while the last `CLAUDE_ISSUE_HERDR_BUSY_LINES` pane lines do not match the profile's `busy` pattern (an agent whose background shell still runs a long test suite stays `working`); the report line and the worktree do, and the verifier/fixer loop stays the only PASS authority.

For `wait` or `observe`, an idle or done agent whose pane bottom matches the script constant ERE `Background agent .*didn.{1,3}t finish before the previous session ended` settles with exit 0 and `{"outcome":"settled","reasonCode":"delegate_lost","reason":"delegate_lost: ..."}`, even if the pane also matches `busy`. A final report takes precedence over `delegate_lost`, which takes precedence over `busy`; `herdr-result.sh` routing is unchanged.

## 3. Git flow of the work packages

<!-- /ask-scope -->

```mermaid
flowchart LR
    H["issue/n-slug @ HEAD"] -- "create n HEAD a b" --> WA["worktree wp-a<br/>branch issue/n-wp-a"]
    H -- "create n HEAD a b" --> WB["worktree wp-b<br/>branch issue/n-wp-b"]
    WA -- "merge n HEAD …" --> INT["worktree integration<br/>branch issue/n-integration"]
    WB -- "merge n HEAD …" --> INT
    INT -- "create n issue/n-integration c" --> WC["worktree wp-c (wave 2)<br/>branch issue/n-wp-c"]
    WC -- "merge n issue/n-integration …" --> INT
    INT -- "finalize n issue/n-slug<br/>(squash, staged, no commit;<br/>removes worktrees + temp branches)" --> ST["issue/n-slug<br/>staged changes"]
    ST -- "APPROVE: user invokes PR skill" --> APR["atomic-commits-and-open-pr"]
    ST -- "AUTO: develop-issue runs atomic-pr.sh prepare<br/>directly (auto-completion.md, no skill)" --> PR
    APR --> PR["commit + push + pull request<br/>head issue/n-slug → default branch"]
    PR -- "APPROVE: manual merge<br/>AUTO: atomic-pr.sh gate → merge" --> DEF["default branch"]
    DEF -- "APPROVE: close-issue, explicit args or context resolution<br/>AUTO: role-close lifecycle only after non-empty mergedAt" --> CL["close-issue.sh: close issue,<br/>delete issue/n-* branches,<br/>fast-forward local default branch"]
```

Exit codes of `work-packages.sh` that the agents react to: 3 invalid manifest, 5 package not ready (dirty worktree, no commits, unresolved merge), 6 merge conflict (resolved by the merger inside the integration worktree), 7 main working tree has staged or overlapping changes.

Who commits on a package branch follows from the implementer's Herdr profile, recorded as `commit` in its context record. `commit = self` (the default): the implementer commits itself (checkpoints plus the final commit). `commit = orchestrator` (a runtime whose sandbox keeps `.git` read-only, e.g. Codex `workspace-write`): the implementer never commits, `herdr-result.sh collect` reports `READY_FOR_COMMIT` for its dirty worktree, and the orchestrator runs `work-packages.sh commit <n> <id> --report <path> --trailer <attribution>` from the main working tree. It stages only the owned paths (`add -A -- <owns>`) and commits with the report's `COMMIT_MESSAGE:` line (fallback `feat(wp-<id>): <goal>`); a changed path outside the owned paths is exit 7 with `outOfScopePaths` and nothing staged — the package is then `BLOCKED`. Exit 5 means the report is not `READY_FOR_MERGE` or `git commit` failed, exit 2 a precondition (worktree, branch, report), exit 3 an unknown package; a second call without changes prints `"committed":false` (idempotent). The merger and `finalize` see the same committed package branch either way.

## 4. `atomic-commits-and-open-pr`, `close-issue` and `github-issue-creator`

<!-- ask-scope: approve-only -->

```mermaid
flowchart TD
    subgraph close["/issue-workflow:close-issue [n] [pr]"]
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
        I3 --> I4["recent issue Metadata schema + max(PREFIX-NNN) over issues + PRs → next ID"]
        I4 --> I5["draft: YAML Metadata + title + sections in backlog language"]
        I5 --> I6{AskUserQuestion:<br/>create as shown?}
        I6 -- adjust --> I5
        I6 -- yes --> I7["re-check ID free → gh issue create --body-file"]
        I7 --> I8["gh issue view → report ID, #number, URL"]
    end
```

### 4a. Branch-aware merge policy (#286)

Opt-in via `CLAUDE_ISSUE_INTEGRATION_BRANCH`; unset = `legacy`, every path above unchanged. `config.sh` `branch_target <base> [<head-ref>]` classifies a PR as `integration` (base = integration branch), `release` (base = `CLAUDE_ISSUE_RELEASE_BRANCH`, head = integration branch) or `wrong_base`; `full-gate-policy.sh target` exposes it (exit 7 for `wrong_base`), `decide --target integration|release` adds `selective_only` / `local_required` / `release_ci_required`.

```text
issue/<n>-* --(verifier: BRANCH_TARGET integration, phase 1 only or one local gate)--> verified
  --> prepare (base develop) --> wait-ci exit 3 not_required --> gate (fullGateSource selective) --> merge into develop
develop --(PR into master; ci.yml + required, ci-required.sh release guard)--> release-gate (exact RELEASE_CI_CHECK on head) --> human merge
```

Issue runs never merge into the release branch (`merge` refuses it, `gate`/`local-gate` say `wrong_base`), and nothing local (`full-gate-*.json`, `local-gate`, `CI_PENDING`) satisfies `release-gate`. Unknown impact, stale or incomplete selection or inventory fall back to one complete local gate. The reused components are unchanged: `deny-full-gate.sh`, `change-impact.sh`, `verify-tasks.sh`.

## 5. Setup flow (once per project)

<!-- /ask-scope -->
<!-- ask-scope: approve-only -->

```mermaid
flowchart LR
    S1["/issue-workflow:setup"] --> S2["stack-proposals.sh detect: Makefile targets, build files,<br/>package.json scripts, CI run: lines"]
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

<!-- /ask-scope -->

### 6a. Portable role contracts (roles/)

| Role | Inputs | Writes | Gates | Status line |
|---|---|---|---|---|
| `issue-selector` | deprecated compatibility contract, not started by `develop-issue` (which runs `select-issue-save.sh` instead): `SELECTOR` (`next` or a positive issue number), `WORKFLOW_DIR`, `REPORT` | `issue-<n>/issue.json` (the command's JSON, unchanged) and `REPORT` (`select/select.md`) | – | `ISSUE_SELECTION:` |
| `issue-planner` | `REPO`, `ISSUE`, `ISSUE_JSON`, `PLAN`, `REPORT` (= `PLAN`), optionally `INVENTORY` (path of the repository inventory of `repo-inventory.sh ensure`) and `CONTINUE: yes` | the index `plan.md` (`PLAN_STATUS:` is its last line) and its reference files `plan/<name>.md` | run-quiet, bounded-inspection, plan-write | `PLAN_STATUS:` |
| `work-package-planner` | `ISSUE`, paths of `plan.md` and `issue.json`, `HEAD`, `REPORT` (`reports/packages.md`) | `packages.ini`, one spec index per package under `packages/` with its detail files `packages/wp-<id>/`, `REPORT` | – | `WORK PACKAGES:` |
| `issue-implementer` | `MODE`, `REPO`, `SPEC` or `plan.md`, `WORKTREE`, `BRANCH`, `BASE`, `TEST`, `REPORT`, optionally `CONTINUE: yes`, `COMMIT: orchestrator` (then no commits, `COMMIT_MESSAGE:` in the report) and `DELEGATE_AGENT`/`DELEGATE_MODE`/`DELEGATE_ARGS` (the editing runs in that subagent, the role keeps scope check, focused tests, report and status; a missing or failed subagent is `BLOCKED`) | owned paths inside the worktree (single mode: the plan's scope in the main working tree), `REPORT` and `<REPORT>.d/`, logs | run-quiet, no-full-gate | `IMPLEMENTATION_STATUS:` |
| `implementation-merger` | `ISSUE`, paths of `issue.json` and `plan.md`, `BASE_REF`, `WAVE`, `PACKAGES`, `REPORTS`, `REPORT`, `FINALIZE` | conflict resolutions and commits inside the integration worktree, `REPORT` and `<REPORT>.d/` | – | `MERGE_STATUS:` |
| `acceptance-verifier` | `REPO`, `ISSUE` and the paths `ISSUE_JSON`, `PLAN`, `IMPLEMENTATION_REPORT`, `REPORT` | `REPORT` and `<REPORT>.d/` only | – | `VERIFICATION:` |
| `implementation-fixer` | `REPO`, `ISSUE` and the paths `ISSUE_JSON`, `PLAN`, `VERIFICATION_REPORT`, `REPORT`, optionally `DELEGATE_AGENT`/`DELEGATE_MODE`/`DELEGATE_ARGS` (as for the implementer) | the source and test files the reported failures require, `REPORT` and `<REPORT>.d/` | no-full-gate | `FIX_STATUS:` |
| `issue-close` | `REPO`, `ISSUE`, optionally `PR`, and the paths `REPORT` and `CLOSE_JSON` | `REPORT` and `CLOSE_JSON` only | – | `ISSUE_CLOSE:` |

`roles/<role>.md` is the portable contract of a workflow role: purpose, inputs, writes, gates and report protocol, in that fixed order, followed by the role's rules. It is what any runtime can deliver – it carries no frontmatter, names no model and no tool set, and says nothing about turn budgets (the orchestrator bounds an agent by wait rounds and continuations instead). The `Gates` column names the mechanical checkers that `bash scripts/roles.sh gates <role>` prints – `run-quiet`, `bounded-inspection`, `plan-write`, `no-full-gate`, or `–` for a role that needs none. `no-full-gate` (`scripts/hooks/deny-full-gate.sh`) blocks the complete verification gate (`CLAUDE_ISSUE_VERIFY_CMD` and `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD`) for `issue-implementer` and `implementation-fixer`, delegates included, which run only their focused tests; `acceptance-verifier` is the only test-running role without the full-gate lock and the only one that runs the complete gate. A checker is an ordinary program with two call modes (hook JSON on stdin, or `--command`/`--path` on the argv), so a host without tool-call hooks can run it before each command itself; a host that can install none of a role's gates must not run that role.

### 6b. Claude Code adapter (agents/)

| Role | Gates | Writes | Status key | Report |
|---|---|---|---|---|
| `issue-selector` | – | `issue-<n>/issue.json` (deprecated, not started by `develop-issue`) | `ISSUE_SELECTION` | `select/select.md` |
| `issue-planner` | run-quiet, bounded-inspection, plan-write | `plan.md`, `plan/<name>.md` | `PLAN_STATUS` | `plan.md` |
| `work-package-planner` | – | `packages.ini`, `packages/wp-<id>.md`, `packages/wp-<id>/` | `WORK PACKAGES` | `reports/packages.md` |
| `issue-implementer` | run-quiet, no-full-gate | worktree commits (`commit = self`) or uncommitted owned paths (`commit = orchestrator`), logs; with a profile `delegate_agent` the edits come from that subagent, status and report from the role | `IMPLEMENTATION_STATUS` | `reports/wp-<id>.md` or `reports/single.md` (+ `.d/`) |
| `implementation-merger` | – | integration commits, staged issue branch | `MERGE_STATUS` | `merge-<wave>.md` (+ `.d/`) |
| `acceptance-verifier` | – | its report only | `VERIFICATION` | `verification-<attempt>.md` (+ `.d/`) |
| `implementation-fixer` | no-full-gate | the source and test files the reported failures require (with a profile `delegate_agent`: edited by that subagent, status and report by the role) | `FIX_STATUS` | `fix-<attempt>.md` (+ `.d/`) |
| `issue-close` | – | `close.json` | `ISSUE_CLOSE` | `close.md` |

The table describes the roles by what they do, not by which runtime they get: a role is its gates, its writes, its status key and its report file. Which provider, model and execution mode it runs on is not in this plugin at all — it is the answer of the role's Herdr profile (section 8).

`agents/<role>.md` is the Claude Code adapter of the contract of section 6a: frontmatter plus a body that is byte-identical to `roles/<role>.md`, generated by `bash scripts/roles.sh sync` and proven by `bash scripts/roles.sh check-sync` (exit 1, listing every role whose adapter body drifted from its contract). The adapter frontmatter carries only what makes a role runnable in that one runtime — `tools`, `disallowedTools`, `permissionMode: default` and the `PreToolUse` registrations of the role's gates. It names no model: since ISSUE-020 no file of this plugin does.

Role ID = agent name: every row of this table has exactly one stable, provider-neutral role id, and it is the name in the first column. The canonical list lives in `scripts/roles.sh` (`roles.sh list`, `roles.sh check <role>`, `roles.sh contract <role>`, `roles.sh gates <role>`), not in `agents/`, which is the Claude Code adapter of those roles. A role says which work is done; the execution context (`<issue>/<ctx>`), the Herdr agent name (`iw<issue>-<ctx>`) and the agent kind (resolved by the role's Herdr profile) are separate fields, and `herdr-agent.sh start` takes the role as a required `--role <role>` and records it as `role`. The plugin maps no role to a provider, a model or an execution mode — that resolution is Herdr's. On agent kind `claude` every role has the same start path, built by the single function `claude_adapter_argv` of `scripts/herdr-agent.sh`, which loads the role's adapter and with it the gates of section 6a; for `acceptance-verifier` alone it adds an allowlist of `Bash(<CLAUDE_ISSUE_VERIFY_CMD>)` and the prefixes of `CLAUDE_ISSUE_VERIFIER_BASH_ALLOW` and, unless `browser-capability.sh classification <issue>` says `no`, `--chrome` and the claude-in-chrome tools; before verifier attempt 1 the same role runs once as the browser probe `role-browser-probe` (`BROWSER_PROBE: yes`, report `browser-probe.md`), and `browser-capability.sh result` decides from that report whether attempt 1 starts or the run stops with `BLOCKER: browser automation unavailable` and a `BROWSER_REASON` code ([browser-runtime.md](./browser-runtime.md)); and the orchestrator runs the dev server around each attempt (`scripts/dev-server.sh`, passed as `APP_URL`) — only when the planner's line `BROWSER_REQUIRED: yes | no` in `plan.md` says `yes` or is missing or malformed (the conservative start path); for `no`, `dev-server.sh start` exits 4 with `{"state":"not_required","classification":"no"}`, the attempt gets no `APP_URL` and the idempotent `stop` still runs, and a verifier that finds a criterion needing a rendered UI anyway reports `BLOCKER: planner classified BROWSER_REQUIRED: no but criterion <id> needs a rendered UI` (taking precedence over `no dev server for browser verification`) — so UI criteria are verified in a real browser without a permission dialog in the pane. On any other kind the gates of a role are confirmed by one thing only: the `gates = hooks` assertion of its profile, with which the machine owner states that the runtime's own hook adapter (shipped by the Herdr profile plugin under `adapters/<kind>/`) is installed and trusted there. Without it a role that declares gates is refused with exit 64 `gates_unenforceable` before any Herdr call and before any record write – unconfirmed gates never run unguarded; a gate-free role passes through unchanged. The context record therefore carries `adapter` (`claude-agent` or `none`), `gatesEnforcedBy` (`claude-agent`, `profile:hooks` or `null`), `gates` (the declared gate ids) and `commit` (`self` or `orchestrator`, from the profile that actually started, fallback included; default `self` — who commits the package, section 3) next to `role`, `agentName`, `agentPaneId` and `agentKind`. The plugin passes no permission bypass and no hook-trust bypass to any runtime; the verifier's allowlist names the claude-in-chrome server and the configured verification commands and nothing else.

Every role starts only through its Herdr profile. Claude Code subagents: none. (A delegated subagent of section 6b is not a role; it runs inside one.) A role is a separate agent process that `scripts/herdr-agent.sh start` asks Herdr to run on the kind the role's profile resolves; on kind `claude` that process loads the same role contract through the adapter, which is why `agents/` still exists. One workflow may mix kinds freely — the selection and planning roles on one, the implementer and the fixer on another, the verifier on a third — and every safeguard holds unchanged across that mix: reports and worktree evidence decide, a blocked agent is never auto-answered, continuations and fix attempts stay bounded, and the verifier stays the only PASS authority. `tests/test-herdr-workflow.sh` runs exactly such a mixed-kind workflow end to end.

Every role has `permissionMode: default`. `work-package-planner`, `issue-implementer`, `implementation-merger`, `acceptance-verifier` and `implementation-fixer` list `Agent` in `tools` to load plan reference files and spec or report detail files in read-only subagents (sections 6c and 6d), and `issue-implementer` and `implementation-fixer` additionally to start the delegated subagent a `kind = claude` profile names (`delegate_agent`; layering Herdr runtime → outer Claude workflow role → optional delegated Claude-Code subagent). That subagent is not a Herdr agent and not a workflow role: it has no authority over the status, a verifier PASS, the `work-packages.sh` lifecycle or any git worktree, branch, push, PR or issue action, and a missing or failed one is `BLOCKED` (safeguard S30). For a `codex:` delegate (the rescue bridge of section 8, safeguard S32) the outer role also checks `codex-auth.sh status` read-only before the start and never logs in, requires `--fresh` in `DELEGATE_ARGS` and refuses `--resume`, `--resume-last`, `--background` and `--wait`, and launches a new delegate task on every start, `CONTINUE: yes` included, whose state comes only from the spec, `## Progress`, the worktree, `git status` and a path-limited diff; every other role has `disallowedTools: Agent`, and no role orchestrates another. The values mirror the adapter frontmatter under `agents/`; `tests/test-issue-workflow.sh` pins the tool sets and hook registrations and proves that no agent file names a model, and no turn budget is pinned anywhere any more: on Herdr a role is bounded by wait rounds and continuations, not by a turn counter. The Claude adapter's process is started with `--permission-mode acceptEdits` (`CLAUDE_ISSUE_HERDR_PERMISSION_MODE`), never with a permission bypass; a dialog an agent shows is answered only through `herdr-agent.sh answer` after the user decided (safeguards S18 and S24), whose keys are not the plugin's but come from the Herdr profile of the agent kind (`herdr.sh profile respond <kind> <decision>`).

### 6c. Plan format: index plus reference files

`plan.md` is a small index of at most 8192 bytes: the header, a table `| Section | File | Bytes | Summary |`, the acceptance criteria as a short list and the planner's summary lines, with `PLAN_STATUS:` as its last line. Every plan section lives in exactly one reference file next to it: `plan/issue.md`, `plan/current-state.md`, `plan/steps.md`, `plan/acceptance-matrix.md`, `plan/test-strategy.md`, `plan/risks.md` and `plan/files.md` — seven reference files. `plan/files.md` (section `CHANGED FILES`) is the machine-readable route signal: exactly one table `| Path | Steps |` with one row per distinct changed repository-relative path and the plan steps that touch it; the index's `FILES:` equals its row count, and `work-packages.sh route` reads it together with `plan/steps.md` to decide `SINGLE_FAST_PATH` or `WORK_PACKAGE_PLANNER` (README, `CLAUDE_ISSUE_SINGLE_MODE_*`). The orchestrator's checks (`grep -c '^## Progress'`, `grep -q '^PLAN_STATUS: READY$'`) and `herdr-result.sh role` read only the index; its table rows start with `|`, so they never become result fields.

Loading rule: `work-package-planner`, `acceptance-verifier` and `implementation-fixer` read only the index first and load a reference file only when their task needs it, one read-only subagent per reference file, which returns only the requested excerpt (verbatim for step and matrix copies, otherwise a bounded summary). The planner on `CONTINUE: yes` reads only the index. Since ISSUE-022 the implementer follows the same rule (section 6d): in single mode it reads the index `plan.md` and loads `plan/steps.md`, `plan/acceptance-matrix.md` and `plan/test-strategy.md` by subagent, never directly; a package-mode implementer reads `plan.md` only when its spec points to it, and a reference file under `plan/` only by subagent.

Repository inventory (issue #121): before the planner starts, the orchestrator runs `scripts/repo-inventory.sh ensure` and passes the resulting path as the optional planner input `INVENTORY`, so the planner does not repeat the same mechanical repository survey (verification commands, source and test roots, instruction, build and plugin files, path index) on every run. The inventory `.claude/worktrees/workflow/inventory/inventory.md` is shared by all issues of the repository and bound to two header lines: `HEAD:` (the commit it was built from) and `FINGERPRINT:` (`git hash-object` of the schema, `HEAD`, every `CLAUDE_ISSUE_*` value it uses, `CLAUDE_ISSUE_INVENTORY_MAX_PATHS` and `git status --porcelain --untracked-files=no`). `ensure` reuses it unchanged only while both still match and the file is well-formed (schema line, `INVENTORY_STATUS: COMPLETE` as the last line); a new commit (`stale_head`), a changed setting or a modified tracked file (`stale_fingerprint`), a missing file, another schema or a malformed file makes it rebuild the whole inventory into a temporary file next to the target and move it in place, so a reader never sees a half-written inventory. It reads only `git ls-tree` metadata, never a blob, an issue or a plan, and lists no untracked, ignored or secret-like path. The outcome is the enum `inventory` (`reused|built|unavailable`) of `workflow-summary.json`; a reused inventory shows up there as `inventory: reused`. The effect on planner wall-clock is measured with `tests/timing/planner-timing.sh` per [`timing/planner.md`](timing/planner.md).

### 6d. Spec and report format: index plus detail files

Work-package specs and role reports follow the plan's shape (section 6c): a small index the orchestrator, the parser and the next role read, and detail files that only a subagent loads.

- Spec index `packages/wp-<id>.md`, at most 6144 bytes: the header, `## Goal`, `## Owned paths (exclusive)`, `## Focused test command`, `## Constraints` and `## Details` with a table `| Section | File | Bytes | Summary |`. Every detail lives in exactly one file under `packages/wp-<id>/`: `steps.md` and `acceptance-rows.md` (verbatim copies of the plan excerpts), `current-state.md`, `interfaces.md`.
- Report index, at most 4096 bytes: a short summary, a table `| Section | File | Bytes | Summary |` pointing into `<report>.d/<section>.md`, every `KEY: value` field the orchestrator or the merger reads, and the status line as its last line.

| Report index | Fields | Status line | Detail files |
|---|---|---|---|
| `verification-<n>.md` | `CRITERIA`, `FULL_GATE` (`SKIPPED` on phase-1 fail-fast; `CI_PENDING` on ci-mode success until the required PR-CI check), `FULL_GATE_DECISION` (decision, risk, reason), `LOCAL_FULL_GATE: PASS` (ci mode after a required local gate passes), `BLOCKER`, `REUSED`, `REVERIFIED` | `VERIFICATION:` | `verification-<n>.d/criteria.md` (evidence per criterion), `snapshot.md`, `evidence.md`, `impact.md`, `full-gate.md` (HEAD-bound decision), `failures.md`, `commands.md`, `risks.md` |
| `full-gate-<commit>.json` | `issue`, `pr`, `commit`, `command`, `exitCode`, `result` (`PASS` or `FAIL`), `startedAt`, `finishedAt`, `log` | local full-gate evidence for the exact PR head | `logs/local-gate-<commit>.log` |
| `fix-<n>.md` | `CHANGED_PATHS`, `ROOT_CAUSE`, `BLOCKER` | `FIX_STATUS:` | `fix-<n>.d/root-causes.md`, `changed-paths.md`, `commands.md` |
| `merge-<k>.md` | `MERGED`, `CONFLICTS`, `INTEGRATION_FIXES`, `BLOCKER` | `MERGE_STATUS:` | `merge-<k>.d/conflicts.md`, `commands.md`, `integration-fixes.md`, `leftovers.md` |
| `reports/wp-<id>.md`, `reports/single.md` | `CHANGED_PATHS`, `COMMITS`, `CROSS_PACKAGE_NEEDS: yes\|no`, `UNOWNED_PATHS: yes\|no`, `BLOCKER`; plus `## Progress` (the `CONTINUE: yes` checkpoint) and the `Focused test command` line the merger needs | `IMPLEMENTATION_STATUS:` | `reports/wp-<id>.d/` (or `reports/single.d/`) `changed-paths.md`, `commands.md`, `cross-package-needs.md`, `unowned-paths.md`, `residual-risks.md` |

`verification-<n>.d/snapshot.md` records the current HEAD and changed-path blob snapshot; `evidence.md` lists each criterion and verification item with its paths, evidence, head, result, reuse eligibility, always flag and source; `impact.md` records resolver decisions or why reuse was unavailable. The fixer writes exactly one ``- `<repository-relative path>` `` line per changed path in `fix-<n>.d/changed-paths.md`, and nothing else.

`herdr-result.sh role` and `collect` read the status line and the fields only from the index. A detail file may contain lines that look like `KEY: value` (a quoted `VERIFICATION: FAIL`, a copied `CRITERIA:` line); they are never read as fields, because the parser never opens `<report>.d/`, and the index table rows start with `|`.

Loading rule: `issue-implementer`, `implementation-merger`, `acceptance-verifier` and `implementation-fixer` read the index first and load a detail file only when their task needs it, one read-only subagent per detail file, which returns only the requested excerpt — the implementer only the current step verbatim, the fixer only the evidence of the failed criteria, the merger only the path lists of `unowned-paths.md` or the entries of `cross-package-needs.md`. None of them reads a detail file in its own context. This is why these four roles and `work-package-planner` list `Agent` in `tools` (section 6b).

Run state: `.claude/worktrees/workflow/issue-<n>/workflow-summary.json` is the index of one run's state (safeguard S34). Only the orchestrator writes it, through `scripts/workflow-summary.sh`: `develop-issue` runs `start` with the mode and records plan approval, verification and every stop reason, `auto-completion.md`, `atomic-commits-and-open-pr` (`ensure`, `awaiting_manual_merge`) and `close-issue` add commit, PR, gate, merge and `closeResult`, and `complete` ends a closed run. The same call sites record phase timings with `timing <issue> <start|finish|skip> <phase>` into the optional `timings` block: `develop-issue` times `preflight`, `selection`, `planning`, `packagePlanning`, `implementation`, `integration`, `acceptanceVerification` and `fix` (the last two per attempt), the completion path `ciWait`, `merge` and `close`, and the script manages `total`; `stop` aborts the running phase (`abortedPhase`), `skipped` and `not_run` keep a null duration unlike a 0 ms run, and timestamps exist only inside `timings`. The optional `metrics` key follows `timings` in the summary JSON and records wait rounds, dev server starts, full gate runs and failures, role full gate runs, focused test runs, and criteria passed and total. It has schema 1 and is written through `workflow-summary.sh metric`. Every value is an enum, a pattern, an int or a bool, never free text; a write is atomic and idempotent, the file stays on a stop, and it only points to the run's artifacts, never replacing the plan, the reports or the logs. No role writes it, so no role contract changes.

## 7. Herdr script chain and failure domains

<!-- ask-scope: approve-only -->

Every role (`role-plan`, `role-wpp`, `role-merge`, `role-verify`, `role-fix`, `role-close` and the implementer contexts) runs outside the Claude Code session, on whichever kind its profile resolves. The issue selection is no role run: `develop-issue` calls `scripts/select-issue-save.sh` directly (deterministic, no Herdr agent, no context). Everything the orchestrator does with them goes through one fixed chain of plugin scripts; the skill never calls the `herdr` binary, never sends keys or text to a pane and never answers a dialog without the user. Each script prints one JSON line and a fixed exit code, and every script reaches Herdr only through `herdr.sh`, so binary resolution (`CLAUDE_ISSUE_HERDR_BIN`, then `herdr` on the PATH), session scoping (`CLAUDE_ISSUE_HERDR_SESSION`) and reply validation exist exactly once.

```mermaid
flowchart LR
    P["herdr.sh probe<br/>(step 0: bin, version, jq, server, profiles)"] --> RP["roles.sh profiles<br/>(step 0: herdr.sh profile resolve for every role)"]
    RP --> WPC["work-packages.sh create<br/>(worktree + branch per package)"]
    WPC --> O["herdr-context.sh open<br/>(workspace on the worktree, record herdr/ctx.json)"]
    O --> ST["herdr-agent.sh start --role<br/>(kind · model · mode · args from herdr.sh profile resolve)"]
    ST --> PR["herdr-agent.sh prompt --file<br/>(once per attempt, delivery marker)"]
    PR --> W["herdr-agent.sh wait<br/>(bounded rounds;<br/>idle + busy pattern → working)"]
    W -- "blocked / unresolved / ambiguous" --> OB["herdr-agent.sh observe<br/>(pane → ctx.output.txt)"]
    OB -- "user decided" --> AN["herdr-agent.sh answer<br/>(one call, the profile's keys, --expect)"]
    AN --> W
    OB -- "delivered" --> W
    W -- "settled / exited" --> CO["herdr-result.sh collect<br/>(report line + worktree evidence)"]
    CO --> CL["herdr-context.sh close<br/>(before any git worktree removal)"]
    CL --> M["work-packages.sh merge · finalize · cleanup<br/>(implementation-merger)"]
    M --> V["acceptance-verifier ⇄ implementation-fixer<br/>(role-verify / role-fix on Herdr,<br/>unchanged PASS authority)"]
```

The `delegate_lost` settle in `wait` or `observe` follows the same path to `herdr-result.sh`; its ERE is a script constant, not a profile key, and `.{1,3}` accepts straight `'` and typographic `’` apostrophes in C and UTF-8 locales.

The chain is `herdr.sh probe → roles.sh profiles → work-packages.sh create → herdr-context.sh open → herdr-agent.sh start → prompt → wait (→ observe → answer) → herdr-result.sh collect → herdr-context.sh close → work-packages.sh merge/finalize/cleanup`; the selection and planning roles run the same chain without `work-packages.sh` and with `herdr-result.sh role` in place of `collect` (`herdr-context.sh open <n|select> role-<short> → herdr-agent.sh start --role <role> → prompt → wait → herdr-result.sh role … --status-key <KEY> --accept <ERE> → herdr-context.sh close`, the close also on every failure path); single mode opens the workspace on the main working tree and skips `create`, `merge` and `finalize`. `tests/test-herdr-workflow.sh` runs exactly this chain against a disposable repository and the fake Herdr and pins the argv sequence per context; `tests/test-herdr-smoke.sh` runs the same chain against a real Herdr on explicit opt-in. `herdr.sh probe` and `roles.sh profiles` are both step 0: the first says whether Herdr and the role-runtime resolver exist, the second resolves every role through `herdr.sh profile resolve <role>` so that a missing capability (64), an unknown profile (3) or an invalid configuration (4) is seen before the first agent instead of in the middle of a wave. `herdr-agent.sh start --role` therefore no longer knows an agent kind at all: it asks `herdr.sh profile resolve <role>` before the first Herdr call and takes kind, model, execution mode and the native start arguments from that answer, so no mapping from a role to a provider, a model or a mode exists anywhere in the plugin. It is given the logical role (`--role <role>`) and resolves its adapter from the resolved kind: on agent kind `claude` the single function `claude_adapter_argv` builds the adapter's arguments for every role, so the role's contract and its gates come from `agents/<role>.md`; on any other kind it refuses a role that declares gates with exit 64 `gates_unenforceable` before the first Herdr call and passes a gate-free role through unchanged. Because the resolution is per role, the roles of one workflow may run on different kinds at the same time, and `tests/test-herdr-workflow.sh` runs exactly such a mixed-kind workflow end to end.

Every failure has one domain, so that a Herdr outage, a dialog, an undelivered prompt and a failed verification are never confused with one another. The exit codes are fixed by the scripts (`tests/test-herdr*.sh` pin them):

| Domain | Where | Exit codes | Orchestrator reaction |
|---|---|---|---|
| workflow / configuration / policy rejection | `config.sh`, `work-packages.sh`, usage and preconditions of every `herdr-*.sh` | 64 (unconfigured project, usage, invalid value), 2 (precondition: not the main working tree, missing record or worktree), 3 (invalid manifest), 7 (`waves`: dirty owned paths) | stop; point at `/issue-workflow:setup` or show the script's message |
| Herdr unavailable / runtime failure | `herdr.sh` (passed through by every `herdr-*.sh`) | 64 (binary or `jq` missing), 1 (Herdr reported an error), 65 (malformed reply), 70 (unexpected exit, not a Herdr binary), 2 (CLI syntax) | stop before the first agent (`probe`), otherwise report next to the collected status — never as a configuration error, never as a verifier verdict |
| role runtime resolution | `herdr.sh profile`, `roles.sh profiles`, `herdr-agent.sh start` | 64 (`profile_capability_missing`: the Herdr plugin `issue-workflow.profiles` is not linked or disabled; also the refusal of the removed kind override), 3 (`unknown_profile`, `no_fallback`), 4 (`invalid_profile`, `env_unsupported`, `config_missing`) | stop before the first agent, name the role and the resolver's code, print the `herdr plugin link` hint; never guess a runtime and never start on a default kind or model |
| provider exhausted | `herdr-agent.sh start`, `prompt`, `wait`, `observe` (`herdr-result.sh collect` records `evidence.exhausted`) | 11 (`exhausted`: pane matched the active profile; nothing sent) | pause the context with `usage-pause.sh`; await a one-shot wake, recheck capacity, then resume the same role and profile |
| agent startup failure | `herdr-agent.sh start` | 4 (`agent_name_taken`), 5 (`startup_blocked`, `no_pane`, `stale_context`), 6 (`startup_timeout`, `shell_not_ready`) | `startup_blocked` is a dialog (user decides); the others stop with the message |
| agent blocked / interactive | `herdr-agent.sh prompt`, `wait`, `observe`, `answer` | 7 (`blocked`, or a visible dialog: `unresolved`), 0 (`answer`: `answered_in_pane` — the dialog is gone and the agent works again, nothing sent), 5 (`answer`: `expectation_mismatch`, `not_interactive`; `observe`: unknown status), 64 (`answer`: `no_dialog_profile`, the agent kind has no dialog profile — nothing read, nothing sent) | show the pane text path, ask the user (approve, reject, cancel, inspect, done in pane), carry the user's decision through `answer` only (its keys come from the Herdr profile); on `no_dialog_profile` the dialog stays unresolved and the user answers it by hand in the pane |
| prompt delivery ambiguity | `herdr-agent.sh prompt` | 8 (`ambiguous`: stall or timeout, never proof of non-delivery), 9 (`duplicate_prompt`: refused until `observe` decided) | `observe` first; one more `prompt` only after `not_delivered`; a second ambiguous delivery stops |
| agent execution failure / exited | `herdr-agent.sh` (`agent_gone`, `exited`); `herdr-result.sh` records it as evidence | 10 | collect what is left; `MISSING`/`INCOMPLETE` consume one continuation |
| implementation not ready | `herdr-result.sh collect` | 3 (`MISSING`, `INCOMPLETE`, `AMBIGUOUS`), 7 (`BLOCKED`) | continuation within `CLAUDE_ISSUE_MAX_CONTINUATIONS`, `observe` for `AMBIGUOUS`, stop on `BLOCKED` |
| role result not ready | `herdr-result.sh role` (selector, planner, work-package planner) | 3 (`MISSING`: no report file, `MALFORMED`: no `<KEY>:` line or an unexpected value), 7 (the blocked value of the role's status key) | the planner is continued with a fresh agent within `CLAUDE_ISSUE_MAX_CONTINUATIONS`; the selector and the work-package planner stop with the report path; `BLOCKED` always stops |
| package / merge / finalize safety | `work-packages.sh create`, `merge`, `finalize` | 4 (branch or path exists), 5 (not ready: dirty worktree, no commits, unresolved integration), 6 (merge conflict, left inside the integration worktree), 7 (main working tree has staged or overlapping changes) | the merger resolves conflicts in the integration worktree; everything else stops with the message |
| verifier failure | `acceptance-verifier` (role context `role-verify`) | none — `VERIFICATION: PASS`, `READY_FOR_CI` (ci mode only), `FAIL` or `BLOCKED` as the last line of `verification-<attempt>.md`, read by `herdr-result.sh role` (0 / 0 / 0 / 7) | `READY_FOR_CI` ends the loop with `WORKFLOW_RESULT: READY_FOR_CI` (the full gate is still owed by the required PR-CI check; a red check is `FULL_GATE: FAIL` and `ci_wait_failed`, never PASS); `FAIL` enters the fix loop (≤ `CLAUDE_ISSUE_MAX_FIX_ATTEMPTS`), `BLOCKED` stops; a missing or malformed report and an exited agent are exit 3 and belong to the Herdr/runtime domain above ("verifier produced no verdict — Herdr/provider failure, not FAIL"), never to this one |

What Herdr owns after the migration: terminal, pane and agent lifecycle (workspace on a worktree, process start and readiness detection, prompt submission, lifecycle wait, blocked detection, screen reads). What stays in the plugin: eligibility and configuration gates, package ownership, dependency and dirty-tree checks, merge/finalize safety, non-destructive cleanup, bounded continuations and fix attempts, the refusal to auto-answer dialogs or to resend an ambiguous prompt, result collection from evidence, and the verifier as the only PASS authority. Nothing of the former subagent-implementer orchestration remains as a fallback: without Herdr, `develop-issue` stops at step 0 with the probe's diagnostic.

### AUTO script chain

<!-- /ask-scope -->

<!-- ask-scope: acceptance-unfulfillable -->
The [AUTO contract](auto-contract.md) permits a user question only for `ACCEPTANCE_UNFULFILLABLE`; every other domain ends in success, a `STALLED` restart, or `AUTO_TECHNICAL_FAILED`. The attempt fencing, Execution Ledger and [usage-limit pause](usage-pause-contract.md) preserve recovery state per context; the named E2E matrix tests are `test-auto-e2e-roles.sh`, `test-auto-e2e-pipeline.sh`, `test-auto-e2e-completion.sh`, `test-auto-e2e-matrix.sh` and `test-auto-e2e-smoke.sh`. `scripts/attempt-fence.sh` mints a generation per context, stages each attempt's writes under `attempts/<ctx>/g<generation>/` and lets only the current generation `publish` them; an older one is refused as `STALE_ATTEMPT` (signal `stale_attempt`) and audited in `recovery/fence-rejects.jsonl`. Two limits remain: live worktree edits by a zombie are not fenced, and a stale merger or close role that drops the token passes the guard. `scripts/execution-ledger.sh` is the only writer of `recovery/ledger.jsonl`, the hash-chained resume authority of an AUTO run: `execution-ledger.sh resume` reconciles it with GitHub, which wins for external state, and derives the next action. Recovery is fail-closed: on a corrupt or inconsistent ledger `resume` exits 7 with `action:"technical_recovery"` and `stopReason:"ledger_corrupt"` (`AUTO_TECHNICAL_FAILED`), `execution-ledger.sh guard` refuses prepare, merge and close the same way, and `execution-ledger.sh quarantine` is the explicit technical recovery of the following rerun, never automatic.
<!-- /ask-scope -->

The issue queue (`scripts/issue-queue.sh`, interface in the [issue queue contract](issue-queue-contract.md), `contractVersion: 1`) is a separate module with its own boundary: the queue owns order and admission (which issue runs next, in which mode, after which dependencies, and the claim lease of a job), the Execution Ledger owns the run state of one claimed issue, and `develop-issue` owns the orchestration of that run. The queue writes only its hash-chained `events.jsonl`, `events-head.json` and `state.json` under `.claude/worktrees/workflow/queue/`, only reads GitHub, and never writes `recovery/ledger.jsonl`. No existing AUTO/APPROVE, security, CI, branch or verification gate changes.

The remote queue (`scripts/remote-queue.sh`, interface in [remote queue](remote-queue.md)) belongs to the queue domain as a stateless host adapter, not a second queue or scheduler: `herdr-host.sh` dispatches the gateway v2 `queue.list`, `queue.events`, `queue.enqueue`, `queue.prioritize`, `queue.pause`, `queue.resume` and `queue.cancel` operations to it after the identity, role, grant and replay checks, and it maps each one onto exactly one `issue-queue.sh` command (`list`, `events`, `enqueue`, `prioritize`, `hold`, `unhold`, `cancel`) with an event ID bound to the SSH identity and the action ID. It owns no state, changes only `queued` jobs (compare-and-swap on the job revision; a claimed job fails with `job_started`, exit 32), filters by a fail-closed repository allowlist (`repo_not_allowed`, exit 30), and never authorizes, claims, releases, ticks the scheduler, types into a pane or starts a run; running runs stay controllable only through `workflow.*`, and the factory scheduler stays the only dispatch authority. No AUTO/APPROVE, security, CI, branch or verification gate changes.

The factory scheduler (`scripts/factory-scheduler.sh`, interface in the [factory scheduler contract](factory-scheduler-contract.md) and [its JSON form](factory-scheduler-contract.json), version 3) is the Scheduling module between the queue and the execution of a run, with its own boundary and authorities: the queue owns job order, admission, claims and the queue audit; the scheduler owns only scheduling — the ready set read from `issue-queue.sh ready`, global (`CLAUDE_ISSUE_SCHEDULER_MAX_ACTIVE`) and per-repository capacity, fairness, dispatch fencing tokens, ACKs and its own hash-chained audit (`events.jsonl`, `events-head.json`, `state.json` under `.claude/worktrees/workflow/scheduler/`); its dispatch lease is the queue claim, never a second lease. Herdr and `/issue-workflow:develop-issue` own the execution of a run and are reached only through the executor port (`remote-workflow.sh start`); the Execution Ledger owns the run state and resume of a claimed issue and is read only through the probe port; the Capacity module owns resource budgets and leases and is consulted only through the optional capacity port (`CLAUDE_ISSUE_SCHEDULER_CAPACITY`, version 3: `factory-capacity.sh admit`, a refused candidate is skipped as `capacity_backpressure` or, fail closed, `capacity_unavailable`). The scheduler never calls `herdr` directly, never runs a mutating `gh` command, never writes `recovery/ledger.jsonl`, starts nothing in its default `observe` mode, and has no polling loop (each pass is one `on-event` or `tick` call). No existing AUTO/APPROVE, security, CI, branch or verification gate changes; an `AUTO` job is dispatched only when the queue authorization is `AUTO`.

The factory continuation (`scripts/factory-continuation.sh`, interface in the `## Continuation` section of the [factory scheduler contract](factory-scheduler-contract.md), version 2) is part of the Scheduling module, not a second scheduler: it is the completion-event consumer that sources `factory-scheduler.sh` as a library and reuses its lock, `events.jsonl`, fencing, idempotency and `sched_pass` as the only dispatch logic, with no loop, no claim and no dispatch logic of its own. It reads completion evidence only through ports — the probe port (`remote-workflow.sh status`), the summary port (`workflow-summary.sh show`) and the queue port (`issue-queue.sh observe`, the only GitHub read) — and records exactly one decision per dispatch: `completed` (merged, closed, full gate `PASS` on a recorded head or `NOT_REQUIRED`) finishes the dispatch with outcome `done`, `isolate` (failed or cancelled run, failed gate, GitHub contradicting the summary) holds and requeues the job and moves the dispatch to the version-2 terminal state `isolated`, and `pending` makes no transition; `reconcile` replays this for every open dispatch after a restart or a lost event. The queue keeps order, admission and claims, the Execution Ledger and the run summary keep the run state; the continuation never authorizes, unholds or refreshes a job, never sets `mode dispatch` (the `halt` policy of `CLAUDE_ISSUE_CONTINUATION_ON_FAILURE` only switches back to `observe`) and never writes the summary or the ledger. No AUTO/APPROVE, security, CI, branch or verification gate changes.

The factory capacity (`scripts/factory-capacity.sh`, interface in the [capacity contract](capacity-contract.md) and [its JSON form](capacity-contract.json), contract `issue-workflow-capacity` version 1) is the Capacity module next to the Scheduling module, with its own boundary: it decides only whether resources are free and never dispatches, claims or runs anything. It owns the resource budget (CPU, RAM, I/O, provider slots, local test workers; `CLAUDE_ISSUE_CAPACITY_BUDGET`), the separate `build`, `test` and `llm` slot pools, capacity leases with TTL and fence, pressure with high/low-watermark hysteresis, FIFO and per-repository fairness tickets, the per-provider pause state and its own hash-chained audit (`events.jsonl`, `events-head.json`, `state.json` under `.claude/worktrees/workflow/capacity/`, `CLAUDE_ISSUE_CAPACITY_DIR`). The scheduler keeps the ready set, dispatch, fencing and ACKs and reaches the module only through its optional capacity port (`CLAUDE_ISSUE_SCHEDULER_CAPACITY`, the read-only `admit` command); with the port unset nothing calls the module and the scheduler behaves as in version 2. The queue keeps order, admission and claims, `usage-pause.sh` keeps the per-issue usage-limit recovery (a `provider pause` only blocks new `llm` leases of that provider), Herdr and `develop-issue` keep the execution and the Execution Ledger the run state. Its other ports are the metrics source (`/proc` or `CLAUDE_ISSUE_CAPACITY_METRICS_FILE`; an unmeasurable metric counts as at the high watermark) and the optional test-hardware adapter (`CLAUDE_ISSUE_CAPACITY_TEST_HARDWARE`, fail closed to 0 workers). Grants are decided under the fence lock, so `verify` proves no overbooking; `recover` expires leases past their TTL and reclaims leases of dead processes. The module never calls `herdr`, never runs a mutating `gh` command, never writes `recovery/ledger.jsonl`, starts no background process and has no polling loop. `tests/timing/capacity-pilot.sh` exercises it with real concurrent builds (overload, crash, usage limit); its output is never gate evidence. No AUTO/APPROVE, security, CI, branch or verification gate changes.

The notifications (`scripts/notification-service.sh`, interface in the [notification contract](notification-contract.md) and [its JSON form](notification-contract.json), version 1) are a separate module behind the sources, with their own boundary: the queue owns order, admission and authorization, the Execution Ledger owns the run state, `workflow-summary.sh` owns the run summary, and the notifications own only the translation of their facts, the outbox, delivery and dead letters. A source script stores its own fact first and then calls `notify_hook` (`scripts/notification-hook.sh`), which always returns 0, so a notification failure never changes a source result. `notification-sources.sh` reads the facts only through read-only ports (`issue-queue.sh events`, `execution-ledger.sh events`, `workflow-summary.sh show`); decision events arrive through `publish`. New notifications and the source cursor are committed in one hash-chained outbox event, so a restart neither loses nor repeats a fact; `notification-delivery.sh` then delivers at least once, and consumers deduplicate by `id`. The outbox is a projection: the module never writes the queue, the ledger or the summary and never decides a run or a gate, and no module may treat a notification, an `ack` or an adapter exit 0 as an approval, an authorization or an instruction. It is off until `notification-service.sh init` and has no loop or background process. No AUTO/APPROVE, security, CI, branch or verification gate changes.

Mobile push (`scripts/push-service.sh`, interface in the [push contract](push-contract.md) and [its JSON form](push-contract.json), version 1) is a separate module behind the notification outbox, attached as one `command` adapter. The notifications keep the outbox facts, retry and dead letters; push owns only the device bindings, consent, the mapping to a fixed redacted message, the receipts per device, its own hash-chained audit and the provider calls. `push-devices.sh` holds the store and the audit, `push-ntfy.sh` is the provider port; its traffic is outbound HTTPS only and nothing listens. Push never writes the queue, the ledger, the summary or the outbox, and never reads a provider answer as an instruction. A push, its link or the pairing number is never an approval or an authorization. No remote client is shipped; the link opens a client that the user chose and that authenticates by itself. No AUTO/APPROVE, security, CI, branch or verification gate changes.

Before issue selection, AUTO runs the read-only, non-interactive, fail-closed `auto-preflight.sh global`. After selection and before `auto-worktree.sh ensure`, it runs `auto-preflight.sh issue <number>`; exit 7 stops as `AUTO_PRECONDITION_FAILED` (`preflight_failed`).

<!-- ask-scope: acceptance-unfulfillable -->
In explicit `mode=AUTO`, `auto-worktree.sh ensure n issue/n-slug <default base branch>` creates `.claude/worktrees/issue-n/auto` and leaves the main working tree alone. The planner receives `MODE: AUTO`; `DECISIONS > 0` does not block, while `ACCEPTANCE_UNFULFILLABLE` stops. The workflow records `worktree=auto` in `workflow-summary.json`. `failure-taxonomy.json` assigns every stop code exactly one failure class and final outcome; `auto-contract.md` governs AUTO recovery and interaction. AUTO permits `AskUserQuestion` only in the validated `ACCEPTANCE_UNFULFILLABLE` handler, after `workflow-summary.sh unfulfillable` records the criterion and evidence.
<!-- /ask-scope -->

The AUTO path is `auto-preflight.sh global` → issue selection → `auto-preflight.sh issue <number>` → `auto-worktree.sh ensure` → `work-packages.sh route n` → `work-packages.sh waves n --worktree <auto>` → package worktrees based on the issue branch → merger → `work-packages.sh finalize` into `<auto>` → fresh `role-verify` in `<auto>` → `atomic-pr.sh` from `<auto>` → clean-only `auto-worktree.sh remove n` after confirmed merge → close from the main repository. Single mode skips packages and uses `herdr-context.sh open n single --worktree <auto>`; merger, verifier and fixer contexts also open with `--worktree <auto>`. APPROVE retains the main-tree chain above.

For `READY_FOR_CI`, explicit AUTO runs `atomic-pr.sh wait-ci` on the exact pushed head. A `ci_unavailable` exit 5 permits only `ci-workflow.sh disable` → `atomic-pr.sh local-gate <issue> <pr> <commit>` → `atomic-pr.sh gate`; the local gate writes `<main repo>/.claude/worktrees/workflow/issue-<n>/full-gate-<commit>.json` and `logs/local-gate-<commit>.log`. When the workflow is `disabled_manually`, an empty check list and passing evidence for that head commit let the gate return `fullGateSource=local` and `evidence`; the summary records `fullGateSource`. Any failed fallback step stops with reason `ci_unavailable`, leaving the PR unmerged and the issue open.

On invalid AUTO waves, stderr is saved to `logs/waves-<r>.err` and a fresh work-package planner gets `REPLAN` and `MANIFEST_ERROR`, at most `CLAUDE_ISSUE_MAX_REPLANS` (2) times. On an AUTO merger blocked or missing verdict, `work-packages.sh rebuild n <base-ref> <branch>...` recreates integration from every package branch merged so far plus the current wave, and a fresh merger receives `REPAIR`, at most `CLAUDE_ISSUE_MAX_MERGE_REPAIRS` (2) times. A partial integration state is never continued; ownership exit 7 still stops. Summary counters are `replans` and `mergeRepairs`, with stop reasons `replan_budget_exhausted`, `merge_repair_exhausted` and `acceptance_unfulfillable`. `role-recovery.sh check <issue> <ctx> [--worktree p] [--pr n]` is the only AUTO stall authority, run before each wait round; `CLAUDE_ISSUE_HERDR_MAX_WAIT_ROUNDS` bounds APPROVE only. It tests the absolute deadline, then material progress: `scripts/material-progress.sh` fingerprints the kinds `tool`, `command` and `test` from the pane's spool under `workflow/progress/`, written by `progress_note` in `hooks/record-tool-progress.sh`, `run-quiet.sh`, `parallel-gate.sh` and `verify-tasks.sh`, plus `file`, `checkpoint`, `evidence` and `github` from their sources. Pane text and agent status are no input. A changed kind moves `lastMaterialMono` and appends one ledger `heartbeat`. `CLAUDE_ISSUE_STALL_BUDGET_SECONDS_<ROLE>`, else `CLAUDE_ISSUE_STALL_BUDGET_SECONDS`, else `1800` seconds without a change are `STALLED`: `check` applies the `next --event stalled` decision, prints it and exits 8 on restart or fallback, 7 on fail, and every attempt stalls once (a repeat replays with `replayed:true`). A project gate outside `parallel-gate.sh` emits nothing during its run, so a long one needs a role budget. `workflow-summary.sh recover <n> STALLED` counts a recovery, then the workflow closes the context and starts a fresh agent for the same attempt. `CLAUDE_ISSUE_MAX_STALL_RESTARTS` (default `1`) bounds fresh starts per context; exhaustion records `stop <n> stalled` after the fallback stage fails. `scripts/role-recovery.sh` (`begin|check|next|show`) drives the role recovery chain: stall -> bounded fresh restart -> fallback -> stop `stalled`; provider exhaustion -> per-context `PAUSED_USAGE_LIMIT` -> capacity restored -> same role and profile; transient failure -> bounded fresh retry (`CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES`, default `2`) -> stop `runtime_failure` with signal `transient_retries_exhausted`. An invariant violation stops `runtime_invariant`, and an unknown state carries signal `unknown_runtime_state`. Safe dialog continuation uses `herdr-agent.sh resume <issue> <ctx> [--lines <n>]` only under the profile safe/continue policy, bounded by `CLAUDE_ISSUE_MAX_SAFE_CONTINUES` (default `3`); otherwise it stops `runtime_dialog`, and permission or trust prompts are never safe. `--fallback` runs after a stall or blocked delegate at most once per chain. `CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES` (default `180`) sets the absolute chain deadline; exceeding it signals `recovery_deadline_exceeded`. Non-positive-integer values of these recovery knobs exit 4 `invalid_configuration`; recovery adds no new safety bypass. The schema 2 summary records `failureClass`, `finalOutcome`, `recoveryCount` and `acceptanceUnfulfillable`, and writes migrate schema 1 summaries.

The [usage-pause contract](usage-pause-contract.md) defines the context record, one-shot wake events, adapter evidence and source order (native event, reset timestamp, retry-after, bounded adaptive backoff). Current interactive CLI adapters have no supported native recovery event.

In AUTO, each verifier verdict feeds `scripts/verify-recovery.sh`, which chooses a fresh verifier attempt, environment recovery, a fixer, or a replan and fresh fixer as needed. `CLAUDE_ISSUE_MAX_VERIFIER_RETRIES` (default `2`), `CLAUDE_ISSUE_MAX_ENV_RECOVERIES` (default `2`), `CLAUDE_ISSUE_MAX_FIX_REPLANS` (default `1`), and `CLAUDE_ISSUE_MAX_FIX_ATTEMPTS` (default `5`) bound the loop. At its start, the script records an acceptance digest: SHA-256 of the issue's acceptance-criteria and tests/verification sections plus `plan/acceptance-matrix.md`; it recomputes the digest before each decision and fails on a mismatch. See [Verifier and fixer loop](auto-contract.md#verifier-and-fixer-loop) for the decision rules.

In AUTO, `scripts/ci-recovery.sh` drives the CI, review and gate repair loop after PR preparation: it repairs CI failures and `CHANGES_REQUESTED` reviews, waits through `ci_pending`, and retries transient GitHub errors within `CLAUDE_ISSUE_MAX_CI_FIXES` (default `3`), `CLAUDE_ISSUE_MAX_CI_WAIT_ROUNDS` (default `2`), `CLAUDE_ISSUE_MAX_GH_RETRIES` (default `3`) and `CLAUDE_ISSUE_MAX_HEAD_DRIFTS` (default `2`); `CLAUDE_ISSUE_CI_EVIDENCE_LINES` (default `80`) caps evidence. CI and review evidence is untrusted and bound to the exact PR head SHA. Every new head re-runs the full `wait-ci` and `gate` sequence. Exhausted budgets stop as `ci_recovery_exhausted` (`AUTO_TECHNICAL_FAILED`) without interaction. Required checks, reviews and rulesets remain authoritative: pending checks never pass, an unsuperseded `CHANGES_REQUESTED` (latest review per author) still blocks the gate, and merge re-runs the gate with `--match-head-commit`. See [CI, review and gate repair loop](auto-contract.md#ci-review-and-gate-repair-loop) for the event/action table.

## 8. Role → runtime: the profile flow

This section replaces the provider-specific surface that ISSUE-012 froze as the baseline of the migration. That surface is gone: the plugin names no provider and no model any more, builds no provider, model or execution-mode arguments, and starts no role as an internal subagent. What is left is one flow, from the logical role to the process that runs it.

```
roles.sh list / gates <role>        the WHAT: eight role ids and the mechanical gates each one needs
        |
        v
herdr.sh profile resolve <role>     the HOW: asks the Herdr plugin issue-workflow.profiles
        |                           -> { kind, model, mode, gates, args, exhausted, busy, prompt, fallback }
        v
herdr-agent.sh start --role <role>  composes: adapter args (kind claude only) + profile args + caller args
        |                           -> agent start <name> --kind <kind> --pane <pane> -- <argv>
        v
Herdr                               starts the process of that kind on that machine
```

1. **The role.** `scripts/roles.sh` is the canonical, provider-neutral list of the eight roles: `list`, `check <role>`, `contract <role>`, `gates <role>`, `render <role>`, `sync`, `check-sync`, `profiles`. `roles.sh gates <role>` prints the mechanical checkers a role needs (`issue-planner`: run-quiet, bounded-inspection, plan-write; `issue-implementer`: run-quiet; every other role: none). Nothing here maps a role to a runtime.
2. **The contract.** `roles/<role>.md` is what any runtime is handed: purpose, inputs, writes, gates and report protocol, with no frontmatter and no runtime metadata. The prompt carries its path (`CONTRACT: <plugin root>/roles/<role>.md`), never its text.
3. **The resolution.** `herdr.sh profile resolve <role>` asks the Herdr plugin `issue-workflow.profiles`. Its owner-maintained `profiles.ini` is the only place in the whole system where a provider, a model or an execution mode is named — one `[profile <role>]` section per role, plus `[dialog <kind>]` sections for the keys of a semantic decision. A missing capability is exit 64 (`profile_capability_missing`), an unknown profile 3, an invalid configuration 4; there is no default kind, no guessed model and no silent fallback to Claude. `roles.sh profiles` runs this for every role in step 0, so a misconfiguration is seen before the first agent.
4. **The start.** `scripts/herdr-agent.sh start --role <role>` validates the role, refuses the removed kind override loudly instead of ignoring it, resolves the profile before the first Herdr call and before any record write, and then composes the argv: the adapter's own arguments, then the profile's `args` as Herdr resolved them, then the caller's pass-through arguments. Only one runtime has an adapter inside this plugin, and it is built in exactly one function, `claude_adapter_argv`, which is therefore the only place in the plugin that composes a runtime's own flags. Every other kind gets the profile's arguments and nothing else.
5. **The gates.** A role that declares gates may only start where those gates are installed. Kind `claude` carries its own adapter, `agents/*.md`, whose frontmatter registers the checkers of `scripts/hooks/` as `PreToolUse` hooks → `gatesEnforcedBy: claude-agent`. Every other kind has no adapter here, so the only admissible confirmation is the profile's own `gates = hooks` assertion — the machine owner installed that runtime's hook adapter (the Herdr profile plugin ships one per kind it supports) and trusted it there → `gatesEnforcedBy: "profile:hooks"`. Without it the start is refused with exit 64 `gates_unenforceable`, before any Herdr call and before any record write. The checkers also run standalone (`--command '<cmd>'`, `--path '<file>'`), so a runtime without tool hooks can call them itself.
6. **The record.** `.claude/worktrees/workflow/issue-<n>/herdr/<ctx>.json` keeps `role`, `agentName`, `agentPaneId`, `agentKind`, `adapter`, `gates`, `gatesEnforcedBy`, `profile` (kind, model, mode, gates, args, exhausted, busy, prompt, fallback), `backgroundBusy` (`{at, where, pattern, outputFile}` of the last `wait` that saw the `busy` pattern) and `argv`, so a run can be reported and reproduced. The record is deleted when the context is closed.

   A delegate loss adds `.delegateLost = {reason: "delegate_lost", at, where, outputFile}` to this record.

7. **The Codex rescue bridge.** Herdr does not start Codex reliably as a role of its own (`kind = codex`), so the recommended Codex path for `issue-implementer` and `implementation-fixer` is a `kind = claude` profile with `delegate_agent = codex:codex-rescue`, `delegate_mode = background` and `delegate_args` beginning with `--fresh`; Herdr sees only a Claude agent:

   ```
   Herdr -> Claude role (issue-implementer | implementation-fixer) -> codex:codex-rescue (background) -> Codex
   ```

   The skill appends `DELEGATE_*` unchanged on every start, continuations and fallback starts included, and never adds or removes `--fresh` or `--resume`. Continuation rule: every start is a new rescue task; its state is rebuilt only from the spec, `## Progress`, the worktree, `git status` and a path-limited diff, never from an earlier rescue thread, so parallel packages never share one implicit thread. The outer role checks `codex-auth.sh status` before the start (anything but `authenticated` → `BLOCKED`, `BLOCKER: delegate codex auth lost`, the user re-runs after `! codex login`), refuses args without `--fresh` or with `--resume`, `--resume-last`, `--background` or `--wait`, stops `BLOCKED` with the plugin setup commands when the subagent type is unknown, and keeps the scope check, the focused tests through `run-quiet.sh`, the report, the status and `COMMIT_MESSAGE`; the fixer's delegate gets only the proven failures and never sets `VERIFICATION`, and a fresh `acceptance-verifier` decides. Safeguard S32.

Where this is documented and pinned:

- `agents/*.md` – the Claude Code adapter of `roles/*.md`: frontmatter (`tools`, `disallowedTools`, `permissionMode`, the gate hooks) plus the contract body byte for byte. No `model` key in any of the eight files. Pinned by `tests/test-issue-workflow.sh` ([S28] and the adapter-surface block) and `scripts/roles.sh check-sync`.
- `scripts/herdr-agent.sh` – `claude_adapter_argv` as the single adapter function, `cmd_start` with the profile resolution, the gate confirmation and the record, `cmd_answer` with no key table of its own. Pinned by `tests/test-herdr-agent.sh` and `tests/test-herdr-answer.sh`.
- `skills/develop-issue/SKILL.md` – step 0 profile preflight followed by the Codex auth preflight (`roles.sh codex-required`, then `codex-auth.sh ensure` only when a role, a fallback profile or a delegate needs Codex; ISSUE-025, before any context open or agent start), the role lifecycle of section R, the prompt files with `CONTRACT:` paths, the rule never to pass a permission bypass, the `exhausted`/usage-pause rule and the refusal to auto-answer a dialog. No role is delegated to an internal subagent anywhere in it.
- `skills/setup/SKILL.md` – step 8 prints the probe's `profiles` object and the `herdr plugin link` / `config-dir` / `doctor` commands, and says that kind, model and mode of a role are configured in Herdr, never here.
- `README.md` – the roles and profiles section, the `CLAUDE_ISSUE_HERDR_*` knob table (the permission-mode knob is documented as "claude adapter only") and the test list.
- `safeguards.md` – row **S28** (provider neutrality) next to S21 … S27, rows **S30** (delegated subagent) and **S32** (Codex rescue bridge), and the "Known limitations" section for what is deliberately not guaranteed.
