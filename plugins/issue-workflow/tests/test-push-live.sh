#!/usr/bin/env bash
# Opt-in live check of push delivery. Without CLAUDE_ISSUE_PUSH_LIVE=1 it prints SKIP and
# exits 0, so the suite and CI are unaffected. Operator procedure: ../push-spike.md.
#
#   provider   real round trip to ntfy.sh: random throwaway topic, synthetic text, no device
#   send --device <id> --case closed|offline|duplicate|link|expired|blocked
#              one synthetic notification through a temporary outbox and the real adapter.
#              The adapter serves every active device. The random issue number is not
#              printed: the operator reads it from the device.
#   confirm --device <id> --case <case> --number <n> --count <k>
#              records what the device showed. expired and blocked: --number 0 --count 0.
#              link also needs --opened yes|no --authenticated yes|no.
#   check      exit 0 only when one windows or macos device passed every case at this HEAD
#              with these push files; otherwise BLOCKED <code>, exit 1. The acceptance on a
#              real iPhone is #501: evidence of an ios device is listed but not required.
#
# CLAUDE_ISSUE_PUSH_DIR selects the device store. CLAUDE_ISSUE_PUSH_CURL_BIN and the test
# clocks are dropped on purpose: a stub is no evidence. Evidence holds no topic and lies in
# .claude/worktrees/workflow/push-live/ of the main repository (git-ignored).
set -euo pipefail

if [[ "${CLAUDE_ISSUE_PUSH_LIVE:-}" != 1 ]]; then
  echo 'SKIP push-live: CLAUDE_ISSUE_PUSH_LIVE=1 required'
  exit 0
fi

# Read before clean-env.sh removes it.
push_dir="${CLAUDE_ISSUE_PUSH_DIR:-}"
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
[[ -z "$push_dir" ]] || export CLAUDE_ISSUE_PUSH_DIR="$push_dir"
scripts="$plugin_root/scripts"
contract="$plugin_root/push-contract.json"
cases='["closed","offline","duplicate","link","expired","blocked"]'
# A confirmation must come while the provider still caches the message (ntfy.sh: 12 hours).
pending_seconds=21600
# ntfy.sh shows an accepted message in its cache only 1 to 2 seconds later, so an absent
# message proves nothing before this age.
cache_seconds=10

fail() { echo "push-live: $*" >&2; exit 1; }
blocked() { echo "BLOCKED $*"; exit 1; }
usage() {
  echo 'usage: test-push-live.sh provider | send --device <id> --case <case> | confirm --device <id> --case <case> --number <n> --count <k> [--opened yes|no --authenticated yes|no] | check' >&2
  exit 64
}

command -v jq >/dev/null && command -v curl >/dev/null || blocked tools_missing
. "$scripts/push-devices.sh"
. "$scripts/push-ntfy.sh"
tmp="$(fixture_tmpdir push-live)"
trap 'rm -rf "${tmp:?}"' EXIT

mode="${1:-}"
[[ -n "$mode" ]] || usage
shift
device='' case='' number='' count='' opened='' authenticated=''
while (( $# > 0 )); do
  (( $# >= 2 )) || usage
  case "$mode $1" in
    'send --device'|'confirm --device') device="$2" ;;
    'send --case'|'confirm --case') case="$2" ;;
    'confirm --number') number="$2" ;;
    'confirm --count') count="$2" ;;
    'confirm --opened') opened="$2" ;;
    'confirm --authenticated') authenticated="$2" ;;
    *) usage ;;
  esac
  shift 2
done

# Sets head, digest and the evidence paths.
context() {
  local file
  ( push_paths ) >/dev/null || blocked push_dir_invalid
  push_paths
  head="$(git -C "$plugin_root" rev-parse HEAD)" || blocked no_head
  digest="$(cd "$plugin_root" && export LC_ALL=C && for file in push-contract.json scripts/push-*.sh; do
    printf '%s %s\n' "$file" "$(push_sha256 <"$file")"
  done | push_sha256)"
  live="$(cd "$plugin_root" && cd "$(git rev-parse --git-common-dir)/.." && pwd -P)/.claude/worktrees/workflow/push-live"
  pending="$live/pending/$device.$case.json"
  evidence="$live/evidence/$device.$case.json"
}

