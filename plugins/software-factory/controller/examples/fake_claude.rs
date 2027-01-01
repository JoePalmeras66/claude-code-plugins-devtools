//! A stand-in for the Claude Code client, speaking its `stream-json` protocol as Claude Code 2.1.358 does.
//! The acceptance tests start it as a real process, so spawning, stdin, the stream, exit codes and the
//! environment the controller passes on are tested for real. It is not part of the installed controller.
//!
//! Besides the client's own arguments it takes `--fake-dir <dir>` (its stored sessions and the scenario in
//! `mode.txt`: `ok`, or once `limit:<reset epoch>`) and `--fake-key` (pretend to run on an API key).
use factory::spec;
use serde_json::json;
use std::fs;
use std::io::Read;
use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let value = |name: &str| args.iter().position(|a| a == name).and_then(|i| args.get(i + 1)).cloned();
    let dir = PathBuf::from(value("--fake-dir").expect("--fake-dir"));
    let mut prompt = String::new();
    let _ = std::io::stdin().read_to_string(&mut prompt);

    let sessions_file = dir.join("sessions.txt");
    let known = fs::read_to_string(&sessions_file).unwrap_or_default();
    let (id, resume) = match (value("--session-id"), value("--resume")) {
        (Some(id), _) => (id, false),
        (_, Some(id)) => (id, true),
        _ => panic!("no session"),
    };
    if resume && !known.lines().any(|l| l == id) {
        println!("{}", json!({ "type": "result", "subtype": "error_during_execution", "is_error": true, "num_turns": 0 }));
        eprintln!("No conversation found with session ID: {id}");
        std::process::exit(1);
    }
    if !resume {
        if known.lines().any(|l| l == id) {
            eprintln!("Error: Session ID {id} is already in use.");
            std::process::exit(1);
        }
        fs::write(&sessions_file, format!("{known}{id}\n")).unwrap();
    }

    // What of the environment reached the client: the test reads it.
    let paid: Vec<&str> = ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK"].into_iter().filter(|name| std::env::var_os(name).is_some()).collect();
    fs::write(dir.join("env.txt"), paid.join(",")).unwrap();
    let key_source = if !paid.is_empty() || args.iter().any(|a| a == "--fake-key") { "ANTHROPIC_API_KEY" } else { "none" };
    println!("{}", json!({ "type": "system", "subtype": "init", "session_id": id, "model": "claude-haiku-5-5", "permissionMode": "auto", "apiKeySource": key_source, "claude_code_version": "2.1.358" }));

    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
    let mode_file = dir.join("mode.txt");
    let mode = fs::read_to_string(&mode_file).unwrap_or_default().trim().to_string();
    if let Some(reset) = mode.strip_prefix("limit:") {
        let reset: i64 = reset.parse().unwrap();
        fs::write(&mode_file, "ok").unwrap();
        // Half the work is done when the limit cuts the session off.
        let _ = fs::create_dir_all("src");
        fs::write("src/half.txt", "half\n").unwrap();
        println!("{}", json!({ "type": "rate_limit_event", "rate_limit_info": { "status": "rejected", "resetsAt": reset, "rateLimitType": "five_hour", "overageStatus": "rejected", "isUsingOverage": false } }));
        println!("{}", json!({ "type": "result", "subtype": "success", "is_error": true, "result": "You've hit your session limit · resets 3:45pm", "api_error_status": 429 }));
        std::process::exit(1);
    }
    println!("{}", json!({ "type": "rate_limit_event", "rate_limit_info": { "status": "allowed", "resetsAt": now + 3600, "rateLimitType": "five_hour", "overageStatus": "rejected", "isUsingOverage": false,
        "unifiedWindows": { "five_hour": { "utilization": 0.1, "resetsAt": now + 3600, "status": "allowed" }, "seven_day": { "utilization": 0.05, "resetsAt": now + 500_000, "status": "allowed" } } } }));

    let role = std::env::var("SOFTWARE_FACTORY_WORKER").unwrap_or_default();
    let answer = match role.as_str() {
        "planner" => json!({ "status": "planned", "summary": "One task.", "decisions": [], "tasks": [{ "id": "1", "title": "Implement" }] }),
        "verifier" => {
            let spec_file = fs::read_dir("specs").unwrap().flatten().map(|e| e.path()).find(|p| p.extension().is_some_and(|e| e == "md")).unwrap();
            let criteria: Vec<_> = spec::criteria(&fs::read_to_string(spec_file).unwrap()).iter().map(|c| json!({ "id": c.nr, "verdict": "ok", "evidence": "observed" })).collect();
            json!({ "status": "verified", "verdict": "accepted", "summary": "Every criterion holds.", "criteria": criteria, "failures": [] })
        }
        _ => {
            let _ = fs::create_dir_all("src");
            fs::write("src/real.txt", format!("written by the {role}; resumed: {resume}\n")).unwrap();
            json!({ "status": "done", "summary": "Implemented.", "decisions": [] })
        }
    };
    println!("{}", json!({ "type": "result", "subtype": "success", "is_error": false, "result": answer.to_string(), "structured_output": answer, "api_error_status": null, "num_turns": 2,
        "usage": { "input_tokens": 10, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 30000, "iterations": [{ "input_tokens": 10, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 30000 }] } }));
}
