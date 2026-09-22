#!/usr/bin/env bash
# Logical workflow roles of the issue-workflow plugin: the stable, provider-
# neutral identity of every agent role of the workflow. A role says WHICH work
# is to be done, never by which provider, model or execution mode. The plugin
# therefore contains no mapping from a role to an agent kind, a provider, a
# model or a background/foreground mode: resolving a role to a runtime is
# Herdr's job (profiles of the Herdr plugin `issue-workflow.profiles`), and
# until that resolver exists the Herdr agent kind stays the explicit knob
# `CLAUDE_ISSUE_HERDR_AGENT_KIND` of scripts/herdr-agent.sh.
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
#   roles.sh render <role>      prints the Claude adapter file of the role
#   roles.sh sync [<role>...]   writes the rendered adapter files under agents/
#   roles.sh check-sync         exit 1 listing adapters that drifted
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
# scripts/hooks/require-run-quiet.sh, require-bounded-inspection.sh and
# restrict-plan-write.sh; every one of them is a standalone checker
# (`--command '<cmd>'`, `--path '<file>'`) as well as a Claude PreToolUse hook.
ISSUE_WORKFLOW_ROLE_GATES_issue_planner="run-quiet bounded-inspection plan-write"
ISSUE_WORKFLOW_ROLE_GATES_issue_implementer="run-quiet"

# role_gates <role> : prints the gate ids of the role, space-separated (empty
# when the role needs none). The caller has validated the role.
role_gates() {
  local var="ISSUE_WORKFLOW_ROLE_GATES_${1//-/_}"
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

# CLI, only when executed directly (sourcing must not consume the caller's $@).
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  set -u
  usage_line="usage: roles.sh list | check <role> | contract <role> | gates <role> | render <role> | sync [<role>...] | check-sync"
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
