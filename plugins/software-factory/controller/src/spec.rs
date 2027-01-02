//! Reads `specs/ISSUE-<n>.md`: metadata, and the checkboxes under acceptance criteria and tests.
//! The numbering (A1…, T1…) is the one of `skills/e2e-acceptance-tests/scripts/lib.mjs`.
use crate::util::sha256_hex;
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq)]
pub struct Criterion {
    pub nr: String,
    pub line: usize,
    pub checked: bool,
    pub text: String,
}

#[derive(Debug, Clone)]
pub struct Spec {
    pub title: String,
    pub status: String,
    pub priority: u8,
    /// Issue numbers: `ISSUE-012` and `ISSUE-12` name the same issue.
    pub depends_on: Vec<u32>,
    pub criteria: Vec<Criterion>,
    pub sha256: String,
    /// Hash of what has to be proven. Ticking a box or changing the status leaves it as it is.
    pub criteria_fp: String,
}

/// `ISSUE-061` from `61`, `#61`, `issue-61` or `ISSUE-061.md`; `None` for anything else.
pub fn issue_number(name: &str) -> Option<u32> {
    let stem = name.strip_suffix(".md").unwrap_or(name);
    let upper = stem.to_ascii_uppercase();
    let digits = upper.strip_prefix("ISSUE-").or_else(|| upper.strip_prefix('#')).unwrap_or(&upper);
    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    digits.parse().ok()
}

/// The issue files of a backlog folder, by number.
pub fn issue_files(dir: &Path) -> Vec<(u32, String, PathBuf)> {
    let mut found = Vec::new();
    if let Ok(entries) = fs::read_dir(dir) {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if !name.starts_with("ISSUE-") || !name.ends_with(".md") {
                continue;
            }
            if let Some(number) = issue_number(&name) {
                found.push((number, name[..name.len() - 3].to_string(), entry.path()));
            }
        }
    }
    found.sort();
    found
}

fn heading_section(line: &str) -> Option<Option<char>> {
    let rest = line.strip_prefix("## ").or_else(|| line.strip_prefix("# "))?;
    let name = rest.trim();
    if line.starts_with("## ") {
        let lower = name.to_lowercase();
        if lower == "acceptance criteria" || lower == "akzeptanzkriterien" {
            return Some(Some('A'));
        }
        if lower == "tests / verification" || lower == "tests / verifikation" {
            return Some(Some('T'));
        }
    }
    Some(None)
}

fn fence_mark(line: &str) -> Option<&'static str> {
    let t = line.trim_start();
    if t.starts_with("```") {
        Some("```")
    } else if t.starts_with("~~~") {
        Some("~~~")
    } else {
        None
    }
}

/// `- [ ] text` → (checked, text)
fn checkbox(line: &str) -> Option<(bool, &str)> {
    let t = line.trim_start();
    let rest = t.strip_prefix("- ").or_else(|| t.strip_prefix("* ")).or_else(|| t.strip_prefix("+ "))?;
    let mark = rest.strip_prefix('[')?;
    let mut chars = mark.chars();
    let state = chars.next()?;
    let after = chars.as_str().strip_prefix("] ")?;
    match state {
        ' ' => Some((false, after)),
        'x' | 'X' => Some((true, after)),
        _ => None,
    }
}

pub fn criteria(text: &str) -> Vec<Criterion> {
    let mut found: Vec<Criterion> = Vec::new();
    let (mut a, mut t) = (0, 0);
    let mut section: Option<char> = None;
    let mut open = false;
    let mut fence: Option<&str> = None;
    for (index, raw) in text.split('\n').enumerate() {
        let line = raw.strip_suffix('\r').unwrap_or(raw);
        if let Some(mark) = fence_mark(line) {
            fence = match fence {
                Some(current) if current == mark => None,
                Some(current) => Some(current),
                None => Some(mark),
            };
        }
        if fence.is_none() {
            if let Some(next) = heading_section(line) {
                section = next;
                open = false;
                continue;
            }
        }
        let boxed = if fence.is_none() && section.is_some() { checkbox(line) } else { None };
        if let Some((checked, body)) = boxed {
            let letter = section.unwrap();
            let count = if letter == 'A' { &mut a } else { &mut t };
            *count += 1;
            found.push(Criterion { nr: format!("{letter}{count}"), line: index, checked, text: body.trim().to_string() });
            open = true;
        } else if open && line.starts_with(char::is_whitespace) && !line.trim().is_empty() && !is_list_item(line) {
            let last = found.last_mut().unwrap();
            last.text.push(' ');
            last.text.push_str(line.trim());
        } else {
            open = false;
        }
    }
    found
}

fn is_list_item(line: &str) -> bool {
    let t = line.trim_start();
    t.starts_with("- ") || t.starts_with("* ") || t.starts_with("+ ")
}

fn unquote(value: &str) -> &str {
    value.trim().trim_matches(|c| c == '"' || c == '\'')
}

/// `key: value` lines of the first fenced block, or of the whole text when there is none.
fn metadata(text: &str) -> Vec<(String, String)> {
    let lines: Vec<&str> = text.lines().collect();
    let start = lines.iter().position(|l| fence_mark(l).is_some());
    let block: Vec<&str> = match start {
        Some(s) => lines[s + 1..].iter().take_while(|l| fence_mark(l).is_none()).copied().collect(),
        None => lines,
    };
    let mut out: Vec<(String, String)> = Vec::new();
    for line in block {
        if line.starts_with(char::is_whitespace) {
            // A YAML block list under the key before it.
            if let (Some(item), Some(last)) = (line.trim_start().strip_prefix("- "), out.last_mut()) {
                if !last.1.is_empty() {
                    last.1.push(',');
                }
                last.1.push_str(item.trim());
            }
            continue;
        }
        if let Some((key, value)) = line.split_once(':') {
            let key = key.trim();
            if !key.is_empty() && key.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_') {
                out.push((key.to_string(), value.trim().to_string()));
            }
        }
    }
    out
}

