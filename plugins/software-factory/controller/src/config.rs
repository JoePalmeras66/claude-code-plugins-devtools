//! `factory.toml` in the project root. Every key has a default, so a project without the file runs too.
use crate::util::{err, Error, Result};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::Path;

pub const FILE: &str = "factory.toml";

macro_rules! section {
    ($name:ident { $($field:ident : $ty:ty = $default:expr),* $(,)? }) => {
        #[derive(Debug, Clone, Serialize, Deserialize)]
        #[serde(default)]
        pub struct $name { $(pub $field: $ty),* }
        impl Default for $name {
            fn default() -> Self { $name { $($field: $default),* } }
        }
    };
}

section!(Project {
    spec_dir: String = "specs".into(),
    integration_branch: String = "develop".into(),
    release_branch: String = "master".into(),
    remote: String = "origin".into(),
});
section!(Plugin { name: String = "software-factory".into(), dir: String = String::new() });
section!(Factory {
    mode: String = "autonomous".into(),
    continuous: bool = true,
    stop_when_queue_empty: bool = false,
    poll_seconds: u64 = 15,
});
section!(Orchestration { runtime: String = "headless".into(), controller: String = "rust".into(), fresh_context_per_stage: bool = true });
section!(DecisionPolicy {
    auto_resolve: bool = true,
    use_specialists_on_demand: bool = true,
    allow_valid_assumptions: bool = true,
    record_decisions: bool = true,
    allow_acceptance_criteria_changes: bool = false,
    escalate_unresolvable_issues: bool = true,
    max_decision_rounds: u32 = 3,
});
section!(Recovery {
    max_fix_attempts: u32 = 3,
    max_alternative_approaches: u32 = 1,
    max_transient_retries: u32 = 5,
    persistent_state: bool = true,
    resume_after_crash: bool = true,
    resume_after_reboot: bool = true,
    skip_blocked_issues: bool = true,
    prefer_existing_session: bool = true,
    fresh_context_fallback: bool = true,
    quota_counts_as_failure: bool = false,
});
section!(Context {
    fresh_session_per_stage: bool = true,
    structured_handoffs: bool = true,
    full_transcript_handoff: bool = false,
    max_resume_context_tokens: u64 = 150_000,
});
section!(Claude {
    command: String = "claude".into(),
    authentication: String = "subscription".into(),
    api_key_fallback: bool = false,
    paid_usage_fallback: bool = false,
    auto_resume: bool = true,
    permission_mode: String = "auto".into(),
    model: String = String::new(),
    lean_context: bool = true,
    extra_args: Vec<String> = Vec::new(),
    phase_timeout_minutes: u64 = 180,
    stall_timeout_minutes: u64 = 30,
});
section!(Quota {
    handle_five_hour_limit: bool = true,
    handle_weekly_limit: bool = true,
    handle_model_specific_limit: bool = true,
    pause_on_limit: bool = true,
    resume_on_reset: bool = true,
    conserve_threshold_percent: u32 = 80,
    checkpoint_threshold_percent: u32 = 95,
    resume_margin_seconds: i64 = 60,
    unknown_reset_backoff_minutes: Vec<i64> = vec![5, 10, 20, 40, 60],
});
/// The most issues the factory works on at the same time. Only issues that do not depend on each other run in parallel.
pub const MAX_PARALLEL_ISSUES: usize = 5;

