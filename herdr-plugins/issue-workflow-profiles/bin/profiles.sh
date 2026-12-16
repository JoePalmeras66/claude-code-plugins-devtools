#!/usr/bin/env bash
# Herdr plugin `issue-workflow.profiles`: the single resolver that turns a
# logical workflow role of the issue-workflow plugin into a runtime — agent
# kind, model, execution mode and the native start arguments of that runtime —
# and that maps the semantic dialog decisions approve/reject/cancel to the keys
# of a given agent kind, plus a guarded continue policy for safe runtime states.
# The Claude Code plugin knows role ids only; every
# provider, model and mode name lives here, in the owner's configuration.
#
#   profiles.sh capabilities                 what this resolver can do
#   profiles.sh resolve <role> [--fallback]  the runtime of one role
#   profiles.sh respond <kind> <decision>    the keys of one dialog decision
#   profiles.sh doctor                       validate the whole configuration
#
# Configuration, strictly one file: "$HERDR_PLUGIN_CONFIG_DIR/profiles.ini"
# (Herdr owns that directory; `herdr plugin config-dir issue-workflow.profiles`
# prints it). The variable is set by Herdr when it runs a plugin command; this
# script never guesses a path, never reads a repository file and never falls
# back to a default profile.
#
# Grammar (INI, `#` and `;` start a comment, also at the end of a value):
#   [profile <role>]   <role> matches ^[a-z][a-z0-9-]*$
#     kind      = <agent kind>        required, ^[a-z][a-z0-9_-]*$
#     model     = <model>             optional, opaque to the workflow
#     mode      = <execution mode>    optional, opaque to the workflow
#     args      = <native arguments>  optional, shell-word split, quote-aware,
#                                     never evaluated; ${model} is expanded
#                                     textually (and needs a model)
#     gates     = hooks               optional, the only value today
#     commit    = self | orchestrator optional, default self: who commits the
#                                     agent's work (the agent itself, or the
#                                     orchestrator after the agent reports)
#     delegate_agent = <subagent>     optional, kind = claude only, no
#                                     whitespace: the Claude-Code subagent the
#                                     outer role hands the editing to
#     delegate_mode  = background | foreground
#                                     required with delegate_agent, forbidden
#                                     without it
#     delegate_args  = <arguments>    optional, needs delegate_agent; shell-word
#                                     split, quote-aware, never evaluated, no
#                                     ${model} expansion; with delegate_agent =
#                                     codex:codex-rescue they must contain
#                                     --fresh and none of --resume,
#                                     --resume-last, --background, --wait
#     fallback  = <other profile>     optional, depth 1, no cycles; recovery
#                                     after a stall or blocked delegate
#     exhausted = <ERE>               optional, pane text meaning this provider
#                                     has no usage left; pause the same profile
#     busy      = <ERE>               optional, the pane text that means "the
#                                     turn ended but a background shell/task
#                                     of the agent still runs"
#     prompt    = inline | file      optional, default inline; file sends one
#                                     line naming the prompt file instead of
#                                     its multi-line text
#   [dialog <kind>]    <kind> matches ^[a-z][a-z0-9_-]*$
#     approve|reject|cancel = <key names, space separated>
#     safe     = <ERE>               optional with continue; safe pane text
#     continue = <key names>         optional with safe; space separated
#
# Output: exactly one JSON line on stdout; every error is
# {"error":{"code","message"}} on stderr with an empty stdout.
#
# Exit codes:
#   0   success
#   3   unknown_profile, dialog_unsupported, no_fallback (a deterministic
#       "not configured" answer, never a default)
#   4   invalid_profile, env_unsupported, config_missing (the configuration is
#       there but cannot be trusted)
#   64  usage error (wrong arguments, no HERDR_PLUGIN_CONFIG_DIR, no jq)
set -euo pipefail

plugin_id="issue-workflow.profiles"
protocol=1

usage() {
  cat >&2 <<'USAGE'
usage: profiles.sh capabilities
       profiles.sh resolve <role> [--fallback]
       profiles.sh respond <kind> approve|reject|cancel|continue
       profiles.sh doctor

Configuration: $HERDR_PLUGIN_CONFIG_DIR/profiles.ini
USAGE
  exit 64
}

