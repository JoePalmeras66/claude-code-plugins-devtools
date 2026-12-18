#!/usr/bin/env bash
# Explicit release start (#285): creates or reuses the one integration ->
# release pull request. Started only by the user, never by develop-issue,
# AUTO, atomic-pr.sh or any other workflow step. It never merges; the required
# release check runs on the PR itself and only `atomic-pr.sh release-gate <pr>
# <head>` decides on its result.
# After the release merge the user runs `finish` (#327): it moves the local
# release branch forward and brings the merge commit back into the integration
# branch through a sync pull request, so the next release head contains the
# release branch. It never merges and never publishes a branch itself.
# Commit-bound release (#502): `start --commit <sha>` binds the start to the
# selected integration commit; `evidence <sha>` (read-only) classifies the
# local full-gate evidence of the candidate through `full-gate-policy.sh
# release-evidence`; `local-gate <sha>` runs the complete gate bound to the
# candidate in a detached worktree; `dispatch <sha> [--ci]` is the explicit,
# user-only release approval and the only place that runs `gh workflow run`:
# release-attest.yml with valid local evidence, the CI workflow with --ci,
# otherwise full_gate_missing. Every start/evidence/local-gate/dispatch
# decision appends one JSON line to <REPO>/.claude/worktrees/workflow/release/
# release-log.jsonl.
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage:
  release-pr.sh start [--commit <sha>] [--dry-run]
                                    create or reuse the integration -> release PR; with
                                    --commit only while origin/<integration> == <sha>
  release-pr.sh status              report the open integration -> release PR (read-only)
  release-pr.sh finish [--dry-run]  after a release merge: fast-forward the local release
                                    branch, create or reuse the release -> integration sync PR
  release-pr.sh evidence <sha>      classify the local full-gate evidence of <sha> (read-only)
  release-pr.sh local-gate <sha>    run the complete gate on <sha> in the detached worktree
                                    .claude/worktrees/release-<sha> and record it
  release-pr.sh dispatch <sha> [--ci] [--dry-run]
                                    explicit release approval for the open release PR at <sha>:
                                    release-attest.yml with valid local evidence, the CI
                                    workflow with --ci, otherwise full_gate_missing

Keys (environment, else .claude/settings.json "env"):
  CLAUDE_ISSUE_INTEGRATION_BRANCH  integration branch; empty = branch policy off (refused)
  CLAUDE_ISSUE_RELEASE_BRANCH      release branch (required; never the default branch)
  CLAUDE_ISSUE_RELEASE_CI_CHECK    exact required release check, reported as ciCheck
  CLAUDE_ISSUE_REPO                owner/repo for gh, default = current repository
  CLAUDE_ISSUE_CI_WORKFLOW         workflow file dispatch --ci runs (e.g. ci.yml)
  CLAUDE_ISSUE_VERIFY_CMD          complete gate local-gate runs (candidate settings)

Output: one JSON line {result,pr,head,created,branchTarget:"release",ciCheck,candidate}.
exit 0: created | reused | would_create (--dry-run) | none (status, no open PR).
exit 3: nothing_to_release (integration has no commit beyond release, or the same tree).
exit 6: github_transient (a git fetch or gh call failed).
exit 7: release_unconfigured | release_pr_ambiguous | sync_required (start only:
        release is no ancestor of integration; run release-pr.sh finish first) |
        candidate_moved (start --commit: origin/<integration> is not <sha>).

finish prints the same line with branchTarget:"integration" and localRelease:
updated | would-update | failed | absent | up-to-date | diverged | dirty.
A local release branch that cannot move stays unchanged and is only reported.
exit 0: synced | sync_pr_created | sync_pr_reused | would_create_sync (--dry-run).
exit 6: github_transient. exit 7: release_unconfigured | release_pr_ambiguous.

