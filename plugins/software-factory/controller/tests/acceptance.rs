//! Acceptance tests of the factory itself. The real controller runs against real git repositories, a
//! simulated Claude client and a clock the test moves; a week of waiting takes no time.
use factory::clock::{Clock, TestClock};
use factory::config::Config;
use factory::engine::{Engine, Fault};
use factory::quota::RateInfo;
use factory::release::{self, Options, State};
use factory::service::Exit;
use factory::store::{Command, Exec, IssueRecord, Phase, Proc, Store};
use factory::testkit::{Call, LocalForge, Outcome, SimWorker, Step};
use factory::util::{uuid_v4, Error};
use factory::vcs;
use factory::worker::{HeadlessClaude, Worker, WorkerRequest, WorkerStatus};
use serde_json::{json, Value};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

fn git(dir: &Path, args: &[&str]) -> String {
    vcs::git(dir, args).unwrap_or_else(|e| panic!("{e}"))
}

struct Lab {
    dir: PathBuf,
    root: PathBuf,
    origin: PathBuf,
    clock: TestClock,
    worker: Arc<SimWorker>,
    forge: Arc<LocalForge>,
    cfg: Config,
}

impl Lab {
    /// A project on `develop` with a remote that also has `master`, and nothing else.
    fn new(name: &str) -> Lab {
        let dir = std::env::temp_dir().join(format!("sf-{name}-{}", &uuid_v4()[..8]));
        fs::create_dir_all(&dir).unwrap();
        let (origin, root) = (dir.join("origin.git"), dir.join("project"));
        git(&dir, &["init", "-q", "--bare", "--initial-branch=develop", "origin.git"]);
        git(&dir, &["init", "-q", "--initial-branch=develop", "project"]);
        for (key, value) in [("user.name", "Factory Test"), ("user.email", "factory@example.invalid"), ("commit.gpgsign", "false"), ("core.autocrlf", "false")] {
            git(&root, &["config", key, value]);
        }
        fs::write(root.join("README.md"), "# Project\n").unwrap();
        git(&root, &["add", "-A"]);
        git(&root, &["commit", "-q", "-m", "chore: start"]);
        git(&root, &["remote", "add", "origin", &origin.to_string_lossy()]);
        git(&root, &["push", "-q", "-u", "origin", "develop"]);
        git(&root, &["push", "-q", "origin", "develop:master"]);
        git(&root, &["fetch", "-q", "origin"]);
        let clock = TestClock::new(1_800_000_000);
        let worker = Arc::new(SimWorker::new(Arc::new(clock.clone()), dir.join("client-sessions.json")));
        let forge = Arc::new(LocalForge::new(origin.clone(), dir.join("pull-requests.json")));
        let mut cfg = Config::parse("").unwrap();
        cfg.factory.stop_when_queue_empty = true;
        cfg.factory.poll_seconds = 600;
        Lab { dir, root, origin, clock, worker, forge, cfg }
    }

    /// An issue file with one acceptance criterion (A1) and one test (T1), as a person hands it in.
    fn issue(&self, number: u32, priority: u8, depends_on: &[u32]) {
        let deps: Vec<String> = depends_on.iter().map(|n| format!("ISSUE-{n:03}")).collect();
        let text = format!(
            "# ISSUE-{number:03} – Feature {number}\n\n## Metadata\n```yaml\nstatus: open\npriority: P{priority}\ndepends_on: [{}]\n```\n\n## Acceptance criteria\n- [ ] The feature works\n\n## Tests / Verification\n- [ ] The check passes\n",
            deps.join(", ")
        );
        fs::create_dir_all(self.root.join("specs")).unwrap();
        fs::write(self.root.join(format!("specs/ISSUE-{number:03}.md")), text).unwrap();
    }

    fn engine(&self, worker: Arc<dyn Worker>, fault: Option<Fault>) -> Arc<Engine> {
        let mut engine = Engine::open(&self.root, self.cfg.clone(), Arc::new(self.clock.clone()), worker, self.forge.clone(), None).unwrap();
        engine.quiet = true;
        engine.fault = fault;
        Arc::new(engine)
    }

    /// One life of the controller process, from start to its end.
    fn drive(&self, engine: Arc<Engine>, halt: &dyn Fn(&Engine) -> bool) -> factory::util::Result<Exit> {
        let (started, rounds) = (Instant::now(), AtomicUsize::new(0));
        engine.run(&|e| {
            if rounds.fetch_add(1, Ordering::SeqCst) > 100_000 || started.elapsed() > Duration::from_secs(240) {
                panic!("the factory did not come to rest:\n{}", self.summary());
            }
            halt(e)
        })
    }

    fn run(&self) -> Exit {
        self.drive(self.engine(self.worker.clone(), None), &|_| false).unwrap()
    }

    /// Runs until the condition holds, then the process is gone without a goodbye.
    fn run_until(&self, halt: &dyn Fn(&Engine) -> bool) -> Exit {
        self.drive(self.engine(self.worker.clone(), None), halt).unwrap()
    }

    fn store(&self) -> Store {
        Store::open(&self.root).unwrap()
    }

    fn record(&self, id: &str) -> IssueRecord {
        self.store().load_issues().unwrap().remove(id).unwrap_or_else(|| panic!("no record {id}"))
    }

    fn summary(&self) -> String {
        let issues = self.store().load_issues().unwrap();
        issues.values().map(|r| format!("{} {} {} wait={:?} blocker={:?}", r.id, r.phase.name(), r.exec.name(), r.wait, r.blocker.as_ref().map(|b| &b.problem))).collect::<Vec<_>>().join("\n")
    }

    /// A file as the remote has it on a branch.
    fn remote_file(&self, branch: &str, path: &str) -> Option<String> {
        let out = vcs::git_try(&self.origin, &["show", &format!("{branch}:{path}")]).unwrap();
        out.ok().then_some(out.stdout)
    }

    fn on_develop(&self, path: &str) -> Option<String> {
        self.remote_file("develop", path)
    }

    fn events(&self, kind: &str) -> Vec<Value> {
        let text = fs::read_to_string(self.root.join(".claude/factory/events.jsonl")).unwrap_or_default();
        text.lines().filter_map(|l| serde_json::from_str::<Value>(l).ok()).filter(|e| e["event"] == kind).collect()
    }

    fn calls(&self, role: &str) -> Vec<Call> {
        self.worker.calls().into_iter().filter(|c| c.role == role).collect()
    }

