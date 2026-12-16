#!/usr/bin/env bash
# One-shot usage pause behavior with a fake Herdr binary and injected time.
set -euo pipefail
trap 'echo "test-usage-pause: failed at line $LINENO" >&2' ERR
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
pause_sh="$plugin_root/scripts/usage-pause.sh"
command -v jq >/dev/null || exit 1
bash -n "$pause_sh"
tmp="$(fixture_tmpdir usage-pause-test)"
trap 'rm -rf "$tmp"' EXIT
repo="$tmp/repo"
mkdir -p "$repo" "$tmp/bin"
git -C "$repo" init -q
export CLAUDE_ISSUE_HERDR_BIN="$tmp/bin/herdr" FAKE_DIR="$tmp" PATH="$tmp/bin:$PATH"
cat >"$tmp/bin/herdr" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_DIR/herdr-calls"
case "$1 $2" in
  'agent read') cat "$FAKE_DIR/pane-current" ;;
  'agent get') printf '{"type":"agent_info","agent":{"pane_id":"%s","name":"%s"}}\n' "$(cat "$FAKE_DIR/pane-id")" "$3" ;;
  *) exit 99 ;;
esac
FAKE
cat >"$tmp/bin/sleep" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$FAKE_DIR/sleep-calls"
if [[ -f "$FAKE_DIR/kill-await" ]]; then kill -TERM "$PPID"; exit 143; fi
[[ ! -f "$FAKE_DIR/interrupt-sleep" ]]
FAKE
chmod +x "$tmp/bin/herdr" "$tmp/bin/sleep"
: >"$tmp/herdr-calls"
: >"$tmp/sleep-calls"
printf 'pane-a\n' >"$tmp/pane-id"
workflow="$repo/.claude/worktrees/workflow/issue-9"
records="$workflow/herdr"
state="$workflow/recovery/usage-pause"
mkdir -p "$records"
(cd "$repo" && bash "$plugin_root/scripts/workflow-summary.sh" start 9 AUTO >/dev/null)
run() {
  set +e
  (cd "$repo" && bash "$pause_sh" "$@") >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(tr -d '\r' <"$tmp/out")"
  if [[ -n "$out" ]]; then jq -e . <<<"$out" >/dev/null; fi
}
eq() { [[ "$1" == "$2" ]] || { echo "expected [$2], got [$1] at line ${BASH_LINENO[0]}: $out $(cat "$tmp/err")" >&2; exit 1; }; }
check() { jq -e "$1" <<<"$out" >/dev/null || { echo "bad JSON at line ${BASH_LINENO[0]}: $out" >&2; exit 1; }; }
make_record() {
  local ctx="$1" kind="$2" pane="$3" exhaustion="$4" text="$5"
  printf '%s\n' "$text" >"$tmp/$ctx-output"
  jq -cn --arg ctx "$ctx" --arg kind "$kind" --arg pane "$pane" --arg output "$tmp/$ctx-output" \
    '{role:"issue-implementer",agentName:("agent-"+$ctx),agentPaneId:$pane,worktree:"/tmp/work",
      profile:{kind:$kind,profile:("profile-"+$kind),model:"m",exhausted:"quota gone"},
      fallbackUsed:false,exhausted:{at:1,where:"pane",pattern:"quota gone",outputFile:$output}}' >"$records/$ctx.json"
}
event_id() { jq -r '.wake.id' "$state/$1.json" | tr -d '\r'; }
pending_count() { jq -r 'length' <<<"$out" | tr -d '\r'; }

# Input and absence exits; malformed context and event never make a path.
run pending 0; eq "$rc" 64
run pending 9 --now 08; eq "$rc" 64
run pause 9 '../escape'; eq "$rc" 64
run wake 9 a --event '../escape'; eq "$rc" 64
run pause 9 absent --now 1000; eq "$rc" 3; check '.error == "no_record"'
make_record no-exhaust claude pane-a x 'quota gone'
jq 'del(.exhausted)' "$records/no-exhaust.json" >"$tmp/edit" && mv "$tmp/edit" "$records/no-exhaust.json"
run pause 9 no-exhaust --now 1000; eq "$rc" 5; check '.error == "not_exhausted"'
run await 9 --now 1000; eq "$rc" 3; check '.error == "no_pending_event"'
make_record bad-provider other pane-a x 'quota gone'
run pause 9 bad-provider --now 1000; eq "$rc" 3; check '.error == "unknown_provider"'
CLAUDE_ISSUE_USAGE_BACKOFF_MINUTES=0 run pause 9 bad-provider --now 1000
eq "$rc" 4; check '.error == "invalid_configuration"'

