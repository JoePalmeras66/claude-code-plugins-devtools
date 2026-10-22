#!/usr/bin/env bash
set -u

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$script_dir/config.sh"
contract="$script_dir/../capabilities.json"

usage() {
  echo 'usage: capabilities.sh list | describe <capability> | resolve <capability> | map' >&2
  exit 64
}

contract_error() {
  echo 'issue-workflow capability contract is unreadable or invalid' >&2
  exit 64
}

command -v jq >/dev/null 2>&1 || {
  echo 'issue-workflow capabilities require jq' >&2
  exit 64
}
[[ -r "$contract" ]] || contract_error
jq -e '
  .schemaVersion == 1 and
  (.capabilities | type == "array" and length > 0) and
  ([.capabilities[].id] | length == (unique | length)) and
  all(.capabilities[];
    (.id | type == "string" and length > 0) and
    (.kind | type == "string") and
    (.configKeys | type == "array" and all(.[]; type == "string" and length > 0)) and
    (.required | type == "boolean") and
    (.description | type == "string") and
    (has("fallback")) and
    (.fallback == null or
      ((.fallback | type == "object" and length == 1) and
       ((.fallback.capability | type == "string" and length > 0) or
        (.fallback.generic | type == "string" and length > 0))))) and
  (.migrations | type == "array" and all(.[];
    (.issue | type == "number") and
    (.domainId | type == "string") and
    (.capabilities | type == "array" and all(.[]; type == "string")) and
    (.currentKeys | type == "array" and all(.[]; type == "string")) and
    (.note | type == "string")))
' "$contract" >/dev/null 2>&1 || contract_error

known_capability() {
  jq -e --arg id "$1" 'any(.capabilities[]; .id == $id)' "$contract" >/dev/null
}

query_contract() {
  jq -r "$@" "$contract" | tr -d '\r'
}

declare -A visiting=()
resolved_source=''
resolved_value=''

resolve_id() {
  local id="$1" key value target generic required
  local -a keys=()

  if [[ -n "${visiting[$id]:-}" ]]; then
    echo "issue-workflow capability fallback cycle at $id" >&2
    return 64
  fi
  visiting["$id"]=1

  mapfile -t keys < <(query_contract --arg id "$id" '.capabilities[] | select(.id == $id) | .configKeys[]')
  for key in "${keys[@]}"; do
    load_settings_env "$key"
    value="${!key:-}"
    if [[ -n "$value" ]]; then
      resolved_source="config:$key"
      resolved_value="$value"
      return 0
    fi
  done

  target="$(query_contract --arg id "$id" '.capabilities[] | select(.id == $id) | .fallback.capability // empty')"
  if [[ -n "$target" ]]; then
    if ! known_capability "$target"; then
      echo "issue-workflow capability $id has unknown fallback $target" >&2
      return 64
    fi
    resolve_id "$target" || return $?
    resolved_source="fallback:$target"
    return 0
  fi

  generic="$(query_contract --arg id "$id" '.capabilities[] | select(.id == $id) | .fallback.generic // empty')"
  if [[ -n "$generic" ]]; then
    case "$generic" in
      path-depth)
        load_settings_env CLAUDE_ISSUE_SINGLE_MODE_COMPONENT_DEPTH
        resolved_value="${CLAUDE_ISSUE_SINGLE_MODE_COMPONENT_DEPTH:-2}"
        ;;
      all-impacted) resolved_value='' ;;
      *)
        echo "issue-workflow capability $id has unknown generic fallback $generic" >&2
        return 64
        ;;
    esac
    resolved_source="generic:$generic"
    return 0
  fi

  required="$(query_contract --arg id "$id" '.capabilities[] | select(.id == $id) | .required')"
  if [[ "$required" == true ]]; then
    echo "issue-workflow is not configured for this project (missing ${keys[*]}); run /issue-workflow:setup and restart the session" >&2
    return 64
  fi
  resolved_source='unconfigured'
  resolved_value=''
  return 3
}

case "${1:-}" in
  list)
    [[ $# -eq 1 ]] || usage
    query_contract '.capabilities[].id'
    ;;
  describe)
    [[ $# -eq 2 ]] || usage
    known_capability "$2" || {
      echo "unknown capability: $2" >&2
      exit 64
    }
    query_contract --arg id "$2" '
      .capabilities[] | select(.id == $id) |
      "KIND=\(.kind)",
      "KEYS=\(.configKeys | join(","))",
      "REQUIRED=\(.required)",
      "FALLBACK=\(if .fallback == null then "null" elif .fallback.capability then "capability:" + .fallback.capability else "generic:" + .fallback.generic end)"
    '
    ;;
  resolve)
    [[ $# -eq 2 ]] || usage
    known_capability "$2" || {
      echo "unknown capability: $2" >&2
      exit 64
    }
    resolve_id "$2"
    result=$?
    if [[ $result -eq 0 || $result -eq 3 ]]; then
      printf 'CAPABILITY=%s\nSOURCE=%s\nVALUE=%s\n' "$2" "$resolved_source" "$resolved_value"
    fi
    exit "$result"
    ;;
  map)
    [[ $# -eq 1 ]] || usage
    declare -A mapped=()
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%$'\r'}"
      [[ "$line" == *=* ]] || continue
      key="${line%%=*}"
      [[ "$key" =~ ^CLAUDE_ISSUE_[A-Z0-9_]+$ ]] || continue
      mapped["$key"]="${line#*=}"
    done
    mapfile -t ids < <(query_contract '.capabilities[].id')
    for id in "${ids[@]}"; do
      mapfile -t keys < <(query_contract --arg id "$id" '.capabilities[] | select(.id == $id) | .configKeys[]')
      for key in "${keys[@]}"; do
        if [[ -n "${mapped[$key]+present}" ]]; then
          printf '%s=%s\n' "$id" "${mapped[$key]}"
          break
        fi
      done
    done
    ;;
  *) usage ;;
esac
