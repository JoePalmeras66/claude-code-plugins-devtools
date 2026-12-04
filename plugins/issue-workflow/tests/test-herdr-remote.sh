#!/usr/bin/env bash
# Remote discovery and PoC contract with fake SSH and local fake Herdr.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
remote_sh="$plugin_root/scripts/herdr-remote.sh"
fake_herdr="$plugin_root/tests/fakes/herdr"
jq --version >/dev/null 2>&1 || { echo 'jq is required' >&2; exit 1; }
[[ -x "$remote_sh" && -x "$fake_herdr" ]] || { echo 'remote script and fake Herdr must be executable' >&2; exit 1; }
bash -n "$remote_sh"

tmp="$(fixture_tmpdir claude-herdr-remote-test)"
trap 'rm -rf "$tmp" || true' EXIT
mkdir -p "$tmp/bin" "$tmp/herdr"
export HERDR_FAKE_DIR="$tmp/herdr"
export CLAUDE_ISSUE_HERDR_BIN="$fake_herdr"
export CLAUDE_ISSUE_SSH_BIN="$tmp/bin/ssh"
export SSH_FAKE_DIR="$tmp"

cat >"$tmp/bin/ssh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
jq -cn '$ARGS.positional' --args -- "$@" | tr -d '\r' >>"$SSH_FAKE_DIR/ssh-calls.jsonl"
negative=false
while [[ "${1:-}" == -o ]]; do
  [[ "$2" == PubkeyAuthentication=no ]] && negative=true
  shift 2
done
target="$1"; shift
[[ "$target" == remote ]] || { echo 'unreachable' >&2; exit 255; }
[[ "$negative" == false ]] || {
  if [[ "$(cat "$SSH_FAKE_DIR/mode")" == negative_accepted ]]; then echo 'herdr 0.9.1'; exit 0; fi
  echo 'Permission denied (publickey).' >&2; exit 255
}
mode="$(cat "$SSH_FAKE_DIR/mode")"
[[ "$mode" != auth_failed ]] || { echo 'Permission denied (publickey).' >&2; exit 255; }
[[ "$mode" != herdr_missing ]] || { echo 'herdr is not recognized' >&2; exit 1; }
[[ "$1" == herdr ]] || exit 1
shift
case "$*" in
  --version) echo 'herdr 0.9.1' ;;
  'session list')
    if [[ "$mode" == session_stopped ]]; then echo 'demo stopped'; else echo 'demo running'; fi ;;
  '--session demo pane list') echo '{"id":"cli:pane:list","result":{"panes":[]}}' ;;
  'status --json') printf '{"status":"ok"}\r\n' ;;
  '--session demo pane run w1:p1 echo hello world') echo '{"type":"ok"}' ;;
  '--session demo pane send-text w1:p1 echo hello world') echo '{"type":"ok"}' ;;
  '--session demo workspace create --label '*)
    label="$6"
    [[ "$5" == --label && "$7" == --no-focus && "$label" == iw-remote-poc-* ]] || exit 1
    printf '{"result":{"workspace":{"workspace_id":"ws-poc"},"root_pane":{"pane_id":"w1:p1"}}}\n' ;;
  '--session demo pane run w1:p1 echo IW_REMOTE_POC_'*)
    printf '%s\n' "${6#echo }" >"$SSH_FAKE_DIR/marker" ;;
  '--session demo pane wait-output w1:p1 --match IW_REMOTE_POC_'*' --timeout '*)
    # Herdr 0.9.1 requires --match or --regex; the match must be the pane run marker.
    [[ "$7" == "$(cat "$SSH_FAKE_DIR/marker")" && "$9" =~ ^[1-9][0-9]*$ ]] || exit 1
    echo '{"type":"ok"}' ;;
  '--session demo pane wait-output'*)
    echo 'error: missing required --match or --regex' >&2; exit 2 ;;
  '--session demo pane read w1:p1 --source recent')
    marker="$(cat "$SSH_FAKE_DIR/marker")"
    case "$mode" in
      nonce_absent) echo 'other output' ;;
      echo_only) echo "PS C:/> echo $marker" ;;
      *) printf 'PS C:/> echo %s\r\n%s\r\n' "$marker" "$marker" ;;
    esac ;;
  '--session demo workspace close ws-poc')
    [[ "$mode" != close_failed ]] || { echo 'close failed' >&2; exit 1; }
    echo '{"type":"workspace_closed"}' ;;
  *) echo "unexpected ssh command: $*" >&2; exit 1 ;;
