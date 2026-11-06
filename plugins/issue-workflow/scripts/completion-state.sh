#!/usr/bin/env bash
set -euo pipefail

if (( $# != 2 )) || [[ ! "$1" =~ ^[1-9][0-9]*$ || ! "$2" =~ ^[1-9][0-9]*$ ]]; then
  echo 'usage: completion-state.sh <issue-number> <pr-number>' >&2
  exit 64
fi
issue="$1"
pr="$2"
max_gh_retries="${CLAUDE_ISSUE_MAX_GH_RETRIES:-3}"
[[ "$max_gh_retries" =~ ^[1-9][0-9]*$ ]] || { echo 'invalid GitHub retry configuration' >&2; exit 64; }

transient() { printf '{"result":"github_transient"}\n'; exit 6; }
gh_retry() {
  local attempt
  for ((attempt = 1; attempt <= max_gh_retries; attempt++)); do
    if gh "$@"; then return 0; fi
    if (( attempt < max_gh_retries )); then sleep 1; fi
  done
  return 1
}

repo="${CLAUDE_ISSUE_REPO:-}"
if [[ -z "$repo" ]]; then
  repo="$(gh_retry repo view --json nameWithOwner --jq '.nameWithOwner' 2>/dev/null)" || transient
fi

pr_info="$(gh_retry pr view "$pr" --repo "$repo" --json state,mergedAt,headRefName,url,headRefOid \
  --jq '"\(.state)\t\(.mergedAt // "-")\t\(.headRefName)\t\(.url)\t\(.headRefOid // "-")"' 2>/dev/null)" || transient
[[ -n "$pr_info" ]] || transient
IFS=$'\t' read -r pr_state merged_at head_branch pr_url pr_head <<<"$pr_info"
[[ "$merged_at" != - ]] || merged_at=''
[[ "$pr_state" == OPEN || "$pr_state" == CLOSED || "$pr_state" == MERGED ]] || transient
[[ -n "$head_branch" ]] || transient
issue_state="$(gh_retry issue view "$issue" --repo "$repo" --json state --jq '.state' 2>/dev/null)" || transient
[[ "$issue_state" == OPEN || "$issue_state" == CLOSED ]] || transient

remote_branch=absent
remote_check() {
  local response attempt
  for ((attempt = 1; attempt <= max_gh_retries; attempt++)); do
    if response="$(gh api "repos/$repo/branches/$head_branch" --silent 2>&1)"; then return 0; fi
    if [[ "$response" == *404* || "$response" == *'Not Found'* ]]; then return 1; fi
    if (( attempt < max_gh_retries )); then sleep 1; fi
  done
  return 2
}
if remote_check; then
  remote_branch=present
else
  status=$?
  (( status == 1 )) || transient
fi

common_dir="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || {
  echo 'cannot locate main repository' >&2
  exit 2
}
main="$(cd "$(dirname "$common_dir")" && pwd -P)"
worktree=absent
if [[ -d "$main/.claude/worktrees/issue-$issue/auto" && -e "$main/.claude/worktrees/issue-$issue/auto/.git" ]]; then
  worktree=present
fi

if [[ "$pr_state" == OPEN ]]; then
  next=gate
elif [[ "$pr_state" == CLOSED ]]; then
  next=stop
elif [[ "$issue_state" == OPEN || "$remote_branch" == present ]]; then
  next=close
elif [[ "$worktree" == present ]]; then
  next=cleanup
else
  next=done
fi

merged_json=null
if [[ -n "$merged_at" ]]; then merged_json="\"$merged_at\""; fi
# The fifth field is optional: an absent or "-" head prints as null.
pr_head="${pr_head%$'\r'}"
head_json=null
if [[ -n "$pr_head" && "$pr_head" != - ]]; then head_json="\"$pr_head\""; fi
printf '{"issue":%s,"pr":%s,"prState":"%s","mergedAt":%s,"issueState":"%s","remoteBranch":"%s","worktree":"%s","next":"%s","head":%s}\n' \
  "$issue" "$pr" "$pr_state" "$merged_json" "$issue_state" "$remote_branch" "$worktree" "$next" "$head_json"
