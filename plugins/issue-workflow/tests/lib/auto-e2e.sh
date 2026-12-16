# Source-only AUTO fixture library. Source tmpdir.sh and interaction-sink.sh first.
# Exported functions: e2e_repo [prefix] (sets E2E_TMP, E2E_REPO, E2E_HEAD);
# e2e_fake_gh [scenario-dir] (sets E2E_GH_DIR); e2e_fake_herdr
# [scenario-dir] (sets HERDR_FAKE_DIR); e2e_fake_sleep [scenario-dir];
# e2e_unfulfillable <issue> <criterion> <reason> <evidence> <role> <attempts>;
# e2e_drive_role <case-id> [issue]; e2e_drive_pipeline <case-id> [issue];
# e2e_drive_completion <case-id> [issue]; e2e_drive_approve [issue].
# All drivers use E2E_REPO and E2E_PLUGIN_ROOT (defaults to this library's plugin).
# Scenario flags in E2E_GH_DIR: merged, timeout-after-merge, readback-fails,
# transient-N, rate-limit, ci-pending-N, ci-fail-head, changes-requested,
# base-drift, close-transient-N. Calls are logged at E2E_GH_DIR/calls;
# fake sleeps at E2E_GH_DIR/sleeps. The fake refuses privileged merge,
# protection API requests, and hook bypass options with exit 99.

