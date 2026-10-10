#!/usr/bin/env bash
# Logical workflow roles of the issue-workflow plugin: the stable, provider-
# neutral identity of every agent role of the workflow. A role says WHICH work
# is to be done, never by which provider, model or execution mode. The plugin
# therefore contains no mapping from a role to an agent kind, a provider, a
# model or a background/foreground mode: resolving a role to a runtime is
# Herdr's job, done by the Herdr plugin `issue-workflow.profiles` and its
# owner-maintained profiles.ini (see `roles.sh profiles` below and
# `herdr.sh profile resolve <role>`). There is no environment knob and no
# default: an unresolvable role stops the workflow.
#
# Sourced like scripts/config.sh:
#   source "${CLAUDE_PLUGIN_ROOT}/scripts/roles.sh"
#   require_role "$role"        # exit 64 with the known roles when unknown
#   if is_role "$candidate"; then ...; fi
#
# Run like scripts/stack-proposals.sh:
#   roles.sh list               prints the role ids, one per line, in order
#   roles.sh check <role>       exit 0 when the role is known, 64 otherwise
#   roles.sh contract <role>    prints the path of the portable role contract
#   roles.sh gates <role>       prints the gate ids the role needs enforced
#   roles.sh status-key <role>  prints the key of the role's final report status
#                               line (e.g. IMPLEMENTATION_STATUS), the key
#                               herdr-agent.sh wait checks before `settled`
#   roles.sh render <role>      prints the Claude adapter file of the role
#   roles.sh sync [<role>...]   writes the rendered adapter files under agents/
#   roles.sh check-sync         exit 1 listing adapters that drifted
#   roles.sh profiles           resolves every role through Herdr and prints
#                               {"ok","profiles":{<role>:{kind,model,mode,gates,
#                               commit,fallback,delegate}|{error:{code,message}}}}
#                               — the preflight of the develop-issue skill
#                               (exit 0, 3 when a role has no profile, 4 when
#                               the configuration is invalid, 64 when the Herdr
#                               profile capability is missing)
#   roles.sh codex-required     prints {"required":true|false,"roles":[...]}:
#                               the roles whose profile, or whose fallback
#                               profile, has kind codex or a delegate_agent
#                               starting with `codex:` (ISSUE-025) — whether
#                               the develop-issue preflight must run
#                               codex-auth.sh ensure (exit 0; the non-zero
#                               exits of `profiles` pass through unchanged)
#
# A role id is independent of any issue number, work-package id, Herdr agent
# name (iw<issue>-<ctx>), pane or execution context: the same role runs in many
# contexts, and one context runs exactly one role at a time.
#
# Two files describe a role, and only one of them is portable:
#   roles/<role>.md   the contract: purpose, inputs, writes, gates, report
#                     protocol and rules. No frontmatter, no runtime metadata,
#                     no provider or model name. Any runtime can deliver it.
#   agents/<role>.md  the Claude Code adapter: hand-maintained frontmatter
#                     (model, tools, maxTurns, permissionMode, hooks) plus a
#                     body that is byte-identical to the contract. `sync`
#                     regenerates the body, `check-sync` proves it never drifts.
# The gates of a role are the mechanical checkers its contract relies on
# (scripts/hooks/*.sh). They are the adapter's job to install; a runtime that
# cannot enforce them must refuse the role instead of running it unguarded.
#
# Exit codes: 0; 1 drift (check-sync); 64 usage error or unknown role.

# The canonical set, in workflow order. It is deliberately not derived from
# agents/*.md: that directory is the Claude Code adapter of these roles today,
# not their definition.
ISSUE_WORKFLOW_ROLES=(
  issue-selector
  issue-planner
  work-package-planner
  issue-implementer
  implementation-merger
  acceptance-verifier
  implementation-fixer
  issue-close
)

