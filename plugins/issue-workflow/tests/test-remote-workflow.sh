#!/usr/bin/env bash
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
tmp="$(fixture_tmpdir remote-workflow-test)"
trap 'rm -rf "$tmp"' EXIT
script="$plugin_root/scripts/remote-workflow.sh"
mkdir -p "$tmp/repo" "$tmp/access" "$tmp/bin"
git -C "$tmp/repo" init -q
git -C "$tmp/repo" -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m base
cp "$plugin_root/tests/fixtures/remote-workflow/fake-herdr.sh" "$tmp/bin/herdr"
cp "$plugin_root/tests/fixtures/remote-workflow/fake-gh.sh" "$tmp/bin/gh"
chmod +x "$tmp/bin/herdr" "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" CLAUDE_ISSUE_HERDR_REMOTE_BIN=herdr
export CLAUDE_ISSUE_HERDR_ACCESS_DIR="$tmp/access" CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO="$tmp/repo"
export FAKE_RW_MUTATIONS="$tmp/mutations" FAKE_RW_PANE=p1 FAKE_RW_STATUS=idle
fail() { echo "test-remote-workflow: $*" >&2; exit 1; }
run() { rc=0; bash "$script" "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?; }
ok() { [[ "$rc" == 0 ]] || fail "exit $rc: $(cat "$tmp/err")"; jq -e . "$tmp/out" >/dev/null || fail invalid_json; }
err() { [[ "$rc" == "$2" ]] && jq -e --arg code "$1" '.error==$code' "$tmp/err" >/dev/null || fail "expected $1/$2, got $rc: $(cat "$tmp/err")"; }
bash -n "$script"
jq -e '.contract=="issue-workflow-remote" and .version==1 and (.status_values|index("paused")!=null)' "$plugin_root/remote-workflow-contract.json" >/dev/null
run status 434; ok; jq -e '.status=="none" and .runId==null' "$tmp/out" >/dev/null || fail status_none
run issues; ok; jq -e '.issues[0].number==434 and (.issues[0].title|contains("ghp_")|not)' "$tmp/out" >/dev/null || fail issues
run start 434 --mode AUTO --pane p1; ok
jq -e '.accepted and .status=="queued"' "$tmp/out" >/dev/null || fail start
[[ "$(sed -n '1p' "$tmp/mutations")" == 'pane send-text p1 /issue-workflow:develop-issue 434 mode=AUTO' ]] || fail start_command
[[ "$(sed -n '2p' "$tmp/mutations")" == 'pane send-keys p1 enter' ]] || fail start_enter
run status 434; ok; jq -e '.status=="queued"' "$tmp/out" >/dev/null || fail status_queued
before="$(wc -l <"$tmp/mutations")"
run start 434 --mode AUTO --pane p1; err workflow_active 25
[[ "$(wc -l <"$tmp/mutations")" == "$before" ]] || fail duplicate_mutation
FAKE_RW_STATUS=working run start 436 --mode APPROVE --pane p1; err orchestrator_busy 28
[[ "$(wc -l <"$tmp/mutations")" == "$before" ]] || fail busy_mutation
flow="$tmp/repo/.claude/worktrees/workflow/issue-434"
mkdir -p "$flow/herdr" "$flow/logs" "$flow/plan"
head="$(git -C "$tmp/repo" rev-parse HEAD)"
(cd "$tmp/repo" && bash "$plugin_root/scripts/execution-ledger.sh" begin 434 --mode AUTO --input-head "$head" --branch issue/434) >"$tmp/ledger-begin" || fail ledger_begin
run_id="$(jq -r '.runId' "$tmp/ledger-begin")"
(cd "$tmp/repo" && bash "$plugin_root/scripts/workflow-summary.sh" start 434 AUTO) >/dev/null || fail summary_start
printf '[core]\n[docs]\n' >"$flow/packages.ini"
(cd "$tmp/repo" && bash "$plugin_root/scripts/execution-ledger.sh" checkpoint 434 package_complete --key core) >/dev/null || fail package_checkpoint
printf '{"ctx":"orchestrator","role":"orchestrator","agentKind":"claude","paneId":"p1"}\n' >"$flow/herdr/orchestrator.json"
printf '{"ctx":"implementer","role":"implementer","agentKind":"codex","paneId":"p2"}\n' >"$flow/herdr/implementer.json"
FAKE_RW_STATUS=working run status 434; ok
jq -e --arg run "$run_id" '.status=="running" and .runId==$run and (.agents|length)==2 and .packages==[{"id":"core","state":"complete"},{"id":"docs","state":"pending"}]' "$tmp/out" >/dev/null || fail status_running
before_ledger="$(sha256sum "$flow/recovery/ledger.jsonl" | cut -d' ' -f1)"
before_summary="$(sha256sum "$flow/workflow-summary.json" | cut -d' ' -f1)"
run status 434; ok
[[ "$before_ledger" == "$(sha256sum "$flow/recovery/ledger.jsonl" | cut -d' ' -f1)" && "$before_summary" == "$(sha256sum "$flow/workflow-summary.json" | cut -d' ' -f1)" ]] || fail status_readonly
FAKE_RW_STATUS=blocked run status 434; ok; jq -e '.status=="awaiting_input"' "$tmp/out" >/dev/null || fail status_blocked
run status 434; ok; jq -e '.status=="paused"' "$tmp/out" >/dev/null || fail status_paused
printf 'secret sk-secret\nline two\n' >"$flow/logs/test.log"
run log 434 logs/test.log --lines 1; ok; jq -e '.truncated and .text=="line two"' "$tmp/out" >/dev/null || fail log_tail
run log 434 logs/test.log; ok; jq -e '(.text|contains("sk-secret")|not)' "$tmp/out" >/dev/null || fail log_redaction
run log 434 ../secret; err invalid_argument 12
run log 434 /etc/passwd; err invalid_argument 12
run log 434 unknown.log; err invalid_argument 12
run log 434 logs/missing.log; err not_found 17
ln -s "$tmp/ledger-begin" "$flow/logs/escape.log"
if [[ -L "$flow/logs/escape.log" ]]; then run log 434 logs/escape.log; err invalid_argument 12; fi
run resume 434 --pane p1; ok; jq -e --arg run "$run_id" '.runId==$run and .resumed' "$tmp/out" >/dev/null || fail resume
[[ "$(tail -n 2 "$tmp/mutations" | head -n 1)" == 'pane send-text p1 /issue-workflow:develop-issue 434 mode=AUTO' ]] || fail resume_command
run pause 434 --pane p1; ok; jq -e --arg run "$run_id" '.runId==$run and .paused' "$tmp/out" >/dev/null || fail pause
jq '.status="stopped" | .failureClass="USER_DECISION"' "$flow/workflow-summary.json" >"$tmp/summary" && mv "$tmp/summary" "$flow/workflow-summary.json"
run status 434; ok; jq -e '.status=="cancelled"' "$tmp/out" >/dev/null || fail status_cancelled
jq '.failureClass="OTHER"' "$flow/workflow-summary.json" >"$tmp/summary" && mv "$tmp/summary" "$flow/workflow-summary.json"
run status 434; ok; jq -e '.status=="failed"' "$tmp/out" >/dev/null || fail status_failed
jq '.status="completed"' "$flow/workflow-summary.json" >"$tmp/summary" && mv "$tmp/summary" "$flow/workflow-summary.json"
run status 434; ok; jq -e '.status=="passed"' "$tmp/out" >/dev/null || fail status_passed
(cd "$tmp/repo" && bash "$plugin_root/scripts/execution-ledger.sh" finish 434 completed) >/dev/null || fail ledger_finish
run pause 434 --pane p1; err workflow_not_active 26
run resume 434 --pane p1; err workflow_not_active 26
(cd "$tmp/repo" && bash "$plugin_root/scripts/workflow-summary.sh" start 435 APPROVE) >/dev/null || fail approve_summary
run pause 435 --pane p1; err unsupported_in_mode 27
run resume 435 --pane p1; err unsupported_in_mode 27
unset CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO
run status 434; err workflow_unconfigured 29
echo 'test-remote-workflow: PASS'
