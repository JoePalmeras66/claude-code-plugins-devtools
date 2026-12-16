#!/usr/bin/env bash
# Contract test of the result collection of a Herdr-run implementer
# (scripts/herdr-result.sh collect) against a temporary repository whose
# package worktree comes from work-packages.sh, a context opened by
# herdr-context.sh, an agent started by herdr-agent.sh start, and the
# deterministic fake in tests/fakes/herdr. The status must come from evidence
# only (report line, worktree); the agent state and the pane text never decide.
# No Herdr server is needed; jq is. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-herdr-result.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
cd "$plugin_root"
result_sh="$plugin_root/scripts/herdr-result.sh"
agent_sh="$plugin_root/scripts/herdr-agent.sh"
ctx_sh="$plugin_root/scripts/herdr-context.sh"
wp_sh="$plugin_root/scripts/work-packages.sh"
fake="$plugin_root/tests/fakes/herdr"

jq --version >/dev/null 2>&1 || { echo "jq is required to run this test" >&2; exit 1; }
[[ -x "$result_sh" ]] || { echo "scripts/herdr-result.sh must exist and be executable" >&2; exit 1; }
[[ -x "$fake" ]] || { echo "tests/fakes/herdr must exist and be executable" >&2; exit 1; }
bash -n "$result_sh"

# Static contracts: the collector never acts on the agent or on git, reaches Herdr only through
# the boundary, and takes its status set from the implementer's documented lines.
# Captured once, grepped from a variable: a live pipeline into `grep -q` gets EPIPE under pipefail.
code="$(grep -v '^[[:space:]]*#' "$result_sh")"
if grep -Eq 'send-keys|send-text|agent prompt|agent start|agent wait|pane run|pane write' <<<"$code"; then
  echo "herdr-result.sh must never prompt, start, wait for or answer an agent" >&2; exit 1
fi
if grep -Eq 'git ([-C] *[^ ]+ +)?(commit|merge|checkout|switch|reset|clean|worktree|branch -D|branch -d|push|add|stash|rebase|restore)' <<<"$code"; then
  echo "herdr-result.sh must run no git command that writes" >&2; exit 1
fi
if grep -Eq '\$\{?CLAUDE_ISSUE_HERDR_BIN|command -v herdr|herdr\.exe|\.herdr/' <<<"$code"; then
  echo "herdr-result.sh must reach Herdr only through scripts/herdr.sh" >&2; exit 1
fi
grep -Eq 'herdr(_sh|\.sh)" call' <<<"$code" || { echo "herdr-result.sh must call the boundary" >&2; exit 1; }
# The status set comes from the portable role contract (ISSUE-016); agents/ only has to stay in sync.
for value in READY_FOR_MERGE READY_FOR_VERIFICATION BLOCKED; do
  grep -Fq "IMPLEMENTATION_STATUS: $value" roles/issue-implementer.md || { echo "roles/issue-implementer.md must document $value" >&2; exit 1; }
  grep -Fq "$value" <<<"$code" || { echo "herdr-result.sh must accept $value" >&2; exit 1; }
done
grep -Fq 'claim all acceptance criteria pass' roles/issue-implementer.md || { echo "the implementer contract must still not claim acceptance" >&2; exit 1; }
grep -Fq 'Never trust the implementer' roles/acceptance-verifier.md || { echo "the verifier contract must still not trust the implementer" >&2; exit 1; }
grep -Fq 'Never trust the implementer' agents/acceptance-verifier.md || { echo "the Claude adapter must stay in sync with the contract (roles.sh sync)" >&2; exit 1; }
if grep -q 'VERIFICATION: PASS' "$result_sh"; then echo "herdr-result.sh must never emit VERIFICATION: PASS" >&2; exit 1; fi
# The develop-issue corpus: SKILL.md with its triggered references inlined (issue 110).
. "$plugin_root/tests/lib/skill-corpus.sh"
develop_skill_corpus="$(skill_corpus "$plugin_root/skills/develop-issue")"
grep -Fq 'herdr-agent.sh" start <number> <ctx>' <<<"$develop_skill_corpus" || { echo "skills/develop-issue/SKILL.md must start its implementers on Herdr (ISSUE-009)" >&2; exit 1; }
if grep -Eq 'Delegate to `issue-implementer`|Start all `issue-implementer`' <<<"$develop_skill_corpus"; then
  echo "skills/develop-issue/SKILL.md must not run implementers as subagents after the cutover (ISSUE-009)" >&2; exit 1
fi

tmp="$(fixture_tmpdir claude-herdr-result-test)"
trap 'rm -rf "$tmp" || true' EXIT
fake_dir="$tmp/fake"
mkdir -p "$fake_dir"
export HERDR_FAKE_DIR="$fake_dir"
export CLAUDE_ISSUE_HERDR_BIN="$fake"
unset CLAUDE_PLUGIN_ROOT

repo="$tmp/repo"
git -c init.defaultBranch=master init -q "$repo"
git -C "$repo" config user.email test@example.com
git -C "$repo" config user.name test
git -C "$repo" config core.autocrlf false
git -C "$repo" config commit.gpgsign false
printf 'a\n' >"$repo/a.txt"
# The skill's step 0 guarantees these ignore lines in every project.
printf '.claude/worktrees/workflow/\n.claude/worktrees/\n' >"$repo/.gitignore"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
git -C "$repo" switch -q -c issue/9-topic
(cd "$repo" && bash "$wp_sh" create 9 HEAD a >/dev/null)
root="$(git -C "$repo" rev-parse --show-toplevel)"
main_head="$(git -C "$repo" rev-parse HEAD)"
wp_a="$root/.claude/worktrees/issue-9/wp-a"
records="$repo/.claude/worktrees/workflow/issue-9/herdr"
record="$records/wp-a.json"
result_file="$records/wp-a.result.json"
reports="$repo/.claude/worktrees/workflow/issue-9/reports"
report="$reports/wp-a.md"
pause_record="$repo/.claude/worktrees/workflow/issue-9/recovery/usage-pause/wp-a.json"
log_file="$repo/.claude/worktrees/workflow/issue-9/logs/wp-a/herdr-agent.txt"
mkdir -p "$reports"

scenario() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$fake_dir/scenario"; }
# scenario_profiles <config dir> [enabled]: the two replies scripts/herdr.sh
# needs to find the profile capability (ISSUE-014). plugin_root points at the
# REAL herdr-plugins/issue-workflow-profiles of this repository, so the real
# resolver runs against the temporary profiles.ini below; only the Herdr server
# is faked.
profiles_plugin_root="$(cd "$plugin_root/../.." && pwd)/herdr-plugins/issue-workflow-profiles"
profiles_dir="$tmp/profiles"
mkdir -p "$profiles_dir"
printf '[profile issue-implementer]\nkind = claude\n' >"$profiles_dir/profiles.ini"
scenario_profiles() {
  scenario 'plugin list --json' 0 "$(jq -cn --arg r "$profiles_plugin_root" --argjson e "${2:-true}" \
    '{type: "plugin_list", plugins: [{plugin_id: "issue-workflow.profiles", name: "issue-workflow profiles", version: "0.1.0", enabled: $e, plugin_root: $r}]}' | tr -d '\r')\n"
  scenario 'plugin config-dir issue-workflow.profiles' 0 "$1\n"
}
reset_fake() { rm -f "$fake_dir/scenario" "$fake_dir/calls.jsonl"; }
run_collect() {
  set +e
  (cd "$repo" && bash "$result_sh" "$@") >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(<"$tmp/out")"
  err="$(<"$tmp/err")"
}
collect() { run_collect collect 9 wp-a --report "$report" "$@"; }
ncalls() {
  local count=0 line
  if [[ -f "$fake_dir/calls.jsonl" ]]; then
    while IFS= read -r line; do count=$((count + 1)); done <"$fake_dir/calls.jsonl"
  fi
  printf '%s\n' "$count"
}
calls_joined() { if [[ -f "$fake_dir/calls.jsonl" ]]; then jq -j 'join(" ") | gsub("\r"; "") | gsub("\n"; "|") + "|"' "$fake_dir/calls.jsonl"; fi; }
put_record() { jq -c "$1" "$record" | tr -d '\r' >"$record.tmp" && mv "$record.tmp" "$record"; }
out_check() { printf '%s' "$out" | jq -e "$1" >/dev/null || { echo "$2: $out" >&2; exit 1; }; }
expect_status() {
  # expect_status <status> <exit>
  [[ $rc -eq $2 ]] || { echo "expected exit $2 for $1, got $rc: $out $err" >&2; exit 1; }
  out_check ".status == \"$1\"" "expected status $1"
  [[ "$(cat "$result_file")" == "$out" ]] || { echo "the result file must equal stdout" >&2; exit 1; }
  out_check '.evidence | has("dirty") and has("untracked") and has("modified") and has("commits") and has("branch") and has("branchMismatch") and has("agentStatus") and has("herdrError") and has("outputFile")' "evidence fields missing"
  out_check '.reasons | type == "array" and length > 0' "reasons must be a non-empty array"
  out_check '.reasons | any(test("proves nothing"))' "the reasons must say that the agent state proves nothing"
}