esac
SH
chmod +x "$tmp/bin/ssh"

fail() { echo "$*" >&2; exit 1; }
run_remote() {
  set +e
  bash "$remote_sh" "$@" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
}
assert_result() {
  [[ "$rc" -eq "$1" ]] || fail "expected exit $1, got $rc: $(cat "$tmp/err")"
  jq -e --argjson code "$1" '.code == $code and .result == (if $code == 0 then "PASS" else "FAIL" end)' \
    < <(tail -n 1 "$tmp/out") >/dev/null || fail "wrong final result: $(cat "$tmp/out")"
}
calls() { [[ -f "$tmp/ssh-calls.jsonl" ]] && jq -r 'join(" ")' "$tmp/ssh-calls.jsonl" | tr -d '\r' || :; }
reset_calls() { rm -f "$tmp/ssh-calls.jsonl" "$tmp/marker"; }

echo pass >"$tmp/mode"
run_remote exec --target remote -- status --json
[[ "$rc" -eq 0 && "$(cat "$tmp/out")" == '{"status":"ok"}' ]] || fail "exec must pass through stdout without CR (exit $rc, out: $(cat "$tmp/out"), err: $(cat "$tmp/err"))"
jq -e 'length == 10 and .[0:6] == ["-o","BatchMode=yes","-o","LogLevel=ERROR","-o","ConnectTimeout=10"] and
  .[6:] == ["remote","herdr","status","--json"]' "$tmp/ssh-calls.jsonl" >/dev/null ||
  fail 'exec must use the existing SSH transport and preserve arguments'

reset_calls
run_remote exec --target remote --session demo -- pane list
[[ "$rc" -eq 0 ]] || fail 'exec with session must succeed'
jq -e '.[6:] == ["remote","herdr","--session","demo","pane","list"]' "$tmp/ssh-calls.jsonl" >/dev/null ||
  fail 'exec must pass the session and Herdr arguments unchanged'

reset_calls
run_remote exec --target remote --session demo -- pane run w1:p1 'echo hello world'
[[ "$rc" -eq 0 ]] || fail 'exec must allow safe echo payloads'
jq -e '.[6:] == ["remote","herdr","--session","demo","pane","run","w1:p1","echo hello world"]' "$tmp/ssh-calls.jsonl" >/dev/null ||
  fail 'exec must preserve a safe echo payload as one argument'

reset_calls
run_remote exec --target remote --session demo -- pane send-text w1:p1 'echo hello world'
[[ "$rc" -eq 0 ]] || fail 'exec must allow safe send-text payloads'
jq -e '.[-4:] == ["pane","send-text","w1:p1","echo hello world"]' "$tmp/ssh-calls.jsonl" >/dev/null ||
  fail 'exec must preserve send-text payload as one argument'
for bad in '&' '|' '<' '>' '%' '^' '"' $'hello\nworld'; do
  reset_calls
  run_remote exec --target remote --session demo -- pane send-text w1:p1 "echo $bad"
  [[ "$rc" -eq 2 && ! -f "$tmp/ssh-calls.jsonl" ]] || fail "unsafe send-text argument must fail before SSH: $bad"
done

for case_name in auth_failed herdr_missing; do
  reset_calls
  echo "$case_name" >"$tmp/mode"
  run_remote exec --target remote -- status --json
  case "$case_name" in
    auth_failed) [[ "$rc" -eq 3 ]] || fail 'exec must map SSH authentication failure to exit 3' ;;
    herdr_missing) [[ "$rc" -eq 4 ]] || fail 'exec must map unavailable Herdr to exit 4' ;;
  esac
  [[ "$(wc -l <"$tmp/ssh-calls.jsonl")" -eq 1 ]] || fail 'exec must make exactly one SSH call'
done

echo pass >"$tmp/mode"
for bad in 'a&b' '^' '|' '"' '<' '>' '%'; do
  reset_calls
  run_remote exec --target remote -- pane run "$bad"
  [[ "$rc" -eq 2 && ! -f "$tmp/ssh-calls.jsonl" ]] || fail "unsafe exec argument must fail before SSH: $bad"
done

reset_calls
run_remote exec --target remote --
[[ "$rc" -eq 2 && ! -f "$tmp/ssh-calls.jsonl" ]] || fail 'exec requires a Herdr command'