evidence prints {result:"evidence",evidence:valid|missing|failed|incomplete|stale,
candidate,tree,source,path,reason}; exit 0 valid, 7 otherwise (also
candidate_unknown | worktree_unavailable | fingerprint_unavailable).
local-gate writes .claude/worktrees/workflow/release/full-gate-<sha>.md and
full-gate-<sha>.json and prints {result:local_gate_pass|local_gate_fail,gate,
candidate,tree,path,run}; exit 0 PASS, 7 otherwise (also verify_unconfigured).
dispatch prints the start line plus fullGateSource and workflow:
exit 0: attest_dispatched (local) | ci_dispatched (ci) | would_dispatch (--dry-run).
exit 6: github_transient. exit 7: full_gate_missing | release_pr_missing |
        candidate_moved (open release PR head or origin/<integration> != <sha>).

Any earlier gate evidence for another head is void: the PR head printed here
is the release candidate, and only `atomic-pr.sh release-gate <pr> <head>`
decides whether it may merge. This script never merges.
EOF
  exit 2
}

hex40='^[0-9a-f]{40}$'
cmd="${1:-}"
[[ $# -eq 0 ]] || shift
dry_run=false
commit=""
commit_set=false
ci=false
sha=""
case "$cmd" in
  start|finish|dispatch)
    if [[ "$cmd" == dispatch ]]; then
      [[ $# -ge 1 && "$1" =~ $hex40 ]] || usage
      sha="$1"; shift
    fi
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --dry-run) [[ "$dry_run" == false ]] || usage; dry_run=true; shift ;;
        --commit)
          [[ "$cmd" == start && "$commit_set" == false && $# -ge 2 && "$2" =~ $hex40 ]] || usage
          commit="$2"; commit_set=true; shift 2 ;;
        --ci) [[ "$cmd" == dispatch && "$ci" == false ]] || usage; ci=true; shift ;;
        *) usage ;;
      esac
    done
    ;;
  evidence|local-gate)
    [[ $# -eq 1 && "$1" =~ $hex40 ]] || usage
    sha="$1" ;;
  status) [[ $# -eq 0 ]] || usage ;;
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
load_settings_env CLAUDE_ISSUE_INTEGRATION_BRANCH CLAUDE_ISSUE_RELEASE_BRANCH CLAUDE_ISSUE_RELEASE_CI_CHECK CLAUDE_ISSUE_REPO CLAUDE_ISSUE_CI_WORKFLOW || true

pr_number=""
pr_head=""
created=false
release_check="${CLAUDE_ISSUE_RELEASE_CI_CHECK:-}"
branch_target=release
local_release=""
[[ "$cmd" != finish ]] || branch_target=integration
candidate=""
cand_tree=""
cand_wt=""
full_gate_source=""
workflow=""
gate_result=""
gate_run=""
ev_class=""
ev_source=""
ev_path=""
ev_reason=""
ev_command=""
workflow_dir="$root/.claude/worktrees/workflow"
release_dir="$workflow_dir/release"

# log_decision <result> : append one JSON line to release-log.jsonl for every
# start/evidence/local-gate/dispatch decision; a log failure is only reported.
log_decision() {
  local decision="$1" at
  case "$cmd" in start|evidence|local-gate|dispatch) ;; *) return 0 ;; esac
  [[ "$cmd" != evidence || "$decision" != evidence ]] || decision="$ev_class"
  at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  { mkdir -p "$release_dir" 2>/dev/null && jq -cn --arg at "$at" --arg cmd "$cmd" --arg pr "$pr_number" \
      --arg candidate "${candidate:-$sha}" --arg tree "$cand_tree" --arg decision "$decision" \
      --arg evidence "$ev_class" --arg source "$ev_source" --arg path "$ev_path" \
      'def n(x): if x == "" then null else x end;
       {at:$at,cmd:$cmd,pr:(if $pr == "" then null else ($pr|tonumber) end),candidate:n($candidate),
        tree:n($tree),decision:$decision,evidence:n($evidence),source:n($source),path:n($path)}' \
      >>"$release_dir/release-log.jsonl"; } 2>/dev/null \
    || printf 'release-pr.sh: could not append to %s\n' "$release_dir/release-log.jsonl" >&2
}

# out <result> <exit> [<message>] : print the one JSON line and exit.
out() {
  [[ -z "${3:-}" ]] || printf 'release-pr.sh: %s\n' "$3" >&2
  log_decision "$1"
  jq -cn --arg result "$1" --arg pr "$pr_number" --arg head "$pr_head" --argjson created "$created" \
    --arg check "$release_check" --arg target "$branch_target" --arg cmd "$cmd" --arg local "$local_release" \
    --arg candidate "${candidate:-$sha}" --arg tree "$cand_tree" --arg fgs "$full_gate_source" \
    --arg workflow "$workflow" --arg evidence "$ev_class" --arg source "$ev_source" --arg path "$ev_path" \
    --arg reason "$ev_reason" --arg gate "$gate_result" --arg run "$gate_run" \
    'def n(x): if x == "" then null else x end;
     if $cmd == "evidence" then
       {result:$result,evidence:n($evidence),candidate:n($candidate),tree:n($tree),
        source:n($source),path:n($path),reason:n($reason)}
     elif $cmd == "local-gate" then
       {result:$result,gate:n($gate),candidate:n($candidate),tree:n($tree),path:n($path),run:n($run)}
     else
       {result:$result,pr:(if $pr == "" then null else ($pr|tonumber) end),
        head:n($head),created:$created,branchTarget:$target,ciCheck:n($check)}
       + (if $cmd == "finish" then {localRelease:n($local)} else {} end)
       + (if $cmd == "start" or $cmd == "dispatch" then {candidate:n($candidate)} else {} end)
       + (if $cmd == "dispatch" then {fullGateSource:n($fgs),workflow:n($workflow)} else {} end)
     end'
  exit "$2"
}

branch_policy_active || out release_unconfigured 7 "CLAUDE_ISSUE_INTEGRATION_BRANCH is not set; the release start needs the branch policy"
integration="$CLAUDE_ISSUE_INTEGRATION_BRANCH"
release="$(release_branch_name)"
[[ -n "$release" ]] || out release_unconfigured 7 "CLAUDE_ISSUE_RELEASE_BRANCH is not set; the release branch is never inferred from the default branch"
[[ "$release" != "$integration" ]] || out release_unconfigured 7 "release branch and integration branch are both '$release'"

repo_args=()
[[ -z "${CLAUDE_ISSUE_REPO:-}" ]] || repo_args=(--repo "$CLAUDE_ISSUE_REPO")

if ! git fetch --quiet origin "$release" "$integration" >/dev/null 2>&1; then
  case "$cmd" in
    evidence|local-gate) printf 'release-pr.sh: git fetch origin failed; using the local objects\n' >&2 ;;
    *) out github_transient 6 "git fetch origin $release $integration failed" ;;
  esac
