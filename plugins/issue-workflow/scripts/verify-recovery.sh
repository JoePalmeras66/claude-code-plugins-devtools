#!/usr/bin/env bash
# Deterministic acceptance verification recovery. Run from a git repository.
# begin <issue> resets recovery/verify-loop.json (schema 1); show <issue> prints it.
# next <issue> --event pass|fail|no_verdict|blocked|dev_server_failed|fix_ready|fix_blocked|replan_ready|replan_blocked
#   [--criteria <passed>/<failed>/<blocked>] [--blocker-type <type>]
#   [--criterion AC-<number>] [--reason <code>]
# prints {action,attempt,useFallback,replan,criterion,reason,stopReason,signal,class}.
# Exit 0 for an action, completion or escalation; 7 for fail; 3 for missing
# input, missing chain or invalid transition; 4 for invalid knobs; 5 for a
# stale attempt; 6 for a fence lock timeout; 64 for usage.
# Knobs (positive integers): CLAUDE_ISSUE_MAX_FIX_ATTEMPTS=5,
# CLAUDE_ISSUE_MAX_VERIFIER_RETRIES=2, CLAUDE_ISSUE_MAX_ENV_RECOVERIES=2,
# CLAUDE_ISSUE_MAX_FIX_REPLANS=1. Writes use same-directory mktemp and mv.
set -euo pipefail

usage() { echo 'usage: verify-recovery.sh begin|show <issue> | next <issue> --event <event> [--criteria p/f/b] [--blocker-type type] [--criterion AC-n] [--reason code]' >&2; exit 64; }
error() { printf '{"error":"%s"}\n' "$1"; exit "$2"; }
command -v jq >/dev/null 2>&1 || usage
# shellcheck source=attempt-fence.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/attempt-fence.sh"
# shellcheck source=execution-ledger.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/execution-ledger.sh"
cmd="${1:-}" issue="${2:-}"
[[ "$issue" =~ ^[1-9][0-9]{0,8}$ ]] || usage
case "$cmd" in
  begin|show) [[ $# -eq 2 ]] || usage ;;
  next) [[ $# -ge 4 ]] || usage ;;
  *) usage ;;
esac
event='' criteria='' blocker_type='' criterion='' reason=''
if [[ "$cmd" == next ]]; then
  shift 2
  while (( $# )); do
    (( $# >= 2 )) || usage
    case "$1" in
      --event) [[ -z "$event" ]] || usage; event="$2" ;;
      --criteria) [[ -z "$criteria" ]] || usage; criteria="$2" ;;
      --blocker-type) [[ -z "$blocker_type" ]] || usage; blocker_type="$2" ;;
      --criterion) [[ -z "$criterion" ]] || usage; criterion="$2" ;;
      --reason) [[ -z "$reason" ]] || usage; reason="$2" ;;
      *) usage ;;
    esac
    shift 2
  done
  [[ "$event" =~ ^(pass|fail|no_verdict|blocked|dev_server_failed|fix_ready|fix_blocked|replan_ready|replan_blocked)$ ]] || usage
fi
for var in CLAUDE_ISSUE_MAX_FIX_ATTEMPTS CLAUDE_ISSUE_MAX_VERIFIER_RETRIES CLAUDE_ISSUE_MAX_ENV_RECOVERIES CLAUDE_ISSUE_MAX_FIX_REPLANS; do
  case "$var" in
    CLAUDE_ISSUE_MAX_FIX_ATTEMPTS) default=5 ;;
    CLAUDE_ISSUE_MAX_VERIFIER_RETRIES|CLAUDE_ISSUE_MAX_ENV_RECOVERIES) default=2 ;;
    *) default=1 ;;
  esac
  value="${!var-$default}"
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || error invalid_configuration 4
  printf -v "$var" '%s' "$value"
