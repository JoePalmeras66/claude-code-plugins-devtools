#!/usr/bin/env bash
# Local-evidence attestation (#502): release-attest.yml runs this instead of
# the test jobs. It attests that a local complete full-gate PASS belongs to
# exactly the dispatched candidate commit and tree. Pure function of its
# environment and the checked-out repository, so the contract test drives it
# with fixtures.
#
# Input env (all required):
#   CANDIDATE        dispatch input candidate (40-hex commit)
#   HEAD_SHA         github.sha of the run; must equal CANDIDATE
#   TREE             tree of the evidence; must equal git rev-parse HEAD^{tree}
#   RESULT           evidence result; must be PASS
#   COMMAND          evidence command; must equal CLAUDE_ISSUE_VERIFY_CMD or
#                    CLAUDE_ISSUE_VERIFY_PARALLEL_CMD of the checked-out
#                    .claude/settings.json (read with jq)
#   SOURCE           release | issue-local-gate | issue-verifier
#   EVIDENCE_SHA256  checksum of the local evidence file (recorded only)
# Output: "attest=pass|fail" and one "reason=<code>" line on stdout; a short
# summary is appended to $GITHUB_STEP_SUMMARY when that is set.
# Reasons: ok, input_missing, candidate_mismatch, tree_mismatch, not_pass,
# command_not_complete, source_invalid.
# Exit 0 pass, 1 fail, 2 usage (jq or git missing, settings unreadable).
set -euo pipefail

settings="${CLAUDE_ISSUE_ATTEST_SETTINGS:-.claude/settings.json}"

finish() {
  local verdict="$1" reason="$2"
  printf 'attest=%s\nreason=%s\n' "$verdict" "$reason"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
      printf '### release-attest: %s (%s)\n\n' "$verdict" "$reason"
      printf -- '- candidate: `%s`\n' "${CANDIDATE:-}"
      printf -- '- tree: `%s`\n' "${TREE:-}"
      printf -- '- result: `%s`\n' "${RESULT:-}"
      printf -- '- source: `%s`\n' "${SOURCE:-}"
      printf -- '- evidence sha256: `%s`\n' "${EVIDENCE_SHA256:-}"
    } >>"$GITHUB_STEP_SUMMARY"
  fi
  if [ "$verdict" = pass ]; then
    exit 0
  fi
  exit 1
}

usage() {
  echo "ci-local-attest: $1" >&2
  exit 2
}

for name in CANDIDATE HEAD_SHA TREE RESULT COMMAND SOURCE EVIDENCE_SHA256; do
  if [ -z "${!name:-}" ]; then
    finish fail input_missing
  fi
done

if ! [[ "$CANDIDATE" =~ ^[0-9a-f]{40}$ ]] || [ "$CANDIDATE" != "$HEAD_SHA" ]; then
  finish fail candidate_mismatch
fi

command -v git >/dev/null 2>&1 || usage "git is required"
command -v jq >/dev/null 2>&1 || usage "jq is required"

if ! head_tree="$(git rev-parse 'HEAD^{tree}' 2>/dev/null)"; then
  usage "cannot resolve HEAD^{tree} (no checkout?)"
fi
if [ "$TREE" != "$head_tree" ]; then
  finish fail tree_mismatch
fi

if [ "$RESULT" != PASS ]; then
  finish fail not_pass
fi

[ -f "$settings" ] || usage "settings file $settings not found"
if ! accepted="$(jq -r '.env // {} | [.CLAUDE_ISSUE_VERIFY_CMD, .CLAUDE_ISSUE_VERIFY_PARALLEL_CMD] | map(select(type == "string" and . != "")) | .[]' "$settings" 2>/dev/null)"; then
  usage "settings file $settings is not valid JSON"
fi
match=no
while IFS= read -r line; do
  line="${line%$'\r'}" # jq on Windows hosts prints CRLF
  if [ -n "$line" ] && [ "$line" = "$COMMAND" ]; then
    match=yes
  fi
done <<<"$accepted"
if [ "$match" != yes ]; then
  finish fail command_not_complete
fi

case "$SOURCE" in
  release|issue-local-gate|issue-verifier) ;;
  *) finish fail source_invalid ;;
esac

finish pass ok
