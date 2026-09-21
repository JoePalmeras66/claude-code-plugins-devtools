#!/usr/bin/env bash
# Minimal Herdr CLI boundary of the issue-workflow plugin. Every Herdr call of
# the plugin goes through this script, so binary resolution, session scoping,
# output validation and error normalization exist exactly once. The script
# knows nothing about issues, work packages or agents: that policy stays in the
# callers (herdr-context.sh, herdr-agent.sh, herdr-result.sh).
#
#   herdr.sh call <herdr args...>   run one Herdr command, print its JSON result
#   herdr.sh probe                  print {"bin","version","jq","server"} as JSON
#
# Resolution (never a hard-coded install path):
#   CLAUDE_ISSUE_HERDR_BIN       explicit binary, must be executable
#   PATH                         otherwise `herdr` on the PATH
#   CLAUDE_ISSUE_HERDR_SESSION   when set, every call is prefixed with
#                                `--session <name>` (isolated named server)
#   jq                           hard prerequisite of the Herdr scripts; the
#                                pre-existing scripts stay jq-free
#
# Exit codes of `call`:
#   0   Herdr succeeded; the CLI's envelope {"id": "cli:...", "result": {...}}
#       is unwrapped to the bare result object, other JSON is printed
#       unchanged, an empty stdout (`pane run`) becomes {"type":"ok"}, and the
#       plain text of `agent read`/`pane read` becomes
#       {"type":"pane_read","read":{"source","format":"text","text"}}
#   1   Herdr reported an error: stdout carries {"error":{"code","message"}}
#       (Herdr's stderr JSON normalized; non-JSON stderr wrapped as
#       code "herdr_error")
#   2   Herdr rejected the command line (its stderr is passed through)
#   64  binary or jq missing, or wrong usage of this script
#   65  Herdr exited 0 but printed no valid JSON
#   70  Herdr exited with any other status (crash, signal, ...)
#
# Every JSON line this script composes itself goes through `tr -d '\r'`: the
# Windows build of jq writes CRLF, and the callers parse the output with jq
# again or compare it byte by byte.
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
usage: herdr.sh call <herdr args...>
       herdr.sh probe
USAGE
  exit 64
}

resolve_bin() {
  if [[ -n "${CLAUDE_ISSUE_HERDR_BIN:-}" ]]; then
    if [[ ! -x "$CLAUDE_ISSUE_HERDR_BIN" ]]; then
      echo "herdr.sh: CLAUDE_ISSUE_HERDR_BIN is set but not executable: $CLAUDE_ISSUE_HERDR_BIN" >&2
      exit 64
    fi
    printf '%s\n' "$CLAUDE_ISSUE_HERDR_BIN"
    return
  fi
  if ! command -v herdr; then
    cat >&2 <<'MSG'
herdr.sh: the Herdr CLI was not found. Either put `herdr` on the PATH of the
Claude Code session or set CLAUDE_ISSUE_HERDR_BIN to the binary (for example
in the "env" block of .claude/settings.json). The issue-workflow implementers
run as Herdr agents; without Herdr the develop-issue skill cannot start them.
MSG
    exit 64
  fi
}

require_jq() {
  # `jq --version` rather than `command -v`: a broken shim must fail here, not
  # halfway through a call.
  if ! jq --version >/dev/null 2>&1; then
    cat >&2 <<'MSG'
herdr.sh: jq is required by the Herdr scripts of the issue-workflow plugin (it
validates and normalizes every Herdr response). Install jq and make sure it is
on the PATH of the Claude Code session.
MSG
    exit 64
  fi
}

session_args=()
if [[ -n "${CLAUDE_ISSUE_HERDR_SESSION:-}" ]]; then
  session_args=(--session "$CLAUDE_ISSUE_HERDR_SESSION")
fi

# is_read_command <herdr args...>: `agent read` or `pane read`.
is_read_command() {
  [[ $# -ge 2 && ( "$1" == agent || "$1" == pane ) && "$2" == read ]]
}
# read_source <herdr args...>: the --source of a read command (default recent).
read_source() {
  local source=recent
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --source) source="${2:-recent}"; shift 2 ;;
      --source=*) source="${1#--source=}"; shift ;;
      *) shift ;;
    esac
  done
  printf '%s' "$source"
}

