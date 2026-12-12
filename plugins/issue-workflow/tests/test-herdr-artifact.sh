#!/usr/bin/env bash
# Offline tests for the Herdr artifact spike (#469): contract check, bridge
# policy, tailnet preflight, probe page and PoC status. Never touches the
# network, Tailscale, SSH or Herdr; no listener is started.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
tmp="$(fixture_tmpdir herdr-artifact-test)"
trap 'rm -rf "${tmp:?}"' EXIT
artifact="$plugin_root/scripts/herdr-artifact.sh"
contract="$plugin_root/herdr-artifact-contract.json"
doc="$plugin_root/herdr-artifact.md"
fixtures="$plugin_root/tests/fixtures/herdr-artifact"
fail() { echo "test-herdr-artifact: $*" >&2; exit 1; }
run() { rc=0; "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?; }
code_of() { jq -r --arg c "$1" '.negative_codes[$c].exit' "$contract"; }
expect() {
  local want
  want="$(code_of "$1")"
  [[ "$rc" == "$want" ]] && jq -e --arg code "$1" 'select(.error != null) | .error.code == $code' "$tmp/out" >/dev/null ||
    fail "expected $1/$want, got $rc: $(cat "$tmp/out") $(cat "$tmp/err")"
}
ok() { [[ "$rc" == 0 ]] && jq -e 'select(.ok != null) | .ok == true' "$tmp/out" >/dev/null || fail "expected success, got $rc: $(cat "$tmp/out") $(cat "$tmp/err")"; }

[[ -f "$artifact" && -f "$contract" && -f "$doc" ]] || fail 'owned files missing'
[[ -x "$artifact" && -x "$0" ]] || [[ "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* ]] || fail 'scripts must be executable'
bash -n "$artifact"
bash -n "$fixtures/fake-tailscale.sh"
bash -n "$fixtures/fake-remote.sh"

# Read-only stand-in for `ssh -G`: echoes the host part as the resolved hostname.
cat >"$tmp/fake-ssh.sh" <<'SSH'
#!/usr/bin/env bash
[[ "${1:-}" == -G ]] || { echo 'fake-ssh: only -G is supported' >&2; exit 2; }
printf 'user x\nhostname %s\nport 22\n' "${2##*@}"
SSH
export CLAUDE_ISSUE_SSH_BIN="$tmp/fake-ssh.sh"
chmod +x "$tmp/fake-ssh.sh"
export CLAUDE_ISSUE_TAILSCALE_BIN="$fixtures/fake-tailscale.sh"
export CLAUDE_ISSUE_ARTIFACT_REMOTE_SCRIPT="$fixtures/fake-remote.sh"
export FAKE_REMOTE_LOG="$tmp/remote.log"
remote_calls() { [[ -f "$tmp/remote.log" ]] && wc -l <"$tmp/remote.log" | tr -d ' ' || echo 0; }

# --- contract-check on the shipped contract (AC-1, AC-2, AC-4, V-3) ---
run bash "$artifact" contract-check; ok
jq -e '[.platforms[] as $p | .capabilities[] as $c | .matrix[$p][$c].status] | length == 35 and all(. != "unknown")' "$contract" >/dev/null ||
  fail 'matrix must have 35 cells and no unknown'
jq -e '.bridge.bind == "127.0.0.1" and (.bridge.allowed_ops | index("pane.run") == null)' "$contract" >/dev/null || fail 'bridge policy'
jq -e '.alternatives | length > 0 and all(.status == "needs_approval")' "$contract" >/dev/null || fail 'alternatives'
jq -e '.evidence | length > 0 and all(.head | test("^[0-9a-f]{40}$")) and all(.result | IN("PASS","FAIL","BLOCKED"))' "$contract" >/dev/null ||
  fail 'evidence rows'
# Every evidence head is a commit of this repository and an ancestor of HEAD,
# never a transient merge commit of a deleted branch (V-3).
if git -C "$plugin_root" rev-parse --verify -q HEAD >/dev/null 2>&1; then
  while IFS= read -r ev_head; do
    git -C "$plugin_root" merge-base --is-ancestor "$ev_head" HEAD 2>/dev/null ||
      fail "evidence head $ev_head is not an ancestor of HEAD"
  done < <(jq -r '.evidence[].head' "$contract" | tr -d '\r' | sort -u)
fi
jq -e '.decision.path | IN("native","bridge","blocked")' "$contract" >/dev/null || fail 'decision path'
# Unreachable platforms are never supported from docs alone.
jq -e '[.matrix.claude_desktop_macos, .matrix.claude_ios, .matrix.claude_android | .[] | .status] | all(. != "supported")' "$contract" >/dev/null ||
  fail 'unreachable platform marked supported'

# --- contract-check on mutated copies ---
mutate() {
  jq "$1" "$contract" >"$tmp/mutated.json"
  run bash "$artifact" contract-check --file "$tmp/mutated.json"
  expect contract_invalid
  jq -e --arg want "$2" '.error.details | any(contains($want))' "$tmp/out" >/dev/null || fail "mutation '$1' lacks detail '$2': $(cat "$tmp/out")"
}
mutate 'del(.matrix.claude_web.terminal)' 'missing cell claude_web.terminal'
mutate '.matrix.claude_ios.auth = {status:"supported",sources:[],evidence:"x"}' 'supported without source'
mutate '.matrix.claude_ios.auth = {status:"supported",sources:[{url:"https://example.invalid/",retrieved:"2026-12-11"}],evidence:"no_such_case"}' 'supported without evidence case'
mutate '.matrix.claude_ios.auth = {status:"supported",sources:[{url:"https://example.invalid/"}],evidence:null}' 'retrieval date'
mutate '.matrix.claude_ios.auth = {status:"blocked",sources:[]}' 'blocked without prerequisite'
mutate '.matrix.claude_web.auth.status = "maybe"' 'bad status'
mutate '.decision.note = "ghp_abcdefabcdef"' 'redaction pattern ghp_'
mutate '.alternatives[0].status = "approved"' 'needs_approval'
mutate '.evidence[0].head = "abc123"' '40-hex head'
mutate '.evidence[0].result = "OK"' '40-hex head'
# Evidence rows bind the exact tested content (V-3): blob ids per repository path.
mutate 'del(.evidence[0].blobs)' 'needs blobs'
mutate '.evidence[0].blobs = {"plugins/issue-workflow/scripts/herdr-remote.sh": "0123456789abcdef0123456789abcdef01234567"}' 'needs blobs'
mutate '.evidence[0].blobs["plugins/issue-workflow/scripts/herdr-artifact.sh"] = "abc"' 'needs blobs'
mutate '.evidence[0].blobs["../x"] = "0123456789abcdef0123456789abcdef01234567"' 'needs blobs'
mutate '.bridge.allowed_ops += ["pane.run"]' 'forbidden operation'
mutate '.bridge.bind = "0.0.0.0"' 'bridge.bind'
mutate '.decision.path = "maybe"' 'decision.path'
run bash "$artifact" contract-check --file "$tmp/missing.json"; expect contract_invalid

# --- bridge-policy negative and positive cases (AC-2, V-2) ---
nonce=abcdefghijklmnop0123
run bash "$artifact" bridge-policy --origin 'https://claude.ai' --nonce "$nonce" --op panes.list; expect origin_forbidden
jq '.bridge.origins = ["https://artifact.example"]' "$contract" >"$tmp/bridge.json"
export CLAUDE_ISSUE_ARTIFACT_CONTRACT="$tmp/bridge.json"
run bash "$artifact" bridge-policy --origin 'https://evil.example' --nonce "$nonce" --op panes.list; expect origin_forbidden
run bash "$artifact" bridge-policy --origin 'https://artifact.example.evil' --nonce "$nonce" --op panes.list; expect origin_forbidden
run bash "$artifact" bridge-policy --origin 'https://artifact.example' --op panes.list; expect auth_missing
run bash "$artifact" bridge-policy --origin 'https://artifact.example' --nonce short --op panes.list; expect auth_missing
for denied in pane.run shell exec port_forward public_bind workspace.create bogus; do
  run bash "$artifact" bridge-policy --origin 'https://artifact.example' --nonce "$nonce" --op "$denied"; expect unknown_operation
done
run bash "$artifact" bridge-policy --origin 'https://artifact.example' --nonce "$nonce" --op panes.list; ok
jq -e '.result.decision == "allow" and .result.op == "panes.list"' "$tmp/out" >/dev/null || fail 'allow shape'
run bash "$artifact" bridge-policy --origin 'https://artifact.example' --nonce "$nonce" --op pane.send-text; ok
unset CLAUDE_ISSUE_ARTIFACT_CONTRACT

# --- preflight: fail closed on VPN loss and non-tailnet targets (AC-3, V-2) ---
FAKE_TAILSCALE_STATE=stopped run bash "$artifact" preflight --target admin@host.example.ts.net; expect vpn_unavailable
FAKE_TAILSCALE_STATE=missing run bash "$artifact" preflight --target admin@host.example.ts.net; expect vpn_unavailable
CLAUDE_ISSUE_TAILSCALE_BIN="$tmp/no-such-tailscale" run bash "$artifact" preflight --target host.example.ts.net; expect vpn_unavailable
for good in admin@host.example.ts.net host.example.ts.net. 100.64.0.1 admin@100.127.255.254 fd7a:115c:a1e0::1 host; do
  run bash "$artifact" preflight --target "$good"; ok
done
for bad in admin@example.com 192.168.1.10 100.128.0.1 100.63.0.1 10.0.0.1 localhost 127.0.0.1; do
  run bash "$artifact" preflight --target "$bad"; expect target_not_tailnet
done
run bash "$artifact" preflight --target 'bad target;rm'; [[ "$rc" == 2 ]] || fail 'unsafe target accepted'

# --- poc: remote PoC never called when preflight fails (AC-3, V-2) ---
rm -f "$tmp/remote.log"
FAKE_TAILSCALE_STATE=stopped run bash "$artifact" poc --target admin@host.example.ts.net --session demo; expect vpn_unavailable
run bash "$artifact" poc --target admin@example.com --session demo; expect target_not_tailnet
[[ "$(remote_calls)" == 0 ]] || fail 'remote PoC called after failed preflight'
# A closed loopback port is reported as bridge_unreachable; nothing listens.
run bash "$artifact" poc --target admin@host.example.ts.net --session demo --bridge-url http://127.0.0.1:9; expect bridge_unreachable
run bash "$artifact" poc --target admin@host.example.ts.net --session demo --bridge-url http://0.0.0.0:9; expect bridge_not_loopback
run bash "$artifact" poc --target admin@host.example.ts.net --session demo --bridge-url http://192.168.1.10:8080; expect bridge_not_loopback
[[ "$(remote_calls)" == 0 ]] || fail 'remote PoC called after failed bridge check'

# PASS only when the fake remote passes; status from real exit codes only.
run bash "$artifact" poc --target admin@host.example.ts.net --session demo
[[ "$rc" == 0 ]] || fail "poc pass rc $rc: $(cat "$tmp/out")"
[[ "$(remote_calls)" == 1 ]] || fail 'remote PoC not called exactly once'
grep -q 'called poc --target admin@host.example.ts.net --session demo' "$tmp/remote.log" || fail 'remote args'
tail -n 1 "$tmp/out" | jq -e '.result == "PASS" and .code == 0 and (.head | test("^[0-9a-f]{40}$")) and (.versions | type == "object")' >/dev/null ||
  fail "poc final line: $(tail -n 1 "$tmp/out")"
# The result line binds the run to the exact script content (V-3).
want_blob="$(git -C "$plugin_root" hash-object -- scripts/herdr-artifact.sh | tr -d '\r')"
tail -n 1 "$tmp/out" | jq -e --arg b "$want_blob" '.blobs["plugins/issue-workflow/scripts/herdr-artifact.sh"] == $b and (.blobs["plugins/issue-workflow/scripts/herdr-remote.sh"] | test("^[0-9a-f]{40}$")) and (has("blocker") | not)' >/dev/null ||
  fail "poc result lacks script blob binding: $(tail -n 1 "$tmp/out")"
for c in preflight session_list input output cleanup; do
  jq -e --arg c "$c" 'select(.case == $c) | .ok == true' "$tmp/out" >/dev/null || fail "poc case $c missing"
done
for code in 3 4; do
  FAKE_REMOTE_RESULT="$code" run bash "$artifact" poc --target admin@host.example.ts.net --session demo
  [[ "$rc" == "$code" ]] || fail "poc remote $code rc $rc"
  tail -n 1 "$tmp/out" | jq -e --argjson c "$code" '.result == "BLOCKED" and .code == $c' >/dev/null || fail "poc remote $code not BLOCKED"
done
FAKE_REMOTE_RESULT=5 run bash "$artifact" poc --target admin@host.example.ts.net --session demo
[[ "$rc" == 5 ]] && tail -n 1 "$tmp/out" | jq -e '.result == "FAIL" and .code == 5' >/dev/null || fail 'poc remote 5 not FAIL'
! grep -q '"result":"PASS"' "$tmp/out" || fail 'FAIL run reported PASS'
# A missing SSH prerequisite behind the negative_auth step (unknown host key,
# unreachable host) is BLOCKED with a named code, never FAIL (V-1, V-3).
for case_code in hostkey:host_key_unverified unreachable:ssh_unreachable; do
  FAKE_REMOTE_RESULT="${case_code%%:*}" run bash "$artifact" poc --target admin@host.example.ts.net --session demo
  want="$(code_of "${case_code#*:}")"
  [[ "$rc" == "$want" ]] || fail "poc ${case_code%%:*} rc $rc, want $want: $(cat "$tmp/out")"
  tail -n 1 "$tmp/out" | jq -e --argjson c "$want" --arg b "${case_code#*:}" '.result == "BLOCKED" and .code == $c and .blocker == $b' >/dev/null ||
    fail "poc ${case_code%%:*} not BLOCKED: $(tail -n 1 "$tmp/out")"
  ! grep -qE 'Host key verification|Connection timed out' "$tmp/out" || fail 'poc echoed SSH response text'
done
# A negative_auth failure because SSH answered without authentication stays FAIL.
FAKE_REMOTE_RESULT=open run bash "$artifact" poc --target admin@host.example.ts.net --session demo
[[ "$rc" == 6 ]] && tail -n 1 "$tmp/out" | jq -e '.result == "FAIL" and .code == 6 and (has("blocker") | not)' >/dev/null ||
  fail "poc open negative_auth not FAIL: rc $rc $(tail -n 1 "$tmp/out")"
# Remote PoC detail text that matches a redaction pattern is never echoed.
cat >"$tmp/leaky-remote.sh" <<'LEAK'
#!/usr/bin/env bash
printf '%s\n' '{"step":"version","request":"herdr --version token=abc","response":"herdr 0.9.1","ok":true}'
printf '%s\n' '{"step":"session_list","request":"herdr session list","response":"sk-live-secret","ok":true}'
printf '%s\n' '{"result":"PASS","code":0}'
LEAK
CLAUDE_ISSUE_ARTIFACT_REMOTE_SCRIPT="$tmp/leaky-remote.sh" run bash "$artifact" poc --target admin@host.example.ts.net --session demo
[[ "$rc" == 0 ]] || fail "leaky remote rc $rc"
! grep -qE 'token=|sk-live' "$tmp/out" || fail 'poc output leaked a redaction pattern'
tail -n 1 "$tmp/out" | jq -e '.versions.herdr == "0.9.1"' >/dev/null || fail 'herdr version not recorded'

# --- probe-page: no secrets and no hard-coded endpoints (AC-3) ---
run bash "$artifact" probe-page; [[ "$rc" == 0 ]] || fail 'probe-page'
! grep -q '://' "$tmp/out" || fail 'probe page contains a hard-coded URL'
while IFS= read -r pattern; do
  ! grep -qF -- "$pattern" "$tmp/out" || fail "probe page contains $pattern"
done < <(jq -r '.redaction_patterns[]' "$plugin_root/herdr-access-contract.json" | tr -d '\r')
grep -q 'location.origin' "$tmp/out" && grep -q 'securitypolicyviolation' "$tmp/out" || fail 'probe page lacks origin/CSP reporting'
run bash "$artifact" probe-page --bridge-url http://127.0.0.1:9 --tailnet-host 100.64.0.1
[[ "$rc" == 0 ]] || fail 'probe-page with targets'
[[ "$(grep -oE '[a-z]+://[^"]+' "$tmp/out" | sort -u | tr '\n' ' ')" == 'http://100.64.0.1/ http://127.0.0.1:9 ' ]] ||
  fail "probe page URLs: $(grep -oE '[a-z]+://[^"]+' "$tmp/out" | sort -u | tr '\n' ' ')"
[[ "$(grep -cE 'sk-|ghp_|github_pat_|BEGIN .*PRIVATE KEY|token=' "$tmp/out" || true)" == 0 ]] || fail 'probe page secret grep'
run bash "$artifact" probe-page --bridge-url 'http://x/"</script>'; [[ "$rc" == 2 ]] || fail 'unsafe bridge url accepted'
run bash "$artifact" probe-page --tailnet-host 'a b'; [[ "$rc" == 2 ]] || fail 'unsafe tailnet host accepted'

# --- no listener anywhere in the script (no-listener rule) ---
! grep -nE 'nc -l|socat|http\.server|0\.0\.0\.0|listen\(' "$artifact" | grep -v 'bridge_not_loopback' >/dev/null || fail 'listener construct in script'

# --- doc table equals contract (AC-1) ---
jq -r '.platforms[] as $p | .capabilities[] as $c | "\($p) \($c) \(.matrix[$p][$c].status)"' "$contract" | tr -d '\r' | sort >"$tmp/want"
awk -F'|' '/^\| `claude_/ && NF == 10 {
    gsub(/[` ]/, "", $2); p = $2
    for (i = 3; i <= 9; i++) { s = $i; gsub(/[ *]/, "", s); split(s, parts, "<"); print p, cap[i], parts[1] }
  }
  BEGIN { split("local_network sandbox_csp_cors auth streaming terminal lifecycle vpn_routes", names, " "); for (i = 3; i <= 9; i++) cap[i] = names[i - 2] }' "$doc" |
  tr -d '\r' | sort >"$tmp/got"
diff -u "$tmp/want" "$tmp/got" >"$tmp/diff" || fail "doc capability matrix differs from contract: $(cat "$tmp/diff")"
jq -r '.decision.path' "$contract" | tr -d '\r' >"$tmp/path"
grep -q "Decision: \`$(cat "$tmp/path")\`" "$doc" || fail 'doc decision differs from contract'
for section in 'Target platforms' 'Capability matrix' 'Sources' 'Reproducible PoC' 'Negative tests' 'Decision matrix' 'Bridge evaluation' 'Evidence' 'BLOCKED status and alternative clients' 'Interface notes' 'Tests'; do
  grep -q "^## $section" "$doc" || fail "doc section $section missing"
done

# --- live test: opt-in inputs and runtime overrides survive clean-env (V-4, ISSUE-104) ---
live="$plugin_root/tests/test-herdr-artifact-live.sh"
run env -u CLAUDE_ISSUE_ARTIFACT_LIVE_TARGET bash "$live"
[[ "$rc" == 0 ]] && grep -qx 'SKIP herdr-artifact-live: CLAUDE_ISSUE_ARTIFACT_LIVE_TARGET unset' "$tmp/out" || fail "live skip rc $rc: $(cat "$tmp/out")"
run env -u CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION CLAUDE_ISSUE_ARTIFACT_LIVE_TARGET=admin@host.example.ts.net bash "$live"
[[ "$rc" == 1 ]] && grep -qx 'BLOCKED session_missing' "$tmp/out" || fail "live session check rc $rc: $(cat "$tmp/out")"
# Fake tailscale/ssh overrides must reach the PoC: a non-tailnet target is then
# rejected as target_not_tailnet (without them: vpn_unavailable or real SSH).
run env CLAUDE_ISSUE_ARTIFACT_LIVE_TARGET=admin@example.com CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION=demo \
  CLAUDE_ISSUE_ARTIFACT_LIVE_TIMEOUT_SECONDS=60 bash "$live"
[[ "$rc" == 1 ]] && grep -qx 'BLOCKED target_not_tailnet' "$tmp/out" || fail "live override rc $rc: $(cat "$tmp/out")"
# End to end through the real herdr-remote.sh: an SSH client that rejects the
# unknown host key makes the live test print the named blocker (V-1).
cat >"$tmp/hostkey-ssh.sh" <<'SSH'
#!/usr/bin/env bash
if [[ "${1:-}" == -G ]]; then printf 'user x\nhostname %s\nport 22\n' "${2##*@}"; exit 0; fi
echo 'Host key verification failed.' >&2
exit 255
SSH
chmod +x "$tmp/hostkey-ssh.sh"
run env CLAUDE_ISSUE_ARTIFACT_LIVE_TARGET=admin@host.example.ts.net CLAUDE_ISSUE_HERDR_GATEWAY_LIVE_SESSION=demo \
  CLAUDE_ISSUE_ARTIFACT_LIVE_TIMEOUT_SECONDS=60 CLAUDE_ISSUE_SSH_BIN="$tmp/hostkey-ssh.sh" bash "$live"
[[ "$rc" == 1 ]] && grep -qx 'BLOCKED host_key_unverified' "$tmp/out" || fail "live host key rc $rc: $(cat "$tmp/out")"

echo 'test-herdr-artifact: ok'
