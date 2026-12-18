#!/usr/bin/env bash
# Aggregate CI gate: reads the JSON of ${{ toJSON(needs) }} from NEEDS_JSON
# (or stdin when NEEDS_JSON is unset) and fails unless every upstream job
# finished with result "success". failure, cancelled and skipped all fail.
# Pure function of its input, so the contract test drives it with fixtures.
# Release guard (#286, dispatch-only since #502): when RELEASE_HEAD_REF (the
# integration branch) is non-empty, only a commit-bound manual dispatch may
# pass, checked before the job results are read (inputs EVENT_NAME, REF_NAME,
# HEAD_SHA = github.sha, CANDIDATE = dispatch input candidate):
#   - pull_request always fails: pull_request runs carry no release gate
#     evidence (no PR event starts CI any more);
#   - workflow_dispatch passes only with REF_NAME in {RELEASE_HEAD_REF,
#     RELEASE_BASE_REF} and CANDIDATE == HEAD_SHA (40-hex); on
#     RELEASE_BASE_REF an empty CANDIDATE is accepted as well;
#   - every other event fails.
# Empty RELEASE_HEAD_REF = legacy behaviour, unchanged.
set -euo pipefail

if [ -n "${RELEASE_HEAD_REF:-}" ]; then
  if [ -z "${RELEASE_BASE_REF:-}" ]; then
    echo "ci-required: RELEASE_BASE_REF is required with RELEASE_HEAD_REF; no gate evidence" >&2
    exit 1
  fi
  case "${EVENT_NAME:-}" in
    pull_request)
      echo "ci-required: pull_request runs carry no release gate evidence" >&2
      exit 1
      ;;
    workflow_dispatch)
      candidate="${CANDIDATE:-}"
      if [ "${REF_NAME:-}" != "$RELEASE_HEAD_REF" ] && [ "${REF_NAME:-}" != "$RELEASE_BASE_REF" ]; then
        echo "ci-required: dispatch on ${REF_NAME:-<none>} is not a release ref; no gate evidence" >&2
        exit 1
      fi
      if [ -z "$candidate" ] && [ "${REF_NAME:-}" = "$RELEASE_BASE_REF" ]; then
        :
      elif ! [[ "$candidate" =~ ^[0-9a-f]{40}$ ]]; then
        echo "ci-required: candidate '${candidate}' is not a 40-hex commit; no gate evidence" >&2
        exit 1
      elif [ "$candidate" != "${HEAD_SHA:-}" ]; then
        echo "ci-required: candidate ${candidate} does not match the run commit ${HEAD_SHA:-<none>}; no gate evidence" >&2
        exit 1
      fi
      ;;
    *)
      echo "ci-required: event ${EVENT_NAME:-<none>} carries no release gate evidence" >&2
      exit 1
      ;;
  esac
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
