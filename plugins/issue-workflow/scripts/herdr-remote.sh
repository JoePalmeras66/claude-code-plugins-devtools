#!/usr/bin/env bash
# Read-only remote discovery and an isolated SSH pane round trip. Remote Herdr
# commands pass through cmd.exe, so every variable used in them is validated.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
herdr_sh="$script_dir/herdr.sh"
ssh_bin="${CLAUDE_ISSUE_SSH_BIN:-ssh}"
remote_bin="${CLAUDE_ISSUE_HERDR_REMOTE_BIN:-herdr}"
timeout_s="${CLAUDE_ISSUE_HERDR_REMOTE_TIMEOUT_S:-15}"

usage() {
  echo 'usage: herdr-remote.sh inventory [--target <ssh-target>]' >&2
  echo '       herdr-remote.sh poc --target <ssh-target> --session <name>' >&2
  echo '       herdr-remote.sh exec --target <ssh-target|local> [--session <name>] -- <herdr args...>' >&2
  exit 2
}
safe_name() { [[ -n "$1" && "$1" =~ ^[A-Za-z0-9._@-]+$ ]]; }
safe_arg() { [[ -n "$1" && "$1" =~ ^[A-Za-z0-9._@:-]+$ ]]; }
safe_text() { [[ -n "$1" && "$1" =~ ^[A-Za-z0-9\ ._@:=/-]+$ ]]; }
[[ "$remote_bin" =~ ^[A-Za-z0-9._-]+$ ]] || usage
[[ "$timeout_s" =~ ^[1-9][0-9]*$ ]] || usage

