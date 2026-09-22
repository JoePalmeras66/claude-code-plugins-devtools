#!/usr/bin/env bash
# Minimal Herdr CLI boundary of the issue-workflow plugin. Every Herdr call of
# the plugin goes through this script, so binary resolution, session scoping,
# output validation and error normalization exist exactly once. The script
# knows nothing about issues, work packages or agents: that policy stays in the
# callers (herdr-context.sh, herdr-agent.sh, herdr-result.sh).
#
#   herdr.sh call <herdr args...>   run one Herdr command, print its JSON result
#   herdr.sh probe                  print {"bin","version","jq","server","profiles"}
#   herdr.sh profile <sub> [args]   ask Herdr which runtime a logical role gets
#
# profile is the plugin's only way to learn an agent kind, a model, an
# execution mode or the native start arguments of a role: that mapping lives in
# the Herdr plugin `issue-workflow.profiles` (this repository's
# herdr-plugins/issue-workflow-profiles) and in its owner-maintained
# profiles.ini, never here. The plugin is discovered through
# `herdr plugin list --json` and run with the configuration directory that
# `herdr plugin config-dir issue-workflow.profiles` prints — never with a
# repository path and never with CLAUDE_PLUGIN_ROOT:
#   herdr.sh profile capabilities                 {"plugin","protocol",...}
#   herdr.sh profile resolve <role> [--fallback]  {"kind","model","mode","args",...}
#   herdr.sh profile respond <kind> <decision>    {"kind","decision","keys"}
# Exit codes of profile: 0 with one JSON line; 3 and 4 pass the resolver's
# answer through ({"error":{"code","message"}} on stdout: 3 unknown_profile,
# dialog_unsupported, no_fallback; 4 invalid_profile, env_unsupported,
# config_missing); 64 profile_capability_missing when the plugin is not linked,
# disabled or incomplete (with the `herdr plugin link` hint); 65 when the
# resolver answered a shape this boundary does not accept; 70 for anything
# else. There is no default profile and no fallback to a hard-coded kind.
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

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The Herdr plugin that resolves a logical workflow role to a runtime.
profiles_plugin_id="issue-workflow.profiles"

