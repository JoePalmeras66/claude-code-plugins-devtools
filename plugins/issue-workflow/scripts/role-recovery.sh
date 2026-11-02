#!/usr/bin/env bash
# Deterministic, file-backed AUTO role recovery. Run from a git repository.
# begin <issue> <ctx> --role <role> resets recovery/<ctx>.json (schema 1).
# check <issue> <ctx> exits 0 before the deadline, or 7 with a stalled fail JSON.
# next <issue> <ctx> --event stalled|exhausted|transient|invariant|no_fallback|dialog|unknown_state|auto_deny
# fence <issue> <ctx> --attempt <n> checks the current attempt without writing.
# auto_deny optionally accepts --countdown <seconds> (0 to 99999; default 0).
# prints {action,stage,useFallback,attempt,reason,stopReason,signal,class},
# appends the event, and exits 0 for restart/fallback/resume/wait or 7 for fail.
# show <issue> <ctx> prints the chain. Missing chains exit 3 {error:no_chain};
# stale fences exit 5 {error:stale_attempt}; bad positive-integer knobs
# exit 4 {error:invalid_configuration}; usage exits 64.
# Knobs: CLAUDE_ISSUE_MAX_STALL_RESTARTS=1,
# CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES=2, CLAUDE_ISSUE_MAX_SAFE_CONTINUES=3,
# CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES=180,
# CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS=30,
# CLAUDE_ISSUE_CIRCUIT_OPEN_MINUTES=30. Every knob must be positive.
# Times are UTC epoch seconds (date -u +%s). State writes use a same-dir
# temporary file and mv. Recovery class is read from failure-taxonomy.json.
set -euo pipefail

usage() { echo 'usage: role-recovery.sh begin <issue> <ctx> --role <role> | check|show <issue> <ctx> | fence <issue> <ctx> --attempt <n> | next <issue> <ctx> --event <event> [--countdown <seconds> for auto_deny]' >&2; exit 64; }
error() { printf '{"error":"%s"}\n' "$1"; exit "$2"; }
command -v jq >/dev/null 2>&1 || usage
cmd="${1:-}" issue="${2:-}" ctx="${3:-}"
[[ "$issue" =~ ^[1-9][0-9]{0,8}$ && "$ctx" =~ ^[a-z][a-z0-9-]*$ ]] || usage
case "$cmd" in
  begin) [[ $# -eq 5 && "$4" == --role && "$5" != '' ]] || usage ;;
  next)
    [[ ( $# -eq 5 || ( $# -eq 7 && "$5" == auto_deny && "$6" == --countdown && "$7" =~ ^[0-9]{1,5}$ ) )
      && "$4" == --event && "$5" =~ ^(stalled|exhausted|transient|invariant|no_fallback|dialog|unknown_state|auto_deny)$ ]] || usage ;;
  check|show) [[ $# -eq 3 ]] || usage ;;
  fence) [[ $# -eq 5 && "$4" == --attempt && "$5" =~ ^[1-9][0-9]*$ ]] || usage ;;
  *) usage ;;
esac
for var in CLAUDE_ISSUE_MAX_STALL_RESTARTS CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES CLAUDE_ISSUE_MAX_SAFE_CONTINUES CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS CLAUDE_ISSUE_CIRCUIT_OPEN_MINUTES; do
  case "$var" in
    CLAUDE_ISSUE_MAX_STALL_RESTARTS) default=1 ;;
    CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES) default=2 ;;
    CLAUDE_ISSUE_MAX_SAFE_CONTINUES) default=3 ;;
    CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS) default=30 ;;
    CLAUDE_ISSUE_CIRCUIT_OPEN_MINUTES) default=30 ;;
    *) default=180 ;;
  esac
  value="${!var-$default}"
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || error invalid_configuration 4
  printf -v "$var" '%s' "$value"