done
root="$(git rev-parse --show-toplevel 2>/dev/null)" || usage
cd "$root"
workflow_dir=".claude/worktrees/workflow/issue-$issue"
dir="$workflow_dir/recovery"
file="$dir/verify-loop.json"
issue_file="$workflow_dir/issue.json"
matrix_file="$workflow_dir/plan/acceptance-matrix.md"
taxonomy_file="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/failure-taxonomy.json"
[[ -f "$taxonomy_file" ]] || usage
taxonomy="$(jq -ce 'select(.schema == 1 and (.stopReasons|type == "object") and (.technicalSignals|type == "object") and (.unfulfillableReasons|type == "array"))' "$taxonomy_file" | tr -d '\r')" || usage
trap fence_lock_release EXIT

authorize_mutation() {
  local token="${CLAUDE_ISSUE_ATTEMPT_FENCE:-}" token_ctx
  [[ -n "$token" ]] || return 0
  token_ctx="${token%%:*}"
  fence_parse_token "$token" "$token_ctx" || fence_usage
  fence_lock_seconds_valid || error invalid_configuration 4
  fence_paths "$issue" || fence_usage
  fence_lock_acquire || error lock_timeout 6
  fence_authorize "$token_ctx" "verify-$cmd"
}

write() {
  mkdir -p "$dir"
  local temp
  temp="$(mktemp "$dir/.verify-loop.json.XXXXXX")"
  if ! printf '%s\n' "$1" >"$temp"; then rm -f "$temp"; exit 1; fi
  if ! mv -f "$temp" "$file"; then rm -f "$temp"; exit 1; fi
}
issue_body() { jq -er '.body | strings' "$issue_file" 2>/dev/null | tr -d '\r'; }
criteria_count() {
  issue_body | awk '
    BEGIN { found=0; active=0; count=0 }
    tolower($0) ~ /^#{2,3} +(akzeptanzkriterien|acceptance criteria)[[:space:]]*$/ { if (!found) { found=1; active=1; next } }
    active && /^#{1,3} / { active=0 }
    # Count - [ ] … / - [x] …, - AC-<n>…, and - [ ] AC-<n>… once each.
    # workflow-summary.sh unfulfillable must use the same rule.
    active && /^[[:space:]]*[-*] (\[[ xX]\] |AC-[0-9]+)/ { count++ }
    END { if (found && count > 0) print count; else exit 1 }
  ' | tr -d '\r'
}
digest() {
  [[ -f "$issue_file" && -f "$matrix_file" ]] || return 1
  local hash_cmd
  if command -v sha256sum >/dev/null 2>&1; then hash_cmd=sha256sum
  elif command -v shasum >/dev/null 2>&1; then hash_cmd=shasum
  else return 1; fi
  {
    issue_body | awk '
      tolower($0) ~ /^#{2,3} +(akzeptanzkriterien|acceptance criteria|tests \/ verifikation|tests \/ verification)[[:space:]]*$/ { active=1; print; next }
      active && /^#{1,3} / { active=0 }
      active { print }
    '
    tr -d '\r' <"$matrix_file"
  } | if [[ "$hash_cmd" == shasum ]]; then shasum -a 256; else sha256sum; fi | awk '{print $1}' | tr -d '\r'
}
decision() {
  jq -cn --arg action "$action" --argjson attempt "$attempt" --argjson fallback "$fallback" \
    --argjson replan "$replan" --arg criterion "$decision_criterion" --arg reason "$decision_reason" \
    --arg stop "$stop" --arg signal "$signal" --argjson tax "$taxonomy" \
    '{action:$action,attempt:$attempt,useFallback:$fallback,replan:$replan,
      criterion:(if $criterion=="" then null else $criterion end),
      reason:(if $reason=="" then null else $reason end),
      stopReason:(if $stop=="" then null else $stop end),
      signal:(if $signal=="" then null else $signal end),
      class:(if $action=="escalate" then "ACCEPTANCE_UNFULFILLABLE"
        elif $stop!="" then $tax.stopReasons[$stop]
        else "AUTO_RECOVERABLE" end)}' | tr -d '\r'
}
# Best effort after the state write, outside the fence lock. A pass that was
# not accepted is recorded as FAIL; a verdict is never promoted here.
ledger_record_decision() {
  local verdict=FAIL auto_head
  case "$event" in
    pass|fail)
      [[ "$action" != complete ]] || verdict=PASS
      auto_head="$(fence_paths "$issue" && git -C "$FENCE_ROOT/.claude/worktrees/issue-$issue/auto" rev-parse HEAD 2>/dev/null | tr -d '\r')" || auto_head=''
      if [[ -n "$auto_head" ]]; then
        ledger_hook "$issue" checkpoint verifier_verdict --key "$verdict" --head "$auto_head"
      else
        ledger_hook "$issue" checkpoint verifier_verdict --key "$verdict"
      fi
      ;;
    fix_ready) if [[ "$action" == verify ]]; then ledger_hook "$issue" checkpoint fixer_handoff; fi ;;
  esac
}
if [[ "$cmd" == begin ]]; then
  authorize_mutation
  [[ -f "$issue_file" && -f "$matrix_file" ]] || error missing_input 3
  count="$(criteria_count)" || error missing_input 3
  acceptance_digest="$(digest)" || error missing_input 3
  state="$(jq -cn --argjson count "$count" --arg digest "$acceptance_digest" \
    '{schema:1,criteriaCount:$count,acceptanceDigest:$digest,fixAttempts:0,fixRetries:0,
      fixReplans:0,verifierRetries:0,envRecoveries:0,expect:"verify",escalated:false,events:[]}' | tr -d '\r')"
  write "$state"; fence_lock_release; printf '%s\n' "$state"; exit 0
