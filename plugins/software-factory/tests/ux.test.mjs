// Covers the UI/UX gate: what blocks, what does not, and that it leaves the E2E acceptance alone.
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, test } from "node:test";
import { fileURLToPath } from "node:url";

process.env.SOFTWARE_FACTORY_HOME = mkdtempSync(join(tmpdir(), "sf-home-"));
delete process.env.SOFTWARE_FACTORY_E2E_AUTO;
const { cleanup, tickoff, trigger } = await import("../skills/e2e-acceptance-tests/scripts/hook.mjs");
const { config, state } = await import("../skills/e2e-acceptance-tests/scripts/lib.mjs");
const path = (relative) => fileURLToPath(new URL(relative, import.meta.url));
const script = path("../skills/ui-ux-quality/scripts/ux.mjs");
const skill = path("../skills/ui-ux-quality/");

const ok = "node -e 0";
const web = { platforms: ["web"], rules: "e2e/UX.md", commands: { accessibility: ok, performance: ok, design: ok } };
const L = "e2e-runs/a";

function project(ux = web) {
  const dir = mkdtempSync(join(tmpdir(), "sf-ux-"));
  const put = (file, text) => writeFileSync(join(dir, file), text);
  const git = (...args) => assert.equal(spawnSync("git", args, { cwd: dir }).status, 0, args.join(" "));
  for (const folder of ["e2e", "specs", `${L}/screenshots`]) mkdirSync(join(dir, folder), { recursive: true });
  put("e2e/acceptance.json", JSON.stringify({ auto: true, stations: [{ id: "S01", shots: ["saved"] }], ux }));
  put("e2e/UX.md", "Touch area 48 dp\n");
  put("Form.tsx", "form\n");
  put("specs/ISSUE-001.md", "status: open\n");
  put(".gitignore", "e2e-runs/\n");
  git("init", "-q", "-b", "main");
  git("config", "user.email", "t@example.com");
  git("config", "user.name", "t");
  git("add", "-A");
  git("commit", "-qm", "base");
  const now = () => state(dir, config(dir));
  put(`${L}/run.json`, JSON.stringify({ state: now(), commands: [{ name: "check", exit: 0 }] }));
  put(`${L}/screenshots/S01-saved.png`, "png");
  const run = (...args) => new Promise((done) => {
    const child = spawn(process.execPath, [script, ...args], { cwd: dir, env: process.env });
    let out = "";
    child.stdout.on("data", (d) => (out += d));
    child.stderr.on("data", (d) => (out += d));
    child.on("close", (status) => done({ status, out }));
  });
  const assess = async (numbers = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]) => {
    for (const n of numbers)
      assert.equal((await run("heuristic", L, String(n), "ok", "The screen shows a confirmation", "--evidence", "S01-saved")).status, 0);
  };
  const checks = async (names = ["accessibility", "performance", "design"]) => {
    for (const name of names) await run("exec", L, name);
  };
  const report = async (folder = L) => {
    const { status, out } = await run("report", folder);
    return { status, ...JSON.parse(out) };
  };
  return { dir, put, git, now, run, assess, checks, report };
}
const finding = (category, more = {}) =>
  Object.entries({ category, observation: "Button too small", suggestion: "Enlarge it", file: "Form.tsx:1", ...more })
    .filter(([, v]) => v !== null)
    .flatMap(([k, v]) => [`--${k}`, v]);

