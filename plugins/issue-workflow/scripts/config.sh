#!/usr/bin/env bash
# Shared configuration contract of the issue-workflow plugin. Sourced by the
# scripts and hooks that depend on a project's tech stack. The plugin has no
# built-in stack profile: every value below is written per project by
# `/issue-workflow:setup` into `.claude/settings.json` -> "env" and reaches the
# scripts through the session environment. A missing value is an error (exit
# 64 with a pointer to the setup skill), never a guess.
#
#   source "${CLAUDE_PLUGIN_ROOT}/scripts/config.sh"
#   require_config CLAUDE_ISSUE_SIGNAL_PATTERN CLAUDE_ISSUE_SOURCE_EXT
#
# Required keys (all written by setup):
#   CLAUDE_ISSUE_VERIFY_CMD          complete verification command of the project
#   CLAUDE_ISSUE_BUILD_PATTERN       ERE of build/test commands that must run through run-quiet.sh
#   CLAUDE_ISSUE_SIGNAL_PATTERN      ERE of log lines run-quiet.sh surfaces from build output
#   CLAUDE_ISSUE_SOURCE_EXT          space-separated source file extensions (without dot)
#   CLAUDE_ISSUE_SOURCE_ROOTS        space-separated directories that hold source, docs, scripts
#   CLAUDE_ISSUE_IGNORE_DIRS         space-separated build-output directories agents never read
#   CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX example of a focused test command of the project
#
# Optional keys (same "env" block, never required by require_config):
#   Capabilities are defined in capabilities.json.
#   CLAUDE_ISSUE_BUILD_CMD           optional, resolved by scripts/capabilities.sh, unset = fallback of capabilities.json
#   CLAUDE_ISSUE_LINT_CMD            optional, resolved by scripts/capabilities.sh, unset = fallback of capabilities.json
#   CLAUDE_ISSUE_FORMAT_CMD          optional, resolved by scripts/capabilities.sh, unset = fallback of capabilities.json
#   CLAUDE_ISSUE_TEST_ROOTS          optional, resolved by scripts/capabilities.sh, unset = fallback of capabilities.json
#   CLAUDE_ISSUE_DEPENDENCY_GRAPH_CMD optional, resolved by scripts/capabilities.sh, unset = fallback of capabilities.json
#   CLAUDE_ISSUE_CHANGED_COMPONENTS_CMD optional, resolved by scripts/capabilities.sh, unset = fallback of capabilities.json
#   CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER optional focused-test adapter id, resolved via capabilities.json
#   CLAUDE_ISSUE_FOCUSED_TEST_RUNNER  optional runner argv prefix, resolved via capabilities.json
#   CLAUDE_ISSUE_FOCUSED_TEST_TIMEOUT optional focused-test timeout, resolved via capabilities.json
#   CLAUDE_ISSUE_VERIFY_PARALLEL_CMD parallel variant of the complete gate; blocked for
#                                    implementer/fixer like CLAUDE_ISSUE_VERIFY_CMD
#                                    (scripts/hooks/deny-full-gate.sh); empty = not configured.
#                                    Explicit opt-in, never guessed: in local full-gate mode the
#                                    verifier runs it instead of CLAUDE_ISSUE_VERIFY_CMD; unset or
#                                    empty falls back to the serial gate (full_gate_command)
#   CLAUDE_ISSUE_ID_PREFIX          domain-ID prefix of new issues (github-issue-creator), default ISSUE
#   CLAUDE_ISSUE_DEV_SERVER_CMD      dev server for browser checks (scripts/dev-server.sh)
#   CLAUDE_ISSUE_DEV_SERVER_URL      URL that answers once that server is up
#   CLAUDE_ISSUE_VERIFIER_BASH_ALLOW `;`-separated command prefixes the verifier runs unasked
#   CLAUDE_ISSUE_CI_CHECK            exact name of the required CI check AUTO waits for
#                                    (atomic-pr.sh wait-ci); no default, never guessed;
#                                    unset = remote CI is no authoritative gate, wait-ci does not wait.
#                                    Also selects the full-gate mode (full_gate_mode): configured =
#                                    the complete repository gate runs once as this PR-CI check and
#                                    the verifier skips it (READY_FOR_CI), unless the
#                                    CLAUDE_ISSUE_CI_WORKFLOW workflow is disabled (disabled_manually),
#                                    when the mode is local; unset = the verifier keeps
#                                    running CLAUDE_ISSUE_VERIFY_CMD locally
#   CLAUDE_ISSUE_CI_WORKFLOW         workflow file name or id of the CI workflow (e.g. ci.yml);
#                                    unset = no workflow fallback
#   CLAUDE_ISSUE_CI_TIMEOUT_SECONDS  positive integer, max seconds wait-ci waits, default 1800
#   CLAUDE_ISSUE_CI_POLL_SECONDS     positive integer, seconds between wait-ci polls, default 30
#   CLAUDE_ISSUE_INVENTORY_MAX_PATHS positive integer, most entries of the path index of the
#                                    repository inventory (scripts/repo-inventory.sh), default
#                                    1500; more paths set TRUNCATED: yes; a non-positive or
#                                    non-integer value exits 64; part of the inventory fingerprint
#   Route knobs of `work-packages.sh route` (single fast path vs work-package planner;
#   a non-positive integer or a malformed RISK_PATHS entry exits 2 and stops the run):
#   CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES       positive integer, most changed files (FILES), default 5
#   CLAUDE_ISSUE_SINGLE_MODE_MAX_COMPONENTS  positive integer, most distinct components, default 1
#   CLAUDE_ISSUE_SINGLE_MODE_COMPONENT_DEPTH positive integer, leading directory segments that
#                                            form a path's component (root file = .), default 2
#   CLAUDE_ISSUE_SINGLE_MODE_MAX_STEP_GROUPS positive integer, most groups of steps linked by a
#                                            common path, default 3
#   CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS      `;`-separated <category>=<glob> entries, category
#                                            ci|migration|security|dependency|contract|workflow,
#                                            case-insensitive glob, * crosses /; unset or empty =
#                                            built-in defaults, a set value replaces them entirely
#   CLAUDE_ISSUE_EVIDENCE_REUSE              on|off, default on; any other value disables reuse
#   CLAUDE_ISSUE_GATE_DEDUP                  on|off, default off; only exactly `on` enables gate
#                                            deduplication of an already-proven full gate
#                                            (gate-dedup.sh prove); any other value fails closed
#                                            with reason `disabled`; rollback = unset or off
#   CLAUDE_ISSUE_GATE_ORDER                  legacy|lpt, default legacy (feature flag off): start
#                                            order of parallel-gate.sh's parallel group; lpt =
#                                            longest profile duration first (gate-order.sh); any
#                                            other value falls back to legacy, reason invalid_order;
#                                            --order overrides it; rollback = unset or legacy
#   CLAUDE_ISSUE_GATE_PROFILE                duration profile (iw.gate-profile v1, gate-order.sh
#                                            build) read under lpt; --profile overrides it; unset,
#                                            missing, stale or invalid = legacy with the reason
#   CLAUDE_ISSUE_GATE_PROFILE_MAX_AGE_DAYS   maximum profile age in days, default 14 (gate-order.sh)
#   CLAUDE_ISSUE_GATE_MAX_JOBS               positive integer cap of parallel-gate.sh workers;
#                                            unset or empty = 2 x CPU count (min 2); a larger
#                                            --jobs is clamped to it; invalid = exit 64
#   CLAUDE_ISSUE_VERIFY_TASK_PARALLEL        on|off, default on; any other value disables parallel
#                                            verification tasks (fail closed to serial)
#   CLAUDE_ISSUE_VERIFY_TASK_JOBS            positive integer upper bound of concurrent verification
#                                            tasks, default 4; 1 = serial; invalid = usage error, never unbounded
#   CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST       on|off, default off; only exactly 'on' enables fail-fast
#                                            of verification tasks; any other value fails closed to off
#                                            (today's behaviour); rollback = unset or off
#   CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE on|off, default off; only exactly 'on' enables
#                                            shared evidence for identical read-only verification tasks
#   CLAUDE_ISSUE_VERIFY_TASK_PLATFORM        native (default) | wsl | require-wsl;
#                                            rollback = unset or native
#   CLAUDE_ISSUE_TEST_INVENTORY              repository-relative path of the test inventory JSON;
#                                            empty or unset = selection unavailable
#   CLAUDE_ISSUE_SELECTIVE_MODE              off = no selection (pre-#208 behaviour);
#                                            shadow = report-only default; active = selected
#                                            SEL- tasks replace blanket regression tests (#209).
#                                            Switch back to shadow/off to roll back.
#   CLAUDE_ISSUE_CORE_GATE_MODE              opt-in core gate mode: off (default) | shadow | active;
#                                            any other value reads as off; joins config_fingerprint only when set
#   CLAUDE_ISSUE_CORE_GATE_MANIFEST          repository-relative core gate manifest JSON
#                                            (used by scripts/core-gate.sh); joins config_fingerprint only when set
#   CLAUDE_ISSUE_IMPACT_SHARED_PATHS         space-separated repository paths/prefixes added to
#                                            CLAUDE.md .claude/settings.json .github
#   CLAUDE_ISSUE_IMPACT_UI_PATHS             space-separated shared UI paths/prefixes, default empty
#   CLAUDE_ISSUE_RISK_PATHS                  optional `;`-separated ci|runner|security=<glob>
#                                            entries added to built-in risk paths; malformed entries
#                                            fail closed. config_fingerprint binds gate evidence to
#                                            these settings and repository dependency files.
#   Branch-aware merge policy (#286; opt-in, unset = legacy behaviour unchanged):
#   CLAUDE_ISSUE_INTEGRATION_BRANCH          integration branch issue PRs target (e.g. develop);
#                                            non-empty = branch policy active (branch_policy_active):
#                                            issue PRs merge on local selective/acceptance evidence,
#                                            start no remote CI and full_gate_mode is `local`;
#                                            CLAUDE_ISSUE_BASE_BRANCH set to another value = base_conflict
#   CLAUDE_ISSUE_RELEASE_BRANCH              release branch (e.g. master); required when the policy is
#                                            active; never inferred from the default branch; unset or
#                                            equal to the integration branch = wrong_base /
#                                            release_unconfigured (fail closed); only the integration
#                                            branch may merge into it
#   CLAUDE_ISSUE_RELEASE_CI_CHECK            exact name of the required release check (e.g. required)
#                                            that must be green on the release PR head; no default,
#                                            never guessed; unset = a release merge is never allowed
#   CLAUDE_ISSUE_SYNC_BRANCHES               optional space-separated branch names to fast-forward
#                                            after a merge; unset = nothing changes
#   CLAUDE_ISSUE_STALL_BUDGET_SECONDS        positive integer, AUTO seconds without material progress
#                                            before role-recovery.sh check stalls an attempt, default
#                                            1800 (scripts/material-progress.sh)
#   CLAUDE_ISSUE_STALL_BUDGET_SECONDS_<ROLE> the same for one role, overrides the key above; <ROLE>
#                                            in uppercase, `-` becomes `_`. parallel-gate.sh emits
#                                            live runner events during its run (material progress);
#                                            a project gate outside parallel-gate.sh emits nothing
#                                            during its run, so a long one needs a budget for the
#                                            role running it
#   Runner live events (#332; scripts/runner-events.sh):
#   CLAUDE_ISSUE_RUNNER_EVENTS               `on` | `off`, default on; `off` = the runner emits no
#                                            live events
#   CLAUDE_ISSUE_RUNNER_EVENTS_DIR           directory the runner writes its live event files to
#   CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID        run id of the parent run, links nested runner events
#                                            to the run that started them
#   CLAUDE_ISSUE_RUNNER_FAKE_CLOCK           tests only: fixed clock for deterministic event
#                                            timestamps; never set it outside tests

