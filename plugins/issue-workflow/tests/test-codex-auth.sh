#!/usr/bin/env bash
# Tests of scripts/codex-auth.sh (ISSUE-025): the Codex authentication
# preflight of develop-issue. A fake `codex` in a temporary bin directory on
# the PATH logs every argv to calls.log; small state files decide what
# `codex login status` answers and what `codex login` does. No real Codex CLI,
# no network, no credential file is involved. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-codex-auth.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
auth_sh="$plugin_root/scripts/codex-auth.sh"
[[ -x "$auth_sh" ]] || { echo "$auth_sh must exist and be executable" >&2; exit 1; }

tmp="$(fixture_tmpdir claude-codex-auth-test)"
trap 'rm -rf "$tmp" || true' EXIT
export CODEX_FAKE_DIR="$tmp/fake"
mkdir -p "$tmp/bin" "$CODEX_FAKE_DIR"

# The fake codex. $CODEX_FAKE_DIR/state is one of chatgpt | none | apikey |
# token | garbage; $CODEX_FAKE_DIR/login_rc is the exit of `codex login` and
# $CODEX_FAKE_DIR/after_login the state a successful login leaves behind.
cat >"$tmp/bin/codex" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CODEX_FAKE_DIR/calls.log"
if [[ "$*" == "login status" ]]; then
  case "$(cat "$CODEX_FAKE_DIR/state")" in
    chatgpt) echo "Logged in using ChatGPT"; exit 0 ;;
    apikey) echo "Logged in using an API key - sk-proj-***SECRETPREFIX"; exit 0 ;;
    token) echo "Logged in using an access token"; exit 0 ;;
    none) echo "Not logged in" >&2; exit 1 ;;
    *) echo "something odd happened"; exit 2 ;;
  esac
