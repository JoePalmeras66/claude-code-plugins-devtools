//! One Claude Code session doing one stage for one issue. The controller starts it, reads its stream and
//! classifies how it ended; it never relies on the session to remember anything.
use crate::config::Claude;
use crate::quota::{classify, limit_name, ErrorClass, RateInfo};
use crate::util::{resolve_program, tail};
use serde_json::Value;
use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

#[derive(Debug, Clone, PartialEq)]
pub enum SessionMode {
    /// A new conversation under an id the controller chose and stored before the start.
    Fresh(String),
    /// Continue the stored conversation.
    Resume(String),
}

impl SessionMode {
    pub fn id(&self) -> &str {
        match self {
            SessionMode::Fresh(id) | SessionMode::Resume(id) => id,
        }
    }
}

#[derive(Debug, Clone)]
pub struct WorkerRequest {
    pub issue: String,
    pub role: String,
    pub cwd: PathBuf,
    pub prompt: String,
    /// JSON Schema of the answer the stage has to give.
    pub schema: Value,
    pub session: SessionMode,
    pub log: PathBuf,
}

#[derive(Debug, Clone, PartialEq)]
pub enum WorkerStatus {
    Completed(Value),
    /// A usage limit of the plan. `resets_at` is what the client reported, if it did.
    Quota { limit: String, resets_at: Option<i64> },
    Auth(String),
    /// The conversation to resume does not exist (any more).
    SessionMissing,
    /// The session would have been billed outside the subscription. It was stopped.
    Paid(String),
    Transient(String),
    /// Stopped on request of the controller (stop, pause). Not an attempt.
    Interrupted,
    /// Test fault: the controller dies while the worker runs.
    ControllerCrash,
}

#[derive(Debug, Clone)]
pub struct WorkerResult {
    pub status: WorkerStatus,
    /// The client accepted the session id: the conversation exists and can be resumed.
    pub session_started: bool,
    pub context_tokens: u64,
}

pub trait WorkerHooks {
    fn spawned(&self, pid: u32);
    fn exited(&self, pid: u32);
    fn rate(&self, info: &RateInfo);
    fn cancelled(&self) -> bool;
}

pub trait Worker: Send + Sync {
    fn run(&self, request: &WorkerRequest, hooks: &dyn WorkerHooks) -> WorkerResult;
}

/// Variables that would make the client bill an API account or a cloud provider instead of the subscription.
pub const PAID_ENV: &[&str] = &[
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "ANTHROPIC_BASE_URL",
    "ANTHROPIC_BEDROCK_BASE_URL",
    "ANTHROPIC_VERTEX_BASE_URL",
    "ANTHROPIC_VERTEX_PROJECT_ID",
    "ANTHROPIC_FOUNDRY_API_KEY",
    "ANTHROPIC_FOUNDRY_BASE_URL",
    "ANTHROPIC_FOUNDRY_RESOURCE",
    "AWS_BEARER_TOKEN_BEDROCK",
    "CLAUDE_CODE_USE_BEDROCK",
    "CLAUDE_CODE_USE_VERTEX",
    "CLAUDE_CODE_USE_FOUNDRY",
    // Would make the client wait inside the process instead of handing the limit to the controller.
    "CLAUDE_CODE_RETRY_WATCHDOG",
];

#[derive(Debug, PartialEq)]
pub enum Action {
    Continue,
    /// Stop the client now.
    Kill,
}

/// Reads the client's `stream-json` lines. Pure, so the recorded lines of a real client test it.
#[derive(Default)]
pub struct StreamParser {
    pub allow_paid: bool,
    session_started: bool,
    paid: Option<String>,
    rejected: Option<RateInfo>,
    result: Option<Value>,
    context_tokens: u64,
}