# Reset timestamps and retry-after each arm exactly one persistent event.
make_record a claude pane-a x 'quota gone. Resets at 2023-11-14T22:15:00Z'
run pause 9 a --now 1700000000; eq "$rc" 0
check '.provider == "claude" and .state == "PAUSED_USAGE_LIMIT" and .resetAt == 1700000100 and .wake.dueAt == 1700000100 and .cycles == 1'
first_id="$(event_id a)"
cp "$state/a.json" "$tmp/first-state"
run pause 9 a --now 1700000001; eq "$rc" 0; check '.replayed == true'
cmp "$state/a.json" "$tmp/first-state"
make_record b codex pane-b x 'quota gone. Retry-After: 120'
run pause 9 b --now 1700000000; eq "$rc" 0
check '.provider == "codex" and .resetSource == "retry_after" and .wake.dueAt == 1700000120'
check '.backoffStep == 0'
run pending 9 --now 1700000000; eq "$rc" 0; eq "$(pending_count)" 2
check '.[0].event != .[1].event and .[0].dueAt == 1700000100'
run status 9 a --now 1700000000; eq "$rc" 0
check '.jobId == "" and .state == "PAUSED_USAGE_LIMIT" and .provider == "claude" and .nextWakeAt == 1700000100 and .cycles == 1'

# await reads persisted events in a fresh process, sleeps once, and never reads Herdr.
: >"$tmp/herdr-calls"; : >"$tmp/sleep-calls"
run await 9 --now 1700000000; eq "$rc" 0
check '.event == "'"$first_id"'" and .dueAt == 1700000100'
eq "$(cat "$tmp/sleep-calls")" 100
eq "$(cat "$tmp/herdr-calls")" ''
: >"$tmp/sleep-calls"
run await 9 --timeout 20 --now 1700000000; eq "$rc" 9
check '.outcome == "timeout" and .dueAt == 1700000100'
eq "$(cat "$tmp/sleep-calls")" 20
touch "$tmp/interrupt-sleep"
run await 9 --now 1700000000; [[ "$rc" -ne 0 ]] || exit 1
rm "$tmp/interrupt-sleep"
touch "$tmp/kill-await"
run await 9 --now 1700000000; [[ "$rc" -ne 0 ]] || exit 1
rm "$tmp/kill-await"
run pending 9 --now 1700000000; eq "$rc" 0; eq "$(pending_count)" 2
run await 9 --now 1700000100; eq "$rc" 0; check '.dueAt == 1700000100'

# Early timer is a no-op; an unavailable capacity consumes and re-arms once.
run wake 9 a --event "$first_id" --now 1700000099; eq "$rc" 0
check '.action == "wait" and .dueAt == 1700000100'
run wake 9 a --event unknown-timer --now 1700000100; eq "$rc" 0
check '.action == "none" and .replayed == true'
eq "$(event_id a)" "$first_id"
printf 'quota gone. Retry-After: 45\n' >"$tmp/pane-current"
run wake 9 a --event "$first_id" --now 1700000100; eq "$rc" 0
check '.action == "rescheduled" and .dueAt == 1700000145'
second_id="$(event_id a)"
[[ "$second_id" != "$first_id" ]] || exit 1
run wake 9 a --event "$first_id" --now 1700000101; eq "$rc" 0; check '.action == "none" and .replayed == true'
run pending 9 --now 1700000101; eq "$rc" 0; eq "$(pending_count)" 2
eq "$(wc -l <"$state/events.jsonl" | tr -d ' ')" 1

# Native recovery replaces the pending timer even before due; resume is one-shot.
printf 'ready\n' >"$tmp/pane-current"
run wake 9 a --event native-a-1 --source native --now 1700000110; eq "$rc" 0
check '.action == "resume"'
run wake 9 a --event native-a-1 --source native --now 1700000111; eq "$rc" 0
check '.action == "none" and .replayed == true'
# An orchestrator restart here finds the decided resume again, without a sleep.
run pending 9 --now 1700000111; eq "$rc" 0; check 'any(.[]; .ctx == "a" and .action == "resume")'
: >"$tmp/sleep-calls.before"; cp "$tmp/sleep-calls" "$tmp/sleep-calls.before"
run await 9 --now 1700000111; eq "$rc" 0; check '.ctx == "a" and .action == "resume"'
cmp "$tmp/sleep-calls" "$tmp/sleep-calls.before"
run wake 9 a --event "$second_id" --now 1700000145; eq "$rc" 0
check '.action == "none" and .replayed == true'
jq -se --arg first "$first_id" --arg second "$second_id" \
  'length == 3 and ([.[].id] | sort) == ([$first,$second,"native-a-1"] | sort)' "$state/events.jsonl" >/dev/null
