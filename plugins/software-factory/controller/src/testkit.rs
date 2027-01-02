//! A simulated Claude client and a forge on the local disk. The factory's own acceptance tests run the real
//! controller against them: real git repositories, real files, a clock the test moves.
use crate::clock::Clock;
use crate::quota::RateInfo;
use crate::spec;
use crate::util::{err, read_json, write_json, Error, Result};
use crate::vcs::{self, Checks, Forge, Mergeable, Pr, PrState};
use crate::worker::{SessionMode, Worker, WorkerHooks, WorkerRequest, WorkerResult, WorkerStatus};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

#[derive(Debug, Clone)]
pub struct Call {
    pub issue: String,
    pub role: String,
    pub resume: bool,
    pub session: String,
    pub prompt: String,
    /// The controller's clock when the client was started.
    pub time: i64,
}

pub enum Outcome {
    /// The role does its work and answers that all went well.
    Default,
    /// The given answer, without any work in the work tree.
    Answer(Value),
    /// The verifier rejects: these criteria fail, the others hold.
    Reject(&'static [&'static str]),
    Status(WorkerStatus),
    /// The plan's limit is reached. `resets_in`: seconds from now, as the client reports it; `None`: it reports no time.
    Limit { limit: &'static str, resets_in: Option<i64> },
}

pub type Effect = Box<dyn Fn(&WorkerRequest) + Send + Sync>;

pub struct Step {
    /// Work done in the work tree before the outcome, e.g. the half of an implementation a limit cuts off.
    pub effect: Option<Effect>,
    pub outcome: Outcome,
    /// A usage report of the client (`rate_limit_event`) sent before the outcome.
    pub rate: Option<RateInfo>,
}

impl Step {
    pub fn new(outcome: Outcome) -> Step {
        Step { effect: None, outcome, rate: None }
    }
    pub fn with(mut self, effect: impl Fn(&WorkerRequest) + Send + Sync + 'static) -> Step {
        self.effect = Some(Box::new(effect));
        self
    }
    pub fn rate(mut self, info: RateInfo) -> Step {
        self.rate = Some(info);
        self
    }
}

/// Plays the Claude Code client. What is not scripted goes well.
pub struct SimWorker {
    clock: Arc<dyn Clock>,
    /// The conversations the "client" has stored; a file, so they outlive the controller like the real ones.
    sessions: PathBuf,
    script: Mutex<HashMap<String, VecDeque<Step>>>,
    calls: Mutex<Vec<Call>>,
}

fn guard<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|p| p.into_inner())
}

fn spec_path(request: &WorkerRequest) -> PathBuf {
    let named = request.prompt.split_once("Spec: `").and_then(|(_, rest)| rest.split_once('`')).map(|(path, _)| path.to_string());
    request.cwd.join(named.unwrap_or_else(|| format!("specs/{}.md", request.issue)))
}

impl SimWorker {
    pub fn new(clock: Arc<dyn Clock>, sessions: PathBuf) -> SimWorker {
        SimWorker { clock, sessions, script: Mutex::new(HashMap::new()), calls: Mutex::new(Vec::new()) }
    }

    /// Scripts the next run of a role; `"fixer"` for any issue, `"fixer@ISSUE-002"` for one.
    pub fn push(&self, key: &str, step: Step) {
        guard(&self.script).entry(key.to_string()).or_default().push_back(step);
    }

    pub fn calls(&self) -> Vec<Call> {
        guard(&self.calls).clone()
    }

    pub fn count(&self, role: &str) -> usize {
        guard(&self.calls).iter().filter(|c| c.role == role).count()
    }

    pub fn roles(&self, issue: &str) -> Vec<String> {
        guard(&self.calls).iter().filter(|c| c.issue == issue).map(|c| c.role.clone()).collect()
    }

    /// The client lost its stored conversations.
    pub fn forget_sessions(&self) {
        let _ = fs::remove_file(&self.sessions);
    }

    fn known(&self) -> Vec<String> {
        read_json(&self.sessions).ok().flatten().unwrap_or_default()
    }

