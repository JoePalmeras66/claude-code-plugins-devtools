#!/usr/bin/env bash
# Browser smoke of the acceptance-verifier against a REAL Herdr pane (opt-in,
# local only). It starts a throw-away named Herdr session server, serves the
# fixture page tests/fixtures/browser/ with a static server on 127.0.0.1, writes
# the probe prompt with `browser-capability.sh probe-prompt`, starts the probe on
# the productive path `herdr-agent.sh start --role acceptance-verifier` in a
# role context of a repository in the fixed folder CLAUDE_ISSUE_BROWSER_SMOKE_DIR
# (default $HOME/.cache/issue-workflow/browser-smoke, never inside the checkout;
# emptied and rebuilt on each run), waits for the probe report and asserts
# `browser-capability.sh result` exit 0 (READY, marker observed). It prints
# `browser smoke: PASS` only then.
#
# Claude Code asks for workspace trust per folder, and this test never answers
# that dialog: trust the folder once by hand (start `claude` in it and answer
# "Yes, I trust this folder"). The folder keeps its path, so the trust persists.
#
# It never answers a dialog (a startup or permission dialog is reported and the
# smoke fails), never changes the extension's site access, passes no
# permission-bypass flag and never prints a secret value: only the probe's
# capability/reason JSON and variable names appear in its output.
#
# Skips (exit 0, one line) unless CLAUDE_ISSUE_BROWSER_SMOKE=1, and when jq, a
# Herdr binary (CLAUDE_ISSUE_HERDR_BIN or `herdr` on the PATH), `claude` or a
# Python static server is missing, or when the acceptance-verifier profile
# does not resolve to kind claude. Run locally:
#   CLAUDE_ISSUE_BROWSER_SMOKE=1 CLAUDE_ISSUE_HERDR_BIN=~/.herdr/packages/standalone/current/herdr.exe \
#     bash plugins/issue-workflow/tests/test-browser-smoke.sh
# CLAUDE_ISSUE_BROWSER_SMOKE_TIMEOUT_S bounds the wait for the probe report
# (default 600).
# issue-workflow: serial-only (drives a real Herdr server, claude and Chrome)
# issue-workflow: windows-only (uses a real Herdr pane on Windows)
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
cd "$plugin_root"
scripts="$plugin_root/scripts"
fixture_dir="$plugin_root/tests/fixtures/browser"

skip() { echo "browser smoke skipped: $*"; exit 0; }
[[ "${CLAUDE_ISSUE_BROWSER_SMOKE:-}" == 1 ]] || skip "set CLAUDE_ISSUE_BROWSER_SMOKE=1 to run it against a real Herdr, claude and Chrome"
jq --version >/dev/null 2>&1 || skip "jq is not available"
if [[ -n "${CLAUDE_ISSUE_HERDR_BIN:-}" ]]; then
  [[ -x "$CLAUDE_ISSUE_HERDR_BIN" ]] || skip "CLAUDE_ISSUE_HERDR_BIN is not executable: $CLAUDE_ISSUE_HERDR_BIN"
  bin="$CLAUDE_ISSUE_HERDR_BIN"
else
  bin="$(command -v herdr || true)"
  [[ -n "$bin" ]] || skip "no herdr on the PATH and CLAUDE_ISSUE_HERDR_BIN is unset"
fi
command -v claude >/dev/null 2>&1 || skip "claude is not on the PATH"
python=""
for candidate in python3 python; do
  if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import http.server, socket' >/dev/null 2>&1; then
    python="$candidate"
    break
  fi
done
[[ -n "$python" ]] || skip "no Python with http.server for the static fixture server"
[[ -r "$fixture_dir/index.html" ]] || skip "fixture page $fixture_dir/index.html is missing"
marker="$(grep -oE 'iw-browser-marker-[0-9A-Za-z-]+' "$fixture_dir/index.html" | sed -n 1p || true)"
[[ -n "$marker" ]] || skip "fixture page carries no iw-browser-marker-* marker"

tmp="$(fixture_tmpdir claude-browser-smoke)"
session="iw-bsmoke-$$"
export CLAUDE_ISSUE_HERDR_SESSION="$session"
export CLAUDE_ISSUE_HERDR_BIN="$bin"
export CLAUDE_PLUGIN_ROOT="$plugin_root"
export CLAUDE_ISSUE_HERDR_TRUST_REPOSITORY=1

