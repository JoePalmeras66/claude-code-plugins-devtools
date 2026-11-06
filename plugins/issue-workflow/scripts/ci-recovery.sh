#!/usr/bin/env bash
# Deterministic, head-bound CI and review recovery. Remote evidence is data only.
set -euo pipefail

usage() { echo 'usage: ci-recovery.sh begin <issue> <pr> <head> | show <issue> | next <issue> --event <ci_success|ci_not_required|ci_pending|ci_failure|changes_requested|head_changed|transient|gate_pass|gate_blocked|fix_ready|fix_blocked|verified|pushed|base_drift|synced|sync_conflict|merged|merge_rejected> [--head <sha>] [--local-head <sha>] [--reviews <id,...>]' >&2; exit 64; }
error() { printf '{"error":"%s"}\n' "$1"; exit "$2"; }
command -v jq >/dev/null 2>&1 || usage
cmd="${1:-}" issue="${2:-}"
[[ "$issue" =~ ^[1-9][0-9]{0,8}$ ]] || usage
event='' head='' local_head='' reviews=''
case "$cmd" in
  begin) [[ $# -eq 4 && "$3" =~ ^[1-9][0-9]*$ && -n "$4" ]] || usage ;;
  show) [[ $# -eq 2 ]] || usage ;;
  next)
    shift 2
    while (( $# )); do
      (( $# >= 2 )) || usage
      case "$1" in
        --event) [[ -z "$event" ]] || usage; event="$2" ;;
        --head) [[ -z "$head" ]] || usage; head="$2" ;;
        --local-head) [[ -z "$local_head" ]] || usage; local_head="$2" ;;
        --reviews) [[ -z "$reviews" ]] || usage; reviews="$2" ;;
        *) usage ;;
      esac
      shift 2
    done
    [[ "$event" =~ ^(ci_success|ci_not_required|ci_pending|ci_failure|changes_requested|head_changed|transient|gate_pass|gate_blocked|fix_ready|fix_blocked|verified|pushed|base_drift|synced|sync_conflict|merged|merge_rejected)$ ]] || usage
    case "$event" in
      ci_success|ci_not_required|gate_pass|pushed|synced|merged) [[ -n "$head" ]] || error missing_input 3 ;;
      head_changed) [[ -n "$head" && -n "$local_head" ]] || error missing_input 3 ;;
      changes_requested) [[ "$reviews" =~ ^[0-9]+(,[0-9]+)*$ ]] || error missing_input 3 ;;
    esac
    ;;
  *) usage ;;
esac
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.sh
source "$script_dir/config.sh"
# shellcheck source=execution-ledger.sh
source "$script_dir/execution-ledger.sh"
for var in CLAUDE_ISSUE_MAX_CI_FIXES CLAUDE_ISSUE_MAX_CI_WAIT_ROUNDS CLAUDE_ISSUE_MAX_GH_RETRIES CLAUDE_ISSUE_MAX_HEAD_DRIFTS CLAUDE_ISSUE_MAX_BASE_SYNCS CLAUDE_ISSUE_MAX_MERGE_ATTEMPTS CLAUDE_ISSUE_CI_POLL_SECONDS; do
  case "$var" in
    CLAUDE_ISSUE_MAX_CI_FIXES|CLAUDE_ISSUE_MAX_GH_RETRIES) default=3 ;;
    CLAUDE_ISSUE_CI_POLL_SECONDS) default=30 ;;
    *) default=2 ;;
  esac
  value="${!var-$default}"
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || error invalid_configuration 4
  printf -v "$var" '%s' "$value"
done
root="$(git rev-parse --show-toplevel 2>/dev/null)" || usage
cd "$root"
dir=".claude/worktrees/workflow/issue-$issue/recovery"
file="$dir/ci-loop.json"
taxonomy_file="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/failure-taxonomy.json"
taxonomy="$(jq -ce 'select(.schema == 1 and (.stopReasons|type == "object"))' "$taxonomy_file" | tr -d '\r')" || usage
write() {
  mkdir -p "$dir"
  local temp
  temp="$(mktemp "$dir/.ci-loop.json.XXXXXX")"
  if ! printf '%s\n' "$1" >"$temp"; then rm -f "$temp"; exit 1; fi
  if ! mv -f "$temp" "$file"; then rm -f "$temp"; exit 1; fi
}
if [[ "$cmd" == begin ]]; then
  state="$(jq -cn --argjson pr "$3" --arg head "$4" \
    '{schema:1,pr:$pr,head:$head,greenHead:null,expect:"wait",fixes:0,fixRetries:0,waitRounds:0,transientRetries:0,headDrifts:0,baseSyncs:0,mergeAttempts:0,addressedReviews:[],events:[]}' | tr -d '\r')"
  write "$state"; printf '%s\n' "$state"; exit 0