ISSUE_WORKFLOW_CONFIG_KEYS=(
  CLAUDE_ISSUE_VERIFY_CMD
  CLAUDE_ISSUE_BUILD_PATTERN
  CLAUDE_ISSUE_SIGNAL_PATTERN
  CLAUDE_ISSUE_SOURCE_EXT
  CLAUDE_ISSUE_SOURCE_ROOTS
  CLAUDE_ISSUE_IGNORE_DIRS
  CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX
)

# load_settings_env : fill unset CLAUDE_ISSUE_* keys from the project's
# .claude/settings.json ("env" block), which is where /issue-workflow:setup
# writes them. A Claude Code session exports them itself, but a hook or a
# script started by another runtime (a Herdr agent of any kind) has no such
# session, so without this fallback every gate would refuse to run there.
# The environment always wins: only a key that is unset or empty is read.
# jq-free on purpose — the hooks must not depend on it — and never evaluated:
# grep/sed only, one "KEY": "value" pair per match, \" \\ \n \t unescaped.
# A missing or unreadable file is silent; require_config still fails closed.
load_settings_env() {
  local top var needed=false
  for var in "$@"; do
    [[ -n "${!var:-}" ]] || { needed=true; break; }
  done
  [[ "$needed" == true ]] || return 0
  top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
  [[ -n "$top" ]] || return 0
  load_settings_file "$top/.claude/settings.json" "$@"
}

