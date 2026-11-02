#!/usr/bin/env bash
# Read or change the configured CI workflow's GitHub Actions state.
# Reports one JSON line on stdout for status, disable, or enable.
# scope (#286) reads the local .github/workflows/<CLAUDE_ISSUE_CI_WORKFLOW>
# (grep/sed only, no gh call for the file) and prints
# {workflow,pullRequestBranches:[...],pullRequestTypes:[...],push:<bool>,
# releaseGuard:<bool>,releaseOnly:<bool>};
# releaseOnly = pull_request restricted to exactly the release branch and no
# push trigger; with the branch policy active (#285) it also requires
# releaseGuard and ready_for_review among pullRequestTypes. releaseGuard = a
# top-level job `release-guard:` exists and every other job except `required`
# carries the gate `needs.release-guard.outputs.release == 'true'`.
# pullRequestTypes is [] when pull_request has no types filter.
# Exit 3 = workflow not configured; exit 7 = the branch policy is active and
# the scope is not release-only (or the file is missing).
set -euo pipefail

usage() {
  printf 'usage: ci-workflow.sh status|disable|enable|scope\n' >&2
  exit 64
}

[[ $# -eq 1 ]] || usage
case "$1" in
  status|disable|enable|scope) action="$1" ;;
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

if [[ "$action" == scope ]]; then
  top="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
  file="$top/.github/workflows/$workflow"
  policy=false
  branch_policy_active && policy=true
  if [[ ! -r "$file" ]]; then
    jq -cn --arg workflow "$workflow" '{workflow:$workflow,result:"workflow_missing"}'
    exit 7
  fi
  # The `on:` block: from the top-level `on:` key to the next top-level key.
  on_block="$(tr -d '\r' <"$file" | sed -n '/^"\{0,1\}on"\{0,1\}:/,/^[A-Za-z_"]/p' | sed '1!{/^[A-Za-z_"]/d;}')"
  first="$(head -n 1 <<<"$on_block")"
  inline="${first#*:}"
  push=false
  pr_present=false
  branches=()
  types=()
  if [[ "$inline" =~ [^[:space:]] ]]; then
    # Inline form: on: push | on: [push, pull_request]; no branch filter.
    [[ "$inline" =~ (^|[^a-z_])push([^a-z_]|$) ]] && push=true
    [[ "$inline" =~ (^|[^a-z_])pull_request([^a-z_]|$) ]] && pr_present=true
  else
    grep -Eq '^[[:space:]]+push[[:space:]]*:' <<<"$on_block" && push=true
    if grep -Eq '^[[:space:]]+pull_request[[:space:]]*:' <<<"$on_block"; then
      pr_present=true
      pr_block="$(sed -n '/^[[:space:]]*pull_request[[:space:]]*:/,$p' <<<"$on_block" | sed '1d' \
        | sed '/^  [A-Za-z_]/,$d')"
      branch_line="$(grep -E '^[[:space:]]+branches[[:space:]]*:' <<<"$pr_block" | head -n 1 || true)"
      if [[ -n "$branch_line" ]]; then
        value="${branch_line#*:}"
        if [[ "$value" == *'['* ]]; then
          value="${value#*[}"; value="${value%]*}"
          IFS=',' read -r -a raw <<<"$value"
          for item in "${raw[@]}"; do
            item="$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e "s/^['\"]//" -e "s/['\"]\$//" <<<"$item")"
            [[ -z "$item" ]] || branches+=("$item")
          done
        else
          while IFS= read -r item; do
            item="$(sed -e 's/^[[:space:]]*-[[:space:]]*//' -e 's/[[:space:]]*$//' -e "s/^['\"]//" -e "s/['\"]\$//" <<<"$item")"
            [[ -z "$item" ]] || branches+=("$item")
          done < <(sed -n '/^[[:space:]]*branches[[:space:]]*:/,$p' <<<"$pr_block" | sed '1d' \
            | sed -n '/^[[:space:]]*-/!q;p')
        fi
      fi
      types_line="$(grep -E '^[[:space:]]+types[[:space:]]*:' <<<"$pr_block" | head -n 1 || true)"
      if [[ -n "$types_line" ]]; then
        value="${types_line#*:}"
        if [[ "$value" == *'['* ]]; then
          value="${value#*[}"; value="${value%]*}"
          IFS=',' read -r -a raw <<<"$value"
          for item in "${raw[@]}"; do
            item="$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e "s/^['\"]//" -e "s/['\"]\$//" <<<"$item")"
            [[ -z "$item" ]] || types+=("$item")
          done
        else
          while IFS= read -r item; do
            item="$(sed -e 's/^[[:space:]]*-[[:space:]]*//' -e 's/[[:space:]]*$//' -e "s/^['\"]//" -e "s/['\"]\$//" <<<"$item")"
            [[ -z "$item" ]] || types+=("$item")
          done < <(sed -n '/^[[:space:]]*types[[:space:]]*:/,$p' <<<"$pr_block" | sed '1d' \
            | sed -n '/^[[:space:]]*-/!q;p')
        fi
      fi
    fi
  fi
  # Release guard (#285): the top-level jobs and whether each one carries the
  # gate on the release-guard output in its own block (up to the next job).
  release_guard=false
  jobs_gate="$(tr -d '\r' <"$file" | awk -v gate="needs.release-guard.outputs.release == 'true'" '
    /^jobs:/ { j = 1; next }
    j && /^[^ #]/ { j = 0 }
    !j { next }
    /^  [A-Za-z0-9_-]+:[[:space:]]*$/ {
      if (job != "") print job, gated
      job = $1; sub(/:$/, "", job); gated = 0; next
    }
    job != "" && index($0, gate) { gated = 1 }
    END { if (job != "") print job, gated }')"
  if grep -Eq '^release-guard ' <<<"$jobs_gate"; then
    release_guard=true
    while read -r job gated; do
      case "$job" in release-guard|required) continue ;; esac
      [[ "$gated" == 1 ]] || { release_guard=false; break; }
    done <<<"$jobs_gate"
  fi
  ready_for_review=false
  for item in ${types[@]+"${types[@]}"}; do
    [[ "$item" == ready_for_review ]] && ready_for_review=true
  done
  release=""
  if [[ "$policy" == true || -n "${CLAUDE_ISSUE_RELEASE_BRANCH:-}" ]]; then
    release="$(release_branch_name)"
  fi
  release_only=false
  if [[ "$pr_present" == true && "$push" == false && -n "$release" \
    && "${#branches[@]}" -eq 1 && "${branches[0]}" == "$release" ]]; then
    release_only=true
  fi
  if [[ "$policy" == true && ( "$release_guard" != true || "$ready_for_review" != true ) ]]; then
    release_only=false
  fi
  if (( ${#branches[@]} )); then
    branches_json="$(printf '%s\n' "${branches[@]}" | jq -R . | jq -sc .)"
  else
    branches_json='[]'
  fi
  if (( ${#types[@]} )); then
    types_json="$(printf '%s\n' "${types[@]}" | jq -R . | jq -sc .)"
  else
    types_json='[]'
  fi
  jq -cn --arg workflow "$workflow" --argjson branches "$branches_json" \
    --argjson types "$types_json" --argjson push "$push" \
    --argjson releaseGuard "$release_guard" --argjson releaseOnly "$release_only" \
    '{workflow:$workflow,pullRequestBranches:$branches,pullRequestTypes:$types,push:$push,releaseGuard:$releaseGuard,releaseOnly:$releaseOnly}'
  if [[ "$policy" == true && "$release_only" != true ]]; then
    exit 7
  fi
  exit 0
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
