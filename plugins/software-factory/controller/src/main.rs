//! `factory`: the command line of the software factory's controller.
use factory::clock::{Clock, SystemClock};
use factory::config::{self, Config};
use factory::engine::Engine;
use factory::quota::{self, RateInfo};
use factory::release::{self, Options, State};
use factory::service::Exit;
use factory::store::{Command, Exec, IssueRecord, Store};
use factory::util::{err, rfc3339, run, uuid_v4, Result};
use factory::vcs::GhForge;
use factory::worker::{HeadlessClaude, SessionMode, Worker, WorkerHooks, WorkerRequest, WorkerStatus, PAID_ENV};
use serde_json::{json, Value};
use std::fs::OpenOptions;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

const USAGE: &str = "factory – controller of the software-factory plugin

Usage: factory [--project <dir>] <command>

  init                     write factory.toml with the defaults
  start [--once] [--max-issues <n>]
                           run the loop in the foreground: plan, implement, verify, merge, next issue
                           --once: end when nothing is left to do
  status [--json]          issues, usage limits, service
  blocked                  issues that need a person, with the decision that is needed
  answer <issue> <text>    give that decision; the issue goes on in the stage it stopped in
  retry <issue>            try a failed or waiting issue again
  pause | resume [--now]   stop starting stages | go on (--now: also try the model before a known reset time)
  stop [--graceful]        end the service (--graceful: let the running stages finish)
  release [--no-wait] [--no-merge]
                           release pull request develop → master, GitHub CI, release gate, merge, sync
  doctor [--live]          check the environment (--live: one tiny real Claude Code session and its resume)
  version";

struct Args {
    project: Option<PathBuf>,
    command: String,
    rest: Vec<String>,
}

impl Args {
    fn flag(&self, name: &str) -> bool {
        self.rest.iter().any(|a| a == name)
    }
    fn value(&self, name: &str) -> Option<&str> {
        self.rest.iter().position(|a| a == name).and_then(|i| self.rest.get(i + 1)).map(String::as_str)
    }
    fn words(&self) -> Vec<&str> {
        self.rest.iter().filter(|a| !a.starts_with("--")).map(String::as_str).collect()
    }
}

fn parse(mut raw: Vec<String>) -> Args {
    let mut project = None;
    if let Some(i) = raw.iter().position(|a| a == "--project") {
        if i + 1 < raw.len() {
            project = Some(PathBuf::from(raw.remove(i + 1)));
        }
        raw.remove(i);
    }
    let command = if raw.is_empty() { String::new() } else { raw.remove(0) };
    Args { project, command, rest: raw }
}

fn project_root(args: &Args) -> Result<PathBuf> {
    let start = match &args.project {
        Some(dir) => dir.clone(),
        None => std::env::var_os("FACTORY_PROJECT").map(PathBuf::from).unwrap_or(std::env::current_dir()?),
    };
    let top = run(&start, "git", &["rev-parse", "--show-toplevel"])?;
    if !top.ok() {
        return err(format!("{} is not inside a git repository", start.display()));
    }
    Ok(PathBuf::from(top.stdout.trim()))
}

fn is_plugin(dir: &Path) -> bool {
    std::fs::read_to_string(dir.join(".claude-plugin/plugin.json")).map(|t| t.contains("\"software-factory\"")).unwrap_or(false)
}

/// The folder of the software-factory plugin: its scripts are the acceptance and UI/UX gates.
fn plugin_root(cfg: &Config) -> Option<PathBuf> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if !cfg.plugin.dir.is_empty() {
        candidates.push(PathBuf::from(&cfg.plugin.dir));
    }
    if let Some(dir) = std::env::var_os("CLAUDE_PLUGIN_ROOT") {
        candidates.push(PathBuf::from(dir));
    }
    if let Ok(exe) = std::env::current_exe() {
        candidates.extend(exe.ancestors().skip(1).take(5).map(Path::to_path_buf));
    }
    // Where the controller was built from.
    candidates.push(Path::new(env!("CARGO_MANIFEST_DIR")).parent().map(Path::to_path_buf).unwrap_or_default());
    if let Some(home) = std::env::var_os("USERPROFILE").or_else(|| std::env::var_os("HOME")) {
        let plugins = PathBuf::from(home).join(".claude/plugins");
        let mut level = vec![plugins];
        for _ in 0..4 {
            let mut next = Vec::new();
            for dir in &level {
                for entry in std::fs::read_dir(dir).into_iter().flatten().flatten().filter(|e| e.path().is_dir()) {
                    next.push(entry.path());
                }
            }
            candidates.extend(next.iter().filter(|p| p.to_string_lossy().contains("software-factory")).cloned());
            level = next;
        }
    }
    candidates.into_iter().find(|dir| is_plugin(dir))
}

