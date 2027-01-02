#!/usr/bin/env bash
# Tests of scripts/dev-server.sh: the orchestrator-owned dev server that the
# acceptance-verifier reaches through APP_URL. A throw-away git repository
# serves a static page on a free port with the static server of
# tests/fixtures/dev-server, which this test compiles with rustc; no network
# beyond localhost. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-dev-server.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
dev_sh="$plugin_root/scripts/dev-server.sh"
summary_sh="$plugin_root/scripts/workflow-summary.sh"
[[ -x "$dev_sh" ]] || { echo "$dev_sh must exist and be executable" >&2; exit 1; }
command -v rustc >/dev/null 2>&1 || { echo "test-dev-server.sh: skipped, no rustc on the PATH"; exit 0; }
command -v curl >/dev/null 2>&1 || { echo "test-dev-server.sh: skipped, no curl on the PATH"; exit 0; }

tmp="$(fixture_tmpdir claude-dev-server-test)"
repo="$tmp/repo"
cleanup() {
  (cd "$repo" 2>/dev/null && bash "$dev_sh" stop 7 >/dev/null 2>&1) || true
  rm -rf "$tmp" || true
}
trap cleanup EXIT
mkdir -p "$repo"
git -C "$repo" init -q
printf '<p id="msg">hello</p>\n' >"$repo/index.html"

# The static server. A mistake in its source fails the test. A toolchain that
# cannot link an executable (Windows without the linker of the default
# toolchain) is not a fault of the dev server: the other installed toolchains
# are tried, and the test is skipped when none of them links.
server_src="$plugin_root/tests/fixtures/dev-server/static-server.rs"
server_bin="$tmp/static-server.exe"
rustc --edition 2021 --emit=metadata -o "$tmp/static-server.rmeta" "$server_src" 2>"$tmp/rustc.log" || { cat "$tmp/rustc.log" >&2; echo "the static server must compile" >&2; exit 1; }
build_server() {
  rustc ${1:+"+$1"} --edition 2021 -C debuginfo=0 -o "$server_bin" "$server_src" >"$tmp/rustc.log" 2>&1 && "$server_bin" free-port >/dev/null 2>&1
}
if ! build_server; then
  built=false
  while read -r toolchain _; do
    if [[ -n "$toolchain" ]] && build_server "$toolchain"; then built=true; break; fi
  done < <(rustup toolchain list 2>/dev/null || true)
  [[ $built == true ]] || { echo "test-dev-server.sh: skipped, rustc cannot build an executable here: $(grep -m1 -i error "$tmp/rustc.log" || true)"; exit 0; }
fi

port="$("$server_bin" free-port)"
[[ "$port" =~ ^[0-9]+$ ]] || { echo "the static server must name a free port, got: $port" >&2; exit 1; }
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
CLAUDE_ISSUE_DEV_SERVER_CMD="\"$server_bin\" serve $port" run start 7
[[ $rc -eq 64 ]] || { echo "a command without URL must exit 64, got $rc" >&2; exit 1; }

# The command and URL come from the project's settings file when unset.
mkdir -p "$repo/.claude"
server_json="${server_bin//\\/\\\\}"
cat >"$repo/.claude/settings.json" <<JSON
{
  "env": {
    "CLAUDE_ISSUE_DEV_SERVER_CMD": "\\"$server_json\\" serve $port",
    "CLAUDE_ISSUE_DEV_SERVER_URL": "$url"
  }
}
JSON
run start 7
[[ $rc -eq 0 ]] || { echo "start must succeed once the URL answers, got $rc: $out $err" >&2; exit 1; }
[[ "$out" == '{"state":"running","url":"'"$url"'",'* ]] || { echo "start must report running with the URL: $out" >&2; exit 1; }
summary="$repo/.claude/worktrees/workflow/issue-7/workflow-summary.json"
[[ ! -e "$summary" ]] || { echo "a successful start without a summary must not create one" >&2; exit 1; }
curl -s --max-time 5 "$url" | grep -F 'id="msg"' >/dev/null || { echo "the started server must serve the page" >&2; exit 1; }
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

# BROWSER_REQUIRED classification from the issue's plan.md. The mock command
# leaves a marker file, so a start that must not happen is detectable.
plan="$repo/.claude/worktrees/workflow/issue-7/plan.md"
pid_path="$repo/.claude/worktrees/workflow/issue-7/dev-server.pid"
marker="$tmp/started.marker"
mock_cmd="sh -c 'touch \"$marker\"; exec \"$server_bin\" serve $port'"
mkdir -p "$(dirname "$plan")"
run stop 7
(cd "$repo" && bash "$summary_sh" start 7 APPROVE >/dev/null)

