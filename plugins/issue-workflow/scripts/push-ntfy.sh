#!/usr/bin/env bash
# Provider port of push for ntfy. Library: sourcing defines only push_ntfy_* functions
# and runs nothing. Outbound HTTPS only. Address and body reach curl as a config on stdin,
# never in an argv, because the topic is a bearer secret. Proxy variables of the
# environment apply, a .curlrc does not. Needs jq and curl (CLAUDE_ISSUE_PUSH_CURL_BIN).
#
# push_ntfy_send <server> <topic> <title> <message> <click> <sequence id>
#   0 sent (2xx), 75 retryable (curl error, 408, 425, 429, 5xx), 65 rejected (the rest).
#   Sets PUSH_NTFY_CODE to the HTTP status, curl_<exit> or invalid_request.
# push_ntfy_seen <server> <topic> <sequence id> <since epoch>
#   0 present, 1 absent, 75 cache unreachable. Nothing else of the answer is used.

# push_ntfy_curl <curl options...>: config on stdin, the answer and then the status on a
# line of its own on stdout. No -L, so a redirect is never followed.
push_ntfy_curl() {
  "${CLAUDE_ISSUE_PUSH_CURL_BIN:-curl}" -q --silent --proto '=https' --connect-timeout 2 --max-time 3 \
    --write-out '\n%{http_code}' "$@" --config - 2>/dev/null
}

push_ntfy_valid() {
  [[ "$1" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ && "$2" =~ ^[A-Za-z0-9_-]{1,64}$ ]]
}

push_ntfy_send() {
  local body answer rc=0
  PUSH_NTFY_CODE=invalid_request
  push_ntfy_valid "$1" "$2" || return 65
  # shellcheck disable=SC2016
  body="$(printf '%s\037%s\037%s\037%s\037%s' "$2" "$3" "$4" "$5" "$6" | jq -cRs '
    split("\u001f") | if length == 5 then {topic:.[0], title:.[1], message:.[2], click:.[3], sequence_id:.[4]}
    else error("invalid field") end' 2>/dev/null)" || return 65
  body="${body%$'\r'}"
  body="${body//\\/\\\\}"
  body="${body//\"/\\\"}"
  answer="$(printf 'url = "%s/"\nheader = "Content-Type: application/json"\ndata-raw = "%s"\n' "$1" "$body" \
    | { push_ntfy_curl --output /dev/null; })" || rc=$?
  if (( rc != 0 )); then PUSH_NTFY_CODE="curl_$rc"; return 75; fi
  PUSH_NTFY_CODE="${answer##*$'\n'}"
  case "$PUSH_NTFY_CODE" in
    2[0-9][0-9]) return 0 ;;
    408|425|429|5[0-9][0-9]) return 75 ;;
    [1-9][0-9][0-9]) return 65 ;;
    *) PUSH_NTFY_CODE=invalid_answer; return 75 ;;
  esac
}

push_ntfy_seen() {
  local answer rc=0
  push_ntfy_valid "$1" "$2" && [[ "$4" =~ ^[0-9]+$ ]] || return 75
  answer="$(printf 'url = "%s/%s/json?poll=1&since=%s"\n' "$1" "$2" "$4" | push_ntfy_curl)" || return 75
  [[ "${answer##*$'\n'}" == 2[0-9][0-9] ]] || return 75
  # shellcheck disable=SC2016
  jq -enR --arg id "$3" 'any(inputs | fromjson? | objects; .event == "message" and .sequence_id == $id)' \
    <<<"${answer%$'\n'*}" >/dev/null 2>&1 || rc=$?
  case "$rc" in 0|1) return "$rc" ;; *) return 75 ;; esac
}
