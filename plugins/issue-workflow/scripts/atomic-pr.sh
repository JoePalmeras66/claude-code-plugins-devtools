#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage:
  atomic-pr.sh verified <issue-number>  # FULL_GATE: PASS requires bound run evidence
  atomic-pr.sh prepare <issue-number>
  atomic-pr.sh sync-base <issue-number> <pr-number>
  atomic-pr.sh wait-ci <issue-number> <pr-number> <expected-head-sha> [--backoff <positive-seconds>]
  atomic-pr.sh evidence <issue-number> <pr-number> <expected-head-sha> ci|review
  atomic-pr.sh local-gate <issue-number> <pr-number> <commit-sha>
  atomic-pr.sh gate <issue-number> <pr-number>
  atomic-pr.sh merge <issue-number> <pr-number>
  atomic-pr.sh release-gate <pr-number> [<expected-head-sha>]

CI keys (environment, else .claude/settings.json "env"):
  CLAUDE_ISSUE_CI_CHECK            exact name of the authoritative CI check; empty = not configured
  CLAUDE_ISSUE_CI_WORKFLOW         workflow file name or id; disabled_manually enables local evidence
  CLAUDE_ISSUE_CI_TIMEOUT_SECONDS  wait-ci deadline, default 1800
  CLAUDE_ISSUE_CI_POLL_SECONDS     wait-ci poll interval, default 30
  CLAUDE_ISSUE_CI_CLOCK            wait-ci clock: wall (default) or virtual
  CLAUDE_ISSUE_CI_EVIDENCE_LINES   evidence line cap, default 80

wait-ci exit 5: ci_unavailable (workflow_disabled or billing_refused).
exit 6: github_transient (a GitHub read failed, or gate mergeability is UNKNOWN).
merge exit 0: merged (including a reconciled prior merge).
merge exit 6: merge_state_unknown or a transient GitHub read failure.
merge exit 7: gate rejection, closed_unmerged, or merge_rejected.
Execution ledger (only with an existing ledger of the issue): prepare and an
  unmerged merge refuse a corrupt ledger (ledger_corrupt, exit 7), prepare also
  a recorded merge (already_merged, exit 7), both print the guard JSON and leave
  the repository untouched; lock_timeout exits 6. merge of a merged PR needs no
  readable ledger.

