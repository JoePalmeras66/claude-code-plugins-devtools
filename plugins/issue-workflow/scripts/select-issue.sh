#!/usr/bin/env bash
set -euo pipefail

selector="${1:-next}"

if [[ "$selector" != "next" && ! "$selector" =~ ^[1-9][0-9]*$ ]]; then
  echo "selector must be 'next' or a positive issue number" >&2
  exit 64
fi

repo="${CLAUDE_ISSUE_REPO:-}"
if [[ -z "$repo" ]]; then
  repo="$(gh repo view --json nameWithOwner --jq '.nameWithOwner')"
fi

if [[ "$selector" == "next" ]]; then
  issue_json="$(
    gh issue list \
      --repo "$repo" \
      --state open \
      --limit 1000 \
      --json number,title,body,url,state,createdAt,labels,assignees \
      --jq 'sort_by(.number) | .[0]'
  )"

  if [[ -z "$issue_json" || "$issue_json" == "null" ]]; then
    echo "no open issue found in $repo" >&2
    exit 3
  fi
else
  issue_json="$(
    gh issue view "$selector" \
      --repo "$repo" \
      --json number,title,body,url,state,createdAt,labels,assignees \
      --jq 'select(.state == "OPEN")'
  )"

  if [[ -z "$issue_json" ]]; then
    echo "issue #$selector does not exist or is not open in $repo" >&2
    exit 4
  fi
fi

printf '%s\n' "$issue_json"

