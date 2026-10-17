#!/usr/bin/env bash
# Dev server of the project under verification. The orchestrator starts it
# before an acceptance-verifier attempt and stops it afterwards, so the
# verifier only receives APP_URL and never needs a shell approval to bring
# the application up for its browser checks.
#
#   dev-server.sh start  <issue>   start the server, wait until URL answers
#   dev-server.sh status <issue>   report whether the recorded server lives
#   dev-server.sh stop   <issue>   stop the recorded server (idempotent)
#
# Configuration (optional keys of the project's .claude/settings.json "env"
# block, written by /issue-workflow:setup for projects with a frontend):
#   CLAUDE_ISSUE_DEV_SERVER_CMD         command that serves the application
#   CLAUDE_ISSUE_DEV_SERVER_URL         URL that answers once it is up
#   CLAUDE_ISSUE_DEV_SERVER_TIMEOUT_MS  start budget, 1000..600000 (default
#                                       60000)
#
# State lives in .claude/worktrees/workflow/issue-<n>/: dev-server.pid (the process) and
# dev-server.log (its output). Every command prints one JSON line.
# A successful start increments metrics.devServerStarts when the issue's
# workflow-summary.json already exists; it never creates a summary.
#
# Exit codes:
#   0   start: the URL answers {"state":"running","url","pid","log",
#       "classification":"yes|missing|malformed"};
#       status: {"state":"running"|"stopped"}; stop: {"state":"stopped"}
#   3   start: no CLAUDE_ISSUE_DEV_SERVER_CMD configured ({"state":"unconfigured"})
#       — the project has no dev server, nothing was started; checked first
#   4   start: the issue's plan.md says `BROWSER_REQUIRED: no`
#       ({"state":"not_required","classification":"no"}) — no criterion needs
#       a browser, nothing was started and no pid file written. A missing
#       plan or line (`missing`) or any value other than exactly yes/no
#       (`malformed`) takes the normal start path.
#   6   start: the URL did not answer in time or the process exited
#       ({"state":"failed","reason":"timeout|exited","log"}); it was stopped
#   64  usage error, a command without URL, an invalid timeout, curl missing
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$script_dir/config.sh"

usage() {
  echo "usage: dev-server.sh start|status|stop <issue>" >&2
  exit 64
}