section!(Execution { max_parallel_issues: usize = MAX_PARALLEL_ISSUES, max_parallel_e2e: usize = 1, max_issues: u64 = 0 });
section!(Development {
    base_branch: String = String::new(),
    verification: String = "local".into(),
    e2e_required: bool = true,
    local_verification_required: bool = true,
    auto_merge: bool = true,
    github_ci: bool = false,
});
section!(Gates { commands: Vec<String> = Vec::new(), timeout_minutes: u64 = 60 });
section!(Notify { command: String = String::new() });

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct Release {
    #[serde(alias = "source_branch")]
    pub source: String,
    #[serde(alias = "target_branch")]
    pub target: String,
    pub github_ci: bool,
    pub full_regression: bool,
    pub require_ci_success: bool,
    pub ci_timeout_minutes: u64,
    /// Commands of the local release gate, run on the release candidate before the merge.
    pub commands: Vec<String>,
}
impl Default for Release {
    fn default() -> Self {
        Release { source: String::new(), target: String::new(), github_ci: true, full_regression: true, require_ci_success: true, ci_timeout_minutes: 120, commands: Vec::new() }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Config {
    pub project: Project,
    pub plugin: Plugin,
    pub factory: Factory,
    pub orchestration: Orchestration,
    pub decision_policy: DecisionPolicy,
    pub recovery: Recovery,
    pub context: Context,
    pub claude: Claude,
    pub quota: Quota,
    pub execution: Execution,
    pub development: Development,
    pub gates: Gates,
    pub release: Release,
    pub notify: Notify,
}

impl Config {
    pub fn load(root: &Path) -> Result<Config> {
        let path = root.join(FILE);
        let config = match fs::read_to_string(&path) {
            Ok(text) => Config::parse(&text).map_err(|e| Error::Msg(format!("{}: {e}", path.display())))?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Config::default().normalized(),
            Err(e) => return Err(e.into()),
        };
        config.validate()?;
        Ok(config)
    }

    pub fn parse(text: &str) -> Result<Config> {
        let config: Config = toml::from_str(text).map_err(|e| Error::Msg(e.to_string()))?;
        Ok(config.normalized())
    }

    /// One name for each branch, whichever section named it.
    fn normalized(mut self) -> Config {
        if !self.development.base_branch.is_empty() {
            self.project.integration_branch = self.development.base_branch.clone();
        }
        if self.release.source.is_empty() {
            self.release.source = self.project.integration_branch.clone();
        }
        if self.release.target.is_empty() {
            self.release.target = self.project.release_branch.clone();
        } else {
            self.project.release_branch = self.release.target.clone();
        }
        self.development.base_branch = self.project.integration_branch.clone();
        self
    }

    /// Refuses settings that would give up a guarantee of the factory instead of silently ignoring them.
    pub fn validate(&self) -> Result<()> {
        let c = self;
        if c.plugin.name != "software-factory" {
            return err("plugin.name must be \"software-factory\": the factory uses no other plugin");
        }
        if c.orchestration.runtime != "headless" {
            return err(format!(
                "orchestration.runtime = \"{}\" is not available: this controller starts workers with the headless Claude Code client (\"headless\")",
                c.orchestration.runtime
            ));
        }
        if c.claude.authentication != "subscription" || c.claude.api_key_fallback || c.claude.paid_usage_fallback {
            return err("claude: only authentication = \"subscription\" without api_key_fallback and paid_usage_fallback is supported; the factory never switches to paid usage");
        }
        if c.development.github_ci {
            return err("development.github_ci must be false: issue pull requests are verified locally, GitHub CI runs for the release pull request only");
        }
        if c.decision_policy.allow_acceptance_criteria_changes {
            return err("decision_policy.allow_acceptance_criteria_changes must be false: acceptance criteria are changed by a person only");
        }
        if c.execution.max_parallel_e2e != 1 {
            return err("execution.max_parallel_e2e must be 1: integration and acceptance run one issue at a time");
        }
        if !(1..=MAX_PARALLEL_ISSUES).contains(&c.execution.max_parallel_issues) {
            return err(format!("execution.max_parallel_issues must be between 1 and {MAX_PARALLEL_ISSUES}: at most {MAX_PARALLEL_ISSUES} independent issues are worked on at the same time"));
        }
        if !c.recovery.persistent_state || !c.recovery.resume_after_crash {
            return err("recovery.persistent_state and recovery.resume_after_crash cannot be turned off");
        }
        if c.recovery.quota_counts_as_failure {
            return err("recovery.quota_counts_as_failure must be false: a usage limit is a pause, not a failed attempt");
        }
        if c.quota.conserve_threshold_percent > c.quota.checkpoint_threshold_percent || c.quota.checkpoint_threshold_percent > 100 {
            return err("quota: conserve_threshold_percent <= checkpoint_threshold_percent <= 100 is required");
        }
        if c.quota.unknown_reset_backoff_minutes.is_empty() || c.quota.unknown_reset_backoff_minutes.iter().any(|m| *m <= 0) {
            return err("quota.unknown_reset_backoff_minutes needs at least one positive value");
        }
        if c.project.integration_branch == c.project.release_branch {
            return err("project.integration_branch and project.release_branch must differ");
        }
        if !["acceptEdits", "auto", "bypassPermissions", "manual", "dontAsk", "plan"].contains(&c.claude.permission_mode.as_str()) {
            return err(format!("claude.permission_mode \"{}\" is not a mode of the Claude Code client", c.claude.permission_mode));
        }
        Ok(())
    }
}

/// What `factory init` writes: the defaults, spelled out.
pub const TEMPLATE: &str = r#"# Software factory. Every key is optional; these are the defaults.

[project]
spec_dir = "specs"
integration_branch = "develop"
release_branch = "master"

[factory]
mode = "autonomous"
continuous = true
stop_when_queue_empty = false   # true: `factory start` ends when nothing is left to do
poll_seconds = 15

[decision_policy]
auto_resolve = true
use_specialists_on_demand = true
allow_acceptance_criteria_changes = false
max_decision_rounds = 3

[recovery]
max_fix_attempts = 3
max_alternative_approaches = 1
max_transient_retries = 5
prefer_existing_session = true
fresh_context_fallback = true

[claude]
command = "claude"
authentication = "subscription"
api_key_fallback = false
paid_usage_fallback = false
permission_mode = "auto"        # what workers may do without asking: acceptEdits, auto, dontAsk, bypassPermissions
model = ""                      # empty: the client's default model
lean_context = true             # workers other than the verifier start without MCP servers
phase_timeout_minutes = 180
stall_timeout_minutes = 30

[quota]
conserve_threshold_percent = 80
checkpoint_threshold_percent = 95
resume_margin_seconds = 60
unknown_reset_backoff_minutes = [5, 10, 20, 40, 60]

[execution]
max_parallel_issues = 5         # independent issues at the same time: 1 to 5
max_parallel_e2e = 1
max_issues = 0                  # 0: no limit per start

[development]
github_ci = false
auto_merge = true

[gates]
# Commands that must end with exit code 0 in the issue's worktree before anything is merged.
commands = []
timeout_minutes = 60

[release]
source = "develop"
target = "master"
github_ci = true
require_ci_success = true
ci_timeout_minutes = 120
commands = []                   # optional local release gate, run on the release candidate before the merge

[notify]
# Optional: a command that is run when an issue needs a person. It gets FACTORY_ISSUE and FACTORY_MESSAGE.
command = ""
"#;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn template_is_the_default_and_guarantees_cannot_be_turned_off() {
        let from_template = Config::parse(TEMPLATE).unwrap();
        from_template.validate().unwrap();
        let default = Config::default().normalized();
        assert_eq!(serde_json::to_value(&from_template).unwrap(), serde_json::to_value(&default).unwrap());
        for bad in [
            "[claude]\napi_key_fallback = true",
            "[claude]\npaid_usage_fallback = true",
            "[development]\ngithub_ci = true",
            "[decision_policy]\nallow_acceptance_criteria_changes = true",
            "[orchestration]\nruntime = \"herdr\"",
            "[plugin]\nname = \"issue-workflow\"",
            "[recovery]\nquota_counts_as_failure = true",
            "[execution]\nmax_parallel_issues = 0",
            "[execution]\nmax_parallel_issues = 6",
        ] {
            assert!(Config::parse(bad).unwrap().validate().is_err(), "{bad}");
        }
        let aliased = Config::parse("[development]\nbase_branch = \"dev\"\n[release]\nsource_branch = \"dev\"\ntarget_branch = \"main\"").unwrap();
        assert_eq!((aliased.project.integration_branch.as_str(), aliased.project.release_branch.as_str()), ("dev", "main"));
    }
}
