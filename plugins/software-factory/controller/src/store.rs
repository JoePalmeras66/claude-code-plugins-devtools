//! The factory's memory, under `<project>/.claude/factory/`. Nothing the workflow needs lives only in RAM,
//! in a terminal or in a Claude session.
//!
//! One JSON file per issue, replaced atomically, so a crash leaves the old or the new record. Only the running
//! service writes records; every other process reads them and hands its wishes in through `inbox/`.
use crate::util::{atomic_write, read_json, write_json, Result};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;

pub const DIR: &str = ".claude/factory";

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    #[default]
    Open,
    Planning,
    Implementing,
    Integrating,
    Verifying,
    Fixing,
    CreatingPr,
    Merging,
    Syncing,
    Done,
}

impl Phase {
    /// From integration to sync one issue at a time: the integration branch must not move under an acceptance.
    pub fn in_lane(self) -> bool {
        matches!(self, Phase::Integrating | Phase::Verifying | Phase::Fixing | Phase::CreatingPr | Phase::Merging | Phase::Syncing)
    }
    pub fn name(self) -> &'static str {
        match self {
            Phase::Open => "open",
            Phase::Planning => "planning",
            Phase::Implementing => "implementing",
            Phase::Integrating => "integrating",
            Phase::Verifying => "verifying",
            Phase::Fixing => "fixing",
            Phase::CreatingPr => "creating_pr",
            Phase::Merging => "merging",
            Phase::Syncing => "syncing",
            Phase::Done => "done",
        }
    }
}

/// Whether work on the phase can go on right now. The phase itself stays while a worker pauses.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Exec {
    #[default]
    Ready,
    Running,
    WaitingForQuota,
    WaitingForResource,
    WaitingForDependency,
    Recovering,
    HumanDecisionRequired,
    Failed,
    Completed,
}

