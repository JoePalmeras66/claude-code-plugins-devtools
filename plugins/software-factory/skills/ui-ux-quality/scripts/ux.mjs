// One UI/UX review: execute the project's checks, collect findings, compute the verdict.
//
//   node ux.mjs new <run> [--none "<why>"]              <run>: the folder of an E2E run, or a new one with --none
//   node ux.mjs exec <run> accessibility|performance|design
//   node ux.mjs heuristic <run> <1-10> ok|weak "<what the screenshot shows>" --evidence <image>
//   node ux.mjs finding <run> --category <category> --observation "<…>" --suggestion "<…>" --file <path[:line]> [--evidence <image|command>]
//   node ux.mjs report <run>                            exit code 0 only for passed and not_required
//   node ux.mjs status                                  exit code 0 only if the current product state is released
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readdirSync, writeFileSync } from "node:fs";
import { basename, dirname, join, resolve } from "node:path";
import { parseArgs } from "node:util";
import { config, CONFIG, git, json, redactor, save, state } from "../../e2e-acceptance-tests/scripts/lib.mjs";

const REQUIRED = { web: ["accessibility", "performance", "design"], mobile: ["accessibility", "design"] };
const EFFECT = {
  accessibility: "blocking", inoperable: "blocking", design: "blocking", performance: "blocking",
  heuristic: "review", aesthetic: "recommendation",
};
const RELEASED = ["passed", "not_required"];
// Not result.json: the E2E hooks read that one.
const RESULT = "ux.json";

const fail = (message) => {
  console.error(message);
  process.exit(2);
};
const [command, ...words] = process.argv.slice(2);
const root = git(process.cwd(), ["rev-parse", "--show-toplevel"]).trim();
const cfg = config(root);
const ux = cfg?.ux ?? fail(`${CONFIG} has no "ux" block: this project has not set up the UI/UX review (see SETUP.md)`);
if (!Array.isArray(ux.platforms) || !ux.platforms.length || ux.platforms.some((p) => !Object.hasOwn(REQUIRED, p)))
  fail(`"ux.platforms" in ${CONFIG} must name ${Object.keys(REQUIRED).join(" and/or ")}`);
if (!ux.rules || !existsSync(join(root, ux.rules))) fail(`"ux.rules" in ${CONFIG} must name the file with the project's UX rules`);
const required = [...new Set(ux.platforms.flatMap((p) => REQUIRED[p]))];

const runs = join(root, "e2e-runs");
let run, file;
function open(folder) {
  if (!folder) fail("Usage: node ux.mjs new|exec|heuristic|finding|report <run> … | status");
  run = resolve(root, folder);
  // Anywhere else the result would count as a change of the product.
  if (dirname(run) !== resolve(runs)) fail("The run folder must lie directly in e2e-runs/");
  file = join(run, RESULT);
}
const load = () => json(file, null) ?? fail(`${run} holds no UI/UX review: call "new" first`);
/** A change after the report takes the verdict back. */
const store = (data) => save(file, { ...data, verdict: null });
const screenshots = () => {
  const folder = join(run, "screenshots");
  return existsSync(folder) ? readdirSync(folder).filter((f) => f.endsWith(".png")).sort() : [];
};
const image = (name) => {
  const png = basename(name ?? "").replace(/(\.png)?$/, ".png");
  return screenshots().includes(png) ? png : null;
};
const options = (args, names) =>
  parseArgs({ args, allowPositionals: true, options: Object.fromEntries(names.map((n) => [n, { type: "string" }])) });

function create(args) {
  const { values } = options(args, ["none"]);
  if (values.none !== undefined && values.none.trim().length < 10) fail("--none needs the reason why the user interface is unchanged");
  if (existsSync(file)) fail(`${run} already holds a UI/UX review: use a new run`);
  mkdirSync(run, { recursive: true });
  store({
    commit: git(root, ["rev-parse", "--short", "HEAD"]).trim(), state: state(root, cfg), noneReason: values.none?.trim() ?? null,
    commands: [], heuristics: {}, findings: [],
  });
  console.log(values.none ? "No review required" : `Commands: ${required.join(", ")}\nScreenshots: ${screenshots().join(", ") || "none"}`);
}

function exec([name]) {
  if (!Object.hasOwn(ux.commands ?? {}, name)) fail(`"ux.commands" in ${CONFIG} has no command "${name}"`);
  load();
  const result = spawnSync(ux.commands[name], { cwd: root, shell: true, stdio: "inherit", env: { ...process.env, E2E_RUN: run } });
  const exit = result.status ?? 1;
  // Read again: the command itself may have taken long.
  const data = load();
  data.commands.push({ name, exit, time: new Date().toISOString() });
  store(data);
  console.log(`${name}: exit code ${exit}`);
  process.exitCode = exit;
}

function heuristic(args) {
  const { values, positionals: [nr, verdict, ...rest] } = options(args, ["evidence"]);
  const note = rest.join(" ").trim();
  if (!/^([1-9]|10)$/.test(nr ?? "") || !["ok", "weak"].includes(verdict) || note.length < 10)
    fail("Give the number 1-10, ok or weak, and one sentence on what the screenshot shows");
  const evidence = image(values.evidence) ?? fail("--evidence must name a screenshot of this run");
  const data = load();
  data.heuristics[nr] = { verdict, note, evidence };
  store(data);
}

