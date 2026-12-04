#!/usr/bin/env bash
# Opt-in, read-only evidence from a real Windows Herdr host.
set -euo pipefail

if [[ -z "${CLAUDE_ISSUE_HERDR_ACCESS_LIVE_TARGET:-}" ]]; then
  echo 'SKIP herdr-access-live: CLAUDE_ISSUE_HERDR_ACCESS_LIVE_TARGET unset'
  exit 0
fi

target="$CLAUDE_ISSUE_HERDR_ACCESS_LIVE_TARGET"
identity_a="${CLAUDE_ISSUE_HERDR_ACCESS_LIVE_IDENTITY_A:-}"
identity_b="${CLAUDE_ISSUE_HERDR_ACCESS_LIVE_IDENTITY_B:-}"
session="${CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION:-}"
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
gateway="$plugin_root/scripts/herdr-gateway.sh"
failed=0

# Evidence contains only fixed descriptions and booleans. Never echo SSH or gateway output:
# it can contain keys, tokens, session IDs, or local pipe/socket names.
evidence() {
  local check="$1" ok="$2" detail="$3"
  [[ "$ok" == true ]] || failed=1
  jq -cn --arg check "$check" --arg detail "$detail" --argjson ok "$ok" \
    '{check:$check,detail:$detail,ok:$ok}'
}
safe_target() { [[ "$1" =~ ^[A-Za-z0-9._@:-]+$ ]]; }
ssh_probe() {
  ssh -o BatchMode=yes -o LogLevel=ERROR -o ConnectTimeout=10 \
    -o ConnectionAttempts=1 "$@" 2>/dev/null
}
gateway_call() {
  local rc=0
  reply="$(bash "$gateway" "$@" 2>/dev/null)" || rc=$?
  reply="${reply//$'\r'/}"
  return "$rc"
}
json_ok() { jq -e "$1" >/dev/null 2>&1 <<<"$reply"; }
json_error() { jq -e --arg code "$1" '.ok == false and .error.code == $code' >/dev/null 2>&1 <<<"$reply"; }

if ! safe_target "$target"; then
  evidence target false 'invalid SSH target syntax'
  exit 1
fi

# The three commands are fixed strings; no input is embedded in remote shell text.
netstat='' tasklist='' sshd_config=''
netstat="$(ssh_probe "$target" netstat -ano -p TCP)" && netstat_rc=0 || netstat_rc=$?
tasklist="$(ssh_probe "$target" tasklist /FO CSV /NH)" && tasklist_rc=0 || tasklist_rc=$?
sshd_config="$(ssh_probe "$target" sshd -T)" && sshd_rc=0 || sshd_rc=$?

if (( netstat_rc == 0 && tasklist_rc == 0 )); then
  if awk -v tasks="$tasklist" '
    BEGIN {
      n=split(tasks,rows,"\n")
      for (i=1;i<=n;i++) {
        split(rows[i],fields,"\",\"")
        name=tolower(fields[1]); gsub(/^"|"$/, "", name)
        pid=fields[2]; gsub(/[^0-9]/, "", pid)
        if (name ~ /^herdr(\.exe)?$/ && pid != "") herdr[pid]=1
      }
    }
    # netstat localizes the state column (LISTENING, ABHOEREN, ...); a listening
    # TCP row is recognized by its unspecified foreign address instead.
    $1 == "TCP" && ($3 == "0.0.0.0:0" || $3 == "[::]:0") {
      pid=$NF; gsub(/\r/, "", pid)
      if (pid in herdr) bad=1
    }
    END {exit bad ? 1 : 0}
  ' <<<"$netstat"; then
    evidence herdr_tcp_listener true 'no Herdr process owns a TCP LISTENING endpoint'
  else
    evidence herdr_tcp_listener false 'Herdr process owns a TCP LISTENING endpoint'
  fi
else
  evidence herdr_tcp_listener false 'netstat or tasklist probe failed'
fi

if (( netstat_rc == 0 && tasklist_rc == 0 && sshd_rc == 0 )) &&
   SSHD_CONFIG="$sshd_config" awk -v tasks="$tasklist" '
     BEGIN {
       # ENVIRON avoids awk -v escape processing of Windows paths in sshd -T.
       config=ENVIRON["SSHD_CONFIG"]; gsub(/\r/, "", config)
       n=split(tasks,rows,"\n")
       for (i=1;i<=n;i++) {
         split(rows[i],fields,"\",\"")
         name=tolower(fields[1]); gsub(/^"|"$/, "", name)
         pid=fields[2]; gsub(/[^0-9]/, "", pid)
         if (name ~ /^sshd(\.exe)?$/ && pid != "") sshd[pid]=1
       }
       n=split(config,rows,"\n")
       for (i=1;i<=n;i++) if (rows[i] ~ /^port[ \t]+[0-9]+[ \t]*\r?$/) {
         split(rows[i],fields,/[ \t]+/); ports[fields[2]]=1
       }
     }
     $1 == "TCP" && ($3 == "0.0.0.0:0" || $3 == "[::]:0") {
       pid=$NF; gsub(/\r/, "", pid)
       if (pid in sshd) {
         local=$2; sub(/^.*:/, "", local)
         if (local in ports) found=1
       }
     }
     END {exit found ? 0 : 1}
   ' <<<"$netstat"; then
  evidence sshd_listener true 'sshd owns a TCP listener on its configured port'
