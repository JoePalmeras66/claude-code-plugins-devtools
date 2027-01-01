---
name: ui-ux-quality
description: Reviews the user interface of a web or React Native app against usability standards and returns a verdict - runs the project's accessibility, performance and design checks, assesses the screenshots of an E2E run by Nielsen's ten heuristics, and notes each finding with a suggestion and file. Use when a change touches the user interface, when a UI, UX, usability or accessibility review is asked for, before shipping in a project with a `ux` block in `e2e/acceptance.json`, or to set up this review.
---

# UI/UX quality

Proven violations block the merge. Judgement calls never do: they go to a person for review.

| Category | Effect |
|---|---|
| `accessibility`: proven accessibility violation | blocking |
| `inoperable`: element that cannot be operated | blocking |
| `design`: violation of a rule in the project's UX rules | blocking |
| `performance`: exceeded performance limit | blocking |
| `heuristic`: usability weakness | review required |
| `aesthetic`: possible visual improvement | recommendation |

The project supplies the `ux` block in `e2e/acceptance.json` and its UX rules (usually `e2e/UX.md`). Without the block, read [SETUP.md](SETUP.md) and set it up with the user first.

## Rules

1. **Reuse the E2E run.** The review works in the folder of a run of `software-factory:e2e-acceptance-tests` and on its screenshots. It starts no stack of its own and repeats no station.
2. **Block only on proof:** a screenshot, or a command that ran. A `design` finding quotes the project rule it breaks. A suspicion is `heuristic`.
3. **Limits and rules stay as they are.** If one is wrong, show the user why and change it only after their yes.
4. **Review, do not fix.** The findings go back to whoever implements. After a fix, the product has changed: a new E2E run and a new review are due.

## Procedure

Set both in every shell call, from the repository root. `L` is the folder of the E2E run:

```bash
U="${CLAUDE_SKILL_DIR}/scripts/ux.mjs"
L=e2e-runs/<YYYY-MM-DD_HH-MM>
```

1. **Decide.** Compare the change with the base branch. If nothing a user sees or operates changed, run `node "$U" new e2e-runs/ux-<YYYY-MM-DD_HH-MM> --none "<why>"`, then `report` on the same folder, and stop.
2. **Read** the project's UX rules, `$L/run.json` (what the E2E run saw in each image) and the references that fit:
   - always: [usability-heuristics.md](references/usability-heuristics.md), [accessibility.md](references/accessibility.md), [visual-design.md](references/visual-design.md)
   - platform `web`: [web-ux.md](references/web-ux.md)
   - platform `mobile`: [mobile-ux.md](references/mobile-ux.md)
3. **Start:** `node "$U" new $L`. Without an E2E run of the current product state, run that skill first.
4. **Run the checks** it lists, best while the stack of the E2E run is still up: `node "$U" exec $L accessibility`, and so on.
5. **Assess all ten heuristics.** Open the screenshots; write what you see, not what should be there.
   `node "$U" heuristic $L 1 ok "After saving, a confirmation with the entry number appears" --evidence S02-saved`
   Use `weak` for a weakness and note it as a finding too.
6. **Note findings,** one per cause:
   `node "$U" finding $L --category heuristic --observation "<what is>" --suggestion "<what to change>" --file src/Form.tsx:42 --evidence S02-saved`
7. **Report:** `node "$U" report $L`. It writes `$L/UX.md` and prints the verdict: `passed`, `rejected` or `not_required`. Give the user the verdict, the reasons and everything under "Review required".

`node "$U" status` tells whether the current product state is released. Any later change of the product takes the release back.
