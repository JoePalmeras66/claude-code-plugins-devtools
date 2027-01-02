//! The state machine of one issue: plan → implement → integrate → verify (→ fix) → pull request → merge → sync.
//!
//! Every step first looks at what is really there (work tree, branch, pull request) and only then acts, so a
//! step that is repeated after a crash or a usage limit does nothing twice. The phase of an issue and whether
//! work on it can go on right now are two separate things: an issue waiting for quota keeps its phase.
use crate::clock::Clock;
use crate::config::Config;
use crate::prompts::{self, Handoff};
use crate::quota::{self, Mode};
use crate::scheduler::LANE;
use crate::spec;
use crate::store::{Blocker, Exec, Failure, Gate, IssueRecord, Phase, Proc, QuotaState, ServiceState, Session, Store, Wait};
use crate::util::{read_json, run_logged, sha256_hex, shell, tail, uuid_v4, write_json, Error, Result};
use crate::vcs::{self, Forge, Mergeable, PrState};
use crate::worker::{SessionMode, Worker, WorkerHooks, WorkerRequest, WorkerStatus};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

pub fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

#[derive(Default)]
pub struct Shared {
    pub issues: Mutex<BTreeMap<String, IssueRecord>>,
    pub quota: Mutex<QuotaState>,
    pub service: Mutex<ServiceState>,
    pub procs: Mutex<Vec<Proc>>,
    /// Stop the workers now. Their stage is resumed later from the checkpoint.
    pub cancel: AtomicBool,
    /// Let the running stage finish, start nothing after it.
    pub stopping: AtomicBool,
}

/// Test hook: return true at a named point to let the controller "die" there.
pub type Fault = Arc<dyn Fn(&str, &IssueRecord) -> bool + Send + Sync>;

pub struct Engine {
    pub root: PathBuf,
    pub cfg: Config,
    pub store: Store,
    pub clock: Arc<dyn Clock>,
    pub worker: Arc<dyn Worker>,
    pub forge: Arc<dyn Forge>,
    pub plugin_root: Option<PathBuf>,
    pub shared: Shared,
    pub instance: String,
    pub fault: Option<Fault>,
    pub quiet: bool,
}

#[derive(PartialEq)]
enum Flow {
    /// The record changed and more can be done right away.
    Next,
    /// Nothing more to do now: waiting, blocked or done.
    Park,
}

struct Hooks<'a> {
    engine: &'a Engine,
    issue: String,
    session: String,
}

impl WorkerHooks for Hooks<'_> {
    fn spawned(&self, pid: u32) {
        let mut procs = lock(&self.engine.shared.procs);
        procs.push(Proc { pid, session: self.session.clone(), issue: self.issue.clone() });
        let _ = self.engine.store.save_processes(&procs);
    }
    fn exited(&self, pid: u32) {
        let mut procs = lock(&self.engine.shared.procs);
        procs.retain(|p| p.pid != pid);
        let _ = self.engine.store.save_processes(&procs);
    }
    fn rate(&self, info: &quota::RateInfo) {
        let mut state = lock(&self.engine.shared.quota);
        if quota::observe(&mut state, info, self.engine.clock.now()) {
            let _ = self.engine.store.save_quota(&state);
        }
    }
    fn cancelled(&self) -> bool {
        self.engine.shared.cancel.load(Ordering::SeqCst)
    }
}

fn slug(title: &str) -> String {
    let mut out = String::new();
    for c in title.chars() {
        if c.is_ascii_alphanumeric() {
            out.push(c.to_ascii_lowercase());
        } else if !out.ends_with('-') && !out.is_empty() {
            out.push('-');
        }
        if out.len() >= 40 {
            break;
        }
    }
    let out = out.trim_matches('-').to_string();
    if out.is_empty() { "work".into() } else { out }
}

fn text_of(value: &Value, key: &str) -> String {
    value.get(key).and_then(Value::as_str).unwrap_or("").trim().to_string()
}

impl Engine {
    pub fn now(&self) -> i64 {
        self.clock.now()
    }

    pub fn log(&self, issue: &str, kind: &str, data: Value) {
        if !self.quiet {
            let detail = match &data {
                Value::Null => String::new(),
                Value::String(s) => format!(" {s}"),
                other => format!(" {other}"),
            };
            println!("{} {:<10} {kind}{detail}", crate::util::rfc3339(self.now()), issue);
        }
        self.store.event(self.now(), issue, kind, data);
    }

    pub fn save(&self, record: &mut IssueRecord) -> Result<()> {
        record.updated_at = self.now();
        self.store.save_issue(record)?;
        lock(&self.shared.issues).insert(record.id.clone(), record.clone());
        Ok(())
    }

    fn crash_point(&self, point: &str, record: &IssueRecord) -> Result<()> {
        match &self.fault {
            Some(fault) if fault(point, record) => Err(Error::Crash(point.to_string())),
            _ => Ok(()),
        }
    }

    pub fn mode(&self) -> Mode {
        quota::mode(&lock(&self.shared.quota), &self.cfg.quota, self.now())
    }

    fn base_ref(&self) -> String {
        format!("{}/{}", self.cfg.project.remote, self.cfg.project.integration_branch)
    }

    fn skip_prefixes(&self) -> Vec<String> {
        vec![format!("{}/", self.cfg.project.spec_dir.trim_end_matches('/')), "e2e-tests/".into(), "e2e-runs/".into()]
    }

    fn fingerprint(&self, cwd: &Path) -> Result<String> {
        vcs::fingerprint(cwd, &self.skip_prefixes())
    }

    /// Tells whoever is responsible that an issue needs a person. The factory goes on with other issues.
    pub fn notify(&self, issue: &str, message: &str) {
        self.log(issue, "needs_person", json!(message));
        let command = self.cfg.notify.command.trim();
        if !command.is_empty() {
            let _ = shell(command).current_dir(&self.root).env("FACTORY_ISSUE", issue).env("FACTORY_MESSAGE", message).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn();
        }
    }

    // ---------------------------------------------------------------- one step of one issue

    /// Works on an issue until it waits, is blocked or is done. Returns an error only when the controller "died".
    pub fn step(&self, id: &str) -> Result<()> {
        let Some(mut record) = lock(&self.shared.issues).get(id).cloned() else { return Ok(()) };
        record.exec = Exec::Running;
        record.owner = self.instance.clone();
        record.wait = None;
        self.save(&mut record)?;
        for round in 0.. {
            if self.shared.stopping.load(Ordering::SeqCst) || self.shared.cancel.load(Ordering::SeqCst) {
                break;
            }
            let before = record.phase;
            let flow = match self.phase(&mut record) {
                Ok(flow) => flow,
                Err(Error::Crash(point)) => return Err(Error::Crash(point)),
                Err(Error::Msg(message)) => {
                    if self.shared.cancel.load(Ordering::SeqCst) {
                        record.interrupted = true;
                    } else {
                        self.transient(&mut record, &message);
                    }
                    Flow::Park
                }
            };
            if record.phase != before {
                // Progress: what failed on the way here is behind the issue.
                record.transient_retries = 0;
                self.log(&record.id, "phase", json!(format!("{} → {}", before.name(), record.phase.name())));
            }
            self.save(&mut record)?;
            if flow == Flow::Park {
                break;
            }
            if round > 60 {
                self.transient(&mut record, "the stage did not come to rest");
                break;
            }
        }
        if record.exec == Exec::Running {
            record.exec = if record.phase == Phase::Done { Exec::Completed } else { Exec::Ready };
        }
        record.owner.clear();
        self.save(&mut record)
    }