impl StreamParser {
    pub fn feed(&mut self, line: &str, mut on_rate: impl FnMut(&RateInfo)) -> Action {
        let Ok(message) = serde_json::from_str::<Value>(line) else { return Action::Continue };
        match message.get("type").and_then(Value::as_str).unwrap_or("") {
            "system" if message.get("subtype").and_then(Value::as_str) == Some("init") => {
                self.session_started = true;
                let source = message.get("apiKeySource").and_then(Value::as_str).unwrap_or("none");
                if source != "none" && !self.allow_paid {
                    self.paid = Some(format!("the client is signed in with \"{source}\", not with the subscription"));
                    return Action::Kill;
                }
            }
            "rate_limit_event" => {
                let info = RateInfo::from_json(message.get("rate_limit_info").unwrap_or(&Value::Null));
                on_rate(&info);
                if info.using_overage && !self.allow_paid {
                    // Extra usage is billed. The plan's limit is reached: stop before it costs anything more.
                    self.rejected = Some(info);
                    return Action::Kill;
                }
                if info.rejected() {
                    self.rejected = Some(info);
                }
            }
            "result" => {
                let usage = message.get("usage");
                let last = usage.and_then(|u| u.get("iterations")).and_then(Value::as_array).and_then(|i| i.last()).or(usage);
                if let Some(u) = last {
                    self.context_tokens = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"].iter().filter_map(|k| u.get(k).and_then(Value::as_u64)).sum();
                }
                self.result = Some(message);
            }
            _ => {}
        }
        Action::Continue
    }

    pub fn finish(self, exit: Option<i32>, stderr: &str) -> WorkerResult {
        let done = |status| WorkerResult { status, session_started: self.session_started, context_tokens: self.context_tokens };
        if let Some(reason) = self.paid {
            return done(WorkerStatus::Paid(reason));
        }
        let quota = |info: &RateInfo| WorkerStatus::Quota { limit: limit_name(&info.limit).into(), resets_at: (info.resets_at > 0).then_some(info.resets_at) };
        if stderr.contains("No conversation found") {
            return done(WorkerStatus::SessionMissing);
        }
        let Some(result) = &self.result else {
            if let Some(info) = &self.rejected {
                return done(quota(info));
            }
            return done(match classify(stderr, None) {
                ErrorClass::Limit { limit, resets_at } => WorkerStatus::Quota { limit, resets_at },
                ErrorClass::Auth => WorkerStatus::Auth(tail(stderr.trim(), 300).to_string()),
                ErrorClass::Other => WorkerStatus::Transient(format!("the client ended without a result (exit code {}): {}", exit.map_or("none".into(), |c| c.to_string()), tail(stderr.trim(), 300))),
            });
        };
        let text = result.get("result").and_then(Value::as_str).unwrap_or("").to_string();
        let is_error = result.get("is_error").and_then(Value::as_bool).unwrap_or(false) || result.get("subtype").and_then(Value::as_str).is_some_and(|s| s.starts_with("error"));
        if !is_error {
            if let Some(output) = result.get("structured_output").filter(|v| v.is_object()) {
                return done(WorkerStatus::Completed(output.clone()));
            }
            if let Some(output) = json_in(&text) {
                return done(WorkerStatus::Completed(output));
            }
            if let Some(info) = &self.rejected {
                return done(quota(info));
            }
            return done(WorkerStatus::Transient(format!("the worker ended without the structured answer: {}", tail(text.trim(), 300))));
        }
        if let Some(info) = &self.rejected {
            return done(quota(info));
        }
        let errors = result.get("errors").map(|e| e.to_string()).unwrap_or_default();
        let all = format!("{text}\n{errors}\n{stderr}");
        done(match classify(&all, result.get("api_error_status").and_then(Value::as_i64)) {
            ErrorClass::Limit { limit, resets_at } => WorkerStatus::Quota { limit, resets_at },
            ErrorClass::Auth => WorkerStatus::Auth(tail(all.trim(), 300).to_string()),
            ErrorClass::Other => WorkerStatus::Transient(tail(all.trim(), 400).to_string()),
        })
    }
}

