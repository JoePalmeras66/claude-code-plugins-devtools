#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
matrix_default="$script_dir/../audit/neutrality-matrix.json"
command -v jq >/dev/null 2>&1 || { echo 'neutrality-matrix: jq is required' >&2; exit 2; }

usage() { echo 'usage: neutrality-matrix.sh check|render|scan|remote-check [matrix.json]' >&2; exit 2; }
[[ $# -ge 1 && $# -le 2 ]] || usage
operation="$1"
matrix="${2:-$matrix_default}"

check_matrix() {
  local violations
  violations="$(jq -r '
    def cats: ["STACK_NEUTRAL","STACK_SPECIFIC_EXAMPLE_ONLY","INTERNAL_IMPLEMENTATION_ONLY","OPEN_CORE_COUPLING","HISTORICAL_CORE_COUPLING","NEEDS_MULTI_STACK_PROOF"];
    def stacks: ["python","java","rust","js-ts","go","dotnet","other","shell-internal","shell-project"];
    def bad($rule;$detail): "neutrality-matrix: \($rule): \($detail)";
    . as $m | ($m.issues // []) as $rows |
    [
      if .schemaVersion != 1 then bad("schemaVersion";"expected 1") else empty end,
      if .categories != cats then bad("categories";"canonical six required") else empty end,
      if (["python","java","rust","js-ts"] - (.referenceStacks // [])) != [] then bad("referenceStacks";"missing reference stack") else empty end,
      if ($rows | map(.issue)) != ($rows | map(.issue) | sort) then bad("issue_order";"issues must be sorted") else empty end,
      if ($rows | map(.issue) | unique | length) != ($rows | length) then bad("duplicate_issue";"issue numbers must be unique") else empty end,
      if .snapshot.total != ($rows|length) or .snapshot.open != ([$rows[]|select(.state=="OPEN")]|length) or .snapshot.closed != ([$rows[]|select(.state=="CLOSED")]|length) then bad("snapshot";"counts differ from rows") else empty end,
      ($rows[] | . as $r | (.issue|tostring) as $id |
        if (.categories|type) != "array" or (.categories|length)==0 or ((.categories|unique|length) != (.categories|length)) then bad("row_categories";$id) else empty end,
        if [(.categories // [])[] | select(. as $c | cats | index($c) | not)] != [] then bad("unknown_category";$id) else empty end,
        if [(.stacks // [])[] | select(. as $s | stacks | index($s) | not)] != [] then bad("unknown_stack";$id) else empty end,
        if (.categories|index("STACK_NEUTRAL")) != null and ([.categories[]|select(endswith("_CORE_COUPLING") or .=="NEEDS_MULTI_STACK_PROOF")]|length)>0 then bad("neutral_conflict";$id) else empty end,
        if .state=="CLOSED" and (.categories|index("OPEN_CORE_COUPLING")) != null then bad("coupling_state";$id) else empty end,
        if .state=="OPEN" and (.categories|index("HISTORICAL_CORE_COUPLING")) != null then bad("coupling_state";$id) else empty end,
        if ([.categories[]|select(endswith("_CORE_COUPLING") or .=="NEEDS_MULTI_STACK_PROOF")]|length)>0 and (.followUpRequired != true or (.targetIssue|type)!="number" or (.targetIssue|floor)!=.targetIssue) then bad("follow_up";$id) else empty end,
        if .targetIssue != null and (.targetIssue == .issue or ([ $rows[] | select(.issue == $r.targetIssue and .state == "OPEN") ]|length)==0) then bad("target_open";$id) else empty end,
        if .followUpRequired == false and .targetIssue != null then bad("target_unneeded";$id) else empty end,
        if ([.categories[]|select(endswith("_CORE_COUPLING"))]|length)>0 and ([.stacks[]|select(.!="shell-internal")]|length)==0 then bad("shell_internal_only";$id) else empty end,
        if (.evidence|type)!="string" or (.evidence|length)==0 or (.evidence|length)>200 then bad("evidence";$id) else empty end,
        if (.contentSha|type)!="string" or (.contentSha|test("^[0-9a-f]{64}$")|not) then bad("contentSha";$id) else empty end
      )
    ] | .[]' "$matrix")" || { echo 'neutrality-matrix: json: invalid matrix' >&2; return 1; }
  if [[ -n "$violations" ]]; then printf '%s\n' "$violations"; return 1; fi
  jq -r '"neutrality-matrix: OK \(.snapshot.total) issues (\(.snapshot.open) open, \(.snapshot.closed) closed)"' "$matrix"
}

render_matrix() {
  jq -r '
    def esc: tostring | gsub("\\|";"\\\\|") | gsub("[\r\n]+";" ");
    def table($state):
      "## \(if $state=="OPEN" then "Open" else "Closed" end) issues", "",
      "| Issue | State | Categories | Stacks | Evidence | Affected core contract | Follow-up | Target issue |",
      "|---|---|---|---|---|---|---|---|",
      (.issues[] | select(.state==$state) | "| #\(.issue) | \(.state) | \(.categories|join(", ")|esc) | \(.stacks|join(", ")|esc) | \(.evidence|esc) | \(.affectedCoreContract|esc) | \(.followUpRequired) | \(if .targetIssue==null then "-" else "#\(.targetIssue)" end) |"), "";
    "# Language and build system neutrality matrix", "",
    "Repository: \(.repository)  ", "Snapshot: \(.generatedAt)  ",
    "Reference stacks: \(.referenceStacks|join(", "))", "",
    "## Category legend", "",
    (.categories[] | "- `\(.)`"), "",
    "## Classification rules", "",
    "Plugin-internal Bash and shell scripts are implementation details, not project-language coupling. A shell-project test contract can be coupling. Stack examples and incident evidence alone do not establish core coupling.", "",
    "## Summary", "",
    "| State | Category | Count |", "|---|---|---:|",
    (. as $m | ("OPEN","CLOSED") as $state | $m.categories[] as $category | "| \($state) | \($category) | \([$m.issues[]|select(.state==$state and (.categories|index($category))!=null)]|length) |"), "",
    table("OPEN"), table("CLOSED")
  ' "$matrix" | tr -d '\r'
}

remote_issues() {
  local repo="${CLAUDE_ISSUE_REPO:-}"
  [[ -n "$repo" ]] || repo="$(gh repo view --json nameWithOwner -q .nameWithOwner)"
  gh issue list --repo "$repo" --state all --limit 10000 --json number,state,title,body
}

remote_rows() {
  local issue sha
  remote_issues | jq -c '.[]' | while IFS= read -r issue; do
    sha="$(jq -j '.title + "\n" + (.body // "")' <<<"$issue" | tr -d '\r' | sha256sum | cut -d' ' -f1)"
    jq -c --arg sha "$sha" '{issue:.number,state,title,body,contentSha:$sha}' <<<"$issue"
  done | jq -s 'sort_by(.issue)'
}

case "$operation" in
  check) check_matrix ;;
  render) render_matrix ;;
  scan)
    remote_rows | jq -c '[.[] | . as $r | ((.title+" "+.body)|ascii_downcase) as $text |
      {issue,state,title,contentSha,hits:([
        {stack:"python",re:"python|pytest"},{stack:"java",re:"java|spring|gradle|maven"},
        {stack:"rust",re:"rust|cargo"},{stack:"js-ts",re:"js/ts|javascript|typescript|npm|pnpm|jest|vitest|playwright"},
        {stack:"go",re:"golang|\\bgo\\b"},{stack:"dotnet",re:"dotnet|\\.net"},
        {stack:"shell-internal",re:"bash|shell"}
      ] | map(. as $pattern | select($text|test($pattern.re))|.stack))}]'
    ;;
  remote-check)
    remote_file="$(mktemp)"
    diagnostics_file="$(mktemp)"
    trap 'rm -f -- "$remote_file" "$diagnostics_file"' EXIT
    remote_rows > "$remote_file"
    jq -nr --slurpfile remote "$remote_file" --slurpfile m "$matrix" '
      ($remote[0]) as $remote | ($m[0].issues) as $local | [
        ($local[] | select(.issue as $n | [$remote[].issue] | index($n) == null) | "MISSING \(.issue)"),
        ($remote[] | select(.issue as $n | [$local[].issue] | index($n) == null) | "EXTRA \(.issue)"),
        ($local[] as $l | $remote[] | select(.issue==$l.issue) |
          if $l.state=="CLOSED" and .contentSha!=$l.contentSha then "CLOSED_MUTATED \(.issue)" else empty end,
          if .state!=$l.state then "STATE_DRIFT \(.issue) \($l.state)->\(.state)" else empty end,
          if $l.state=="OPEN" and .contentSha!=$l.contentSha then "OPEN_EDITED \(.issue)" else empty end)
      ] | .[]' > "$diagnostics_file"
    failed=0
    while IFS= read -r line; do
      printf '%s\n' "$line"
      case "$line" in MISSING*|EXTRA*|CLOSED_MUTATED*) failed=1;; esac
    done < "$diagnostics_file"
    if (( failed )); then exit 1; fi
    jq -r '"neutrality-matrix: REMOTE OK \(length) issues"' "$remote_file"
    ;;
  *) usage ;;
esac
