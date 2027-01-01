---
name: plan-issue
description: Plans one issue, given by its number, without implementing it - reads the spec and the code it touches and writes an implementation plan whose tasks cover every acceptance criterion. Use when the user asks to plan an issue, for example "plan issue 61" or "how would you build ISSUE-061". Do not use to write issues or to implement them.
argument-hint: <issue-number>
---

# Plan an issue

Issue: `$ARGUMENTS`. Accept `61`, `061`, `#61`, `ISSUE-061` or a path to the spec file. Without a number, ask for it and stop.

The plan is the first stage of the factory loop (`software-factory:factory`). This skill runs the same stage by hand for one issue. It changes no product file.

## 1. Read

- The whole spec: goal, scope, non-goals, acceptance criteria, tests, dependencies. Every checkbox under the acceptance criteria is `A1`, `A2`, … in order, every checkbox under tests / verification `T1`, `T2`, ….
- The project instructions (`CLAUDE.md`, `AGENTS.md`); they win over this skill.
- The code, tests and documentation the issue touches. Find what already does part of the job.

Stop and report when the issue is already done or when a dependency is not in the integration branch.

## 2. Plan

Split the work into tasks in the order they have to be done. Each task names

- the files it touches,
- the criteria it serves (`A1`, `T2`, …),
- how its result is checked.

Every criterion and every test of the spec is covered by at least one task. A task that serves no criterion is out of scope: leave it out.

## 3. Decide what the spec leaves open

The existing architecture and the simplest valid solution win. Record each decision with its reason.

When several solutions are valid and the choice matters, consult the `decision-resolver` subagent and follow its decision. Ask the user only when no solution meets the acceptance criteria as they are written: contradicting criteria, a missing permission, credential or device, a change of the functional requirements. The acceptance criteria themselves are never reworded, removed or read more loosely to make a plan fit.

## 4. Report

The plan as a numbered task list with files, criteria and checks; then the decisions; then what blocks the issue, if anything. Do not start implementing: that is `software-factory:implement-issue`.
