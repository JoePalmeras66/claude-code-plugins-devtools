//! Git and the pull requests of the project's forge. Everything here is deterministic and needs no model,
//! so it keeps working while a usage limit pauses the workers.
use crate::util::{err, run, sha256_hex, Error, Output, Result};
use serde_json::Value;
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

/// One lock per repository for the git commands that change what all its work trees share: the list of work
/// trees, the fetched refs, the packed refs. Git guards these with lock files and gives up at once when one is
/// taken, so two such commands at the same time fail now and then, the more often the more issues run in parallel.
static SHARED: Mutex<BTreeMap<PathBuf, Arc<Mutex<()>>>> = Mutex::new(BTreeMap::new());

/// The directory all work trees of the repository around `dir` share; `dir` itself when there is none to be found.
fn shared_dir(dir: &Path) -> PathBuf {
    for at in dir.ancestors() {
        let dot_git = at.join(".git");
        if dot_git.is_dir() {
            return dot_git;
        }
        // A work tree has a file there: "gitdir: <repository>/.git/worktrees/<name>".
        let named = fs::read_to_string(&dot_git).ok().and_then(|text| text.trim().strip_prefix("gitdir:").map(|path| PathBuf::from(path.trim())));
        if let Some(common) = named.as_deref().and_then(|path| path.ancestors().find(|p| p.file_name().is_some_and(|name| name == "worktrees"))).and_then(Path::parent) {
            return common.to_path_buf();
        }
    }
    dir.to_path_buf()
}

pub fn git_try(dir: &Path, args: &[&str]) -> Result<Output> {
    let shared = matches!(args.first().copied(), Some("worktree" | "fetch" | "push"))
        .then(|| Arc::clone(SHARED.lock().unwrap_or_else(|p| p.into_inner()).entry(shared_dir(dir)).or_default()));
    let _one_at_a_time = shared.as_ref().map(|lock| lock.lock().unwrap_or_else(|p| p.into_inner()));
    run(dir, "git", args)
}

/// Standard output of a git command that has to succeed.
pub fn git(dir: &Path, args: &[&str]) -> Result<String> {
    let out = git_try(dir, args)?;
    if !out.ok() {
        return err(format!("git {}: {}", args.join(" "), out.text()));
    }
    Ok(out.stdout.trim_end().to_string())
}

pub fn head(dir: &Path) -> Result<String> {
    git(dir, &["rev-parse", "HEAD"])
}

pub fn exists(dir: &Path, reference: &str) -> bool {
    git_try(dir, &["rev-parse", "--verify", "--quiet", &format!("{reference}^{{commit}}")]).map(|o| o.ok()).unwrap_or(false)
}

pub fn is_ancestor(dir: &Path, older: &str, newer: &str) -> bool {
    git_try(dir, &["merge-base", "--is-ancestor", older, newer]).map(|o| o.ok()).unwrap_or(false)
}

/// Paths that differ from HEAD, untracked ones included.
pub fn changed_paths(dir: &Path) -> Result<Vec<String>> {
    let out = git(dir, &["status", "--porcelain", "-z", "--untracked-files=all"])?;
    let mut paths = Vec::new();
    let mut entries = out.split('\0').filter(|e| !e.is_empty());
    while let Some(entry) = entries.next() {
        if entry.len() < 4 {
            continue;
        }
        paths.push(entry[3..].to_string());
        // A rename carries its old path as the next entry.
        if entry.starts_with('R') || entry.starts_with('C') {
            if let Some(old) = entries.next() {
                paths.push(old.to_string());
            }
        }
    }
    Ok(paths)
}

pub fn unmerged_paths(dir: &Path) -> Result<Vec<String>> {
    Ok(git(dir, &["diff", "--name-only", "--diff-filter=U"])?.lines().map(str::to_string).collect())
}

/// Commits everything that lies in the work tree. Returns whether there was anything.
pub fn commit_all(dir: &Path, message: &str) -> Result<bool> {
    if changed_paths(dir)?.is_empty() {
        return Ok(false);
    }
    git(dir, &["add", "-A"])?;
    // Only ignored files were in the way of an empty status.
    if git_try(dir, &["diff", "--cached", "--quiet"])?.ok() {
        return Ok(false);
    }
    git(dir, &["commit", "-q", "-m", message])?;
    Ok(true)
}