# Checks --device and --case, sets record (the device) and the paths.
device_context() {
  push_valid_device "$device" || usage
  # shellcheck disable=SC2016
  jq -en --arg c "$case" --argjson cases "$cases" '$cases | index($c) != null' >/dev/null || usage
  context
  record="$(bash "$scripts/push-service.sh" device list)" || fail "device store: $record"
  # shellcheck disable=SC2016
  record="$(push_jq -c --arg d "$device" 'select(.id == $d)' <<<"$record")"
  [[ -n "$record" ]] || fail "unknown device $device"
}
field() { push_jq -r ".$1" <<<"$record"; }
negative() { [[ "$case" == expired || "$case" == blocked ]]; }

# has_receipt <notification id> [type]: a receipt of the device in the verified push audit.
has_receipt() {
  bash "$scripts/push-service.sh" log >"$tmp/audit" || fail "push audit: $(<"$tmp/audit")"
  # shellcheck disable=SC2016
  jq -es --arg d "$device" --arg id "$1" --arg t "${2:-}" \
    'any(.[]; .payload.device == $d and .payload.id == $id and ($t == "" or .type == $t))' "$tmp/audit" >/dev/null
}

# outbox <args...>: the notification service on the temporary outbox, inside an empty
# repository so that it sees no real queue, ledger or summary.
outbox() {
  (cd "$tmp/repo" && CLAUDE_ISSUE_NOTIFICATIONS_DIR="$tmp/outbox" CLAUDE_ISSUE_NOTIFICATIONS_RETRY_SECONDS=1 \
    bash "$scripts/notification-service.sh" "$@") >"$tmp/out" || fail "outbox $1: $(<"$tmp/out")"
}

# cached <server> <topic> <id> <since> <n>: waits until the cache holds exactly n messages,
# all with this sequence id.
cached() {
  local answer try
  for ((try = 0; try < cache_seconds; try++)); do
    answer="$(printf 'url = "%s/%s/json?poll=1&since=%s"\n' "$1" "$2" "$4" | push_ntfy_curl)" || answer=''
    # shellcheck disable=SC2016
    if jq -enR --arg id "$3" --argjson n "$5" '[inputs | fromjson? | objects | select(.event == "message")]
      | length == $n and all(.[]; .sequence_id == $id)' <<<"${answer%$'\n'*}" >/dev/null; then return 0; fi
    sleep 1
  done
  return 1
}

mode_provider() {
  local server=https://ntfy.sh topic id since rc=0
  topic="iw-live-$(push_random_hex 16)"
  id="n-$(push_random_hex 16)"
  since=$(($(date -u +%s) - 60))
  push_ntfy_send "$server" "$topic" 'Software Factory' 'Synthetic push test.' https://push-live.example.ts.net "$id" \
    || blocked "provider_send $PUSH_NTFY_CODE"
  echo 'ok: sent'
  cached "$server" "$topic" "$id" "$since" 1 || fail 'the message was not read back'
  push_ntfy_seen "$server" "$topic" "$id" "$since" || fail 'push_ntfy_seen does not find the message'
  push_ntfy_seen "$server" "$topic" "n-$(push_random_hex 16)" "$since" || rc=$?
  (( rc == 1 )) || fail "an unknown id gave $rc instead of 1"
  echo 'ok: read back by id, an unknown id is absent'
  push_ntfy_send "$server" "$topic" 'Software Factory' 'Synthetic push test.' https://push-live.example.ts.net "$id" \
    || blocked "provider_repeat $PUSH_NTFY_CODE"
  # Both messages must carry the one id by which a client can replace the first.
  cached "$server" "$topic" "$id" "$since" 2 || fail 'the repeated id was not recognised'
  echo 'ok: the repeated message has the same sequence id'
  echo 'PASS push-live provider'
}

