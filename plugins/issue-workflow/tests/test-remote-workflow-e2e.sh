#!/usr/bin/env bash
# Offline v2 gateway -> forced command -> workflow CLI integration.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
tmp="$(fixture_tmpdir remote-workflow-e2e)"
trap 'rm -rf "$tmp"' EXIT
gateway="$plugin_root/scripts/herdr-gateway.sh"
access="$plugin_root/scripts/herdr-access.sh"
remote="$plugin_root/scripts/remote-workflow.sh"
mkdir -p "$tmp/bin" "$tmp/repo" "$tmp/access"
git -C "$tmp/repo" init -q
git -C "$tmp/repo" -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m base
cp "$plugin_root/tests/fixtures/remote-workflow/fake-herdr.sh" "$tmp/bin/herdr"
cp "$plugin_root/tests/fixtures/remote-workflow/fake-gh.sh" "$tmp/bin/gh"
chmod +x "$tmp/bin/herdr" "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" CLAUDE_ISSUE_HERDR_REMOTE_BIN=herdr
export CLAUDE_ISSUE_SSH_BIN="$plugin_root/tests/fixtures/herdr-access/fake-ssh.sh"
export FAKE_SSH_HOST="$plugin_root/scripts/herdr-host.sh"
export CLAUDE_ISSUE_HERDR_ACCESS_DIR="$tmp/access" CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS="$tmp/grants"
export CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO="$tmp/repo" FAKE_RW_MUTATIONS="$tmp/mutations" FAKE_RW_PANE=p1 FAKE_RW_STATUS=idle
fail() { echo "test-remote-workflow-e2e: $*" >&2; exit 1; }
run() { rc=0; "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?; }
ok() { [[ "$rc" == 0 ]] && jq -e '.ok == true and .version == 2' "$tmp/out" >/dev/null || fail "expected success, got $rc: $(cat "$tmp/out") $(cat "$tmp/err")"; }
err() { [[ "$rc" == "$2" ]] && jq -e --arg code "$1" '.error.code == $code' "$tmp/out" >/dev/null || fail "expected $1/$2, got $rc: $(cat "$tmp/out") $(cat "$tmp/err")"; }
connect() { run bash "$gateway" connect --target "$1" --session demo; ok; jq -r '.result.session_id' "$tmp/out"; }
request() { local identity="$1" sid="$2" op="$3"; shift 3; run bash "$gateway" request --contract-version 2 --target "$identity" --session demo --session-id "$sid" --op "$op" --request-id req1 "$@"; }
count() { [[ ! -f "$tmp/mutations" ]] && [[ "$1" == 0 ]] || [[ "$(wc -l <"$tmp/mutations")" == "$1" ]]; }
bash -n "$gateway" "$plugin_root/scripts/herdr-host.sh" "$remote"
run bash "$access" identity add --id alice --role admin --session demo; [[ "$rc" == 0 ]] || fail identity_admin
run bash "$access" identity add --id bob --role observer --session demo; [[ "$rc" == 0 ]] || fail identity_observer
run bash "$access" identity add --id carol --role operator --session demo; [[ "$rc" == 0 ]] || fail identity_operator
printf 'host alice\nhost bob\nhost carol\nworkflow.start demo\nworkflow.pause demo\nworkflow.resume demo\n' >"$tmp/grants"
alice_sid="$(connect alice)"; bob_sid="$(connect bob)"; carol_sid="$(connect carol)"
request bob "$bob_sid" workflow.issues; ok
jq -e '.result.issues[0].number == 434' "$tmp/out" >/dev/null || fail issues
request bob "$bob_sid" workflow.status --issue 434; ok
request bob "$bob_sid" workflow.log --issue 434 --ref verification-1.md; err not_found 17
request bob "$bob_sid" workflow.start --issue 434 --workflow-mode AUTO --pane p1 --action-id obs1; err unauthorized 14
count 0 || fail observer_mutated
request alice "$alice_sid" workflow.start --issue 434 --workflow-mode AUTO --pane p1 --action-id start1; ok
jq -e '.result.status == "queued"' "$tmp/out" >/dev/null || fail start_queued
count 2 || fail start_command
[[ "$(sed -n '1p' "$tmp/mutations")" == 'pane send-text p1 /issue-workflow:develop-issue 434 mode=AUTO' ]] || fail start_text
request alice "$alice_sid" workflow.start --issue 434 --workflow-mode AUTO --pane p1 --action-id start1; ok
jq -e '.duplicate == true' "$tmp/out" >/dev/null || fail replay
count 2 || fail replay_mutated
request alice "$alice_sid" workflow.start --issue 434 --workflow-mode AUTO --pane p1 --action-id start2; err workflow_active 25
count 2 || fail active_mutated
printf 'host alice\nhost bob\nhost carol\nworkflow.pause demo\nworkflow.resume demo\n' >"$tmp/grants"
request alice "$alice_sid" workflow.start --issue 435 --workflow-mode AUTO --pane p1 --action-id no_grant; err unauthorized 14
count 2 || fail grant_mutated
flow="$tmp/repo/.claude/worktrees/workflow/issue-434"
mkdir -p "$flow/herdr" "$flow/logs"
head="$(git -C "$tmp/repo" rev-parse HEAD)"
(cd "$tmp/repo" && bash "$plugin_root/scripts/execution-ledger.sh" begin 434 --mode AUTO --input-head "$head" --branch issue/434) >"$tmp/ledger"
run_id="$(jq -r '.runId' "$tmp/ledger")"
(cd "$tmp/repo" && bash "$plugin_root/scripts/workflow-summary.sh" start 434 AUTO) >/dev/null
printf '[core]\n[docs]\n' >"$flow/packages.ini"
(cd "$tmp/repo" && bash "$plugin_root/scripts/execution-ledger.sh" checkpoint 434 package_complete --key core) >/dev/null
printf '{"ctx":"orchestrator","role":"orchestrator","agentKind":"claude","paneId":"p1"}\n' >"$flow/herdr/orchestrator.json"
printf '{"ctx":"implementer","role":"implementer","agentKind":"codex","paneId":"p2"}\n' >"$flow/herdr/implementer.json"
FAKE_RW_STATUS=working request bob "$bob_sid" workflow.status --issue 434; ok
jq -e --arg run "$run_id" '.result.runId == $run and .result.status == "running" and (.result.agents | length) == 2 and .result.packages == [{"id":"core","state":"complete"},{"id":"docs","state":"pending"}]' "$tmp/out" >/dev/null || fail status_running
remote_result="$(jq -c '.result' "$tmp/out")"
FAKE_RW_STATUS=working bash "$remote" status 434 >"$tmp/local-status"
jq -e --argjson remote "$remote_result" '. == $remote' "$tmp/local-status" >/dev/null || fail local_remote_status
printf 'sk-secret\nvisible line\n' >"$flow/verification-1.md"
request bob "$bob_sid" workflow.log --issue 434 --ref verification-1.md; ok
jq -e '.result.text | contains("visible line") and (contains("sk-secret") | not)' "$tmp/out" >/dev/null || fail log_redacted
before="$(sha256sum "$flow/recovery/ledger.jsonl" "$flow/workflow-summary.json" "$tmp/access/workflow-starts.json" | sha256sum)"
for op in workflow.merge workflow.approve; do request alice "$alice_sid" "$op" --issue 434 --action-id bad; err unknown_operation 11; done
[[ "$before" == "$(sha256sum "$flow/recovery/ledger.jsonl" "$flow/workflow-summary.json" "$tmp/access/workflow-starts.json" | sha256sum)" ]] || fail unknown_mutated
count 2 || fail unknown_command
request carol "$carol_sid" workflow.pause --issue 434 --pane p1 --action-id pause1; ok
request carol "$carol_sid" workflow.resume --issue 434 --pane p1 --action-id resume1; ok
count 5 || fail pause_resume_commands
(cd "$tmp/repo" && bash "$plugin_root/scripts/workflow-summary.sh" start 435 APPROVE) >/dev/null
request carol "$carol_sid" workflow.pause --issue 435 --pane p1 --action-id approve_pause; err unsupported_in_mode 27
request carol "$carol_sid" workflow.resume --issue 435 --pane p1 --action-id approve_resume; err unsupported_in_mode 27
count 5 || fail approve_pause_mutated
jq '.verification="FAIL" | .status="stopped" | .failureClass="OTHER" | .timings.acceptanceVerification.attempts=[{}] | .timings.fix.attempts=[{}]' "$flow/workflow-summary.json" >"$tmp/summary"
mv "$tmp/summary" "$flow/workflow-summary.json"
request bob "$bob_sid" workflow.status --issue 434; ok
jq -e '.result.status == "failed" and .result.verification == "FAIL" and .result.verifyFix.verifyAttempts == 1 and .result.verifyFix.fixAttempts == 1' "$tmp/out" >/dev/null || fail verify_fix_visible
run bash "$access" audit verify; [[ "$rc" == 0 ]] || fail audit
echo 'test-remote-workflow-e2e: PASS'