cmd_call() {
  [[ $# -gt 0 ]] || usage
  local bin rc
  bin="$(resolve_bin)"
  require_jq
  # Not local: the EXIT trap runs after the function returned.
  call_out="$(mktemp "${TMPDIR:-/tmp}/herdr-out.XXXXXX")"
  call_err="$(mktemp "${TMPDIR:-/tmp}/herdr-err.XXXXXX")"
  trap 'rm -f "$call_out" "$call_err"' EXIT
  set +e
  "$bin" "${session_args[@]}" "$@" </dev/null >"$call_out" 2>"$call_err"
  rc=$?
  set -e
  case "$rc" in
    0)
      # `agent read` and `pane read` print the terminal text itself (herdr
      # 0.9.1), not JSON: the boundary wraps it as the API's pane_read result
      # so every caller reads `.read.text`. A JSON envelope with a pane_read
      # result is unwrapped like any other; a bare pane_read object passes
      # through unchanged.
      if is_read_command "$@" && ! jq -e 'type == "object" and (.type == "pane_read" or .result.type == "pane_read")' "$call_out" >/dev/null 2>&1; then
        jq -Rsc --arg source "$(read_source "$@")" '{type: "pane_read", read: {source: $source, format: "text", text: .}}' "$call_out" | tr -d '\r'
        return 0
      fi
      if [[ ! -s "$call_out" ]]; then
        # Commands without a result (`pane run`) print nothing on success.
        printf '{"type":"ok"}\n'
        return 0
      fi
      if jq -e . "$call_out" >/dev/null 2>&1; then
        # The Herdr CLI wraps every API result as {"id": "cli:...", "result":
        # {...}}; the callers see the bare result object (its "type" tells
        # them what it is). Anything else is printed unchanged.
        if jq -e 'type == "object" and has("id") and has("result")' "$call_out" >/dev/null 2>&1; then
          jq -c '.result' "$call_out" | tr -d '\r'
        else
          cat "$call_out"
        fi
        return 0
      fi
      {
        echo "herdr.sh: herdr exited 0 but printed no valid JSON (argv: $*)"
        echo "--- stdout ---"; cat "$call_out"
        echo "--- stderr ---"; cat "$call_err"
      } >&2
      exit 65
      ;;
    1)
      if jq -e '.error | type == "object"' "$call_err" >/dev/null 2>&1; then
        jq -c '{error: {code: (.error.code // "herdr_error"), message: (.error.message // "")}}' "$call_err" | tr -d '\r'
      else
        jq -Rsc '{error: {code: "herdr_error", message: rtrimstr("\n")}}' "$call_err" | tr -d '\r'
      fi
      exit 1
      ;;
    2)
      cat "$call_err" >&2
      exit 2
      ;;
    *)
      {
        echo "herdr.sh: herdr exited with unexpected status $rc (argv: $*)"
        cat "$call_err"
      } >&2
      exit 70
      ;;
  esac
}

cmd_probe() {
  [[ $# -eq 0 ]] || usage
  local bin version jq_version server=false
  bin="$(resolve_bin)"
  require_jq
  if ! version="$("$bin" --version </dev/null 2>/dev/null | head -n 1 | sed -E 's/^herdr[[:space:]]+//; s/[[:space:]]+$//')" || [[ -z "$version" ]]; then
    echo "herdr.sh: $bin did not answer \`--version\`; is it a Herdr binary?" >&2
    exit 70
  fi
  jq_version="$(jq --version 2>/dev/null | head -n 1)"
  # A stopped server is a probe result, not a probe failure: `status --json`
  # exits 0 either way and reports .server.running.
  if "$bin" "${session_args[@]}" status --json </dev/null 2>/dev/null | jq -e '.server.running == true' >/dev/null 2>&1; then
    server=true
  fi
  jq -cn --arg bin "$bin" --arg version "$version" --arg jq "$jq_version" --argjson server "$server" \
    '{bin: $bin, version: $version, jq: $jq, server: $server}' | tr -d '\r'
}

[[ $# -ge 1 ]] || usage
cmd="$1"
shift
case "$cmd" in
  call) cmd_call "$@" ;;
  probe) cmd_probe "$@" ;;
  *) usage ;;
esac