    fn worktree(&self, number: u32) -> PathBuf {
        self.root.join(format!(".claude/worktrees/issue-{number:03}"))
    }

    fn assert_done(&self, id: &str) -> IssueRecord {
        let record = self.record(id);
        assert_eq!((record.phase, record.exec), (Phase::Done, Exec::Completed), "{}", self.summary());
        record
    }
}

impl Drop for Lab {
    fn drop(&mut self) {
        if !std::thread::panicking() {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }
}

fn waits_for_quota(id: &'static str) -> impl Fn(&Engine) -> bool {
    move |e| e.issues().get(id).is_some_and(|r| r.exec == Exec::WaitingForQuota)
}

fn half_done(request: &WorkerRequest) {
    fs::create_dir_all(request.cwd.join("src")).unwrap();
    fs::write(request.cwd.join("src/half.txt"), "half\n").unwrap();
}

fn limit(kind: &'static str, resets_in: Option<i64>) -> Step {
    Step::new(Outcome::Limit { limit: kind, resets_in })
}

const HOUR: i64 = 3600;
const DAY: i64 = 86_400;

// ---------------------------------------------------------------- usage limits of the plan

#[test]
fn a_five_hour_limit_during_planning_pauses_and_planning_continues_after_the_reset() {
    let lab = Lab::new("limit-planning");
    lab.issue(1, 2, &[]);
    lab.worker.push("planner", limit("five_hour", Some(3 * HOUR)));
    let start = lab.clock.now();

    assert_eq!(lab.run_until(&waits_for_quota("ISSUE-001")), Exit::Halted);
    let paused = lab.record("ISSUE-001");
    assert_eq!((paused.phase, paused.exec), (Phase::Planning, Exec::WaitingForQuota));
    let wait = paused.wait.clone().unwrap();
    // The reset time is the client's, not a flat five hours.
    assert_eq!((wait.limit.as_str(), wait.until), ("five_hour", start + 3 * HOUR + 60));
    assert_eq!((paused.transient_retries, paused.fix_attempts, paused.decision_rounds), (0, 0, 0));
    assert!(paused.session.as_ref().unwrap().started);

    assert_eq!(lab.run(), Exit::QueueEmpty);
    lab.assert_done("ISSUE-001");
    let planners = lab.calls("planner");
    assert_eq!(planners.len(), 2);
    assert!(!planners[0].resume && planners[1].resume, "the stored session is continued");
    assert_eq!(planners[0].session, planners[1].session);
    assert!(planners[1].time >= start + 3 * HOUR + 60, "no attempt before the reset");
    assert!(lab.on_develop("src/issue_1.txt").is_some());
}

#[test]
fn an_interruption_with_uncommitted_changes_loses_nothing() {
    let lab = Lab::new("uncommitted");
    lab.issue(1, 2, &[]);
    lab.worker.push("implementer", limit("five_hour", Some(HOUR / 2)).with(half_done));

    assert_eq!(lab.run_until(&waits_for_quota("ISSUE-001")), Exit::Halted);
    let paused = lab.record("ISSUE-001");
    assert_eq!(paused.phase, Phase::Implementing);
    assert!(paused.interrupted);
    assert!(git(&lab.worktree(1), &["status", "--short", "--untracked-files=all"]).contains("src/half.txt"), "the half-done work stays in the work tree, uncommitted");

    assert_eq!(lab.run(), Exit::QueueEmpty);
    lab.assert_done("ISSUE-001");
    let implementers = lab.calls("implementer");
    assert_eq!(implementers.len(), 2);
    assert!(implementers[1].resume && implementers[1].prompt.contains("src/half.txt"), "the worker is told what is already there");
    assert_eq!(lab.on_develop("src/half.txt").as_deref(), Some("half\n"));
    assert!(lab.on_develop("src/issue_1.txt").is_some());
    assert_eq!(lab.calls("planner").len(), 1, "the plan is reused, not made again");
}

#[test]
fn a_weekly_limit_during_the_acceptance_is_waited_out_and_is_not_a_failed_attempt() {
    let lab = Lab::new("weekly");
    lab.issue(1, 2, &[]);
    lab.worker.push("verifier", limit("weekly", Some(6 * DAY)));
    let start = lab.clock.now();

    // One start: the service waits for days and goes on by itself.
    assert_eq!(lab.run(), Exit::QueueEmpty);
    let done = lab.assert_done("ISSUE-001");
    assert_eq!((done.fix_attempts, done.alt_attempts, done.transient_retries), (0, 0, 0));
    assert_eq!(lab.worker.count("fixer"), 0);
    let verifiers = lab.calls("verifier");
    assert_eq!(verifiers.len(), 2);
    assert!(verifiers[1].time >= start + 6 * DAY + 60);
    // After a weekly pause the stage starts from a fresh context with the checkpoint.
    assert!(!verifiers[1].resume && verifiers[1].prompt.contains("## Checkpoint"));
    let waits = lab.events("waiting_for_quota");
    assert_eq!((waits.len(), &waits[0]["data"]["limit"], &waits[0]["data"]["reset_known"]), (1, &json!("weekly"), &json!(true)));
}

#[test]
fn without_a_reset_time_the_factory_tries_again_with_growing_pauses_until_it_can_continue() {
    let lab = Lab::new("backoff");
    lab.issue(1, 2, &[]);
    lab.worker.push("implementer", limit("unknown", None));
    lab.worker.push("implementer", limit("unknown", None));

    assert_eq!(lab.run(), Exit::QueueEmpty);
    let done = lab.assert_done("ISSUE-001");
    assert_eq!(done.transient_retries, 0);
    let times: Vec<i64> = lab.calls("implementer").iter().map(|c| c.time).collect();
    assert_eq!(times.len(), 3);
    assert!(times[1] - times[0] >= 5 * 60 && times[2] - times[1] >= 10 * 60, "{times:?}");
    assert!(lab.events("waiting_for_quota").iter().all(|e| e["data"]["reset_known"] == false));
    assert_eq!(lab.store().quota().unwrap().backoff_step, 0, "a successful run ends the backoff");
}

#[test]
fn nothing_new_is_started_when_the_usage_is_close_to_the_limit() {
    let mut lab = Lab::new("threshold");
    lab.issue(1, 1, &[]);
    lab.issue(2, 2, &[1]);
    lab.issue(3, 3, &[]);
    lab.cfg.execution.max_parallel_issues = 1;
    let reset = lab.clock.now() + 2 * HOUR;
    let nearly_used = RateInfo { status: "allowed".into(), limit: "five_hour".into(), resets_at: reset, using_overage: false, windows: vec![("five_hour".into(), 0.96, reset)] };
    lab.worker.push("planner@ISSUE-001", Step::new(Outcome::Default).rate(nearly_used));

    assert_eq!(lab.run(), Exit::QueueEmpty);
    for id in ["ISSUE-001", "ISSUE-002", "ISSUE-003"] {
        lab.assert_done(id);
    }
    // The issue that runs is finished; the next ones wait for the window to reset.
    let first_of = |id: &str| lab.worker.calls().into_iter().find(|c| c.issue == id).unwrap().time;
    assert!(first_of("ISSUE-001") < reset);
    assert!(first_of("ISSUE-002") >= reset && first_of("ISSUE-003") >= reset);
}

// ---------------------------------------------------------------- crash, reboot, lost session

#[test]
fn a_crash_of_the_controller_during_a_quota_pause_changes_nothing() {
    let lab = Lab::new("crash-pause");
    lab.issue(1, 2, &[]);
    lab.worker.push("implementer", limit("five_hour", Some(2 * HOUR)).with(half_done));
    let start = lab.clock.now();

    assert_eq!(lab.run_until(&waits_for_quota("ISSUE-001")), Exit::Halted);
    // All of it is on disk: the new process knows the limit and when it ends.
    let quota = lab.store().quota().unwrap();
    assert_eq!(quota.exhausted.get("five_hour"), Some(&(start + 2 * HOUR + 60)));

    assert_eq!(lab.run(), Exit::QueueEmpty);
    lab.assert_done("ISSUE-001");
    let implementers = lab.calls("implementer");
    assert_eq!(implementers.len(), 2);
    assert!(implementers[1].time >= start + 2 * HOUR + 60, "the new process waits for the reset as well");
    assert!(implementers[1].resume);
    assert_eq!(lab.calls("planner").len(), 1);
    assert_eq!(lab.on_develop("src/half.txt").as_deref(), Some("half\n"));
}

#[test]
fn a_crash_of_the_controller_while_a_worker_runs_is_resumed_from_the_stored_state() {
    let lab = Lab::new("crash-worker");
    lab.issue(1, 2, &[]);
    lab.worker.push("implementer", Step::new(Outcome::Status(WorkerStatus::ControllerCrash)).with(half_done));

    let crashed = lab.drive(lab.engine(lab.worker.clone(), None), &|_| false);
    assert!(matches!(crashed, Err(Error::Crash(_))));
    let left = lab.record("ISSUE-001");
    assert_eq!((left.phase, left.exec), (Phase::Implementing, Exec::Running), "the record is as the dead process left it");
    assert!(!left.owner.is_empty());

    assert_eq!(lab.run(), Exit::QueueEmpty);
    lab.assert_done("ISSUE-001");
    let recovered = &lab.events("started")[1]["data"]["recovered"];
    assert_eq!(recovered[0]["issue"], "ISSUE-001");
    let implementers = lab.calls("implementer");
    assert_eq!(implementers.len(), 2);
    assert!(implementers[1].resume && implementers[1].prompt.contains("src/half.txt"));
    assert_eq!(lab.on_develop("src/half.txt").as_deref(), Some("half\n"));
}

#[test]
fn a_reboot_during_a_quota_pause_is_followed_by_the_same_stage() {
    let lab = Lab::new("reboot");
    lab.issue(1, 2, &[]);
    lab.worker.push("verifier", limit("five_hour", Some(HOUR)));

    assert_eq!(lab.run_until(&waits_for_quota("ISSUE-001")), Exit::Halted);
    // The machine is off for hours. What it leaves: stale process entries, an old lock file, an old service record.
    lab.clock.advance(7 * HOUR);
    lab.store().save_processes(&[Proc { pid: 3_999_999, session: "11111111-2222-4333-8444-555555555555".into(), issue: "ISSUE-001".into() }]).unwrap();
    assert!(lab.store().lock_file().exists());

    assert_eq!(lab.run(), Exit::QueueEmpty);
    let done = lab.assert_done("ISSUE-001");
    assert_eq!(done.fix_attempts, 0);
    let verifiers = lab.calls("verifier");
    assert_eq!(verifiers.len(), 2);
    assert!(verifiers[1].resume);
    assert_eq!((lab.calls("planner").len(), lab.calls("implementer").len()), (1, 1), "finished stages are not repeated");
    assert!(lab.store().processes().unwrap().is_empty());
}

#[test]
fn a_lost_claude_session_is_replaced_by_a_fresh_context_with_the_checkpoint() {
    let lab = Lab::new("lost-session");
    lab.issue(1, 2, &[]);
    lab.worker.push("implementer", limit("five_hour", Some(HOUR)).with(half_done));

    assert_eq!(lab.run_until(&waits_for_quota("ISSUE-001")), Exit::Halted);
    lab.worker.forget_sessions();

    assert_eq!(lab.run(), Exit::QueueEmpty);
    let done = lab.assert_done("ISSUE-001");
    assert_eq!(done.transient_retries, 0, "a lost session is not a failure of the issue");
    let implementers = lab.calls("implementer");
    assert_eq!(implementers.iter().map(|c| c.resume).collect::<Vec<_>>(), [false, true, false]);
    assert_ne!(implementers[2].session, implementers[0].session);
    assert!(implementers[2].prompt.contains("## Checkpoint") && implementers[2].prompt.contains("src/half.txt"));
    assert!(implementers[2].prompt.contains("specs/ISSUE-001.md"), "the fresh context gets the whole handoff");
    assert_eq!(lab.events("session_lost").len(), 1);
    assert_eq!(lab.on_develop("src/half.txt").as_deref(), Some("half\n"));
}

// ---------------------------------------------------------------- idempotent delivery

fn once_at(point: &'static str, also: impl Fn() + Send + Sync + 'static, crash: bool) -> Fault {
    let fired = AtomicBool::new(false);
    Arc::new(move |at: &str, _: &IssueRecord| {
        if at == point && !fired.swap(true, Ordering::SeqCst) {
            also();
            return crash;
        }
        false
    })
}

#[test]
fn no_second_pull_request_is_created_after_a_resume() {
    let lab = Lab::new("no-duplicate-pr");
    lab.issue(1, 2, &[]);
    // The process dies right after the forge created the pull request, before its number is stored.
    let crashed = lab.drive(lab.engine(lab.worker.clone(), Some(once_at("pr_created", || {}, true))), &|_| false);
    assert!(matches!(crashed, Err(Error::Crash(_))));
    assert_eq!(lab.forge.created(), 1);
    assert_eq!((lab.record("ISSUE-001").phase, lab.record("ISSUE-001").pr_number), (Phase::CreatingPr, 0));

    assert_eq!(lab.run(), Exit::QueueEmpty);
    let done = lab.assert_done("ISSUE-001");
    assert_eq!((lab.forge.created(), done.pr_number, lab.forge.open_count()), (1, 1, 0));
    assert_eq!(lab.events("pull_request").last().unwrap()["data"]["reused"], true);
    assert_eq!(lab.calls("verifier").len(), 1, "the acceptance of the unchanged product is reused");

    // The forge did the work but its answer got lost, for the pull request and for the merge.
    lab.issue(2, 2, &[]);
    lab.forge.fault("create_lost_reply");
    lab.forge.fault("merge_lost_reply");
    assert_eq!(lab.run(), Exit::QueueEmpty);
    lab.assert_done("ISSUE-002");
    assert_eq!((lab.forge.created(), lab.forge.merge_calls(), lab.forge.open_count()), (2, 2, 0));
}

#[test]
fn a_merge_is_not_repeated_and_the_real_merge_state_counts() {
    let lab = Lab::new("merge-once");
    lab.issue(1, 2, &[]);
    let crashed = lab.drive(lab.engine(lab.worker.clone(), Some(once_at("merged", || {}, true))), &|_| false);
    assert!(matches!(crashed, Err(Error::Crash(_))));
    assert_eq!(lab.record("ISSUE-001").phase, Phase::Merging);

    assert_eq!(lab.run(), Exit::QueueEmpty);
    let done = lab.assert_done("ISSUE-001");
    assert_eq!(lab.forge.merge_calls(), 1);
    assert!(!done.merge_sha.is_empty() && done.synced);
    // The merged state is in the person's checkout, the work tree is gone, the branch stays.
    assert!(fs::read_to_string(lab.root.join("specs/ISSUE-001.md")).unwrap().contains("status: done"));
    assert!(lab.root.join("src/issue_1.txt").exists() && !lab.worktree(1).exists());

    // A refused merge is not taken for a merge.
    lab.issue(2, 2, &[]);
    lab.forge.fault("merge_refused");
    assert_eq!(lab.run(), Exit::QueueEmpty);
    lab.assert_done("ISSUE-002");
    assert_eq!(lab.forge.merge_calls(), 3);
}

// ---------------------------------------------------------------- subscription only

#[test]
fn paid_usage_is_refused_and_never_switched_to() {
    let lab = Lab::new("paid");
    lab.issue(1, 2, &[]);
    lab.worker.push("planner", Step::new(Outcome::Status(WorkerStatus::Paid("the client is signed in with \"ANTHROPIC_API_KEY\", not with the subscription".into()))));

    assert_eq!(lab.run_until(&|e| e.shared.service.lock().unwrap().paused), Exit::Halted);
    let service = lab.store().service().unwrap();
    assert!(service.paused && service.pause_reason.contains("paid usage refused"));
    let record = lab.record("ISSUE-001");
    assert_eq!((record.phase, record.transient_retries, record.needs_person()), (Phase::Planning, 0, false));
    assert_eq!(lab.worker.calls().len(), 1, "nothing is tried again while the sign-in is wrong");
    assert_eq!(lab.events("needs_person").len(), 1);

    // The pause survives a restart; only a person lifts it.
    assert_eq!(lab.run_until(&|e| e.now() > 1_800_000_000 + DAY), Exit::Halted);
    assert_eq!(lab.worker.calls().len(), 1);
    lab.store().push(&Command::Resume).unwrap();
    assert_eq!(lab.run(), Exit::QueueEmpty);
    lab.assert_done("ISSUE-001");

    // The switch cannot be configured either.
    for setting in ["[claude]\napi_key_fallback = true", "[claude]\npaid_usage_fallback = true", "[claude]\nauthentication = \"api_key\""] {
        let cfg = Config::parse(setting).unwrap();
        assert!(Engine::open(&lab.root, cfg, Arc::new(lab.clock.clone()), lab.worker.clone(), lab.forge.clone(), None).is_err(), "{setting}");
    }
}

#[test]
fn an_expired_sign_in_is_reported_and_tried_again_without_counting_as_a_failure() {
    let lab = Lab::new("auth");
    lab.issue(1, 2, &[]);
    lab.worker.push("implementer", Step::new(Outcome::Status(WorkerStatus::Auth("Not logged in · Please run /login".into()))));

    assert_eq!(lab.run(), Exit::QueueEmpty);
    let done = lab.assert_done("ISSUE-001");
    assert_eq!((done.transient_retries, done.fix_attempts), (0, 0));
    let told = lab.events("needs_person");
    assert_eq!(told.len(), 1);
    assert!(told[0]["data"].as_str().unwrap().contains("sign-in failed"));
    let times: Vec<i64> = lab.calls("implementer").iter().map(|c| c.time).collect();
    assert!(times[1] - times[0] >= 5 * 60);
}

// ---------------------------------------------------------------- quality gates

#[test]
fn a_failing_gate_keeps_the_issue_from_the_integration_branch_until_it_is_fixed() {
    let mut lab = Lab::new("gate");
    lab.cfg.gates.commands = vec!["git cat-file -e HEAD:src/fix_1.txt".into()];
    lab.issue(1, 2, &[]);

    assert_eq!(lab.run(), Exit::QueueEmpty);
    let done = lab.assert_done("ISSUE-001");
    assert_eq!((done.fix_attempts, lab.worker.count("fixer")), (1, 1));
    let failed = lab.events("acceptance_failed");
    assert_eq!((failed.len(), &failed[0]["data"]["source"]), (1, &json!("gate")));
    assert!(lab.calls("fixer")[0].prompt.contains("git cat-file -e HEAD:src/fix_1.txt"), "the fixer gets the failure");
    // The verifier saw the product only after the gate was green, and the pull request came after both.
    assert_eq!(lab.worker.roles("ISSUE-001"), ["planner", "implementer", "fixer", "verifier"]);
    assert_eq!(lab.forge.created(), 1);
    assert_eq!(lab.forge.checks_calls(), 0, "no CI is involved in an issue pull request");
}

fn weaken(request: &WorkerRequest) {
    let file = request.cwd.join("specs/ISSUE-001.md");
    let text = fs::read_to_string(&file).unwrap();
    let weakened = text.replace("The feature works", "The feature mostly works").replace("- [ ] The check passes\n", "").replace("- [ ]", "- [x]");
    fs::write(&file, weakened).unwrap();
}

#[test]
fn acceptance_criteria_cannot_be_weakened_and_the_verifier_cannot_change_the_product() {
    let lab = Lab::new("tamper");
    lab.issue(1, 2, &[]);
    lab.worker.push("implementer", Step::new(Outcome::Default).with(weaken));
    lab.worker.push(
        "verifier",
        Step::new(Outcome::Default).with(|request| {
            weaken(request);
            fs::write(request.cwd.join("src/issue_1.txt"), "hacked to pass\n").unwrap();
        }),
    );

    assert_eq!(lab.run(), Exit::QueueEmpty);
    let done = lab.assert_done("ISSUE-001");
    // The "accepted" of the run that changed the criteria does not count.
    assert_eq!((done.fix_attempts, lab.calls("verifier").len()), (1, 2));
    assert!(lab.events("criteria_restored").len() >= 2);
    assert_eq!(lab.events("verifier_changes_discarded").len(), 1);
    let merged = lab.on_develop("specs/ISSUE-001.md").unwrap();
    assert!(merged.contains("- [x] The feature works\n") && merged.contains("- [x] The check passes\n") && merged.contains("status: done"), "{merged}");
    assert!(!merged.contains("mostly"));
    assert!(!lab.on_develop("src/issue_1.txt").unwrap().contains("hacked"));

    let cfg = Config::parse("[decision_policy]\nallow_acceptance_criteria_changes = true").unwrap();
    assert!(Engine::open(&lab.root, cfg, Arc::new(lab.clock.clone()), lab.worker.clone(), lab.forge.clone(), None).is_err());
}

#[test]
fn accepted_counts_only_when_every_single_criterion_is_proven() {
    let lab = Lab::new("unproven");
    lab.issue(1, 2, &[]);
    let generous = json!({ "status": "verified", "verdict": "accepted", "summary": "Looks fine.", "criteria": [{ "id": "A1", "verdict": "ok", "evidence": "seen" }, { "id": "T1", "verdict": "open", "evidence": "not run" }] });
    lab.worker.push("verifier", Step::new(Outcome::Answer(generous)));

    assert_eq!(lab.run(), Exit::QueueEmpty);
    let done = lab.assert_done("ISSUE-001");
    assert_eq!(done.fix_attempts, 1);
    assert_eq!(lab.events("acceptance_failed")[0]["data"]["items"], json!(["T1"]));
    assert_eq!(lab.forge.created(), 1);
}

#[test]
fn the_fix_loop_is_finite_and_a_blocked_issue_does_not_hold_up_independent_ones() {
    let lab = Lab::new("fix-loop");
    lab.issue(1, 1, &[]);
    lab.issue(2, 2, &[]);
    lab.issue(3, 2, &[1]);
    // The acceptance of issue 1 never passes; the failing criterion alternates.
    for failing in [&["A1"], &["T1"], &["A1"], &["T1"], &["A1"], &["T1"]] as [&'static [&'static str]; 6] {
        lab.worker.push("verifier@ISSUE-001", Step::new(Outcome::Reject(failing)));
    }