# fail <exit> <code> <message>: the error shape of this resolver.
fail() {
  local status="$1" code="$2" message="$3"
  jq -cn --arg code "$code" --arg message "$message" '{error: {code: $code, message: $message}}' | tr -d '\r' >&2
  exit "$status"
}

jq --version >/dev/null 2>&1 || {
  echo "profiles.sh: jq is required by the issue-workflow.profiles resolver" >&2
  exit 64
}

[[ -n "${HERDR_PLUGIN_CONFIG_DIR:-}" ]] || {
  echo "profiles.sh: HERDR_PLUGIN_CONFIG_DIR is not set; Herdr sets it for every plugin command (\`herdr plugin config-dir $plugin_id\`)" >&2
  exit 64
}
config="$HERDR_PLUGIN_CONFIG_DIR/profiles.ini"

# --- configuration --------------------------------------------------------
declare -A profile_values=()
declare -A dialog_values=()
declare -A section_seen=()
profile_names=()
dialog_names=()
parse_errors=()

# add_error <code> <message>
add_error() { parse_errors+=("$1"$'\t'"$2"); }

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# strip_comment <value>: drops a trailing `# …` or `; …` that follows whitespace.
strip_comment() {
  local s="$1"
  s="${s%%[[:space:]]#*}"
  s="${s%%[[:space:]];*}"
  printf '%s' "$s"
}

# read_config: fills profile_values/dialog_values or parse_errors. A missing
# file is config_missing; nothing else is ever assumed.
read_config() {
  local line raw section="" kind="" name key value lineno=0
  if [[ ! -f "$config" ]]; then
    add_error config_missing "no profile configuration at $config; create it (see the README of $plugin_id)"
    return 0
  fi
  while IFS= read -r raw || [[ -n "$raw" ]]; do
    lineno=$((lineno + 1))
    line="$(trim "${raw%$'\r'}")"
    [[ -n "$line" ]] || continue
    case "$line" in
      '#'* | ';'*) continue ;;
    esac
    if [[ "$line" == \[*\] ]]; then
      section="$(trim "${line:1:${#line}-2}")"
      kind="${section%% *}"
      name="$(trim "${section#"$kind"}")"
      case "$kind" in
        profile)
          [[ "$name" =~ ^[a-z][a-z0-9-]*$ ]] \
            || { add_error invalid_profile "line $lineno: '[profile $name]' is not a role id (^[a-z][a-z0-9-]*\$)"; section=""; continue; }
          ;;
        dialog)
          [[ "$name" =~ ^[a-z][a-z0-9_-]*$ ]] \
            || { add_error invalid_profile "line $lineno: '[dialog $name]' is not an agent kind (^[a-z][a-z0-9_-]*\$)"; section=""; continue; }
          ;;
        *)
          add_error invalid_profile "line $lineno: unknown section '[$section]'; only [profile <role>] and [dialog <kind>] exist"
          section=""
          continue
          ;;
      esac
      if [[ -n "${section_seen[$kind/$name]:-}" ]]; then
        add_error invalid_profile "line $lineno: '[$kind $name]' is declared twice"
        section=""
        continue
      fi
      section_seen["$kind/$name"]=1
      case "$kind" in
        profile) profile_names+=("$name") ;;
        dialog) dialog_names+=("$name") ;;
      esac
      section="$kind/$name"
      continue
    fi
    if [[ "$line" != *=* ]]; then
      add_error invalid_profile "line $lineno: '$line' is neither a section nor a 'key = value' line"
      continue
    fi
    key="$(trim "${line%%=*}")"
    value="$(trim "$(strip_comment "${line#*=}")")"
    if [[ -z "$section" ]]; then
      add_error invalid_profile "line $lineno: '$key' stands outside any [profile <role>] or [dialog <kind>] section"
      continue
    fi
    case "${section%%/*}" in
      profile)
        case "$key" in
          kind | model | mode | args | gates | commit | delegate_agent | delegate_mode | delegate_args | fallback | exhausted | busy | prompt)
            profile_values["${section#profile/}|$key"]="$value"
            ;;
          env)
            add_error env_unsupported "line $lineno: '[${section/\// }]' declares 'env'; Herdr 0.9.1 \`agent start\` cannot pass environment variables to an agent, so a profile must not rely on them"
            ;;
          *)
            add_error invalid_profile "line $lineno: '[${section/\// }]' has no key '$key'; allowed: kind, model, mode, args, gates, commit, delegate_agent, delegate_mode, delegate_args, fallback, exhausted, busy, prompt"
            ;;
        esac
        ;;
      dialog)
        case "$key" in
          approve | reject | cancel | safe | continue) dialog_values["${section#dialog/}|$key"]="$value" ;;
          *) add_error invalid_profile "line $lineno: '[${section/\// }]' has no key '$key'; allowed: approve, reject, cancel, safe, continue" ;;
        esac
        ;;
    esac
  done <"$config"
}

