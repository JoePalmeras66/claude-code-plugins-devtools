// One acceptance run: select, execute, judge, report.
//
//   node run.mjs new <run> [--stations S01,S02 | --none "<why>"] [--issue ISSUE-n …]
//   node run.mjs exec <run> <command>                   a command of e2e/acceptance.json (up, check, down, …)
//   node run.mjs view <run> <image> ok|fail "<what the image shows>"
//   node run.mjs criterion <run> <ISSUE-n> <A1|T1> ok|fail|open "<proof>"
//   node run.mjs bug <run> --actual "<…>" --expected "<…>" [--station S01] [--cause <path>] [--evidence <image>]
//   node run.mjs report <run> [--aborted "<why>"]       exit code 0 only for accepted and not_required
//   node run.mjs status                                 exit code 0 only if a run accepts the current product state
import { spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { basename, join, resolve } from "node:path";
import { parseArgs } from "node:util";
import { config, CONFIG, criteria, forget, git, json, newlyDone, redactor, remember, save, state } from "./lib.mjs";

const fail = (message) => {
  console.error(message);
  process.exit(2);
};
const [command, folder, ...rest] = process.argv.slice(2);
if (!folder && command !== "status") fail("Usage: node run.mjs new|exec|view|criterion|bug|report <run> … | status");
const root = git(process.cwd(), ["rev-parse", "--show-toplevel"]).trim();
const cfg = config(root) ?? fail(`${CONFIG} is missing: this project has not set up acceptance tests (see SETUP.md)`);
const run = resolve(folder ?? ".");
const file = join(run, "run.json");
const shots = join(run, "screenshots");

const issueFile = (issue) => {
  const path = join(root, cfg.issues, `${issue}.md`);
  return /^ISSUE-\d+$/.test(issue) && existsSync(path) ? path : fail(`No issue file ${issue}`);
};

function create() {
  const { values } = parseArgs({ args: rest, options: { stations: { type: "string" }, none: { type: "string" }, issue: { type: "string", multiple: true } } });
  if (existsSync(file)) fail(`${run} already holds a run: use a new folder`);
  if (!cfg.stations.length) fail(`${CONFIG} names no stations`);
  const wanted = new Set();
  const add = (id) => {
    if (wanted.has(id)) return;
    const station = cfg.stations.find((s) => s.id === id) ?? fail(`Unknown station ${id}`);
    wanted.add(id);
    (station.needs ?? []).forEach(add);
  };
  if (!values.none) (values.stations?.split(",") ?? cfg.stations.map((s) => s.id)).forEach((id) => add(id.trim()));
  let issues = [];
  try {
    issues = newlyDone(root, cfg);
  } catch (e) {
    console.error(`Issues not determined: ${e.message}`);
  }
  // Named ones too: such as an issue merged into the base branch before its acceptance.
  const named = values.issue ?? [];
  named.forEach(issueFile);
  issues = [...new Set([...issues, ...named])].sort();
  mkdirSync(shots, { recursive: true });
  const stations = cfg.stations.map((s) => s.id).filter((id) => wanted.has(id));
  save(file, {
    commit: git(root, ["rev-parse", "--short", "HEAD"]).trim(), state: state(root, cfg), issues, stations,
    noneReason: values.none ?? null, started: new Date().toISOString(), commands: [], views: {}, criteria: {}, bugs: [],
  });
  console.log(`Stations: ${stations.join(", ") || "none"}\nIssues: ${issues.join(", ") || "none"}`);
}

function exec(data) {
  const [name] = rest;
  const line = cfg.commands[name] ?? fail(`${CONFIG} has no command "${name}"`);
  // Before `up` runs, so that a half started stack is stopped too.
  if (name === "up" && cfg.commands.down) remember(root, run, cfg.commands.down);
  const result = spawnSync(line, { cwd: root, shell: true, stdio: "inherit", env: { ...process.env, E2E_RUN: run } });
  const exit = result.status ?? 1;
  // Read again: the command itself may have taken long.
  data = json(file);
  data.commands.push({ name, exit, time: new Date().toISOString() });
  save(file, data);
  if (name === "down" && exit === 0) forget(run);
  console.log(`${name}: exit code ${exit}`);
  process.exitCode = exit;
}

function view(data) {
  const [image, verdict, ...words] = rest;
  const note = words.join(" ").trim();
  if (!image || !["ok", "fail"].includes(verdict) || note.length < 10) fail("Give ok or fail and one sentence on what the image shows");
  const name = basename(image).replace(/(\.png)?$/, ".png");
  if (!existsSync(join(shots, name))) fail(`No screenshot ${name} in ${shots}`);
  data.views[name] = { verdict, note };
  save(file, data);
}

function criterion(data) {
  const [issue, nr, verdict, ...words] = rest;
  const proof = words.join(" ").trim();
  if (!["ok", "fail", "open"].includes(verdict) || !proof) fail("Give ok, fail or open and the proof");
  // As with view: "ok" or "passt" names no proof.
  if (verdict === "ok" && proof.length < 10) fail("ok needs a proof: a screenshot, a passed check or a command with its exit code");
  const path = issueFile(issue);
  const box = criteria(readFileSync(path, "utf8")).find((c) => c.nr === nr) ?? fail(`${issue} has no criterion ${nr}`);
  (data.criteria[issue] ??= {})[nr] = { verdict, proof, text: box.text };
  if (!data.issues.includes(issue)) data.issues.push(issue);
  save(file, data);
}

function bug(data) {
  const option = { type: "string" };
  const { values } = parseArgs({ args: rest, options: { actual: option, expected: option, station: option, cause: option, evidence: option } });
  if (!values.actual || !values.expected) fail("--actual and --expected are required");
  // Noted again with more detail, it replaces the earlier note.
  data.bugs = [...data.bugs.filter((b) => b.station !== values.station || b.actual !== values.actual), values];
  save(file, data);
}

function report(data) {
  const { values } = parseArgs({ args: rest, options: { aborted: { type: "string" } } });
  const clean = redactor(root, run);
  const images = existsSync(shots) ? readdirSync(shots).filter((f) => f.endsWith(".png")).sort() : [];
  const up = data.commands.findLast((c) => c.name === "up");
  const aborted = values.aborted ?? (up && up.exit !== 0 ? `up ended with exit code ${up.exit}` : null);
  const reasons = [];
  for (const id of data.stations) {
    const required = cfg.stations.find((s) => s.id === id)?.shots ?? [];
    if (!required.length) reasons.push(`${id}: no required screenshot in ${CONFIG}`);
    reasons.push(...required.map((s) => `${id}-${s}.png`).filter((n) => !images.includes(n)).map((n) => `Missing screenshot ${n}`));
  }
  reasons.push(...images.filter((n) => !data.views[n]).map((n) => `Not judged: ${n}`));
  reasons.push(...images.filter((n) => data.views[n]?.verdict === "fail").map((n) => `Failed: ${n}: ${data.views[n].note}`));
  const check = data.commands.findLast((c) => c.name === "check");
  if (data.stations.length && cfg.commands.check && check?.exit !== 0)
    reasons.push(check ? `check ended with exit code ${check.exit}` : "check was not run");
  else if (check) {
    // A check from before the last change in the application proves nothing about the final state.
    const station = (image) => data.stations.filter((id) => image.startsWith(`${id}-`)).sort((a, b) => b.length - a.length)[0];
    const late = images.filter((n) => !cfg.stations.find((s) => s.id === station(n))?.afterCheck && statSync(join(shots, n)).mtimeMs > Date.parse(check.time));
    if (late.length) reasons.push(`check is older than ${late.join(", ")}: run it again`);
  }
  reasons.push(...data.bugs.map((b) => `Bug: ${b.actual}`));
  for (const [issue, proofs] of Object.entries(data.criteria))
    reasons.push(...Object.entries(proofs).filter(([, p]) => p.verdict === "fail").map(([nr]) => `${issue} ${nr} disproven`));
  if (!data.stations.length && !data.noneReason) reasons.push("No station ran and no reason was given");
  if (state(root, cfg) !== data.state) reasons.push("The product changed during the run");

  const verdict = aborted ? "aborted" : reasons.length ? "rejected" : data.stations.length ? "accepted" : "not_required";
  const out = join(root, "e2e-tests", basename(run));
  rmSync(out, { recursive: true, force: true });
  mkdirSync(out, { recursive: true });
  for (const name of images) copyFileSync(join(shots, name), join(out, name));
  const result = {
    verdict, commit: data.commit, state: data.state, issues: data.issues, stations: data.stations,
    reasons: [...(aborted ? [`Aborted: ${aborted}`] : []), ...reasons].map(clean),
    bugs: data.bugs.map((b) => Object.fromEntries(Object.entries(b).map(([k, v]) => [k, clean(v)]))),
    report: join("e2e-tests", basename(run), "RESULT.md").replaceAll("\\", "/"),
  };
  const list = (items) => items.map((i) => `- ${i}`).join("\n") || "- none";
  const text = [
    `# ${verdict}`, `Commit ${data.commit}. Stations: ${data.stations.join(", ") || `none (${data.noneReason})`}.`,
    "## Reasons", list(result.reasons),
    "## Screenshots", list(images.map((n) => `[${n}](${n}): ${data.views[n]?.verdict ?? "not judged"}. ${data.views[n]?.note ?? ""}`)),
    "## Criteria", list(Object.entries(data.criteria).flatMap(([i, p]) => Object.entries(p).map(([nr, c]) => `${i} ${nr} ${c.verdict}: ${c.proof}`))),
    "## Bugs to file", list(result.bugs.map((b) => `/software-factory:issue-creator ${b.actual}. Expected: ${b.expected}.${b.station ? ` Station: ${b.station}.` : ""}${b.cause ? ` Cause: ${b.cause}.` : ""}`)),
  ].join("\n\n");
  writeFileSync(join(out, "RESULT.md"), `${clean(text)}\n`);
  save(join(run, "result.json"), result);
  console.log(JSON.stringify(result, null, 2));
  process.exitCode = ["accepted", "not_required"].includes(verdict) ? 0 : 1;
}

// The merge gate of the factory's controller: is there an accepted run of exactly what would be merged?
function status() {
  const runs = join(root, "e2e-runs");
  const now = state(root, cfg);
  const results = (existsSync(runs) ? readdirSync(runs, { withFileTypes: true }) : [])
    .filter((e) => e.isDirectory() && existsSync(join(runs, e.name, "result.json")))
    .map((e) => ({ name: e.name, time: statSync(join(runs, e.name, "result.json")).mtimeMs, ...json(join(runs, e.name, "result.json")) }))
    .filter((r) => r.state === now)
    .sort((a, b) => a.time - b.time);
  // "Not required" must not cover up a run of the same product state.
  const last = results.findLast((r) => r.verdict !== "not_required") ?? results.at(-1);
  if (!last) console.log("No acceptance run of the current product state: missing or outdated");
  else console.log(JSON.stringify({ run: `e2e-runs/${last.name}`, verdict: last.verdict, reasons: last.reasons, issues: last.issues }, null, 2));
  process.exitCode = ["accepted", "not_required"].includes(last?.verdict) ? 0 : 1;
}

const commands = { exec, view, criterion, bug, report };
if (command === "status") status();
else if (command === "new") create();
else if (!commands[command]) fail(`Unknown command ${command}`);
else commands[command](json(file) ?? fail(`${run} holds no run: call "new" first`));