    assert_eq!(lab.run(), Exit::QueueEmpty);
    let blocked = lab.record("ISSUE-001");
    assert_eq!((blocked.phase, blocked.exec), (Phase::Fixing, Exec::HumanDecisionRequired));
    assert_eq!((blocked.fix_attempts, blocked.alt_attempts, blocked.guided_fix_used), (3, 1, true));
    let roles = lab.worker.roles("ISSUE-001");
    let count = |role: &str| roles.iter().filter(|r| *r == role).count();
    // Three targeted fixes, one independent approach, one fix the decision resolver guided – then a person.
    assert_eq!((count("verifier"), count("fixer"), count("implementer"), count("decision-resolver")), (6, 4, 2, 1), "{roles:?}");
    let blocker = blocked.blocker.unwrap();
    assert!(blocker.problem.contains("3 fix attempts") && !blocker.needed.is_empty());
    assert!(fs::read_to_string(lab.root.join(".claude/factory/issues/ISSUE-001/BLOCKED.md")).unwrap().contains("factory answer ISSUE-001"));
    assert!(!blocked.lane, "the integration lane is free again");
    assert_eq!(lab.forge.created(), 1, "nothing unaccepted reaches a pull request");

    lab.assert_done("ISSUE-002");
    let waiting = lab.record("ISSUE-003");
    assert_eq!((waiting.phase, waiting.exec), (Phase::Open, Exec::WaitingForDependency));
    assert_eq!(waiting.wait.unwrap().reason, "ISSUE-001 is blocked");

