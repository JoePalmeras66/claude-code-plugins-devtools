#!/usr/bin/env bash
# Explicit release start (#285): creates or reuses the one integration ->
# release pull request. Started only by the user, never by develop-issue,
# AUTO, atomic-pr.sh or any other workflow step. It never merges and never
# dispatches a workflow; the required release check runs on the PR itself and
# only `atomic-pr.sh release-gate <pr> <head>` decides on its result.
# After the release merge the user runs `finish` (#327): it moves the local
# release branch forward and brings the merge commit back into the integration
# branch through a sync pull request, so the next release head contains the
# release branch. It never merges and never publishes a branch itself.
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage:
  release-pr.sh start [--dry-run]   create or reuse the integration -> release PR
  release-pr.sh status              report the open integration -> release PR (read-only)
  release-pr.sh finish [--dry-run]  after a release merge: fast-forward the local release
                                    branch, create or reuse the release -> integration sync PR

Keys (environment, else .claude/settings.json "env"):
  CLAUDE_ISSUE_INTEGRATION_BRANCH  integration branch; empty = branch policy off (refused)
  CLAUDE_ISSUE_RELEASE_BRANCH      release branch (required; never the default branch)
  CLAUDE_ISSUE_RELEASE_CI_CHECK    exact required release check, reported as ciCheck
  CLAUDE_ISSUE_REPO                owner/repo for gh, default = current repository

Output: one JSON line {result,pr,head,created,branchTarget:"release",ciCheck}.
exit 0: created | reused | would_create (--dry-run) | none (status, no open PR).
exit 3: nothing_to_release (integration has no commit beyond release, or the same tree).
exit 6: github_transient (a git fetch or gh call failed).
exit 7: release_unconfigured | release_pr_ambiguous | sync_required (start only:
        release is no ancestor of integration; run release-pr.sh finish first).

finish prints the same line with branchTarget:"integration" and localRelease:
updated | would-update | failed | absent | up-to-date | diverged | dirty.
A local release branch that cannot move stays unchanged and is only reported.
exit 0: synced | sync_pr_created | sync_pr_reused | would_create_sync (--dry-run).
exit 6: github_transient. exit 7: release_unconfigured | release_pr_ambiguous.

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
  start|finish)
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
# shellcheck source=branch-sync.sh
source "$script_dir/branch-sync.sh"
load_settings_env CLAUDE_ISSUE_INTEGRATION_BRANCH CLAUDE_ISSUE_RELEASE_BRANCH CLAUDE_ISSUE_RELEASE_CI_CHECK CLAUDE_ISSUE_REPO || true

pr_number=""
pr_head=""
created=false
release_check="${CLAUDE_ISSUE_RELEASE_CI_CHECK:-}"
branch_target=release
local_release=""
[[ "$cmd" != finish ]] || branch_target=integration

# out <result> <exit> [<message>] : print the one JSON line and exit.
out() {
  [[ -z "${3:-}" ]] || printf 'release-pr.sh: %s\n' "$3" >&2
  jq -cn --arg result "$1" --arg pr "$pr_number" --arg head "$pr_head" --argjson created "$created" \
    --arg check "$release_check" --arg target "$branch_target" --arg cmd "$cmd" --arg local "$local_release" \
    '{result:$result,pr:(if $pr == "" then null else ($pr|tonumber) end),
      head:(if $head == "" then null else $head end),created:$created,branchTarget:$target,
      ciCheck:(if $check == "" then null else $check end)}
      + (if $cmd == "finish" then {localRelease:(if $local == "" then null else $local end)} else {} end)'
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

# open_pr <base> <head> : one open PR into pr_number and pr_head, none leaves
# them unchanged, more than one or a cross-repository PR is refused.
open_pr() {
  local prs matches
  prs="$(gh pr list "${repo_args[@]}" --state open --base "$1" --head "$2" \
    --json number,headRefOid,isCrossRepository,isDraft,url 2>/dev/null)" \
    || out github_transient 6 "gh pr list failed"
  matches="$(jq -r 'if type == "array" then length else "invalid" end' <<<"$prs" 2>/dev/null || echo invalid)"
  [[ "$matches" =~ ^[0-9]+$ ]] || out github_transient 6 "gh pr list returned no JSON array"
  if [[ "$matches" -gt 1 ]]; then
    out release_pr_ambiguous 7 "$matches open PRs $2 -> $1; close all but one"
  fi
  if [[ "$matches" -eq 1 ]]; then
    if [[ "$(jq -r '.[0].isCrossRepository' <<<"$prs")" == true ]]; then
      out release_pr_ambiguous 7 "the open $2 -> $1 PR comes from another repository"
    fi
    pr_number="$(jq -r '.[0].number' <<<"$prs")"
    pr_head="$(jq -r '.[0].headRefOid // empty' <<<"$prs")"
    [[ "$pr_number" =~ ^[1-9][0-9]*$ ]] || out github_transient 6 "gh pr list returned no PR number"
  fi
}

