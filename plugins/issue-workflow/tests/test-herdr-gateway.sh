#!/usr/bin/env bash
# Gateway contract tests use fake SSH; no Herdr service is required.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
gateway="$plugin_root/scripts/herdr-gateway.sh"
contract="$plugin_root/herdr-gateway-contract.json"
tmp="$(fixture_tmpdir claude-herdr-gateway-test)"
trap 'rm -rf "$tmp" || true' EXIT
mkdir -p "$tmp/bin"
export CLAUDE_ISSUE_SSH_BIN="$tmp/bin/ssh" SSH_FAKE_DIR="$tmp"
export CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS="$tmp/grants"
printf 'host remote\nworkspace.create demo\npane.run demo\nworkspace.close demo\n' >"$tmp/grants"
echo pass >"$tmp/mode"

cat >"$tmp/bin/ssh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
jq -cn '$ARGS.positional' --args -- "$@" | tr -d '\r' >>"$SSH_FAKE_DIR/ssh-calls.jsonl"
while [[ "${1:-}" == -o ]]; do shift 2; done
[[ "$1" == remote && "$2" == herdr ]] || exit 255
shift 2
[[ "$(cat "$SSH_FAKE_DIR/mode")" != auth_failed ]] || { echo 'Permission denied (publickey).' >&2; exit 255; }
[[ "$(cat "$SSH_FAKE_DIR/mode")" != herdr_missing ]] || { echo 'herdr is not recognized' >&2; exit 1; }
if [[ "${1:-}" == v2 && $# == 2 ]]; then
  encoded="${2//-/+}"; encoded="${encoded//_/\/}"
  while (( ${#encoded} % 4 )); do encoded+='='; done
  printf '%s' "$encoded" | base64 -d >"$SSH_FAKE_DIR/v2-envelope.json"
  fake_mode="$(cat "$SSH_FAKE_DIR/mode")"
  [[ "$fake_mode" != v2_lost ]] || exit 255
  if [[ "$fake_mode" == v2err:* ]]; then
    jq -cn --argjson envelope "$(cat "$SSH_FAKE_DIR/v2-envelope.json")" --arg code "${fake_mode#v2err:}" \
      '{contract:"herdr-remote-gateway",version:2,request_id:$envelope.request_id,op:$envelope.op,ok:false,action_id:$envelope.action_id,error:{code:$code,message:$code}}'
    exit 1
  fi
  jq -cn --argjson envelope "$(cat "$SSH_FAKE_DIR/v2-envelope.json")" \
    '{contract:"herdr-remote-gateway",version:2,request_id:$envelope.request_id,op:$envelope.op,ok:true,action_id:$envelope.action_id,result:{accepted:true}}'
  exit 0
fi
case "$*" in
  --version) printf 'herdr 0.9.1\r\n' ;;
  'session list') printf 'name status directory socket\r\ndemo running /work/demo /tmp/herdr-demo.sock\r\n' ;;
  '--session demo workspace list') echo '{"result":{"workspaces":[{"id":"w1"}]}}' ;;
  '--session demo pane list') echo '{"result":{"panes":[{"id":"p1"}]}}' ;;
  '--session demo agent list') echo '{"result":{"agents":[{"pane_id":"p1"}]}}' ;;
  '--session demo pane read p1 --source recent') printf 'hello\r\n' ;;
  '--session demo pane read p1 --source recent --format ansi --lines 25') printf '\033[31mred\033[0m\r\n' ;;
  '--session demo pane layout --pane p1') echo '{"result":{"width":80,"height":24}}' ;;
  '--session demo pane send-text p1 echo hello') echo '{"type":"ok"}' ;;
  '--session demo pane send-keys p1 enter ctrl-c') echo '{"type":"ok"}' ;;
  '--session demo pane resize --pane p1 --direction left --amount 0.25') echo '{"type":"ok"}' ;;
  '--session demo workspace create --label example --no-focus') echo '{"result":{"workspace":{"id":"w1"},"root_pane":{"id":"p1"}}}' ;;
  '--session demo pane run p1 echo hello') echo '{"type":"ok"}' ;;
  '--session demo workspace close w1') echo '{"type":"ok"}' ;;
  '--session demo pane read missing --source recent') echo '{"error":{"code":"not_found","message":"missing"}}'; exit 1 ;;
  '--session demo pane read broken --source recent') echo '{"error":{"code":"bad_request","message":"bad"}}'; exit 1 ;;
  *) echo "unexpected command: $*" >&2; exit 1 ;;