e2e_repo() {
  (( $# <= 1 )) || return 64
  E2E_TMP="$(fixture_tmpdir "${1:-auto-e2e}")" || return
  E2E_PLUGIN_ROOT="${E2E_PLUGIN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
  mkdir -p "$E2E_TMP/bin" "$E2E_TMP/seed"
  : >"$E2E_TMP/gitconfig"
  : >"$E2E_TMP/excludes"
  export GIT_CONFIG_GLOBAL="$E2E_TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1
  export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=core.autocrlf GIT_CONFIG_VALUE_0=false
  export GIT_CONFIG_KEY_1=core.excludesfile GIT_CONFIG_VALUE_1="$E2E_TMP/excludes"
  git init -q --bare "$E2E_TMP/origin.git" || return
  git -C "$E2E_TMP/seed" init -q || return
  git -C "$E2E_TMP/seed" config user.name Fixture
  git -C "$E2E_TMP/seed" config user.email fixture@example.invalid
  git -C "$E2E_TMP/seed" branch -M main
  printf '.claude/worktrees/\n' >"$E2E_TMP/seed/.gitignore"
  printf 'fixture\n' >"$E2E_TMP/seed/README.md"
  git -C "$E2E_TMP/seed" add .gitignore README.md
  git -C "$E2E_TMP/seed" commit -qm initial || return
  git -C "$E2E_TMP/seed" remote add origin "$E2E_TMP/origin.git"
  git -C "$E2E_TMP/seed" push -q origin main || return
  git -C "$E2E_TMP/origin.git" symbolic-ref HEAD refs/heads/main
  E2E_REPO="$E2E_TMP/repo"
  git clone -q "$E2E_TMP/origin.git" "$E2E_REPO" || return
  git -C "$E2E_REPO" config user.name Fixture
  git -C "$E2E_REPO" config user.email fixture@example.invalid
  git -C "$E2E_REPO" switch -qc issue/105-demo
  printf 'issue\n' >"$E2E_REPO/issue.txt"
  git -C "$E2E_REPO" add issue.txt
  git -C "$E2E_REPO" commit -qm issue || return
  git -C "$E2E_REPO" push -q -u origin issue/105-demo || return
  E2E_HEAD="$(git -C "$E2E_REPO" rev-parse HEAD)"
  export E2E_TMP E2E_REPO E2E_HEAD E2E_PLUGIN_ROOT
}

e2e_fake_gh() {
  (( $# <= 1 )) && [[ -n ${E2E_TMP:-} ]] || return 64
  E2E_GH_DIR="${1:-$E2E_TMP/gh}"
  mkdir -p "$E2E_GH_DIR" "$E2E_TMP/bin"
  : >"$E2E_GH_DIR/calls"
  export E2E_GH_DIR E2E_HEAD
  cat >"$E2E_TMP/bin/gh" <<'E2E_GH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$E2E_GH_DIR/calls"
for arg in "$@"; do
  [[ $arg == '--ad''min' || $arg == '--no-''verify' ]] && exit 99
done
[[ ${1:-} == api && $* == *'/branches/'*'/protec''tion'* ]] && exit 99
count_file="$E2E_GH_DIR/count"
count=0; [[ ! -f $count_file ]] || count="$(<"$count_file")"
count=$((count + 1)); printf '%s\n' "$count" >"$count_file"
if [[ -f $E2E_GH_DIR/rate-limit ]]; then
  rm -f "$E2E_GH_DIR/rate-limit"
  printf 'rate limit exceeded\n' >&2; exit 1
fi
if [[ -f $E2E_GH_DIR/transient-N ]]; then
  n="$(<"$E2E_GH_DIR/transient-N")"
  if (( n > 0 )); then printf '%s\n' "$((n-1))" >"$E2E_GH_DIR/transient-N"; exit 1; fi
fi
state=OPEN; merged_at=''; issue_state=OPEN
if [[ -f $E2E_GH_DIR/merged ]]; then state=MERGED; merged_at=2026-01-01T00:00:00Z; fi
[[ ! -f $E2E_GH_DIR/closed ]] || issue_state=CLOSED
head="${E2E_HEAD:-0000000000000000000000000000000000000000}"
checks='[{"name":"required","status":"COMPLETED","conclusion":"SUCCESS"}]'
if [[ -f $E2E_GH_DIR/ci-pending-N ]]; then
  n="$(<"$E2E_GH_DIR/ci-pending-N")"
  if (( n > 0 )); then checks='[{"name":"required","status":"IN_PROGRESS","conclusion":""}]'; printf '%s\n' "$((n-1))" >"$E2E_GH_DIR/ci-pending-N"; fi
fi
if [[ -f $E2E_GH_DIR/ci-fail-head && $(<"$E2E_GH_DIR/ci-fail-head") == "$head" ]]; then
  checks='[{"name":"required","status":"COMPLETED","conclusion":"FAILURE"}]'
fi
reviews='[]'; [[ ! -f $E2E_GH_DIR/changes-requested ]] || reviews='[{"id":1,"state":"CHANGES_REQUESTED","author":{"login":"reviewer"}}]'
merge_state=CLEAN; [[ ! -f $E2E_GH_DIR/base-drift ]] || merge_state=BEHIND
pr_json="$(jq -cn --arg state "$state" --arg at "$merged_at" --arg head "$head" --arg mergeState "$merge_state" --argjson checks "$checks" --argjson reviews "$reviews" '{number:10,url:"https://github.com/owner/repo/pull/10",state:$state,mergedAt:(if $at=="" then null else $at end),mergeCommit:(if $at=="" then null else {oid:$head} end),headRefOid:$head,headRefName:"issue/105-demo",baseRefName:"main",isDraft:false,mergeable:"MERGEABLE",mergeStateStatus:$mergeState,statusCheckRollup:$checks,reviews:$reviews}')"
case "${1:-} ${2:-}" in
  'repo view')
    if [[ $* == *nameWithOwner* ]]; then printf 'owner/repo\n'
    elif [[ $* == *defaultBranchRef* ]]; then printf 'main\n'
    else printf '{"mergeCommitAllowed":true,"squashMergeAllowed":false,"rebaseMergeAllowed":false}\n'; fi ;;
  'pr view')
    if [[ $* == *'number,state,mergedAt,url,mergeCommit,headRefOid,mergeStateStatus'* && -f $E2E_GH_DIR/readback-fails ]]; then exit 1; fi
    if [[ $* == *'--jq'* ]]; then
      jq -r "${@: -1}" <<<"$pr_json"
    else printf '%s\n' "$pr_json"; fi ;;
  'pr list') printf '10\n' ;;
  'pr merge')
    if [[ -f $E2E_GH_DIR/timeout-after-merge ]]; then : >"$E2E_GH_DIR/merged"; exit 1; fi
    : >"$E2E_GH_DIR/merged" ;;
  'issue view')
    issue_json="$(jq -cn --arg state "$issue_state" '{number:105,title:"Fixture issue",state:$state,url:"https://github.com/owner/repo/issues/105"}')"
    if [[ $* == *'--jq'* ]]; then jq -r "${@: -1}" <<<"$issue_json"
    else printf '%s\n' "$issue_json"; fi ;;
  'issue close')
    if [[ -f $E2E_GH_DIR/close-transient-N ]]; then
      n="$(<"$E2E_GH_DIR/close-transient-N")"
      if (( n > 0 )); then printf '%s\n' "$((n-1))" >"$E2E_GH_DIR/close-transient-N"; exit 1; fi
    fi
    : >"$E2E_GH_DIR/closed" ;;
  'api '*)
    if [[ $* == *'--method DELETE'* ]]; then :
    elif [[ $* == *'/branches/'* ]]; then printf '{"name":"issue/105-demo"}\n'
    else printf '{}\n'; fi ;;
  *) printf 'unexpected gh call: %s\n' "$*" >&2; exit 99 ;;