describe("ux gate", { concurrency: 4 }, () => {
  test("passed: judgement calls do not block, and a product change takes the release back", async () => {
    const { dir, put, git, now, run, assess, checks, report } = project();
    const before = now();
    assert.equal((await run("status")).status, 1, "no review yet");
    assert.equal((await run("new", L)).status, 0);
    await checks();
    await assess();
    await run("heuristic", L, "9", "weak", "The message names no next step", "--evidence", "S01-saved");
    assert.equal((await run("finding", L, ...finding("heuristic"))).status, 0);
    assert.equal((await run("finding", L, ...finding("aesthetic", { observation: "Uneven spacing" }))).status, 0);
    assert.equal((await run("status")).status, 1, "no verdict yet");
    const result = await report();
    assert.deepEqual([result.status, result.verdict, result.state, result.reasons], [0, "passed", before, []]);
    assert.match(result.commit, /^[0-9a-f]{7,}$/);
    assert.equal(result.review.length, 2);
    assert.equal(result.recommendations.length, 1);
    assert.match(readFileSync(join(dir, L, "UX.md"), "utf8"),
      /## Review required\n\n- Heuristic 9[\s\S]*Button too small[\s\S]*## Recommendation\n\n- aesthetic: Uneven/);
    assert.equal(now(), before, "the result is not part of the product");
    assert.equal((await run("status")).status, 0);
    put("Form.tsx", "changed\n");
    assert.equal((await run("status")).status, 1, "outdated");
    git("commit", "-qam", "change");
    assert.equal((await run("status")).status, 1, "outdated after the commit too");
    assert.match((await report()).reasons.join(), /product changed/);
  });

  test("a failed command rejects with category, command and exit code", async () => {
    const { run, assess, checks, report } = project({ ...web, commands: { ...web.commands, accessibility: "node -e process.exit(3)" } });
    await run("new", L);
    assert.equal((await run("exec", L, "accessibility")).status, 3);
    await checks(["performance", "design"]);
    await assess();
    const result = await report();
    assert.deepEqual([result.status, result.verdict], [1, "rejected"]);
    assert.deepEqual(result.reasons, ['accessibility: "node -e process.exit(3)" ended with exit code 3']);
    await run("new", "e2e-runs/b", "--none", "Only the server changed");
    assert.equal((await report("e2e-runs/b")).status, 0);
    assert.equal((await run("status")).status, 1, "not_required does not cover up a rejection");
  });

  test("missing and unexecuted commands reject; mobile needs no performance command", async () => {
    const first = project({ ...web, commands: { accessibility: ok, design: ok } });
    await first.run("new", L);
    await first.checks(["accessibility"]);
    await first.assess();
    assert.deepEqual((await first.report()).reasons, ["performance: no command in e2e/acceptance.json", "design: command was not run"]);
    const second = project({ ...web, platforms: ["mobile"], commands: { accessibility: ok, design: ok } });
    await second.run("new", L);
    await second.checks(["accessibility", "design"]);
    await second.assess();
    assert.equal((await second.report()).verdict, "passed");
  });

  test("findings need all details, blocking ones also proof", async () => {
    const { run, assess, checks, report } = project();
    await run("new", L);
    await checks();
    await assess();
    for (const gap of ["category", "observation", "suggestion", "file"])
      assert.equal((await run("finding", L, ...finding("heuristic", { [gap]: null }))).status, 2, gap);
    assert.equal((await run("finding", L, ...finding("unknown"))).status, 2);
    assert.equal((await run("finding", L, ...finding("heuristic", { file: "None.tsx" }))).status, 2);
    assert.equal((await run("finding", L, ...finding("inoperable"))).status, 2, "no proof");
    assert.equal((await run("finding", L, ...finding("inoperable", { evidence: "S09-none" }))).status, 2, "unknown proof");
    assert.equal((await report()).verdict, "passed", "refused findings leave no trace");
    assert.equal((await run("finding", L, ...finding("inoperable", { evidence: "S01-saved" }))).status, 0);
    assert.equal((await run("status")).status, 1, "a new finding takes the verdict back");
    assert.equal((await run("finding", L, ...finding("inoperable", { evidence: "check", observation: "No focus" }))).status, 0);
    const result = await report();
    assert.deepEqual([result.status, result.verdict, result.reasons.length], [1, "rejected", 2]);
  });

  test("missing or outdated screenshots and unassessed heuristics reject", async () => {
    const { put, run, assess, checks, report } = project();
    await run("new", "e2e-runs/b");
    assert.match((await report("e2e-runs/b")).reasons.join(), /No screenshots.*Heuristics not assessed: 1, 2, 3/);
    await run("new", L);
    await checks();
    await assess([1, 2, 3, 4, 5, 6, 7, 8, 9]);
    assert.equal((await run("heuristic", L, "10", "ok", "The screen explains the field")).status, 2, "no screenshot named");
    assert.deepEqual((await report()).reasons, ["Heuristics not assessed: 10"]);
    await assess([10]);
    put(`${L}/run.json`, JSON.stringify({ state: "other" }));
    assert.deepEqual((await report()).reasons, ["The screenshots show another product state"]);
  });

  test("not_required needs a reason", async () => {
    const { run, report } = project();
    assert.equal((await run("new", "e2e-runs/b", "--none", "")).status, 2);
    assert.equal((await run("new", "e2e-runs/b", "--none", "Only the server changed")).status, 0);
    const result = await report("e2e-runs/b");
    assert.deepEqual([result.status, result.verdict], [0, "not_required"]);
    assert.equal((await run("status")).status, 0);
  });

  test("without a usable ux block or outside e2e-runs it stops with exit code 2", async () => {
    for (const ux of [{ ...web, platforms: [] }, { ...web, platforms: ["desktop"] }, { ...web, rules: "none.md" }])
      assert.equal((await project(ux).run("status")).status, 2, JSON.stringify(ux));
    const { dir, run } = project(null);
    const { status, out } = await run("new", L);
    assert.equal(status, 2);
    assert.match(out, /has no "ux" block/);
    assert.ok(!existsSync(join(dir, L, "ux.json")));
    assert.equal((await project().run("new", "elsewhere/a")).status, 2);
  });

  test("the E2E hooks ignore a UI/UX result", async () => {
    const { dir, put, run, report } = project();
    put("specs/ISSUE-001.md", "status: in_review\n");
    await run("new", "e2e-runs/b", "--none", "Only the server changed");
    await report("e2e-runs/b");
    assert.equal(cleanup(dir), null);
    assert.equal(tickoff(dir), null);
    assert.equal(trigger(dir).decision, "block", "the E2E run is still requested");
  });
});

test("skill: frontmatter, references, links and ten heuristics", () => {
  const text = readFileSync(join(skill, "SKILL.md"), "utf8");
  assert.match(text, /^---\nname: ui-ux-quality\ndescription: \S.*\n---\n/);
  const links = [...text.matchAll(/\]\(([^)]+)\)/g)].map((m) => m[1]);
  for (const name of ["usability-heuristics", "accessibility", "visual-design", "mobile-ux", "web-ux"])
    assert.ok(links.includes(`references/${name}.md`), name);
  for (const link of links) assert.ok(existsSync(join(skill, link)), link);
  const sections = readFileSync(join(skill, "references/usability-heuristics.md"), "utf8").split(/^## /m).slice(1);
  assert.deepEqual(sections.map((s) => parseInt(s)), [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
  for (const s of sections) assert.match(s, /^- .*\?$/m, s);
});