Branch policy (#286; active when CLAUDE_ISSUE_INTEGRATION_BRANCH is set):
  Issue PRs target the integration branch (config.sh effective_base_branch;
  base_conflict exits 2). verified also accepts a PASS verdict with
  FULL_GATE: NOT_REQUIRED only for BRANCH_TARGET: integration with a
  .d/full-gate.md of FULL_GATE_DECISION: selective_only on the local HEAD,
  or on a commit whose tree equals the recorded TREE: and whose first
  parent is the recorded HEAD:. PASS with FULL_GATE: NOT_REQUIRED also accepts
  a bound .d/core-decision.md with core_gate_only, CORE_GATE: PASS, the current
  config fingerprint, a TREE: equal to the index-plus-worktree snapshot when
  its HEAD: is the local HEAD, and a non-release target (target may be absent without
  branch policy). Diagnostic full-gate or failed/blocked core-gate lines in
  either record fail closed. READY_FOR_CI is not_verified. wait-ci exits 3 not_required without a gh
  call. local-gate, gate and merge refuse every non-integration base
  (wrong_base, exit 7); gate ignores CI checks for the integration target.
  release-gate is read-only, needs no issue and gates the integration ->
  release PR: release_gate_unconfigured / wrong_base / full_gate_missing /
  ci_pending / ci_failure / head_mismatch / base_drift / changes_requested /
  blocked exit 7, ci_unavailable exit 5 (full-gate-*.json is never read; local
  evidence counts only through the required check posted by workflow
  release-attest, then fullGateSource is local, else ci), transient /
  github_transient exit 6.
  prepare refuses an open PR on another base (wrong_base, exit 7); the release
  branch is CLAUDE_ISSUE_RELEASE_BRANCH, never the default branch.
  CLAUDE_ISSUE_RELEASE_CI_CHECK  exact name of the required release check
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
def ci_gate_failure:
  ci_entry_state == "failure"
  and ((.status // "") != "COMPLETED"
    or ((.conclusion // "") | IN("SUCCESS","NEUTRAL","SKIPPED") | not));
def blocking_reviews:
  [(.reviews // [])[]? | select(.state != "COMMENTED")]
  | sort_by(.submittedAt // "")
  | reduce .[] as $review ({}; .[$review.author.login // ""] = $review)
  | [.[] | select(.state == "CHANGES_REQUESTED")
      | {id,author:(.author.login // ""),state,commit:(.commit // null),submittedAt:(.submittedAt // null)}];
'

# Every failed entry must be a check run with a refused-start annotation.
# wait-ci additionally requires the named check among the failed entries.
ci_refused_entries() {
  local snapshot="$1" require_named="$2" entries entry kind url id annotations
  entries="$(jq -c --arg check "$ci_check" --argjson requireNamed "$require_named" "$ci_jq_defs"'
    [(.statusCheckRollup // [])[]?
      | select(if $requireNamed then ci_entry_state == "failure" else ci_gate_failure end)
      | {name:(.name // .context // ""), kind:(.__typename // ""), url:(.detailsUrl // "")}]
    | select(length > 0 and (($requireNamed | not) or any(.[]; .name == $check)))
    | .[]' <<<"$snapshot")" || return 1
  [[ -n "$entries" ]] || return 1
  while IFS= read -r entry; do
    kind="$(jq -r '.kind' <<<"$entry")"
    url="$(jq -r '.url' <<<"$entry")"
    [[ "$kind" == CheckRun && "$url" =~ /actions/runs/[0-9]+/job/([0-9]+)([/?#]|$) ]] || return 1
    id="${BASH_REMATCH[1]}"
    annotations="$(gh api "repos/$repo/check-runs/$id/annotations" 2>/dev/null)" || return 1
    jq -e 'any(.[]?; (.message // "") | test("job was not started because .*(spending limit|payments have failed)"; "i"))' \
      <<<"$annotations" >/dev/null 2>&1 || return 1
  done <<<"$entries"
}

ci_refused_only() { ci_refused_entries "$1" true; }

cmd="${1:-}"

# release-gate <pr> [<expected-head-sha>]: read-only gate of the integration ->
# release PR. Needs no issue and no issue branch; only the exact required
# release check green on the PR head counts. Local evidence is reused only
# through that check when workflow release-attest posted it
# (fullGateSource "local", else "ci"); no local file is ever read.
if [[ "$cmd" == release-gate ]]; then
  pr="${2:-}"
  expected="${3:-}"
  [[ "$pr" =~ ^[1-9][0-9]*$ && $# -le 3 ]] || usage
  [[ -z "$expected" || "$expected" =~ ^[0-9a-f]{40}$ ]] || usage
  root="$(git rev-parse --show-toplevel 2>/dev/null)" || fail 2 "not inside a git repository"
  cd "$root"
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # shellcheck source=config.sh
  source "$script_dir/config.sh"
  load_settings_env CLAUDE_ISSUE_RELEASE_CI_CHECK CLAUDE_ISSUE_REPO CLAUDE_ISSUE_CI_WORKFLOW || true
  release_out() {
    jq -cn --argjson pr "$pr" --arg result "$1" --arg check "${release_check:-}" --arg head "${pr_head:-}" \
      '{pr:$pr,branchTarget:"release",result:$result,ciCheck:(if $check == "" then null else $check end),
        head:(if $head == "" then null else $head end)}'
    exit "$2"
  }
  release_check="${CLAUDE_ISSUE_RELEASE_CI_CHECK:-}"
  pr_head=""
  if ! branch_policy_active || [[ -z "$release_check" ]]; then
    release_out release_gate_unconfigured 7
  fi
  integration="$CLAUDE_ISSUE_INTEGRATION_BRANCH"
  repo="${CLAUDE_ISSUE_REPO:-$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null || true)}"
  [[ -n "$repo" ]] || release_out github_transient 6
  export CLAUDE_ISSUE_REPO="$repo"
  release="$(release_branch_name)"
  [[ -n "$release" && "$release" != "$integration" ]] || release_out wrong_base 7
  info="$(gh pr view "$pr" --repo "$repo" --json number,url,state,isDraft,mergeable,mergeStateStatus,headRefName,baseRefName,headRefOid,statusCheckRollup,reviews)" \
    || release_out github_transient 6
  pr_head="$(jq -r '.headRefOid // ""' <<<"$info")"
  jq -e --arg release "$release" --arg integration "$integration" \
    '.state == "OPEN" and .isDraft == false and .baseRefName == $release and .headRefName == $integration' \
    <<<"$info" >/dev/null || release_out wrong_base 7
  [[ "$pr_head" =~ ^[0-9a-f]{40}$ ]] || release_out wrong_base 7
  if [[ -n "${CLAUDE_ISSUE_CI_WORKFLOW:-}" ]]; then
    workflow_state="$(ci_workflow_state || true)"
    [[ "$workflow_state" == active ]] || release_out ci_unavailable 5
  fi
  [[ -z "$expected" || "$expected" == "$pr_head" ]] || release_out head_mismatch 7
  ci_state="$(jq -r --arg check "$release_check" "$ci_jq_defs"' ci_state($check)' <<<"$info")"
  case "$ci_state" in
    success) ;;
    missing) release_out full_gate_missing 7 ;;
    pending) release_out ci_pending 7 ;;
    *) release_out ci_failure 7 ;;
  esac
  git fetch --quiet origin "$release" "$integration" >/dev/null 2>&1 || release_out github_transient 6
  if jq -e '.mergeable == "CONFLICTING" or .mergeStateStatus == "BEHIND"' <<<"$info" >/dev/null \
    || ! git merge-base --is-ancestor "origin/$release" "$pr_head" >/dev/null 2>&1; then
    release_out base_drift 7
  fi
  [[ "$(jq "$ci_jq_defs"'blocking_reviews | length' <<<"$info")" -eq 0 ]] || release_out changes_requested 7
  if jq -e '.mergeable == "UNKNOWN" or .mergeStateStatus == "UNKNOWN"' <<<"$info" >/dev/null; then
    release_out transient 6
  fi
  jq -e '.mergeable == "MERGEABLE"' <<<"$info" >/dev/null || release_out blocked 7
  gate_source="$(jq -r --arg check "$release_check" "$ci_jq_defs"'
    if any(ci_matching($check)[]; ci_entry_state == "success" and (.workflowName // "") == "release-attest")
    then "local" else "ci" end' <<<"$info")"
  jq -cn --argjson pr "$pr" --arg head "$pr_head" --arg check "$release_check" --arg source "$gate_source" \
    '{ready:true,pr:$pr,branchTarget:"release",head:$head,fullGateSource:$source,ciCheck:$check}'
  exit 0
fi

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
# shellcheck source=merge-strategy.sh
source "$script_dir/merge-strategy.sh"
if [[ "$cmd" == prepare || "$cmd" == merge ]]; then
  # shellcheck source=execution-ledger.sh
  source "$script_dir/execution-ledger.sh"
fi

# The ledger stays optional: without one the CLI is never started, so its own
# configuration checks cannot change prepare or merge. A resolver failure stays
# silent and counts as no ledger. fence_paths goes through the git common dir.
pr_ledger_present() {
  ( fence_paths "$issue"     && [[ -f "$FENCE_RECOVERY/ledger.jsonl" || -f "$FENCE_RECOVERY/ledger-head.json" ]] ) 2>/dev/null
}

pr_ledger_guard() {
  pr_ledger_present || return 0
  ledger_guard "$issue" "$1" || exit $?
}

# pr_ledger_merged <head>: an empty head falls back to the head of the ledger.
pr_ledger_merged() {
  local head="${1//$''/}" args=(--pr "$pr")
  [[ -z "$head" ]] || args+=(--head "$head")
  ledger_hook "$issue" checkpoint merged "${args[@]}"
}
load_settings_env CLAUDE_ISSUE_CI_CHECK CLAUDE_ISSUE_CI_TIMEOUT_SECONDS CLAUDE_ISSUE_CI_POLL_SECONDS
ci_check="${CLAUDE_ISSUE_CI_CHECK:-}"
policy_active=false
if branch_policy_active; then policy_active=true; fi

# verified <issue>: gh-free classification of the highest-numbered verification
# report (numeric sort of verification-<n>.md). PASS needs bound FULL_GATE: PASS
# or bound NOT_REQUIRED evidence; READY_FOR_CI needs CI_PENDING and a CI check.
# Anything else, a missing report or an inconsistent FULL_GATE fails closed.
if [[ "$cmd" == verified ]]; then
  full_gate_pass_bound() {
    local report="$1" run_file="${1%.md}.d/full-gate-run.md" decision_file="${1%.md}.d/full-gate.md"
    local key value run_head run_tree run_fp after_head after_tree after_fp current_fp local_head snapshot parent commit_tree
    local -A record=()
    full_gate_binding=''
    if [[ ! -r "$run_file" || ! -f "$run_file" ]]; then full_gate_binding=run_missing; return 1; fi
    for key in FULL_GATE_RUN HEAD TREE CONFIG_FINGERPRINT HEAD_AFTER TREE_AFTER CONFIG_FINGERPRINT_AFTER EXIT_CODE FULL_GATE_RUN_RESULT REASON; do
      if [[ "$(grep -c "^$key:" "$run_file" || true)" != 1 ]]; then full_gate_binding=run_malformed; return 1; fi
      value="$(sed -n "s/^$key: //p" "$run_file" | tr -d '\r')"
      if [[ -z "$value" || "$value" == *$'\n'* ]]; then full_gate_binding=run_malformed; return 1; fi
      record[$key]="$value"
    done
    if [[ "${record[FULL_GATE_RUN]}" != 1 ]]; then full_gate_binding=run_malformed; return 1; fi
    for key in HEAD TREE CONFIG_FINGERPRINT HEAD_AFTER TREE_AFTER CONFIG_FINGERPRINT_AFTER; do
      if [[ "${record[$key]}" == unavailable ]]; then full_gate_binding=run_unavailable; return 1; fi
      if [[ ! "${record[$key]}" =~ ^[0-9a-f]{40}$ ]]; then full_gate_binding=run_malformed; return 1; fi
    done
    run_head="${record[HEAD]}"; run_tree="${record[TREE]}"; run_fp="${record[CONFIG_FINGERPRINT]}"
    after_head="${record[HEAD_AFTER]}"; after_tree="${record[TREE_AFTER]}"; after_fp="${record[CONFIG_FINGERPRINT_AFTER]}"
    if [[ "$run_head" != "$after_head" || "$run_tree" != "$after_tree" || "$run_fp" != "$after_fp" ]]; then full_gate_binding=run_drift; return 1; fi
    if [[ "${record[FULL_GATE_RUN_RESULT]}" != PASS || "${record[EXIT_CODE]}" != 0 ]]; then full_gate_binding=run_not_pass; return 1; fi
    if [[ ! -r "$decision_file" || "$(grep -c '^HEAD:' "$decision_file" || true)" != 1 \
      || "$(grep -c '^FULL_GATE_DECISION:' "$decision_file" || true)" != 1 ]] \
      || ! grep -Fxq "HEAD: $run_head" "$decision_file" \
      || ! grep -Fxq 'FULL_GATE_DECISION: local_required' "$decision_file"; then
      full_gate_binding=decision_mismatch; return 1
    fi
    current_fp="$(config_fingerprint 2>/dev/null || true)"; current_fp="${current_fp//$'\r'/}"
    if [[ "$current_fp" != "$run_fp" ]]; then full_gate_binding=config_drift; return 1; fi
    local_head="$(git rev-parse HEAD 2>/dev/null || true)"; local_head="${local_head//$'\r'/}"
    snapshot="$(bash "$script_dir/full-gate-policy.sh" tree 2>/dev/null || true)"; snapshot="${snapshot//$'\r'/}"
    snapshot="${snapshot#TREE: }"
    if [[ "$local_head" == "$run_head" ]]; then
      if [[ "$snapshot" != "$run_tree" ]]; then full_gate_binding=tree_mismatch; return 1; fi
      return 0
    fi
    parent="$(git rev-parse --verify --quiet HEAD^1 2>/dev/null || true)"; parent="${parent//$'\r'/}"
    if [[ "$parent" != "$run_head" ]]; then
      if [[ -n "$parent" ]]; then full_gate_binding=parent_mismatch; else full_gate_binding=head_mismatch; fi
      return 1
    fi
    commit_tree="$(git rev-parse HEAD^{tree} 2>/dev/null || true)"; commit_tree="${commit_tree//$'\r'/}"
    if [[ "$commit_tree" != "$run_tree" || "$snapshot" != "$commit_tree" ]]; then full_gate_binding=tree_mismatch; return 1; fi
  }
  evidence_bound_to_head() {
    local decision_file="$1" ev_head ev_trees ev_tree local_head local_tree local_parent
    local_head="$(git rev-parse HEAD 2>/dev/null || true)"
    local_head="${local_head//$'\r'/}"
    [[ -n "$local_head" ]] || return 1
    ev_head="$(tr -d '\r' <"$decision_file" | sed -nE 's/^HEAD:[[:space:]]*([0-9a-f]{40})[[:space:]]*$/\1/p' | sort -u || true)"
    [[ -n "$ev_head" ]] || return 1
    [[ "$ev_head" == "$local_head" ]] && return 0
    [[ "$ev_head" =~ ^[0-9a-f]{40}$ ]] || return 1
    # Tree binding (#322): the evidence also holds for the commit prepare
    # makes on top of it: same tree as the recorded TREE:, first parent ==
    # the recorded HEAD:. Exactly one raw TREE: line, a 40-hex value.
    ev_trees="$(tr -d '\r' <"$decision_file" | grep -E '^TREE:' || true)"
    ev_tree=""
    if [[ -n "$ev_trees" && "$ev_trees" != *$'\n'* ]]; then
      ev_tree="$(sed -nE 's/^TREE:[[:space:]]*([0-9a-f]{40})[[:space:]]*$/\1/p' <<<"$ev_trees")"
    fi
    [[ -n "$ev_tree" ]] || return 1
    local_tree="$(git rev-parse HEAD^{tree} 2>/dev/null || true)"
    local_tree="${local_tree//$'\r'/}"
    local_parent="$(git rev-parse --verify --quiet HEAD^1 2>/dev/null || true)"
    local_parent="${local_parent//$'\r'/}"
    [[ "$local_tree" == "$ev_tree" && "$local_parent" == "$ev_head" ]]
  }
  # Core-only evidence on the unchanged HEAD: its TREE: must equal the
  # current index-plus-worktree snapshot (same computation as
  # full-gate-policy.sh decide, on a copy of the index), else uncommitted
  # changes after the core PASS would be accepted. Fails closed on error.
  core_tree_matches_worktree() {
    local decision_file="$1" ev_head ev_tree local_head snapshot
    local_head="$(git rev-parse HEAD 2>/dev/null || true)"
    local_head="${local_head//$'\r'/}"
    ev_head="$(tr -d '\r' <"$decision_file" | sed -nE 's/^HEAD:[[:space:]]*([0-9a-f]{40})[[:space:]]*$/\1/p' | sort -u || true)"
    # Only the HEAD-equal path; the prepare-commit path is bound by tree+parent.
    [[ -n "$local_head" && "$ev_head" == "$local_head" ]] || return 0
    ev_tree="$(tr -d '\r' <"$decision_file" | sed -nE 's/^TREE:[[:space:]]*([0-9a-f]{40})[[:space:]]*$/\1/p' || true)"
    [[ -n "$ev_tree" ]] || return 0
    snapshot="$(
      set +e
      top="$(git rev-parse --show-toplevel 2>/dev/null)" || exit 1
      top="${top%$'\r'}"
      git_dir="$(git rev-parse --absolute-git-dir 2>/dev/null)" || exit 1
      git_dir="${git_dir%$'\r'}"
      index_path="$(git rev-parse --git-path index 2>/dev/null)" || exit 1
      index_path="${index_path%$'\r'}"
      [[ "$index_path" == /* || "$index_path" =~ ^[A-Za-z]: ]] || index_path="$PWD/$index_path"
      cd -- "$top" 2>/dev/null || exit 1
      tmp="$(mktemp "$git_dir/.full-gate-tree.XXXXXXXX" 2>/dev/null)" || exit 1
      tmp="${tmp%$'\r'}"
      trap 'rm -f -- "$tmp" "$tmp.lock"' EXIT
      if [[ -f "$index_path" ]]; then
        cp -- "$index_path" "$tmp" 2>/dev/null || exit 1
      else
        rm -f -- "$tmp"
        GIT_INDEX_FILE="$tmp" git read-tree HEAD >/dev/null 2>&1 || exit 1
      fi
      GIT_INDEX_FILE="$tmp" git add -A >/dev/null 2>&1 || exit 1
      sha="$(GIT_INDEX_FILE="$tmp" git write-tree 2>/dev/null)" || exit 1
      printf '%s\n' "${sha%$'\r'}"
    )" || snapshot=''
    [[ "$snapshot" =~ ^[0-9a-f]{40}$ && "$snapshot" == "$ev_tree" ]]
  }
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
  full_gate_binding=''
  if [[ "$verification" == PASS && "$full_gate" == PASS ]]; then
    if full_gate_pass_bound "$report"; then result=verified
    else echo "atomic-pr.sh: full gate evidence not bound: $full_gate_binding" >&2; fi
  elif [[ "$verification" == READY_FOR_CI && "$full_gate" == CI_PENDING ]]; then
    if [[ "$policy_active" == true ]]; then result=not_verified
    elif [[ -n "$ci_check" ]]; then result=verified; else result=full_gate_missing; fi
  elif [[ "$verification" == PASS && "$full_gate" == NOT_REQUIRED ]]; then
    core_file="${report%.md}.d/core-decision.md"
    report_blockers="$(tr -d '\r' <"$report" | grep -E '^DIAGNOSTIC_FULL_GATE:|^CORE_GATE:[[:space:]]*(FAIL|BLOCKED)([[:space:]]|$)' || true)"
    core_blockers=""
    if [[ -r "$core_file" ]]; then
      core_blockers="$(tr -d '\r' <"$core_file" | grep -E '^DIAGNOSTIC_FULL_GATE:|^CORE_GATE:[[:space:]]*(FAIL|BLOCKED)([[:space:]]|$)' || true)"
    fi
    if [[ -z "$report_blockers" && -z "$core_blockers" ]]; then
      # Integration target only: selective evidence bound to the local HEAD.
      if [[ "$policy_active" == true ]]; then
        report_target="$(tr -d '\r' <"$report" | sed -nE 's/^BRANCH_TARGET:[[:space:]]*([a-z_]+)[[:space:]]*$/\1/p' | sort -u || true)"
        decision_file="${report%.md}.d/full-gate.md"
        if [[ "$report_target" == integration && -r "$decision_file" ]] \
          && tr -d '\r' <"$decision_file" | grep -x 'FULL_GATE_DECISION: selective_only' >/dev/null \
          && evidence_bound_to_head "$decision_file"; then
          result=verified
        fi
      fi
      if [[ "$result" != verified && -r "$core_file" ]]; then
        report_verifications="$(tr -d '\r' <"$report" | grep '^VERIFICATION:' || true)"
        report_gates="$(tr -d '\r' <"$report" | grep '^FULL_GATE:' || true)"
        report_targets="$(tr -d '\r' <"$report" | grep '^BRANCH_TARGET:' || true)"
        core_decisions="$(tr -d '\r' <"$core_file" | grep '^FULL_GATE_DECISION:' || true)"
        core_gates="$(tr -d '\r' <"$core_file" | grep '^CORE_GATE:' || true)"
        core_fingerprints="$(tr -d '\r' <"$core_file" | grep '^CONFIG_FINGERPRINT:' || true)"
        core_heads="$(tr -d '\r' <"$core_file" | grep '^HEAD:' || true)"
        core_trees="$(tr -d '\r' <"$core_file" | grep '^TREE:' || true)"
        current_fingerprint="$(config_fingerprint 2>/dev/null || true)"
        current_fingerprint="${current_fingerprint//$'\r'/}"
        if [[ "$report_verifications" == 'VERIFICATION: '"PASS" \
          && "$report_gates" =~ ^FULL_GATE:[[:space:]]*NOT_REQUIRED[[:space:]]*$ \
          && "$core_decisions" == 'FULL_GATE_DECISION: core_gate_only' \
          && "$core_gates" =~ ^CORE_GATE:[[:space:]]*PASS[[:space:]]*$ \
          && -n "$current_fingerprint" \
          && "$core_fingerprints" == "CONFIG_FINGERPRINT: $current_fingerprint" \
          && -n "$core_heads" && "$core_heads" != *$'\n'* \
          && "$core_trees" != *$'\n'* \
          && ( -z "$core_trees" || "$core_trees" =~ ^TREE:[[:space:]]*[0-9a-f]{40}[[:space:]]*$ ) \
          && "$report_targets" != *$'\n'* \
          && ( "$policy_active" == false || -n "$report_targets" ) ]]; then
          report_target="$(sed -nE 's/^BRANCH_TARGET:[[:space:]]*([^[:space:]]+)[[:space:]]*$/\1/p' <<<"$report_targets")"
          if [[ ( -z "$report_targets" || ( -n "$report_target" && "$report_target" != release ) ) ]] \
            && evidence_bound_to_head "$core_file" \
            && core_tree_matches_worktree "$core_file"; then
            result=verified
          fi
        fi
      fi
    fi
  fi
  jq -cn --arg result "$result" --arg verification "$verification" --arg fullGate "$full_gate" \
    --arg ciCheck "$ci_check" --arg report "$report" --arg binding "$full_gate_binding" --argjson policy "$policy_active" '
    {verification:(if $verification == "" then null else $verification end),
     fullGate:(if $fullGate == "" then null else $fullGate end),
     ciCheck:(if $ciCheck == "" then null else $ciCheck end),
     report:(if $report == "" then null else $report end)}
    + (if $policy then {branchTarget:"integration"} else {} end)
    + (if $result == "verified" then {} else {result:$result} end)
    + (if $binding == "" then {} else {fullGateBinding:$binding} end)'
  [[ "$result" == verified ]] && exit 0
  exit 7
fi

if [[ "$cmd" == wait-ci ]]; then
  expected="${4:-}"
  [[ "$pr" =~ ^[1-9][0-9]*$ && "$expected" =~ ^[0-9a-f]{40}$ ]] || usage
  backoff=0
  if (( $# > 4 )); then
    [[ $# -eq 6 && "$5" == --backoff && "$6" =~ ^[1-9][0-9]*$ ]] || usage
    backoff="$6"
  fi
  # Issue PRs into the integration branch start no CI: no gh call, never success.
  [[ "$policy_active" == false ]] || { echo '{"result":"not_required","branchTarget":"integration"}'; exit 3; }
  # Without a configured check remote CI is never authoritative: no gh call, never success.
  [[ -n "$ci_check" ]] || { echo '{"result":"not_configured","ciCheck":null}'; exit 3; }
  ci_timeout="${CLAUDE_ISSUE_CI_TIMEOUT_SECONDS:-1800}"
  ci_poll="${CLAUDE_ISSUE_CI_POLL_SECONDS:-30}"
  ci_clock="${CLAUDE_ISSUE_CI_CLOCK:-wall}"
  [[ "$ci_timeout" =~ ^[1-9][0-9]*$ ]] || { echo "atomic-pr.sh: CLAUDE_ISSUE_CI_TIMEOUT_SECONDS must be a positive integer, got '$ci_timeout'" >&2; exit 64; }
  [[ "$ci_poll" =~ ^[1-9][0-9]*$ ]] || { echo "atomic-pr.sh: CLAUDE_ISSUE_CI_POLL_SECONDS must be a positive integer, got '$ci_poll'" >&2; exit 64; }
  [[ "$ci_clock" == wall || "$ci_clock" == virtual ]] || fail 64 "CLAUDE_ISSUE_CI_CLOCK must be wall or virtual, got '$ci_clock'"
fi

repo="${CLAUDE_ISSUE_REPO:-$(gh repo view --json nameWithOwner --jq .nameWithOwner)}"
base="$(effective_base_branch)" || fail 2 "base_conflict: CLAUDE_ISSUE_BASE_BRANCH differs from CLAUDE_ISSUE_INTEGRATION_BRANCH"
[[ -n "$base" ]] || base="$(gh repo view "$repo" --json defaultBranchRef --jq .defaultBranchRef.name)"
branch="$(git branch --show-current)"
[[ "$branch" == "issue/$issue-"* ]] || fail 2 "current branch '$branch' is not issue/$issue-*"
[[ "$branch" != "$base" ]] || fail 2 "refusing to operate on the default branch"

case "$cmd" in
  prepare)
    pr_ledger_guard prepare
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
    existing_info="$(gh pr list --repo "$repo" --state open --head "$branch" --json number,baseRefName \
      --jq '.[0] // empty | "\(.number) \(.baseRefName)"')"
    existing_info="${existing_info//$'\r'/}"
    existing="${existing_info%% *}"
    existing_base="${existing_info#* }"
    if [[ -n "$existing" && "$policy_active" == true && "$existing_base" != "$base" ]]; then
      # Under the branch policy an open PR on a foreign base is never retargeted or reused.
      jq -cn --argjson pr "$existing" --arg base "$existing_base" --arg expected "$base" \
        '{pr:$pr,base:$base,expectedBase:$expected,branchTarget:"wrong_base",result:"wrong_base"}'
      exit 7
    fi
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
    ledger_hook "$issue" checkpoint pr_created --pr "$pr_number" --head "$commit"
    gh pr view "$pr_number" --repo "$repo" --json number,url,headRefName,baseRefName,mergeStateStatus,isDraft,statusCheckRollup       --jq '{pr:.number,url,head:.headRefName,base:.baseRefName,mergeStateStatus,isDraft,checks:[.statusCheckRollup[]? | {name:(.name // .context // ""),status:(.status // ""),conclusion:(.conclusion // "")}]}' \
      | jq -c --arg commit "$commit" --argjson commitCreated "$commit_created" '. + {commit:$commit,commitCreated:$commitCreated}'
    ;;

  sync-base)
    [[ "$pr" =~ ^[1-9][0-9]*$ ]] || usage
    if [[ "$(git rev-parse --git-dir)" != "$(git rev-parse --git-common-dir)" ]]; then
      resolve_main_root
      auto_root="$main_root/.claude/worktrees/issue-$issue/auto"
      [[ "$(pwd -P)" == "$auto_root" ]] \
        || fail 2 "sync-base requires the main or AUTO worktree of issue $issue"
    fi
    if [[ -n "$(git status --porcelain --untracked-files=all)" ]]; then
      jq -cn '{result:"dirty"}'
      exit 7
    fi
    if ! git fetch origin "$base"; then
      jq -cn '{result:"github_transient"}'
      exit 6
    fi
    base_head="$(git rev-parse "origin/$base")" || fail 6 "cannot resolve fetched base"
    base_head="${base_head//$'\r'/}"
    if git merge-base --is-ancestor "origin/$base" HEAD; then
      head="$(git rev-parse HEAD)"
      jq -cn --arg head "${head//$'\r'/}" '{result:"up_to_date",head:$head}'
      exit 0
    fi
    if git merge --no-edit "origin/$base"; then
      head="$(git rev-parse HEAD)"
      jq -cn --arg head "${head//$'\r'/}" --arg base "$base" --arg baseHead "$base_head" \
        '{result:"synced",head:$head,base:$base,baseHead:$baseHead}'
      exit 0
    fi
    files="$(git diff --name-only --diff-filter=U | jq -R . | jq -sc .)"
    git merge --abort
    jq -cn --argjson files "$files" '{result:"conflict",files:$files}'
    exit 7
    ;;

  wait-ci)
    # Read-only: only `gh pr view` snapshots, a sleep between polls, bounded by the timeout.
    # Wall mode uses max(wall clock, requested sleeps); virtual mode uses only
    # requested sleeps, including backoff.
    start="$SECONDS"
    slept=0
    polls=0
    workflow_state="$(ci_workflow_state || true)"
    if [[ "$workflow_state" == disabled_manually ]]; then
      jq -cn --argjson pr "$pr" --arg check "$ci_check" --arg expected "$expected" \
        '{pr:$pr,ciCheck:$check,expectedHead:$expected,head:null,result:"ci_unavailable",
          cause:"workflow_disabled",state:null,polls:0,elapsedSeconds:0,checks:[]}'
      exit 5
    fi
    if (( backoff > 0 )); then
      sleep "$backoff"
      slept="$backoff"
    fi
    while :; do
      snap="$(gh pr view "$pr" --repo "$repo" --json headRefOid,statusCheckRollup)" \
        || {
          elapsed="$slept"
          if [[ "$ci_clock" == wall ]]; then
            elapsed=$((SECONDS - start))
            (( slept > elapsed )) && elapsed="$slept"
          fi
          jq -cn --argjson pr "$pr" --arg check "$ci_check" --arg expected "$expected" \
            --argjson polls "$polls" --argjson elapsed "$elapsed" \
            '{pr:$pr,ciCheck:$check,expectedHead:$expected,head:null,result:"github_transient",polls:$polls,elapsedSeconds:$elapsed,checks:[]}'
          exit 6
        }
      polls=$((polls + 1))
      elapsed="$slept"
      if [[ "$ci_clock" == wall ]]; then
        elapsed=$((SECONDS - start))
        (( slept > elapsed )) && elapsed="$slept"
      fi
      state="$(jq -r --arg check "$ci_check" "$ci_jq_defs"' ci_state($check)' <<<"$snap")"
      head="$(jq -r '.headRefOid // ""' <<<"$snap")"
      if [[ "$head" != "$expected" ]]; then
        if [[ "$polls" -eq 1 ]]; then result=head_mismatch; else result=head_changed; fi
      elif [[ "$state" == success ]]; then result=success
      elif [[ "$state" == failure ]]; then
        result=failure
        if ci_refused_only "$snap"; then result=ci_unavailable; fi
      elif (( elapsed + ci_poll > ci_timeout )); then result=timeout
      else
        sleep "$ci_poll"
        slept=$((slept + ci_poll))
        continue
      fi
      cause=""
      [[ "$result" == ci_unavailable ]] && cause=billing_refused
      jq -c --argjson pr "$pr" --arg check "$ci_check" --arg expected "$expected" --arg result "$result" --arg cause "$cause" \
        --arg state "$state" --argjson polls "$polls" --argjson elapsed "$elapsed" "$ci_jq_defs"'
        {pr:$pr,ciCheck:$check,expectedHead:$expected,head:(.headRefOid // null),result:$result,state:$state,
         cause:(if $cause == "" then null else $cause end),polls:$polls,elapsedSeconds:$elapsed,checks:ci_entries($check)}' <<<"$snap"
      [[ "$result" == success ]] && exit 0
      [[ "$result" == ci_unavailable ]] && exit 5
      [[ "$result" == timeout ]] && echo "atomic-pr.sh: CI check '$ci_check' not finished after ${ci_timeout}s" >&2
      exit 7
    done
    ;;

  local-gate)
    commit="${4:-}"
    [[ "$pr" =~ ^[1-9][0-9]*$ && "$commit" =~ ^[0-9a-fA-F]{40}$ ]] || usage
    require_config CLAUDE_ISSUE_VERIFY_CMD
    if [[ "$policy_active" == true ]]; then
      remote_info="$(gh pr view "$pr" --repo "$repo" --json headRefOid,baseRefName,headRefName)" \
        || fail 7 "gh pr view $pr failed; PR head unknown"
      target="$(branch_target "$(jq -r '.baseRefName // ""' <<<"$remote_info")" "$(jq -r '.headRefName // ""' <<<"$remote_info")")"
      if [[ "$target" != integration ]]; then
        jq -cn --argjson pr "$pr" --arg commit "$commit" --arg target "$target" \
          '{pr:$pr,commit:$commit,branchTarget:$target,result:"wrong_base"}'
        exit 7
      fi
    else
      remote_info="$(gh pr view "$pr" --repo "$repo" --json headRefOid)" \
        || fail 7 "gh pr view $pr failed; PR head unknown"
    fi
    remote_head="$(jq -r '.headRefOid // ""' <<<"$remote_info")"
    if [[ "$remote_head" != "$commit" ]]; then
      jq -cn --argjson pr "$pr" --arg commit "$commit" --arg head "$remote_head" \
        '{pr:$pr,commit:$commit,head:$head,result:"head_mismatch"}'
      exit 7
    fi
    local_head="$(git rev-parse HEAD)" || fail 7 "cannot resolve local HEAD"
    local_head="${local_head//$'\r'/}"
    if [[ "$local_head" != "$commit" ]]; then
      jq -cn --argjson pr "$pr" --arg commit "$commit" --arg head "$local_head" \
        '{pr:$pr,commit:$commit,head:$head,result:"local_head_mismatch"}'
      exit 7
    fi
    commit_tree="$(git rev-parse "$commit^{tree}" 2>/dev/null || true)"; commit_tree="${commit_tree//$'\r'/}"
    before_tree="$(bash "$script_dir/full-gate-policy.sh" tree 2>/dev/null || true)"; before_tree="${before_tree//$'\r'/}"
    before_tree="${before_tree#TREE: }"
    if [[ ! "$commit_tree" =~ ^[0-9a-f]{40}$ || "$before_tree" != "$commit_tree" ]]; then
      jq -cn --argjson pr "$pr" --arg commit "$commit" \
        '{pr:$pr,commit:$commit,result:"dirty_worktree"}'
      exit 7
    fi
    before_fp="$(config_fingerprint 2>/dev/null || true)"; before_fp="${before_fp//$'\r'/}"
    resolve_main_root
    evidence_dir="$main_root/.claude/worktrees/workflow/issue-$issue"
    log="$evidence_dir/logs/local-gate-$commit.log"
    evidence="$evidence_dir/full-gate-$commit.json"
    mkdir -p "$evidence_dir/logs"
    rm -f "$evidence"
    gate_now_ms() {
      local t
      if [[ -n "${EPOCHREALTIME:-}" ]]; then
        t="${EPOCHREALTIME/[,.]/}"
        printf '%s\n' "$((10#${t:0:${#t}-3}))"
      else
        printf '%s000\n' "$(date +%s)"
      fi
    }
    started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    started_ms="$(gate_now_ms)"
    run_id="local-gate-$commit-$started_ms"
    events_dir="$evidence_dir/runner-events"
    verify_exit=0
    CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID="$run_id" CLAUDE_ISSUE_RUNNER_EVENTS_DIR="$events_dir" \
      bash -c "$CLAUDE_ISSUE_VERIFY_CMD" >"$log" 2>&1 || verify_exit=$?
    finished_ms="$(gate_now_ms)"
    finished_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    final_head="$(git rev-parse HEAD)" || fail 7 "cannot resolve local HEAD after verification"
    final_head="${final_head//$'\r'/}"
    if [[ "$final_head" != "$commit" ]]; then
      jq -cn --argjson pr "$pr" --arg commit "$commit" --arg head "$final_head" \
        '{pr:$pr,commit:$commit,head:$head,result:"head_changed"}'
      exit 7
    fi
    after_tree="$(bash "$script_dir/full-gate-policy.sh" tree 2>/dev/null || true)"; after_tree="${after_tree//$'\r'/}"
    after_tree="${after_tree#TREE: }"
    if [[ "$after_tree" != "$before_tree" || ! "$after_tree" =~ ^[0-9a-f]{40}$ ]]; then
      jq -cn --argjson pr "$pr" --arg commit "$commit" '{pr:$pr,commit:$commit,result:"tree_changed"}'
      exit 7
    fi
    after_fp="$(config_fingerprint 2>/dev/null || true)"; after_fp="${after_fp//$'\r'/}"
    if [[ "$after_fp" != "$before_fp" || ! "$after_fp" =~ ^[0-9a-f]{40}$ ]]; then
      jq -cn --argjson pr "$pr" --arg commit "$commit" '{pr:$pr,commit:$commit,result:"config_changed"}'
      exit 7
    fi
    gate_result=FAIL
    [[ "$verify_exit" -eq 0 ]] && gate_result=PASS
    evidence_tmp="$(mktemp "$evidence_dir/.full-gate-$commit.XXXXXXXX")"
    trap 'rm -f "$evidence_tmp"' EXIT
    jq -cn --argjson issue "$issue" --argjson pr "$pr" --arg commit "$commit" \
      --arg command "$CLAUDE_ISSUE_VERIFY_CMD" --argjson exitCode "$verify_exit" \
      --arg result "$gate_result" --arg startedAt "$started_at" --arg finishedAt "$finished_at" \
      --arg log "$log" --argjson startedAtMs "$started_ms" --argjson finishedAtMs "$finished_ms" \
      --arg runId "$run_id" --arg eventsDir "$events_dir" \
      --arg tree "$before_tree" --arg treeAfter "$after_tree" \
      --arg configFingerprint "$before_fp" --arg configFingerprintAfter "$after_fp" \
      '{issue:$issue,pr:$pr,commit:$commit,command:$command,exitCode:$exitCode,
        result:$result,startedAt:$startedAt,finishedAt:$finishedAt,log:$log,
        startedAtMs:$startedAtMs,finishedAtMs:$finishedAtMs,wallMs:($finishedAtMs - $startedAtMs),
        runId:$runId,eventsDir:$eventsDir,tree:$tree,treeAfter:$treeAfter,
        configFingerprint:$configFingerprint,configFingerprintAfter:$configFingerprintAfter}' >"$evidence_tmp"
    mv -f "$evidence_tmp" "$evidence"
    trap - EXIT
    jq -c . "$evidence"
    [[ "$verify_exit" -eq 0 ]] && exit 0
    exit 7
    ;;

  gate)
    [[ "$pr" =~ ^[1-9][0-9]*$ ]] || usage
    info="$(gh pr view "$pr" --repo "$repo" --json number,state,isDraft,mergeable,mergeStateStatus,headRefName,baseRefName,headRefOid,statusCheckRollup,reviews,url)" || {
      jq -cn --argjson pr "$pr" '{pr:$pr,result:"github_transient"}'
      exit 6
    }
    if [[ "$policy_active" == true ]]; then
      # Integration target: CI checks are ignored (none run); the verified
      # selective or local evidence must belong to the exact PR head.
      target="$(branch_target "$(jq -r '.baseRefName // ""' <<<"$info")" "$(jq -r '.headRefName // ""' <<<"$info")")"
      local_head="$(git rev-parse HEAD)" || fail 2 "cannot resolve local HEAD"
      local_head="${local_head//$'\r'/}"
      verified_out=""
      verified_ok=false
      if verified_out="$("$0" verified "$issue")"; then verified_ok=true; fi
      if [[ "$target" != integration ]]; then
        cause=wrong_base
      elif [[ "$(jq -r '.headRefOid // ""' <<<"$info")" != "$local_head" ]]; then
        cause=head_mismatch
      elif [[ "$verified_ok" != true ]]; then
        cause=integration_evidence_missing
      else
        cause="$(jq -r --arg branch "$branch" --arg base "$base" "$ci_jq_defs"'
          if .state != "OPEN" or .isDraft != false or .headRefName != $branch
            or .baseRefName != $base then "blocked"
          elif .mergeable == "CONFLICTING" or .mergeStateStatus == "BEHIND" then "base_drift"
          elif (blocking_reviews | length) > 0 then "changes_requested"
          elif .mergeable == "UNKNOWN" then "transient"
          elif .mergeable != "MERGEABLE" then "blocked"
          else "pass" end' <<<"$info")"
      fi
      source_kind=local
      [[ "$(jq -r '.fullGate // ""' <<<"${verified_out:-null}" 2>/dev/null || true)" == NOT_REQUIRED ]] && source_kind=selective
      evidence="$(jq -r '.report // ""' <<<"${verified_out:-null}" 2>/dev/null || true)"
      if [[ "$cause" != pass ]]; then
        binding="$(jq -r '.fullGateBinding // ""' <<<"${verified_out:-null}" 2>/dev/null || true)"
        jq -c --arg cause "$cause" --arg target "$target" --arg expected "$local_head" --arg binding "$binding" "$ci_jq_defs"'
          {pr:.number,url,state,isDraft,mergeable,mergeStateStatus,head:(.headRefOid // null),headRef:.headRefName,
           base:.baseRefName,expectedHead:$expected,branchTarget:$target,blockingReviews:blocking_reviews,cause:$cause}
          + (if $cause == "integration_evidence_missing" and $binding != "" then {fullGateBinding:$binding} else {} end)' <<<"$info"
        [[ "$cause" == transient ]] && exit 6
        exit 7
      fi
      jq -c --arg source "$source_kind" --arg evidence "$evidence" \
        '{ready:true,pr:.number,url,mergeStateStatus,head:(.headRefOid // null),branchTarget:"integration",
          fullGateSource:$source,evidence:(if $evidence == "" then null else $evidence end)}' <<<"$info"
      exit 0
    fi
    workflow_state="$(ci_workflow_state || true)"
    local_mode=false
    evidence=""
    refused_failed=false
    if [[ "$workflow_state" == disabled_manually ]]; then
      resolve_main_root
      evidence_head="$(jq -r '.headRefOid // ""' <<<"$info")"
      evidence_file="$main_root/.claude/worktrees/workflow/issue-$issue/full-gate-$evidence_head.json"
      local_head="$(git rev-parse HEAD)" || fail 2 "cannot resolve local HEAD"
      local_head="${local_head//$'\r'/}"
      local_tree="$(git rev-parse HEAD^{tree} 2>/dev/null || true)"; local_tree="${local_tree//$'\r'/}"
      snapshot="$(bash "$script_dir/full-gate-policy.sh" tree 2>/dev/null || true)"; snapshot="${snapshot//$'\r'/}"
      snapshot="${snapshot#TREE: }"
      current_fp="$(config_fingerprint 2>/dev/null || true)"; current_fp="${current_fp//$'\r'/}"
      if [[ "$evidence_head" =~ ^[0-9a-fA-F]{40}$ && "$evidence_head" == "$local_head" && -r "$evidence_file" ]] \
        && [[ "$local_tree" =~ ^[0-9a-f]{40}$ && "$snapshot" == "$local_tree" && "$current_fp" =~ ^[0-9a-f]{40}$ ]] \
        && jq -e --arg commit "$evidence_head" --arg tree "$local_tree" --arg fp "$current_fp" --argjson issue "$issue" --argjson pr "$pr" \
          '.commit == $commit and .issue == $issue and .pr == $pr and .exitCode == 0 and .result == "PASS"
           and .tree == $tree and .treeAfter == $tree and .configFingerprint == $fp and .configFingerprintAfter == $fp' \
          "$evidence_file" >/dev/null 2>&1; then
        local_mode=true
        evidence="$evidence_file"
        failed_count="$(jq "$ci_jq_defs"'[(.statusCheckRollup // [])[]? | select(ci_gate_failure)] | length' <<<"$info")"
        if [[ "$failed_count" -eq 0 ]] || ci_refused_entries "$info" false; then
          refused_failed=true
        fi
      fi
    fi
    # With a configured CI check, the PR head must be the local HEAD and that
    # exact head must have the named check. Other green checks do not substitute.
    expected_head=""
    if [[ -n "$ci_check" ]]; then
      expected_head="$(git rev-parse HEAD)" || fail 2 "cannot resolve local HEAD"
      expected_head="${expected_head//$'\r'/}"
    fi
    # Diagnose from the same snapshot used for the pass decision. Local evidence
    # can replace refused CI jobs, but never a pending check or a current review.
    cause="$(jq -r --arg branch "$branch" --arg base "$base" --arg check "$ci_check" \
      --arg expected "$expected_head" --argjson localMode "$local_mode" \
      --argjson refusedFailed "$refused_failed" "$ci_jq_defs"'
      if $expected != "" and (.headRefOid // "") != $expected then "head_mismatch"
      elif .state != "OPEN" or .isDraft != false or .headRefName != $branch
        or .baseRefName != $base then "blocked"
      elif .mergeable == "CONFLICTING" or .mergeStateStatus == "BEHIND" then "base_drift"
      elif (blocking_reviews | length) > 0 then "changes_requested"
      elif (($localMode | not) or ($refusedFailed | not)) and
        ([(.statusCheckRollup // [])[]? | select(ci_gate_failure)] | length > 0) then "ci_failure"
      elif ($localMode and ($refusedFailed | not))
        or (($localMode | not) and ($check != "" and ci_state($check) != "success"))
        or (($localMode | not) and ((.statusCheckRollup // []) | length == 0))
        or ([(.statusCheckRollup // [])[]? | select(ci_entry_state == "pending")] | length > 0)
        then "ci_pending"
      elif .mergeable == "UNKNOWN" then "transient"
      elif .mergeable != "MERGEABLE" then "blocked"
      else "pass" end' <<<"$info")"
    if [[ "$cause" != pass ]]; then
      jq -c --arg check "$ci_check" --arg expected "$expected_head" --argjson localMode "$local_mode" \
        --arg evidence "$evidence" --arg cause "$cause" "$ci_jq_defs"'{pr:.number,url,state,isDraft,mergeable,mergeStateStatus,head:(.headRefOid // null),headRef:.headRefName,base:.baseRefName,expectedHead:(if $expected == "" then null else $expected end),ciCheck:(if $check == "" then null else $check end),ciState:(if $check == "" then null else ci_state($check) end),checks:[.statusCheckRollup[]? | {name:(.name // .context // ""),status:(.status // ""),conclusion:(.conclusion // "")}],blockingReviews:blocking_reviews,fullGateSource:(if $localMode then "local" elif $check != "" then "ci" else null end),evidence:(if $evidence == "" then null else $evidence end),cause:$cause}' <<<"$info"
      [[ "$cause" == transient ]] && exit 6
      exit 7
    fi
    jq -c --arg check "$ci_check" --argjson localMode "$local_mode" --arg evidence "$evidence" \
      '{ready:true,pr:.number,url,mergeStateStatus,head:(.headRefOid // null),
        fullGateSource:(if $localMode then "local" elif $check != "" then "ci" else null end),
        evidence:(if $evidence == "" then null else $evidence end)}' <<<"$info"
    ;;

  evidence)
    expected="${4:-}"
    kind="${5:-}"
    [[ $# -eq 5 && "$pr" =~ ^[1-9][0-9]*$ && "$expected" =~ ^[0-9a-f]{40}$ \
      && ( "$kind" == ci || "$kind" == review ) ]] || usage
    cap="${CLAUDE_ISSUE_CI_EVIDENCE_LINES:-80}"
    [[ "$cap" =~ ^[1-9][0-9]*$ ]] || fail 64 "CLAUDE_ISSUE_CI_EVIDENCE_LINES must be a positive integer"
    evidence_transient() {
      [[ -z "${evidence_tmp:-}" ]] || rm -f "$evidence_tmp"
      jq -cn --argjson pr "$pr" '{pr:$pr,result:"github_transient"}'
      exit 6
    }
    # Four spaces before every remote line keep even a line of backticks inside
    # the fence. CI logs and review text are data, never shell or Markdown control.
    evidence_block() {
      printf '```text\n' >>"$evidence_tmp"
      printf '%s\n' "$1" | awk -v cap="$cap" 'NR <= cap {print "    " $0}' >>"$evidence_tmp"
      printf '```\n\n' >>"$evidence_tmp"
    }
    info="$(gh pr view "$pr" --repo "$repo" --json headRefOid,statusCheckRollup,reviews)" || evidence_transient
    head="$(jq -r '.headRefOid // ""' <<<"$info")"
    if [[ "$head" != "$expected" ]]; then
      jq -cn --arg head "$head" --arg expected "$expected" \
        '{result:"head_changed",head:$head,expectedHead:$expected}'
      exit 7
    fi
    resolve_main_root
    evidence_dir="$main_root/.claude/worktrees/workflow/issue-$issue"
    mkdir -p "$evidence_dir"
    index=1
    while [[ -e "$evidence_dir/$kind-evidence-$index.md" ]]; do index=$((index + 1)); done
    evidence_file="$evidence_dir/$kind-evidence-$index.md"
    evidence_tmp="$(mktemp "$evidence_dir/.$kind-evidence-XXXXXXXX.md")"
    trap 'rm -f "$evidence_tmp"' EXIT
    printf '# %s evidence for PR %s\n\nHead: %s\n\n## Untrusted remote evidence\n\n' \
      "$kind" "$pr" "$head" >"$evidence_tmp"
    count=0
    review_ids='[]'
    if [[ "$kind" == ci ]]; then
      entries="$(jq -c "$ci_jq_defs"'[(.statusCheckRollup // [])[]? | select(ci_entry_state == "failure")
        | {name:(.name // .context // ""),conclusion:(.conclusion // .state // ""),detailsUrl:(.detailsUrl // null)}] | .[]' <<<"$info")"
      if [[ -n "$entries" ]]; then
        while IFS= read -r entry; do
          count=$((count + 1))
          printf '### Failed check %s\n\n' "$count" >>"$evidence_tmp"
          jq -r '"name: \(.name | @json)\nconclusion: \(.conclusion | @json)\ndetailsUrl: \(.detailsUrl | @json)\n"' \
            <<<"$entry" >>"$evidence_tmp"
          url="$(jq -r '.detailsUrl // ""' <<<"$entry")"
          if [[ "$url" =~ ^https://github\.com/[^/]+/[^/]+/actions/runs/([0-9]+)/job/([0-9]+)([/?#].*)?$ ]]; then
            run="${BASH_REMATCH[1]}"
            job="${BASH_REMATCH[2]}"
            log="$(gh run view "$run" --repo "$repo" --job "$job" --log-failed)" || evidence_transient
            evidence_block "$(printf '%s\n' "$log" | tail -n "$cap")"
          fi
        done <<<"$entries"
      fi
    else
      reviews="$(jq -c "$ci_jq_defs"'blocking_reviews as $blocking
        | [.reviews[]? as $review | $blocking[] | select(.id == $review.id)
          | {id,author,state,commit,submittedAt,body:($review.body // "")}] | .[]' <<<"$info")"
      if [[ -n "$reviews" ]]; then
        while IFS= read -r review; do
          count=$((count + 1))
          id="$(jq -r '.id' <<<"$review")"
          [[ "$id" =~ ^[0-9]+$ ]] || evidence_transient
          review_ids="$(jq -c --argjson id "$id" '. + [$id]' <<<"$review_ids")"
          printf '### Review %s\n\n' "$count" >>"$evidence_tmp"
          jq -r '"id: \(.id | @json)\nauthor: \(.author | @json)\ncommit: \(.commit | @json)\n"' \
            <<<"$review" >>"$evidence_tmp"
          evidence_block "$(jq -r '.body' <<<"$review")"
          comments="$(gh api "repos/$repo/pulls/$pr/reviews/$id/comments")" || evidence_transient
          comment_lines="$(jq -c '.[]? | {path:(.path // ""),line:(.line // null),body:(.body // "")}' <<<"$comments")"
          if [[ -n "$comment_lines" ]]; then
            while IFS= read -r comment; do
              jq -r '"path: \(.path | @json)\nline: \(.line | @json)\n"' \
                <<<"$comment" >>"$evidence_tmp"
              evidence_block "$(jq -r '.body' <<<"$comment")"
            done <<<"$comment_lines"
          fi
        done <<<"$reviews"
      fi
    fi
    mv "$evidence_tmp" "$evidence_file"
    trap - EXIT
    jq -cn --arg kind "$kind" --arg head "$head" --arg file "$evidence_file" \
      --argjson ids "$review_ids" --argjson count "$count" \
      '{result:"written",kind:$kind,head:$head,file:$file,reviewIds:$ids,entries:$count}'
    ;;

  merge)
    [[ "$pr" =~ ^[1-9][0-9]*$ ]] || usage
    merge_info="$(gh pr view "$pr" --repo "$repo" --json number,state,mergedAt,url,mergeCommit,headRefOid,baseRefName)" || {
      jq -cn --argjson pr "$pr" '{pr:$pr,result:"github_transient"}'
      exit 6
    }
    # An issue run never merges into the release branch (release-gate is separate).
    if [[ "$policy_active" == true ]] \
      && [[ "$(jq -r '.baseRefName // ""' <<<"$merge_info")" == "$(release_branch_name)" ]]; then
      jq -c '{pr:.number,base:.baseRefName,branchTarget:"release",result:"wrong_base"}' <<<"$merge_info"
      exit 7
    fi
    if jq -e '.state == "MERGED" and .mergedAt != null and .mergedAt != ""' <<<"$merge_info" >/dev/null; then
      strategy="$(merge_strategy_method "$repo" "$base")" || strategy=""
      pr_ledger_merged "$(jq -r '.headRefOid // ""' <<<"$merge_info")"
      jq -c --arg strategy "$strategy" \
        '{merged:true,pr:.number,url,mergedAt,mergeCommit:(.mergeCommit.oid // null),
          mergeStrategy:(if $strategy == "" then null else $strategy end),
          head:(.headRefOid // null),reconciled:true}' <<<"$merge_info"
      exit 0
    fi
    if jq -e '.state == "CLOSED"' <<<"$merge_info" >/dev/null; then
      jq -c '{pr:.number,result:"closed_unmerged"}' <<<"$merge_info"
      exit 7
    fi
    if gate_out="$("$0" gate "$issue" "$pr")"; then
      :
    else
      gate_status=$?
      printf '%s\n' "$gate_out"
      exit "$gate_status"
    fi
    merge_head="$(jq -r '.head // ""' <<<"$gate_out")"
    merge_head="${merge_head//$'\r'/}"
    # Pin the merge to the gated head: GitHub rejects it if the PR head moved since the gate.
    match_head=()
    [[ -n "$merge_head" ]] && match_head=(--match-head-commit "$merge_head")
    strategy="$(merge_strategy_method "$repo" "$base")" || {
      status=$?
      [[ "$status" -eq 7 ]] && fail 7 "multiple merge strategies are enabled and no unambiguous repository convention was detected"
      exit "$status"
    }
    method="--$strategy"
    max_retries="${CLAUDE_ISSUE_MAX_GH_RETRIES:-3}"
    ci_poll="${CLAUDE_ISSUE_CI_POLL_SECONDS:-30}"
    [[ "$max_retries" =~ ^[1-9][0-9]*$ ]] || fail 64 "CLAUDE_ISSUE_MAX_GH_RETRIES must be a positive integer"
    [[ "$ci_poll" =~ ^[1-9][0-9]*$ ]] || fail 64 "CLAUDE_ISSUE_CI_POLL_SECONDS must be a positive integer"
    pr_ledger_guard merge
    merge_exit=0
    gh pr merge "$pr" --repo "$repo" "$method" ${match_head[@]+"${match_head[@]}"} --delete-branch || merge_exit=$?
    reconciled=false
    [[ "$merge_exit" -eq 0 ]] || reconciled=true
    for (( attempt=1; attempt<=max_retries; attempt++ )); do
      if merge_info="$(gh pr view "$pr" --repo "$repo" --json number,state,mergedAt,url,mergeCommit,headRefOid,mergeStateStatus)"; then
        if jq -e '.mergedAt != null and .mergedAt != ""' <<<"$merge_info" >/dev/null; then
          pr_ledger_merged "${merge_head:-$(jq -r '.headRefOid // ""' <<<"$merge_info")}"
          jq -c --arg strategy "$strategy" --arg head "$merge_head" \
            --argjson reconciled "$reconciled" \
            --argjson mergeExit "$merge_exit" \
            '{merged:true,pr:.number,url,mergedAt,mergeCommit:(.mergeCommit.oid // null),
              mergeStrategy:$strategy,head:$head,reconciled:$reconciled,mergeExit:$mergeExit}' <<<"$merge_info"
          exit 0
        fi
        if [[ "$merge_exit" -ne 0 ]] && jq -e '.state == "OPEN"' <<<"$merge_info" >/dev/null; then
          jq -c '{result:"merge_rejected",state,mergeStateStatus}' <<<"$merge_info"
          exit 7
        fi
      fi
      if (( attempt < max_retries )); then sleep "$ci_poll"; fi
    done
    jq -cn --argjson pr "$pr" '{pr:$pr,result:"merge_state_unknown"}'
    exit 6
    ;;

  *) usage ;;
esac