fn service_runs(store: &Store) -> bool {
    match OpenOptions::new().create(true).write(true).truncate(false).open(store.lock_file()) {
        Ok(file) => match file.try_lock() {
            Ok(()) => {
                let _ = file.unlock();
                false
            }
            Err(_) => true,
        },
        Err(_) => false,
    }
}

fn span(seconds: i64) -> String {
    let s = seconds.max(0);
    if s >= 86_400 {
        format!("{} d {} h", s / 86_400, s % 86_400 / 3600)
    } else if s >= 3600 {
        format!("{} h {} min", s / 3600, s % 3600 / 60)
    } else {
        format!("{} min", (s + 59) / 60)
    }
}

fn note(record: &IssueRecord, now: i64) -> String {
    if let Some(b) = &record.blocker {
        return b.problem.lines().next().unwrap_or("").chars().take(90).collect();
    }
    if let Some(w) = &record.wait {
        let what = if w.limit.is_empty() { w.reason.lines().next().unwrap_or("").chars().take(70).collect::<String>() } else { format!("{} limit", w.limit) };
        return if w.until > now { format!("{what}; goes on {} (in {})", rfc3339(w.until), span(w.until - now)) } else { what };
    }
    if record.pr_number > 0 {
        return format!("pull request #{}", record.pr_number);
    }
    String::new()
}

fn status(root: &Path, cfg: &Config, as_json: bool) -> Result<i32> {
    let store = Store::open(root)?;
    let now = SystemClock.now();
    let (issues, quota_state, service) = (store.load_issues()?, store.quota()?, store.service()?);
    let running = service_runs(&store);
    let mode = quota::mode(&quota_state, &cfg.quota, now);
    if as_json {
        let list: Vec<Value> = issues
            .values()
            .map(|r| json!({ "id": r.id, "title": r.title, "phase": r.phase.name(), "execution_status": r.exec.name(), "priority": r.priority, "depends_on": r.depends_on, "wait": r.wait, "blocker": r.blocker, "fix_attempts": r.fix_attempts, "pull_request": r.pr_number, "pull_request_url": r.pr_url, "branch": r.branch, "worktree": r.worktree, "session": r.session, "verified": !r.verified_fp.is_empty(), "updated": rfc3339(r.updated_at) }))
            .collect();
        let until = match mode {
            quota::Mode::Exhausted { until } | quota::Mode::Auth { until } => Some(rfc3339(until)),
            _ => None,
        };
        println!("{}", serde_json::to_string_pretty(&json!({ "service": { "running": running, "pid": service.pid, "paused": service.paused, "pause_reason": service.pause_reason, "heartbeat": rfc3339(service.heartbeat) }, "quota": { "mode": mode.name(), "resume_at": until, "windows": quota_state.windows, "limits_reached": quota_state.exhausted }, "issues": list }))?);
        return Ok(0);
    }
    println!("Service: {}{}", if running { format!("running (pid {})", service.pid) } else { "not running".into() }, if service.paused { format!(" · paused: {}", service.pause_reason) } else { String::new() });
    let windows: Vec<String> = quota_state.windows.iter().filter(|(_, w)| w.resets_at > now).map(|(name, w)| format!("{name} {:.0} % (resets in {})", w.utilization * 100.0, span(w.resets_at - now))).collect();
    let until = match mode {
        quota::Mode::Exhausted { until } | quota::Mode::Auth { until } => format!(" until {} (in {})", rfc3339(until), span(until - now)),
        _ => String::new(),
    };
    println!("Usage:   {}{until}{}", mode.name(), if windows.is_empty() { String::new() } else { format!(" · {}", windows.join(", ")) });
    if issues.is_empty() {
        // Only the service reads issue files into its state; before its first run there is nothing stored yet.
        let files = factory::spec::issue_files(&root.join(&cfg.project.spec_dir)).len();
        match files {
            0 => println!("Issues:  none in {}/", cfg.project.spec_dir),
            n => println!("Issues:  {n} issue file(s) in {}/, not read yet: `factory start` picks them up", cfg.project.spec_dir),
        }
        return Ok(0);
    }
    println!();
    for r in issues.values() {
        let title: String = r.title.chars().take(38).collect();
        println!("{:<11} {:<13} {:<24} {:<38} {}", r.id, r.phase.name(), r.exec.name(), title, note(r, now));
    }
    let count = |f: &dyn Fn(&IssueRecord) -> bool| issues.values().filter(|r| f(r)).count();
    println!("\n{} done · {} in work · {} open · {} need a person", count(&|r| r.is_done()), count(&|r| !r.is_done() && !r.needs_person() && r.phase != factory::store::Phase::Open), count(&|r| r.phase == factory::store::Phase::Open && !r.needs_person()), count(&|r| r.needs_person()));
    Ok(0)
}