# is_role <candidate> : 0 when the candidate is one of the known role ids.
is_role() {
  local role candidate="${1:-}"
  [[ -n "$candidate" ]] || return 1
  for role in "${ISSUE_WORKFLOW_ROLES[@]}"; do
    [[ "$role" == "$candidate" ]] && return 0
  done
  return 1
}

# require_role <candidate> : exit 64 unless the candidate is a known role id.
require_role() {
  local candidate="${1:-}"
  is_role "$candidate" && return 0
  echo "issue-workflow: unknown role '${candidate}'; known workflow roles: ${ISSUE_WORKFLOW_ROLES[*]}" >&2
  exit 64
}

# The mechanical gates a role needs enforced, space-separated and in the order
# they are registered. A role that is not listed here needs none. The ids name
# scripts/hooks/require-run-quiet.sh, require-bounded-inspection.sh,
# restrict-plan-write.sh and deny-full-gate.sh (no-full-gate: only the
# acceptance-verifier runs the complete verification gate, so it carries no
# entry here); every one of them is a standalone checker
# (`--command '<cmd>'`, `--path '<file>'`) as well as a Claude PreToolUse hook.
ISSUE_WORKFLOW_ROLE_GATES_issue_planner="run-quiet bounded-inspection plan-write"
ISSUE_WORKFLOW_ROLE_GATES_issue_implementer="run-quiet no-full-gate"
ISSUE_WORKFLOW_ROLE_GATES_implementation_fixer="no-full-gate"

# role_gates <role> : prints the gate ids of the role, space-separated (empty
# when the role needs none). The caller has validated the role.
role_gates() {
  local var="ISSUE_WORKFLOW_ROLE_GATES_${1//-/_}"
  printf '%s' "${!var:-}"
}

# The key of the final status line each role writes as the last line of its
# report (the same keys herdr-result.sh reads). herdr-agent.sh start stores it
# with the report path so that `wait` settles only on a final report status.
ISSUE_WORKFLOW_ROLE_STATUS_KEY_issue_selector="ISSUE_SELECTION"
ISSUE_WORKFLOW_ROLE_STATUS_KEY_issue_planner="PLAN_STATUS"
ISSUE_WORKFLOW_ROLE_STATUS_KEY_work_package_planner="WORK PACKAGES"
ISSUE_WORKFLOW_ROLE_STATUS_KEY_issue_implementer="IMPLEMENTATION_STATUS"
ISSUE_WORKFLOW_ROLE_STATUS_KEY_implementation_merger="MERGE_STATUS"
ISSUE_WORKFLOW_ROLE_STATUS_KEY_acceptance_verifier="VERIFICATION"
ISSUE_WORKFLOW_ROLE_STATUS_KEY_implementation_fixer="FIX_STATUS"
ISSUE_WORKFLOW_ROLE_STATUS_KEY_issue_close="ISSUE_CLOSE"

# role_status_key <role> : prints the report status key of the role (empty for
# an unknown role). The caller has validated the role.
role_status_key() {
  local var="ISSUE_WORKFLOW_ROLE_STATUS_KEY_${1//-/_}"
  printf '%s' "${!var:-}"
}

# roles_dir: the directory holding the portable contracts.
roles_dir() {
  printf '%s' "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/roles"
}

# role_contract <role> : prints the path of the portable contract file.
role_contract() {
  printf '%s/%s.md' "$(roles_dir)" "$1"
}

# role_adapter <role> : prints the path of the Claude Code adapter file.
role_adapter() {
  printf '%s/agents/%s.md' "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" "$1"
}

