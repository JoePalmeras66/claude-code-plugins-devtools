#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage:
  atomic-pr.sh prepare <issue-number>
  atomic-pr.sh gate <issue-number> <pr-number>
  atomic-pr.sh merge <issue-number> <pr-number>
EOF
  exit 64
}

fail() { local code="$1"; shift; echo "atomic-pr.sh: $*" >&2; exit "$code"; }

cmd="${1:-}"
issue="${2:-}"
pr="${3:-}"
[[ "$issue" =~ ^[1-9][0-9]*$ ]] || usage

root="$(git rev-parse --show-toplevel 2>/dev/null)" || fail 2 "not inside a git repository"
cd "$root"
repo="${CLAUDE_ISSUE_REPO:-$(gh repo view --json nameWithOwner --jq .nameWithOwner)}"
base="${CLAUDE_ISSUE_BASE_BRANCH:-$(gh repo view "$repo" --json defaultBranchRef --jq .defaultBranchRef.name)}"
branch="$(git branch --show-current)"
[[ "$branch" == "issue/$issue-"* ]] || fail 2 "current branch '$branch' is not issue/$issue-*"
[[ "$branch" != "$base" ]] || fail 2 "refusing to operate on the default branch"

case "$cmd" in
  prepare)
    git diff --check || fail 7 "git diff --check failed"
    commit_created=false
    if [[ -n "$(git status --porcelain --untracked-files=all)" ]]; then
      git add -A
      title="$(gh issue view "$issue" --repo "$repo" --json title --jq .title)"
      git commit -m "feat(issue-$issue): implement ${title#* – }"
      commit_created=true
    fi

    git push -u origin "$branch"
    commit="$(git rev-parse HEAD)"
    existing="$(gh pr list --repo "$repo" --state open --head "$branch" --json number --jq '.[0].number // empty')"
    if [[ -n "$existing" ]]; then
      pr_number="$existing"
    else
      issue_title="$(gh issue view "$issue" --repo "$repo" --json title --jq .title)"
      body="$(mktemp)"
      trap 'rm -f "$body"' EXIT
      cat >"$body" <<EOF
## Summary
Implements #$issue.

## Verification
- Issue workflow verification passed before this PR was opened.

Closes #$issue
EOF
      pr_url="$(gh pr create --repo "$repo" --base "$base" --head "$branch" --title "$issue_title" --body-file "$body")"
      pr_number="$(gh pr view "$pr_url" --repo "$repo" --json number --jq .number)"
    fi
    gh pr view "$pr_number" --repo "$repo" --json number,url,headRefName,baseRefName,mergeStateStatus,isDraft,statusCheckRollup       --jq '{pr:.number,url,head:.headRefName,base:.baseRefName,mergeStateStatus,isDraft,checks:[.statusCheckRollup[]? | {name:(.name // .context // ""),status:(.status // ""),conclusion:(.conclusion // "")}]}' \
      | jq -c --arg commit "$commit" --argjson commitCreated "$commit_created" '. + {commit:$commit,commitCreated:$commitCreated}'
    ;;

  gate)
    [[ "$pr" =~ ^[1-9][0-9]*$ ]] || usage
    info="$(gh pr view "$pr" --repo "$repo" --json number,state,isDraft,mergeable,mergeStateStatus,headRefName,baseRefName,statusCheckRollup,reviews,url)"
    # An empty check list means GitHub has not registered CI yet; it must never pass the gate.
    jq -e --arg branch "$branch" --arg base "$base" '
      .state == "OPEN"
      and (.isDraft == false)
      and (.mergeable == "MERGEABLE")
      and (.headRefName == $branch)
      and (.baseRefName == $base)
      and ((.statusCheckRollup // []) | length > 0)
      and ([.statusCheckRollup[]?
        | select((.status // "") != "COMPLETED" or ((.conclusion // "") | IN("SUCCESS","NEUTRAL","SKIPPED") | not))
      ] | length == 0)
      and ([.reviews[]? | select(.state == "CHANGES_REQUESTED")] | length == 0)
    ' <<<"$info" >/dev/null || {
      jq -c '{pr:.number,url,state,isDraft,mergeable,mergeStateStatus,head:.headRefName,base:.baseRefName,checks:[.statusCheckRollup[]? | {name:(.name // .context // ""),status:(.status // ""),conclusion:(.conclusion // "")}],blockingReviews:[.reviews[]? | select(.state == "CHANGES_REQUESTED") | {author:(.author.login // ""),state}]}' <<<"$info"
      exit 7
    }
    jq -c '{ready:true,pr:.number,url,mergeStateStatus}' <<<"$info"
    ;;

  merge)
    [[ "$pr" =~ ^[1-9][0-9]*$ ]] || usage
    "$0" gate "$issue" "$pr" >/dev/null
    methods="$(gh repo view "$repo" --json mergeCommitAllowed,squashMergeAllowed,rebaseMergeAllowed)"
    allowed_count="$(jq '[.mergeCommitAllowed,.squashMergeAllowed,.rebaseMergeAllowed] | map(select(. == true)) | length' <<<"$methods")"
    if [[ "$allowed_count" -eq 1 ]]; then
      if jq -e '.mergeCommitAllowed == true' <<<"$methods" >/dev/null; then method="--merge"
      elif jq -e '.squashMergeAllowed == true' <<<"$methods" >/dev/null; then method="--squash"
      else method="--rebase"
      fi
    elif jq -e '.mergeCommitAllowed == true' <<<"$methods" >/dev/null \
      && gh api "repos/$repo/commits?sha=$base&per_page=20" --jq '.[].commit.message' \
        | grep -q '^Merge pull request #[0-9]'; then
      # Follow an observed repository convention instead of inventing a preference.
      method="--merge"
    else
      fail 7 "multiple merge strategies are enabled and no unambiguous repository convention was detected"
    fi
    gh pr merge "$pr" --repo "$repo" "$method" --delete-branch
    gh pr view "$pr" --repo "$repo" --json number,mergedAt,url,mergeCommit       --jq '{merged:(.mergedAt != null),pr:.number,url,mergedAt,mergeCommit:(.mergeCommit.oid // null)}' \
      | jq -c --arg mergeStrategy "${method#--}" '. + {mergeStrategy:$mergeStrategy}'
    ;;

  *) usage ;;
esac
