#!/usr/bin/env bash
# Execution contexts of the issue-workflow implementers on Herdr: one Herdr
# workspace per package worktree (created beforehand by work-packages.sh
# create) or one workspace on the main working tree in single mode. The script
# owns nothing in git: it never creates, removes or switches worktrees or
# branches, so every git safeguard stays in work-packages.sh. Run it from the
# main working tree, and run `close`/`cleanup` before `work-packages.sh
# finalize|cleanup` so Herdr does not hold on to a worktree that git removes.
#
#   herdr-context.sh open    <issue> wp-<id>|single|role-<short> [--worktree <path>]
#                                                     open (or re-resolve) a context
#   herdr-context.sh resolve <issue> <ctx>            print the record if Herdr still has it
#   herdr-context.sh close   <issue> <ctx>            close the workspace, delete the record
#   herdr-context.sh cleanup <issue>                  close every context of the issue
#                                                   (only <ctx>.json records; the
#                                                   <ctx>.result.json of herdr-result.sh
#                                                   and other files there are left alone)
#
# A role-<short> context is a workspace on the repository root, like single: it
# runs one non-implementer workflow role (selector, planner, work-package
# planner, ...) that works in the main working tree and owns no worktree. The
# literal issue `select` is the one context that exists before an issue number
# does — the selector — and its workflow directory is .claude/worktrees/workflow/select/;
# it is accepted with the context role-sel only.
# For a numbered issue, `open single|role-<short> --worktree <path>` uses the
# linked .claude/worktrees/issue-<n>/auto worktree on an issue/<n>-* branch.
#
# Records: .claude/worktrees/workflow/issue-<n>/herdr/<ctx>.json
#          (.claude/worktrees/workflow/select/herdr/role-sel.json for `select`)
#   {issue, ctx, kind: worktree|workspace, path, branch, workspaceId, tabId,
#    paneId, label, openedAt, alreadyOpen}
#
# Environment:
#   CLAUDE_ISSUE_HERDR_TRUST_REPOSITORY=1   pass --trust-repository to
#                                           `worktree open` (Herdr asks for
#                                           trust of unknown repositories)
#   plus everything scripts/herdr.sh reads (CLAUDE_ISSUE_HERDR_BIN, _SESSION).
#
# Exit codes: 64 usage, 2 precondition (not the main working tree, no such
# package worktree, wrong branch, missing record), 5 stale context (the record
# exists but Herdr no longer knows the workspace), 65 Herdr answered with an
# unexpected shape; 1/64/65/70 pass through from herdr.sh (Herdr error, missing
# binary or jq, malformed output, unexpected exit). A failed `open` never
# leaves a record behind.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
herdr_sh="$script_dir/herdr.sh"

usage() {
  cat >&2 <<'USAGE'
usage: herdr-context.sh open    <issue> wp-<id>|single|role-<short> [--worktree <path>]
       herdr-context.sh resolve <issue> <ctx>
       herdr-context.sh close   <issue> <ctx>
       herdr-context.sh cleanup <issue>

<issue> is a positive issue number, or the literal `select` for the selection
role that runs before an issue number exists (context role-sel only).
--worktree is for single or role-<short> with a numbered issue; <path> must be
.claude/worktrees/issue-<n>/auto (relative to the repository root or absolute).
USAGE
  exit 64
}

fail() {
  local code="$1"
  shift
  echo "herdr-context.sh: $*" >&2
  exit "$code"
}

# herdr_call <herdr args...>: runs the boundary; $reply holds its stdout, $rc
# its status. Only 0 (JSON result) and 1 (normalized error JSON) return here;
# every other status is a boundary failure and ends the script with it.
herdr_call() {
  set +e
  reply="$(bash "$herdr_sh" call "$@")"
  rc=$?
  set -e
  case "$rc" in
    0 | 1) ;;
    *) exit "$rc" ;;
  esac
}