esac
SH
chmod +x "$tmp/bin/ssh"
fail() { echo "$*" >&2; exit 1; }
reset_calls() { rm -f "$tmp/ssh-calls.jsonl"; }
run_gateway() {
  local rc=0
  bash "$gateway" "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
  printf '%s' "$rc" >"$tmp/rc"
}
assert_ok() {
  [[ "$(cat "$tmp/rc")" == 0 ]] || fail "gateway $1 failed (exit $(cat "$tmp/rc")): $(cat "$tmp/out") $(cat "$tmp/err") $(cat "$tmp/ssh-calls.jsonl")"
  jq -e --arg op "$1" '.contract == "herdr-remote-gateway" and .version == 1 and .request_id == "req1" and .op == $op and .ok == true and (.result | type == "object")' "$tmp/out" >/dev/null || fail "invalid success: $(cat "$tmp/out")"
  [[ "$(wc -l <"$tmp/out")" -eq 1 ]] || fail 'response must be one JSON line'
}
assert_error() {
  local code="$1" exit_code="$2"
  [[ "$(cat "$tmp/rc")" == "$exit_code" ]] || fail "wrong exit for $code: $(cat "$tmp/rc") $(cat "$tmp/err")"
  jq -e --arg code "$code" '.contract == "herdr-remote-gateway" and .version == 1 and .ok == false and .error.code == $code and (.error.message | type == "string")' "$tmp/out" >/dev/null || fail "wrong error: $(cat "$tmp/out")"
  [[ "$(wc -l <"$tmp/out")" -eq 1 ]] || fail 'error must be one JSON line'
}
assert_v2_error() {
  local code="$1" exit_code="$2"
  [[ "$(cat "$tmp/rc")" == "$exit_code" ]] || fail "wrong exit for $code"
  jq -e --arg code "$code" '.contract == "herdr-remote-gateway" and .version == 2 and .ok == false and .error.code == $code' "$tmp/out" >/dev/null || fail "wrong v2 error"
}
request() { run_gateway request --contract-version 1 --op "$1" --target remote --request-id req1 "${@:2}"; }
assert_no_ssh() { [[ ! -s "$tmp/ssh-calls.jsonl" ]] || fail "unexpected SSH: $(cat "$tmp/ssh-calls.jsonl")"; }

[[ -x "$gateway" ]] || fail 'gateway must be executable'
bash -n "$gateway"
run_gateway capabilities
[[ "$(cat "$tmp/rc")" == 0 ]] || fail 'local capabilities failed'
jq -e --argjson count "$(jq '.operations|length' "$contract")" '.result.version == 2 and .result.supported_versions == [1,2] and (.result.operations | length) == $count' "$tmp/out" >/dev/null || fail 'capabilities missing operations'
jq -e '(.result.operations | index("pane.run") and index("pane.layout") and index("pane.send-text") and index("pane.send-keys") and index("pane.resize"))' "$tmp/out" >/dev/null || fail 'new operations missing from capabilities'
assert_no_ssh
run_gateway capabilities --target remote
[[ "$(cat "$tmp/rc")" == 0 ]] || fail 'remote capabilities failed'
jq -e '.result.transport == "ssh-key-private"' "$tmp/out" >/dev/null || fail 'capabilities transport missing'
jq -e '.[-2:] == ["herdr","--version"]' "$tmp/ssh-calls.jsonl" >/dev/null || fail 'capabilities must probe version'

