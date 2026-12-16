#!/usr/bin/env bash
# Full usage-limit recovery with real workflow scripts and a fake Herdr server.
set -euo pipefail
trap 'echo "test-usage-pause-e2e: failed at line $LINENO" >&2' ERR
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
agent="$plugin_root/scripts/herdr-agent.sh"
chain="$plugin_root/scripts/role-recovery.sh"
ledger="$plugin_root/scripts/execution-ledger.sh"
summary="$plugin_root/scripts/workflow-summary.sh"
pause="$plugin_root/scripts/usage-pause.sh"
fake="$plugin_root/tests/fakes/herdr"
profiles_root="$(cd "$plugin_root/../.." && pwd)/herdr-plugins/issue-workflow-profiles"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
tmp="$(fixture_tmpdir usage-pause-e2e)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
export REAL_DATE="$(command -v date)" REAL_BASH="$(command -v bash)" PATH="$tmp/bin:$PATH"
export FAKE_RESOLVE_LOG="$tmp/resolves"
cat >"$tmp/bin/bash" <<'FAKE'
#!/bin/sh
case "$1" in
  */profiles.sh) if [ "$2" = resolve ]; then printf '%s\n' "$*" >>"$FAKE_RESOLVE_LOG"; fi ;;
esac
exec "$REAL_BASH" "$@"
FAKE
cat >"$tmp/bin/date" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  '-u +%s') cat "$FAKE_CLOCK" ;;
  '-u +%Y-%m-%dT%H:%M:%SZ') echo 2023-11-14T22:13:20Z ;;
  *) "$REAL_DATE" "$@" ;;
esac
FAKE
cat >"$tmp/bin/sleep" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_SLEEP_LOG"
FAKE
chmod +x "$tmp/bin/bash" "$tmp/bin/date" "$tmp/bin/sleep"
cat >"$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
[[ "$*" == 'pr list --state all --head issue/9 --json number' ]] || exit 1
printf '[]\n'
FAKE
chmod +x "$tmp/bin/gh"
export FAKE_CLOCK="$tmp/clock" FAKE_SLEEP_LOG="$tmp/sleep-calls"
printf '1700000000\n' >"$FAKE_CLOCK"
: >"$FAKE_SLEEP_LOG"
export CLAUDE_ISSUE_MONOTONIC_FILE="$tmp/mono" CLAUDE_ISSUE_STALL_BUDGET_SECONDS=40
printf '1000\n' >"$tmp/mono"
export CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES=1 CLAUDE_ISSUE_HERDR_BIN="$fake" CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS=0
unset CLAUDE_PLUGIN_ROOT

