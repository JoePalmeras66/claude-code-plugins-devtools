# Trial run of `ui-ux-quality` (ISSUE-233)

2027-01-01, Windows Server 2022, Node 24.18.0, Chrome, axe-core 4.14.1, puppeteer-core 26.3.0, @lhci/cli 0.18.0.

A throwaway web project with one form. Its `ux` commands are the three examples of `plugins/software-factory/skills/ui-ux-quality/SETUP.md`, unchanged except for the port. Each round was an E2E run (`up`, one screenshot) followed by the review with `ux.mjs`.

Two violations were built in: hint text `#bbbbbb` on white, and an input without a label.

| Step | Result |
|---|---|
| `exec accessibility` | exit code 1: `color-contrast` (`p`), `label` (`#work`) |
| `exec performance`, `exec design` | exit code 0 |
| `report` | `rejected`, exit code 1 |
| `status` (the merge condition of `atomic-commits-pr-merge-sync`) | exit code 1: no merge |
| Both violations fixed, `status` again | exit code 1: the old result is outdated |
| New run: all three commands | exit code 0 |
| `report`, `status` | `passed`, exit code 0: merge allowed |
| Fix committed without further change, `status` | exit code 0 |

Not covered: the heuristic assessments were placeholder entries, no pull request was opened, and no mobile app was tested.