pub fn parse(text: &str) -> Spec {
    let meta = metadata(text);
    let get = |key: &str| meta.iter().find(|(k, _)| k == key).map(|(_, v)| v.as_str());
    let title = text
        .lines()
        .find(|l| l.starts_with("# "))
        .map(|l| {
            let t = l[2..].trim();
            // "ISSUE-233 – Title" → "Title"
            match t.split_once(['–', '—']) {
                Some((head, rest)) if issue_number(head.trim()).is_some() => rest.trim().to_string(),
                _ => t.to_string(),
            }
        })
        .unwrap_or_default();
    let status = get("status").map(|v| unquote(v.split_whitespace().next().unwrap_or("")).to_string()).filter(|s| !s.is_empty()).unwrap_or_else(|| "open".into());
    let priority = get("priority")
        .map(unquote)
        .and_then(|p| p.trim_start_matches(['P', 'p']).parse::<u8>().ok())
        .unwrap_or(9);
    let depends_on = get("depends_on")
        .map(|v| {
            v.trim_matches(|c| c == '[' || c == ']')
                .split(',')
                .filter_map(|item| issue_number(unquote(item)))
                .collect()
        })
        .unwrap_or_default();
    let list = criteria(text);
    let mut proof = String::new();
    for c in &list {
        proof.push_str(&c.nr);
        proof.push('\t');
        proof.push_str(&c.text);
        proof.push('\n');
    }
    Spec { title, status, priority, depends_on, criteria_fp: sha256_hex(proof.as_bytes()), criteria: list, sha256: sha256_hex(text.as_bytes()) }
}

/// Sets `status:` in the metadata. Text without a status line stays as it is.
pub fn set_status(text: &str, status: &str) -> String {
    let mut done = false;
    let mut out: Vec<String> = Vec::new();
    for raw in text.split('\n') {
        let (line, cr) = match raw.strip_suffix('\r') {
            Some(l) => (l, "\r"),
            None => (raw, ""),
        };
        if !done && line.starts_with("status:") {
            done = true;
            out.push(format!("status: {status}{cr}"));
        } else {
            out.push(raw.to_string());
        }
    }
    out.join("\n")
}

/// Ticks the boxes whose number is in `proven`. Boxes are never unticked and never reworded.
pub fn tick(text: &str, proven: &HashSet<String>) -> String {
    let mut lines: Vec<String> = text.split('\n').map(str::to_string).collect();
    for c in criteria(text) {
        if !c.checked && proven.contains(&c.nr) {
            lines[c.line] = lines[c.line].replacen("[ ]", "[x]", 1);
        }
    }
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    const TEXT: &str = "# ISSUE-061 – Save the entry\n\n## Metadata\n```yaml\nstatus: open\npriority: P1\ndepends_on: [ISSUE-012, ISSUE-7]\n```\n\n## Acceptance criteria\n- [ ] Saves the entry\n  and shows it\n- [x] Rejects an empty title\n\n```\n- [ ] not a criterion\n```\n\n## Tests / Verification\n- [ ] `cargo test` exits with code `0`.\n\n## Dependencies\n- [ ] not counted\n";

    #[test]
    fn reads_metadata_and_numbers_the_boxes_like_the_e2e_script() {
        let spec = parse(TEXT);
        assert_eq!((spec.title.as_str(), spec.status.as_str(), spec.priority), ("Save the entry", "open", 1));
        assert_eq!(spec.depends_on, [12, 7]);
        let list: Vec<(&str, bool, &str)> = spec.criteria.iter().map(|c| (c.nr.as_str(), c.checked, c.text.as_str())).collect();
        assert_eq!(list, [("A1", false, "Saves the entry and shows it"), ("A2", true, "Rejects an empty title"), ("T1", false, "`cargo test` exits with code `0`.")]);
        let german = parse("# ISSUE-002 – X\n\nstatus: in_review\ndepends_on:\n  - ISSUE-001\n\n## Akzeptanzkriterien\n- [ ] Eins\n\n## Tests / Verifikation\n- [ ] Zwei\n");
        assert_eq!((german.status.as_str(), german.depends_on.len(), german.criteria.len()), ("in_review", 1, 2));
    }

    #[test]
    fn status_and_ticks_leave_the_criteria_as_they_are() {
        let before = parse(TEXT);
        let changed = tick(&set_status(TEXT, "done"), &["A1".to_string(), "T1".to_string()].into_iter().collect());
        let after = parse(&changed);
        assert_eq!(after.status, "done");
        assert!(after.criteria.iter().all(|c| c.checked));
        assert_eq!(after.criteria_fp, before.criteria_fp);
        assert_ne!(after.sha256, before.sha256);
        let weakened = parse(&TEXT.replace("Rejects an empty title", "Accepts an empty title"));
        assert_ne!(weakened.criteria_fp, before.criteria_fp);
        assert_eq!(issue_number("ISSUE-061.md"), Some(61));
        assert_eq!(issue_number("#61"), Some(61));
        assert_eq!(issue_number("ISSUE-x"), None);
    }
}