mode_send() {
  local state want=active issue event id out wait title text conclusive=''
  device_context
  state="$(field effectiveState)"
  ! negative || want="$case"
  [[ "$state" == "$want" ]] || fail "case $case needs a device in state $want, not $state"
  issue="$((16#$(push_random_hex 4) % 900000 + 100000))"

  git init -q "$tmp/repo" || fail 'git init'
  outbox init --repo push-live/synthetic
  if negative; then outbox adapter set --adapter push --kind command --path "$scripts/push-adapter.sh"
  else
    CLAUDE_ISSUE_NOTIFICATIONS_DIR="$tmp/outbox" bash "$scripts/push-service.sh" enable >"$tmp/out" || fail "enable: $(<"$tmp/out")"
  fi
  # shellcheck disable=SC2016
  event="$(push_jq -cn --argjson n "$issue" --arg e "live-$(push_random_hex 8)" '
    {schema:"iw.decision-event", version:1, eventId:$e, repo:"push-live/synthetic", issue:$n, sessionId:"push-live",
     runId:"push-live", attempt:null, seq:1, at:(now | floor | todate), type:"decision", status:"open", decisionId:$e}')"
  outbox publish <<<"$event"
  outbox list
  id="$(push_jq -r .id "$tmp/out")"
  [[ "$id" =~ ^n-[0-9a-f]{32}$ ]] || fail 'no notification'

  # A slow host or a failed call postpones the delivery, so a few passes are allowed.
  for wait in 0 2 4 8; do
    sleep "$wait"
    outbox deliver --adapter push
    out="$(<"$tmp/out")"
    if negative; then
      # Delivered to other devices only, or refused because no device is active.
      if jq -e '.failed == 0 and .delivered + .dead == 1' >/dev/null <<<"$out"; then conclusive=1; break; fi
    elif has_receipt "$id" sent; then conclusive=1; break; fi
  done
  [[ -n "$conclusive" ]] || fail "no conclusive delivery: $out"
  if negative && has_receipt "$id"; then fail "the $case device has a receipt"; fi

  if [[ "$case" == duplicate ]]; then
    # The adapter never repeats a sent message; this is the repeat after a lost answer.
    title="$(push_jq -r .message.title "$contract")"
    text="$(push_jq -r .message.texts.DECISION_REQUIRED "$contract") (issue #$issue)"
    push_secret_read "$device" || fail 'no secret'
    push_ntfy_send "$(field server)" "$PUSH_TOPIC" "$title" "$text" "$(field link)" "$id" || fail "repeat: $PUSH_NTFY_CODE"
  fi

  mkdir -p "${pending%/*}" "${evidence%/*}"
  # An older result of this case must not outlive a new attempt.
  rm -f "${evidence:?}"
  # shellcheck disable=SC2016
  push_write_file "$pending" "$(push_jq -cn --arg device "$device" --arg platform "$(field platform)" --arg case "$case" \
    --arg id "$id" --argjson number "$issue" --arg head "$head" --arg digest "$digest" \
    '{schema:1, $device, $platform, $case, $id, $number, $head, $digest, sentAt:(now | floor)}')"
  if negative; then echo "SENT $case: nothing may appear on $device; confirm with --number 0 --count 0"
  else echo "SENT $case: read the issue number on $device and count the notifications that show it"; fi
}