fi
if [[ "$1" == login && $# -eq 1 ]]; then
  echo "Starting local login server on http://localhost:1455"
  rc="$(cat "$CODEX_FAKE_DIR/login_rc" 2>/dev/null || echo 0)"
  if [[ "$rc" -eq 0 && -f "$CODEX_FAKE_DIR/after_login" ]]; then
    cp "$CODEX_FAKE_DIR/after_login" "$CODEX_FAKE_DIR/state"
  fi
  exit "$rc"
fi
echo "fake codex: unexpected argv: $*" >&2
exit 99
FAKE
chmod +x "$tmp/bin/codex"
export PATH="$tmp/bin:$PATH"

all_calls="$tmp/all-calls.log"
: >"$all_calls"
# scenario <state> [<login rc> [<state after login>]]
scenario() {
  cat "$CODEX_FAKE_DIR/calls.log" >>"$all_calls" 2>/dev/null || true
  rm -f "$CODEX_FAKE_DIR/calls.log" "$CODEX_FAKE_DIR/login_rc" "$CODEX_FAKE_DIR/after_login"
  : >"$CODEX_FAKE_DIR/calls.log"
  printf '%s\n' "$1" >"$CODEX_FAKE_DIR/state"
  [[ -z "${2:-}" ]] || printf '%s\n' "$2" >"$CODEX_FAKE_DIR/login_rc"
  [[ -z "${3:-}" ]] || printf '%s\n' "$3" >"$CODEX_FAKE_DIR/after_login"
}
run() {
  set +e
  out="$(bash "$auth_sh" "$@" 2>"$tmp/err" </dev/null)"
  rc=$?
  set -e
  err="$(tr -d '\r' <"$tmp/err")"
}
expect_rc() { [[ $rc -eq $1 ]] || { echo "$2: expected exit $1, got $rc: $out $err" >&2; exit 1; }; }
calls() { tr -d '\r' <"$CODEX_FAKE_DIR/calls.log"; }
count_login() { grep -cx 'login' "$CODEX_FAKE_DIR/calls.log" || true; }
expect_hint() {
  [[ "$(printf '%s\n' "$err" | tail -n 2)" == $'Run manually:\n! codex login --device-auth' ]] \
    || { echo "$1: stderr must end with the device-auth hint, got: $err" >&2; exit 1; }
}
expect_no_leak() {
  [[ "$out$err" != *SECRETPREFIX* && "$out$err" != *sk-proj* ]] \
    || { echo "$1: the raw status output must never be printed: $out $err" >&2; exit 1; }
}

# --- status ---------------------------------------------------------------------------------
scenario chatgpt; run status; expect_rc 0 "status chatgpt"
[[ "$out" == '{"state":"authenticated"}' ]] || { echo "status chatgpt: $out" >&2; exit 1; }
scenario none; run status; expect_rc 3 "status none"
[[ "$out" == '{"state":"not_authenticated"}' ]] || { echo "status none: $out" >&2; exit 1; }
scenario apikey; run status; expect_rc 3 "status apikey"
[[ "$out" == '{"state":"not_authenticated"}' ]] || { echo "status apikey: $out" >&2; exit 1; }
expect_no_leak "status apikey"
scenario token; run status; expect_rc 3 "status token"
scenario garbage; run status; expect_rc 4 "status garbage"
[[ "$out" == '{"state":"status_error"}' ]] || { echo "status garbage: $out" >&2; exit 1; }
[[ "$(calls)" == 'login status' ]] || { echo "status must run only 'codex login status': $(calls)" >&2; exit 1; }
run bogus; expect_rc 64 "unknown operation"
run; expect_rc 64 "no operation"

# --- 1. already authenticated: no login -----------------------------------------------------
scenario chatgpt; run ensure; expect_rc 0 "1: ensure authenticated"
[[ "$out" == '{"state":"authenticated"}' ]] || { echo "1: $out" >&2; exit 1; }
[[ "$(calls)" == 'login status' ]] || { echo "1: an existing ChatGPT login must not run codex login: $(calls)" >&2; exit 1; }

# --- 2. unauthenticated -> exactly one login -> authenticated ------------------------------
scenario none 0 chatgpt; run ensure; expect_rc 0 "2: ensure after login"
[[ "$out" == '{"state":"authenticated"}' ]] || { echo "2: $out" >&2; exit 1; }
[[ "$(calls)" == $'login status\nlogin\nlogin status' ]] || { echo "2: expected status, one login, status: $(calls)" >&2; exit 1; }
[[ "$err" == *"ChatGPT sign-in"* ]] || { echo "2: the user must be told about the browser sign-in: $err" >&2; exit 1; }
[[ "$err" == *"Starting local login server"* ]] || { echo "2: the login's own output must reach the terminal (stderr): $err" >&2; exit 1; }

# --- 3. login cancelled -> blocked ---------------------------------------------------------
for cancel_rc in 130 143; do
  scenario none "$cancel_rc"; run ensure; expect_rc 3 "3: cancelled login ($cancel_rc)"
  [[ "$out" == '{"state":"blocked","reason":"login_cancelled"}' ]] || { echo "3: $out" >&2; exit 1; }
  expect_hint "3"
  [[ "$(count_login)" -eq 1 ]] || { echo "3: the login must never be retried: $(calls)" >&2; exit 1; }
done

# --- 4. login exit 0 but still unauthenticated -> blocked ----------------------------------
scenario none 0; run ensure; expect_rc 3 "4: still unauthenticated"
[[ "$out" == '{"state":"blocked","reason":"still_unauthenticated"}' ]] || { echo "4: $out" >&2; exit 1; }
expect_hint "4"
[[ "$(calls)" == $'login status\nlogin\nlogin status' ]] || { echo "4: $(calls)" >&2; exit 1; }

# --- 5. login fails -> blocked with the hint, device auth never started ---------------------
scenario none 1; run ensure; expect_rc 3 "5: failed login"
[[ "$out" == '{"state":"blocked","reason":"login_failed"}' ]] || { echo "5: $out" >&2; exit 1; }
expect_hint "5"
[[ "$(calls)" == $'login status\nlogin' ]] || { echo "5: $(calls)" >&2; exit 1; }
if grep -q -- '--device-auth' "$CODEX_FAKE_DIR/calls.log"; then echo "5: device auth must never be started" >&2; exit 1; fi

# --- 6. binary missing -> readable precondition error --------------------------------------
scenario chatgpt
CLAUDE_ISSUE_CODEX_BIN="$tmp/no-such-dir/codex" run ensure; expect_rc 64 "6: missing binary (override)"
[[ "$out" == '{"state":"codex_unavailable"}' && "$err" == *"Codex CLI not found on PATH"* ]] \
  || { echo "6: a missing binary must be named: $out $err" >&2; exit 1; }
CLAUDE_ISSUE_CODEX_BIN="$tmp/no-such-dir/codex" run status; expect_rc 64 "6: status with a missing binary"
[[ "$out" == '{"state":"codex_unavailable"}' ]] || { echo "6: $out" >&2; exit 1; }
bash_dir="$(dirname "$(command -v bash)")"
if PATH="$bash_dir" command -v codex >/dev/null 2>&1; then
  echo "6: skipped the PATH-only variant: a real codex sits next to bash in $bash_dir"
else
  set +e
  out="$(PATH="$bash_dir" "$bash_dir/bash" "$auth_sh" ensure 2>"$tmp/err" </dev/null)"
  rc=$?
  set -e
  err="$(tr -d '\r' <"$tmp/err")"
  expect_rc 64 "6: codex not on the PATH"
  [[ "$err" == *"install it or remove Codex from the Herdr profiles"* ]] || { echo "6: $err" >&2; exit 1; }
fi
[[ ! -s "$CODEX_FAKE_DIR/calls.log" ]] || { echo "6: the fake must not have been called: $(calls)" >&2; exit 1; }

# --- 7. API-key login is not accepted: login runs ------------------------------------------
scenario apikey 0 chatgpt; run ensure; expect_rc 0 "7: API-key login switched to ChatGPT"
[[ "$(calls)" == $'login status\nlogin\nlogin status' ]] || { echo "7: an API-key login must lead to codex login: $(calls)" >&2; exit 1; }
expect_no_leak "7"
scenario apikey 0; run ensure; expect_rc 3 "7: an API-key login that stays is blocked"
[[ "$out" == '{"state":"blocked","reason":"still_unauthenticated"}' ]] || { echo "7: $out" >&2; exit 1; }
expect_no_leak "7 blocked"

# --- 8. no API key, access token or device auth in any call --------------------------------
scenario chatgpt
if grep -Eq -- '--with-api-key|--with-access-token|--device-auth|api-key|access-token' "$all_calls"; then
  echo "8: a forbidden login option was passed: $(tr -d '\r' <"$all_calls" | sort -u | tr '\n' '|')" >&2; exit 1
fi
[[ "$(tr -d '\r' <"$all_calls" | sort -u | tr '\n' '|')" == 'login status|login|' || "$(tr -d '\r' <"$all_calls" | sort -u | tr '\n' '|')" == 'login|login status|' ]] \
  || { echo "8: only 'codex login status' and 'codex login' may ever run: $(sort -u "$all_calls" | tr '\n' '|')" >&2; exit 1; }

# --- 9. static: no credential store, no key variable, no key option ------------------------
for forbidden in auth.json OPENAI_API_KEY with-api-key with-access-token; do
  if grep -Fq -- "$forbidden" "$auth_sh"; then echo "9: codex-auth.sh must not contain '$forbidden'" >&2; exit 1; fi
done
if grep -Eq '"\$codex"[^#]*--device-auth' "$auth_sh"; then echo "9: codex-auth.sh must never run device auth" >&2; exit 1; fi

echo "codex auth checks passed"