reset_calls
request sessions.list
assert_ok sessions.list
jq -e '.result.sessions == [{id:"demo",name:"demo",status:"running"}]' "$tmp/out" >/dev/null || fail 'session text was not parsed'
for spec in 'workspaces.list .result.workspaces demo' 'panes.list .result.panes demo' 'agents.list .result.agents demo'; do
  read -r op path session <<<"$spec"
  request "$op" --session "$session"
  assert_ok "$op"
  jq -e "$path | length == 1" "$tmp/out" >/dev/null || fail "$op was not unwrapped"
done
request pane.read --session demo --pane p1
assert_ok pane.read
jq -e '.result == {pane_id:"p1",text:"hello",format:"text"}' "$tmp/out" >/dev/null || fail 'pane text was not wrapped'
reset_calls
request pane.read --session demo --pane p1 --format ansi --lines 25
assert_ok pane.read
jq -e '.result.format == "ansi" and (.result.text | contains("\u001b[31mred"))' "$tmp/out" >/dev/null || fail 'ANSI read missing'
jq -e '.[-9:] == ["pane","read","p1","--source","recent","--format","ansi","--lines","25"]' "$tmp/ssh-calls.jsonl" >/dev/null || fail 'ANSI read argv incorrect'
reset_calls
request pane.layout --session demo --pane p1
assert_ok pane.layout
jq -e '.result == {pane_id:"p1",layout:{result:{width:80,height:24}}}' "$tmp/out" >/dev/null || fail 'layout JSON missing'
jq -e '.[-4:] == ["pane","layout","--pane","p1"]' "$tmp/ssh-calls.jsonl" >/dev/null || fail 'layout argv incorrect'
request workspace.create --session demo --label example
assert_ok workspace.create
jq -e '.result.workspace.id == "w1" and .result.root_pane.id == "p1"' "$tmp/out" >/dev/null || fail 'workspace result was not unwrapped'
request pane.run --session demo --pane p1 --text 'echo hello'
assert_ok pane.run
jq -e '.result == {pane_id:"p1",accepted:true}' "$tmp/out" >/dev/null || fail 'pane run result missing'
request workspace.close --session demo --workspace w1
assert_ok workspace.close
jq -e '.result == {workspace_id:"w1",closed:true}' "$tmp/out" >/dev/null || fail 'workspace close result missing'
jq -es 'any(.[]; .[-4:] == ["workspace","create","--label","example"] )' "$tmp/ssh-calls.jsonl" >/dev/null 2>&1 && fail 'workspace create omitted --no-focus'
jq -es 'any(.[]; .[-5:] == ["workspace","create","--label","example","--no-focus"])' "$tmp/ssh-calls.jsonl" >/dev/null || fail 'workspace create must use --no-focus'

printf 'host remote\nworkspace.create demo\npane.run demo\nworkspace.close demo\npane.send-text demo\npane.send-keys demo\npane.resize demo\n' >"$tmp/grants"
for spec in 'pane.send-text --text' 'pane.send-keys --keys' 'pane.resize --direction'; do
  read -r op flag <<<"$spec"
  reset_calls
  case "$op" in
    pane.send-text) request "$op" --session demo --pane p1 "$flag" 'echo hello'; expected='["pane","send-text","p1","echo hello"]' ;;
    pane.send-keys) request "$op" --session demo --pane p1 "$flag" enter,ctrl-c; expected='["pane","send-keys","p1","enter","ctrl-c"]' ;;
    pane.resize) request "$op" --session demo --pane p1 "$flag" left --amount 0.25; expected='["pane","resize","--pane","p1","--direction","left","--amount","0.25"]' ;;
  esac
  assert_ok "$op"
  jq -e '.result == {pane_id:"p1",accepted:true}' "$tmp/out" >/dev/null || fail "$op result missing"
  jq -e --argjson expected "$expected" '.[-($expected|length):] == $expected' < <(tail -n 1 "$tmp/ssh-calls.jsonl") >/dev/null || fail "$op SSH argv incorrect"
done