impl Exec {
    pub fn name(self) -> &'static str {
        match self {
            Exec::Ready => "ready",
            Exec::Running => "running",
            Exec::WaitingForQuota => "waiting_for_quota",
            Exec::WaitingForResource => "waiting_for_resource",
            Exec::WaitingForDependency => "waiting_for_dependency",
            Exec::Recovering => "recovering",
            Exec::HumanDecisionRequired => "human_decision_required",
            Exec::Failed => "failed",
            Exec::Completed => "completed",
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Session {
    pub id: String,
    pub role: String,
    pub phase: String,
    /// The client has answered under this id at least once: only then can it be resumed.
    pub started: bool,
    pub context_tokens: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Wait {
    /// Seconds since the epoch; 0 waits for an event, not for a time.
    pub until: i64,
    /// five_hour, weekly, model_specific, unknown; empty when the wait is not a usage limit.
    pub limit: String,
    pub reason: String,
}

/// What a failed acceptance hands to the fixer.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Failure {
    /// gate, verifier, criteria, merge
    pub source: String,
    pub items: Vec<String>,
    pub detail: String,
}

impl Failure {
    pub fn signature(&self) -> String {
        let mut items = self.items.clone();
        items.sort();
        format!("{}:{}", self.source, items.join("|"))
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Blocker {
    pub problem: String,
    pub explored: Vec<String>,
    pub needed: String,
    pub since: i64,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Gate {
    pub fingerprint: String,
    pub exit: i32,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct IssueRecord {
    pub id: String,
    pub number: u32,
    pub title: String,
    pub priority: u8,
    pub depends_on: Vec<u32>,
    pub spec_file: String,
    pub spec_sha256: String,
    pub criteria_fp: String,

    pub phase: Phase,
    pub exec: Exec,
    pub run_id: String,
    /// The service instance that runs the current step; a record left "running" by another instance was interrupted.
    pub owner: String,
    /// The step was cut off (crash, kill, limit): the next worker gets the checkpoint instead of a blank start.
    pub interrupted: bool,
    /// The limit that cut the last worker off; a weekly pause is followed by a fresh context.
    pub last_limit: String,
    pub lane: bool,

    pub fix_attempts: u32,
    pub alt_attempts: u32,
    pub guided_fix_used: bool,
    pub decision_rounds: u32,
    pub transient_retries: u32,
    pub last_failure: String,
    pub same_failure: u32,
    /// targeted, alternative, guided
    pub fix_mode: String,

    pub session: Option<Session>,
    pub wait: Option<Wait>,
    pub failure: Option<Failure>,
    /// A question a worker could not settle itself; the decision resolver answers it before anyone else is asked.
    pub question: Option<String>,
    pub blocker: Option<Blocker>,
    /// Decisions and the person's answers, newest last; part of every following handoff.
    pub guidance: Vec<String>,

    pub worktree: String,
    pub branch: String,
    pub base_sha: String,
    pub head_sha: String,
    pub plan_sha256: String,
    /// Product fingerprint the acceptance belongs to. Anything else at merge time is not accepted.
    pub verified_fp: String,
    pub gates: BTreeMap<String, Gate>,
    pub pr_number: u64,
    pub pr_url: String,
    pub merge_sha: String,
    pub synced: bool,

    pub created_at: i64,
    pub updated_at: i64,
}

impl IssueRecord {
    pub fn is_done(&self) -> bool {
        self.phase == Phase::Done
    }
    pub fn needs_person(&self) -> bool {
        matches!(self.exec, Exec::HumanDecisionRequired | Exec::Failed)
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Window {
    /// 0.0 to 1.0
    pub utilization: f64,
    pub resets_at: i64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct QuotaState {
    /// What the client last reported per window (five_hour, seven_day, …).
    pub windows: BTreeMap<String, Window>,
    /// Limit → first moment work may be tried again. Several limits can be reached at once.
    pub exhausted: BTreeMap<String, i64>,
    pub backoff_step: usize,
    /// The sign-in failed: no worker starts before this moment.
    pub auth_until: i64,
    pub auth_step: usize,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct ServiceState {
    pub instance: String,
    pub pid: u32,
    pub started_at: i64,
    pub heartbeat: i64,
    pub paused: bool,
    pub pause_reason: String,
    pub stopping: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Proc {
    pub pid: u32,
    pub session: String,
    pub issue: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case")]
pub enum Command {
    Pause,
    Resume,
    /// Forget the known limits and the failed sign-in and try the model now.
    Probe,
    Stop { graceful: bool },
    Answer { issue: String, text: String },
    Retry { issue: String },
}

static SEQ: AtomicU64 = AtomicU64::new(0);

pub struct Store {
    pub root: PathBuf,
    log: Mutex<()>,
}

impl Store {
    pub fn open(project: &Path) -> Result<Store> {
        let root = project.join(DIR);
        for sub in ["state/issues", "inbox", "issues"] {
            fs::create_dir_all(root.join(sub))?;
        }
        Ok(Store { root, log: Mutex::new(()) })
    }

    fn issue_file(&self, id: &str) -> PathBuf {
        self.root.join("state/issues").join(format!("{id}.json"))
    }

    pub fn load_issues(&self) -> Result<BTreeMap<String, IssueRecord>> {
        let mut all = BTreeMap::new();
        for entry in fs::read_dir(self.root.join("state/issues"))?.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("json") {
                continue;
            }
            if let Some(record) = read_json::<IssueRecord>(&path)? {
                all.insert(record.id.clone(), record);
            }
        }
        Ok(all)
    }

    pub fn save_issue(&self, record: &IssueRecord) -> Result<()> {
        write_json(&self.issue_file(&record.id), record)
    }

    pub fn quota(&self) -> Result<QuotaState> {
        Ok(read_json(&self.root.join("state/quota.json"))?.unwrap_or_default())
    }
    pub fn save_quota(&self, quota: &QuotaState) -> Result<()> {
        write_json(&self.root.join("state/quota.json"), quota)
    }

    pub fn service(&self) -> Result<ServiceState> {
        Ok(read_json(&self.root.join("state/service.json"))?.unwrap_or_default())
    }
    pub fn save_service(&self, service: &ServiceState) -> Result<()> {
        write_json(&self.root.join("state/service.json"), service)
    }

    pub fn processes(&self) -> Result<Vec<Proc>> {
        Ok(read_json(&self.root.join("state/processes.json"))?.unwrap_or_default())
    }
    pub fn save_processes(&self, list: &[Proc]) -> Result<()> {
        write_json(&self.root.join("state/processes.json"), &list)
    }

    /// Everything kept for one issue besides its record: plan, verdicts, decisions, logs.
    pub fn artifacts(&self, id: &str) -> PathBuf {
        self.root.join("issues").join(id)
    }

    pub fn lock_file(&self) -> PathBuf {
        self.root.join("factory.lock")
    }

    /// The audit trail. One line per event; a torn last line after a crash is skipped by readers.
    pub fn event(&self, time: i64, issue: &str, kind: &str, data: serde_json::Value) {
        let line = serde_json::json!({ "time": crate::util::rfc3339(time), "issue": issue, "event": kind, "data": data });
        let _guard = self.log.lock().unwrap_or_else(|p| p.into_inner());
        if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(self.root.join("events.jsonl")) {
            let _ = writeln!(file, "{line}");
        }
    }

    pub fn push(&self, command: &Command) -> Result<()> {
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
        let name = format!("{nanos:032}-{}-{}.json", std::process::id(), SEQ.fetch_add(1, Ordering::Relaxed));
        atomic_write(&self.root.join("inbox").join(name), serde_json::to_string(command)?.as_bytes())
    }

    /// The commands handed in, oldest first, each with its file. The caller removes the file once the command is applied.
    pub fn inbox(&self) -> Result<Vec<(PathBuf, Command)>> {
        let mut files: Vec<PathBuf> = fs::read_dir(self.root.join("inbox"))?
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("json"))
            .collect();
        files.sort();
        let mut commands = Vec::new();
        for file in files {
            match read_json::<Command>(&file) {
                Ok(Some(command)) => commands.push((file, command)),
                // A file that cannot be read is dropped: it must not stop the service at every tick.
                _ => {
                    let _ = fs::remove_file(&file);
                }
            }
        }
        Ok(commands)
    }

    /// Takes every command exactly once.
    pub fn take_inbox(&self) -> Result<Vec<Command>> {
        let mut commands = Vec::new();
        for (file, command) in self.inbox()? {
            let _ = fs::remove_file(file);
            commands.push(command);
        }
        Ok(commands)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn records_and_commands_survive_a_new_process() {
        let dir = std::env::temp_dir().join(format!("sf-store-{}", crate::util::uuid_v4()));
        let store = Store::open(&dir).unwrap();
        let record = IssueRecord { id: "ISSUE-001".into(), phase: Phase::Implementing, exec: Exec::WaitingForQuota, wait: Some(Wait { until: 42, limit: "weekly".into(), reason: String::new() }), ..Default::default() };
        store.save_issue(&record).unwrap();
        store.push(&Command::Pause).unwrap();
        store.push(&Command::Answer { issue: "ISSUE-001".into(), text: "A wins".into() }).unwrap();
        fs::write(dir.join(DIR).join("inbox/zzz.json"), "{ torn").unwrap();

        let again = Store::open(&dir).unwrap();
        let loaded = &again.load_issues().unwrap()["ISSUE-001"];
        assert_eq!((loaded.phase, loaded.exec, loaded.wait.as_ref().unwrap().until), (Phase::Implementing, Exec::WaitingForQuota, 42));
        assert_eq!(again.take_inbox().unwrap(), [Command::Pause, Command::Answer { issue: "ISSUE-001".into(), text: "A wins".into() }]);
        assert!(again.take_inbox().unwrap().is_empty());
        let _ = fs::remove_dir_all(dir);
    }
}