fi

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

# candidate_tree : the tree of <sha> into cand_tree; an unknown commit refuses.
candidate_tree() {
  cand_tree="$(git rev-parse --verify --quiet "$sha^{tree}" 2>/dev/null | tr -d '\r')" || cand_tree=""
  [[ "$cand_tree" =~ $hex40 ]] || { cand_tree=""; out candidate_unknown 7 "commit $sha is not available locally; fetch it first"; }
}

# candidate_worktree : the detached worktree .claude/worktrees/release-<sha>,
# reused per sha (Windows may lock it, so it is never removed after use);
# a reused one is reset to exactly <sha> without untracked files.
candidate_worktree() {
  local h=""
  cand_wt="$root/.claude/worktrees/release-$sha"
  if [[ -f "$cand_wt/.git" ]]; then
    h="$(git -C "$cand_wt" rev-parse --verify --quiet HEAD 2>/dev/null | tr -d '\r')" || h=""
    if [[ "$h" == "$sha" && -z "$(git -C "$cand_wt" status --porcelain 2>/dev/null)" ]]; then
      return 0
    fi
    if git -C "$cand_wt" checkout --quiet --detach --force "$sha" >/dev/null 2>&1 \
      && git -C "$cand_wt" clean -fdq >/dev/null 2>&1; then
      return 0
    fi
    out worktree_unavailable 7 "the candidate worktree $cand_wt cannot be reset to $sha"
  fi
  git worktree prune >/dev/null 2>&1 || true
  if [[ -e "$cand_wt" ]]; then
    rm -rf -- "${cand_wt:?}" 2>/dev/null || true
  fi
  mkdir -p "$(dirname -- "$cand_wt")" 2>/dev/null || true
  git worktree add --quiet --detach "$cand_wt" "$sha" >/dev/null 2>&1 \
    || out worktree_unavailable 7 "git worktree add $cand_wt $sha failed"
}

