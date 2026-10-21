#!/usr/bin/env bash
# Unit tests of scripts/browser-capability.sh. Only fakes on PATH (claude, reg)
# and a fake herdr.sh are called; no real Chrome, Herdr or claude.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
script="$plugin_root/scripts/browser-capability.sh"
fixture="$plugin_root/tests/fixtures/browser/index.html"
tmp="$(fixture_tmpdir browser-capability)"
trap 'rm -rf "$tmp"' EXIT
repo="$tmp/repo"; mkdir -p "$repo" "$tmp/bin"
git -C "$repo" init -q
wf="$repo/.claude/worktrees/workflow/issue-7"
mkdir -p "$wf"

export TEST_CALLS="$tmp/calls" FAKE_PROFILE="$tmp/profile" FAKE_FALLBACK="$tmp/fallback"
export FAKE_REG_RC="$tmp/reg-rc" FAKE_CLAUDE_OUT="$tmp/claude-out"
cat >"$tmp/herdr.sh" <<'EOF'
#!/usr/bin/env bash
printf 'herdr.sh %s\n' "$*" >>"$TEST_CALLS"
[[ "$1 $2 $3" == 'profile resolve acceptance-verifier' ]] || exit 70
if [[ "${4:-}" == --fallback ]]; then cat "$FAKE_FALLBACK"; else cat "$FAKE_PROFILE"; fi
EOF
cat >"$tmp/bin/reg" <<'EOF'
#!/usr/bin/env bash
printf 'reg %s\n' "$*" >>"$TEST_CALLS"
exit "$(cat "$FAKE_REG_RC")"
EOF
cat >"$tmp/bin/claude" <<'EOF'
#!/usr/bin/env bash
printf 'claude %s\n' "$*" >>"$TEST_CALLS"
printf 'claude-herdr-vars %s\n' "$(env | grep -c '^HERDR_' || true)" >>"$TEST_CALLS"
cat "$FAKE_CLAUDE_OUT"
EOF
chmod +x "$tmp/herdr.sh" "$tmp/bin/reg" "$tmp/bin/claude"
export PATH="$tmp/bin:$PATH"
export CLAUDE_ISSUE_BROWSER_HERDR_SH="$tmp/herdr.sh" CLAUDE_ISSUE_CLAUDE_BIN=claude

pass=0
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { pass=$((pass + 1)); }
# run <args...>: sets out (stdout+stderr) and rc; resets the call log.
run() {
  : >"$TEST_CALLS"
  set +e
  out="$(cd "$repo" && bash "$script" "$@" 2>&1)"; rc=$?
  set -e
}
expect_rc() { [[ "$rc" == "$1" ]] || fail "$2: exit $rc, expected $1; output: $out"; }
expect_json() { jq -e "$1" <<<"$out" >/dev/null 2>&1 || fail "$2: '$1' not satisfied by: $out"; }
no_calls() { [[ ! -s "$TEST_CALLS" ]] || fail "$1: unexpected calls: $(cat "$TEST_CALLS")"; }
plan() { printf '# plan\n%b' "$1" >"$wf/plan.md"; }
profiles() {
  printf '%s\n' "$1" >"$FAKE_PROFILE"
  printf '%s\n' "${2:-}" >"$FAKE_FALLBACK"
}
probe_report() { printf '%b' "$1" >"$wf/browser-probe.md"; }
is_windows() {
  case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) return 0 ;; esac
  [[ "${OS:-}" == Windows_NT ]]
}

# --- classification (dev-server.sh rules) ---------------------------------
rm -f "$wf/plan.md"; run classification 7; expect_rc 0 classification; [[ "$out" == missing ]] || fail "no plan: $out"; ok
plan 'text\n'; run classification 7; [[ "$out" == missing ]] || fail "no line: $out"; ok
plan 'BROWSER_REQUIRED: yes\n'; run classification 7; [[ "$out" == yes ]] || fail "yes: $out"; ok
plan 'BROWSER_REQUIRED: no\r\n'; run classification 7; [[ "$out" == no ]] || fail "no with CR: $out"; ok
plan 'BROWSER_REQUIRED: no\nBROWSER_REQUIRED:   yes  \n'; run classification 7; [[ "$out" == yes ]] || fail "last line wins: $out"; ok
plan 'BROWSER_REQUIRED: YES\n'; run classification 7; [[ "$out" == malformed ]] || fail "malformed: $out"; ok
run classification abc; expect_rc 64 "invalid issue"; ok