    // The product owner's hint goes to the next fix; what waited for the issue follows.
    lab.store().push(&Command::Answer { issue: "ISSUE-001".into(), text: "Use the existing validator.".into() }).unwrap();
    assert_eq!(lab.run(), Exit::QueueEmpty);
    lab.assert_done("ISSUE-001");
    lab.assert_done("ISSUE-003");
    let hinted = lab.calls("fixer").pop().unwrap();
    assert!(hinted.prompt.contains("Decision of the product owner") && hinted.prompt.contains("Use the existing validator."));
}

// ---------------------------------------------------------------- the loop

#[test]
fn the_next_issue_starts_by_itself_after_a_merge() {
    let lab = Lab::new("loop");
    lab.issue(1, 2, &[]);
    lab.issue(2, 1, &[]);
    lab.issue(3, 0, &[1]);

    // One start, no further command.
    assert_eq!(lab.run(), Exit::QueueEmpty);
    for (id, file) in [("ISSUE-001", "src/issue_1.txt"), ("ISSUE-002", "src/issue_2.txt"), ("ISSUE-003", "src/issue_3.txt")] {
        let done = lab.assert_done(id);
        assert!(done.synced && done.pr_number > 0);
        assert_eq!(lab.on_develop(file).as_deref(), Some("implemented\n"));
        let merged = lab.on_develop(&format!("specs/{id}.md")).unwrap();
        assert!(merged.contains("status: done") && !merged.contains("- [ ]"));
    }
    assert_eq!((lab.forge.created(), lab.forge.open_count()), (3, 0));
    assert_eq!(lab.forge.checks_calls(), 0);
    // A dependency is delivered before what depends on it is started, whatever the priorities say.
    let calls = lab.worker.calls();
    let position = |issue: &str, role: &str| calls.iter().position(|c| c.issue == issue && c.role == role).unwrap();
    assert!(position("ISSUE-003", "planner") > position("ISSUE-001", "verifier"));
    // Every stage got its own session: no context grows from issue to issue.
    let sessions: std::collections::HashSet<&str> = calls.iter().map(|c| c.session.as_str()).collect();
    assert_eq!(sessions.len(), calls.len());
    assert!(calls.iter().all(|c| !c.resume));
    // The person's checkout followed.
    assert!(lab.root.join("src/issue_3.txt").exists());
    assert_eq!(git(&lab.root, &["status", "--short"]), "");
}

