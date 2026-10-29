#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
plugin_root="${COMPLIANCE_PLUGIN_ROOT:-$(cd "$script_dir/.." && pwd)}"
command -v jq >/dev/null 2>&1 || { echo 'compliance-matrix: jq is required' >&2; exit 2; }
usage() { echo 'usage: compliance-matrix.sh check|render|inventory|links [matrix.json]' >&2; exit 2; }
[[ $# -ge 1 && $# -le 2 ]] || usage
operation="$1"
matrix="${2:-$script_dir/../audit/compliance-matrix.json}"

check_matrix() {
  local violations
  violations="$(jq -r --arg root "$plugin_root" '
    def statuses: ["COMPLIANT","UPDATE_REQUIRED","EXPLICIT_EXCEPTION"];
    def scopes: ["agent-skills-standard","claude-code-extension","anthropic-engineering"];
    def dimensions: ["frontmatter","discovery_invocation","progressive_disclosure","reference_structure","degrees_of_freedom","script_dependency","tool_permission","subagent_focus","hook_plugin_semantics","eval_coverage","safety_workflow_exception"];
    def date: type=="string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$");
    def filled: type=="string" and length>0;
    def bad($rule;$detail): "compliance-matrix: \($rule): \($detail)";
    . as $m | (.rows // []) as $rows | (.artifacts // []) as $arts |
    [
      if .schemaVersion!=1 then bad("schemaVersion";"expected 1") else empty end,
      if .statuses!=statuses then bad("statuses";"canonical enum required") else empty end,
      if (.verified_at|date|not) then bad("verified_at";"YYYY-MM-DD required") else empty end,
      if ([$rows[].id]|unique|length)!=($rows|length) then bad("duplicate_id";"row ids must be unique") else empty end,
      (.skillDisclosure as $g |
        if ($g|type)!="object" then bad("skill_disclosure";"skillDisclosure guideline required")
        elif ([$g.maxCoreBytes,$g.maxCoreLines,$g.maxReferenceDepth] | any((type)!="number" or . < 1)) then bad("skill_disclosure";"maxCoreBytes, maxCoreLines and maxReferenceDepth must be positive numbers")
        elif ($g.triggerPrefix|filled|not) or ($g.loadTags|type)!="array" or ($g.loadTags|index("always"))==null then bad("skill_disclosure";"triggerPrefix and loadTags with always required")
        elif ([$m.sources[]|select(.authority=="official")|.url]|index($g.source_url))==null then bad("skill_disclosure";"source_url must be an official source")
        else empty end),
      if ([$rows[].scope]|index("agent-skills-standard"))==null or ([$rows[].scope]|index("claude-code-extension"))==null then bad("scope_split";"standard and extension rows required") else empty end,
      ($arts[] | . as $a | if ([$rows[]|select(.artifact==$a.path)]|length)==0 then bad("artifact_coverage";$a.path) else empty end),
      ($arts[] | select(.kind=="skill") | .path as $p | ["frontmatter","discovery_invocation","progressive_disclosure"][] as $d | if ([$rows[]|select(.artifact==$p and .dimension==$d)]|length)==0 then bad("artifact_coverage";"\($p) \($d)") else empty end),
      ($arts[] | select(.kind=="agent") | .path as $p | ["tool_permission","subagent_focus"][] as $d | if ([$rows[]|select(.artifact==$p and .dimension==$d)]|length)==0 then bad("artifact_coverage";"\($p) \($d)") else empty end),
      ($arts[] | select(.kind=="agent") | .path as $p | ["permissionMode","hooks","mcpServers"][] as $field | if ([$rows[]|select(.artifact==$p and .dimension=="hook_plugin_semantics" and (.guidance_rule|contains($field)) and (.evidence|contains("herdr-agent.sh")))]|length)!=1 then bad("artifact_coverage";"\($p) \($field) semantics") else empty end),
      ($rows[] | . as $r | (.id // "<missing>") as $id |
        if (["id","artifact","dimension","scope","guidance_rule","source_url","source_checked_at","status","evidence","recommended_action"] | any(. as $k | ($r[$k]|filled|not))) or ($r|has("target_issue")|not) or ($r.secondary_urls|type)!="array" then bad("row_fields";$id) else empty end,
        if (statuses|index($r.status))==null then bad("unknown_status";$id) else empty end,
        if (scopes|index($r.scope))==null then bad("unknown_scope";$id) else empty end,
        if (dimensions|index($r.dimension))==null then bad("unknown_dimension";$id) else empty end,
        if ([$arts[].path]|index($r.artifact))==null then bad("unknown_artifact";$id) else empty end,
        if ([$m.sources[]|select(.authority=="official")|.url]|index($r.source_url))==null then bad("source_official";$id) else empty end,
        if ([$r.secondary_urls[]? | select(. as $u | [$m.sources[]|select(.url==$u and .authority=="secondary")]|length==0)]|length)>0 then bad("secondary_only";$id) else empty end,
        if ($r.source_checked_at|date|not) or ($r.source_checked_at > $m.verified_at) then bad("source_checked_at";$id) else empty end,
        if ($r.status=="UPDATE_REQUIRED" and (($r.target_issue|type)!="number" or ([$m.targetIssues[]]|index($r.target_issue))==null)) or ($r.status=="COMPLIANT" and $r.target_issue!=null) then bad("target_issue";$id) else empty end,
        if $r.status=="EXPLICIT_EXCEPTION" and (([$r.rationale,$r.risk,$r.regression_test]|map(select(filled|not))|length)>0 or ($r.regression_test|type)!="string" or ($r.regression_test|startswith("tests/")|not)) then bad("exception_fields";$id) else empty end,
        if ($r.evidence|type)!="string" or ($r.evidence|length)<1 or ($r.evidence|length)>300 then bad("evidence";$id) else empty end
      )
    ] | .[]' "$matrix")" || { echo 'compliance-matrix: json: invalid matrix' >&2; return 1; }
  # File existence is checked by Bash so the jq program remains portable across jq builds.
  while IFS=$'\t' read -r id regression_test; do
    [[ -f "$plugin_root/$regression_test" ]] || violations+="${violations:+$'\n'}compliance-matrix: exception_fields: $id missing $regression_test"
  done < <(jq -r '.rows[] | select(.status=="EXPLICIT_EXCEPTION" and (.regression_test|type)=="string" and (.regression_test|startswith("tests/"))) | [.id,.regression_test] | @tsv' "$matrix" | tr -d '\r')
  if [[ -n "$violations" ]]; then printf '%s\n' "$violations"; return 1; fi
  jq -r '"compliance-matrix: OK \(.rows|length) rows, \(.artifacts|length) artifacts (verified_at \(.verified_at))"' "$matrix"
}

inventory_matrix() {
  local expected actual kind path missing=0
  expected="$(jq -r '.artifacts[].path' "$matrix" | tr -d '\r' | LC_ALL=C sort -u)"
  actual="$(cd "$plugin_root" && { find skills -mindepth 2 -maxdepth 2 -name SKILL.md -type f; find agents roles -mindepth 1 -maxdepth 1 -name '*.md' -type f; })"
  actual="$(printf '%s\n' "$actual" | sed 's#^\./##;s#\\#/#g' | LC_ALL=C sort -u)"
  while IFS= read -r path; do [[ -z "$path" ]] || { grep -Fxq -- "$path" <<<"$actual" || { echo "MISSING $path"; missing=1; }; }; done <<<"$expected"
  while IFS= read -r path; do [[ -z "$path" ]] || { grep -Fxq -- "$path" <<<"$expected" || { echo "EXTRA $path"; missing=1; }; }; done <<<"$actual"
  (( missing == 0 )) || return 1
  jq -r '"compliance-matrix: INVENTORY OK \([.artifacts[]|select(.kind=="skill")]|length) skills, \([.artifacts[]|select(.kind=="agent")]|length) agents, \([.artifacts[]|select(.kind=="role")]|length) roles"' "$matrix"
}

render_matrix() {
  jq -r '
    def esc: (if .==null then "-" elif type=="array" then join(", ") else tostring end) | gsub("\\|";"\\\\|") | gsub("[\r\n]+";" ");
    def countrows($kind;$status): . as $m | [$m.rows[] | . as $r | select(.status==$status and ([$m.artifacts[]|select(.kind==$kind)|.path]|index($r.artifact)!=null))] | length;
    def table($kind):
      "## \($kind|ascii_upcase) rows", "",
      "| ID | Artifact | Dimension | Scope | Guidance rule | Source URL | Checked | Secondary URLs | Status | Evidence | Recommended action | Target issue | Rationale | Risk | Regression test |",
      "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|",
      (. as $m | .rows[] | . as $r | select([$m.artifacts[]|select(.kind==$kind)|.path]|index($r.artifact)!=null) |
       "| \(.id|esc) | \(.artifact|esc) | \(.dimension|esc) | \(.scope|esc) | \(.guidance_rule|esc) | \(.source_url|esc) | \(.source_checked_at|esc) | \(.secondary_urls|esc) | \(.status|esc) | \(.evidence|esc) | \(.recommended_action|esc) | \(if .target_issue==null then "-" else "#\(.target_issue)" end) | \(.rationale|esc) | \(.risk|esc) | \(.regression_test|esc) |"), "";
    "# Anthropic compliance matrix", "", "Repository: \(.repository|esc)  ", "Verified: \(.verified_at)", "",
    "Re-run: `bash plugins/issue-workflow/scripts/compliance-matrix.sh inventory` and `bash plugins/issue-workflow/scripts/compliance-matrix.sh check`.", "",
    "## Sources", "", "| URL | Authority | Scope |", "|---|---|---|",
    (.sources[] | "| \(.url|esc) | \(.authority|esc) | \(.scope|esc) |"), "",
    "## Status legend", "", "- `COMPLIANT`: current artifact follows guidance.", "- `UPDATE_REQUIRED`: tracked by target issue.", "- `EXPLICIT_EXCEPTION`: documented reason, risk, and regression test.", "",
    "## Scope legend", "", "- `agent-skills-standard`: portable Agent Skills guidance.", "- `claude-code-extension`: Claude Code specific behavior.", "- `anthropic-engineering`: Anthropic engineering guidance.", "",
    (.skillDisclosure as $g | "## Skill size guideline", "",
     "Source: \($g.source_url|esc)", "",
     "- Core `SKILL.md`: at most \($g.maxCoreBytes) bytes and \($g.maxCoreLines) lines.",
     "- References: `skills/<skill>/references/<name>.md`, at most \($g.maxReferenceDepth) level below `SKILL.md`, no link to another reference.",
     "- Each reference is linked by exactly one trigger line starting with `\($g.triggerPrefix|esc)` and ending in `<!-- load: <tag>[,<tag>] -->`.",
     "- Load tags: \($g.loadTags|map("`\(.)`")|join(", ")).",
     "- Enforced by `tests/test-skill-disclosure.sh`.", ""),
    "## Summary", "", "| Kind | COMPLIANT | UPDATE_REQUIRED | EXPLICIT_EXCEPTION |", "|---|---:|---:|---:|",
    (. as $m | ("skill","agent","role") as $kind | "| \($kind) | \($m|countrows($kind;"COMPLIANT")) | \($m|countrows($kind;"UPDATE_REQUIRED")) | \($m|countrows($kind;"EXPLICIT_EXCEPTION")) |"), "",
    table("skill"), table("agent"), table("role")
  ' "$matrix" | tr -d '\r'
}

links_matrix() {
  local url authority code failed=0 count=0
  while IFS=$'\t' read -r url authority; do
    code="$(curl -sSIL -o /dev/null -w '%{http_code}' --max-time 20 "$url")" || code=000
    echo "LINK $code $url"
    ((count+=1))
    if [[ "$authority" == official && ! "$code" =~ ^[23][0-9][0-9]$ ]]; then failed=1; fi
  done < <(jq -r '.sources | unique_by(.url)[] | [.url,.authority] | @tsv' "$matrix" | tr -d '\r')
  (( failed == 0 )) || return 1
  echo "compliance-matrix: LINKS OK $count"
}

case "$operation" in
  check) check_matrix ;;
  inventory) inventory_matrix ;;
  render) render_matrix ;;
  links) links_matrix ;;
  *) usage ;;
esac
