#!/usr/bin/env bash
# Offline stand-in for `herdr-remote.sh poc --target T --session S`;
# never touches the network, SSH or Herdr.
# FAKE_REMOTE_RESULT: pass (default) | 3 | 4 | 5 | hostkey | unreachable | open
# (hostkey, unreachable, open: negative_auth fails and the remote exits 6)
# FAKE_REMOTE_LOG: when set, one line `called <args>` is appended per call.
set -euo pipefail
if [[ -n "${FAKE_REMOTE_LOG:-}" ]]; then
  printf 'called %s\n' "$*" >>"$FAKE_REMOTE_LOG"
fi
result="${FAKE_REMOTE_RESULT:-pass}"
case "$result" in
  pass)
    for c in negative_auth version session_list pane_list input output cleanup; do
      printf '{"case":"%s","ok":true,"detail":"fake %s ok"}\n' "$c" "$c"
    done
    printf '%s\n' '{"result":"PASS","code":0}'
    exit 0
    ;;
  3|4|5)
    printf '{"result":"FAIL","code":%s}\n' "$result"
    exit "$result"
    ;;
  hostkey|unreachable|open)
    case "$result" in
      hostkey) response='Host key verification failed.' ;;
      unreachable) response='ssh: connect to host host.example.ts.net port 22: Connection timed out' ;;
      open) response='herdr 0.9.1' ;;
    esac
    jq -cn --arg r "$response" '{step:"negative_auth",request:"ssh with public key, password and keyboard auth disabled",response:$r,ok:false}'
    printf '%s\n' '{"result":"FAIL","code":6}'
    exit 6
    ;;
  *)
    echo "fake-remote: unknown FAKE_REMOTE_RESULT ${result}" >&2
    exit 2
    ;;
esac