#[test]
fn five_independent_issues_are_worked_on_in_parallel_and_never_more() {
    let lab = Lab::new("parallel");
    let (at_work, peak, arrived) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    // Six issues that depend on nothing, and one that depends on the first.
    for number in 1..=6u32 {
        lab.issue(number, 1, &[]);
        let (at_work, peak, arrived) = (at_work.clone(), peak.clone(), arrived.clone());
        lab.worker.push(
            &format!("planner@ISSUE-{number:03}"),
            Step::new(Outcome::Default).with(move |_| {
                peak.fetch_max(at_work.fetch_add(1, Ordering::SeqCst) + 1, Ordering::SeqCst);
                arrived.fetch_add(1, Ordering::SeqCst);
                // The planners wait for each other, so the overlap does not depend on timing; a sixth issue started
                // next to them would be counted during the pause that follows.
                let since = Instant::now();
                while arrived.load(Ordering::SeqCst) < 5 && since.elapsed() < Duration::from_secs(30) {
                    std::thread::sleep(Duration::from_millis(10));
                }
                std::thread::sleep(Duration::from_millis(300));
                at_work.fetch_sub(1, Ordering::SeqCst);
            }),
        );
    }
    lab.issue(7, 0, &[1]);

    assert_eq!(lab.run(), Exit::QueueEmpty);
    assert_eq!(peak.load(Ordering::SeqCst), 5, "five independent issues at the same time, not fewer and not more");
    // Five issues starting at the same moment do not get in each other's way in the repository they share.
    let events = fs::read_to_string(lab.root.join(".claude/factory/events.jsonl")).unwrap();
    assert!(!events.contains("transient_failure"), "{events}");
    for number in 1..=7u32 {
        lab.assert_done(&format!("ISSUE-{number:03}"));
    }
    assert_eq!((lab.forge.created(), lab.forge.open_count()), (7, 0));
    // What depends on another issue is not one of the parallel ones: it starts when that issue is delivered.
    let calls = lab.worker.calls();
    let position = |issue: &str, role: &str| calls.iter().position(|c| c.issue == issue && c.role == role).unwrap();
    assert!(position("ISSUE-007", "planner") > position("ISSUE-001", "verifier"));
    assert_eq!(git(&lab.root, &["status", "--short"]), "");
}

