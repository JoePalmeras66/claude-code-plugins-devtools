// The three Stop hooks of hooks/hooks.json: trigger, cleanup, tickoff. All do nothing without e2e/acceptance.json,
// and none blocks because of an own error.
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { basename, join } from "node:path";
import { pathToFileURL } from "node:url";
import { config, forget, json, newlyDone, save, started, state, tickOff } from "./lib.mjs";

const runFolders = (dir) => (existsSync(join(dir, "e2e-runs")) ? readdirSync(join(dir, "e2e-runs"), { withFileTypes: true }) : [])
  .filter((e) => e.isDirectory())
  .map((e) => join(dir, "e2e-runs", e.name))
  .sort();

/** Asks for a run, at most once per product state and issue: otherwise the hook would loop. */
export function trigger(dir, env = process.env) {
  const cfg = config(dir);
  if (!cfg?.auto || env.SOFTWARE_FACTORY_E2E_AUTO === "0") return null;
  const issues = newlyDone(dir, cfg);
  if (!issues.length) return null;
  // A started stack without a verdict belongs to a run in progress.
  if (started(dir).some((e) => existsSync(e.run) && !existsSync(join(e.run, "result.json")))) return null;
  const now = state(dir, cfg);
  const file = join(dir, "e2e-runs", "requests.json");
  const requests = json(file, []);
  const results = runFolders(dir).map((r) => json(join(r, "result.json"), null)).filter(Boolean);
  const named = new Set([...requests, ...results].filter((r) => r.state === now).flatMap((r) => r.issues));
  if (issues.every((i) => named.has(i))) return null;
  mkdirSync(join(dir, "e2e-runs"), { recursive: true });
  save(file, [...requests, { state: now, issues, time: new Date().toISOString() }]);
  return {
    decision: "block",
    reason:
      `${issues.join(", ")} newly reached in_review or done and has no acceptance result for the current product state. ` +
      "Run the skill software-factory:e2e-acceptance-tests as an automatic run. This request comes once per state and issue; SOFTWARE_FACTORY_E2E_AUTO=0 turns it off.",
  };
}

/** Stops the stack of every run with a verdict that was started on this machine. */
export function cleanup(dir) {
  const messages = [];
  for (const { run, down } of started(dir)) {
    if (!existsSync(join(run, "result.json"))) continue;
    const result = spawnSync(down, { cwd: dir, shell: true, encoding: "utf8", env: { ...process.env, E2E_RUN: run } });
    if (result.status === 0) forget(run);
    messages.push(`E2E run ${basename(run)}: ${result.status === 0 ? "cleaned up" : `cleanup failed: ${(result.stderr || result.stdout || "").trim().slice(-300)}`}`);
  }
  return messages.length ? { systemMessage: messages.join("\n") } : null;
}

/** Ticks the proven criteria of accepted runs whose product state is still the current one. */
export function tickoff(dir) {
  const cfg = config(dir);
  if (!cfg) return null;
  const messages = [];
  let now;
  for (const run of runFolders(dir)) {
    const result = json(join(run, "result.json"), null);
    const marker = join(run, "ticked.json");
    if (!result || existsSync(marker) || !["accepted", "not_required"].includes(result.verdict)) continue;
    if (result.state !== (now ??= state(dir, cfg))) continue;
    const proofs = json(join(run, "run.json"), {}).criteria ?? {};
    const done = [];
    for (const issue of result.issues) {
      const file = join(dir, cfg.issues, `${issue}.md`);
      if (!existsSync(file)) continue;
      // Strict and with the BOM kept: what is written back must be what was read.
      const before = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(readFileSync(file));
      const { text, total, open, failed, status } = tickOff(before, proofs[issue]);
      if (text !== before) writeFileSync(file, text);
      done.push(`${issue}: ${total - open.length} of ${total} checked, open: ${open.join(", ") || "none"}${failed.length ? `, failed: ${failed.join(", ")}` : ""}, status ${status}`);
    }
    save(marker, { time: new Date().toISOString(), issues: done });
    messages.push(...done);
  }
  return messages.length ? { systemMessage: messages.join("\n") } : null;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  const name = process.argv[2];
  try {
    const output = { trigger, cleanup, tickoff }[name]?.(process.env.CLAUDE_PROJECT_DIR ?? process.cwd());
    if (output) console.log(JSON.stringify(output));
  } catch (e) {
    console.log(JSON.stringify({ systemMessage: `E2E acceptance hook ${name}: ${e.message}` }));
  }
}