# policy_field <name> <text> : the value of the line "<name>: value".
policy_field() { sed -n "s/^$1: //p" <<<"$2" | head -n 1 | tr -d '\r'; }

# evidence_check : classify the local evidence of <sha> through
# full-gate-policy.sh release-evidence into ev_class/ev_source/ev_path/...
evidence_check() {
  local fp res rc=0
  candidate_tree
  candidate_worktree
  fp="$(bash "$script_dir/full-gate-policy.sh" -C "$cand_wt" fingerprint 2>/dev/null)" || fp=""
  fp="$(policy_field CONFIG_FINGERPRINT "$fp")"
  [[ "$fp" =~ $hex40 ]] || out fingerprint_unavailable 7 "full-gate-policy.sh fingerprint failed in $cand_wt"
  res="$(bash "$script_dir/full-gate-policy.sh" -C "$cand_wt" release-evidence --candidate "$sha" \
    --tree "$cand_tree" --fingerprint "$fp" --evidence-root "$workflow_dir" 2>/dev/null)" || rc=$?
  [[ "$rc" -eq 0 || "$rc" -eq 7 ]] || out evidence_unavailable 7 "full-gate-policy.sh release-evidence exited $rc"
  ev_class="$(policy_field RELEASE_EVIDENCE "$res")"
  ev_source="$(policy_field SOURCE "$res")"
  ev_path="$(policy_field PATH "$res")"
  ev_command="$(policy_field COMMAND "$res")"
  ev_reason="$(policy_field REASON "$res")"
  [[ "$ev_source" != none ]] || ev_source=""
  case "$ev_class" in valid|missing|failed|incomplete|stale) ;; *) out evidence_unavailable 7 "release-evidence printed no class" ;; esac
}

if [[ "$cmd" == evidence ]]; then
  evidence_check
  [[ "$ev_class" == valid ]] && out evidence 0
  out evidence 7 "evidence for $sha is $ev_class ($ev_reason); run release-pr.sh local-gate $sha or dispatch $sha --ci"
fi

if [[ "$cmd" == local-gate ]]; then
  candidate_tree
  candidate_worktree
  load_settings_file "$cand_wt/.claude/settings.json" CLAUDE_ISSUE_VERIFY_CMD
  verify="${CLAUDE_ISSUE_VERIFY_CMD:-}"
  [[ -n "$verify" ]] || out verify_unconfigured 7 "CLAUDE_ISSUE_VERIFY_CMD is not set for the candidate"
  mkdir -p "$release_dir" || out local_gate_fail 7 "cannot create $release_dir"
  gate_run="$release_dir/full-gate-$sha.md"
  ev_path="$release_dir/full-gate-$sha.json"
  ev_source=release
  rec="$(bash "$script_dir/full-gate-policy.sh" -C "$cand_wt" run-bound --out "$gate_run" -- bash -c "$verify")" || true
  gate_result="$(policy_field FULL_GATE_RUN_RESULT "$rec")"
  [[ -n "$gate_result" ]] || gate_result=BLOCKED
  tmp_json="$(mktemp "$release_dir/.full-gate-$sha.XXXXXXXX")" || out local_gate_fail 7 "cannot write $ev_path"
  jq -n --arg candidate "$sha" --arg tree "$(policy_field TREE "$rec")" --arg treeAfter "$(policy_field TREE_AFTER "$rec")" \
    --arg fp "$(policy_field CONFIG_FINGERPRINT "$rec")" --arg fpAfter "$(policy_field CONFIG_FINGERPRINT_AFTER "$rec")" \
    --arg command "$verify" --arg exit "$(policy_field EXIT_CODE "$rec")" --arg result "$gate_result" --arg run "$gate_run" \
    'def n(x): if x == "" then null else x end;
     {candidate:$candidate,tree:n($tree),treeAfter:n($treeAfter),configFingerprint:n($fp),
      configFingerprintAfter:n($fpAfter),command:$command,
      exitCode:(if ($exit|test("^[0-9]+$")) then ($exit|tonumber) else null end),result:$result,run:$run}' \
    >"$tmp_json" && mv -f -- "$tmp_json" "$ev_path" || { rm -f -- "$tmp_json"; out local_gate_fail 7 "cannot write $ev_path"; }
  [[ "$gate_result" == PASS ]] && out local_gate_pass 0
  out local_gate_fail 7 "the complete gate on $sha ended $gate_result; see $gate_run"