/// The JSON object in a final message that is JSON, possibly inside a code fence.
fn json_in(text: &str) -> Option<Value> {
    let trimmed = text.trim();
    let body = trimmed.strip_prefix("```json").or_else(|| trimmed.strip_prefix("```")).map(|t| t.trim_end_matches("```")).unwrap_or(trimmed);
    serde_json::from_str::<Value>(body.trim()).ok().filter(Value::is_object)
}

/// The installed Claude Code client, headless.
pub struct HeadlessClaude {
    pub config: Claude,
    /// Passed as `--plugin-dir` when the plugin is not installed for the user.
    pub plugin_dir: Option<PathBuf>,
}

impl HeadlessClaude {
    pub fn args(&self, request: &WorkerRequest) -> Vec<String> {
        let c = &self.config;
        let mut args: Vec<String> = ["-p", "--output-format", "stream-json", "--verbose", "--permission-prompts", "none", "--permission-mode"].iter().map(|s| s.to_string()).collect();
        args.push(c.permission_mode.clone());
        args.push("--json-schema".into());
        args.push(request.schema.to_string());
        match &request.session {
            SessionMode::Fresh(id) => args.extend(["--session-id".into(), id.clone()]),
            SessionMode::Resume(id) => args.extend(["--resume".into(), id.clone()]),
        }
        if !c.model.is_empty() {
            args.extend(["--model".into(), c.model.clone()]);
        }
        // The verifier operates the user interface and may need the project's browser or device tools.
        if c.lean_context && request.role != "verifier" {
            args.push("--strict-mcp-config".into());
        }
        if let Some(dir) = &self.plugin_dir {
            args.extend(["--plugin-dir".into(), dir.to_string_lossy().into_owned()]);
        }
        args.extend(c.extra_args.iter().cloned());
        args
    }

    pub fn command(&self, request: &WorkerRequest) -> Command {
        let mut command = Command::new(resolve_program(&self.config.command));
        command.args(self.args(request)).current_dir(&request.cwd);
        for name in PAID_ENV {
            command.env_remove(name);
        }
        // The factory asks for the acceptance run itself, as a stage of its own.
        command.env("SOFTWARE_FACTORY_E2E_AUTO", "0");
        command.env("SOFTWARE_FACTORY_WORKER", &request.role);
        command
    }
}

pub use crate::util::kill_pid_tree;

fn kill_tree(child: &mut Child) {
    kill_pid_tree(child.id());
    let _ = child.kill();
}