    fn default_work(&self, request: &WorkerRequest) -> Value {
        let number = spec::issue_number(&request.issue).unwrap_or(0);
        match request.role.as_str() {
            "planner" => json!({ "status": "planned", "summary": "One task.", "decisions": [], "tasks": [{ "id": "1", "title": "Implement the issue", "covers": ["A1"] }] }),
            "implementer" => {
                let file = request.cwd.join(format!("src/issue_{number}.txt"));
                let _ = fs::create_dir_all(file.parent().unwrap());
                let mut text = fs::read_to_string(&file).unwrap_or_default();
                text.push_str("implemented\n");
                let _ = fs::write(&file, text);
                json!({ "status": "done", "summary": format!("Implemented issue {number}."), "decisions": [] })
            }
            "fixer" => {
                let file = request.cwd.join(format!("src/fix_{number}.txt"));
                let _ = fs::create_dir_all(file.parent().unwrap());
                let mut text = fs::read_to_string(&file).unwrap_or_default();
                text.push_str("fixed\n");
                let _ = fs::write(&file, text);
                json!({ "status": "done", "summary": "Fixed the cause.", "decisions": [] })
            }
            "merger" => {
                // Keeps both sides.
                for path in vcs::unmerged_paths(&request.cwd).unwrap_or_default() {
                    let file = request.cwd.join(&path);
                    let text = fs::read_to_string(&file).unwrap_or_default();
                    let kept: Vec<&str> = text.lines().filter(|l| !(l.starts_with("<<<<<<<") || l.starts_with("=======") || l.starts_with(">>>>>>>"))).collect();
                    let _ = fs::write(&file, kept.join("\n") + "\n");
                    let _ = vcs::git(&request.cwd, &["add", "--", &path]);
                }
                json!({ "status": "done", "summary": "Kept both sides.", "decisions": [] })
            }
            "verifier" => {
                let text = fs::read_to_string(spec_path(request)).unwrap_or_default();
                let criteria: Vec<Value> = spec::criteria(&text).iter().map(|c| json!({ "id": c.nr, "verdict": "ok", "evidence": "observed" })).collect();
                json!({ "status": "verified", "verdict": "accepted", "summary": "Every criterion holds.", "criteria": criteria, "failures": [] })
            }
            "decision-resolver" => json!({
                "issue_id": request.issue, "question": "open question",
                "alternatives": [{ "id": "A", "description": "the simple way", "criteria_satisfiable": true }, { "id": "B", "description": "the large way", "criteria_satisfiable": true }],
                "selected": "A", "reason": "A meets every criterion with less risk.", "guidance": "Take A.", "decision": "proceed", "human_input_required": false
            }),
            _ => json!({ "status": "done", "summary": "" }),
        }
    }
}

/// A verifier's answer that rejects the given criteria and accepts the others.
fn rejection(request: &WorkerRequest, failing: &[&str]) -> Value {
    let text = fs::read_to_string(spec_path(request)).unwrap_or_default();
    let criteria: Vec<Value> = spec::criteria(&text).iter().map(|c| json!({ "id": c.nr, "verdict": if failing.contains(&c.nr.as_str()) { "fail" } else { "ok" }, "evidence": "observed" })).collect();
    let failures: Vec<Value> = failing.iter().map(|nr| json!({ "criterion": nr, "actual": "wrong", "expected": "right" })).collect();
    json!({ "status": "verified", "verdict": "rejected", "summary": "Not accepted.", "criteria": criteria, "failures": failures })
}

