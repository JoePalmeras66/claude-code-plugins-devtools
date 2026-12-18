#!/usr/bin/env bash
# Release guard (#285, dispatch-only since #502): decides whether a CI run is
# the release run that may start the test jobs. Pure function of its
# environment, so the contract test drives it with fixtures; ci.yml and
# release-attest.yml only forward the event fields.
#
# Input env: EVENT_NAME, REF_NAME, HEAD_SHA (github.sha), CANDIDATE (dispatch
# input candidate), RELEASE_HEAD_REF, RELEASE_BASE_REF; legacy mode also
# reads PR_BASE_REF.
# Output: "release=true|false" and one "reason=<code>" line on stdout;
# "release=<bool>" is appended to $GITHUB_OUTPUT when that is set.
#
# RELEASE_HEAD_REF empty = legacy (unchanged): a pull_request into
# RELEASE_BASE_REF and a workflow_dispatch are release runs.
# RELEASE_HEAD_REF set (policy mode, #502): GitHub CI is started only by hand
# and bound to one commit.
#   pull_request                      -> false pull_request_not_release_trigger
#                                        (every action, synchronize included)
#   workflow_dispatch on RELEASE_HEAD_REF with CANDIDATE 40-hex == HEAD_SHA
#                                     -> true  release_dispatch
#   workflow_dispatch on RELEASE_BASE_REF with CANDIDATE empty or == HEAD_SHA
#                                     -> true  master_dispatch
#   CANDIDATE not 40-hex              -> false candidate_invalid
#   CANDIDATE 40-hex but != HEAD_SHA  -> false candidate_mismatch
#   dispatch on any other ref         -> false dispatch_ref
#   any other event                   -> false event_unsupported
#
# Exit 0 for every decision; exit 2 when RELEASE_BASE_REF or EVENT_NAME is
# missing.
set -euo pipefail

if [ -z "${EVENT_NAME:-}" ]; then
  echo "ci-release-guard: EVENT_NAME is required" >&2
  exit 2
fi
if [ -z "${RELEASE_BASE_REF:-}" ]; then
  echo "ci-release-guard: RELEASE_BASE_REF is required" >&2
  exit 2
fi

decide() {
  local release="$1" reason="$2"
  printf 'release=%s\nreason=%s\n' "$release" "$reason"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf 'release=%s\n' "$release" >>"$GITHUB_OUTPUT"
  fi
  exit 0
}

if [ -z "${RELEASE_HEAD_REF:-}" ]; then
  case "$EVENT_NAME" in
    pull_request)
      if [ "${PR_BASE_REF:-}" = "$RELEASE_BASE_REF" ]; then
        decide true legacy_pr
      fi
      decide false not_release_pr
      ;;
    workflow_dispatch) decide true legacy_dispatch ;;
    *) decide false event_unsupported ;;
  esac
fi

is_sha() {
  [[ "$1" =~ ^[0-9a-f]{40}$ ]]
}

candidate="${CANDIDATE:-}"
head_sha="${HEAD_SHA:-}"

case "$EVENT_NAME" in
  pull_request) decide false pull_request_not_release_trigger ;;
  workflow_dispatch)
    case "${REF_NAME:-}" in
      "$RELEASE_HEAD_REF")
        if ! is_sha "$candidate"; then
          decide false candidate_invalid
        fi
        if [ "$candidate" != "$head_sha" ]; then
          decide false candidate_mismatch
        fi
        decide true release_dispatch
        ;;
      "$RELEASE_BASE_REF")
        if [ -z "$candidate" ]; then
          decide true master_dispatch
        fi
        if ! is_sha "$candidate"; then
          decide false candidate_invalid
        fi
        if [ "$candidate" != "$head_sha" ]; then
          decide false candidate_mismatch
        fi
        decide true master_dispatch
        ;;
      *) decide false dispatch_ref ;;
    esac
    ;;
  *) decide false event_unsupported ;;
esac