impl Worker for HeadlessClaude {
    fn run(&self, request: &WorkerRequest, hooks: &dyn WorkerHooks) -> WorkerResult {
        let failed = |message: String| WorkerResult { status: WorkerStatus::Transient(message), session_started: false, context_tokens: 0 };
        if let Some(dir) = request.log.parent() {
            let _ = fs::create_dir_all(dir);
        }
        let stderr_path = request.log.with_extension("stderr");
        let stderr_file = match File::create(&stderr_path) {
            Ok(f) => f,
            Err(e) => return failed(format!("cannot write {}: {e}", stderr_path.display())),
        };
        let mut command = self.command(request);
        command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::from(stderr_file));
        #[cfg(unix)]
        {
            use std::os::unix::process::CommandExt;
            command.process_group(0);
        }
        let mut child = match command.spawn() {
            Ok(c) => c,
            Err(e) => return failed(format!("cannot start {}: {e}", self.config.command)),
        };
        let pid = child.id();
        hooks.spawned(pid);
        if let Some(mut stdin) = child.stdin.take() {
            // A client that ended at once has closed the pipe; its exit says why.
            let _ = stdin.write_all(request.prompt.as_bytes());
        }
        let stdout = child.stdout.take().expect("stdout is piped");
        let (tx, rx) = mpsc::channel::<String>();
        let reader = std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(|l| l.ok()) {
                if tx.send(line).is_err() {
                    break;
                }
            }
        });
        let mut log = OpenOptions::new().create(true).append(true).open(&request.log).ok();
        let mut parser = StreamParser { allow_paid: false, ..Default::default() };
        let started = Instant::now();
        let mut last_line = Instant::now();
        let total = Duration::from_secs(self.config.phase_timeout_minutes * 60);
        let stall = Duration::from_secs(self.config.stall_timeout_minutes * 60);
        let mut stopped: Option<WorkerStatus> = None;
        loop {
            match rx.recv_timeout(Duration::from_millis(500)) {
                Ok(line) => {
                    last_line = Instant::now();
                    if let Some(file) = log.as_mut() {
                        let _ = writeln!(file, "{line}");
                    }
                    if parser.feed(&line, |info| hooks.rate(info)) == Action::Kill {
                        kill_tree(&mut child);
                        break;
                    }
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    if hooks.cancelled() {
                        stopped = Some(WorkerStatus::Interrupted);
                    } else if started.elapsed() > total {
                        stopped = Some(WorkerStatus::Transient(format!("no result after {} minutes", self.config.phase_timeout_minutes)));
                    } else if last_line.elapsed() > stall {
                        stopped = Some(WorkerStatus::Transient(format!("no output for {} minutes", self.config.stall_timeout_minutes)));
                    }
                    if stopped.is_some() {
                        kill_tree(&mut child);
                        break;
                    }
                }
            }
        }
        let exit = child.wait().ok().and_then(|s| s.code());
        drop(rx);
        let _ = reader.join();
        hooks.exited(pid);
        let stderr = fs::read_to_string(&stderr_path).unwrap_or_default();
        let mut result = parser.finish(exit, &stderr);
        if let Some(status) = stopped {
            result.status = status;
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const INIT: &str = r#"{"type":"system","subtype":"init","session_id":"75bf8041-6288-4a1d-b454-881c65ad65da","model":"claude-haiku-5-5","permissionMode":"default","apiKeySource":"none","claude_code_version":"2.1.358"}"#;
    const RATE: &str = r#"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1798843800,"rateLimitType":"five_hour","overageStatus":"rejected","overageDisabledReason":"org_level_disabled","isUsingOverage":false,"unifiedWindows":{"five_hour":{"utilization":0.12,"resetsAt":1798843800,"status":"allowed"},"seven_day":{"utilization":0.03,"resetsAt":1799398800,"status":"allowed"}}}}"#;

    fn finish(lines: &[&str], exit: i32, stderr: &str) -> (WorkerResult, Vec<RateInfo>, bool) {
        let mut parser = StreamParser::default();
        let mut rates = Vec::new();
        let mut killed = false;
        for line in lines {
            if parser.feed(line, |info| rates.push(info.clone())) == Action::Kill {
                killed = true;
                break;
            }
        }
        (parser.finish(Some(exit), stderr), rates, killed)
    }

    #[test]
    fn a_recorded_run_of_the_real_client_completes_with_its_structured_answer() {
        let result = r#"{"type":"result","subtype":"success","is_error":false,"result":"{\"status\":\"done\",\"summary\":\"OK\"}","structured_output":{"status":"done","summary":"OK"},"api_error_status":null,"num_turns":2,"usage":{"input_tokens":2,"cache_creation_input_tokens":72262,"cache_read_input_tokens":0,"iterations":[{"input_tokens":2,"cache_read_input_tokens":0,"cache_creation_input_tokens":72262}]}}"#;
        let (out, rates, killed) = finish(&[INIT, "not json", RATE, result], 0, "");
        assert_eq!(out.status, WorkerStatus::Completed(json!({"status": "done", "summary": "OK"})));
        assert!(out.session_started && !killed);
        assert_eq!(out.context_tokens, 72264);
        assert_eq!(rates[0].windows.len(), 2);
    }

    #[test]
    fn limits_are_told_from_failures_in_every_shape_the_client_reports_them() {
        let rejected = r#"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1799398800,"rateLimitType":"seven_day"}}"#;
        let error = r#"{"type":"result","subtype":"success","is_error":true,"result":"You've hit your weekly limit · resets Mon 12:00am","api_error_status":429}"#;
        assert_eq!(finish(&[INIT, rejected, error], 1, "").0.status, WorkerStatus::Quota { limit: "weekly".into(), resets_at: Some(1799398800) });
        // Without the event the text decides, and the reset time is unknown.
        assert_eq!(finish(&[INIT, error], 1, "").0.status, WorkerStatus::Quota { limit: "weekly".into(), resets_at: None });
        // The client died right after the rejection.
        assert_eq!(finish(&[INIT, rejected], 1, "").0.status, WorkerStatus::Quota { limit: "weekly".into(), resets_at: Some(1799398800) });
        let session = r#"{"type":"result","subtype":"success","is_error":true,"result":"You've hit your session limit · resets 3:45pm"}"#;
        assert_eq!(finish(&[INIT, session], 1, "").0.status, WorkerStatus::Quota { limit: "five_hour".into(), resets_at: None });
        let login = r#"{"type":"result","subtype":"success","is_error":true,"result":"Failed to authenticate: OAuth token revoked. Please log in again or contact your administrator."}"#;
        assert!(matches!(finish(&[INIT, login], 1, "").0.status, WorkerStatus::Auth(_)));
        let overloaded = r#"{"type":"result","subtype":"error_during_execution","is_error":true,"result":"API Error: 529 Overloaded","api_error_status":529}"#;
        assert!(matches!(finish(&[INIT, overloaded], 1, "").0.status, WorkerStatus::Transient(_)));
        let missing = r#"{"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":0}"#;
        let out = finish(&[missing], 1, "No conversation found with session ID: 11111111-2222-4333-8444-555555555555\n").0;
        assert_eq!((out.status, out.session_started), (WorkerStatus::SessionMissing, false));
        assert!(matches!(finish(&[], 1, "Error: Session ID x is already in use.").0.status, WorkerStatus::Transient(_)));
    }

    #[test]
    fn paid_usage_stops_the_client_at_once() {
        let key = INIT.replace(r#""apiKeySource":"none""#, r#""apiKeySource":"ANTHROPIC_API_KEY""#);
        let (out, _, killed) = finish(&[&key], 1, "");
        assert!(killed && matches!(out.status, WorkerStatus::Paid(_)));
        let overage = r#"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1798843800,"rateLimitType":"five_hour","isUsingOverage":true}}"#;
        let (out, _, killed) = finish(&[INIT, overage], 1, "");
        assert!(killed);
        assert_eq!(out.status, WorkerStatus::Quota { limit: "five_hour".into(), resets_at: Some(1798843800) });
    }

    #[test]
    fn the_client_is_started_on_the_subscription_with_a_session_the_controller_knows() {
        let claude = HeadlessClaude { config: Claude::default(), plugin_dir: None };
        let mut request = WorkerRequest { issue: "ISSUE-001".into(), role: "implementer".into(), cwd: ".".into(), prompt: String::new(), schema: json!({"type": "object"}), session: SessionMode::Fresh("abc".into()), log: "x.jsonl".into() };
        let args = claude.args(&request);
        assert!(args.windows(2).any(|w| w == ["--session-id", "abc"]) && args.contains(&"--strict-mcp-config".to_string()));
        assert!(args.windows(2).any(|w| w == ["--permission-prompts", "none"]));
        request.session = SessionMode::Resume("abc".into());
        request.role = "verifier".into();
        let args = claude.args(&request);
        assert!(args.windows(2).any(|w| w == ["--resume", "abc"]) && !args.contains(&"--strict-mcp-config".to_string()));
        let command = claude.command(&request);
        let removed: Vec<String> = command.get_envs().filter(|(_, v)| v.is_none()).map(|(k, _)| k.to_string_lossy().into_owned()).collect();
        for name in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX"] {
            assert!(removed.contains(&name.to_string()), "{name} must not reach the client");
        }
    }
}
