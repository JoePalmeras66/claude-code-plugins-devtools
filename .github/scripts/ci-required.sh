#!/usr/bin/env bash
# Aggregate CI gate: reads the JSON of ${{ toJSON(needs) }} from NEEDS_JSON
# (or stdin when NEEDS_JSON is unset) and fails unless every upstream job
# finished with result "success". failure, cancelled and skipped all fail.
# Pure function of its input, so the contract test drives it with fixtures.
# Release guard (#286): when RELEASE_HEAD_REF (the integration branch) is
# non-empty, only the release PR RELEASE_HEAD_REF -> RELEASE_BASE_REF may pass;
# any other PR (PR_HEAD_REF -> PR_BASE_REF) fails before the job results are
# read. Fork check (#285): the release PR head repository PR_HEAD_REPO must be
# non-empty and equal to REPOSITORY, otherwise a fork branch named like the
# integration branch could produce gate evidence. Empty RELEASE_HEAD_REF =
# legacy behaviour, unchanged.
set -euo pipefail

if [ -n "${RELEASE_HEAD_REF:-}" ]; then
  if [ "${PR_HEAD_REF:-}" != "$RELEASE_HEAD_REF" ] || [ "${PR_BASE_REF:-}" != "${RELEASE_BASE_REF:-}" ] || [ -z "${RELEASE_BASE_REF:-}" ]; then
    echo "ci-required: not a release PR (${PR_HEAD_REF:-} -> ${PR_BASE_REF:-}); no gate evidence" >&2
    exit 1
  fi
  if [ -z "${PR_HEAD_REPO:-}" ] || [ "${PR_HEAD_REPO:-}" != "${REPOSITORY:-}" ]; then
    echo "ci-required: release PR head is not from this repository (${PR_HEAD_REPO:-}); no gate evidence" >&2
    exit 1
  fi
fi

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