impl Worker for SimWorker {
    fn run(&self, request: &WorkerRequest, hooks: &dyn WorkerHooks) -> WorkerResult {
        let resume = matches!(request.session, SessionMode::Resume(_));
        let id = request.session.id().to_string();
        guard(&self.calls).push(Call { issue: request.issue.clone(), role: request.role.clone(), resume, session: id.clone(), prompt: request.prompt.clone(), time: self.clock.now() });
        let done = |status, session_started| WorkerResult { status, session_started, context_tokens: 20_000 };
        {
            // One client at a time reads and extends the list, or sessions started at the same moment get lost.
            let _one_at_a_time = guard(&self.script);
            let mut known = self.known();
            match (&request.session, known.contains(&id)) {
                (SessionMode::Resume(_), false) => return done(WorkerStatus::SessionMissing, false),
                (SessionMode::Fresh(_), true) => return done(WorkerStatus::Transient(format!("Error: Session ID {id} is already in use.")), false),
                (SessionMode::Fresh(_), false) => {
                    known.push(id.clone());
                    let _ = write_json(&self.sessions, &known);
                }
                _ => {}
            }
        }
        if let Some(dir) = request.log.parent() {
            let _ = fs::create_dir_all(dir);
            let _ = fs::write(&request.log, format!("{{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"{id}\",\"apiKeySource\":\"none\"}}\n"));
        }
        let step = {
            let mut script = guard(&self.script);
            let specific = format!("{}@{}", request.role, request.issue);
            let from = if script.get(&specific).is_some_and(|q| !q.is_empty()) { specific } else { request.role.clone() };
            script.get_mut(&from).and_then(|q| q.pop_front())
        };
        let step = step.unwrap_or_else(|| Step::new(Outcome::Default));
        if let Some(effect) = &step.effect {
            effect(request);
        }
        if let Some(info) = &step.rate {
            hooks.rate(info);
        }
        if hooks.cancelled() {
            return done(WorkerStatus::Interrupted, true);
        }
        match step.outcome {
            Outcome::Default => done(WorkerStatus::Completed(self.default_work(request)), true),
            Outcome::Answer(answer) => done(WorkerStatus::Completed(answer), true),
            Outcome::Reject(failing) => done(WorkerStatus::Completed(rejection(request, failing)), true),
            Outcome::Status(status) => done(status, true),
            Outcome::Limit { limit, resets_in } => {
                let resets_at = resets_in.map(|seconds| self.clock.now() + seconds);
                let kind = if limit == "weekly" { "seven_day" } else { limit };
                hooks.rate(&RateInfo { status: "rejected".into(), limit: kind.into(), resets_at: resets_at.unwrap_or(0), using_overage: false, windows: vec![(kind.into(), 1.0, resets_at.unwrap_or(0))] });
                done(WorkerStatus::Quota { limit: limit.into(), resets_at }, true)
            }
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
struct StoredPr {
    number: u64,
    head: String,
    base: String,
    title: String,
    body: String,
    /// open, merged, closed
    state: String,
    merge_sha: String,
    head_sha: String,
    /// passed, failed, pending, none
    checks: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
struct Stored {
    prs: Vec<StoredPr>,
    created: u64,
    merge_calls: u64,
    checks_calls: u64,
}

/// Pull requests against a bare repository on disk. Behaves like the forge where it matters: a second open
/// pull request for the same branches is refused, a merge is a real merge commit on the base branch.
pub struct LocalForge {
    origin: PathBuf,
    file: PathBuf,
    /// One-shot faults: `merge_lost_reply`, `merge_refused`, `create_lost_reply`.
    faults: Mutex<Vec<String>>,
    io: Mutex<()>,
}

impl LocalForge {
    pub fn new(origin: PathBuf, file: PathBuf) -> LocalForge {
        LocalForge { origin, file, faults: Mutex::new(Vec::new()), io: Mutex::new(()) }
    }

    pub fn fault(&self, name: &str) {
        guard(&self.faults).push(name.to_string());
    }

    fn take_fault(&self, name: &str) -> bool {
        let mut faults = guard(&self.faults);
        match faults.iter().position(|f| f == name) {
            Some(index) => {
                faults.remove(index);
                true
            }
            None => false,
        }
    }

    fn load(&self) -> Stored {
        read_json(&self.file).ok().flatten().unwrap_or_default()
    }

    fn git(&self, args: &[&str]) -> Result<String> {
        let mut all = vec!["-c", "user.name=forge", "-c", "user.email=forge@example.invalid", "-c", "commit.gpgsign=false"];
        all.extend_from_slice(args);
        vcs::git(&self.origin, &all)
    }

    fn branch(&self, name: &str) -> Result<String> {
        self.git(&["rev-parse", "--verify", "--quiet", &format!("refs/heads/{name}")])
    }

    fn view(&self, pr: &StoredPr) -> Pr {
        let open = pr.state == "open";
        let head_sha = if open { self.branch(&pr.head).unwrap_or_else(|_| pr.head_sha.clone()) } else { pr.head_sha.clone() };
        let mergeable = if !open {
            Mergeable::Unknown
        } else if vcs::git_try(&self.origin, &["merge-tree", "--write-tree", &format!("refs/heads/{}", pr.base), &format!("refs/heads/{}", pr.head)]).map(|o| o.ok()).unwrap_or(false) {
            Mergeable::Yes
        } else {
            Mergeable::Conflicting
        };
        Pr {
            number: pr.number,
            url: format!("local://pull/{}", pr.number),
            state: match pr.state.as_str() {
                "merged" => PrState::Merged,
                "closed" => PrState::Closed,
                _ => PrState::Open,
            },
            mergeable,
            merge_sha: pr.merge_sha.clone(),
            head_sha,
        }
    }

    pub fn created(&self) -> u64 {
        self.load().created
    }

    pub fn merge_calls(&self) -> u64 {
        self.load().merge_calls
    }

    /// How often the state of CI was asked for.
    pub fn checks_calls(&self) -> u64 {
        self.load().checks_calls
    }

    pub fn open_count(&self) -> usize {
        self.load().prs.iter().filter(|p| p.state == "open").count()
    }

    pub fn titles(&self) -> Vec<String> {
        self.load().prs.iter().map(|p| p.title.clone()).collect()
    }

    pub fn body(&self, number: u64) -> String {
        self.load().prs.iter().find(|p| p.number == number).map(|p| p.body.clone()).unwrap_or_default()
    }

    pub fn set_checks(&self, number: u64, checks: &str) {
        let _io = guard(&self.io);
        let mut stored = self.load();
        if let Some(pr) = stored.prs.iter_mut().find(|p| p.number == number) {
            pr.checks = checks.to_string();
        }
        let _ = write_json(&self.file, &stored);
    }

    pub fn close(&self, number: u64) {
        let _io = guard(&self.io);
        let mut stored = self.load();
        if let Some(pr) = stored.prs.iter_mut().find(|p| p.number == number) {
            pr.state = "closed".into();
        }
        let _ = write_json(&self.file, &stored);
    }
}

impl Forge for LocalForge {
    fn find(&self, _repo: &Path, head: &str, base: &str) -> Result<Vec<Pr>> {
        let _io = guard(&self.io);
        Ok(self.load().prs.iter().filter(|p| p.head == head && p.base == base).map(|p| self.view(p)).collect())
    }

    fn create(&self, _repo: &Path, head: &str, base: &str, title: &str, body: &str) -> Result<Pr> {
        let _io = guard(&self.io);
        let mut stored = self.load();
        if stored.prs.iter().any(|p| p.head == head && p.base == base && p.state == "open") {
            return err(format!("a pull request for branch \"{head}\" into branch \"{base}\" already exists"));
        }
        let head_sha = self.branch(head).map_err(|_| Error::Msg(format!("head branch {head} does not exist on the remote")))?;
        let pr = StoredPr { number: stored.prs.len() as u64 + 1, head: head.into(), base: base.into(), title: title.into(), body: body.into(), state: "open".into(), merge_sha: String::new(), head_sha, checks: "none".into() };
        stored.prs.push(pr.clone());
        stored.created += 1;
        write_json(&self.file, &stored)?;
        if self.take_fault("create_lost_reply") {
            return err("connection lost while the pull request was created");
        }
        Ok(self.view(&pr))
    }

    fn get(&self, _repo: &Path, number: u64) -> Result<Pr> {
        let _io = guard(&self.io);
        match self.load().prs.iter().find(|p| p.number == number) {
            Some(pr) => Ok(self.view(pr)),
            None => err(format!("no pull request #{number}")),
        }
    }

    fn merge(&self, _repo: &Path, number: u64) -> Result<()> {
        let _io = guard(&self.io);
        let mut stored = self.load();
        stored.merge_calls += 1;
        write_json(&self.file, &stored)?;
        if self.take_fault("merge_refused") {
            return err("the forge refused the merge");
        }
        let Some(pr) = stored.prs.iter_mut().find(|p| p.number == number) else { return err(format!("no pull request #{number}")) };
        if pr.state != "open" {
            return err(format!("pull request #{number} is {}", pr.state));
        }
        let (base, head) = (format!("refs/heads/{}", pr.base), format!("refs/heads/{}", pr.head));
        let tree = self.git(&["merge-tree", "--write-tree", &base, &head]).map_err(|e| Error::Msg(format!("pull request #{number} has conflicts: {e}")))?;
        let tree = tree.lines().next().unwrap_or("").to_string();
        let message = format!("Merge pull request #{number} from {}", pr.head);
        let commit = self.git(&["commit-tree", &tree, "-p", &base, "-p", &head, "-m", &message])?;
        pr.head_sha = self.branch(&pr.head)?;
        self.git(&["update-ref", &base, &commit])?;
        pr.state = "merged".into();
        pr.merge_sha = commit;
        write_json(&self.file, &stored)?;
        if self.take_fault("merge_lost_reply") {
            return err("connection lost while the pull request was merged");
        }
        Ok(())
    }

    fn checks(&self, _repo: &Path, number: u64) -> Result<Checks> {
        let _io = guard(&self.io);
        let mut stored = self.load();
        stored.checks_calls += 1;
        write_json(&self.file, &stored)?;
        Ok(match stored.prs.iter().find(|p| p.number == number).map(|p| p.checks.clone()).unwrap_or_default().as_str() {
            "passed" => Checks::Passed,
            "pending" => Checks::Pending,
            "none" | "" => Checks::None,
            failed => Checks::Failed(failed.trim_start_matches("failed:").to_string()),
        })
    }
}
