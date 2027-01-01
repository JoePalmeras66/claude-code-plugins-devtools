# Set up a project

Derive these from the repository (README, instruction files, routes, screens), show them to the user, and write them after their yes.

## `e2e/acceptance.json`

```json
{
  "baseBranch": "develop",
  "issues": "specs",
  "auto": false,
  "ignore": ["*.md"],
  "commands": {
    "up": "node e2e/stack.mjs up",
    "check": "node e2e/check.mjs",
    "down": "node e2e/stack.mjs down"
  },
  "stations": [
    { "id": "S01", "title": "Sign in", "shots": ["form", "signed-in"] },
    { "id": "S02", "title": "Create an entry", "needs": ["S01"], "shots": ["saved"] }
  ]
}
```

| Key | Meaning |
|---|---|
| `baseBranch` | optional; default `develop`, else the default branch |
| `issues` | folder of `ISSUE-<n>.md` files |
| `auto` | `true` lets the Stop hook request a run when an issue reaches `in_review` or `done` |
| `ignore` | changes that leave the product as it is: `*.ext`, `folder/` or a file path |
| `commands` | run from the repository root with `E2E_RUN` set to the run folder; exit code 0 means success |
| `stations` | in run order; every station needs at least one screenshot |

Commands:

- `up` starts a stack of its own, with its own ports, volumes and credentials, never the one the user works with. Returns when it is ready.
- `check` compares stored data (database, files, search index) with the values in `SCENARIO.md`. It takes expected values from the scenario, never from the application.
- `down` removes only what `up` created. It must be safe to run twice.

Station scripts, if the project writes them, find elements by role, label, text or a class name (`classList.contains`), never by the position of a class in `className`: restyling reorders classes.

## `e2e/SCENARIO.md`

Invented people and data only. Per station: steps, what each screenshot must show, expected values.

## `WORKFLOWS.md`

Per workflow: its screens, routes and source files, and the stations that test it. A workflow without a station is a gap to report.

Add `e2e-runs/` to `.gitignore`: run folders can hold credentials.