# role_render <role> : the adapter file as it must be on disk — the adapter's
# own frontmatter (up to and including the closing `---`), one blank line, then
# the contract verbatim. CR is stripped and exactly one trailing newline is
# emitted, so the rendering is byte-stable on every platform.
role_render() {
  local role="$1" contract adapter frontmatter
  contract="$(role_contract "$role")"
  adapter="$(role_adapter "$role")"
  [[ -f "$contract" ]] || { echo "issue-workflow: missing role contract $contract" >&2; exit 64; }
  [[ -f "$adapter" ]] || { echo "issue-workflow: missing role adapter $adapter" >&2; exit 64; }
  frontmatter="$(awk 'NR==1 && $0 != "---" { exit 1 } { print } NR>1 && $0 == "---" { exit }' "$adapter" | tr -d '\r')"
  [[ "$(printf '%s\n' "$frontmatter" | tail -n 1)" == "---" ]] \
    || { echo "issue-workflow: $adapter has no frontmatter delimited by '---'" >&2; exit 64; }
  # Frontmatter, one blank line, the contract; CR-free, trailing blank lines
  # dropped, exactly one trailing newline.
  printf '%s\n\n' "$frontmatter"
  tr -d '\r' <"$contract" | awk '
    { if (NF == 0) { blanks++; next }
      while (blanks > 0) { print ""; blanks-- }
      print }'
}

# roles_profiles: the preflight of the workflow. It asks Herdr — the only
# resolver of kind, model and mode — for the runtime of every role and reports
# them together, so a missing capability, an unknown role profile or an invalid
# configuration is seen before the first agent start instead of in the middle of
# a wave. This function decides nothing: it neither picks a runtime nor falls
# back to one.
roles_profiles() {
  local herdr_sh entries=() role reply rc worst=0 line
  herdr_sh="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/herdr.sh"
  jq --version >/dev/null 2>&1 || {
    echo "issue-workflow: jq is required by roles.sh profiles (it reads the Herdr profile answers)" >&2
    exit 64
  }
  for role in "${ISSUE_WORKFLOW_ROLES[@]}"; do
    set +e
    reply="$(bash "$herdr_sh" profile resolve "$role")"
    rc=$?
    set -e
    case "$rc" in
      0)
        line="$(printf '%s' "$reply" | jq -c '{kind: .kind, model: .model, mode: .mode, gates: .gates, commit: .commit, fallback: .fallback, delegate: .delegate}' | tr -d '\r')"
        ;;
      3 | 4)
        line="$(printf '%s' "$reply" | jq -c '{error: {code: (.error.code // "profile_error"), message: (.error.message // "")}}' | tr -d '\r')"
        [[ "$rc" -le "$worst" ]] || worst="$rc"
        ;;
      *)
        # 64 (the capability itself is missing) and every boundary failure are
        # global: herdr.sh has printed the diagnostic, and there is nothing to
        # report per role.
        exit "$rc"
        ;;
    esac
    entries+=("$(jq -cn --arg role "$role" --argjson value "$line" '{key: $role, value: $value}' | tr -d '\r')")
  done
  printf '%s\n' "${entries[@]}" \
    | jq -sc --argjson ok "$([[ $worst -eq 0 ]] && echo true || echo false)" '{ok: $ok, profiles: from_entries}' | tr -d '\r'
  [[ $worst -eq 0 ]] || exit "$worst"
}

