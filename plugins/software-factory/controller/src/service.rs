//! The permanent service: reads the backlog, decides what runs, starts the stages, and picks everything up
//! again after a stop, a crash or a reboot. All it knows is on disk; a new process continues where the old one was.
use crate::clock::Clock;
use crate::config::Config;
use crate::engine::{lock, Engine, Shared};
use crate::scheduler::{self, Limits};
use crate::spec;
use crate::store::{Blocker, Command, Exec, IssueRecord, Phase, Proc, Store};
use crate::util::{err, uuid_v4, Error, Result};
use crate::vcs::Forge;
use crate::worker::{kill_pid_tree, Worker};
use serde_json::json;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs::{self, File, OpenOptions, TryLockError};
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{mpsc, Arc};
use std::time::{Duration, SystemTime};

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Exit {
    /// `factory stop`
    Stopped,
    /// Nothing is left that the factory can do without a person or a new issue (`factory.stop_when_queue_empty`).
    QueueEmpty,
    /// The number of issues allowed for this start is delivered (`execution.max_issues`, `factory.continuous = false`).
    Budget,
    /// The caller's halt condition held. Nothing was tidied up, like after a kill.
    Halted,
}

/// Statuses of an issue file that mean: nothing to build.
fn closed(status: &str) -> bool {
    matches!(status.to_ascii_lowercase().as_str(), "done" | "closed" | "cancelled" | "canceled" | "wontfix")
}

fn command_line(pid: u32) -> Option<String> {
    let out = if cfg!(windows) {
        crate::util::run(Path::new("."), "powershell", &["-NoProfile", "-NonInteractive", "-Command", &format!("(Get-CimInstance Win32_Process -Filter 'ProcessId={pid}').CommandLine")])
    } else {
        crate::util::run(Path::new("."), "ps", &["-o", "args=", "-p", &pid.to_string()])
    };
    out.ok().filter(|o| o.ok()).map(|o| o.stdout)
}

/// A client the dead controller left behind would keep changing the work tree under the stage that is resumed.
/// It is stopped only when it provably is that client: its command line carries the session id.
fn kill_orphan(process: &Proc) -> bool {
    if process.pid == 0 || process.session.is_empty() {
        return false;
    }
    match command_line(process.pid) {
        Some(line) if line.contains(&process.session) => {
            kill_pid_tree(process.pid);
            true
        }
        _ => false,
    }
}

fn panic_text(panic: Box<dyn std::any::Any + Send>) -> String {
    panic.downcast_ref::<&str>().map(|s| s.to_string()).or_else(|| panic.downcast_ref::<String>().cloned()).unwrap_or_else(|| "panic".into())
}

impl Engine {
    pub fn open(root: &Path, cfg: Config, clock: Arc<dyn Clock>, worker: Arc<dyn Worker>, forge: Arc<dyn Forge>, plugin_root: Option<PathBuf>) -> Result<Engine> {
        cfg.validate()?;
        let store = Store::open(root)?;
        Ok(Engine { root: root.to_path_buf(), cfg, store, clock, worker, forge, plugin_root, shared: Shared::default(), instance: uuid_v4(), fault: None, quiet: false })
    }

    pub fn issues(&self) -> BTreeMap<String, IssueRecord> {
        lock(&self.shared.issues).clone()
    }

    fn single_instance(&self) -> Result<File> {
        let file = OpenOptions::new().create(true).write(true).truncate(false).open(self.store.lock_file())?;
        match file.try_lock() {
            Ok(()) => Ok(file),
            Err(TryLockError::WouldBlock) => err(format!("a factory service already runs for {}", self.root.display())),
            Err(TryLockError::Error(e)) => Err(e.into()),
        }
    }