fn blocked(root: &Path) -> Result<i32> {
    let store = Store::open(root)?;
    let issues = store.load_issues()?;
    let list: Vec<&IssueRecord> = issues.values().filter(|r| r.needs_person()).collect();
    if list.is_empty() {
        println!("No issue needs a person.");
        return Ok(0);
    }
    for r in list {
        let b = r.blocker.clone().unwrap_or_default();
        println!("{} – {}\n  stage: {} ({})\n  problem: {}", r.id, r.title, r.phase.name(), if r.exec == Exec::Failed { "failed" } else { "decision needed" }, b.problem.replace('\n', "\n    "));
        for e in &b.explored {
            println!("  examined: {e}");
        }
        println!("  needed: {}\n  → factory answer {} \"<decision>\"   (or: factory retry {})\n", b.needed, r.id, r.id);
    }
    Ok(0)
}

fn send(root: &Path, command: Command, done: &str) -> Result<i32> {
    let store = Store::open(root)?;
    store.push(&command)?;
    println!("{done}{}", if service_runs(&store) { "" } else { " (the service is not running; it is applied at the next `factory start`)" });
    Ok(0)
}

fn start(root: &Path, mut cfg: Config, args: &Args) -> Result<i32> {
    if args.flag("--once") {
        cfg.factory.stop_when_queue_empty = true;
    }
    if let Some(n) = args.value("--max-issues") {
        cfg.execution.max_issues = n.parse().map_err(|_| format!("--max-issues: \"{n}\" is not a number"))?;
    }
    for tool in ["git", &cfg.claude.command] {
        if !run(root, tool, &["--version"]).map(|o| o.ok()).unwrap_or(false) {
            return err(format!("`{tool}` cannot be started; run `factory doctor`"));
        }
    }
    let present: Vec<&str> = PAID_ENV.iter().copied().filter(|name| std::env::var_os(name).is_some()).collect();
    if !present.is_empty() {
        println!("Note: {} set in this environment and not passed to the workers: they run on the subscription only.", present.join(", "));
    }
    let plugin = plugin_root(&cfg);
    let worker = HeadlessClaude { config: cfg.claude.clone(), plugin_dir: (!cfg.plugin.dir.is_empty()).then(|| PathBuf::from(&cfg.plugin.dir)) };
    let engine = Arc::new(Engine::open(root, cfg, Arc::new(SystemClock), Arc::new(worker), Arc::new(GhForge), plugin)?);
    println!("Software factory for {} – end it with `factory stop`.", root.display());
    let exit = engine.run(&|_| false)?;
    println!("{}", match exit {
        Exit::Stopped => "Stopped. `factory start` continues where it was.",
        Exit::QueueEmpty => "Nothing left to do. `factory blocked` shows what needs a person.",
        Exit::Budget => "The number of issues for this start is delivered.",
        Exit::Halted => "Halted.",
    });
    Ok(0)
}

struct ProbeHooks(Mutex<Vec<RateInfo>>);
impl WorkerHooks for ProbeHooks {
    fn spawned(&self, _: u32) {}
    fn exited(&self, _: u32) {}
    fn rate(&self, info: &RateInfo) {
        self.0.lock().unwrap().push(info.clone());
    }
    fn cancelled(&self) -> bool {
        false
    }
}

