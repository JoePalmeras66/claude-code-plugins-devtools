#!/usr/bin/env bash
# Deterministic, file-backed AUTO role recovery. Run from a git repository.
# begin <issue> <ctx> --role <role> resets recovery/<ctx>.json (schema 1) except
# for the fence generation of attempt-fence.sh, which it raises and never resets;
# next raises it on restart and fallback. Both mint under the fence lock before
# the chain is written, so that a bump and a publish serialize. The chain carries
# runId, generation and attemptId additively, and .progress
# {budgetSeconds,lastMaterialMono,fingerprints,spoolOffset,spoolPane}, renewed for
# every new attempt, .stalledAttempts and .lastStall. Budget and clock come from
# material-progress.sh; lastMaterialMono is monotonic seconds. spoolOffset is valid
# for spoolPane only: a role in another pane has its own spool, which check reads
# from 0.
# check <issue> <ctx> [--worktree p] [--pr n] is the only AUTO stall authority:
# the absolute deadline first (exit 7 with a stalled fail JSON, nothing written),
# then material progress. The probe runs before the fence lock, because gh can be
# slow; the chain is re-read and decided under it. A change moves lastMaterialMono
# and appends one ledger heartbeat with the first changed kind. A monotonic value
# below lastMaterialMono (reboot) rebases to now and reports no stall. At
# budgetSeconds without material progress it applies the `next --event stalled`
# decision, prints it and exits 8 on restart or fallback, 7 on fail. Otherwise it
# exits 0 silently. A chain without .progress only has the absolute deadline.
# Every attempt stalls once: a repeat, from check or from next --event stalled,
# replays .lastStall with replayed:true and changes nothing. That includes a check
# that saw an attempt which another process stalled while this one probed.
# next <issue> <ctx> --event stalled|exhausted|capacity_restored|transient|invariant|no_fallback|dialog|unknown_state|auto_deny|delegate_blocked [--attempt <n>] [--fresh for capacity_restored]
# --attempt names the attempt the caller acted on. A stale one replays on
# --event stalled and otherwise, or with nothing to replay, exits 5 {error:stale_attempt}.
# Without it next --event stalled needs no budget: it stalls the current attempt.
# fence <issue> <ctx> --attempt <n> checks the current attempt and leaves the
# chain untouched; a stale attempt appends one record to recovery/fence-rejects.jsonl.
# auto_deny optionally accepts --countdown <seconds> (0 to 99999; default 0).
# prints {action,stage,useFallback,attempt,reason,stopReason,signal,class},
# appends the event, and exits 0 for restart/fallback/resume/wait/pause or 7 for fail.
# Both next and the decision of check hold the fence lock from read to write.
# show <issue> <ctx> prints the chain. Missing chains exit 3 {error:no_chain};
# stale tokens on begin/next exit 5 {error:stale_attempt}; bad positive-integer knobs
# exit 4 {error:invalid_configuration}; an unreadable generations file exits 4
# {error:invalid_generations}; a fence lock timeout exits 6 {error:lock_timeout}
# with nothing written; material-progress.sh exits 4 on stderr; usage exits 64,
# and so does a failed runtime read, after a "runtime read failed: <step>" line.
# Knobs: CLAUDE_ISSUE_MAX_STALL_RESTARTS=1,
# CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES=2, CLAUDE_ISSUE_MAX_SAFE_CONTINUES=3,
# CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES=180,
# CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS=30,
# CLAUDE_ISSUE_FENCE_LOCK_SECONDS=30.
# Every knob must be positive.
# Times are UTC epoch seconds (date -u +%s). State writes use a same-dir
# temporary file and mv. Recovery class is read from failure-taxonomy.json.
set -euo pipefail

