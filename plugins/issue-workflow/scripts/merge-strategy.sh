#!/usr/bin/env bash

# The merge preflight must reuse this rule so it agrees with atomic-pr.sh merge.
merge_strategy_method() {
  local repo="$1" base="$2" methods allowed_count
  methods="$(gh repo view "$repo" --json mergeCommitAllowed,squashMergeAllowed,rebaseMergeAllowed)" || return $?
  allowed_count="$(jq '[.mergeCommitAllowed,.squashMergeAllowed,.rebaseMergeAllowed] | map(select(. == true)) | length' <<<"$methods")" || return $?
  if [[ "$allowed_count" -eq 1 ]]; then
    if jq -e '.mergeCommitAllowed == true' <<<"$methods" >/dev/null; then printf '%s\n' merge
    elif jq -e '.squashMergeAllowed == true' <<<"$methods" >/dev/null; then printf '%s\n' squash
    else printf '%s\n' rebase
    fi
  elif jq -e '.mergeCommitAllowed == true' <<<"$methods" >/dev/null \
    && gh api "repos/$repo/commits?sha=$base&per_page=20" --jq '.[].commit.message' \
      | grep '^Merge pull request #[0-9]' >/dev/null; then
    # Follow an observed repository convention instead of inventing a preference.
    printf '%s\n' merge
  else
    return 7
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  if [[ "$#" -ne 2 ]]; then
    echo 'usage: merge-strategy.sh <repo> <base>' >&2
    exit 64
  fi
  if strategy="$(merge_strategy_method "$1" "$2")"; then
    printf '{"mergeStrategy":"%s"}\n' "$strategy"
  else
    status=$?
    if [[ "$status" -eq 7 ]]; then
      echo '{"result":"merge_strategy_ambiguous"}'
      echo 'multiple merge strategies are enabled and no unambiguous repository convention was detected' >&2
    fi
    exit "$status"
  fi
fi