# (a) `no`: exit 4 not_required, the mock is never called, no pid file.
rm -f "$marker"
printf '# Plan\n\nBROWSER_REQUIRED: no\r\n' >"$plan"
CLAUDE_ISSUE_DEV_SERVER_CMD="$mock_cmd" CLAUDE_ISSUE_DEV_SERVER_URL="$url" run start 7
[[ $rc -eq 4 && "$out" == '{"state":"not_required","classification":"no"}' ]] || { echo "BROWSER_REQUIRED: no must be exit 4 not_required, got $rc: $out $err" >&2; exit 1; }
[[ ! -e "$marker" ]] || { echo "BROWSER_REQUIRED: no must not start the dev server" >&2; exit 1; }
[[ ! -e "$pid_path" ]] || { echo "BROWSER_REQUIRED: no must not record a pid" >&2; exit 1; }
jq -e '(.metrics.devServerStarts // 0) == 0' "$summary" >/dev/null || { echo "not_required must not count a dev server start" >&2; exit 1; }

# An unconfigured start also leaves an existing summary's count untouched.
mv "$repo/.claude/settings.json" "$tmp/settings.json"
run start 7
[[ $rc -eq 3 && "$out" == '{"state":"unconfigured"}' ]] || { echo "an unconfigured start must exit 3, got $rc: $out $err" >&2; exit 1; }
jq -e '(.metrics.devServerStarts // 0) == 0' "$summary" >/dev/null || { echo "unconfigured must not count a dev server start" >&2; exit 1; }
mv "$tmp/settings.json" "$repo/.claude/settings.json"

# (b) `yes`: the unchanged start, the mock runs, stop ends it.
rm -f "$marker"
printf '# Plan\n\nBROWSER_REQUIRED: yes\n' >"$plan"
CLAUDE_ISSUE_DEV_SERVER_CMD="$mock_cmd" CLAUDE_ISSUE_DEV_SERVER_URL="$url" run start 7
[[ $rc -eq 0 && "$out" == '{"state":"running","url":"'"$url"'",'*'"classification":"yes"}' ]] || { echo "BROWSER_REQUIRED: yes must start with classification yes, got $rc: $out $err" >&2; exit 1; }
[[ -e "$marker" ]] || { echo "BROWSER_REQUIRED: yes must call the dev server command" >&2; exit 1; }
[[ -s "$pid_path" ]] || { echo "BROWSER_REQUIRED: yes must record the pid" >&2; exit 1; }
jq -e '.metrics.devServerStarts == 1' "$summary" >/dev/null || { echo "a successful start with a summary must count once" >&2; exit 1; }
run stop 7
[[ $rc -eq 0 && "$out" == '{"state":"stopped"}' && ! -e "$pid_path" ]] || { echo "stop after a yes start must report stopped: $rc $out" >&2; exit 1; }

# (c) plan without the line and (d) a malformed value: never skip, start
# with classification missing / malformed.
for case in "missing:# Plan without classification" "malformed:BROWSER_REQUIRED: maybe"; do
  expected="${case%%:*}"
  printf '%s\n' "${case#*:}" >"$plan"
  rm -f "$marker"
  CLAUDE_ISSUE_DEV_SERVER_CMD="$mock_cmd" CLAUDE_ISSUE_DEV_SERVER_URL="$url" run start 7
  [[ $rc -eq 0 && "$out" == '{"state":"running","url":"'"$url"'",'*'"classification":"'"$expected"'"}' ]] || { echo "a $expected classification must take the start path, got $rc: $out $err" >&2; exit 1; }
  [[ -e "$marker" ]] || { echo "a $expected classification must call the dev server command" >&2; exit 1; }
  run stop 7
  [[ $rc -eq 0 && "$out" == '{"state":"stopped"}' ]] || { echo "stop after a $expected start must report stopped: $rc $out" >&2; exit 1; }
done

# (e) `no` without a configured command: exit 3 unconfigured stays first.
printf 'BROWSER_REQUIRED: no\n' >"$plan"
mv "$repo/.claude/settings.json" "$tmp/settings.json"
run start 7
[[ $rc -eq 3 && "$out" == '{"state":"unconfigured"}' ]] || { echo "an unconfigured dev server must stay exit 3 even with BROWSER_REQUIRED: no, got $rc: $out $err" >&2; exit 1; }
mv "$tmp/settings.json" "$repo/.claude/settings.json"
rm -f "$plan"

echo "dev server checks passed"
