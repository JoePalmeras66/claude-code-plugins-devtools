#!/usr/bin/env bash
# Live Herdr contract test. The unset-target path must be safe in CI.
set -euo pipefail

if [[ -z "${CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_TARGET:-}" ]]; then
  echo 'SKIP herdr-gateway-live: CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_TARGET unset'
  exit 0
fi

target="$CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_TARGET"
session="${CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION:-}"
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
[[ -n "$session" ]] || { echo 'herdr-gateway-live: CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION unset' >&2; exit 1; }
gateway="$plugin_root/scripts/herdr-gateway.sh"
contract="$plugin_root/herdr-gateway-contract.json"
tmp="$(fixture_tmpdir claude-herdr-gateway-live-test)"
label="iw-gw-test-$(date +%s%N)-$$-$RANDOM"
marker="IW_GW_TEST_$(date +%s%N)_$RANDOM"
workspace_id=''
response='' rc=0

fail() { echo "herdr-gateway-live: $*" >&2; exit 1; }
call() {
  rc=0
  response="$(bash "$gateway" "$@")" || rc=$?
  response="${response//$'\r'/}"
  [[ "$(printf '%s\n' "$response" | wc -l)" -eq 1 ]] || fail "gateway returned multiple lines: $response"
  jq -e . >/dev/null 2>&1 <<<"$response" || fail "gateway returned invalid JSON: $response"
}
request() { call request --contract-version 1 --op "$1" --target "$target" --request-id live "${@:2}"; }
expect_ok() {
  [[ "$rc" -eq 0 ]] && jq -e --arg op "$1" '.contract == "herdr-remote-gateway" and .version == 1 and .op == $op and .ok == true and (.result | type == "object")' >/dev/null <<<"$response" \
    || fail "$1 failed (exit $rc): $response"
}
expect_error() {
  [[ "$rc" -eq "$3" ]] && jq -e --arg op "$1" --arg code "$2" '.op == $op and .ok == false and .error.code == $code' >/dev/null <<<"$response" \
    || fail "$1 expected $2 (exit $3), got exit $rc: $response"
}
evidence() { jq -cn --arg step "$1" --arg detail "$2" '{step:$step,detail:$detail,ok:true}'; }
workspace_ids() {
  request workspaces.list --session "$session"
  expect_ok workspaces.list
  jq -c '[.result.workspaces[] | select((.label // "") | startswith("iw-gw-test-")) | (.id // .workspace_id) | select(type == "string")] | sort' <<<"$response"
}
assert_unchanged() {
  local after
  after="$(workspace_ids)"
  [[ "$after" == "$before" ]] || fail "$1 changed the workspace list: before=$before after=$after"
  evidence "$1" 'expected error; workspace list unchanged'
}
cleanup() {
  local original_rc=$? id result close_rc=0
  trap - EXIT
  # Also find the nonce label if creation succeeded remotely but its reply failed locally.
  if [[ -z "$workspace_id" ]]; then
    result="$(bash "$gateway" request --contract-version 1 --op workspaces.list --target "$target" --session "$session" 2>/dev/null)" || result=''
    id="$(jq -r --arg label "$label" '.result.workspaces[]? | select(.label == $label) | (.id // .workspace_id) // empty' <<<"$result" 2>/dev/null | head -n 1)"
  else
    id="$workspace_id"
  fi
  if [[ -n "$id" ]]; then
    result="$(bash "$gateway" request --contract-version 1 --op workspace.close --target "$target" --session "$session" --workspace "$id" 2>/dev/null)" || close_rc=$?
    if (( close_rc != 0 )) || ! jq -e '.ok == true and .result.closed == true' >/dev/null 2>&1 <<<"$result"; then
      echo "herdr-gateway-live: cleanup failed for $id: $result" >&2
      original_rc=1
    fi
  fi
  rm -rf "$tmp"
  exit "$original_rc"
}
trap cleanup EXIT

export CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS="$tmp/grants"
printf 'workspace.create %s\npane.run %s\nworkspace.close %s\n' "$session" "$session" "$session" >"$CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS"