# profile_value <name> <key>
profile_value() { printf '%s' "${profile_values["$1|$2"]:-}"; }

has_profile() {
  local p
  for p in ${profile_names[@]+"${profile_names[@]}"}; do
    [[ "$p" == "$1" ]] && return 0
  done
  return 1
}

# split_args <string>: quote-aware shell-word splitting into split_args_out,
# without `eval` and without any expansion the owner did not write.
split_args_out=()
split_args() {
  local s="$1" cur="" c single=0 double=0 have=0 i
  split_args_out=()
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    if ((single)); then
      if [[ "$c" == "'" ]]; then single=0; else cur+="$c"; fi
      continue
    fi
    if ((double)); then
      if [[ "$c" == '"' ]]; then double=0; else cur+="$c"; fi
      continue
    fi
    case "$c" in
      "'") single=1; have=1 ;;
      '"') double=1; have=1 ;;
      ' ' | $'\t')
        if ((have)); then
          split_args_out+=("$cur")
          cur=""
          have=0
        fi
        ;;
      *)
        cur+="$c"
        have=1
        ;;
    esac
  done
  ((single == 0 && double == 0)) || return 1
  ((have == 0)) || split_args_out+=("$cur")
  return 0
}

# validate_profile <name>: appends every problem of one profile to parse_errors.
validate_profile() {
  local name="$1" kind model mode args gates commit fallback exhausted busy prompt target
  local delegate_agent delegate_mode delegate_args
  kind="$(profile_value "$name" kind)"
  delegate_agent="$(profile_value "$name" delegate_agent)"
  delegate_mode="$(profile_value "$name" delegate_mode)"
  delegate_args="$(profile_value "$name" delegate_args)"
  model="$(profile_value "$name" model)"
  mode="$(profile_value "$name" mode)"
  args="$(profile_value "$name" args)"
  gates="$(profile_value "$name" gates)"
  commit="$(profile_value "$name" commit)"
  fallback="$(profile_value "$name" fallback)"
  exhausted="$(profile_value "$name" exhausted)"
  busy="$(profile_value "$name" busy)"
  [[ -n "$kind" ]] || add_error invalid_profile "[profile $name] has no 'kind'; a profile without an agent kind resolves to nothing"
  [[ -z "$kind" || "$kind" =~ ^[a-z][a-z0-9_-]*$ ]] \
    || add_error invalid_profile "[profile $name] kind '$kind' is not a Herdr agent kind (^[a-z][a-z0-9_-]*\$)"
  [[ ! "$model" =~ [[:space:]] ]] || add_error invalid_profile "[profile $name] model '$model' must not contain whitespace"
  [[ ! "$mode" =~ [[:space:]] ]] || add_error invalid_profile "[profile $name] mode '$mode' must not contain whitespace"
  if [[ -n "$gates" && "$gates" != hooks ]]; then
    add_error invalid_profile "[profile $name] gates '$gates' is unknown; the only value today is 'hooks'"
  fi
  prompt="$(profile_value "$name" prompt)"
  if [[ -n "$prompt" && "$prompt" != inline && "$prompt" != file ]]; then
    add_error invalid_profile "[profile $name] prompt '$prompt' is unknown; allowed: inline, file"
  fi
  if [[ -n "$commit" && "$commit" != self && "$commit" != orchestrator ]]; then
    add_error invalid_profile "[profile $name] commit '$commit' is unknown; allowed: self, orchestrator"
  fi
  if [[ -z "$delegate_agent" ]]; then
    [[ -z "$delegate_mode" ]] \
      || add_error invalid_profile "[profile $name] delegate_mode '$delegate_mode' needs a 'delegate_agent'"
    [[ -z "$delegate_args" ]] \
      || add_error invalid_profile "[profile $name] delegate_args need a 'delegate_agent'"
  else
    [[ "$kind" == claude ]] \
      || add_error invalid_profile "[profile $name] delegate_agent '$delegate_agent' needs kind 'claude'; kind '$kind' cannot delegate to a Claude-Code subagent"
    [[ ! "$delegate_agent" =~ [[:space:]] ]] \
      || add_error invalid_profile "[profile $name] delegate_agent '$delegate_agent' must not contain whitespace"
    if [[ -z "$delegate_mode" ]]; then
      add_error invalid_profile "[profile $name] delegate_agent '$delegate_agent' has no 'delegate_mode'; allowed: background, foreground"
    elif [[ "$delegate_mode" != background && "$delegate_mode" != foreground ]]; then
      add_error invalid_profile "[profile $name] delegate_mode '$delegate_mode' is unknown; allowed: background, foreground"
    fi
  fi
  split_args_out=()
  if [[ -n "$delegate_args" ]] && ! split_args "$delegate_args"; then
    add_error invalid_profile "[profile $name] delegate_args have an unbalanced quote: $delegate_args"
  elif [[ "$delegate_agent" == codex:codex-rescue ]]; then
    # Every rescue call is a fresh Codex task: parallel packages must never
    # continue one shared implicit "latest" rescue thread, and the role waits
    # through the subagent tool's own background execution, so codex-rescue's
    # --background (returns at once) and --wait have no place here either.
    local element has_fresh=false
    for element in ${split_args_out[@]+"${split_args_out[@]}"}; do
      case "$element" in
        --fresh) has_fresh=true ;;
        --resume | --resume=* | --resume-last | --resume-last=* | --background | --background=* | --wait | --wait=*)
          add_error invalid_profile "[profile $name] delegate_args must not contain '$element' for delegate_agent 'codex:codex-rescue'; every rescue call is a fresh task (--fresh) the role waits for itself"
          ;;
      esac
    done
    [[ "$has_fresh" == true ]] \
      || add_error invalid_profile "[profile $name] delegate_args must contain '--fresh' for delegate_agent 'codex:codex-rescue'; parallel packages must never share an implicit rescue thread"
  fi
  if [[ "$args" == *'${model}'* && -z "$model" ]]; then
    add_error invalid_profile "[profile $name] args use \${model} but the profile has no 'model'"
  fi
  if [[ -n "$args" ]] && ! split_args "$args"; then
    add_error invalid_profile "[profile $name] args have an unbalanced quote: $args"
  fi
  # A here-string, never a pipeline into grep: an early-exiting consumer of a
  # pipe gets EPIPE under `set -o pipefail`. grep answers 0/1 for a usable
  # pattern and 2 for a broken one.
  local grep_rc ere_key ere_value
  for ere_key in exhausted busy; do
    ere_value="${!ere_key}"
    [[ -n "$ere_value" ]] || continue
    grep_rc=0
    set +e
    grep -Eq -- "$ere_value" <<<"" >/dev/null 2>&1
    grep_rc=$?
    set -e
    [[ $grep_rc -le 1 ]] || add_error invalid_profile "[profile $name] $ere_key '$ere_value' is not a valid extended regular expression"
  done
  if [[ -n "$fallback" ]]; then
    if [[ "$fallback" == "$name" ]]; then
      add_error invalid_profile "[profile $name] falls back to itself"
    elif ! has_profile "$fallback"; then
      add_error invalid_profile "[profile $name] falls back to '$fallback', which is not a [profile $fallback] section"
    else
      target="$(profile_value "$fallback" fallback)"
      [[ -z "$target" ]] \
        || add_error invalid_profile "[profile $name] falls back to '$fallback', which declares a fallback itself; fallbacks are one level deep and never a cycle"
    fi
  fi
}

