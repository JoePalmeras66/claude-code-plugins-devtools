#!/usr/bin/env bash
set -euo pipefail

fixture_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

if (( $# != 1 )); then
  printf 'usage: runner.sh <node-id>|--list|collect\n' >&2
  exit 2
fi

if [[ "$1" == --list || "$1" == collect ]]; then
  if [[ ${CORE_GATE_STUB_NODES+x} ]]; then
    if [[ -n "${CORE_GATE_STUB_NODES//[[:space:]]/}" ]]; then
      read -r -a nodes <<< "$CORE_GATE_STUB_NODES" || true
      for node in "${nodes[@]}"; do
        printf '%s\n' "$node"
      done
    fi
  else
    if command -v jq >/dev/null 2>&1; then
      jq -r '.profiles[].nodes[].id' "$fixture_dir/manifest.json"
    else
      awk '
        /"nodes"[[:space:]]*:[[:space:]]*\[/ { in_nodes = 1; next }
        in_nodes {
          if (/^[[:space:]]*"id"[[:space:]]*:/) {
            id = $0
            sub(/^[[:space:]]*"id"[[:space:]]*:[[:space:]]*"/, "", id)
            sub(/".*/, "", id)
            print id
          }
          object_depth += gsub(/\{/, "{") - gsub(/\}/, "}")
          if (object_depth == 0 && /^[[:space:]]*][[:space:]]*,?[[:space:]]*$/) in_nodes = 0
        }
      ' "$fixture_dir/manifest.json"
    fi
  fi
  exit 0
fi

node="$1"
switch_var="CORE_GATE_STUB_$(printf '%s' "$node" | LC_ALL=C tr '[:lower:]' '[:upper:]' | LC_ALL=C tr -c '[:alnum:]' '_')"
behaviour=pass

if [[ ${!switch_var+x} ]]; then
  behaviour="${!switch_var}"
elif [[ ${CORE_GATE_STUB_FILE+x} ]]; then
  if [[ ! -f "$CORE_GATE_STUB_FILE" || ! -r "$CORE_GATE_STUB_FILE" ]]; then
    printf 'runner: cannot read switch file: %s\n' "$CORE_GATE_STUB_FILE" >&2
    exit 2
  fi
  while IFS='=' read -r switch_node switch_behaviour || [[ -n "$switch_node" ]]; do
    if [[ "$switch_node" == "$node" ]]; then
      behaviour="$switch_behaviour"
      break
    fi
  done < "$CORE_GATE_STUB_FILE"
fi

case "$behaviour" in
  pass)
    printf 'PASS %s\n' "$node"
    ;;
  fail)
    printf 'FAIL %s: assertion failed\n' "$node"
    exit 1
    ;;
  skip)
    printf 'SKIPPED %s\n' "$node"
    ;;
  timeout)
    sleep "${CORE_GATE_STUB_SLEEP:-30}"
    ;;
  dependency)
    printf 'dependency unavailable: %s\n' "$node"
    exit 75
    ;;
  missing)
    printf 'runner: command not found\n' >&2
    exit 127
    ;;
  *)
    printf 'runner: unknown behaviour: %s\n' "$behaviour" >&2
    exit 2
    ;;
esac
