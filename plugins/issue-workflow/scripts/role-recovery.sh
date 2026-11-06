#!/usr/bin/env bash
# Deterministic, file-backed AUTO role recovery. Run from a git repository.
# begin <issue> <ctx> --role <role> resets recovery/<ctx>.json (schema 1) except
# for the fence generation of attempt-fence.sh, which it raises and never resets;
# next raises it on restart and fallback. Both mint under the fence lock before
# the chain is written, so that a bump and a publish serialize. The chain carries
# runId, generation and attemptId additively.
# check <issue> <ctx> exits 0 before the deadline, or 7 with a stalled fail JSON.
# next <issue> <ctx> --event stalled|exhausted|transient|invariant|no_fallback|dialog|unknown_state|auto_deny
# fence <issue> <ctx> --attempt <n> checks the current attempt and leaves the
# chain untouched; a stale attempt appends one record to recovery/fence-rejects.jsonl.
# auto_deny optionally accepts --countdown <seconds> (0 to 99999; default 0).
# prints {action,stage,useFallback,attempt,reason,stopReason,signal,class},
# appends the event, and exits 0 for restart/fallback/resume/wait or 7 for fail.
# show <issue> <ctx> prints the chain. Missing chains exit 3 {error:no_chain};
# stale tokens on begin/next exit 5 {error:stale_attempt}; bad positive-integer knobs
# exit 4 {error:invalid_configuration}; an unreadable generations file exits 4
# {error:invalid_generations}; a fence lock timeout exits 6 {error:lock_timeout}
# with nothing written; usage exits 64.
# Knobs: CLAUDE_ISSUE_MAX_STALL_RESTARTS=1,
# CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES=2, CLAUDE_ISSUE_MAX_SAFE_CONTINUES=3,
# CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES=180,
# CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS=30,
# CLAUDE_ISSUE_CIRCUIT_OPEN_MINUTES=30, CLAUDE_ISSUE_FENCE_LOCK_SECONDS=30.
# Every knob must be positive.
# Times are UTC epoch seconds (date -u +%s). State writes use a same-dir
# temporary file and mv. Recovery class is read from failure-taxonomy.json.
set -euo pipefail