    fn phase(&self, record: &mut IssueRecord) -> Result<Flow> {
        if record.phase.in_lane() && !record.lane {
            if !self.take_lane(record) {
                record.exec = Exec::WaitingForResource;
                record.wait = Some(Wait { until: 0, limit: String::new(), reason: LANE.into() });
                return Ok(Flow::Park);
            }
            // Back in the lane after a pause: the integration branch may have moved, so integration comes first.
            if matches!(record.phase, Phase::Verifying | Phase::CreatingPr | Phase::Merging) {
                record.phase = Phase::Integrating;
            }
        }
        match record.phase {
            Phase::Open => {
                record.phase = Phase::Planning;
                if record.run_id.is_empty() {
                    record.run_id = format!("run-{}", &uuid_v4()[..8]);
                }
                Ok(Flow::Next)
            }
            Phase::Planning => self.planning(record),
            Phase::Implementing => self.implementing(record),
            Phase::Integrating => self.integrating(record),
            Phase::Verifying => self.verifying(record),
            Phase::Fixing => self.fixing(record),
            Phase::CreatingPr => self.creating_pr(record),
            Phase::Merging => self.merging(record),
            Phase::Syncing => self.syncing(record),
            Phase::Done => Ok(Flow::Park),
        }
    }

    fn take_lane(&self, record: &mut IssueRecord) -> bool {
        let mut all = lock(&self.shared.issues);
        if all.values().any(|other| other.lane && other.id != record.id) {
            return false;
        }
        record.lane = true;
        all.insert(record.id.clone(), record.clone());
        true
    }

    /// An error that is not the issue's fault: tried again later, with growing pauses, a limited number of times.
    pub(crate) fn transient(&self, record: &mut IssueRecord, message: &str) {
        record.transient_retries += 1;
        record.interrupted = true;
        let message = tail(message.trim(), 400).to_string();
        self.log(&record.id, "transient_failure", json!({ "phase": record.phase.name(), "attempt": record.transient_retries, "message": message }));
        if record.transient_retries > self.cfg.recovery.max_transient_retries {
            record.exec = Exec::Failed;
            record.lane = false;
            record.session = None;
            record.blocker = Some(Blocker {
                problem: format!("Stage {} failed {} times in a row: {message}", record.phase.name(), record.transient_retries),
                explored: Vec::new(),
                needed: format!("Remove the cause, then run `factory retry {}`.", record.id),
                since: self.now(),
            });
            self.write_blocker(record);
            self.notify(&record.id, &format!("failed in stage {}: {message}", record.phase.name()));
        } else {
            let delay = (60i64 << (record.transient_retries - 1).min(4)).min(900);
            record.exec = Exec::WaitingForResource;
            record.wait = Some(Wait { until: self.now() + delay, limit: String::new(), reason: message });
        }
    }

    fn block(&self, record: &mut IssueRecord, blocker: Blocker) -> Flow {
        let message = format!("{} Needed: {}", blocker.problem, blocker.needed);
        record.exec = Exec::HumanDecisionRequired;
        record.blocker = Some(Blocker { since: self.now(), ..blocker });
        record.question = None;
        record.session = None;
        record.lane = false;
        self.write_blocker(record);
        self.notify(&record.id, &message);
        Flow::Park
    }

    pub(crate) fn write_blocker(&self, record: &IssueRecord) {
        let Some(b) = &record.blocker else { return };
        let explored = if b.explored.is_empty() { "- none recorded".to_string() } else { b.explored.iter().map(|e| format!("- {e}")).collect::<Vec<_>>().join("\n") };
        let text = format!(
            "# {} · blocked\n\nStage: {}\n\n## Problem\n\n{}\n\n## Already examined\n\n{}\n\n## Needed decision\n\n{}\n\nAnswer with `factory answer {} \"<decision>\"`, or change the issue file. The factory keeps working on independent issues.\n",
            record.id, record.phase.name(), b.problem, explored, b.needed, record.id
        );
        let dir = self.store.artifacts(&record.id);
        let _ = fs::create_dir_all(&dir);
        let _ = fs::write(dir.join("BLOCKED.md"), text);
    }

    // ---------------------------------------------------------------- work tree and spec

    /// The factory's folders stay out of `git status` of the main checkout, without touching the project's `.gitignore`.
    fn ignore_locally(&self) -> Result<()> {
        let exclude = self.root.join(vcs::git(&self.root, &["rev-parse", "--git-path", "info/exclude"])?);
        let mut text = fs::read_to_string(&exclude).unwrap_or_default();
        let mut changed = false;
        for pattern in [".claude/worktrees/", ".claude/factory/"] {
            if text.lines().any(|line| line.trim() == pattern) {
                continue;
            }
            if !text.is_empty() && !text.ends_with('\n') {
                text.push('\n');
            }
            text.push_str(pattern);
            text.push('\n');
            changed = true;
        }
        if changed {
            if let Some(dir) = exclude.parent() {
                fs::create_dir_all(dir)?;
            }
            fs::write(&exclude, text)?;
        }
        Ok(())
    }

