// Covers what would falsify data or run a command it must not: verdict, tick-off, hooks.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

process.env.SOFTWARE_FACTORY_HOME = mkdtempSync(join(tmpdir(), "sf-home-"));
delete process.env.SOFTWARE_FACTORY_E2E_AUTO;
const { cleanup, tickoff, trigger } = await import("../skills/e2e-acceptance-tests/scripts/hook.mjs");
const script = fileURLToPath(new URL("../skills/e2e-acceptance-tests/scripts/run.mjs", import.meta.url));

const issue = (status) => `# ISSUE-001\n\nstatus: ${status}\n\n## Acceptance criteria\n\n- [ ] Saves the entry\n\n## Tests / Verification\n\n- [ ] Check passes\n`;

function project(config = {}) {
  const dir = mkdtempSync(join(tmpdir(), "sf-project-"));
  const git = (...args) => assert.equal(spawnSync("git", args, { cwd: dir }).status, 0, args.join(" "));
  const put = (path, text) => writeFileSync(join(dir, path), text);
  mkdirSync(join(dir, "e2e"));
  mkdirSync(join(dir, "specs"));
  put("e2e/acceptance.json", JSON.stringify({
    auto: true,
    commands: { up: "node -e 0", check: "node -e 0", down: `node -e "require('fs').writeFileSync('down.txt','x')"` },
    stations: [{ id: "S01", shots: ["saved"] }],
    ...config,
  }));
  put(".gitignore", "e2e-runs/\ne2e-tests/\ndown.txt\n");
  put("specs/ISSUE-001.md", issue("open"));
  git("init", "-q", "-b", "main");
  git("config", "user.email", "t@example.com");
  git("config", "user.name", "t");
  git("add", "-A");
  git("commit", "-qm", "base");
  git("switch", "-qc", "feat");
  put("specs/ISSUE-001.md", issue("in_review"));
  const run = (...args) => spawnSync(process.execPath, [script, ...args], { cwd: dir, encoding: "utf8", env: process.env });
  return { dir, run, put, read: (path) => readFileSync(join(dir, path), "utf8") };
}

test("accepted run: hooks tick off the proven issue and stop the stack", () => {
  const { dir, run, put, read } = project();
  assert.equal(trigger(dir).decision, "block");
  assert.equal(trigger(dir), null, "asks only once per state");
  const L = "e2e-runs/a";
  assert.equal(run("new", L).status, 0);
  assert.equal(run("exec", L, "up").status, 0);
  put(`${L}/screenshots/S01-saved.png`, "png");
  run("view", L, "S01-saved", "ok", "The entry is in the list");
  run("exec", L, "check");
  assert.equal(cleanup(dir), null, "a run without verdict keeps its stack");
  run("criterion", L, "ISSUE-001", "A1", "ok", "S01-saved shows it");
  run("criterion", L, "ISSUE-001", "T1", "ok", "check ended with exit 0");
  assert.equal(run("report", L).status, 0);
  tickoff(dir);
  assert.match(read("specs/ISSUE-001.md"), /status: done[\s\S]*- \[x\] Saves[\s\S]*- \[x\] Check/);
  cleanup(dir);
  assert.ok(existsSync(join(dir, "down.txt")));
});

test("missing screenshot and failed check reject, nothing is ticked", () => {
  const { dir, run, read } = project({ commands: { check: "node -e process.exit(1)" } });
  const L = "e2e-runs/b";
  run("new", L);
  run("exec", L, "check");
  run("criterion", L, "ISSUE-001", "A1", "ok", "claimed without proof");
  const report = run("report", L);
  assert.equal(report.status, 1);
  const { verdict, reasons } = JSON.parse(report.stdout);
  assert.equal(verdict, "rejected");
  assert.ok(reasons.includes("Missing screenshot S01-saved.png") && reasons.includes("check ended with exit code 1"));
  assert.equal(tickoff(dir), null);
  assert.match(read("specs/ISSUE-001.md"), /- \[ \] Saves/);
});

test("a product change after the run blocks ticking", () => {
  const { dir, run, put, read } = project();
  const L = "e2e-runs/c";
  run("new", L, "--none", "documentation only");
  run("criterion", L, "ISSUE-001", "A1", "ok", "seen in S01-saved");
  assert.equal(run("report", L).status, 0);
  put("app.js", "changed");
  assert.equal(tickoff(dir), null);
  assert.match(read("specs/ISSUE-001.md"), /- \[ \] Saves/);
});

test("a run folder shipped with a repository runs no command; projects without config stay untouched", () => {
  const { dir, put } = project();
  mkdirSync(join(dir, "e2e-runs/x"), { recursive: true });
  put("e2e-runs/x/result.json", JSON.stringify({ verdict: "accepted", state: "0", issues: [] }));
  assert.equal(cleanup(dir), null);
  assert.ok(!existsSync(join(dir, "down.txt")));
  const bare = mkdtempSync(join(tmpdir(), "sf-bare-"));
  assert.deepEqual([trigger(bare), cleanup(bare), tickoff(bare)], [null, null, null]);
});

test("a check older than a screenshot rejects, except for stations that show its result", () => {
  const { run, put, dir } = project({ stations: [{ id: "S01", shots: ["saved"] }, { id: "S02", shots: ["proof"], afterCheck: true }] });
  const L = "e2e-runs/d";
  run("new", L);
  run("exec", L, "check");
  const later = new Date(Date.now() + 60_000);
  for (const name of ["S01-saved", "S02-proof"]) {
    put(`${L}/screenshots/${name}.png`, "png");
    utimesSync(join(dir, L, "screenshots", `${name}.png`), later, later);
    run("view", L, name, "ok", "The entry is in the list");
  }
  assert.deepEqual(JSON.parse(run("report", L).stdout).reasons, ["check is older than S01-saved.png: run it again"]);
});

test("a named issue is listed, an unknown one refused, and ok needs a proof", () => {
  const { run, read } = project();
  assert.equal(run("new", "e2e-runs/e", "--issue", "ISSUE-009").status, 2);
  assert.equal(run("new", "e2e-runs/e", "--issue", "ISSUE-001").status, 0);
  assert.deepEqual(JSON.parse(read("e2e-runs/e/run.json")).issues, ["ISSUE-001"]);
  assert.equal(run("criterion", "e2e-runs/e", "ISSUE-001", "A1", "ok", "passt").status, 2);
});

test("status: exit code 0 only while an accepted run covers the current product state", () => {
  const { run, put } = project();
  assert.equal(run("status").status, 1, "no run yet");
  const L = "e2e-runs/f";
  run("new", L);
  run("exec", L, "up");
  put(`${L}/screenshots/S01-saved.png`, "png");
  run("view", L, "S01-saved", "ok", "The entry is in the list");
  run("exec", L, "check");
  assert.equal(run("status").status, 1, "a run without verdict accepts nothing");
  assert.equal(run("report", L).status, 0);
  const status = run("status");
  assert.equal(status.status, 0);
  assert.equal(JSON.parse(status.stdout).verdict, "accepted");
  put("app.js", "changed");
  assert.equal(run("status").status, 1, "the product changed after the run");
});
