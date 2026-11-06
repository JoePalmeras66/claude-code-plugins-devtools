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

max_gh_retries="${CLAUDE_ISSUE_MAX_GH_RETRIES:-3}"
retry_seconds="${CLAUDE_ISSUE_CLOSE_RETRY_SECONDS:-5}"
[[ "$max_gh_retries" =~ ^[1-9][0-9]*$ && "$retry_seconds" =~ ^[0-9]+$ ]] || {
  echo "invalid GitHub retry configuration" >&2
  exit 64
}

gh_retry() {
  local attempt
  for ((attempt = 1; attempt <= max_gh_retries; attempt++)); do
    if gh "$@"; then return 0; fi
    if (( attempt < max_gh_retries )); then sleep "$retry_seconds"; fi
  done
  return 1
}

repo="${CLAUDE_ISSUE_REPO:-}"
if [[ -z "$repo" ]]; then
  repo="$(gh repo view --json nameWithOwner --jq '.nameWithOwner')"
fi

# Branch policy (#286): the issue PR merged into the integration branch;
# base_conflict (CLAUDE_ISSUE_BASE_BRANCH differs from it) fails closed.
# shellcheck source=config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/config.sh"
base_branch="$(effective_base_branch)" || {
  echo "close-issue: base_conflict between CLAUDE_ISSUE_BASE_BRANCH and CLAUDE_ISSUE_INTEGRATION_BRANCH" >&2
  exit 2
}
if [[ -z "$base_branch" ]]; then
  base_branch="$(gh repo view "$repo" --json defaultBranchRef --jq '.defaultBranchRef.name')"
fi

if ! issue_info="$(
  gh_retry issue view "$issue" \
    --repo "$repo" \
    --json number,state,url \
    --jq '"\(.state)\t\(.url)"' 2>&1
)"; then
  if [[ "$issue_info" == *"Could not resolve to an Issue"* || "$issue_info" == *"could not resolve to an issue"* ]]; then
    echo "issue #$issue does not exist in $repo" >&2
    exit 4
  fi
  echo "cannot read issue #$issue in $repo: $issue_info" >&2
  exit 6
fi

if [[ -z "$issue_info" ]]; then
  echo "empty issue response for #$issue in $repo" >&2
  exit 6
fi
IFS=$'\t' read -r issue_state issue_url <<< "$issue_info"
[[ "$issue_state" == "OPEN" || "$issue_state" == "CLOSED" ]] || { echo "invalid issue state for #$issue" >&2; exit 6; }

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

# A stale close attempt holding its token transitions nothing, so the guard runs
# before the first GitHub write. An unset CLAUDE_ISSUE_ATTEMPT_FENCE changes nothing.
# shellcheck source=attempt-fence.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/attempt-fence.sh"
fence_guard "$issue" close || exit $?

# A corrupt ledger refuses the close, also before the first GitHub write. The CLI
# needs jq, a repository and a valid lock setting even when no ledger exists, so
# it only runs with a ledger: without one nothing changes.
# shellcheck source=execution-ledger.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/execution-ledger.sh"
ledger_present=false
if fence_paths "$issue" 2>/dev/null \
  && [[ -f "$FENCE_RECOVERY/ledger.jsonl" || -f "$FENCE_RECOVERY/ledger-head.json" ]]; then
  ledger_present=true
  ledger_guard "$issue" close || exit $?
fi

# GitHub state is authoritative; reconcile it before touching local refs.
remote_check() {
  local response attempt
  for ((attempt = 1; attempt <= max_gh_retries; attempt++)); do
    if response="$(gh api "repos/$repo/branches/$head_branch" --silent 2>&1)"; then return 0; fi
    # Some gh versions return an empty error for a missing branch.
    if [[ -z "$response" || "$response" == *"404"* || "$response" == *"Not Found"* ]]; then return 1; fi
    if (( attempt < max_gh_retries )); then sleep "$retry_seconds"; fi
  done
  return 2
}