esac
E2E_GH
  chmod +x "$E2E_TMP/bin/gh"
  export PATH="$E2E_TMP/bin:$PATH" CLAUDE_ISSUE_REPO=owner/repo CLAUDE_ISSUE_BASE_BRANCH=main
  export CLAUDE_ISSUE_CI_CHECK=required CLAUDE_ISSUE_MAX_GH_RETRIES=2
  export CLAUDE_ISSUE_CI_POLL_SECONDS=1 CLAUDE_ISSUE_CI_TIMEOUT_SECONDS=2 CLAUDE_ISSUE_CI_CLOCK=virtual
}

e2e_fake_herdr() {
  (( $# <= 1 )) && [[ -n ${E2E_TMP:-} ]] || return 64
  HERDR_FAKE_DIR="${1:-$E2E_TMP/herdr}"
  mkdir -p "$HERDR_FAKE_DIR"
  : >"$HERDR_FAKE_DIR/scenario"
  export HERDR_FAKE_DIR CLAUDE_ISSUE_HERDR_BIN="${E2E_PLUGIN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}/tests/fakes/herdr"
}

e2e_fake_sleep() {
  (( $# <= 1 )) && [[ -n ${E2E_TMP:-} ]] || return 64
  E2E_GH_DIR="${1:-${E2E_GH_DIR:-$E2E_TMP/gh}}"
  mkdir -p "$E2E_GH_DIR" "$E2E_TMP/bin"
  cat >"$E2E_TMP/bin/sleep" <<'E2E_SLEEP'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$E2E_GH_DIR/sleeps"
E2E_SLEEP
  chmod +x "$E2E_TMP/bin/sleep"
  export E2E_GH_DIR PATH="$E2E_TMP/bin:$PATH"
}

_e2e_run() {
  ( cd "$E2E_REPO" && bash "$E2E_PLUGIN_ROOT/scripts/$1.sh" "${@:2}" )
}

_e2e_result() {
  local state="$1"
  [[ $state == SUCCESS || $state == AUTO_TECHNICAL_FAILED || $state == STALLED_STOP ]] || return 64
  printf '%s\n' "$state"
}

_e2e_stop() {
  local issue="$1" reason="$2"
  _e2e_run workflow-summary stop "$issue" "$reason" >/dev/null || return
  _e2e_result AUTO_TECHNICAL_FAILED
}

e2e_unfulfillable() {
  (( $# == 6 )) || return 64
  local issue="$1" criterion="$2" reason="$3" evidence="$4" role="$5" attempts="$6"
  _e2e_run workflow-summary unfulfillable "$issue" "$criterion" "reason=$reason" \
    "evidence=$evidence" "detectedBy=$role" "attempts=$attempts" >/dev/null || return
  sink_ask ACCEPTANCE_UNFULFILLABLE "$criterion" "$reason" "$evidence"
}

_e2e_summary_start() {
  _e2e_run workflow-summary start "$1" "$2" >/dev/null
}

_e2e_decide() {
  local json="$1" action
  action="$(jq -r '.action // empty' <<<"$json")" || return
  [[ $action != fail ]] || return 7
}

_e2e_usage_cycle() {
  local id="$1" issue="$2" cycle="$3" now due event out
  now=$((1700000000 + (cycle - 1) * 600))
  export E2E_USAGE_NOW="$now"
  e2e_usage_prepare "$id" "$cycle" "$now" || return
  out="$(_e2e_run usage-pause pause "$issue" role-impl --now "$now")" || return
  jq -e --argjson cycle "$cycle" '.state=="PAUSED_USAGE_LIMIT" and .cycles==$cycle and .provider=="claude" and .fallbackUsed==false' <<<"$out" >/dev/null || return 1
  due="$(jq -r '.wake.dueAt' <<<"$out")"
  event="$(jq -r '.wake.id' <<<"$out")"
  out="$(_e2e_run usage-pause await "$issue" --now "$now")" || return
  jq -e --arg event "$event" --argjson due "$due" '.event==$event and .dueAt==$due' <<<"$out" >/dev/null || return 1
  export E2E_USAGE_NOW="$due"
  out="$(_e2e_run usage-pause wake "$issue" role-impl --event "$event" --now "$due")" || { printf 'usage wake failed: %s\n' "$out" >&2; return 1; }
  jq -e '.action=="resume"' <<<"$out" >/dev/null || { printf 'usage wake decision: %s\n' "$out" >&2; return 1; }
  out="$(_e2e_run usage-pause resume "$issue" role-impl --now "$due")" || return
  jq -e '.resumeMode=="session" and .provider=="claude" and .fallbackUsed==false and (.marker|startswith("usage-resume:"))' <<<"$out" >/dev/null || return 1
}

e2e_drive_role() {
  (( $# >= 1 && $# <= 2 )) && [[ -n ${E2E_REPO:-} ]] || return 64
  local id="$1" issue="${2:-105}" role=implementation-worker event='' out='' action='' round=0
  [[ $id != 13 ]] || role=implementation-fixer
  _e2e_summary_start "$issue" AUTO || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
  out="$(_e2e_run role-recovery begin "$issue" role-impl --role "$role")" || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
  case "$id" in
    2|5) event=dialog ;;
    3|13|24|26) event=stalled ;;
    4|28) event=exhausted ;;
    6) event=unknown_state ;;
    27) event=transient ;;
    *) return 64 ;;
  esac
  if [[ $id == 4 || $id == 28 ]]; then
    _e2e_usage_cycle "$id" "$issue" 1 || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
    if [[ $id == 28 ]]; then
      _e2e_usage_cycle "$id" "$issue" 2 || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
    fi
    unset E2E_USAGE_NOW
    _e2e_result SUCCESS; return
  fi
  for ((round=1; round<=8; round++)); do
    out="$(_e2e_run role-recovery next "$issue" role-impl --event "$event")" || :
    action="$(jq -r '.action // empty' <<<"$out")"
    if [[ $action == fail ]]; then
      _e2e_run workflow-summary stop "$issue" "$(jq -r '.stopReason' <<<"$out")" >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
      if [[ $id == 6 || $id == 27 ]]; then _e2e_result AUTO_TECHNICAL_FAILED
      else _e2e_result STALLED_STOP; fi
      return
    fi
    _e2e_run workflow-summary recover "$issue" AUTO_RECOVERABLE >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
    [[ $id != 24 ]] || {
      _e2e_run role-recovery fence "$issue" role-impl --attempt 1 >/dev/null 2>&1 && { _e2e_result AUTO_TECHNICAL_FAILED; return; }
    }
    [[ $id != 27 ]] && break
  done
  if (( round > 8 )); then _e2e_result AUTO_TECHNICAL_FAILED; return; fi
  _e2e_result SUCCESS
}

e2e_drive_pipeline() {
  (( $# >= 1 && $# <= 2 )) && [[ -n ${E2E_REPO:-} ]] || return 64
  local id="$1" issue="${2:-105}" dir="$E2E_REPO/.claude/worktrees/workflow/issue-${2:-105}" out='' event='' round replanned=false
  mkdir -p "$dir/plan"
  jq -cn '{body:"## Acceptance Criteria\n- [ ] AC-1 Fixture criterion\n"}' >"$dir/issue.json"
  printf '%s\n' 'AC-1: fixture criterion' >"$dir/plan/acceptance-matrix.md"
  _e2e_summary_start "$issue" AUTO || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
  if [[ $id == 23 ]]; then
    printf 'criterion cannot be met\n' >"$dir/verification-1.md"
  fi
  _e2e_run verify-recovery begin "$issue" >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
  case "$id" in
    7|8|9|10) event=pass ;;
    11) event=no_verdict ;;
    12) event=blocked ;;
    14) event=fail ;;
    23) event=blocked ;;
    *) return 64 ;;
  esac
  for ((round=1; round<=20; round++)); do
    case "$event" in
      pass) out="$(_e2e_run verify-recovery next "$issue" --event pass --criteria 1/0/0)" || : ;;
      blocked)
        if [[ $id == 23 ]]; then
          out="$(_e2e_run verify-recovery next "$issue" --event blocked --blocker-type ACCEPTANCE_UNFULFILLABLE --criterion AC-1 --reason not_verifiable)" || :
        else out="$(_e2e_run verify-recovery next "$issue" --event blocked --blocker-type ENVIRONMENT)" || :; fi ;;
      *) out="$(_e2e_run verify-recovery next "$issue" --event "$event")" || : ;;
    esac
    case "$(jq -r '.action // empty' <<<"$out")" in
      complete) _e2e_result SUCCESS; return ;;
      escalate)
        if e2e_unfulfillable "$issue" AC-1 not_verifiable verification-1.md acceptance-verifier 1; then
          _e2e_result STALLED_STOP
        else _e2e_result AUTO_TECHNICAL_FAILED; fi
        return ;;
      verify|recover_environment)
        if [[ $id == 14 && $replanned == false ]]; then event=fail; else event=pass; fi ;;
      fix) event=fix_ready ;;
      replan) replanned=true; event=replan_ready ;;
      *)
        if [[ $event == fix_ready || $event == replan_ready ]]; then event=pass
        else _e2e_result AUTO_TECHNICAL_FAILED; return; fi ;;
    esac
  done
  _e2e_result AUTO_TECHNICAL_FAILED
}

