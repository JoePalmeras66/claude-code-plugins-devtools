---
name: e2e-acceptance-tests
description: Runs a project's end-to-end acceptance test through its real user interface and returns a verdict - screenshots judged one by one, stored data checked, issue criteria proven, bugs noted. Use when an implemented issue needs acceptance, when an E2E or acceptance test is asked for, before a release, when the Stop hook requests a run, or to set up acceptance tests in a project.
---

# E2E acceptance tests

A run ends **accepted** only when two things hold: you have looked at every screenshot and judged it, and the project's own check of the stored data passes. A green screen says nothing about the data, and a green script nothing about the screen.

The project supplies the content; this skill supplies the procedure:

| In the project | Holds |
|---|---|
| `e2e/acceptance.json` | stations, required screenshots, commands |
| `e2e/SCENARIO.md` | per station: what to do, what must be seen, expected values |
| `WORKFLOWS.md` | which workflow runs through which code |

Without `e2e/acceptance.json`, read [SETUP.md](SETUP.md) and set it up with the user first.

## Rules

1. **Expectations stay as they are.** A deviation is a finding about the application. If an expectation itself is wrong, show the user why and change it only after their yes; otherwise the test would hide a fault.
2. **Operate the user interface.** Calling the application's API to skip a step proves nothing.
3. **Every run ends with `report`,** also when it fails or you stop it (`--aborted "<why>"`). The stack is cleaned up once there is a verdict.
4. **A run finds faults, it does not fix them.** Note each cause as a bug.
5. **Keys and services stay as set up.** When a model or service call fails or a limit is reached, the run fails with that cause. Never add an API key or switch to another paid service to rescue it.

## Automatic run

Requested by the Stop hook: do not ask back about cost or services the project's `SCENARIO.md` already names, install nothing, and end with the JSON block of `report` alone.

## Procedure

`R` is the script, `L` the run folder. Set both in every shell call, from the repository root:

```bash
R="${CLAUDE_SKILL_DIR}/scripts/run.mjs"
L=e2e-runs/<YYYY-MM-DD_HH-MM>
```

1. **Read** `e2e/acceptance.json`, `e2e/SCENARIO.md` and `WORKFLOWS.md`.
2. **Select.** Compare the change against the base branch with `WORKFLOWS.md` and pick the stations of every affected workflow. In doubt, or when the user asks for everything, take all: omit `--stations`.
   `node "$R" new $L --stations S01,S03`. The run lists the issues that newly reached `in_review` or `done`; add one that was merged before its acceptance with `--issue ISSUE-012`. When nothing in the product changed, `node "$R" new $L --none "<why>"` and go to step 7. Prerequisites are added for you.
3. **Start:** before that, in a run the user asked for, tell them what it costs and which services receive data, as `SCENARIO.md` names them. Then `node "$R" exec $L up`. A failure ends in step 7 with `--aborted`.
   `up` and station scripts often run for minutes: start `up` in the background, and give a station call a 10 minute timeout so that it is not cut off half done.
4. **Run each station** as `SCENARIO.md` describes, with the browser or device tool available here, or the project's own station script. Save every required screenshot as `$L/screenshots/<station>-<shot>.png`.
5. **Judge after each station,** before the next one. Open every image and write what you see, not what should be there. Look beyond the script too: cut-off or overlapping text, error messages, wrong characters, empty areas.
   `node "$R" view $L S01-saved ok "The list shows the new entry with total 1,200.00"`
6. **Check the stored data:** `node "$R" exec $L check`. Do this while the stack still runs, and investigate failures before reporting. Run it after the last station that changes data, then the stations marked `afterCheck`, which show its result; `report` rejects a check that is older than another screenshot.
7. **Note bugs and proofs.** One bug per cause:
   `node "$R" bug $L --station S02 --actual "<what happens>" --expected "<what should>" --cause <path>`
   Every checkbox of every issue the run lists gets a verdict: `A1…` under acceptance criteria, `T1…` under tests.
   `node "$R" criterion $L ISSUE-012 A1 ok "S02-saved shows the warning"`
   `ok` needs proof seen in this run: a screenshot, a passed check, or a command with its exit code. Reading code is not proof. Without proof it is `open`.
8. **Report:** `node "$R" report $L`. It writes `e2e-tests/<run>/RESULT.md` and prints the verdict. If it lists unjudged images, judge them and report again.

A station that aborts: look at the screen and the logs and find the cause, then repeat only its missing steps. If repeating would create duplicate data, start a new run.

Tell a fault of the application from one of the station script. Only when the user interface changed on purpose (a renamed label, a new field, restyled markup) is the script at fault: adapt it so that it checks exactly what it checked before, tell the user, and start a new run, because `report` rejects a run during which files changed. In an automatic run change nothing and note a bug.

Tick no boxes by hand: after an accepted run the Stop hook ticks the proven ones and sets a fully proven issue from `in_review` to `done`.