remote_branch="absent"
if remote_check; then
  if gh api --method DELETE "repos/$repo/git/refs/heads/$head_branch" --silent; then
    remote_branch="deleted"
  else
    if remote_check; then
      echo "remote branch $head_branch still exists after failed deletion" >&2
      exit 6
    else
      check_status=$?
      (( check_status == 1 )) || { echo "cannot verify remote branch $head_branch" >&2; exit 6; }
    fi
  fi
else
  check_status=$?
  (( check_status == 1 )) || { echo "cannot verify remote branch $head_branch" >&2; exit 6; }
fi

# An issue already closed (e.g. by a "Closes #<n>" keyword on merge) only needs the branch cleanup.
if [[ "$issue_state" == "OPEN" ]]; then
  closed=false
  for ((attempt = 1; attempt <= max_gh_retries; attempt++)); do
    if gh issue close "$issue" \
      --repo "$repo" \
      --reason completed \
      --comment "Closed via pull request #$merged_pr merged into $base_branch ($merged_url)."; then
      closed=true
      break
    fi
    if state_after="$(gh_retry issue view "$issue" --repo "$repo" --json state --jq '.state' 2>/dev/null)" && [[ "$state_after" == "CLOSED" ]]; then
      closed=true
      break
    fi
    if (( attempt < max_gh_retries )); then sleep "$retry_seconds"; fi
  done
  [[ "$closed" == true ]] || { echo "cannot close issue #$issue" >&2; exit 6; }
  action="closed"
else
  echo "issue #$issue is already closed; only cleaning up branch $head_branch" >&2
  action="branch-cleanup"
fi

# Only a closed readback is a checkpoint; a missing one is reconciled by resume.
if [[ "$ledger_present" == true ]]; then
  closed_state="$(gh_retry issue view "$issue" --repo "$repo" --json state --jq '.state' 2>/dev/null || true)"
  if [[ "$closed_state" == "CLOSED" ]]; then
    ledger_hook "$issue" checkpoint issue_closed --pr "$merged_pr"
  else
    echo "issue #$issue did not read back as closed; no issue_closed checkpoint recorded" >&2
  fi
fi

# Local cleanup is best effort. Never lose the successful GitHub reconciliation.
local_sync="ok"
local_branch="absent"
if git show-ref --verify --quiet "refs/heads/$head_branch"; then
  local_sha="$(git rev-parse "refs/heads/$head_branch" 2>/dev/null || true)"
  remote_sha="$(git rev-parse --verify --quiet "refs/remotes/origin/$head_branch" 2>/dev/null || true)"
  if [[ -n "$local_sha" && -n "$remote_sha" && "$local_sha" == "$remote_sha" ]]; then
    if [[ "$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)" == "$head_branch" ]]; then
      if ! git switch "$base_branch"; then local_sync="failed"; fi
    fi
    if [[ "$local_sync" == ok ]] && git branch -D "$head_branch"; then
      local_branch="deleted"
    else
      local_sync="failed"
      local_branch="kept"
    fi
  else
    echo "keeping local branch $head_branch: it differs from origin/$head_branch or has no remote-tracking ref" >&2
    local_branch="kept"
  fi
fi
fetch_ok=true
if ! git fetch --prune origin; then local_sync="failed"; fetch_ok=false; fi

# Local base branch: fast-forward to origin so the merged pull request is present locally.
# A diverged local base branch is never rewritten.
local_base_branch="kept"
base_local_sha="$(git rev-parse --verify --quiet "refs/heads/$base_branch" || true)"
base_remote_sha="$(git rev-parse --verify --quiet "refs/remotes/origin/$base_branch" || true)"
if [[ -z "$base_remote_sha" ]]; then
  local_sync="failed"
  echo "keeping local $base_branch: origin/$base_branch not found" >&2
elif [[ "$base_local_sha" == "$base_remote_sha" ]]; then
  local_base_branch="up-to-date"
