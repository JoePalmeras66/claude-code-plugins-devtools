#!/usr/bin/env bash
# Opt-in live PoC evidence for the Herdr artifact bridge over a private tailnet
# SSH target. Without CLAUDE_ISSUE_ARTIFACT_LIVE_TARGET it skips. With a target
# every missing prerequisite prints `BLOCKED <code>` and exits non-zero; the test
# passes only when `herdr-artifact.sh poc` reports a real PASS with every case ok.
# Read-only towards tailnet and SSH configuration; it never starts a listener.
set -euo pipefail

if [[ -z "${CLAUDE_ISSUE_ARTIFACT_LIVE_TARGET:-}" ]]; then
  echo 'SKIP herdr-artifact-live: CLAUDE_ISSUE_ARTIFACT_LIVE_TARGET unset'
  exit 0
fi

target="$CLAUDE_ISSUE_ARTIFACT_LIVE_TARGET"
session="${CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION:-}"
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
artifact="$plugin_root/scripts/herdr-artifact.sh"
poc_timeout="${CLAUDE_ISSUE_ARTIFACT_LIVE_TIMEOUT_SECONDS:-900}"
# Operator runtime overrides survive the CLAUDE_ISSUE_* cleanup below; test
# seams such as the contract or remote-script override do not.
runtime_overrides=()
for name in CLAUDE_ISSUE_SSH_BIN CLAUDE_ISSUE_TAILSCALE_BIN CLAUDE_ISSUE_HERDR_REMOTE_BIN CLAUDE_ISSUE_HERDR_REMOTE_TIMEOUT_S; do
  [[ -z "${!name:-}" ]] || runtime_overrides+=("$name=${!name}")
done
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
for override in ${runtime_overrides[@]+"${runtime_overrides[@]}"}; do
  export "${override%%=*}=${override#*=}"
done

blocked() {
  echo "BLOCKED $1"
  exit 1
}

command -v jq >/dev/null 2>&1 || blocked jq_missing
[[ "$target" =~ ^[A-Za-z0-9._@:-]+$ ]] || blocked invalid_target
[[ -n "$session" ]] || blocked session_missing
[[ "$session" =~ ^[A-Za-z0-9._@:-]+$ ]] || blocked invalid_session
[[ -f "$artifact" ]] || blocked script_missing
command -v ssh >/dev/null 2>&1 || blocked ssh_missing
[[ "$poc_timeout" =~ ^[1-9][0-9]*$ ]] || blocked invalid_timeout

failed=0
# Evidence contains only fixed descriptions and booleans. Never echo SSH, Herdr
# or PoC detail text: it can contain keys, tokens, session IDs or pane content.
evidence() {
  local check="$1" ok="$2" detail="$3"
  [[ "$ok" == true ]] || failed=1
  jq -cn --arg check "$check" --arg detail "$detail" --argjson ok "$ok" \
    '{check:$check,detail:$detail,ok:$ok}'
}
case_detail() {
  case "$1" in
    session_list) echo 'real Herdr session list read over the private SSH target' ;;
    input) echo 'terminal input delivered to a Herdr pane over the private SSH target' ;;
    output) echo 'terminal output read back from a Herdr pane over the private SSH target' ;;
    cleanup) echo 'PoC workspace and session state cleaned up' ;;
    *) echo 'additional PoC case' ;;
  esac
}
# Codes are printed only when they are plain identifiers or integers.
safe_code() {
  local code="$1"
  if [[ "$code" =~ ^[A-Za-z0-9_]+$ ]]; then echo "$code"; else echo unknown; fi
}

poc_rc=0
if command -v timeout >/dev/null 2>&1; then
  output="$(timeout "$poc_timeout" bash "$artifact" poc --target "$target" --session "$session" 2>/dev/null)" ||
    poc_rc=$?
else
  output="$(bash "$artifact" poc --target "$target" --session "$session" 2>/dev/null)" || poc_rc=$?
fi
output="${output//$'\r'/}"
(( poc_rc != 124 )) || blocked poc_timeout

result='' result_code='' blocker='' head='' cases=0 seen=' '
while IFS= read -r line; do
  [[ -n "$line" ]] || continue
  if ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"$line"; then
    evidence poc_output false 'PoC emitted a line that is not a JSON object'
    continue
  fi
  error_code="$(jq -r '.error.code? // empty | tostring' <<<"$line")"
  if [[ -n "$error_code" ]]; then
    blocked "$(safe_code "$error_code")"
  fi
  if jq -e 'has("result")' >/dev/null <<<"$line"; then
    result="$(jq -r '.result | tostring' <<<"$line")"
    result_code="$(jq -r '.code // empty | tostring' <<<"$line")"
    head="$(jq -r '.head // empty | tostring' <<<"$line")"
    blocker="$(jq -r '.blocker // empty | tostring' <<<"$line")"
    continue
  fi
  if jq -e 'has("case")' >/dev/null <<<"$line"; then
    name="$(jq -r '.case | tostring' <<<"$line")"
    [[ "$name" =~ ^[a-z0-9_]+$ ]] || name=case
    cases=$((cases + 1))
    seen+="$name "
    if jq -e '.ok == true' >/dev/null <<<"$line"; then
      evidence "$name" true "$(case_detail "$name")"
    else
      evidence "$name" false "PoC case failed: $(case_detail "$name")"
    fi
  fi
done <<<"$output"

case "$result" in
  # A named blocker (for example host_key_unverified) wins over the bare code.
  BLOCKED) blocked "$(safe_code "${blocker:-${result_code:-unknown}}")" ;;
  PASS) ;;
  FAIL) evidence result false 'PoC reported FAIL' ;;
  '') blocked poc_no_result ;;
  *) evidence result false 'PoC reported an unknown result' ;;
esac

if [[ "$result" == PASS ]]; then
  missing=0
  for required in session_list input output; do
    [[ "$seen" == *" $required "* ]] || missing=1
  done
  if (( cases == 0 || missing )); then
    evidence result false 'PoC reported PASS without session list and terminal I/O evidence'
  elif (( poc_rc != 0 )); then
    evidence result false 'PoC reported PASS but exited non-zero'
  elif [[ ! "$head" =~ ^[0-9a-f]{40}$ ]]; then
    evidence result false 'PoC result lacks a 40-hex head'
  else
    evidence result true 'PoC reported PASS with case evidence for a recorded head'
  fi
fi

exit "$failed"