# Local transport: --target local executes Herdr directly, never through SSH.
cat >"$tmp/bin/local-herdr" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
jq -cn '$ARGS.positional' --args -- "$@" | tr -d '\r' >>"$SSH_FAKE_DIR/local-calls.jsonl"
case "$(cat "$SSH_FAKE_DIR/mode")" in
  herdr_missing) echo 'herdr failed' >&2; exit 1 ;;
  *) printf '{"status":"ok"}\r\n' ;;
esac
SH
chmod +x "$tmp/bin/local-herdr"
reset_calls; rm -f "$tmp/local-calls.jsonl"
PATH="$tmp/bin:$PATH" CLAUDE_ISSUE_HERDR_REMOTE_BIN=local-herdr run_remote exec --target local -- status --json
[[ "$rc" -eq 0 && "$(cat "$tmp/out")" == '{"status":"ok"}' ]] ||
  fail "local exec must pass through stdout without CR (exit $rc, out: $(cat "$tmp/out"), err: $(cat "$tmp/err"))"
[[ ! -f "$tmp/ssh-calls.jsonl" ]] || fail 'local exec must not call SSH'
jq -e '. == ["status","--json"]' "$tmp/local-calls.jsonl" >/dev/null || fail 'local exec must preserve Herdr arguments'

rm -f "$tmp/local-calls.jsonl"
PATH="$tmp/bin:$PATH" CLAUDE_ISSUE_HERDR_REMOTE_BIN=local-herdr run_remote exec --target local --session demo -- pane run w1:p1 'echo hello world'
[[ "$rc" -eq 0 && ! -f "$tmp/ssh-calls.jsonl" ]] || fail 'local exec with session must succeed without SSH'
jq -e '. == ["--session","demo","pane","run","w1:p1","echo hello world"]' "$tmp/local-calls.jsonl" >/dev/null ||
  fail 'local exec must pass the session and a safe payload unchanged'

rm -f "$tmp/local-calls.jsonl"
echo herdr_missing >"$tmp/mode"
PATH="$tmp/bin:$PATH" CLAUDE_ISSUE_HERDR_REMOTE_BIN=local-herdr run_remote exec --target local -- status --json
[[ "$rc" -eq 4 && ! -f "$tmp/ssh-calls.jsonl" ]] || fail "local Herdr failure must map to exit 4 (got $rc)"
echo pass >"$tmp/mode"

rm -f "$tmp/local-calls.jsonl"
PATH="$tmp/bin:$PATH" CLAUDE_ISSUE_HERDR_REMOTE_BIN=local-herdr run_remote exec --target local -- pane run 'a&b'
[[ "$rc" -eq 2 && ! -f "$tmp/local-calls.jsonl" ]] || fail 'unsafe local exec argument must fail before execution'

echo pass >"$tmp/mode"
run_remote poc --target remote --session demo
assert_result 0
[[ "$(wc -l <"$tmp/out")" -eq 8 ]] || fail 'PoC must report seven steps and a result'
jq -es 'map(.step // empty) == ["negative_auth","version","session_list","pane_list","input","output","cleanup"] and
  (map(select(has("step")) | .ok) | all)' "$tmp/out" >/dev/null || fail 'PoC steps must all pass'
[[ "$(calls | grep -c 'workspace close ws-poc')" -eq 1 ]] || fail 'PoC workspace must close once'
calls | grep -Eq 'pane wait-output w1:p1 --match IW_REMOTE_POC_[0-9]+ --timeout 15000$' ||
  fail 'wait-output must pass --match <marker> and --timeout'

for case_name in auth_failed negative_accepted herdr_missing session_stopped nonce_absent echo_only close_failed; do
  reset_calls
  echo "$case_name" >"$tmp/mode"
  run_remote poc --target remote --session demo
  case "$case_name" in
    auth_failed) assert_result 3 ;;
    negative_accepted) assert_result 6 ;;
    herdr_missing|session_stopped) assert_result 4 ;;
    nonce_absent|echo_only|close_failed)
      assert_result 5
      [[ "$(calls | grep -c 'workspace close ws-poc')" -eq 1 ]] || fail 'workspace close must be attempted'
      [[ "$(jq -r '.step' < <(tail -n 2 "$tmp/out" | head -n 1))" == cleanup ]] || fail 'cleanup must precede final result' ;;
  esac
done

