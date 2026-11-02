#!/usr/bin/env bash
# Release guard (#285): decides whether a CI run is the release run that may
# start the test jobs. Pure function of its environment, so the contract test
# drives it with fixtures; ci.yml only forwards the event fields.
#
# Input env: EVENT_NAME, PR_ACTION, PR_HEAD_REF, PR_BASE_REF, PR_HEAD_REPO,
# REPOSITORY, PR_DRAFT, REF_NAME, RELEASE_HEAD_REF, RELEASE_BASE_REF.
# Output: "release=true|false" and one "reason=<code>" line on stdout;
# "release=<bool>" is appended to $GITHUB_OUTPUT when that is set.
#
# RELEASE_HEAD_REF empty = legacy: a pull_request into RELEASE_BASE_REF and a
# workflow_dispatch are release runs. RELEASE_HEAD_REF set: only a same-repo,
# non-draft pull_request RELEASE_HEAD_REF -> RELEASE_BASE_REF with action
# opened|reopened|synchronize|ready_for_review, or a workflow_dispatch on
# RELEASE_BASE_REF, is a release run; everything else is not.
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

case "$EVENT_NAME" in
  pull_request)
    if [ "${PR_HEAD_REF:-}" != "$RELEASE_HEAD_REF" ] || [ "${PR_BASE_REF:-}" != "$RELEASE_BASE_REF" ]; then
      decide false not_release_pr
    fi
    if [ -z "${PR_HEAD_REPO:-}" ] || [ "${PR_HEAD_REPO:-}" != "${REPOSITORY:-}" ]; then
      decide false foreign_head_repo
    fi
    if [ "${PR_DRAFT:-}" = "true" ]; then
      decide false draft
    fi
    case "${PR_ACTION:-}" in
      opened|reopened|synchronize|ready_for_review) decide true release_pr ;;
      *) decide false event_action ;;
    esac
    ;;
  workflow_dispatch)
    if [ "${REF_NAME:-}" = "$RELEASE_BASE_REF" ]; then
      decide true release_dispatch
    fi
    decide false dispatch_ref
    ;;
  *) decide false event_unsupported ;;
esac