fn doctor(root: &Path, args: &Args) -> Result<i32> {
    let mut failed = false;
    let mut line = |state: &str, text: String| {
        failed |= state == "FAIL";
        println!("{state:<4} {text}");
    };
    let version = |tool: &str| run(root, tool, &["--version"]).ok().filter(|o| o.ok()).map(|o| o.stdout.lines().next().unwrap_or("").trim().to_string());
    match version("git") {
        Some(v) => line("ok", v),
        None => line("FAIL", "git cannot be started".into()),
    }
    let cfg = match Config::load(root) {
        Ok(cfg) => {
            line("ok", format!("{}: valid ({})", config::FILE, if root.join(config::FILE).exists() { "from file" } else { "defaults, no file" }));
            cfg
        }
        Err(e) => {
            line("FAIL", e.to_string());
            Config::default()
        }
    };
    for branch in [&cfg.project.integration_branch, &cfg.project.release_branch] {
        let reference = format!("{}/{branch}", cfg.project.remote);
        if factory::vcs::exists(root, &reference) {
            line("ok", format!("branch {reference}"));
        } else {
            line(if branch == &cfg.project.integration_branch { "FAIL" } else { "warn" }, format!("branch {reference} is not known locally (git fetch?)"));
        }
    }
    let specs = factory::spec::issue_files(&root.join(&cfg.project.spec_dir));
    line(if specs.is_empty() { "warn" } else { "ok" }, format!("{} issue file(s) in {}/", specs.len(), cfg.project.spec_dir));
    match version("gh") {
        Some(v) => {
            line("ok", v);
            let auth = run(root, "gh", &["auth", "status"]).map(|o| o.ok()).unwrap_or(false);
            line(if auth { "ok" } else { "FAIL" }, if auth { "gh is signed in".into() } else { "gh is not signed in: run `gh auth login`".into() });
        }
        None => line("FAIL", "gh (GitHub CLI) cannot be started: pull requests cannot be created or merged".into()),
    }
    match version(&cfg.claude.command) {
        Some(v) => line("ok", format!("Claude Code {v} (interface verified with 2.1.358)")),
        None => line("FAIL", format!("`{}` cannot be started", cfg.claude.command)),
    }
    match version("node") {
        Some(v) => line("ok", format!("node {v}")),
        None => line("warn", "node cannot be started: the plugin's end-to-end and UI/UX gates cannot run".into()),
    }
    match plugin_root(&cfg) {
        Some(dir) => line("ok", format!("plugin software-factory at {}", dir.display())),
        None => line("warn", "the plugin folder was not found: set plugin.dir in factory.toml (needed for projects with e2e/acceptance.json)".into()),
    }
    let present: Vec<&str> = PAID_ENV.iter().copied().filter(|name| std::env::var_os(name).is_some()).collect();
    if !present.is_empty() {
        line("ok", format!("{} set here; not passed to workers (subscription only)", present.join(", ")));
    }
    match Store::open(root) {
        Ok(store) => line("ok", format!("state in {}", store.root.display())),
        Err(e) => line("FAIL", format!("state folder: {e}")),
    }
    if args.flag("--live") {
        let dir = std::env::temp_dir().join(format!("factory-doctor-{}", uuid_v4()));
        std::fs::create_dir_all(&dir)?;
        let mut claude = cfg.claude.clone();
        claude.model = args.value("--model").unwrap_or("haiku").to_string();
        claude.phase_timeout_minutes = 5;
        let worker = HeadlessClaude { config: claude, plugin_dir: None };
        let hooks = ProbeHooks(Mutex::new(Vec::new()));
        let id = uuid_v4();
        let request = |session: SessionMode, prompt: &str| WorkerRequest { issue: "doctor".into(), role: "probe".into(), cwd: dir.clone(), prompt: prompt.into(), schema: factory::prompts::schema("probe"), session, log: dir.join("probe.jsonl") };
        let first = worker.run(&request(SessionMode::Fresh(id.clone()), "Use no tool. Answer with status \"done\" and summary \"OK\"."), &hooks);
        match &first.status {
            WorkerStatus::Completed(answer) => line("ok", format!("live: headless session on the subscription, structured answer {answer}")),
            WorkerStatus::Quota { limit, resets_at } => line("ok", format!("live: the client reports the {limit} limit{} – detected as a pause", resets_at.map(|t| format!(", reset {}", rfc3339(t))).unwrap_or_default())),
            other => line("FAIL", format!("live: {other:?}")),
        }
        let rates = hooks.0.lock().unwrap().clone();
        match rates.last() {
            Some(info) => line("ok", format!("live: usage report with reset time ({}, resets {}, {} window(s))", info.limit, rfc3339(info.resets_at), info.windows.len())),
            None => line("warn", "live: the client sent no usage report; limits are then detected from its error message only".into()),
        }
        if matches!(first.status, WorkerStatus::Completed(_)) {
            let again = worker.run(&request(SessionMode::Resume(id), "Answer again with status \"done\" and summary \"RESUMED\"."), &hooks);
            line(if matches!(again.status, WorkerStatus::Completed(_)) { "ok" } else { "FAIL" }, format!("live: resume of the stored session → {:?}", again.status));
            let missing = worker.run(&request(SessionMode::Resume(uuid_v4()), "x"), &hooks);
            line(if missing.status == WorkerStatus::SessionMissing { "ok" } else { "FAIL" }, format!("live: a lost session is recognised → {:?}", missing.status));
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
    Ok(if failed { 1 } else { 0 })
}

fn cli(raw: Vec<String>) -> Result<i32> {
    let args = parse(raw);
    match args.command.as_str() {
        "" | "help" | "--help" | "-h" => {
            println!("{USAGE}");
            return Ok(0);
        }
        "version" | "--version" => {
            println!("factory {}", env!("CARGO_PKG_VERSION"));
            return Ok(0);
        }
        _ => {}
    }
    let root = project_root(&args)?;
    let words = args.words();
    match args.command.as_str() {
        "init" => {
            let file = root.join(config::FILE);
            if file.exists() {
                println!("{} exists and stays as it is.", file.display());
            } else {
                std::fs::write(&file, config::TEMPLATE)?;
                println!("Wrote {}.", file.display());
            }
            println!("Next: `factory doctor`, then `factory start`.");
            Ok(0)
        }
        "doctor" => doctor(&root, &args),
        "start" => start(&root, Config::load(&root)?, &args),
        "status" => status(&root, &Config::load(&root)?, args.flag("--json")),
        "blocked" => blocked(&root),
        "pause" => send(&root, Command::Pause, "Pausing: running stages finish, none is started."),
        "resume" => send(&root, if args.flag("--now") { Command::Probe } else { Command::Resume }, "Resuming."),
        "stop" => {
            let graceful = args.flag("--graceful");
            let store = Store::open(&root)?;
            if !service_runs(&store) {
                println!("The service is not running.");
                return Ok(0);
            }
            store.push(&Command::Stop { graceful })?;
            if graceful {
                println!("Stopping after the running stages.");
                return Ok(0);
            }
            for _ in 0..90 {
                if !service_runs(&store) {
                    println!("Stopped. Interrupted stages continue from their checkpoint at the next `factory start`.");
                    return Ok(0);
                }
                std::thread::sleep(std::time::Duration::from_secs(1));
            }
            err("the service did not end within 90 seconds")
        }
        "answer" => match words.as_slice() {
            [issue, text @ ..] if !text.is_empty() => send(&root, Command::Answer { issue: issue.to_string(), text: text.join(" ") }, &format!("Answer for {issue} handed in.")),
            _ => err("usage: factory answer <issue> <text>"),
        },
        "retry" => match words.as_slice() {
            [issue] => send(&root, Command::Retry { issue: issue.to_string() }, &format!("{issue} is tried again.")),
            _ => err("usage: factory retry <issue>"),
        },
        "release" => {
            let cfg = Config::load(&root)?;
            let store = Store::open(&root)?;
            let options = Options { wait: !args.flag("--no-wait"), merge: !args.flag("--no-merge") };
            let report = release::release(&root, &cfg, &store, &GhForge, &SystemClock, &options, &|text| println!("{text}"))?;
            let (source, target) = (&cfg.release.source, &cfg.release.target);
            match report.state {
                State::NothingToRelease => println!("Nothing to release: {target} has everything of {source}."),
                State::WaitingForCi => println!("Release pull request #{} waits for GitHub CI. Run `factory release` again to go on.", report.pr_number),
                State::Ready => println!("Release pull request #{} is ready to merge: every gate is green.", report.pr_number),
                State::Released => println!("Released: #{} merged as {}. Local branches updated: {}.", report.pr_number, report.merge_sha, if report.synced.is_empty() { "none".into() } else { report.synced.join(", ") }),
            }
            Ok(if report.state == State::WaitingForCi { 2 } else { 0 })
        }
        other => err(format!("unknown command \"{other}\"\n\n{USAGE}")),
    }
}

fn main() {
    let code = match cli(std::env::args().skip(1).collect()) {
        Ok(code) => code,
        Err(e) => {
            eprintln!("factory: {e}");
            1
        }
    };
    std::process::exit(code);
}