# load_settings_file <settings-file> VAR... : the file-reading part of
# load_settings_env, for a caller that knows the file and must run no git.
# Same rules: the environment wins, jq-free, a missing file is silent.
load_settings_file() {
  local settings="$1" var value
  shift
  [[ -r "$settings" ]] || return 0
  for var in "$@"; do
    [[ -z "${!var:-}" ]] || continue
    value="$(grep -oE "\"$var\"[[:space:]]*:[[:space:]]*\"([^\"\\\\]|\\\\.)*\"" "$settings" 2>/dev/null | tail -n 1 || true)"
    [[ -n "$value" ]] || continue
    value="${value#*:}"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value#\"}"
    value="${value%\"}"
    value="$(printf '%s' "$value" | sed -e 's/\\n/\n/g' -e 's/\\t/\t/g' -e 's/\\"/"/g' -e 's/\\\\/\\/g')"
    [[ -n "$value" ]] || continue
    export "$var=$value"
  done
}

# require_config VAR... : exit 64 when any named variable is unset or empty.
# Unset keys are looked up once in the project's settings file first.
require_config() {
  local var missing=()
  load_settings_env "$@"
  for var in "$@"; do
    [[ -n "${!var:-}" ]] || missing+=("$var")
  done
  if [[ "${#missing[@]}" -gt 0 ]]; then
    echo "issue-workflow is not configured for this project (missing ${missing[*]}); run /issue-workflow:setup and restart the session" >&2
    exit 64
  fi
}

