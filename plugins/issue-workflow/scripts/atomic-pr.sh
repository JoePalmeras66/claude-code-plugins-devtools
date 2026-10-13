#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage:
  atomic-pr.sh verified <issue-number>
  atomic-pr.sh prepare <issue-number>
  atomic-pr.sh wait-ci <issue-number> <pr-number> <expected-head-sha>
  atomic-pr.sh gate <issue-number> <pr-number>
  atomic-pr.sh merge <issue-number> <pr-number>

CI keys (environment, else .claude/settings.json "env"):
  CLAUDE_ISSUE_CI_CHECK            exact name of the authoritative CI check; empty = not configured
  CLAUDE_ISSUE_CI_TIMEOUT_SECONDS  wait-ci deadline, default 1800
  CLAUDE_ISSUE_CI_POLL_SECONDS     wait-ci poll interval, default 30
EOF
  exit 64
}

fail() { local code="$1"; shift; echo "atomic-pr.sh: $*" >&2; exit "$code"; }

# Shared classifier of the named CI check over one `gh pr view --json
# headRefOid,statusCheckRollup` snapshot, used by wait-ci and gate. Entries
# match exactly on (.name // .context). CheckRun: status != COMPLETED is
# pending, conclusion SUCCESS is success, any other conclusion (NEUTRAL and
# SKIPPED included) is failure. StatusContext: SUCCESS / PENDING|EXPECTED /
# anything else failure. Aggregate: none -> missing, failure wins over pending.
ci_jq_defs='
def ci_entry_state:
  if (.__typename == "StatusContext") or ((.status == null) and (.state != null)) then
    (.state // "") as $s
    | if $s == "SUCCESS" then "success"
      elif ($s | IN("PENDING", "EXPECTED")) then "pending"
      else "failure" end
  elif (.status // "") != "COMPLETED" then "pending"
  elif (.conclusion // "") == "SUCCESS" then "success"
  else "failure" end;
def ci_matching($check):
  [(.statusCheckRollup // [])[]? | select((.name // .context // "") == $check)];
def ci_state($check):
  ci_matching($check) | map(ci_entry_state)
  | if length == 0 then "missing"
    elif any(.[]; . == "failure") then "failure"
    elif any(.[]; . == "pending") then "pending"
    else "success" end;
def ci_entries($check):
  ci_matching($check)
  | map({name:(.name // .context // ""), status:(.status // .state // ""), conclusion:(.conclusion // ""), state:ci_entry_state});
'

cmd="${1:-}"
issue="${2:-}"
pr="${3:-}"
[[ "$issue" =~ ^[1-9][0-9]*$ ]] || usage

root="$(git rev-parse --show-toplevel 2>/dev/null)" || fail 2 "not inside a git repository"
cd "$root"

resolve_main_root() {
  local common_dir
  if common_dir="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
    main_root="$(cd "$(dirname "$common_dir")" && pwd -P)"
  else
    main_root="$root"
  fi
}

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.sh
source "$script_dir/config.sh"
load_settings_env CLAUDE_ISSUE_CI_CHECK CLAUDE_ISSUE_CI_TIMEOUT_SECONDS CLAUDE_ISSUE_CI_POLL_SECONDS
ci_check="${CLAUDE_ISSUE_CI_CHECK:-}"

# verified <issue>: gh-free classification of the highest-numbered verification
# report (numeric sort of verification-<n>.md). PASS needs a FULL_GATE: PASS
# line; READY_FOR_CI needs FULL_GATE: CI_PENDING and a configured CI check.
# Anything else, a missing report or an inconsistent FULL_GATE fails closed.
if [[ "$cmd" == verified ]]; then
  [[ -z "$pr" ]] || usage
  resolve_main_root
  dir="$main_root/.claude/worktrees/workflow/issue-$issue"
  latest_n=""
  if [[ -d "$dir" ]]; then
    latest_n="$(find "$dir" -maxdepth 1 -type f -name 'verification-*.md' 2>/dev/null \
      | sed -nE 's#^.*/verification-([0-9]+)\.md$#\1#p' | sort -n | tail -n 1 || true)"
  fi
  report=""
  verification=""
  full_gate=""
  if [[ -n "$latest_n" ]]; then
    report="$dir/verification-$latest_n.md"
    verification="$(tr -d '\r' <"$report" | sed -e 's/[[:space:]]*$//' | grep -v '^$' | tail -n 1 || true)"
    if [[ "$verification" =~ ^VERIFICATION:\ (PASS|READY_FOR_CI|FAIL|BLOCKED)$ ]]; then
      verification="${BASH_REMATCH[1]}"
    else
      verification=""
    fi
    gates="$(tr -d '\r' <"$report" | sed -nE 's/^FULL_GATE:[[:space:]]*([A-Z_]+)[[:space:]]*$/\1/p' | sort -u || true)"
    # Exactly one distinct FULL_GATE value; none or conflicting values are inconsistent.
    [[ -n "$gates" && "$gates" != *$'\n'* ]] && full_gate="$gates"
  fi
  result=not_verified
  if [[ "$verification" == PASS && "$full_gate" == PASS ]]; then
    result=verified
  elif [[ "$verification" == READY_FOR_CI && "$full_gate" == CI_PENDING ]]; then
    if [[ -n "$ci_check" ]]; then result=verified; else result=full_gate_missing; fi
  fi
  jq -cn --arg result "$result" --arg verification "$verification" --arg fullGate "$full_gate" \
    --arg ciCheck "$ci_check" --arg report "$report" '
    {verification:(if $verification == "" then null else $verification end),
     fullGate:(if $fullGate == "" then null else $fullGate end),
     ciCheck:(if $ciCheck == "" then null else $ciCheck end),
     report:(if $report == "" then null else $report end)}
    + (if $result == "verified" then {} else {result:$result} end)'
  [[ "$result" == verified ]] && exit 0
  exit 7
fi

if [[ "$cmd" == wait-ci ]]; then
  expected="${4:-}"
  [[ "$pr" =~ ^[1-9][0-9]*$ && "$expected" =~ ^[0-9a-f]{40}$ ]] || usage
  # Without a configured check remote CI is never authoritative: no gh call, never success.
  [[ -n "$ci_check" ]] || { echo '{"result":"not_configured","ciCheck":null}'; exit 3; }
  ci_timeout="${CLAUDE_ISSUE_CI_TIMEOUT_SECONDS:-1800}"
  ci_poll="${CLAUDE_ISSUE_CI_POLL_SECONDS:-30}"
  [[ "$ci_timeout" =~ ^[1-9][0-9]*$ ]] || { echo "atomic-pr.sh: CLAUDE_ISSUE_CI_TIMEOUT_SECONDS must be a positive integer, got '$ci_timeout'" >&2; exit 64; }
  [[ "$ci_poll" =~ ^[1-9][0-9]*$ ]] || { echo "atomic-pr.sh: CLAUDE_ISSUE_CI_POLL_SECONDS must be a positive integer, got '$ci_poll'" >&2; exit 64; }
fi

repo="${CLAUDE_ISSUE_REPO:-$(gh repo view --json nameWithOwner --jq .nameWithOwner)}"
base="${CLAUDE_ISSUE_BASE_BRANCH:-$(gh repo view "$repo" --json defaultBranchRef --jq .defaultBranchRef.name)}"
branch="$(git branch --show-current)"
[[ "$branch" == "issue/$issue-"* ]] || fail 2 "current branch '$branch' is not issue/$issue-*"
[[ "$branch" != "$base" ]] || fail 2 "refusing to operate on the default branch"

case "$cmd" in
  prepare)
    if [[ "$(git rev-parse --git-dir)" != "$(git rev-parse --git-common-dir)" ]]; then
      resolve_main_root
      auto_root="$main_root/.claude/worktrees/issue-$issue/auto"
      [[ "$(pwd -P)" == "$auto_root" ]] \
        || fail 2 "prepare requires the main or AUTO worktree of issue $issue"
    fi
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

  wait-ci)
    # Read-only: only `gh pr view` snapshots, a sleep between polls, bounded by the timeout.
    # Injectable clock: elapsed = max(wall clock, sum of requested sleeps). With a real
    # `sleep` the wall clock always dominates (unchanged behaviour); with a test `sleep`
    # on PATH that returns at once, the loop is bounded by the virtual (slept) time.
    start="$SECONDS"
    slept=0
    polls=0
    while :; do
      snap="$(gh pr view "$pr" --repo "$repo" --json headRefOid,statusCheckRollup)" \
        || fail 7 "gh pr view $pr failed; CI state unknown"
      polls=$((polls + 1))
      elapsed=$((SECONDS - start))
      (( slept > elapsed )) && elapsed="$slept"
      state="$(jq -r --arg check "$ci_check" "$ci_jq_defs"' ci_state($check)' <<<"$snap")"
      head="$(jq -r '.headRefOid // ""' <<<"$snap")"
      if [[ "$head" != "$expected" ]]; then
        if [[ "$polls" -eq 1 ]]; then result=head_mismatch; else result=head_changed; fi
      elif [[ "$state" == success ]]; then result=success
      elif [[ "$state" == failure ]]; then result=failure
      elif (( elapsed + ci_poll > ci_timeout )); then result=timeout
      else
        sleep "$ci_poll"
        slept=$((slept + ci_poll))
        continue
      fi
      jq -c --argjson pr "$pr" --arg check "$ci_check" --arg expected "$expected" --arg result "$result" \
        --arg state "$state" --argjson polls "$polls" --argjson elapsed "$elapsed" "$ci_jq_defs"'
        {pr:$pr,ciCheck:$check,expectedHead:$expected,head:(.headRefOid // null),result:$result,state:$state,
         polls:$polls,elapsedSeconds:$elapsed,checks:ci_entries($check)}' <<<"$snap"
      [[ "$result" == success ]] && exit 0
      [[ "$result" == timeout ]] && echo "atomic-pr.sh: CI check '$ci_check' not finished after ${ci_timeout}s" >&2
      exit 7
    done
    ;;

  gate)
    [[ "$pr" =~ ^[1-9][0-9]*$ ]] || usage
    info="$(gh pr view "$pr" --repo "$repo" --json number,state,isDraft,mergeable,mergeStateStatus,headRefName,baseRefName,headRefOid,statusCheckRollup,reviews,url)"
    # With a configured CI check the PR head must be the local HEAD and the named check must
    # have succeeded on it; other green checks never substitute. Without it: unchanged.
    expected_head=""
    if [[ -n "$ci_check" ]]; then
      expected_head="$(git rev-parse HEAD)" || fail 2 "cannot resolve local HEAD"
      expected_head="${expected_head//$'\r'/}"
    fi
    # An empty check list means GitHub has not registered CI yet; it must never pass the gate.
    jq -e --arg branch "$branch" --arg base "$base" --arg check "$ci_check" --arg expected "$expected_head" "$ci_jq_defs"'
      (($check == "") or ((.headRefOid // "") == $expected and ci_state($check) == "success"))
      and .state == "OPEN"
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
      jq -c --arg check "$ci_check" --arg expected "$expected_head" "$ci_jq_defs"'{pr:.number,url,state,isDraft,mergeable,mergeStateStatus,head:(.headRefOid // null),headRef:.headRefName,base:.baseRefName,expectedHead:(if $expected == "" then null else $expected end),ciCheck:(if $check == "" then null else $check end),ciState:(if $check == "" then null else ci_state($check) end),checks:[.statusCheckRollup[]? | {name:(.name // .context // ""),status:(.status // ""),conclusion:(.conclusion // "")}],blockingReviews:[.reviews[]? | select(.state == "CHANGES_REQUESTED") | {author:(.author.login // ""),state}]}' <<<"$info"
      exit 7
    }
    jq -c '{ready:true,pr:.number,url,mergeStateStatus,head:(.headRefOid // null)}' <<<"$info"
    ;;

  merge)
    [[ "$pr" =~ ^[1-9][0-9]*$ ]] || usage
    gate_out="$("$0" gate "$issue" "$pr")"
    merge_head="$(jq -r '.head // ""' <<<"$gate_out")"
    merge_head="${merge_head//$'\r'/}"
    # Pin the merge to the gated head: GitHub rejects it if the PR head moved since the gate.
    match_head=()
    [[ -n "$merge_head" ]] && match_head=(--match-head-commit "$merge_head")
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
    gh pr merge "$pr" --repo "$repo" "$method" ${match_head[@]+"${match_head[@]}"} --delete-branch
    gh pr view "$pr" --repo "$repo" --json number,mergedAt,url,mergeCommit       --jq '{merged:(.mergedAt != null),pr:.number,url,mergedAt,mergeCommit:(.mergeCommit.oid // null)}' \
      | jq -c --arg mergeStrategy "${method#--}" '. + {mergeStrategy:$mergeStrategy}'
    ;;

  *) usage ;;
esac
