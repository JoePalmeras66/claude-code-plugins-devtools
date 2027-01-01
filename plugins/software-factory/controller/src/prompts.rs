//! What a worker is told. Each stage starts from a structured handoff, never from the transcript of the
//! stage before it: after a hundred issues the context still holds one task.
use crate::store::IssueRecord;
use serde_json::{json, Value};

/// The role texts are the plugin's agent definitions, built into the binary: controller and agents cannot drift apart.
pub fn role_text(role: &str) -> &'static str {
    let text = match role {
        "planner" => include_str!("../../agents/planner.md"),
        "implementer" => include_str!("../../agents/implementer.md"),
        "verifier" => include_str!("../../agents/verifier.md"),
        "fixer" => include_str!("../../agents/fixer.md"),
        "merger" => include_str!("../../agents/merger.md"),
        "decision-resolver" => include_str!("../../agents/decision-resolver.md"),
        _ => "",
    };
    // Without the frontmatter.
    match text.strip_prefix("---") {
        Some(rest) => rest.split_once("\n---").map(|(_, body)| body.trim_start()).unwrap_or(text),
        None => text,
    }
}

const STATUS_NOTE: &str = "`needs_decision`: put the open question into `question`. `blocked`: say in `blocker` what is in the way, what you examined and what exactly a person has to decide or provide.";

fn decisions() -> Value {
    json!({ "type": "array", "items": { "type": "string" }, "description": "Each decision you made where the issue was silent, with its reason, one per entry." })
}

fn worker_fields(done: &str) -> Value {
    json!({
        "status": { "type": "string", "enum": [done, "needs_decision", "blocked"] },
        "summary": { "type": "string" },
        "decisions": decisions(),
        "question": { "type": "string" },
        "blocker": { "type": "object", "properties": { "problem": { "type": "string" }, "explored": { "type": "array", "items": { "type": "string" } }, "needed": { "type": "string" } } },
    })
}

pub fn schema(role: &str) -> Value {
    match role {
        "planner" => {
            let mut properties = worker_fields("planned");
            properties["tasks"] = json!({ "type": "array", "items": { "type": "object", "properties": {
                "id": { "type": "string" }, "title": { "type": "string" }, "files": { "type": "array", "items": { "type": "string" } },
                "covers": { "type": "array", "items": { "type": "string" }, "description": "Criteria this task serves: A1, T2, …" },
                "verification": { "type": "string" } }, "required": ["id", "title"] } });
            json!({ "type": "object", "properties": properties, "required": ["status", "summary", "tasks"] })
        }
        "verifier" => json!({ "type": "object", "properties": {
            "status": { "type": "string", "enum": ["verified", "blocked"] },
            "verdict": { "type": "string", "enum": ["accepted", "rejected"] },
            "summary": { "type": "string" },
            "criteria": { "type": "array", "items": { "type": "object", "properties": {
                "id": { "type": "string", "description": "A1, A2, … T1, T2, …" }, "verdict": { "type": "string", "enum": ["ok", "fail", "open"] }, "evidence": { "type": "string" } },
                "required": ["id", "verdict", "evidence"] } },
            "failures": { "type": "array", "items": { "type": "object", "properties": {
                "criterion": { "type": "string" }, "actual": { "type": "string" }, "expected": { "type": "string" }, "cause": { "type": "string" } }, "required": ["criterion", "actual"] } },
            "blocker": { "type": "object", "properties": { "problem": { "type": "string" }, "explored": { "type": "array", "items": { "type": "string" } }, "needed": { "type": "string" } } },
        }, "required": ["status", "verdict", "summary", "criteria"] }),
        "decision-resolver" => json!({ "type": "object", "properties": {
            "issue_id": { "type": "string" },
            "question": { "type": "string" },
            "alternatives": { "type": "array", "items": { "type": "object", "properties": {
                "id": { "type": "string" }, "description": { "type": "string" }, "criteria_satisfiable": { "type": "boolean" } }, "required": ["id", "description", "criteria_satisfiable"] } },
            "selected": { "type": "string" },
            "reason": { "type": "string" },
            "guidance": { "type": "string", "description": "What the executing agent has to do now, in two or three sentences." },
            "decision": { "type": "string", "enum": ["proceed", "escalate"] },
            "human_input_required": { "type": "boolean" },
            "needed_decision": { "type": "string", "description": "Only when escalating: the one decision a person has to take." },
        }, "required": ["question", "alternatives", "decision", "human_input_required", "reason"] }),
        _ => json!({ "type": "object", "properties": worker_fields("done"), "required": ["status", "summary"] }),
    }
}