run resume 9 a --now 1700000112; eq "$rc" 0
check '.resumeMode == "session" and .profile == "profile-claude" and .fallbackUsed == false and (.marker|startswith("usage-resume:"))'
jq -e '.exhausted == null and .usageResume.marker != null' "$records/a.json" >/dev/null
cp "$state/a.json" "$tmp/resumed-state"
run resume 9 a --now 1700000113; eq "$rc" 0; check '.replayed == true and .resumeMode == "session"'
cmp "$state/a.json" "$tmp/resumed-state"
run pending 9 --now 1700000113; eq "$rc" 0; check 'any(.[]; .ctx == "a") | not'
run status 9 a --now 1700000113; eq "$rc" 0
check '.state == "RUNNING" and .resumedAt == 1700000112 and .nextWakeAt == null'

# Unknown capacity after a known reset can resume; a missing pane checkpoints.
printf 'pane-gone\n' >"$tmp/pane-id"
printf '' >"$tmp/pane-current"
run wake 9 b --event "$(event_id b)" --now 1700000130; eq "$rc" 0; check '.action == "resume"'
run resume 9 b --now 1700000131; eq "$rc" 0; check '.resumeMode == "checkpoint" and .provider == "codex"'

# No reset information uses bounded doubling, only on that path.
export CLAUDE_ISSUE_USAGE_BACKOFF_MINUTES=5 CLAUDE_ISSUE_USAGE_BACKOFF_MAX_MINUTES=10
printf '%s\n' '{"schema":1,"runId":"9-abc123","contexts":{"c":{"role":"issue-implementer","attempt":2,"generation":3,"attemptId":"attempt-c"}}}' >"$workflow/recovery/generations.json"
make_record c claude pane-c x 'quota gone. Resets at yesterday'
run pause 9 c --now 1000; eq "$rc" 0
check '.jobId == "9-abc123" and .attempt == 2 and .generation == 3 and .attemptId == "attempt-c" and .resetAt == null and .resetSource == "adaptive_backoff" and .wake.dueAt == 1300 and .backoffStep == 1'
printf 'quota gone\n' >"$tmp/pane-current"
run wake 9 c --event "$(event_id c)" --now 1300; eq "$rc" 0; check '.action == "rescheduled" and .dueAt == 1900'
# Only another limit message reschedules again.
printf 'quota gone\nquota gone again\n' >"$tmp/pane-current"
run wake 9 c --event "$(event_id c)" --now 1900; eq "$rc" 0; check '.action == "rescheduled" and .dueAt == 2500'
run pending 9 --now 2000; eq "$rc" 0; eq "$(pending_count)" 1
run resume 9 c --now 2000; eq "$rc" 5; check '.error == "not_paused"'
printf 'ready\n' >"$tmp/pane-current"
run wake 9 c --event "$(event_id c)" --now 2500; eq "$rc" 0; check '.action == "resume"'
printf 'pane-c\n' >"$tmp/pane-id"
run resume 9 c --now 2501; eq "$rc" 0; check '.resumeMode == "session"'

