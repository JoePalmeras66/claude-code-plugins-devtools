#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
script="$plugin_root/scripts/compliance-matrix.sh"
matrix="$plugin_root/audit/compliance-matrix.json"
markdown="$plugin_root/audit/compliance-matrix.md"
command -v jq >/dev/null || { echo 'jq is required' >&2; exit 2; }
tmp="$(fixture_tmpdir compliance-matrix)"
trap 'rm -rf -- "$tmp"' EXIT

fail() { echo "not ok - $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

bash "$script" check "$matrix" > "$tmp/check.out" || fail 'committed matrix check'
expected="$(jq -r '"compliance-matrix: OK \(.rows|length) rows, \(.artifacts|length) artifacts (verified_at \(.verified_at))"' "$matrix")"
grep -Fxq "$expected" "$tmp/check.out" || fail 'committed check success line'
pass 'committed matrix check'

bash "$script" render "$matrix" > "$tmp/render.md" || fail 'render command'
cmp -s "$markdown" "$tmp/render.md" || fail 'rendered Markdown differs'
pass 'render sync'

bash "$script" inventory "$matrix" > "$tmp/inventory.out" || fail 'committed inventory'
grep -Fxq 'compliance-matrix: INVENTORY OK 5 skills, 8 agents, 8 roles' "$tmp/inventory.out" || fail 'inventory success line'
pass 'inventory of committed plugin'

inventory_root="$tmp/plugin"
cp -R "$plugin_root" "$inventory_root"
printf 'extra agent\n' > "$inventory_root/agents/extra.md"
rm -- "$inventory_root/skills/atomic-commits-and-open-PR/SKILL.md"
rc=0
COMPLIANCE_PLUGIN_ROOT="$inventory_root" bash "$script" inventory "$matrix" > "$tmp/inventory-bad.out" 2>&1 || rc=$?
[[ $rc == 1 ]] || fail "inventory mismatch exit $rc"
grep -Fxq 'EXTRA agents/extra.md' "$tmp/inventory-bad.out" || fail 'extra agent diagnostic'
grep -Fxq 'MISSING skills/atomic-commits-and-open-PR/SKILL.md' "$tmp/inventory-bad.out" || fail 'missing skill diagnostic'
pass 'inventory extra and missing artifacts'

jq -e '
  .statuses == ["COMPLIANT","UPDATE_REQUIRED","EXPLICIT_EXCEPTION"] and
  ([.rows[].status] | all(. == "COMPLIANT" or . == "UPDATE_REQUIRED" or . == "EXPLICIT_EXCEPTION")) and
  ([.rows[] | select(.status == "UPDATE_REQUIRED") | .target_issue] | all(. >= 109 and . <= 115)) and
  ([.rows[] | select(.status == "EXPLICIT_EXCEPTION")] | all((.rationale | type == "string" and length > 0) and (.risk | type == "string" and length > 0) and (.regression_test | type == "string" and length > 0))) and
  ([.rows[].source_url] | all(test("mindstudio"; "i") | not)) and
  ([.rows[].scope] | index("agent-skills-standard") != null and index("claude-code-extension") != null) and
  (.verified_at | type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) and
  ([.rows[] | select(.dimension == "hook_plugin_semantics")] | length == 24) and
  ([.rows[] | select(.dimension == "hook_plugin_semantics") | .artifact] | group_by(.) | length == 8 and all(.[]; length == 3))
' "$matrix" > /dev/null || fail 'matrix data invariants'
pass 'statuses, traceability, sources, scopes, date, and hook rows'

grep -Fq -- '--agent "issue-workflow:$role"' "$plugin_root/scripts/herdr-agent.sh" || fail 'Herdr agent qualification regression'
grep -Fq -- '--permission-mode' "$plugin_root/scripts/herdr-agent.sh" || fail 'Herdr permission mode regression'
pass 'Herdr invocation regression'

negative() {
  local label="$1" filter="$2" rule="$3" rc=0
  jq "$filter" "$matrix" > "$tmp/bad.json" || fail "$label fixture"
  bash "$script" check "$tmp/bad.json" > "$tmp/bad.out" 2>&1 || rc=$?
  [[ $rc == 1 ]] || fail "$label exit $rc"
  grep -Fq "compliance-matrix: $rule:" "$tmp/bad.out" || fail "$label rule $rule"
}
negative 'unknown status' '.rows[0].status="UNKNOWN"' unknown_status
negative 'untracked update' '(.rows[] | select(.status=="UPDATE_REQUIRED") | .target_issue)=999' target_issue
negative 'exception without rationale' '(.rows[] | select(.status=="EXPLICIT_EXCEPTION") | .rationale)=""' exception_fields
negative 'secondary source as primary' '.rows[0].source_url="https://www.mindstudio.ai/"' source_official
negative 'unknown artifact' '.rows[0].artifact="agents/unknown.md"' unknown_artifact
negative 'uncovered artifact' '.rows |= map(select(.artifact!="skills/atomic-commits-and-open-PR/SKILL.md"))' artifact_coverage
negative 'invalid verification date' '.verified_at="invalid"' verified_at
negative 'missing skill size guideline' 'del(.skillDisclosure)' skill_disclosure
negative 'invalid skill size guideline' '.skillDisclosure.maxCoreBytes=0' skill_disclosure
pass 'negative check rules'

mkdir -p "$tmp/bin"
export COMPLIANCE_FAKE_CURL_LOG="$tmp/curl.calls"
cat > "$tmp/bin/curl" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
printf 'curl' >> "$COMPLIANCE_FAKE_CURL_LOG"
printf ' %s' "$@" >> "$COMPLIANCE_FAKE_CURL_LOG"
printf '\n' >> "$COMPLIANCE_FAKE_CURL_LOG"
if [[ ${*: -1} == "${COMPLIANCE_FAKE_404_URL:-}" ]]; then
  printf '404'
else
  printf '200'
fi
FAKE
chmod +x "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH"
source_count="$(jq '[.sources[].url] | unique | length' "$matrix")"
bash "$script" links "$matrix" > "$tmp/links.out" || fail 'all-200 links'
grep -Fxq "compliance-matrix: LINKS OK $source_count" "$tmp/links.out" || fail 'links success line'
[[ $(grep -c '^LINK 200 ' "$tmp/links.out") -eq $source_count ]] || fail 'all distinct source URLs checked'
pass 'links with all 200 responses'

export COMPLIANCE_FAKE_404_URL="$(jq -r '.sources[0].url' "$matrix")"
rc=0
bash "$script" links "$matrix" > "$tmp/links-bad.out" 2>&1 || rc=$?
[[ $rc == 1 ]] || fail "404 links exit $rc"
grep -Fxq "LINK 404 $COMPLIANCE_FAKE_404_URL" "$tmp/links-bad.out" || fail '404 link diagnostic'
[[ $(wc -l < "$COMPLIANCE_FAKE_CURL_LOG") -eq $((source_count * 2)) ]] || fail 'curl call count'
if grep -Ev '^curl -sSIL -o /dev/null -w %\{http_code\} --max-time 20 https?://' "$COMPLIANCE_FAKE_CURL_LOG"; then
  fail 'unexpected curl invocation'
fi
pass 'links 404 and curl arguments'

pass 'compliance matrix tests'