fi
[[ "$cmd" != next ]] || authorize_mutation
[[ -f "$file" ]] || error no_chain 3
state="$(jq -ce 'select(.schema == 1)' "$file" | tr -d '\r')" || usage
if [[ "$cmd" == show ]]; then printf '%s\n' "$state"; exit 0; fi
expect="$(jq -r '.expect' <<<"$state" | tr -d '\r')"
[[ "$expect" != terminal && "$(jq -r '.escalated' <<<"$state" | tr -d '\r')" == false ]] || error invalid_transition 3
case "$event" in
  pass|fail|no_verdict|blocked|dev_server_failed) [[ "$expect" == verify ]] || error invalid_transition 3 ;;
  fix_ready|fix_blocked) [[ "$expect" == fix ]] || error invalid_transition 3 ;;
  replan_ready|replan_blocked) [[ "$expect" == replan ]] || error invalid_transition 3 ;;
esac
count="$(jq -r '.criteriaCount' <<<"$state" | tr -d '\r')"
action='' attempt=0 fallback=false replan=0 decision_criterion='' decision_reason='' stop='' signal='' counter='' new_expect="$expect" reset_fix=false reset_retries=false reset_verifier=false
if [[ "$(digest 2>/dev/null || true)" != "$(jq -r '.acceptanceDigest' <<<"$state" | tr -d '\r')" ]]; then
  action=fail stop=verification_blocked signal=acceptance_integrity_violation
