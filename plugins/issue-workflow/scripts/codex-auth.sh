#!/usr/bin/env bash
# Codex authentication preflight of the issue-workflow plugin (ISSUE-025).
# Before the develop-issue skill opens a Herdr context or starts an agent that
# needs Codex (a `kind = codex` role or a `codex:` delegate, see
# `roles.sh codex-required`), this script makes sure the local Codex CLI is
# logged in with the user's ChatGPT account.
#
#   codex-auth.sh status   run `codex login status` and print {"state":"<s>"}
#   codex-auth.sh ensure   reuse a ChatGPT login, otherwise run `codex login`
#                          exactly once in the foreground and check again
#
# The script only ever runs `codex login status` and plain `codex login`. It
# never passes an API-key, access-token or device-auth option, never
# reads, copies or writes the Codex credential store under ~/.codex, never asks
# for or stores a key, a token or a password, and never prints the raw output
# of `codex login status` (it can carry a key prefix): only the normalized
# state reaches stdout or stderr.
#
# States of `status` (one JSON line {"state":"<s>"} on stdout):
#   authenticated       exit 0   logged in using ChatGPT
#   not_authenticated   exit 3   not logged in, or logged in with an API key or
#                                an access token (not accepted by the workflow)
#   status_error        exit 4   any other exit or unrecognised output
#   codex_unavailable   exit 64  the Codex binary is not on the PATH
#
# Exit codes of `ensure`:
#   0   authenticated with ChatGPT ({"state":"authenticated"}); no login ran
#       when the existing login was already a ChatGPT login
#   3   blocked: {"state":"blocked","reason":"login_failed|login_cancelled|
#       still_unauthenticated"}; stderr ends with the manual fallback
#         Run manually:
#         ! codex login --device-auth
#   4   `codex login status` failed before any login ({"state":"status_error"})
#   64  Codex CLI not on the PATH ({"state":"codex_unavailable"}) or wrong usage
#
# Resolution (never a hard-coded install path):
#   CLAUDE_ISSUE_CODEX_BIN   explicit binary name or path, default `codex`,
#                            resolved with `command -v`
#
# Every JSON line goes through `tr -d '\r'` so callers can compare it byte by
# byte on every platform.
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
usage: codex-auth.sh status
       codex-auth.sh ensure
USAGE
  exit 64
}

emit() { printf '%s\n' "$1" | tr -d '\r'; }

# resolve_codex: sets $codex to the resolved binary; returns 1 when it is missing.
resolve_codex() {
  codex="$(command -v "${CLAUDE_ISSUE_CODEX_BIN:-codex}" 2>/dev/null || true)"
  [[ -n "$codex" ]]
}

# probe_state: sets $state from `codex login status`. The command's output is
# only matched here and never printed.
probe_state() {
  local output rc
  if ! resolve_codex; then
    state=codex_unavailable
    return 0
  fi
  set +e
  output="$("$codex" login status 2>&1 </dev/null)"
  rc=$?
  set -e
  output="$(printf '%s' "$output" | tr -d '\r' | tr '[:upper:]' '[:lower:]')"
  if [[ $rc -eq 0 && "$output" == *"logged in using chatgpt"* ]]; then
    state=authenticated
  elif [[ "$output" == *"logged in using an api key"* || "$output" == *"api key"* \
       || "$output" == *"access token"* ]]; then
    state=not_authenticated
  elif [[ $rc -ne 0 && "$output" == *"not logged in"* ]]; then
    state=not_authenticated
  else
    state=status_error
  fi
}

state_exit() {
  case "$1" in
    authenticated) echo 0 ;;
    not_authenticated) echo 3 ;;
    codex_unavailable) echo 64 ;;
    *) echo 4 ;;
  esac
}

cmd_status() {
  probe_state
  [[ "$state" != codex_unavailable ]] \
    || echo "issue-workflow: Codex CLI not found on PATH (${CLAUDE_ISSUE_CODEX_BIN:-codex})" >&2
  emit "{\"state\":\"$state\"}"
  exit "$(state_exit "$state")"
}

blocked() {
  local reason="$1" message="$2"
  echo "issue-workflow: $message" >&2
  echo "issue-workflow: Codex is not authenticated with ChatGPT; no Codex-capable agent was started. Complete the login yourself, then rerun /issue-workflow:develop-issue." >&2
  printf 'Run manually:\n! codex login --device-auth\n' >&2
  emit "{\"state\":\"blocked\",\"reason\":\"$reason\"}"
  exit 3
}

cmd_ensure() {
  local login_rc
  probe_state
  case "$state" in
    authenticated)
      emit '{"state":"authenticated"}'
      exit 0
      ;;
    codex_unavailable)
      echo "issue-workflow: Codex CLI not found on PATH; install it or remove Codex from the Herdr profiles" >&2
      emit '{"state":"codex_unavailable"}'
      exit 64
      ;;
    status_error)
      echo "issue-workflow: 'codex login status' failed or answered something unrecognised; check the Codex CLI and rerun" >&2
      emit '{"state":"status_error"}'
      exit 4
      ;;
  esac
  # not_authenticated: exactly one interactive ChatGPT login, in the foreground
  # with the terminal inherited. Its stdout goes to stderr so this script's
  # stdout stays one JSON line. A handler (not an ignore) for INT/TERM keeps
  # this script alive when the user cancels, while the login itself still
  # receives the signal with its default disposition.
  echo "issue-workflow: Opening the ChatGPT sign-in for Codex in your browser; complete it there…" >&2
  trap ':' INT TERM
  set +e
  "$codex" login >&2
  login_rc=$?
  set -e
  trap - INT TERM
  case "$login_rc" in
    0) ;;
    130 | 143) blocked login_cancelled "the Codex login was cancelled (exit $login_rc)" ;;
    *) blocked login_failed "the Codex login failed (exit $login_rc)" ;;
  esac
  probe_state
  [[ "$state" == authenticated ]] \
    || blocked still_unauthenticated "the Codex login finished, but 'codex login status' still reports: $state"
  emit '{"state":"authenticated"}'
  exit 0
}

[[ $# -eq 1 ]] || usage
case "$1" in
  status) cmd_status ;;
  ensure) cmd_ensure ;;
  *) usage ;;
esac