    /// The client reported its session before the controller ended: the conversation exists and can be resumed.
    fn session_reached_client(&self, record: &IssueRecord) -> bool {
        let Some(session) = &record.session else { return false };
        let log = self.store.artifacts(&record.id).join("logs").join(format!("{}-{}-{}.jsonl", record.run_id, session.phase, &session.id[..session.id.len().min(8)]));
        fs::read_to_string(log).map(|text| text.lines().take(20).any(|l| l.contains("\"subtype\":\"init\"") && l.contains(&session.id))).unwrap_or(false)
    }

    /// Brings the stored state into a consistent one after the controller ended in any way.
    pub fn recover(&self) -> Result<()> {
        let now = self.now();
        let mut issues = self.store.load_issues()?;
        let processes = self.store.processes()?;
        let mut recovered = Vec::new();
        let mut changed: HashSet<String> = HashSet::new();
        for record in issues.values_mut() {
            if matches!(record.exec, Exec::Running | Exec::Recovering) {
                let killed = processes.iter().filter(|p| p.issue == record.id).filter(|p| kill_orphan(p)).count();
                if record.session.as_ref().is_some_and(|s| !s.started) && self.session_reached_client(record) {
                    record.session.as_mut().unwrap().started = true;
                }
                let begun = record.phase != Phase::Open;
                record.exec = if begun { Exec::Recovering } else { Exec::Ready };
                record.interrupted = begun;
                record.owner.clear();
                record.wait = None;
                recovered.push(json!({ "issue": record.id, "phase": record.phase.name(), "stopped_clients": killed }));
                changed.insert(record.id.clone());
            }
            if record.lane && (record.is_done() || record.needs_person() || !record.phase.in_lane()) {
                record.lane = false;
                changed.insert(record.id.clone());
            }
        }
        // Exactly one issue may hold the integration lane: the one that is furthest.
        let mut holders: Vec<(Phase, String)> = issues.values().filter(|r| r.lane).map(|r| (r.phase, r.id.clone())).collect();
        holders.sort();
        holders.pop();
        for (_, id) in holders {
            issues.get_mut(&id).unwrap().lane = false;
            changed.insert(id);
        }
        for id in &changed {
            let record = issues.get_mut(id).unwrap();
            record.updated_at = now;
            self.store.save_issue(record)?;
        }
        self.store.save_processes(&[])?;
        *lock(&self.shared.procs) = Vec::new();
        *lock(&self.shared.issues) = issues;
        *lock(&self.shared.quota) = self.store.quota()?;
        let mut service = self.store.service()?;
        service.instance = self.instance.clone();
        service.pid = std::process::id();
        service.started_at = now;
        service.heartbeat = now;
        service.stopping = false;
        self.store.save_service(&service)?;
        *lock(&self.shared.service) = service;
        self.shared.cancel.store(false, Ordering::SeqCst);
        self.shared.stopping.store(false, Ordering::SeqCst);
        self.log("factory", "started", json!({ "instance": self.instance, "recovered": recovered }));
        Ok(())
    }

    fn find(&self, name: &str) -> Option<String> {
        let all = lock(&self.shared.issues);
        if all.contains_key(name) {
            return Some(name.to_string());
        }
        let number = spec::issue_number(name.trim())?;
        all.values().find(|r| r.number == number).map(|r| r.id.clone())
    }

    /// A person's answer (or a plain "try again") puts a blocked issue back to work, in the stage it stopped in.
    fn unblock(&self, id: &str, answer: Option<&str>) -> Result<()> {
        let Some(mut record) = lock(&self.shared.issues).get(id).cloned() else { return Ok(()) };
        if let Some(text) = answer.map(str::trim).filter(|t| !t.is_empty()) {
            let date = &crate::util::rfc3339(self.now())[..10];
            self.remember(&mut record, format!("Decision of the product owner ({date}): {text}"));
        }
        if record.is_done() {
            return self.save(&mut record);
        }
        record.blocker = None;
        record.question = None;
        record.wait = None;
        record.exec = Exec::Ready;
        record.transient_retries = 0;
        record.decision_rounds = 0;
        // The answer opens a new, equally finite round of attempts.
        record.fix_attempts = 0;
        record.alt_attempts = 0;
        record.guided_fix_used = false;
        record.same_failure = 0;
        record.last_failure.clear();
        if !record.fix_mode.is_empty() {
            record.fix_mode = "targeted".into();
        }
        let _ = fs::remove_file(self.store.artifacts(id).join("BLOCKED.md"));
        self.save(&mut record)?;
        self.log(id, if answer.is_some() { "answered" } else { "retry" }, json!({ "phase": record.phase.name() }));
        Ok(())
    }