else
  valid_escalation=false
  if [[ "$criterion" =~ ^AC-([1-9][0-9]*)$ ]]; then
    criterion_number="${BASH_REMATCH[1]}"
    if (( ${#criterion_number} <= ${#count} )) && (( criterion_number <= count )) \
      && jq -e --arg reason "$reason" '.unfulfillableReasons | index($reason) != null' <<<"$taxonomy" >/dev/null; then
      valid_escalation=true
    fi
  fi
  case "$event" in
    pass)
      if [[ "$criteria" =~ ^(0|[1-9][0-9]*)/(0|[1-9][0-9]*)/(0|[1-9][0-9]*)$ ]] \
        && (( ${BASH_REMATCH[1]} >= count && ${BASH_REMATCH[2]} == 0 && ${BASH_REMATCH[3]} == 0 )); then action=complete
      else action=fail stop=verification_blocked signal=acceptance_integrity_violation; fi ;;
    fail)
      fixes="$(jq -r '.fixAttempts' <<<"$state")"
      replans="$(jq -r '.fixReplans' <<<"$state")"
      if (( fixes + 1 < CLAUDE_ISSUE_MAX_FIX_ATTEMPTS )); then
        action=fix counter=fixAttempts attempt=$((fixes + 1)) new_expect=fix reset_retries=true
      elif (( replans < CLAUDE_ISSUE_MAX_FIX_REPLANS )); then
        action=replan counter=fixReplans replan=$((replans + 1)) new_expect=replan
      else action=fail stop=fix_limit_reached; fi ;;
    no_verdict|blocked)
      if [[ "$event" == blocked && ( "$blocker_type" == ENVIRONMENT || "$blocker_type" == DEPENDENCY ) ]]; then
        recoveries="$(jq -r '.envRecoveries' <<<"$state")"
        if (( recoveries < CLAUDE_ISSUE_MAX_ENV_RECOVERIES )); then action=recover_environment counter=envRecoveries attempt=$((recoveries + 1))
        else action=fail stop=verification_blocked; fi
      elif [[ "$event" == blocked && "$blocker_type" == ACCEPTANCE_UNFULFILLABLE && "$valid_escalation" == true ]]; then
        action=escalate decision_criterion="$criterion" decision_reason="$reason"
      else
        retries="$(jq -r '.verifierRetries' <<<"$state")"
        if (( retries < CLAUDE_ISSUE_MAX_VERIFIER_RETRIES )); then action=verify counter=verifierRetries attempt=$((retries + 1))
        else
          action=fail signal=transient_retries_exhausted
          if [[ "$event" == no_verdict ]]; then stop=verifier_no_verdict; else stop=verification_blocked; fi
        fi
      fi ;;
    dev_server_failed)
      recoveries="$(jq -r '.envRecoveries' <<<"$state")"
      if (( recoveries < CLAUDE_ISSUE_MAX_ENV_RECOVERIES )); then action=recover_environment counter=envRecoveries attempt=$((recoveries + 1))
      else action=fail stop=dev_server_failed; fi ;;
    fix_ready) action=verify new_expect=verify reset_retries=true reset_verifier=true ;;
    fix_blocked)
      retries="$(jq -r '.fixRetries' <<<"$state")"
      replans="$(jq -r '.fixReplans' <<<"$state")"
      if (( retries < 2 )); then
        action=fix counter=fixRetries attempt=$((retries + 1))
        if (( retries == 1 )); then fallback=true; fi
      elif (( replans < CLAUDE_ISSUE_MAX_FIX_REPLANS )); then
        action=replan counter=fixReplans replan=$((replans + 1)) new_expect=replan
      else action=fail stop=fix_blocked; fi ;;
    replan_ready) action=fix attempt=1 new_expect=fix reset_fix=true reset_retries=true reset_verifier=true replan="$(jq -r '.fixReplans' <<<"$state")" ;;
    replan_blocked)
      if [[ "$blocker_type" == ACCEPTANCE_UNFULFILLABLE && "$valid_escalation" == true ]]; then
        action=escalate decision_criterion="$criterion" decision_reason="$reason"
      else action=fail stop=plan_blocked; fi ;;
  esac
fi
if [[ "$action" == fail || "$action" == complete || "$action" == escalate ]]; then new_expect=terminal; fi
result="$(decision)"
state="$(jq -c --argjson result "$result" --arg event "$event" --arg expect "$new_expect" \
  --arg counter "$counter" --argjson resetFix "$reset_fix" --argjson resetRetries "$reset_retries" --argjson resetVerifier "$reset_verifier" \
  '.expect=$expect | .escalated=(.escalated or ($result.action=="escalate"))
   | if $resetFix then .fixAttempts=0 else . end
   | if $resetRetries then .fixRetries=0 else . end
   | if $resetVerifier then .verifierRetries=0 else . end
   | if $counter!="" then .[$counter] += 1 else . end
   | .events += [{event:$event,decision:$result}]' <<<"$state" | tr -d '\r')"
write "$state"
fence_lock_release
ledger_record_decision
printf '%s\n' "$result"
[[ "$action" != fail ]] || exit 7
