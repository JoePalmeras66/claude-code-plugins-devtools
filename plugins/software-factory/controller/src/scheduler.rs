//! Which issue is worked on next. A pure function of the stored state: no model takes part in this decision.
//!
//! Order: started work before new work, the issue in the integration lane first, then priority, then number.
use crate::config::MAX_PARALLEL_ISSUES;
use crate::quota::Mode;
use crate::store::{Exec, IssueRecord, Phase};
use std::collections::{BTreeMap, HashSet};

pub const LANE: &str = "lane";

pub struct Limits {
    pub max_parallel: usize,
    pub mode: Mode,
    /// Paused or stopping: nothing new starts.
    pub hold: bool,
    /// How many more issues may be started in this run; `None` is no limit.
    pub budget: Option<u64>,
}

fn in_flight(record: &IssueRecord) -> bool {
    !matches!(record.phase, Phase::Open | Phase::Done) && !record.needs_person()
}

/// Why an open issue cannot start yet, or `None` when all it depends on is done.
pub fn missing_dependency(record: &IssueRecord, all: &BTreeMap<String, IssueRecord>) -> Option<String> {
    for number in &record.depends_on {
        match all.values().find(|other| other.number == *number) {
            None => return Some(format!("ISSUE-{number:03} is not in the backlog")),
            Some(other) if other.is_done() => {}
            Some(other) if other.needs_person() => return Some(format!("{} is blocked", other.id)),
            Some(other) => return Some(format!("{} is not done", other.id)),
        }
    }
    None
}

fn waits_for_time(record: &IssueRecord, now: i64) -> bool {
    record.wait.as_ref().is_some_and(|w| w.until > now)
}

fn waits_for_lane(record: &IssueRecord) -> bool {
    record.wait.as_ref().is_some_and(|w| w.until == 0 && w.reason == LANE)
}

/// The issues to work on now, in order. `running` are the ones a worker thread already has.
pub fn plan(all: &BTreeMap<String, IssueRecord>, running: &HashSet<String>, now: i64, limits: &Limits) -> Vec<String> {
    if limits.hold {
        return Vec::new();
    }
    let max_parallel = if limits.mode == Mode::Conserve { 1 } else { limits.max_parallel.clamp(1, MAX_PARALLEL_ISSUES) };
    let mut free = max_parallel.saturating_sub(running.len());
    let lane_taken = all.values().any(|r| r.lane);
    let mut picked = Vec::new();

    let mut started: Vec<&IssueRecord> = all.values().filter(|r| in_flight(r) && !running.contains(&r.id)).collect();
    started.sort_by_key(|r| (!r.lane, r.priority, r.number));
    let mut lane_offered = lane_taken;
    for record in started {
        if free == 0 {
            break;
        }
        if waits_for_time(record, now) {
            continue;
        }
        if waits_for_lane(record) {
            // Only one of the waiting issues is woken, and only when the lane is free.
            if lane_offered {
                continue;
            }
            lane_offered = true;
        }
        picked.push(record.id.clone());
        free -= 1;
    }

    // New issues: only while the model may work and the budget is not nearly used up.
    if !matches!(limits.mode, Mode::Normal | Mode::Conserve) {
        return picked;
    }
    let mut budget = limits.budget;
    let mut flying = all.values().filter(|r| in_flight(r)).count();
    let mut open: Vec<&IssueRecord> = all.values().filter(|r| r.phase == Phase::Open && !r.needs_person() && !running.contains(&r.id)).collect();
    open.sort_by_key(|r| (r.priority, r.number));
    for record in open {
        if free == 0 || flying >= max_parallel || budget == Some(0) {
            break;
        }
        if waits_for_time(record, now) || missing_dependency(record, all).is_some() {
            continue;
        }
        picked.push(record.id.clone());
        free -= 1;
        flying += 1;
        budget = budget.map(|b| b - 1);
    }
    picked
}

/// The next moment a waiting issue can go on, if any waits for a time.
pub fn next_wake(all: &BTreeMap<String, IssueRecord>, now: i64) -> Option<i64> {
    all.values().filter(|r| !r.is_done() && !r.needs_person()).filter_map(|r| r.wait.as_ref()).map(|w| w.until).filter(|until| *until > now).min()
}