# require_all_config : exit 64 unless every key of the contract is set.
require_all_config() {
  require_config "${ISSUE_WORKFLOW_CONFIG_KEYS[@]}"
}

# ci_workflow_state : print the configured workflow's state when readable.
# Unset or empty CLAUDE_ISSUE_CI_WORKFLOW makes no gh call; errors and empty
# responses are silent failures.
ci_workflow_state() {
  local workflow state repo
  load_settings_env CLAUDE_ISSUE_CI_WORKFLOW || true
  workflow="${CLAUDE_ISSUE_CI_WORKFLOW:-}"
  [[ -n "$workflow" ]] || return 1
  repo="${CLAUDE_ISSUE_REPO:-}"
  [[ -n "$repo" ]] || repo='{owner}/{repo}'
  state="$(gh api "repos/$repo/actions/workflows/$workflow" --jq .state 2>/dev/null)" || return 1
  [[ -n "$state" ]] || return 1
  printf '%s\n' "$state"
}

# full_gate_mode : print `local` when the CI check is unset or empty, when
# its configured workflow is disabled_manually, or while the branch policy is
# active (issue PRs into the integration branch never use CI); otherwise
# print `ci`. Never fails, and does not look up a workflow without a
# configured check.
full_gate_mode() {
  local state
  load_settings_env CLAUDE_ISSUE_CI_CHECK || true
  if branch_policy_active; then
    echo local
  elif [[ -n "${CLAUDE_ISSUE_CI_CHECK:-}" ]]; then
    state="$(ci_workflow_state || true)"
    if [[ "$state" == disabled_manually ]]; then
      echo local
    else
      echo ci
    fi
  else
    echo local
  fi
  return 0
}