# validate_dialog <kind>: a continue policy needs both keys and must never
# classify known permission or trust prompts as safe runtime states.
validate_dialog() {
  local kind="$1" safe keys grep_rc sample
  safe="${dialog_values["$kind|safe"]:-}"
  keys="${dialog_values["$kind|continue"]:-}"
  if [[ -n "${dialog_values["$kind|safe"]+x}" || -n "${dialog_values["$kind|continue"]+x}" ]]; then
    if [[ -z "$safe" || -z "$keys" ]]; then
      add_error invalid_profile "[dialog $kind] 'safe' and 'continue' must both have values"
      return 0
    fi
  else
    return 0
  fi
  # Match the profile exhausted/busy ERE compile check: grep returns 2 for a
  # broken pattern. Test samples only after the expression compiles.
  grep_rc=0
  set +e
  grep -Eq -- "$safe" <<<"" >/dev/null 2>&1
  grep_rc=$?
  set -e
  if [[ $grep_rc -gt 1 ]]; then
    add_error invalid_profile "[dialog $kind] safe '$safe' is not a valid extended regular expression"
    return 0
  fi
  for sample in \
    'Is this a project you created or one you trust?' \
    'Yes, I trust this folder' \
    'Do you want to proceed?' \
    'Do you want to make this edit' \
    'Allow' \
    'Always allow' \
    'Allow command?'; do
    if grep -Eq -- "$safe" <<<"$sample"; then
      add_error invalid_profile "[dialog $kind] safe '$safe' matches a protected permission or trust prompt"
      return 0
    fi
  done
}