# --- static: not_required makes no call at all (AC-10, V-6) ---------------
plan 'BROWSER_REQUIRED: no\n'
profiles '{"kind":"codex"}'
printf '1\n' >"$FAKE_REG_RC"
unset CLAUDE_ISSUE_CHROME_NATIVE_HOST_MANIFEST
run static 7; expect_rc 0 not_required
[[ "$out" == '{"browser":"not_required"}' ]] || fail "not_required output: $out"
no_calls not_required; ok

# --- static: runtime kind (BROWSER_RUNTIME_UNSUPPORTED) -------------------
plan 'BROWSER_REQUIRED: yes\n'
export CLAUDE_ISSUE_CHROME_NATIVE_HOST_MANIFEST="$tmp/host.json"
printf '{}\n' >"$tmp/host.json"
profiles '{"kind":"codex","args":[]}'
run static 7; expect_rc 7 "kind codex"; expect_json '.reason == "BROWSER_RUNTIME_UNSUPPORTED" and .browser == "unavailable"' "kind codex"; ok
profiles '{"kind":"claude","fallback":"codex-x","args":[]}' '{"kind":"codex","args":[]}'
run static 7; expect_rc 7 "fallback codex"; expect_json '.reason == "BROWSER_RUNTIME_UNSUPPORTED"' "fallback codex"
grep -q -- '--fallback' "$TEST_CALLS" || fail "fallback not resolved"; ok
profiles 'not json'
run static 7; expect_rc 7 "invalid profile"; expect_json '.reason == "BROWSER_RUNTIME_UNSUPPORTED"' "invalid profile"; ok

# --- static: native host (CHROME_EXTENSION_NOT_INSTALLED, V-3) ------------
profiles '{"kind":"claude","fallback":"sonnet","args":[]}' '{"kind":"claude","args":[]}'
run static 7; expect_rc 0 "static ok"; expect_json '.browser == "static_ok" and .classification == "yes" and .nativeHost == "present"' "static ok"; ok
plan 'BROWSER_REQUIRED: maybe\n'
run static 7; expect_rc 0 "malformed takes the check path"; expect_json '.classification == "malformed"' malformed
grep -q 'herdr.sh profile resolve' "$TEST_CALLS" || fail "malformed skipped the check"; ok
plan 'BROWSER_REQUIRED: yes\n'
export CLAUDE_ISSUE_CHROME_NATIVE_HOST_MANIFEST="$tmp/absent.json"
run static 7; expect_rc 7 "manifest absent"; expect_json '.reason == "CHROME_EXTENSION_NOT_INSTALLED"' "manifest absent"; ok
unset CLAUDE_ISSUE_CHROME_NATIVE_HOST_MANIFEST
if is_windows; then
  printf '0\n' >"$FAKE_REG_RC"
  run static 7; expect_rc 0 "reg present"
  grep -q 'reg query .*NativeMessagingHosts.com.anthropic.claude_code_browser_extension' "$TEST_CALLS" || fail "reg key: $(cat "$TEST_CALLS")"; ok
  printf '1\n' >"$FAKE_REG_RC"
  run static 7; expect_rc 7 "reg absent"; expect_json '.reason == "CHROME_EXTENSION_NOT_INSTALLED"' "reg absent"; ok
else
  home="$tmp/home"; mkdir -p "$home"
  saved_home="$HOME"; export HOME="$home"
  run static 7; expect_rc 7 "no manifest path"; expect_json '.reason == "CHROME_EXTENSION_NOT_INSTALLED"' "no manifest path"; ok
  mkdir -p "$home/.config/google-chrome/NativeMessagingHosts"
  printf '{}\n' >"$home/.config/google-chrome/NativeMessagingHosts/com.anthropic.claude_code_browser_extension.json"
  run static 7; expect_rc 0 "manifest path"; export HOME="$saved_home"; ok
fi

# --- probe-prompt ---------------------------------------------------------
run probe-prompt 7 --url 'http://127.0.0.1:4173/' --marker iw-browser-marker-176
expect_rc 0 probe-prompt
prompt="$wf/herdr/role-browser-probe.prompt.md"
expect_json '.prompt == ".claude/worktrees/workflow/issue-7/herdr/role-browser-probe.prompt.md"' probe-prompt
for line in 'ROLE: acceptance-verifier' 'BROWSER_PROBE: yes' 'APP_URL: http://127.0.0.1:4173/' 'BROWSER_MARKER: iw-browser-marker-176'; do
  grep -qxF "$line" "$prompt" || fail "prompt misses '$line'"