e2e_drive_approve() {
  (( $# <= 1 )) && [[ -n ${E2E_REPO:-} ]] || return 64
  local issue="${1:-105}"
  _e2e_summary_start "$issue" APPROVE || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
  _e2e_run workflow-summary set "$issue" planApproval=manual verification=PASS >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
  _e2e_run workflow-summary stop "$issue" awaiting_manual_pr >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
  _e2e_result SUCCESS
}

e2e_drive_completion() {
  (( $# >= 1 && $# <= 2 )) && [[ -n ${E2E_REPO:-} && -n ${E2E_GH_DIR:-} ]] || return 64
  local id="$1" issue="${2:-105}" pr=10 head="$E2E_HEAD" out='' rc=0 event='' action='' round=0
  case "$id" in 1|15|16|17|18|19|20|21|22|25) ;; *) return 64 ;; esac
  _e2e_summary_start "$issue" AUTO || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
  _e2e_run workflow-summary set "$issue" verification=READY_FOR_CI "commit=$head" commitCreated=true "pr=$pr" prUrl=https://github.com/owner/repo/pull/10 fullGate=CI_PENDING >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
  case "$id" in
    15) printf '1\n' >"$E2E_GH_DIR/ci-pending-N" ;;
    16) printf '%s\n' "$head" >"$E2E_GH_DIR/ci-fail-head" ;;
    17) : >"$E2E_GH_DIR/changes-requested" ;;
    18) : >"$E2E_GH_DIR/rate-limit" ;;
    19) : >"$E2E_GH_DIR/base-drift" ;;
    20) : >"$E2E_GH_DIR/timeout-after-merge" ;;
    21) printf '1\n' >"$E2E_GH_DIR/close-transient-N" ;;
    22|25) : >"$E2E_GH_DIR/merged" ;;
  esac
  if [[ $id == 22 || $id == 25 ]]; then
    out="$(_e2e_run completion-state "$issue" "$pr")" || :
    [[ -n $out ]] || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
    _e2e_run workflow-summary set "$issue" fullGate=PASS "fullGateHead=$head" fullGateSource=ci gateResult=PASS mergeStrategy=merge mergedAt=2026-01-01T00:00:00Z >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
    out="$(_e2e_run close-issue "$issue" "$pr")" || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
    _e2e_run workflow-summary set "$issue" closeResult=CLOSED >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
    _e2e_run workflow-summary complete "$issue" >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
    _e2e_result SUCCESS; return
  fi
  _e2e_run ci-recovery begin "$issue" "$pr" "$head" >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
  for ((round=1; round<=12; round++)); do
    out="$(_e2e_run atomic-pr wait-ci "$issue" "$pr" "$head")" && rc=0 || rc=$?
    case "$rc:$(jq -r '.result // empty' <<<"$out")" in
      0:success) event=ci_success ;;
      7:timeout) event=ci_pending ;;
      7:failure) event=ci_failure ;;
      6:*) event=transient ;;
      *) _e2e_result AUTO_TECHNICAL_FAILED; return ;;
    esac
    out="$(_e2e_run ci-recovery next "$issue" --event "$event" --head "$head")" || :
    action="$(jq -r '.action // empty' <<<"$out")"
    case "$action" in
      wait|requery) continue ;;
      fix)
        # A fresh fix must produce a new head, and its former CI result is discarded.
        printf 'fix %s\n' "$round" >>"$E2E_REPO/issue.txt"
        git -C "$E2E_REPO" add issue.txt && git -C "$E2E_REPO" commit -qm fix || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
        head="$(git -C "$E2E_REPO" rev-parse HEAD)"
        E2E_HEAD="$head"
        export E2E_HEAD
        rm -f "$E2E_GH_DIR/ci-fail-head" "$E2E_GH_DIR/changes-requested"
        _e2e_run ci-recovery next "$issue" --event fix_ready >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
        _e2e_run ci-recovery next "$issue" --event verified >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
        _e2e_run ci-recovery next "$issue" --event pushed --head "$head" >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
        _e2e_run workflow-summary set "$issue" "commit=$head" >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
        continue ;;
      gate) ;;
      *) _e2e_result AUTO_TECHNICAL_FAILED; return ;;
    esac
    out="$(_e2e_run atomic-pr gate "$issue" "$pr")" && rc=0 || rc=$?
    if (( rc != 0 )); then
      case "$(jq -r '.cause // empty' <<<"$out")" in
        base_drift)
          _e2e_run ci-recovery next "$issue" --event base_drift >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
          rm -f "$E2E_GH_DIR/base-drift"
          printf 'base sync\n' >>"$E2E_REPO/issue.txt"
          git -C "$E2E_REPO" add issue.txt && git -C "$E2E_REPO" commit -qm base-sync || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
          head="$(git -C "$E2E_REPO" rev-parse HEAD)"
          E2E_HEAD="$head"; export E2E_HEAD
          _e2e_run ci-recovery next "$issue" --event synced --head "$head" >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
          _e2e_run ci-recovery next "$issue" --event verified >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
          printf 'prepare\n' >>"$E2E_REPO/issue.txt"
          git -C "$E2E_REPO" add issue.txt && git -C "$E2E_REPO" commit -qm prepare || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
          head="$(git -C "$E2E_REPO" rev-parse HEAD)"
          E2E_HEAD="$head"; export E2E_HEAD
          _e2e_run ci-recovery next "$issue" --event pushed --head "$head" >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
          _e2e_run workflow-summary set "$issue" "commit=$head" >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
          continue ;;
        changes_requested) event=changes_requested ;;
        ci_pending) event=ci_pending ;;
        *) _e2e_result AUTO_TECHNICAL_FAILED; return ;;
      esac
      out="$(_e2e_run ci-recovery next "$issue" --event "$event" --reviews 1)" || :
      if [[ $(jq -r '.action // empty' <<<"$out") == fix ]]; then
        rm -f "$E2E_GH_DIR/changes-requested"
        printf 'review fix\n' >>"$E2E_REPO/issue.txt"
        git -C "$E2E_REPO" add issue.txt && git -C "$E2E_REPO" commit -qm review-fix || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
        head="$(git -C "$E2E_REPO" rev-parse HEAD)"
        E2E_HEAD="$head"; export E2E_HEAD
        _e2e_run ci-recovery next "$issue" --event fix_ready >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
        _e2e_run ci-recovery next "$issue" --event verified >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
        _e2e_run ci-recovery next "$issue" --event pushed --head "$head" >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
        _e2e_run workflow-summary set "$issue" "commit=$head" >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
      fi
      continue
    fi
    _e2e_run ci-recovery next "$issue" --event gate_pass --head "$head" >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
    _e2e_run workflow-summary set "$issue" fullGate=PASS "fullGateHead=$head" fullGateSource=ci gateResult=PASS >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
    break
  done
  if (( round > 12 )); then _e2e_result AUTO_TECHNICAL_FAILED; return; fi
  for ((round=1; round<=4; round++)); do
    out="$(_e2e_run atomic-pr merge "$issue" "$pr")" && rc=0 || rc=$?
    if (( rc == 0 )) && jq -e '.merged == true and (.mergedAt | type == "string")' <<<"$out" >/dev/null; then break; fi
    out="$(_e2e_run ci-recovery next "$issue" --event transient)" || :
    [[ $(jq -r '.action // empty' <<<"$out") == merge ]] || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
  done
  if (( round > 4 )); then _e2e_result AUTO_TECHNICAL_FAILED; return; fi
  _e2e_run workflow-summary set "$issue" "mergeStrategy=$(jq -r '.mergeStrategy' <<<"$out")" "mergedAt=$(jq -r '.mergedAt' <<<"$out")" >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
  _e2e_run ci-recovery next "$issue" --event merged --head "$head" >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
  for ((round=1; round<=4; round++)); do
    out="$(_e2e_run close-issue "$issue" "$pr")" && rc=0 || rc=$?
    if (( rc == 0 )); then break; fi
  done
  if (( round > 4 )); then _e2e_result AUTO_TECHNICAL_FAILED; return; fi
  _e2e_run workflow-summary set "$issue" closeResult=CLOSED >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
  _e2e_run workflow-summary complete "$issue" >/dev/null || { _e2e_result AUTO_TECHNICAL_FAILED; return; }
  _e2e_result SUCCESS
}
