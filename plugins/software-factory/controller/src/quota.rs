//! Usage governor: knows the plan's limits (five hours, week, per model), decides whether model work may start,
//! and when to try again after a limit. Reaching a limit is a pause, never a failure.
//!
//! The numbers come from the client's own `rate_limit_event` messages (verified against Claude Code 2.1.358):
//! `resetsAt` in epoch seconds, `rateLimitType`, and a utilization per window. Nothing here guesses five hours.
use crate::config::Quota;
use crate::store::{QuotaState, Window};
use serde_json::Value;

/// One `rate_limit_info` of the client.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct RateInfo {
    pub status: String,
    pub limit: String,
    pub resets_at: i64,
    pub using_overage: bool,
    pub windows: Vec<(String, f64, i64)>,
}

/// The client's window names → the limits the factory tells apart.
pub fn limit_name(rate_limit_type: &str) -> &'static str {
    match rate_limit_type {
        "five_hour" => "five_hour",
        "seven_day" | "weekly" => "weekly",
        "" | "unknown" => "unknown",
        _ => "model_specific",
    }
}

impl RateInfo {
    pub fn from_json(info: &Value) -> RateInfo {
        let text = |key: &str| info.get(key).and_then(Value::as_str).unwrap_or("").to_string();
        let mut windows = Vec::new();
        if let Some(map) = info.get("unifiedWindows").and_then(Value::as_object) {
            for (name, w) in map {
                let utilization = w.get("utilization").and_then(Value::as_f64).unwrap_or(0.0);
                let resets = w.get("resetsAt").and_then(Value::as_i64).unwrap_or(0);
                windows.push((name.clone(), utilization, resets));
            }
        }
        let limit = text("rateLimitType");
        let resets_at = info.get("resetsAt").and_then(Value::as_i64).unwrap_or(0);
        if windows.is_empty() && !limit.is_empty() {
            if let Some(u) = info.get("utilization").and_then(Value::as_f64) {
                windows.push((limit.clone(), u, resets_at));
            }
        }
        RateInfo { status: text("status"), limit, resets_at, using_overage: info.get("isUsingOverage").and_then(Value::as_bool).unwrap_or(false), windows }
    }
    pub fn rejected(&self) -> bool {
        self.status == "rejected"
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Mode {
    Normal,
    /// Past the conserve threshold: one issue at a time, no optional subagents.
    Conserve,
    /// Close to the limit: finish what runs, start no new issue.
    Checkpoint,
    /// No model work before `until`.
    Exhausted { until: i64 },
    /// The sign-in failed; a person may have to log in. Tried again at `until`.
    Auth { until: i64 },
}

impl Mode {
    pub fn model_work_allowed(self) -> bool {
        !matches!(self, Mode::Exhausted { .. } | Mode::Auth { .. })
    }
    pub fn name(self) -> &'static str {
        match self {
            Mode::Normal => "normal",
            Mode::Conserve => "conserve",
            Mode::Checkpoint => "checkpoint",
            Mode::Exhausted { .. } => "waiting_for_quota",
            Mode::Auth { .. } => "waiting_for_login",
        }
    }
}

/// Remembers what the client reported. Returns true when something changed.
pub fn observe(state: &mut QuotaState, info: &RateInfo, now: i64) -> bool {
    let mut changed = false;
    for (name, utilization, resets_at) in &info.windows {
        let next = Window { utilization: *utilization, resets_at: *resets_at };
        if state.windows.get(name) != Some(&next) {
            state.windows.insert(name.clone(), next);
            changed = true;
        }
    }
    if changed {
        state.updated_at = now;
    }
    changed
}

/// A limit was reached. Returns the moment to try again: the reported reset plus a margin, or, without a
/// usable reset time, the next step of the backoff.
pub fn exhausted(state: &mut QuotaState, cfg: &Quota, limit: &str, resets_at: Option<i64>, now: i64) -> i64 {
    let until = match resets_at {
        Some(reset) if reset > now => reset + cfg.resume_margin_seconds,
        _ => {
            let steps = &cfg.unknown_reset_backoff_minutes;
            let minutes = steps[state.backoff_step.min(steps.len() - 1)];
            state.backoff_step += 1;
            now + minutes * 60
        }
    };
    let entry = state.exhausted.entry(limit.to_string()).or_insert(0);
    *entry = until.max(*entry);
    state.updated_at = now;
    *entry
}

pub fn auth_failed(state: &mut QuotaState, cfg: &Quota, now: i64) -> i64 {
    let steps = &cfg.unknown_reset_backoff_minutes;
    let minutes = steps[state.auth_step.min(steps.len() - 1)];
    state.auth_step += 1;
    state.auth_until = now + minutes * 60;
    state.updated_at = now;
    state.auth_until
}

/// A worker got an answer from the model: whatever was in the way is gone.
pub fn succeeded(state: &mut QuotaState, now: i64) -> bool {
    let changed = state.backoff_step != 0 || state.auth_step != 0 || state.auth_until != 0 || state.exhausted.values().any(|until| *until <= now);
    state.backoff_step = 0;
    state.auth_step = 0;
    state.auth_until = 0;
    state.exhausted.retain(|_, until| *until > now);
    changed
}

/// Percent used of the fullest window that has not reset yet.
pub fn utilization_percent(state: &QuotaState, now: i64) -> u32 {
    state.windows.values().filter(|w| w.resets_at > now).map(|w| (w.utilization * 100.0).round() as u32).max().unwrap_or(0)
}

pub fn mode(state: &QuotaState, cfg: &Quota, now: i64) -> Mode {
    // All reached limits must allow work again: the latest moment counts.
    if let Some(until) = state.exhausted.values().copied().filter(|until| *until > now).max() {
        return Mode::Exhausted { until };
    }
    if state.auth_until > now {
        return Mode::Auth { until: state.auth_until };
    }
    let used = utilization_percent(state, now);
    if used >= cfg.checkpoint_threshold_percent {
        Mode::Checkpoint
    } else if used >= cfg.conserve_threshold_percent {
        Mode::Conserve
    } else {
        Mode::Normal
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum ErrorClass {
    Limit { limit: String, resets_at: Option<i64> },
    Auth,
    Other,
}

/// What an error text of the client means. Used when no `rate_limit_event` said it already.
pub fn classify(text: &str, api_status: Option<i64>) -> ErrorClass {
    let lower = text.to_lowercase();
    let limit_words = ["hit your", "usage limit", "limit reached", "rate limit", "rate_limit", "out of extra usage", "out of usage"];
    if api_status == Some(429) || (lower.contains("limit") || lower.contains("out of")) && limit_words.iter().any(|w| lower.contains(w)) {
        let limit = if lower.contains("weekly") || lower.contains("week") {
            "weekly"
        } else if lower.contains("session") || lower.contains("5-hour") || lower.contains("five-hour") || lower.contains("5 hour") {
            "five_hour"
        } else if ["opus", "sonnet", "haiku", "fable"].iter().any(|m| lower.contains(&format!("{m} limit"))) {
            "model_specific"
        } else {
            "unknown"
        };
        // Older clients: "Claude AI usage limit reached|1798843800"
        let resets_at = text.split('|').nth(1).and_then(|rest| {
            let digits: String = rest.trim().chars().take_while(char::is_ascii_digit).collect();
            if digits.len() >= 10 { digits[..10].parse::<i64>().ok() } else { None }
        });
        return ErrorClass::Limit { limit: limit.into(), resets_at };
    }
    let auth_words = ["/login", "failed to authenticate", "invalid api key", "not logged in", "login expired", "authentication_failed", "invalid authentication", "oauth"];
    if matches!(api_status, Some(401) | Some(403)) || auth_words.iter().any(|w| lower.contains(w)) {
        return ErrorClass::Auth;
    }
    ErrorClass::Other
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn cfg() -> Quota {
        Quota::default()
    }

    #[test]
    fn reads_the_event_of_claude_code_2_1_358() {
        let info = RateInfo::from_json(&json!({
            "status": "allowed", "resetsAt": 1798843800, "rateLimitType": "five_hour", "overageStatus": "rejected", "isUsingOverage": false,
            "unifiedWindows": { "five_hour": { "utilization": 0.83, "resetsAt": 1798843800, "status": "allowed" }, "seven_day": { "utilization": 0.64, "resetsAt": 1799398800, "status": "allowed" } }
        }));
        assert_eq!((info.limit.as_str(), info.resets_at, info.using_overage, info.rejected()), ("five_hour", 1798843800, false, false));
        let mut state = QuotaState::default();
        assert!(observe(&mut state, &info, 1798840000));
        assert!(!observe(&mut state, &info, 1798840001));
        assert_eq!(mode(&state, &cfg(), 1798840000), Mode::Conserve);
        // After the five-hour window reset only the weekly 64 % count.
        assert_eq!(mode(&state, &cfg(), 1798843801), Mode::Normal);
        state.windows.get_mut("seven_day").unwrap().utilization = 0.96;
        assert_eq!(mode(&state, &cfg(), 1798843801), Mode::Checkpoint);
    }

    #[test]
    fn waits_for_the_reported_reset_and_backs_off_without_one() {
        let (mut state, now) = (QuotaState::default(), 1_000_000);
        assert_eq!(exhausted(&mut state, &cfg(), "five_hour", Some(now + 3_600), now), now + 3_660);
        assert_eq!(exhausted(&mut state, &cfg(), "weekly", Some(now + 500_000), now), now + 500_060);
        // Both limits must be over.
        assert_eq!(mode(&state, &cfg(), now + 4_000), Mode::Exhausted { until: now + 500_060 });
        assert_eq!(mode(&state, &cfg(), now + 500_060), Mode::Normal);
        assert!(succeeded(&mut state, now + 500_061));
        assert!(state.exhausted.is_empty());

        let mut unknown = QuotaState::default();
        let waits: Vec<i64> = (0..6).map(|_| exhausted(&mut unknown, &cfg(), "unknown", None, now) - now).collect();
        assert_eq!(waits, [300, 600, 1200, 2400, 3600, 3600]);
        // A reset time in the past is no reset time.
        assert_eq!(exhausted(&mut QuotaState::default(), &cfg(), "five_hour", Some(now - 5), now), now + 300);
    }

    #[test]
    fn tells_limits_from_login_problems_and_other_errors() {
        let limit = |limit: &str, resets_at| ErrorClass::Limit { limit: limit.into(), resets_at };
        assert_eq!(classify("You've hit your session limit · resets 3:45pm", None), limit("five_hour", None));
        assert_eq!(classify("You've hit your weekly limit · resets Mon 12:00am", None), limit("weekly", None));
        assert_eq!(classify("You've hit your Opus limit · resets 3:45pm", None), limit("model_specific", None));
        assert_eq!(classify("Claude AI usage limit reached|1798843800", None), limit("unknown", Some(1798843800)));
        assert_eq!(classify("API Error", Some(429)), limit("unknown", None));
        assert_eq!(classify("Failed to authenticate: OAuth session expired and could not be refreshed", None), ErrorClass::Auth);
        assert_eq!(classify("Not logged in · Please run /login", None), ErrorClass::Auth);
        assert_eq!(classify("API Error: 529 Overloaded", Some(529)), ErrorClass::Other);
        assert_eq!(classify("The file exceeds the size limit", None), ErrorClass::Other);
    }
}