command_name="${1:-}"
[[ -n "$command_name" ]] || usage
shift
target=''
session=''
herdr_args=()
while (( $# )); do
  case "$1" in
    --target) (( $# >= 2 )) || usage; target="$2"; shift 2 ;;
    --session) (( $# >= 2 )) || usage; session="$2"; shift 2 ;;
    --) [[ "$command_name" == exec ]] || usage; shift; herdr_args=("$@"); break ;;
    *) usage ;;
  esac
done
case "$command_name" in
  inventory) [[ -z "$session" ]] || usage ;;
  poc) [[ -n "$target" && -n "$session" ]] || usage ;;
  exec) [[ -n "$target" && ${#herdr_args[@]} -gt 0 ]] || usage ;;
  *) usage ;;
esac
[[ -z "$target" ]] || safe_name "$target" || usage
[[ -z "$session" ]] || safe_name "$session" || usage
if [[ "$command_name" == exec ]]; then
  for i in "${!herdr_args[@]}"; do
    arg="${herdr_args[$i]}"
    if [[ "$arg" == 'echo '* ]] ||
       [[ ${#herdr_args[@]} -eq 4 && "${herdr_args[0]}" == pane && "${herdr_args[1]}" == send-text && "$i" -eq 3 ]]; then
      safe_text "$arg" || usage
    else
      safe_arg "$arg" || usage
    fi
  done
fi

ssh_call() {
  "$ssh_bin" -o BatchMode=yes -o LogLevel=ERROR -o ConnectTimeout=10 "$target" "$remote_bin" "$@" 2>&1
}

remote_exec() {
  local response_file rc=0 result=0
  response_file="$(mktemp)" || exit 4
  if [[ "$target" == local ]]; then
    if [[ -n "$session" ]]; then
      "$remote_bin" --session "$session" "${herdr_args[@]}" >"$response_file" 2>&1 || rc=$?
    else
      "$remote_bin" "${herdr_args[@]}" >"$response_file" 2>&1 || rc=$?
    fi
  elif [[ -n "$session" ]]; then
    ssh_call --session "$session" "${herdr_args[@]}" >"$response_file" || rc=$?
  else
    ssh_call "${herdr_args[@]}" >"$response_file" || rc=$?
  fi
  tr -d '\r' <"$response_file"
  if (( rc == 255 )) || grep -Fq 'Permission denied' "$response_file"; then
    result=3
  elif (( rc != 0 )); then
    result=4
  fi
  rm -f "$response_file"
  return "$result"
}

json_step() {
  jq -cn --arg step "$1" --arg request "$2" --arg response "$3" --argjson ok "$4" \
    '{step:$step,request:$request,response:$response,ok:$ok}' | tr -d '\r'
}
finish() {
  local code="$1"
  cleanup
  if (( cleanup_failed )); then code=5; fi
  jq -cn --arg result "$([[ "$code" -eq 0 ]] && echo PASS || echo FAIL)" --argjson code "$code" \
    '{result:$result,code:$code}' | tr -d '\r'
  exit "$code"
}

inventory() {
  local probe='' status='' schema='' machines='' ssh_version='' os='' wsl_json='[]'
  local cli_status=unavailable socket_status=unavailable machine_status=unavailable ssh_status=unavailable
  local distro distros='' wsl_status
  probe="$(bash "$herdr_sh" probe 2>/dev/null)" || probe=''
  if [[ -n "$probe" ]] && jq -e '.version | type == "string" and length > 0' <<<"$probe" >/dev/null 2>&1; then
    cli_status=available
  fi
  status="$(bash "$herdr_sh" call status --json 2>/dev/null)" || status=''
  schema="$(bash "$herdr_sh" call api schema --json 2>/dev/null)" || schema=''
  # The full schema exceeds the argument limit; keep only its identifying summary.
  if [[ -n "$schema" ]] && schema="$(jq -c 'select(type == "object" and length > 0) |
      {protocol, schema_version, schemas: ((.schemas // {}) | keys)}' <<<"$schema" 2>/dev/null | tr -d '\r')" && [[ -n "$schema" ]]; then
    socket_status=available
  else
    schema=''
  fi
  machines="$(bash "$herdr_sh" call machine list 2>/dev/null)" || machines=''
  if [[ -n "$machines" ]] && jq -e '(.machines // []) | length > 0' <<<"$machines" >/dev/null 2>&1; then
    machine_status=available
  fi
  if [[ -n "$target" ]]; then
    ssh_version="$(ssh_call --version)" || ssh_version=''
    [[ -n "$ssh_version" ]] && ssh_status=available
  fi
  os="$(uname -s)"
  if [[ "$os" == MINGW* || "$os" == MSYS* || "$os" == CYGWIN* ]] && command -v wsl.exe >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
    # Windows emits UTF-16LE; an ASCII shim in tests remains readable.
    if command -v iconv >/dev/null 2>&1; then
      distros="$(timeout "${timeout_s}s" wsl.exe -l -q 2>/dev/null | iconv -f UTF-16LE -t UTF-8 2>/dev/null)" || distros=''
      distros="$(tr -d '\r' <<<"$distros")"
      [[ -z "$distros" ]] || safe_name "${distros%%$'\n'*}" || distros=''
    fi
    [[ -n "$distros" ]] || distros="$(timeout "${timeout_s}s" wsl.exe -l -q 2>/dev/null)" || distros=''
    while IFS= read -r distro; do
      distro="${distro//$'\r'/}"
      [[ -n "$distro" ]] || continue
      wsl_status=unavailable
      if safe_name "$distro"; then
        if timeout "${timeout_s}s" wsl.exe -d "$distro" -- command -v herdr </dev/null >/dev/null 2>&1; then
          wsl_status=available
        else
          case "$?" in 124|137) wsl_status=unknown ;; esac
        fi
      else
        wsl_status=unknown
      fi
      wsl_json="$(jq -cn --argjson old "$wsl_json" --arg name "$distro" --arg status "$wsl_status" '$old + [{name:$name,status:$status}]' | tr -d '\r')"
    done <<<"$distros"
  fi
  jq -cn --argjson probe "${probe:-null}" --argjson status "${status:-null}" \
    --argjson schema "${schema:-null}" --argjson machines "${machines:-null}" \
    --arg version "$(jq -r '.version // ""' <<<"${probe:-null}")" --arg os "$os" \
    --argjson wsl "$wsl_json" --arg target "$target" --arg ssh_version "$ssh_version" \
    --arg cli_status "$cli_status" --arg socket_status "$socket_status" \
    --arg machine_status "$machine_status" --arg ssh_status "$ssh_status" '
    {herdr:{version:$version,client:($status.client.version // null),server:($status.server.version // null),protocol:($status.protocol // $status.server.protocol // null)},
     runtime:{os:$os,windows:($os|test("^(MINGW|MSYS|CYGWIN)")),wsl:$wsl},
     interfaces:[
       {name:"cli",status:$cli_status,auth:"local",request:"herdr.sh probe",response:$probe},
       {name:"socket_api",status:$socket_status,auth:"local socket",request:"herdr api schema --json",response:$schema},
       {name:"ssh_cli",status:$ssh_status,auth:"SSH key",request:(if $target == "" then null else "ssh " + $target + " herdr --version" end),response:(if $ssh_version == "" then null else $ssh_version end)},
       {name:"remote_attach",status:"manual",auth:"SSH key",request:"herdr --remote",response:null},
       {name:"machine_api",status:$machine_status,auth:"saved SSH machine",request:"herdr machine list",response:$machines},
       {name:"http_api",status:"unavailable",auth:null,request:null,response:null}]}' | tr -d '\r'
}

workspace_id=''
cleanup_failed=0
cleanup() {
  local response='' ok=false
  if [[ -n "$workspace_id" ]]; then
    response="$(ssh_call --session "$session" workspace close "$workspace_id")" && ok=true || :
    [[ "$ok" == true ]] || cleanup_failed=1
    json_step cleanup "herdr --session $session workspace close $workspace_id" "$response" "$ok"
    workspace_id=''
  fi
}

poc() {
  local response='' rc=0 nonce='' marker='' label='' pane='' result=0
  trap cleanup EXIT
  response="$("$ssh_bin" -o BatchMode=yes -o LogLevel=ERROR -o ConnectTimeout=10 \
    -o PubkeyAuthentication=no -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no \
    "$target" "$remote_bin" --version 2>&1)" && rc=0 || rc=$?
  if (( rc != 255 )) || [[ "$response" != *'Permission denied'* ]]; then
    json_step negative_auth 'ssh with public key, password and keyboard auth disabled' "$response" false
    finish 6
  fi
  json_step negative_auth 'ssh with public key, password and keyboard auth disabled' "$response" true

  response="$(ssh_call --version)" && rc=0 || rc=$?
  if (( rc != 0 )) || [[ -z "$response" ]]; then
    json_step version 'herdr --version' "$response" false
    if (( rc == 255 )) || [[ "$response" == *'Permission denied'* ]]; then finish 3; else finish 4; fi
  fi
  json_step version 'herdr --version' "$response" true

  response="$(ssh_call session list)" && rc=0 || rc=$?
  if (( rc != 0 )) || ! awk -v name="$session" '$1 == name && $0 ~ /running/ {found=1} END {exit !found}' <<<"$response"; then
    json_step session_list 'herdr session list' "$response" false
    finish 4
  fi
  json_step session_list 'herdr session list' "$response" true

  response="$(ssh_call --session "$session" pane list)" && rc=0 || rc=$?
  if (( rc != 0 )) || ! jq -e '.result.panes // .panes | type == "array"' <<<"$response" >/dev/null 2>&1; then
    json_step pane_list "herdr --session $session pane list" "$response" false
    finish 4
  fi
  json_step pane_list "herdr --session $session pane list" "$response" true

  nonce="$(date +%s)${RANDOM}${RANDOM}"
  label="iw-remote-poc-$nonce"
  marker="IW_REMOTE_POC_$nonce"
  response="$(ssh_call --session "$session" workspace create --label "$label" --no-focus)" && rc=0 || rc=$?
  if (( rc == 0 )); then
    workspace_id="$(jq -r '.result.workspace.workspace_id // .workspace.workspace_id // empty' <<<"$response" 2>/dev/null)" || workspace_id=''
    pane="$(jq -r '.result.root_pane.pane_id // .root_pane.pane_id // empty' <<<"$response" 2>/dev/null)" || pane=''
  fi
  if ! safe_arg "$workspace_id" || ! safe_arg "$pane"; then
    json_step input "herdr --session $session workspace create --label $label --no-focus" "$response" false
    finish 4
  fi
  response="$(ssh_call --session "$session" pane run "$pane" "echo $marker")" && rc=0 || rc=$?
  if (( rc != 0 )); then
    json_step input "herdr --session $session pane run $pane echo $marker" "$response" false
    finish 5
  fi
  json_step input "herdr --session $session pane run $pane echo $marker" "$response" true
  response="$(ssh_call --session "$session" pane wait-output "$pane" --match "$marker" --timeout "$((timeout_s * 1000))")" && rc=0 || rc=$?
  if (( rc != 0 )); then
    json_step output "herdr --session $session pane wait-output $pane --match $marker --timeout $((timeout_s * 1000))" "$response" false
    finish 5
  fi
  response="$(ssh_call --session "$session" pane read "$pane" --source recent)" && rc=0 || rc=$?
  # The echoed command line also contains the marker; require the output line itself.
  if (( rc != 0 )) || ! awk -v m="$marker" '{sub(/\r$/, "")} $0 == m {f=1} END {exit !f}' <<<"$response"; then result=5; fi
  json_step output "herdr --session $session pane read $pane --source recent" "$response" "$([[ $result -eq 0 ]] && echo true || echo false)"
  finish "$result"
}

case "$command_name" in
  inventory) inventory ;;
  poc) poc ;;
  exec) remote_exec ;;
esac