    /// The issue's own work tree and branch. Created once, found again after every interruption.
    fn ensure_worktree(&self, record: &mut IssueRecord) -> Result<PathBuf> {
        if record.worktree.is_empty() {
            record.worktree = format!(".claude/worktrees/issue-{:03}", record.number);
            record.branch = format!("feat/issue-{:03}-{}", record.number, slug(&record.title));
        }
        let path = self.root.join(&record.worktree);
        if !path.join(".git").exists() {
            self.ignore_locally()?;
            let remote = self.cfg.project.remote.as_str();
            vcs::git(&self.root, &["fetch", remote, "--prune"])?;
            let _ = vcs::git_try(&self.root, &["worktree", "prune"]);
            if path.exists() && fs::read_dir(&path).map(|mut d| d.next().is_none()).unwrap_or(false) {
                let _ = fs::remove_dir(&path);
            }
            let place = path.to_string_lossy().into_owned();
            // No upstream is recorded, here or at the push: that would be a write to the configuration all work
            // trees share, and git commands of the issues running in parallel fail while it is replaced.
            let remote_branch = format!("{remote}/{}", record.branch);
            if vcs::exists(&self.root, &format!("refs/heads/{}", record.branch)) {
                vcs::git(&self.root, &["worktree", "add", &place, &record.branch])?;
            } else if vcs::exists(&self.root, &remote_branch) {
                vcs::git(&self.root, &["worktree", "add", "--no-track", "-b", &record.branch, &place, &remote_branch])?;
            } else {
                vcs::git(&self.root, &["worktree", "add", "--no-track", "-b", &record.branch, &place, &self.base_ref()])?;
            }
        }
        if record.base_sha.is_empty() {
            record.base_sha = vcs::git(&path, &["merge-base", "HEAD", &self.base_ref()])?;
        }
        // The spec may exist in the main checkout only. Inside the work tree it is part of the issue's branch.
        let target = path.join(&record.spec_file);
        let known = fs::read_to_string(&target).map(|t| spec::parse(&t).criteria_fp == record.criteria_fp).unwrap_or(false);
        if !known {
            let text = self.authority(record)?;
            if let Some(dir) = target.parent() {
                fs::create_dir_all(dir)?;
            }
            fs::write(&target, text)?;
        }
        Ok(path)
    }

    /// The issue as a person handed it in. The factory keeps its own copy, so neither a worker nor a branch
    /// switch in the main checkout can change what has to be proven.
    fn authority(&self, record: &IssueRecord) -> Result<String> {
        if let Ok(text) = fs::read_to_string(self.store.artifacts(&record.id).join("spec.md")) {
            if spec::parse(&text).criteria_fp == record.criteria_fp {
                return Ok(text);
            }
        }
        let text = fs::read_to_string(self.root.join(&record.spec_file))?;
        if spec::parse(&text).criteria_fp != record.criteria_fp {
            return Err(Error::Msg(format!("{} changed; the backlog scan takes the change over first", record.spec_file)));
        }
        Ok(text)
    }

    fn set_spec_status(&self, cwd: &Path, record: &IssueRecord, status: &str) -> Result<()> {
        let path = cwd.join(&record.spec_file);
        let text = fs::read_to_string(&path)?;
        let next = spec::set_status(&text, status);
        if next != text {
            fs::write(&path, next)?;
        }
        Ok(())
    }

    /// Acceptance criteria are changed by a person only. If a worker reworded, removed or added one, the
    /// issue file is put back. Returns whether that was necessary.
    fn guard_criteria(&self, record: &IssueRecord, cwd: &Path) -> Result<bool> {
        let path = cwd.join(&record.spec_file);
        let current = fs::read_to_string(&path).unwrap_or_default();
        let parsed = spec::parse(&current);
        if !current.is_empty() && parsed.criteria_fp == record.criteria_fp {
            return Ok(false);
        }
        let authority = self.authority(record)?;
        let status = if current.is_empty() { "in_progress".to_string() } else { parsed.status };
        fs::write(&path, spec::set_status(&authority, &status))?;
        self.log(&record.id, "criteria_restored", json!("a worker changed the acceptance criteria; the issue file was put back"));
        Ok(true)
    }

    fn checkpoint_text(&self, cwd: &Path, record: &IssueRecord) -> String {
        let status = vcs::git(cwd, &["status", "--short", "--untracked-files=all"]).unwrap_or_default();
        let stat = vcs::git(cwd, &["diff", "--stat", "HEAD"]).unwrap_or_default();
        let range = format!("{}..HEAD", if record.base_sha.is_empty() { "HEAD~0" } else { &record.base_sha });
        let commits = vcs::git(cwd, &["log", "--oneline", "-15", &range]).unwrap_or_default();
        let lines = |text: &str, max: usize| text.lines().take(max).collect::<Vec<_>>().join("\n");
        format!(
            "$ git status --short\n{}\n\n$ git diff --stat HEAD\n{}\n\n$ git log --oneline (commits of this issue)\n{}",
            if status.is_empty() { "(clean)".into() } else { lines(&status, 60) },
            if stat.is_empty() { "(no uncommitted changes)".into() } else { lines(&stat, 40) },
            if commits.is_empty() { "(none yet)".into() } else { commits }
        )
    }

    // ---------------------------------------------------------------- workers