pub struct Handoff<'a> {
    pub record: &'a IssueRecord,
    pub role: &'a str,
    pub integration_branch: &'a str,
    /// The stage's own input: the plan, the failure to fix, the question to settle.
    pub task: String,
    /// `git status` and friends of the work tree, when the stage was interrupted.
    pub checkpoint: Option<String>,
    pub conserve: bool,
}

fn guidance(record: &IssueRecord) -> String {
    if record.guidance.is_empty() {
        return String::new();
    }
    let list: Vec<String> = record.guidance.iter().map(|g| format!("- {g}")).collect();
    format!("\n## Decisions so far\n\nThese are settled. Follow them.\n\n{}\n", list.join("\n"))
}

fn checkpoint(text: &Option<String>) -> String {
    match text {
        Some(state) => format!(
            "\n## Checkpoint\n\nThis stage was started before and was cut off (a usage limit, a restart). Nothing of that conversation is available to you, but its work is in the work tree. Look at it first and continue from there; do not start over.\n\n```\n{state}\n```\n"
        ),
        None => String::new(),
    }
}

const CONSERVE: &str = "\n## Budget\n\nThe usage budget of the plan is nearly used up. Start a subagent only when the task cannot be done without it, and read only what the task needs.\n";

/// A stage from a blank context.
pub fn fresh(h: &Handoff) -> String {
    let r = h.record;
    let status_note = if h.role == "decision-resolver" { "" } else { STATUS_NOTE };
    format!(
        "{role_text}\n\n---\n\n# Your task\n\nIssue {id} – {title}\nStage: {phase} (run {run})\nSpec: `{spec}` in this work tree. Integration branch: `{branch}`.\n\n{task}\n{guidance}{checkpoint}{conserve}\n## Answer\n\nWhen you are done, give the structured answer this session asks for. {status_note}\nNo person reads along and none can answer: a question in prose stops the factory.\n",
        role_text = role_text(h.role),
        id = r.id,
        title = r.title,
        phase = r.phase.name(),
        run = r.run_id,
        spec = r.spec_file,
        branch = h.integration_branch,
        task = h.task.trim(),
        guidance = guidance(r),
        checkpoint = checkpoint(&h.checkpoint),
        conserve = if h.conserve { CONSERVE } else { "" },
    )
}

/// The same conversation goes on after an interruption.
pub fn resume(h: &Handoff) -> String {
    format!(
        "The stage was cut off before you gave your answer (a usage limit or a restart). Continue where you stopped: look at the work tree first, finish the task you were given, then give the structured answer.\n{checkpoint}{guidance}{conserve}",
        checkpoint = match &h.checkpoint {
            Some(state) => format!("\nThe work tree now:\n\n```\n{state}\n```\n"),
            None => String::new(),
        },
        guidance = guidance(h.record),
        conserve = if h.conserve { CONSERVE } else { "" },
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_role_has_its_text_and_a_schema_and_a_fresh_stage_gets_no_transcript() {
        for role in ["planner", "implementer", "verifier", "fixer", "merger", "decision-resolver"] {
            let text = role_text(role);
            assert!(text.starts_with("# ") && !text.contains("description:"), "{role}");
            assert_eq!(schema(role)["type"], "object");
        }
        let record = IssueRecord { id: "ISSUE-083".into(), title: "Save".into(), spec_file: "specs/ISSUE-083.md".into(), guidance: vec!["Extend the existing module (KISS)".into()], ..Default::default() };
        let handoff = Handoff { record: &record, role: "implementer", integration_branch: "develop", task: "## Plan\n\n{}".into(), checkpoint: Some(" M src/a.rs".into()), conserve: true };
        let prompt = fresh(&handoff);
        for part in ["# Implementer", "ISSUE-083 – Save", "## Plan", "Extend the existing module", "## Checkpoint", " M src/a.rs", "## Budget", "needs_decision"] {
            assert!(prompt.contains(part), "{part}");
        }
        assert!(resume(&handoff).contains(" M src/a.rs") && !resume(&handoff).contains("# Implementer"));
    }
}