scenario() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$HERDR_FAKE_DIR/scenario"; }
run_status() {
  local expected="$1"
  shift
  set +e
  (cd "$repo" && bash "$1" "${@:2}") >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(tr -d '\r' <"$tmp/out")"
  [[ "$rc" == "$expected" ]] || { echo "${1##*/} ${*:2}: expected $expected, exit $rc: $out $(cat "$tmp/err")" >&2; exit 1; }
}
run() { run_status 0 "$@"; }
check() { jq -e "$1" <<<"$out" >/dev/null || { echo "bad result at line ${BASH_LINENO[0]}: $out" >&2; exit 1; }; }
record() { jq -e "$1" "$state" >/dev/null || { echo "bad pause record at line ${BASH_LINENO[0]}: $(cat "$state")" >&2; exit 1; }; }
calls() { jq -s "$1" "$HERDR_FAKE_DIR/calls.jsonl" | tr -d '\r'; }
no_fallback() {
  if grep -q -- '--fallback' "$FAKE_RESOLVE_LOG"; then echo 'fallback profile was resolved' >&2; exit 1; fi
  [[ "$(calls '[.[] | select(index("--fallback"))] | length')" == 0 ]] || { echo 'fallback profile was resolved or started' >&2; exit 1; }
  [[ "$(calls '[.[] | select(.[0]=="agent" and .[1]=="start")] | length')" == 1 ]] || { echo 'agent started more than once' >&2; exit 1; }
}
profile_scenarios() {
  scenario 'plugin list --json' 0 "$(jq -cn --arg root "$profiles_root" '{type:"plugin_list",plugins:[{plugin_id:"issue-workflow.profiles",enabled:true,plugin_root:$root}]}' | tr -d '\r')\n"
  scenario 'plugin config-dir issue-workflow.profiles' 0 "$tmp/profiles\n"
}
agent_scenarios() {
  scenario 'agent get iw9-wp-cycle' 0 '{"type":"agent_info","agent":{"name":"iw9-wp-cycle","pane_id":"pane-a","agent_status":"idle"}}\n'
  scenario 'agent read iw9-wp-cycle *' 0 "$(jq -cn --arg text "$(cat "$tmp/pane")" '{type:"pane_read",read:{text:$text}}' | tr -d '\r')\n"
  scenario 'agent prompt iw9-wp-cycle *' 0 '{"type":"agent_prompted","agent":{"name":"iw9-wp-cycle","pane_id":"pane-a","agent_status":"idle"}}\n'
}
same_identity() {
  jq -e --argjson before "$identity" '[.profile,.model,.provider,.fallbackUsed,.worktree,.attempt,.generation,.attemptId,.agentName,.agentPaneId] == $before' "$state" >/dev/null
}