usage() {
  cat >&2 <<'USAGE'
usage: herdr.sh call <herdr args...>
       herdr.sh probe
       herdr.sh profile capabilities
       herdr.sh profile resolve <role> [--fallback]
       herdr.sh profile respond <kind> approve|reject|cancel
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

# is_config_dir_command <herdr args...>: `plugin config-dir <plugin id>`.
is_config_dir_command() {
  [[ $# -ge 3 && "$1" == plugin && "$2" == config-dir ]]
}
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
      # `plugin config-dir <id>` prints the directory itself (herdr 0.9.1), not
      # JSON: the boundary wraps it so callers read `.path` like every other
      # field. Whether the plugin is installed or enabled is never derived from
      # this call — `plugin list --json` answers that.
      if is_config_dir_command "$@" && ! jq -e 'type == "object" and (.type == "plugin_config_dir" or .result.type == "plugin_config_dir")' "$call_out" >/dev/null 2>&1; then
        jq -Rsc --arg id "$3" '{type: "plugin_config_dir", plugin_id: $id,
          path: (gsub("\r"; "") | sub("^\\s+"; "") | sub("\\s+$"; ""))}' "$call_out" | tr -d '\r'
        return 0
      fi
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

# --- the profile capability -----------------------------------------------
# to_posix_path <path>: Herdr prints native paths; a Windows one (`C:\a\b`) is
# not a path any bash builtin can use. Everything else is passed through.
to_posix_path() {
  local p="${1:-}"
  if [[ "$p" =~ ^[A-Za-z]:[\\/] ]]; then
    p="${p//\\//}"
  fi
  printf '%s' "$p"
}

# capability_hint: how to make the resolver available on this machine.
capability_hint() {
  local dir
  dir="$(cd "$script_dir/../../.." 2>/dev/null && pwd)/herdr-plugins/issue-workflow-profiles"
  if [[ -f "$dir/herdr-plugin.toml" ]]; then
    printf 'link it with `herdr plugin link %s` and put a profiles.ini into `herdr plugin config-dir %s`' "$dir" "$profiles_plugin_id"
  else
    printf 'clone the repository and link its herdr-plugins/issue-workflow-profiles with `herdr plugin link <absolute path>`, then put a profiles.ini into `herdr plugin config-dir %s`' "$profiles_plugin_id"
  fi
}

# capability_missing <reason>: exit 64 with the code and the link hint. The
# workflow stops here instead of guessing a kind, a model or a mode.
capability_missing() {
  echo "herdr.sh: profile_capability_missing: $1; the Herdr plugin $profiles_plugin_id resolves every workflow role to its runtime — $(capability_hint)" >&2
  exit 64
}

# profile_call <herdr args...>: one boundary call whose failure is the caller's
# ($profile_reply holds stdout, $profile_rc the status).
profile_call() {
  set +e
  profile_reply="$(cmd_call "$@")"
  profile_rc=$?
  set -e
}

# plugin_entry <plugin list reply>: the plugin's record, or nothing. `enabled`
# is read with has(), never with `//`: jq's alternative operator treats `false`
# like a missing key, and a disabled plugin must not look enabled.
plugin_entry() {
  printf '%s' "$1" | jq -c --arg id "$profiles_plugin_id" '
    (if type == "array" then . elif (type == "object" and (.plugins | type == "array")) then .plugins else [] end)
    | map(select((.plugin_id // .id // "") == $id)) | first // empty' 2>/dev/null || true
}
plugin_enabled() { printf '%s' "$1" | jq -r 'if has("enabled") then (.enabled | tostring) else "true" end' 2>/dev/null || printf 'false'; }
plugin_root_of() { to_posix_path "$(printf '%s' "$1" | jq -r '.plugin_root // .root // .path // ""' 2>/dev/null || true)"; }

# profile_plugin_root: sets $profile_root, or ends the script with the
# capability diagnostic. Never called in a command substitution: its refusals
# must end the script, not a subshell. Installed and enabled come from
# `plugin list --json` only, never from `plugin config-dir`.
profile_plugin_root() {
  local entry
  profile_call plugin list --json
  if [[ $profile_rc -ne 0 ]]; then
    [[ $profile_rc -ne 1 ]] || printf '%s\n' "$profile_reply"
    exit "$profile_rc"
  fi
  entry="$(plugin_entry "$profile_reply")"
  [[ -n "$entry" ]] || capability_missing "Herdr does not know a plugin $profiles_plugin_id"
  [[ "$(plugin_enabled "$entry")" == true ]] \
    || capability_missing "the plugin $profiles_plugin_id is installed but disabled (\`herdr plugin enable $profiles_plugin_id\`)"
  profile_root="$(plugin_root_of "$entry")"
  [[ -n "$profile_root" ]] || capability_missing "Herdr reports no plugin_root for $profiles_plugin_id"
  [[ -f "$profile_root/bin/profiles.sh" ]] \
    || capability_missing "the plugin root $profile_root of $profiles_plugin_id has no bin/profiles.sh"
}

# profile_config_dir: sets $profile_config from Herdr's own answer — never a
# repository path, never CLAUDE_PLUGIN_ROOT.
profile_config_dir() {
  profile_call plugin config-dir "$profiles_plugin_id"
  if [[ $profile_rc -ne 0 ]]; then
    [[ $profile_rc -ne 1 ]] || printf '%s\n' "$profile_reply"
    exit "$profile_rc"
  fi
  profile_config="$(to_posix_path "$(printf '%s' "$profile_reply" | jq -r '.path // ""')")"
  [[ -n "$profile_config" ]] || {
    echo "herdr.sh: \`plugin config-dir $profiles_plugin_id\` answered no path: $profile_reply" >&2
    exit 65
  }
}

cmd_profile() {
  [[ $# -ge 1 ]] || usage
  local sub="$1" out rc
  case "$sub" in
    capabilities) [[ $# -eq 1 ]] || usage ;;
    resolve)
      [[ $# -eq 2 || ($# -eq 3 && "$3" == "--fallback") ]] || usage
      [[ "$2" =~ ^[a-z][a-z0-9-]*$ ]] || usage
      ;;
    respond)
      [[ $# -eq 3 ]] || usage
      [[ "$3" =~ ^(approve|reject|cancel)$ ]] || usage
      ;;
    *) usage ;;
  esac
  require_jq
  profile_plugin_root
  profile_config_dir
  # Not local: the EXIT trap runs after the function returned.
  profile_err="$(mktemp "${TMPDIR:-/tmp}/herdr-profile.XXXXXX")"
  trap 'rm -f "$profile_err"' EXIT
  set +e
  out="$(cd "$profile_root" && HERDR_PLUGIN_ID="$profiles_plugin_id" HERDR_PLUGIN_ROOT="$profile_root" \
    HERDR_PLUGIN_CONFIG_DIR="$profile_config" bash "$profile_root/bin/profiles.sh" "$@" </dev/null 2>"$profile_err")"
  rc=$?
  set -e
  case "$rc" in
    0)
      local shape
      case "$sub" in
        resolve) shape='(.kind | type == "string" and test("^[a-z][a-z0-9_-]*$")) and (.args | type == "array" and all(type == "string"))' ;;
        respond) shape='(.keys | type == "array" and length > 0 and all(type == "string"))' ;;
        *) shape='(.protocol | type == "number")' ;;
      esac
      printf '%s' "$out" | jq -e "type == \"object\" and ($shape)" >/dev/null 2>&1 || {
        echo "herdr.sh: the profile resolver answered a shape this boundary does not accept (profile $*): $out" >&2
        exit 65
      }
      printf '%s\n' "$out" | tr -d '\r'
      ;;
    3 | 4)
      # unknown_profile / dialog_unsupported / no_fallback (3) and
      # invalid_profile / env_unsupported / config_missing (4) are answers, not
      # crashes: they pass through with the resolver's own code.
      if jq -e '.error | type == "object"' "$profile_err" >/dev/null 2>&1; then
        jq -c '{error: {code: (.error.code // "profile_error"), message: (.error.message // "")}}' "$profile_err" | tr -d '\r'
      else
        jq -Rsc '{error: {code: "profile_error", message: rtrimstr("\n")}}' "$profile_err" | tr -d '\r'
      fi
      exit "$rc"
      ;;
    *)
      {
        echo "herdr.sh: the profile resolver $profile_root/bin/profiles.sh exited $rc (profile $*)"
        cat "$profile_err"
      } >&2
      exit 70
      ;;
  esac
}

# probe_profiles: the profile capability as probe evidence, best effort and
# without a running server; every unknown value is null/false, never a guess.
probe_profiles() {
  local list entry installed=false enabled=false root=null config=null protocol=null path caps
  set +e
  list="$(cmd_call plugin list --json 2>/dev/null)"
  set -e
  entry="$(plugin_entry "$list")"
  if [[ -n "$entry" ]]; then
    installed=true
    [[ "$(plugin_enabled "$entry")" != true ]] || enabled=true
    path="$(plugin_root_of "$entry")"
    [[ -z "$path" ]] || root="$(jq -cn --arg p "$path" '$p' | tr -d '\r')"
    if [[ "$enabled" == true && -n "$path" && -f "$path/bin/profiles.sh" ]]; then
      set +e
      caps="$(cmd_call plugin config-dir "$profiles_plugin_id" 2>/dev/null)"
      set -e
      caps="$(printf '%s' "$caps" | jq -r '.path // ""' 2>/dev/null || true)"
      if [[ -n "$caps" ]]; then
        caps="$(to_posix_path "$caps")"
        config="$(jq -cn --arg p "$caps" '$p' | tr -d '\r')"
        set +e
        caps="$(cd "$path" && HERDR_PLUGIN_ID="$profiles_plugin_id" HERDR_PLUGIN_ROOT="$path" \
          HERDR_PLUGIN_CONFIG_DIR="$caps" bash "$path/bin/profiles.sh" capabilities </dev/null 2>/dev/null)"
        set -e
        protocol="$(printf '%s' "$caps" | jq -c '.protocol // null' 2>/dev/null || printf 'null')"
        [[ -n "$protocol" ]] || protocol=null
      fi
    fi
  fi
  jq -cn --arg plugin "$profiles_plugin_id" --argjson installed "$installed" --argjson enabled "$enabled" \
    --argjson root "$root" --argjson config "$config" --argjson protocol "$protocol" \
    '{plugin: $plugin, installed: $installed, enabled: $enabled, root: $root, config: $config, protocol: $protocol}' | tr -d '\r'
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
    --argjson profiles "$(probe_profiles)" \
    '{bin: $bin, version: $version, jq: $jq, server: $server, profiles: $profiles}' | tr -d '\r'
}

[[ $# -ge 1 ]] || usage
cmd="$1"
shift
case "$cmd" in
  call) cmd_call "$@" ;;
  probe) cmd_probe "$@" ;;
  profile) cmd_profile "$@" ;;
  *) usage ;;
esac