fi
[[ -f "$file" ]] || error no_chain 3
state="$(jq -ce 'select(.schema == 1 and (.head|type == "string") and (.events|type == "array"))' "$file" | tr -d '\r')" || usage
if [[ "$cmd" == show ]]; then printf '%s\n' "$state"; exit 0; fi
expect="$(jq -r '.expect' <<<"$state")"
[[ "$expect" != terminal ]] || error invalid_transition 3
case "$event" in
  ci_success) [[ "$expect" == wait || "$expect" == gate ]] || error invalid_transition 3 ;;
  ci_not_required) [[ "$expect" == wait ]] && branch_policy_active || error invalid_transition 3 ;;
  ci_pending|ci_failure|head_changed) [[ "$expect" == wait || "$expect" == gate || "$expect" == merge ]] || error invalid_transition 3 ;;
  transient) [[ "$expect" == wait || "$expect" == gate || "$expect" == sync || "$expect" == merge ]] || error invalid_transition 3 ;;
  changes_requested|gate_blocked) [[ "$expect" == gate || "$expect" == merge ]] || error invalid_transition 3 ;;
  gate_pass) [[ "$expect" == gate ]] || error invalid_transition 3 ;;
  base_drift) [[ "$expect" == gate || "$expect" == merge ]] || error invalid_transition 3 ;;
  synced|sync_conflict) [[ "$expect" == sync ]] || error invalid_transition 3 ;;
  merged|merge_rejected) [[ "$expect" == merge ]] || error invalid_transition 3 ;;
  fix_ready|fix_blocked) [[ "$expect" == fix ]] || error invalid_transition 3 ;;
  verified) [[ "$expect" == verify ]] || error invalid_transition 3 ;;
  pushed) [[ "$expect" == prepare ]] || error invalid_transition 3 ;;
esac
bound="$(jq -r '.head' <<<"$state")"
green="$(jq -r '.greenHead // ""' <<<"$state")"
fixes="$(jq -r '.fixes' <<<"$state")"
retries="$(jq -r '.fixRetries' <<<"$state")"
rounds="$(jq -r '.waitRounds' <<<"$state")"
transients="$(jq -r '.transientRetries' <<<"$state")"
drifts="$(jq -r '.headDrifts' <<<"$state")"
base_syncs="$(jq -r '.baseSyncs // 0' <<<"$state")"
merge_attempts="$(jq -r '.mergeAttempts // 0' <<<"$state")"
action='' new_expect="$expect" new_head="$bound" new_green="$green" attempt=0 fallback=false backoff=0 evidence='' stop='' signal='' counter=''
review_json='[]'
if [[ -n "$reviews" ]]; then review_json="$(jq -cn --arg ids "$reviews" '$ids | split(",") | unique')"; fi

backoff_for() {
  local n="$1" value="$CLAUDE_ISSUE_CI_POLL_SECONDS"
  if (( value > 300 )); then value=300; fi
  while (( n > 1 && value < 300 )); do value=$((value * 2)); (( value > 300 )) && value=300; n=$((n - 1)); done
  backoff="$value"
}
if [[ -n "$head" && "$head" != "$bound" && "$event" != head_changed && "$event" != pushed && "$event" != synced ]]; then
  action=requery new_expect=wait new_green=''