done
root="$(git rev-parse --show-toplevel 2>/dev/null)" || usage
cd "$root"
dir=".claude/worktrees/workflow/issue-$issue/recovery"
file="$dir/$ctx.json"
circuits_file="$dir/circuits.json"
taxonomy_file="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/failure-taxonomy.json"
[[ -f "$taxonomy_file" ]] || usage
taxonomy="$(jq -ce 'select(.schema == 1 and (.stopReasons | type == "object") and (.technicalSignals | type == "object"))' "$taxonomy_file" | tr -d '\r')" || usage
now="$(date -u +%s)"
write() {
  mkdir -p "$dir"
  local temp
  temp="$(mktemp "$dir/.$ctx.json.XXXXXX")"
  if ! printf '%s\n' "$1" >"$temp"; then rm -f "$temp"; exit 1; fi
  if ! mv -f "$temp" "$file"; then rm -f "$temp"; exit 1; fi
}
read_circuits() {
  if [[ -f "$circuits_file" ]]; then
    jq -ce 'select(.schema == 1 and (.roles | type == "object"))' "$circuits_file" | tr -d '\r'
  else
    printf '%s\n' '{"schema":1,"roles":{}}'
  fi
}
open_circuit() {
  local role="$1" circuits temp until
  circuits="$(read_circuits)" || usage
  until=$((now + CLAUDE_ISSUE_CIRCUIT_OPEN_MINUTES * 60))
  circuits="$(jq -c --arg role "$role" --argjson now "$now" --argjson until "$until" \
    '.roles[$role]={state:"OPEN",openedAt:$now,until:$until}' <<<"$circuits" | tr -d '\r')"
  mkdir -p "$dir"
  temp="$(mktemp "$dir/.circuits.json.XXXXXX")"
  if ! printf '%s\n' "$circuits" >"$temp"; then rm -f "$temp"; exit 1; fi
  if ! mv -f "$temp" "$circuits_file"; then rm -f "$temp"; exit 1; fi
}
decision() {
  jq -cn --arg action "$1" --arg stage "$2" --argjson fallback "$3" --argjson attempt "$4" \
    --arg reason "$5" --arg stop "$6" --arg signal "$7" --argjson tax "$taxonomy" \
    '{action:$action,stage:$stage,useFallback:$fallback,attempt:$attempt,reason:$reason,
      stopReason:(if $stop == "" then null else $stop end),signal:(if $signal == "" then null else $signal end),
      class:(if $stop != "" then $tax.stopReasons[$stop] elif $signal != "" then $tax.technicalSignals[$signal]
        elif $reason == "stalled" then $tax.stopReasons.stalled else "AUTO_RECOVERABLE" end)}' | tr -d '\r'
}
if [[ "$cmd" == begin ]]; then
  circuits="$(read_circuits)" || usage
  circuit=CLOSED
  if jq -e --arg role "$5" --argjson now "$now" \
    '.roles[$role] | .state == "OPEN" and (.until | type == "number" and . > $now)' <<<"$circuits" >/dev/null; then
    circuit=OPEN
  fi
  state="$(jq -cn --arg role "$5" --arg ctx "$ctx" --arg circuit "$circuit" --argjson now "$now" \
    --argjson minutes "$CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES" \
    '{schema:1,role:$role,ctx:$ctx,startedAt:$now,deadlineAt:($now+$minutes*60),
      stage:(if $circuit == "OPEN" then "fallback" else "primary" end),attempt:1,circuit:$circuit,
      stallRestarts:0,transientRetries:0,safeContinues:0,fallbackUsed:($circuit == "OPEN"),
      autoDenyUntil:null,lastEvent:null,events:[]}' | tr -d '\r')"
  write "$state"
  jq -c '. + {useFallback:.fallbackUsed}' <<<"$state" | tr -d '\r'
  exit 0
fi
[[ -f "$file" ]] || error no_chain 3
state="$(jq -ce 'select(.schema == 1)' "$file" | tr -d '\r')" || usage
if [[ "$cmd" == show ]]; then printf '%s\n' "$state"; exit 0; fi
if [[ "$cmd" == fence ]]; then
  jq -cn --argjson requested "$5" --argjson current "$(jq -r '.attempt' <<<"$state")" \
    'if $requested == $current then {fence:"current",attempt:$requested}
     else {error:"stale_attempt",attempt:$requested,current:$current} end' | tr -d '\r'
  [[ "$5" == "$(jq -r '.attempt' <<<"$state" | tr -d '\r')" ]] && exit 0 || exit 5
