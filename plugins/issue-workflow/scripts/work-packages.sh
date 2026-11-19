#!/usr/bin/env bash
# Deterministic git plumbing for the parallel implementation of one issue:
# validation of the package manifest and its dependency waves, one worktree and
# branch per work package, an integration branch that merges the packages, and
# a squash (without commit) of the integrated result into the issue branch.
# waves can inspect the issue's AUTO worktree, rebuild recreates integration from
# a new base without changing packages, merging wave by wave; ownership and
# readiness use each package's recorded create base. finalize can squash into
# the issue's AUTO worktree. Run from the main working tree.
#
# Exit codes: 64 usage, 2 precondition (not main worktree, wrong branch, missing
# ref or manifest, invalid size cap), 3 invalid package manifest (including a
# package above CLAUDE_ISSUE_MAX_PACKAGE_PATHS owned paths, default 8, or
# CLAUDE_ISSUE_MAX_PACKAGE_STEPS plan steps, default 4), 4 package already exists,
# 5 package not ready (dirty worktree, no commits, unresolved integration
# state), 6 merge conflict, 7 target working tree has changes that block the
# squash or touch owned paths, or a package branch changes paths outside its owns.
# finalize is idempotent after a partial abort: when the target index tree is
# exactly the integration squash tree and no overlapping unstaged or untracked
# path exists, it takes over that index without re-squashing, removes worktrees
# and branches, prints JSON, and checkpoints merge_complete. There is no rollback.
# Other staged changes still exit 7 unchanged. The integration worktree may
# already be gone, but its branch must exist (otherwise run rebuild).
# merge requires the parallel package manifest (exit 2 missing, 3 unknown package).
# On merge or rebuild exit 7, outOfScopePaths is keyed by package id after
# checking against its recorded create base: nothing is merged, the integration
# branch is untouched, and the merger reports MERGE_STATUS: BLOCKED.
#
# commit stages and commits the work of one package inside its worktree on
# behalf of an implementer that does not commit itself. Only owned paths are
# staged: exit 3 unknown package id, 2 missing worktree, wrong branch or missing
# report, 5 report not READY_FOR_MERGE, 7 a changed path lies outside the owned
# paths (prints {"blocked":true,"outOfScopePaths":[...]}, nothing is staged).
# The message is the last `COMMIT_MESSAGE:` line of the report, else
# `feat(wp-<id>): <goal>`; every --trailer line follows after a blank line.
# Without changes it prints "committed":false and the current HEAD.
#
# route reads the last `FILES:` and `STEPS:` lines of the plan index (default
# .claude/worktrees/workflow/issue-<issue>/plan.md) plus plan/files.md and
# plan/steps.md next to it, evaluates the files, component, risk-path, topology
# and unknown-signal predicates and prints one JSON line
# {"issue","route","decision","files","maxFiles","components","maxComponents",
# "stepGroups","maxStepGroups","reasons"}: "route":"single" with
# "decision":"SINGLE_FAST_PATH" only when no predicate fails, else
# "route":"packages" with "decision":"WORK_PACKAGE_PLANNER" and the failing
# codes in the fixed order FILES_OVER_LIMIT, MULTI_COMPONENT, RISK_PATH_CI,
# RISK_PATH_MIGRATION, RISK_PATH_SECURITY, RISK_PATH_DEPENDENCY,
# SHARED_CONTRACT_CHANGE, RISK_PATH_WORKFLOW, INDEPENDENT_STEPS, UNKNOWN_SIGNAL.
# Knobs: CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES (5), _MAX_COMPONENTS (1),
# _MAX_STEP_GROUPS (3), _COMPONENT_DEPTH (2) and _RISK_PATHS (`;`-separated
# `<category>=<glob>`, replaces the built-in globs). It creates no file,
# worktree or branch and starts no agent: exit 0 routed, 2 missing plan, an
# invalid integer knob or a malformed _RISK_PATHS entry, 64 extra arguments.
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage: work-packages.sh waves    <issue> [manifest] [--worktree <path>]
       work-packages.sh create   <issue> <base-ref> <id>...
       work-packages.sh merge    <issue> <base-ref> <branch>...
       work-packages.sh rebuild  <issue> <base-ref> <branch>...
       work-packages.sh finalize <issue> <issue-branch>
       work-packages.sh cleanup  <issue> [--force]
       work-packages.sh status   <issue>
       work-packages.sh commit   <issue> <id> --report <path> [--trailer <line>]...
       work-packages.sh route    <issue> [plan]
EOF
  exit 64
}

fail() {
  local code="$1"
  shift
  echo "$*" >&2
  exit "$code"
}

# JSON string literal of an arbitrary value (paths may contain quotes or control characters).
json_str() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '"%s"' "$s"
}

json_array() {
  local out="" item
  for item in "$@"; do
    out+="${out:+,}\"$item\""
  done
  printf '[%s]' "$out"
}