for op in pane.send-text pane.send-keys pane.resize; do
  printf 'host remote\n' >"$tmp/grants"
  reset_calls
  case "$op" in
    pane.send-text) request "$op" --session demo --pane p1 --text hello ;;
    pane.send-keys) request "$op" --session demo --pane p1 --keys enter ;;
    pane.resize) request "$op" --session demo --pane p1 --direction left --amount 0.25 ;;
  esac
  assert_error unauthorized 14; assert_no_ssh
done
printf 'host remote\nworkspace.create demo\npane.run demo\nworkspace.close demo\npane.send-text demo\npane.send-keys demo\npane.resize demo\n' >"$tmp/grants"
for bad in '^' '&' '|' '<' '>' '%' '"' $'hello\nworld'; do
  reset_calls
  request pane.send-text --session demo --pane p1 --text "echo $bad"
  assert_error invalid_argument 12; assert_no_ssh
done
for bad in 'delete' 'enter,delete' 'enter,' ',enter' 'enter,,tab'; do
  reset_calls
  request pane.send-keys --session demo --pane p1 --keys "$bad"
  assert_error invalid_argument 12; assert_no_ssh
done
for bad in diagonal LEFT; do
  reset_calls
  request pane.resize --session demo --pane p1 --direction "$bad" --amount 0.25
  assert_error invalid_argument 12; assert_no_ssh
done
for bad in 0 0.009 0.91 1 1.0 nan; do
  reset_calls
  request pane.resize --session demo --pane p1 --direction left --amount "$bad"
  assert_error invalid_argument 12; assert_no_ssh
done
for args in '--format html' '--lines 0' '--lines 2001'; do
  reset_calls
  read -r flag value <<<"$args"
  request pane.read --session demo --pane p1 "$flag" "$value"
  assert_error invalid_argument 12; assert_no_ssh
done

reset_calls
run_gateway request --contract-version 3 --op sessions.list --target remote
assert_error unsupported_version 10; assert_no_ssh
reset_calls
run_gateway request --contract-version 2 --op pane.read --target remote --session demo --pane p1
assert_v2_error invalid_argument 12; assert_no_ssh
run_gateway request --contract-version 2 --op pane.send-text --target remote --session demo --session-id sid1 --pane p1 --text hello
assert_v2_error invalid_argument 12; assert_no_ssh
run_gateway request --contract-version 2 --op pane.send-text --target remote --session demo --session-id sid1 --action-id action1 --pane p1 --text 'echo hello' --request-id req2
[[ "$(cat "$tmp/rc")" == 0 ]] || fail 'v2 relay failed'
jq -e '.version == 2 and .ok == true and .action_id == "action1"' "$tmp/out" >/dev/null || fail 'v2 relay response missing'
jq -e '.version == 2 and .op == "pane.send-text" and .session == "demo" and .session_id == "sid1" and .action_id == "action1" and .request_id == "req2" and .args == {pane:"p1",text:"echo hello"}' "$tmp/v2-envelope.json" >/dev/null || fail 'v2 envelope incorrect'
jq -e '.[-2] == "v2" and (.[-1] | type == "string")' "$tmp/ssh-calls.jsonl" >/dev/null || fail 'v2 relay argv incorrect'
reset_calls
run_gateway request --contract-version 1 --op bogus --target remote
assert_error unknown_operation 11; assert_no_ssh
run_gateway request --contract-version 1 --op workflow.status --target remote --session demo --issue 434
assert_error unknown_operation 11; assert_no_ssh
run_gateway connect --target remote --session demo --issue 434
assert_v2_error invalid_argument 12; assert_no_ssh
run_gateway request --contract-version 2 --op workflow.status --target remote --session demo --session-id sid1 --issue 434 --issue 435
assert_v2_error invalid_argument 12; assert_no_ssh
run_gateway request --contract-version 2 --op workflow.status --target remote --session demo --session-id sid1 --issue 434 --request-id req2
[[ "$(cat "$tmp/rc")" == 0 ]] || fail 'workflow v2 relay failed'
jq -e '.op == "workflow.status" and .args == {issue:"434"}' "$tmp/v2-envelope.json" >/dev/null || fail 'workflow issue envelope incorrect'

