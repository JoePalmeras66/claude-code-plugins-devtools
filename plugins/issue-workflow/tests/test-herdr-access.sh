#!/usr/bin/env bash
# Offline host access and forced-command contract tests.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
root="$plugin_root"
tmp="$(fixture_tmpdir herdr-access-test)"
trap 'rm -rf "$tmp"' EXIT
host="$root/scripts/herdr-host.sh"; access="$root/scripts/herdr-access.sh"; gateway="$root/scripts/herdr-gateway.sh"
ssh="$root/tests/fixtures/herdr-access/fake-ssh.sh"; herdr="$root/tests/fixtures/herdr-access/fake-herdr.sh"
export CLAUDE_ISSUE_HERDR_ACCESS_DIR="$tmp/access" CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS="$tmp/grants"
export CLAUDE_ISSUE_SSH_BIN="$ssh" FAKE_SSH_HOST="$host" FAKE_HERDR_COUNTER="$tmp/counter" CLAUDE_ISSUE_HERDR_REMOTE_BIN=herdr
fail() { echo "test-herdr-access: $*" >&2; exit 1; }
run() { rc=0; "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?; }
expect() { [[ "$rc" == "$2" ]] && jq -e --arg code "$1" '.error.code==$code' "$tmp/out" >/dev/null || fail "expected $1/$2, got $rc: $(cat "$tmp/out") $(cat "$tmp/err")"; }
ok() { [[ "$rc" == 0 ]] && jq -e '.ok==true and .version==2' "$tmp/out" >/dev/null || fail "expected success, got $rc: $(cat "$tmp/out") $(cat "$tmp/err")"; }
count() { [[ ! -f "$tmp/counter" ]] || [[ "$(wc -l <"$tmp/counter")" == "$1" ]]; }
connect() { run bash "$gateway" connect --target "$1" --session demo "${@:2}"; }
request() { run bash "$gateway" request --contract-version 2 --target "$1" --session demo --session-id "$2" --op "$3" --request-id req1 "${@:4}"; }
[[ -f "$host" && -f "$ssh" && -f "$herdr" ]] || fail 'owned files missing'
bash -n "$host"; bash -n "$ssh"; bash -n "$herdr"
mkdir -p "$tmp/access" "$tmp/bin"
cp "$herdr" "$tmp/bin/herdr"
chmod +x "$tmp/bin/herdr" "$ssh"
export PATH="$tmp/bin:$PATH"
run bash "$access" identity add --id alice --role admin --session demo; [[ "$rc" == 0 ]] || fail 'add alice'
run bash "$access" identity add --id bob --role observer --session demo; [[ "$rc" == 0 ]] || fail 'add bob'
run bash "$access" identity add --id carol --role admin --session demo --expires 1; [[ "$rc" == 0 ]] || fail 'add carol'
printf 'host alice\nhost bob\nhost carol\npane.send-text demo\n' >"$tmp/grants"
connect alice; ok; alice_sid="$(jq -r '.result.session_id' "$tmp/out")"
connect bob; ok; bob_sid="$(jq -r '.result.session_id' "$tmp/out")"
connect alice --resume "$alice_sid"; ok; [[ "$(jq -r '.result.session_id' "$tmp/out")" == "$alice_sid" ]] || fail 'resume changed session'
connect bob --resume "$alice_sid"; expect session_mismatch 23
request alice "$alice_sid" pane.send-text --action-id act1 --pane p1 --text 'echo hello'; ok; count 1 || fail 'first action count'
request bob "$bob_sid" pane.send-text --action-id bob1 --pane p1 --text 'echo hello'; expect unauthorized 14; count 1 || fail 'observer executed action'
request bob "$bob_sid" panes.list; ok
printf 'host alice\nhost bob\nhost carol\n' >"$tmp/grants"
request alice "$alice_sid" pane.send-text --action-id no-grant --pane p1 --text 'echo hello'; expect unauthorized 14; count 1 || fail 'missing grant executed'
printf 'host alice\nhost bob\nhost carol\npane.send-text demo\npane.run demo\n' >"$tmp/grants"
request alice "$alice_sid" pane.send-text --action-id act1 --pane p1 --text 'echo hello'; ok; jq -e '.duplicate==true' "$tmp/out" >/dev/null || fail 'duplicate marker'; count 1 || fail 'duplicate executed'
request alice "$alice_sid" pane.send-text --action-id act1 --pane p1 --text 'echo other'; expect action_binding_mismatch 21
request alice "$alice_sid" pane.send-text --action-id dropped --pane p1 --text 'echo hello'
ok
# A lost SSH reply occurs after the host has committed the action.
FAKE_SSH_DROP=after request alice "$alice_sid" pane.send-text --action-id lost --pane p1 --text 'echo hello'; [[ "$rc" != 0 ]] || fail 'drop must fail client'
request alice "$alice_sid" pane.send-text --action-id lost --pane p1 --text 'echo hello'; ok; jq -e '.duplicate==true' "$tmp/out" >/dev/null || fail 'lost reply retry'
count 3 || fail 'lost reply executed twice'
request alice "$alice_sid" pane.send-text --action-id reserved --pane p1 --text 'echo hello'; ok
jq '.alice.reserved.state="reserved" | del(.alice.reserved.result)' "$tmp/access/actions.json" >"$tmp/actions"; mv "$tmp/actions" "$tmp/access/actions.json"
request alice "$alice_sid" pane.send-text --action-id reserved --pane p1 --text 'echo hello'; expect action_uncertain 24; count 4 || fail 'reserved executed'
request alice "$alice_sid" pane.run --action-id approved --pane p1 --text 'echo hello'; expect approval_required 22
binding="$(jq -r '.alice.act1.binding' "$tmp/access/actions.json")"
# An approval for a different binding does not authorize this action.
run bash "$access" approve --id alice --action-id approved --binding "$binding"; [[ "$rc" == 0 ]] || fail 'local approve'
request alice "$alice_sid" pane.run --action-id approved --pane p1 --text 'echo hello'; expect approval_required 22
run env SSH_CONNECTION='127.0.0.1 1 127.0.0.1 2' bash "$access" approve --id alice --action-id approved --binding "$binding"; [[ "$rc" == 3 ]] || fail 'remote approve allowed'
# Canonical binding fields of pane.run: session, pane_id, command.
binding="$(jq -cnS --arg session demo --arg pane p1 --arg command 'echo hello' '{session:$session,pane_id:$pane,command:$command}' | tr -d '\r' | sha256sum | awk '{print $1}')"
run bash "$access" approve --id alice --action-id approved --binding "$binding"; [[ "$rc" == 0 ]] || fail 'local approval'
request alice "$alice_sid" pane.run --action-id approved --pane p1 --text 'echo hello'; ok; count 5 || fail 'approved action missing'
request alice "$alice_sid" pane.run --action-id approved --pane p1 --text 'echo hello'; ok; jq -e '.duplicate==true' "$tmp/out" >/dev/null || fail 'approved retry'
request alice "$alice_sid" pane.run --action-id approved2 --pane p1 --text 'echo hello'; expect approval_required 22; count 5 || fail 'approval reused'
connect carol; expect access_expired 20
run bash "$access" revoke --id alice; [[ "$rc" == 0 ]] || fail 'revoke'
request alice "$alice_sid" pane.send-text --action-id revoked --pane p1 --text 'echo hello'; expect access_revoked 19
connect alice --resume "$alice_sid"; expect access_revoked 19; count 5 || fail 'revoked action executed'
run bash "$ssh" unknown herdr v2 abcd; [[ "$rc" == 255 ]] || fail 'unknown key accepted'
for option in -L -R -D -W; do run bash "$ssh" "$option" x alice; [[ "$rc" == 255 ]] || fail "forward $option accepted"; done
denies="$(grep -c '"decision":"deny"' "$tmp/access/audit.jsonl" || true)"
run bash "$ssh" bob; expect invalid_argument 12
run bash "$ssh" bob herdr v1 abc; expect invalid_argument 12
[[ "$(grep -c '"decision":"deny"' "$tmp/access/audit.jsonl")" -ge $((denies + 2)) ]] || fail 'interactive or non-v2 login not audited deny'
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHRlc3Q= test\n' >"$tmp/key.pub"
run bash "$access" key-line --id bob --pubkey "$tmp/key.pub"; [[ "$rc" == 0 ]] && grep -q '^restrict,command=' "$tmp/out" || fail 'key-line missing restrict'
# Secret-looking client text must not appear in the response or audit.
run bash "$gateway" request --contract-version 2 --target bob --session demo --session-id "$bob_sid" --op panes.list --request-id 'sk-testsecret'
ok
! grep -Fq 'sk-testsecret' "$tmp/out" || fail 'response leaked request secret'
run bash "$access" audit verify; [[ "$rc" == 0 ]] || fail 'audit verify'
[[ -f "$tmp/access/audit.jsonl" ]] || fail 'audit missing'
! grep -Eq 'sess-[0-9a-f]{32}|sk-[A-Za-z0-9]+|token=|password=|secret=' "$tmp/access/audit.jsonl" || fail 'audit secret leak'
printf 'tamper\n' >>"$tmp/access/audit.jsonl"
run bash "$access" audit verify; [[ "$rc" == 7 ]] || fail 'audit tamper undetected'
scan=("$root"/scripts/herdr-*.sh)
[[ -f "${scan[0]}" && " ${scan[*]} " == *"/herdr-host.sh "* ]] || fail 'static scan found no herdr scripts'
if grep -nE 'nc -l|socat|ssh -[LRD]|listen\(|--bind([[:space:]=]|$)|0\.0\.0\.0' "${scan[@]}" >/dev/null; then fail 'listener construct found'; fi
# The scan itself must detect a listener construct.
printf 'socat TCP-LISTEN:1 -\n' >"$tmp/probe.sh"
grep -qE 'nc -l|socat|ssh -[LRD]|listen\(|--bind([[:space:]=]|$)|0\.0\.0\.0' "$tmp/probe.sh" || fail 'static scan is blind'
echo 'test-herdr-access: PASS'