#[test]
fn a_start_can_be_limited_to_one_issue_and_pause_and_stop_are_obeyed() {
    let mut lab = Lab::new("commands");
    lab.cfg.factory.continuous = false;
    lab.issue(1, 1, &[]);
    lab.issue(2, 2, &[]);

    lab.store().push(&Command::Pause).unwrap();
    assert_eq!(lab.run_until(&|e| e.now() > 1_800_000_000 + HOUR), Exit::Halted);
    assert!(lab.worker.calls().is_empty(), "paused: nothing is started");

    lab.store().push(&Command::Resume).unwrap();
    assert_eq!(lab.run(), Exit::Budget);
    lab.assert_done("ISSUE-001");
    assert_eq!(lab.record("ISSUE-002").phase, Phase::Open);

    lab.store().push(&Command::Stop { graceful: true }).unwrap();
    assert_eq!(lab.run(), Exit::Stopped);
    assert_eq!(lab.record("ISSUE-002").phase, Phase::Open);
    assert_eq!(lab.store().service().unwrap().pid, 0);
}

// ---------------------------------------------------------------- decisions

#[test]
fn an_open_question_is_settled_by_the_decision_resolver_without_a_person() {
    let lab = Lab::new("decision");
    lab.issue(1, 2, &[]);
    lab.worker.push("implementer", Step::new(Outcome::Answer(json!({ "status": "needs_decision", "summary": "Two ways.", "question": "Extend the existing module or add a new component?" }))));

    assert_eq!(lab.run(), Exit::QueueEmpty);
    let done = lab.assert_done("ISSUE-001");
    assert!(done.blocker.is_none() && lab.events("needs_person").is_empty(), "no person was asked");
    assert_eq!(lab.worker.roles("ISSUE-001"), ["planner", "implementer", "decision-resolver", "implementer", "verifier"]);
    assert!(lab.calls("decision-resolver")[0].prompt.contains("Extend the existing module or add a new component?"));
    let second = &lab.calls("implementer")[1].prompt;
    assert!(second.contains("## Decisions so far") && second.contains("Take A."), "the decision reaches the next worker");
    let kept: Value = serde_json::from_str(&fs::read_to_string(lab.root.join(".claude/factory/issues/ISSUE-001/decisions/001.json")).unwrap()).unwrap();
    assert_eq!((&kept["decision"]["decision"], &kept["decision"]["selected"]), (&json!("proceed"), &json!("A")));
    assert!(lab.forge.body(done.pr_number).contains("## Decisions"));
}

fn factory_cli(root: &Path, args: &[&str]) -> (i32, String) {
    let out = std::process::Command::new(env!("CARGO_BIN_EXE_factory")).arg("--project").arg(root).args(args).output().unwrap();
    (out.status.code().unwrap_or(-1), format!("{}{}", String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr)))
}