for bad in 'bad&host' 'name|cmd' 'name space'; do
  reset_calls
  run_remote poc --target "$bad" --session demo
  [[ "$rc" -eq 2 && ! -f "$tmp/ssh-calls.jsonl" ]] || fail 'invalid target must fail before SSH'
  run_remote poc --target remote --session "$bad"
  [[ "$rc" -eq 2 && ! -f "$tmp/ssh-calls.jsonl" ]] || fail 'invalid session must fail before SSH'
done

reset_calls
echo pass >"$tmp/mode"
printf '%s\t%s\t%s\t%s\n' '--version' 0 'herdr 0.9.1\n' '' >"$tmp/herdr/scenario"
printf '%s\t%s\t%s\t%s\n' 'status --json' 0 '{"client":{"version":"0.9.1"},"server":{"version":"0.9.1","running":true},"protocol":22}\n' '' >>"$tmp/herdr/scenario"
printf '%s\t%s\t%s\t%s\n' 'plugin list --json' 0 '{"plugins":[]}\n' '' >>"$tmp/herdr/scenario"
printf '%s\t%s\t%s\t%s\n' 'api schema --json' 0 '{"title":"x","protocol":22,"schema_version":1,"schemas":{"event":{},"request":{}}}\n' '' >>"$tmp/herdr/scenario"
run_remote inventory --target unreachable
[[ "$rc" -eq 0 ]] || fail "inventory failed: $(cat "$tmp/err")"
jq -e '.interfaces | map(select(.name == "http_api" or .name == "ssh_cli")) |
  all(.status == "unavailable" and .response == null)' "$tmp/out" >/dev/null || fail 'unreachable interfaces must be unavailable'
jq -e '.interfaces | all(if .status == "available" then .response != null and .response != "" else true end)' "$tmp/out" >/dev/null || fail 'available requires response'
jq -e '.interfaces[] | select(.name == "socket_api") | .status == "available" and .request == "herdr api schema --json" and
  .response == {protocol:22,schema_version:1,schemas:["event","request"]}' "$tmp/out" >/dev/null ||
  fail 'socket schema must be probed with --json and summarized'

# Simulate MSYS and a WSL distro that exceeds the bounded probe.
cat >"$tmp/bin/uname" <<'SH'
#!/usr/bin/env bash
echo MINGW64_NT
SH
cat >"$tmp/bin/wsl.exe" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == -l ]]; then echo Ubuntu; else sleep 3; fi
SH
chmod +x "$tmp/bin/uname" "$tmp/bin/wsl.exe"
PATH="$tmp/bin:$PATH" CLAUDE_ISSUE_HERDR_REMOTE_TIMEOUT_S=1 run_remote inventory
[[ "$rc" -eq 0 ]] || fail "WSL inventory failed: $(cat "$tmp/err")"
jq -e '.runtime.wsl | any(.name == "Ubuntu" and .status == "unknown")' "$tmp/out" >/dev/null || fail 'WSL timeout must be unknown'

# Real wsl.exe lists UTF-16LE with CRLF and its distro probe reads stdin; every distro must survive.
cat >"$tmp/bin/wsl.exe" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == -l ]]; then printf 'd\0o\0c\0k\0e\0r\0\r\0\n\0U\0b\0u\0n\0t\0u\0\r\0\n\0'; exit 0; fi
cat >/dev/null
[[ "$2" == Ubuntu ]]
SH
if command -v iconv >/dev/null 2>&1; then
  PATH="$tmp/bin:$PATH" run_remote inventory
  [[ "$rc" -eq 0 ]] || fail "UTF-16 WSL inventory failed: $(cat "$tmp/err")"
  jq -e '.runtime.wsl == [{name:"docker",status:"unavailable"},{name:"Ubuntu",status:"available"}]' "$tmp/out" >/dev/null ||
    fail "UTF-16 WSL list must keep every distro: $(jq -c .runtime.wsl "$tmp/out")"
fi

code="$(cat "$remote_sh")"
if grep -Eq 'machine[[:space:]]+add|--machine|sshd_config|authorized_keys|AppData' <<<"$code"; then
  fail 'remote script contains a forbidden Herdr or SSH configuration path'
fi
if grep -v 'wsl.exe -d' "$remote_sh" | grep -Fq 'command -v herdr'; then
  fail 'local Herdr must not be resolved directly'
fi
grep -Fq 'bash "$herdr_sh"' "$remote_sh" || fail 'local Herdr must use herdr.sh'
echo 'test-herdr-remote: PASS'