    fn set_paused(&self, paused: bool, reason: &str) -> Result<()> {
        let mut service = lock(&self.shared.service);
        if service.paused != paused {
            service.paused = paused;
            service.pause_reason = if paused { reason.to_string() } else { String::new() };
            self.store.save_service(&service)?;
            drop(service);
            self.log("factory", if paused { "paused" } else { "resumed" }, json!(reason));
        }
        Ok(())
    }

    /// Applies what `factory pause|resume|stop|answer|retry` handed in. A command stays in the inbox until it
    /// is applied, so none is lost when the service ends in between.
    fn commands(&self, running: &HashSet<String>) -> Result<()> {
        for (file, command) in self.store.inbox()? {
            match command {
                Command::Pause => self.set_paused(true, "paused by `factory pause`")?,
                Command::Resume => self.set_paused(false, "")?,
                Command::Probe => {
                    let mut quota = lock(&self.shared.quota);
                    quota.exhausted.clear();
                    quota.backoff_step = 0;
                    quota.auth_until = 0;
                    quota.auth_step = 0;
                    self.store.save_quota(&quota)?;
                    drop(quota);
                    let waiting: Vec<IssueRecord> = lock(&self.shared.issues).values().filter(|r| !running.contains(&r.id) && r.wait.as_ref().is_some_and(|w| w.until > 0) && !r.needs_person()).cloned().collect();
                    for mut record in waiting {
                        record.wait = None;
                        record.exec = if record.phase == Phase::Open { Exec::Ready } else { Exec::Recovering };
                        self.save(&mut record)?;
                    }
                    self.set_paused(false, "")?;
                    self.log("factory", "probe", json!("known limits forgotten; trying now"));
                }
                Command::Stop { graceful } => {
                    self.shared.stopping.store(true, Ordering::SeqCst);
                    if !graceful {
                        self.shared.cancel.store(true, Ordering::SeqCst);
                    }
                    let mut service = lock(&self.shared.service);
                    service.stopping = true;
                    self.store.save_service(&service)?;
                    drop(service);
                    self.log("factory", "stopping", json!({ "graceful": graceful }));
                }
                Command::Answer { issue, text } => match self.find(&issue) {
                    // The stage that runs is not disturbed; the answer is applied when it ends.
                    Some(id) if running.contains(&id) => continue,
                    Some(id) => self.unblock(&id, Some(&text))?,
                    None => self.log("factory", "unknown_issue", json!(issue)),
                },
                Command::Retry { issue } => match self.find(&issue) {
                    Some(id) if running.contains(&id) => continue,
                    Some(id) => self.unblock(&id, None)?,
                    None => self.log("factory", "unknown_issue", json!(issue)),
                },
            }
            let _ = fs::remove_file(file);
        }
        Ok(())
    }

    /// The factory's own copy of an issue file as a person handed it in.
    fn keep_spec(&self, id: &str, text: &str) -> Result<()> {
        crate::util::atomic_write(&self.store.artifacts(id).join("spec.md"), text.as_bytes())
    }