#[test]
fn a_person_is_asked_only_when_no_alternative_meets_the_criteria_and_the_answer_continues_the_issue() {
    let lab = Lab::new("escalate");
    lab.issue(1, 1, &[]);
    lab.issue(2, 2, &[1]);
    lab.worker.push("planner@ISSUE-001", Step::new(Outcome::Answer(json!({ "status": "needs_decision", "summary": "", "tasks": [], "question": "The criteria contradict each other: offline use and live data." }))));
    lab.worker.push(
        "decision-resolver",
        Step::new(Outcome::Answer(json!({
            "question": "offline or live", "decision": "escalate", "human_input_required": true, "reason": "No alternative satisfies both criteria.",
            "alternatives": [{ "id": "A", "description": "offline cache", "criteria_satisfiable": false }, { "id": "B", "description": "live only", "criteria_satisfiable": false }],
            "needed_decision": "Which of the two criteria takes precedence?"
        }))),
    );

    assert_eq!(lab.run(), Exit::QueueEmpty);
    let blocked = lab.record("ISSUE-001");
    assert_eq!((blocked.phase, blocked.exec), (Phase::Planning, Exec::HumanDecisionRequired));
    let blocker = blocked.blocker.unwrap();
    assert_eq!(blocker.needed, "Which of the two criteria takes precedence?");
    assert_eq!(blocker.explored.len(), 2);
    assert_eq!(lab.calls("planner").len(), 1, "no tokens are spent on an issue that waits for a person");

    // The command line shows what is needed and takes the answer.
    let (code, text) = factory_cli(&lab.root, &["blocked"]);
    assert!(code == 0 && text.contains("ISSUE-001") && text.contains("Which of the two criteria takes precedence?"), "{text}");
    let (_, status) = factory_cli(&lab.root, &["status", "--json"]);
    let status: Value = serde_json::from_str(&status).unwrap();
    assert_eq!(status["service"]["running"], false);
    assert_eq!(status["issues"][0]["execution_status"], "human_decision_required");
    assert_eq!(status["issues"][1]["execution_status"], "waiting_for_dependency");
    let (code, _) = factory_cli(&lab.root, &["answer", "1", "Offline", "use", "wins."]);
    assert_eq!(code, 0);

    assert_eq!(lab.run(), Exit::QueueEmpty);
    lab.assert_done("ISSUE-001");
    lab.assert_done("ISSUE-002");
    let planners = lab.calls("planner");
    assert!(planners[1].issue == "ISSUE-001" && planners[1].prompt.contains("Decision of the product owner") && planners[1].prompt.contains("Offline use wins."));
    assert!(!lab.root.join(".claude/factory/issues/ISSUE-001/BLOCKED.md").exists());
}

#[test]
fn a_changed_issue_file_sends_a_blocked_issue_back_to_planning() {
    let lab = Lab::new("criteria-change");
    lab.issue(1, 1, &[]);
    lab.worker.push("planner", Step::new(Outcome::Answer(json!({ "status": "blocked", "summary": "", "tasks": [], "blocker": { "problem": "The criterion cannot be measured.", "explored": ["reading the spec"], "needed": "A measurable criterion." } }))));
    lab.worker.push("decision-resolver", Step::new(Outcome::Answer(json!({ "question": "q", "decision": "escalate", "human_input_required": true, "reason": "Not decidable.", "alternatives": [], "needed_decision": "A measurable criterion." }))));
    assert_eq!(lab.run(), Exit::QueueEmpty);
    assert_eq!(lab.record("ISSUE-001").exec, Exec::HumanDecisionRequired);

    // The product owner rewrites the criterion in the issue file; that is the only way criteria change.
    let file = lab.root.join("specs/ISSUE-001.md");
    fs::write(&file, fs::read_to_string(&file).unwrap().replace("The feature works", "The list shows ten entries")).unwrap();
    assert_eq!(lab.run(), Exit::QueueEmpty);
    lab.assert_done("ISSUE-001");
    assert_eq!(lab.events("criteria_changed").len(), 1);
    assert!(lab.on_develop("specs/ISSUE-001.md").unwrap().contains("- [x] The list shows ten entries"));
}

// ---------------------------------------------------------------- a moving integration branch

#[test]
fn when_the_integration_branch_moves_the_issue_is_integrated_and_verified_again_before_the_merge() {
    let lab = Lab::new("moving-develop");
    lab.issue(1, 2, &[]);
    let (dir, origin) = (lab.dir.clone(), lab.origin.clone());
    // Somebody else pushes to develop while the pull request of issue 1 is open.
    let push = move || {
        git(&dir, &["clone", "-q", &origin.to_string_lossy(), "colleague"]);
        let other = dir.join("colleague");
        for (key, value) in [("user.name", "Colleague"), ("user.email", "colleague@example.invalid"), ("commit.gpgsign", "false")] {
            git(&other, &["config", key, value]);
        }
        fs::write(other.join("colleague.txt"), "theirs\n").unwrap();
        git(&other, &["add", "-A"]);
        git(&other, &["commit", "-q", "-m", "feat: something else"]);
        git(&other, &["push", "-q", "origin", "develop"]);
    };
    let exit = lab.drive(lab.engine(lab.worker.clone(), Some(once_at("pr_created", push, false))), &|_| false).unwrap();

    assert_eq!(exit, Exit::QueueEmpty);
    let done = lab.assert_done("ISSUE-001");
    assert_eq!(lab.calls("verifier").len(), 2, "the acceptance of the old state does not cover the new one");
    assert_eq!((lab.forge.created(), done.pr_number), (1, 1), "the same pull request is used");
    assert_eq!(lab.on_develop("colleague.txt").as_deref(), Some("theirs\n"));
    assert!(lab.on_develop("src/issue_1.txt").is_some());
}

#[test]
fn a_merge_conflict_goes_to_the_merger_and_the_result_is_verified() {
    let lab = Lab::new("conflict");
    lab.issue(1, 1, &[]);
    lab.issue(2, 2, &[]);
    for (key, line) in [("implementer@ISSUE-001", "one\n"), ("implementer@ISSUE-002", "two\n")] {
        lab.worker.push(key, Step::new(Outcome::Default).with(move |request| {
            fs::create_dir_all(request.cwd.join("src")).unwrap();
            fs::write(request.cwd.join("src/shared.txt"), line).unwrap();
        }));
    }

    assert_eq!(lab.run(), Exit::QueueEmpty);
    lab.assert_done("ISSUE-001");
    lab.assert_done("ISSUE-002");
    assert_eq!(lab.worker.count("merger"), 1);
    let shared = lab.on_develop("src/shared.txt").unwrap();
    assert!(shared.contains("one") && shared.contains("two"), "{shared}");
    // The merged state was accepted, not the state before the merge.
    let calls = lab.worker.calls();
    let merger = calls.iter().position(|c| c.role == "merger").unwrap();
    assert!(calls[merger + 1..].iter().any(|c| c.role == "verifier" && c.issue == calls[merger].issue));
}