# full_gate_command : print the complete gate command to run locally. The
# optional CLAUDE_ISSUE_VERIFY_PARALLEL_CMD wins when it is set and non-empty;
# otherwise the serial CLAUDE_ISSUE_VERIFY_CMD is the fallback. Both are read
# through load_settings_env. Returns 1 (printing nothing) when both are empty.
full_gate_command() {
  load_settings_env CLAUDE_ISSUE_VERIFY_PARALLEL_CMD CLAUDE_ISSUE_VERIFY_CMD || true
  if [[ -n "${CLAUDE_ISSUE_VERIFY_PARALLEL_CMD:-}" ]]; then
    printf '%s\n' "$CLAUDE_ISSUE_VERIFY_PARALLEL_CMD"
  elif [[ -n "${CLAUDE_ISSUE_VERIFY_CMD:-}" ]]; then
    printf '%s\n' "$CLAUDE_ISSUE_VERIFY_CMD"
  else
    return 1
  fi
}

# branch_policy_active : 0 when CLAUDE_ISSUE_INTEGRATION_BRANCH is non-empty.
branch_policy_active() {
  load_settings_env CLAUDE_ISSUE_INTEGRATION_BRANCH || true
  [[ -n "${CLAUDE_ISSUE_INTEGRATION_BRANCH:-}" ]]
}

# effective_base_branch : print the base branch issue PRs target. Active
# policy = the integration branch; otherwise CLAUDE_ISSUE_BASE_BRANCH; empty
# output = the caller falls back to the default branch. Returns 2
# (base_conflict, fail closed) when the policy is active and
# CLAUDE_ISSUE_BASE_BRANCH names a different branch.
effective_base_branch() {
  load_settings_env CLAUDE_ISSUE_INTEGRATION_BRANCH CLAUDE_ISSUE_BASE_BRANCH || true
  if branch_policy_active; then
    if [[ -n "${CLAUDE_ISSUE_BASE_BRANCH:-}" && "$CLAUDE_ISSUE_BASE_BRANCH" != "$CLAUDE_ISSUE_INTEGRATION_BRANCH" ]]; then
      echo "base_conflict: CLAUDE_ISSUE_BASE_BRANCH=$CLAUDE_ISSUE_BASE_BRANCH differs from CLAUDE_ISSUE_INTEGRATION_BRANCH=$CLAUDE_ISSUE_INTEGRATION_BRANCH" >&2
      return 2
    fi
    printf '%s\n' "$CLAUDE_ISSUE_INTEGRATION_BRANCH"
  else
    printf '%s\n' "${CLAUDE_ISSUE_BASE_BRANCH:-}"
  fi
}

# release_branch_name : print CLAUDE_ISSUE_RELEASE_BRANCH (environment, else
# .claude/settings.json "env"); empty when unset. Never inferred from the
# repository default branch (no gh call): an unset release branch makes
# branch_target return wrong_base and release-pr.sh release_unconfigured.
release_branch_name() {
  load_settings_env CLAUDE_ISSUE_RELEASE_BRANCH || true
  printf '%s\n' "${CLAUDE_ISSUE_RELEASE_BRANCH:-}"
}