# A second cycle retains history and can pause the same context again.
jq '.exhausted={at:2600,where:"pane",pattern:"quota gone",outputFile:"'"$tmp/c-output"'"}' "$records/c.json" >"$tmp/edit" && mv "$tmp/edit" "$records/c.json"
run pause 9 c --now 2600; eq "$rc" 0; check '.cycles == 2 and (.history|length) == 1'
check '.backoffStep == 1 and .wake.dueAt == 2900'
run pending 9 --now 2600; eq "$rc" 0; eq "$(pending_count)" 1
printf 'ready\n' >"$tmp/pane-current"
run wake 9 c --event "$(event_id c)" --now 2900; eq "$rc" 0; check '.action == "resume"'
run resume 9 c --now 2901; eq "$rc" 0; check '.resumeMode == "session"'
jq -e '.cycles == 2 and (.history|length) == 2' "$state/c.json" >/dev/null
run pending 9 --now 2901; eq "$rc" 0; eq "$(pending_count)" 0
jq -e '.state == "RUNNING" and .cycles == 2 and .resumedAt == 2901' "$state/c.json" >/dev/null
run status 9 --now 2901; eq "$rc" 0
eq "$(jq -sc 'length' <<<"$out" | tr -d '\r')" 3
if grep -Eq 'agent (prompt|send|create|start)' "$tmp/herdr-calls"; then exit 1; fi
eq "$(wc -l <"$tmp/sleep-calls" | tr -d ' ')" 3
# The kept pane still shows the old limit text: a due wake resumes as a probe, and
# a provider that is still exhausted continues the backoff instead of restarting it.
for kind in claude codex; do
  ctx="keep-$kind" now=10000
  printf 'pane-k\n' >"$tmp/pane-id"
  printf 'working\nquota gone\n> \n' >"$tmp/pane-current"
  make_record "$ctx" "$kind" pane-k x "$(cat "$tmp/pane-current")"
  for delay in 300 600 600; do
    run pause 9 "$ctx" --now "$now"; eq "$rc" 0
    check ".wake.dueAt == $((now + delay)) and (.knownLimits | length) >= 1"
    now=$((now + delay))
    run wake 9 "$ctx" --event "$(event_id "$ctx")" --now "$now"; eq "$rc" 0; check '.action == "resume"'
    run resume 9 "$ctx" --now "$now"; eq "$rc" 0; check ".resumeMode == \"session\" and .provider == \"$kind\" and .fallbackUsed == false"
    jq -e '.usageResume.known | length >= 1' "$records/$ctx.json" >/dev/null
    printf 'CONTINUE\nquota gone\n> \n' >>"$tmp/pane-current"
    cp "$tmp/pane-current" "$tmp/$ctx-output"
    jq --arg f "$tmp/$ctx-output" '.exhausted={at:1,where:"wait",pattern:"quota gone",outputFile:$f}' "$records/$ctx.json" >"$tmp/edit" && mv "$tmp/edit" "$records/$ctx.json"
    now=$((now + 10))
  done
  # Later than the backoff window the sequence starts again.
  run pause 9 "$ctx" --now $((now + 700)); eq "$rc" 0; check ".wake.dueAt == $((now + 1000))"
  # A native capacity signal resumes although the old text is still visible.
  run wake 9 "$ctx" --event "native-$kind" --source native --now $((now + 710)); eq "$rc" 0; check '.action == "resume"'
  run resume 9 "$ctx" --now $((now + 711)); eq "$rc" 0
done

# The agent is gone and no reset time is known: the due wake still resumes.
printf '' >"$tmp/pane-current"
make_record gone codex pane-x x 'quota gone'
run pause 9 gone --now 20000; eq "$rc" 0; check '.resetSource == "adaptive_backoff"'
gone_id="$(event_id gone)"
# A crash after the id was saved as consumed, before the record was: the wake continues.
jq -cn --arg id "$gone_id" '{id:$id,ctx:"gone",consumedAt:20300}' >>"$state/events.jsonl"
run wake 9 gone --event "$gone_id" --now 20300; eq "$rc" 0; check '.action == "resume"'
run resume 9 gone --now 20301; eq "$rc" 0; check '.resumeMode == "checkpoint"'

# The reset time comes from the new message, not from one of an earlier pause.
make_record times claude pane-k x 'quota gone. Retry-After: 900
CONTINUE
quota gone. Retry-After: 60'
run pause 9 times --now 30000; eq "$rc" 0; check '.wake.dueAt == 30060'

# A reset that is not in the future, or a wrong short one, never loops without delay.
for message in 'Retry-After: 0' 'Resets at 2001-01-01T00:00:00Z' 'Retry-After: 1'; do
  now=1700000000
  printf 'quota gone. %s\n' "$message" >"$tmp/pane-current"
  make_record loop codex pane-k x "$(cat "$tmp/pane-current")"
  rm -f "$state/loop.json"
  first=300; [[ "$message" != 'Retry-After: 1' ]] || first=1
  for delay in "$first" 300 600; do
    run pause 9 loop --now "$now"; eq "$rc" 0; check ".wake.dueAt >= $((now + delay))"
    now="$(jq -r '.wake.dueAt' <<<"$out" | tr -d '\r')"
    run wake 9 loop --event "$(event_id loop)" --now "$now"; eq "$rc" 0; check '.action == "resume"'
    run resume 9 loop --now "$now"; eq "$rc" 0
    printf 'CONTINUE\nquota gone. %s\n' "$message" >>"$tmp/pane-current"
    cp "$tmp/pane-current" "$tmp/loop-output"
    jq --arg f "$tmp/loop-output" '.exhausted={at:1,where:"wait",pattern:"quota gone",outputFile:$f}' "$records/loop.json" >"$tmp/edit" && mv "$tmp/edit" "$records/loop.json"
  done
done

jq -e '.metrics.usageLimitPauses == 23 and .metrics.usageLimitResumes == 22' "$workflow/workflow-summary.json" >/dev/null

echo 'test-usage-pause: ok'