// ---------------------------------------------------------------- release: the only place CI runs

#[test]
fn the_release_goes_through_a_pull_request_to_master_with_ci_and_only_there() {
    let mut lab = Lab::new("release");
    lab.issue(1, 2, &[]);
    assert_eq!(lab.run(), Exit::QueueEmpty);
    lab.assert_done("ISSUE-001");
    assert_eq!(lab.forge.checks_calls(), 0, "the issue loop never waits for CI");
    assert!(lab.remote_file("master", "src/issue_1.txt").is_none(), "the loop delivers to develop only");

    let store = lab.store();
    let go = |lab: &Lab, wait: bool| release::release(&lab.root, &lab.cfg, &store, &*lab.forge, &lab.clock, &Options { wait, merge: true }, &|_| {});
    // CI has not reported yet.
    let report = go(&lab, false).unwrap();
    assert_eq!((report.state.clone(), report.pr_number), (State::WaitingForCi, 2));
    assert!(lab.forge.titles()[1].starts_with("Release: develop → master"));
    // Red CI stops the release.
    lab.forge.set_checks(2, "failed:build");
    assert!(go(&lab, true).unwrap_err().to_string().contains("build"));
    assert!(lab.remote_file("master", "src/issue_1.txt").is_none());
    // Green CI: merged and synced, with the same pull request.
    lab.forge.set_checks(2, "passed");
    let report = go(&lab, true).unwrap();
    assert_eq!(report.state, State::Released);
    assert_eq!(lab.remote_file("master", "src/issue_1.txt").as_deref(), Some("implemented\n"));
    assert!(report.synced.contains(&"master".to_string()));
    assert_eq!(lab.forge.created(), 2);
    // Again: nothing is repeated.
    assert_eq!(go(&lab, true).unwrap().state, State::Released);
    assert_eq!((lab.forge.created(), lab.forge.merge_calls()), (2, 2));

    // A release without any CI run is not merged, and the local release gate counts too.
    lab.issue(2, 2, &[]);
    assert_eq!(lab.run(), Exit::QueueEmpty);
    assert!(go(&lab, true).unwrap_err().to_string().contains("No GitHub CI run"));
    lab.forge.set_checks(4, "passed");
    lab.cfg.release.commands = vec!["git cat-file -e HEAD:does-not-exist.txt".into()];
    assert!(go(&lab, true).unwrap_err().to_string().contains("local release gate failed"));
    assert!(lab.remote_file("master", "src/issue_2.txt").is_none());
    lab.cfg.release.commands = vec!["git cat-file -e HEAD:src/issue_2.txt".into()];
    assert_eq!(go(&lab, true).unwrap().state, State::Released);
    assert!(lab.remote_file("master", "src/issue_2.txt").is_some());
}

// ---------------------------------------------------------------- the client as a real process

#[test]
fn the_headless_client_runs_as_a_process_on_the_subscription_and_a_limit_is_resumed() {
    let lab = Lab::new("process");
    lab.issue(1, 2, &[]);
    let client = Path::new(env!("CARGO_BIN_EXE_factory")).parent().unwrap().join("examples").join(format!("fake_claude{}", std::env::consts::EXE_SUFFIX));
    if !client.exists() {
        // `cargo test` builds the examples; a run of this test file alone does not.
        let built = std::process::Command::new(env!("CARGO")).args(["build", "--example", "fake_claude"]).current_dir(env!("CARGO_MANIFEST_DIR")).status().unwrap();
        assert!(built.success() && client.exists(), "{} could not be built", client.display());
    }
    let state = lab.dir.join("client");
    fs::create_dir_all(&state).unwrap();
    let reset = lab.clock.now() + 2 * HOUR;
    fs::write(state.join("mode.txt"), format!("limit:{reset}")).unwrap();
    // A key in the environment of the controller must not reach the client.
    std::env::set_var("ANTHROPIC_API_KEY", "sk-ant-not-a-real-key");
    let mut claude = lab.cfg.claude.clone();
    claude.command = client.to_string_lossy().into_owned();
    claude.extra_args = vec!["--fake-dir".into(), state.to_string_lossy().into_owned()];
    let worker: Arc<dyn Worker> = Arc::new(HeadlessClaude { config: claude.clone(), plugin_dir: None });

    assert_eq!(lab.drive(lab.engine(worker, None), &|_| false).unwrap(), Exit::QueueEmpty);
    lab.assert_done("ISSUE-001");
    assert_eq!(fs::read_to_string(state.join("env.txt")).unwrap(), "", "no paid credential reached the client");
    let waits = lab.events("waiting_for_quota");
    assert_eq!((waits.len(), &waits[0]["data"]["limit"], &waits[0]["data"]["phase"]), (1, &json!("five_hour"), &json!("planning")));
    let started = lab.events("worker_started");
    assert_eq!(started[1]["data"]["resume"], true, "the planning session was continued with --resume");
    assert_eq!(started[0]["data"]["session"], started[1]["data"]["session"]);
    assert!(lab.on_develop("src/real.txt").unwrap().contains("implementer"));
    assert_eq!(lab.on_develop("src/half.txt").as_deref(), Some("half\n"));
    assert!(lab.store().processes().unwrap().is_empty());

    // A client that is signed in with an API key is stopped at its first line.
    lab.issue(2, 2, &[]);
    claude.extra_args.push("--fake-key".into());
    let keyed: Arc<dyn Worker> = Arc::new(HeadlessClaude { config: claude, plugin_dir: None });
    assert_eq!(lab.drive(lab.engine(keyed, None), &|e| e.shared.service.lock().unwrap().paused).unwrap(), Exit::Halted);
    assert!(lab.store().service().unwrap().pause_reason.contains("ANTHROPIC_API_KEY"));
    assert_eq!(lab.record("ISSUE-002").phase, Phase::Planning);
    assert!(lab.on_develop("src/issue_2.txt").is_none());
}