    /// Reads the backlog. New issue files become records; a person's change of the acceptance criteria sends
    /// an issue back to planning. Files that did not change since the last look are not read again.
    fn scan(&self, running: &HashSet<String>, seen: &mut HashMap<PathBuf, (SystemTime, u64)>) -> Result<()> {
        let now = self.now();
        let spec_dir = self.cfg.project.spec_dir.trim_end_matches('/').to_string();
        let files = spec::issue_files(&self.root.join(&spec_dir));
        let known = self.issues();
        let mut present: HashSet<String> = HashSet::new();
        for (number, stem, path) in files {
            present.insert(stem.clone());
            if running.contains(&stem) {
                continue;
            }
            let stamp = fs::metadata(&path).ok().and_then(|m| Some((m.modified().ok()?, m.len())));
            if known.contains_key(&stem) && stamp.is_some() && seen.get(&path) == stamp.as_ref() {
                continue;
            }
            let Ok(text) = fs::read_to_string(&path) else { continue };
            let parsed = spec::parse(&text);
            let status = parsed.status.to_ascii_lowercase();
            match known.get(&stem) {
                None => {
                    if status == "draft" {
                        continue;
                    }
                    let mut record = IssueRecord {
                        id: stem.clone(),
                        number,
                        title: if parsed.title.is_empty() { stem.clone() } else { parsed.title.clone() },
                        priority: parsed.priority,
                        depends_on: parsed.depends_on.clone(),
                        spec_file: format!("{spec_dir}/{stem}.md"),
                        spec_sha256: parsed.sha256.clone(),
                        criteria_fp: parsed.criteria_fp.clone(),
                        created_at: now,
                        ..Default::default()
                    };
                    if closed(&status) {
                        record.phase = Phase::Done;
                        record.exec = Exec::Completed;
                    } else if parsed.criteria.is_empty() {
                        record.exec = Exec::HumanDecisionRequired;
                        record.blocker = Some(Blocker {
                            problem: "The issue file has no checkbox under \"Acceptance criteria\" or \"Tests / Verification\": nothing says when it is done.".into(),
                            explored: Vec::new(),
                            needed: "Add the acceptance criteria to the issue file.".into(),
                            since: now,
                        });
                    }
                    self.keep_spec(&stem, &text)?;
                    self.save(&mut record)?;
                    self.log(&stem, "discovered", json!({ "status": status, "priority": record.priority, "depends_on": record.depends_on }));
                    if record.blocker.is_some() {
                        self.write_blocker(&record);
                        self.notify(&stem, "The issue has no acceptance criteria.");
                    }
                }
                Some(existing) if existing.is_done() => {}
                Some(existing) => {
                    let mut record = existing.clone();
                    let mut changed = false;
                    if closed(&status) && record.phase == Phase::Open {
                        record.phase = Phase::Done;
                        record.exec = Exec::Completed;
                        record.blocker = None;
                        record.wait = None;
                        changed = true;
                    } else if parsed.criteria_fp != record.criteria_fp {
                        // Only a person changes what has to be proven. Plan and acceptance of the old criteria are void.
                        let restart = record.phase != Phase::Open;
                        record.criteria_fp = parsed.criteria_fp.clone();
                        record.verified_fp.clear();
                        record.plan_sha256.clear();
                        record.failure = None;
                        record.question = None;
                        record.session = None;
                        record.fix_attempts = 0;
                        record.alt_attempts = 0;
                        record.guided_fix_used = false;
                        record.decision_rounds = 0;
                        record.transient_retries = 0;
                        record.same_failure = 0;
                        record.last_failure.clear();
                        record.fix_mode.clear();
                        record.lane = false;
                        record.wait = None;
                        if parsed.criteria.is_empty() {
                            record.exec = Exec::HumanDecisionRequired;
                            record.blocker = Some(Blocker { problem: "The issue file has no acceptance criteria any more.".into(), explored: Vec::new(), needed: "Add the acceptance criteria to the issue file.".into(), since: now });
                        } else {
                            record.exec = Exec::Ready;
                            record.blocker = None;
                            let _ = fs::remove_file(self.store.artifacts(&stem).join("BLOCKED.md"));
                        }
                        if restart {
                            record.phase = Phase::Planning;
                            record.interrupted = true;
                        }
                        self.log(&stem, "criteria_changed", json!({ "restart": restart }));
                        changed = true;
                    }
                    if record.spec_sha256 != parsed.sha256 || record.priority != parsed.priority || record.depends_on != parsed.depends_on {
                        record.spec_sha256 = parsed.sha256.clone();
                        record.priority = parsed.priority;
                        record.depends_on = parsed.depends_on.clone();
                        if !parsed.title.is_empty() && record.phase == Phase::Open {
                            record.title = parsed.title.clone();
                        }
                        changed = true;
                    }
                    if changed {
                        self.keep_spec(&stem, &text)?;
                        self.save(&mut record)?;
                    }
                }
            }
            if let Some(stamp) = stamp {
                seen.insert(path, stamp);
            }
        }
        // An issue whose file is gone before work began cannot be built.
        for record in known.values().filter(|r| r.phase == Phase::Open && !r.needs_person() && !present.contains(&r.id) && !running.contains(&r.id)) {
            let mut record = record.clone();
            record.exec = Exec::Failed;
            record.blocker = Some(Blocker { problem: format!("The issue file {} does not exist any more.", record.spec_file), explored: Vec::new(), needed: "Restore the file, or leave the issue out.".into(), since: now });
            self.save(&mut record)?;
            self.log(&record.id, "issue_file_missing", json!(record.spec_file));
        }
        Ok(())
    }