usage() { echo 'usage: role-recovery.sh begin <issue> <ctx> --role <role> | check <issue> <ctx> [--worktree <path>] [--pr <n>] | show <issue> <ctx> | fence <issue> <ctx> --attempt <n> | next <issue> <ctx> --event <event> [--attempt <n>] [--fresh for capacity_restored] [--countdown <seconds> for auto_deny]' >&2; exit 64; }
error() { printf '{"error":"%s"}\n' "$1"; exit "$2"; }
# A failed runtime read keeps the usage exit 64 but names its step on stderr
# first, so that it is attributable and never looks like bad arguments.
runtime_usage() { echo "role-recovery.sh: runtime read failed: $1" >&2; usage; }
# git can fail transiently under heavy parallel load with its stderr hidden; a
# second try separates that from a call outside a repository.
git_root() { git rev-parse --show-toplevel 2>/dev/null || { sleep 0.2; git rev-parse --show-toplevel 2>/dev/null; }; }
recovery_paths() { fence_paths "$issue" || { sleep 0.2; fence_paths "$issue"; } || runtime_usage 'fence paths'; }
command -v jq >/dev/null 2>&1 || usage
# shellcheck source=attempt-fence.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/attempt-fence.sh"
# shellcheck source=execution-ledger.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/execution-ledger.sh"
# shellcheck source=material-progress.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/material-progress.sh"
cmd="${1:-}" issue="${2:-}" ctx="${3:-}"
[[ "$issue" =~ ^[1-9][0-9]{0,8}$ && "$ctx" =~ ^[a-z][a-z0-9-]*$ ]] || usage
event='' countdown='' requested_attempt='' worktree='' pr='' fresh=false
case "$cmd" in
  begin) [[ $# -eq 5 && "$4" == --role && "$5" != '' ]] || usage ;;
  next)
    [[ "${4:-}" == --event && "${5:-}" =~ ^(stalled|exhausted|capacity_restored|transient|invariant|no_fallback|dialog|unknown_state|auto_deny|delegate_blocked)$ ]] || usage
    event="$5"
    set -- "${@:6}"
    while (( $# )); do
      if [[ "$1" == --fresh ]]; then
        [[ "$event" == capacity_restored && "$fresh" == false ]] || usage
        fresh=true; shift; continue
      fi
      (( $# >= 2 )) || usage
      case "$1" in
        --countdown) [[ "$event" == auto_deny && -z "$countdown" && "$2" =~ ^[0-9]{1,5}$ ]] || usage; countdown="$2" ;;
        --attempt) [[ -z "$requested_attempt" && "$2" =~ ^[1-9][0-9]*$ ]] || usage; requested_attempt="$2" ;;
        *) usage ;;
      esac
      shift 2
    done ;;
  check)
    set -- "${@:4}"
    while (( $# )); do
      (( $# >= 2 )) || usage
      case "$1" in
        --worktree) [[ -z "$worktree" && -n "$2" ]] || usage; worktree="$2" ;;
        --pr) [[ -z "$pr" && "$2" =~ ^[1-9][0-9]*$ ]] || usage; pr="$2" ;;
        *) usage ;;
      esac
      shift 2
    done ;;
  show) [[ $# -eq 3 ]] || usage ;;
  fence) [[ $# -eq 5 && "$4" == --attempt && "$5" =~ ^[1-9][0-9]*$ ]] || usage ;;
  *) usage ;;
esac
for var in CLAUDE_ISSUE_MAX_STALL_RESTARTS CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES CLAUDE_ISSUE_MAX_SAFE_CONTINUES CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS CLAUDE_ISSUE_FENCE_LOCK_SECONDS; do
  case "$var" in
    CLAUDE_ISSUE_MAX_STALL_RESTARTS) default=1 ;;
    CLAUDE_ISSUE_MAX_TRANSIENT_RETRIES) default=2 ;;
    CLAUDE_ISSUE_MAX_SAFE_CONTINUES) default=3 ;;
    CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS|CLAUDE_ISSUE_FENCE_LOCK_SECONDS) default=30 ;;
    *) default=180 ;;
  esac
  value="${!var-$default}"
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || error invalid_configuration 4
  printf -v "$var" '%s' "$value"
