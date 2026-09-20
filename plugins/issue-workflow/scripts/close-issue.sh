#!/usr/bin/env bash
set -euo pipefail

issue="${1:-}"
pr_selector="${2:-}"

if [[ ! "$issue" =~ ^[1-9][0-9]*$ ]]; then
  echo "usage: close-issue.sh <issue-number> [pr-number]" >&2
  exit 64
fi

if [[ -n "$pr_selector" && ! "$pr_selector" =~ ^[1-9][0-9]*$ ]]; then
  echo "pr-number must be a positive pull request number" >&2
  exit 64
fi

repo="${CLAUDE_ISSUE_REPO:-}"
if [[ -z "$repo" ]]; then
  repo="$(gh repo view --json nameWithOwner --jq '.nameWithOwner')"
fi

base_branch="${CLAUDE_ISSUE_BASE_BRANCH:-}"
if [[ -z "$base_branch" ]]; then
  base_branch="$(gh repo view "$repo" --json defaultBranchRef --jq '.defaultBranchRef.name')"
fi

issue_info="$(
  gh issue view "$issue" \
    --repo "$repo" \
    --json number,state,url \
    --jq '"\(.state)\t\(.url)"' 2>/dev/null || true
)"

if [[ -z "$issue_info" ]]; then
  echo "issue #$issue does not exist in $repo" >&2
  exit 4
fi
IFS=$'\t' read -r issue_state issue_url <<< "$issue_info"

# One candidate per line: number<TAB>state<TAB>baseRefName<TAB>headRefName<TAB>mergedAt<TAB>url
pr_line='"\(.number)\t\(.state)\t\(.baseRefName)\t\(.headRefName)\t\(.mergedAt // "")\t\(.url)"'
if [[ -n "$pr_selector" ]]; then
  candidates="$(
    gh pr view "$pr_selector" \
      --repo "$repo" \
      --json number,state,baseRefName,headRefName,mergedAt,url \
      --jq "$pr_line"
  )"
else
  candidates="$(
    gh pr list \
      --repo "$repo" \
      --state all \
      --limit 1000 \
      --json number,state,baseRefName,headRefName,mergedAt,url \
      --jq ".[] | select(.headRefName | startswith(\"issue/$issue-\")) | $pr_line"
  )"
fi

if [[ -z "$candidates" ]]; then
  echo "no pull request found for issue #$issue (head branch issue/$issue-*) in $repo" >&2
  exit 3
fi

merged_pr=""
merged_at=""
merged_url=""
head_branch=""
others=()
while IFS=$'\t' read -r number state base head merged_at_candidate url; do
  [[ -n "$number" ]] || continue
  if [[ "$state" == "MERGED" && "$base" == "$base_branch" ]]; then
    if [[ -z "$merged_pr" || "$merged_at_candidate" > "$merged_at" ]]; then
      merged_pr="$number"
      merged_at="$merged_at_candidate"
      merged_url="$url"
      head_branch="$head"
    fi
  else
    others+=("#$number $state into $base")
  fi
done <<< "$candidates"

if [[ -z "$merged_pr" ]]; then
  echo "no pull request for issue #$issue merged into $base_branch in $repo; found: ${others[*]}" >&2
  exit 5
fi

# Local feature branch: delete only when it matches the pushed state, so unpushed work is never lost.
local_branch="absent"
if git show-ref --verify --quiet "refs/heads/$head_branch"; then
  local_sha="$(git rev-parse "refs/heads/$head_branch")"
  remote_sha="$(git rev-parse --verify --quiet "refs/remotes/origin/$head_branch" || true)"
  if [[ -n "$remote_sha" && "$local_sha" == "$remote_sha" ]]; then
    if [[ "$(git rev-parse --abbrev-ref HEAD)" == "$head_branch" ]]; then
      git switch "$base_branch"
    fi
    git branch -D "$head_branch"
    local_branch="deleted"
  else
    echo "keeping local branch $head_branch: it differs from origin/$head_branch or has no remote-tracking ref" >&2
    local_branch="kept"
  fi
fi

# Remote feature branch.
remote_branch="absent"
if gh api "repos/$repo/branches/$head_branch" --silent >/dev/null 2>&1; then
  gh api --method DELETE "repos/$repo/git/refs/heads/$head_branch" --silent
  remote_branch="deleted"
fi
git fetch --prune origin

# An issue already closed (e.g. by a "Closes #<n>" keyword on merge) only needs the branch cleanup.
if [[ "$issue_state" == "OPEN" ]]; then
  gh issue close "$issue" \
    --repo "$repo" \
    --reason completed \
    --comment "Closed via pull request #$merged_pr merged into $base_branch ($merged_url)."
  action="closed"
else
  echo "issue #$issue is already closed; only cleaning up branch $head_branch" >&2
  action="branch-cleanup"
fi

# Local base branch: fast-forward to origin so the merged pull request is present locally.
# A diverged local base branch is never rewritten.
local_base_branch="kept"
base_local_sha="$(git rev-parse --verify --quiet "refs/heads/$base_branch" || true)"
base_remote_sha="$(git rev-parse --verify --quiet "refs/remotes/origin/$base_branch" || true)"
if [[ -z "$base_remote_sha" ]]; then
  echo "keeping local $base_branch: origin/$base_branch not found" >&2
elif [[ "$base_local_sha" == "$base_remote_sha" ]]; then
  local_base_branch="up-to-date"
elif [[ "$(git rev-parse --abbrev-ref HEAD)" == "$base_branch" ]]; then
  if git merge --ff-only "origin/$base_branch"; then
    local_base_branch="updated"
  else
    echo "keeping local $base_branch: it cannot be fast-forwarded to origin/$base_branch" >&2
  fi
elif git fetch origin "$base_branch:$base_branch"; then
  # Not checked out: the refspec update is fast-forward-only by default.
  local_base_branch="updated"
else
  echo "keeping local $base_branch: it cannot be fast-forwarded to origin/$base_branch" >&2
fi

printf '{"issue":%s,"issueUrl":"%s","pr":%s,"prUrl":"%s","baseBranch":"%s","headBranch":"%s","mergedAt":"%s","localBranch":"%s","remoteBranch":"%s","localBaseBranch":"%s","action":"%s"}\n' \
  "$issue" "$issue_url" "$merged_pr" "$merged_url" "$base_branch" "$head_branch" "$merged_at" "$local_branch" "$remote_branch" "$local_base_branch" "$action"
