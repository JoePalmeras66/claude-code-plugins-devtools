#!/usr/bin/env bash
# Example test-hardware adapter for factory-capacity.sh (optional port).
# Activate it with CLAUDE_ISSUE_CAPACITY_TEST_HARDWARE=<path of this file>; the
# capacity module runs it as `bash <path> capacity` and expects one JSON line
# {schema:1,workers:n,available:bool}. It contacts no network and starts no
# process: the values come from the environment, so a real adapter replaces
# this body with its own (read-only) query of the external test hardware.
#   CLAUDE_ISSUE_CAPACITY_ADAPTER_WORKERS    workers offered, default 0
#   CLAUDE_ISSUE_CAPACITY_ADAPTER_AVAILABLE  true|false, default false
#   CLAUDE_ISSUE_CAPACITY_ADAPTER_FAIL       1 simulates a failing adapter (exit 1)
# While available is false, or when the adapter fails, it contributes 0 workers.
set -euo pipefail

[[ "${1:-}" == capacity ]] || { echo 'usage: test-hardware-adapter.sh capacity' >&2; exit 64; }
[[ "${CLAUDE_ISSUE_CAPACITY_ADAPTER_FAIL:-0}" != 1 ]] || { echo 'adapter unavailable' >&2; exit 1; }

workers="${CLAUDE_ISSUE_CAPACITY_ADAPTER_WORKERS:-0}"
available="${CLAUDE_ISSUE_CAPACITY_ADAPTER_AVAILABLE:-false}"
[[ "$workers" =~ ^[0-9]{1,5}$ ]] || { echo 'invalid CLAUDE_ISSUE_CAPACITY_ADAPTER_WORKERS' >&2; exit 1; }
[[ "$available" == true || "$available" == false ]] || { echo 'invalid CLAUDE_ISSUE_CAPACITY_ADAPTER_AVAILABLE' >&2; exit 1; }
printf '{"schema":1,"workers":%s,"available":%s}\n' "$workers" "$available"