command_name="${1:-}"
issue="${2:-}"
[[ $# -eq 2 && "$issue" =~ ^[1-9][0-9]*$ ]] || usage

root="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "dev-server.sh: not inside a git repository" >&2; exit 64; }
cd "$root"
workflow_dir=".claude/worktrees/workflow/issue-$issue"
pid_file="$workflow_dir/dev-server.pid"
log_file="$workflow_dir/dev-server.log"

# json <key> <value>...: one flat JSON object of string values.
json() {
  local out="" key value
  while [[ $# -ge 2 ]]; do
    key="$1" value="$2"
    shift 2
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    out+="${out:+,}\"$key\":\"$value\""
  done
  printf '{%s}\n' "$out"
}

alive() { [[ -n "${1:-}" ]] && kill -0 "$1" 2>/dev/null; }

# stop_pid <pid>: the server and everything it started. On Windows (Git Bash)
# the command runs as a native process tree that only taskkill reaches; on
# POSIX the job is its own process group.
stop_pid() {
  local pid="$1" winpid=""
  alive "$pid" || return 0
  [[ -r "/proc/$pid/winpid" ]] && winpid="$(cat "/proc/$pid/winpid" 2>/dev/null || true)"
  if [[ -n "$winpid" ]] && command -v taskkill >/dev/null 2>&1; then
    taskkill //T //F //PID "$winpid" >/dev/null 2>&1 || true
  fi
  kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    alive "$pid" || return 0
    sleep 0.3
  done
  kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
}

recorded_pid() { [[ -r "$pid_file" ]] && tr -d '\r\n ' <"$pid_file" || true; }

cmd_stop() {
  local pid
  pid="$(recorded_pid)"
  [[ -z "$pid" ]] || stop_pid "$pid"
  rm -f "$pid_file"
  json state stopped
}

cmd_status() {
  local pid
  pid="$(recorded_pid)"
  if alive "$pid"; then
    json state running pid "$pid"
  else
    json state stopped
  fi
}

# browser_classification: yes | no | missing | malformed, from the value of the
# last `BROWSER_REQUIRED:` line of the issue's plan.md (CR stripped, trimmed).
# A missing plan or line is `missing`, any value other than exactly yes/no is
# `malformed`; both take the start path (never skip optimistically).
browser_classification() {
  local plan="$workflow_dir/plan.md" line="" value
  [[ -r "$plan" ]] || { echo missing; return 0; }
  line="$(grep -E '^BROWSER_REQUIRED:' "$plan" 2>/dev/null | tail -n 1 || true)"
  [[ -n "$line" ]] || { echo missing; return 0; }
  value="${line#BROWSER_REQUIRED:}"
  value="${value//$'\r'/}"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  case "$value" in
    yes|no) echo "$value" ;;
    *) echo malformed ;;
  esac
}

cmd_start() {
  local cmd url timeout_ms deadline pid now classification
  load_settings_env CLAUDE_ISSUE_DEV_SERVER_CMD CLAUDE_ISSUE_DEV_SERVER_URL CLAUDE_ISSUE_DEV_SERVER_TIMEOUT_MS
  cmd="${CLAUDE_ISSUE_DEV_SERVER_CMD:-}"
  url="${CLAUDE_ISSUE_DEV_SERVER_URL:-}"
  timeout_ms="${CLAUDE_ISSUE_DEV_SERVER_TIMEOUT_MS:-60000}"
  if [[ -z "$cmd" ]]; then
    json state unconfigured
    exit 3
  fi
  classification="$(browser_classification)"
  if [[ "$classification" == no ]]; then
    json state not_required classification no
    exit 4
  fi
  [[ -n "$url" ]] || { echo "dev-server.sh: CLAUDE_ISSUE_DEV_SERVER_CMD is set but CLAUDE_ISSUE_DEV_SERVER_URL is not; run /issue-workflow:setup" >&2; exit 64; }
  [[ "$timeout_ms" =~ ^[0-9]+$ && "$timeout_ms" -ge 1000 && "$timeout_ms" -le 600000 ]] \
    || { echo "dev-server.sh: CLAUDE_ISSUE_DEV_SERVER_TIMEOUT_MS must be 1000..600000, got '$timeout_ms'" >&2; exit 64; }
  command -v curl >/dev/null 2>&1 || { echo "dev-server.sh: curl is required to wait for $url" >&2; exit 64; }
  mkdir -p "$workflow_dir"
  # A server left over from an earlier attempt is stopped first, never reused.
  pid="$(recorded_pid)"
  [[ -z "$pid" ]] || stop_pid "$pid"
  # Job control gives the server its own process group, so stop reaches its
  # children; exec lets the recorded pid be the server itself.
  set -m
  bash -c "exec $cmd" >"$log_file" 2>&1 </dev/null &
  pid=$!
  set +m
  printf '%s\n' "$pid" >"$pid_file"
  deadline=$(( $(date +%s) * 1000 + timeout_ms ))
  while :; do
    if curl -s -o /dev/null --max-time 2 "$url"; then
      if [[ -f "$workflow_dir/workflow-summary.json" ]]; then
        bash "$script_dir/workflow-summary.sh" metric "$issue" add devServerStarts >/dev/null 2>&1 || true
      fi
      json state running url "$url" pid "$pid" log "$log_file" classification "$classification"
      return 0
    fi
    if ! alive "$pid"; then
      rm -f "$pid_file"
      json state failed reason exited log "$log_file"
      exit 6
    fi
    now=$(( $(date +%s) * 1000 ))
    if [[ "$now" -ge "$deadline" ]]; then
      stop_pid "$pid"
      rm -f "$pid_file"
      json state failed reason timeout log "$log_file"
      exit 6
    fi
    sleep 0.5
  done
}

case "$command_name" in
  start) cmd_start ;;
  status) cmd_status ;;
  stop) cmd_stop ;;
  *) usage ;;
esac
