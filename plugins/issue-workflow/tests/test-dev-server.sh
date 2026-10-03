#!/usr/bin/env bash
# Tests of scripts/dev-server.sh: the orchestrator-owned dev server that the
# acceptance-verifier reaches through APP_URL. A throw-away git repository
# serves a static page with `python -m http.server` on a free port; no
# network beyond localhost. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-dev-server.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dev_sh="$plugin_root/scripts/dev-server.sh"
[[ -x "$dev_sh" ]] || { echo "$dev_sh must exist and be executable" >&2; exit 1; }
python_bin="$(command -v python3 || command -v python || true)"
[[ -n "$python_bin" ]] || { echo "test-dev-server.sh: skipped, no python on the PATH"; exit 0; }
command -v curl >/dev/null 2>&1 || { echo "test-dev-server.sh: skipped, no curl on the PATH"; exit 0; }

tmp="$(mktemp -d "${TMPDIR:-$plugin_root}/claude-dev-server-test.XXXXXX")"
repo="$tmp/repo"
cleanup() {
  (cd "$repo" 2>/dev/null && bash "$dev_sh" stop 7 >/dev/null 2>&1) || true
  rm -rf "$tmp" || true
}
trap cleanup EXIT
mkdir -p "$repo"
git -C "$repo" init -q
printf '<p id="msg">hello</p>\n' >"$repo/index.html"
unset CLAUDE_ISSUE_DEV_SERVER_CMD CLAUDE_ISSUE_DEV_SERVER_URL CLAUDE_ISSUE_DEV_SERVER_TIMEOUT_MS

port="$("$python_bin" -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
url="http://127.0.0.1:$port/"

run() {
  set +e
  out="$(cd "$repo" && bash "$dev_sh" "$@" 2>"$tmp/err")"
  rc=$?
  set -e
  err="$(cat "$tmp/err")"
}

# Usage.
for bad in "" "start" "start 0" "start x" "bogus 7" "start 7 extra"; do
  run $bad
  [[ $rc -eq 64 ]] || { echo "dev-server.sh '$bad' must exit 64, got $rc" >&2; exit 1; }
done

# No command configured: nothing starts, exit 3.
run start 7
[[ $rc -eq 3 && "$out" == '{"state":"unconfigured"}' ]] || { echo "an unconfigured dev server must be exit 3 unconfigured, got $rc: $out $err" >&2; exit 1; }
[[ ! -e "$repo/.claude/worktrees/workflow/issue-7/dev-server.pid" ]] || { echo "an unconfigured start must not record a pid" >&2; exit 1; }

# A command without URL is a configuration error.
CLAUDE_ISSUE_DEV_SERVER_CMD="\"$python_bin\" -m http.server $port --bind 127.0.0.1" run start 7
[[ $rc -eq 64 ]] || { echo "a command without URL must exit 64, got $rc" >&2; exit 1; }

# The command and URL come from the project's settings file when unset.
mkdir -p "$repo/.claude"
py_json="${python_bin//\\/\\\\}"
cat >"$repo/.claude/settings.json" <<JSON
{
  "env": {
    "CLAUDE_ISSUE_DEV_SERVER_CMD": "\\"$py_json\\" -m http.server $port --bind 127.0.0.1",
    "CLAUDE_ISSUE_DEV_SERVER_URL": "$url"
  }
}
JSON
run start 7
[[ $rc -eq 0 ]] || { echo "start must succeed once the URL answers, got $rc: $out $err" >&2; exit 1; }
[[ "$out" == '{"state":"running","url":"'"$url"'",'* ]] || { echo "start must report running with the URL: $out" >&2; exit 1; }
curl -s --max-time 5 "$url" | grep -Fq 'id="msg"' || { echo "the started server must serve the page" >&2; exit 1; }
pid="$(cat "$repo/.claude/worktrees/workflow/issue-7/dev-server.pid")"
[[ -n "$pid" ]] || { echo "start must record the pid" >&2; exit 1; }
run status 7
[[ $rc -eq 0 && "$out" == '{"state":"running",'* ]] || { echo "status must see the running server: $out" >&2; exit 1; }

# A second start replaces the server instead of colliding with it.
run start 7
[[ $rc -eq 0 ]] || { echo "a second start must replace the recorded server, got $rc: $out $err" >&2; exit 1; }

# Stop ends it, removes the pid file and is idempotent.
run stop 7
[[ $rc -eq 0 && "$out" == '{"state":"stopped"}' ]] || { echo "stop must report stopped: $rc $out" >&2; exit 1; }
[[ ! -e "$repo/.claude/worktrees/workflow/issue-7/dev-server.pid" ]] || { echo "stop must remove the pid file" >&2; exit 1; }
for _ in 1 2 3 4 5 6 7 8 9 10; do
  curl -s -o /dev/null --max-time 1 "$url" || break
  sleep 0.5
done
if curl -s -o /dev/null --max-time 1 "$url"; then echo "stop must end the server" >&2; exit 1; fi
run stop 7
[[ $rc -eq 0 && "$out" == '{"state":"stopped"}' ]] || { echo "a second stop must be a no-op: $rc $out" >&2; exit 1; }
run status 7
[[ "$out" == '{"state":"stopped"}' ]] || { echo "status after stop must be stopped: $out" >&2; exit 1; }

# A command that exits at once is exit 6 exited, with the log named.
CLAUDE_ISSUE_DEV_SERVER_CMD="false" CLAUDE_ISSUE_DEV_SERVER_URL="$url" run start 7
[[ $rc -eq 6 && "$out" == '{"state":"failed","reason":"exited",'* ]] || { echo "a dying server must be exit 6 exited, got $rc: $out" >&2; exit 1; }

# A server that never answers is exit 6 timeout and is stopped.
CLAUDE_ISSUE_DEV_SERVER_CMD="sleep 30" CLAUDE_ISSUE_DEV_SERVER_URL="$url" CLAUDE_ISSUE_DEV_SERVER_TIMEOUT_MS=1500 run start 7
[[ $rc -eq 6 && "$out" == '{"state":"failed","reason":"timeout",'* ]] || { echo "a silent server must be exit 6 timeout, got $rc: $out" >&2; exit 1; }
[[ ! -e "$repo/.claude/worktrees/workflow/issue-7/dev-server.pid" ]] || { echo "a timed-out start must not leave a pid file" >&2; exit 1; }

# Invalid timeout.
CLAUDE_ISSUE_DEV_SERVER_TIMEOUT_MS=5 run start 7
[[ $rc -eq 64 ]] || { echo "an invalid timeout must exit 64, got $rc" >&2; exit 1; }

echo "dev server checks passed"