# Queue operations (issue 491): v2-only options, validation before transport, error pass-through.
jq -e '(.result.operations | index("queue.list") and index("queue.events") and index("queue.enqueue") and index("queue.prioritize") and index("queue.pause") and index("queue.resume") and index("queue.cancel"))' < <(bash "$gateway" capabilities) >/dev/null || fail 'queue operations missing from capabilities'
job=q-0123456789abcdef
qreq() { run_gateway request --contract-version 2 --target remote --session demo --session-id sid1 --request-id req3 "$@"; }
reset_calls
qreq --op queue.enqueue --action-id act1 --repo owner/repo --issue 491 --workflow-mode AUTO --priority P1
[[ "$(cat "$tmp/rc")" == 0 ]] || fail "queue enqueue relay failed: $(cat "$tmp/out")"
jq -e '.op == "queue.enqueue" and .action_id == "act1" and .args == {repo:"owner/repo",issue:"491",mode:"AUTO",priority:"P1"}' "$tmp/v2-envelope.json" >/dev/null || fail 'queue enqueue envelope incorrect'
qreq --op queue.prioritize --action-id act2 --repo owner/repo --job-id "$job" --revision 3 --priority P0
[[ "$(cat "$tmp/rc")" == 0 ]] || fail 'queue prioritize relay failed'
jq -e '.args == {repo:"owner/repo",job:"q-0123456789abcdef",revision:"3",priority:"P0"}' "$tmp/v2-envelope.json" >/dev/null || fail 'queue prioritize envelope incorrect'
for op in queue.pause queue.resume queue.cancel; do
  qreq --op "$op" --action-id act3 --repo owner/repo --job-id "$job" --revision 7
  [[ "$(cat "$tmp/rc")" == 0 ]] || fail "$op relay failed"
  jq -e --arg op "$op" '.op == $op and .args == {repo:"owner/repo",job:"q-0123456789abcdef",revision:"7"}' "$tmp/v2-envelope.json" >/dev/null || fail "$op envelope incorrect"