    /// Shows on open issues whether, and for what, they wait.
    fn mark_dependencies(&self) -> Result<()> {
        let touched: Vec<IssueRecord> = {
            let mut all = lock(&self.shared.issues);
            let ids = scheduler::mark_dependencies(&mut all);
            ids.iter().filter_map(|id| all.get(id).cloned()).collect()
        };
        for record in touched {
            self.store.save_issue(&record)?;
        }
        Ok(())
    }

    /// A stage ended without saying why it cannot go on: tried again later, a limited number of times.
    fn abandon(&self, id: &str, message: &str) {
        if let Some(mut record) = lock(&self.shared.issues).get(id).cloned() {
            self.transient(&mut record, message);
            record.owner.clear();
            let _ = self.save(&mut record);
        }
    }

    /// Runs until stopped. `halt` is looked at once per round; when it holds the service ends on the spot.
    pub fn run(self: &Arc<Self>, halt: &dyn Fn(&Engine) -> bool) -> Result<Exit> {
        let _lock = self.single_instance()?;
        self.recover()?;
        let (tx, rx) = mpsc::channel::<(String, Option<Error>)>();
        let mut running: HashSet<String> = HashSet::new();
        let mut seen: HashMap<PathBuf, (SystemTime, u64)> = HashMap::new();
        let mut spins: HashMap<String, (Phase, u32)> = HashMap::new();
        let mut started: u64 = 0;
        let mut next_scan = i64::MIN;
        let mut crash: Option<Error> = None;
        let poll = self.cfg.factory.poll_seconds.max(1);
        let limit = if !self.cfg.factory.continuous { 1 } else { self.cfg.execution.max_issues };

        let mut finished = |id: String, error: Option<Error>, running: &mut HashSet<String>, crash: &mut Option<Error>| {
            running.remove(&id);
            match error {
                Some(Error::Crash(point)) => {
                    // The controller "dies": everything else is cut off as well.
                    self.shared.cancel.store(true, Ordering::SeqCst);
                    crash.get_or_insert(Error::Crash(point));
                }
                Some(Error::Msg(message)) => {
                    self.log(&id, "step_failed", json!(message));
                    self.abandon(&id, &message);
                }
                None => {
                    // A stage that keeps ending at once without progress and without a reason to wait must not spin.
                    let record = lock(&self.shared.issues).get(&id).cloned();
                    if let Some(record) = record {
                        let idle = record.exec == Exec::Ready && record.wait.is_none() && !record.is_done() && !self.shared.stopping.load(Ordering::SeqCst);
                        let entry = spins.entry(id.clone()).or_insert((record.phase, 0));
                        if idle && entry.0 == record.phase {
                            entry.1 += 1;
                        } else {
                            *entry = (record.phase, 0);
                        }
                        if entry.1 >= 10 {
                            entry.1 = 0;
                            self.abandon(&id, "the stage ends again and again without progress");
                        }
                    }
                }
            }
        };

        let exit = loop {
            while let Ok((id, error)) = rx.try_recv() {
                finished(id, error, &mut running, &mut crash);
            }
            let now = self.now();
            if crash.is_none() && halt(self) {
                self.shared.cancel.store(true, Ordering::SeqCst);
                while !running.is_empty() {
                    match rx.recv() {
                        Ok((id, _)) => running.remove(&id),
                        Err(_) => break,
                    };
                }
                break Exit::Halted;
            }
            if crash.is_none() {
                self.commands(&running)?;
                if now >= next_scan {
                    self.scan(&running, &mut seen)?;
                    next_scan = now + poll as i64;
                }
                self.mark_dependencies()?;
                let mut service = lock(&self.shared.service);
                if service.heartbeat != now {
                    service.heartbeat = now;
                    // Once in a while is enough for a reader to see the service alive.
                    if now - service.started_at < 2 || now % 10 == 0 || running.is_empty() {
                        let _ = self.store.save_service(&service);
                    }
                }
            }
            let stopping = self.shared.stopping.load(Ordering::SeqCst) || crash.is_some();
            let all = self.issues();
            let flying = all.values().any(|r| !matches!(r.phase, Phase::Open | Phase::Done) && !r.needs_person());
            let budget = (limit > 0).then(|| limit.saturating_sub(started));
            if running.is_empty() {
                if let Some(error) = crash.take() {
                    return Err(error);
                }
                if stopping {
                    break Exit::Stopped;
                }
                if budget == Some(0) && !flying {
                    break Exit::Budget;
                }
                if self.cfg.factory.stop_when_queue_empty && !scheduler::work_left(&all) {
                    break Exit::QueueEmpty;
                }
            }
            let paused = lock(&self.shared.service).paused;
            let limits = Limits { max_parallel: self.cfg.execution.max_parallel_issues, mode: self.mode(), hold: paused || stopping, budget };
            let picked = scheduler::plan(&all, &running, now, &limits);
            for id in &picked {
                if all.get(id).is_some_and(|r| r.phase == Phase::Open) {
                    started += 1;
                }
                let (engine, tx, issue) = (Arc::clone(self), tx.clone(), id.clone());
                let spawned = std::thread::Builder::new().name(format!("factory-{id}")).spawn(move || {
                    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| engine.step(&issue)));
                    let error = match outcome {
                        Ok(Ok(())) => None,
                        Ok(Err(e)) => Some(e),
                        Err(panic) => Some(Error::Msg(format!("internal error: {}", panic_text(panic)))),
                    };
                    let _ = tx.send((issue, error));
                });
                match spawned {
                    Ok(_) => {
                        running.insert(id.clone());
                    }
                    Err(e) => self.abandon(id, &format!("cannot start a thread: {e}")),
                }
            }
            if !running.is_empty() {
                // Real time: a stage takes as long as it takes. A second is how fast a command is noticed.
                if let Ok((id, error)) = rx.recv_timeout(Duration::from_secs(1)) {
                    finished(id, error, &mut running, &mut crash);
                }
            } else if picked.is_empty() {
                let wake = scheduler::next_wake(&all, now).map(|at| (at - now).max(1) as u64);
                self.clock.sleep(wake.map_or(poll, |seconds| seconds.min(poll)));
            }
        };
        if exit != Exit::Halted {
            let mut service = lock(&self.shared.service);
            service.pid = 0;
            service.stopping = false;
            service.heartbeat = self.now();
            self.store.save_service(&service)?;
            drop(service);
            self.log("factory", "ended", json!(format!("{exit:?}")));
        }
        Ok(exit)
    }
}
