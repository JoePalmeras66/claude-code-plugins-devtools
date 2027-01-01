# Set up a project

The review builds on the E2E acceptance tests: set up `e2e/acceptance.json` first (see the `SETUP.md` of `e2e-acceptance-tests`). Derive the values below from the repository, show them to the user, and write them after their yes. Installing a tool is part of that yes.

## The `ux` block in `e2e/acceptance.json`

```json
{
  "ux": {
    "platforms": ["web", "mobile"],
    "rules": "e2e/UX.md",
    "commands": {
      "accessibility": "node e2e/ux/accessibility.mjs",
      "performance": "npx lhci autorun --config=e2e/ux/lighthouserc.json",
      "design": "node e2e/ux/tokens.mjs"
    }
  }
}
```

| Key | Meaning |
|---|---|
| `platforms` | `web` needs all three commands, `mobile` needs `accessibility` and `design` |
| `rules` | the project's UX rules: design system, limits, rules of its industry |
| `commands` | run from the repository root; exit code 0 means no violation |

With both platforms, one command covers both.

Commands:

- During a review `E2E_RUN` names the run folder, and the stack of that run may be used. Without `E2E_RUN` (`implement-issue` runs them like this) a command starts what it needs and stops it again.
- They write only to `$E2E_RUN` or to ignored folders: any other file counts as a change of the product. Add `e2e-runs/` and `.lighthouseci/` to `.gitignore`.
- They run in the system shell (`cmd.exe` on Windows), so let a script read environment variables.
- The tools are development dependencies of the project. This plugin installs none.

## Example: axe-core

`npm install --save-dev axe-core puppeteer-core`. Check every screen that matters, including error and empty states; `APP_URL` and `CHROME_PATH` are examples of project settings.

```js
// e2e/ux/accessibility.mjs
import { createRequire } from "node:module";
import puppeteer from "puppeteer-core";

const axe = createRequire(import.meta.url).resolve("axe-core/axe.min.js");
const browser = await puppeteer.launch({ executablePath: process.env.CHROME_PATH });
let violations = 0;
try {
  for (const path of ["/"]) {
    const page = await browser.newPage();
    await page.goto(new URL(path, process.env.APP_URL).href, { waitUntil: "load" });
    await page.addScriptTag({ path: axe });
    const result = await page.evaluate(() =>
      window.axe.run({ runOnly: ["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa"] }));
    for (const v of result.violations) {
      violations++;
      console.error(`${path} ${v.id}: ${v.help} (${v.nodes.map((n) => n.target.join(" ")).join(", ")})`);
    }
  }
} finally {
  await browser.close();
}
process.exitCode = violations ? 1 : 0;
```

On `mobile`, axe-core does not see the native interface. Let the command check there what the project can prove, for example Maestro flows that find elements by their accessibility label.

## Example: Lighthouse CI

`npm install --save-dev @lhci/cli`. Agree on the limits with the user. `filesystem` keeps the reports on this machine; the target `temporary-public-storage` would publish them.

```json
{
  "ci": {
    "collect": { "url": ["http://localhost:3000/"], "numberOfRuns": 3 },
    "assert": {
      "assertions": {
        "categories:performance": ["error", { "minScore": 0.9 }],
        "largest-contentful-paint": ["error", { "maxNumericValue": 2500 }],
        "cumulative-layout-shift": ["error", { "maxNumericValue": 0.1 }]
      }
    },
    "upload": { "target": "filesystem", "outputDir": ".lighthouseci/reports" }
  }
}
```

## Example: design tokens

Checks the contrast of token pairs that appear together. Extend it with the project's own rules, such as no colour outside the tokens.

```js
// e2e/ux/tokens.mjs
import { readFileSync } from "node:fs";

const tokens = JSON.parse(readFileSync("design/tokens.json", "utf8"));
// [foreground, background, minimum]: 4.5 for text and placeholders, 3 for large text, controls and focus marks
const pairs = [["text", "surface", 4.5], ["placeholder", "surface", 4.5], ["focus", "surface", 3]];

const luminance = (hex) => {
  const [r, g, b] = [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16) / 255)
    .map((c) => (c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4));
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
};
for (const [front, back, minimum] of pairs) {
  const [light, dark] = [luminance(tokens[front]), luminance(tokens[back])].sort((a, b) => b - a);
  const ratio = (light + 0.05) / (dark + 0.05);
  if (ratio >= minimum) continue;
  console.error(`${front} on ${back}: ${ratio.toFixed(2)}:1, needs ${minimum}:1`);
  process.exitCode = 1;
}
```

## `e2e/UX.md`

The rules a `design` finding may block on, each one checkable: tokens and components to use, minimum touch area, supported widths, text sizes, wording, and the conditions of use (for example gloves, daylight, no connection).