done
root="$(git_root)" || runtime_usage "git root"
cd "$root"
dir=".claude/worktrees/workflow/issue-$issue/recovery"
file="$dir/$ctx.json"
taxonomy_file="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/failure-taxonomy.json"
[[ -f "$taxonomy_file" ]] || runtime_usage taxonomy
taxonomy="$(jq -ce 'select(.schema == 1 and (.stopReasons | type == "object") and (.technicalSignals | type == "object"))' "$taxonomy_file" | tr -d '\r')" || runtime_usage taxonomy
now="$(date -u +%s)"
trap fence_lock_release EXIT
write() {
  mkdir -p "$dir"
  local temp
  temp="$(mktemp "$dir/.$ctx.json.XXXXXX")"
  if ! printf '%s\n' "$1" >"$temp"; then rm -f "$temp"; exit 1; fi
  if ! mv -f "$temp" "$file"; then rm -f "$temp"; exit 1; fi
}
# Raises the generation and keeps the fence lock; the caller releases it after
# writing the chain. Sets fence_identity.
mint_identity() {
  recovery_paths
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
  recovery_paths
  fence_lock_acquire || error lock_timeout 6
  fence_authorize "$token_ctx" "role-$cmd"
}
# Holds the fence lock for a read that decides; the caller writes and releases.
lock_chain() {
  recovery_paths
  [[ -n "$FENCE_LOCK_HELD" ]] || fence_lock_acquire || error lock_timeout 6
}
read_chain() { state="$(jq -ce 'select(.schema == 1)' "$file" | tr -d '\r')" || runtime_usage chain; }
read_position() {
  stage="$(jq -r '.stage' <<<"$state" | tr -d '\r')"
  attempt="$(jq -r '.attempt' <<<"$state" | tr -d '\r')"
  deadline="$(jq -r '.deadlineAt' <<<"$state" | tr -d '\r')"
  [[ "$deadline" =~ ^[0-9]+$ ]] || runtime_usage "chain deadline"
  fallback=false
  if [[ "$stage" == fallback ]]; then fallback=true; fi
}
# fence_paths must have run.
current_pane() {
  jq -r '.agentPaneId // empty' "$FENCE_WORKFLOW/herdr/$ctx.json" 2>/dev/null | tr -d '\r' || true
}
# Sets progress_state, the .progress of a new attempt. Runs before any mint, so
# that a refusal of the library leaves generation and chain untouched.
fresh_progress() {
  local budget mono pane offset=0 spool
  budget="$(progress_budget "$1")" || exit "$?"
  mono="$(progress_now)" || exit "$?"
  recovery_paths
  pane="$(current_pane)"
  if [[ -n "$pane" ]]; then
    spool="$FENCE_ROOT/.claude/worktrees/workflow/progress/$(progress_sanitize_pane "$pane").spool"
    if [[ -f "$spool" ]]; then offset="$(wc -c <"$spool" | tr -d ' ')"; fi
  fi
  progress_state="$(jq -cn --argjson budget "$budget" --argjson mono "$mono" --argjson offset "$offset" --arg pane "$pane" \
    '{budgetSeconds:$budget,lastMaterialMono:$mono,fingerprints:{},spoolOffset:$offset,
      spoolPane:(if $pane == "" then null else $pane end)}' | tr -d '\r')"
}
# A restart replaces the pane after the mint, so the offset of the old pane does
# not fit the spool of the new one. Runs before the probe, which reads the chain.
rebind_spool() {
  local pane
  recovery_paths
  pane="$(current_pane)"
  [[ -n "$pane" && "$pane" != "$(jq -r '.progress.spoolPane // empty' <<<"$state" | tr -d '\r')" ]] || return 0
  authorize_mutation
  lock_chain
  read_chain
  if [[ "$(jq -r '.generation' <<<"$state" | tr -d '\r')" == "$seen_generation" ]]; then
    state="$(jq -c --arg pane "$pane" '.progress.spoolOffset=0 | .progress.spoolPane=$pane' <<<"$state" | tr -d '\r')"
    write "$state"
  fi
  fence_lock_release
}
attempt_stalled() {
  jq -e --argjson attempt "$1" '.lastStall != null and any(.stalledAttempts[]?; . == $attempt)' <<<"$state" >/dev/null
}
# Prints the decision of the attempt's stall again; nothing is written.
replay_stall() {
  local result
  result="$(jq -c '.lastStall + {replayed:true}' <<<"$state" | tr -d '\r')"
  printf '%s\n' "$result"
  [[ "$(jq -r '.action' <<<"$result" | tr -d '\r')" != fail ]] || exit 7
  [[ "$cmd" != check ]] || exit 8
  exit 0
}
# Under the fence lock, on the re-read chain. Returns only for a stall, with the
# new fingerprints in state and event=stalled; every other outcome exits here.
decide_progress() {
  local changed kind='' mono last budget old saved
  [[ "$(jq -r '.paused != null' <<<"$state" | tr -d '\r')" == false ]] || exit 0
  if attempt_stalled "$seen_attempt"; then replay_stall; fi
  [[ "$(jq -r '.generation' <<<"$state" | tr -d '\r')" == "$seen_generation" ]] || exit 0
  mono="$(progress_now)" || exit "$?"
  last="$(jq -r '.progress.lastMaterialMono' <<<"$state" | tr -d '\r')"
  budget="$(jq -r '.progress.budgetSeconds' <<<"$state" | tr -d '\r')"
  [[ "$last" =~ ^[0-9]+$ && "$budget" =~ ^[0-9]+$ ]] || runtime_usage "chain progress"
  old="$(jq -r '.progress.fingerprints | to_entries[] | "\(.key) \(.value)"' <<<"$state" | tr -d '\r')"
  changed="$(progress_diff "$old" "$probed")"
  kind="${changed%%$'\n'*}"
  if [[ -n "$kind" ]] || (( mono < last )); then last="$mono"; fi
  saved="$state"
  state="$(jq -c --argjson last "$last" --arg probed "$probed" \
    '.progress.lastMaterialMono=$last
     | .progress.fingerprints=($probed | split("\n") | map(select(. != "") | split(" ") | {key:.[0],value:.[1]}) | from_entries)' \
    <<<"$state" | tr -d '\r')"
  if (( mono - last >= budget )); then event=stalled; return 0; fi
  [[ "$state" == "$saved" ]] || write "$state"
  fence_lock_release
  if [[ -n "$kind" ]]; then
    CLAUDE_ISSUE_ATTEMPT_FENCE='' ledger_hook "$issue" heartbeat --ctx "$ctx" \
      --attempt-id "$(jq -r '.attemptId' <<<"$state" | tr -d '\r')" --generation "$seen_generation" \
      --kind "$kind" --stall-deadline "$((now + budget))"
  fi
  exit 0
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
# <state> is the ledger state to set, empty to keep it. A set state starts an
# attempt, so it also sets the stall deadline: wall-clock now + budget as epoch
# seconds, which execution-ledger.sh stores as ISO UTC. It is display only.
ledger_transition() {
  local arg args=(--ctx "$ctx") phase='' budget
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
  if [[ -n "$1" ]]; then
    budget="$(jq -r '.progress.budgetSeconds' <<<"$state" | tr -d '\r')"
    args+=(--state "$1" --stall-deadline "$((now + budget))")
  fi
  while IFS= read -r arg; do args+=("$arg"); done < <(jq -r '
    ["--role",.role],["--attempt-id",.attemptId],["--generation",.generation],
    ["--profile-stage",.stage],["--use-fallback",(.fallbackUsed // false)]
    | select(.[1] != null) | .[]' <<<"$state" | tr -d '\r')
  CLAUDE_ISSUE_ATTEMPT_FENCE='' ledger_hook "$issue" transition "${args[@]}"
}
if [[ "$cmd" == begin ]]; then
  authorize_mutation
  fresh_progress "$5"
  mint_identity "$5"
  state="$(jq -cn --arg role "$5" --arg ctx "$ctx" --argjson now "$now" \
    --argjson minutes "$CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES" --argjson identity "$fence_identity" --argjson progress "$progress_state" \
    '{schema:1,role:$role,ctx:$ctx,startedAt:$now,deadlineAt:($now+$minutes*60),
      stage:"primary",attempt:1,
      stallRestarts:0,transientRetries:0,safeContinues:0,delegateRetries:0,fallbackUsed:false,
      autoDenyUntil:null,lastEvent:null,events:[],stalledAttempts:[],lastStall:null,progress:$progress} + $identity' | tr -d '\r')"
  write "$state"
  fence_lock_release
  ledger_transition running
  jq -c '. + {useFallback:.fallbackUsed}' <<<"$state" | tr -d '\r'
  exit 0
fi
[[ "$cmd" != next ]] || authorize_mutation
[[ -f "$file" ]] || error no_chain 3
[[ "$cmd" != next ]] || lock_chain
read_chain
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
read_position
if [[ "$cmd" == check ]]; then
  jq -e '.paused != null' <<<"$state" >/dev/null && exit 0
  if (( now >= deadline )); then decision fail "$stage" "$fallback" "$attempt" deadline stalled recovery_deadline_exceeded; exit 7; fi
  jq -e '.progress | type == "object"' <<<"$state" >/dev/null || exit 0
  seen_attempt="$attempt"
  seen_generation="$(jq -r '.generation' <<<"$state" | tr -d '\r')"
  rebind_spool
  probe_args=()
  if [[ -n "$worktree" ]]; then probe_args+=(--worktree "$worktree"); fi
  if [[ -n "$pr" ]]; then probe_args+=(--pr "$pr"); fi
  probed="$(progress_probe "$issue" "$ctx" "$seen_generation" ${probe_args[@]+"${probe_args[@]}"})" || exit "$?"
  authorize_mutation
  lock_chain
  [[ -f "$file" ]] || error no_chain 3
  read_chain
  read_position
  decide_progress
fi
if [[ "$event" == capacity_restored ]]; then
  jq -e '.paused != null' <<<"$state" >/dev/null || error not_paused 5
elif jq -e '.paused != null' <<<"$state" >/dev/null; then
  if [[ "$event" == exhausted ]]; then
    result="$(jq -c '.lastEvent.decision + {replayed:true}' <<<"$state" | tr -d '\r')"
    printf '%s\n' "$result"
    exit 0
  fi
  error paused 5
fi
if [[ -n "$requested_attempt" && "$requested_attempt" != "$attempt" ]]; then
  if [[ "$event" == stalled ]] && jq -e '.lastStall != null' <<<"$state" >/dev/null; then replay_stall; fi
  error stale_attempt 5
elif [[ "$event" == stalled ]] && attempt_stalled "$attempt"; then
  replay_stall
fi
if [[ "$event" == exhausted ]]; then
  result="$(decision pause "$stage" "$fallback" "$attempt" exhausted '' '')"
  state="$(jq -c --argjson result "$result" --argjson now "$now" \
    '.paused={at:$now,attempt:.attempt} | .pauseCycles=((.pauseCycles // 0)+1)
     | .lastEvent={event:"exhausted",at:$now,decision:$result}
     | .events += [{event:"exhausted",at:$now,decision:$result}]' <<<"$state" | tr -d '\r')"
  write "$state"
  fence_lock_release
  ledger_transition paused
  printf '%s\n' "$result"
  exit 0
fi
if [[ "$event" == capacity_restored ]]; then
  paused_at="$(jq -r '.paused.at' <<<"$state" | tr -d '\r')"
  [[ "$paused_at" =~ ^[0-9]+$ ]] || runtime_usage 'chain pause'
  duration=$((now - paused_at))
  (( duration >= 0 )) || duration=0
  action=resume
  fence_identity='{}'
  if [[ "$fresh" == true ]]; then
    action=restart
    role="$(jq -r '.role' <<<"$state" | tr -d '\r')"
    fresh_progress "$role"
    attempt=$((attempt + 1))
    mint_identity "$role"
    fence_identity="$(jq -c --argjson progress "$progress_state" '. + {progress:$progress}' <<<"$fence_identity" | tr -d '\r')"
  else
    role="$(jq -r '.role' <<<"$state" | tr -d '\r')"
    fresh_progress "$role"
    fence_identity="$(jq -cn --argjson progress "$progress_state" '{progress:$progress}' | tr -d '\r')"
  fi
  result="$(decision "$action" "$stage" "$fallback" "$attempt" capacity_restored '' '')"
  state="$(jq -c --argjson result "$result" --argjson now "$now" --argjson duration "$duration" --argjson identity "$fence_identity" \
    '. + $identity | .deadlineAt += $duration | .paused=null | .lastResume={at:$now}
     | .attempt=$result.attempt
     | .lastEvent={event:"capacity_restored",at:$now,decision:$result}
     | .events += [{event:"capacity_restored",at:$now,decision:$result}]' <<<"$state" | tr -d '\r')"
  write "$state"
  fence_lock_release
  ledger_transition running
  printf '%s\n' "$result"
  exit 0
fi
action='' stop='' signal='' counter=''
stalled_attempt="$attempt"
stalled_attempt_id="$(jq -r '.attemptId // empty' <<<"$state" | tr -d '\r')"
stalled_generation="$(jq -r '.generation // empty' <<<"$state" | tr -d '\r')"
auto_deny_until='null'
if [[ "$event" == invariant ]]; then
  action=fail stop=runtime_invariant
elif [[ "$event" == auto_deny ]]; then
  if [[ "$(jq -r '.lastEvent.event // empty' <<<"$state" | tr -d '\r')" == auto_deny \
    && "$(jq -r '.autoDenyUntil' <<<"$state" | tr -d '\r')" != null ]]; then
    auto_deny_until="$(jq -r '.autoDenyUntil' <<<"$state" | tr -d '\r')"
  else
    auto_deny_until=$((now + 10#${countdown:-0} + CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS))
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
    no_fallback)
      previous="$(jq -r '.lastEvent.event // .lastEvent // empty' <<<"$state" | tr -d '\r')"
      if [[ "$previous" == stalled ]]; then action=fail stop=stalled signal=stall_budget_exceeded
      elif [[ "$previous" == delegate_blocked ]]; then action=fail stop=implementation_blocked
      else action=fail stop=runtime_invariant; fi ;;
    delegate_blocked)
      # One fresh restart, then the fallback profile, then implementation_blocked.
      if [[ "$stage" == fallback ]]; then action=fail stop=implementation_blocked
      elif (( $(jq -r '.delegateRetries // 0' <<<"$state" | tr -d '\r') < 1 )); then action=restart counter=delegateRetries
      else action=fallback; fi ;;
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
  role="$(jq -r '.role' <<<"$state" | tr -d '\r')"
  fresh_progress "$role"
  attempt=$((attempt + 1))
  mint_identity "$role"
  fence_identity="$(jq -c --argjson progress "$progress_state" '. + {progress:$progress}' <<<"$fence_identity" | tr -d '\r')"
fi
result="$(decision "$action" "$stage" "$fallback" "$attempt" "$event" "$stop" "$signal")"
state="$(jq -c --argjson result "$result" --arg event "$event" --argjson now "$now" --arg counter "$counter" --argjson autoDenyUntil "$auto_deny_until" --argjson identity "$fence_identity" --argjson stalled "$stalled_attempt" \
  '. + $identity | .stage=$result.stage | .fallbackUsed=(.fallbackUsed or $result.useFallback) | .attempt=$result.attempt
   | if $counter != "" then .[$counter] = ((.[$counter] // 0) + 1) else . end
   | if $event == "auto_deny" then .autoDenyUntil=$autoDenyUntil else . end
   | if $event == "stalled" then .stalledAttempts=((.stalledAttempts // []) + [$stalled]) | .lastStall=$result else . end
   | .lastEvent={event:$event,at:$now,decision:$result}
   | .events += [{event:$event,at:$now,decision:$result}]' <<<"$state" | tr -d '\r')"
write "$state"
fence_lock_release
if [[ "$event" == stalled ]]; then
  CLAUDE_ISSUE_ATTEMPT_FENCE='' ledger_hook "$issue" stalled --ctx "$ctx" \
    --attempt-id "$stalled_attempt_id" --generation "$stalled_generation"
fi
case "$action" in
  restart|fallback) ledger_transition recovering ;;
  *) ledger_transition '' ;;
esac
printf '%s\n' "$result"
[[ "$action" != fail ]] || exit 7
[[ "$cmd" != check ]] || exit 8