mode_confirm() {
  local id sent now rc=0 result=passed
  [[ "$number" =~ ^(0|[1-9][0-9]{0,8})$ && "$count" =~ ^(0|[1-9][0-9]?)$ ]] || usage
  if [[ "$case" == link ]]; then [[ "$opened" =~ ^(yes|no)$ && "$authenticated" =~ ^(yes|no)$ ]] || usage
  else [[ -z "$opened$authenticated" ]] || usage; fi
  device_context
  [[ -f "$pending" ]] || fail "nothing sent for $case on $device"
  # shellcheck disable=SC2016
  jq -e --arg h "$head" --arg d "$digest" '.head == $h and .digest == $d' "$pending" >/dev/null \
    || fail 'HEAD or the push files changed since send; send again'
  IFS=' ' read -r id sent < <(push_jq -r '"\(.id) \(.sentAt)"' "$pending")
  now="$(date -u +%s)"
  (( now - sent <= pending_seconds )) || fail 'sent too long ago; send again'

  if negative; then
    (( now - sent >= cache_seconds )) || fail "wait $cache_seconds seconds after send"
    (( number == 0 && count == 0 )) || result=failed
    ! has_receipt "$id" || result=failed
    push_secret_read "$device" || fail 'no secret; a revoked device cannot be confirmed'
    push_ntfy_seen "$(field server)" "$PUSH_TOPIC" "$id" "$((sent - 60))" || rc=$?
    case "$rc" in 0) result=failed ;; 1) ;; *) fail 'the provider cache is unreachable; confirm again' ;; esac
  else
    # Only a typing error leaves the attempt open; count 0 means that nothing arrived.
    if (( count > 0 )) && [[ "$number" != "$(push_jq -r .number "$pending")" ]]; then fail 'this is not the number that was sent'; fi
    has_receipt "$id" sent || fail 'no sent receipt in the push audit'
    (( count == 1 )) || result=failed
    [[ "$case" != link || "$opened $authenticated" == 'yes yes' ]] || result=failed
  fi
  mkdir -p "${evidence%/*}"
  # shellcheck disable=SC2016
  push_write_file "$evidence" "$(push_jq -c --arg result "$result" --argjson count "$count" --arg o "$opened" --arg a "$authenticated" \
    'del(.number) + {$result, $count, confirmedAt:(now | floor)} + (if $o == "" then {} else {opened:$o, authenticated:$a} end)' "$pending")"
  rm -f "${pending:?}"
  echo "RECORDED $case on $device: $result"
  [[ "$result" == passed ]]
}

mode_check() {
  local verdict ios
  context
  compgen -G "$live/evidence/*.json" >/dev/null || blocked no_evidence
  cat "$live"/evidence/*.json >"$tmp/evidence"
  bash "$scripts/push-service.sh" log >"$tmp/audit" 2>/dev/null || blocked push_audit_unreadable
  # The platform and the receipts come from the hash-chained push audit, not from the
  # evidence.
  # shellcheck disable=SC2016
  verdict="$(push_jq -nr --slurpfile evidence "$tmp/evidence" --slurpfile audit "$tmp/audit" --argjson cases "$cases" \
    --arg head "$head" --arg digest "$digest" '
    def receipts($e): [$audit[] | select(.payload.device == $e.device and .payload.id == $e.id) | .type];
    def problem($device): first($cases[] as $c
      | first(($evidence[] | select(.device == $device and .case == $c)), null) as $e
      | if $e == null then "case_missing"
        elif $e.head != $head then "stale_head"
        elif $e.digest != $digest then "stale_push_files"
        elif $e.result != "passed" then "case_failed"
        elif ($c == "expired" or $c == "blocked") and receipts($e) != [] then "unexpected_receipt"
        elif ($c != "expired" and $c != "blocked") and (receipts($e) | index("sent")) == null then "receipt_missing"
        else empty end | "\(.) \($device) \($c)") // null;
    def verdict($kind; $platforms):
      ([$audit[] | select(.type == "device_added" and (.payload.platform | IN($platforms[]))) | .payload.device]) as $known
      | [$evidence[].device | select(IN($known[]))] | unique
      | if . == [] then "no_\($kind)_device" else map(problem(.)) | if any(. == null) then null else .[0] end end;
    verdict("laptop"; ["windows", "macos"]) // "ok"' 2>/dev/null)" \
    || blocked evidence_invalid
  # shellcheck disable=SC2016
  ios="$(push_jq -nr --slurpfile evidence "$tmp/evidence" --slurpfile audit "$tmp/audit" '
    [$audit[] | select(.type == "device_added" and .payload.platform == "ios") | .payload.device] as $known
    | $evidence[] | select(.device | IN($known[]))
    | "INFO ios evidence, not part of this check (#501): \(.device) \(.case) \(.result) at \(.head)"' 2>/dev/null)" \
    || blocked evidence_invalid
  [[ -z "$ios" ]] || printf '%s\n' "$ios"
  [[ "$verdict" == ok ]] || blocked "$verdict"
  echo "PASS push-live check: every case on one laptop device at $head; iOS is not verified (#501)"
}

case "$mode" in
  provider) mode_provider ;;
  send) mode_send ;;
  confirm) mode_confirm ;;
  check) mode_check ;;
  *) usage ;;
esac