    /// Runs one worker for the current stage. `None`: the issue now waits (limit, login, retry) and the record says why.
    fn work(&self, record: &mut IssueRecord, role: &str, cwd: &Path, task: String) -> Result<Option<Value>> {
        match self.mode() {
            Mode::Exhausted { until } => {
                let limit = lock(&self.shared.quota).exhausted.iter().max_by_key(|(_, u)| **u).map(|(l, _)| l.clone()).unwrap_or_default();
                record.exec = Exec::WaitingForQuota;
                record.wait = Some(Wait { until, limit, reason: "usage limit".into() });
                return Ok(None);
            }
            Mode::Auth { until } => {
                record.exec = Exec::WaitingForResource;
                record.wait = Some(Wait { until, limit: String::new(), reason: "the Claude sign-in failed".into() });
                return Ok(None);
            }
            _ => {}
        }
        let conserve = matches!(self.mode(), Mode::Conserve | Mode::Checkpoint);
        let phase = record.phase.name();
        for attempt in 0..2 {
            let checkpoint = record.interrupted.then(|| self.checkpoint_text(cwd, record));
            let handoff = Handoff { record: &*record, role, integration_branch: &self.cfg.project.integration_branch, task: task.clone(), checkpoint, conserve };
            // Strategy A: continue the stored conversation. Strategy B: a fresh context with the checkpoint.
            let resumable = record.session.as_ref().filter(|s| {
                s.started && s.role == role && s.phase == phase && self.cfg.recovery.prefer_existing_session && s.context_tokens <= self.cfg.context.max_resume_context_tokens && record.last_limit != "weekly"
            });
            let (session, prompt) = match resumable {
                Some(s) => (SessionMode::Resume(s.id.clone()), prompts::resume(&handoff)),
                None => (SessionMode::Fresh(uuid_v4()), prompts::fresh(&handoff)),
            };
            if let SessionMode::Fresh(id) = &session {
                record.session = Some(Session { id: id.clone(), role: role.into(), phase: phase.into(), started: false, context_tokens: 0 });
            }
            // The session id is on disk before the client starts: a crash in between loses nothing.
            self.save(record)?;
            self.log(&record.id, "worker_started", json!({ "role": role, "phase": phase, "session": session.id(), "resume": matches!(session, SessionMode::Resume(_)) }));
            let log = self.store.artifacts(&record.id).join("logs").join(format!("{}-{}-{}.jsonl", record.run_id, phase, &session.id()[..8]));
            let request = WorkerRequest { issue: record.id.clone(), role: role.into(), cwd: cwd.to_path_buf(), prompt, schema: prompts::schema(role), session: session.clone(), log };
            let hooks = Hooks { engine: self, issue: record.id.clone(), session: session.id().to_string() };
            let result = self.worker.run(&request, &hooks);
            if let Some(s) = record.session.as_mut() {
                s.started |= result.session_started;
                if result.context_tokens > 0 {
                    s.context_tokens = result.context_tokens;
                }
            }
            match result.status {
                WorkerStatus::Completed(output) => {
                    let mut state = lock(&self.shared.quota);
                    if quota::succeeded(&mut state, self.now()) {
                        let _ = self.store.save_quota(&state);
                    }
                    drop(state);
                    record.interrupted = false;
                    record.transient_retries = 0;
                    record.last_limit.clear();
                    // The next stage starts from its handoff, not from this conversation.
                    record.session = None;
                    self.log(&record.id, "worker_completed", json!({ "role": role, "status": text_of(&output, "status") }));
                    return Ok(Some(output));
                }
                WorkerStatus::ControllerCrash => return Err(Error::Crash("worker".into())),
                WorkerStatus::Quota { limit, resets_at } => {
                    let mut state = lock(&self.shared.quota);
                    let until = quota::exhausted(&mut state, &self.cfg.quota, &limit, resets_at, self.now());
                    self.store.save_quota(&state)?;
                    drop(state);
                    record.exec = Exec::WaitingForQuota;
                    record.wait = Some(Wait { until, limit: limit.clone(), reason: "usage limit".into() });
                    record.interrupted = true;
                    record.last_limit = limit.clone();
                    // A limit is a pause: no retry and no fix attempt is used up.
                    self.log(&record.id, "waiting_for_quota", json!({ "limit": limit, "resume_at": crate::util::rfc3339(until), "reset_known": resets_at.is_some(), "phase": phase }));
                    return Ok(None);
                }
                WorkerStatus::Auth(message) => {
                    let mut state = lock(&self.shared.quota);
                    let first = state.auth_step == 0;
                    let until = quota::auth_failed(&mut state, &self.cfg.quota, self.now());
                    self.store.save_quota(&state)?;
                    drop(state);
                    record.exec = Exec::WaitingForResource;
                    record.wait = Some(Wait { until, limit: String::new(), reason: "the Claude sign-in failed".into() });
                    record.interrupted = true;
                    if first {
                        self.notify("factory", &format!("The Claude sign-in failed; run `claude` and log in. The factory tries again by itself. ({})", tail(&message, 200)));
                    }
                    return Ok(None);
                }
                WorkerStatus::Paid(reason) => {
                    let mut service = lock(&self.shared.service);
                    service.paused = true;
                    service.pause_reason = format!("paid usage refused: {reason}");
                    self.store.save_service(&service)?;
                    drop(service);
                    record.interrupted = true;
                    record.session = None;
                    self.notify("factory", &format!("Paused: {reason}. The factory works on the subscription only. Fix the sign-in, then run `factory resume`."));
                    return Ok(None);
                }
                WorkerStatus::SessionMissing => {
                    // Strategy B takes over: the conversation is gone, its work is in the work tree.
                    self.log(&record.id, "session_lost", json!({ "session": session.id(), "fallback": "fresh context" }));
                    record.session = None;
                    record.interrupted = true;
                    if attempt == 0 && self.cfg.recovery.fresh_context_fallback {
                        continue;
                    }
                    self.transient(record, "the stored Claude session does not exist");
                    return Ok(None);
                }
                WorkerStatus::Interrupted => {
                    record.interrupted = true;
                    return Ok(None);
                }
                WorkerStatus::Transient(message) => {
                    self.transient(record, &message);
                    return Ok(None);
                }
            }
        }
        Ok(None)
    }

    pub(crate) fn remember(&self, record: &mut IssueRecord, entry: String) {
        let entry = entry.trim().to_string();
        if entry.is_empty() || record.guidance.contains(&entry) {
            return;
        }
        record.guidance.push(entry);
        if record.guidance.len() > 12 {
            let extra = record.guidance.len() - 12;
            record.guidance.drain(..extra);
        }
    }

    /// Takes over what a worker decided. Returns true when it left a question open.
    fn triage(&self, record: &mut IssueRecord, output: &Value) -> bool {
        if let Some(list) = output.get("decisions").and_then(Value::as_array) {
            for decision in list.iter().filter_map(Value::as_str) {
                self.remember(record, decision.to_string());
            }
        }
        if !matches!(output.get("status").and_then(Value::as_str), Some("needs_decision") | Some("blocked")) {
            return false;
        }
        let mut question = text_of(output, "question");
        if let Some(blocker) = output.get("blocker").filter(|b| b.is_object()) {
            let explored: Vec<&str> = blocker.get("explored").and_then(Value::as_array).map(|a| a.iter().filter_map(Value::as_str).collect()).unwrap_or_default();
            question = format!("{question}\nProblem: {}\nExamined: {}\nNeeded: {}", text_of(blocker, "problem"), explored.join("; "), text_of(blocker, "needed")).trim().to_string();
        }
        if question.is_empty() {
            question = text_of(output, "summary");
        }
        record.question = Some(question);
        true
    }

    /// An open question goes to the decision resolver first. A person is asked only when it finds no way that
    /// keeps every acceptance criterion.
    fn resolve(&self, record: &mut IssueRecord, cwd: &Path) -> Result<Flow> {
        let question = record.question.clone().unwrap_or_default();
        let policy = &self.cfg.decision_policy;
        if !policy.auto_resolve || record.decision_rounds >= policy.max_decision_rounds {
            let blocker = Blocker { problem: question, explored: record.guidance.clone(), needed: "A decision on the open question.".into(), since: 0 };
            return Ok(self.block(record, blocker));
        }
        let failure = record.failure.as_ref().map(|f| format!("\n\n## What failed so far\n\nSource: {}. Items: {}.\n\n{}", f.source, f.items.join(", "), tail(&f.detail, 3000))).unwrap_or_default();
        let task = format!(
            "## Open question\n\n{question}{failure}\n\nDecide. Proceed whenever one alternative can satisfy every acceptance criterion of the spec as it is written; escalate only when none can, or when the decision is not the factory's to take.{}",
            if policy.use_specialists_on_demand { "" } else { " Do not start specialist subagents." }
        );
        let Some(output) = self.work(record, "decision-resolver", cwd, task)? else { return Ok(Flow::Park) };
        record.decision_rounds += 1;
        let number = fs::read_dir(self.store.artifacts(&record.id).join("decisions")).map(|d| d.count()).unwrap_or(0) + 1;
        if policy.record_decisions {
            write_json(&self.store.artifacts(&record.id).join("decisions").join(format!("{number:03}.json")), &json!({ "time": crate::util::rfc3339(self.now()), "phase": record.phase.name(), "asked": question, "decision": output }))?;
        }
        let alternatives: Vec<String> = output.get("alternatives").and_then(Value::as_array).map(|list| {
            list.iter().map(|a| format!("{}: {} ({})", text_of(a, "id"), text_of(a, "description"), if a.get("criteria_satisfiable").and_then(Value::as_bool).unwrap_or(false) { "meets the criteria" } else { "does not meet the criteria" })).collect()
        }).unwrap_or_default();
        let proceed = text_of(&output, "decision") == "proceed" && !output.get("human_input_required").and_then(Value::as_bool).unwrap_or(false);
        self.log(&record.id, "decision", json!({ "decision": if proceed { "proceed" } else { "escalate" }, "selected": text_of(&output, "selected"), "reason": text_of(&output, "reason") }));
        if proceed {
            let first_line = question.lines().next().unwrap_or("").to_string();
            self.remember(record, format!("Decision on \"{first_line}\": {} – {}. {}", text_of(&output, "selected"), text_of(&output, "reason"), text_of(&output, "guidance")));
            record.question = None;
            return Ok(Flow::Next);
        }
        let needed = text_of(&output, "needed_decision");
        let blocker = Blocker { problem: format!("{question}\n\nResult of the decision resolver: {}", text_of(&output, "reason")), explored: alternatives, needed: if needed.is_empty() { "A decision on the open question.".into() } else { needed }, since: 0 };
        Ok(self.block(record, blocker))
    }