else
  evidence sshd_listener false 'sshd listener or configured port could not be verified'
fi

keyless_rc=0
ssh_probe -o PubkeyAuthentication=no -o PasswordAuthentication=no \
  -o KbdInteractiveAuthentication=no -o PreferredAuthentications=none \
  -o NumberOfPasswordPrompts=0 "$target" exit >/dev/null || keyless_rc=$?
if (( keyless_rc == 255 )); then
  evidence keyless_ssh true 'SSH refused a connection with all key and password authentication disabled'
else
  evidence keyless_ssh false 'key-less SSH was not refused with an authentication error'
fi

if [[ -z "$identity_a" || -z "$identity_b" ]]; then
  jq -cn '{check:"identities",detail:"identity targets unset",skipped:true,ok:true}'
  exit "$failed"
fi
if ! safe_target "$identity_a" || ! safe_target "$identity_b" || [[ -z "$session" || ! "$session" =~ ^[A-Za-z0-9._@:-]+$ ]]; then
  evidence identities false 'identity targets or live session are invalid'
  exit 1
fi

# A forced-command key with restrict must reject forwarding. timeout bounds the
# temporary -L attempt so a misconfigured server cannot leave it running.
for pair in a b; do
  if [[ "$pair" == a ]]; then identity="$identity_a"; else identity="$identity_b"; fi
  forward_rc=0
  # -W opens a forwarding channel immediately, avoiding a misleading pass
  # from -L alone (which only allocates a local listener until first use).
  forward_error="$(timeout 10 ssh -o BatchMode=yes -o LogLevel=ERROR -o ConnectTimeout=5 \
    -o ExitOnForwardFailure=yes -L 127.0.0.1:0:127.0.0.1:1 \
    -W 127.0.0.1:1 "$identity" 2>&1 >/dev/null)" || forward_rc=$?
  if (( forward_rc == 255 )) && [[ "$forward_error" == *'administratively prohibited'* ]]; then
    evidence "identity_${pair}_forwarding" true 'identity forwarding channel was administratively refused'
  else
    evidence "identity_${pair}_forwarding" false 'identity forwarding refusal was not verified'
  fi
done

if gateway_call connect --target "$identity_a" --session "$session" &&
   json_ok '.ok == true and .version == 2 and (.result.session_id | type == "string" and length > 0)'; then
  sid_a="$(jq -r '.result.session_id' <<<"$reply")"
  evidence identity_a_connect true 'first identity connected through gateway v2'
else
  evidence identity_a_connect false 'first identity could not connect through gateway v2'
  exit 1
fi
if gateway_call connect --target "$identity_b" --session "$session" &&
   json_ok '.ok == true and .version == 2 and (.result.session_id | type == "string" and length > 0)'; then
  sid_b="$(jq -r '.result.session_id' <<<"$reply")"
  evidence identity_b_connect true 'second identity connected through gateway v2'
else
  evidence identity_b_connect false 'second identity could not connect through gateway v2'
  exit 1
fi

for pair in a b; do
  if [[ "$pair" == a ]]; then identity="$identity_a"; sid="$sid_a"; else identity="$identity_b"; sid="$sid_b"; fi
  if gateway_call request --contract-version 2 --op sessions.list --target "$identity" \
      --session "$session" --session-id "$sid" &&
     json_ok '.ok == true and (.result.sessions | type == "array")'; then
    evidence "identity_${pair}_read" true 'identity was allowed a read operation'
  else
    evidence "identity_${pair}_read" false 'identity read operation failed'
  fi
done

if gateway_call request --contract-version 2 --op workspace.create --target "$identity_b" \
    --session "$session" --session-id "$sid_b" --action-id access-live-denied \
    --label access-live-denied; then
  evidence identity_b_deny false 'second identity was allowed an administrative action'
elif json_error unauthorized; then
  evidence identity_b_deny true 'second identity was denied an administrative action before execution'
else
  evidence identity_b_deny false 'administrative action denial was not verified'
fi

# A denied action is retried with the same action ID. Neither request may reach
# Herdr, so this checks stable denial without changing a workspace or pane.
if gateway_call request --contract-version 2 --op workspace.create --target "$identity_b" \
    --session "$session" --session-id "$sid_b" --action-id access-live-denied \
    --label access-live-denied; then
  evidence duplicate_action false 'repeated denied action was allowed'
elif json_error unauthorized; then
  evidence duplicate_action true 'repeated action ID remained denied without Herdr execution'
else
  evidence duplicate_action false 'repeated denied action response changed'
fi

if gateway_call connect --target "$identity_a" --session "$session" --resume "$sid_a" &&
   jq -e --arg sid "$sid_a" '.ok == true and .result.resumed == true and .result.session_id == $sid' \
     >/dev/null 2>&1 <<<"$reply"; then
  evidence reconnect true 'first identity resumed the same gateway session'
else
  evidence reconnect false 'first identity could not resume its gateway session'
fi
if gateway_call connect --target "$identity_b" --session "$session" --resume "$sid_a"; then
  evidence cross_identity_resume false 'second identity resumed another identity session'
elif json_error session_mismatch; then
  evidence cross_identity_resume true 'cross-identity resume was denied'
else
  evidence cross_identity_resume false 'cross-identity resume denial was not verified'
fi

exit "$failed"