read_error() {
  local fields
  fields="$(printf '%s' "$reply" | jq -r '[.error.code // "herdr_error", .error.message // ""] | @sh' | tr -d '\r')"
  eval "set -- $fields"
  error_code_value="$1"
  error_message_value="$2"
  # Command substitutions at the call sites used to strip trailing newlines.
  error_code_text="${error_code_value%"${error_code_value##*[!$'\n']}"}"
  error_message_text="${error_message_value%"${error_message_value##*[!$'\n']}"}"
}

error_code() { printf '%s\n' "$error_code_value"; }
error_message() { printf '%s\n' "$error_message_value"; }

# Prints the worktree path checked out on the given branch, or nothing.
worktree_of_branch() {
  git worktree list --porcelain | awk -v ref="branch refs/heads/$1" '
    /^worktree / { path = substr($0, 10) }
    $0 == ref { print path; exit }
  '
}

physical_path() { (cd "$1" 2>/dev/null && pwd -P); }

command_name="${1:-}"
issue="${2:-}"
[[ -n "$command_name" ]] || usage
[[ "$issue" =~ ^([1-9][0-9]*|select)$ ]] || usage
shift 2

git_output="$(git rev-parse --show-toplevel --git-dir --git-common-dir 2>/dev/null)" \
  || fail 2 "not inside a git repository"
mapfile -t git_paths <<< "$git_output"
root="${git_paths[0]}"
[[ "${git_paths[1]}" == "${git_paths[2]}" ]] \
  || fail 2 "run herdr-context.sh from the main working tree, not from a linked worktree"
cd "$root"
if [[ ! -v IW_HERDR_JQ_CHECKED || "$IW_HERDR_JQ_CHECKED" != "$PATH" ]]; then
  jq --version >/dev/null 2>&1 || fail 64 "jq is required by the Herdr scripts of the issue-workflow plugin"
  export IW_HERDR_JQ_CHECKED="$PATH"
fi

if [[ "$issue" == select ]]; then
  workflow_dir=".claude/worktrees/workflow/select"
  label_base="select"
else
  workflow_dir=".claude/worktrees/workflow/issue-$issue"
  label_base="issue-$issue"
fi
record_dir="$workflow_dir/herdr"

check_ctx() {
  [[ "$1" =~ ^(wp-[a-z0-9]+(-[a-z0-9]+)*|single|role-[a-z]+(-[a-z]+)*)$ ]] \
    || fail 64 "context '$1' must be wp-<id> (id matching [a-z0-9]+(-[a-z0-9]+)*), single or role-<short> (short matching [a-z]+(-[a-z]+)*)"
  [[ "$issue" != select || "$1" == role-sel ]] \
    || fail 64 "the issue 'select' runs only the selection role: context '$1' needs an issue number"
}

record_of() { printf '%s/%s.json' "$record_dir" "$1"; }

# workspace_is_live <workspaceId>: 0 live, 1 gone, other statuses end the script.
workspace_is_live() {
  herdr_call workspace get "$1"
  if [[ $rc -eq 0 ]]; then
    printf '%s' "$reply" | jq -e '.type == "workspace_info" and (.workspace.workspace_id | type == "string")' >/dev/null 2>&1 \
      || fail 65 "unexpected reply to \`workspace get $1\`: $reply"
    return 0
  fi
  return 1
}

write_record() {
  local ctx="$1" kind="$2" path="$3" branch="$4" label="$5" file issue_json
  file="$(record_of "$ctx")"
  # The issue is a number, or the string "select" for the selection role.
  if [[ "$issue" =~ ^[0-9]+$ ]]; then issue_json="$issue"; else issue_json="\"$issue\""; fi
  mkdir -p "$record_dir"
  printf '%s' "$reply" | jq -c \
    --argjson issue "$issue_json" --arg ctx "$ctx" --arg kind "$kind" --arg path "$path" \
    --arg branch "$branch" --arg label "$label" --arg openedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{
      issue: $issue, ctx: $ctx, kind: $kind, path: $path, branch: $branch,
      workspaceId: .workspace.workspace_id,
      tabId: (.tab.tab_id // null),
      paneId: (.root_pane.pane_id // null),
      label: $label, openedAt: $openedAt,
      alreadyOpen: (.already_open // false)
    }' | tr -d '\r' >"$file"
  cat "$file"
}

cmd_open() {
  local ctx="${1:-}" file path branch label id expected actual worktree=""
  [[ -n "$ctx" && ( $# -eq 1 || ( $# -eq 3 && "$2" == --worktree && -n "$3" ) ) ]] || usage
  check_ctx "$ctx"
  if [[ $# -eq 3 ]]; then
    [[ "$issue" != select && ( "$ctx" == single || "$ctx" == role-* ) ]] \
      || fail 64 "--worktree is only valid for single or role-<short> with a numbered issue"
    worktree="$3"
    expected="$root/.claude/worktrees/issue-$issue/auto"
    if [[ "$worktree" != ".claude/worktrees/issue-$issue/auto" ]]; then
      [[ "$worktree" == /* || "$worktree" =~ ^[A-Za-z]:/ ]] \
        || fail 2 "--worktree must point to .claude/worktrees/issue-$issue/auto"
      [[ "$(physical_path "$worktree")" == "$(physical_path "$expected")" ]] \
        || fail 2 "--worktree must point to .claude/worktrees/issue-$issue/auto"
    fi
    [[ -d "$expected" ]] || fail 2 "AUTO worktree $expected does not exist"
    actual="$(git -C "$expected" rev-parse --show-toplevel 2>/dev/null)" \
      || fail 2 "AUTO path $expected is not a git worktree"
    [[ "$(physical_path "$actual")" == "$(physical_path "$expected")" ]] \
      || fail 2 "AUTO path $expected is not a linked worktree"
    local git_dirs
    git_dirs="$(git -C "$expected" rev-parse --git-dir --git-common-dir)"
    mapfile -t git_dirs <<< "$git_dirs"
    [[ "${git_dirs[0]}" != "${git_dirs[1]}" ]] \
      || fail 2 "AUTO path $expected is not a linked worktree"
    branch="$(git -C "$expected" symbolic-ref --quiet --short HEAD 2>/dev/null)" \
      || fail 2 "AUTO worktree $expected must be on an issue/$issue-* branch"
    [[ "$branch" == issue/"$issue"-* ]] \
      || fail 2 "AUTO worktree $expected must be on an issue/$issue-* branch (found $branch)"
    worktree="$expected"
  fi
  file="$(record_of "$ctx")"
  if [[ -f "$file" ]]; then
    id="$(jq -r '.workspaceId' "$file")"
    if workspace_is_live "$id"; then
      cat "$file"
      return 0
    fi
    echo "herdr-context.sh: record of $ctx points at a workspace Herdr no longer knows ($id); reopening" >&2
    rm -f "$file"
  fi

  if [[ "$ctx" == "single" || "$ctx" == role-* ]]; then
    path="$root"
    if [[ -n "$worktree" ]]; then
      path="$worktree"
    else
      branch="$(git symbolic-ref --quiet --short HEAD || git rev-parse HEAD)"
    fi
    label="$label_base"
    [[ "$ctx" == "single" ]] || label="$label_base/$ctx"
    herdr_call workspace create --cwd "$path" --label "$label" --no-focus
    if [[ $rc -ne 0 ]]; then
      read_error
      fail 1 "workspace create failed: $error_code_text: $error_message_text"
    fi
    printf '%s' "$reply" | jq -e '.type == "workspace_created" and (.workspace.workspace_id | type == "string")' >/dev/null 2>&1 \
      || fail 65 "unexpected reply to \`workspace create\`: $reply"
    write_record "$ctx" workspace "$path" "$branch" "$label"
    return 0
  fi

  branch="issue/$issue-$ctx"
  path="$root/.claude/worktrees/issue-$issue/$ctx"
  label="$label_base/$ctx"
  [[ -d "$path" ]] || fail 2 "package worktree $path does not exist; run work-packages.sh create first"
  actual="$(worktree_of_branch "$branch")"
  [[ -n "$actual" ]] || fail 2 "no linked worktree is checked out on $branch; run work-packages.sh create first"
  expected="$(physical_path "$path")"
  [[ "$actual" == "$path" || "$(physical_path "$actual")" == "$expected" ]] \
    || fail 2 "branch $branch is checked out at $actual, not at the package worktree $path"
  local args=(worktree open --cwd "$root" --path "$path" --label "$label" --no-focus)
  if [[ "${CLAUDE_ISSUE_HERDR_TRUST_REPOSITORY:-}" == "1" ]]; then
    args+=(--trust-repository)
  fi
  herdr_call "${args[@]}"
  if [[ $rc -ne 0 ]]; then
    read_error
    fail 1 "worktree open failed for $path: $error_code_text: $error_message_text"
  fi
  printf '%s' "$reply" | jq -e '.type == "worktree_opened" and (.workspace.workspace_id | type == "string")' >/dev/null 2>&1 \
    || fail 65 "unexpected reply to \`worktree open\`: $reply"
  write_record "$ctx" worktree "$path" "$branch" "$label"
}

cmd_resolve() {
  local ctx="${1:-}" file id record
  [[ -n "$ctx" && $# -eq 1 ]] || usage
  check_ctx "$ctx"
  file="$(record_of "$ctx")"
  [[ -f "$file" ]] || fail 2 "no context record for issue $issue/$ctx ($file); run herdr-context.sh open first"
  IFS= read -r -d '' record < "$file" || true
  id="$(printf '%s' "$record" | jq -r '.workspaceId' | tr -d '\r')"
  if ! workspace_is_live "$id"; then
    read_error
    fail 5 "stale_context: Herdr no longer knows workspace $id of $ctx ($error_code_text: $error_message_text); close the context and open it again"
  fi
  printf '%s' "$record"
}

# close_record <ctx>: closes the workspace of one record and deletes the record.
# A workspace Herdr does not know any more counts as closed; any other Herdr
# error keeps the record so the close can be retried.
close_record() {
  local ctx="$1" file id
  file="$(record_of "$ctx")"
  [[ -f "$file" ]] || return 0
  id="$(jq -r '.workspaceId' "$file")"
  herdr_call workspace close "$id"
  # herdr 0.9.1 answers `workspace_not_found`; `not_found` is kept for older builds.
  if [[ $rc -ne 0 ]]; then
    read_error
    case "$error_code_text" in
      not_found | workspace_not_found) ;;
      *) fail 1 "workspace close $id of $ctx failed: $error_code_text: $error_message_text" ;;
    esac
  fi
  rm -f "$file"
}

cmd_close() {
  local ctx="${1:-}"
  [[ -n "$ctx" && $# -eq 1 ]] || usage
  check_ctx "$ctx"
  close_record "$ctx"
}

cmd_cleanup() {
  local file ctx closed=0
  [[ $# -eq 0 ]] || usage
  if [[ -d "$record_dir" ]]; then
    for file in "$record_dir"/*.json; do
      [[ -f "$file" ]] || continue
      ctx="$(basename "$file" .json)"
      # Only context records: herdr-result.sh keeps <ctx>.result.json next to them.
      [[ "$ctx" =~ ^(wp-[a-z0-9]+(-[a-z0-9]+)*|single|role-[a-z]+(-[a-z]+)*)$ ]] || continue
      close_record "$ctx"
      closed=$((closed + 1))
    done
    rmdir "$record_dir" 2>/dev/null || true
  fi
  printf '{"closed":%s}\n' "$closed"
}

case "$command_name" in
  open) cmd_open "$@" ;;
  resolve) cmd_resolve "$@" ;;
  close) cmd_close "$@" ;;
  cleanup) cmd_cleanup "$@" ;;
  *) usage ;;
esac