    // ---------------------------------------------------------------- stages

    fn planning(&self, record: &mut IssueRecord) -> Result<Flow> {
        let plan_file = self.store.artifacts(&record.id).join("plan.json");
        // A plan that was accepted for exactly these criteria is reused after an interruption.
        if let Some(stored) = read_json::<Value>(&plan_file)? {
            if text_of(&stored, "criteria_fp") == record.criteria_fp {
                record.plan_sha256 = sha256_hex(stored.to_string().as_bytes());
                record.phase = Phase::Implementing;
                return Ok(Flow::Next);
            }
        }
        let cwd = self.ensure_worktree(record)?;
        if record.question.is_some() {
            return self.resolve(record, &cwd);
        }
        let task = "Plan this issue. Read the spec and the code it touches; change no file.".to_string();
        let Some(output) = self.work(record, "planner", &cwd, task)? else { return Ok(Flow::Park) };
        if self.triage(record, &output) {
            return Ok(Flow::Next);
        }
        if output.get("tasks").and_then(Value::as_array).is_none_or(|t| t.is_empty()) {
            self.transient(record, "the planner returned a plan without tasks");
            return Ok(Flow::Park);
        }
        let stored = json!({ "issue": record.id, "criteria_fp": record.criteria_fp, "spec_sha256": record.spec_sha256, "base_sha": record.base_sha, "created": crate::util::rfc3339(self.now()), "plan": output });
        write_json(&plan_file, &stored)?;
        record.plan_sha256 = sha256_hex(stored.to_string().as_bytes());
        record.decision_rounds = 0;
        record.phase = Phase::Implementing;
        Ok(Flow::Next)
    }

    fn implementing(&self, record: &mut IssueRecord) -> Result<Flow> {
        let cwd = self.ensure_worktree(record)?;
        if record.question.is_some() {
            return self.resolve(record, &cwd);
        }
        self.set_spec_status(&cwd, record, "in_progress")?;
        let plan = read_json::<Value>(&self.store.artifacts(&record.id).join("plan.json"))?.map(|p| p["plan"].clone()).unwrap_or(Value::Null);
        let task = format!("Implement this issue following the plan, then commit atomically.\n\n## Plan\n\n```json\n{}\n```", serde_json::to_string_pretty(&plan)?);
        let Some(output) = self.work(record, "implementer", &cwd, task)? else { return Ok(Flow::Park) };
        self.guard_criteria(record, &cwd)?;
        if self.triage(record, &output) {
            return Ok(Flow::Next);
        }
        write_json(&self.store.artifacts(&record.id).join("implementation.json"), &output)?;
        vcs::commit_all(&cwd, &format!("feat(issue-{:03}): {}", record.number, record.title))?;
        let ahead = vcs::git(&cwd, &["rev-list", "--count", &format!("{}..HEAD", record.base_sha)])?;
        if ahead.trim() == "0" {
            self.transient(record, "the implementer reported done but the work tree holds no change");
            return Ok(Flow::Park);
        }
        self.set_spec_status(&cwd, record, "in_review")?;
        vcs::commit_all(&cwd, &format!("docs(issue-{:03}): set status in_review", record.number))?;
        record.head_sha = vcs::head(&cwd)?;
        record.decision_rounds = 0;
        record.phase = Phase::Integrating;
        Ok(Flow::Next)
    }

    fn integrating(&self, record: &mut IssueRecord) -> Result<Flow> {
        let cwd = self.ensure_worktree(record)?;
        if record.question.is_some() {
            return self.resolve(record, &cwd);
        }
        let merging = || vcs::git_try(&cwd, &["rev-parse", "--verify", "--quiet", "MERGE_HEAD"]).map(|o| o.ok());
        if !merging()? {
            vcs::commit_all(&cwd, &format!("chore(issue-{:03}): keep work before integration", record.number))?;
            vcs::git(&self.root, &["fetch", &self.cfg.project.remote, "--prune"])?;
            let merged = vcs::git_try(&cwd, &["merge", "--no-edit", &self.base_ref()])?;
            if !merged.ok() && !merging()? {
                return Err(Error::Msg(format!("git merge {}: {}", self.base_ref(), merged.text())));
            }
        }
        if merging()? {
            let conflicts = vcs::unmerged_paths(&cwd)?;
            if !conflicts.is_empty() {
                let task = format!("Finish the merge of `{}` into this branch. Files with conflicts:\n\n{}", self.base_ref(), conflicts.iter().map(|c| format!("- {c}")).collect::<Vec<_>>().join("\n"));
                let Some(output) = self.work(record, "merger", &cwd, task)? else { return Ok(Flow::Park) };
                if self.triage(record, &output) {
                    return Ok(Flow::Next);
                }
            }
            if merging()? {
                if !vcs::unmerged_paths(&cwd)?.is_empty() {
                    record.question = Some(format!("The merge of {} into {} still has conflicts after the merger ran. Is there a resolution that keeps the intent of both sides and meets the acceptance criteria?", self.base_ref(), record.branch));
                    return Ok(Flow::Next);
                }
                vcs::git(&cwd, &["add", "-A"])?;
                vcs::git(&cwd, &["commit", "-q", "--no-edit"])?;
            }
        }
        self.guard_criteria(record, &cwd)?;
        vcs::commit_all(&cwd, &format!("chore(issue-{:03}): integrate {}", record.number, self.cfg.project.integration_branch))?;
        record.head_sha = vcs::head(&cwd)?;
        record.phase = Phase::Verifying;
        Ok(Flow::Next)
    }

