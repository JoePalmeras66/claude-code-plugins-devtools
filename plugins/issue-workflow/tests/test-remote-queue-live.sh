#!/usr/bin/env bash
# Opt-in live evidence for the remote queue operations (queue.*) of gateway v2.
# Without CLAUDE_ISSUE_REMOTE_QUEUE_LIVE_TARGET it prints exactly one SKIP line and
# exits 0, so it never blocks CI or AUTO. With it, the target is a real SSH
# identity (for example the loopback key) whose host runs herdr-host.sh with an
# isolated CLAUDE_ISSUE_QUEUE_DIR and allowlists CLAUDE_ISSUE_REMOTE_QUEUE_LIVE_REPO.
# The identity needs the admin role and grants for every queue action in the
# session. Prints HEAD=<sha> and one JSON evidence line per check.
set -euo pipefail

if [[ -z "${CLAUDE_ISSUE_REMOTE_QUEUE_LIVE_TARGET:-}" ]]; then
  echo 'SKIP remote-queue-live: CLAUDE_ISSUE_REMOTE_QUEUE_LIVE_TARGET unset'
  exit 0
fi

# Capture the opt-in values before clean-env.sh drops every CLAUDE_ISSUE_* variable.
target="$CLAUDE_ISSUE_REMOTE_QUEUE_LIVE_TARGET"
session="${CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION:-}"
repo="${CLAUDE_ISSUE_REMOTE_QUEUE_LIVE_REPO:-}"
issue="${CLAUDE_ISSUE_REMOTE_QUEUE_LIVE_ISSUE:-}"
ssh_bin="${CLAUDE_ISSUE_SSH_BIN:-}"
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
[[ -z "$ssh_bin" ]] || export CLAUDE_ISSUE_SSH_BIN="$ssh_bin"
gateway="$plugin_root/scripts/herdr-gateway.sh"
failed=0 reply='' sid='' rc=0
run_tag="live-$$-$RANDOM"

# Evidence contains only fixed descriptions and booleans. Never echo gateway
# output: it can contain session IDs, job IDs or paths.
evidence() {
  local check="$1" ok="$2" detail="$3"
  [[ "$ok" == true ]] || failed=1
  jq -cn --arg check "$check" --arg detail "$detail" --argjson ok "$ok" '{check:$check,detail:$detail,ok:$ok}'
}
gateway_call() {
  rc=0
  reply="$(bash "$gateway" "$@" 2>/dev/null)" || rc=$?
  reply="${reply//$'\r'/}"
  return 0
}
json_ok() { (( rc == 0 )) && jq -e "$1" >/dev/null 2>&1 <<<"$reply"; }
json_error() { (( rc == $2 )) && jq -e --arg code "$1" '.ok == false and .error.code == $code' >/dev/null 2>&1 <<<"$reply"; }
request() { gateway_call request --contract-version 2 --op "$1" --target "$target" --session "$session" --session-id "$sid" --request-id "$run_tag-$1" "${@:2}"; }
ack() { jq -r ".result.ack.$1 // empty" <<<"$reply"; }

[[ "$target" =~ ^[A-Za-z0-9._@:-]+$ ]] || { echo 'remote-queue-live: invalid target' >&2; exit 1; }
[[ -n "$session" ]] || { echo 'remote-queue-live: CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION unset' >&2; exit 1; }
[[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { echo 'remote-queue-live: CLAUDE_ISSUE_REMOTE_QUEUE_LIVE_REPO unset or invalid' >&2; exit 1; }
[[ "$issue" =~ ^[1-9][0-9]{0,8}$ ]] || { echo 'remote-queue-live: CLAUDE_ISSUE_REMOTE_QUEUE_LIVE_ISSUE unset or invalid' >&2; exit 1; }
echo "HEAD=$(git -C "$plugin_root" rev-parse HEAD)"

gateway_call connect --target "$target" --session "$session"
if json_ok '.ok == true and .version == 2 and (.result.session_id | type == "string" and length > 0)'; then
  sid="$(jq -r '.result.session_id' <<<"$reply")"
  evidence connect true 'gateway v2 session connected'
else
  evidence connect false 'gateway v2 session could not connect'
  exit "$failed"
fi

request queue.list --repo "$repo"
if json_ok '.ok == true and (.result.jobs | type == "array") and (.result.headSeq | type == "number")'; then
  evidence queue.list true 'job list returned with headSeq'
else
  evidence queue.list false 'job list was not returned'
fi

job='' rev=''
request queue.enqueue --repo "$repo" --issue "$issue" --workflow-mode APPROVE --priority P3 --action-id "$run_tag-enq"
if json_ok '.ok == true and (.result.ack.jobId | test("^q-[0-9a-f]{16}$")) and (.result.ack.eventId | test("^rq-[0-9a-f]{40}$"))'; then
  job="$(ack jobId)"; rev="$(ack revision)"
  evidence queue.enqueue true 'job enqueued with ACK'
else
  evidence queue.enqueue false 'enqueue was not acknowledged'
  exit "$failed"
fi

request queue.prioritize --repo "$repo" --job-id "$job" --revision "$rev" --priority P2 --action-id "$run_tag-prio"
first="$reply"
if json_ok '.ok == true and .result.ack.jobId != null'; then
  evidence queue.prioritize true 'priority changed with ACK'
else
  evidence queue.prioritize false 'prioritize was not acknowledged'
fi
old_rev="$rev"; rev="$(ack revision)"

request queue.prioritize --repo "$repo" --job-id "$job" --revision "$old_rev" --priority P2 --action-id "$run_tag-prio"
if json_ok '.ok == true and .duplicate == true' && [[ "$(jq -cS '.result.ack' <<<"$reply")" == "$(jq -cS '.result.ack' <<<"$first")" ]]; then
  evidence duplicate true 'repeated action id returned the recorded ACK'
else
  evidence duplicate false 'repeated action id was not a duplicate'
fi

request queue.pause --repo "$repo" --job-id "$job" --revision "$old_rev" --action-id "$run_tag-stale"
if json_error stale_revision 31; then
  evidence stale_revision true 'old revision refused with stale_revision'
else
  evidence stale_revision false 'old revision was not refused'
fi

request queue.pause --repo "$repo" --job-id "$job" --revision "$rev" --action-id "$run_tag-pause"
if json_ok '.ok == true'; then evidence queue.pause true 'job held with ACK'; rev="$(ack revision)"; else evidence queue.pause false 'pause was not acknowledged'; fi
request queue.resume --repo "$repo" --job-id "$job" --revision "$rev" --action-id "$run_tag-resume"
if json_ok '.ok == true'; then evidence queue.resume true 'job unheld with ACK'; rev="$(ack revision)"; else evidence queue.resume false 'resume was not acknowledged'; fi
request queue.cancel --repo "$repo" --job-id "$job" --revision "$rev" --action-id "$run_tag-cancel"
if json_ok '.ok == true and .result.ack.status == "cancelled"'; then evidence queue.cancel true 'job cancelled with ACK'; else evidence queue.cancel false 'cancel was not acknowledged'; fi

request queue.events --repo "$repo" --after-seq 0
if json_ok '.ok == true and (.result.events | type == "array" and length > 0)'; then
  evidence queue.events true 'events readable after the actions'
else
  evidence queue.events false 'events were not returned'
fi

if (( failed == 0 )); then echo 'RESULT=PASS'; else echo 'RESULT=FAIL'; fi
exit "$failed"