done
qreq --op queue.events --repo owner/repo --after-seq 0
[[ "$(cat "$tmp/rc")" == 0 ]] || fail 'queue events relay failed'
jq -e '.args == {repo:"owner/repo",after_seq:"0"}' "$tmp/v2-envelope.json" >/dev/null || fail 'queue events envelope incorrect'
qreq --op queue.list
[[ "$(cat "$tmp/rc")" == 0 ]] || fail 'queue list relay failed'
jq -e '.op == "queue.list" and .args == {}' "$tmp/v2-envelope.json" >/dev/null || fail 'queue list envelope incorrect'
reset_calls
for args in '--repo owner' '--repo owner/re/po' '--repo own^er/repo' '--repo -' \
  '--job-id q-0123' '--job-id q-0123456789ABCDEF' '--job-id x-0123456789abcdef' \
  '--revision 0' '--revision 01' '--revision -1' '--revision 1234567890' \
  '--priority P4' '--priority p1' '--priority 1' \
  '--after-seq -1' '--after-seq 01' '--after-seq 1234567890' '--after-seq x'; do
  read -r flag value <<<"$args"
  base=(--repo owner/repo --job-id "$job" --revision 2 --priority P1)
  qargs=()
  for ((i = 0; i < ${#base[@]}; i += 2)); do
    [[ "${base[i]}" == "$flag" ]] || qargs+=("${base[i]}" "${base[i+1]}")
  done
  if [[ "$flag" == --after-seq ]]; then
    qreq --op queue.events --repo owner/repo "$flag" "$value"
  else
    qreq --op queue.prioritize --action-id act4 "${qargs[@]}" "$flag" "$value"
  fi
  assert_v2_error invalid_argument 12; assert_no_ssh
done
for flag in --repo --job-id --revision --priority --after-seq; do
  # Each queue option may appear only once.
  qreq --op queue.prioritize --action-id act4 --repo owner/repo --job-id "$job" --revision 2 --priority P1 --after-seq 1 "$flag" P1
  assert_v2_error invalid_argument 12; assert_no_ssh
done
for flag in --repo --job-id --revision --priority --after-seq; do
  qreq --op queue.list "$flag" ''
  assert_v2_error invalid_argument 12; assert_no_ssh
done
qreq --op queue.cancel --repo owner/repo --job-id "$job" --revision 2
assert_v2_error invalid_argument 12; assert_no_ssh
for spec in '--repo owner/repo' "--job-id $job" '--revision 2' '--priority P1' '--after-seq 5'; do
  read -r flag value <<<"$spec"
  run_gateway request --contract-version 1 --op sessions.list --target remote "$flag" "$value"
  assert_error invalid_argument 12; assert_no_ssh
  run_gateway connect --target remote --session demo "$flag" "$value"
  assert_v2_error invalid_argument 12; assert_no_ssh
done
for op in queue.list queue.events queue.enqueue queue.prioritize queue.pause queue.resume queue.cancel; do
  run_gateway request --contract-version 1 --op "$op" --target remote --session demo
  assert_error unknown_operation 11; assert_no_ssh
done
exit_code=30
for code in repo_not_allowed stale_revision job_started job_terminal queue_unavailable queue_refused; do
  echo "v2err:$code" >"$tmp/mode"
  qreq --op queue.pause --action-id act5 --repo owner/repo --job-id "$job" --revision 2
  assert_v2_error "$code" "$exit_code"
  jq -e '.action_id == "act5"' "$tmp/out" >/dev/null || fail "$code response lost action_id"
  exit_code=$((exit_code + 1))
done
echo v2_lost >"$tmp/mode"
qreq --op queue.cancel --action-id act6 --repo owner/repo --job-id "$job" --revision 2
assert_v2_error herdr_unavailable 16
jq -e '.error.retryable == true and .action_id == "act6" and .error.action_id == "act6"' "$tmp/out" >/dev/null || fail 'lost queue transport must stay retryable with action_id'
echo pass >"$tmp/mode"
reset_calls
for bad in '^' '&' '|' '"' '<' '>' '%'; do
  request pane.run --session demo --pane p1 --text "echo $bad"
  assert_error invalid_argument 12; assert_no_ssh
done
for bad in 8.8.8.8 example.com; do
  run_gateway request --contract-version 1 --op sessions.list --target "$bad"
  assert_error private_transport_required 15; assert_no_ssh
done
reset_calls
printf 'host remote\n' >"$tmp/grants"
request workspace.create --session demo --label example
assert_error unauthorized 14; assert_no_ssh
printf 'host remote\nworkspace.create other\n' >"$tmp/grants"
request workspace.create --session demo --label example
assert_error unauthorized 14; assert_no_ssh
printf 'host remote\nworkspace.create demo\npane.run demo\nworkspace.close demo\n' >"$tmp/grants"
echo auth_failed >"$tmp/mode"
for op in workspace.create pane.run; do
  reset_calls
  if [[ "$op" == workspace.create ]]; then request "$op" --session demo --label example; else request "$op" --session demo --pane p1 --text 'echo hello'; fi
  assert_error unauthenticated 13
  jq -es 'all(.[]; (join(" ") | test("workspace create|pane run") | not))' "$tmp/ssh-calls.jsonl" >/dev/null || fail 'action ran before auth'
done
echo herdr_missing >"$tmp/mode"
run_gateway capabilities --target remote
assert_error herdr_unavailable 16
echo pass >"$tmp/mode"
request pane.read --session demo --pane missing
assert_error not_found 17
request pane.read --session demo --pane broken
assert_error herdr_error 18

if grep -Eiq 'nc[[:space:]]+-l|socat|ssh[[:space:]]+-(L|R|D)|listen|herdr-agent\.sh|herdr-context\.sh|herdr-result\.sh|roles\.sh|work-packages' "$gateway"; then
  fail 'gateway contains a forbidden listener, forward, or orchestration reference'
fi
grep -Fq 'herdr-remote.sh' "$gateway" || fail 'gateway must use remote transport'
echo 'test-herdr-gateway: PASS'