elif [[ "$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)" == "$base_branch" ]]; then
  if git merge --ff-only "origin/$base_branch"; then
    local_base_branch="updated"
  else
    local_sync="failed"
    echo "keeping local $base_branch: it cannot be fast-forwarded to origin/$base_branch" >&2
  fi
elif git fetch origin "$base_branch:$base_branch"; then
  # Not checked out: the refspec update is fast-forward-only by default.
  local_base_branch="updated"
else
  local_sync="failed"
  echo "keeping local $base_branch: it cannot be fast-forwarded to origin/$base_branch" >&2
fi

# Branch sync (#327): fast-forward each CLAUDE_ISSUE_SYNC_BRANCHES entry to the merged
# origin/<base>, on origin first, then locally. All checks run before the push, so a
# refused branch stays where it is on both sides. Prints exactly one status word;
# stdout is that word, so git output goes to stderr. A status never touches
# local_sync or the exit code, and a missing local branch is not created.
sync_one_branch() {
  local branch="$1" target="$2" remote_sha precheck
  if [[ ! "$branch" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]]; then echo invalid; return 0; fi
  if [[ "$branch" == "$base_branch" || "$branch" == "$release_branch" ]]; then echo skipped; return 0; fi
  if [[ "$fetch_ok" != true || -z "$target" ]]; then echo failed; return 0; fi
  if ! remote_sha="$(git rev-parse --verify --quiet "refs/remotes/origin/$branch")"; then echo missing; return 0; fi
  if ! git merge-base --is-ancestor "$remote_sha" "$target" >&2; then echo diverged; return 0; fi
  precheck="$(branch_ff_precheck "$branch" "$target")" || precheck=""
  case "$precheck" in
    diverged | dirty) echo "$precheck"; return 0 ;;
    up-to-date | absent | ready) ;;
    *) echo failed; return 0 ;;
  esac
  if [[ "$remote_sha" == "$target" ]]; then
    if [[ "$precheck" != ready ]]; then echo up-to-date; return 0; fi
  elif ! git push origin "$target:refs/heads/$branch" >&2; then
    echo push-rejected
    return 0
  fi
  if [[ "$precheck" == ready ]] && ! branch_ff_apply "$branch" "$target"; then
    echo local-failed
    return 0
  fi
  echo updated
}

sync_fragment=""
sync_list="$(sync_branches "${FENCE_ROOT:-}" || true)"
if [[ -n "${sync_list//[[:space:]]/}" ]]; then
  # shellcheck source=branch-sync.sh
  source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/branch-sync.sh"
  release_branch="$(release_branch_name || true)"
  read -r -a sync_names <<<"${sync_list//$'\n'/ }"
  sync_seen=" "
  sync_entries=""
  for sync_name in "${sync_names[@]}"; do
    if [[ "$sync_seen" == *" $sync_name "* ]]; then continue; fi
    sync_seen+="$sync_name "
    sync_status="$(sync_one_branch "$sync_name" "$base_remote_sha" || true)"
    sync_key="${sync_name//\\/\\\\}"
    sync_key="${sync_key//\"/\\\"}"
    sync_entries+="${sync_entries:+,}\"$sync_key\":\"${sync_status:-failed}\""
  done
  sync_fragment=",\"syncBranches\":{$sync_entries}"
fi

if [[ "$local_sync" == failed ]]; then echo "warning: local sync was incomplete" >&2; fi
printf '{"issue":%s,"issueUrl":"%s","pr":%s,"prUrl":"%s","baseBranch":"%s","headBranch":"%s","mergedAt":"%s","localBranch":"%s","remoteBranch":"%s","localBaseBranch":"%s","action":"%s","localSync":"%s"%s}\n' \
  "$issue" "$issue_url" "$merged_pr" "$merged_url" "$base_branch" "$head_branch" "$merged_at" "$local_branch" "$remote_branch" "$local_base_branch" "$action" "$local_sync" "$sync_fragment"