# release_is_ancestor : 0 when origin/<release> is an ancestor of
# origin/<integration>, 1 when not; a git failure is github_transient.
release_is_ancestor() {
  local rc=0
  git merge-base --is-ancestor "origin/$release" "origin/$integration" >/dev/null 2>&1 || rc=$?
  [[ "$rc" -le 1 ]] || out github_transient 6 "git merge-base origin/$release origin/$integration failed"
  return "$rc"
}

if [[ "$cmd" == finish ]]; then
  pr_head="$(git rev-parse "origin/$release" 2>/dev/null)" || out github_transient 6 "git rev-parse origin/$release failed"
  local_release="$(branch_ff_precheck "$release" "$pr_head")" || local_release=failed
  if [[ "$local_release" == ready ]]; then
    if [[ "$dry_run" == true ]]; then
      local_release=would-update
    elif branch_ff_apply "$release" "$pr_head"; then
      local_release=updated
    else
      local_release=failed
    fi
  fi
  case "$local_release" in
    updated|would-update|up-to-date|absent) ;;
    *) printf 'release-pr.sh: local %s stays unchanged: %s\n' "$release" "$local_release" >&2 ;;
  esac
  if release_is_ancestor; then
    out synced 0 "origin/$release is contained in origin/$integration; no sync PR needed"
  fi
  open_pr "$integration" "$release"
  if [[ -n "$pr_number" ]]; then
    out sync_pr_reused 0 "reusing sync PR #$pr_number; merge it with a merge commit"
  fi
  if [[ "$dry_run" == true ]]; then
    out would_create_sync 0 "dry run: would create the $release -> $integration sync PR at head $pr_head"
  fi
  body="Back-sync after a release merge, created by \`release-pr.sh finish\`: brings the release branch \`$release\` into the integration branch \`$integration\`, so that the next release head contains \`$release\` and \`atomic-pr.sh release-gate\` reports no \`base_drift\`.

Merge this PR with a merge commit, never with squash or rebase: only a merge commit makes \`$release\` an ancestor of \`$integration\`. Never delete the head branch \`$release\`. This PR is never merged automatically."
  url="$(gh pr create "${repo_args[@]}" --base "$integration" --head "$release" \
    --title "Sync: $release -> $integration" --body "$body" 2>/dev/null)" \
    || out github_transient 6 "gh pr create failed"
  pr_number="$(grep -oE '/pull/[0-9]+' <<<"$url" | tail -n 1 | grep -oE '[0-9]+' || true)"
  [[ "$pr_number" =~ ^[1-9][0-9]*$ ]] || out github_transient 6 "gh pr create returned no PR URL"
  created=true
  out sync_pr_created 0 "created sync PR #$pr_number; merge it with a merge commit"
fi

ahead="$(git rev-list --count "origin/$release..origin/$integration" 2>/dev/null)" \
  || out github_transient 6 "git rev-list origin/$release..origin/$integration failed"
[[ "$ahead" =~ ^[0-9]+$ ]] || out github_transient 6 "unexpected rev-list count '$ahead'"

open_pr "$release" "$integration"

tree_rc=0
git diff --quiet "origin/$release" "origin/$integration" >/dev/null 2>&1 || tree_rc=$?
[[ "$tree_rc" -le 1 ]] || out github_transient 6 "git diff origin/$release origin/$integration failed"
if [[ "$ahead" -eq 0 || "$tree_rc" -eq 0 ]]; then
  out nothing_to_release 3 "origin/$integration has no change beyond origin/$release"
fi

if [[ "$cmd" == start ]] && ! release_is_ancestor; then
  out sync_required 7 "origin/$release is no ancestor of origin/$integration; run release-pr.sh finish and merge its sync PR first"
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