# Parser and validator of the package manifest (packages.ini). Input 1 is the
# manifest, input 2 (stdin) the dirty paths of the selected working tree. Prints the
# packages and their dependency waves as JSON. Only POSIX awk features are used
# so that gawk (Git Bash) and mawk (Ubuntu) behave the same.
waves_awk=$(cat <<'AWK'
function err(msg) { printf "packages.ini: %s\n", msg > "/dev/stderr"; failed = 1; exit 3 }
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function jstr(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return "\"" s "\"" }
function jlist(s,    parts, m, i, out) {
  m = split(s, parts, /[ \t]+/); out = ""
  for (i = 1; i <= m; i++) if (parts[i] != "") out = out (out == "" ? "" : ",") jstr(parts[i])
  return "[" out "]"
}
function inside(path, dir) { return path == dir || substr(path, 1, length(dir) + 1) == dir "/" }

BEGIN {
  manifest = ENVIRON["WP_MANIFEST"]; spec_dir = ENVIRON["WP_SPEC_DIR"]
  max_paths = ENVIRON["WP_MAX_PATHS"] + 0; max_steps = ENVIRON["WP_MAX_STEPS"] + 0
  n = 0; np = 0; ns = 0; current = ""
}

FILENAME == manifest {
  sub(/\r$/, "")
  line = trim($0)
  if (line == "" || line ~ /^[#;]/) next
  if (line ~ /^\[.*\]$/) {
    id = substr(line, 2, length(line) - 2)
    if (id !~ /^[a-z0-9]+(-[a-z0-9]+)*$/) err("line " FNR ": package id '" id "' must match [a-z0-9]+(-[a-z0-9]+)*")
    if (id in seen) err("line " FNR ": duplicate package id '" id "'")
    seen[id] = 1; order[++n] = id; current = id
    next
  }
  eq = index(line, "=")
  if (eq == 0) err("line " FNR ": expected 'key = value' or '[id]'")
  key = trim(substr(line, 1, eq - 1)); value = trim(substr(line, eq + 1))
  if (current == "") {
    if (key !~ /^(mode|issue|plan|head)$/) err("line " FNR ": unknown top-level key '" key "'")
    if (key in top) err("line " FNR ": duplicate top-level key '" key "'")
    top[key] = value
  } else {
    if (key !~ /^(goal|owns|depends|steps|rows|test)$/) err("line " FNR ": unknown key '" key "' in [" current "]")
    if ((current, key) in pkg) err("line " FNR ": duplicate key '" key "' in [" current "]")
    pkg[current, key] = value
  }
  next
}

{ sub(/\r$/, ""); if ($0 != "") status[++ns] = $0 }

END {
  if (failed) exit 3
  if (!("mode" in top)) err("missing top-level key 'mode'")
  if (("issue" in top) && top["issue"] != issue) err("manifest issue '" top["issue"] "' does not match " issue)
  if (top["mode"] == "single") {
    if (n > 0) err("mode single must not define packages")
    if (ENVIRON["WP_PACKAGE"] != "") err("mode single defines no package '" ENVIRON["WP_PACKAGE"] "'")
    printf "{\"issue\":%s,\"mode\":\"single\"}\n", issue
    exit 0
  }
  if (top["mode"] != "parallel") err("mode must be 'single' or 'parallel', got '" top["mode"] "'")
  if (n < 2) err("mode parallel needs at least two packages")

  for (i = 1; i <= n; i++) {
    id = order[i]
    if (pkg[id, "goal"] == "") err("[" id "] needs a non-empty 'goal'")
    if (pkg[id, "test"] == "") err("[" id "] needs a non-empty 'test'")
    if (pkg[id, "owns"] == "") err("[" id "] needs a non-empty 'owns'")
    m = split(pkg[id, "owns"], parts, /[ \t]+/); normalized = ""; nowned = 0
    for (j = 1; j <= m; j++) {
      p = parts[j]; if (p == "") continue
      sub(/^\.\//, "", p); sub(/\/+$/, "", p)
      if (p == "" || p ~ /\\/ || p ~ /^\// || p ~ /^[A-Za-z]:/ || p ~ /(^|\/)\.\.(\/|$)/ || p ~ /[*?\[]/)
        err("[" id "] owns invalid path '" parts[j] "': use repository-relative paths with forward slashes, no '..', no wildcards")
      if (p in owner) err("path '" p "' is owned by both [" owner[p] "] and [" id "]")
      owner[p] = id; paths[++np] = p; nowned++
      normalized = normalized (normalized == "" ? "" : " ") p
    }
    pkg[id, "owns"] = normalized
    if (nowned > max_paths)
      err("[" id "] owns " nowned " paths, more than " max_paths " (CLAUDE_ISSUE_MAX_PACKAGE_PATHS): split the package")
    m = split(pkg[id, "steps"], parts, /[ \t,]+/); nsteps = 0
    for (j = 1; j <= m; j++) {
      if (parts[j] == "") continue
      if (parts[j] !~ /^[1-9][0-9]*$/) err("[" id "] steps must be plan step numbers separated by spaces, got '" parts[j] "'")
      nsteps++
    }
    if (nsteps > max_steps)
      err("[" id "] lists " nsteps " steps, more than " max_steps " (CLAUDE_ISSUE_MAX_PACKAGE_STEPS): split the package")
    m = split(pkg[id, "depends"], parts, /[ \t]+/)
    for (j = 1; j <= m; j++) {
      d = parts[j]; if (d == "") continue
      if (d == id) err("[" id "] depends on itself")
      if (!(d in seen)) err("[" id "] depends on unknown package '" d "'")
      dep[id, d] = 1
    }
  }
  for (a = 1; a <= np; a++) for (b = 1; b <= np; b++)
    if (owner[paths[a]] != owner[paths[b]] && inside(paths[b], paths[a]))
      err("path '" paths[b] "' of [" owner[paths[b]] "] lies inside '" paths[a] "' of [" owner[paths[a]] "]")
  # Lookup mode of `commit` and `merge`: print the goal and then one owned path per line.
  want = ENVIRON["WP_PACKAGE"]
  if (want != "") {
    if (!(want in seen)) err("unknown package '" want "'")
    print pkg[want, "goal"]
    m = split(pkg[want, "owns"], parts, / /)
    for (j = 1; j <= m; j++) print parts[j]
    exit 0
  }
  for (i = 1; i <= n; i++) {
    spec = spec_dir "/wp-" order[i] ".md"
    if ((getline probe < spec) < 0) err("missing spec file " spec)
    close(spec)
  }

  nd = 0
  for (s = 1; s <= ns; s++) for (a = 1; a <= np; a++)
    if (inside(status[s], paths[a])) { dirty[++nd] = status[s]; break }
  if (nd > 0) {
    out = ""; for (s = 1; s <= nd; s++) out = out (out == "" ? "" : ",") jstr(dirty[s])
    printf "{\"issue\":%s,\"blocked\":true,\"dirtyOwnedPaths\":[%s]}\n", issue, out
    printf "main working tree has uncommitted changes inside owned paths; commit or stash them first\n" > "/dev/stderr"
    exit 7
  }

  remaining = n; wavesjson = ""
  while (remaining > 0) {
    w = 0; split("", wave)
    for (i = 1; i <= n; i++) {
      id = order[i]; if (id in done) continue
      ready = 1
      for (j = 1; j <= n; j++) if (((id, order[j]) in dep) && !(order[j] in done)) { ready = 0; break }
      if (ready) wave[++w] = id
    }
    if (w == 0) {
      list = ""; for (i = 1; i <= n; i++) if (!(order[i] in done)) list = list (list == "" ? "" : ", ") order[i]
      err("dependency cycle among: " list)
    }
    wj = ""
    for (k = 1; k <= w; k++) { done[wave[k]] = 1; wj = wj (wj == "" ? "" : ",") jstr(wave[k]) }
    remaining -= w
    wavesjson = wavesjson (wavesjson == "" ? "" : ",") "[" wj "]"
  }
  pj = ""
  for (i = 1; i <= n; i++) {
    id = order[i]
    pj = pj (pj == "" ? "" : ",") "{\"id\":" jstr(id) ",\"depends\":" jlist(pkg[id, "depends"]) \
      ",\"owns\":" jlist(pkg[id, "owns"]) ",\"test\":" jstr(pkg[id, "test"]) \
      ",\"spec\":" jstr(spec_dir "/wp-" id ".md") "}"
  }
  printf "{\"issue\":%s,\"mode\":\"parallel\",\"packages\":[%s],\"waves\":[%s]}\n", issue, pj, wavesjson
}
AWK
)

# shellcheck source=attempt-fence.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/attempt-fence.sh"
# shellcheck source=execution-ledger.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/execution-ledger.sh"

command_name="${1:-}"
issue="${2:-}"
[[ -n "$command_name" ]] || usage
[[ "$issue" =~ ^[1-9][0-9]*$ ]] || usage
shift 2

invocation_dir="$PWD"
root="$(git rev-parse --show-toplevel 2>/dev/null)" || fail 2 "not inside a git repository"
[[ "$(git rev-parse --git-dir)" == "$(git rev-parse --git-common-dir)" ]] \
  || fail 2 "run work-packages.sh from the main working tree, not from a linked worktree"
cd "$root"

worktree_root=".claude/worktrees/issue-$issue"
auto_path="$root/$worktree_root/auto"
integration_branch="issue/$issue-integration"
integration_path="$worktree_root/integration"

branch_exists() {
  git show-ref --verify --quiet "refs/heads/$1"
}

# Prints the worktree path checked out on the given branch, or nothing.
worktree_of_branch() {
  git worktree list --porcelain | awk -v ref="branch refs/heads/$1" '
    /^worktree / { path = substr($0, 10) }
    $0 == ref { print path; exit }
  '
}

# True only for the registered worktree at this issue's AUTO path.
is_auto_worktree() {
  local path="$1" branch registered
  [[ -d "$path" && -d "$auto_path" ]] || return 1
  [[ "$(cd "$path" && pwd -P)" == "$(cd "$auto_path" && pwd -P)" ]] || return 1
  branch="$(git -C "$path" symbolic-ref --quiet --short HEAD 2>/dev/null)" || return 1
  registered="$(worktree_of_branch "$branch")"
  [[ -n "$registered" && "$(cd "$registered" && pwd -P)" == "$(cd "$auto_path" && pwd -P)" ]]
}

worktree_is_clean() {
  [[ -z "$(git -C "$1" status --porcelain --untracked-files=all)" ]] \
    && ! git -C "$1" rev-parse --verify --quiet MERGE_HEAD >/dev/null
}

package_branches() {
  git for-each-ref --format='%(refname:short)' "refs/heads/issue/$issue-wp-*"
}

remove_worktrees() {
  local force="$1" branch path removed=() kept=()
  while read -r branch; do
    [[ -n "$branch" ]] || continue
    path="$(worktree_of_branch "$branch")"
    [[ -n "$path" ]] || continue
    if [[ "$force" == "true" ]]; then
      git worktree remove --force "$path" >/dev/null
      removed+=("$branch")
    elif worktree_is_clean "$path"; then
      git worktree remove "$path" >/dev/null
      removed+=("$branch")
    else
      echo "keeping worktree of $branch: it has uncommitted changes" >&2
      kept+=("$branch")
    fi
  done < <(printf '%s\n' "$integration_branch"; package_branches)
  git worktree prune
  rmdir "$worktree_root" .claude/worktrees 2>/dev/null || true
  removed_worktrees="$(json_array "${removed[@]+"${removed[@]}"}")"
  kept_worktrees="$(json_array "${kept[@]+"${kept[@]}"}")"
}

delete_branches() {
  local force="$1" branch deleted=() kept=()
  while read -r branch; do
    [[ -n "$branch" ]] || continue
    if [[ -n "$(worktree_of_branch "$branch")" ]]; then
      # remove_worktrees kept a dirty worktree; git refuses to delete its branch.
      echo "keeping branch $branch: still checked out in its kept worktree" >&2
      kept+=("$branch")
    elif [[ "$force" == "true" ]] \
      || { branch_exists "$integration_branch" && git merge-base --is-ancestor "$branch" "$integration_branch"; }; then
      git branch -D "$branch" >/dev/null
      deleted+=("$branch")
    else
      echo "keeping branch $branch: not merged into $integration_branch" >&2
      kept+=("$branch")
    fi
  done < <(package_branches)
  if branch_exists "$integration_branch"; then
    if [[ "$force" == "true" ]]; then
      git branch -D "$integration_branch" >/dev/null
      deleted+=("$integration_branch")
    else
      echo "keeping branch $integration_branch: pass --force to delete unintegrated work" >&2
      kept+=("$integration_branch")
    fi
  fi
  deleted_branches="$(json_array "${deleted[@]+"${deleted[@]}"}")"
  kept_branches="$(json_array "${kept[@]+"${kept[@]}"}")"
}

# Validates the package manifest and prints the dependency waves as JSON. Paths
# reach awk through the environment because `awk -v` interprets backslashes.
# The size caps keep every package small enough for one implementer context.
cmd_waves() {
  local manifest="" status_path="$root" has_worktree=false spec_dir
  local max_paths="${CLAUDE_ISSUE_MAX_PACKAGE_PATHS:-8}" max_steps="${CLAUDE_ISSUE_MAX_PACKAGE_STEPS:-4}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --worktree)
        [[ $# -ge 2 && "$has_worktree" == false ]] || usage
        status_path="$2"
        is_auto_worktree "$status_path" || fail 2 "worktree $status_path is not the AUTO worktree of issue $issue"
        has_worktree=true
        shift 2 ;;
      *)
        [[ -z "$manifest" ]] || usage
        manifest="$1"
        shift ;;
    esac
  done
  manifest="${manifest:-.claude/worktrees/workflow/issue-$issue/packages.ini}"
  [[ "$max_paths" =~ ^[1-9][0-9]*$ ]] || fail 2 "CLAUDE_ISSUE_MAX_PACKAGE_PATHS must be a positive integer, got '$max_paths'"
  [[ "$max_steps" =~ ^[1-9][0-9]*$ ]] || fail 2 "CLAUDE_ISSUE_MAX_PACKAGE_STEPS must be a positive integer, got '$max_steps'"
  [[ -f "$manifest" ]] || fail 2 "package manifest $manifest not found"
  spec_dir="$(dirname "$manifest")/packages"
  git -C "$status_path" status --porcelain --untracked-files=all | sed -e 's/^...//' -e 's/.* -> //' \
    | WP_MANIFEST="$manifest" WP_SPEC_DIR="$spec_dir" WP_MAX_PATHS="$max_paths" WP_MAX_STEPS="$max_steps" \
      awk -v issue="$issue" "$waves_awk" "$manifest" -
}

# Built-in risk globs, used when CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS is unset
# or empty. Setting the variable replaces this list; it does not extend it.
route_default_risk_paths='ci=.github/*;ci=*.gitlab-ci.yml;ci=.circleci/*;ci=*jenkinsfile*;ci=*azure-pipelines*;'\
'migration=*migration*;migration=*/schema*;migration=*.sql;migration=*flyway*;migration=*liquibase*;'\
'security=*auth*;security=*security*;security=*permission*;security=*secret*;security=*credential*;security=*.pem;'\
'dependency=package.json;dependency=*/package.json;dependency=*lock.json;dependency=*.lock;dependency=*pom.xml;'\
'dependency=*.gradle;dependency=*.gradle.kts;dependency=*go.mod;dependency=*go.sum;dependency=*cargo.toml;'\
'dependency=*requirements*.txt;dependency=*pyproject.toml;dependency=*gemfile*;dependency=makefile;'\
'dependency=*/makefile;dependency=*dockerfile*;'\
'contract=*/api/*;contract=*contract*;contract=*.proto;contract=*openapi*;contract=*/ports/*;contract=*.d.ts;'\
'workflow=*/.claude-plugin/*;workflow=*/hooks/hooks.json;workflow=*/scripts/hooks/*;workflow=.claude/settings*.json;'\
'workflow=*/skills/develop-issue/*;workflow=*/scripts/work-packages.sh;workflow=*/scripts/herdr-*.sh;'\
'workflow=*/roles/*;workflow=*/agents/*'
route_risk_cats=()
route_risk_globs=()
route_parent=()

route_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Exit 2 unless the value of the named knob is a positive integer of at most 9 digits.
route_check_int() {
  [[ "$2" =~ ^[1-9][0-9]{0,8}$ ]] || fail 2 "$1 must be a positive integer, got '$2'"
}

# Parses CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS (`;`-separated `<category>=<glob>`
# entries, empty entries ignored) into route_risk_cats and route_risk_globs.
# Exit 2 on an entry without `=`, with an unknown category or an empty glob.
route_parse_risk_paths() {
  local spec="${CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS:-}" entry cat glob
  local -a entries=()
  [[ -n "$(route_trim "$spec")" ]] || spec="$route_default_risk_paths"
  IFS=';' read -r -a entries <<<"$spec"
  route_risk_cats=()
  route_risk_globs=()
  for entry in ${entries[@]+"${entries[@]}"}; do
    entry="$(route_trim "$entry")"
    [[ -n "$entry" ]] || continue
    [[ "$entry" == *=* ]] \
      || fail 2 "CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS entry '$entry' must be <category>=<glob>"
    cat="$(route_trim "${entry%%=*}")"
    glob="$(route_trim "${entry#*=}")"
    case "$cat" in
      ci | migration | security | dependency | contract | workflow) ;;
      *) fail 2 "CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS entry '$entry' has an unknown category '$cat' (ci|migration|security|dependency|contract|workflow)" ;;
    esac
    [[ -n "$glob" ]] || fail 2 "CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS entry '$entry' has an empty glob"
    route_risk_cats+=("$cat")
    route_risk_globs+=("$glob")
  done
  [[ ${#route_risk_cats[@]} -gt 0 ]] \
    || fail 2 "CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS contains no <category>=<glob> entry"
}

# Prints the reason codes of one repository-relative path, space-separated and
# de-duplicated (an empty line when no risk glob matches). A glob is a bash
# pattern (`*` crosses `/`) matched case-insensitively; nocasematch is set only
# for the matcher and restored afterwards.
route_risk_codes() {
  local path="$1" i code="" codes="" restore
  restore="$(shopt -p nocasematch || true)"
  shopt -s nocasematch
  for i in "${!route_risk_cats[@]}"; do
    # shellcheck disable=SC2053 # the glob is intentionally unquoted
    if [[ "$path" == ${route_risk_globs[$i]} ]]; then
      case "${route_risk_cats[$i]}" in
        ci) code=RISK_PATH_CI ;;
        migration) code=RISK_PATH_MIGRATION ;;
        security) code=RISK_PATH_SECURITY ;;
        dependency) code=RISK_PATH_DEPENDENCY ;;
        contract) code=SHARED_CONTRACT_CHANGE ;;
        workflow) code=RISK_PATH_WORKFLOW ;;
      esac
      [[ " $codes " == *" $code "* ]] || codes+="${codes:+ }$code"
    fi
  done
  eval "$restore"
  printf '%s\n' "$codes"
}

# Value of the last `<key>:` line of the plan index, CR and blanks stripped.
route_index_value() {
  local line
  line="$(grep -E "^$1:" "$2" | tail -n 1 || true)"
  line="${line#"$1":}"
  line="${line//$'\r'/}"
  route_trim "$line"
}

# A changed path is repository-relative and normalized: no backslash, no
# whitespace, no leading `/` or drive letter, no `.`/`..` or empty segment and
# no trailing `/`.
route_valid_path() {
  local p="$1"
  if [[ -z "$p" || "$p" == *\\* || "$p" =~ [[:space:]] || "$p" == /* || "$p" =~ ^[A-Za-z]: \
    || "$p" == */ || "$p" == *//* || "/$p/" == */./* || "/$p/" == */../* ]]; then
    return 1
  fi
  return 0
}

# Root of a step in the union-find forest route_parent.
route_find() {
  local x="$1"
  while [[ "${route_parent[$x]}" != "$x" ]]; do x="${route_parent[$x]}"; done
  printf '%s' "$x"
}

# Routes a plan without any side effect and without starting an agent. It reads
# the last FILES: and STEPS: lines of the index plus plan/files.md and
# plan/steps.md next to it and evaluates every predicate each time: FILES
# against CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES (default 5); components (the first
# CLAUDE_ISSUE_SINGLE_MODE_COMPONENT_DEPTH directory segments, default 2, `.`
# for a root file) against CLAUDE_ISSUE_SINGLE_MODE_MAX_COMPONENTS (default 1);
# the risk globs; and step groups (steps linked by a common path) against
# CLAUDE_ISSUE_SINGLE_MODE_MAX_STEP_GROUPS (default 3). A missing, malformed or
# inconsistent signal yields UNKNOWN_SIGNAL and skips the path predicates, so a
# plan never takes the fast path by estimate. FILES values above 9 digits count
# as above the limit, which avoids an arithmetic overflow.
cmd_route() {
  local plan="${1:-}" max_files="${CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES:-5}"
  local max_components="${CLAUDE_ISSUE_SINGLE_MODE_MAX_COMPONENTS:-1}"
  local max_step_groups="${CLAUDE_ISSUE_SINGLE_MODE_MAX_STEP_GROUPS:-3}"
  local component_depth="${CLAUDE_ISSUE_SINGLE_MODE_COMPONENT_DEPTH:-2}"
  local plan_dir files_md steps_md files_value steps_value line path steps step first root other code
  local files_json=null components_json=null groups_json=null route decision comp i n take
  local over=0 unknown=0 multi=0 independent=0 headers=0 ncomp=0 groups=0 risk_found=" " comps=$'\n'
  local -a paths=() row_steps=() step_list=() segs=() reasons=()
  local hdr_re='^[|][[:space:]]*Path[[:space:]]*[|][[:space:]]*Steps[[:space:]]*[|][[:space:]]*$'
  local sep_re='^[|][[:space:]]*:?-{3,}:?[[:space:]]*[|][[:space:]]*:?-{3,}:?[[:space:]]*[|][[:space:]]*$'
  local row_re='^[|][[:space:]]*`([^`]*)`[[:space:]]*[|][[:space:]]*([0-9]+([[:space:]]*,[[:space:]]*[0-9]+)*)[[:space:]]*[|][[:space:]]*$'
  [[ $# -le 1 ]] || usage
  route_check_int CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES "$max_files"
  route_check_int CLAUDE_ISSUE_SINGLE_MODE_MAX_COMPONENTS "$max_components"
  route_check_int CLAUDE_ISSUE_SINGLE_MODE_MAX_STEP_GROUPS "$max_step_groups"
  route_check_int CLAUDE_ISSUE_SINGLE_MODE_COMPONENT_DEPTH "$component_depth"
  route_parse_risk_paths
  route_parent=()
  if [[ -z "$plan" ]]; then
    plan=".claude/worktrees/workflow/issue-$issue/plan.md"
  elif [[ "$plan" != /* && ! "$plan" =~ ^[A-Za-z]: ]]; then
    plan="$invocation_dir/$plan"
  fi
  [[ -f "$plan" ]] || fail 2 "plan $plan not found"
  plan_dir="$(dirname "$plan")"
  files_md="$plan_dir/plan/files.md"
  steps_md="$plan_dir/plan/steps.md"

  # 1. files
  files_value="$(route_index_value FILES "$plan")"
  if [[ ! "$files_value" =~ ^[1-9][0-9]*$ ]]; then
    unknown=1
  else
    files_json="$files_value"
    if [[ ${#files_value} -gt 9 ]] || (( files_value > max_files )); then over=1; fi
  fi
  steps_value="$(route_index_value STEPS "$plan")"
  [[ "$steps_value" =~ ^[1-9][0-9]{0,8}$ ]] || unknown=1

  # 5. unknown signals of plan/files.md and plan/steps.md
  if [[ ! -f "$files_md" || ! -f "$steps_md" ]]; then
    unknown=1
  else
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line//$'\r'/}"
      [[ "$line" == '|'* ]] || continue
      if [[ "$line" =~ $hdr_re ]]; then headers=$((headers + 1)); continue; fi
      if [[ "$line" =~ $sep_re ]]; then continue; fi
      if [[ ! "$line" =~ $row_re ]]; then unknown=1; continue; fi
      path="${BASH_REMATCH[1]}"
      steps="${BASH_REMATCH[2]//[[:space:]]/}"
      if ! route_valid_path "$path"; then unknown=1; continue; fi
      for other in ${paths[@]+"${paths[@]}"}; do
        [[ "$other" != "$path" ]] || unknown=1
      done
      IFS=',' read -r -a step_list <<<"$steps"
      for step in "${step_list[@]}"; do
        if [[ ! "$step" =~ ^[1-9][0-9]{0,8}$ ]]; then
          unknown=1
        elif [[ "$steps_value" =~ ^[1-9][0-9]{0,8}$ ]] && (( step > steps_value )); then
          unknown=1
        fi
      done
      grep -Fq -- "$path" "$steps_md" || unknown=1
      paths+=("$path")
      row_steps+=("$steps")
    done <"$files_md"
    [[ $headers -eq 1 ]] || unknown=1
    [[ "$files_json" != null && "${#paths[@]}" == "$files_value" ]] || unknown=1
  fi

  if [[ $unknown -eq 0 ]]; then
    for i in "${!paths[@]}"; do
      path="${paths[$i]}"
      # 2. components
      IFS='/' read -r -a segs <<<"$path"
      n=$((${#segs[@]} - 1))
      take=$((n < component_depth ? n : component_depth))
      comp=""
      for ((n = 0; n < take; n++)); do comp+="${comp:+/}${segs[$n]}"; done
      [[ -n "$comp" ]] || comp="."
      if [[ "$comps" != *$'\n'"$comp"$'\n'* ]]; then
        comps+="$comp"$'\n'
        ncomp=$((ncomp + 1))
      fi
      # 3. risk paths
      for code in $(route_risk_codes "$path"); do
        [[ "$risk_found" == *" $code "* ]] || risk_found+="$code "
      done
      # 4. topology: union-find over the steps that name a common path
      IFS=',' read -r -a step_list <<<"${row_steps[$i]}"
      first="${step_list[0]}"
      for step in "${step_list[@]}"; do
        [[ -n "${route_parent[$step]+x}" ]] || route_parent[$step]=$step
      done
      for step in "${step_list[@]}"; do
        root="$(route_find "$first")"
        other="$(route_find "$step")"
        if ((root < other)); then
          route_parent[$other]=$root
        elif ((other < root)); then
          route_parent[$root]=$other
        fi
      done
    done
    for step in "${!route_parent[@]}"; do
      [[ "${route_parent[$step]}" != "$step" ]] || groups=$((groups + 1))
    done
    components_json=$ncomp
    groups_json=$groups
    ((ncomp <= max_components)) || multi=1
    ((groups <= max_step_groups)) || independent=1
  fi

  [[ $over -eq 0 ]] || reasons+=(FILES_OVER_LIMIT)
  [[ $multi -eq 0 ]] || reasons+=(MULTI_COMPONENT)
  for code in RISK_PATH_CI RISK_PATH_MIGRATION RISK_PATH_SECURITY RISK_PATH_DEPENDENCY \
    SHARED_CONTRACT_CHANGE RISK_PATH_WORKFLOW; do
    [[ "$risk_found" != *" $code "* ]] || reasons+=("$code")
  done
  [[ $independent -eq 0 ]] || reasons+=(INDEPENDENT_STEPS)
  [[ $unknown -eq 0 ]] || reasons+=(UNKNOWN_SIGNAL)
  if [[ ${#reasons[@]} -eq 0 ]]; then
    route=single
    decision=SINGLE_FAST_PATH
    reasons=(FILES_WITHIN_LIMIT COMPONENTS_WITHIN_LIMIT NO_RISK_PATH STEP_GROUPS_WITHIN_LIMIT)
  else
    route=packages
    decision=WORK_PACKAGE_PLANNER
  fi
  printf '{"issue":%s,"route":"%s","decision":"%s","files":%s,"maxFiles":%s,"components":%s,"maxComponents":%s,"stepGroups":%s,"maxStepGroups":%s,"reasons":%s}\n' \
    "$issue" "$route" "$decision" "$files_json" "$max_files" "$components_json" "$max_components" \
    "$groups_json" "$max_step_groups" "$(json_array "${reasons[@]}")"
}

cmd_create() {
  local base_ref="${1:-}" id branch path entries=""
  [[ -n "$base_ref" && $# -ge 2 ]] || usage
  shift
  git rev-parse --verify --quiet "$base_ref^{commit}" >/dev/null || fail 2 "base ref $base_ref not found"
  for id in "$@"; do
    [[ "$id" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || fail 64 "package id '$id' must match [a-z0-9]+(-[a-z0-9]+)*"
    branch="issue/$issue-wp-$id"
    path="$worktree_root/wp-$id"
    branch_exists "$branch" && fail 4 "branch $branch already exists"
    [[ -e "$path" ]] && fail 4 "worktree path $path already exists"
  done
  mkdir -p "$worktree_root"
  for id in "$@"; do
    branch="issue/$issue-wp-$id"
    path="$worktree_root/wp-$id"
    git worktree add --quiet "$path" -b "$branch" "$base_ref"
    git config "branch.$branch.issueWorkflowBase" "$(git rev-parse "$base_ref^{commit}")"
    entries+="${entries:+,}{\"id\":\"$id\",\"branch\":\"$branch\",\"path\":\"$path\"}"
  done
  printf '{"issue":%s,"baseRef":"%s","baseCommit":"%s","packages":[%s]}\n' \
    "$issue" "$base_ref" "$(git rev-parse "$base_ref^{commit}")" "$entries"
}

# Print the package goal followed by its normalized owned paths.
package_lookup() {
  local manifest="$1" id="$2"
  WP_MANIFEST="$manifest" WP_SPEC_DIR="$(dirname "$manifest")/packages" WP_PACKAGE="$id" \
    WP_MAX_PATHS="${CLAUDE_ISSUE_MAX_PACKAGE_PATHS:-8}" WP_MAX_STEPS="${CLAUDE_ISSUE_MAX_PACKAGE_STEPS:-4}" \
    awk -v issue="$issue" "$waves_awk" "$manifest" - </dev/null
}

# Use the create base only while it remains in the package branch's history.
package_base() {
  local base_ref="$1" branch="$2" recorded
  recorded="$(git config --get "branch.$branch.issueWorkflowBase" || true)"
  if [[ -n "$recorded" ]] && git rev-parse --verify --quiet "$recorded^{commit}" >/dev/null \
    && git merge-base --is-ancestor "$recorded" "$branch"; then
    printf '%s\n' "$recorded"
  else
    printf '%s\n' "$base_ref"
  fi
}

# The manifest's waves already preserve package order inside each wave.
order_by_waves() {
  local manifest=".claude/worktrees/workflow/issue-$issue/packages.ini" id branch selected waves
  waves="$(WP_MANIFEST="$manifest" WP_SPEC_DIR="$(dirname "$manifest")/packages" \
    WP_MAX_PATHS="${CLAUDE_ISSUE_MAX_PACKAGE_PATHS:-8}" WP_MAX_STEPS="${CLAUDE_ISSUE_MAX_PACKAGE_STEPS:-4}" \
    awk -v issue="$issue" "$waves_awk" "$manifest" - </dev/null)" || return 3
  while IFS= read -r id; do
    branch="issue/$issue-wp-$id"
    for selected in "$@"; do
      if [[ "$selected" == "$branch" ]]; then printf '%s\n' "$branch"; break; fi
    done
  done < <(printf '%s\n' "$waves" | awk -F '"' '{
    tail = index($0, "],\"waves\":")
    if (tail) {
      n = split(substr($0, tail + 10), parts, "\"")
      for (i = 2; i <= n; i += 2) print parts[i]
    }
  }')
}

path_is_owned() {
  local path="$1" owned
  shift
  for owned in "$@"; do
    [[ "$path" == "$owned" || "$path" == "$owned/"* ]] && return 0
  done
  return 1
}

# Filter NUL-delimited paths on stdin, preserving their order and spelling.
out_of_scope_paths() {
  local path
  while IFS= read -r -d '' path; do
    if ! path_is_owned "$path" "$@"; then printf '%s\0' "$path"; fi
  done
}

validate_package_ownership() {
  local base_ref="$1" branch
  shift
  local manifest=".claude/worktrees/workflow/issue-$issue/packages.ini"
  local id lookup owns=() out_of_scope=() p list violations="" own_base
  [[ -f "$manifest" ]] || fail 2 "package manifest $manifest not found"
  for branch in "$@"; do
    branch_exists "$branch" || fail 2 "branch $branch not found"
    [[ "$branch" =~ ^issue/$issue-wp-([a-z0-9]+(-[a-z0-9]+)*)$ ]] \
      || fail 2 "branch $branch is not a package branch of issue $issue"
    id="${BASH_REMATCH[1]}"
    lookup="$(package_lookup "$manifest" "$id")" || exit 3
    own_base="$(package_base "$base_ref" "$branch")"
    mapfile -t owns < <(printf '%s\n' "$lookup" | tail -n +2 | sed '/^$/d')
    out_of_scope=()
    while IFS= read -r -d '' p; do
      out_of_scope+=("$p")
    done < <(git diff --name-only --no-renames -z "$own_base...$branch" -- | out_of_scope_paths "${owns[@]}")
    if [[ ${#out_of_scope[@]} -gt 0 ]]; then
      list=""
      for p in "${out_of_scope[@]}"; do list+="${list:+,}$(json_str "$p")"; done
      violations+="${violations:+,}$(json_str "$id"):[$list]"
    fi
  done
  if [[ -n "$violations" ]]; then
    printf '{"issue":%s,"blocked":true,"outOfScopePaths":{%s}}\n' "$issue" "$violations"
    fail 7 "package branches change paths outside their owned paths; nothing was merged"
  fi
}

validate_package_readiness() {
  local base_ref="$1" branch path own_base
  shift
  for branch in "$@"; do
    branch_exists "$branch" || fail 2 "branch $branch not found"
    path="$(worktree_of_branch "$branch")"
    if [[ -n "$path" ]] && ! worktree_is_clean "$path"; then
      fail 5 "package worktree $path ($branch) has uncommitted changes; commit them first"
    fi
    own_base="$(package_base "$base_ref" "$branch")"
    [[ "$(git rev-list --count "$own_base..$branch")" -gt 0 ]] || fail 5 "package branch $branch has no commits on top of $own_base"
  done
}

merge_packages() {
  local rebuilt="$1" branch conflicts merged=()
  shift
  for branch in "$@"; do
    if git -C "$integration_path" merge --no-ff --no-edit "$branch" >/dev/null 2>&1; then
      merged+=("$branch")
      continue
    fi
    conflicts="$(git -C "$integration_path" diff --name-only --diff-filter=U | tr '\n' ' ')"
    if [[ "$rebuilt" == true ]]; then
      printf '{"issue":%s,"conflict":true,"rebuilt":true,"integrationBranch":"%s","path":"%s","merged":%s,"conflictBranch":"%s","paths":%s}\n' \
        "$issue" "$integration_branch" "$integration_path" "$(json_array "${merged[@]+"${merged[@]}"}")" "$branch" \
        "$(json_array ${conflicts})"
    else
      printf '{"issue":%s,"conflict":true,"integrationBranch":"%s","path":"%s","merged":%s,"conflictBranch":"%s","paths":%s}\n' \
        "$issue" "$integration_branch" "$integration_path" "$(json_array "${merged[@]+"${merged[@]}"}")" "$branch" \
        "$(json_array ${conflicts})"
    fi
    fail 6 "merge conflict while merging $branch into $integration_branch; resolve it inside $integration_path and commit, then rerun merge for the remaining branches"
  done
  merged_packages="$(json_array "${merged[@]}")"
}

cmd_merge() {
  fence_guard "$issue" merge || exit $?
  local base_ref="${1:-}" head
  [[ -n "$base_ref" && $# -ge 2 ]] || usage
  shift
  git rev-parse --verify --quiet "$base_ref^{commit}" >/dev/null || fail 2 "base ref $base_ref not found"
  validate_package_ownership "$base_ref" "$@"

  if ! branch_exists "$integration_branch"; then
    mkdir -p "$worktree_root"
    git worktree add --quiet "$integration_path" -b "$integration_branch" "$base_ref"
  elif [[ -z "$(worktree_of_branch "$integration_branch")" ]]; then
    mkdir -p "$worktree_root"
    git worktree add --quiet "$integration_path" "$integration_branch"
  fi
  integration_path="$(worktree_of_branch "$integration_branch")"
  worktree_is_clean "$integration_path" \
    || fail 5 "integration worktree $integration_path has uncommitted changes or an unresolved merge"
  validate_package_readiness "$base_ref" "$@"
  merge_packages false "$@"
  head="$(git rev-parse "$integration_branch")"
  printf '{"issue":%s,"conflict":false,"integrationBranch":"%s","path":"%s","merged":%s,"head":"%s"}\n' \
    "$issue" "$integration_branch" "$integration_path" "$merged_packages" "$head"
  ledger_hook "$issue" checkpoint merge_complete --key "$head" --head "$head"
}

cmd_rebuild() {
  local base_ref="${1:-}" old_path ordered_text ordered=()
  [[ -n "$base_ref" && $# -ge 2 ]] || usage
  shift
  git rev-parse --verify --quiet "$base_ref^{commit}" >/dev/null || fail 2 "base ref $base_ref not found"
  validate_package_ownership "$base_ref" "$@"
  validate_package_readiness "$base_ref" "$@"
  ordered_text="$(order_by_waves "$@")" || exit 3
  mapfile -t ordered <<<"$ordered_text"

  old_path="$(worktree_of_branch "$integration_branch")"
  [[ "$old_path" != "$root" ]] || fail 2 "integration branch $integration_branch is checked out in the main working tree"
  if [[ -n "$old_path" ]]; then git worktree remove --force "$old_path" >/dev/null; fi
  git worktree prune
  if branch_exists "$integration_branch"; then git branch -D "$integration_branch" >/dev/null; fi
  mkdir -p "$worktree_root"
  git worktree add --quiet "$integration_path" -b "$integration_branch" "$base_ref"
  integration_path="$(worktree_of_branch "$integration_branch")"
  merge_packages true "${ordered[@]}"
  printf '{"issue":%s,"rebuilt":true,"integrationBranch":"%s","path":"%s","merged":%s,"head":"%s","base":"%s"}\n' \
    "$issue" "$integration_branch" "$integration_path" "$merged_packages" "$(git rev-parse "$integration_branch")" "$(git rev-parse "$base_ref^{commit}")"
}

squash_result_tree() {
  local target="$1" merge_base="$2"
  if [[ "$merge_base" == "$(git -C "$target" rev-parse HEAD)" ]]; then
    git rev-parse "$integration_branch^{tree}"
  else
    git -C "$target" merge-tree --write-tree HEAD "$integration_branch"
  fi
}

staged_is_own_squash() {
  local target="$1" merge_base="$2" changed="$3" squash_tree index_tree dirty overlap
  squash_tree="$(squash_result_tree "$target" "$merge_base")" || return 1
  index_tree="$(git -C "$target" write-tree)" || return 1
  [[ "$index_tree" == "$squash_tree" ]] || return 1
  dirty="$( { git -C "$target" diff --name-only; git -C "$target" ls-files --others --exclude-standard; } | sort -u)" || return 1
  overlap="$(comm -12 <(printf '%s\n' "$changed" | sed '/^$/d') <(printf '%s\n' "$dirty" | sed '/^$/d'))" || return 1
  [[ -z "$overlap" ]]
}

cmd_finalize() {
  fence_guard "$issue" finalize || exit $?
  local issue_branch="${1:-}" target current merge_base changed dirty overlap staged head resume=false
  [[ -n "$issue_branch" && $# -eq 1 ]] || usage
  branch_exists "$integration_branch" || fail 2 "integration branch $integration_branch not found; run merge first"
  target="$(worktree_of_branch "$issue_branch")"
  if [[ -z "$target" ]]; then
    current="$(git symbolic-ref --quiet --short HEAD || true)"
    fail 2 "main working tree is on '$current', expected issue branch $issue_branch"
  fi
  if [[ "$target" != "$root" ]]; then
    [[ -n "$target" ]] && is_auto_worktree "$target" \
      || fail 2 "issue branch $issue_branch must be checked out in the main or AUTO worktree of issue $issue"
  fi
  current="$(git -C "$target" symbolic-ref --quiet --short HEAD || true)"
  [[ "$current" == "$issue_branch" ]] || fail 2 "main working tree is on '$current', expected issue branch $issue_branch"

  merge_base="$(git -C "$target" merge-base HEAD "$integration_branch")"
  changed="$(git -C "$target" diff --name-only "$merge_base" "$integration_branch" | sort -u)"
  # An exact staged squash can be taken over after cleanup was interrupted.
  if [[ -n "$(git -C "$target" diff --cached --name-only)" ]]; then
    if staged_is_own_squash "$target" "$merge_base" "$changed"; then
      resume=true
    fi
  fi
  integration_path="$(worktree_of_branch "$integration_branch")"
  if [[ -z "$integration_path" ]]; then
    [[ "$resume" == true ]] || fail 2 "integration branch $integration_branch has no worktree"
  else
    worktree_is_clean "$integration_path" || fail 5 "integration worktree $integration_path is not clean"
  fi
  # A real merge refuses any other staged change.
  if [[ -n "$(git -C "$target" diff --cached --name-only)" && "$resume" != true ]]; then
    if [[ "$target" == "$root" ]]; then
      fail 7 "main working tree has staged changes; unstage or commit them before finalize"
    fi
    fail 7 "AUTO worktree has staged changes; unstage or commit them before finalize"
  fi
  if [[ "$resume" != true ]]; then
    dirty="$(git -C "$target" status --porcelain --untracked-files=all | sed -e 's/^...//' -e 's/.* -> //' | sort -u)"
    overlap="$(comm -12 <(printf '%s\n' "$changed") <(printf '%s\n' "$dirty") | sed '/^$/d')"
    if [[ -n "$overlap" ]]; then
      printf '{"issue":%s,"blocked":true,"overlap":%s}\n' "$issue" "$(json_array ${overlap})"
      if [[ "$target" == "$root" ]]; then
        fail 7 "main working tree has uncommitted changes in files the integration also changes; resolve manually"
      fi
      fail 7 "AUTO worktree has uncommitted changes in files the integration also changes; resolve manually"
    fi

    if ! git -C "$target" merge --squash "$integration_branch" >/dev/null 2>&1; then
      if [[ "$target" == "$root" ]]; then
        fail 6 "squash of $integration_branch into $issue_branch failed; inspect 'git status' in the main working tree"
      fi
      fail 6 "squash of $integration_branch into $issue_branch failed; inspect 'git status' in $target"
    fi
  fi
  staged="$(git -C "$target" diff --cached --name-only | tr '\n' ' ')"
  # delete_branches removes the integration branch, so its tip is read here.
  head="$(git rev-parse "$integration_branch")"
  remove_worktrees true
  delete_branches true
  printf '{"issue":%s,"issueBranch":"%s","squashedFrom":"%s","staged":%s,"removedWorktrees":%s,"deletedBranches":%s}\n' \
    "$issue" "$issue_branch" "$(git rev-parse "$merge_base")" "$(json_array ${staged})" "$removed_worktrees" "$deleted_branches"
  ledger_hook "$issue" checkpoint merge_complete --key final --head "$head"
}

cmd_cleanup() {
  local force=false
  if [[ "${1:-}" == "--force" ]]; then
    force=true
    shift
  fi
  [[ $# -eq 0 ]] || usage
  remove_worktrees "$force"
  delete_branches "$force"
  printf '{"issue":%s,"force":%s,"removedWorktrees":%s,"keptWorktrees":%s,"deletedBranches":%s,"keptBranches":%s}\n' \
    "$issue" "$force" "$removed_worktrees" "$kept_worktrees" "$deleted_branches" "$kept_branches"
}

cmd_status() {
  local branch path entries="" dirty
  [[ $# -eq 0 ]] || usage
  while read -r branch; do
    [[ -n "$branch" ]] || continue
    branch_exists "$branch" || continue
    path="$(worktree_of_branch "$branch")"
    dirty=false
    if [[ -n "$path" ]] && ! worktree_is_clean "$path"; then
      dirty=true
    fi
    entries+="${entries:+,}{\"branch\":\"$branch\",\"path\":\"$path\",\"head\":\"$(git rev-parse "$branch")\",\"dirty\":$dirty}"
  done < <(printf '%s\n' "$integration_branch"; package_branches)
  printf '{"issue":%s,"entries":[%s]}\n' "$issue" "$entries"
}

# Stages and commits the owned paths of one package in its worktree (see header).
cmd_commit() {
  local id="${1:-}" report="" trailers=() manifest=".claude/worktrees/workflow/issue-$issue/packages.ini"
  local lookup goal owns=() branch path current line value message subject entry xy p
  local changed=() out_of_scope=() stage=() owned
  [[ "$id" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || usage
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --report) [[ $# -ge 2 ]] || usage; report="$2"; shift 2 ;;
      --trailer) [[ $# -ge 2 ]] || usage; trailers+=("$2"); shift 2 ;;
      *) usage ;;
    esac
  done
  [[ -n "$report" ]] || usage
  [[ "$report" == /* || "$report" =~ ^[A-Za-z]: ]] || report="$invocation_dir/$report"

  [[ -f "$manifest" ]] || fail 2 "package manifest $manifest not found"
  lookup="$(package_lookup "$manifest" "$id")" || exit 3
  goal="$(printf '%s\n' "$lookup" | sed -n 1p)"
  mapfile -t owns < <(printf '%s\n' "$lookup" | tail -n +2 | sed '/^$/d')

  branch="issue/$issue-wp-$id"
  path="$worktree_root/wp-$id"
  [[ -d "$path" ]] || fail 2 "package worktree $path not found"
  current="$(git -C "$path" symbolic-ref --quiet --short HEAD || true)"
  [[ "$current" == "$branch" ]] || fail 2 "package worktree $path is on '$current', expected $branch"

  [[ -f "$report" ]] || fail 2 "report $report not found"
  line="$(tr -d '\r' <"$report" | grep -E '^IMPLEMENTATION_STATUS:' | tail -n 1 || true)"
  value="${line#IMPLEMENTATION_STATUS:}"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  [[ "$value" == "READY_FOR_MERGE" ]] || fail 5 "report $report is not READY_FOR_MERGE (got '${value:-none}')"

  # Porcelain -z: "XY path", a rename or copy is followed by its source path as its own entry.
  while IFS= read -r -d '' entry; do
    xy="${entry:0:2}"
    changed+=("${entry:3}")
    if [[ "$xy" == *[RC]* ]]; then
      IFS= read -r -d '' entry || true
      changed+=("$entry")
    fi
  done < <(git -C "$path" status --porcelain -z --untracked-files=all)
  for p in "${changed[@]+"${changed[@]}"}"; do
    path_is_owned "$p" "${owns[@]}" || out_of_scope+=("$p")
  done
  if [[ ${#out_of_scope[@]} -gt 0 ]]; then
    local list=""
    for p in "${out_of_scope[@]}"; do list+="${list:+,}$(json_str "$p")"; done
    printf '{"issue":%s,"package":"%s","blocked":true,"outOfScopePaths":[%s]}\n' "$issue" "$id" "$list"
    fail 7 "package worktree $path has changes outside the owned paths of [$id]; nothing was staged"
  fi
  if [[ ${#changed[@]} -eq 0 ]]; then
    printf '{"issue":%s,"package":"%s","committed":false,"commit":"%s"}\n' "$issue" "$id" "$(git -C "$path" rev-parse HEAD)"
    return 0
  fi

  # Only owned paths git still knows (on disk or in the index) are valid pathspecs.
  for owned in "${owns[@]}"; do
    if [[ -e "$path/$owned" || -n "$(git -C "$path" --literal-pathspecs ls-files -- "$owned")" ]]; then
      stage+=("$owned")
    fi
  done
  [[ ${#stage[@]} -eq 0 ]] || git -C "$path" --literal-pathspecs add -A -- "${stage[@]}"

  line="$(tr -d '\r' <"$report" | grep -E '^COMMIT_MESSAGE:' | tail -n 1 || true)"
  subject="${line#COMMIT_MESSAGE:}"
  subject="${subject#"${subject%%[![:space:]]*}"}"
  subject="${subject%"${subject##*[![:space:]]}"}"
  if [[ -z "$subject" ]]; then
    subject="feat(wp-$id): $goal"
    subject="${subject:0:72}"
    subject="${subject%"${subject##*[![:space:]]}"}"
  fi
  message="$subject"
  if [[ ${#trailers[@]} -gt 0 ]]; then
    message+=$'\n'
    for line in "${trailers[@]}"; do message+=$'\n'"$line"; done
  fi
  printf '%s\n' "$message" | git -C "$path" commit -q --cleanup=verbatim -F - >/dev/null \
    || fail 5 "git commit failed in $path"
  printf '{"issue":%s,"package":"%s","committed":true,"commit":"%s"}\n' "$issue" "$id" "$(git -C "$path" rev-parse HEAD)"
}

case "$command_name" in
  waves) cmd_waves "$@" ;;
  create) cmd_create "$@" ;;
  merge) cmd_merge "$@" ;;
  rebuild) cmd_rebuild "$@" ;;
  finalize) cmd_finalize "$@" ;;
  cleanup) cmd_cleanup "$@" ;;
  status) cmd_status "$@" ;;
  commit) cmd_commit "$@" ;;
  route) cmd_route "$@" ;;
  *) usage ;;
esac
