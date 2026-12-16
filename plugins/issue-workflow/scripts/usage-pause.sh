#!/usr/bin/env bash
# Persistent one-shot usage recovery. All files are below the main repository's
# .claude/worktrees/workflow/issue-<n>/recovery/usage-pause/:
# <ctx>.json (schema 1, one current wake), events.jsonl (consumed ids).
# Commands: pause <issue> <ctx>; await <issue> [--timeout seconds];
# wake <issue> <ctx> --event id [--source timer|native]; resume <issue> <ctx>;
# status <issue> [ctx]; pending <issue>. --now epoch is a test clock override.
# Exits: 0 success/replay, 3 no_record|no_pending_event|unknown_provider,
# 4 invalid_configuration, 5 not_exhausted|not_paused, 6 lock_timeout,
# 9 timeout, 64 usage. Backoff knobs are positive minute counts, default 5/60.
set -euo pipefail
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=attempt-fence.sh
source "$script_dir/attempt-fence.sh"
# shellcheck source=execution-ledger.sh
source "$script_dir/execution-ledger.sh"
# shellcheck source=usage-adapters.sh
source "$script_dir/usage-adapters.sh"

fail() { printf '{"error":"%s"}\n' "$1"; exit "$2"; }
usage() { fail usage 64; }
jq_c() { jq -c "$@" | tr -d '\r'; }
jq_r() { jq -r "$@" | tr -d '\r'; }
valid_number() { [[ "$1" =~ ^(0|[1-9][0-9]*)$ && ${#1} -le 12 ]]; }
atomic_write() {
  local target="$1" body="$2" temp
  temp="$(mktemp "$(dirname "$target")/.tmp.XXXXXX")" || fail invalid_configuration 4
  if ! printf '%s\n' "$body" >"$temp" || ! mv -f "$temp" "$target"; then
    rm -f "$temp"
    fail invalid_configuration 4
  fi
}
lock() {
  fence_lock_acquire || fail lock_timeout 6
  mkdir -p "$pause_dir"
}
read_record() {
  [[ -f "$record_file" ]] || fail no_record 3
  record="$(jq_c -e 'select(.schema == 1 and .ctx == $ctx)' --arg ctx "$ctx" "$record_file")" || fail invalid_configuration 4
}
new_event() {
  local due="$1" source="$2" id
  id="$ctx-$now-$RANDOM-$RANDOM"
  jq_c -cn --arg id "$id" --argjson due "$due" --arg source "$source" --argjson now "$now" \
    '{id:$id,dueAt:$due,source:$source,armedAt:$now,consumedAt:null}'
}
# backoff_seconds <step>: the base delay doubled <step> times, at most the cap.
backoff_seconds() {
  local i delay="$CLAUDE_ISSUE_USAGE_BACKOFF_MINUTES" cap="$CLAUDE_ISSUE_USAGE_BACKOFF_MAX_MINUTES"
  for ((i=0; i<$1 && delay<cap; i++)); do delay=$((delay * 2)); done
  (( delay <= cap )) || delay="$cap"
  printf '%s\n' "$((delay * 60))"
}
# schedule <pane file> <backoff step> <repeats>: a reset that is not in the future
# is no reset information. After <repeats> probes that met the limit again, no
# source wakes earlier than the backoff, so a wrong reset time cannot loop.
schedule() {
  local pane_file="${1:-}" step="$2" repeats="${3:-0}" reset result due source earliest
  if [[ -n "$pane_file" && -r "$pane_file" ]]; then
    result="$(bash "$script_dir/usage-adapters.sh" reset-at "$provider" --pane-file "$pane_file" --now "$now")" || fail unknown_provider 3
  else
    result="$(bash "$script_dir/usage-adapters.sh" reset-at "$provider" --now "$now")" || fail unknown_provider 3
  fi
  reset="$(jq_r '.resetAt' <<<"$result")"
  source="$(jq_r '.resetSource' <<<"$result")"
  if [[ "$reset" != null && "$reset" -le "$now" ]]; then reset=null; fi
  if [[ "$reset" != null ]]; then
    valid_number "$reset" || fail invalid_configuration 4
    due="$reset"
    if [[ "$source" == retry_after ]]; then source=retry_after; else source=reset_timestamp; fi
  else
    due=$((now + $(backoff_seconds "$step")))
    source=adaptive_backoff
  fi
  if (( repeats > 0 )); then
    earliest=$((now + $(backoff_seconds "$((repeats - 1))")))
    (( due >= earliest )) || due="$earliest"
  fi
  reset_at="$reset" reset_source="$source" wake="$(new_event "$due" "$source")"
}
append_consumed() {
  local id="$1" doc='' entry
  [[ ! -f "$events_file" ]] || doc="$(cat "$events_file")"
  entry="$(jq_c -cn --arg id "$id" --arg ctx "$ctx" --argjson at "$now" '{id:$id,ctx:$ctx,consumedAt:$at}')"
  if [[ -n "$doc" ]]; then doc="$doc"$'\n'"$entry"; else doc="$entry"; fi
  atomic_write "$events_file" "$doc"
}
hook_after_pause() {
  if [[ -f "$FENCE_RECOVERY/$ctx.json" ]]; then
    bash "$script_dir/role-recovery.sh" next "$issue" "$ctx" --event exhausted >/dev/null
  else
    CLAUDE_ISSUE_ATTEMPT_FENCE='' ledger_hook "$issue" transition --ctx "$ctx" --state paused
  fi
  bash "$script_dir/workflow-summary.sh" metric "$issue" add usageLimitPauses >/dev/null 2>&1 || true
}
chain_paused() { jq -e '.paused != null' "$FENCE_RECOVERY/$ctx.json" >/dev/null 2>&1; }
# A resume replay repairs a chain that a crash left paused. Of two concurrent
# calls one finds it running already, which is no error.
restore_chain() {
  local -a args=(next "$issue" "$ctx" --event capacity_restored)
  chain_paused || return 0
  [[ "$resume_mode" != checkpoint ]] || args+=(--fresh)
  bash "$script_dir/role-recovery.sh" "${args[@]}" >/dev/null || ! chain_paused
}
hook_after_resume() {
  if [[ -f "$FENCE_RECOVERY/$ctx.json" ]]; then
    restore_chain
  else
    CLAUDE_ISSUE_ATTEMPT_FENCE='' ledger_hook "$issue" transition --ctx "$ctx" --state running
  fi
  bash "$script_dir/workflow-summary.sh" metric "$issue" add usageLimitResumes >/dev/null 2>&1 || true
}
pause() {
  local herdr_file="$FENCE_WORKFLOW/herdr/$ctx.json" herdr pane_file='' identity='{}' job_id='' record='{}'
  lock
  if [[ -f "$record_file" ]]; then
    read_record
    if [[ "$(jq_r '.state' <<<"$record")" == PAUSED_USAGE_LIMIT ]]; then
      # A crash after the record was saved can have left the chain running; the
      # event is a replay when the chain is already paused.
      fence_lock_release
      if [[ -f "$FENCE_RECOVERY/$ctx.json" ]]; then
        bash "$script_dir/role-recovery.sh" next "$issue" "$ctx" --event exhausted >/dev/null
      fi
      jq_c '. + {replayed:true}' <<<"$record"
      return
    fi
  fi
  [[ -f "$herdr_file" ]] || fail no_record 3
  herdr="$(jq_c -e 'select(.exhausted | type == "object")' "$herdr_file")" || fail not_exhausted 5
  provider="$(jq_r '.profile.kind // .agentKind // empty' <<<"$herdr")"
  case "$provider" in claude|codex) ;; *) fail unknown_provider 3 ;; esac
  pane_file="$(jq_r '.exhausted.outputFile // empty' <<<"$herdr")"
  # The capability query is deliberately read-only and sends no prompt.
  bash "$script_dir/usage-adapters.sh" native-events "$provider" >/dev/null || fail unknown_provider 3
  local cycles=0 step=0 repeats=0 pane='' known='[]' limit_text=''
  if [[ -f "$record_file" ]]; then
    cycles="$(jq_r '.cycles' <<<"$record")"
    # A probe that met the limit again continues the backoff instead of restarting it.
    if jq -e --argjson now "$now" --argjson window "$((CLAUDE_ISSUE_USAGE_BACKOFF_MAX_MINUTES * 60))" \
      '.probe == true and .resumedAt != null and $now - .resumedAt <= $window' <<<"$record" >/dev/null; then
      repeats=$(( $(jq_r '.probeRepeats // 0' <<<"$record") + 1 ))
      step="$(jq_r '.backoffStep // 0' <<<"$record")"
      (( step >= repeats )) || step="$repeats"
    fi
  fi
  # The reset time comes from the new limit message, never from one of an earlier pause.
  exhausted_ere="$(jq_r '.profile.exhausted // .exhausted.pattern // empty' <<<"$herdr")"
  [[ -z "$pane_file" || ! -r "$pane_file" ]] || pane="$(cat -- "$pane_file")"
  limit_text="$(mktemp "$pause_dir/.pane.XXXXXX")"
  usage_strip_known "$pane" "$exhausted_ere" "$(jq_c '.usageResume.known // []' <<<"$herdr")" >"$limit_text"
  schedule "$limit_text" "$step" "$repeats"
  rm -f "$limit_text"
  # Everything the pane shows now belongs to this pause.
  local live
  live="$(read_agent_pane "$(jq_r '.agentName // empty' <<<"$herdr")")"
  known="$(usage_known_limits "${live:-$pane}" "$exhausted_ere")"
  if [[ -f "$FENCE_RECOVERY/ledger.jsonl" ]]; then
    job_id="$(bash "$script_dir/execution-ledger.sh" show "$issue" 2>/dev/null | jq_r '.runId // empty')" || true
  fi
  if [[ -f "$FENCE_GENERATIONS" ]]; then
    identity="$(fence_entry "$ctx" 2>/dev/null)" || identity='{}'
  fi
  if [[ -f "$FENCE_RECOVERY/$ctx.json" ]]; then
    identity="$(jq_c --argjson fence "$identity" '. + $fence' "$FENCE_RECOVERY/$ctx.json")" || fail invalid_configuration 4
  fi
  [[ -n "$job_id" ]] || job_id="$(jq_r '.runId // empty' <<<"$identity")"
  [[ -n "$job_id" ]] || job_id="$(jq_r '.jobId // empty' <<<"$record")"
  record="$(jq_c -cn --argjson old "$record" --argjson herdr "$herdr" --argjson identity "$identity" \
    --argjson wake "$wake" --argjson now "$now" --argjson reset "$reset_at" --arg source "$reset_source" \
    --arg job "$job_id" --argjson known "$known" --argjson repeats "$repeats" --argjson cycles "$((cycles+1))" --argjson step "$step" --argjson issue "$issue" --arg ctx "$ctx" \
    '{schema:1,jobId:$job,issue:$issue,ctx:$ctx,role:($herdr.role // $identity.role // null),state:"PAUSED_USAGE_LIMIT",
      provider:($herdr.profile.kind // $herdr.agentKind),model:($herdr.profile.model // null),profile:($herdr.profile.profile // null),
      fallbackUsed:($herdr.fallbackUsed // false),worktree:($herdr.worktree // null),agentName:($herdr.agentName // null),
      agentPaneId:($herdr.agentPaneId // null),attempt:($identity.attempt // null),generation:($identity.generation // null),
      attemptId:($identity.attemptId // null),reason:"usage_limit",pausedAt:$now,resetAt:$reset,
      resetSource:$source,knownLimits:$known,probeRepeats:$repeats,wake:$wake,resumedAt:null,resumeMode:null,cycles:$cycles,
      backoffStep:(if $source == "adaptive_backoff" then $step+1 else 0 end),history:($old.history // [])}')"
  atomic_write "$record_file" "$record"
  fence_lock_release
  hook_after_pause
  printf '%s\n' "$record"
}
pending_records() {
  local -a files=("$pause_dir"/*.json)
  [[ -f "${files[0]}" ]] || return 0
  # A wake that decided `resume` stays pending until resume ran: the orchestrator
  # can restart in between.
  jq_c -s '.[] | select(.schema == 1 and .state == "PAUSED_USAGE_LIMIT"
      and (.wake.consumedAt == null or .wakeDecision == "resume"))
    | {event:.wake.id,ctx,dueAt:.wake.dueAt} + (if .wakeDecision == "resume" then {action:"resume"} else {} end)' "${files[@]}"
}
await_event() {
  local first remaining wait_seconds
  first="$(pending_records | jq_c -s 'sort_by(.action != "resume", .dueAt) | .[0] // empty')"
  [[ -n "$first" ]] || fail no_pending_event 3
  if [[ "$(jq_r '.action // empty' <<<"$first")" == resume ]]; then printf '%s\n' "$first"; return; fi
  remaining=$(( $(jq_r '.dueAt' <<<"$first") - now ))
  (( remaining > 0 )) || { printf '%s\n' "$first"; return; }
  wait_seconds="$remaining"
  if [[ -n "$timeout" && "$timeout" -lt "$remaining" ]]; then wait_seconds="$timeout"; fi
  if (( wait_seconds > 0 )); then sleep "$wait_seconds"; fi
  if [[ -n "$timeout" && "$timeout" -lt "$remaining" ]]; then
    jq_c '{outcome:"timeout",dueAt}' <<<"$first"
    exit 9
  fi
  printf '%s\n' "$first"
}
# read_agent_pane <agent name>: the pane text with the source and line count of
# herdr-agent.sh, so both see the same lines. Empty when it cannot be read.
read_agent_pane() {
  local response
  [[ -n "$1" ]] || return 0
  response="$(bash "$script_dir/herdr.sh" call agent read "$1" --source recent-unwrapped --lines 200 2>/dev/null)" || return 0
  jq_r '.read.text // empty' <<<"$response" 2>/dev/null || return 0
}
# read_capacity <agent name>: `exhausted` only for a limit that is not among the
# known limit lines of this pause. Nothing is sent to a paused agent, so its pane
# keeps the old text: that says nothing about the capacity now (`unknown`).
# fresh_pane holds the pane without the known lines.
read_capacity() {
  local pane stripped temp result
  capacity=unknown fresh_pane='' fresh_known='[]'
  pane="$(read_agent_pane "$1")"
  [[ -n "$pane" ]] || return 0
  fresh_known="$(usage_known_limits "$pane" "$exhausted_ere")"
  stripped="$(usage_strip_known "$pane" "$exhausted_ere" "$(jq_c '.knownLimits // []' <<<"$record")")"
  temp="$(mktemp "$pause_dir/.pane.XXXXXX")"
  printf '%s\n' "$stripped" >"$temp"
  fresh_pane="$temp"
  [[ -n "$stripped" ]] || return 0
  result="$(USAGE_EXHAUSTED_ERE="$exhausted_ere" bash "$script_dir/usage-adapters.sh" capacity "$provider" --pane-file "$temp")" || return 0
  capacity="$(jq_r '.capacity' <<<"$result")"
  if [[ "$capacity" == available && "$fresh_known" != '[]' ]]; then capacity=unknown; fi
}
wake_event() {
  local old_id due pane_file='' old_wake
  lock
  if [[ ! -f "$record_file" ]]; then printf '{"action":"none","replayed":true}\n'; return; fi
  read_record
  old_id="$(jq_r '.wake.id // empty' <<<"$record")"
  if [[ "$(jq_r '.state' <<<"$record")" != PAUSED_USAGE_LIMIT \
    || "$(jq_r '.wake.consumedAt' <<<"$record")" != null ]]; then
    printf '{"action":"none","replayed":true}\n'; return
  fi
  # The current wake is not consumed yet. Its id in events.jsonl means that an
  # earlier call ended before it saved the record: continue that wake.
  if [[ "$event_source" == timer && "$event_id" != "$old_id" ]] \
    || { [[ "$event_id" != "$old_id" && -f "$events_file" ]] && jq -e --arg id "$event_id" 'select(.id == $id)' "$events_file" >/dev/null; }; then
    printf '{"action":"none","replayed":true}\n'; return
  fi
  due="$(jq_r '.wake.dueAt' <<<"$record")"
  if [[ "$event_source" == timer && "$now" -lt "$due" ]]; then
    jq_c -cn --argjson due "$due" '{action:"wait",dueAt:$due}'
    return
  fi
  provider="$(jq_r '.provider' <<<"$record")"
  case "$provider" in claude|codex) ;; *) fail unknown_provider 3 ;; esac
  old_wake="$(jq_c --argjson now "$now" '.wake.consumedAt=$now' <<<"$record")"
  record="$old_wake"
  append_consumed "$old_id"
  if [[ "$event_source" == native && "$event_id" != "$old_id" ]]; then append_consumed "$event_id"; fi
  exhausted_ere="$(jq_r '.profile.exhausted // empty' "$FENCE_WORKFLOW/herdr/$ctx.json" 2>/dev/null)" || exhausted_ere=''
  read_capacity "$(jq_r '.agentName // empty' <<<"$record")"
  # Only a new limit message proves exhaustion. `unknown` at a due event resumes as
  # a probe: there is no other way to learn the capacity, and a provider that is
  # still exhausted reports it again, which starts the next, longer pause.
  if [[ "$capacity" != exhausted ]]; then
    record="$(jq_c --argjson probe "$([[ "$capacity" == available ]] && echo false || echo true)" \
      '.wakeDecision="resume" | .probe=$probe' <<<"$record")"
    atomic_write "$record_file" "$record"
    [[ -z "$fresh_pane" ]] || rm -f "$fresh_pane"
    printf '{"action":"resume"}\n'
    return
  fi
  pane_file="$fresh_pane"
  schedule "$pane_file" "$(jq_r '.backoffStep' <<<"$record")"
  record="$(jq_c --argjson wake "$wake" --argjson reset "$reset_at" --arg source "$reset_source" --argjson known "$fresh_known" \
    '.knownLimits=$known | .wake=$wake | .resetAt=$reset | .resetSource=$source | .backoffStep=(if $source == "adaptive_backoff" then .backoffStep+1 else 0 end)' <<<"$record")"
  atomic_write "$record_file" "$record"
  [[ -z "$fresh_pane" ]] || rm -f "$fresh_pane"
  jq_c -cn --argjson due "$(jq_r '.wake.dueAt' <<<"$record")" '{action:"rescheduled",dueAt:$due}'
}
resume_job() {
  local herdr_file="$FENCE_WORKFLOW/herdr/$ctx.json" marker result pane_present=false
  lock
  read_record
  if [[ "$(jq_r '.state' <<<"$record")" == RUNNING ]]; then
    resume_mode="$(jq_r '.resumeMode' <<<"$record")"
    fence_lock_release
    restore_chain
    jq_c '.resumeDecision + {replayed:true}' <<<"$record"
    return
  fi
  [[ "$(jq_r '.state' <<<"$record")" == PAUSED_USAGE_LIMIT && "$(jq_r '.wakeDecision // empty' <<<"$record")" == resume ]] || fail not_paused 5
  resume_mode=checkpoint
  if [[ -f "$herdr_file" ]]; then
    local agent_name pane_name reply
    agent_name="$(jq_r '.agentName // empty' <<<"$record")"
    pane_name="$(jq_r '.agentPaneId // empty' <<<"$record")"
    if [[ -n "$agent_name" && -n "$pane_name" ]]; then
      reply="$(bash "$script_dir/herdr.sh" call agent get "$agent_name" 2>/dev/null)" || reply=''
      [[ "$(jq_r '.agent.pane_id // empty' <<<"$reply" 2>/dev/null)" != "$pane_name" ]] || pane_present=true
    fi
  fi
  [[ "$pane_present" != true ]] || resume_mode=session
  marker="usage-resume:$ctx:$now:$(jq_r '.cycles' <<<"$record")"
  if [[ -f "$herdr_file" ]]; then
    local herdr
    herdr="$(jq_c --argjson now "$now" --arg marker "$marker" --arg mode "$resume_mode" \
      --argjson known "$(jq_c '.knownLimits // []' <<<"$record")" \
      '.usageResume={at:$now,marker:$marker,known:$known,lastSeq:(.lastPrompt.seq // 0)} | if $mode == "session" then del(.exhausted) else . end' "$herdr_file")"
    atomic_write "$herdr_file" "$herdr"
  fi
  result="$(jq_c --arg mode "$resume_mode" --arg marker "$marker" \
    '{resumeMode:$mode,role,profile,provider,model,fallbackUsed,marker:$marker}' <<<"$record")"
  record="$(jq_c --argjson now "$now" --arg mode "$resume_mode" --argjson result "$result" \
    '.state="RUNNING" | .resumedAt=$now | .resumeMode=$mode | .resumeDecision=$result
     | .history += [{pausedAt:.pausedAt,resumedAt:$now,resumeMode:$mode,cycle:.cycles}]' <<<"$record")"
  atomic_write "$record_file" "$record"
  fence_lock_release
  hook_after_resume
  printf '%s\n' "$result"
}
show_status() {
  local file
  if [[ -n "$ctx" ]]; then
    read_record
    jq_c '{jobId,state,provider,model,profile,reason,pausedAt,resetAt,nextWakeAt:(if .wake.consumedAt == null then .wake.dueAt else null end),resumedAt,cycles}' <<<"$record"
  else
    for file in "$pause_dir"/*.json; do
      [[ -f "$file" ]] || continue
      jq_c '{ctx,jobId,state,provider,model,profile,reason,pausedAt,resetAt,nextWakeAt:(if .wake.consumedAt == null then .wake.dueAt else null end),resumedAt,cycles}' "$file"
    done
  fi
}

cmd="${1:-}" issue="${2:-}" ctx='' event_id='' event_source=timer timeout='' now=''
[[ "$issue" =~ ^[1-9][0-9]{0,8}$ ]] || usage
case "$cmd" in
  pause|resume) [[ $# -ge 3 ]] || usage; ctx="$3"; shift 3 ;;
  wake) [[ $# -ge 5 ]] || usage; ctx="$3"; shift 3 ;;
  status) shift 2; if (( $# )) && [[ "$1" != --* ]]; then ctx="$1"; shift; fi ;;
  await|pending) shift 2 ;;
  *) usage ;;
esac
[[ -z "$ctx" || "$ctx" =~ ^[a-z][a-z0-9-]*$ ]] || usage
while (( $# )); do
  (( $# >= 2 )) || usage
  case "$1" in
    --event) [[ "$cmd" == wake && -z "$event_id" && "$2" =~ ^[a-zA-Z0-9][a-zA-Z0-9._:-]*$ ]] || usage; event_id="$2" ;;
    --source) [[ "$cmd" == wake && "$2" =~ ^(timer|native)$ ]] || usage; event_source="$2" ;;
    --timeout) [[ "$cmd" == await && -z "$timeout" ]] && valid_number "$2" || usage; timeout="$2" ;;
    --now) [[ -z "$now" ]] && valid_number "$2" || usage; now="$2" ;;
    *) usage ;;
  esac
  shift 2
done
[[ "$cmd" != wake || -n "$event_id" ]] || usage
for value in "${CLAUDE_ISSUE_USAGE_BACKOFF_MINUTES:-5}" "${CLAUDE_ISSUE_USAGE_BACKOFF_MAX_MINUTES:-60}"; do
  [[ "$value" =~ ^[1-9][0-9]*$ && ${#value} -le 6 ]] || fail invalid_configuration 4
done
CLAUDE_ISSUE_USAGE_BACKOFF_MINUTES="${CLAUDE_ISSUE_USAGE_BACKOFF_MINUTES:-5}"
CLAUDE_ISSUE_USAGE_BACKOFF_MAX_MINUTES="${CLAUDE_ISSUE_USAGE_BACKOFF_MAX_MINUTES:-60}"
(( CLAUDE_ISSUE_USAGE_BACKOFF_MINUTES <= CLAUDE_ISSUE_USAGE_BACKOFF_MAX_MINUTES )) || fail invalid_configuration 4
fence_lock_seconds_valid || fail invalid_configuration 4
fence_paths "$issue" || usage
pause_dir="$FENCE_RECOVERY/usage-pause"
events_file="$pause_dir/events.jsonl"
record_file="$pause_dir/$ctx.json"
[[ -n "$now" ]] || now="$(date -u +%s)"
trap fence_lock_release EXIT
case "$cmd" in
  pause) pause ;;
  await) await_event ;;
  wake) wake_event ;;
  resume) resume_job ;;
  status) show_status ;;
  pending) pending_records | jq_c -s 'sort_by(.dueAt)' ;;
esac
