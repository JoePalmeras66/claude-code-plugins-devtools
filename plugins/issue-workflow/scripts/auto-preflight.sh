#!/usr/bin/env bash
# Read-only AUTO preflight. Failure codes: config_missing, worktree_unignored,
# binary_missing, herdr_unavailable, profile_capability_missing, profile_unknown,
# profile_invalid, fallback_missing, fallback_invalid, gates_unenforceable,
# adapter_drift, hook_missing, runtime_login_missing, runtime_login_unverifiable,
# repository_untrusted, worktree_unavailable, gh_unauthenticated,
# gh_permission_insufficient, ci_check_unconfigured, ci_workflow_unreadable,
# branch_rules_unreadable, human_approval_required, merge_queue_required,
# merge_strategy_ambiguous, browser_verifier_unavailable, dev_server_unconfigured,
# chrome_extension_not_installed.
set -u
export GH_PROMPT_DISABLED=1 GIT_TERMINAL_PROMPT=0
dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$dir/config.sh"
source "$dir/roles.sh"
source "$dir/merge-strategy.sh"

usage() { echo 'usage: auto-preflight.sh global | issue <n>' >&2; exit 64; }
[[ $# == 1 && $1 == global || $# == 2 && $1 == issue && $2 =~ ^[1-9][0-9]*$ ]] || usage
stage=$1
checks=() failed=() merge_strategy=null browser=null
record() {
  local id=$1 status=$2 code=${3:-}
  checks+=("$(jq -cn --arg id "$id" --arg status "$status" --arg code "$code" \
    '{id:$id,status:$status,code:(if $code=="" then null else $code end)}' </dev/null)")
  [[ $status != fail ]] || failed+=("$code")
}
pass() { record "$1" pass; }
fail() { record "$1" fail "$2"; }
skip() { record "$1" skip; }
emit() {
  local checks_json failed_json result class rc
  checks_json="$(printf '%s\n' "${checks[@]}" | jq -sc .)"
  failed_json="$(printf '%s\n' "${failed[@]}" | jq -Rsc 'split("\n") | map(select(length>0)) | unique')"
  if ((${#failed[@]})); then result=AUTO_PRECONDITION_FAILED class=AUTO_PRECONDITION_FAILED rc=7
  else result=PASS class= rc=0; fi
  jq -cn --arg stage "$stage" --arg result "$result" --arg class "$class" \
    --argjson failed "$failed_json" --argjson checks "$checks_json" \
    --arg strategy "$merge_strategy" --arg browser "$browser" \
    '{stage:$stage,result:$result,failureClass:(if $class=="" then null else $class end),failed:$failed,checks:$checks}
    + (if $stage=="global" then {mergeStrategy:(if $strategy=="null" then null else $strategy end)}
       else {browser:$browser} end)' </dev/null | tr -d '\r'
  exit "$rc"
}
root="$(git rev-parse --show-toplevel </dev/null 2>/dev/null || true)"

if [[ $stage == issue ]]; then
  plan="$root/.claude/worktrees/workflow/issue-$2/plan.md"
  line=''
  [[ ! -r $plan ]] || line="$(grep -E '^BROWSER_REQUIRED:' "$plan" </dev/null 2>/dev/null | tail -n 1)"
  value=${line#BROWSER_REQUIRED:}; value=${value//$'\r'/}
  value="${value#"${value%%[![:space:]]*}"}"; value="${value%"${value##*[![:space:]]}"}"
  if [[ $line != '' && $value == no ]]; then
    browser=not_required
    skip browser_verifier; skip browser_extension; skip browser_binary; skip dev_server
    emit
  fi
  browser=required
  profile="$(bash "$dir/herdr.sh" profile resolve acceptance-verifier </dev/null 2>/dev/null)"; profile_rc=$?
  if [[ $profile_rc == 0 ]] && jq -e '.kind == "claude"' <<<"$profile" >/dev/null 2>&1; then
    fallback="$(jq -r '.fallback // empty' <<<"$profile")"
    if [[ -n $fallback ]]; then
      fallback_profile="$(bash "$dir/herdr.sh" profile resolve acceptance-verifier --fallback </dev/null 2>/dev/null)"; fallback_rc=$?
      if [[ $fallback_rc == 0 ]] && jq -e '.kind == "claude"' <<<"$fallback_profile" >/dev/null 2>&1; then pass browser_verifier
      else fail browser_verifier browser_verifier_unavailable; fi
    else pass browser_verifier; fi
  else fail browser_verifier browser_verifier_unavailable; fi
  # Claude Code browser extension (native-messaging host), static and read-only;
  # only meaningful once the verifier runtime itself is a claude profile.
  if [[ ${failed[*]-} != *browser_verifier_unavailable* ]]; then
    static="$(bash "$dir/browser-capability.sh" static "$2" </dev/null 2>/dev/null)"; static_rc=$?
    if [[ $static_rc == 0 ]] && jq -e '.browser == "static_ok"' <<<"$static" >/dev/null 2>&1; then pass browser_extension
    elif [[ $static_rc == 7 ]] && jq -e '.reason == "BROWSER_RUNTIME_UNSUPPORTED"' <<<"$static" >/dev/null 2>&1; then
      fail browser_extension browser_verifier_unavailable
    else fail browser_extension chrome_extension_not_installed; fi
  else skip browser_extension; fi
  if command -v "${CLAUDE_ISSUE_CLAUDE_BIN:-claude}" >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then pass browser_binary
  else fail browser_binary binary_missing; fi
  load_settings_env CLAUDE_ISSUE_DEV_SERVER_CMD CLAUDE_ISSUE_DEV_SERVER_URL </dev/null
  if [[ -n ${CLAUDE_ISSUE_DEV_SERVER_CMD:-} && -n ${CLAUDE_ISSUE_DEV_SERVER_URL:-} ]]; then pass dev_server
  else fail dev_server dev_server_unconfigured; fi
  emit
fi

# Check all independent prerequisites. Only a missing jq can prevent JSON output.
if (require_config "${ISSUE_WORKFLOW_CONFIG_KEYS[@]}" </dev/null 2>/dev/null); then pass config
else fail config config_missing; fi
load_settings_env CLAUDE_ISSUE_REPO CLAUDE_ISSUE_BASE_BRANCH CLAUDE_ISSUE_CI_CHECK CLAUDE_ISSUE_CI_WORKFLOW CLAUDE_ISSUE_INTEGRATION_BRANCH </dev/null
if [[ -n $root ]] && git check-ignore -q .claude/worktrees/x </dev/null 2>/dev/null \
  && git check-ignore -q .claude/worktrees/workflow/x </dev/null 2>/dev/null; then pass gitignore
else fail gitignore worktree_unignored; fi
missing=()
for bin in git gh jq; do command -v "$bin" >/dev/null 2>&1 || missing+=("$bin"); done
if ((${#missing[@]})); then fail "binaries:${missing[*]}" binary_missing; else pass binaries; fi

probe="$(bash "$dir/herdr.sh" probe </dev/null 2>/dev/null)"; probe_rc=$?
if [[ $probe_rc == 0 ]] && jq -e '.server == true' <<<"$probe" >/dev/null 2>&1; then pass herdr
else fail herdr herdr_unavailable; fi
if [[ $probe_rc == 0 ]] && jq -e '.profiles.installed == true and .profiles.enabled == true' <<<"$probe" >/dev/null 2>&1; then pass profile_capability
else fail profile_capability profile_capability_missing; fi

need_claude=false need_codex=false hook_needed=false sync_needed=false
check_profile() {
  local role=$1 label=$2 json=$3 kind gates profile_gates delegate gate hook
  kind="$(jq -r '.kind // empty' <<<"$json" 2>/dev/null)"
  [[ -n $kind ]] || { fail "$label" profile_invalid; return; }
  pass "$label"
  [[ $kind != claude ]] || need_claude=true
  [[ $kind != codex ]] || need_codex=true
  if [[ $kind != claude && $kind != codex ]]; then fail "login:$label" runtime_login_unverifiable; fi
  delegate="$(jq -r '.delegate.agent // empty' <<<"$json" 2>/dev/null)"
  [[ $delegate != codex:* ]] || need_codex=true
  gates="$(role_gates "$role")"
  [[ -n $gates ]] || return
  if [[ $kind == claude ]]; then
    sync_needed=true; hook_needed=true
  else
    profile_gates="$(jq -r '.gates // empty' <<<"$json" 2>/dev/null)"
    if [[ $profile_gates == hooks ]]; then pass "gates:$label"
    else fail "gates:$label" gates_unenforceable; fi
  fi
}
while IFS= read -r role; do
  [[ $role != issue-selector ]] || continue
  primary="$(bash "$dir/herdr.sh" profile resolve "$role" </dev/null 2>/dev/null)"; rc=$?
  case $rc in
    0) if jq -e 'type=="object" and (.kind|type=="string")' <<<"$primary" >/dev/null 2>&1; then
         check_profile "$role" "profile:$role" "$primary"
       else fail "profile:$role" profile_invalid; fi ;;
    3) fail "profile:$role" profile_unknown ;;
    4) fail "profile:$role" profile_invalid ;;
    64) fail "profile:$role" profile_capability_missing ;;
    *) fail "profile:$role" profile_invalid ;;
  esac
  [[ $rc == 0 ]] || continue
  fallback="$(jq -r '.fallback // empty' <<<"$primary" 2>/dev/null)"
  exhausted="$(jq -r '.exhausted // empty' <<<"$primary" 2>/dev/null)"
  if [[ -n $exhausted && -z $fallback ]]; then fail "fallback:$role" fallback_missing
  elif [[ -n $fallback ]]; then
    secondary="$(bash "$dir/herdr.sh" profile resolve "$role" --fallback </dev/null 2>/dev/null)"; rc=$?
    if [[ $rc == 0 ]] && jq -e 'type=="object" and (.kind|type=="string")' <<<"$secondary" >/dev/null 2>&1; then
      check_profile "$role" "fallback:$role" "$secondary"
    else fail "fallback:$role" fallback_invalid; fi
  else skip "fallback:$role"; fi
done < <(bash "$dir/roles.sh" list </dev/null 2>/dev/null)
if [[ $sync_needed == true ]]; then
  if bash "$dir/roles.sh" check-sync </dev/null >/dev/null 2>&1; then pass adapter_sync
  else fail adapter_sync adapter_drift; fi
else skip adapter_sync; fi
if [[ $hook_needed == true ]]; then
  missing_hook=false
  for hook in require-run-quiet require-bounded-inspection restrict-plan-write deny-full-gate; do
    [[ -x $dir/hooks/$hook.sh ]] || missing_hook=true
  done
  if [[ $missing_hook == false ]]; then pass hooks; else fail hooks hook_missing; fi
else skip hooks; fi

if [[ $need_codex == true ]]; then
  auth="$(bash "$dir/codex-auth.sh" status </dev/null 2>/dev/null)"; rc=$?
  case $rc in 0) pass codex_login;; 3) fail codex_login runtime_login_missing;; 64) fail codex_login binary_missing;; *) fail codex_login runtime_login_unverifiable;; esac
else skip codex_login; fi
if [[ $need_claude == true ]]; then
  claude_bin="$(command -v "${CLAUDE_ISSUE_CLAUDE_BIN:-claude}" 2>/dev/null || true)"
  if [[ -z $claude_bin ]]; then fail claude_login binary_missing
  else
    auth="$("$claude_bin" auth status --json </dev/null 2>/dev/null)"; rc=$?
    if [[ $rc != 0 ]]; then fail claude_login runtime_login_missing
    elif ! jq -e 'type=="object" and (.loggedIn|type=="boolean")' <<<"$auth" >/dev/null 2>&1; then fail claude_login runtime_login_unverifiable
    elif jq -e '.loggedIn==true' <<<"$auth" >/dev/null 2>&1; then pass claude_login
    else fail claude_login runtime_login_missing; fi
  fi
else skip claude_login; fi
if [[ $need_claude == true ]]; then
  config_file="${CLAUDE_ISSUE_CLAUDE_CONFIG:-${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json}"
  native_root="$(cygpath -m "$root" </dev/null 2>/dev/null || true)"
  if [[ -r $config_file ]] && jq -e --arg p "$root" --arg n "$native_root" \
    '(.projects[$p].hasTrustDialogAccepted == true) or (.projects[$n].hasTrustDialogAccepted == true)' "$config_file" </dev/null >/dev/null 2>&1; then pass claude_trust
  else fail claude_trust repository_untrusted; fi
else skip claude_trust; fi
if [[ $need_codex == true ]]; then
  codex_config="${CODEX_HOME:-$HOME/.codex}/config.toml"
  posix_root="$(cygpath -u "$root" </dev/null 2>/dev/null || printf '%s' "$root")"
  # Codex writes its own key as [projects.'c:\users\…'] (single quotes, lowercase,
  # backslashes); compare normalized paths, case-insensitively only for drive-letter roots.
  if [[ -r $codex_config ]] && awk -v native="$root" -v posix="$posix_root" -v sq="'" '
    function norm(s) { gsub(/\\/, "/", s); gsub(/\/+/, "/", s); if (s != "/") sub(/\/$/, "", s); return fold ? tolower(s) : s }
    BEGIN { fold=(native ~ /^[A-Za-z]:\//); n1=norm(native); n2=norm(posix) }
    /^[[:space:]]*\[/ {
      active=0; line=$0
      sub(/^[[:space:]]*\[[[:space:]]*/, "", line)
      if (substr(line, 1, 9) != "projects.") next
      line=substr(line, 10); q=substr(line, 1, 1)
      if (q != "\"" && q != sq) next
      rest=substr(line, 2); i=index(rest, q)
      if (!i || substr(rest, i + 1) !~ /^[[:space:]]*\][[:space:]]*(#.*)?$/) next
      key=norm(substr(rest, 1, i - 1)); active=(key == n1 || key == n2); next
    }
    active && /^[[:space:]]*trust_level[[:space:]]*=[[:space:]]*("trusted"|'"'"'trusted'"'"')[[:space:]]*(#.*)?$/ { found=1 }
    END { exit !found }
  ' "$codex_config" </dev/null 2>/dev/null; then pass codex_trust
  else fail codex_trust repository_untrusted; fi
else skip codex_trust; fi
if [[ -n $root && ! -f $root/.claude/worktrees ]] && git worktree list --porcelain </dev/null >/dev/null 2>&1; then pass worktree
else fail worktree worktree_unavailable; fi

if gh auth status </dev/null >/dev/null 2>&1; then pass gh_auth
else fail gh_auth gh_unauthenticated; fi
repo="${CLAUDE_ISSUE_REPO:-}"
if [[ -z $repo ]]; then
  repo_json="$(gh repo view --json nameWithOwner </dev/null 2>/dev/null)"; repo="$(jq -r '.nameWithOwner // empty' <<<"$repo_json" 2>/dev/null)"
fi
repo_info="$(gh repo view "$repo" --json nameWithOwner,defaultBranchRef,viewerPermission </dev/null 2>/dev/null)"; repo_rc=$?
if [[ $repo_rc == 0 ]] && jq -e '.viewerPermission|IN("ADMIN","MAINTAIN","WRITE")' <<<"$repo_info" >/dev/null 2>&1; then pass gh_permission
else fail gh_permission gh_permission_insufficient; fi
# Branch policy (#286): issue PRs target the integration branch; a different
# CLAUDE_ISSUE_BASE_BRANCH is base_conflict (fail closed).
if effective_base="$(effective_base_branch </dev/null 2>/dev/null)"; then :
else effective_base=''; fail base_branch base_conflict; fi
base="${effective_base:-$(jq -r '.defaultBranchRef.name // empty' <<<"$repo_info" 2>/dev/null)}"
rules="$(gh api "repos/$repo/rules/branches/$base" </dev/null 2>/dev/null)"; rules_rc=$?
branch="$(gh api "repos/$repo/branches/$base" </dev/null 2>/dev/null)"; branch_rc=$?
rules_ok=false; checks_required=false; approval=false; queue=false
if [[ $rules_rc == 0 && $branch_rc == 0 ]] && jq -e 'type=="array"' <<<"$rules" >/dev/null 2>&1 \
  && jq -e 'type=="object" and (.protected|type=="boolean")' <<<"$branch" >/dev/null 2>&1; then
  rules_ok=true
  jq -e 'any(.[]; .type=="pull_request" and (.parameters.required_approving_review_count // 0)>0)' <<<"$rules" >/dev/null 2>&1 && approval=true
  jq -e 'any(.[]; .type=="merge_queue")' <<<"$rules" >/dev/null 2>&1 && queue=true
  jq -e 'any(.[]; .type=="required_status_checks" and ((.parameters.required_status_checks // [])|length)>0)' <<<"$rules" >/dev/null 2>&1 && checks_required=true
  if jq -e '.protected==true' <<<"$branch" >/dev/null 2>&1; then
    protection="$(gh api "repos/$repo/branches/$base/protection" </dev/null 2>&1)"; protection_rc=$?
    if [[ $protection_rc == 0 ]] && jq -e 'type=="object"' <<<"$protection" >/dev/null 2>&1; then
      jq -e '(.required_pull_request_reviews.required_approving_review_count // 0)>0' <<<"$protection" >/dev/null 2>&1 && approval=true
      jq -e '((.required_status_checks.contexts // [])|length)>0' <<<"$protection" >/dev/null 2>&1 && checks_required=true
    elif [[ $protection_rc == 0 || $protection != *404* ]]; then rules_ok=false; fi
  fi
fi
if [[ $rules_ok == true ]]; then pass branch_rules; else fail branch_rules branch_rules_unreadable; fi
if [[ $approval == true ]]; then fail human_approval human_approval_required; else pass human_approval; fi
if [[ $queue == true ]]; then fail merge_queue merge_queue_required; else pass merge_queue; fi
state=''
if [[ -n ${CLAUDE_ISSUE_CI_WORKFLOW:-} ]]; then state="$(ci_workflow_state </dev/null 2>/dev/null)"; fi
if [[ -n ${CLAUDE_ISSUE_CI_CHECK:-} && -n ${CLAUDE_ISSUE_CI_WORKFLOW:-} && -z $state ]]; then fail ci_workflow ci_workflow_unreadable
else pass ci_workflow; fi
# Under the branch policy issue PRs into the integration branch start no CI.
if [[ -n ${CLAUDE_ISSUE_CI_CHECK:-} || $state == disabled_manually || $checks_required == true ]] || branch_policy_active </dev/null; then
  pass ci_check
else fail ci_check ci_check_unconfigured; fi
strategy="$(merge_strategy_method "$repo" "$base" </dev/null 2>/dev/null)"; rc=$?
if [[ $rc == 0 && $strategy =~ ^(merge|squash|rebase)$ ]]; then merge_strategy=$strategy; pass merge_strategy
else fail merge_strategy merge_strategy_ambiguous; fi
emit
