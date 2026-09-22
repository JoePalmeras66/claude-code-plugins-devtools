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
#
# A role id is independent of any issue number, work-package id, Herdr agent
# name (iw<issue>-<ctx>), pane or execution context: the same role runs in many
# contexts, and one context runs exactly one role at a time.
#
# Exit codes: 0; 64 usage error or unknown role.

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

# CLI, only when executed directly (sourcing must not consume the caller's $@).
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  set -u
  case "${1:-}" in
    list)
      [[ $# -eq 1 ]] || { echo "usage: roles.sh list | check <role>" >&2; exit 64; }
      printf '%s\n' "${ISSUE_WORKFLOW_ROLES[@]}"
      ;;
    check)
      [[ $# -eq 2 ]] || { echo "usage: roles.sh list | check <role>" >&2; exit 64; }
      require_role "$2"
      ;;
    *)
      echo "usage: roles.sh list | check <role>" >&2
      exit 64
      ;;
  esac
fi