fi

if [[ "$cmd" == dispatch ]]; then
  candidate="$(git rev-parse "origin/$integration" 2>/dev/null | tr -d '\r')" || out github_transient 6 "git rev-parse origin/$integration failed"
  [[ "$candidate" == "$sha" ]] \
    || out candidate_moved 7 "origin/$integration is at $candidate, not $sha; the release needs a new explicit approval for $candidate"
  open_pr "$release" "$integration"
  [[ -n "$pr_number" ]] || out release_pr_missing 7 "no open $integration -> $release PR; run release-pr.sh start --commit $sha first"
  [[ "$pr_head" == "$sha" ]] \
    || out candidate_moved 7 "release PR #$pr_number head is $pr_head, not $sha; the release needs a new explicit approval"
  if [[ "$ci" == true ]]; then
    candidate_tree
    workflow="${CLAUDE_ISSUE_CI_WORKFLOW:-}"
    [[ -n "$workflow" ]] || out release_unconfigured 7 "CLAUDE_ISSUE_CI_WORKFLOW is not set; dispatch --ci needs the CI workflow file"
    full_gate_source=ci
    [[ "$dry_run" == false ]] || out would_dispatch 0 "dry run: would run $workflow on $integration for candidate $sha"
    gh workflow run "$workflow" "${repo_args[@]}" --ref "$integration" -f "candidate=$sha" >/dev/null 2>&1 \
      || out github_transient 6 "gh workflow run $workflow failed"
    out ci_dispatched 0 "dispatched $workflow for candidate $sha; atomic-pr.sh release-gate $pr_number $sha decides"
  fi
  evidence_check
  [[ "$ev_class" == valid ]] \
    || out full_gate_missing 7 "no valid local full-gate evidence for $sha ($ev_class: $ev_reason); run release-pr.sh local-gate $sha or release-pr.sh dispatch $sha --ci"
  evidence_sha256="$(sha256sum -- "$ev_path" 2>/dev/null | cut -d' ' -f1 | tr -d '\\')" || evidence_sha256=""
  [[ "$evidence_sha256" =~ ^[0-9a-f]{64}$ ]] || out full_gate_missing 7 "cannot checksum the evidence $ev_path"
  workflow=release-attest.yml
  full_gate_source=local
  [[ "$dry_run" == false ]] || out would_dispatch 0 "dry run: would run $workflow on $integration for candidate $sha"
  gh workflow run "$workflow" "${repo_args[@]}" --ref "$integration" -f "candidate=$sha" -f "tree=$cand_tree" \
    -f result=PASS -f "command=$ev_command" -f "source=$ev_source" -f "evidence_sha256=$evidence_sha256" >/dev/null 2>&1 \
    || out github_transient 6 "gh workflow run $workflow failed"
  out attest_dispatched 0 "dispatched $workflow for candidate $sha; atomic-pr.sh release-gate $pr_number $sha decides"
fi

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

if [[ "$cmd" == start ]]; then
  candidate="$(git rev-parse "origin/$integration" 2>/dev/null | tr -d '\r')" || out github_transient 6 "git rev-parse origin/$integration failed"
  [[ "$commit_set" == false || "$commit" == "$candidate" ]] \
    || out candidate_moved 7 "origin/$integration is at $candidate, not $commit; select the current commit explicitly"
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
  [[ "$commit_set" == false || "$pr_head" == "$commit" ]] \
    || out candidate_moved 7 "release PR #$pr_number head is $pr_head, not $commit; select the current commit explicitly"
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