call capabilities --target "$target"
expect_ok capabilities
jq -e --slurpfile contract "$contract" '.result.version == 1 and (.result.operations | sort) == ($contract[0].operations | map(.op) | sort) and (.result.transport == "ssh-key-private")' >/dev/null <<<"$response" \
  || fail "capabilities differ from the contract: $response"
evidence capabilities 'all contract operations; herdr.version probed'

request sessions.list
expect_ok sessions.list
jq -e --arg session "$session" 'any(.result.sessions[]; .name == $session and .status == "running")' >/dev/null <<<"$response" \
  || fail "session $session is not running: $response"
evidence sessions.list "$session running"

for op in panes.list agents.list; do
  request "$op" --session "$session"
  expect_ok "$op"
  case "$op" in
    panes.list) jq -e '.result.panes | type == "array" and length > 0 and all(.[]; ((.id // .pane_id) | type) == "string")' >/dev/null <<<"$response" || fail "panes missing IDs: $response" ;;
    agents.list) jq -e '.result.agents | type == "array" and length > 0 and all(.[]; (.pane_id | type) == "string")' >/dev/null <<<"$response" || fail "agents missing pane IDs: $response" ;;
  esac
  evidence "$op" 'array with IDs'
done

before="$(workspace_ids)"
call request --contract-version 2 --op workspace.create --target "$target" --session "$session" --label "$label"
expect_error workspace.create unsupported_version 10
assert_unchanged unsupported_version

cat >"$tmp/no-auth-ssh" <<'SH'
#!/usr/bin/env bash
exec ssh -o PubkeyAuthentication=no -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no "$@"
SH
chmod +x "$tmp/no-auth-ssh"
CLAUDE_ISSUE_SSH_BIN="$tmp/no-auth-ssh" request workspace.create --session "$session" --label "$label"
expect_error workspace.create unauthenticated 13
assert_unchanged unauthenticated

: >"$CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS"
request workspace.create --session "$session" --label "$label"
expect_error workspace.create unauthorized 14
assert_unchanged unauthorized
printf 'workspace.create %s\npane.run %s\nworkspace.close %s\n' "$session" "$session" "$session" >"$CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS"

request workspace.create --session "$session" --label "$label"
expect_ok workspace.create
workspace_id="$(jq -r '.result.workspace.id // .result.workspace.workspace_id // empty' <<<"$response")"
pane_id="$(jq -r '.result.root_pane.id // .result.root_pane.pane_id // empty' <<<"$response")"
[[ -n "$workspace_id" && -n "$pane_id" ]] || fail "created workspace has no IDs: $response"
evidence workspace.create "$label; workspace=$workspace_id; pane=$pane_id"

request pane.run --session "$session" --pane "$pane_id" --text "echo $marker"
expect_ok pane.run
jq -e --arg pane "$pane_id" '.result.pane_id == $pane and .result.accepted == true' >/dev/null <<<"$response" || fail "pane.run not accepted: $response"
evidence pane.run "echo $marker"

found=0
for (( attempt=0; attempt<20; attempt++ )); do
  request pane.read --session "$session" --pane "$pane_id"
  expect_ok pane.read
  if jq -e --arg marker "$marker" '.result.text | split("\n") | any(.[]; rtrimstr("\r") == $marker)' >/dev/null <<<"$response"; then found=1; break; fi
  sleep 1
done
(( found == 1 )) || fail "pane.read did not contain a standalone marker line: $response"
evidence pane.read 'standalone marker line observed'

request workspace.close --session "$session" --workspace "$workspace_id"
expect_ok workspace.close
jq -e --arg id "$workspace_id" '.result.workspace_id == $id and .result.closed == true' >/dev/null <<<"$response" || fail "workspace.close not confirmed: $response"
workspace_id=''
[[ "$(workspace_ids)" == "$before" ]] || fail 'workspace list differs after close'
evidence workspace.close 'nonce workspace closed; workspace list restored'
jq -cn '{result:"PASS",code:0}'
