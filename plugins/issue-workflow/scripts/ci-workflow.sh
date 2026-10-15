#!/usr/bin/env bash
# Read or change the configured CI workflow's GitHub Actions state.
# Reports one JSON line on stdout for status, disable, or enable.
set -euo pipefail

usage() {
  printf 'usage: ci-workflow.sh status|disable|enable\n' >&2
  exit 64
}

[[ $# -eq 1 ]] || usage
case "$1" in
  status|disable|enable) action="$1" ;;
  *) usage ;;
esac

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$script_dir/config.sh"
load_settings_env CLAUDE_ISSUE_CI_WORKFLOW CLAUDE_ISSUE_REPO || true

workflow="${CLAUDE_ISSUE_CI_WORKFLOW:-}"
if [[ -z "$workflow" ]]; then
  jq -cn --arg result not_configured '{result:$result,workflow:null}'
  exit 3
fi

gh_failed() {
  jq -cn --arg result gh_failed --arg workflow "$workflow" '{result:$result,workflow:$workflow}'
  exit 7
}

repo="${CLAUDE_ISSUE_REPO:-}"
if [[ -z "$repo" ]]; then
  repo="$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null)" || gh_failed
  [[ -n "$repo" ]] || gh_failed
fi
export CLAUDE_ISSUE_REPO="$repo"

state="$(ci_workflow_state)" || gh_failed
if [[ "$action" == status ]]; then
  jq -cn --arg workflow "$workflow" --arg state "$state" '{workflow:$workflow,state:$state}'
  exit 0
fi

if [[ "$action" == disable ]]; then
  target=disabled_manually
  verb=disabled
else
  target=active
  verb=enabled
fi

if [[ "$state" == "$target" ]]; then
  jq -cn --arg workflow "$workflow" --arg state "$state" --arg action none '{workflow:$workflow,state:$state,action:$action}'
  exit 0
fi

gh workflow "$action" "$workflow" --repo "$repo" >/dev/null 2>&1 || gh_failed
state="$(ci_workflow_state)" || gh_failed
jq -cn --arg workflow "$workflow" --arg state "$state" --arg action "$verb" '{workflow:$workflow,state:$state,action:$action}'
[[ "$state" == "$target" ]]