# sync_branches [<repo-root>] : print CLAUDE_ISSUE_SYNC_BRANCHES as is, or
# nothing when it is unset. Runs no git, which is why it does not go through
# load_settings_env: without a root only the environment counts.
sync_branches() {
  if [[ -n "${1:-}" ]]; then
    load_settings_file "$1/.claude/settings.json" CLAUDE_ISSUE_SYNC_BRANCHES
  fi
  if [[ -n "${CLAUDE_ISSUE_SYNC_BRANCHES:-}" ]]; then
    printf '%s\n' "$CLAUDE_ISSUE_SYNC_BRANCHES"
  fi
}

# branch_target <base> [<head-ref>] : print legacy | integration | release |
# wrong_base. Inactive policy = legacy. Active policy: base = integration
# branch -> integration; base = release branch with head = integration branch
# -> release; a release base with any other (or no) head, any other base, an
# unresolvable release branch or integration == release -> wrong_base.
branch_target() {
  local base="${1:-}" head="${2:-}" integration release
  if ! branch_policy_active; then
    echo legacy
    return 0
  fi
  integration="$CLAUDE_ISSUE_INTEGRATION_BRANCH"
  release="$(release_branch_name)"
  if [[ -z "$base" || -z "$release" || "$integration" == "$release" ]]; then
    echo wrong_base
  elif [[ "$base" == "$integration" ]]; then
    echo integration
  elif [[ "$base" == "$release" && "$head" == "$integration" ]]; then
    echo release
  else
    echo wrong_base
  fi
  return 0
}

# Only an explicit "on" or an unset value permits evidence reuse.
evidence_reuse_enabled() {
  load_settings_env CLAUDE_ISSUE_EVIDENCE_REUSE || true
  [[ "${CLAUDE_ISSUE_EVIDENCE_REUSE-on}" == on ]]
}

# Only an explicit "on" enables gate deduplication; unset, off or any other value disables it.
gate_dedup_enabled() {
  load_settings_env CLAUDE_ISSUE_GATE_DEDUP || true
  [[ "${CLAUDE_ISSUE_GATE_DEDUP:-off}" == on ]]
}

# Only "on" or an unset or empty value permits parallel verification tasks.
verify_task_parallel_enabled() {
  load_settings_env CLAUDE_ISSUE_VERIFY_TASK_PARALLEL || true
  [[ "${CLAUDE_ISSUE_VERIFY_TASK_PARALLEL:-on}" == on ]]
}

# Print the positive upper bound of concurrent verification tasks.
verify_task_jobs() {
  local value
  load_settings_env CLAUDE_ISSUE_VERIFY_TASK_JOBS || true
  value="${CLAUDE_ISSUE_VERIFY_TASK_JOBS:-4}"
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || return 1
  printf '%s\n' "$value"
}

# Only an explicit "on" enables fail-fast of verification tasks; unset, off or any other value disables it.
verify_task_fail_fast_enabled() {
  load_settings_env CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST || true
  [[ "${CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST:-off}" == on ]]
}

verify_task_shared_evidence_enabled() {
  load_settings_env CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE || true
  [[ "${CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE:-off}" == on ]]
}

verify_task_platform() {
  load_settings_env CLAUDE_ISSUE_VERIFY_TASK_PLATFORM || true
  case "${CLAUDE_ISSUE_VERIFY_TASK_PLATFORM:-}" in
    wsl|require-wsl) printf '%s\n' "$CLAUDE_ISSUE_VERIFY_TASK_PLATFORM" ;;
    *) printf 'native\n' ;;
  esac
}

impact_shared_paths() {
  load_settings_env CLAUDE_ISSUE_IMPACT_SHARED_PATHS || true
  printf '%s\n' "${CLAUDE_ISSUE_IMPACT_SHARED_PATHS:-} CLAUDE.md .claude/settings.json .github"
}

impact_ui_paths() {
  load_settings_env CLAUDE_ISSUE_IMPACT_UI_PATHS || true
  printf '%s\n' "${CLAUDE_ISSUE_IMPACT_UI_PATHS:-}"
}

