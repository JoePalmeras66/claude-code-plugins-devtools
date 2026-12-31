// Shared by run.mjs and hook.mjs. Everything project-specific comes from <project>/e2e/acceptance.json.
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join, resolve } from "node:path";

export const CONFIG = "e2e/acceptance.json";
const DONE = ["in_review", "done"];

export const json = (path, fallback) => (existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : fallback);
export const save = (path, data) => writeFileSync(path, JSON.stringify(data, null, 2));
const sha = (text) => createHash("sha256").update(text).digest("hex").slice(0, 16);

export function git(dir, args, env = {}) {
  const result = spawnSync("git", args, { cwd: dir, encoding: "utf8", maxBuffer: 64 << 20, env: { ...process.env, ...env } });
  if (result.status !== 0) throw Error(`git ${args[0]}: ${(result.stderr || result.error?.message || "").trim()}`);
  return result.stdout;
}
const tryGit = (dir, ...args) => {
  try {
    return git(dir, args);
  } catch {
    return null;
  }
};

/** The project's settings, or null: a project without the file has not opted in. */
export function config(dir) {
  const own = json(join(dir, CONFIG), null);
  return own && { issues: "specs", ignore: ["*.md"], auto: false, commands: {}, stations: [], ...own };
}

/** The commit where the work left the base branch. */
export function base(dir, cfg) {
  const head = tryGit(dir, "symbolic-ref", "--short", "refs/remotes/origin/HEAD")?.trim().replace(/^origin\//, "");
  const names = cfg.baseBranch ? [cfg.baseBranch] : ["develop", head, "main", "master"].filter(Boolean);
  const branch = tryGit(dir, "rev-parse", "--abbrev-ref", "HEAD")?.trim();
  for (const name of names) {
    // On the base branch itself only its remote says what is new.
    const refs = branch === name ? [`origin/${name}`, name] : [name, `origin/${name}`];
    const ref = refs.find((r) => tryGit(dir, "rev-parse", "--verify", "--quiet", `${r}^{commit}`));
    if (ref) return git(dir, ["merge-base", "HEAD", ref]).trim();
  }
  throw Error(`No base branch found (${names.join(", ")}): set "baseBranch" in ${CONFIG}`);
}

const matches = (path, pattern) =>
  pattern.startsWith("*.") ? path.endsWith(pattern.slice(1)) : pattern.endsWith("/") ? path.startsWith(pattern) : path === pattern;

/** A hash of the product as it lies on disk. Issue files, run folders and ignored patterns do not count. */
export function state(dir, cfg) {
  const temp = mkdtempSync(join(tmpdir(), "sf-index-"));
  try {
    const index = join(temp, "index");
    const real = resolve(dir, git(dir, ["rev-parse", "--git-path", "index"]).trim());
    if (existsSync(real)) copyFileSync(real, index);
    const env = { GIT_INDEX_FILE: index };
    git(dir, ["add", "-A"], env);
    const skip = [`${cfg.issues}/`, "e2e-runs/", "e2e-tests/", ...cfg.ignore];
    const files = git(dir, ["ls-files", "-s", "-z"], env).split("\0").filter(Boolean);
    return sha(files.filter((line) => !skip.some((p) => matches(line.slice(line.indexOf("\t") + 1), p))).join("\n"));
  } finally {
    rmSync(temp, { recursive: true, force: true });
  }
}

const statusOf = (text) => /^status:[ \t]*(\S+)/m.exec(text ?? "")?.[1];

/** Issues that are in review or done here, and were not at the base. */
export function newlyDone(dir, cfg) {
  const from = base(dir, cfg);
  const folder = join(dir, cfg.issues);
  return (existsSync(folder) ? readdirSync(folder) : [])
    .filter((f) => /^ISSUE-\d+\.md$/.test(f))
    .filter((f) => DONE.includes(statusOf(readFileSync(join(folder, f), "utf8"))))
    .filter((f) => !DONE.includes(statusOf(tryGit(dir, "show", `${from}:${cfg.issues}/${f}`))))
    .map((f) => f.slice(0, -3))
    .sort();
}

const SECTIONS = [
  ["A", /^## +(Acceptance [Cc]riteria|Akzeptanzkriterien)\s*$/],
  ["T", /^## +Tests \/ (Verification|Verifikation)\s*$/],
];

/** The checkboxes of both sections: number (A1, T1, …), line index and text with its continuation lines. */
export function criteria(text) {
  const found = [];
  const count = { A: 0, T: 0 };
  let section, open, fence;
  text.split("\n").forEach((raw, line) => {
    const current = raw.replace(/\r$/, "");
    const mark = /^\s*(```|~~~)/.exec(current)?.[1];
    if (mark) fence = fence ? (fence === mark ? undefined : fence) : mark;
    if (!fence && /^#{1,2} /.test(current)) {
      section = SECTIONS.find(([, heading]) => heading.test(current))?.[0];
      open = undefined;
      return;
    }
    const box = !fence && section && /^\s*[-*+] \[([ xX])\] (.*)$/.exec(current);
    if (box) {
      open = { nr: `${section}${++count[section]}`, line, checked: box[1] !== " ", text: box[2].trim() };
      found.push(open);
    } else if (open && /^\s+\S/.test(current) && !/^\s*[-*+] /.test(current)) open.text += ` ${current.trim()}`;
    else open = undefined;
  });
  return found;
}

/** The issue with the proven boxes checked, and done if none is left open and none was disproven. */
export function tickOff(text, proofs = {}) {
  const lines = text.split("\n");
  const list = criteria(text);
  for (const c of list) {
    const proof = proofs[c.nr];
    if (c.checked || proof?.verdict !== "ok" || proof.text !== c.text) continue;
    lines[c.line] = lines[c.line].replace("[ ]", "[x]");
    c.checked = true;
  }
  const open = list.filter((c) => !c.checked).map((c) => c.nr);
  const failed = list.filter((c) => proofs[c.nr]?.verdict === "fail").map((c) => c.nr);
  let out = lines.join("\n");
  if (list.length && !open.length && !failed.length) out = out.replace(/^(status:[ \t]*)in_review(?=[ \t]*\r?$)/m, "$1done");
  return { text: out, total: list.length, open, failed, status: statusOf(out) };
}

// Commands that a hook runs later are remembered outside the repository: only a run that was started on this
// machine can be stopped by the hook, so a cloned repository cannot plant a command in it.
const registry = () => join(process.env.SOFTWARE_FACTORY_HOME ?? join(homedir(), ".claude", "software-factory"), "e2e");
const entryFile = (run) => join(registry(), `${sha(resolve(run))}.json`);

export function remember(project, run, down) {
  mkdirSync(registry(), { recursive: true });
  save(entryFile(run), { project: realpathSync(project), run: resolve(run), down });
}
export const forget = (run) => rmSync(entryFile(run), { force: true });
export function started(project) {
  if (!existsSync(registry())) return [];
  const here = realpathSync(project);
  return readdirSync(registry()).map((f) => json(join(registry(), f))).filter((e) => e.project === here);
}

/** Replaces the credentials found in the project's and the run's env files. */
export function redactor(...folders) {
  const values = folders
    .filter((f) => existsSync(f))
    .flatMap((f) => readdirSync(f).filter((n) => /(^\.env|\.env$)/.test(n) && !n.endsWith(".example")).map((n) => join(f, n)))
    .flatMap((f) => readFileSync(f, "utf8").split(/\r?\n/))
    .map((l) => /^([A-Za-z_]\w*)=(.*)$/.exec(l))
    .filter(Boolean)
    .filter((m) => /(PASSWORD|SECRET|KEY|TOKEN)$/i.test(m[1]))
    .map((m) => m[2].trim().replace(/^(["'])(.*)\1$/, "$2"))
    .filter((v) => v.length >= 8)
    .sort((a, b) => b.length - a.length);
  return (text) => values.reduce((t, v) => t.replaceAll(v, "***"), String(text));
}