    fn run_gate(&self, record: &IssueRecord, cwd: &Path, index: usize, command: &str) -> Result<(i32, String)> {
        let log = self.store.artifacts(&record.id).join("logs").join(format!("gate-{}.log", index + 1));
        let timeout = std::time::Duration::from_secs(self.cfg.gates.timeout_minutes * 60);
        run_logged(command, cwd, &log, timeout, &|| self.shared.cancel.load(Ordering::SeqCst))
    }

    /// A status script of the plugin: exit code 0 only when the current product state is released.
    fn node_gate(&self, cwd: &Path, script: &str) -> Result<(bool, String)> {
        let Some(root) = &self.plugin_root else {
            return Ok((false, "the software-factory plugin folder was not found (set plugin.dir in factory.toml), so this gate cannot be checked".into()));
        };
        let out = crate::util::run(cwd, "node", &[&root.join(script).to_string_lossy(), "status"])?;
        Ok((out.ok(), tail(&out.text(), 2000).to_string()))
    }

    fn verifying(&self, record: &mut IssueRecord) -> Result<Flow> {
        let cwd = self.ensure_worktree(record)?;
        self.guard_criteria(record, &cwd)?;
        vcs::commit_all(&cwd, &format!("chore(issue-{:03}): keep work before verification", record.number))?;
        let fingerprint = self.fingerprint(&cwd)?;
        // An acceptance of exactly this product state is still valid: nothing is run twice.
        if !record.verified_fp.is_empty() && record.verified_fp == fingerprint {
            record.phase = Phase::CreatingPr;
            return Ok(Flow::Next);
        }
        // Deterministic gates need no model and run even while a usage limit pauses the workers.
        for (index, command) in self.cfg.gates.commands.iter().enumerate() {
            if record.gates.get(command).is_some_and(|g| g.fingerprint == fingerprint && g.exit == 0) {
                continue;
            }
            self.log(&record.id, "gate_started", json!(command));
            let (exit, output) = self.run_gate(record, &cwd, index, command)?;
            record.gates.insert(command.clone(), Gate { fingerprint: fingerprint.clone(), exit });
            self.save(record)?;
            if exit != 0 {
                return self.to_fixing(record, Failure { source: "gate".into(), items: vec![command.clone()], detail: format!("`{command}` ended with exit code {exit}.\n\n{output}") });
            }
        }
        if record.question.is_some() {
            return self.resolve(record, &cwd);
        }
        let issue_spec = spec::parse(&fs::read_to_string(cwd.join(&record.spec_file))?);
        let boxes: Vec<String> = issue_spec.criteria.iter().map(|c| format!("- {}: {}", c.nr, c.text)).collect();
        let task = format!("Verify this issue independently. Every one of these has to be proven in this run:\n\n{}", boxes.join("\n"));
        let Some(output) = self.work(record, "verifier", &cwd, task)? else { return Ok(Flow::Park) };

        // The verifier judges the product; it does not change it.
        let skip = self.skip_prefixes();
        let foreign: Vec<String> = vcs::changed_paths(&cwd)?.into_iter().filter(|p| !skip.iter().any(|s| p.starts_with(s.as_str()))).collect();
        if !foreign.is_empty() {
            for path in &foreign {
                if !vcs::git_try(&cwd, &["checkout", "-q", "HEAD", "--", path])?.ok() {
                    let _ = fs::remove_file(cwd.join(path));
                }
            }
            self.log(&record.id, "verifier_changes_discarded", json!(foreign));
        }
        let tampered = self.guard_criteria(record, &cwd)?;
        write_json(&self.store.artifacts(&record.id).join("verify.json"), &json!({ "fingerprint": fingerprint, "time": crate::util::rfc3339(self.now()), "result": output }))?;

        if text_of(&output, "status") == "blocked" {
            self.triage(record, &output);
            return Ok(Flow::Next);
        }
        let verdicts: BTreeMap<String, String> = output.get("criteria").and_then(Value::as_array).map(|list| list.iter().map(|c| (text_of(c, "id").to_uppercase(), text_of(c, "verdict"))).collect()).unwrap_or_default();
        let unproven: Vec<String> = issue_spec.criteria.iter().filter(|c| verdicts.get(&c.nr).map(String::as_str) != Some("ok")).map(|c| c.nr.clone()).collect();
        // The merge gate is the controller's: "accepted" counts only when every single box is proven.
        if tampered || text_of(&output, "verdict") != "accepted" || !unproven.is_empty() {
            let mut detail = format!("Verdict: {}. {}\n", text_of(&output, "verdict"), text_of(&output, "summary"));
            if tampered {
                detail.push_str("The acceptance criteria in the issue file were changed during verification and have been put back.\n");
            }
            for c in issue_spec.criteria.iter().filter(|c| unproven.contains(&c.nr)) {
                let evidence = output.get("criteria").and_then(Value::as_array).and_then(|l| l.iter().find(|e| text_of(e, "id").eq_ignore_ascii_case(&c.nr))).map(|e| text_of(e, "evidence")).unwrap_or_default();
                detail.push_str(&format!("- {} ({}): {} — {}\n", c.nr, verdicts.get(&c.nr).map(String::as_str).unwrap_or("not judged"), c.text, evidence));
            }
            if let Some(failures) = output.get("failures").and_then(Value::as_array).filter(|f| !f.is_empty()) {
                detail.push_str(&format!("\nFailures:\n{}\n", serde_json::to_string_pretty(failures)?));
            }
            let items = if unproven.is_empty() { vec!["verdict".to_string()] } else { unproven };
            return self.to_fixing(record, Failure { source: "verifier".into(), items, detail });
        }
        if cwd.join("e2e/acceptance.json").exists() {
            let (ok, text) = self.node_gate(&cwd, "skills/e2e-acceptance-tests/scripts/run.mjs")?;
            if !ok {
                return self.to_fixing(record, Failure { source: "e2e".into(), items: vec!["e2e-acceptance".into()], detail: format!("No accepted end-to-end run for the current product state.\n\n{text}") });
            }
            let has_ux = read_json::<Value>(&cwd.join("e2e/acceptance.json")).ok().flatten().is_some_and(|c| c.get("ux").is_some());
            if has_ux {
                let (ok, text) = self.node_gate(&cwd, "skills/ui-ux-quality/scripts/ux.mjs")?;
                if !ok {
                    return self.to_fixing(record, Failure { source: "ux".into(), items: vec!["ui-ux-quality".into()], detail: format!("The UI/UX review does not release the current product state.\n\n{text}") });
                }
            }
        }
        // Proven: tick the boxes, close the issue, and bind the acceptance to this product state.
        let path = cwd.join(&record.spec_file);
        let proven: HashSet<String> = issue_spec.criteria.iter().map(|c| c.nr.clone()).collect();
        let text = fs::read_to_string(&path)?;
        fs::write(&path, spec::set_status(&spec::tick(&text, &proven), "done"))?;
        vcs::commit_all(&cwd, &format!("docs(issue-{:03}): record acceptance", record.number))?;
        if self.fingerprint(&cwd)? != fingerprint {
            return Err(Error::Msg("the product changed while it was verified".into()));
        }
        record.verified_fp = fingerprint;
        record.head_sha = vcs::head(&cwd)?;
        record.failure = None;
        record.fix_mode.clear();
        record.last_failure.clear();
        record.same_failure = 0;
        record.phase = Phase::CreatingPr;
        Ok(Flow::Next)
    }