else
  case "$event" in
    ci_success) action=gate new_expect=gate new_green="$head" ;;
    ci_not_required) action=gate new_expect=gate new_green="$head" ;;
    ci_pending)
      if (( rounds < CLAUDE_ISSUE_MAX_CI_WAIT_ROUNDS )); then
        action=wait new_expect=wait counter=waitRounds attempt=$((rounds + 1)); backoff_for "$attempt"
      else action=fail stop=ci_recovery_exhausted signal=wait_budget_exceeded; fi ;;
    ci_failure)
      if (( fixes < CLAUDE_ISSUE_MAX_CI_FIXES )); then
        action=fix new_expect=fix evidence=ci counter=fixes attempt=$((fixes + 1))
      else action=fail stop=ci_recovery_exhausted signal=ci_failure; fi ;;
    changes_requested)
      fresh="$(jq -cn --argjson ids "$review_json" --argjson state "$state" '$ids - $state.addressedReviews')"
      if [[ "$fresh" != '[]' ]]; then
        if (( fixes < CLAUDE_ISSUE_MAX_CI_FIXES )); then
          action=fix new_expect=fix evidence=review counter=fixes attempt=$((fixes + 1))
        else action=fail stop=ci_recovery_exhausted signal=review_changes; fi
      elif (( rounds < CLAUDE_ISSUE_MAX_CI_WAIT_ROUNDS )); then
        action=wait new_expect=wait counter=waitRounds attempt=$((rounds + 1)); backoff_for "$attempt"
      else action=fail stop=ci_recovery_exhausted signal=review_changes; fi ;;
    head_changed)
      if [[ "$head" == "$local_head" ]] && (( drifts < CLAUDE_ISSUE_MAX_HEAD_DRIFTS )); then
        action=wait new_expect=wait new_head="$head" new_green='' counter=headDrifts attempt=$((drifts + 1))
      else action=fail stop=ci_wait_failed signal=head_drift; fi ;;
    transient)
      if (( transients < CLAUDE_ISSUE_MAX_GH_RETRIES )); then
        if [[ "$expect" == merge ]]; then action=merge new_expect=merge
        else action=requery new_expect=wait; fi
        counter=transientRetries attempt=$((transients + 1)); backoff_for "$attempt"
      else action=fail stop=ci_recovery_exhausted signal=transient_retries_exhausted; fi ;;
    gate_pass)
      if [[ "$head" == "$bound" && "$green" == "$bound" ]]; then action=merge new_expect=merge
      else action=requery new_expect=wait new_green=''; fi ;;
    gate_blocked) action=fail stop=gate_failed ;;
    base_drift)
      if (( base_syncs < CLAUDE_ISSUE_MAX_BASE_SYNCS )); then
        action=sync new_expect=sync counter=baseSyncs attempt=$((base_syncs + 1))
      else action=fail stop=ci_recovery_exhausted signal=base_drift; fi ;;
    synced) action=verify new_expect=verify new_head="$head" new_green='' ;;
    sync_conflict) action=fail stop=gate_failed signal=merge_conflict ;;
    merged) action=close new_expect=terminal ;;
    merge_rejected)
      if (( merge_attempts < CLAUDE_ISSUE_MAX_MERGE_ATTEMPTS )); then
        action=requery new_expect=wait new_green='' counter=mergeAttempts attempt=$((merge_attempts + 1))
      else action=fail stop=merge_failed; fi ;;
    fix_ready) action=verify new_expect=verify ;;
    fix_blocked)
      if (( retries < 2 )); then
        action=fix counter=fixRetries attempt=$((retries + 1))
        (( retries == 1 )) && fallback=true
        evidence="$(jq -r '[.events[] | select(.decision.action == "fix" and .decision.evidenceKind != null) | .decision.evidenceKind] | last // ""' <<<"$state")"
      else action=fail stop=ci_recovery_exhausted; fi ;;
    verified) action=prepare new_expect=prepare ;;
    pushed)
      if [[ "$head" != "$bound" ]]; then
        action=wait new_expect=wait new_head="$head" new_green=''
      else action=fail stop=ci_recovery_exhausted signal=unknown_runtime_state; fi ;;
  esac
fi
[[ "$action" != fail && "$action" != close ]] || new_expect=terminal
result="$(jq -cn --arg action "$action" --arg head "$new_head" --argjson attempt "$attempt" \
  --argjson fallback "$fallback" --argjson backoff "$backoff" --arg evidence "$evidence" \
  --arg stop "$stop" --arg signal "$signal" --argjson tax "$taxonomy" \
  '{action:$action,head:$head,attempt:$attempt,useFallback:$fallback,backoffSeconds:$backoff,
    evidenceKind:(if $evidence=="" then null else $evidence end),
    stopReason:(if $stop=="" then null else $stop end),signal:(if $signal=="" then null else $signal end),
    class:(if $stop=="" then "AUTO_RECOVERABLE" else $tax.stopReasons[$stop] end)}' | tr -d '\r')"
state="$(jq -c --argjson result "$result" --arg event "$event" --arg expect "$new_expect" \
  --arg head "$new_head" --arg green "$new_green" --arg counter "$counter" --argjson reviews "$review_json" \
  '.expect=$expect | .head=$head | .greenHead=(if $green=="" then null else $green end)
   | if $counter!="" then .[$counter] = ((.[$counter] // 0) + 1) else . end
   | if $event=="pushed" and $result.action=="wait" then
       .waitRounds=0 | .transientRetries=0 | .fixRetries=0
       | .addressedReviews += ([.events[] | select(.event=="changes_requested" and .decision.action=="fix") | .reviews[]] | unique)
       | .addressedReviews |= unique
     elif $event=="head_changed" and $result.action=="wait" then
       .waitRounds=0 | .transientRetries=0
     else . end
   | .events += [{event:$event,reviews:$reviews,decision:$result}]' <<<"$state" | tr -d '\r')"
write "$state"
# Action gate: the event carried the bound head, a requery proves nothing.
if [[ ( "$event" == ci_success || "$event" == ci_not_required ) && "$action" == gate ]]; then
  ledger_hook "$issue" checkpoint ci_passed --pr "$(jq -r '.pr' <<<"$state" | tr -d '\r')" --head "$head"
fi
printf '%s\n' "$result"
[[ "$action" != fail ]] || exit 7