for kind in claude codex; do
  repo="$tmp/$kind/repo"
  mkdir -p "$repo" "$tmp/$kind/fake" "$tmp/profiles" "$tmp/$kind/work"
  git -C "$repo" init -q
  export HERDR_FAKE_DIR="$tmp/$kind/fake"
  : >"$FAKE_RESOLVE_LOG"
  workflow="$repo/.claude/worktrees/workflow/issue-9"
  state="$workflow/recovery/usage-pause/wp-cycle.json"
  chain_file="$workflow/recovery/wp-cycle.json"
  herdr_file="$workflow/herdr/wp-cycle.json"
  if [[ "$kind" == claude ]]; then fallback_kind=codex; else fallback_kind=claude; fi
  printf 'preserved\n' >"$tmp/$kind/work/progress.txt"
  printf 'CONTINUE: yes\n' >"$tmp/$kind/continue.md"
  printf 'usage limit reached. Retry-After: 120\n' >"$tmp/pane"
  printf '[profile issue-implementer]\nkind = %s\nmodel = primary-model\ngates = hooks\nfallback = healthy-fallback\nexhausted = usage limit reached\n\n[profile healthy-fallback]\nkind = %s\nmodel = healthy-model\ngates = hooks\nexhausted = usage limit reached\n' "$kind" "$fallback_kind" >"$tmp/profiles/profiles.ini"
  : >"$HERDR_FAKE_DIR/scenario"
  profile_scenarios
  scenario 'workspace create *' 0 '{"type":"workspace_created","workspace":{"workspace_id":"ws-a"},"tab":{"tab_id":"tab-a"},"root_pane":{"pane_id":"pane-a"},"already_open":false}\n'
  scenario 'workspace get ws-a' 0 '{"type":"workspace_info","workspace":{"workspace_id":"ws-a"}}\n'
  scenario 'agent list' 0 '{"type":"agent_list","agents":[]}\n'
  scenario 'agent start *' 0 '{"type":"agent_started","agent":{"name":"iw9-wp-cycle","pane_id":"pane-a","agent_status":"idle"}}\n'
  agent_scenarios
  run "$ledger" begin 9 --mode AUTO --input-head "$(printf 'a%.0s' {1..40})" --branch issue/9
  run "$ledger" checkpoint 9 plan_accepted
  run "$ledger" checkpoint 9 package_complete --key a
  run "$summary" start 9 AUTO
  run "$chain" begin 9 wp-cycle --role issue-implementer
  mkdir -p "$workflow/herdr"
  jq -cn --arg work "$tmp/$kind/work" '{issue:9,ctx:"wp-cycle",kind:"worktree",path:$work,worktree:$work,workspaceId:"ws-a",tabId:"tab-a",paneId:"pane-a"}' >"$herdr_file"
  run "$agent" start 9 wp-cycle --role issue-implementer
  jq -e --arg kind "$kind" '.profile.kind==$kind and .profile.fallback=="healthy-fallback"' "$herdr_file" >/dev/null
  no_fallback
  for cycle in 1 2; do
    now="$(cat "$FAKE_CLOCK")"
    if [[ "$cycle" == 1 ]]; then
      printf 'usage limit reached. Retry-After: 120\n' >"$tmp/pane"
    else
      # The kept pane: the old limit, the continuation and the same limit text again.
      printf 'usage limit reached. Retry-After: 120\n> CONTINUE: yes\nusage limit reached. Retry-After: 120\n' >"$tmp/pane"
    fi
    # Each script invocation is a new process; the second pass must detect the new limit below the old one.
    : >"$HERDR_FAKE_DIR/scenario"
    profile_scenarios; agent_scenarios
    run_status 11 "$agent" wait 9 wp-cycle
    check '.outcome == "exhausted"'
    run "$pause" pause 9 wp-cycle --now "$now"
    record ".state == \"PAUSED_USAGE_LIMIT\" and .cycles == $cycle and .provider == \"$kind\" and .fallbackUsed == false"
    identity="$(jq -c '[.profile,.model,.provider,.fallbackUsed,.worktree,.attempt,.generation,.attemptId,.agentName,.agentPaneId]' "$state" | tr -d '\r')"
    deadline="$(jq -r '.deadlineAt' "$chain_file" | tr -d '\r')"
    counters="$(jq -c '[.stallRestarts,.delegateRetries]' "$chain_file" | tr -d '\r')"
    held="$(jq -sc '[.[] | select(.event=="checkpoint") | [.checkpoint,.key]]' "$workflow/recovery/ledger.jsonl" | tr -d '\r')"
    run "$ledger" resume 9; check '.next != "plan" and .paused == ["wp-cycle"]'
    run "$chain" check 9 wp-cycle
    [[ -z "$out" ]] || { echo 'paused chain was not silent' >&2; exit 1; }
    run "$pause" pending 9 --now "$now"; check 'length == 1 and .[0].ctx == "wp-cycle"'
    event="$(jq -r '.wake.id' "$state" | tr -d '\r')"
    due="$(jq -r '.wake.dueAt' "$state" | tr -d '\r')"
    : >"$FAKE_SLEEP_LOG"
    before="$(calls 'length')"
    run "$pause" await 9 --now "$now"
    check '.ctx == "wp-cycle"'
    [[ "$(wc -l <"$FAKE_SLEEP_LOG" | tr -d ' ')" == 1 && "$(calls 'length')" == "$before" ]] || { echo 'await polled or called Herdr' >&2; exit 1; }
    # Capacity returns without any output: nothing repaints the pane of an idle agent.
    printf '%s\n' "$due" >"$FAKE_CLOCK"
    printf '9000\n' >"$tmp/mono"
    (( due > deadline )) || { echo 'fixture did not cross the chain deadline' >&2; exit 1; }
    run "$chain" check 9 wp-cycle
    [[ -z "$out" ]] || { echo 'paused chain exhausted its deadline or stall budget' >&2; exit 1; }
    : >"$HERDR_FAKE_DIR/scenario"; profile_scenarios; agent_scenarios
    run "$pause" wake 9 wp-cycle --event "$event" --now "$due"; check '.action == "resume"'
    run "$pause" wake 9 wp-cycle --event "$event" --now "$due"; check '.action == "none" and .replayed == true'
    run "$pause" resume 9 wp-cycle --now "$due"; check '.resumeMode == "session" and .fallbackUsed == false'
    same_identity
    jq -e --argjson now "$due" --argjson counters "$counters" '.deadlineAt > $now and [.stallRestarts,.delegateRetries] == $counters' "$chain_file" >/dev/null
    # A crash between the resumed record and the chain leaves the chain paused: the replay repairs it.
    jq --argjson at "$due" '.paused={at:$at,attempt:.attempt}' "$chain_file" >"$tmp/chain" && cp "$tmp/chain" "$chain_file"
    run "$pause" resume 9 wp-cycle --now "$due"; check '.replayed == true'
    jq -e '.paused == null' "$chain_file" >/dev/null
    run "$agent" prompt 9 wp-cycle --file "$tmp/$kind/continue.md"
    check '.outcome == "settled"'
    [[ "$(calls '[.[] | select(.[0]=="agent" and .[1]=="prompt")] | length')" == "$cycle" ]] || { echo 'extra continuation prompt' >&2; exit 1; }
    [[ "$(jq -sc '[.[] | select(.event=="checkpoint") | [.checkpoint,.key]]' "$workflow/recovery/ledger.jsonl" | tr -d '\r')" == "$held" ]] || { echo 'held ledger checkpoints changed' >&2; exit 1; }
    [[ "$(cat "$tmp/$kind/work/progress.txt")" == preserved ]] || exit 1
    no_fallback
  done
  record '.state == "RUNNING" and .cycles == 2 and (.history | length) == 2'
  jq -e '.pauseCycles == 2 and .fallbackUsed == false' "$chain_file" >/dev/null
  run "$summary" show 9; check '.metrics.usageLimitPauses == 2 and .metrics.usageLimitResumes == 2'
  run "$summary" set 9 verification=PASS closeResult=CLOSED
  run "$summary" complete 9; check '.finalOutcome == "completed"'
  no_fallback