done
[[ "$(tail -n 1 "$prompt")" == 'REPORT: .claude/worktrees/workflow/issue-7/browser-probe.md' ]] || fail "prompt last line: $(tail -n 1 "$prompt")"
! grep -qiE 'dangerously|site access.*(grant|allow) it' "$prompt" || fail "prompt carries a bypass"
no_calls probe-prompt; ok
run probe-prompt 7 --url 'not a url'; expect_rc 64 "bad url"; ok
run probe-prompt 7; expect_rc 64 "missing url"; ok

# --- result ----------------------------------------------------------------
rm -f "$wf/browser-probe.md"
run result 7; expect_rc 3 "report missing"; expect_json '.state == "missing"' "report missing"; ok
ready='BROWSER_CAPABILITY: READY\nAPP_URL: http://127.0.0.1:4173/\nBROWSER_MARKER_OBSERVED: yes\nVERIFICATION: BROWSER_READY\n'
probe_report "$ready"
run result 7; expect_rc 0 READY; expect_json '.capability == "READY" and .reason == null' READY; no_calls READY; ok
probe_report 'BROWSER_CAPABILITY: READY\nBROWSER_MARKER_OBSERVED: no\nVERIFICATION: BROWSER_READY\n'
run result 7; expect_rc 3 "READY without marker (AC-2)"; expect_json '.reason == "marker_not_observed"' "READY without marker"; ok
probe_report 'BROWSER_CAPABILITY: READY\nBROWSER_MARKER_OBSERVED: yes\n'
run result 7; expect_rc 3 "READY without status line"; ok
unavailable() { probe_report "BROWSER_CAPABILITY: UNAVAILABLE\nBROWSER_REASON: $1\nAPP_URL: http://127.0.0.1:4173/\nBROWSER_MARKER_OBSERVED: no\nBLOCKER: browser automation unavailable\nBLOCKER_TYPE: ENVIRONMENT\nVERIFICATION: BLOCKED\n"; }
mapfile -t reasons < <(jq -r '.browserReasons[]' "$plugin_root/failure-taxonomy.json")
[[ ${#reasons[@]} -ge 6 ]] || fail "browserReasons: ${#reasons[@]}"
for code in "${reasons[@]}"; do
  code="${code//$'\r'/}"
  unavailable "$code"
  run result 7; expect_rc 7 "reason $code"
  expect_json ".capability == \"UNAVAILABLE\" and .reason == \"$code\"" "reason $code"; ok
done
unavailable CHROME_TOOL_DISCOVERY_FAILED
run result 7 --main-reachable yes; expect_rc 7 "pane unreachable (AC-4, V-2)"
expect_json '.reason == "CHROME_EXTENSION_UNREACHABLE_FROM_HERDR_PANE" and .probeReason == "CHROME_TOOL_DISCOVERY_FAILED"' "pane unreachable"; ok
run result 7 --main-reachable no; expect_json '.reason == "CHROME_TOOL_DISCOVERY_FAILED"' "discovery, main no (V-4)"; ok
unavailable CHROME_EXTENSION_NOT_INSTALLED
run result 7 --main-reachable yes; expect_json '.reason == "CHROME_EXTENSION_UNREACHABLE_FROM_HERDR_PANE"' "connection failure, main yes"; ok
unavailable CHROME_SITE_ACCESS_BLOCKED
run result 7 --main-reachable yes; expect_rc 7 "site access (V-5)"; expect_json '.reason == "CHROME_SITE_ACCESS_BLOCKED"' "site access"; ok
unavailable SOMETHING_ELSE
run result 7; expect_rc 3 "unknown reason"; expect_json '.reason == "unknown_browser_reason"' "unknown reason"; ok
probe_report 'BROWSER_CAPABILITY: maybe\nVERIFICATION: BLOCKED\n'
run result 7; expect_rc 3 "malformed capability"; ok
run result 7 --main-reachable perhaps; expect_rc 64 "bad --main-reachable"; ok

# --- result: secret-shaped reports are refused, never echoed (V-9) ---------
secret='cc-msg-0123456789abcdef'
for leak in "CLAUDE_CODE_MESSAGING_TOKEN=$secret" "SOME_TOKEN=$secret" 'pipe \\\\.\\pipe\\claude-x' 'socket /tmp/claude-x.sock'; do
  probe_report "$ready$leak\n"
  run result 7; expect_rc 3 "secret refused ($leak)"
  expect_json '.reason == "secret_shaped_data"' "secret refused"
  [[ "$out" != *"$secret"* && "$out" != *claude-x* ]] || fail "secret printed: $out"; ok
done

# --- main-probe: diagnosis outside Herdr only after a pane failure ---------
probe_report "$ready"
run main-probe 7; expect_rc 3 "main-probe without failure"; no_calls "main-probe without failure"; ok
unavailable CHROME_TOOL_DISCOVERY_FAILED
printf 'BROWSER_MAIN_REACHABLE: yes\n' >"$FAKE_CLAUDE_OUT"
export HERDR_PANE_ID=p1 HERDR_SOCKET_PATH=/tmp/x
run main-probe 7; expect_rc 0 main-probe
unset HERDR_PANE_ID HERDR_SOCKET_PATH
[[ "$out" == yes ]] || fail "main-probe yes: $out"
grep -q '^claude -p .* --chrome --allowedTools mcp__claude-in-chrome__tabs_context_mcp$' "$TEST_CALLS" || fail "main-probe argv: $(cat "$TEST_CALLS")"
grep -qx 'claude-herdr-vars 0' "$TEST_CALLS" || fail "HERDR_* reached the main probe"
! grep -qi dangerously "$TEST_CALLS" || fail "bypass flag"; ok
printf 'nothing\n' >"$FAKE_CLAUDE_OUT"
run main-probe 7; [[ "$out" == no ]] || fail "main-probe no: $out"; ok

# --- stack neutrality and safety of the script (AC-9, AC-8) ---------------
! grep -nE 'npm|python|java|cargo' "$script" || fail "stack command in browser-capability.sh"
! grep -nE 'dangerously|--permission-mode|bypassPermissions' "$script" || fail "bypass flag in browser-capability.sh"
grep -q '<title>iw-browser-marker-176</title>' "$fixture" || fail "fixture title marker"
grep -q '<p id="marker">iw-browser-marker-176</p>' "$fixture" || fail "fixture body marker"; ok

# --- the browser smoke opt-in survives clean-env.sh (verification-1 F-1) ---
optin_state="$(env CLAUDE_ISSUE_BROWSER_SMOKE=1 CLAUDE_ISSUE_BROWSER_SMOKE_TIMEOUT_S=42 CLAUDE_ISSUE_F1_PROBE=x \
  bash -c 'set -euo pipefail; . "$1"; printf "%s %s %s" "${CLAUDE_ISSUE_BROWSER_SMOKE-<unset>}" "${CLAUDE_ISSUE_BROWSER_SMOKE_TIMEOUT_S-<unset>}" "${CLAUDE_ISSUE_F1_PROBE-<unset>}"' \
  _ "$plugin_root/tests/lib/clean-env.sh")"
[[ "$optin_state" == "1 42 <unset>" ]] || fail "clean-env.sh must keep the browser smoke opt-in: $optin_state"; ok
# Opted in with a non-executable Herdr binary, the smoke must get past the
# opt-in check and skip on the missing binary instead.
smoke_out="$(env CLAUDE_ISSUE_BROWSER_SMOKE=1 CLAUDE_ISSUE_HERDR_BIN=/nonexistent/iw-herdr bash "$plugin_root/tests/test-browser-smoke.sh" 2>&1)" \
  || fail "opted-in smoke without Herdr must skip with exit 0: $smoke_out"
[[ "$smoke_out" != *"set CLAUDE_ISSUE_BROWSER_SMOKE=1"* ]] || fail "the smoke opt-in was stripped: $smoke_out"
[[ "$smoke_out" == *"browser smoke skipped: CLAUDE_ISSUE_HERDR_BIN is not executable"* || "$smoke_out" == *"browser smoke skipped: jq is not available"* ]] \
  || fail "opted-in smoke must skip on the missing Herdr binary: $smoke_out"; ok

# --- sourceable ------------------------------------------------------------
(. "$script"; declare -F bc_classification >/dev/null && declare -F bc_result >/dev/null) || fail "not sourceable"; ok

echo "PASS: test-browser-capability.sh ($pass checks)"