issue=9
ctx=role-verify
# claude starts in this repository, so it is a fixed folder the user trusted once;
# every log stays in $tmp.
repo="${CLAUDE_ISSUE_BROWSER_SMOKE_DIR:-$HOME/.cache/issue-workflow/browser-smoke}"
checkout="$(git -C "$plugin_root" rev-parse --show-toplevel 2>/dev/null || true)"
[[ -z "$checkout" ]] || checkout="$(cd "$checkout" && pwd)"
# Only the folder's contents are ever removed; refuse a path that could hold anything else.
case "$repo" in
  /?*/?*) ;;
  *) rm -rf "$tmp"; echo "browser smoke: FAIL — CLAUDE_ISSUE_BROWSER_SMOKE_DIR must be an absolute path below a subdirectory: $repo" >&2; exit 1 ;;
esac
unsafe_repo() { [[ "$1" == "$HOME" || ( -n "$checkout" && ( "$1/" == "$checkout/"* || "$checkout/" == "$1/"* ) ) ]]; }
# Checked before mkdir (nothing is created in the checkout) and again on the resolved path.
for check in before after; do
  if [[ $check == after ]]; then mkdir -p "$repo"; repo="$(cd "$repo" && pwd)"; fi
  if unsafe_repo "${repo%/}"; then
    rm -rf "$tmp"; echo "browser smoke: FAIL — CLAUDE_ISSUE_BROWSER_SMOKE_DIR must not be \$HOME or overlap the checkout: $repo" >&2; exit 1
  fi
done
empty_repo() { find "$repo" -mindepth 1 -maxdepth 1 -exec rm -rf {} +; }
empty_repo
server_pid=""
http_pid=""
context_open=false
cleanup() {
  local rc=$?
  set +e
  if $context_open; then
    (cd "$repo" && bash "$scripts/herdr-context.sh" close "$issue" "$ctx" >/dev/null 2>&1)
  fi
  [[ -z "$http_pid" ]] || { kill "$http_pid" >/dev/null 2>&1; wait "$http_pid" 2>/dev/null; }
  "$bin" --session "$session" server stop >/dev/null 2>&1
  [[ -z "$server_pid" ]] || { kill "$server_pid" >/dev/null 2>&1; wait "$server_pid" 2>/dev/null; }
  if "$bin" --session "$session" status --json 2>/dev/null | jq -e '.server.running == true' >/dev/null 2>&1; then
    echo "browser smoke: the session server $session is still running after stop" >&2
    rc=1
  fi
  rm -rf "$tmp"
  empty_repo
  exit "$rc"
}
trap cleanup EXIT

fail() { echo "browser smoke: FAIL — $*" >&2; exit 1; }
# Name a dialog (as test-herdr-smoke.sh does) so the user can resolve it; never answered here.
show_pane() {
  echo "browser smoke: pane shows: $(bash "$scripts/herdr.sh" call agent read "iw$issue-verify" --source recent-unwrapped --lines 40 2>/dev/null | jq -r '.read.text // ""' 2>/dev/null | tr -d '\r' | tail -n 15)" >&2
}

# A throw-away named session server; nothing here touches the user's default session.
"$bin" --session "$session" server >"$tmp/server.log" 2>&1 </dev/null &
server_pid=$!
for _ in $(seq 1 30); do
  if "$bin" --session "$session" status --json 2>/dev/null | jq -e '.server.running == true' >/dev/null 2>&1; then break; fi
  sleep 1
done
probe="$(bash "$scripts/herdr.sh" probe)"
printf '%s' "$probe" | jq -e '.server == true' >/dev/null || fail "probe must see the session server: $probe"
# The acceptance-verifier must resolve to kind claude, the only runtime with
# Claude in Chrome; anything else is a missing prerequisite of this machine.
resolved_kind="$(bash "$scripts/herdr.sh" profile resolve acceptance-verifier 2>/dev/null | jq -r '.kind // ""' 2>/dev/null | tr -d '\r' || true)"
[[ "$resolved_kind" == claude ]] || skip "the acceptance-verifier profile does not resolve to kind claude (got '${resolved_kind:-none}')"

# Static server for the fixture page on a free port of 127.0.0.1 only.
port="$("$python" -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()' | tr -d '\r')"
[[ "$port" =~ ^[0-9]+$ ]] || fail "no free port for the static server"
"$python" -m http.server "$port" --bind 127.0.0.1 --directory "$fixture_dir" >"$tmp/http.log" 2>&1 </dev/null &
http_pid=$!
url="http://127.0.0.1:$port/index.html"
served=false
for _ in $(seq 1 30); do
  if "$python" -c 'import sys, urllib.request; sys.exit(0 if sys.argv[2] in urllib.request.urlopen(sys.argv[1], timeout=2).read().decode() else 1)' "$url" "$marker" >/dev/null 2>&1; then
    served=true
    break
  fi
  sleep 1
done
$served || fail "the static server never served the fixture page at $url"
echo "browser smoke: fixture served at $url"