    /// A failed acceptance: targeted fixes first, then one independent approach, then the decision resolver,
    /// and only then a person. Every limit is finite, so the loop cannot burn tokens forever.
    fn to_fixing(&self, record: &mut IssueRecord, failure: Failure) -> Result<Flow> {
        let signature = failure.signature();
        if signature == record.last_failure {
            record.same_failure += 1;
        } else {
            record.same_failure = 1;
            record.last_failure = signature;
        }
        self.log(&record.id, "acceptance_failed", json!({ "source": failure.source, "items": failure.items, "fix_attempts": record.fix_attempts, "same_failure": record.same_failure }));
        let recovery = &self.cfg.recovery;
        let summary = format!("{}: {}", failure.source, failure.items.join(", "));
        record.failure = Some(failure);
        record.verified_fp.clear();
        let exhausted = |record: &mut IssueRecord, engine: &Engine| {
            let blocker = Blocker {
                problem: format!("The acceptance still fails ({summary}) after {} fix attempts and {} alternative approach(es).", record.fix_attempts, record.alt_attempts),
                explored: record.guidance.clone(),
                needed: "Decide how to go on: a hint for the solution, or a change of the issue.".into(),
                since: 0,
            };
            // The person's answer is a hint for the next fix, so the issue waits in the fixing stage.
            record.phase = Phase::Fixing;
            Ok(engine.block(record, blocker))
        };
        if record.fix_mode == "guided" {
            return exhausted(record, self);
        }
        // The same failure three times in a row: more of the same will not help.
        if record.fix_attempts < recovery.max_fix_attempts && record.same_failure < 3 {
            record.fix_mode = "targeted".into();
        } else if record.alt_attempts < recovery.max_alternative_approaches {
            record.fix_mode = "alternative".into();
        } else if !record.guided_fix_used && self.cfg.decision_policy.auto_resolve {
            record.fix_mode = "guided".into();
            record.guided_fix_used = true;
            record.question = Some(format!("The acceptance keeps failing ({summary}) after {} targeted fixes and {} alternative approach(es). Is there a path that satisfies every acceptance criterion as written? If so, which?", record.fix_attempts, record.alt_attempts));
        } else {
            return exhausted(record, self);
        }
        record.phase = Phase::Fixing;
        Ok(Flow::Next)
    }

    fn fixing(&self, record: &mut IssueRecord) -> Result<Flow> {
        let cwd = self.ensure_worktree(record)?;
        if record.question.is_some() {
            return self.resolve(record, &cwd);
        }
        let failure = record.failure.clone().unwrap_or_default();
        let report = format!("## Failed\n\nSource: {}. Items: {}.\n\n{}", failure.source, failure.items.join(", "), tail(&failure.detail, 6000));
        let (role, task) = match record.fix_mode.as_str() {
            "alternative" => ("implementer", format!("Alternative approach: {} targeted fixes did not make the acceptance pass. Read what is there and what failed, choose a different strategy for the failing part, implement it and commit.\n\n{report}", record.fix_attempts)),
            "guided" => ("fixer", format!("Fix the failure following the latest decision under \"Decisions so far\", then commit.\n\n{report}")),
            _ => ("fixer", format!("Fix the cause of this failed acceptance, then commit.{}\n\n{report}", if record.same_failure > 1 { " The same failure was reported before: the last fix did not work, take another approach." } else { "" })),
        };
        let Some(output) = self.work(record, role, &cwd, task)? else { return Ok(Flow::Park) };
        self.guard_criteria(record, &cwd)?;
        if self.triage(record, &output) {
            return Ok(Flow::Next);
        }
        // Counted only now: a fix that a usage limit cut off was not an attempt.
        match record.fix_mode.as_str() {
            "alternative" => record.alt_attempts += 1,
            "guided" => {}
            _ => record.fix_attempts += 1,
        }
        let subject = failure.items.first().cloned().unwrap_or_else(|| "acceptance".into());
        vcs::commit_all(&cwd, &format!("fix(issue-{:03}): {}", record.number, tail(&subject, 60)))?;
        record.head_sha = vcs::head(&cwd)?;
        record.phase = Phase::Integrating;
        Ok(Flow::Next)
    }

    fn pr_body(&self, record: &IssueRecord) -> String {
        let artifacts = self.store.artifacts(&record.id);
        let implementation = read_json::<Value>(&artifacts.join("implementation.json")).ok().flatten().unwrap_or(Value::Null);
        let verify = read_json::<Value>(&artifacts.join("verify.json")).ok().flatten().unwrap_or(Value::Null);
        let mut body = format!("## Summary\n\n{} – {}\n\n{}\n\n## Verification\n\nVerified locally by the software factory for product state `{}`. No GitHub CI runs for issue pull requests.\n\n", record.id, record.title, text_of(&implementation, "summary"), &record.verified_fp[..record.verified_fp.len().min(16)]);
        for command in &self.cfg.gates.commands {
            body.push_str(&format!("- `{command}`: exit code 0\n"));
        }
        if let Some(list) = verify["result"]["criteria"].as_array() {
            for c in list {
                body.push_str(&format!("- {} {}: {}\n", text_of(c, "id"), text_of(c, "verdict"), text_of(c, "evidence")));
            }
        }
        if !record.guidance.is_empty() {
            body.push_str("\n## Decisions\n\n");
            for g in &record.guidance {
                body.push_str(&format!("- {g}\n"));
            }
        }
        body.push_str(&format!("\n## Open\n\nFix attempts: {}. Alternative approaches: {}.\n", record.fix_attempts, record.alt_attempts));
        body
    }

