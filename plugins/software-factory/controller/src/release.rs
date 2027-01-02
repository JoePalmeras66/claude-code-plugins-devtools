//! Pipeline B: the release. Started on purpose by a person, never by the issue loop.
//!
//! `develop` → release pull request into `master` → GitHub CI (the only place CI runs) → local release gate →
//! merge → sync. Every step looks at what is there first, so running it again continues instead of repeating.
use crate::clock::Clock;
use crate::config::Config;
use crate::store::Store;
use crate::util::{err, read_json, rfc3339, run_logged, write_json, Result};
use crate::vcs::{self, Checks, Forge, PrState};
use serde_json::{json, Value};
use std::path::Path;
use std::time::Duration;

pub struct Options {
    /// Wait for GitHub CI instead of returning while it runs.
    pub wait: bool,
    /// Merge when every gate is green.
    pub merge: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub enum State {
    NothingToRelease,
    /// The release pull request exists; GitHub CI has not finished.
    WaitingForCi,
    /// Every gate is green; not merged because merging was not asked for.
    Ready,
    Released,
}

#[derive(Debug, Clone)]
pub struct Report {
    pub state: State,
    pub pr_number: u64,
    pub pr_url: String,
    pub candidate: String,
    pub merge_sha: String,
    pub synced: Vec<String>,
}

/// Moves a local branch to its remote state, fast-forward only. Local work is never overwritten.
fn fast_forward(root: &Path, remote: &str, branch: &str) -> bool {
    let current = vcs::git(root, &["rev-parse", "--abbrev-ref", "HEAD"]).unwrap_or_default();
    let done = if current == branch {
        vcs::git_try(root, &["merge", "-q", "--ff-only", &format!("{remote}/{branch}")])
    } else {
        vcs::git_try(root, &["fetch", "-q", remote, &format!("{branch}:{branch}")])
    };
    done.map(|o| o.ok()).unwrap_or(false)
}

fn body(root: &Path, source: &str, target: &str, candidate: &str) -> String {
    let merged = vcs::git(root, &["log", "--first-parent", "--pretty=- %s", "-60", &format!("{target}..{source}")]).unwrap_or_default();
    format!(
        "## Release\n\nCandidate `{}`.\n\n## Included\n\n{}\n\n## Gate\n\nGitHub CI runs for this pull request only. The factory merges it when CI and the local release gate are green.\n",
        &candidate[..candidate.len().min(12)],
        if merged.is_empty() { "- (no commits listed)" } else { &merged }
    )
}

/// The local release gate: the project's commands, run on exactly the candidate commit in a work tree of its own.
fn local_gate(root: &Path, cfg: &Config, store: &Store, candidate: &str, say: &dyn Fn(&str)) -> Result<()> {
    if cfg.release.commands.is_empty() {
        return Ok(());
    }
    let short = &candidate[..candidate.len().min(12)];
    let folder = store.root.join("release").join(short);
    let record = folder.join("gate.json");
    if read_json::<Value>(&record)?.is_some_and(|v| v["candidate"] == candidate && v["passed"] == true) {
        return Ok(());
    }
    let tree = root.join(".claude/worktrees").join(format!("release-{short}"));
    let place = tree.to_string_lossy().into_owned();
    let _ = vcs::git_try(root, &["worktree", "remove", "--force", &place]);
    let _ = vcs::git_try(root, &["worktree", "prune"]);
    vcs::git(root, &["worktree", "add", "-q", "--detach", &place, candidate])?;
    let mut failed = None;
    for (index, command) in cfg.release.commands.iter().enumerate() {
        say(&format!("release gate: {command}"));
        let log = folder.join(format!("gate-{}.log", index + 1));
        match run_logged(command, &tree, &log, Duration::from_secs(cfg.gates.timeout_minutes * 60), &|| false) {
            Ok((0, _)) => {}
            Ok((exit, output)) => failed = Some(format!("`{command}` ended with exit code {exit} on the release candidate.\n\n{output}")),
            Err(e) => failed = Some(e.to_string()),
        }
        if failed.is_some() {
            break;
        }
    }
    let _ = vcs::git_try(root, &["worktree", "remove", "--force", &place]);
    write_json(&record, &json!({ "candidate": candidate, "passed": failed.is_none() }))?;
    match failed {
        Some(message) => err(format!("The local release gate failed: {message}")),
        None => Ok(()),
    }
}

pub fn release(root: &Path, cfg: &Config, store: &Store, forge: &dyn Forge, clock: &dyn Clock, options: &Options, say: &dyn Fn(&str)) -> Result<Report> {
    let remote = cfg.project.remote.as_str();
    let (source, target) = (cfg.release.source.as_str(), cfg.release.target.as_str());
    let (source_ref, target_ref) = (format!("{remote}/{source}"), format!("{remote}/{target}"));
    vcs::git(root, &["fetch", remote, "--prune"])?;
    for reference in [&source_ref, &target_ref] {
        if !vcs::exists(root, reference) {
            return err(format!("{reference} does not exist"));
        }
    }
    let candidate = vcs::git(root, &["rev-parse", &source_ref])?;
    let event = |kind: &str, data: Value| store.event(clock.now(), "release", kind, data);
    let mut report = Report { state: State::NothingToRelease, pr_number: 0, pr_url: String::new(), candidate: candidate.clone(), merge_sha: String::new(), synced: Vec::new() };
    let sync = |report: &mut Report| {
        let _ = vcs::git_try(root, &["fetch", remote, "--prune"]);
        for branch in [target, source] {
            if fast_forward(root, remote, branch) {
                report.synced.push(branch.to_string());
            }
        }
    };

    let known = forge.find(root, source, target)?;
    if vcs::is_ancestor(root, &source_ref, &target_ref) {
        // Everything of the candidate is released. After an interrupted run only the sync may be missing.
        if let Some(pr) = known.iter().find(|p| p.state == PrState::Merged && p.head_sha == candidate) {
            report.state = State::Released;
            report.pr_number = pr.number;
            report.pr_url = pr.url.clone();
            report.merge_sha = pr.merge_sha.clone();
            sync(&mut report);
        }
        return Ok(report);
    }
    let pr = match known.iter().find(|p| p.state == PrState::Open) {
        Some(pr) => pr.clone(),
        None => {
            let created = forge.create(root, source, target, &format!("Release: {source} → {target} ({})", &rfc3339(clock.now())[..10]), &body(root, &source_ref, &target_ref, &candidate))?;
            event("pull_request", json!({ "number": created.number, "url": created.url, "candidate": candidate }));
            created
        }
    };
    report.pr_number = pr.number;
    report.pr_url = pr.url.clone();
    say(&format!("release pull request #{} {}", pr.number, pr.url));

    local_gate(root, cfg, store, &candidate, say)?;

    if cfg.release.github_ci && cfg.release.require_ci_success {
        let started = clock.now();
        let deadline = started + cfg.release.ci_timeout_minutes as i64 * 60;
        let mut told = false;
        loop {
            match forge.checks(root, pr.number)? {
                Checks::Passed => break,
                Checks::Failed(names) => {
                    event("ci_failed", json!(names));
                    return err(format!("GitHub CI failed for release pull request #{}: {names}. Fix it on {source} through an issue, then run the release again.", pr.number));
                }
                pending => {
                    if !options.wait {
                        report.state = State::WaitingForCi;
                        return Ok(report);
                    }
                    if pending == Checks::None && clock.now() - started > 300 {
                        return err(format!(
                            "No GitHub CI run was reported for release pull request #{} within five minutes. The project needs a workflow that runs for pull requests from {source} into {target} (template: skills/release/release-ci.yml).",
                            pr.number
                        ));
                    }
                    if clock.now() > deadline {
                        return err(format!("GitHub CI for release pull request #{} did not finish within {} minutes.", pr.number, cfg.release.ci_timeout_minutes));
                    }
                    if !told {
                        say("waiting for GitHub CI of the release pull request");
                        told = true;
                    }
                    clock.sleep(20);
                }
            }
        }
    }

    // What was judged is what gets merged: the candidate must not have moved in the meantime.
    vcs::git(root, &["fetch", remote, "--prune"])?;
    let current = forge.get(root, pr.number)?;
    if vcs::git(root, &["rev-parse", &source_ref])? != candidate || (!current.head_sha.is_empty() && current.head_sha != candidate) {
        return err(format!("{source} moved while the release was judged. Run the release again for the new state."));
    }
    if current.state == PrState::Closed {
        return err(format!("Release pull request #{} was closed without being merged.", pr.number));
    }
    if current.state == PrState::Open {
        if !options.merge {
            report.state = State::Ready;
            return Ok(report);
        }
        let merged = forge.merge(root, pr.number);
        let after = forge.get(root, pr.number)?;
        if after.state != PrState::Merged {
            return err(format!("Release pull request #{} is not merged: {}", pr.number, merged.err().map(|e| e.to_string()).unwrap_or_else(|| "the forge still reports it open".into())));
        }
        report.merge_sha = after.merge_sha;
    } else {
        report.merge_sha = current.merge_sha;
    }
    report.state = State::Released;
    sync(&mut report);
    event("released", json!({ "number": report.pr_number, "merge": report.merge_sha, "candidate": candidate, "synced": report.synced }));
    Ok(report)
}