fi
stage="$(jq -r '.stage' <<<"$state" | tr -d '\r')"
attempt="$(jq -r '.attempt' <<<"$state" | tr -d '\r')"
deadline="$(jq -r '.deadlineAt' <<<"$state" | tr -d '\r')"
[[ "$deadline" =~ ^[0-9]+$ ]] || usage
fallback=false; [[ "$stage" == fallback ]] && fallback=true
if [[ "$cmd" == check ]]; then
  if (( now >= deadline )); then decision fail "$stage" "$fallback" "$attempt" deadline stalled recovery_deadline_exceeded; exit 7; fi
  exit 0
fi
event="$5" action='' stop='' signal='' counter=''
auto_deny_until='null'
if [[ "$event" == invariant ]]; then
  action=fail stop=runtime_invariant
elif [[ "$event" == auto_deny ]]; then
  if [[ "$(jq -r '.lastEvent.event // empty' <<<"$state" | tr -d '\r')" == auto_deny \
    && "$(jq -r '.autoDenyUntil' <<<"$state" | tr -d '\r')" != null ]]; then
    auto_deny_until="$(jq -r '.autoDenyUntil' <<<"$state" | tr -d '\r')"
  else
    countdown="${7:-0}"
    auto_deny_until=$((now + 10#$countdown + CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS))
  fi
  if (( now < auto_deny_until && now < deadline )); then action=wait
  else action=fail stop=runtime_dialog signal=unknown_runtime_state; fi
elif (( now >= deadline )); then
  action=fail stop=stalled signal=recovery_deadline_exceeded
else
  case "$event" in
    stalled)
      if [[ "$stage" == fallback ]]; then action=fail stop=stalled signal=stall_budget_exceeded
      elif (( $(jq -r '.stallRestarts' <<<"$state") < CLAUDE_ISSUE_MAX_STALL_RESTARTS )); then action=restart counter=stallRestarts
      else action=fallback; fi ;;
    exhausted)
      if [[ "$stage" == fallback ]]; then action=fail stop=provider_exhausted
      else action=fallback; fi ;;
    no_fallback)
      previous="$(jq -r '.lastEvent.event // .lastEvent // empty' <<<"$state" | tr -d '\r')"
      if [[ "$previous" == stalled ]]; then action=fail stop=stalled signal=stall_budget_exceeded
      else action=fail stop=provider_exhausted; fi ;;
    transient)
      if (( $(jq -r '.transientRetries' <<<"$state") < CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES )); then action=restart counter=transientRetries
      else action=fail stop=runtime_failure signal=transient_retries_exhausted; fi ;;
    dialog)
      if (( $(jq -r '.safeContinues' <<<"$state") < CLAUDE_ISSUE_MAX_SAFE_CONTINUES )); then action=resume counter=safeContinues
      else action=fail stop=runtime_dialog signal=unknown_runtime_state; fi ;;
    unknown_state) action=fail stop=runtime_dialog signal=unknown_runtime_state ;;
  esac
fi
if [[ "$action" == fallback ]]; then stage=fallback fallback=true; fi
if [[ "$action" == restart || "$action" == fallback ]]; then attempt=$((attempt + 1)); fi
result="$(decision "$action" "$stage" "$fallback" "$attempt" "$event" "$stop" "$signal")"
state="$(jq -c --argjson result "$result" --arg event "$event" --argjson now "$now" --arg counter "$counter" --argjson autoDenyUntil "$auto_deny_until" \
  '.stage=$result.stage | .fallbackUsed=(.fallbackUsed or $result.useFallback) | .attempt=$result.attempt
   | if $counter != "" then .[$counter] += 1 else . end
   | if $event == "auto_deny" then .autoDenyUntil=$autoDenyUntil else . end
   | .lastEvent={event:$event,at:$now,decision:$result}
   | .events += [{event:$event,at:$now,decision:$result}]' <<<"$state" | tr -d '\r')"
if [[ "$event" == exhausted ]]; then
  open_circuit "$(jq -r '.role' <<<"$state" | tr -d '\r')"
fi
write "$state"
printf '%s\n' "$result"
[[ "$action" != fail ]] || exit 7