/// Whether anything can still happen without a person or a new issue file.
pub fn work_left(all: &BTreeMap<String, IssueRecord>) -> bool {
    all.values().any(|r| {
        if r.is_done() || r.needs_person() {
            return false;
        }
        r.phase != Phase::Open || missing_dependency(r, all).is_none()
    })
}

/// Shows on an open issue whether it waits for another one.
pub fn mark_dependencies(all: &mut BTreeMap<String, IssueRecord>) -> Vec<String> {
    let mut changed = Vec::new();
    let snapshot = all.clone();
    for record in all.values_mut().filter(|r| r.phase == Phase::Open && !r.needs_person()) {
        let (exec, reason) = match missing_dependency(record, &snapshot) {
            Some(reason) => (Exec::WaitingForDependency, reason),
            None => (Exec::Ready, String::new()),
        };
        let shown = record.wait.as_ref().map(|w| w.reason.clone()).unwrap_or_default();
        if record.exec != exec && matches!(record.exec, Exec::Ready | Exec::WaitingForDependency) || (exec == Exec::WaitingForDependency && shown != reason) {
            record.exec = exec;
            record.wait = (exec == Exec::WaitingForDependency).then(|| crate::store::Wait { until: 0, limit: String::new(), reason });
            changed.push(record.id.clone());
        }
    }
    changed
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::Wait;

    fn issue(number: u32, phase: Phase, exec: Exec, priority: u8, depends_on: &[u32]) -> (String, IssueRecord) {
        let id = format!("ISSUE-{number:03}");
        (id.clone(), IssueRecord { id, number, phase, exec, priority, depends_on: depends_on.to_vec(), ..Default::default() })
    }

    fn limits(max_parallel: usize, mode: Mode) -> Limits {
        Limits { max_parallel, mode, hold: false, budget: None }
    }

    #[test]
    fn a_blocked_issue_holds_back_only_what_depends_on_it() {
        // The backlog of the requirement: 083 done, 084 blocked, 085 depends on 084, 086 running, 087 and 088 ready.
        let all: BTreeMap<String, IssueRecord> = [
            issue(83, Phase::Done, Exec::Completed, 1, &[]),
            issue(84, Phase::Planning, Exec::HumanDecisionRequired, 0, &[]),
            issue(85, Phase::Open, Exec::Ready, 0, &[84]),
            issue(86, Phase::Implementing, Exec::Running, 1, &[]),
            issue(87, Phase::Open, Exec::Ready, 2, &[83]),
            issue(88, Phase::Open, Exec::Ready, 1, &[]),
        ]
        .into_iter()
        .collect();
        let running: HashSet<String> = ["ISSUE-086".to_string()].into();
        assert_eq!(plan(&all, &running, 0, &limits(3, Mode::Normal)), ["ISSUE-088", "ISSUE-087"]);
        assert_eq!(missing_dependency(&all["ISSUE-085"], &all).unwrap(), "ISSUE-084 is blocked");
        assert!(work_left(&all));
        // The same input gives the same order, every time.
        assert_eq!(plan(&all, &running, 0, &limits(3, Mode::Normal)), plan(&all, &running, 0, &limits(3, Mode::Normal)));
        assert_eq!(plan(&all, &running, 0, &limits(2, Mode::Normal)), ["ISSUE-088"]);
        assert!(plan(&all, &running, 0, &Limits { hold: true, ..limits(3, Mode::Normal) }).is_empty());
    }

    #[test]
    fn at_most_five_independent_issues_are_worked_on_at_the_same_time() {
        // Eight issues: ISSUE-008 depends on ISSUE-001, the others on nothing. The first `started` of them are at work.
        let backlog = |started: u32| -> BTreeMap<String, IssueRecord> {
            (1..=8u32)
                .map(|n| {
                    let depends_on: &[u32] = if n == 8 { &[1] } else { &[] };
                    let (phase, exec) = if n <= started { (Phase::Implementing, Exec::Running) } else { (Phase::Open, Exec::Ready) };
                    issue(n, phase, exec, 1, depends_on)
                })
                .collect()
        };
        let at_work = |started: u32| -> HashSet<String> { (1..=started).map(|n| format!("ISSUE-{n:03}")).collect() };
        let five = ["ISSUE-001", "ISSUE-002", "ISSUE-003", "ISSUE-004", "ISSUE-005"];
        assert_eq!(plan(&backlog(0), &at_work(0), 0, &limits(5, Mode::Normal)), five);
        // A higher setting does not lift the limit.
        assert_eq!(plan(&backlog(0), &at_work(0), 0, &limits(9, Mode::Normal)), five);
        // A free place goes to the next independent issue, and with five at work nothing is started.
        assert_eq!(plan(&backlog(4), &at_work(4), 0, &limits(9, Mode::Normal)), ["ISSUE-005"]);
        assert!(plan(&backlog(5), &at_work(5), 0, &limits(9, Mode::Normal)).is_empty());
        // Issues between two stages count as well: they hold their place although no worker has them right now.
        assert_eq!(plan(&backlog(5), &at_work(3), 0, &limits(9, Mode::Normal)), ["ISSUE-004", "ISSUE-005"]);
    }

    #[test]
    fn started_work_comes_first_and_nothing_new_starts_near_or_at_a_limit() {
        let mut all: BTreeMap<String, IssueRecord> = [issue(1, Phase::Open, Exec::Ready, 0, &[]), issue(2, Phase::Implementing, Exec::WaitingForQuota, 3, &[]), issue(3, Phase::Verifying, Exec::Ready, 3, &[])].into_iter().collect();
        all.get_mut("ISSUE-002").unwrap().wait = Some(Wait { until: 500, limit: "five_hour".into(), reason: String::new() });
        all.get_mut("ISSUE-003").unwrap().lane = true;
        let none = HashSet::new();
        // Before the reset only the issue that does not wait goes on; the open one must not start at the limit.
        assert_eq!(plan(&all, &none, 100, &limits(3, Mode::Exhausted { until: 500 })), ["ISSUE-003"]);
        assert_eq!(next_wake(&all, 100), Some(500));
        // After the reset: the interrupted issue is continued before a new one is started.
        assert_eq!(plan(&all, &none, 500, &limits(3, Mode::Normal)), ["ISSUE-003", "ISSUE-002", "ISSUE-001"]);
        assert_eq!(plan(&all, &none, 500, &limits(3, Mode::Checkpoint)), ["ISSUE-003", "ISSUE-002"]);
        assert_eq!(plan(&all, &none, 500, &limits(3, Mode::Conserve)), ["ISSUE-003"]);
        assert_eq!(plan(&all, &none, 500, &Limits { budget: Some(0), ..limits(3, Mode::Normal) }), ["ISSUE-003", "ISSUE-002"]);
    }

    #[test]
    fn the_lane_is_offered_to_one_waiting_issue_when_it_is_free() {
        let lane_wait = Some(Wait { until: 0, limit: String::new(), reason: LANE.into() });
        let mut all: BTreeMap<String, IssueRecord> = [issue(1, Phase::Integrating, Exec::WaitingForResource, 2, &[]), issue(2, Phase::Integrating, Exec::WaitingForResource, 1, &[]), issue(3, Phase::Merging, Exec::Ready, 5, &[])].into_iter().collect();
        all.get_mut("ISSUE-001").unwrap().wait = lane_wait.clone();
        all.get_mut("ISSUE-002").unwrap().wait = lane_wait;
        all.get_mut("ISSUE-003").unwrap().lane = true;
        let none = HashSet::new();
        assert_eq!(plan(&all, &none, 0, &limits(3, Mode::Normal)), ["ISSUE-003"]);
        all.get_mut("ISSUE-003").unwrap().phase = Phase::Done;
        all.get_mut("ISSUE-003").unwrap().lane = false;
        assert_eq!(plan(&all, &none, 0, &limits(3, Mode::Normal)), ["ISSUE-002"]);
        let mut cycle: BTreeMap<String, IssueRecord> = [issue(1, Phase::Open, Exec::Ready, 0, &[2]), issue(2, Phase::Open, Exec::Ready, 0, &[1])].into_iter().collect();
        assert!(!work_left(&cycle) && plan(&cycle, &none, 0, &limits(3, Mode::Normal)).is_empty());
        assert_eq!(mark_dependencies(&mut cycle).len(), 2);
        assert_eq!(cycle["ISSUE-001"].exec, Exec::WaitingForDependency);
    }
}