# roles_codex_required: which roles need a Codex CLI logged in with ChatGPT
# (ISSUE-025). A role needs it when its resolved profile, or the fallback
# profile it names, runs on kind codex or delegates to a `codex:` subagent. The
# answer only decides whether the develop-issue preflight runs
# `codex-auth.sh ensure`; it starts nothing and never calls the codex binary.
roles_codex_required() {
  local herdr_sh profiles reply rc role pred roles=()
  herdr_sh="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/herdr.sh"
  pred='.kind == "codex" or ((.delegate.agent // "") | startswith("codex:"))'
  set +e
  profiles="$(roles_profiles)"
  rc=$?
  set -e
  if [[ $rc -ne 0 ]]; then
    [[ -z "$profiles" ]] || printf '%s\n' "$profiles"
    exit "$rc"
  fi
  for role in "${ISSUE_WORKFLOW_ROLES[@]}"; do
    if printf '%s' "$profiles" | jq -e --arg r "$role" ".profiles[\$r] | $pred" >/dev/null; then
      roles+=("$role")
      continue
    fi
    printf '%s' "$profiles" | jq -e --arg r "$role" '.profiles[$r].fallback != null' >/dev/null || continue
    set +e
    reply="$(bash "$herdr_sh" profile resolve "$role" --fallback)"
    rc=$?
    set -e
    if [[ $rc -ne 0 ]]; then
      [[ -z "$reply" ]] || printf '%s\n' "$reply"
      exit "$rc"
    fi
    if printf '%s' "$reply" | jq -e "$pred" >/dev/null; then
      roles+=("$role")
    fi
  done
  if [[ ${#roles[@]} -eq 0 ]]; then
    printf '%s\n' '{"required":false,"roles":[]}'
  else
    printf '%s\n' "${roles[@]}" | jq -Rsc 'split("\n") | map(select(length > 0)) | {required: true, roles: .}' | tr -d '\r'
  fi
}

# CLI, only when executed directly (sourcing must not consume the caller's $@).
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  set -u
  usage_line="usage: roles.sh list | check <role> | contract <role> | gates <role> | status-key <role> | render <role> | sync [<role>...] | check-sync | profiles | codex-required"
  case "${1:-}" in
    list)
      [[ $# -eq 1 ]] || { echo "$usage_line" >&2; exit 64; }
      printf '%s\n' "${ISSUE_WORKFLOW_ROLES[@]}"
      ;;
    check)
      [[ $# -eq 2 ]] || { echo "$usage_line" >&2; exit 64; }
      require_role "$2"
      ;;
    contract)
      [[ $# -eq 2 ]] || { echo "$usage_line" >&2; exit 64; }
      require_role "$2"
      role_contract "$2"
      printf '\n'
      ;;
    gates)
      [[ $# -eq 2 ]] || { echo "$usage_line" >&2; exit 64; }
      require_role "$2"
      gates="$(role_gates "$2")"
      [[ -z "$gates" ]] || printf '%s\n' $gates
      ;;
    status-key)
      [[ $# -eq 2 ]] || { echo "$usage_line" >&2; exit 64; }
      require_role "$2"
      role_status_key "$2"
      printf '\n'
      ;;
    render)
      [[ $# -eq 2 ]] || { echo "$usage_line" >&2; exit 64; }
      require_role "$2"
      role_render "$2"
      ;;
    sync)
      shift
      sync_roles=("$@")
      [[ ${#sync_roles[@]} -gt 0 ]] || sync_roles=("${ISSUE_WORKFLOW_ROLES[@]}")
      for sync_role in "${sync_roles[@]}"; do
        require_role "$sync_role"
        target="$(role_adapter "$sync_role")"
        role_render "$sync_role" >"$target.tmp"
        mv "$target.tmp" "$target"
        printf 'synced %s\n' "$target"
      done
      ;;
    profiles)
      [[ $# -eq 1 ]] || { echo "$usage_line" >&2; exit 64; }
      roles_profiles
      ;;
    codex-required)
      [[ $# -eq 1 ]] || { echo "$usage_line" >&2; exit 64; }
      roles_codex_required
      ;;
    check-sync)
      [[ $# -eq 1 ]] || { echo "$usage_line" >&2; exit 64; }
      drifted=()
      for sync_role in "${ISSUE_WORKFLOW_ROLES[@]}"; do
        target="$(role_adapter "$sync_role")"
        if [[ "$(role_render "$sync_role")" != "$(tr -d '\r' <"$target")" ]]; then
          drifted+=("$sync_role")
        fi
      done
      if [[ ${#drifted[@]} -gt 0 ]]; then
        echo "issue-workflow: agents/<role>.md drifted from roles/<role>.md; run 'roles.sh sync': ${drifted[*]}" >&2
        exit 1
      fi
      printf 'in sync: %s\n' "${ISSUE_WORKFLOW_ROLES[*]}"
      ;;
    *)
      echo "$usage_line" >&2
      exit 64
      ;;
  esac
fi
