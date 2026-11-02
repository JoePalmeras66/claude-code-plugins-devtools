#!/usr/bin/env bash
# Read-only check and apply-command renderer for the versioned branch
# rulesets in .github/rulesets/<branch>.json (#285).
#
#   rulesets.sh check  [--repo <owner/repo>]
#     Reads the live rulesets with `gh api` (GET only) and compares branch
#     targets, rule types, required status checks and the strict policy with
#     the versioned files. Prints exactly one JSON line
#       {"result":"ok|ruleset_missing|ruleset_drift|plan_unsupported","missing":[...],"drift":[...]}
#     Exit: 0 ok, 7 ruleset_missing / ruleset_drift, 5 plan_unsupported
#     (HTTP 403/404: the plan or the token cannot read rulesets; this is an
#     explicit blocker and never a claim that protection is active),
#     6 any other gh failure, 2 usage error or jq missing.
#
#   rulesets.sh render [--repo <owner/repo>]
#     Prints the apply commands, one per ruleset file, without running them:
#       gh api --method POST repos/<repo>/rulesets --input .github/rulesets/<branch>.json
#     Applying the rulesets is left to the user.
#
# Without --repo the gh placeholder {owner}/{repo} (the current repository)
# is used. gh is resolved from PATH, so tests can fake it. RULESETS_DIR
# overrides the directory of the versioned ruleset files.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rulesets_dir="${RULESETS_DIR:-$script_dir/../rulesets}"

usage() {
  echo "usage: rulesets.sh check|render [--repo <owner/repo>]" >&2
  exit 2
}

[ "$#" -ge 1 ] || usage
cmd="$1"
shift
repo='{owner}/{repo}'
while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo)
      [ "$#" -ge 2 ] && [ -n "$2" ] || usage
      repo="$2"
      shift 2
      ;;
    *) usage ;;
  esac
done

ruleset_files() {
  local f found=0
  for f in "$rulesets_dir"/*.json; do
    [ -f "$f" ] || continue
    found=1
    printf '%s\n' "$f"
  done
  if [ "$found" -eq 0 ]; then
    echo "rulesets.sh: no ruleset files in $rulesets_dir" >&2
    exit 2
  fi
}

render() {
  local f
  while IFS= read -r f; do
    printf 'gh api --method POST repos/%s/rulesets --input .github/rulesets/%s\n' "$repo" "$(basename "$f")"
  done < <(ruleset_files)
}

# gh_get <path> <outfile>: GET via gh api into <outfile>. Never returns on
# failure: exits 5 (HTTP 403/404 plan restriction, prints the
# plan_unsupported JSON line) or 6 (any other gh failure). Must not run in a
# command substitution, so the exit and the JSON line reach the caller.
gh_get() {
  if gh api "$1" >"$2" 2>"${err_file:?}"; then
    return 0
  fi
  if grep -Eq 'HTTP 40[34]' "$err_file"; then
    echo "rulesets.sh: reading rulesets of $repo is not supported (HTTP 403/404, plan restriction or missing access); branch protection is NOT verified" >&2
    jq -cn '{result:"plan_unsupported",missing:[],drift:[]}'
    exit 5
  fi
  echo "rulesets.sh: gh api $1 failed: $(head -c 500 "$err_file")" >&2
  exit 6
}

check() {
  local f branch expected ids id details
  expected="$(
    while IFS= read -r f; do
      branch="$(basename "$f" .json)"
      jq -c --arg b "$branch" '{
        branch: $b,
        ref: ((.conditions.ref_name.include // [])[0] // ("refs/heads/" + $b)),
        types: ([.rules[].type] | unique),
        checks: ([.rules[] | select(.type == "required_status_checks")
                  | .parameters.required_status_checks[]?
                  | "\(.context)@\(.integration_id // "any")"] | unique),
        strict: ([.rules[] | select(.type == "required_status_checks")
                  | .parameters.strict_required_status_checks_policy == true] | any)
      }' "$f"
    done < <(ruleset_files) | jq -cs '.'
  )"

  gh_get "repos/$repo/rulesets" "$work_dir/list.json"
  if ! jq -e 'type == "array"' "$work_dir/list.json" >/dev/null 2>&1; then
    echo "rulesets.sh: unexpected rulesets response from gh api" >&2
    exit 6
  fi
  ids="$(jq -r '.[] | select(.target == "branch") | .id' "$work_dir/list.json" | tr -d '\r')"

  : >"$work_dir/details.jsonl"
  for id in $ids; do
    case "$id" in *[!0-9]*) echo "rulesets.sh: invalid ruleset id $id" >&2; exit 6 ;; esac
    gh_get "repos/$repo/rulesets/$id" "$work_dir/detail.json"
    if ! jq -c '.' "$work_dir/detail.json" >>"$work_dir/details.jsonl" 2>/dev/null; then
      echo "rulesets.sh: unexpected ruleset $id response from gh api" >&2
      exit 6
    fi
  done
  details="$(jq -cs '.' "$work_dir/details.jsonl")"

  jq -cn --argjson exp "$expected" --argjson act "$details" '
    [ $exp[] as $e
      | ($act | map(select(.target == "branch"
          and any((.conditions.ref_name.include // [])[]; . == $e.ref)))) as $m
      | if ($m | length) == 0 then {missing: $e.branch}
        else
          ($m | map(select(.enforcement == "active"))) as $a
          | if ($a | length) == 0 then {drift: "\($e.branch): ruleset not active"}
            else
              ([$a[] | .rules[]? | .type] | unique) as $types
              | ([$a[] | .rules[]? | select(.type == "required_status_checks")
                  | .parameters.required_status_checks[]?
                  | "\(.context)@\(.integration_id // "any")"] | unique) as $checks
              | ([$a[] | .rules[]? | select(.type == "required_status_checks")
                  | .parameters.strict_required_status_checks_policy == true] | any) as $strict
              | ([$a[] | (.bypass_actors // [])[]] | length) as $bypass
              | ( [ ($e.types - $types)[] | {drift: "\($e.branch): rule \(.) missing"} ]
                + [ ($types - $e.types)[] | select(. == "required_status_checks")
                    | {drift: "\($e.branch): unexpected rule required_status_checks"} ]
                + (if $checks != $e.checks
                   then [{drift: "\($e.branch): required checks [\($checks | join(","))] != [\($e.checks | join(","))]"}]
                   else [] end)
                + (if $e.strict and ($strict | not)
                   then [{drift: "\($e.branch): strict_required_status_checks_policy not enabled"}]
                   else [] end)
                + (if $bypass > 0
                   then [{drift: "\($e.branch): bypass actors present"}]
                   else [] end) )[]
            end
        end ]
    | {missing: [.[] | .missing // empty], drift: [.[] | .drift // empty]}
    | {result: (if (.missing | length) > 0 then "ruleset_missing"
                elif (.drift | length) > 0 then "ruleset_drift"
                else "ok" end),
       missing, drift}' >"$work_dir/result.json"

  cat "$work_dir/result.json"
  if jq -e '.result == "ok"' "$work_dir/result.json" >/dev/null; then
    exit 0
  fi
  exit 7
}

case "$cmd" in
  render)
    render
    ;;
  check)
    if ! command -v jq >/dev/null 2>&1; then
      echo "rulesets.sh: jq is required" >&2
      exit 2
    fi
    work_dir="$(mktemp -d)"
    err_file="$work_dir/gh.err"
    trap 'rm -rf "${work_dir:?}"' EXIT
    check
    ;;
  *)
    usage
    ;;
esac