    fn creating_pr(&self, record: &mut IssueRecord) -> Result<Flow> {
        let cwd = self.ensure_worktree(record)?;
        if !vcs::changed_paths(&cwd)?.is_empty() || self.fingerprint(&cwd)? != record.verified_fp {
            record.phase = Phase::Verifying;
            return Ok(Flow::Next);
        }
        let (remote, base) = (self.cfg.project.remote.as_str(), self.cfg.project.integration_branch.as_str());
        vcs::git(&cwd, &["push", "-q", remote, &format!("HEAD:refs/heads/{}", record.branch)])?;
        let head = vcs::head(&cwd)?;
        // Look before creating: after a crash the pull request may exist although its number was never stored.
        let known = self.forge.find(&self.root, &record.branch, base)?;
        let reuse = known.iter().find(|p| p.state == PrState::Open).or_else(|| known.iter().find(|p| p.state == PrState::Merged && p.head_sha == head));
        let pr = match reuse {
            Some(pr) => pr.clone(),
            None => {
                let created = self.forge.create(&self.root, &record.branch, base, &format!("{}: {}", record.id, record.title), &self.pr_body(record))?;
                self.crash_point("pr_created", record)?;
                created
            }
        };
        record.pr_number = pr.number;
        record.pr_url = pr.url;
        record.head_sha = head;
        self.log(&record.id, "pull_request", json!({ "number": record.pr_number, "url": record.pr_url, "reused": reuse.is_some() }));
        record.phase = Phase::Merging;
        Ok(Flow::Next)
    }

    fn merging(&self, record: &mut IssueRecord) -> Result<Flow> {
        let cwd = self.ensure_worktree(record)?;
        let pr = self.forge.get(&self.root, record.pr_number)?;
        match pr.state {
            PrState::Merged => {
                record.merge_sha = pr.merge_sha;
                record.phase = Phase::Syncing;
                return Ok(Flow::Next);
            }
            PrState::Closed => {
                let blocker = Blocker { problem: format!("Pull request #{} was closed without being merged.", record.pr_number), explored: Vec::new(), needed: "Say whether the issue should be delivered again or dropped.".into(), since: 0 };
                record.pr_number = 0;
                return Ok(self.block(record, blocker));
            }
            PrState::Open => {}
        }
        // The gate, once more, right before the merge: only the verified product state goes in.
        let head = vcs::head(&cwd)?;
        if !vcs::changed_paths(&cwd)?.is_empty() || self.fingerprint(&cwd)? != record.verified_fp {
            record.phase = Phase::Verifying;
            return Ok(Flow::Next);
        }
        vcs::git(&self.root, &["fetch", &self.cfg.project.remote, "--prune"])?;
        if !vcs::is_ancestor(&cwd, &self.base_ref(), "HEAD") || pr.mergeable == Mergeable::Conflicting {
            // The integration branch moved: integrate it and prove the result again.
            record.phase = Phase::Integrating;
            return Ok(Flow::Next);
        }
        if pr.head_sha != head {
            vcs::git(&cwd, &["push", "-q", &self.cfg.project.remote, &format!("HEAD:refs/heads/{}", record.branch)])?;
        }
        if !self.cfg.development.auto_merge {
            record.exec = Exec::WaitingForResource;
            record.wait = Some(Wait { until: self.now() + 120, limit: String::new(), reason: format!("pull request #{} waits to be merged by a person (development.auto_merge = false)", record.pr_number) });
            return Ok(Flow::Park);
        }
        if pr.mergeable == Mergeable::Unknown && pr.head_sha != head {
            record.exec = Exec::WaitingForResource;
            record.wait = Some(Wait { until: self.now() + 10, limit: String::new(), reason: "the forge is still computing whether the pull request can be merged".into() });
            return Ok(Flow::Park);
        }
        let merged = self.forge.merge(&self.root, record.pr_number);
        self.crash_point("merged", record)?;
        let after = self.forge.get(&self.root, record.pr_number)?;
        if after.state != PrState::Merged {
            // What the forge says counts, not what the merge command returned.
            return Err(Error::Msg(format!("pull request #{} is not merged: {}", record.pr_number, merged.err().map(|e| e.to_string()).unwrap_or_else(|| "the forge still reports it open".into()))));
        }
        record.merge_sha = after.merge_sha;
        record.phase = Phase::Syncing;
        Ok(Flow::Next)
    }

    fn syncing(&self, record: &mut IssueRecord) -> Result<Flow> {
        let (remote, base) = (self.cfg.project.remote.as_str(), self.cfg.project.integration_branch.as_str());
        vcs::git(&self.root, &["fetch", remote, "--prune"])?;
        if record.merge_sha.is_empty() || !vcs::is_ancestor(&self.root, &record.merge_sha, &self.base_ref()) {
            return Err(Error::Msg(format!("the merge of {} is not in {} yet", record.id, self.base_ref())));
        }
        // The local integration branch follows, fast-forward only. Nothing of the person's work is overwritten.
        let current = vcs::git(&self.root, &["rev-parse", "--abbrev-ref", "HEAD"]).unwrap_or_default();
        let spec_path = self.root.join(&record.spec_file);
        let synced = if current == base {
            // The issue file as it was handed in is part of the merged branch now; only that exact copy is replaced.
            let untouched = fs::read(&spec_path).map(|b| sha256_hex(&b) == record.spec_sha256).unwrap_or(false);
            let tracked = vcs::git_try(&self.root, &["ls-files", "--error-unmatch", &record.spec_file])?.ok();
            let dirty = vcs::changed_paths(&self.root)?.iter().any(|p| p == &record.spec_file);
            if untouched && dirty {
                if tracked {
                    let _ = vcs::git_try(&self.root, &["checkout", "-q", "HEAD", "--", &record.spec_file]);
                } else {
                    let _ = fs::remove_file(&spec_path);
                }
            }
            let forwarded = vcs::git_try(&self.root, &["merge", "-q", "--ff-only", &self.base_ref()])?;
            if !forwarded.ok() && untouched && dirty && !spec_path.exists() {
                // Put the person's copy back if the fast-forward did not bring the merged one.
                let _ = vcs::git_try(&self.root, &["checkout", "-q", &self.base_ref(), "--", &record.spec_file]);
            }
            forwarded.ok()
        } else {
            vcs::git_try(&self.root, &["fetch", "-q", remote, &format!("{base}:{base}")])?.ok()
        };
        record.synced = synced;
        if !synced {
            self.log(&record.id, "sync_incomplete", json!(format!("the local branch {base} could not be fast-forwarded; {remote}/{base} holds the merge")));
        }
        // The work tree has served its purpose. The branch stays.
        let path = self.root.join(&record.worktree);
        if path.exists() && vcs::changed_paths(&path).map(|c| c.is_empty()).unwrap_or(false) {
            let _ = vcs::git_try(&self.root, &["worktree", "remove", &path.to_string_lossy()]);
        }
        record.lane = false;
        record.session = None;
        record.wait = None;
        record.phase = Phase::Done;
        record.exec = Exec::Completed;
        self.log(&record.id, "done", json!({ "pull_request": record.pr_number, "merge": record.merge_sha, "synced": synced }));
        Ok(Flow::Park)
    }
}