usage() { echo 'usage: role-recovery.sh begin <issue> <ctx> --role <role> | check|show <issue> <ctx> | fence <issue> <ctx> --attempt <n> | next <issue> <ctx> --event <event> [--countdown <seconds> for auto_deny]' >&2; exit 64; }
error() { printf '{"error":"%s"}\n' "$1"; exit "$2"; }
command -v jq >/dev/null 2>&1 || usage
# shellcheck source=attempt-fence.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/attempt-fence.sh"
# shellcheck source=execution-ledger.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/execution-ledger.sh"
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
for var in CLAUDE_ISSUE_MAX_STALL_RESTARTS CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES CLAUDE_ISSUE_MAX_SAFE_CONTINUES CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS CLAUDE_ISSUE_CIRCUIT_OPEN_MINUTES CLAUDE_ISSUE_FENCE_LOCK_SECONDS; do
  case "$var" in
    CLAUDE_ISSUE_MAX_STALL_RESTARTS) default=1 ;;
    CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES) default=2 ;;
    CLAUDE_ISSUE_MAX_SAFE_CONTINUES) default=3 ;;
    CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS|CLAUDE_ISSUE_FENCE_LOCK_SECONDS) default=30 ;;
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
trap fence_lock_release EXIT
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
# Raises the generation and keeps the fence lock; the caller releases it after
# writing the chain. Sets fence_identity.
mint_identity() {
  fence_paths "$issue" || usage
  [[ -n "$FENCE_LOCK_HELD" ]] || fence_lock_acquire || error lock_timeout 6
  fence_mint_locked "$ctx" "$1" || error invalid_generations 4
  fence_identity="$(fence_jq -cn --arg runId "$FENCE_RUN_ID" --argjson generation "$FENCE_GENERATION" \
    --arg attemptId "$FENCE_ATTEMPT_ID" '{runId:$runId,generation:$generation,attemptId:$attemptId}')"
}
# A token authorizes its own context. Keep the lock through the state write so
# another process cannot mint between authorization and persistence.
authorize_mutation() {
  local token="${CLAUDE_ISSUE_ATTEMPT_FENCE:-}" token_ctx
  [[ -n "$token" ]] || return 0
  token_ctx="${token%%:*}"
  fence_parse_token "$token" "$token_ctx" || fence_usage
  fence_paths "$issue" || usage
  fence_lock_acquire || error lock_timeout 6
  fence_authorize "$token_ctx" "role-$cmd"
}
decision() {
  jq -cn --arg action "$1" --arg stage "$2" --argjson fallback "$3" --argjson attempt "$4" \
    --arg reason "$5" --arg stop "$6" --arg signal "$7" --argjson tax "$taxonomy" \
    '{action:$action,stage:$stage,useFallback:$fallback,attempt:$attempt,reason:$reason,
      stopReason:(if $stop == "" then null else $stop end),signal:(if $signal == "" then null else $signal end),
      class:(if $stop != "" then $tax.stopReasons[$stop] elif $signal != "" then $tax.technicalSignals[$signal]
        elif $reason == "stalled" then $tax.stopReasons.stalled else "AUTO_RECOVERABLE" end)}' | tr -d '\r'
}
# One ledger transition per begin or next, after fence_lock_release, so no
# nested lock order exists. The mutation is already authorized and a mint may
# just have superseded the token of the caller, so the hook runs without it.
# <state> is the ledger state to set, empty to keep it. deadlineAt goes in as
# epoch seconds; execution-ledger.sh stores it as ISO UTC.
ledger_transition() {
  local arg args=(--ctx "$ctx") phase=''
  case "$ctx" in
    role-plan) phase=planning ;;
    role-wpp) phase=packagePlanning ;;
    single|wp-*) phase=implementation ;;
    role-merge) phase=integration ;;
    role-verify) phase=acceptanceVerification ;;
    role-fix) phase=fix ;;
    role-close) phase=close ;;
  esac
  if [[ -n "$phase" ]]; then args+=(--phase "$phase"); fi
  if [[ -n "$1" ]]; then args+=(--state "$1"); fi
  while IFS= read -r arg; do args+=("$arg"); done < <(jq -r '
    ["--role",.role],["--attempt-id",.attemptId],["--generation",.generation],
    ["--stall-deadline",.deadlineAt],["--profile-stage",.stage],["--use-fallback",(.fallbackUsed // false)]
    | select(.[1] != null) | .[]' <<<"$state" | tr -d '\r')
  CLAUDE_ISSUE_ATTEMPT_FENCE='' ledger_hook "$issue" transition "${args[@]}"
}
if [[ "$cmd" == begin ]]; then
  authorize_mutation
  circuits="$(read_circuits)" || usage
  circuit=CLOSED
  if jq -e --arg role "$5" --argjson now "$now" \
    '.roles[$role] | .state == "OPEN" and (.until | type == "number" and . > $now)' <<<"$circuits" >/dev/null; then
    circuit=OPEN
  fi
  mint_identity "$5"
  state="$(jq -cn --arg role "$5" --arg ctx "$ctx" --arg circuit "$circuit" --argjson now "$now" \
    --argjson minutes "$CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES" --argjson identity "$fence_identity" \
    '{schema:1,role:$role,ctx:$ctx,startedAt:$now,deadlineAt:($now+$minutes*60),
      stage:(if $circuit == "OPEN" then "fallback" else "primary" end),attempt:1,circuit:$circuit,
      stallRestarts:0,transientRetries:0,safeContinues:0,fallbackUsed:($circuit == "OPEN"),
      autoDenyUntil:null,lastEvent:null,events:[]} + $identity' | tr -d '\r')"
  write "$state"
  fence_lock_release
  ledger_transition running
  jq -c '. + {useFallback:.fallbackUsed}' <<<"$state" | tr -d '\r'
  exit 0
fi
[[ "$cmd" != next ]] || authorize_mutation
[[ -f "$file" ]] || error no_chain 3
state="$(jq -ce 'select(.schema == 1)' "$file" | tr -d '\r')" || usage
if [[ "$cmd" == show ]]; then printf '%s\n' "$state"; exit 0; fi
if [[ "$cmd" == fence ]]; then
  jq -cn --argjson requested "$5" --argjson current "$(jq -r '.attempt' <<<"$state")" \
    'if $requested == $current then {fence:"current",attempt:$requested}
     else {error:"stale_attempt",attempt:$requested,current:$current} end' | tr -d '\r'
  [[ "$5" == "$(jq -r '.attempt' <<<"$state" | tr -d '\r')" ]] && exit 0
  # The audit record never changes the exit code; a lock timeout does not lose it.
  fence_paths "$issue" || exit 5
  fence_lock_acquire || true
  fence_append_reject "$ctx" "$(jq -r '.role' <<<"$state" | tr -d '\r')" fence-attempt "$5" \
    "$(jq -r '.attempt' <<<"$state" | tr -d '\r')" || true
  exit 5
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
fence_identity='{}'
if [[ "$action" == restart || "$action" == fallback ]]; then
  attempt=$((attempt + 1))
  mint_identity "$(jq -r '.role' <<<"$state" | tr -d '\r')"
fi
result="$(decision "$action" "$stage" "$fallback" "$attempt" "$event" "$stop" "$signal")"
state="$(jq -c --argjson result "$result" --arg event "$event" --argjson now "$now" --arg counter "$counter" --argjson autoDenyUntil "$auto_deny_until" --argjson identity "$fence_identity" \
  '. + $identity | .stage=$result.stage | .fallbackUsed=(.fallbackUsed or $result.useFallback) | .attempt=$result.attempt
   | if $counter != "" then .[$counter] += 1 else . end
   | if $event == "auto_deny" then .autoDenyUntil=$autoDenyUntil else . end
   | .lastEvent={event:$event,at:$now,decision:$result}
   | .events += [{event:$event,at:$now,decision:$result}]' <<<"$state" | tr -d '\r')"
if [[ "$event" == exhausted ]]; then
  open_circuit "$(jq -r '.role' <<<"$state" | tr -d '\r')"
fi
write "$state"
fence_lock_release
case "$action" in
  restart|fallback) ledger_transition recovering ;;
  *) ledger_transition '' ;;
esac
printf '%s\n' "$result"
[[ "$action" != fail ]] || exit 7
