#!/usr/bin/env bash
# Explicit release start (#285): creates or reuses the one integration ->
# release pull request. Started only by the user, never by develop-issue,
# AUTO, atomic-pr.sh or any other workflow step. It never merges and never
# dispatches a workflow; the required release check runs on the PR itself and
# only `atomic-pr.sh release-gate <pr> <head>` decides on its result.
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage:
  release-pr.sh start [--dry-run]   create or reuse the integration -> release PR
  release-pr.sh status              report the open integration -> release PR (read-only)

Keys (environment, else .claude/settings.json "env"):
  CLAUDE_ISSUE_INTEGRATION_BRANCH  integration branch; empty = branch policy off (refused)
  CLAUDE_ISSUE_RELEASE_BRANCH      release branch (required; never the default branch)
  CLAUDE_ISSUE_RELEASE_CI_CHECK    exact required release check, reported as ciCheck
  CLAUDE_ISSUE_REPO                owner/repo for gh, default = current repository

Output: one JSON line {result,pr,head,created,branchTarget:"release",ciCheck}.
exit 0: created | reused | would_create (--dry-run) | none (status, no open PR).
exit 3: nothing_to_release (integration has no commit beyond release).
exit 6: github_transient (a git fetch or gh call failed).
exit 7: release_unconfigured | release_pr_ambiguous.

Any earlier gate evidence for another head is void: the PR head printed here
is the release candidate, and only `atomic-pr.sh release-gate <pr> <head>`
decides whether it may merge. This script never merges and never runs a
workflow.
EOF
  exit 2
}

cmd="${1:-}"
dry_run=false
case "$cmd" in
  start)
    [[ $# -le 2 ]] || usage
    if [[ $# -eq 2 ]]; then
      [[ "$2" == --dry-run ]] || usage
      dry_run=true
    fi
    ;;
  status) [[ $# -eq 1 ]] || usage ;;
  *) usage ;;
esac

command -v jq >/dev/null 2>&1 || { echo "release-pr.sh: jq is required" >&2; exit 2; }
root="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "release-pr.sh: not inside a git repository" >&2; exit 2; }
cd "$root"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.sh
source "$script_dir/config.sh"
load_settings_env CLAUDE_ISSUE_INTEGRATION_BRANCH CLAUDE_ISSUE_RELEASE_BRANCH CLAUDE_ISSUE_RELEASE_CI_CHECK CLAUDE_ISSUE_REPO || true

pr_number=""
pr_head=""
created=false
release_check="${CLAUDE_ISSUE_RELEASE_CI_CHECK:-}"

# out <result> <exit> [<message>] : print the one JSON line and exit.
out() {
  [[ -z "${3:-}" ]] || printf 'release-pr.sh: %s\n' "$3" >&2
  jq -cn --arg result "$1" --arg pr "$pr_number" --arg head "$pr_head" --argjson created "$created" \
    --arg check "$release_check" \
    '{result:$result,pr:(if $pr == "" then null else ($pr|tonumber) end),
      head:(if $head == "" then null else $head end),created:$created,branchTarget:"release",
      ciCheck:(if $check == "" then null else $check end)}'
  exit "$2"
}

branch_policy_active || out release_unconfigured 7 "CLAUDE_ISSUE_INTEGRATION_BRANCH is not set; the release start needs the branch policy"
integration="$CLAUDE_ISSUE_INTEGRATION_BRANCH"
release="$(release_branch_name)"
[[ -n "$release" ]] || out release_unconfigured 7 "CLAUDE_ISSUE_RELEASE_BRANCH is not set; the release branch is never inferred from the default branch"
[[ "$release" != "$integration" ]] || out release_unconfigured 7 "release branch and integration branch are both '$release'"

repo_args=()
[[ -z "${CLAUDE_ISSUE_REPO:-}" ]] || repo_args=(--repo "$CLAUDE_ISSUE_REPO")

git fetch --quiet origin "$release" "$integration" >/dev/null 2>&1 \
  || out github_transient 6 "git fetch origin $release $integration failed"
ahead="$(git rev-list --count "origin/$release..origin/$integration" 2>/dev/null)" \
  || out github_transient 6 "git rev-list origin/$release..origin/$integration failed"
[[ "$ahead" =~ ^[0-9]+$ ]] || out github_transient 6 "unexpected rev-list count '$ahead'"

prs="$(gh pr list "${repo_args[@]}" --state open --base "$release" --head "$integration" \
  --json number,headRefOid,isCrossRepository,isDraft,url 2>/dev/null)" \
  || out github_transient 6 "gh pr list failed"
matches="$(jq -r 'if type == "array" then length else "invalid" end' <<<"$prs" 2>/dev/null || echo invalid)"
[[ "$matches" =~ ^[0-9]+$ ]] || out github_transient 6 "gh pr list returned no JSON array"

if [[ "$matches" -gt 1 ]]; then
  out release_pr_ambiguous 7 "$matches open PRs $integration -> $release; close all but one"
fi
if [[ "$matches" -eq 1 ]]; then
  if [[ "$(jq -r '.[0].isCrossRepository' <<<"$prs")" == true ]]; then
    out release_pr_ambiguous 7 "the open $integration -> $release PR comes from another repository"
  fi
  pr_number="$(jq -r '.[0].number' <<<"$prs")"
  pr_head="$(jq -r '.[0].headRefOid // empty' <<<"$prs")"
  [[ "$pr_number" =~ ^[1-9][0-9]*$ ]] || out github_transient 6 "gh pr list returned no PR number"
fi

if [[ "$ahead" -eq 0 ]]; then
  out nothing_to_release 3 "origin/$integration has no commit beyond origin/$release"
fi

evidence_note="any earlier gate evidence for another head is void; only atomic-pr.sh release-gate <pr> <head> decides"
if [[ -n "$pr_number" ]]; then
  out reused 0 "reusing PR #$pr_number at head $pr_head; $evidence_note"
fi

pr_head="$(git rev-parse "origin/$integration" 2>/dev/null)" || out github_transient 6 "git rev-parse origin/$integration failed"
if [[ "$cmd" == status ]]; then
  pr_head=""
  out none 0 "no open $integration -> $release PR; run release-pr.sh start to create it"
fi
if [[ "$dry_run" == true ]]; then
  out would_create 0 "dry run: would create the $integration -> $release PR at head $pr_head"
fi

body="Explicit release start by release-pr.sh: merges the integration branch \`$integration\` into the release branch \`$release\`.

The release candidate is the head of this PR. Any earlier gate evidence for another head is void; only the required release check${release_check:+ \`$release_check\`} on the current head counts, and only \`atomic-pr.sh release-gate <pr> <head>\` decides whether this PR may merge. This PR is never merged automatically."
url="$(gh pr create "${repo_args[@]}" --base "$release" --head "$integration" \
  --title "Release: $integration -> $release" --body "$body" 2>/dev/null)" \
  || out github_transient 6 "gh pr create failed"
pr_number="$(grep -oE '/pull/[0-9]+' <<<"$url" | tail -n 1 | grep -oE '[0-9]+' || true)"
[[ "$pr_number" =~ ^[1-9][0-9]*$ ]] || out github_transient 6 "gh pr create returned no PR URL"
created=true
out created 0 "created PR #$pr_number at head $pr_head; $evidence_note"