done

# Unrelated stall and delegate failures still select the configured fallback.
for event in stalled delegate_blocked; do
  repo="$tmp/$event/repo"; mkdir -p "$repo" "$tmp/$event/fake"; git -C "$repo" init -q
  export HERDR_FAKE_DIR="$tmp/$event/fake"
  : >"$FAKE_RESOLVE_LOG"
  : >"$HERDR_FAKE_DIR/scenario"; profile_scenarios
  scenario 'agent list' 0 '{"type":"agent_list","agents":[]}\n'
  scenario 'workspace get ws-a' 0 '{"type":"workspace_info","workspace":{"workspace_id":"ws-a"}}\n'
  scenario 'agent start *' 0 '{"type":"agent_started","agent":{"name":"iw9-wp-cycle","pane_id":"pane-a","agent_status":"idle"}}\n'
  mkdir -p "$repo/.claude/worktrees/workflow/issue-9/herdr"
  printf '{"workspaceId":"ws-a","paneId":"pane-a","worktree":"%s"}\n' "$tmp/claude/work" >"$repo/.claude/worktrees/workflow/issue-9/herdr/wp-cycle.json"
  run "$chain" begin 9 wp-cycle --role issue-implementer
  run "$chain" next 9 wp-cycle --event "$event"
  run "$chain" next 9 wp-cycle --event "$event"
  check '.action == "fallback" and .useFallback == true'
  run "$agent" start 9 wp-cycle --role issue-implementer --fallback
  grep -q 'resolve issue-implementer --fallback' "$FAKE_RESOLVE_LOG"
  [[ "$(calls '[.[] | select(.[0]=="agent" and .[1]=="start")] | length')" == 1 ]] || exit 1
  jq -e '.fallbackUsed == true and .profile.profile == "healthy-fallback"' "$repo/.claude/worktrees/workflow/issue-9/herdr/wp-cycle.json" >/dev/null
done
echo 'test-usage-pause-e2e: ok'