test_inventory_path() {
  load_settings_env CLAUDE_ISSUE_TEST_INVENTORY || true
  printf '%s\n' "${CLAUDE_ISSUE_TEST_INVENTORY:-}"
}

core_gate_manifest() {
  load_settings_env CLAUDE_ISSUE_CORE_GATE_MANIFEST || true
  printf '%s\n' "${CLAUDE_ISSUE_CORE_GATE_MANIFEST:-}"
}

selective_mode() {
  load_settings_env CLAUDE_ISSUE_SELECTIVE_MODE || true
  case "${CLAUDE_ISSUE_SELECTIVE_MODE:-}" in
    off|shadow|active) printf '%s\n' "$CLAUDE_ISSUE_SELECTIVE_MODE" ;;
    *) printf 'shadow\n' ;;
  esac
}

core_gate_mode() {
  load_settings_env CLAUDE_ISSUE_CORE_GATE_MODE || true
  case "${CLAUDE_ISSUE_CORE_GATE_MODE:-}" in
    off|shadow|active) printf '%s\n' "$CLAUDE_ISSUE_CORE_GATE_MODE" ;;
    *) printf 'off\n' ;;
  esac
}

# Hash the effective gate settings and current worktree dependency inputs.
config_fingerprint() (
  local top key path blob inventory base manifest_file name
  local -a manifest_names=()
  local -a keys=(
    CLAUDE_ISSUE_VERIFY_CMD CLAUDE_ISSUE_VERIFY_PARALLEL_CMD
    CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX CLAUDE_ISSUE_CI_CHECK
    CLAUDE_ISSUE_CI_WORKFLOW CLAUDE_ISSUE_TEST_INVENTORY CLAUDE_ISSUE_SELECTIVE_MODE
    CLAUDE_ISSUE_IMPACT_SHARED_PATHS CLAUDE_ISSUE_IMPACT_UI_PATHS
    CLAUDE_ISSUE_RISK_PATHS CLAUDE_ISSUE_EVIDENCE_REUSE
    CLAUDE_ISSUE_VERIFY_TASK_PARALLEL CLAUDE_ISSUE_VERIFY_TASK_JOBS
    CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE
    CLAUDE_ISSUE_FOCUSED_TEST_ADAPTER CLAUDE_ISSUE_FOCUSED_TEST_RUNNER
    CLAUDE_ISSUE_FOCUSED_TEST_TIMEOUT
  )
  manifest_file="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/dependency-manifests.txt" || return 1
  [[ -f "$manifest_file" && -r "$manifest_file" ]] || return 1
  while IFS= read -r name || [[ -n "$name" ]]; do
    name="${name%$'\r'}"
    [[ -z "$name" || "$name" == \#* ]] && continue
    manifest_names+=("$name")
  done < "$manifest_file"
  [[ "$(git rev-parse --is-inside-work-tree 2>/dev/null)" == true ]] || return 1
  top="$(git rev-parse --show-toplevel 2>/dev/null)" || return 1
  cd -- "$top" || return 1
  load_settings_env "${keys[@]}" CLAUDE_ISSUE_INTEGRATION_BRANCH CLAUDE_ISSUE_RELEASE_BRANCH CLAUDE_ISSUE_RELEASE_CI_CHECK CLAUDE_ISSUE_GATE_DEDUP CLAUDE_ISSUE_CORE_GATE_MODE CLAUDE_ISSUE_CORE_GATE_MANIFEST CLAUDE_ISSUE_VERIFY_TASK_PLATFORM || return 1
  # Branch-policy, gate-dedup, core-gate and verification-platform keys join
  # the fingerprint only when set, so legacy fingerprints stay byte-for-byte unchanged.
  for key in CLAUDE_ISSUE_INTEGRATION_BRANCH CLAUDE_ISSUE_RELEASE_BRANCH CLAUDE_ISSUE_RELEASE_CI_CHECK CLAUDE_ISSUE_GATE_DEDUP; do
    [[ -z "${!key:-}" ]] || keys+=("$key")
  done
  for key in CLAUDE_ISSUE_CORE_GATE_MODE CLAUDE_ISSUE_CORE_GATE_MANIFEST CLAUDE_ISSUE_VERIFY_TASK_PLATFORM; do
    [[ -z "${!key:-}" ]] || keys+=("$key")
  done
  inventory="${CLAUDE_ISSUE_TEST_INVENTORY:-}"
  local scratch canonical
  scratch="$(mktemp -d)" || return 1
  canonical="$scratch/canonical"
  trap 'rm -rf -- "$scratch"' EXIT
  for key in "${keys[@]}"; do
    printf '%s=%s\n' "$key" "${!key:-}" >> "$canonical" || return 1
  done
  local -a paths=(CLAUDE.md .claude/settings.json)
  [[ -z "$inventory" ]] || paths+=("$inventory")
  [[ -z "${CLAUDE_ISSUE_CORE_GATE_MANIFEST:-}" ]] || paths+=("$CLAUDE_ISSUE_CORE_GATE_MANIFEST")
  git ls-files -co --exclude-standard -z > "$scratch/list" || return 1
  LC_ALL=C sort -z "$scratch/list" > "$scratch/sorted" || return 1
  while IFS= read -r -d '' path; do
    [[ "$path" == .claude/worktrees/* ]] && continue
    base="${path##*/}"
    for name in "${manifest_names[@]}"; do
      if [[ "$base" == "$name" ]]; then
        paths+=("$path")
        break
      fi
    done
  done < "$scratch/sorted"
  for path in "${paths[@]}"; do
    blob=absent
    if [[ -e "$path" ]]; then
      blob="$(git hash-object -- "$path" 2>/dev/null)" || return 1
      [[ "$blob" =~ ^[0-9a-f]{40}$ ]] || return 1
    fi
    printf 'file %s %s\n' "$path" "$blob" >> "$canonical" || return 1
  done
  git hash-object --stdin < "$canonical" || return 1
)

risk_paths() {
  local configured entry category glob
  local -a extra=()
  load_settings_env CLAUDE_ISSUE_RISK_PATHS || return 1
  configured="${CLAUDE_ISSUE_RISK_PATHS:-}"
  if [[ -n "$configured" ]]; then
    IFS=';' read -r -a extra <<< "$configured"
    [[ "$configured" != *';' ]] || return 1
    for entry in "${extra[@]}"; do
      [[ "$entry" == *=* ]] || return 1
      category="${entry%%=*}"; glob="${entry#*=}"
      [[ "$category" == ci || "$category" == runner || "$category" == security ]] || return 1
      [[ -n "$glob" ]] || return 1
    done
  fi
  printf '%s\n' \
    'ci=.github/*' 'ci=.gitlab-ci.yml' 'ci=.circleci/*' 'ci=Jenkinsfile' 'ci=azure-pipelines.yml' \
    'runner=*/scripts/run-quiet.sh' 'runner=*/scripts/parallel-gate.sh' 'runner=*/scripts/wsl-gate.sh'\
    'runner=*/scripts/verify-tasks.sh' 'runner=*/scripts/selective-tasks.sh' \
    'runner=*/scripts/change-impact.sh' 'runner=*/scripts/test-inventory.sh' \
    'runner=*/scripts/full-gate-policy.sh' 'runner=*/scripts/evidence-impact.sh' \
    'runner=*/scripts/core-gate.sh' \
    'runner=*/scripts/config.sh' 'runner=*/tests/lib/*' \
    'security=*/hooks/*' 'security=*/permissions.sh' 'security=*/permissions.md' \
    'security=*/safeguards.md' 'security=.claude/settings.json' \
    'security=*/codex-auth.sh' 'security=SECURITY.md'
  ((${#extra[@]} == 0)) || printf '%s\n' "${extra[@]}"
}