function finding(args) {
  const { values } = options(args, ["category", "observation", "suggestion", "file", "evidence"]);
  for (const name of ["category", "observation", "suggestion", "file"]) if (!values[name]?.trim()) fail(`--${name} is required`);
  if (!Object.hasOwn(EFFECT, values.category)) fail(`--category must be one of ${Object.keys(EFFECT).join(", ")}`);
  if (!existsSync(resolve(root, values.file.replace(/(:\d+)+$/, "")))) fail(`No file ${values.file}`);
  const data = load();
  const ran = [...data.commands, ...(json(join(run, "run.json"), {}).commands ?? [])].some((c) => c.name === values.evidence);
  const evidence = image(values.evidence) ?? (ran ? values.evidence : null);
  if (values.evidence && !evidence) fail("--evidence must name a screenshot of this run or a command that ran");
  // Only what is proven may block.
  if (EFFECT[values.category] === "blocking" && !evidence) fail(`${values.category} blocks the merge and needs --evidence`);
  const same = (f) => f.category === values.category && f.observation === values.observation;
  data.findings = [...data.findings.filter((f) => !same(f)), { ...values, ...(evidence && { evidence }) }];
  store(data);
}

function report() {
  const data = load();
  const reasons = [];
  const now = state(root, cfg);
  if (now !== data.state) reasons.push("The product changed during the review");
  if (!data.noneReason) {
    for (const name of required) {
      const last = data.commands.findLast((c) => c.name === name);
      if (!ux.commands?.[name]) reasons.push(`${name}: no command in ${CONFIG}`);
      else if (!last) reasons.push(`${name}: command was not run`);
      else if (last.exit !== 0) reasons.push(`${name}: "${ux.commands[name]}" ended with exit code ${last.exit}`);
    }
    const e2e = json(join(run, "run.json"), null);
    if (!screenshots().length) reasons.push("No screenshots of an E2E run");
    else if (e2e?.state !== data.state) reasons.push("The screenshots show another product state");
    const missing = Array.from({ length: 10 }, (_, i) => String(i + 1)).filter((nr) => !data.heuristics[nr]);
    if (missing.length) reasons.push(`Heuristics not assessed: ${missing.join(", ")}`);
  }
  const of = (effect) => data.findings.filter((f) => EFFECT[f.category] === effect);
  reasons.push(...of("blocking").map((f) => `${f.category}: ${f.observation} (${f.file})`));

  const clean = redactor(root, run);
  const verdict = reasons.length ? "rejected" : data.noneReason ? "not_required" : "passed";
  const weak = Object.entries(data.heuristics).filter(([, h]) => h.verdict === "weak").map(([nr, h]) => `Heuristic ${nr}: ${h.note} (${h.evidence})`);
  const line = (f) => `${f.category}: ${f.observation}. Suggestion: ${f.suggestion}. File: ${f.file}${f.evidence ? `. Evidence: ${f.evidence}` : ""}`;
  const result = {
    verdict, commit: data.commit, state: data.state, reasons: reasons.map(clean),
    review: [...weak, ...of("review").map(line)].map(clean), recommendations: of("recommendation").map(line).map(clean),
  };
  const list = (items) => items.map((i) => `- ${i}`).join("\n") || "- none";
  const text = [
    `# ${verdict}`, `Commit ${data.commit}. Product state ${data.state}.${data.noneReason ? ` Not required: ${data.noneReason}` : ""}`,
    "## Reasons", list(reasons),
    "## Blocking", list(of("blocking").map(line)),
    "## Review required", list(result.review),
    "## Recommendation", list(result.recommendations),
    "## Commands", list(data.commands.map((c) => `${c.name}: exit code ${c.exit}`)),
    "## Heuristics", list(Object.entries(data.heuristics).map(([nr, h]) => `${nr} ${h.verdict}: ${h.note} (${h.evidence})`)),
  ].join("\n\n");
  writeFileSync(join(run, "UX.md"), `${clean(text)}\n`);
  save(file, { ...data, ...result, finished: new Date().toISOString() });
  console.log(JSON.stringify(result, null, 2));
  process.exitCode = RELEASED.includes(verdict) ? 0 : 1;
}

function status() {
  const now = state(root, cfg);
  const results = (existsSync(runs) ? readdirSync(runs) : [])
    .map((name) => ({ name, ...json(join(runs, name, RESULT), {}) }))
    .filter((r) => r.verdict && r.state === now)
    .sort((a, b) => a.finished.localeCompare(b.finished));
  // "Not required" must not cover up a review of the same product state.
  const last = results.findLast((r) => r.verdict !== "not_required") ?? results.at(-1);
  if (!last) console.log("No UI/UX review of the current product state: missing or outdated");
  else console.log(JSON.stringify({ run: `e2e-runs/${last.name}`, verdict: last.verdict, reasons: last.reasons, review: last.review }, null, 2));
  process.exitCode = RELEASED.includes(last?.verdict) ? 0 : 1;
}

const commands = { new: create, exec, heuristic, finding, report };
if (command === "status") status();
else {
  if (!Object.hasOwn(commands, command ?? "")) fail(`Unknown command ${command}`);
  const [folder, ...rest] = words;
  open(folder);
  commands[command](rest);
}
