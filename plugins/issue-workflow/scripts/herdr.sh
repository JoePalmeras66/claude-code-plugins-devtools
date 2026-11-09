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
#   herdr.sh profile respond <kind> <decision>    {"kind","decision","keys"}; continue also carries "safe" (ERE)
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
#   IW_HERDR_JQ_CHECKED          internal PATH-scoped marker for a successful
#                                jq probe; not a user setting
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

script_dir="${BASH_SOURCE[0]%/*}"
[[ "${BASH_SOURCE[0]}" == */* ]] || script_dir=.
# The Herdr plugin that resolves a logical workflow role to a runtime.
profiles_plugin_id="issue-workflow.profiles"

usage() {
  cat >&2 <<'USAGE'
usage: herdr.sh call <herdr args...>
       herdr.sh probe
       herdr.sh profile capabilities
       herdr.sh profile resolve <role> [--fallback]
       herdr.sh profile respond <kind> approve|reject|cancel|continue
USAGE
  exit 64
}

resolve_bin() {
  if [[ -n "${CLAUDE_ISSUE_HERDR_BIN:-}" ]]; then
    if [[ ! -x "$CLAUDE_ISSUE_HERDR_BIN" ]]; then
      echo "herdr.sh: CLAUDE_ISSUE_HERDR_BIN is set but not executable: $CLAUDE_ISSUE_HERDR_BIN" >&2
      exit 64
    fi
    resolved_bin="$CLAUDE_ISSUE_HERDR_BIN"
    return
  fi
  if ! resolved_bin="$(command -v herdr)"; then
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
  if [[ ${IW_HERDR_JQ_CHECKED+x} && "${IW_HERDR_JQ_CHECKED-}" == "$PATH" ]]; then
    return 0
  fi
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
  export IW_HERDR_JQ_CHECKED="$PATH"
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
  read_source_value="$source"
}

cmd_call() {
  [[ $# -gt 0 ]] || usage
  local bin rc class mode line= call_attempt=0 call_n noclobber_was_set=false
  resolve_bin
  bin="$resolved_bin"
  require_jq
  # Not local: the EXIT trap runs after the function returned.
  [[ $- != *C* ]] || noclobber_was_set=true
  set -C
  while :; do
    call_attempt=$((call_attempt + 1))
    call_n="$BASHPID.$call_attempt.$RANDOM"
    call_out="${TMPDIR:-/tmp}/herdr-call.$$.$call_n.out"
    call_err="${TMPDIR:-/tmp}/herdr-call.$$.$call_n.err"
    call_class="${TMPDIR:-/tmp}/herdr-call.$$.$call_n.class"
    if : 2>/dev/null >"$call_out"; then
      if : 2>/dev/null >"$call_err"; then
        if : 2>/dev/null >"$call_class"; then
          break
        fi
        rm -f "$call_out" "$call_err"
      else
        rm -f "$call_out"
      fi
    fi
    if (( call_attempt >= 100 )); then
      [[ $noclobber_was_set == true ]] || set +C
      printf 'herdr.sh: cannot create temporary files in %s\n' "${TMPDIR:-/tmp}" >&2
      exit 1
    fi
  done
  [[ $noclobber_was_set == true ]] || set +C
  trap 'rm -f "$call_out" "$call_err" "$call_class"' EXIT
  set +e
  "$bin" "${session_args[@]}" "$@" </dev/null >|"$call_out" 2>|"$call_err"
  rc=$?
  set -e
  case "$rc" in
    0)
      # `plugin config-dir <id>` prints the directory itself (herdr 0.9.1), not
      # JSON: the boundary wraps it so callers read `.path` like every other
      # field. Whether the plugin is installed or enabled is never derived from
      # this call — `plugin list --json` answers that.
      # `agent read` and `pane read` print the terminal text itself (herdr
      # 0.9.1), not JSON: the boundary wraps it as the API's pane_read result
      # so every caller reads `.read.text`. A JSON envelope with a pane_read
      # result is unwrapped like any other; a bare pane_read object passes
      # through unchanged.
      mode=normal
      if is_read_command "$@"; then mode=read; fi
      if is_config_dir_command "$@"; then mode=config; fi
      if [[ "$mode" == read ]]; then read_source "$@"; fi
      if [[ "$mode" == normal && ! -s "$call_out" ]]; then
        # Commands without a result (`pane run`) print nothing on success.
        printf '{"type":"ok"}\n'
        return 0
      fi
      class=
      if jq -s -r --arg mode "$mode" '
        if $mode == "config" and ((last | type == "object" and (.type == "plugin_config_dir" or .result.type == "plugin_config_dir")) | not) then "wrap_config"
        elif $mode == "read" and ((last | type == "object" and (.type == "pane_read" or .result.type == "pane_read")) | not) then "wrap_read"
        elif (last == null or last == false) then "invalid"
        elif (last | type == "object" and has("id") and has("result")) then "envelope", (.[] | (try .result) | tojson)
        else "passthrough" end' "$call_out" >|"$call_class" 2>/dev/null; then
        IFS= read -r class <"$call_class" || true
        class="${class%$'\r'}"
      elif [[ "$mode" != normal ]]; then
        class="wrap_$mode"
      fi
      case "$class" in
        wrap_config)
          jq -Rsc --arg id "$3" '{type: "plugin_config_dir", plugin_id: $id,
            path: (gsub("\r"; "") | sub("^\\s+"; "") | sub("\\s+$"; ""))}' "$call_out" | tr -d '\r'
          return 0 ;;
        wrap_read)
          jq -Rsc --arg source "$read_source_value" '{type: "pane_read", read: {source: $source, format: "text", text: .}}' "$call_out" | tr -d '\r'
          return 0 ;;
        envelope)
          {
            IFS= read -r class || true
            while IFS= read -r line; do printf '%s\n' "${line//$'\r'/}"; done
            [[ -z $line ]] || printf '%s' "${line//$'\r'/}"
          } <"$call_class"
          return 0 ;;
        passthrough)
          while IFS= read -r line; do printf '%s\n' "$line"; done <"$call_out"
          [[ -z $line ]] || printf '%s' "$line"
          return 0 ;;
      esac
      {
        echo "herdr.sh: herdr exited 0 but printed no valid JSON (argv: $*)"
        echo "--- stdout ---"; cat "$call_out"
        echo "--- stderr ---"; cat "$call_err"
      } >&2
      exit 65
      ;;
    1)
      # A stream needs the original last-value classification and per-value output.
      local norm
      norm="$(jq -Rsc '. as $raw | try (fromjson | if (type == "object" and (.error | type == "object")) then
        {error: {code: (.error.code // "herdr_error"), message: (.error.message // "")}}
        else {error: {code: "herdr_error", message: ($raw | rtrimstr("\n"))}} end) catch false' "$call_err" | tr -d '\r')"
      if [[ "$norm" == false ]]; then
        if jq -e '.error | type == "object"' "$call_err" >/dev/null 2>&1; then
          jq -c '{error: {code: (.error.code // "herdr_error"), message: (.error.message // "")}}' "$call_err" | tr -d '\r'
        else
          jq -Rsc '{error: {code: "herdr_error", message: rtrimstr("\n")}}' "$call_err" | tr -d '\r'
        fi
      else
        printf '%s\n' "$norm"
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
  local fields
  plugin_found=false plugin_is_enabled=false plugin_root=
  fields="$(printf '%s' "$1" | jq -r --arg id "$profiles_plugin_id" '
    (if type == "array" then . elif (type == "object" and (.plugins | type == "array")) then .plugins else [] end)
    | map(select((.plugin_id // .id // "") == $id)) | first
    | if . == null then ["false", "false", ""]
      else ["true", (if has("enabled") then (.enabled | tostring) else "true" end),
        ((.plugin_root // .root // .path // "") | if type == "string" then . else tojson end)]
      end | @sh' 2>/dev/null)" || true
  [[ -n "$fields" ]] || return 0
  eval "set -- $fields"
  plugin_found="$1" plugin_is_enabled="$2" plugin_root="$3"
  if [[ "$plugin_root" =~ ^[A-Za-z]:[\\/] ]]; then plugin_root="${plugin_root//\\//}"; fi
}
plugin_enabled() { printf '%s' "$plugin_is_enabled"; }
plugin_root_of() { printf '%s' "$plugin_root"; }

# profile_plugin_root: sets $profile_root, or ends the script with the
# capability diagnostic. Never called in a command substitution: its refusals
# must end the script, not a subshell. Installed and enabled come from
# `plugin list --json` only, never from `plugin config-dir`.
profile_plugin_root() {
  profile_call plugin list --json
  if [[ $profile_rc -ne 0 ]]; then
    [[ $profile_rc -ne 1 ]] || printf '%s\n' "$profile_reply"
    exit "$profile_rc"
  fi
  plugin_entry "$profile_reply"
  [[ "$plugin_found" == true ]] || capability_missing "Herdr does not know a plugin $profiles_plugin_id"
  [[ "$plugin_is_enabled" == true ]] \
    || capability_missing "the plugin $profiles_plugin_id is installed but disabled (\`herdr plugin enable $profiles_plugin_id\`)"
  profile_root="$plugin_root"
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
  profile_config="$(printf '%s' "$profile_reply" | jq -r '.path // ""')"
  if [[ "$profile_config" =~ ^[A-Za-z]:[\\/] ]]; then profile_config="${profile_config//\\//}"; fi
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
      [[ "$3" =~ ^(approve|reject|cancel|continue)$ ]] || usage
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
        respond)
          shape='(.keys | type == "array" and length > 0 and all(type == "string"))'
          if [[ "$3" == continue ]]; then shape="$shape and (.safe | type == \"string\" and length > 0)"; fi
          ;;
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
  local list installed=false enabled=false path= config_path= caps= protocol_reply=
  set +e
  list="$(cmd_call plugin list --json 2>/dev/null)"
  set -e
  plugin_entry "$list"
  if [[ "$plugin_found" == true ]]; then
    installed=true
    [[ "$plugin_is_enabled" != true ]] || enabled=true
    path="$plugin_root"
    if [[ "$enabled" == true && -n "$path" && -f "$path/bin/profiles.sh" ]]; then
      set +e
      caps="$(cmd_call plugin config-dir "$profiles_plugin_id" 2>/dev/null)"
      set -e
      config_path="$(printf '%s' "$caps" | jq -r '.path // ""' 2>/dev/null || true)"
      if [[ -n "$config_path" ]]; then
        if [[ "$config_path" =~ ^[A-Za-z]:[\\/] ]]; then config_path="${config_path//\\//}"; fi
        set +e
        caps="$(cd "$path" && HERDR_PLUGIN_ID="$profiles_plugin_id" HERDR_PLUGIN_ROOT="$path" \
          HERDR_PLUGIN_CONFIG_DIR="$config_path" bash "$path/bin/profiles.sh" capabilities </dev/null 2>/dev/null)"
        set -e
        protocol_reply="$caps"
      fi
    fi
  fi
  jq -cn --arg plugin "$profiles_plugin_id" --argjson installed "$installed" --argjson enabled "$enabled" \
    --arg root "$path" --arg config "$config_path" --arg caps "$protocol_reply" \
    '{plugin: $plugin, installed: $installed, enabled: $enabled,
      root: (if $root == "" then null else $root end),
      config: (if $config == "" then null else $config end),
      protocol: (try ($caps | fromjson | .protocol // null) catch null)}' | tr -d '\r'
}

cmd_probe() {
  [[ $# -eq 0 ]] || usage
  local bin version jq_version server=false
  resolve_bin
  bin="$resolved_bin"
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