agent_json() { printf '{"terminal_id":"t-%s","agent_status":"%s","workspace_id":"ws-a","tab_id":"tab-a","pane_id":"%s","focused":false,"revision":3,"name":"%s","agent":"claude","display_agent":"Claude","interactive_ready":true,"launch_pending":false,"cwd":null,"state_labels":{},"tokens":{}}' "$2" "$3" "$2" "$1"; }
agent_info() { printf '{"type":"agent_info","agent":'; agent_json iw9-wp-a pane-a "$1"; printf '}\n'; }
herdr_error() { printf '{"id":"r","error":{"code":"%s","message":"%s"}}\n' "$1" "$2"; }
read_reply() {
  local v
  v=$(jq -jcn --arg text "$1" '{type: "pane_read", read: {pane_id: "pane-a", workspace_id: "ws-a", tab_id: "tab-a", source: "recent_unwrapped", format: "text", text: $text, revision: 7, truncated: false}}')
  v=${v//$'\r'/}
  v=${v//\\/\\\\}
  printf '%s\n\n' "$v"
}
opened_a='{"type":"worktree_opened","workspace":{"workspace_id":"ws-a","number":2,"label":"issue-9/wp-a","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-a","agent_status":"unknown"},"tab":{"tab_id":"tab-a","workspace_id":"ws-a","number":1,"label":"","focused":true,"pane_count":1,"agent_status":"unknown"},"root_pane":{"pane_id":"pane-a","terminal_id":"t-a","workspace_id":"ws-a","tab_id":"tab-a","focused":true,"agent_status":"unknown","revision":1},"worktree":{"path":"WT","branch":"issue/9-wp-a","is_bare":false,"is_detached":false,"is_prunable":false,"is_linked_worktree":true,"label":"issue-9/wp-a"},"already_open":false}'
info_a='{"type":"workspace_info","workspace":{"workspace_id":"ws-a","number":2,"label":"issue-9/wp-a","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-a","agent_status":"idle"}}'
pane_text="$(printf 'Implementing package a\n> done, all tests pass\nIMPLEMENTATION_STATUS: READY_FOR_MERGE\n<!-- iw-delivery 9/wp-a/1 -->\n')"

# The record comes from the real scripts once (context + agent); later cases edit it in place.
reset_fake
scenario 'worktree open *' 0 "$opened_a\n"
(cd "$repo" && bash "$ctx_sh" open 9 wp-a >/dev/null)
reset_fake
scenario 'workspace get ws-a' 0 "$info_a\n"
scenario 'agent list' 0 '{"type":"agent_list","agents":[]}\n'
scenario 'agent start *' 0 "{\"type\":\"agent_started\",\"agent\":$(agent_json iw9-wp-a pane-a idle),\"argv\":[\"claude\"]}\n"
scenario_profiles "$profiles_dir"
(cd "$repo" && bash "$agent_sh" start 9 wp-a --role issue-implementer >/dev/null)
reset_fake
put_record '.lastPrompt = {seq: 1, marker: "<!-- iw-delivery 9/wp-a/1 -->", promptFile: "p.md", sentAt: "2026-01-01T00:00:00Z", outcome: "delivered", herdrResult: "agent_prompted"}'
clean_record="$(cat "$record")"
reset_record() { printf '%s\n' "$clean_record" >"$record"; }
# idle_agent [status] [text]: the fake answers agent get/read for the started agent.
idle_agent() {
  reset_fake
  scenario 'agent get iw9-wp-a' 0 "$(agent_info "${1:-idle}")"
  scenario 'agent read iw9-wp-a *' 0 "$(read_reply "${2:-$pane_text}")"
}
write_report() { printf '%s\n' "$@" >"$report"; }
commit_wp() { printf '%s\n' "$1" >"$wp_a/$1.txt"; git -C "$wp_a" add -A; git -C "$wp_a" -c commit.gpgsign=false commit -q -m "feat(wp-a): $1"; }

# Usage and preconditions: 64 before anything, 2 without a record or from a linked worktree.
idle_agent
run_collect; [[ $rc -eq 64 && "$err" == *"usage: herdr-result.sh"* ]] || { echo "no arguments must exit 64 with usage, got $rc" >&2; exit 1; }
run_collect collect 9 wp-a; [[ $rc -eq 64 ]] || { echo "collect without --report must exit 64, got $rc" >&2; exit 1; }
run_collect collect 9 Wp-A --report "$report"; [[ $rc -eq 64 ]] || { echo "an invalid ctx must exit 64, got $rc" >&2; exit 1; }
run_collect collect 0 wp-a --report "$report"; [[ $rc -eq 64 ]] || { echo "an invalid issue must exit 64, got $rc" >&2; exit 1; }
run_collect status 9 wp-a --report "$report"; [[ $rc -eq 64 ]] || { echo "an unknown subcommand must exit 64, got $rc" >&2; exit 1; }
run_collect collect 9 wp-a --report "$report" --lines 0; [[ $rc -eq 64 ]] || { echo "--lines 0 must exit 64, got $rc" >&2; exit 1; }
run_collect collect 9 wp-a --report "$report" --bogus; [[ $rc -eq 64 ]] || { echo "an unknown option must exit 64, got $rc" >&2; exit 1; }
run_collect collect 9 wp-b --report "$report"; [[ $rc -eq 2 && "$err" == *"no context record"* ]] || { echo "collect without a record must exit 2, got $rc: $err" >&2; exit 1; }
set +e
(cd "$wp_a" && bash "$result_sh" collect 9 wp-a --report "$report") >/dev/null 2>"$tmp/err"; rc=$?
set -e
[[ $rc -eq 2 && "$(cat "$tmp/err")" == *"main working tree"* ]] || { echo "collect from a linked worktree must exit 2, got $rc" >&2; exit 1; }
[[ "$(ncalls)" -eq 0 && ! -f "$result_file" ]] || { echo "usage and precondition failures must not call Herdr or write a result" >&2; exit 1; }

# Idle agent, no report: MISSING (3); the pane text is saved for diagnosis and never decides,
# although it literally contains "done", "all tests pass" and an IMPLEMENTATION_STATUS line.
idle_agent
rm -f "$report"
collect; expect_status MISSING 3
# (jq is a native binary on Git Bash, which rewrites a POSIX path argument to C:/..., so only the tail
# of reportFile is compared.)
out_check '.reportStatus == null and (.reportFile | endswith("reports/wp-a.md")) and .mode == "package"' "MISSING must report a null reportStatus"
out_check '.evidence.agentStatus == "idle" and .evidence.herdrError == null' "agent evidence must be idle without herdrError"
out_check '.evidence.outputFile == ".claude/worktrees/workflow/issue-9/logs/wp-a/herdr-agent.txt"' "outputFile must point into logs/wp-a"
[[ -f "$log_file" && "$(cat "$log_file")" == "$pane_text" ]] || { echo "the pane text must be saved to $log_file" >&2; exit 1; }
[[ "$(calls_joined)" == "agent get iw9-wp-a|agent read iw9-wp-a --source recent-unwrapped --lines 200|" ]] || { echo "collect must only get and read the agent, got $(calls_joined)" >&2; exit 1; }
out_check '.reasons | any(test("does not exist"))' "MISSING must name the missing report"
out_check '.fields == {}' "collect must emit an empty fields object for a missing report"
out_check '.evidence.usagePause == null' "a missing pause record must yield null evidence"
# `done` is not a result either.
idle_agent done
collect; expect_status MISSING 3
out_check '.evidence.agentStatus == "done"' "agentStatus must be done"
# --lines is forwarded.
idle_agent
collect --lines 50; expect_status MISSING 3
[[ "$(calls_joined)" == *"--lines 50|" ]] || { echo "--lines must reach agent read" >&2; exit 1; }

# READY_FOR_MERGE with a committed, clean worktree: READY_FOR_MERGE (0), one commit on top of the
# merge base with the main working tree.
commit_wp one
write_report '# report' '## Progress' 'Done: 1' 'IMPLEMENTATION_STATUS: READY_FOR_MERGE'
idle_agent
collect; expect_status READY_FOR_MERGE 0
out_check '.reportStatus == "READY_FOR_MERGE"' "reportStatus must be READY_FOR_MERGE"
out_check '.evidence.dirty == false and .evidence.untracked == 0 and .evidence.modified == 0' "a clean worktree must be reported clean"
out_check '.evidence.commits == 1 and .evidence.base == "'"$main_head"'"' "commits must be counted against the merge base"
out_check '.evidence.branch == "issue/9-wp-a" and .evidence.branchMismatch == false' "the branch must match the record"
# The logical role is carried through for diagnosis and decides nothing (ISSUE-013): a record written
# before roles existed simply has none, and the status is the same either way.
out_check '.role == "issue-implementer"' "the result must carry the role of the record"
put_record 'del(.role)'
idle_agent
collect; expect_status READY_FOR_MERGE 0
out_check '.role == null' "a record without a role must collect with role null"
reset_record
# ISSUE-022: an implementer report is an index with a .d/ detail directory; collect reads the
# index alone, so a conflicting status in wp-a.d/ never decides.
report_d="$reports/wp-a.d"
mkdir -p "$report_d"
printf 'IMPLEMENTATION_STATUS: BLOCKED\nBLOCKER: detail only\n' >"$report_d/tests.md"
write_report '# report' '| Section | File | Bytes | Summary |' '|---|---|---|---|' '| TESTS | wp-a.d/tests.md | 40 | all green |' 'IMPLEMENTATION_STATUS: READY_FOR_MERGE'
idle_agent
collect; expect_status READY_FOR_MERGE 0
out_check '.reportStatus == "READY_FOR_MERGE"' "the index status must win over wp-a.d/ (ISSUE-022)"
write_report '# report' '| TESTS | wp-a.d/tests.md | 40 | all green |'
printf 'IMPLEMENTATION_STATUS: READY_FOR_MERGE\n' >"$report_d/tests.md"
idle_agent
collect; expect_status AMBIGUOUS 3
out_check '.reportStatus == "MALFORMED"' "a status only in wp-a.d/ must never be read (ISSUE-022)"
rm -rf "$report_d"
# The last IMPLEMENTATION_STATUS line wins.
write_report 'IMPLEMENTATION_STATUS: BLOCKED' 'BLOCKER: superseded' 'IMPLEMENTATION_STATUS: READY_FOR_MERGE'
idle_agent
collect; expect_status READY_FOR_MERGE 0
write_report 'IMPLEMENTATION_STATUS: READY_FOR_MERGE' 'IMPLEMENTATION_STATUS: BLOCKED'
idle_agent
collect; expect_status BLOCKED 7
# CRLF and trailing spaces in the report are tolerated.
printf 'IMPLEMENTATION_STATUS:   READY_FOR_MERGE  \r\n' >"$report"
idle_agent
collect; expect_status READY_FOR_MERGE 0
# --base is honoured, resolved to a SHA in the main working tree (where collect runs); an unknown
# base leaves commits null with a reason.
write_report 'IMPLEMENTATION_STATUS: READY_FOR_MERGE'
idle_agent
collect --base "issue/9-wp-a~1"; expect_status READY_FOR_MERGE 0
out_check '.evidence.commits == 1 and .evidence.base == "'"$main_head"'" and (.reasons | any(test("resolved in the main working tree")))' "--base must be used for the commit count"
# --base HEAD means the caller's HEAD (the main working tree), not the package worktree's own HEAD.
idle_agent
collect --base HEAD; expect_status READY_FOR_MERGE 0
out_check '.evidence.commits == 1 and .evidence.base == "'"$main_head"'"' "--base HEAD must resolve in the main working tree"
# A full SHA needs no resolution reason.
idle_agent
collect --base "$main_head"; expect_status READY_FOR_MERGE 0
out_check '.evidence.commits == 1 and .evidence.base == "'"$main_head"'" and (.reasons | any(test("resolved in the main")) | not)' "a SHA --base must be used as is"
idle_agent
collect --base no/such/ref; expect_status READY_FOR_MERGE 0
out_check '.evidence.commits == null and .evidence.base == null and (.reasons | any(test("not found")))' "an unknown --base must be reported"
# The mode's counterpart status passes through with a reason; the verifier decides.
write_report 'IMPLEMENTATION_STATUS: READY_FOR_VERIFICATION'
idle_agent
collect; expect_status READY_FOR_VERIFICATION 0
out_check '.reasons | any(test("other mode"))' "a status of the other mode must be flagged"

# READY with a dirty worktree (package mode): INCOMPLETE (3); the merger would refuse it.
write_report 'IMPLEMENTATION_STATUS: READY_FOR_MERGE'
printf 'wip\n' >"$wp_a/scratch.txt"
idle_agent
collect; expect_status INCOMPLETE 3
out_check '.evidence.dirty == true and .evidence.untracked == 1 and .evidence.modified == 0' "the dirty worktree must be reported"
out_check '.reasons | any(test("uncommitted"))' "INCOMPLETE must explain the dirty worktree"
printf 'changed\n' >"$wp_a/one.txt"
idle_agent
collect; expect_status INCOMPLETE 3
out_check '.evidence.untracked == 1 and .evidence.modified == 1' "modified and untracked must be counted separately"
rm -f "$wp_a/scratch.txt"
git -C "$wp_a" checkout -q -- one.txt
[[ -z "$(git -C "$wp_a" status --porcelain)" ]]

# READY with zero commits on top of the base: INCOMPLETE (3).
idle_agent
collect --base issue/9-wp-a; expect_status INCOMPLETE 3
out_check '.evidence.commits == 0 and (.reasons | any(test("no commits")))' "zero commits must be INCOMPLETE"

# Commit delegation (B6): a record with commit orchestrator and a READY_FOR_MERGE report whose work is
# uncommitted (dirty, no commits on top of the base) is READY_FOR_COMMIT (0); after the orchestrator
# commits the owned paths, collect is READY_FOR_MERGE. Without the key (self) a dirty package stays
# INCOMPLETE.
out_check '.evidence.commit == "self"' "a record without commit must report evidence.commit self"
wp_tip="$(git -C "$wp_a" rev-parse HEAD)"
printf 'delegated
' >"$wp_a/delegated.txt"
idle_agent
collect --base "$wp_tip"; expect_status INCOMPLETE 3
out_check '.evidence.commit == "self" and .evidence.dirty == true and (.reasons | any(test("uncommitted")))' "commit self with a dirty worktree must stay INCOMPLETE"
put_record '.commit = "self"'
idle_agent
collect --base "$wp_tip"; expect_status INCOMPLETE 3
put_record '.commit = "orchestrator"'
idle_agent
collect --base "$wp_tip"; expect_status READY_FOR_COMMIT 0
out_check '.evidence.commit == "orchestrator" and .evidence.dirty == true and .evidence.commits == 0 and .reportStatus == "READY_FOR_MERGE"' "READY_FOR_COMMIT evidence"
out_check '.reasons | any(test("work-packages.sh commit"))' "READY_FOR_COMMIT must name the commit step"
# Existing commits on top of the base, a branch mismatch or a report other than READY_FOR_MERGE keep
# the dirty package INCOMPLETE.
idle_agent
collect; expect_status INCOMPLETE 3
put_record '.branch = "issue/9-wp-zzz"'
idle_agent
collect --base "$wp_tip"; expect_status INCOMPLETE 3
put_record '.branch = "issue/9-wp-a"'
write_report 'IMPLEMENTATION_STATUS: READY_FOR_VERIFICATION'
idle_agent
collect --base "$wp_tip"; expect_status INCOMPLETE 3
write_report 'IMPLEMENTATION_STATUS: READY_FOR_MERGE'
[[ "$(git -C "$wp_a" rev-parse HEAD)" == "$wp_tip" ]] || { echo "the collector must not commit the delegated work" >&2; exit 1; }
git -C "$wp_a" add -A -- delegated.txt
git -C "$wp_a" -c commit.gpgsign=false commit -q -m "feat(wp-a): delegated"
idle_agent
collect --base "$wp_tip"; expect_status READY_FOR_MERGE 0
out_check '.evidence.commit == "orchestrator" and .evidence.dirty == false and .evidence.commits == 1' "the committed delegation must be READY_FOR_MERGE"
reset_record

# Branch mismatch: INCOMPLETE (3) in package mode.
put_record '.branch = "issue/9-wp-zzz"'
idle_agent
collect; expect_status INCOMPLETE 3
out_check '.evidence.branchMismatch == true and .evidence.branch == "issue/9-wp-a"' "the mismatch must be reported"
reset_record

# BLOCKED report: BLOCKED (7), also with a clean committed worktree.
write_report 'IMPLEMENTATION_STATUS: BLOCKED' 'BLOCKER: spec impossible'
idle_agent
collect; expect_status BLOCKED 7
out_check '.reportStatus == "BLOCKED"' "reportStatus must be BLOCKED"
out_check '.fields.BLOCKER == "spec impossible" and .fields.IMPLEMENTATION_STATUS == "BLOCKED"' "collect must expose the report fields"
# A delegate blocker is readable as fields.BLOCKER (issue 411); the existing keys stay.
write_report 'IMPLEMENTATION_STATUS: BLOCKED' 'BLOCKER: delegate codex:codex-rescue failed' 'COMMITS: none'
idle_agent
collect; expect_status BLOCKED 7
out_check '.status == "BLOCKED" and .fields.BLOCKER == "delegate codex:codex-rescue failed" and .fields.COMMITS == "none"' "collect must expose the delegate blocker as fields.BLOCKER"
out_check 'has("reportStatus") and has("reportFile") and has("canonicalReport") and has("mode") and has("role") and has("evidence") and has("reasons")' "fields must be additive"

# Pause evidence contains only fixed diagnostic fields, never record free text.
mkdir -p "$(dirname "$pause_record")"
jq -cn '{state:"PAUSED_USAGE_LIMIT",cycles:2,pausedAt:"2026-01-02T00:00:00Z",resetAt:"2026-01-03T00:00:00Z",resumedAt:null,wake:{id:"wake-1",dueAt:"2026-01-03T00:00:00Z",armedAt:"2026-01-02T00:00:00Z",consumedAt:null},history:["SECRET_RECORD_TEXT"]}' >"$pause_record"
idle_agent
collect; expect_status BLOCKED 7
out_check '.evidence.usagePause == {state:"PAUSED_USAGE_LIMIT",cycles:2,pausedAt:"2026-01-02T00:00:00Z",resetAt:"2026-01-03T00:00:00Z",nextWakeAt:"2026-01-03T00:00:00Z",resumedAt:null}' "armed pause evidence must expose the pending wake"
[[ "$out" != *SECRET_RECORD_TEXT* ]] || { echo "pause record free text escaped into result" >&2; exit 1; }
jq -c '.state="RUNNING" | .resumedAt="2026-01-03T00:01:00Z" | .wake.consumedAt="2026-01-03T00:00:00Z"' "$pause_record" >"$pause_record.tmp"
mv "$pause_record.tmp" "$pause_record"
idle_agent
collect; expect_status BLOCKED 7
out_check '.evidence.usagePause == {state:"RUNNING",cycles:2,pausedAt:"2026-01-02T00:00:00Z",resetAt:"2026-01-03T00:00:00Z",nextWakeAt:null,resumedAt:"2026-01-03T00:01:00Z"}' "resumed pause evidence must clear a consumed wake"

# A report from before the current agent start cannot block or complete this attempt.
write_report 'IMPLEMENTATION_STATUS: BLOCKED'
touch -t 200001010000 "$report"
idle_agent
collect; expect_status MISSING 3
out_check '.reportStatus == null and .evidence.reportStale == true and .evidence.reportMtime != null and .evidence.startedAt != null and (.reasons | any(test("previous attempt")))' "a stale BLOCKED report must be ignored"
out_check '.fields == {}' "collect must emit an empty fields object for a stale report"
# Checkpoint resume starts a new attempt; the previous report remains stale.
put_record '.startedAt = "2026-01-04T00:00:00Z"'
idle_agent
collect; expect_status MISSING 3
out_check '.evidence.reportStale == true and .reportStatus == null' "checkpoint resume must ignore a previous attempt report"
reset_record
write_report 'IMPLEMENTATION_STATUS: READY_FOR_MERGE'
touch -t 200001010000 "$report"
idle_agent
collect; expect_status MISSING 3
out_check '.reportStatus == null and .evidence.reportStale == true' "a stale READY report must not complete a clean package"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent read iw9-wp-a *' 1 '' "$(herdr_error agent_not_idle 'agent is working')"
collect; expect_status WORKING 8
out_check '.reportStatus == null and .evidence.reportStale == true and .evidence.herdrError.code == "agent_not_idle"' "a stale READY report with an active agent must be WORKING"
write_report 'IMPLEMENTATION_STATUS: BLOCKED'
idle_agent
collect; expect_status BLOCKED 7
out_check '.evidence.reportStale == false' "a fresh BLOCKED report must still block"
write_report 'IMPLEMENTATION_STATUS: READY_FOR_MERGE'
idle_agent
collect; expect_status READY_FOR_MERGE 0
out_check '.evidence.reportStale == false' "a fresh READY report must still complete"
# Session resume keeps the attempt start; its report remains current.
put_record '.startedAt = "2000-01-01T00:00:00Z"'
idle_agent
collect; expect_status READY_FOR_MERGE 0
out_check '.reportStatus == "READY_FOR_MERGE" and .evidence.reportStale == false' "session resume must accept the same attempt report"
reset_record
put_record 'del(.startedAt)'
write_report 'IMPLEMENTATION_STATUS: BLOCKED'
touch -t 200001010000 "$report"
idle_agent
collect; expect_status BLOCKED 7
out_check '.evidence.reportStale == false and .evidence.startedAt == null' "a report without a record start time must retain its status"
put_record '.startedAt = "not-a-date"'
idle_agent
collect; expect_status BLOCKED 7
out_check '.evidence.reportStale == false and .evidence.startedAt == "not-a-date"' "an unparsable start time must retain the report status"
reset_record

# Malformed report: no status line, or an unknown value -> AMBIGUOUS (3), reportStatus MALFORMED.
write_report '# report' '## Progress' 'Done: everything, all tests pass'
idle_agent
collect; expect_status AMBIGUOUS 3
out_check '.reportStatus == "MALFORMED" and (.reasons | any(test("no IMPLEMENTATION_STATUS")))' "a report without status line is MALFORMED"
write_report 'IMPLEMENTATION_STATUS: DONE'
idle_agent
collect; expect_status AMBIGUOUS 3
out_check '.reportStatus == "MALFORMED" and (.reasons | any(test("unknown IMPLEMENTATION_STATUS value")))' "an unknown value is MALFORMED"
write_report 'IMPLEMENTATION_STATUS: READY_FOR_MERGE | READY_FOR_VERIFICATION | BLOCKED'
idle_agent
collect; expect_status AMBIGUOUS 3
write_report 'IMPLEMENTATION_STATUS:'
idle_agent
collect; expect_status AMBIGUOUS 3

# An unresolved prompt makes a READY report AMBIGUOUS (3): observe must decide first.
write_report 'IMPLEMENTATION_STATUS: READY_FOR_MERGE'
for outcome in ambiguous pending unresolved; do
  put_record ".lastPrompt.outcome = \"$outcome\""
  idle_agent
  collect; expect_status AMBIGUOUS 3
  out_check '.reportStatus == "READY_FOR_MERGE" and (.reasons | any(test("observe")))' "an $outcome prompt must be AMBIGUOUS and point at observe"
done
reset_record

# The user cancelled the dialog and the agent is gone: BLOCKED (7), with or without a report.
put_record '.lastAnswer = {decision: "cancel", key: "esc", expect: "Do you want", at: "2026-01-01T00:00:00Z", statusAfter: null}'
reset_fake
scenario 'agent get iw9-wp-a' 1 '' "$(herdr_error not_found 'no such agent')"
rm -f "$report"
collect; expect_status BLOCKED 7
out_check '.evidence.agentStatus == "gone" and .evidence.outputFile == null and .evidence.herdrError == null and (.reasons | any(test("cancelled")))' "cancel + gone must be BLOCKED"
[[ "$(calls_joined)" == "agent get iw9-wp-a|" ]] || { echo "a gone agent must not be read" >&2; exit 1; }
write_report 'IMPLEMENTATION_STATUS: READY_FOR_MERGE'
reset_fake
scenario 'agent get iw9-wp-a' 1 '' "$(herdr_error not_found 'no such agent')"
collect; expect_status BLOCKED 7
# A gone agent without a cancel decides nothing: the report and worktree still do.
reset_record
reset_fake
scenario 'agent get iw9-wp-a' 1 '' "$(herdr_error not_found 'no such agent')"
collect; expect_status READY_FOR_MERGE 0
out_check '.evidence.agentStatus == "gone"' "a gone agent is reported as gone"

# Herdr failures never change the status: a READY report stays READY (0) with herdrError set, a
# missing report stays MISSING (3) with herdrError set — separately diagnosable from a verifier
# failure.
reset_fake
scenario 'agent get iw9-wp-a' 1 '' "$(herdr_error server_not_running 'no server')"
collect; expect_status READY_FOR_MERGE 0
out_check '.evidence.agentStatus == "unavailable" and .evidence.herdrError.code == "server_not_running" and .evidence.outputFile == null' "a Herdr error must land in herdrError"
out_check '.reasons | any(test("runtime failure, not a verdict"))' "a Herdr failure must be explained as a runtime failure"
rm -f "$report"
reset_fake
scenario 'agent get iw9-wp-a' 1 '' "$(herdr_error server_not_running 'no server')"
collect; expect_status MISSING 3
out_check '.evidence.herdrError.code == "server_not_running"' "MISSING with a Herdr failure must keep herdrError"
# A boundary failure (Herdr exited 70) and a missing binary (64) behave the same.
reset_fake
scenario 'agent get iw9-wp-a' 70 '' 'herdr crashed\n'
collect; expect_status MISSING 3
out_check '.evidence.agentStatus == "unavailable" and .evidence.herdrError.code == "boundary_exit_70"' "a boundary failure must be reported as boundary_exit_70"
write_report 'IMPLEMENTATION_STATUS: READY_FOR_MERGE'
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_BIN="$tmp/no-such-herdr" bash "$result_sh" collect 9 wp-a --report "$report") >"$tmp/out" 2>"$tmp/err"; rc=$?
set -e
out="$(cat "$tmp/out")"; err="$(cat "$tmp/err")"
expect_status READY_FOR_MERGE 0
out_check '.evidence.herdrError.code == "boundary_exit_64"' "a missing Herdr binary must be reported as boundary_exit_64, not as a verdict"
# A failing `agent read` keeps the status from `agent get` and reports the read error.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent read iw9-wp-a *' 1 '' "$(herdr_error pane_gone 'pane closed')"
collect; expect_status READY_FOR_MERGE 0
out_check '.evidence.agentStatus == "idle" and .evidence.herdrError.code == "pane_gone" and .evidence.outputFile == null' "a failing read must be reported without changing the status"
# A read refused with agent_not_idle means the settle was premature: a missing report or an
# unfinished (dirty) package is WORKING (8), not a failure; a READY report is unaffected.
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent read iw9-wp-a *' 1 '' "$(herdr_error agent_not_idle 'agent is working')"
collect; expect_status READY_FOR_MERGE 0
out_check '.evidence.herdrError.code == "agent_not_idle"' "agent_not_idle must be reported"
rm -f "$report"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent read iw9-wp-a *' 1 '' "$(herdr_error agent_not_idle 'agent is working')"
collect; expect_status WORKING 8
out_check '.reportStatus == null and .evidence.herdrError.code == "agent_not_idle" and (.reasons | any(test("settled was premature")))' "a premature settle must be WORKING"
write_report 'IMPLEMENTATION_STATUS: READY_FOR_MERGE'
printf 'wip
' >"$wp_a/scratch.txt"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info working)"
scenario 'agent read iw9-wp-a *' 1 '' "$(herdr_error agent_not_idle 'agent is working')"
collect; expect_status WORKING 8
rm -f "$wp_a/scratch.txt"
# Another read failure leaves MISSING at 3.
rm -f "$report"
reset_fake
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent read iw9-wp-a *' 1 '' "$(herdr_error pane_gone 'pane closed')"
collect; expect_status MISSING 3
write_report 'IMPLEMENTATION_STATUS: READY_FOR_MERGE'
# A record without a started agent needs no Herdr at all.
put_record 'del(.agentName, .agentPaneId)'
reset_fake
collect; expect_status READY_FOR_MERGE 0
out_check '.evidence.agentStatus == "unstarted" and (.reasons | any(test("no agent was started")))' "an unstarted agent is reported as such"
[[ "$(ncalls)" -eq 0 ]] || { echo "an unstarted agent must not be looked up" >&2; exit 1; }
reset_record

# Wave 2: a package created on issue/9-integration counts its commits against that branch.
git -C "$repo" branch issue/9-integration HEAD
git -C "$repo" worktree add -q "$repo/.claude/worktrees/issue-9/integration" issue/9-integration
printf 'integrated\n' >"$repo/.claude/worktrees/issue-9/integration/int.txt"
git -C "$repo/.claude/worktrees/issue-9/integration" add -A
git -C "$repo/.claude/worktrees/issue-9/integration" -c commit.gpgsign=false commit -q -m "integration"
(cd "$repo" && bash "$wp_sh" create 9 issue/9-integration b >/dev/null)
wp_b="$root/.claude/worktrees/issue-9/wp-b"
jq -c '.ctx = "wp-b" | .path = "'"$wp_b"'" | .branch = "issue/9-wp-b" | .agentName = "iw9-wp-b" | .label = "issue-9/wp-b"' "$record" | tr -d '\r' >"$records/wp-b.json"
report_b="$reports/wp-b.md"
printf 'IMPLEMENTATION_STATUS: READY_FOR_MERGE\n' >"$report_b"
reset_fake
scenario 'agent get iw9-wp-b' 0 "$(printf '{"type":"agent_info","agent":%s}\n' "$(agent_json iw9-wp-b pane-b idle)")"
scenario 'agent read iw9-wp-b *' 0 "$(read_reply 'b')"
run_collect collect 9 wp-b --report "$report_b"
[[ $rc -eq 3 ]] && printf '%s' "$out" | jq -e '.status == "INCOMPLETE" and .evidence.base == "issue/9-integration" and .evidence.commits == 0' >/dev/null \
  || { echo "a wave-2 package must count against issue/9-integration: $rc $out" >&2; exit 1; }
printf 'b\n' >"$wp_b/b.txt"; git -C "$wp_b" add -A; git -C "$wp_b" -c commit.gpgsign=false commit -q -m "feat(wp-b): b"
reset_fake
scenario 'agent get iw9-wp-b' 0 "$(printf '{"type":"agent_info","agent":%s}\n' "$(agent_json iw9-wp-b pane-b idle)")"
scenario 'agent read iw9-wp-b *' 0 "$(read_reply 'b')"
run_collect collect 9 wp-b --report "$report_b"
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.status == "READY_FOR_MERGE" and .evidence.base == "issue/9-integration" and .evidence.commits == 1' >/dev/null \
  || { echo "a committed wave-2 package must be READY_FOR_MERGE: $rc $out" >&2; exit 1; }
[[ -f "$repo/.claude/worktrees/workflow/issue-9/logs/wp-b/herdr-agent.txt" ]] || { echo "the wave-2 pane text must be saved under logs/wp-b" >&2; exit 1; }

# Single mode: the implementer works uncommitted in the main working tree, so a dirty tree is the
# expected state and READY_FOR_VERIFICATION passes (0); commits is null without --base.
reset_fake
scenario 'workspace create *' 0 '{"type":"workspace_created","workspace":{"workspace_id":"ws-s","number":3,"label":"issue-9","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-s","agent_status":"unknown"},"tab":{"tab_id":"tab-s","workspace_id":"ws-s","number":1,"label":"","focused":true,"pane_count":1,"agent_status":"unknown"},"root_pane":{"pane_id":"pane-s","terminal_id":"t","workspace_id":"ws-s","tab_id":"tab-s","focused":true,"agent_status":"unknown","revision":1}}\n'
(cd "$repo" && bash "$ctx_sh" open 9 single >/dev/null)
jq -c '.role = "issue-implementer" | .agentName = "iw9-single" | .agentPaneId = "pane-s" | .agentKind = "claude"' "$records/single.json" | tr -d '\r' >"$records/single.json.tmp" && mv "$records/single.json.tmp" "$records/single.json"
report_s="$reports/single.md"
printf 'IMPLEMENTATION_STATUS: READY_FOR_VERIFICATION\n' >"$report_s"
printf 'edited\n' >>"$repo/a.txt"
printf 'new\n' >"$repo/new.txt"
reset_fake
scenario 'agent get iw9-single' 0 "$(printf '{"type":"agent_info","agent":%s}\n' "$(agent_json iw9-single pane-s idle)")"
scenario 'agent read iw9-single *' 0 "$(read_reply 'single')"
run_collect collect 9 single --report "$report_s"
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.status == "READY_FOR_VERIFICATION" and .mode == "single" and .evidence.dirty == true and .evidence.modified == 1 and .evidence.untracked == 1 and .evidence.commits == null and .evidence.branch == "issue/9-topic" and .evidence.branchMismatch == false' >/dev/null \
  || { echo "single mode must accept a dirty main tree: $rc $out" >&2; exit 1; }
printf '%s' "$out" | jq -e '.role == "issue-implementer"' >/dev/null || { echo "the result must carry the logical role of the record (ISSUE-013): $out" >&2; exit 1; }
[[ "$(cat "$records/single.result.json")" == "$out" ]] || { echo "the single result file must equal stdout" >&2; exit 1; }
[[ -f "$repo/.claude/worktrees/workflow/issue-9/logs/single/herdr-agent.txt" ]] || { echo "the single pane text must be saved under logs/single" >&2; exit 1; }
# With --base the commits are counted; a branch mismatch still downgrades single mode.
reset_fake
scenario 'agent get iw9-single' 0 "$(printf '{"type":"agent_info","agent":%s}\n' "$(agent_json iw9-single pane-s idle)")"
scenario 'agent read iw9-single *' 0 "$(read_reply 'single')"
run_collect collect 9 single --report "$report_s" --base master
[[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.evidence.commits == 0 and .evidence.base == "'"$main_head"'"' >/dev/null || { echo "--base must count commits in single mode: $out" >&2; exit 1; }
jq -c '.branch = "master"' "$records/single.json" | tr -d '\r' >"$records/single.json.tmp" && mv "$records/single.json.tmp" "$records/single.json"
reset_fake
scenario 'agent get iw9-single' 0 "$(printf '{"type":"agent_info","agent":%s}\n' "$(agent_json iw9-single pane-s idle)")"
scenario 'agent read iw9-single *' 0 "$(read_reply 'single')"
run_collect collect 9 single --report "$report_s"
[[ $rc -eq 3 ]] && printf '%s' "$out" | jq -e '.status == "INCOMPLETE" and .evidence.branchMismatch == true' >/dev/null || { echo "a branch mismatch must be INCOMPLETE in single mode: $rc $out" >&2; exit 1; }
# Nothing was committed, checked out or cleaned by the collector.
[[ "$(git -C "$repo" rev-parse HEAD)" == "$main_head" && -f "$repo/new.txt" && "$(git -C "$repo" symbolic-ref --short HEAD)" == "issue/9-topic" ]] \
  || { echo "the collector must leave the main working tree alone" >&2; exit 1; }
[[ -z "$(git -C "$wp_a" status --porcelain)" && -z "$(git -C "$wp_b" status --porcelain)" ]] || { echo "the collector must leave the package worktrees alone" >&2; exit 1; }
git -C "$repo" checkout -q -- a.txt
rm -f "$repo/new.txt"
(cd "$repo" && bash "$wp_sh" status 9 >/dev/null)

# ---------------------------------------------------------------------------------------------
# `role` (ISSUE-017): the result of a workflow role that owns no worktree comes from its report
# file alone. The key may contain a space, the LAST matching line decides, `fields` carries the
# last value of every `^[A-Z][A-Z_ ]*:` line, the agent evidence is best effort and decides
# nothing, and no git command runs at all.
role_reports="$repo/.claude/worktrees/workflow/issue-9/reports"
mkdir -p "$role_reports"
role_report="$role_reports/packages.md"
role_result="$records/role-wpp.result.json"
wpp_accept='single|[0-9]+ packages in [0-9]+ waves'
run_role() { run_collect role 9 role-wpp --report "$role_report" --status-key 'WORK PACKAGES' --accept "$wpp_accept" "$@"; }

# Usage errors exit 64 before anything is read.
reset_fake
run_collect role 9 role-wpp --report "$role_report" --accept 'x'
[[ $rc -eq 64 ]] || { echo "role without --status-key must exit 64, got $rc" >&2; exit 1; }
run_collect role 9 role-wpp --report "$role_report" --status-key 'WORK PACKAGES'
[[ $rc -eq 64 ]] || { echo "role without --accept must exit 64, got $rc" >&2; exit 1; }
run_collect role select wp-a --report "$role_report" --status-key A --accept 'x'
[[ $rc -eq 64 ]] || { echo "the issue select must only run role-sel, got $rc" >&2; exit 1; }
run_collect role 9 Role-Wpp --report "$role_report" --status-key A --accept 'x'
[[ $rc -eq 64 ]] || { echo "an invalid role context must exit 64, got $rc" >&2; exit 1; }
run_collect role 9 role-wpp --report "$role_report" --status-key 'work packages' --accept 'x'
[[ $rc -eq 64 ]] || { echo "a lowercase status key must exit 64, got $rc" >&2; exit 1; }
[[ "$(ncalls)" -eq 0 ]] || { echo "usage errors must never call Herdr" >&2; exit 1; }

# A missing report is MISSING (exit 3), and nothing but the report was consulted.
reset_fake
rm -f "$role_report"
run_role
[[ $rc -eq 3 ]] || { echo "a missing role report must exit 3, got $rc: $out $err" >&2; exit 1; }
out_check '.status == "MISSING" and .reportStatus == null and .fields == {}' "a missing report must be MISSING"
[[ "$(cat "$role_result")" == "$out" ]] || { echo "the role result file must equal stdout" >&2; exit 1; }

# Accepted value, a key with a space, the last line winning, and the named fields.
reset_fake
printf 'WORK PACKAGES: BLOCKED\nMANIFEST: .claude/worktrees/workflow/issue-9/packages.ini\nWAVES: [["a"],["b"]]\nDIRTY_OWNED_PATHS: no\n- a (wave 1): goal | owns 2 paths | test: true\nWORK PACKAGES: 3 packages in 2 waves\n' >"$role_report"
run_role
[[ $rc -eq 0 ]] || { echo "an accepted role status must exit 0, got $rc: $out $err" >&2; exit 1; }
out_check '.status == "3 packages in 2 waves" and .statusKey == "WORK PACKAGES" and .ctx == "role-wpp"' "the last WORK PACKAGES line must decide"
out_check '.fields["WORK PACKAGES"] == "3 packages in 2 waves"' "fields must carry the last value of a key with a space"
out_check '.fields.MANIFEST == ".claude/worktrees/workflow/issue-9/packages.ini" and .fields.WAVES == "[[\"a\"],[\"b\"]]" and .fields.DIRTY_OWNED_PATHS == "no"' "fields must carry every uppercase line"
out_check '.evidence.agentStatus == "unstarted" and .evidence.herdrError == null' "without a record there is no agent evidence"
[[ "$(ncalls)" -eq 0 ]] || { echo "a role result without a context record must not call Herdr, got $(ncalls)" >&2; exit 1; }

# `single` is accepted by the same pattern, and a later line never loses to an earlier one.
reset_fake
printf 'WORK PACKAGES: 3 packages in 2 waves\nWORK PACKAGES: single\n' >"$role_report"
run_role
[[ $rc -eq 0 ]] || { echo "single must be accepted, got $rc: $out" >&2; exit 1; }
out_check '.status == "single"' "the last line must win"

# The blocked value exits 7 and stays the status; BLOCKER is available as a field.
reset_fake
printf 'WORK PACKAGES: BLOCKED\nBLOCKER: the plan names no files\n' >"$role_report"
run_role
[[ $rc -eq 7 ]] || { echo "a blocked role status must exit 7, got $rc: $out" >&2; exit 1; }
out_check '.status == "BLOCKED" and .fields.BLOCKER == "the plan names no files"' "BLOCKED must stay the status"

# A role record start time invalidates a report from an earlier attempt.
jq -cn '{issue: 9, ctx: "role-wpp", startedAt: "2026-01-01T00:00:00Z"}' >"$records/role-wpp.json"
touch -t 200001010000 "$role_report"
run_role
[[ $rc -eq 3 ]] || { echo "a stale blocked role report must exit 3, got $rc: $out" >&2; exit 1; }
out_check '.status == "MISSING" and .reportStatus == null and .fields == {} and .evidence.reportStale == true and .evidence.reportMtime != null and .evidence.startedAt != null' "a stale blocked role report must be ignored"
rm -f "$records/role-wpp.json"
printf 'WORK PACKAGES: BLOCKED\nBLOCKER: current\n' >"$role_report"
run_role
[[ $rc -eq 7 ]] || { echo "a fresh role report without a record must still block, got $rc: $out" >&2; exit 1; }
out_check '.evidence.reportStale == false and .evidence.startedAt == null and .fields.BLOCKER == "current" and (.reasons[0] | test("role reported")) and (.reasons[1] | test("no context record"))' "a fresh role report without a record must retain its fields and reason order"

# An unexpected value and a missing key line are MALFORMED (exit 3), never guessed.
reset_fake
printf 'WORK PACKAGES: almost ready\n' >"$role_report"
run_role
[[ $rc -eq 3 ]] || { echo "an unexpected value must exit 3, got $rc: $out" >&2; exit 1; }
out_check '.status == "MALFORMED" and .reportStatus == "almost ready"' "an unexpected value must be MALFORMED"
reset_fake
printf '# report\nMANIFEST: x\n' >"$role_report"
run_role
[[ $rc -eq 3 ]] || { echo "a report without the key must exit 3, got $rc: $out" >&2; exit 1; }
out_check '.status == "MALFORMED" and .reportStatus == null and .fields.MANIFEST == "x"' "a missing key line must be MALFORMED"

# The planner path: PLAN_STATUS as the last line of plan.md, and the interrupted plan (no status
# line at all) as the exit 3 that starts a bounded continuation.
plan_file="$repo/.claude/worktrees/workflow/issue-9/plan.md"
reset_fake
printf '# Plan for issue #9\n\n## Progress\n\nNext: section 3\n' >"$plan_file"
run_collect role 9 role-plan --report "$plan_file" --status-key PLAN_STATUS --accept 'READY'
[[ $rc -eq 3 ]] || { echo "an interrupted planner must exit 3, got $rc: $out" >&2; exit 1; }
out_check '.status == "MALFORMED"' "an interrupted plan has no PLAN_STATUS line"
reset_fake
# ISSUE-021: a finished plan is an index — header, section table, acceptance list, summary lines —
# whose table rows start with `|` and therefore never leak into the result fields.
cat >"$plan_file" <<EOF
# Plan for issue #9

- Issue: #9 – topic
- HEAD: abc123 (branch issue/9-topic)

---

## Sections

| Section | File | Bytes | Summary |
|---|---|---|---|
| ISSUE | plan/issue.md | 812 | goal, scope and out-of-scope items |
| CURRENT STATE | plan/current-state.md | 1234 | STATUS: three modules touched |
| IMPLEMENTATION STEPS | plan/steps.md | 2048 | seven steps over twelve files |
| ACCEPTANCE MATRIX | plan/acceptance-matrix.md | 1500 | five rows |

## Acceptance criteria

- AC1 the index lists every section file
- AC2 CURRENT STATE: stays in plan/current-state.md

PLAN: $plan_file
STEPS: 7
FILES: 12
ROWS: 5
DECISIONS: 0
PLAN_STATUS: READY
EOF
run_collect role 9 role-plan --report "$plan_file" --status-key PLAN_STATUS --accept 'READY'
[[ $rc -eq 0 ]] || { echo "a finished plan must exit 0, got $rc: $out" >&2; exit 1; }
out_check '.status == "READY" and .fields.STEPS == "7" and .fields.FILES == "12"' "the planner result must carry its summary fields"
out_check '(.fields | keys) == ["DECISIONS","FILES","PLAN","PLAN_STATUS","ROWS","STEPS"]' "the index table and the acceptance list must not leak into the fields (ISSUE-021)"
[[ "$(tail -n 1 "$plan_file")" == 'PLAN_STATUS: READY' ]] || { echo "the index fixture must end with PLAN_STATUS: READY" >&2; exit 1; }

# A prior attempt's accepted plan is MISSING even though its status line is READY.
jq -cn '{issue: 9, ctx: "role-plan", startedAt: "2026-01-01T00:00:00Z"}' >"$records/role-plan.json"
touch -t 200001010000 "$plan_file"
run_collect role 9 role-plan --report "$plan_file" --status-key PLAN_STATUS --accept 'READY'
[[ $rc -eq 3 ]] || { echo "a stale ready plan must exit 3, got $rc: $out" >&2; exit 1; }
out_check '.status == "MISSING" and .reportStatus == null and .fields == {} and .evidence.reportStale == true and .evidence.reportMtime != null and .evidence.startedAt == "2026-01-01T00:00:00Z"' "a stale ready plan must be ignored"
rm -f "$records/role-plan.json"

# ISSUE-084: the planner classifies the browser need in a BROWSER_REQUIRED summary line; the skill
# presents fields.BROWSER_REQUIRED with the plan, and PLAN_STATUS stays the accepted status.
reset_fake
cat >"$plan_file" <<EOF
# Plan for issue #9

## Sections

| Section | File | Bytes | Summary |
|---|---|---|---|
| ISSUE | plan/issue.md | 812 | BROWSER_REQUIRED: yes inside a table row |

PLAN: $plan_file
STEPS: 3
FILES: 2
ROWS: 2
DECISIONS: 0
BROWSER_REQUIRED: no
PLAN_STATUS: READY
EOF
run_collect role 9 role-plan --report "$plan_file" --status-key PLAN_STATUS --accept 'READY'
[[ $rc -eq 0 ]] || { echo "a plan with BROWSER_REQUIRED: no must exit 0, got $rc: $out" >&2; exit 1; }
out_check '.status == "READY" and .fields.PLAN_STATUS == "READY"' "BROWSER_REQUIRED must not displace PLAN_STATUS as the status"
out_check '.fields.BROWSER_REQUIRED == "no"' "the plan result must surface fields.BROWSER_REQUIRED (ISSUE-084)"

# ISSUE-022: report indexes with a .d/ detail directory. Status and fields come from the index
# passed with --report alone; the <report>.d/<section>.md files are never consulted.
verify_report="$role_reports/verification-1.md"
mkdir -p "$role_reports/verification-1.d"
cat >"$verify_report" <<EOF2
# Verification 1 for issue #9

All nine criteria pass; the full gate is green.

| Section | File | Bytes | Summary |
|---|---|---|---|
| CRITERIA | verification-1.d/criteria.md | 900 | 9 pass, 0 fail |
| FAILURES | verification-1.d/failures.md | 20 | none |

CRITERIA: 9/0/0
FULL_GATE: PASS
VERIFICATION: PASS
EOF2
printf 'VERIFICATION: FAIL\nCRITERIA: 0/9/0\nEVIDENCE: x\n' >"$role_reports/verification-1.d/criteria.md"
printf 'VERIFICATION: FAIL\nEVIDENCE: x\n' >"$role_reports/verification-1.d/failures.md"
reset_fake
run_collect role 9 role-verify --report "$verify_report" --status-key VERIFICATION --accept 'PASS|FAIL'
[[ $rc -eq 0 ]] || { echo "a verification index must exit 0, got $rc: $out $err" >&2; exit 1; }
out_check '.status == "PASS" and .fields.CRITERIA == "9/0/0"' "the verification index must decide (ISSUE-022)"
out_check '(.fields | keys) == ["CRITERIA","FULL_GATE","VERIFICATION"]' "verification-1.d/ must not leak into the fields (ISSUE-022)"

fix_report="$role_reports/fix-1.md"
mkdir -p "$role_reports/fix-1.d"
printf '# Fix 1\n\n| Section | File | Bytes | Summary |\n|---|---|---|---|\n| CHANGES | fix-1.d/changes.md | 300 | two files |\n\nCHANGED_PATHS: a.sh b.sh\nROOT_CAUSE: off by one\nFIX_STATUS: READY_FOR_REVERIFICATION\n' >"$fix_report"
printf 'FIX_STATUS: BLOCKED\nBLOCKER: y\n' >"$role_reports/fix-1.d/changes.md"
reset_fake
run_collect role 9 role-fix --report "$fix_report" --status-key FIX_STATUS --accept 'READY_FOR_REVERIFICATION'
[[ $rc -eq 0 ]] || { echo "a fix index must exit 0, got $rc: $out $err" >&2; exit 1; }
out_check '.status == "READY_FOR_REVERIFICATION" and (.fields | has("BLOCKER") | not)' "fix-1.d/ must never block the fix (ISSUE-022)"
out_check '(.fields | keys) == ["CHANGED_PATHS","FIX_STATUS","ROOT_CAUSE"]' "fix-1.d/ must not leak into the fields (ISSUE-022)"

merge_report="$role_reports/merge-1.md"
mkdir -p "$role_reports/merge-1.d"
printf '# Merge 1\n\n| Section | File | Bytes | Summary |\n|---|---|---|---|\n| CONFLICTS | merge-1.d/conflicts.md | 120 | none |\n\nMERGED: wp-a wp-b\nCONFLICTS: 0\nINTEGRATION_FIXES: 0\nMERGE_STATUS: READY_FOR_VERIFICATION\n' >"$merge_report"
printf 'MERGE_STATUS: BLOCKED\nBLOCKER: z\n' >"$role_reports/merge-1.d/conflicts.md"
reset_fake
run_collect role 9 role-merge --report "$merge_report" --status-key MERGE_STATUS --accept 'READY_FOR_VERIFICATION|READY_FOR_NEXT_WAVE'
[[ $rc -eq 0 ]] || { echo "a merge index must exit 0, got $rc: $out $err" >&2; exit 1; }
out_check '.status == "READY_FOR_VERIFICATION"' "merge-1.d/ must never decide the merge (ISSUE-022)"
out_check '(.fields | keys) == ["CONFLICTS","INTEGRATION_FIXES","MERGED","MERGE_STATUS"]' "merge-1.d/ must not leak into the fields (ISSUE-022)"

# An index without a status line stays MALFORMED even when its .d/ files carry one.
printf '# Verification 1\n\n| CRITERIA | verification-1.d/criteria.md | 900 | 9 pass |\n\nCRITERIA: 9/0/0\n' >"$verify_report"
printf 'VERIFICATION: PASS\n' >"$role_reports/verification-1.d/criteria.md"
reset_fake
run_collect role 9 role-verify --report "$verify_report" --status-key VERIFICATION --accept 'PASS|FAIL'
[[ $rc -eq 3 ]] || { echo "an index without a status line must exit 3, got $rc: $out" >&2; exit 1; }
out_check '.status == "MALFORMED" and .reportStatus == null and (.fields | keys) == ["CRITERIA"]' "a status only in verification-1.d/ must never be read (ISSUE-022)"

# With a context record the agent is consulted — best effort: a Herdr failure lands in
# evidence.herdrError and changes no status, and the role of the record is reported.
reset_fake
jq -cn '{issue: 9, ctx: "role-plan", kind: "workspace", path: ".", branch: "issue/9-topic",
  workspaceId: "ws-plan", paneId: "pane-a", agentName: "iw9-plan", role: "issue-planner"}' \
  | tr -d '\r' >"$records/role-plan.json"
scenario 'agent get iw9-plan' 1 '' "$(herdr_error herdr_error 'server not running')"
run_collect role 9 role-plan --report "$plan_file" --status-key PLAN_STATUS --accept 'READY'
[[ $rc -eq 0 ]] || { echo "a Herdr failure must not change the role status, got $rc: $out" >&2; exit 1; }
out_check '.status == "READY" and .evidence.agentStatus == "unavailable" and .evidence.herdrError.code == "herdr_error"' "a Herdr failure belongs in evidence only"
out_check '.role == "issue-planner"' "the role of the record must be reported"
out_check '.reasons | any(test("proves nothing"))' "the reasons must say that the agent state proves nothing"
# A settled agent with a report that has no status is still exit 3: idle never completes a role.
reset_fake
scenario 'agent get iw9-plan' 0 "$(printf '{"type":"agent_info","agent":%s}\n' "$(agent_json iw9-plan pane-a idle)")"
scenario 'agent read iw9-plan *' 0 "$(read_reply 'PLAN_STATUS: READY')"
printf '# Plan for issue #9\n\n## Progress\n' >"$plan_file"
run_collect role 9 role-plan --report "$plan_file" --status-key PLAN_STATUS --accept 'READY'
[[ $rc -eq 3 ]] || { echo "an idle agent must not complete a role, got $rc: $out" >&2; exit 1; }
out_check '.status == "MALFORMED" and .evidence.agentStatus == "idle"' "the pane text must never become a status"
[[ -f "$repo/.claude/worktrees/workflow/issue-9/logs/role-plan/herdr-agent.txt" ]] || { echo "the role pane text must be saved under logs/role-plan" >&2; exit 1; }
if grep -Eq 'send-keys|agent prompt|agent start|agent wait' <<<"$(calls_joined)"; then
  echo "the role reader must only read the agent, never act on it: $(calls_joined)" >&2; exit 1
fi

# The selector runs before an issue number exists: its result lives under workflow/select/.
reset_fake
mkdir -p "$repo/.claude/worktrees/workflow/select"
printf 'ISSUE_SELECTION: READY\nISSUE_NUMBER: 42\nISSUE_JSON: %s/.claude/worktrees/workflow/issue-42/issue.json\nTITLE: something\n' "$root" >"$repo/.claude/worktrees/workflow/select/select.md"
run_collect role select role-sel --report "$repo/.claude/worktrees/workflow/select/select.md" --status-key ISSUE_SELECTION --accept 'READY'
[[ $rc -eq 0 ]] || { echo "the selector result must exit 0, got $rc: $out $err" >&2; exit 1; }
out_check '.status == "READY" and .fields.ISSUE_NUMBER == "42" and (.fields.TITLE == "something")' "the selector result must carry the issue number"
[[ -f "$repo/.claude/worktrees/workflow/select/herdr/role-sel.result.json" ]] || { echo "the selector result file must live under workflow/select/herdr" >&2; exit 1; }

# The role reader touches no git state at all: it only locates the repository root.
role_body="$(awk '/^cmd_role\(\) \{/, /^\}/' "$result_sh" | grep -v '^[[:space:]]*#' || true)"
[[ -n "$role_body" ]] || { echo "cmd_role must exist in herdr-result.sh" >&2; exit 1; }
if grep -Eq 'git (-C [^ ]+ )?(status|diff|log|rev-list|merge-base|show|commit|add|checkout|switch|reset|clean|worktree|branch|push)' <<<"$role_body"; then
  echo "herdr-result.sh role must run no git command but the repository-root lookup" >&2; exit 1
fi
[[ "$(git -C "$repo" rev-parse HEAD)" == "$main_head" ]] || { echo "the role reader must leave git alone" >&2; exit 1; }

# --- attempt fence (issue 150) ----------------------------------------------
# The effective report comes from --report or the prompt's REPORT: line under
# attempts/<ctx>/g<k>/; a stale generation is refused with exit 5 and changes no
# canonical byte, the current one publishes when the attempt ended.
workflow="$repo/.claude/worktrees/workflow/issue-9"
generations="$workflow/recovery/generations.json"
fence() { (cd "$repo" && bash "$plugin_root/scripts/attempt-fence.sh" "$@"); }
mint() { fence mint 9 "$1" --role "${2:-issue-planner}" >/dev/null; }
published() { jq -r --arg c "$1" '.contexts[$c].publishedGeneration // 0' "$generations" | tr -d '\r'; }
rejects() { local n=0 line; while IFS= read -r line; do [[ "$line" != *"\"$1\""* ]] || n=$((n + 1)); done < <(fence rejects 9); printf '%s\n' "$n"; }
expect_published() { [[ "$(published "$1")" == "$2" ]] || { echo "$3: publishedGeneration of $1 is $(published "$1"), expected $2" >&2; exit 1; }; }
expect_bytes() { [[ "$(cat "$1")" == "$2" ]] || { echo "$3: $1 holds '$(cat "$1")'" >&2; exit 1; }; }
role_fence() { run_collect role 9 role-fence --report "$1" --status-key FENCE_STATUS --accept 'DONE'; }

# Canonical prompt with a chain: exactly as today, nothing is published.
canon="$role_reports/fence.md"
prompt_fence="$records/role-fence.prompt.md"
printf 'old canonical\nFENCE_STATUS: DONE\n' >"$canon"
canon_old="$(cat "$canon")"
mint role-fence
printf 'REPORT: %s\n' "$canon" >"$prompt_fence"
reset_fake
role_fence "$canon"
[[ $rc -eq 0 ]] || { echo "a canonical prompt must behave as today, got $rc: $out $err" >&2; exit 1; }
printf '%s' "$out" | jq -e --arg c "$canon" '.status == "DONE" and .reportFile == $c and .canonicalReport == $c' >/dev/null \
  || { echo "a canonical report is its own canonicalReport: $out" >&2; exit 1; }
expect_published role-fence 0 "a canonical report publishes nothing"

# The prompt's staged path replaces the canonical --report (CRLF prompt); the
# tree is published before the status returns, and collecting again is idempotent.
g1_report="$(fence stage 9 role-fence "$canon")"
[[ "$g1_report" == */attempts/role-fence/g1/reports/fence.md ]] || { echo "unexpected staged path $g1_report" >&2; exit 1; }
g1_sibling="$(fence stage 9 role-fence "$role_reports/fence.d/notes.md")"
mkdir -p "$(dirname "$g1_sibling")"
printf 'notes g1\n' >"$g1_sibling"
printf 'new g1\nFENCE_STATUS: DONE\n' >"$g1_report"
printf 'REPORT: elsewhere\r\nREPORT: %s\r\n' "$g1_report" >"$prompt_fence"
role_fence "$canon"
[[ $rc -eq 0 ]] || { echo "the current generation must return its status, got $rc: $out $err" >&2; exit 1; }
printf '%s' "$out" | jq -e --arg c "$canon" --arg s "$g1_report" '.status == "DONE" and .reportFile == $s and .canonicalReport == $c' >/dev/null \
  || { echo "the staged report must be the effective one: $out" >&2; exit 1; }
expect_published role-fence 1 "the current generation must publish"
expect_bytes "$canon" "$(cat "$g1_report")" "the canonical report must hold the staged bytes"
expect_bytes "$role_reports/fence.d/notes.md" 'notes g1' "the whole staged tree must be published"
role_fence "$canon"
[[ $rc -eq 0 ]] || { echo "collecting a published generation again must succeed, got $rc: $out" >&2; exit 1; }

# A staged --report wins over the prompt; BLOCKED ends the attempt and publishes.
mint role-fence
g2_report="$(fence stage 9 role-fence "$canon")"
printf 'g2\nFENCE_STATUS: BLOCKED\nBLOCKER: x\n' >"$g2_report"
run_collect role 9 role-fence --report "$g2_report" --status-key FENCE_STATUS --accept 'DONE'
[[ $rc -eq 7 ]] || { echo "a staged BLOCKED must exit 7, got $rc: $out $err" >&2; exit 1; }
printf '%s' "$out" | jq -e --arg s "$g2_report" '.status == "BLOCKED" and .reportFile == $s and (.canonicalReport | endswith("/.claude/worktrees/workflow/issue-9/reports/fence.md"))' >/dev/null \
  || { echo "a staged --report must derive its canonical path: $out" >&2; exit 1; }
expect_published role-fence 2 "BLOCKED must publish"
g2_bytes="$(cat "$canon")"
[[ "$g2_bytes" == "$(cat "$g2_report")" ]] || { echo "BLOCKED must publish its report" >&2; exit 1; }

# MISSING and MALFORMED publish nothing, not even a sibling.
mint role-fence
g3_report="$(fence stage 9 role-fence "$canon")"
g3_sibling="$(fence stage 9 role-fence "$role_reports/fence.d/g3.md")"
mkdir -p "$(dirname "$g3_sibling")"
printf 'g3 partial\n' >"$g3_sibling"
printf 'REPORT: %s\n' "$g3_report" >"$prompt_fence"
role_fence "$canon"
[[ $rc -eq 3 ]] || { echo "a missing staged report must exit 3, got $rc: $out" >&2; exit 1; }
out_check '.status == "MISSING"' "a missing staged report is MISSING"
printf 'no status line\n' >"$g3_report"
role_fence "$canon"
[[ $rc -eq 3 ]] || { echo "a malformed staged report must exit 3, got $rc: $out" >&2; exit 1; }
out_check '.status == "MALFORMED"' "a staged report without a status is MALFORMED"
expect_published role-fence 2 "MISSING and MALFORMED must publish nothing"
expect_bytes "$canon" "$g2_bytes" "MISSING and MALFORMED must keep the canonical report"
[[ ! -e "$role_reports/fence.d/g3.md" ]] || { echo "an interrupted attempt must publish no sibling" >&2; exit 1; }

# Stale overwrite: generation 1 writes late. Refused by --report and by the
# prompt: exit 5, one reject each, no status from the report, no byte changed.
printf 'late g1\nFENCE_STATUS: DONE\nZOMBIE: yes\n' >"$g1_report"
printf 'late notes\n' >"$g1_sibling"
printf '%s\n' '{"status":"NEWER"}' >"$records/role-fence.result.json"
generations_bytes="$(cat "$generations")"
rejects_before="$(rejects role-fence)"
run_collect role 9 role-fence --report "$g1_report" --status-key FENCE_STATUS --accept 'DONE'
[[ $rc -eq 5 ]] || { echo "a stale generation must exit 5, got $rc: $out $err" >&2; exit 1; }
out_check '.status == "STALE_ATTEMPT" and .reportStatus == null and (has("fields") | not) and .evidence.fence.reason == "STALE_ATTEMPT" and .evidence.fence.generation == 1 and .evidence.fence.current == 3' "a stale report must give no status"
[[ "$(rejects role-fence)" == $((rejects_before + 1)) ]] || { echo "a stale generation must leave exactly one reject record" >&2; exit 1; }
fence rejects 9 | tail -n 1 | grep -F '"herdr-result"' >/dev/null || { echo "the reject must name the operation" >&2; exit 1; }
printf 'REPORT: %s\n' "$g1_report" >"$prompt_fence"
role_fence "$canon"
[[ $rc -eq 5 ]] || { echo "a stale prompt path must exit 5, got $rc: $out" >&2; exit 1; }
printf '%s' "$out" | jq -e --arg c "$canon" --arg s "$g1_report" '.status == "STALE_ATTEMPT" and .reportFile == $s and .canonicalReport == $c' >/dev/null \
  || { echo "a stale prompt path must be refused: $out" >&2; exit 1; }
[[ "$(rejects role-fence)" == $((rejects_before + 2)) ]] || { echo "the stale prompt must leave one more reject record" >&2; exit 1; }
expect_bytes "$canon" "$g2_bytes" "a stale attempt must keep the canonical report"
expect_bytes "$generations" "$generations_bytes" "a stale attempt must keep the chain"
expect_bytes "$records/role-fence.result.json" '{"status":"NEWER"}' "a stale attempt must keep the newer result file"
[[ ! -e "$role_reports/fence.d/g3.md" ]] || { echo "a stale attempt must publish nothing" >&2; exit 1; }
expect_bytes "$role_reports/fence.d/notes.md" 'notes g1' "a stale attempt must keep the canonical siblings"
# A generation above the current one is no current generation either.
g9_report="$workflow/attempts/role-fence/g9/reports/fence.md"
mkdir -p "$(dirname "$g9_report")"
printf 'FENCE_STATUS: DONE\n' >"$g9_report"
run_collect role 9 role-fence --report "$g9_report" --status-key FENCE_STATUS --accept 'DONE'
[[ $rc -eq 5 ]] || { echo "a generation above the current one must exit 5, got $rc: $out" >&2; exit 1; }

# A publish that fails withholds the status: exit 5 or 6, no byte changed.
printf 'g3 final\nFENCE_STATUS: DONE\n' >"$g3_report"
printf 'REPORT: %s\n' "$g3_report" >"$prompt_fence"
stub="$tmp/stub"
mkdir -p "$stub"
cp "$result_sh" "$stub/herdr-result.sh"
printf '#!/usr/bin/env bash\nif [[ "$1" == publish ]]; then printf "%%s\\n" "$STUB_OUTPUT"; exit "$STUB_EXIT"; fi\nexec bash "%s" "$@"\n' "$plugin_root/scripts/attempt-fence.sh" >"$stub/attempt-fence.sh"
stub_publish() {
  set +e
  (cd "$repo" && STUB_EXIT="$1" STUB_OUTPUT="$2" bash "$stub/herdr-result.sh" role 9 role-fence --report "$canon" --status-key FENCE_STATUS --accept 'DONE') >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(<"$tmp/out")"
  [[ $rc -eq $3 ]] || { echo "publish exit $1 must give exit $3, got $rc: $out $(<"$tmp/err")" >&2; exit 1; }
  out_check ".status == \"$4\" and .reportStatus == null and (has(\"fields\") | not)" "publish exit $1 must withhold the status"
}
stub_publish 5 '{"error":"stale_attempt","reason":"STALE_ATTEMPT"}' 5 STALE_ATTEMPT
out_check '.evidence.fence.reason == "STALE_ATTEMPT"' "the refused publish must carry the fence evidence"
stub_publish 6 '{"error":"lock_timeout"}' 6 LOCK_TIMEOUT
stub_publish 1 'cp: disk full' 6 PUBLISH_FAILED
out_check '.reasons | any(test("withheld"))' "a failed publish must say that the status is withheld"
stub_publish 0 '{"published":false,"reason":"no_chain"}' 6 PUBLISH_FAILED
expect_published role-fence 2 "a failed publish must not move the chain"
expect_bytes "$canon" "$g2_bytes" "a failed publish must keep the canonical report"
expect_bytes "$records/role-fence.result.json" '{"status":"NEWER"}' "a failed publish must keep the result file"

# The real lock: a live holder times the publish out, the next collect publishes.
mkdir "$workflow/recovery/.fence.lock"
printf '%s\n' "$$" >"$workflow/recovery/.fence.lock/owner"
set +e
(cd "$repo" && CLAUDE_ISSUE_FENCE_LOCK_SECONDS=1 bash "$result_sh" role 9 role-fence --report "$canon" --status-key FENCE_STATUS --accept 'DONE') >"$tmp/out" 2>"$tmp/err"
rc=$?
set -e
out="$(<"$tmp/out")"
[[ $rc -eq 6 ]] || { echo "a held lock must exit 6, got $rc: $out $(<"$tmp/err")" >&2; exit 1; }
out_check '.status == "LOCK_TIMEOUT" and .evidence.fence.error == "lock_timeout"' "a held lock is a LOCK_TIMEOUT"
expect_published role-fence 2 "a lock timeout must publish nothing"
rm -f "$workflow/recovery/.fence.lock/owner"
rmdir "$workflow/recovery/.fence.lock"
role_fence "$canon"
[[ $rc -eq 0 ]] || { echo "the publish must succeed once the lock is free, got $rc: $out $err" >&2; exit 1; }
expect_published role-fence 3 "the retried publish must arrive"
expect_bytes "$role_reports/fence.d/g3.md" 'g3 partial' "the retried publish must carry the tree"

# Paths that are not this context's attempt stay as today; a staged path without
# a chain cannot be authorized and is a precondition failure.
other_report="$workflow/attempts/role-other/g1/reports/fence.md"
mkdir -p "$(dirname "$other_report")"
printf 'FENCE_STATUS: DONE\n' >"$other_report"
rm -f "$prompt_fence"
run_collect role 9 role-fence --report "$other_report" --status-key FENCE_STATUS --accept 'DONE'
[[ $rc -eq 0 ]] || { echo "another context's path is a plain report, got $rc: $out" >&2; exit 1; }
printf '%s' "$out" | jq -e --arg o "$other_report" '.reportFile == $o and .canonicalReport == $o' >/dev/null \
  || { echo "another context's path must stay as given: $out" >&2; exit 1; }
nochain_report="$workflow/attempts/role-nochain/g1/reports/fence.md"
mkdir -p "$(dirname "$nochain_report")"
printf 'FENCE_STATUS: DONE\n' >"$nochain_report"
run_collect role 9 role-nochain --report "$nochain_report" --status-key FENCE_STATUS --accept 'DONE'
[[ $rc -eq 2 ]] || { echo "a staged report without a chain must exit 2, got $rc: $out" >&2; exit 1; }
[[ "$err" == *"no readable generation chain"* ]] || { echo "the precondition must be named: $err" >&2; exit 1; }

# collect: same fence on the implementer path. The record reuses the clean,
# committed package worktree, so only the report decides.
c_record="$records/wp-c.json"
c_report="$reports/wp-c.md"
c_prompt="$records/wp-c.prompt.md"
c_result="$records/wp-c.result.json"
jq -cn --arg p "$wp_a" '{issue: 9, ctx: "wp-c", kind: "worktree", path: $p, branch: "issue/9-wp-a", agentName: "iw9-c"}' | tr -d '\r' >"$c_record"
collect_c() { run_collect collect 9 wp-c --report "${1:-$c_report}" --base "${2:-$main_head}"; }
gone_c() { reset_fake; scenario 'agent get iw9-c' 1 '' "$(herdr_error not_found gone)"; }
[[ -z "$(git -C "$wp_a" status --porcelain)" ]] || { echo "the fixture worktree must be clean" >&2; exit 1; }
printf 'canonical c\nIMPLEMENTATION_STATUS: READY_FOR_MERGE\n' >"$c_report"
c_old="$(cat "$c_report")"
mint wp-c issue-implementer
printf 'REPORT: %s\n' "$c_report" >"$c_prompt"
gone_c
collect_c
[[ $rc -eq 0 ]] || { echo "a canonical collect must behave as today, got $rc: $out $err" >&2; exit 1; }
printf '%s' "$out" | jq -e --arg c "$c_report" '.status == "READY_FOR_MERGE" and .reportFile == $c and .canonicalReport == $c' >/dev/null \
  || { echo "a canonical collect keeps its report: $out" >&2; exit 1; }
expect_published wp-c 0 "a canonical collect publishes nothing"

cg1="$(fence stage 9 wp-c "$c_report")"
printf 'REPORT: %s\n' "$cg1" >"$c_prompt"
printf 'g1 c\nIMPLEMENTATION_STATUS: READY_FOR_MERGE\n' >"$cg1"
gone_c
collect_c
[[ $rc -eq 0 ]] || { echo "the current generation must collect, got $rc: $out $err" >&2; exit 1; }
printf '%s' "$out" | jq -e --arg c "$c_report" --arg s "$cg1" '.status == "READY_FOR_MERGE" and .reportFile == $s and .canonicalReport == $c' >/dev/null \
  || { echo "collect must use the staged report: $out" >&2; exit 1; }
expect_published wp-c 1 "collect must publish the ended attempt"
expect_bytes "$c_report" "$(cat "$cg1")" "collect must publish the staged report"
[[ "$(cat "$c_result")" == "$out" ]] || { echo "a published collect must write its result file" >&2; exit 1; }

# Interrupted results of generation 2 publish nothing.
mint wp-c issue-implementer
cg2="$(fence stage 9 wp-c "$c_report")"
printf 'REPORT: %s\n' "$cg2" >"$c_prompt"
c_published="$(cat "$c_report")"
gone_c
collect_c
[[ $rc -eq 3 ]] || { echo "a missing staged report must exit 3, got $rc: $out" >&2; exit 1; }
out_check '.status == "MISSING"' "collect: no staged report is MISSING"
printf 'no status\n' >"$cg2"
gone_c
collect_c
[[ $rc -eq 3 ]] || { echo "a malformed staged report must exit 3, got $rc: $out" >&2; exit 1; }
out_check '.status == "AMBIGUOUS" and .reportStatus == "MALFORMED"' "collect: a malformed staged report is AMBIGUOUS"
# A cancelled agent is BLOCKED, but its report did not end the attempt.
printf 'g2 c\nIMPLEMENTATION_STATUS: READY_FOR_MERGE\n' >"$cg2"
jq -c '.lastAnswer = {decision: "cancel"}' "$c_record" | tr -d '\r' >"$c_record.tmp" && mv "$c_record.tmp" "$c_record"
gone_c
collect_c
[[ $rc -eq 7 ]] || { echo "a cancelled agent must exit 7, got $rc: $out" >&2; exit 1; }
out_check '.status == "BLOCKED" and .reportStatus == "READY_FOR_MERGE"' "collect: a cancelled agent is BLOCKED"
jq -c 'del(.lastAnswer) | .commit = "orchestrator"' "$c_record" | tr -d '\r' >"$c_record.tmp" && mv "$c_record.tmp" "$c_record"
# READY_FOR_COMMIT is no end: the orchestrator commits and collects again.
printf 'x\n' >"$wp_a/fence-dirty.txt"
gone_c
collect_c "$c_report" "$(git -C "$wp_a" rev-parse HEAD)"
[[ $rc -eq 0 ]] || { echo "the delegated commit must exit 0, got $rc: $out" >&2; exit 1; }
out_check '.status == "READY_FOR_COMMIT"' "collect: an uncommitted delegation is READY_FOR_COMMIT"
# INCOMPLETE: a dirty package under the implementer's own commit.
jq -c '.commit = "self"' "$c_record" | tr -d '\r' >"$c_record.tmp" && mv "$c_record.tmp" "$c_record"
gone_c
collect_c
[[ $rc -eq 3 ]] || { echo "a dirty package must exit 3, got $rc: $out" >&2; exit 1; }
out_check '.status == "INCOMPLETE"' "collect: a dirty package is INCOMPLETE"
rm -f "$wp_a/fence-dirty.txt"
expect_published wp-c 1 "interrupted results must publish nothing"
expect_bytes "$c_report" "$c_published" "interrupted results must keep the canonical report"

# A reported BLOCKED ends the attempt and publishes.
printf 'g2 c blocked\nIMPLEMENTATION_STATUS: BLOCKED\n' >"$cg2"
gone_c
collect_c
[[ $rc -eq 7 ]] || { echo "a staged BLOCKED must exit 7, got $rc: $out" >&2; exit 1; }
out_check '.status == "BLOCKED" and .reportStatus == "BLOCKED"' "collect: a staged BLOCKED"
expect_published wp-c 2 "a reported BLOCKED must publish"

# The late generation 1 is refused without touching Herdr or a canonical byte.
printf 'late c\nIMPLEMENTATION_STATUS: READY_FOR_MERGE\n' >"$cg1"
c_published="$(cat "$c_report")"
c_generations="$(cat "$generations")"
c_result_bytes="$(cat "$c_result")"
c_rejects="$(rejects wp-c)"
reset_fake
collect_c "$cg1"
[[ $rc -eq 5 ]] || { echo "a stale collect must exit 5, got $rc: $out $err" >&2; exit 1; }
out_check '.status == "STALE_ATTEMPT" and .reportStatus == null and .evidence.fence.generation == 1 and .evidence.fence.current == 2' "a stale collect must give no status"
[[ "$(ncalls)" == 0 ]] || { echo "a stale collect must not consult Herdr: $(calls_joined)" >&2; exit 1; }
printf 'REPORT: %s\n' "$cg1" >"$c_prompt"
collect_c
[[ $rc -eq 5 ]] || { echo "a stale prompt must exit 5 on collect, got $rc: $out" >&2; exit 1; }
[[ "$(rejects wp-c)" == $((c_rejects + 2)) ]] || { echo "each stale collect must leave one reject record" >&2; exit 1; }
expect_bytes "$c_report" "$c_published" "a stale collect must keep the canonical report"
expect_bytes "$generations" "$c_generations" "a stale collect must keep the chain"
expect_bytes "$c_result" "$c_result_bytes" "a stale collect must keep the newer result file"

echo "herdr result checks passed"