# Temporary repository holding the issue's runtime directory.
git -c init.defaultBranch=master init -q "$repo"
git -C "$repo" config user.email test@example.com
git -C "$repo" config user.name test
git -C "$repo" config core.autocrlf false
git -C "$repo" config commit.gpgsign false
printf 'a\n' >"$repo/a.txt"
printf '.claude/worktrees/\n' >"$repo/.gitignore"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
workflow="$repo/.claude/worktrees/workflow/issue-$issue"

(cd "$repo" && bash "$scripts/browser-capability.sh" probe-prompt "$issue" --url "$url" --marker "$marker" >/dev/null) \
  || fail "browser-capability.sh probe-prompt failed"
probe_prompt="$workflow/herdr/role-browser-probe.prompt.md"
[[ -r "$probe_prompt" ]] || fail "probe-prompt must write $probe_prompt"
# herdr-agent.sh start takes the report path from <ctx>.prompt.md (its last REPORT: line).
cp "$probe_prompt" "$workflow/herdr/$ctx.prompt.md"

(cd "$repo" && bash "$scripts/herdr-context.sh" open "$issue" "$ctx" >/dev/null) || fail "herdr-context.sh open $ctx failed"
context_open=true

# The productive path: the verifier adapter adds --chrome and the Claude in Chrome tools itself.
set +e
(cd "$repo" && bash "$scripts/herdr-agent.sh" start "$issue" "$ctx" --role acceptance-verifier --timeout 90000 >"$tmp/start.out" 2>"$tmp/start.err")
rc=$?
set -e
case "$rc" in
  0) echo "browser smoke: verifier started $(jq -c '{agent: .agent.name, status: .agent.agent_status}' "$tmp/start.out" 2>/dev/null || true)" ;;
  5)
    show_pane
    fail "the verifier start reported a startup dialog — not answered (a workspace trust dialog: trust $repo once by hand): $(tr -d '\r' <"$tmp/start.err" | tail -n 3)" ;;
  *) fail "herdr-agent.sh start --role acceptance-verifier failed with $rc: $(tr -d '\r' <"$tmp/start.err" | tail -n 3)" ;;
esac

set +e
(cd "$repo" && bash "$scripts/herdr-agent.sh" prompt "$issue" "$ctx" --file "$workflow/herdr/$ctx.prompt.md" --wait-timeout 60000 >"$tmp/prompt.out" 2>"$tmp/prompt.err")
rc=$?
set -e
case "$rc" in
  0) ;;
  7) show_pane; fail "the verifier is blocked on a dialog after the prompt — not answered" ;;
  *) fail "herdr-agent.sh prompt ended with $rc: $(tr -d '\r' <"$tmp/prompt.err" | tail -n 3)" ;;
esac

report="$workflow/browser-probe.md"
deadline=$(( SECONDS + ${CLAUDE_ISSUE_BROWSER_SMOKE_TIMEOUT_S:-600} ))
while :; do
  set +e
  (cd "$repo" && bash "$scripts/herdr-agent.sh" wait "$issue" "$ctx" --timeout 60000 >"$tmp/wait.out" 2>"$tmp/wait.err")
  rc=$?
  set -e
  outcome="$(jq -r '.outcome // ""' "$tmp/wait.out" 2>/dev/null | tr -d '\r' || true)"
  case "$rc" in
    0) ;;
    7) show_pane; fail "the verifier is blocked on a dialog — not answered" ;;
    10) fail "the verifier agent exited before writing the probe report" ;;
    *) fail "herdr-agent.sh wait ended with $rc" ;;
  esac
  if [[ -r "$report" ]] && grep -Eq '^[[:space:]]*VERIFICATION:[[:space:]]*(BROWSER_READY|BLOCKED)[[:space:]]*$' "$report"; then
    break
  fi
  [[ "$outcome" != settled ]] || fail "the verifier settled without a final probe report"
  (( SECONDS < deadline )) || fail "no probe report within ${CLAUDE_ISSUE_BROWSER_SMOKE_TIMEOUT_S:-600} s"
done

set +e
result="$(cd "$repo" && bash "$scripts/browser-capability.sh" result "$issue")"
rc=$?
set -e
echo "browser smoke: result exit $rc $result"
[[ $rc -eq 0 ]] || fail "browser-capability.sh result must be READY with the marker observed"
printf '%s' "$result" | jq -e '.capability == "READY"' >/dev/null || fail "result must report READY: $result"
grep -Eq '^[[:space:]]*BROWSER_MARKER_OBSERVED:[[:space:]]*yes[[:space:]]*$' "$report" || fail "the probe report must record the marker as observed"

(cd "$repo" && bash "$scripts/herdr-context.sh" close "$issue" "$ctx" >/dev/null) || fail "herdr-context.sh close $ctx failed"
context_open=false

echo "browser smoke: PASS"
