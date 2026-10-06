#!/usr/bin/env bash
# Aggregate CI gate: reads the JSON of ${{ toJSON(needs) }} from NEEDS_JSON
# (or stdin when NEEDS_JSON is unset) and fails unless every upstream job
# finished with result "success". failure, cancelled and skipped all fail.
# Pure function of its input, so the contract test drives it with fixtures.
set -euo pipefail

if ! command -v jq >/dev/null 2>&1; then
  echo "ci-required: jq is required" >&2
  exit 2
fi

if [ -n "${NEEDS_JSON+x}" ]; then
  needs="$NEEDS_JSON"
else
  needs="$(cat)"
fi

if ! total="$(printf '%s' "$needs" | jq -er 'if type == "object" then length else error("not an object") end' 2>/dev/null)"; then
  echo "ci-required: input is not a JSON object of job results" >&2
  exit 1
fi

if [ "$total" -eq 0 ]; then
  echo "ci-required: no upstream jobs in the input" >&2
  exit 1
fi

bad="$(printf '%s' "$needs" | jq -r 'to_entries[] | select((.value.result // "missing") != "success") | "\(.key): \(.value.result // "missing")"')"
if [ -n "$bad" ]; then
  printf '%s\n' "$bad"
  echo "ci-required: $(printf '%s\n' "$bad" | wc -l | tr -d ' ') of $total required jobs did not succeed" >&2
  exit 1
fi

echo "all $total required jobs succeeded"