# load: read and validate; every command but `capabilities` needs this.
load() {
  local name
  read_config
  for name in ${profile_names[@]+"${profile_names[@]}"}; do
    validate_profile "$name"
  done
  for name in ${dialog_names[@]+"${dialog_names[@]}"}; do
    validate_dialog "$name"
  done
}

# require_valid: the first problem ends the command (exit 4).
require_valid() {
  local first code message
  if [[ ${#parse_errors[@]} -eq 0 ]]; then
    return 0
  fi
  first="${parse_errors[0]}"
  code="${first%%$'\t'*}"
  message="${first#*$'\t'}"
  fail 4 "$code" "$message"
}

# --- commands -------------------------------------------------------------
cmd_capabilities() {
  [[ $# -eq 0 ]] || usage
  jq -cn --arg plugin "$plugin_id" --argjson protocol "$protocol" --arg config "$config" \
    '{plugin: $plugin, protocol: $protocol, resolve: true, respond: true, config: $config}' | tr -d '\r'
}

# emit_profile <name> <fallbackOf>
emit_profile() {
  local name="$1" fallback_of="$2" args model
  model="$(profile_value "$name" model)"
  args="$(profile_value "$name" args)"
  split_args_out=()
  if [[ -n "$args" ]]; then
    split_args "$args" || fail 4 invalid_profile "[profile $name] args have an unbalanced quote: $args"
    local i
    for ((i = 0; i < ${#split_args_out[@]}; i++)); do
      split_args_out[i]="${split_args_out[i]//\$\{model\}/$model}"
    done
  fi
  local args_json
  args_json="$(jq -cn '$ARGS.positional' --args -- ${split_args_out[@]+"${split_args_out[@]}"} | tr -d '\r')"
  # The delegate: its args are split like `args`, never evaluated and never
  # given ${model} — they belong to the subagent call, not to the runtime.
  local delegate_agent delegate_args delegate_json=null
  delegate_agent="$(profile_value "$name" delegate_agent)"
  if [[ -n "$delegate_agent" ]]; then
    delegate_args="$(profile_value "$name" delegate_args)"
    split_args_out=()
    if [[ -n "$delegate_args" ]]; then
      split_args "$delegate_args" || fail 4 invalid_profile "[profile $name] delegate_args have an unbalanced quote: $delegate_args"
    fi
    delegate_json="$(jq -cn --arg a "$delegate_agent" --arg m "$(profile_value "$name" delegate_mode)" \
      '{agent: $a, mode: $m, args: $ARGS.positional}' --args -- ${split_args_out[@]+"${split_args_out[@]}"} | tr -d '\r')"
  fi
  jq -cn --arg profile "$name" --arg kind "$(profile_value "$name" kind)" --arg model "$model" \
    --arg mode "$(profile_value "$name" mode)" --arg gates "$(profile_value "$name" gates)" \
    --arg commit "$(profile_value "$name" commit)" --argjson delegate "$delegate_json" \
    --arg fallback "$(profile_value "$name" fallback)" --arg exhausted "$(profile_value "$name" exhausted)"     --arg busy "$(profile_value "$name" busy)" \
    --arg prompt "$(profile_value "$name" prompt)" \
    --arg fallbackOf "$fallback_of" --argjson args "$args_json" \
    'def n: if . == "" then null else . end;
     {profile: $profile, kind: $kind, model: ($model | n), mode: ($mode | n), args: $args,
      gates: ($gates | n), commit: (if $commit == "" then "self" else $commit end), delegate: $delegate,
      fallback: ($fallback | n), exhausted: ($exhausted | n), busy: ($busy | n),
      prompt: (if $prompt == "" then "inline" else $prompt end),
      fallbackOf: ($fallbackOf | n)}' | tr -d '\r'
}

cmd_resolve() {
  local role="" want_fallback=false target
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --fallback) want_fallback=true; shift ;;
      -*) usage ;;
      *)
        [[ -z "$role" ]] || usage
        role="$1"
        shift
        ;;
    esac
  done
  [[ -n "$role" ]] || usage
  load
  require_valid
  has_profile "$role" || fail 3 unknown_profile "no [profile $role] in $config; the workflow role '$role' has no runtime here"
  if [[ "$want_fallback" == true ]]; then
    target="$(profile_value "$role" fallback)"
    [[ -n "$target" ]] || fail 3 no_fallback "[profile $role] declares no 'fallback'; there is nothing to fall back to"
    emit_profile "$target" "$role"
    return 0
  fi
  emit_profile "$role" ""
}

cmd_respond() {
  [[ $# -eq 2 ]] || usage
  local kind="$1" decision="$2" keys safe
  case "$decision" in
    approve | reject | cancel | continue) ;;
    *) usage ;;
  esac
  load
  require_valid
  keys="${dialog_values["$kind|$decision"]:-}"
  [[ -n "$keys" ]] \
    || fail 3 dialog_unsupported "no [dialog $kind] with a '$decision' key in $config; the dialogs of agent kind '$kind' must be answered by hand"
  if [[ "$decision" == continue ]]; then
    safe="${dialog_values["$kind|safe"]}"
    jq -cn --arg kind "$kind" --arg keys "$keys" --arg safe "$safe" \
      '{kind: $kind, decision: "continue", keys: ($keys | split(" ") | map(select(length > 0))), safe: $safe}' | tr -d '\r'
    return 0
  fi
  jq -cn --arg kind "$kind" --arg decision "$decision" --arg keys "$keys" \
    '{kind: $kind, decision: $decision, keys: ($keys | split(" ") | map(select(length > 0)))}' | tr -d '\r'
}

cmd_doctor() {
  [[ $# -eq 0 ]] || usage
  local errors_json profiles_json dialogs_json
  load
  errors_json="$(printf '%s\n' ${parse_errors[@]+"${parse_errors[@]}"} \
    | jq -Rsc 'split("\n") | map(select(length > 0)) | map(split("\t")) | map({code: .[0], message: (.[1] // "")})' | tr -d '\r')"
  profiles_json="$(jq -cn '$ARGS.positional' --args -- ${profile_names[@]+"${profile_names[@]}"} | tr -d '\r')"
  dialogs_json="$(jq -cn '$ARGS.positional' --args -- ${dialog_names[@]+"${dialog_names[@]}"} | tr -d '\r')"
  jq -cn --arg config "$config" --argjson profiles "$profiles_json" --argjson dialogs "$dialogs_json" \
    --argjson errors "$errors_json" \
    '{config: $config, profiles: $profiles, dialogs: $dialogs, errors: $errors}' | tr -d '\r'
  [[ ${#parse_errors[@]} -eq 0 ]] || exit 4
}

[[ $# -ge 1 ]] || usage
command_name="$1"
shift
case "$command_name" in
  capabilities) cmd_capabilities "$@" ;;
  resolve) cmd_resolve "$@" ;;
  respond) cmd_respond "$@" ;;
  doctor) cmd_doctor "$@" ;;
  *) usage ;;
esac