/// A hash of the committed product. Issue files and acceptance records do not count: ticking a box after an
/// acceptance must not make that acceptance outdated.
pub fn fingerprint(dir: &Path, skip: &[String]) -> Result<String> {
    let tree = git(dir, &["ls-tree", "-r", "HEAD"])?;
    let mut kept = String::with_capacity(tree.len());
    for line in tree.lines() {
        let path = line.split_once('\t').map(|(_, p)| p.trim_matches('"')).unwrap_or("");
        if !skip.iter().any(|prefix| path.starts_with(prefix.as_str())) {
            kept.push_str(line);
            kept.push('\n');
        }
    }
    Ok(sha256_hex(kept.as_bytes()))
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum PrState {
    Open,
    Merged,
    Closed,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Mergeable {
    Yes,
    Conflicting,
    Unknown,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Pr {
    pub number: u64,
    pub url: String,
    pub state: PrState,
    pub mergeable: Mergeable,
    pub merge_sha: String,
    pub head_sha: String,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Checks {
    Passed,
    Failed(String),
    Pending,
    /// Nothing reported (yet).
    None,
}

pub trait Forge: Send + Sync {
    /// Every pull request from `head` into `base`, whatever its state.
    fn find(&self, repo: &Path, head: &str, base: &str) -> Result<Vec<Pr>>;
    fn create(&self, repo: &Path, head: &str, base: &str, title: &str, body: &str) -> Result<Pr>;
    fn get(&self, repo: &Path, number: u64) -> Result<Pr>;
    fn merge(&self, repo: &Path, number: u64) -> Result<()>;
    fn checks(&self, repo: &Path, number: u64) -> Result<Checks>;
}

/// GitHub through the `gh` command line client.
pub struct GhForge;

const FIELDS: &str = "number,url,state,mergeable,mergeCommit,headRefOid";

fn pr_from(value: &Value) -> Result<Pr> {
    let text = |key: &str| value.get(key).and_then(Value::as_str).unwrap_or("");
    Ok(Pr {
        number: value.get("number").and_then(Value::as_u64).ok_or("gh: pull request without a number")?,
        url: text("url").to_string(),
        state: match text("state") {
            "MERGED" => PrState::Merged,
            "CLOSED" => PrState::Closed,
            _ => PrState::Open,
        },
        mergeable: match text("mergeable") {
            "MERGEABLE" => Mergeable::Yes,
            "CONFLICTING" => Mergeable::Conflicting,
            _ => Mergeable::Unknown,
        },
        merge_sha: value.get("mergeCommit").and_then(|c| c.get("oid")).and_then(Value::as_str).unwrap_or("").to_string(),
        head_sha: text("headRefOid").to_string(),
    })
}

fn gh(repo: &Path, args: &[&str]) -> Result<String> {
    let out = run(repo, "gh", args)?;
    if !out.ok() {
        return err(format!("gh {}: {}", args[..args.len().min(3)].join(" "), out.text()));
    }
    Ok(out.stdout)
}

impl Forge for GhForge {
    fn find(&self, repo: &Path, head: &str, base: &str) -> Result<Vec<Pr>> {
        let out = gh(repo, &["pr", "list", "--head", head, "--base", base, "--state", "all", "--limit", "30", "--json", FIELDS])?;
        let list: Vec<Value> = serde_json::from_str(&out)?;
        list.iter().map(pr_from).collect()
    }

    fn create(&self, repo: &Path, head: &str, base: &str, title: &str, body: &str) -> Result<Pr> {
        let file = std::env::temp_dir().join(format!("factory-pr-{}.md", crate::util::uuid_v4()));
        std::fs::write(&file, body)?;
        let created = gh(repo, &["pr", "create", "--base", base, "--head", head, "--title", title, "--body-file", &file.to_string_lossy()]);
        let _ = std::fs::remove_file(&file);
        let url = created?;
        let number = url.trim().rsplit('/').next().and_then(|n| n.parse::<u64>().ok()).ok_or_else(|| Error::Msg(format!("gh pr create: no pull request number in \"{}\"", url.trim())))?;
        self.get(repo, number)
    }

    fn get(&self, repo: &Path, number: u64) -> Result<Pr> {
        let out = gh(repo, &["pr", "view", &number.to_string(), "--json", FIELDS])?;
        pr_from(&serde_json::from_str(&out)?)
    }

    fn merge(&self, repo: &Path, number: u64) -> Result<()> {
        // A merge commit keeps the atomic commits visible. Never --admin: a branch protection is not worked around.
        gh(repo, &["pr", "merge", &number.to_string(), "--merge"]).map(|_| ())
    }

    fn checks(&self, repo: &Path, number: u64) -> Result<Checks> {
        let out = run(repo, "gh", &["pr", "checks", &number.to_string(), "--json", "name,bucket"])?;
        let Ok(list) = serde_json::from_str::<Vec<Value>>(&out.stdout) else {
            return if out.text().contains("no checks reported") { Ok(Checks::None) } else { err(format!("gh pr checks: {}", out.text())) };
        };
        if list.is_empty() {
            return Ok(Checks::None);
        }
        let bucket = |c: &Value| c.get("bucket").and_then(Value::as_str).unwrap_or("").to_string();
        let failed: Vec<String> = list.iter().filter(|c| matches!(bucket(c).as_str(), "fail" | "cancel")).map(|c| c.get("name").and_then(Value::as_str).unwrap_or("?").to_string()).collect();
        if !failed.is_empty() {
            return Ok(Checks::Failed(failed.join(", ")));
        }
        if list.iter().any(|c| bucket(c) == "pending") {
            return Ok(Checks::Pending);
        }
        Ok(Checks::Passed)
    }
}
