#!/usr/bin/env bash
# Contract test of the issue-workflow plugin: agent and skill frontmatter, the
# strings the orchestration relies on, and the scripts and hooks against
# fixtures, mocked gh/git and a temporary repository. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-issue-workflow.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
cd "$plugin_root"
agents=agents
. "$plugin_root/tests/lib/skill-corpus.sh"
# Text contracts read each skill as its corpus: SKILL.md with every triggered
# references/ file inlined after its trigger line (issue 110).
skills_corpus_dir="$(fixture_tmpdir claude-skill-corpus)"
trap 'rm -rf "$skills_corpus_dir" || true' EXIT
skill_corpus_tree skills "$skills_corpus_dir"
skills="$skills_corpus_dir"
scripts="$plugin_root/scripts"

required_agents=(
  issue-selector
  issue-planner
  work-package-planner
  issue-implementer
  acceptance-verifier
  implementation-fixer
  implementation-merger
)
all_agents=("${required_agents[@]}" issue-close)
all_skills=(setup develop-issue close-issue github-issue-creator atomic-commits-and-open-pr)

# Plugin manifests: only plugin.json inside .claude-plugin, forward-slash paths.
[[ -f .claude-plugin/plugin.json ]] || { echo "missing .claude-plugin/plugin.json" >&2; exit 1; }
[[ "$(ls .claude-plugin | wc -l)" -eq 1 ]] || { echo ".claude-plugin must contain only plugin.json" >&2; exit 1; }
grep -q '"name": "issue-workflow"' .claude-plugin/plugin.json || { echo "plugin name must be issue-workflow" >&2; exit 1; }
grep -q '"version"' .claude-plugin/plugin.json || { echo "plugin.json must carry a version" >&2; exit 1; }
if grep -q '\\\\' .claude-plugin/plugin.json; then
  echo "plugin.json must not contain backslash paths" >&2
  exit 1
fi
[[ -f ../../.claude-plugin/marketplace.json ]] || { echo "missing marketplace.json" >&2; exit 1; }
grep -q '"source": "./plugins/issue-workflow"' ../../.claude-plugin/marketplace.json || { echo "marketplace must list ./plugins/issue-workflow" >&2; exit 1; }

for agent in "${all_agents[@]}"; do
  file="$agents/$agent.md"
  [[ -f "$file" ]] || { echo "missing $file" >&2; exit 1; }
  [[ "$(sed -n '1p' "$file")" == "---" ]] || { echo "invalid frontmatter start: $file" >&2; exit 1; }
  grep -q "^name: $agent$" "$file" || { echo "wrong agent name: $file" >&2; exit 1; }
  [[ "$(grep -c '^---$' "$file")" -ge 2 ]] || { echo "missing frontmatter end: $file" >&2; exit 1; }
  # Portability: nothing may point at a repository-local script path or a tech stack.
  if grep -Eq 'scripts/claude|CLAUDE_PROJECT_DIR/scripts|\.gradle/|build\.gradle|gradlew' "$file"; then
    echo "$file must not reference repository-local paths or a fixed build tool" >&2
    exit 1
  fi
done
for skill in "${all_skills[@]}"; do
  file="$skills/$skill/SKILL.md"
  [[ -f "$file" ]] || { echo "missing $file" >&2; exit 1; }
  grep -q "^name: $skill$" "$file" || { echo "wrong skill name: $file" >&2; exit 1; }
  # #109 supersedes the #86 decision (close-issue and the atomic PR skill model-invocable): every workflow
  # skill has Git/GitHub/settings side effects, so every skill stays user-invoked only.
  grep -q '^disable-model-invocation: true$' "$file" || { echo "$file must be user-invoked only (disable-model-invocation: true, #109)" >&2; exit 1; }
  if grep -Eq 'scripts/claude|JoePalmeras66|personal-knowledgebase|RAG-0' "$file"; then
    echo "$file must not reference the origin repository" >&2
    exit 1
  fi
done

# The issue creator takes the domain-ID prefix from the project configuration (default ISSUE),
# never from a hardcoded project; the optional key is documented next to the required ones.
creator=$skills/github-issue-creator/SKILL.md
grep -Fq '${CLAUDE_ISSUE_ID_PREFIX:-ISSUE}' "$creator" || { echo "github-issue-creator must resolve the prefix from CLAUDE_ISSUE_ID_PREFIX with default ISSUE" >&2; exit 1; }
grep -Fq '.claude/settings.json' "$creator" || { echo "github-issue-creator must point at .claude/settings.json for the prefix" >&2; exit 1; }
grep -Fq 'AskUserQuestion' "$creator" || { echo "github-issue-creator must ask before creating" >&2; exit 1; }
grep -Fq 'CLAUDE_ISSUE_ID_PREFIX' $scripts/config.sh || { echo "config.sh must document CLAUDE_ISSUE_ID_PREFIX" >&2; exit 1; }
grep -Fq 'CLAUDE_ISSUE_ID_PREFIX' README.md || { echo "README.md must document CLAUDE_ISSUE_ID_PREFIX" >&2; exit 1; }
if bash -c "source '$scripts/config.sh' && printf '%s\n' \"\${ISSUE_WORKFLOW_CONFIG_KEYS[@]}\"" | grep 'CLAUDE_ISSUE_ID_PREFIX' >/dev/null; then
  echo "CLAUDE_ISSUE_ID_PREFIX must stay optional (not part of ISSUE_WORKFLOW_CONFIG_KEYS)" >&2
  exit 1
fi

# [S1][S3] The planner writes only plan.md (enforced by a hook), keeps its context bounded (outline.sh,
# run-quiet.sh, bounded git output) and is continued by a fresh agent when cut off. No turn budget is
# pinned here any more: the planner runs on the runtime its Herdr profile resolves, where the bound is
# the wait round and the continuation limit, not a Claude-Code turn counter ([S28], ISSUE-020).
planner=$agents/issue-planner.md
grep -q '^permissionMode: default$' "$planner" || { echo "planner must run in default permission mode" >&2; exit 1; }
grep -Eq '^tools:.*Write' "$planner" && grep -Eq '^tools:.*Edit' "$planner" || { echo "planner must write plan.md itself" >&2; exit 1; }
grep -Eq '^disallowedTools:.*Agent' "$planner" || { echo "planner must not spawn agents" >&2; exit 1; }
for h in require-run-quiet require-bounded-inspection restrict-plan-write; do
  grep -Fq "\${CLAUDE_PLUGIN_ROOT}/scripts/hooks/$h.sh" "$planner" || { echo "planner must register hook $h via CLAUDE_PLUGIN_ROOT" >&2; exit 1; }
done
grep -Fq 'outline.sh' "$planner" || { echo "planner must use outline.sh" >&2; exit 1; }
grep -Fq 'CONTINUE: yes' "$planner" || { echo "planner must support CONTINUE: yes" >&2; exit 1; }
grep -Fq '## Progress' "$planner" && grep -Fq 'logs/planner' "$planner" && grep -q 'PLAN_STATUS: READY' "$planner" || { echo "planner must checkpoint into plan.md" >&2; exit 1; }
grep -Fq '## Verification' "$planner" || { echo "planner must take the stack facts from the CLAUDE.md Verification section" >&2; exit 1; }
if grep -Eq 'Plan Mode|permissionMode: plan|120 turns' "$planner"; then
  echo "planner has stale plan-mode text" >&2
  exit 1
fi
# [S13] The verifier writes only its own report file; it must never edit source files.
if grep -Eq '^tools:.*Edit' $agents/acceptance-verifier.md; then
  echo "verifier must not edit files" >&2
  exit 1
fi
grep -Fq 'verification-<attempt>.md' $agents/acceptance-verifier.md || { echo "verifier must write its report file" >&2; exit 1; }
grep -Fq 'git diff HEAD' $agents/acceptance-verifier.md || { echo "verifier must compute the diff itself" >&2; exit 1; }
grep -Fq '## Verification' $agents/acceptance-verifier.md || { echo "verifier must take the gate command from CLAUDE.md" >&2; exit 1; }
# The verifier checks UI criteria in a real browser and never passes them without one; no other role gets the browser.
grep -Fxq '## Browser verification' $agents/acceptance-verifier.md || { echo "verifier must carry the browser verification procedure" >&2; exit 1; }
grep -Fq '`browser.md`' $agents/acceptance-verifier.md || { echo "verifier must write browser evidence to browser.md" >&2; exit 1; }
grep -Fq 'BLOCKER: browser automation unavailable' $agents/acceptance-verifier.md || { echo "verifier must report a missing browser as BLOCKED" >&2; exit 1; }
for f in $agents/*.md; do
  [[ "$f" == */acceptance-verifier.md ]] && continue
  if grep -Eq '^tools:.*mcp__claude-in-chrome' "$f"; then echo "$f must not get the browser tools; only the verifier does" >&2; exit 1; fi
done
# The dev server belongs to the orchestrator (scripts/dev-server.sh), so a verifier attempt never
# stops at a shell approval: the verifier only uses APP_URL and never starts a server itself.
grep -Fq '`APP_URL`' $agents/acceptance-verifier.md || { echo "verifier must take the application URL as APP_URL" >&2; exit 1; }
grep -Fq 'Never start, restart or stop a server yourself' $agents/acceptance-verifier.md || { echo "verifier must never start the dev server itself" >&2; exit 1; }
grep -Fq 'BLOCKER: no dev server for browser verification' $agents/acceptance-verifier.md || { echo "verifier must report a UI criterion without APP_URL as BLOCKED" >&2; exit 1; }
for needle in 'scripts/dev-server.sh" start <number>' 'scripts/dev-server.sh" stop <number>' '`APP_URL: <url>`' 'dev server did not start'; do
  grep -Fq "$needle" "$skills/develop-issue/SKILL.md" || { echo "develop-issue step 5 must run the dev server around the verifier: missing '$needle'" >&2; exit 1; }
done

# The work-package planner writes the manifest and specs under .claude/worktrees/workflow/ and nothing else.
wp_planner=$agents/work-package-planner.md
grep -Eq '^tools:.*Write' "$wp_planner" || { echo "work-package-planner must be able to write its manifest" >&2; exit 1; }
grep -Eq '^disallowedTools:.*Edit' "$wp_planner" || { echo "work-package-planner must not edit files" >&2; exit 1; }
grep -Fq '.claude/worktrees/workflow/issue-<number>/' "$wp_planner"
grep -q 'WORK PACKAGES' "$wp_planner" || { echo "work-package-planner must produce work packages" >&2; exit 1; }
grep -Fq 'packages.ini' "$wp_planner"
grep -Fq '${CLAUDE_PLUGIN_ROOT}/scripts/work-packages.sh" waves' "$wp_planner" || { echo "work-package-planner must validate via the plugin script" >&2; exit 1; }
grep -q 'CLAUDE_ISSUE_MAX_PACKAGE_PATHS' "$wp_planner" || { echo "work-package-planner must state the package size caps" >&2; exit 1; }
if grep -q 'WORK PACKAGES' "$planner"; then
  echo "planner must not split into work packages; work-package-planner does" >&2
  exit 1
fi

skill=$skills/develop-issue/SKILL.md
for agent in "${required_agents[@]}"; do
  if [[ "$agent" == issue-implementer ]]; then
    grep -Fq 'ROLE: issue-implementer' "$skill" || { echo "workflow does not reference $agent" >&2; exit 1; }
  else
    grep -Fq "\`$agent\`" "$skill" || { echo "workflow does not reference $agent" >&2; exit 1; }
  fi
done
grep -q 'CLAUDE_ISSUE_MAX_FIX_ATTEMPTS' "$skill"
grep -q 'VERIFICATION: PASS' "$skill"
# No stack defaults: the orchestrator refuses to run before setup and never runs setup itself.
grep -Fq 'require_all_config' "$skill" || { echo "workflow must gate on the configuration contract" >&2; exit 1; }
grep -Fq '/issue-workflow:setup' "$skill" || { echo "workflow must point an unconfigured project at the setup skill" >&2; exit 1; }

# [S16] Parallel implementation: work-package-planner splits the approved plan into a manifest that
# work-packages.sh waves validates, implementers run per package in git worktrees with only their
# spec, the merger joins them through work-packages.sh; every agent reports to a file.
grep -q 'CLAUDE_ISSUE_MAX_PARALLEL_IMPLEMENTERS' "$skill" || { echo "workflow lacks parallel implementer limit" >&2; exit 1; }
grep -Fq '${CLAUDE_PLUGIN_ROOT}/scripts/work-packages.sh' "$skill" || { echo "workflow does not use the plugin's work-packages.sh" >&2; exit 1; }
grep -q 'MERGE_STATUS: READY_FOR_VERIFICATION' "$skill"
grep -Fq 'packages.ini' "$skill" || { echo "workflow must use the package manifest" >&2; exit 1; }
grep -Fq 'work-packages.sh" waves' "$skill" || { echo "workflow must compute waves with the script" >&2; exit 1; }
# Issue #82: small plans (valid FILES up to CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES, default 5) skip the
# work-package planner and run the unchanged single mode; the routing is the script's, not prose.
grep -Fq 'work-packages.sh" route <number>' "$skill" || { echo "workflow must route small plans with work-packages.sh route (issue #82)" >&2; exit 1; }
grep -Fq 'CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES`, default `5`' "$skill" || { echo "workflow must name CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES with default 5 (issue #82)" >&2; exit 1; }
awk 'index($0, "\"route\":\"single\"") && index($0, "do not open `role-wpp`") && index($0, "work-package-planner") && index($0, "skip packagePlanning") && index($0, "step 4a") && index($0, "step 5") { found = 1 } END { exit !found }' "$skill" \
  || { echo "workflow route single must skip role-wpp, record skip packagePlanning and use step 4a and step 5 (issue #82)" >&2; exit 1; }
awk 'index($0, "\"route\":\"packages\"") && index($0, "work-package planner") && index($0, "never takes the fast path by estimate") { found = 1 } END { exit !found }' "$skill" \
  || { echo "workflow route packages must keep the work-package planner and never fast-path a malformed FILES (issue #82)" >&2; exit 1; }
grep -Fq 'Exit 2: the plan is missing or `CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES` is not a positive integer; stop' "$skill" \
  || { echo "workflow must stop on an invalid CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES (issue #82)" >&2; exit 1; }
grep -Fq 'CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES:-5' "$plugin_root/scripts/work-packages.sh" || { echo "work-packages.sh must default CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES to 5 (issue #82)" >&2; exit 1; }
grep -Fq '`CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES` (5;' "$plugin_root/README.md" || { echo "README must document CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES with default 5 (issue #82)" >&2; exit 1; }
grep -Fq 'work-packages.sh route' "$plugin_root/README.md" || { echo "README must name work-packages.sh route (issue #82)" >&2; exit 1; }
grep -Fq 'work-packages.sh route n' "$plugin_root/workflow-architecture.md" || { echo "workflow-architecture must show the route step (issue #82)" >&2; exit 1; }
# Issue #155: the route evaluates files, components, risk paths, topology and unknown signals; the
# skill, the docs and the planner contract name the knobs, the decisions and the plan/files.md signal,
# and the decision with its reason codes is recorded in the workflow summary right after the route.
for route_knob in CLAUDE_ISSUE_SINGLE_MODE_MAX_COMPONENTS CLAUDE_ISSUE_SINGLE_MODE_MAX_STEP_GROUPS \
  CLAUDE_ISSUE_SINGLE_MODE_COMPONENT_DEPTH CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS; do
  grep -Fq "\`$route_knob\`" "$skill" || { echo "workflow must name $route_knob (issue #155)" >&2; exit 1; }
  grep -Fq "\`$route_knob\` (" "$plugin_root/README.md" || { echo "README must document $route_knob with its default (issue #155)" >&2; exit 1; }
done
for route_word in SINGLE_FAST_PATH WORK_PACKAGE_PLANNER UNKNOWN_SIGNAL routeReasons= plan/files.md '| Path | Steps |'; do
  grep -Fq -- "$route_word" "$skill" || { echo "workflow must name $route_word (issue #155)" >&2; exit 1; }
done
grep -Fq 'workflow-summary.sh" set <number> route=<decision> routeReasons=' "$skill" \
  || { echo "workflow must record the route decision and reasons with workflow-summary.sh set (issue #155)" >&2; exit 1; }
awk '/work-packages\.sh" route <number>/ { routed = NR } routed && NR > routed && /workflow-summary\.sh" set <number> route=/ { found = 1 } END { exit !found }' "$skill" \
  || { echo "workflow must record the route summary after the route call (issue #155)" >&2; exit 1; }
grep -Fq 'routeReasons' "$plugin_root/README.md" || { echo "README must name routeReasons (issue #155)" >&2; exit 1; }
grep -Fq 'SINGLE_FAST_PATH' "$plugin_root/workflow-architecture.md" || { echo "workflow-architecture must name SINGLE_FAST_PATH (issue #155)" >&2; exit 1; }
grep -Fq 'plan/files.md' "$plugin_root/workflow-architecture.md" || { echo "workflow-architecture must name plan/files.md (issue #155)" >&2; exit 1; }
grep -Fq 'plan/files.md' "$plugin_root/roles/issue-planner.md" || { echo "issue-planner must write plan/files.md (issue #155)" >&2; exit 1; }
grep -Fq '| Path | Steps |' "$plugin_root/roles/issue-planner.md" || { echo "issue-planner must name the | Path | Steps | table (issue #155)" >&2; exit 1; }
for route_default in 'CLAUDE_ISSUE_SINGLE_MODE_MAX_COMPONENTS:-1' 'CLAUDE_ISSUE_SINGLE_MODE_MAX_STEP_GROUPS:-3' 'CLAUDE_ISSUE_SINGLE_MODE_COMPONENT_DEPTH:-2'; do
  grep -Fq "$route_default" "$plugin_root/scripts/work-packages.sh" || { echo "work-packages.sh must default $route_default (issue #155)" >&2; exit 1; }
done
grep -Fq 'issue.json' "$skill" || { echo "workflow must pass the issue JSON by path" >&2; exit 1; }
grep -Fq 'reports/wp-<id>.md' "$skill" || { echo "workflow must collect implementer reports as files" >&2; exit 1; }
grep -q 'IMPLEMENTATION_STATUS: READY_FOR_MERGE' $agents/issue-implementer.md
grep -Fq 'reports/' $agents/issue-implementer.md || { echo "implementer must write its report file" >&2; exit 1; }
# [S2][S12] Token control: build output goes through run-quiet.sh (enforced by a hook), an interrupted
# implementer is continued by a fresh agent instead of a resumed one.
implementer=$agents/issue-implementer.md
grep -Fq 'run-quiet.sh' "$implementer" || { echo "implementer must run builds through run-quiet.sh" >&2; exit 1; }
grep -Fq '${CLAUDE_PLUGIN_ROOT}/scripts/hooks/require-run-quiet.sh' "$implementer" || { echo "implementer must register the run-quiet hook via CLAUDE_PLUGIN_ROOT" >&2; exit 1; }
grep -Fq 'CONTINUE: yes' "$implementer" || { echo "implementer must support CONTINUE: yes" >&2; exit 1; }
if grep -q '40 turns' "$implementer"; then
  echo "implementer has a stale turn budget" >&2
  exit 1
fi
grep -Fq 'CONTINUE: yes' "$skill" || { echo "workflow must continue interrupted implementers" >&2; exit 1; }
grep -q 'CLAUDE_ISSUE_MAX_CONTINUATIONS' "$skill" || { echo "workflow lacks the continuation limit" >&2; exit 1; }
grep -Fq 'logs/planner' "$skill" || { echo "workflow must keep the planner logs" >&2; exit 1; }
grep -q 'PLAN_STATUS: READY' "$skill" || { echo "workflow must check the plan file for PLAN_STATUS: READY" >&2; exit 1; }
grep -Fq 'PLAN: <repo>/.claude/worktrees/workflow/issue-<number>/plan.md' "$skill" || { echo "workflow must pass the plan path to the planner" >&2; exit 1; }
if grep -q 'permissionMode: plan' "$skill"; then
  echo "workflow has stale plan-mode text" >&2
  exit 1
fi
grep -q 'MERGE_STATUS: BLOCKED' $agents/implementation-merger.md
grep -Fq '${CLAUDE_PLUGIN_ROOT}/scripts/work-packages.sh' $agents/implementation-merger.md || { echo "merger must use the plugin's work-packages.sh" >&2; exit 1; }
grep -q 'never push' $agents/implementation-merger.md || { echo "merger must never push" >&2; exit 1; }
grep -Fq 'REPORTS' $agents/implementation-merger.md || { echo "merger must read implementer reports from files" >&2; exit 1; }
grep -Fq 'git diff HEAD' $agents/implementation-fixer.md || { echo "fixer must compute the diff itself" >&2; exit 1; }
grep -Fq '${CLAUDE_PLUGIN_ROOT}/scripts/select-issue.sh' $agents/issue-selector.md || { echo "selector must call the plugin script" >&2; exit 1; }
grep -Fq '${CLAUDE_PLUGIN_ROOT}/scripts/close-issue.sh' $agents/issue-close.md || { echo "issue-close must call the plugin script" >&2; exit 1; }


# [S33] Explicit AUTO mode, guarded PR automation and close context resolution.
atomic_skill="$skills/atomic-commits-and-open-pr/SKILL.md"
for needle in \
  'mode=APPROVE|mode=AUTO' \
  '`AUTO` is opt-in per invocation' \
  'scripts/atomic-pr.sh" prepare <issue>' \
  'scripts/atomic-pr.sh" gate <issue> <pr>' \
  'scripts/atomic-pr.sh" merge <issue> <pr>' \
  'human intervention required' \
  ; do
  grep -Fq -- "$needle" "$atomic_skill" || { echo "atomic PR skill must carry '$needle' (S33)" >&2; exit 1; }
done
for needle in \
  'mode=APPROVE|mode=AUTO' \
  'planApproval: auto-approved' \
  'In `APPROVE` mode, preserve the existing behavior' \
  ; do
  grep -Fq -- "$needle" "$skill" || { echo "develop-issue must carry '$needle' (S33)" >&2; exit 1; }
done
# The AUTO post-verification path runs the completion itself: no section invokes another workflow
# skill, and prepare (develop-issue only), gate, merge and role-close appear in this byte order,
# with `mergedAt` between the merge and role-close (close only after a confirmed merge).
# s33_first_offset <text> <marker>: byte offset of the first occurrence, empty when absent.
s33_first_offset() {
  LC_ALL=C grep -boF -- "$2" <<<"$1" | sed -n 1p | cut -d: -f1 || true
}
# s33_in_order <text> <marker...>: 0 when every marker occurs and their first occurrences are ordered.
s33_in_order() {
  local text="$1" prev=-1 off marker
  shift
  for marker in "$@"; do
    off="$(s33_first_offset "$text" "$marker")"
    [[ -n "$off" && "$off" -gt "$prev" ]] || { echo "S33: '$marker' missing or out of order" >&2; return 1; }
    prev="$off"
  done
}
# s33_auto_path_ok <file> <start-regex> <end-regex> [prepare]: checks the AUTO section from the
# line matching start-regex up to (excluding) the next line matching end-regex.
s33_auto_path_ok() {
  local section merge_off role_off off markers=()
  section="$(S33_START="$2" S33_END="$3" awk 'f && $0 ~ ENVIRON["S33_END"] { exit } $0 ~ ENVIRON["S33_START"] { f = 1 } f' "$1")"
  [[ -n "$section" ]] || { echo "S33: no AUTO section in $1" >&2; return 1; }
  if grep -Fq -- '/issue-workflow:' <<<"$section"; then
    echo "S33: the AUTO section of $1 invokes a workflow skill" >&2; return 1
  fi
  [[ "${4:-}" == prepare ]] && markers+=('atomic-pr.sh" prepare')
  # ISSUE-036: the read-only CI wait runs before the gate.
  markers+=('atomic-pr.sh" wait-ci' 'atomic-pr.sh" gate' 'atomic-pr.sh" merge' 'role-close')
  s33_in_order "$section" "${markers[@]}" || return 1
  merge_off="$(s33_first_offset "$section" 'atomic-pr.sh" merge')"
  role_off="$(s33_first_offset "$section" 'role-close')"
  while IFS=: read -r off _; do
    [[ -n "$off" && "$off" -gt "$merge_off" && "$off" -lt "$role_off" ]] && return 0
  done < <(LC_ALL=C grep -boF -- 'mergedAt' <<<"$section" || true)
  echo "S33: the AUTO section of $1 has no 'mergedAt' between merge and role-close" >&2
  return 1
}
s33_atomic_start='^## 3\. AUTO mode'
s33_atomic_end='^## Result'
s33_auto_path_ok "$atomic_skill" "$s33_atomic_start" "$s33_atomic_end" \
  || { echo "atomic PR skill AUTO section must run gate, merge, mergedAt, role-close without a skill call (S33)" >&2; exit 1; }
s33_auto_path_ok "$skill" '^4\. In `AUTO` mode' '^5\. ' prepare \
  || { echo "develop-issue AUTO completion must run prepare, gate, merge, mergedAt, role-close without a skill call (S33)" >&2; exit 1; }
# s33_merge_strategy_ok <file>: the AUTO section documents the real merge-method selection of
# `atomic-pr.sh merge` (only allowed method, observed `Merge pull request #` convention, exit 7)
# and the file carries no invented "preferring squash" order (ISSUE-031).
s33_merge_strategy_ok() {
  local section needle
  if grep -Fq -- 'preferring squash' "$1"; then
    echo "S33: $1 still claims 'preferring squash'" >&2; return 1
  fi
  section="$(S33_START="$s33_atomic_start" S33_END="$s33_atomic_end" awk 'f && $0 ~ ENVIRON["S33_END"] { exit } $0 ~ ENVIRON["S33_START"] { f = 1 } f' "$1")"
  [[ -n "$section" ]] || { echo "S33: no AUTO section in $1" >&2; return 1; }
  for needle in \
    'exactly one merge method is allowed' \
    '`Merge pull request #`' \
    'last 20 commits of the base branch' \
    'no unambiguous repository convention was detected' \
    'Exit 7 of `merge` is a **human intervention required** state' \
    'keep the branch and the PR' \
    ; do
    grep -Fq -- "$needle" <<<"$section" || { echo "S33: the AUTO section of $1 lacks '$needle'" >&2; return 1; }
  done
}
s33_merge_strategy_ok "$atomic_skill" \
  || { echo "atomic PR skill must describe the merge strategy of atomic-pr.sh merge (S33)" >&2; exit 1; }
# s33_empty_checks_ok <file>: the AUTO section requires at least one status/check and names an
# empty check list (`"checks":[]`) as a human-intervention state (ISSUE-032).
s33_empty_checks_ok() {
  local section needle
  section="$(S33_START="$s33_atomic_start" S33_END="$s33_atomic_end" awk 'f && $0 ~ ENVIRON["S33_END"] { exit } $0 ~ ENVIRON["S33_START"] { f = 1 } f' "$1")"
  [[ -n "$section" ]] || { echo "S33: no AUTO section in $1" >&2; return 1; }
  for needle in 'at least one status/check' 'An empty check list' '"checks":[]'; do
    grep -Fq -- "$needle" <<<"$section" || { echo "S33: the AUTO section of $1 lacks '$needle'" >&2; return 1; }
  done
}
s33_empty_checks_ok "$atomic_skill" \
  || { echo "atomic PR skill must require at least one check and name the empty check list (S33, ISSUE-032)" >&2; exit 1; }
auto_doc=auto-completion.md
[[ -f "$auto_doc" ]] || { echo "$auto_doc must exist (S33)" >&2; exit 1; }
s33_in_order "$(cat "$auto_doc")" 'atomic-pr.sh" prepare' 'atomic-pr.sh" wait-ci' 'atomic-pr.sh" gate' 'atomic-pr.sh" merge' \
  'role-close' '--status-key ISSUE_CLOSE' 'non-empty `mergedAt`' 'human intervention required' \
  || { echo "$auto_doc must name prepare, wait-ci, gate, merge, role-close, ISSUE_CLOSE, mergedAt, human intervention in order (S33, ISSUE-036)" >&2; exit 1; }
if grep -Fq -- '/issue-workflow:' "$auto_doc"; then
  echo "$auto_doc must not invoke a workflow skill (S33)" >&2; exit 1
fi
# [S33] ISSUE-036: a failed CI wait stops AUTO with the reason ci_wait_failed in every AUTO path.
for doc in "$auto_doc" "$skill" "$atomic_skill"; do
  grep -Fq -- 'ci_wait_failed' "$doc" || { echo "$doc must name the stop reason ci_wait_failed (S33, ISSUE-036)" >&2; exit 1; }
done
# Issue #189: the fallback contract is documented where each part is used.
for doc in "$auto_doc" "$skill" "$atomic_skill" README.md workflow-architecture.md; do
  for phrase in ci_unavailable local-gate 'fullGateSource=local' 'full-gate-<commit>.json' 'exit 5'; do
    grep -Fq -- "$phrase" "$doc" || { echo "$doc must contain '$phrase' (issue #189)" >&2; exit 1; }
  done
done
for doc in "$skill" README.md workflow-architecture.md "$skills/setup/SKILL.md" "$scripts/config.sh"; do
  grep -Fq -- 'CLAUDE_ISSUE_CI_WORKFLOW' "$doc" || { echo "$doc must name CLAUDE_ISSUE_CI_WORKFLOW (issue #189)" >&2; exit 1; }
done
for doc in "$skill" README.md workflow-architecture.md "$skills/setup/SKILL.md"; do
  grep -Fq -- 'ci-workflow.sh disable' "$doc" || { echo "$doc must describe ci-workflow.sh disable (issue #189)" >&2; exit 1; }
done
for phrase in ci_unavailable local-gate; do
  grep -Fq -- "$phrase" "$skills/setup/SKILL.md" || { echo "$skills/setup/SKILL.md must contain '$phrase' (issue #189)" >&2; exit 1; }
done
# [S33] ISSUE-036: the three optional CI keys are documented in config.sh, the README and setup,
# stay optional (not part of ISSUE_WORKFLOW_CONFIG_KEYS), and setup never guesses the check name.
for ci_key in CLAUDE_ISSUE_CI_CHECK CLAUDE_ISSUE_CI_TIMEOUT_SECONDS CLAUDE_ISSUE_CI_POLL_SECONDS; do
  for doc in "$scripts/config.sh" README.md "$skills/setup/SKILL.md"; do
    grep -Fq -- "$ci_key" "$doc" || { echo "$doc must name $ci_key (S33, ISSUE-036)" >&2; exit 1; }
  done
  if bash -c "source '$scripts/config.sh' && printf '%s\n' \"\${ISSUE_WORKFLOW_CONFIG_KEYS[@]}\"" | grep -Fx -- "$ci_key" >/dev/null; then
    echo "$ci_key must stay optional (not part of ISSUE_WORKFLOW_CONFIG_KEYS) (S33, ISSUE-036)" >&2; exit 1
  fi
done
grep -Fq -- 'never guesses a check name' "$skills/setup/SKILL.md" \
  || { echo "setup must state that the plugin never guesses a check name (S33, ISSUE-036)" >&2; exit 1; }
# Negative cases on scratch copies (S33): the helper must reject a section without `mergedAt`, with
# role-close before the merge, and with a skill call.
s33_dir="$(fixture_tmpdir claude-s33-test)"
trap 'rm -rf "$skills_corpus_dir" "$s33_dir" || true' EXIT
grep -v 'mergedAt' "$atomic_skill" >"$s33_dir/no-merged-at.md"
grep -Fq 'atomic-pr.sh" merge' "$s33_dir/no-merged-at.md" && grep -Fq 'role-close' "$s33_dir/no-merged-at.md" \
  || { echo "S33 negative case (a) must keep merge and role-close in the mutated copy" >&2; exit 1; }
if s33_auto_path_ok "$s33_dir/no-merged-at.md" "$s33_atomic_start" "$s33_atomic_end" 2>/dev/null; then
  echo "an AUTO section without mergedAt must be rejected (S33 negative)" >&2; exit 1
fi
awk '{ print } /^## 3\. AUTO mode/ { print "Run the `role-close` lifecycle now." }' "$atomic_skill" >"$s33_dir/close-first.md"
if s33_auto_path_ok "$s33_dir/close-first.md" "$s33_atomic_start" "$s33_atomic_end" 2>/dev/null; then
  echo "an AUTO section with role-close before the merge must be rejected (S33 negative)" >&2; exit 1
fi
awk '{ print } /^## 3\. AUTO mode/ { print "Then run `/issue-workflow:close-issue <issue> <pr>`." }' "$atomic_skill" >"$s33_dir/skill-call.md"
if s33_auto_path_ok "$s33_dir/skill-call.md" "$s33_atomic_start" "$s33_atomic_end" 2>/dev/null; then
  echo "an AUTO section that invokes a workflow skill must be rejected (S33 negative)" >&2; exit 1
fi
# (d) "preferring squash" reappears; (e) the exit-7 human-intervention sentence is missing.
awk '{ print } /^## 3\. AUTO mode/ { print "The script prefers squash, preferring squash over merge commits." }' "$atomic_skill" >"$s33_dir/squash.md"
if s33_merge_strategy_ok "$s33_dir/squash.md" 2>/dev/null; then
  echo "a skill copy claiming 'preferring squash' must be rejected (S33 negative)" >&2; exit 1
fi
grep -vF 'Exit 7 of `merge`' "$atomic_skill" >"$s33_dir/no-exit7.md"
if s33_merge_strategy_ok "$s33_dir/no-exit7.md" 2>/dev/null; then
  echo "a skill copy without the exit-7 human-intervention sentence must be rejected (S33 negative)" >&2; exit 1
fi
# (f) the empty-check-list sentence is missing (ISSUE-032).
grep -vF 'An empty check list' "$atomic_skill" >"$s33_dir/no-empty-checks.md"
if s33_empty_checks_ok "$s33_dir/no-empty-checks.md" 2>/dev/null; then
  echo "a skill copy without the empty-check-list sentence must be rejected (S33, ISSUE-032)" >&2; exit 1
fi
# (g) ISSUE-036: the wait-ci line is missing; (h) the wait-ci line follows the gate.
grep -vF 'atomic-pr.sh" wait-ci' "$atomic_skill" >"$s33_dir/no-wait-ci.md"
grep -Fq 'atomic-pr.sh" gate' "$s33_dir/no-wait-ci.md" \
  || { echo "S33 negative case (g) must keep the gate in the mutated copy (ISSUE-036)" >&2; exit 1; }
if s33_auto_path_ok "$s33_dir/no-wait-ci.md" "$s33_atomic_start" "$s33_atomic_end" 2>/dev/null; then
  echo "an AUTO section without the wait-ci line must be rejected (S33, ISSUE-036)" >&2; exit 1
fi
awk 'index($0, "atomic-pr.sh\" wait-ci") { next } { print } index($0, "atomic-pr.sh\" gate") && !done { print "bash \"${CLAUDE_PLUGIN_ROOT}/scripts/atomic-pr.sh\" wait-ci <issue> <pr> <commit>"; done = 1 }' \
  "$atomic_skill" >"$s33_dir/wait-after-gate.md"
grep -Fq 'atomic-pr.sh" wait-ci' "$s33_dir/wait-after-gate.md" \
  || { echo "S33 negative case (h) must keep a wait-ci line in the mutated copy (ISSUE-036)" >&2; exit 1; }
if s33_auto_path_ok "$s33_dir/wait-after-gate.md" "$s33_atomic_start" "$s33_atomic_end" 2>/dev/null; then
  echo "an AUTO section with wait-ci after the gate must be rejected (S33, ISSUE-036)" >&2; exit 1
fi
rm -rf "$s33_dir"
trap 'rm -rf "$skills_corpus_dir" || true' EXIT
for needle in 'closing reference in the resolved PR body' 'Explicit arguments always win' 'issue/<issue>-*'; do
  grep -Fq -- "$needle" "$skills/close-issue/SKILL.md" || { echo "close-issue must carry '$needle' (S33)" >&2; exit 1; }
done
for needle in '## Metadata' 'issue_type:' 'risk_level:' 'verification_type:' 'Explicit user-supplied metadata always wins'; do
  grep -Fq -- "$needle" "$creator" || { echo "github-issue-creator must carry '$needle' metadata contract" >&2; exit 1; }
done
bash -n "$scripts/atomic-pr.sh"

# [S34] Audit summary of a run (ISSUE-029): develop-issue, auto-completion.md, the atomic PR skill and
# close-issue record the run in workflow-summary.json only through scripts/workflow-summary.sh.
grep -Eq '^\| S34 \|' safeguards.md || { echo "safeguards.md must carry the S34 row ([S34], ISSUE-029)" >&2; exit 1; }
for s34_file in "$skills/develop-issue/SKILL.md" auto-completion.md "$atomic_skill" "$skills/close-issue/SKILL.md"; do
  grep -Fq 'scripts/workflow-summary.sh' "$s34_file" || { echo "$s34_file must call scripts/workflow-summary.sh ([S34])" >&2; exit 1; }
done
for needle in 'workflow-summary.sh" start' 'stop <number>' 'complete'; do
  grep -Fq -- "$needle" "$skills/develop-issue/SKILL.md" || { echo "develop-issue must carry '$needle' ([S34])" >&2; exit 1; }
done
for needle in 'ensure' 'awaiting_manual_merge'; do
  grep -Fq -- "$needle" "$atomic_skill" || { echo "atomic PR skill must carry '$needle' ([S34])" >&2; exit 1; }
done
grep -Fq 'workflow-summary.json' README.md || { echo "README.md must name workflow-summary.json ([S34])" >&2; exit 1; }
grep -Fq 'workflow-summary.json' workflow-architecture.md || { echo "workflow-architecture.md must name workflow-summary.json ([S34])" >&2; exit 1; }
[[ -x "$scripts/workflow-summary.sh" ]] || { echo "scripts/workflow-summary.sh must be executable ([S34])" >&2; exit 1; }
bash -n "$scripts/workflow-summary.sh"
# [S34] Phase timings (ISSUE-083): the call sites record each phase with `workflow-summary.sh timing`
# and the docs name the `timings` block.
grep -Fq 'workflow-summary.sh" timing' "$skills/develop-issue/SKILL.md" || { echo "develop-issue must call workflow-summary.sh timing ([S34], ISSUE-083)" >&2; exit 1; }
s123_step5="$(sed -n '/^## 5\./,/^## 6\./p' "$skill")"
for needle in \
  'After an exit 0 or exit 7 verdict with `fields`' \
  'fields.FULL_GATE' \
  'fields.CRITERIA' \
  'metric <number> add fullGateRuns' \
  'metric <number> add fullGateFailures' \
  'metric <number> add focusedTestRuns <fields.REVERIFIED>' \
  'metric <number> set criteriaPassed <pass>' \
  'metric <number> set criteriaTotal <pass+fail+blocked>' \
  'Never increment `roleFullGateRuns`' \
  'These metric calls are bookkeeping only' \
  'a non-zero exit never changes a gate' \
  ; do
  grep -Fq -- "$needle" <<<"$s123_step5" || { echo "develop-issue step 5 must state '$needle' (ISSUE-123)" >&2; exit 1; }
done
for phase in preflight selection planning packagePlanning implementation integration acceptanceVerification fix; do
  grep -Fq -- "timing <number> start $phase" "$skills/develop-issue/SKILL.md" || { echo "develop-issue must start the $phase timing ([S34], ISSUE-083)" >&2; exit 1; }
  grep -Fq -- "timing <number> finish $phase" "$skills/develop-issue/SKILL.md" || { echo "develop-issue must finish the $phase timing ([S34], ISSUE-083)" >&2; exit 1; }
done
for s34_file in auto-completion.md "$atomic_skill"; do
  for phase in ciWait merge close; do
    for transition in start finish; do
      grep -Fq -- "timing <issue> $transition $phase" "$s34_file" || { echo "$s34_file must carry 'timing <issue> $transition $phase' ([S34], ISSUE-083)" >&2; exit 1; }
    done
  done
done
for transition in start finish; do
  grep -Fq -- "timing <number> $transition close" "$skills/close-issue/SKILL.md" || { echo "close-issue must carry 'timing <number> $transition close' ([S34], ISSUE-083)" >&2; exit 1; }
done
for s34_doc in safeguards.md README.md workflow-architecture.md; do
  grep -Fq '`timings`' "$s34_doc" || { echo "$s34_doc must name the timings block ([S34], ISSUE-083)" >&2; exit 1; }
  grep -Fq 'abortedPhase' "$s34_doc" || { echo "$s34_doc must name abortedPhase ([S34], ISSUE-083)" >&2; exit 1; }
done
grep -E '^\| S34 \|' safeguards.md | grep -F 'not_run' >/dev/null || { echo "S34 must distinguish skipped from not_run ([S34], ISSUE-083)" >&2; exit 1; }

# [S12] Bounded loops: an interrupted planner or implementer is continued at most
# CLAUDE_ISSUE_MAX_CONTINUATIONS times (default 2) by a fresh agent, the fix loop runs at most
# CLAUDE_ISSUE_MAX_FIX_ATTEMPTS times (default 5), and reaching a limit is reported, never called done.
grep -Fq 'defaulting to `2`' "$skill" || { echo "workflow must default the continuation limit to 2" >&2; exit 1; }
grep -Fq 'defaulting to `5`' "$skill" || { echo "workflow must default the fix-attempt limit to 5" >&2; exit 1; }
grep -Fq 'turn budget exhausted after <n> continuations' "$skill" || { echo "workflow must report an exhausted continuation budget" >&2; exit 1; }
grep -Fq 'Never resume that agent' "$skill" || { echo "workflow must start a fresh agent instead of resuming" >&2; exit 1; }
grep -Fq 'Never call the work complete' "$skill" || { echo "workflow must not claim completion at the fix limit" >&2; exit 1; }
grep -Fq 'fresh `acceptance-verifier` context' "$skill" || { echo "workflow must re-verify with a fresh verifier" >&2; exit 1; }
grep -Fq 'Exit only on `VERIFICATION: PASS`' "$skill" || { echo "the fix loop must exit only on PASS" >&2; exit 1; }
grep -Fq 'Exit only on `VERIFICATION: PASS` (`local` mode) or `VERIFICATION: READY_FOR_CI` (`ci` mode)' "$skill" \
  || { echo "the fix loop must exit only on PASS (local) or READY_FOR_CI (ci) (issue #80)" >&2; exit 1; }
# [S13] The verifier is the only authority for PASS: implementer, merger and fixer never claim it, the
# orchestrator completes only after VERIFICATION: PASS and never on a status line of another agent.
verifier=$agents/acceptance-verifier.md
grep -Fq 'Never trust the implementer' "$verifier" || { echo "verifier must not trust implementer reports" >&2; exit 1; }
grep -Fq 'only with observed evidence' "$verifier" || { echo "verifier must require observed evidence" >&2; exit 1; }
grep -Fq 'no test was weakened' "$verifier" || { echo "verifier must check for weakened tests" >&2; exit 1; }
grep -Fq '`VERIFICATION: PASS` only when all criteria' "$verifier" || { echo "verifier PASS must require all criteria" >&2; exit 1; }
grep -Fq 'Only after `VERIFICATION: PASS`' "$skill" || { echo "workflow completion must be gated on VERIFICATION: PASS" >&2; exit 1; }
grep -Fq 'Only after `VERIFICATION: PASS` (`local` mode) or `VERIFICATION: READY_FOR_CI` (`ci` mode)' "$skill" \
  || { echo "workflow completion must be gated on PASS (local) or READY_FOR_CI (ci) (issue #80)" >&2; exit 1; }
grep -Fq 'WORKFLOW_RESULT: PASS' "$skill" || { echo "workflow must state its final result" >&2; exit 1; }
[[ "$(grep -c 'WORKFLOW_RESULT: PASS' "$skill")" -eq 1 ]] || { echo "WORKFLOW_RESULT: PASS must have exactly one trigger in the skill" >&2; exit 1; }
grep -Fq 'claim all acceptance criteria pass' "$implementer" || { echo "implementer must not claim acceptance" >&2; exit 1; }
grep -Fq 'Do not claim the complete gate passes' $agents/implementation-fixer.md || { echo "fixer must not claim the gate passes" >&2; exit 1; }
grep -Fq 'Never relax acceptance criteria' $agents/implementation-fixer.md || { echo "fixer must not relax criteria" >&2; exit 1; }
for a in implementer merger fixer; do
  case $a in implementer) f="$implementer" ;; merger) f=$agents/implementation-merger.md ;; fixer) f=$agents/implementation-fixer.md ;; esac
  if grep -q 'VERIFICATION: PASS' "$f"; then
    echo "$a must not emit VERIFICATION: PASS" >&2
    exit 1
  fi
done
# [S16] Orchestrator context bounding: agents report to files and return at most ten lines, the
# orchestrator passes paths and never reads reports, specs, plans, diffs or logs.
grep -Fq 'Pass file paths to agents, never file contents' "$skill" || { echo "workflow must pass paths, not contents" >&2; exit 1; }
grep -Fq 'Never read report, spec, or plan files' "$skill" || { echo "workflow must never read report files" >&2; exit 1; }
grep -Fq 'returns at most ten lines' "$skill" || { echo "workflow must bound agent returns" >&2; exit 1; }
grep -Fq 'do not pass diffs' "$skill" || { echo "workflow must not pass diffs to the verifier" >&2; exit 1; }
# [S17] Agent isolation: no nested orchestration, no pushes, and package implementers never touch
# worktrees or branches themselves; only work-packages.sh does.
# ISSUE-021: the three roles that load plan reference files may spawn read-only subagents for them;
# ISSUE-022: the implementer and the merger load spec and report detail files the same way.
# Every other role still has Agent disallowed.
detail_loaders=(work-package-planner issue-implementer implementation-merger acceptance-verifier implementation-fixer)
for agent in "${all_agents[@]}"; do
  if [[ " ${detail_loaders[*]} " == *" $agent "* ]]; then
    grep -Eq '^tools:.*Agent' "$agents/$agent.md" || { echo "$agent must list Agent in tools to load plan reference and detail files (ISSUE-021, ISSUE-022)" >&2; exit 1; }
    if grep -Eq '^disallowedTools:.*Agent' "$agents/$agent.md"; then echo "$agent must not disallow Agent (ISSUE-021, ISSUE-022)" >&2; exit 1; fi
  else
    grep -Eq '^disallowedTools:.*Agent' "$agents/$agent.md" || { echo "$agent must not spawn agents" >&2; exit 1; }
  fi
  grep -q '^permissionMode: default$' "$agents/$agent.md" || { echo "$agent must run in default permission mode" >&2; exit 1; }
done
grep -Fq 'Never run `git worktree`, `git branch -D`, `git switch`, or `git push`' "$implementer" || { echo "implementer must never manage worktrees or push" >&2; exit 1; }
grep -Fq 'Change only the owned paths' "$implementer" || { echo "implementer must stay inside its owned paths" >&2; exit 1; }
grep -Fq 'CROSS_PACKAGE_NEEDS' "$implementer" || { echo "implementer must report cross-package needs instead of acting" >&2; exit 1; }
grep -Fq 'never run `git worktree` or `git branch -D` yourself' $agents/implementation-merger.md || { echo "merger must leave worktrees to the script" >&2; exit 1; }
grep -Fq 'Never commit on the issue branch' $agents/implementation-merger.md || { echo "merger must not commit on the issue branch" >&2; exit 1; }
grep -Fq 'In `APPROVE` mode, preserve the existing behavior: do not close the issue, push, commit' "$skill" || { echo "APPROVE mode must preserve the manual push/close boundary" >&2; exit 1; }

# The Claude Code adapter surface ([S28], ISSUE-020): every file under agents/ is inventoried with its
# tool set and its hook registration, because those are what makes agents/<role>.md the adapter that
# installs the role's gates. The model and the turn budget of a role are NOT pinned here any more and
# no agent file may name a model at all: which provider, model and execution mode a role runs on is
# resolved by the Herdr profile alone (ISSUE-014), so a pin here would freeze exactly the coupling
# this migration removed.
[[ "$(ls "$agents"/*.md | wc -l)" -eq "${#all_agents[@]}" ]] || { echo "every file under $agents/ must be listed in all_agents" >&2; exit 1; }
declare -A baseline_tools=(
  [issue-selector]='Bash'
  [issue-planner]='Read, Grep, Glob, Bash, Write, Edit'
  [work-package-planner]='Read, Grep, Glob, Bash, Write, Agent'
  [issue-implementer]='Read, Edit, Write, Grep, Glob, Bash, Agent'
  [implementation-merger]='Read, Edit, Write, Grep, Glob, Bash, Agent'
  [acceptance-verifier]='Read, Grep, Glob, Bash, Write, Agent, ToolSearch, mcp__claude-in-chrome__tabs_context_mcp, mcp__claude-in-chrome__tabs_create_mcp, mcp__claude-in-chrome__tabs_close_mcp, mcp__claude-in-chrome__navigate, mcp__claude-in-chrome__computer, mcp__claude-in-chrome__read_page, mcp__claude-in-chrome__find, mcp__claude-in-chrome__get_page_text, mcp__claude-in-chrome__form_input, mcp__claude-in-chrome__javascript_tool, mcp__claude-in-chrome__read_console_messages, mcp__claude-in-chrome__read_network_requests, mcp__claude-in-chrome__resize_window, mcp__claude-in-chrome__gif_creator'
  [implementation-fixer]='Read, Edit, Write, Grep, Glob, Bash, Agent'
  [issue-close]='Bash'
)
# Gate registrations (PreToolUse `type: command` entries, counted inside the PreToolUse block) exist
# only in the planner, the implementer and the fixer (no-full-gate, ISSUE-062). Every agent registers
# the progress PostToolUse hook exactly once; an agent without gates may register only that hook.
declare -A baseline_hooks=([issue-planner]=3 [issue-implementer]=2 [implementation-fixer]=1)
for agent in "${all_agents[@]}"; do
  f="$agents/$agent.md"
  frontmatter="$(awk 'NR==1 {next} /^---$/ {exit} {print}' "$f")"
  [[ "$(grep -c '^model:' <<<"$frontmatter" || true)" -eq 0 ]] || { echo "$agent must not pin a model; the runtime of a role comes from its Herdr profile ([S28], ISSUE-020)" >&2; exit 1; }
  grep -Fxq "tools: ${baseline_tools[$agent]}" <<<"$frontmatter" || { echo "$agent must keep tools '${baseline_tools[$agent]}'" >&2; exit 1; }
  hooks_n="$(grep -c '^hooks:$' <<<"$frontmatter" || true)"
  commands_n="$(grep -c 'type: command' <<<"$frontmatter" || true)"
  pre_block="$(awk '/^  PreToolUse:$/ {on=1; next} /^[^ ]|^  [^ ]/ {on=0} on' <<<"$frontmatter")"
  post_block="$(awk '/^  PostToolUse:$/ {on=1; next} /^[^ ]|^  [^ ]/ {on=0} on' <<<"$frontmatter")"
  pre_commands_n="$(grep -c 'type: command' <<<"$pre_block" || true)"
  post_commands_n="$(grep -c 'type: command' <<<"$post_block" || true)"
  progress_n="$(grep -c 'command: bash "${CLAUDE_PLUGIN_ROOT}/scripts/hooks/record-tool-progress.sh"$' <<<"$post_block" || true)"
  [[ "$hooks_n" -eq 1 && "$post_commands_n" -eq 1 && "$progress_n" -eq 1 ]] || { echo "$agent must register the progress PostToolUse hook exactly once and no other PostToolUse hook, got hooks=$hooks_n post_commands=$post_commands_n progress=$progress_n" >&2; exit 1; }
  if [[ -n "${baseline_hooks[$agent]:-}" ]]; then
    grep -q '^  PreToolUse:$' <<<"$frontmatter" || { echo "$agent gates must be PreToolUse hooks" >&2; exit 1; }
    [[ "$pre_commands_n" -eq "${baseline_hooks[$agent]}" && "$commands_n" -eq "$((baseline_hooks[$agent] + 1))" ]] || { echo "$agent must register exactly ${baseline_hooks[$agent]} PreToolUse command hook(s), got pre_commands=$pre_commands_n commands=$commands_n" >&2; exit 1; }
  else
    [[ "$commands_n" -eq 1 ]] && ! grep -q '^  PreToolUse:$' <<<"$frontmatter" || { echo "$agent must register only the progress PostToolUse hook, got commands=$commands_n" >&2; exit 1; }
  fi
done
# [S28] The architecture describes the end state: section 6 lists the roles by what they do, not by
# which runtime they get, and section 8 is the profile flow instead of a provider-specific surface.
arch_doc=workflow-architecture.md
grep -Fq '| Role | Gates | Writes | Status key | Report |' "$arch_doc"   || { echo "$arch_doc section 6 must list Role, Gates, Writes, Status key and Report ([S28], ISSUE-020)" >&2; exit 1; }
if grep -Eq '^\| (Role|`[a-z-]+`) \| .*(Runtime today|Claude Code subagent)' "$arch_doc"; then
  echo "$arch_doc must not carry a runtime column any more: the runtime of a role is its Herdr profile ([S28], ISSUE-020)" >&2; exit 1
fi
arch_section6="$(sed -n '/^| Role | Gates | Writes | Status key | Report |/,/^## 7\./p' "$arch_doc")"
[[ "$(grep -c '^| `[a-z-]*` |' <<<"$arch_section6" || true)" -eq 8 ]]   || { echo "$arch_doc section 6 must list the eight roles ([S28], ISSUE-020)" >&2; exit 1; }
grep -Fq 'Every role starts only through its Herdr profile. Claude Code subagents: none.' "$arch_doc"   || { echo "$arch_doc must state that every role starts through its Herdr profile and none as a subagent ([S28], ISSUE-020)" >&2; exit 1; }
grep -q '^## 8\. Role → runtime: the profile flow' "$arch_doc"   || { echo "$arch_doc section 8 must be the profile flow ([S28], ISSUE-020)" >&2; exit 1; }
arch_section8="$(sed -n '/^## 8\. Role → runtime: the profile flow/,$p' "$arch_doc")"
for needle in 'roles.sh gates' 'profile resolve' 'herdr-agent.sh' 'profiles.ini' 'gates = hooks' 'claude_adapter_argv'   'agents/*.md' 'skills/develop-issue/SKILL.md' 'skills/setup/SKILL.md' README.md; do
  grep -Fq "$needle" <<<"$arch_section8" || { echo "$arch_doc section 8 must name $needle ([S28], ISSUE-020)" >&2; exit 1; }
done
if grep -Fq 'CLAUDE_ISSUE_HERDR_AGENT_KIND' "$arch_doc"; then
  echo "$arch_doc must not document the removed kind override any more ([S28], ISSUE-020)" >&2; exit 1
fi
# The safeguard matrix marks the capability dependencies of the migration as a bullet list (S<n> rows
# stay the matrix rows parsed below).
matrix_doc=safeguards.md
grep -q '^## Provider-neutral migration' "$matrix_doc" || { echo "$matrix_doc must carry the provider-neutral migration section" >&2; exit 1; }
for id in S1 S2 S3 S12 S13 S17 S18 S19 S20; do
  grep -Eq "^- $id[: ]" "$matrix_doc" || { echo "$matrix_doc must mark the capability dependency of $id" >&2; exit 1; }
done
# [S21] Logical role identity (ISSUE-013): scripts/roles.sh is the canonical, provider-neutral list of
# the workflow roles. Its ids are exactly the agent names, they are independent of issue and package
# ids, unknown roles are refused deterministically, and nothing under scripts/ names a provider, a
# model or an execution mode: resolving a role to a runtime is Herdr's job, never the plugin's.
roles_sh=$scripts/roles.sh
[[ -x "$roles_sh" ]] || { echo "missing or non-executable $roles_sh" >&2; exit 1; }
bash -n "$roles_sh"
expected_roles=$'issue-selector\nissue-planner\nwork-package-planner\nissue-implementer\nimplementation-merger\nacceptance-verifier\nimplementation-fixer\nissue-close'
roles_listed="$(bash "$roles_sh" list)"
[[ "$roles_listed" == "$expected_roles" ]] || { echo "roles.sh list must print the eight workflow roles in workflow order (ISSUE-013), got: $roles_listed" >&2; exit 1; }
agent_ids="$(ls "$agents" | sed 's/\.md$//' | sort)"
[[ "$(printf '%s\n' "$roles_listed" | sort)" == "$agent_ids" ]] || { echo "the role ids must be exactly the agent names under $agents/ (ISSUE-013)" >&2; exit 1; }
while IFS= read -r role; do
  bash "$roles_sh" check "$role" >/dev/null 2>&1 || { echo "roles.sh check $role must exit 0 (ISSUE-013)" >&2; exit 1; }
done <<<"$roles_listed"
for bad in bogus wp-a 9 iw9-wp-a single Issue-Implementer claude ''; do
  set +e; bash "$roles_sh" check "$bad" >/dev/null 2>&1; role_rc=$?; set -e
  [[ "$role_rc" -eq 64 ]] || { echo "roles.sh check '$bad' must exit 64, got $role_rc (ISSUE-013)" >&2; exit 1; }
done
for bad_usage in "" "list extra" "check" "frob"; do
  set +e; bash "$roles_sh" $bad_usage >/dev/null 2>&1; role_rc=$?; set -e
  [[ "$role_rc" -eq 64 ]] || { echo "roles.sh '$bad_usage' must exit 64, got $role_rc (ISSUE-013)" >&2; exit 1; }
done
if grep -rEiq '(^|[^a-z])(haiku|sonnet|opus|gpt-[0-9]|gemini)([^a-z]|$)' "$scripts"; then
  echo "scripts/ must not carry a provider or model catalogue; roles map to no provider, model or mode (ISSUE-013)" >&2
  exit 1
fi
grep -Fq 'herdr-agent.sh" start <number> <ctx> --role issue-implementer' "$skill" || { echo "the skill must start its implementer by logical role (ISSUE-013)" >&2; exit 1; }
grep -Fq 'roles.sh' "$skill" || { echo "the skill must name scripts/roles.sh as the role list (ISSUE-013)" >&2; exit 1; }
for doc in README.md $skills/setup/SKILL.md; do
  grep -Fq 'roles.sh' "$doc" || { echo "$doc must name scripts/roles.sh (ISSUE-013)" >&2; exit 1; }
  grep -Fq -- '--role' "$doc" || { echo "$doc must document the --role flag (ISSUE-013)" >&2; exit 1; }
done
grep -Fq -- '--role' $scripts/herdr-agent.sh || { echo "herdr-agent.sh must take the role per call (ISSUE-013)" >&2; exit 1; }
grep -Fq 'roles.sh' $scripts/herdr-agent.sh || { echo "herdr-agent.sh must validate roles through roles.sh (ISSUE-013)" >&2; exit 1; }

# [S18] Blocked/approval safety on Herdr: a dialog is the user's decision; the orchestrator stops,
# shows the screen, asks, and only then carries one decision through `herdr-agent.sh answer`
# (the only key-sending path, pinned by tests/test-herdr-answer.sh). Idle plus a visible dialog is
# never complete, answers are never looped, cancel ends as BLOCKED with cleanup.
grep -Fq 'Blocked or interactive implementer' "$skill" || { echo "workflow must document the blocked/interactive implementer path" >&2; exit 1; }
grep -Fq 'A dialog is a decision of the user, never yours' "$skill" || { echo "workflow must leave dialogs to the user" >&2; exit 1; }
grep -Fq 'Never treat an idle agent with a visible dialog as complete' "$skill" || { echo "workflow must not treat idle+dialog as complete" >&2; exit 1; }
grep -Fq 'never resend the prompt, and never send a key on your own' "$skill" || { echo "workflow must never resend or send keys on its own" >&2; exit 1; }
grep -Fq 'herdr/<ctx>.output.txt' "$skill" || { echo "workflow must show the observe output path" >&2; exit 1; }
grep -Fq 'Ask with AskUserQuestion, offering exactly `approve`, `reject`, `cancel`, `inspect` and `done in pane`' "$skill" || { echo "workflow must ask the user before answering, including done in pane (issue #134)" >&2; exit 1; }
grep -Fq 'answered_in_pane' "$skill" || { echo "workflow must handle answer reason answered_in_pane (issue #134)" >&2; exit 1; }
grep -Fq 'Only after an explicit user choice run' "$skill" && grep -Fq 'herdr-agent.sh" answer <number> <ctx> --decision <choice> --expect' "$skill" || { echo "workflow must call answer only after an explicit user choice, with --expect" >&2; exit 1; }
grep -Fq 'Never loop `answer` automatically and never answer on the user'"'"'s behalf' "$skill" || { echo "workflow must never loop answer or answer for the user" >&2; exit 1; }
grep -Fq 'On `cancel`, or when the user does not decide, proceed like `IMPLEMENTATION_STATUS: BLOCKED`' "$skill" || { echo "workflow must end a cancelled dialog as BLOCKED" >&2; exit 1; }
grep -Fq 'herdr-context.sh" cleanup <number>' "$skill" || { echo "workflow must close the Herdr contexts on cancel" >&2; exit 1; }
[[ "$(grep -c 'herdr-agent.sh" answer' "$skill")" -eq 1 ]] || { echo "answer must be invoked from exactly one place of the skill" >&2; exit 1; }
if grep -Eq 'send-keys|answer (the dialog )?automatically' "$skill"; then
  echo "workflow must never send keys or auto-answer runtime dialogs" >&2; exit 1
fi
answer_test=tests/test-herdr-answer.sh
[[ -x "$answer_test" ]] || { echo "missing or non-executable $answer_test" >&2; exit 1; }
grep -Fq 'send-keys must occur only inside cmd_answer' "$answer_test" || { echo "$answer_test must pin send-keys to cmd_answer" >&2; exit 1; }
# [S19] Implementer status from evidence only: the result of a Herdr-run implementer is collected by
# scripts/herdr-result.sh from the report's IMPLEMENTATION_STATUS line and the worktree, never from
# the agent state (idle/done prove nothing) or the pane text; MISSING/INCOMPLETE count as
# continuations within the bound, AMBIGUOUS goes through observe, BLOCKED stops, a Herdr runtime
# failure is reported apart from a verifier verdict, and the verifier/fixer loop stays the only
# PASS authority (pinned by tests/test-herdr-result.sh).
grep -Fq 'Collecting implementer results' "$skill" || { echo "workflow must document the result collection of Herdr implementers" >&2; exit 1; }
grep -Fq 'idle or done never proves correctness' "$skill" || { echo "workflow must not treat idle/done as a result" >&2; exit 1; }
grep -Fq 'nothing the agent printed in its pane is a status' "$skill" || { echo "workflow must not read a status from the pane" >&2; exit 1; }
grep -Fq 'comes from evidence only' "$skill" || { echo "workflow must derive the status from evidence only" >&2; exit 1; }
grep -Fq 'herdr-result.sh" collect <number> <ctx> --report' "$skill" || { echo "workflow must collect results through herdr-result.sh with the report path" >&2; exit 1; }
[[ "$(grep -c 'herdr-result.sh" collect' "$skill")" -eq 1 ]] || { echo "collect must be invoked from exactly one place of the skill" >&2; exit 1; }
grep -Fq 'herdr/<ctx>.result.json' "$skill" && grep -Fq 'logs/<ctx>/herdr-agent.txt' "$skill" || { echo "workflow must name the result and pane-text paths" >&2; exit 1; }
grep -Fq 'name those paths, never read them' "$skill" || { echo "workflow must not read the result or pane files" >&2; exit 1; }
grep -Fq 'continue with the report path' "$skill" && grep -Fq 'the merger for packages' "$skill" && grep -Fq 'the verifier for single mode' "$skill" || { echo "READY results must feed the existing merger/verifier path" >&2; exit 1; }
grep -Fq 'This counts as one continuation of `max_continuations`' "$skill" || { echo "MISSING/INCOMPLETE must consume the continuation bound" >&2; exit 1; }
grep -Fq 'fresh agent with exactly the same inputs plus `CONTINUE: yes`' "$skill" || { echo "a cut-off Herdr implementer must be continued by a fresh agent" >&2; exit 1; }
grep -Fq 'herdr-agent.sh" observe <number> <ctx>` first' "$skill" || { echo "AMBIGUOUS must go through observe first" >&2; exit 1; }
grep -Fq 'Exit 7 (`BLOCKED`' "$skill" || { echo "a collected BLOCKED must stop" >&2; exit 1; }
grep -Fq 'It is never a verifier verdict, and a later `VERIFICATION: FAIL` is never a Herdr failure' "$skill" || { echo "Herdr failures and verifier failures must be diagnosed separately" >&2; exit 1; }
grep -Fq 'remains the only PASS authority' "$skill" || { echo "the verifier/fixer loop must remain the only PASS authority" >&2; exit 1; }
if grep -Eiq 'agent (is|reports|says) (done|idle)[^.]*(complete|success|pass)|pane (text|output)[^.]*(status|complete)' "$skill"; then
  echo "workflow must never derive completion from the agent state or pane text" >&2; exit 1
fi
result_test=tests/test-herdr-result.sh
[[ -x "$result_test" ]] || { echo "missing or non-executable $result_test" >&2; exit 1; }
grep -Fq 'never decides' "$result_test" || { echo "$result_test must pin that the agent state never decides" >&2; exit 1; }
result_sh=$scripts/herdr-result.sh
[[ -x "$result_sh" ]] || { echo "missing or non-executable $result_sh" >&2; exit 1; }
if grep -v '^[[:space:]]*#' "$result_sh" | grep -E 'send-keys|agent prompt|agent start' >/dev/null; then
  echo "herdr-result.sh must never act on the agent" >&2; exit 1
fi

# [S20] Herdr runtime for the implementers (ISSUE-009 cutover): the skill probes Herdr before the
# first agent and reports "Herdr unavailable" apart from the configuration gate, runs every
# implementer through herdr-context.sh open -> herdr-agent.sh start -> prompt (exactly one call
# site, from a file with paths only) -> bounded wait rounds -> herdr-result.sh collect, closes the
# Herdr contexts before work-packages.sh merge/finalize/cleanup, continues a cut-off implementer
# with a fresh agent within the S12 bound, never bypasses permissions and never runs implementers
# as subagents any more (pinned end-to-end by tests/test-herdr-workflow.sh).
grep -Fq 'herdr.sh" probe' "$skill" || { echo "workflow must probe Herdr in step 0" >&2; exit 1; }
grep -Fq '"server":true' "$skill" || { echo "workflow must require a running Herdr server" >&2; exit 1; }
grep -Fq 'Herdr unavailable' "$skill" && grep -Fq 'never reported as a configuration error' "$skill" || { echo "workflow must report Herdr unavailability as its own failure domain" >&2; exit 1; }
grep -Fq 'never fall back to running implementers as subagents' "$skill" || { echo "workflow must not fall back to subagent implementers" >&2; exit 1; }
if grep -Eq 'Delegate to `issue-implementer`|`issue-implementer` agents of (a|one) (batch|work-package batch)|Start all `issue-implementer`' "$skill"; then
  echo "workflow must not run implementers as subagents after the Herdr cutover" >&2; exit 1
fi
grep -Fq 'herdr-context.sh" open <number> single' "$skill" && grep -Fq 'herdr-context.sh" open <number> wp-<id>' "$skill" || { echo "workflow must open a Herdr context per implementer" >&2; exit 1; }
grep -Fq 'herdr-agent.sh" start <number> <ctx>' "$skill" || { echo "workflow must start implementers through herdr-agent.sh" >&2; exit 1; }
grep -Fq 'herdr-agent.sh" prompt <number> <ctx> --file <prompt file>' "$skill" || { echo "workflow must prompt from a file" >&2; exit 1; }
# Exactly one prompt call site per lifecycle: the implementer's (4e.2) and, since ISSUE-017, the
# role lifecycle of section R. A prompt is never sent from anywhere else.
[[ "$(grep -c 'herdr-agent.sh" prompt' "$skill")" -eq 2 ]] || { echo "prompt must be invoked from exactly one place per lifecycle of the skill" >&2; exit 1; }
grep -Fq 'herdr/single.prompt.md' "$skill" && grep -Fq 'herdr/wp-<id>.prompt.md' "$skill" || { echo "workflow must name the prompt files" >&2; exit 1; }
for line in 'MODE: package' 'ROLE: issue-implementer' 'REPO: <main repository path>' 'ISSUE: <number>' 'PACKAGE: <id>' 'SPEC: <absolute spec path>' 'WORKTREE: <absolute worktree path>' 'BRANCH: issue/<number>-wp-<id>' 'BASE: <baseCommit>' 'TEST: <test command>' 'REPORT: <repo>/.claude/worktrees/workflow/issue-<number>/reports/wp-<id>.md' 'MODE: single' 'REPORT: <repo>/.claude/worktrees/workflow/issue-<number>/reports/single.md'; do
  grep -Fq "\`$line\`" "$skill" || { echo "the implementer prompt must carry $line" >&2; exit 1; }
done
grep -Fq 'paths only, never file contents' "$skill" || { echo "the prompt file must carry paths only" >&2; exit 1; }
grep -Fq 'herdr-agent.sh" wait <number> <ctx>' "$skill" || { echo "workflow must wait through herdr-agent.sh" >&2; exit 1; }
grep -q 'CLAUDE_ISSUE_HERDR_MAX_WAIT_ROUNDS' "$skill" && grep -Fq 'defaulting to `15`' "$skill" || { echo "wait rounds must be bounded by CLAUDE_ISSUE_HERDR_MAX_WAIT_ROUNDS (default 15, issue #134)" >&2; exit 1; }
grep -Fq 'wait budget exhausted after <n> rounds' "$skill" || { echo "an exhausted wait budget must be reported as a blocker" >&2; exit 1; }
grep -Fq 'a stall or timeout never proves non-delivery' "$skill" || { echo "workflow must not treat a stall/timeout as non-delivery" >&2; exit 1; }
grep -Fq 'a second ambiguous delivery stops' "$skill" || { echo "an ambiguous delivery must never be retried indefinitely" >&2; exit 1; }
grep -Fq 'this happens before any `work-packages.sh merge`, `finalize` or `cleanup`' "$skill" || { echo "Herdr contexts must be closed before merge/finalize/cleanup" >&2; exit 1; }
grep -Fq 'herdr-context.sh" close <number> wp-<id>' "$skill" && grep -Fq 'herdr-context.sh" close <number> single' "$skill" || { echo "workflow must close every context" >&2; exit 1; }
grep -Fq 'Never pass `--dangerously-skip-permissions`' "$skill" || { echo "workflow must never bypass permissions" >&2; exit 1; }
# ISSUE-018: the implementer step names no adapter argument any more; it names what confirms the
# role's gates instead, and the refusal that stops an unconfirmed one.
grep -Fq 'gatesEnforcedBy' "$skill" && grep -Fq 'gates_unenforceable' "$skill" || { echo "workflow must state what confirms the implementer's gates and how an unconfirmed one is refused (ISSUE-018)" >&2; exit 1; }
grep -Fq 'never run `work-packages.sh cleanup` yourself' "$skill" || { echo "workflow must leave work-packages.sh cleanup to the user" >&2; exit 1; }
if grep -E 'dangerously-skip-permissions|bypassPermissions' "$skill" | grep -v 'Never pass' >/dev/null; then
  echo "workflow must never enable a permission bypass" >&2; exit 1
fi
workflow_test=tests/test-herdr-workflow.sh
[[ -x "$workflow_test" ]] || { echo "missing or non-executable $workflow_test" >&2; exit 1; }
grep -Fq 'herdr workflow checks passed' "$workflow_test" || { echo "$workflow_test must be the end-to-end fixture" >&2; exit 1; }
smoke_test=tests/test-herdr-smoke.sh
[[ -x "$smoke_test" ]] || { echo "missing or non-executable $smoke_test" >&2; exit 1; }
grep -Fq 'CLAUDE_ISSUE_HERDR_SMOKE' "$smoke_test" || { echo "$smoke_test must be opt-in" >&2; exit 1; }

# [S22] Portable role contracts (ISSUE-016): roles/<role>.md is the provider-neutral contract of a
# role — purpose, inputs, writes, gates, report protocol and rules, with no frontmatter, no runtime
# metadata and no model name. agents/<role>.md is the Claude Code adapter: its frontmatter is
# hand-maintained, its body is the contract byte for byte (roles.sh sync, proven by check-sync). The
# gates a role needs are declared by roles.sh gates and are mechanical checkers that run standalone
# as well as PreToolUse hooks, so a runtime without hooks can enforce them and one that cannot is
# refused (gates_unenforceable) instead of running the role unguarded.
roles_dir=roles
[[ -d "$roles_dir" ]] || { echo "missing $roles_dir/ (ISSUE-016)" >&2; exit 1; }
[[ "$(ls "$roles_dir"/*.md | wc -l)" -eq "${#all_agents[@]}" ]] || { echo "$roles_dir/ must hold exactly one contract per role (ISSUE-016)" >&2; exit 1; }
declare -A contract_status=(
  [issue-selector]='ISSUE_SELECTION:' [issue-planner]='PLAN_STATUS:' [work-package-planner]='WORK PACKAGES:'
  [issue-implementer]='IMPLEMENTATION_STATUS:' [implementation-merger]='MERGE_STATUS:'
  [acceptance-verifier]='VERIFICATION:' [implementation-fixer]='FIX_STATUS:' [issue-close]='ISSUE_CLOSE:'
)
for role in "${all_agents[@]}"; do
  contract="$roles_dir/$role.md"
  [[ -f "$contract" ]] || { echo "missing $contract (ISSUE-016)" >&2; exit 1; }
  [[ "$(sed -n '1p' "$contract")" == "# Role: $role" ]] || { echo "$contract must start with '# Role: $role' (ISSUE-016)" >&2; exit 1; }
  for heading in '## Purpose' '## Inputs' '## Writes' '## Gates' '## Report protocol'; do
    grep -Fxq "$heading" "$contract" || { echo "$contract must carry the section '$heading' (ISSUE-016)" >&2; exit 1; }
  done
  if grep -Eq '^(model|maxTurns|permissionMode|disallowedTools|tools|hooks|name|description):' "$contract"; then
    echo "$contract must carry no agent frontmatter key: runtime metadata belongs to the adapter (ISSUE-016)" >&2
    exit 1
  fi
  if grep -Eiq '(^|[^a-z])(haiku|sonnet|opus|gpt-[0-9]|gemini)([^a-z]|$)' "$contract"; then
    echo "$contract must not name a model (ISSUE-016)" >&2
    exit 1
  fi
  grep -Fq "${contract_status[$role]}" "$contract" || { echo "$contract must pin its status line '${contract_status[$role]}' (ISSUE-016)" >&2; exit 1; }
  # The adapter is the frontmatter plus the contract, byte for byte.
  agent_body="$(sed '1,/^---$/d' "$agents/$role.md" | tail -n +2)"
  [[ "$agent_body" == "$(cat "$contract")" ]] || { echo "$agents/$role.md body must be $contract byte for byte; run 'bash scripts/roles.sh sync' (ISSUE-016)" >&2; exit 1; }
done
# roles.sh contract | gates | render | sync | check-sync.
[[ "$(bash "$roles_sh" contract issue-implementer)" == *"/roles/issue-implementer.md" ]] || { echo "roles.sh contract must print the contract path (ISSUE-016)" >&2; exit 1; }
declare -A role_gates_expected=(
  [issue-selector]='' [issue-planner]=$'run-quiet\nbounded-inspection\nplan-write' [work-package-planner]=''
  [issue-implementer]=$'run-quiet\nno-full-gate' [implementation-merger]='' [acceptance-verifier]=''
  [implementation-fixer]='no-full-gate' [issue-close]=''
)
for role in "${all_agents[@]}"; do
  gates_out="$(bash "$roles_sh" gates "$role")"
  [[ "$gates_out" == "${role_gates_expected[$role]}" ]] || { echo "roles.sh gates $role must print '${role_gates_expected[$role]}', got '$gates_out' (ISSUE-016)" >&2; exit 1; }
done
for bad_usage in "gates" "gates bogus" "contract bogus" "render bogus" "check-sync extra" "sync bogus"; do
  set +e; bash "$roles_sh" $bad_usage >/dev/null 2>&1; role_rc=$?; set -e
  [[ "$role_rc" -eq 64 ]] || { echo "roles.sh '$bad_usage' must exit 64, got $role_rc (ISSUE-016)" >&2; exit 1; }
done
bash "$roles_sh" check-sync >/dev/null || { echo "roles.sh check-sync must exit 0 for this tree (ISSUE-016)" >&2; exit 1; }
# Drift is reported with exit 1 naming the role, and sync repairs it (proven on a throw-away copy).
sync_dir="$(fixture_tmpdir claude-roles-sync-test)"
mkdir -p "$sync_dir/scripts" "$sync_dir/agents" "$sync_dir/roles"
cp "$roles_sh" "$sync_dir/scripts/roles.sh"
cp "$roles_dir"/*.md "$sync_dir/roles/"
cp "$agents"/*.md "$sync_dir/agents/"
bash "$sync_dir/scripts/roles.sh" check-sync >/dev/null || { echo "a copy of the tree must be in sync (ISSUE-016)" >&2; exit 1; }
printf '\nA sentence that the contract does not carry.\n' >>"$sync_dir/agents/issue-implementer.md"
set +e
sync_out="$(bash "$sync_dir/scripts/roles.sh" check-sync 2>&1)"; sync_rc=$?
set -e
[[ "$sync_rc" -eq 1 && "$sync_out" == *"issue-implementer"* ]] || { echo "roles.sh check-sync must exit 1 naming the drifted role, got $sync_rc: $sync_out (ISSUE-016)" >&2; exit 1; }
bash "$sync_dir/scripts/roles.sh" sync issue-implementer >/dev/null
bash "$sync_dir/scripts/roles.sh" check-sync >/dev/null || { echo "roles.sh sync must repair the drift (ISSUE-016)" >&2; exit 1; }
rm -rf "$sync_dir"
# Long-running commands (issue #69): every role that runs builds or the verification gate
# carries a `## Long-running commands` section telling it to run them in the foreground instead of a
# background shell, and the verifier's verification step 4 points the complete gate at that section.
for role in acceptance-verifier issue-implementer implementation-fixer implementation-merger; do
  contract="$roles_dir/$role.md"
  grep -Fxq '## Long-running commands' "$contract" || { echo "$contract must carry the section '## Long-running commands' (issue #69)" >&2; exit 1; }
  long_running_body="$(awk '/^## Long-running commands$/ { inside = 1; next } inside && /^## / { exit } inside { print }' "$contract")"
  for phrase in 'in the foreground' 'background shell'; do
    [[ "$long_running_body" == *"$phrase"* ]] || { echo "$contract '## Long-running commands' must contain '$phrase' (issue #69)" >&2; exit 1; }
  done
done
verifier_step4="$(awk '/^## Verification procedure$/ { inside = 1; next } inside && /^## / { exit } inside && /^4\. / { print }' "$roles_dir/acceptance-verifier.md")"
[[ -n "$verifier_step4" ]] || { echo "$roles_dir/acceptance-verifier.md '## Verification procedure' must carry a step 4 (issue #69)" >&2; exit 1; }
[[ "$verifier_step4" == *'Long-running commands'* ]] || { echo "$roles_dir/acceptance-verifier.md verification step 4 must reference '## Long-running commands' (issue #69)" >&2; exit 1; }
# Background shells and narrow test runs (issue #135): every role that runs builds or tests waits for or
# stops its background shells before the status line, the planners never run or time the whole suite,
# the README recommends a low parallelism for slow test files, and the adapters stay in sync.
for role in issue-planner issue-implementer implementation-fixer implementation-merger acceptance-verifier; do
  contract="$roles_dir/$role.md"
  grep -Fxq '## Long-running commands' "$contract" || { echo "$contract must carry the section '## Long-running commands' (issue #135)" >&2; exit 1; }
  long_running_body="$(awk '/^## Long-running commands$/ { inside = 1; next } inside && /^## / { exit } inside { print }' "$contract")"
  for phrase in 'wait for or stop every background shell you started' 'never start a test run while the same run is still running' 'the status line is your last action'; do
    [[ "$long_running_body" == *"$phrase"* ]] || { echo "$contract '## Long-running commands' must contain '$phrase' (issue #135)" >&2; exit 1; }
  done
done
for phrase in 'Never run the complete verification command or the whole test suite' 'never time a suite run'; do
  grep -Fq "$phrase" "$roles_dir/issue-planner.md" || { echo "$roles_dir/issue-planner.md must contain '$phrase' (issue #135)" >&2; exit 1; }
done
for phrase in 'the narrowest available' 'instead of the whole test file'; do
  grep -Fq "$phrase" "$roles_dir/work-package-planner.md" || { echo "$roles_dir/work-package-planner.md must contain '$phrase' (issue #135)" >&2; exit 1; }
done
awk 'index($0, "CLAUDE_ISSUE_MAX_PARALLEL_IMPLEMENTERS") && index($0, "slow test files") { found = 1 } END { exit !found }' "$plugin_root/README.md" \
  || { echo "$plugin_root/README.md must recommend a low CLAUDE_ISSUE_MAX_PARALLEL_IMPLEMENTERS for slow test files on one line (issue #135)" >&2; exit 1; }
bash "$roles_sh" check-sync >/dev/null || { echo "$roles_sh check-sync must exit 0: role adapters out of sync (issue #135)" >&2; exit 1; }
# Two-phase verification with a fail-fast full gate (issue #78): phase 1 (acceptance and focused checks)
# runs to completion before phase 2, which runs the complete verification command exactly once and only
# when phase 1 is fully green; otherwise the gate is SKIPPED and commands.md says why.
verifier_contract="$roles_dir/acceptance-verifier.md"
verifier_procedure="$(awk '/^## Verification procedure$/ { inside = 1; next } inside && /^## / { exit } inside { print }' "$verifier_contract")"
[[ -n "$verifier_procedure" ]] || { echo "$verifier_contract must carry '## Verification procedure' (issue #78)" >&2; exit 1; }
phase1_line="$(awk '/^## Verification procedure$/ { inside = 1; next } inside && /^## / { exit } inside && /Phase 1/ { print NR; exit }' "$verifier_contract")"
phase2_line="$(awk '/^## Verification procedure$/ { inside = 1; next } inside && /^## / { exit } inside && /Phase 2/ { print NR; exit }' "$verifier_contract")"
step4_line="$(awk '/^## Verification procedure$/ { inside = 1; next } inside && /^## / { exit } inside && /^4\. / { print NR; exit }' "$verifier_contract")"
[[ -n "$phase1_line" && -n "$phase2_line" && -n "$step4_line" ]] || { echo "$verifier_contract '## Verification procedure' must carry 'Phase 1', 'Phase 2' and a step 4 (issue #78)" >&2; exit 1; }
(( phase1_line < phase2_line && phase1_line < step4_line && phase2_line < step4_line )) || { echo "$verifier_contract '## Verification procedure' must order Phase 1 before Phase 2 before step 4, got $phase1_line/$phase2_line/$step4_line (issue #78)" >&2; exit 1; }
for phrase in 'exactly once' 'Long-running commands'; do
  [[ "$verifier_step4" == *"$phrase"* ]] || { echo "$verifier_contract verification step 4 must contain '$phrase' (issue #78)" >&2; exit 1; }
done
for phrase in 'FULL_GATE: SKIPPED' 'VERIFICATION: FAIL' 'VERIFICATION: BLOCKED' 'never stops at its first' 'commands.md'; do
  [[ "$verifier_procedure" == *"$phrase"* ]] || { echo "$verifier_contract '## Verification procedure' must contain '$phrase' (issue #78)" >&2; exit 1; }
done
verifier_protocol="$(awk '/^## Report protocol$/ { inside = 1; next } inside && /^## / { exit } inside { print }' "$verifier_contract")"
[[ "$verifier_protocol" == *'FULL_GATE: PASS | FAIL | SKIPPED'* ]] || { echo "$verifier_contract '## Report protocol' must list 'FULL_GATE: PASS | FAIL | SKIPPED' (issue #78)" >&2; exit 1; }
grep -Eq '^- `VERIFICATION: PASS` only when .*`FULL_GATE: PASS`' "$verifier_contract" || { echo "$verifier_contract PASS line must require 'FULL_GATE: PASS' (issue #78)" >&2; exit 1; }
[[ "$verifier_protocol" == *'commands.md'* ]] || { echo "$verifier_contract '## Report protocol' must name commands.md (issue #78)" >&2; exit 1; }
# The fixer and the fix loop stay unchanged: the fixer gets only proven failures, never claims the gate,
# and a fresh verifier decides the next verdict.
for phrase in 'a fresh `acceptance-verifier` alone decides PASS, FAIL or BLOCKED' 'Do not claim the complete gate passes'; do
  grep -Fq "$phrase" "$roles_dir/implementation-fixer.md" || { echo "$roles_dir/implementation-fixer.md must still contain '$phrase' (issue #78)" >&2; exit 1; }
done
grep -Fq 'fresh `acceptance-verifier` context' "$skills/develop-issue/SKILL.md" || { echo "develop-issue must still re-verify in a fresh acceptance-verifier context (issue #78)" >&2; exit 1; }
# The Claude Code adapter is regenerated from the contract.
bash "$roles_sh" check-sync >/dev/null || { echo "roles.sh check-sync must exit 0 after the verifier contract change (issue #78)" >&2; exit 1; }
# Full gate in PR-CI (issue #80): with a configured required CI check (`full_gate_mode` = ci) the
# verifier runs phase 1 only and ends READY_FOR_CI with FULL_GATE: CI_PENDING; the full gate passes
# only through atomic-pr.sh wait-ci on the exact pushed PR head. Without the key (local) nothing changes.
for f in "$verifier_contract" "$verifier"; do
  for phrase in 'FULL_GATE_MODE: ci | local' '`VERIFICATION: READY_FOR_CI` only in ci mode' 'CI_PENDING' \
    'never run the complete verification command' '(fail closed)'; do
    grep -Fq -- "$phrase" "$f" || { echo "$f must contain '$phrase' (issue #80)" >&2; exit 1; }
  done
done
fg_skill="$skills/develop-issue/SKILL.md"
for phrase in \
  'source "${CLAUDE_PLUGIN_ROOT}/scripts/config.sh" && full_gate_mode' \
  '`FULL_GATE_MODE: <full-gate-mode>` in every attempt' \
  "--status-key VERIFICATION --accept 'PASS|FAIL'" \
  "--status-key VERIFICATION --accept 'READY_FOR_CI|FAIL'" \
  'set <number> verification=READY_FOR_CI fullGate=CI_PENDING' \
  'set <number> fullGate=PASS fullGateHead=<commit>' \
  'WORKFLOW_RESULT: READY_FOR_CI' \
  '| `full_gate_missing` |' \
  ; do
  grep -Fq -- "$phrase" "$fg_skill" || { echo "$fg_skill must contain '$phrase' (issue #80)" >&2; exit 1; }
done
# Exactly one WORKFLOW_RESULT: PASS trigger, and it binds PASS to a green full gate on the exact head.
fg_pass_line="$(grep -F 'WORKFLOW_RESULT: PASS' "$fg_skill")"
[[ "$(grep -c 'WORKFLOW_RESULT: PASS' "$fg_skill")" -eq 1 ]] || { echo "$fg_skill must keep exactly one WORKFLOW_RESULT: PASS trigger (issue #80)" >&2; exit 1; }
for phrase in '`VERIFICATION: PASS` (`local` mode)' '`FULL_GATE: PASS` from `wait-ci` on the exact merged PR head' '`WORKFLOW_RESULT: READY_FOR_CI` instead'; do
  [[ "$fg_pass_line" == *"$phrase"* ]] || { echo "the WORKFLOW_RESULT: PASS trigger must contain '$phrase' (issue #80)" >&2; exit 1; }
done
# The develop-issue AUTO path stops full_gate_missing on wait-ci exit 3 after READY_FOR_CI.
fg_auto="$(awk '/^4\. In `AUTO` mode/ { f = 1 } f && /^5\. / { exit } f' "$fg_skill")"
[[ "$fg_auto" == *'after `VERIFICATION: READY_FOR_CI` it stops with `full_gate_missing`'* ]] \
  || { echo "develop-issue AUTO must stop full_gate_missing on wait-ci exit 3 under READY_FOR_CI (issue #80)" >&2; exit 1; }
[[ "$fg_auto" == *'never reused'* ]] || { echo "develop-issue AUTO must never reuse a CI result for another head (issue #80)" >&2; exit 1; }
# The atomic PR skill and auto-completion.md: `atomic-pr.sh verified` precedes the prepare, wait-ci
# exit 3 continues only after local PASS and stops full_gate_missing after READY_FOR_CI.
for doc in "$atomic_skill" "$auto_doc"; do
  s33_in_order "$(cat "$doc")" 'atomic-pr.sh" verified' 'atomic-pr.sh" prepare' \
    || { echo "$doc must run atomic-pr.sh verified before the prepare (issue #80)" >&2; exit 1; }
  for phrase in 'full_gate_missing' 'fullGate=PASS fullGateHead=<commit>' 'fullGate=CI_PENDING' 'fullGate=FAIL' \
    'Only after `VERIFICATION: PASS` (local full gate) continue with the gate' 'never reused for another head' 'READY_FOR_CI'; do
    grep -Fq -- "$phrase" "$doc" || { echo "$doc must contain '$phrase' (issue #80)" >&2; exit 1; }
  done
done
if grep -Fq 'last line is exactly `VERIFICATION: PASS`' "$atomic_skill"; then
  echo "$atomic_skill must check its precondition with atomic-pr.sh verified, not a PASS-only last line (issue #80)" >&2; exit 1
fi
# APPROVE never merges; PR_READY_TO_MERGE is shown only after wait-ci (and the gate) in that section.
fg_approve="$(awk '/^## 2\. APPROVE mode/ { f = 1; print; next } f && /^## / { exit } f' "$atomic_skill")"
[[ -n "$fg_approve" ]] || { echo "$atomic_skill must carry '## 2. APPROVE mode' (issue #80)" >&2; exit 1; }
if grep -Fq 'atomic-pr.sh" merge' <<<"$fg_approve"; then
  echo "$atomic_skill APPROVE section must never run atomic-pr.sh merge (issue #80)" >&2; exit 1
fi
s33_in_order "$fg_approve" 'atomic-pr.sh" wait-ci' 'atomic-pr.sh" gate' 'PR_READY_TO_MERGE' 'awaiting_manual_merge' \
  || { echo "$atomic_skill APPROVE must show PR_READY_TO_MERGE only after wait-ci and the gate (issue #80)" >&2; exit 1; }
[[ "$fg_approve" == *'never shows `PR_READY_TO_MERGE`'* ]] || { echo "$atomic_skill APPROVE must withhold PR_READY_TO_MERGE after a failed wait (issue #80)" >&2; exit 1; }
# Negative: an APPROVE copy that merges, or that shows PR_READY_TO_MERGE before wait-ci, is rejected.
fg_neg="$(awk '{ print } /^## 2\. APPROVE mode/ { print "Show `PR_READY_TO_MERGE: <url>` now." }' "$atomic_skill" | awk 'done { next } /^## 2\. APPROVE mode/ { f = 1; print; next } f && /^## / { done = 1; next } f')"
if s33_in_order "$fg_neg" 'atomic-pr.sh" wait-ci' 'atomic-pr.sh" gate' 'PR_READY_TO_MERGE' 2>/dev/null; then
  echo "an APPROVE section showing PR_READY_TO_MERGE before wait-ci must be rejected (issue #80)" >&2; exit 1
fi
grep -Fq 'Phase 2' "$agents/acceptance-verifier.md" || { echo "$agents/acceptance-verifier.md must carry 'Phase 2' from the contract (issue #78)" >&2; exit 1; }
# Browser classification (issue #84): the planner classifies the acceptance matrix with the verifier's
# own rendered-UI definition, the verifier cross-checks it and blocks (never PASS) on a wrong `no`, and
# the skill maps `dev-server.sh start` exit 4 `not_required` and presents BROWSER_REQUIRED.
planner_contract="$roles_dir/issue-planner.md"
# (a) the definition sentence is identical in both contracts.
ui_definition="$(grep -o 'A criterion needs a rendered UI when it is about [^.]*\.' "$verifier_contract" | sed -n 1p)"
[[ -n "$ui_definition" ]] || { echo "$verifier_contract must define when a criterion needs a rendered UI (issue #84)" >&2; exit 1; }
grep -Fq -- "$ui_definition" "$planner_contract" || { echo "$planner_contract must quote the verifier definition verbatim: $ui_definition (issue #84)" >&2; exit 1; }
# (b) the planner return block carries BROWSER_REQUIRED before PLAN_STATUS and stays at most ten lines.
planner_block="$(awk '/^## Report protocol$/ { inside = 1; next } inside && /^## / { exit } inside && /^```$/ { fence++; next } inside && fence == 1 { print }' "$planner_contract")"
[[ "$planner_block" == *'BROWSER_REQUIRED: yes | no'* ]] || { echo "$planner_contract return block must carry 'BROWSER_REQUIRED: yes | no' (issue #84)" >&2; exit 1; }
[[ "$(tail -n 1 <<<"$planner_block")" == 'PLAN_STATUS: READY | BLOCKED' ]] || { echo "$planner_contract return block must end with PLAN_STATUS (issue #84)" >&2; exit 1; }
browser_line="$(grep -n '^BROWSER_REQUIRED:' <<<"$planner_block" | cut -d: -f1)"
decisions_line="$(grep -n '^DECISIONS:' <<<"$planner_block" | cut -d: -f1)"
status_line="$(grep -n '^PLAN_STATUS:' <<<"$planner_block" | cut -d: -f1)"
(( decisions_line < browser_line && browser_line < status_line )) || { echo "$planner_contract return block must order DECISIONS < BROWSER_REQUIRED < PLAN_STATUS (issue #84)" >&2; exit 1; }
decision_lines="$(grep -o 'at most [a-z]* lines' <<<"$planner_block" | sed -n 1p)"
case "$decision_lines" in
  'at most one lines'|'at most two lines') ;;
  *) echo "$planner_contract return block must keep the decision lines short enough for ten lines in total, got '$decision_lines' (issue #84)" >&2; exit 1 ;;
esac
(( $(wc -l <<<"$planner_block") - 1 + 2 <= 10 )) || { echo "$planner_contract return block must stay at most ten lines (issue #84)" >&2; exit 1; }
grep -Fq 'when in doubt, `yes`' "$planner_contract" || { echo "$planner_contract must classify BROWSER_REQUIRED as yes when in doubt (issue #84)" >&2; exit 1; }
grep -Fq '`browser` marker' "$planner_contract" || { echo "$planner_contract ACCEPTANCE MATRIX must mark rows needing a rendered UI (issue #84)" >&2; exit 1; }
# (c) the verifier cross-checks the classification and blocks a wrong `no`, never PASS.
verifier_browser="$(awk '/^## Browser verification$/ { inside = 1; next } inside && /^## / { exit } inside { print }' "$verifier_contract")"
for phrase in 'BLOCKER: planner classified BROWSER_REQUIRED: no but criterion <id> needs a rendered UI' 'is `BLOCKED`, never `PASS`' 'takes precedence over `BLOCKER: no dev server for browser verification`'; do
  [[ "$verifier_browser" == *"$phrase"* ]] || { echo "$verifier_contract '## Browser verification' must contain '$phrase' (issue #84)" >&2; exit 1; }
done
grep -Fq 'BROWSER_REQUIRED: yes | no' "$verifier_contract" || { echo "$verifier_contract inputs must name the plan's BROWSER_REQUIRED line (issue #84)" >&2; exit 1; }
grep -Fq 'BLOCKER: planner classified BROWSER_REQUIRED: no' "$agents/acceptance-verifier.md" || { echo "$agents/acceptance-verifier.md must carry the mismatch blocker from the contract (issue #84)" >&2; exit 1; }
grep -Fq 'BROWSER_REQUIRED: yes | no' "$agents/issue-planner.md" || { echo "$agents/issue-planner.md must carry BROWSER_REQUIRED from the contract (issue #84)" >&2; exit 1; }
# (d) the skill maps exit 4 not_required and presents BROWSER_REQUIRED.
for phrase in 'not_required' 'exit 4 (`not_required`' 'BROWSER_REQUIRED' 'fields.BROWSER_REQUIRED'; do
  grep -Fq -- "$phrase" "$skills/develop-issue/SKILL.md" || { echo "develop-issue SKILL.md must contain '$phrase' (issue #84)" >&2; exit 1; }
done
# Browser capability probe (issue #176): step 5 proves in a real pane that the verifier can drive the
# browser before attempt 1 (`--chrome` plus an allowlist is no proof), skips it for BROWSER_REQUIRED: no,
# lets `browser-capability.sh result` decide and stays fail-closed; only the verifier knows the probe.
probe_par="$(grep -m 1 '^Browser probe, once per run before verifier attempt 1' "$skill" || true)"
[[ -n "$probe_par" ]] || { echo "develop-issue step 5 must run the browser probe once before verifier attempt 1 (issue #176)" >&2; exit 1; }
for phrase in '`--chrome` and a tool allowlist alone are no proof' 'browser-capability.sh" classification <number>' \
              '`BROWSER_REQUIRED: no` runs no probe and no main-probe' 'browser-capability.sh" probe-prompt <number> --url <url>' \
              '`<short> = browser-probe`' '--role acceptance-verifier' "--status-key VERIFICATION --accept 'BROWSER_READY'" \
              'browser-capability.sh" result <number>' 'browser-capability.sh" main-probe <number>` exactly once' \
              '`result` decides, never the pane text' '`BROWSER_READY` is never a verdict about the issue and never a `PASS`' \
              'stops before attempt 1 as `VERIFICATION: BLOCKED` with `BLOCKER: browser automation unavailable`' \
              'never `READY`' 'only the `acceptance-verifier` ever gets `--chrome`' 're-verifications reuse the run'; do
  [[ "$probe_par" == *"$phrase"* ]] || { echo "develop-issue browser probe paragraph must contain '$phrase' (issue #176)" >&2; exit 1; }
done
if grep -Eiq 'danger[o]usly|bypassPermissions' <<<"$probe_par"; then echo "develop-issue browser probe must not use a permission bypass (issue #176)" >&2; exit 1; fi
probe_line="$(grep -n '^Browser probe, once per run before verifier attempt 1' "$skill" | cut -d: -f1)"
devserver_line="$(grep -n 'Before the start of every attempt run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/dev-server.sh" start <number>`' "$skill" | cut -d: -f1 | sed -n 1p)"
verdict_line="$(grep -n 'herdr-result.sh" role <number> role-verify ' "$skill" | cut -d: -f1 | sed -n 1p)"
[[ -n "$devserver_line" && -n "$verdict_line" ]] && (( devserver_line < probe_line && probe_line < verdict_line )) \
  || { echo "develop-issue step 5 must place the browser probe after the dev server start and before the verifier verdict (issue #176)" >&2; exit 1; }
# The probe mode lives only in the verifier contract and its adapter, and both carry it identically.
probe_files="$(grep -l 'BROWSER_PROBE' "$roles_dir"/*.md "$agents"/*.md | sort | tr '\n' ' ')"
[[ "$probe_files" == "$agents/acceptance-verifier.md $roles_dir/acceptance-verifier.md " ]] \
  || { echo "only the acceptance-verifier contract and adapter may mention BROWSER_PROBE, got: $probe_files (issue #176)" >&2; exit 1; }
chrome_files="$(grep -il 'chrome' "$roles_dir"/*.md "$agents"/*.md | sort | tr '\n' ' ')"
[[ "$chrome_files" == "$agents/acceptance-verifier.md $roles_dir/acceptance-verifier.md " ]] \
  || { echo "only the acceptance-verifier contract and adapter may mention chrome, got: $chrome_files (issue #176)" >&2; exit 1; }
probe_section() { tr -d '\r' <"$1" | awk 'done { next } /^## Browser probe$/ { inside = 1; print; next } inside && /^## / { done = 1; next } inside { print }'; }
probe_contract="$(probe_section "$verifier_contract")"
[[ -n "$probe_contract" && "$probe_contract" == "$(probe_section "$agents/acceptance-verifier.md")" ]] \
  || { echo "the '## Browser probe' section of the verifier adapter must equal the contract (issue #176)" >&2; exit 1; }
for phrase in 'Only when the inputs carry `BROWSER_PROBE: yes`' 'no full gate' 'BROWSER_CAPABILITY: READY | UNAVAILABLE' \
              '`BROWSER_REASON: <browserReasons code>` only when `UNAVAILABLE`' 'BROWSER_MARKER_OBSERVED: yes | no' \
              '`VERIFICATION: BROWSER_READY`' '`BLOCKER: browser automation unavailable` and `BLOCKER_TYPE: ENVIRONMENT`' \
              'Close your own tab; never touch another tab' 'at most five lines'; do
  [[ "$probe_contract" == *"$phrase"* ]] || { echo "$verifier_contract '## Browser probe' must contain '$phrase' (issue #176)" >&2; exit 1; }
done
grep -Fq 'A probe-only run (`BROWSER_PROBE: yes`) ends instead with `VERIFICATION: BROWSER_READY` or `VERIFICATION: BLOCKED`' "$verifier_contract" \
  || { echo "$verifier_contract must keep BROWSER_READY out of the issue verdicts (issue #176)" >&2; exit 1; }
grep -Fxq '## Redaction' <(tr -d '\r' <"$verifier_contract") && grep -Fq 'CLAUDE_CODE_MESSAGING_TOKEN' "$verifier_contract" \
  || { echo "$verifier_contract must forbid writing session-bound values (issue #176)" >&2; exit 1; }
# The contract travels to the implementer as a path, next to the other paths-only prompt lines, and
# the skill explains contract versus adapter and the refusal of a gated role without an adapter.
[[ "$(grep -c 'CONTRACT: <plugin root>/roles/issue-implementer.md' "$skill")" -eq 2 ]] || { echo "both implementer prompt files must carry the CONTRACT path (ISSUE-016)" >&2; exit 1; }
grep -Fq 'gates_unenforceable' "$skill" || { echo "the skill must name the gates_unenforceable refusal (ISSUE-016)" >&2; exit 1; }
grep -Fq 'gates_unenforceable' README.md || { echo "README.md must document the gates_unenforceable refusal (ISSUE-016)" >&2; exit 1; }
grep -Fq 'gates_unenforceable' $scripts/herdr-agent.sh || { echo "herdr-agent.sh must refuse a gated role without an adapter (ISSUE-016)" >&2; exit 1; }
grep -Fq 'roles.sh' README.md && grep -Fq 'check-sync' README.md || { echo "README.md must document roles.sh check-sync (ISSUE-016)" >&2; exit 1; }
# The architecture separates the portable contract from the host-specific adapter.
grep -q '^### 6a\.' "$arch_doc" || { echo "$arch_doc must carry section 6a for the portable role contracts (ISSUE-016)" >&2; exit 1; }
grep -q '^### 6b\.' "$arch_doc" || { echo "$arch_doc must carry section 6b for the Claude Code adapter (ISSUE-016)" >&2; exit 1; }
grep -Fq 'roles/' "$arch_doc" || { echo "$arch_doc must name the roles/ directory (ISSUE-016)" >&2; exit 1; }
# The end-to-end Herdr fixture runs the implementer without any Claude agent frontmatter at all.
if grep -q 'agents/' "$workflow_test"; then
  echo "$workflow_test must run without the Claude agent definitions (ISSUE-016)" >&2
  exit 1
fi
grep -Fq 'roles/issue-implementer.md' "$workflow_test" || { echo "$workflow_test must drive its fake implementer from the portable contract (ISSUE-016)" >&2; exit 1; }

# [S23] Role → runtime resolved by Herdr only (ISSUE-014): the agent kind, the provider, the model
# and the execution mode of a workflow role come from the Herdr plugin issue-workflow.profiles and
# from nowhere else. A missing capability, an unknown profile or an invalid configuration stops the
# run before any `agent start`; there is no default kind, no hard-coded fallback and no mapping table
# in the plugin. Exhaustion (exit 11) pauses the context; only a stall or blocked
# delegate can select the configured fallback profile.
profiles_plugin=../../herdr-plugins/issue-workflow-profiles
[[ -f "$profiles_plugin/herdr-plugin.toml" ]] || { echo "missing $profiles_plugin/herdr-plugin.toml (ISSUE-014)" >&2; exit 1; }
[[ -x "$profiles_plugin/bin/profiles.sh" ]] || { echo "missing or non-executable $profiles_plugin/bin/profiles.sh (ISSUE-014)" >&2; exit 1; }
[[ -f "$profiles_plugin/README.md" ]] || { echo "missing $profiles_plugin/README.md (ISSUE-014)" >&2; exit 1; }
grep -Fq 'id = "issue-workflow.profiles"' "$profiles_plugin/herdr-plugin.toml" || { echo "$profiles_plugin/herdr-plugin.toml must carry the plugin id issue-workflow.profiles (ISSUE-014)" >&2; exit 1; }
grep -Fq 'min_herdr_version = "0.9.1"' "$profiles_plugin/herdr-plugin.toml" || { echo "$profiles_plugin/herdr-plugin.toml must require Herdr 0.9.1 (ISSUE-014)" >&2; exit 1; }
bash -n "$profiles_plugin/bin/profiles.sh"
# The boundary reaches the resolver through Herdr's own answers only: the plugin is discovered with
# `plugin list --json`, run with the directory `plugin config-dir` reports, and a missing capability
# is exit 64 with a link hint — never a repository path and never CLAUDE_PLUGIN_ROOT.
herdr_sh=$scripts/herdr.sh
for needle in 'profile resolve' cmd_profile 'plugin list --json' 'plugin config-dir' profile_capability_missing; do
  grep -Fq "$needle" "$herdr_sh" || { echo "herdr.sh must name '$needle' (ISSUE-014)" >&2; exit 1; }
done
herdr_sh_code="$(grep -v '^[[:space:]]*#' "$herdr_sh" || true)"
if grep -Fq 'CLAUDE_PLUGIN_ROOT' <<<"$herdr_sh_code"; then
  echo "herdr.sh must run the resolver with Herdr's own config dir, never with CLAUDE_PLUGIN_ROOT (ISSUE-014)" >&2
  exit 1
fi
# The removed agent-kind knob survives only as the refusal of herdr-agent.sh; no other script reads
# it (the provider/model grep over $scripts is [S21] and is not repeated here).
agent_sh=$scripts/herdr-agent.sh
grep -Fq 'kind_override_removed' "$agent_sh" || { echo "herdr-agent.sh must refuse a set agent-kind override with kind_override_removed (ISSUE-014)" >&2; exit 1; }
kind_hits="$(grep -c 'CLAUDE_ISSUE_HERDR_AGENT_KIND' "$agent_sh" || true)"
[[ "$kind_hits" -le 3 ]] || { echo "herdr-agent.sh must mention the removed knob only as its refusal, got $kind_hits occurrences (ISSUE-014)" >&2; exit 1; }
for script_file in "$scripts"/*.sh; do
  if [[ "$script_file" == "$agent_sh" ]]; then continue; fi
  script_code="$(grep -v '^[[:space:]]*#' "$script_file" || true)"
  if grep -Fq 'CLAUDE_ISSUE_HERDR_AGENT_KIND' <<<"$script_code"; then
    echo "$script_file must not read the removed agent-kind knob (ISSUE-014)" >&2
    exit 1
  fi
done
grep -Fq 'profiles' "$roles_sh" || { echo "roles.sh must offer the profiles preflight (ISSUE-014)" >&2; exit 1; }
# The shape of `roles.sh profiles` (ISSUE-024 A): every role resolved through herdr.sh and the REAL
# resolver (only the Herdr binary is the fake of tests/fakes/herdr), each entry exactly
# {kind, model, mode, gates, commit, fallback, delegate}; a delegate on one role, null on the others.
pf_dir="$(fixture_tmpdir claude-roles-profiles-test)"
trap 'rm -rf "$skills_corpus_dir" "$pf_dir" || true' EXIT
mkdir -p "$pf_dir/fake" "$pf_dir/config"
: >"$pf_dir/config/profiles.ini"
while IFS= read -r pf_role; do
  printf '[profile %s]\nkind = claude\n' "$pf_role" >>"$pf_dir/config/profiles.ini"
  if [[ "$pf_role" == issue-implementer ]]; then
    printf 'delegate_agent = helper-agent\ndelegate_mode = background\ndelegate_args = --x "a b"\n' >>"$pf_dir/config/profiles.ini"
  fi
done < <(bash "$roles_sh" list)
pf_plugin_root="$(cd "$profiles_plugin" && pwd)"
printf '%s\t%s\t%s\t%s\n' 'plugin list --json' 0 "$(jq -cn --arg r "$pf_plugin_root" \
  '{type: "plugin_list", plugins: [{plugin_id: "issue-workflow.profiles", name: "issue-workflow profiles", version: "0.1.0", enabled: true, plugin_root: $r}]}' | tr -d '\r')\n" '' \
  >"$pf_dir/fake/scenario"
printf '%s\t%s\t%s\t%s\n' 'plugin config-dir issue-workflow.profiles' 0 "$pf_dir/config\n" '' >>"$pf_dir/fake/scenario"
set +e
pf_out="$(HERDR_FAKE_DIR="$pf_dir/fake" CLAUDE_ISSUE_HERDR_BIN="$plugin_root/tests/fakes/herdr" bash "$roles_sh" profiles 2>"$pf_dir/err")"
pf_rc=$?
set -e
[[ $pf_rc -eq 0 ]] || { echo "roles.sh profiles on a valid configuration must exit 0, got $pf_rc: $(cat "$pf_dir/err")" >&2; exit 1; }
jq -e --argjson roles "$(bash "$roles_sh" list | jq -Rsc 'split("\n") | map(select(length > 0))' | tr -d '\r')" '
  .ok == true and (.profiles | keys_unsorted | sort) == ($roles | sort)
  and ([.profiles[] | keys_unsorted] | all(. == ["kind","model","mode","gates","commit","fallback","delegate"]))
  and .profiles["issue-implementer"].delegate == {agent: "helper-agent", mode: "background", args: ["--x", "a b"]}
  and ([.profiles | to_entries[] | select(.key != "issue-implementer") | .value.delegate] | all(. == null))
  and ([.profiles[] | .kind] | all(. == "claude"))' <<<"$pf_out" >/dev/null \
  || { echo "roles.sh profiles must report {kind,model,mode,gates,commit,fallback,delegate} per role (ISSUE-024), got: $pf_out" >&2; exit 1; }
rm -rf "$pf_dir"
# Step 0 resolves every role before the first agent, as its own failure domain; the lifecycle
# handles an exhausted provider by pausing and later resuming the same profile.
skill_step0="$(sed -n '/^## 0\. Configuration gate/,/^## 1\. Select/p' "$skill")"
grep -Fq 'roles.sh" profiles' <<<"$skill_step0" || { echo "the skill must run roles.sh profiles as the step-0 preflight (ISSUE-014)" >&2; exit 1; }
grep -Fq 'Herdr profile capability missing' <<<"$skill_step0" || { echo "the skill must name the failure domain 'Herdr profile capability missing' in step 0 (ISSUE-014)" >&2; exit 1; }
grep -Fq 'herdr plugin link' <<<"$skill_step0" || { echo "step 0 must print the herdr plugin link hint (ISSUE-014)" >&2; exit 1; }
grep -Fq 'never fall back to a default agent kind or model' "$skill" || { echo "the skill must never fall back to a default kind or model (ISSUE-014)" >&2; exit 1; }
grep -Fq 'On exit 11 (`exhausted`)' "$skill" || { echo "the skill must handle the exhausted outcome as exit 11 (ISSUE-014)" >&2; exit 1; }
grep -Fq 'start <number> <ctx> --role <role> --fallback' "$skill" || { echo "the skill must start the fallback profile with --fallback (ISSUE-014)" >&2; exit 1; }
for pause_pin in '--event exhausted' 'decides `pause`' 'usage-pause.sh" pause <number> <ctx>' 'usage-pause.sh" await <number>' 'usage-pause.sh" wake <number> <ctx> --event <id>' 'usage-pause.sh" resume <number> <ctx>' 'A usage pause consumes no continuation, fix, stall or wait budget.' 'Do not add `--fallback` because of this pause.'; do
  grep -Fq -- "$pause_pin" "$skill" || { echo "the skill must state the usage pause rule: $pause_pin" >&2; exit 1; }
done
grep -Fq 'usage-pause.sh status <number>' "$skill" || { echo "the skill must report pause and resume cycles" >&2; exit 1; }
for pause_doc in README.md safeguards.md workflow-architecture.md auto-contract.md; do
  grep -Fq 'usage-pause-contract.md' "$pause_doc" || { echo "$pause_doc must link the usage pause contract" >&2; exit 1; }
done
pin_pause_text() {
  grep -Fq -- "$2" "$1" || { echo "$1 must state: $2" >&2; exit 1; }
}
pin_pause_text skills/develop-issue/references/implementer-results.md 'follow [usage-pause.md](usage-pause.md) in both modes'
pin_pause_text skills/develop-issue/references/fix-exceptions.md 'follows [usage-pause.md](usage-pause.md) in both modes'
pin_pause_text skills/develop-issue/references/role-lifecycle.md 'exit 11 `exhausted` follows [usage-pause.md](usage-pause.md)'
pin_pause_text skills/develop-issue/references/completion.md 'Report usage pause and resume cycles'
pin_pause_text skills/develop-issue/references/run-summary.md 'usage-pause.sh" status <number>'
pin_pause_text skills/setup/references/herdr-runtime-check.md 'the workflow pauses that context until capacity returns'
pin_pause_text README.md 'Provider exhaustion pauses that context and resumes the same role and profile after capacity returns'
pin_pause_text safeguards.md 'A matched `exhausted` outcome (exit 11) pauses the same context and profile until capacity returns'
pin_pause_text workflow-architecture.md 'pause the context with `usage-pause.sh`; await a one-shot wake, recheck capacity, then resume the same role and profile'
pin_pause_text auto-contract.md '`role-recovery.sh` uses decisions `pause` and `capacity_restored`; neither selects a fallback'
grep -Fq 'PAUSED_USAGE_LIMIT' auto-contract.md || { echo "AUTO contract must name PAUSED_USAGE_LIMIT" >&2; exit 1; }
grep -Fq 'PAUSED_USAGE_LIMIT' workflow-architecture.md || { echo "architecture must name PAUSED_USAGE_LIMIT" >&2; exit 1; }
grep -Fq 'PAUSED_USAGE_LIMIT' usage-pause-contract.md || { echo "usage pause contract must name PAUSED_USAGE_LIMIT" >&2; exit 1; }
[[ -f "$scripts/usage-pause.sh" ]] || { echo "usage-pause.sh must ship" >&2; exit 1; }
# --fallback remains a recovery decision for a stall or blocked delegate.
fallback_line_permitted() {
  local line="$1"
  [[ "$line" == *role-recovery.sh* && "$line" == *'For `fallback`'* ]]
}
while IFS= read -r fallback_line; do
  if [[ "$fallback_line" == *'Do not'* || "$fallback_line" == *'do not'* ]]; then continue; fi
  fallback_line_permitted "$fallback_line" || { echo "the skill may name --fallback only for a role-recovery.sh fallback decision (ISSUE-014, ISSUE-045): $fallback_line" >&2; exit 1; }
done < <(grep -F -- '--fallback' "$skill")
if fallback_line_permitted 'On any failure, run herdr-agent.sh start <number> <ctx> --role <role> --fallback.'; then
  echo "a general retry must not permit --fallback (ISSUE-014, ISSUE-045)" >&2
  exit 1
fi
if fallback_line_permitted 'Run role-recovery.sh, then start <number> <ctx> --role <role> --fallback.'; then
  echo "role-recovery.sh without an explicit fallback decision must not permit --fallback (ISSUE-045)" >&2
  exit 1
fi
if fallback_line_permitted 'Provider exhausted, exit 11: start <number> <ctx> --role <role> --fallback.'; then
  echo "an exhausted outcome must not permit --fallback (ISSUE-014)" >&2; exit 1
fi
fallback_line_permitted 'Run role-recovery.sh next; For `fallback`, start <number> <ctx> --role <role> --fallback.' || { echo "a role-recovery.sh fallback decision must permit --fallback (ISSUE-045)" >&2; exit 1; }
stalled_line="$(grep -F -- '--event stalled' "$skill" || true)"
[[ -n "$stalled_line" && "$stalled_line" == *'For `fallback`'* && "$stalled_line" == *--fallback* ]] || { echo "the skill's --event stalled line must include the role-recovery.sh fallback decision and --fallback (ISSUE-045)" >&2; exit 1; }
for shipped in skills/develop-issue/SKILL.md skills/develop-issue/references/*.md README.md safeguards.md workflow-architecture.md auto-contract.md usage-pause-contract.md ../../herdr-plugins/issue-workflow-profiles/README.md; do
  for obsolete in provider_exhausted CLAUDE_ISSUE_CIRCUIT_OPEN_MINUTES; do
    if grep -Fq -- "$obsolete" "$shipped"; then echo "$shipped must not contain $obsolete" >&2; exit 1; fi
  done
  if grep -Ei '(exhausted|exit 11).*start .*--fallback' "$shipped" | grep -Eiv 'do not|never|without|no --fallback' >/dev/null; then
    echo "$shipped must not tell the orchestrator to start --fallback after exhaustion" >&2; exit 1
  fi
done
# The removed knob is documented nowhere any more.
for doc in "$skill" "$skills/setup/SKILL.md" README.md; do
  kind_hits="$(grep -c 'AGENT_KIND' "$doc" || true)"
  [[ "$kind_hits" -eq 0 ]] || { echo "$doc must not document the removed agent-kind knob (ISSUE-014)" >&2; exit 1; }
done
# The two new failure domains are documented where the other domains are.
for domain in 'role runtime resolution' 'provider exhausted'; do
  for doc in "$arch_doc" README.md "$skills/setup/SKILL.md"; do
    grep -Fq "| $domain |" "$doc" || { echo "$doc must document the failure domain '$domain' (ISSUE-014)" >&2; exit 1; }
  done
done
profiles_test=tests/test-profiles.sh
[[ -x "$profiles_test" ]] || { echo "missing or non-executable $profiles_test (ISSUE-014)" >&2; exit 1; }

# [S24] Semantic dialog answers, no key table in the plugin (ISSUE-015): `answer` carries the user's
# approve/reject/cancel and asks the Herdr profile of the recorded agent kind how that decision is
# expressed (`herdr.sh profile respond <kind> <decision>`); the plugin holds no key literal and no
# table per agent kind. A record without an agent kind, and a kind whose dialogs no profile
# describes, are refused with exit 64 `no_dialog_profile` before the pane is read and without
# sending anything, so that dialog stays unresolved and is answered by hand in the pane.
for needle in 'profile respond' 'no_dialog_profile'; do
  grep -Fq "$needle" "$agent_sh" || { echo "herdr-agent.sh must name '$needle' in cmd_answer (ISSUE-015)" >&2; exit 1; }
done
if grep -Fq 'no_key_table' "$agent_sh"; then
  echo "herdr-agent.sh must not carry the removed key-table refusal any more (ISSUE-015)" >&2
  exit 1
fi
agent_sh_code="$(grep -v '^[[:space:]]*#' "$agent_sh" || true)"
if grep -Fq 'key=enter' <<<"$agent_sh_code"; then
  echo "herdr-agent.sh must hold no dialog key literal; the keys come from the Herdr profile (ISSUE-015)" >&2
  exit 1
fi
# Step 4c pins the semantics: the keys of a decision come from the profile of the agent kind, and
# the refusal leaves the dialog unresolved for the user's own hand (the single `answer` call site is
# already pinned by [S18] and is not repeated here).
grep -Fq 'come from the Herdr profile of the agent kind, never from you and never from the workflow' "$skill" || { echo "step 4c must take the keys of a decision from the Herdr profile of the agent kind (ISSUE-015)" >&2; exit 1; }
grep -Fq 'exit 64 `no_dialog_profile` means no Herdr profile describes the dialogs of that agent kind' "$skill" || { echo "step 4c must document the no_dialog_profile refusal (ISSUE-015)" >&2; exit 1; }
grep -Fq 'nothing was read and nothing was sent, the dialog stays **unresolved**, and the user answers it by hand in the pane' "$skill" || { echo "step 4c must leave an unsupported dialog unresolved and answered by hand in the pane (ISSUE-015)" >&2; exit 1; }
# The resolver side of that boundary: the Herdr plugin answers `respond` and refuses a dialog it
# does not describe with its own deterministic code.
for needle in 'respond) cmd_respond' 'dialog_unsupported'; do
  grep -Fq "$needle" "$profiles_plugin/bin/profiles.sh" || { echo "$profiles_plugin/bin/profiles.sh must offer '$needle' (ISSUE-015)" >&2; exit 1; }
done

# [S25] Selection and planning roles run on Herdr and report into files (ISSUE-017): the skill
# runs `issue-planner` and `work-package-planner` through the role lifecycle of section R instead
# of delegating to a subagent (selection runs without a role since ISSUE-038), and their status comes from the report file only,
# read by `herdr-result.sh role` — never from the pane text and never from the agent state. The
# planner still writes nothing but the plan, its continuation stays bounded and starts a fresh
# agent. APPROVE keeps the user plan gate; explicit AUTO records auto-approved and continues.
skill_text="$(cat "$skill")"
for role_id in issue-selector issue-planner work-package-planner; do
  if grep -Fq "Delegate to \`$role_id\`" <<<"$skill_text"; then
    echo "the skill must not delegate $role_id to a subagent any more (ISSUE-017)" >&2; exit 1
  fi
done
grep -Fq '## R. Role lifecycle' <<<"$skill_text" || { echo "the skill must document the role lifecycle as section R (ISSUE-017)" >&2; exit 1; }
for needle in \
  'herdr-context.sh" open <number> role-<short>' \
  'herdr-agent.sh" start <number> role-<short> --role <role>' \
  'herdr-result.sh" role <number> role-<short> --report <report path> --status-key <KEY>' \
  'role <number> role-plan --report <plan path> --status-key PLAN_STATUS --accept' \
  "--status-key 'WORK PACKAGES' --accept 'single|[0-9]+ packages in [0-9]+ waves'" \
  'Close the context after a success and on every terminal failure path' \
  'A usage pause is not terminal; keep its context' \
  ; do
  grep -Fq -- "$needle" <<<"$skill_text" || { echo "the skill must carry the role lifecycle string '$needle' (ISSUE-017)" >&2; exit 1; }
done

# [ISSUE-038] Selection is deterministic and runs without a Herdr role: step 1 of develop-issue
# runs exactly one Bash call to select-issue-save.sh, takes ISSUE_NUMBER/ISSUE_JSON from its stdout,
# stops before the planner on exit 7, 64 or any other exit, and opens no `role-sel` Herdr context.
# Later agents still receive only the path of issue.json. select-issue.sh and the Herdr scripts keep
# their `select`/`role-sel` support for compatibility; only the skill text drops it.
select_section="$(sed -n '/^## 1\. Select/,/^## 2\. Plan gate/p' "$skill")"
[[ -n "$select_section" ]] || { echo "the skill must keep the heading '## 1. Select' (ISSUE-038)" >&2; exit 1; }
for needle in \
  'bash "${CLAUDE_PLUGIN_ROOT}/scripts/select-issue-save.sh" <the normalized selector>' \
  'Run exactly one Bash call from the repository root' \
  'from the `ISSUE_NUMBER:` line' \
  'the `ISSUE_JSON:` line' \
  '<repo>/.claude/worktrees/workflow/issue-<number>/issue.json' \
  'Exit 7 (`ISSUE_SELECTION: BLOCKED`) stops with its `BLOCKER:` line before the planner' \
  'Exit 64 (usage) or any other exit stops with the script'"'"'s message before the planner' \
  'no Herdr context is opened and no summary is recorded' \
  'every later agent receives the path of `issue.json`, never the JSON itself' \
  '<selection-at>' \
  ; do
  grep -Fq -- "$needle" <<<"$select_section" || { echo "step 1 of the skill must carry '$needle' (ISSUE-038)" >&2; exit 1; }
done
grep -Fq 'scripts/select-issue-save.sh' <<<"$select_section" || { echo "step 1 must run scripts/select-issue-save.sh (ISSUE-038)" >&2; exit 1; }
for forbidden in 'role-sel' 'open select' 'ROLE: issue-selector' '--status-key ISSUE_SELECTION'; do
  if grep -Fq -- "$forbidden" "$skill"; then
    echo "the skill must not describe a selector role lifecycle any more: found '$forbidden' (ISSUE-038)" >&2; exit 1
  fi
done
for forbidden in 'herdr-context.sh' 'herdr-agent.sh' 'herdr-result.sh'; do
  if grep -Fq -- "$forbidden" <<<"$select_section"; then
    echo "step 1 must not touch Herdr: found '$forbidden' (ISSUE-038)" >&2; exit 1
  fi
done
grep -Fq 'ISSUE_JSON: <absolute path of issue.json>' "$skill" || { echo "the planner prompt must keep 'ISSUE_JSON: <absolute path of issue.json>' (ISSUE-038)" >&2; exit 1; }
# The planner continuation: bounded, never resumed, always a fresh agent, and the plan gate intact.
for needle in \
  'is interrupted, not failed. Never resume that agent' \
  'start a fresh `issue-planner` agent with exactly the same inputs plus `CONTINUE: yes`' \
  'planner turn budget exhausted after <n> continuations' \
  'CLAUDE_ISSUE_MAX_CONTINUATIONS' \
  'In `APPROVE` mode, obtain explicit user approval exactly as before.' \
  'planApproval: auto-approved' \
  ; do
  grep -Fq "$needle" <<<"$skill_text" || { echo "the planner gate must keep '$needle' (ISSUE-017)" >&2; exit 1; }
done
# The planner writes only the plan: its contract names the index and its reference files and reports inside the index.
planner_contract="$(cat roles/issue-planner.md)"
grep -Fq 'The only files you write are `PLAN` (the index) and the reference files `plan/<name>.md` next to it' <<<"$planner_contract" || { echo "roles/issue-planner.md must keep its plan-only write confinement (ISSUE-017, ISSUE-021)" >&2; exit 1; }
# ISSUE-021: plan.md is a byte-bounded index, every section one reference file under plan/, and a
# continuation reads only the index.
grep -Fq 'the index is at most 8192 bytes' <<<"$planner_contract" || { echo "roles/issue-planner.md must bound the index to 8192 bytes (ISSUE-021)" >&2; exit 1; }
grep -Fq '| Section | File | Bytes | Summary |' <<<"$planner_contract" || { echo "roles/issue-planner.md must index every section with its size and summary (ISSUE-021)" >&2; exit 1; }
for f in issue current-state steps acceptance-matrix test-strategy risks; do
  grep -Fq "(\`plan/$f.md\`)" <<<"$planner_contract" || { echo "roles/issue-planner.md must write a section to plan/$f.md (ISSUE-021)" >&2; exit 1; }
done
grep -Fq 'Read only the index `PLAN`' <<<"$planner_contract" && grep -Fq 'never the reference files under `plan/`' <<<"$planner_contract" || { echo "roles/issue-planner.md must read only the index on CONTINUE: yes (ISSUE-021)" >&2; exit 1; }
# [S36] ISSUE-065 (#121): the planner reads the optional repository inventory first, ignores a stale or
# malformed one without asking, and never takes it as issue evidence or a requirements source;
# develop-issue step 2 refreshes it with repo-inventory.sh ensure and never stops on a failure.
grep -Eq '^\| S36 \|' safeguards.md || { echo "safeguards.md must carry the S36 row ([S36], ISSUE-065)" >&2; exit 1; }
for needle in 'scripts/repo-inventory.sh' 'tests/test-repo-inventory.sh' 'ISSUE-065'; do
  grep -E '^\| S36 \|' safeguards.md | grep -F -- "$needle" >/dev/null || { echo "the S36 row must name '$needle' ([S36], ISSUE-065)" >&2; exit 1; }
done
for needle in \
  'optionally `INVENTORY`' \
  '## Repository inventory' \
  'read it first, before any' \
  'A stale or malformed inventory is ignored without asking' \
  'never replaces the issue-specific Grep, Read and outline evidence' \
  'never interprets requirements or acceptance criteria' \
  ; do
  grep -Fq -- "$needle" <<<"$planner_contract" || { echo "roles/issue-planner.md must state '$needle' ([S36], ISSUE-065)" >&2; exit 1; }
  grep -Fq -- "$needle" agents/issue-planner.md || { echo "agents/issue-planner.md must be re-synced with '$needle' ([S36], ISSUE-065)" >&2; exit 1; }
done
s36_step2="$(sed -n '/^## 2\. Plan gate/,/^## 3\./p' "$skill")"
for needle in \
  'scripts/repo-inventory.sh" ensure' \
  'INVENTORY: <' \
  'inventory=<state>' \
  'inventory=unavailable' \
  'never a stop and never a question to the user' \
  'never read into this context and never deleted by a cleanup' \
  ; do
  grep -Fq -- "$needle" <<<"$s36_step2" || { echo "develop-issue step 2 must state '$needle' ([S36], ISSUE-065)" >&2; exit 1; }
done
# [S36] Plan-quality regression (#121): the inventory must not thin out the plan; all seven sections,
# the per-criterion matrix and the evidence rule stay in the contract.
for f in issue current-state steps acceptance-matrix test-strategy risks files; do
  grep -Fq "(\`plan/$f.md\`)" <<<"$planner_contract" || { echo "roles/issue-planner.md must keep the plan section plan/$f.md ([S36], ISSUE-065)" >&2; exit 1; }
done
for needle in 'one row per acceptance criterion' 'The plan is not complete when any criterion lacks verifiable evidence'; do
  grep -Fq -- "$needle" <<<"$planner_contract" || { echo "roles/issue-planner.md must keep '$needle' ([S36], ISSUE-065)" >&2; exit 1; }
done
# [S36] The planner timing tool and protocol keep the follow-up measurement explicit.
[[ -f tests/timing/planner-timing.sh ]] || { echo "tests/timing/planner-timing.sh must exist ([S36], ISSUE-065)" >&2; exit 1; }
grep -Fq -- '--compare' tests/timing/planner-timing.sh || { echo "tests/timing/planner-timing.sh must name --compare ([S36], ISSUE-065)" >&2; exit 1; }
for needle in '## Protocol' '## Results' 'planner-timing.sh --compare' 'pending' 'follow-up issue'; do
  grep -Fq -- "$needle" timing/planner.md || { echo "timing/planner.md must state '$needle' ([S36], ISSUE-065)" >&2; exit 1; }
done
# ISSUE-123: the benchmark tool and protocol stay available for fixture and real-run comparisons.
[[ -f tests/timing/workflow-benchmark.sh ]] || { echo "tests/timing/workflow-benchmark.sh must exist (ISSUE-123)" >&2; exit 1; }
for needle in report compare trend; do
  grep -Fq -- "$needle" tests/timing/workflow-benchmark.sh || { echo "tests/timing/workflow-benchmark.sh must name '$needle' (ISSUE-123)" >&2; exit 1; }
done
for needle in '## Protocol' '## Scenarios' '## Budget' '## Results'; do
  grep -Fq -- "$needle" timing/benchmark.md || { echo "timing/benchmark.md must state '$needle' (ISSUE-123)" >&2; exit 1; }
done
bash "$scripts/roles.sh" check-sync >/dev/null || { echo "agents/issue-planner.md must stay in sync with its contract ([S36], ISSUE-065)" >&2; exit 1; }
# ISSUE-021: the plan readers load the index first and each needed reference file in its own subagent.
for role in work-package-planner acceptance-verifier implementation-fixer; do
  for needle in '## Loading the plan' 'Read only the index `PLAN` first.' 'one subagent per reference file' 'returns only the requested excerpt' 'Never read a reference file `plan/*.md` in your own context'; do
    grep -Fq "$needle" "roles/$role.md" || { echo "roles/$role.md must carry '$needle' (ISSUE-021)" >&2; exit 1; }
  done
done
if grep -Fl 'Read `plan.md` completely' roles/*.md agents/*.md; then
  echo "no role may read plan.md completely any more (ISSUE-021)" >&2; exit 1
fi
# [S29] ISSUE-022: package specs and reports are byte-bounded indexes with detail files; every reader of a
# spec or a report reads only its index itself and loads each needed detail file by subagent.
wpp_contract="$(cat roles/work-package-planner.md)"
grep -Fq 'of at most 6144 bytes' <<<"$wpp_contract" || { echo "roles/work-package-planner.md must bound the spec index to 6144 bytes (ISSUE-022)" >&2; exit 1; }
grep -Fq 'The implementer reads only this index and loads its detail files by subagent' <<<"$wpp_contract" || { echo "roles/work-package-planner.md must hand the implementer only the spec index (ISSUE-022)" >&2; exit 1; }
for f in steps acceptance-rows current-state interfaces; do
  grep -Fq "$f.md" <<<"$wpp_contract" || { echo "roles/work-package-planner.md must write the spec detail file $f.md (ISSUE-022)" >&2; exit 1; }
done
grep -Fq 'packages/wp-<id>/' <<<"$wpp_contract" || { echo "roles/work-package-planner.md must put spec details under packages/wp-<id>/ (ISSUE-022)" >&2; exit 1; }
declare -A detail_dirs=(
  [issue-implementer]='<REPORT without .md>.d/'
  [implementation-merger]='merge-<k>.d/'
  [acceptance-verifier]='verification-<attempt>.d/'
  [implementation-fixer]='fix-<attempt>.d/'
)
for role in issue-implementer implementation-merger acceptance-verifier implementation-fixer; do
  grep -Fq 'as an index of at most 4096 bytes' "roles/$role.md" || { echo "roles/$role.md must write its report as an index of at most 4096 bytes (ISSUE-022)" >&2; exit 1; }
  grep -Fq "${detail_dirs[$role]}" "roles/$role.md" || { echo "roles/$role.md must name its detail directory ${detail_dirs[$role]} (ISSUE-022)" >&2; exit 1; }
  for needle in \
    'Load each needed detail file in its own read-only subagent (for example of type Explore), one subagent per detail file.' \
    'Never read a detail file in your own context; of a spec or a report you read only its index yourself.' \
    ; do
    [[ "$(grep -Fc "$needle" "roles/$role.md" || true)" -eq 1 ]] || { echo "roles/$role.md must carry '$needle' exactly once (ISSUE-022)" >&2; exit 1; }
  done
done
for removed in \
  'Read the verification report file itself, not a summary' \
  'Read the implementer reports from `REPORTS`' \
  'Read every implementer report' \
  'Never read `plan.md` or `plan/` in package mode' \
  'The implementer reads only this file;' \
  ; do
  if grep -Fl -- "$removed" roles/*.md agents/*.md; then
    echo "no role may still say '$removed' (ISSUE-022)" >&2; exit 1
  fi
done
[[ "$(grep -c '^## Loading' roles/issue-implementer.md || true)" -eq 1 ]] && grep -Fxq '## Loading the spec, the plan and reports' roles/issue-implementer.md || { echo "roles/issue-implementer.md must have exactly one loading section '## Loading the spec, the plan and reports' (ISSUE-022)" >&2; exit 1; }
if grep -Fq 'Never read `plan.md`' roles/issue-implementer.md; then
  echo "roles/issue-implementer.md must not forbid the plan it loads by subagent (ISSUE-022)" >&2; exit 1
fi
for leftover in 'packages/wp-*/' 'reports/*.d/' 'merge-*.d/'; do
  grep -Fq -- "$leftover" "$skill" || { echo "develop-issue must remove the leftover $leftover on a restart (ISSUE-022)" >&2; exit 1; }
done
grep -Fq 'Remove a leftover `plan.md`, `plan/` and `logs/planner/`' "$skill" || { echo "develop-issue must remove plan/ together with plan.md on a restart (ISSUE-021)" >&2; exit 1; }
grep -Fq '`PLAN_STATUS:` is its very last line' <<<"$planner_contract" || { echo "roles/issue-planner.md must end the plan with PLAN_STATUS (ISSUE-017)" >&2; exit 1; }
grep -Fq 'ISSUE_SELECTION: READY | BLOCKED' roles/issue-selector.md || { echo "roles/issue-selector.md must report ISSUE_SELECTION into its report file (ISSUE-017)" >&2; exit 1; }
grep -Fq 'reports/packages.md' roles/work-package-planner.md || { echo "roles/work-package-planner.md must write reports/packages.md (ISSUE-017)" >&2; exit 1; }
# The reader itself: the report decides, the agent evidence never does, and it runs no git command.
result_code="$(grep -v '^[[:space:]]*#' "$result_sh" || true)"
grep -Fq 'cmd_role()' <<<"$result_code" || { echo "herdr-result.sh must offer the role command (ISSUE-017)" >&2; exit 1; }
for needle in '--status-key' '--accept' 'MALFORMED' 'MISSING'; do
  grep -Fq -- "$needle" <<<"$result_code" || { echo "herdr-result.sh role must know '$needle' (ISSUE-017)" >&2; exit 1; }
done
# role-<short> contexts and the literal issue `select` exist in all three scripts.
for f in $scripts/herdr-context.sh $scripts/herdr-agent.sh "$result_sh"; do
  grep -Fq 'role-[a-z]+(-[a-z]+)*' "$f" || { echo "$f must accept role-<short> contexts, hyphenated ones like role-browser-probe included (ISSUE-017)" >&2; exit 1; }
  grep -Fq '|select)$' "$f" || { echo "$f must accept the literal issue select (ISSUE-017)" >&2; exit 1; }
done

# [S26] Gate enforcement is confirmed, never assumed, and the plugin builds no runtime arguments of
# its own (ISSUE-018): the implementer step lost its Claude-specific start sentence, the merger runs
# as the Herdr role `implementation-merger` in the context `role-merge`, and no permission or
# hook-trust bypass is ever passed — the flags may appear in a "never" sentence and nowhere else.
if grep -Fq 'Delegate to `implementation-merger`' <<<"$skill_text"; then
  echo "the skill must not delegate implementation-merger to a subagent any more (ISSUE-018)" >&2; exit 1
fi
for forbidden in '--agent issue-workflow:issue-implementer' 'CLAUDE_ISSUE_HERDR_PERMISSION_MODE'; do
  if grep -Fq -- "$forbidden" <<<"$skill_text"; then
    echo "the implementer step must not name the Claude adapter's arguments any more (ISSUE-018): $forbidden" >&2; exit 1
  fi
done
for needle in \
  'role <number> role-merge --report <repo>/.claude/worktrees/workflow/issue-<number>/merge-<k>.md --status-key MERGE_STATUS --accept' \
  "'READY_FOR_VERIFICATION|READY_FOR_NEXT_WAVE'" \
  'ROLE: implementation-merger' \
  'CONTRACT: <plugin root>/roles/implementation-merger.md' \
  'ISSUE_BRANCH: issue/<number>-<slug>' \
  'a merger is never continued and never re-run' \
  'gatesEnforcedBy' \
  'gates_unenforceable' \
  ; do
  grep -Fq -- "$needle" <<<"$skill_text" || { echo "the skill must carry the merger/gate string '$needle' (ISSUE-018)" >&2; exit 1; }
done
# Every mention of a bypass flag, anywhere in the plugin, has to be a prohibition.
bypass_lines="$(grep -rn 'dangerously' README.md safeguards.md workflow-architecture.md $skills $scripts roles agents || true)"
if [[ -n "$bypass_lines" ]]; then
  while IFS= read -r bypass_line; do
    [[ -n "$bypass_line" ]] || continue
    grep -Eqi '(never|not pass|no permission)' <<<"$bypass_line" \
      || { echo "a bypass flag may only appear in a 'never' sentence (ISSUE-018): $bypass_line" >&2; exit 1; }
  done <<<"$bypass_lines"
fi
# The gate adapter the profile plugin ships for a kind without an in-plugin adapter.
codex_hooks="$plugin_root/../../herdr-plugins/issue-workflow-profiles/adapters/codex/hooks.json"
[[ -f "$codex_hooks" ]] || { echo "the Herdr profile plugin must ship a gate hook adapter (ISSUE-018)" >&2; exit 1; }
codex_hooks_text="$(cat "$codex_hooks")"
for needle in '"PreToolUse"' '"matcher"' '"type": "command"' 'scripts/hooks/require-run-quiet.sh' '"timeout": 10' '<ISSUE_WORKFLOW_PLUGIN_ROOT>'; do
  grep -Fq -- "$needle" <<<"$codex_hooks_text" || { echo "the gate hook adapter must carry '$needle' (ISSUE-018)" >&2; exit 1; }
done
if grep -Fq 'dangerously' <<<"$codex_hooks_text"; then
  echo "the gate hook adapter must not bypass anything (ISSUE-018)" >&2; exit 1
fi
grep -Fq 'gates = hooks' "$plugin_root/../../herdr-plugins/issue-workflow-profiles/README.md" \
  || { echo "the profile plugin README must document the gates = hooks assertion (ISSUE-018)" >&2; exit 1; }
grep -Fq 'gate hook adapter' "$skills/setup/SKILL.md" \
  || { echo "the setup skill must hint at the gate hook adapter for a non-claude kind (ISSUE-018)" >&2; exit 1; }

# [S27] Verification, fixing and close run as Herdr roles (ISSUE-019) without changing their
# authority: neither skill delegates to a subagent any more, the three results are read from the
# report files by `herdr-result.sh role`, every re-verification gets a fresh verifier context, the
# fixer never verifies itself, and close still happens only through `close-issue.sh`, with the
# exits 3 and 5 staying SKIPPED.
close_skill_text="$(cat "$skills/close-issue/SKILL.md")"
for role_id in acceptance-verifier implementation-fixer issue-close; do
  if grep -Fq "Delegate to \`$role_id\`" <<<"$skill_text"; then
    echo "the develop-issue skill must not delegate $role_id to a subagent any more (ISSUE-019)" >&2; exit 1
  fi
done
if grep -Fq 'Delegate to ' <<<"$skill_text$close_skill_text"; then
  echo "no workflow role may be delegated to a subagent any more (ISSUE-019)" >&2; exit 1
fi
for needle in \
  'role <number> role-verify --report <repo>/.claude/worktrees/workflow/issue-<number>/verification-<attempt>.md --status-key VERIFICATION --accept' \
  "'PASS|FAIL'" \
  'role <number> role-fix --report <repo>/.claude/worktrees/workflow/issue-<number>/fix-<attempt>.md --status-key FIX_STATUS --accept READY_FOR_REVERIFICATION' \
  'ROLE: acceptance-verifier' \
  'CONTRACT: <plugin root>/roles/acceptance-verifier.md' \
  'ROLE: implementation-fixer' \
  'CONTRACT: <plugin root>/roles/implementation-fixer.md' \
  'IMPLEMENTATION_REPORT: <absolute path' \
  'VERIFICATION_REPORT: <absolute path of the latest verification report>' \
  'verifier produced no verdict — Herdr/provider failure, not FAIL' \
  'fresh `acceptance-verifier` context' \
  'The fixer never verifies itself' \
  'Never call the work complete' \
  'CLAUDE_ISSUE_MAX_FIX_ATTEMPTS' \
  ; do
  grep -Fq -- "$needle" <<<"$skill_text" || { echo "the develop-issue skill must carry the verifier/fixer string '$needle' (ISSUE-019)" >&2; exit 1; }
done
for needle in \
  'herdr.sh" profile resolve issue-close' \
  'role-close' \
  'ROLE: issue-close' \
  'CONTRACT: <plugin root>/roles/issue-close.md' \
  'CLOSE_JSON: <repo>/.claude/worktrees/workflow/issue-<number>/close.json' \
  'role <number> role-close --report <repo>/.claude/worktrees/workflow/issue-<number>/close.md --status-key ISSUE_CLOSE --accept' \
  "'CLOSED|SKIPPED'" \
  'scripts/close-issue.sh' \
  'is never an error to work around' \
  'Never close the issue, delete a branch, or comment on the issue yourself as a fallback.' \
  ; do
  grep -Fq -- "$needle" <<<"$close_skill_text" || { echo "the close-issue skill must carry the close-role string '$needle' (ISSUE-019)" >&2; exit 1; }
done
# The close contract maps the script's exits and writes its stdout to CLOSE_JSON.
close_contract="$plugin_root/roles/issue-close.md"
for needle in '0 → `CLOSED`, 3 or 5 → `SKIPPED`, anything else → `BLOCKED`' 'CLOSE_JSON' 'close-issue.sh'; do
  grep -Fq -- "$needle" "$close_contract" || { echo "roles/issue-close.md must carry '$needle' (ISSUE-019)" >&2; exit 1; }
done
# No script of the plugin and no role contract but the verifier's ever names the verdict.
for f in $scripts/*.sh $scripts/hooks/*.sh roles/*.md; do
  [[ "$f" == */acceptance-verifier.md ]] && continue
  if grep -q 'VERIFICATION: PASS' "$f"; then
    echo "$f must never emit VERIFICATION: PASS (ISSUE-019)" >&2; exit 1
  fi
done
grep -Fq 'Never verify your own fix' "$plugin_root/roles/implementation-fixer.md" \
  || { echo "the fixer contract must forbid self-verification (ISSUE-019)" >&2; exit 1; }

# The setup skill is the only source of configuration: it asks, proposes, confirms, then writes.
setup=$skills/setup/SKILL.md
grep -Fq 'AskUserQuestion' "$setup" || { echo "setup must ask the user for the tech stack" >&2; exit 1; }
grep -Fq 'stack-proposals.sh' "$setup" || { echo "setup must propose values from stack-proposals.sh" >&2; exit 1; }
grep -Fq '.claude/settings.json' "$setup" && grep -Fq '<!-- issue-workflow:verification -->' "$setup" || { echo "setup must write settings.json and the CLAUDE.md block" >&2; exit 1; }
grep -Fq '.claude/worktrees/' "$setup" || { echo "setup must add the gitignore entries" >&2; exit 1; }
# ISSUE-033: develop-issue step 0 applies the same gitignore rule as setup: it appends only
# `.claude/worktrees/` (which covers `.claude/worktrees/workflow/`) and only when the paths are
# not yet ignored; it never requires the exact line `.claude/worktrees/workflow/`.
gi_step0="$(sed -n '/^## 0\. Configuration gate/,/^## 1\. Select/p' "$skills/develop-issue/SKILL.md")"
[[ -n "$gi_step0" ]] || { echo "develop-issue has no step 0 section (ISSUE-033)" >&2; exit 1; }
if grep -Eq 'exact lines? `\.claude/worktrees/workflow/`' <<<"$gi_step0" \
  || grep -Fq -- 'append the line `.claude/worktrees/workflow/`' <<<"$gi_step0" \
  || grep -Fq -- '`.claude/worktrees/workflow/` and `.claude/worktrees/`' <<<"$gi_step0"; then
  echo "develop-issue step 0 must not require the exact line .claude/worktrees/workflow/ (ISSUE-033)" >&2; exit 1
fi
for needle in \
  'git check-ignore -q .claude/worktrees/workflow/x' \
  'git check-ignore -q .claude/worktrees/x' \
  'grep -Fxq' \
  'leave `.gitignore` unchanged' \
  '/issue-workflow:setup' \
  ; do
  grep -Fq -- "$needle" <<<"$gi_step0" \
    || { echo "develop-issue step 0 must state the setup gitignore rule: missing '$needle' (ISSUE-033)" >&2; exit 1; }
done
gi_rule='append the line `.claude/worktrees/` when it is missing'
grep -Fq -- "$gi_rule" <<<"$gi_step0" && grep -Fq -- "$gi_rule" "$setup" \
  || { echo "step 0 and setup must describe the same gitignore rule (ISSUE-033)" >&2; exit 1; }
for key in CLAUDE_ISSUE_VERIFY_CMD CLAUDE_ISSUE_BUILD_PATTERN CLAUDE_ISSUE_SIGNAL_PATTERN CLAUDE_ISSUE_SOURCE_EXT CLAUDE_ISSUE_SOURCE_ROOTS CLAUDE_ISSUE_IGNORE_DIRS CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX; do
  grep -Fq "$key" "$setup" || { echo "setup must document $key" >&2; exit 1; }
  grep -Fq "$key" $scripts/config.sh || { echo "config.sh must require $key" >&2; exit 1; }
done
if grep -Eiq 'default profile|defaults to (gradle|java|npm)' "$setup" $scripts/config.sh; then
  echo "the plugin must not carry a default tech-stack profile" >&2
  exit 1
fi
# Runtime diagnostics (ISSUE-010): the setup skill probes Herdr read-only and explains what a failing
# probe means; the README names Herdr as the runtime dependency, the probe, every CLAUDE_ISSUE_HERDR_*
# variable the scripts read, and the failure domains.
grep -Fq 'herdr.sh" probe' "$setup" || { echo "setup must run herdr.sh probe as the runtime diagnostic" >&2; exit 1; }
grep -Fq 'never installs or starts it' "$setup" || { echo "setup must not install or start Herdr" >&2; exit 1; }
grep -Fq '"server":false' "$setup" && grep -Fq 'exit 64' "$setup" || { echo "setup must explain the probe outcomes" >&2; exit 1; }
grep -Fq 'no fallback to subagent implementers' "$setup" || { echo "setup must state that there is no fallback runtime" >&2; exit 1; }
grep -Fq 'runtime dependency' README.md && grep -Fq 'herdr.sh" probe' README.md || { echo "README.md must name Herdr as the runtime dependency and the probe diagnostic" >&2; exit 1; }
grep -Fq 'no fallback to subagent implementers' README.md || { echo "README.md must state that there is no fallback runtime" >&2; exit 1; }
# CLAUDE_ISSUE_HERDR_AGENT_KIND is excluded: ISSUE-014 removed the knob, so it survives in
# herdr-agent.sh only as the refusal kind_override_removed ([S23]) and must not be documented as a
# knob any more.
for var in $(grep -oh 'CLAUDE_ISSUE_HERDR_[A-Z_]*' "$scripts"/*.sh | sort -u | grep -Fvx 'CLAUDE_ISSUE_HERDR_AGENT_KIND'); do
  grep -Fq "$var" README.md || { echo "README.md must document $var" >&2; exit 1; }
  grep -Fq "$var" "$setup" || { echo "setup must name $var" >&2; exit 1; }
done
grep -Fq 'CLAUDE_ISSUE_HERDR_MAX_WAIT_ROUNDS' README.md || { echo "README.md must document CLAUDE_ISSUE_HERDR_MAX_WAIT_ROUNDS" >&2; exit 1; }
# Issue #134: the documented defaults follow the code (120000 ms round, 15 rounds, 15000 ms grace).
grep -E '^\| `CLAUDE_ISSUE_HERDR_WAIT_MS`.*120000' README.md >/dev/null || { echo "README.md must document CLAUDE_ISSUE_HERDR_WAIT_MS with 120000 (issue #134)" >&2; exit 1; }
grep -E '^\| `CLAUDE_ISSUE_HERDR_MAX_WAIT_ROUNDS`.*15' README.md >/dev/null || { echo "README.md must document CLAUDE_ISSUE_HERDR_MAX_WAIT_ROUNDS with 15 (issue #134)" >&2; exit 1; }
grep -E '^\| `CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS`.*15000' README.md >/dev/null || { echo "README.md must document CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS with 15000 (issue #134)" >&2; exit 1; }

# Architecture documentation: the diagram must exist, be Mermaid, name every agent and skill,
# and be linked from the README, so it cannot silently go stale.
arch=workflow-architecture.md
[[ -f "$arch" ]] || { echo "missing $arch" >&2; exit 1; }
grep -q '^```mermaid' "$arch" || { echo "$arch must contain Mermaid diagrams" >&2; exit 1; }
for name in "${all_agents[@]}" "${all_skills[@]}"; do
  grep -Fq "$name" "$arch" || { echo "$arch must name $name" >&2; exit 1; }
done
grep -Fq 'workflow-architecture.md' README.md || { echo "README.md must link workflow-architecture.md" >&2; exit 1; }
grep -Fq 'issue-workflow:setup' README.md || { echo "README.md must document the setup skill" >&2; exit 1; }
# The final architecture (ISSUE-010): the document names every Herdr script, the fixed script chain
# of the implementers, the failure domains with their exit codes, and no fallback runtime.
for name in herdr.sh herdr-context.sh herdr-agent.sh herdr-result.sh work-packages.sh; do
  grep -Fq "$name" "$arch" || { echo "$arch must name $name" >&2; exit 1; }
done
grep -Fq 'herdr.sh probe → roles.sh profiles → work-packages.sh create → herdr-context.sh open → herdr-agent.sh start → prompt → wait (→ observe → answer) → herdr-result.sh collect → herdr-context.sh close → work-packages.sh merge/finalize/cleanup' "$arch" || { echo "$arch must state the Herdr script chain" >&2; exit 1; }
failure_domains=(
  'workflow / configuration / policy rejection'
  'Herdr unavailable / runtime failure'
  'agent startup failure'
  'agent blocked / interactive'
  'prompt delivery ambiguity'
  'agent execution failure / exited'
  'package / merge / finalize safety'
  'verifier failure'
)
for domain in "${failure_domains[@]}"; do
  for doc in "$arch" README.md "$setup"; do
    grep -Fq "| $domain |" "$doc" || { echo "$doc must document the failure domain '$domain'" >&2; exit 1; }
  done
done
# The documented exit codes must be the ones the scripts use.
for code in 64 65 70; do grep -Eq "exit $code\$" "$scripts/herdr.sh" || { echo "herdr.sh must exit $code" >&2; exit 1; }; done
for code in 4 5 6 7 8 9 10; do grep -Eq "(fail|exit) $code( |\$)" "$scripts/herdr-agent.sh" || { echo "herdr-agent.sh must use exit code $code" >&2; exit 1; }; done
grep -Fq 'exit_code=3' "$scripts/herdr-result.sh" && grep -Fq 'exit_code=7' "$scripts/herdr-result.sh" || { echo "herdr-result.sh must exit 3 and 7" >&2; exit 1; }
for code in 4 5 6 7; do grep -Eq "fail $code " "$scripts/work-packages.sh" || { echo "work-packages.sh must use exit code $code" >&2; exit 1; }; done
grep -Fq 'Nothing of the former subagent-implementer orchestration remains as a fallback' "$arch" || { echo "$arch must state that no fallback runtime remains" >&2; exit 1; }
grep -Fq 'the verifier as the only PASS authority' "$arch" || { echo "$arch must keep the verifier as the PASS authority" >&2; exit 1; }

# [S37] AUTO interaction and failure-class regression coverage lives in test-auto-contract.sh and test-failure-taxonomy.sh.
# [S38] AUTO capability preflight: tests/test-auto-preflight.sh, tests/test-auto-preflight-github.sh
# [S39] AUTO stall detection on material progress: tests/test-role-recovery.sh, tests/test-execution-ledger.sh, tests/test-auto-contract.sh
# Safeguard matrix: every safeguard row S<n> of safeguards.md is anchored by a [S<n>] marker in this
# test and vice versa, so the matrix, the tests and the migration ownership cannot drift apart.
matrix=safeguards.md
[[ -f "$matrix" ]] || { echo "missing $matrix" >&2; exit 1; }
this_test="$plugin_root/tests/test-issue-workflow.sh"
matrix_ids="$(grep -oE '^\| S[0-9]+ ' "$matrix" | tr -d '| ' | sort -u)"
[[ -n "$matrix_ids" ]] || { echo "$matrix must contain a table with S<n> rows" >&2; exit 1; }
marker_ids="$(grep -oE '\[S[0-9]+\]' "$this_test" | tr -d '[]' | sort -u)"
for id in $matrix_ids; do
  grep -Fq "[$id]" "$this_test" || { echo "$matrix row $id has no [$id] marker in the test" >&2; exit 1; }
done
for id in $marker_ids; do
  grep -Eq "^\| $id " "$matrix" || { echo "test marker [$id] has no row in $matrix" >&2; exit 1; }
done
for name in work-packages.sh require-bounded-inspection.sh require-run-quiet.sh restrict-plan-write.sh run-quiet.sh herdr-context.sh herdr-agent.sh herdr-result.sh; do
  grep -Fq "$name" "$matrix" || { echo "$matrix must name $name" >&2; exit 1; }
done
# Every safeguard is accounted for: each row names an implementation, a regression test (its own
# [S<n>] marker or a test file) and an owning ISSUE-NNN, and the rows are numbered without a gap.
while IFS= read -r row; do
  id="$(printf '%s' "$row" | awk -F'|' '{gsub(/ /, "", $2); print $2}')"
  impl="$(printf '%s' "$row" | awk -F'|' '{print $4}')"
  test_cell="$(printf '%s' "$row" | awk -F'|' '{print $5}')"
  owner="$(printf '%s' "$row" | awk -F'|' '{print $6}')"
  [[ "${impl//[[:space:]]/}" =~ (\.sh|SKILL\.md|agents/) ]] || { echo "$matrix row $id must name its implementation" >&2; exit 1; }
  [[ "$test_cell" == *"[$id]"* || "$test_cell" == *"tests/"* ]] || { echo "$matrix row $id must name its regression test" >&2; exit 1; }
  [[ "$owner" =~ ISSUE-0[0-9]{2} ]] || { echo "$matrix row $id must name its owning ISSUE-NNN" >&2; exit 1; }
done < <(grep -E '^\| S[0-9]+ ' "$matrix")
expected_ids="$(seq 1 "$(printf '%s\n' "$matrix_ids" | sed 's/^S//' | sort -n | tail -n 1)" | sed 's/^/S/' | sort -u)"
[[ "$expected_ids" == "$matrix_ids" ]] || { echo "$matrix rows must be numbered S1..S<n> without a gap" >&2; exit 1; }
grep -Fq 'Preserved by' "$matrix" || { echo "$matrix must assign an owning child issue per safeguard" >&2; exit 1; }
grep -Fq 'safeguards.md' README.md || { echo "README.md must link safeguards.md" >&2; exit 1; }
if grep -Eq 'RAG-[0-9]' "$matrix"; then
  echo "$matrix must use ISSUE-NNN identifiers" >&2
  exit 1
fi

bash -n $scripts/work-packages.sh $scripts/select-issue.sh $scripts/select-issue-save.sh $scripts/close-issue.sh $scripts/config.sh $scripts/stack-proposals.sh $scripts/roles.sh
bash -n "$plugin_root/tests/test-issue-workflow.sh"

# stack-proposals.sh prints every key of the contract for every known stack and rejects others.
sp=$scripts/stack-proposals.sh
[[ "$(bash "$sp" list | wc -l)" -ge 5 ]] || { echo "stack-proposals must list the known stacks" >&2; exit 1; }
for stack in $(bash "$sp" list); do
  out="$(bash "$sp" "$stack")"
  for key in CLAUDE_ISSUE_VERIFY_CMD CLAUDE_ISSUE_BUILD_PATTERN CLAUDE_ISSUE_SIGNAL_PATTERN CLAUDE_ISSUE_SOURCE_EXT CLAUDE_ISSUE_SOURCE_ROOTS CLAUDE_ISSUE_IGNORE_DIRS CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX; do
    printf '%s\n' "$out" | grep "^$key=." >/dev/null || { echo "stack-proposals $stack must print $key" >&2; exit 1; }
  done
done
if bash "$sp" no-such-stack >/dev/null 2>&1; then
  echo "stack-proposals must reject an unknown stack" >&2
  exit 1
fi

# [S15] Configuration contract: without the project's values every dependent script and hook refuses to
# run (exit 64 and a pointer to the setup skill) instead of guessing a stack.
rq=$scripts/run-quiet.sh
rq_hook=$scripts/hooks/require-run-quiet.sh
ol=$scripts/outline.sh
bi_hook=$scripts/hooks/require-bounded-inspection.sh
pw_hook=$scripts/hooks/restrict-plan-write.sh
fg_hook=$scripts/hooks/deny-full-gate.sh
bash -n "$rq" "$rq_hook" "$ol" "$bi_hook" "$pw_hook" "$fg_hook"
expect_unconfigured() { # <description> <command...>
  local rc out
  set +e
  # GIT_DIR hides the repository's own .claude/settings.json from load_settings_env.
  out="$(env -u CLAUDE_ISSUE_VERIFY_CMD -u CLAUDE_ISSUE_BUILD_PATTERN -u CLAUDE_ISSUE_SIGNAL_PATTERN -u CLAUDE_ISSUE_SOURCE_EXT \
    -u CLAUDE_ISSUE_SOURCE_ROOTS -u CLAUDE_ISSUE_IGNORE_DIRS -u CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX GIT_DIR=/nonexistent "${@:2}" 2>&1 </dev/null)"
  rc=$?
  set -e
  [[ "$rc" -eq 64 && "$out" == *"/issue-workflow:setup"* ]] || { echo "$1 must exit 64 with a setup hint when unconfigured (got $rc: $out)" >&2; exit 1; }
}
expect_unconfigured "run-quiet" bash "$rq" /dev/null true
expect_unconfigured "outline" bash "$ol" "$plugin_root"
expect_unconfigured "require-run-quiet" bash "$rq_hook"
expect_unconfigured "require-bounded-inspection" bash "$bi_hook"
expect_unconfigured "deny-full-gate" bash "$fg_hook"
expect_unconfigured "require_all_config" bash -c "source '$scripts/config.sh' && require_all_config"
CLAUDE_ISSUE_VERIFY_CMD=x CLAUDE_ISSUE_BUILD_PATTERN=x CLAUDE_ISSUE_SIGNAL_PATTERN=x CLAUDE_ISSUE_SOURCE_EXT=x \
  CLAUDE_ISSUE_SOURCE_ROOTS=x CLAUDE_ISSUE_IGNORE_DIRS=x CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX=x \
  bash -c "source '$scripts/config.sh' && require_all_config" || { echo "require_all_config must pass with every key set" >&2; exit 1; }

# [S15] The jq-free settings fallback (ISSUE-018): a process without a Claude session — a Herdr
# agent of any kind and the gate hooks it runs — still finds the project's values, because
# require_config reads <git toplevel>/.claude/settings.json itself. The environment always wins and
# a key that is nowhere is still exit 64: the contract fails closed, it never guesses.
cfg_repo="$(fixture_tmpdir claude-cfg-test)"
git -C "$cfg_repo" init -q
printf '%s\n' '{' '  "env": {' \
  '    "CLAUDE_ISSUE_VERIFY_CMD": "./gradlew build",' \
  '    "CLAUDE_ISSUE_BUILD_PATTERN": "gradlew|mvn",' \
  '    "CLAUDE_ISSUE_SIGNAL_PATTERN": "error:|FAILED",' \
  '    "CLAUDE_ISSUE_SOURCE_EXT": "java kt",' \
  '    "CLAUDE_ISSUE_SOURCE_ROOTS": "src docs",' \
  '    "CLAUDE_ISSUE_IGNORE_DIRS": "build .gradle",' \
  '    "CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX": "./gradlew test --tests \"X\""' \
  '  }' '}' >"$cfg_repo/settings-body.json"
mkdir -p "$cfg_repo/.claude"
cp "$cfg_repo/settings-body.json" "$cfg_repo/.claude/settings.json"
run_unconfigured() { # <cwd> <extra env assignments...> -- prints the resolved values, exits like the script
  local dir="$1"; shift
  (cd "$dir" && env -u CLAUDE_ISSUE_VERIFY_CMD -u CLAUDE_ISSUE_BUILD_PATTERN -u CLAUDE_ISSUE_SIGNAL_PATTERN \
    -u CLAUDE_ISSUE_SOURCE_EXT -u CLAUDE_ISSUE_SOURCE_ROOTS -u CLAUDE_ISSUE_IGNORE_DIRS \
    -u CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX "$@" bash -c \
    "source '$scripts/config.sh' && require_all_config && printf '%s|%s|%s\n' \"\$CLAUDE_ISSUE_VERIFY_CMD\" \"\$CLAUDE_ISSUE_SOURCE_EXT\" \"\$CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX\"" 2>&1)
}
set +e
cfg_out="$(run_unconfigured "$cfg_repo")"; cfg_rc=$?
set -e
[[ "$cfg_rc" -eq 0 ]] || { echo "require_all_config must read the project's settings.json without a Claude session (got $cfg_rc: $cfg_out)" >&2; exit 1; }
[[ "$cfg_out" == './gradlew build|java kt|./gradlew test --tests "X"' ]] || { echo "the settings fallback must unescape the stored values: $cfg_out" >&2; exit 1; }
# A subdirectory of the same repository resolves the same file (git toplevel, not the cwd).
mkdir -p "$cfg_repo/src/deep"
set +e
cfg_out="$(run_unconfigured "$cfg_repo/src/deep")"; cfg_rc=$?
set -e
[[ "$cfg_rc" -eq 0 ]] || { echo "the settings fallback must work from any directory of the repository (got $cfg_rc: $cfg_out)" >&2; exit 1; }
# The environment wins over the file.
set +e
cfg_out="$(run_unconfigured "$cfg_repo" CLAUDE_ISSUE_VERIFY_CMD=from-the-environment)"; cfg_rc=$?
set -e
[[ "$cfg_rc" -eq 0 && "$cfg_out" == 'from-the-environment|java kt|'* ]] || { echo "the environment must win over settings.json: $cfg_rc $cfg_out" >&2; exit 1; }
# A malformed file is not a source of truth: the keys stay missing and the contract fails closed.
printf '%s\n' '{ "env": { "CLAUDE_ISSUE_VERIFY_CMD": ' >"$cfg_repo/.claude/settings.json"
set +e
cfg_out="$(run_unconfigured "$cfg_repo")"; cfg_rc=$?
set -e
[[ "$cfg_rc" -eq 64 && "$cfg_out" == *"/issue-workflow:setup"* ]] || { echo "a malformed settings.json must still exit 64 with the setup hint (got $cfg_rc: $cfg_out)" >&2; exit 1; }
# No settings file at all behaves exactly as before.
rm -f "$cfg_repo/.claude/settings.json"
set +e
cfg_out="$(run_unconfigured "$cfg_repo")"; cfg_rc=$?
set -e
[[ "$cfg_rc" -eq 64 ]] || { echo "without a settings file the contract must still exit 64 (got $cfg_rc: $cfg_out)" >&2; exit 1; }
# The fallback stays jq-free, because the gate hooks depend on it.
config_code="$(grep -v '^[[:space:]]*#' "$scripts/config.sh")"
grep -Fq 'load_settings_env' <<<"$config_code" || { echo "config.sh must offer the settings fallback (ISSUE-018)" >&2; exit 1; }
if grep -Eq '(^|[^a-z-])jq([^a-z-]|$)' <<<"$config_code"; then
  echo "config.sh must stay jq-free so the hooks do not depend on jq (ISSUE-018)" >&2; exit 1
fi
rm -rf "$cfg_repo"

# The functional fixtures below run with the Gradle proposal set; a second pass with the npm set
# proves that the scripts follow the configuration instead of a built-in stack.
load_stack() { # <stack>
  local line
  while IFS= read -r line; do
    export "${line%%=*}=${line#*=}"
  done < <(bash "$sp" "$1")
}
load_stack gradle

# [S28] Provider neutrality of the end state (ISSUE-020): no productive file of this plugin names a
# provider model, none builds provider/model/mode CLI arguments, none delegates a role to an internal
# subagent and none carries the removed kind override as a knob. The productive set is everything the
# workflow runs on; the Herdr profile plugin under herdr-plugins/ is deliberately NOT part of it,
# because naming providers and models is exactly its job.
neutral_paths=(agents roles scripts skills README.md workflow-architecture.md safeguards.md auto-completion.md .claude-plugin)
model_hits="$(grep -rEn 'haiku|sonnet|opus|gpt-[0-9]|astra' "${neutral_paths[@]}" || true)"
if [[ -n "$model_hits" ]]; then
  echo "no productive plugin file may name a provider model ([S28], ISSUE-020):" >&2
  printf '%s\n' "$model_hits" >&2
  exit 1
fi
# safeguards.md is excluded from this one grep on purpose: its rows S25 - S28 name the forbidden
# string in order to state that it is forbidden.
delegate_paths=(agents roles scripts skills README.md workflow-architecture.md .claude-plugin)
delegate_hits="$(grep -rn 'Delegate to' "${delegate_paths[@]}" || true)"
if [[ -n "$delegate_hits" ]]; then
  echo "no productive plugin file may delegate a role to an internal subagent ([S28], ISSUE-020):" >&2
  printf '%s\n' "$delegate_hits" >&2
  exit 1
fi
# The one exception to "no runtime flags in the plugin" is the in-plugin Claude Code adapter, and it
# lives in exactly one function: claude_adapter_argv of scripts/herdr-agent.sh. Comments may name the
# flags, code may not — anywhere else.
adapter_fn=claude_adapter_argv
grep -q "^$adapter_fn()" "$scripts/herdr-agent.sh" || { echo "scripts/herdr-agent.sh must build the Claude Code adapter argv in $adapter_fn ([S28], ISSUE-020)" >&2; exit 1; }
adapter_body="$(awk -v fn="$adapter_fn" '$0 ~ "^" fn "[(][)]" {inside=1; next} inside && /^}/ {inside=0} inside' "$scripts/herdr-agent.sh")"
[[ -n "$adapter_body" ]] || { echo "$adapter_fn must have a body" >&2; exit 1; }
grep -Fq -- '--agent' <<<"$adapter_body" && grep -Fq -- '--permission-mode' <<<"$adapter_body" || { echo "$adapter_fn must be the place that names the adapter flags ([S28], ISSUE-020)" >&2; exit 1; }
for f in "$scripts"/*.sh "$scripts"/hooks/*.sh; do
  if [[ "$f" == "$scripts/herdr-agent.sh" ]]; then
    code="$(awk -v fn="$adapter_fn" '$0 ~ "^" fn "[(][)]" {skip=1} skip && /^}/ {skip=0; next} !skip' "$f" | grep -v '^[[:space:]]*#' || true)"
  else
    code="$(grep -v '^[[:space:]]*#' "$f" || true)"
  fi
  if grep -Eq -- '(--agent|--permission-mode)([^a-z-]|$)' <<<"$code"; then
    echo "$f builds a runtime CLI argument outside $adapter_fn ([S28], ISSUE-020)" >&2
    grep -En -- '(--agent|--permission-mode)([^a-z-]|$)' <<<"$code" >&2
    exit 1
  fi
done
# The removed kind override survives only as the deterministic refusal that names it; it is a knob
# nowhere any more, and no documentation offers it.
kind_files="$(grep -rl 'CLAUDE_ISSUE_HERDR_AGENT_KIND' "${neutral_paths[@]}" || true)"
[[ "$kind_files" == "$scripts/herdr-agent.sh" || "$kind_files" == "scripts/herdr-agent.sh" ]] || { echo "CLAUDE_ISSUE_HERDR_AGENT_KIND may only survive as the refusal in scripts/herdr-agent.sh, got: $kind_files ([S28], ISSUE-020)" >&2; exit 1; }
grep -Fq 'kind_override_removed' "$scripts/herdr-agent.sh" || { echo "the removed kind override must stay a loud refusal ([S28], ISSUE-020)" >&2; exit 1; }
# No agent file carries a model any more, and the eight adapters stay in sync with their contracts.
for agent in "${all_agents[@]}"; do
  grep -q '^model:' "$agents/$agent.md" && { echo "$agent must not name a model ([S28], ISSUE-020)" >&2; exit 1; } || true
done
bash "$scripts/roles.sh" check-sync >/dev/null || { echo "the Claude Code adapters must stay in sync with roles/ ([S28], ISSUE-020)" >&2; exit 1; }
# The safeguard matrix carries S28 itself, and the known limitations name the two bounds that are NOT
# there: hook trust is manual, and no maxTurns bounds a role any more.
grep -Eq '^\| S28 \|' safeguards.md || { echo "safeguards.md must carry the S28 row ([S28], ISSUE-020)" >&2; exit 1; }
grep -q '^## Known limitations' safeguards.md || { echo "safeguards.md must keep a 'Known limitations' section ([S28], ISSUE-020)" >&2; exit 1; }
limitations="$(sed -n '/^## Known limitations/,/^## /p' safeguards.md)"
for needle in 'hook trust' 'maxTurns' 'wait rounds' 'continuation'; do
  grep -Fiq "$needle" <<<"$limitations" || { echo "safeguards.md 'Known limitations' must name $needle ([S28], ISSUE-020)" >&2; exit 1; }
done
# [S30] ISSUE-024: a delegated subagent has no status or lifecycle authority. Only the implementer and
# the fixer accept DELEGATE_*; the outer role starts exactly that subagent, checks the scope, runs the
# focused tests and writes the report and the status itself; a missing delegate is BLOCKED, never a
# silent self-implementation. The skill appends the DELEGATE_* lines from the record's .delegate, and
# herdr-result.sh still reads the status only from the outer role's report.
grep -Eq '^\| S30 \|' safeguards.md || { echo "safeguards.md must carry the S30 row ([S30], ISSUE-024)" >&2; exit 1; }
for role in issue-implementer implementation-fixer; do
  contract="roles/$role.md"
  for needle in 'DELEGATE_AGENT' 'DELEGATE_MODE' 'DELEGATE_ARGS' '## Delegated execution' \
    'Only when `DELEGATE_AGENT` is present' \
    'Start exactly the subagent named by `DELEGATE_AGENT` through the subagent tool' \
    "use the subagent tool's own background execution" 'wait for its completion before you continue' \
    'The task text is the `DELEGATE_ARGS` text, a space, then a task limited to the needed paths and requirements' \
    'forbids writing a REPORT or any status line, any git worktree, branch, commit or push action, any pull request or issue action, and running the full verification gate' \
    'you yourself check `git status --short` against your scope, run the focused tests through `run-quiet.sh`' \
    'The outer role alone sets the status: anything the delegate wrote as a status or a report is ignored' \
    'finish with status `BLOCKED` and `BLOCKER: delegate <one line>`' \
    'Never fall back to editing the sources yourself'; do
    grep -Fq -- "$needle" "$contract" || { echo "$contract must state: $needle ([S30], ISSUE-024)" >&2; exit 1; }
  done
done
for role in issue-selector issue-planner work-package-planner implementation-merger acceptance-verifier issue-close; do
  grep -Fq 'DELEGATE_' "roles/$role.md" && { echo "roles/$role.md must not accept DELEGATE_* ([S30], ISSUE-024)" >&2; exit 1; } || true
done
for needle in 'read `jq -c .delegate .claude/worktrees/workflow/issue-<number>/herdr/<ctx>.json`' \
  'append `DELEGATE_AGENT: <agent>`, `DELEGATE_MODE: <mode>` and `DELEGATE_ARGS: <args>` (each unless already present)' \
  'joined by one space' 'no args an empty value' \
  'append the `DELEGATE_*` lines from `.delegate` of `herdr/role-fix.json` exactly as in step 4e.1' \
  'every other role ignores a delegate'; do
  grep -Fq -- "$needle" "$skill" || { echo "$skill must state: $needle ([S30], ISSUE-024)" >&2; exit 1; }
done
# Status authority stays with the outer report: the result reader never looks at the delegate.
grep -Eq '\.delegate\b|DELEGATE_' "$scripts/herdr-result.sh" && { echo "herdr-result.sh must not read anything of the delegate ([S30], ISSUE-024)" >&2; exit 1; } || true
grep -Fq 'role <number> role-fix --report <repo>/.claude/worktrees/workflow/issue-<number>/fix-<attempt>.md --status-key FIX_STATUS' "$skill" || { echo "the fixer status must still come from its report ([S30], ISSUE-024)" >&2; exit 1; }
bash "$scripts/roles.sh" check-sync >/dev/null || { echo "agents/ must stay in sync with the delegated execution rules ([S30], ISSUE-024)" >&2; exit 1; }
# [S31] ISSUE-025: no Codex-capable agent before a confirmed ChatGPT login, no secrets, no access to
# the Codex credential store. The behaviour is pinned by tests/test-codex-auth.sh and part (m) of
# tests/test-herdr-workflow.sh; here only the wiring and the absence of secrets are checked.
grep -Eq '^\| S31 \|' safeguards.md || { echo "safeguards.md must carry the S31 row ([S31], ISSUE-025)" >&2; exit 1; }
[[ -x "$scripts/codex-auth.sh" && -f "$plugin_root/tests/test-codex-auth.sh" ]] || { echo "codex-auth.sh and its test must exist ([S31], ISSUE-025)" >&2; exit 1; }
for forbidden in auth.json OPENAI_API_KEY with-api-key with-access-token; do
  grep -Fq -- "$forbidden" "$scripts/codex-auth.sh" && { echo "codex-auth.sh must not contain '$forbidden' ([S31], ISSUE-025)" >&2; exit 1; } || true
done
s31_step0="$(sed -n '/^## 0\. Configuration gate/,/^## R\. Role lifecycle/p' "$skill")"
for needle in 'Codex authentication missing' 'roles.sh" codex-required' 'codex-auth.sh" ensure' 'timeout: 600000' '! codex login --device-auth' 'Never retry the login'; do
  grep -Fq -- "$needle" <<<"$s31_step0" || { echo "step 0 of the skill must state: $needle ([S31], ISSUE-025)" >&2; exit 1; }
done
# [S32] ISSUE-026: the Codex rescue bridge (Herdr -> Claude role -> codex:codex-rescue in the background
# -> Codex) keeps every gate. Both delegating contracts check the Codex auth state read-only and never
# log in, require --fresh and refuse resume/background/wait flags, start a new delegate task on every
# start, name the setup on a missing delegate and forbid git add; the skill passes DELEGATE_* unchanged.
grep -Eq '^\| S32 \|' safeguards.md || { echo "safeguards.md must carry the S32 row ([S32], ISSUE-026)" >&2; exit 1; }
for role in issue-implementer implementation-fixer; do
  contract="roles/$role.md"
  for needle in 'Before starting a delegate whose name starts with `codex:`, run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/codex-auth.sh" status` (read-only' \
    'Any state other than `authenticated` means: finish with status `BLOCKED` and `BLOCKER: delegate codex auth lost`' \
    'the user re-runs the workflow after `! codex login`' \
    'Never run `codex login`, `codex login --device-auth` or `codex-auth.sh ensure` yourself' \
    '`DELEGATE_ARGS` must contain `--fresh` and must not contain `--resume`, `--resume-last`, `--background` or `--wait`' \
    'in particular never add `--resume`' \
    'Every start, `CONTINUE: yes` included, launches a new delegate task with `DELEGATE_ARGS` unchanged' \
    'take the state only from the spec, the `## Progress` section, the worktree and `git status --short`; the task text names these files and the changed paths by path only and never copies diff or file content' \
    'never take it from an earlier delegate thread' \
    'explicitly forbids `git add` and writing any workflow report; build, test and lint are run by the outer role through `run-quiet.sh`' \
    '`/plugin marketplace add openai/codex-plugin-cc`, `/plugin install codex@openai-codex`, `/reload-plugins`, `/codex:setup`' \
    'After a failed `codex:` delegate, re-run the `codex-auth.sh" status` check'; do
    grep -Fq -- "$needle" "$contract" || { echo "$contract must state: $needle ([S32], ISSUE-026)" >&2; exit 1; }
  done
done
cmp -s <(sed -n '/^## Delegated execution/,$p' roles/issue-implementer.md) <(sed -n '/^## Delegated execution/,$p' roles/implementation-fixer.md)   || { echo "the Delegated execution sections of implementer and fixer must be identical ([S32], ISSUE-026)" >&2; exit 1; }
grep -Fq 'finish with `IMPLEMENTATION_STATUS: BLOCKED` and `BLOCKER: delegate changed paths outside the owned paths' roles/issue-implementer.md \
  || { echo "the implementer must block on delegate changes outside its owned paths ([S32], ISSUE-026)" >&2; exit 1; }
for needle in 'the delegate receives only the proven failures from the verification report and the paths relevant to them' \
  'It never writes or sets `VERIFICATION`' 'a fresh `acceptance-verifier` alone decides PASS, FAIL or BLOCKED'; do
  grep -Fq -- "$needle" roles/implementation-fixer.md || { echo "roles/implementation-fixer.md must state: $needle ([S32], ISSUE-026)" >&2; exit 1; }
done
for needle in 'The `DELEGATE_*` lines are appended unchanged on every start, continuations (`CONTINUE: yes`) and fallback starts included; the skill never adds or removes `--fresh` or `--resume`.' \
  'exactly as in step 4e.1 — unchanged on every start, fallback starts included, never adding or removing `--fresh` or `--resume`'; do
  grep -Fq -- "$needle" "$skill" || { echo "$skill must state: $needle ([S32], ISSUE-026)" >&2; exit 1; }
done
for role in issue-selector issue-planner work-package-planner implementation-merger acceptance-verifier issue-close; do
  grep -Fq 'DELEGATE_' "roles/$role.md" && { echo "roles/$role.md must not accept DELEGATE_* ([S32], ISSUE-026)" >&2; exit 1; } || true
done
s32_hits="$(grep -rEn 'gpt-[0-9]|astra|--effort (high|medium)' agents roles scripts skills README.md workflow-architecture.md safeguards.md .claude-plugin || true)"
[[ -z "$s32_hits" ]] || { echo "no generic plugin file may name a Codex model or a default effort ([S32], ISSUE-026): $s32_hits" >&2; exit 1; }
grep -Fq 'codex:codex-rescue (background subagent)' README.md || { echo "README.md must document the rescue bridge ([S32], ISSUE-026)" >&2; exit 1; }
grep -Fq 'codex:codex-rescue (background) -> Codex' workflow-architecture.md || { echo "workflow-architecture.md must document the rescue bridge ([S32], ISSUE-026)" >&2; exit 1; }
bash "$scripts/roles.sh" check-sync >/dev/null || { echo "agents/ must stay in sync with the rescue bridge rules ([S32], ISSUE-026)" >&2; exit 1; }
# ISSUE-411: the delegate task text names files only by path and carries no shell metacharacters
# (issue 397: a copied diff with backticks, $ and quotes broke codex-companion's shell quoting).
for role in issue-implementer implementation-fixer; do
  for contract in "roles/$role.md" "agents/$role.md"; do
    for needle in 'only by their absolute file paths and tells the delegate to read them itself; it never copies their content' \
      'After the `DELEGATE_ARGS` text, the task text contains no backticks, no `$`, no single or double quotes and no backslashes' \
      'finish with status `BLOCKED` and `BLOCKER: delegate task text contains shell metacharacters`' \
      'never copies diff or file content' \
      'A task line that follows this rule:'; do
      grep -Fq -- "$needle" "$contract" || { echo "$contract must state: $needle ([S32], ISSUE-411)" >&2; exit 1; }
    done
    grep -Fq 'path-limited `git diff` and put it into the task text' "$contract" \
      && { echo "$contract must not put diff content into the delegate task text ([S32], ISSUE-411)" >&2; exit 1; } || true
    sample="$(awk '/A task line that follows this rule:/ { f = 1; next } f && /^[[:space:]]*```text[[:space:]]*$/ { s = 1; next } s && /^[[:space:]]*```[[:space:]]*$/ { exit } s { print }' "$contract")"
    [[ -n "${sample//[[:space:]]/}" ]] || { echo "$contract must document a fenced sample task line after 'A task line that follows this rule:' ([S32], ISSUE-411)" >&2; exit 1; }
    [[ "$sample" == *[\`\$\'\"\\]* ]] && { echo "the sample task line of $contract must contain no backtick, \$, quote or backslash ([S32], ISSUE-411)" >&2; exit 1; } || true
  done
  cmp -s <(sed -n '/^## Delegated execution/,$p' "roles/$role.md") <(sed -n '/^## Delegated execution/,$p' "agents/$role.md") \
    || { echo "the Delegated execution sections of roles/$role.md and agents/$role.md must be identical ([S32], ISSUE-411)" >&2; exit 1; }
done
# The issue-397 regression fixture really violates the rule: it carries backticks, $ and quotes.
quoting_fixture="$plugin_root/tests/fixtures/delegate-quoting/delegate-task.txt"
[[ -f "$quoting_fixture" ]] || { echo "$quoting_fixture must exist (ISSUE-411)" >&2; exit 1; }
(( $(tr -cd '`' <"$quoting_fixture" | wc -c) >= 1 )) || { echo "$quoting_fixture must contain a backtick (ISSUE-411)" >&2; exit 1; }
(( $(tr -cd '$' <"$quoting_fixture" | wc -c) >= 1 )) || { echo "$quoting_fixture must contain a \$ (ISSUE-411)" >&2; exit 1; }
(( $(tr -cd "\"'" <"$quoting_fixture" | wc -c) >= 1 )) || { echo "$quoting_fixture must contain a quote (ISSUE-411)" >&2; exit 1; }
# AUTO routes a delegate blocker to role-recovery, except lost Codex auth and bad delegate args.
for needle in '--event delegate_blocked' 'delegate codex auth lost' 'delegate args'; do
  grep -Fq -- "$needle" skills/develop-issue/references/implementer-results.md \
    || { echo "skills/develop-issue/references/implementer-results.md must state: $needle (ISSUE-411)" >&2; exit 1; }
done
# The released version.
grep -Fq '"version": "0.21.0"' .claude-plugin/plugin.json || { echo "plugin.json must be version 0.21.0" >&2; exit 1; }
marketplace="$plugin_root/../../.claude-plugin/marketplace.json"
if [[ -f "$marketplace" ]] && grep -Fq 'issue-workflow' "$marketplace"; then
  grep -Fiq 'herdr' "$marketplace" || { echo "$marketplace must mention the Herdr profiles of issue-workflow (ISSUE-020)" >&2; exit 1; }
fi

# [S2] run-quiet.sh keeps complete command output in a log and prints only exit code, log path and
# signal lines; the hook blocks build calls that bypass it.
rq_dir="$(fixture_tmpdir claude-rq-test)"
trap 'rm -rf "$skills_corpus_dir" "$rq_dir" || true' EXIT
rq_log="$rq_dir/logs/sub/build.log"
rq_out="$(bash "$rq" "$rq_log" bash -c 'for i in $(seq 1 200); do echo "line $i"; done; echo "Foo.java:3: error: boom"; printf "BUILD FAILED\r\n"; exit 7'; echo "rc=$?")"
[[ "$rq_out" == *"rc=7"* ]] || { echo "run-quiet must propagate the exit code" >&2; exit 1; }
[[ "$rq_out" == *"exit=7 log=$rq_log lines=202"* ]] || { echo "run-quiet must print exit code, log path and line count" >&2; exit 1; }
[[ "$rq_out" == *"error: boom"* && "$rq_out" == *"BUILD FAILED"* && "$rq_out" != *$'\r'* ]] || { echo "run-quiet must print CR-free signal lines" >&2; exit 1; }
[[ "$rq_out" != *"line 100"* ]] || { echo "run-quiet must not echo unfiltered output" >&2; exit 1; }
[[ "$(wc -l < "$rq_log")" -eq 202 ]] || { echo "run-quiet must log every line" >&2; exit 1; }
rq_out="$(QUIET_MAX_LINES=3 bash "$rq" "$rq_log" bash -c 'for i in $(seq 1 50); do echo "T$i FAILED"; done')"
[[ "$(printf '%s\n' "$rq_out" | wc -l)" -le 5 && "$rq_out" == *"capped at 3"* ]] || { echo "run-quiet must honour QUIET_MAX_LINES" >&2; exit 1; }
rq_out="$(bash "$rq" "$rq_log" bash -c 'echo only noise; exit 3'; echo "rc=$?")"
[[ "$rq_out" == *"only noise"* && "$rq_out" == *"rc=3"* ]] || { echo "run-quiet must show the log tail of a failure without signal lines" >&2; exit 1; }
bash "$rq" "$rq_log" true >/dev/null || { echo "run-quiet must exit 0 on success" >&2; exit 1; }
if bash "$rq" "$rq_log" >/dev/null 2>&1; then
  echo "run-quiet must require a command" >&2
  exit 1
fi
expect_hook_rc() { # <hook> <expected-rc> <command>
  local rc
  set +e
  printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$3" | bash "$1" >/dev/null 2>&1
  rc=$?
  set -e
  [[ "$rc" -eq "$2" ]] || { echo "$(basename "$1") must exit $2 for '$3' (got $rc)" >&2; exit 1; }
}
expect_hook_rc "$rq_hook" 2 'cd /wt && ./gradlew --console=plain test'
expect_hook_rc "$rq_hook" 2 'make verify'
expect_hook_rc "$rq_hook" 2 'bash scripts/verify.sh'
expect_hook_rc "$rq_hook" 0 'cd /wt && bash /plugin/scripts/run-quiet.sh /repo/.claude/worktrees/workflow/issue-9/logs/wp-a/01-test.log ./gradlew test'
expect_hook_rc "$rq_hook" 0 'git -C /wt status --short'
expect_hook_rc "$rq_hook" 0 'npm test'
rm -rf "$rq_dir"

# [S1] The bounded-inspection hook blocks patches, whole files via git show rev:path, unbounded
# git log/show/diff and cat of source files; every command of a list is checked on its own.
for c in 'git log -p' 'git -C /wt log --patch -n 3' 'git show HEAD' 'git show abc123:src/main/java/Foo.java' \
    'git diff' 'git diff HEAD' 'git log' 'git log -p --stat' 'git show --stat HEAD && git show HEAD' \
    'cat src/main/java/Foo.java' 'cd /r && cat -n src/Foo.java' 'cat src/Main.kt'; do
  expect_hook_rc "$bi_hook" 2 "$c"
done
for c in 'git diff --stat' 'git diff HEAD -- src/main/java/Foo.java' 'git log --oneline -n 20 -- src/' \
    'git show --stat HEAD' 'git show --name-only HEAD~1' 'git show --pretty=format:%s -s HEAD' 'git log -n 5' \
    'git -C C:/repo/.claude/worktrees/x diff --stat' 'git log --oneline | head -5' 'git status --short' \
    "sed -n '1,40p' src/main/java/Foo.java" 'head -n 40 src/Foo.java' 'bash /plugin/scripts/outline.sh src/main/java' \
    'cat README.md' 'cat src/index.ts' 'git rev-parse HEAD'; do
  expect_hook_rc "$bi_hook" 0 "$c"
done
# [S1] Shell expansions outside single quotes are blocked as well: the runtime cannot check them
# before they run and stops the planner at a protected permission prompt that AUTO never answers.
# Single-quoted dollars and ${CLAUDE_PLUGIN_ROOT} (the contract's plugin script paths) stay allowed.
for c in 'S=src/x && wc -l $S/CLAUDE.md' 'wc -l ${S}/a.md' 'ls $(git rev-parse --show-toplevel)' \
    'echo `pwd`' 'git log -n 3; echo $?' 'echo $((1+2))' 'wc -l $1'; do
  expect_hook_rc "$bi_hook" 2 "$c"
done
for c in "grep -nE 'foo\$' src/a.md" "awk '{print \$1}' a.txt" 'bash ${CLAUDE_PLUGIN_ROOT}/scripts/outline.sh src/main/java' \
    'wc -l src/a.md src/b.md' 'grep -c x$ a.md' "sed -n '\$p' a.md"; do
  expect_hook_rc "$bi_hook" 0 "$c"
done

# [S3] The plan-write hook lets Write and Edit touch only .claude/worktrees/workflow/issue-<n>/plan.md and plan/<name>.md,
# directly or inside attempts/role-plan/g<k>/.
expect_write_rc() { # <expected-rc> <json>
  local rc
  set +e
  printf '%s' "$2" | bash "$pw_hook" >/dev/null 2>&1
  rc=$?
  set -e
  [[ "$rc" -eq "$1" ]] || { echo "restrict-plan-write must exit $1 for '$2' (got $rc)" >&2; exit 1; }
}
write_json() { printf '{"tool_name":"%s","tool_input":{"file_path":"%s","content":"x"}}' "$1" "$2"; }
expect_write_rc 0 "$(write_json Write /c/repo/.claude/worktrees/workflow/issue-14/plan.md)"
expect_write_rc 0 "$(write_json Edit /c/repo/.claude/worktrees/workflow/issue-14/plan.md)"
expect_write_rc 0 "$(write_json Write 'C:\\Users\\r\\.claude\\worktrees\\workflow\\issue-14\\plan.md')"
expect_write_rc 0 "$(write_json Write .claude/worktrees/workflow/issue-14/plan.md)"
expect_write_rc 0 '{"tool_name":"Edit","tool_input":{"file_path":".claude/worktrees/workflow/issue-14/plan.md","old_string":"a","new_string":"\"file_path\":\"src/x.java\""}}'
expect_write_rc 2 "$(write_json Write src/main/java/Foo.java)"
expect_write_rc 2 "$(write_json Write .claude/worktrees/workflow/issue-14/issue.json)"
expect_write_rc 2 "$(write_json Edit .claude/worktrees/workflow/issue-14/packages.ini)"
expect_write_rc 2 "$(write_json Write .claude/worktrees/workflow/issue-14/plan.md.bak)"
expect_write_rc 2 "$(write_json Write .claude/worktrees/workflow/issue-14/reports/plan.md)"
expect_write_rc 2 '{"tool_name":"Write","tool_input":{"content":"x"}}'
# ISSUE-021: the reference files plan/<name>.md next to the index are allowed as well; a
# subdirectory, a dot in the name (so no `..`) and any other extension stay blocked.
expect_write_rc 0 "$(write_json Write /c/repo/.claude/worktrees/workflow/issue-14/plan/steps.md)"
expect_write_rc 0 "$(write_json Edit /c/repo/.claude/worktrees/workflow/issue-14/plan/current-state.md)"
expect_write_rc 0 "$(write_json Write 'C:\\Users\\r\\.claude\\worktrees\\workflow\\issue-14\\plan\\steps.md')"
expect_write_rc 0 "$(write_json Edit .claude/worktrees/workflow/issue-14/plan/acceptance-matrix.md)"
expect_write_rc 2 "$(write_json Write .claude/worktrees/workflow/issue-14/plan/sub/x.md)"
expect_write_rc 2 "$(write_json Write 'C:\\Users\\r\\.claude\\worktrees\\workflow\\issue-14\\plan\\sub\\x.md')"
expect_write_rc 2 "$(write_json Write .claude/worktrees/workflow/issue-14/plan/../x.md)"
expect_write_rc 2 "$(write_json Write .claude/worktrees/workflow/issue-14/plan/x.txt)"
expect_write_rc 2 "$(write_json Write .claude/worktrees/workflow/issue-14/plan/.md)"
expect_write_rc 2 "$(write_json Edit .claude/worktrees/workflow/issue-14/plan/steps.md.bak)"
expect_write_rc 2 "$(write_json Edit .claude/worktrees/workflow/issue-14/reports/plan.md)"
expect_write_rc 2 "$(write_json Edit .claude/worktrees/workflow/issue-14/plan.md.bak)"
# ISSUE-150: the planner's generation directory attempts/role-plan/g<k>/ takes the same two shapes;
# nothing else under attempts/ is writable: another context, a `..`, a deeper path, another file.
gen=.claude/worktrees/workflow/issue-14/attempts/role-plan/g3
expect_write_rc 0 "$(write_json Write "/c/repo/$gen/plan.md")"
expect_write_rc 0 "$(write_json Edit "$gen/plan.md")"
expect_write_rc 0 "$(write_json Write "$gen/plan/steps.md")"
expect_write_rc 0 "$(write_json Edit "/c/repo/$gen/plan/acceptance-matrix.md")"
expect_write_rc 0 "$(write_json Write 'C:\\Users\\r\\.claude\\worktrees\\workflow\\issue-14\\attempts\\role-plan\\g3\\plan.md')"
expect_write_rc 0 "$(write_json Write 'C:\\Users\\r\\.claude\\worktrees\\workflow\\issue-14\\attempts\\role-plan\\g3\\plan\\steps.md')"
expect_write_rc 2 "$(write_json Write .claude/worktrees/workflow/issue-14/attempts/verify/g3/plan.md)"
expect_write_rc 2 "$(write_json Write .claude/worktrees/workflow/issue-14/attempts/wp-core/g3/plan/steps.md)"
expect_write_rc 2 "$(write_json Write .claude/worktrees/workflow/issue-14/attempts/role-plan-x/g3/plan.md)"
expect_write_rc 2 "$(write_json Write .claude/worktrees/workflow/issue-14/attempts/role-plan/plan.md)"
expect_write_rc 2 "$(write_json Write .claude/worktrees/workflow/issue-14/attempts/plan.md)"
expect_write_rc 2 "$(write_json Write .claude/worktrees/workflow/issue-14/attempts/role-plan/g/plan.md)"
expect_write_rc 2 "$(write_json Write .claude/worktrees/workflow/issue-14/attempts/role-plan/gx/plan.md)"
expect_write_rc 2 "$(write_json Write "$gen/../g4/plan.md")"
expect_write_rc 2 "$(write_json Write "$gen/plan/../x.md")"
expect_write_rc 2 "$(write_json Write "$gen/plan/sub/x.md")"
expect_write_rc 2 "$(write_json Write "$gen/plan/x.txt")"
expect_write_rc 2 "$(write_json Write "$gen/plan/.md")"
expect_write_rc 2 "$(write_json Write "$gen/plan.md.bak")"
expect_write_rc 2 "$(write_json Write "$gen/issue.json")"
expect_write_rc 2 "$(write_json Write "$gen/plan.txt")"
expect_write_rc 2 "$(write_json Write "$gen/reports/plan.md")"
expect_write_rc 2 "$(write_json Write 'C:\\Users\\r\\.claude\\worktrees\\workflow\\issue-14\\attempts\\verify\\g3\\plan.md')"

# [S22] The same three checkers, called provider-independently: `--command '<cmd>'` and
# `--path '<file>'` synthesise the hook JSON themselves, so a runtime without tool-call hooks can
# enforce the gates of a role (roles.sh gates <role>) with the identical exit codes.
expect_checker_rc() { # <checker> <expected-rc> <flag> <value>
  local rc
  set +e
  bash "$1" "$3" "$4" >/dev/null 2>&1 </dev/null
  rc=$?
  set -e
  [[ "$rc" -eq "$2" ]] || { echo "$(basename "$1") must exit $2 for $3 '$4' (got $rc)" >&2; exit 1; }
}
expect_checker_rc "$rq_hook" 2 --command 'make verify'
expect_checker_rc "$rq_hook" 2 --command 'cd /wt && ./gradlew --console=plain test'
expect_checker_rc "$rq_hook" 0 --command 'bash /plugin/scripts/run-quiet.sh /repo/.claude/worktrees/workflow/issue-9/logs/wp-a/01-test.log ./gradlew test'
expect_checker_rc "$rq_hook" 0 --command 'git -C /wt status --short'
expect_checker_rc "$bi_hook" 2 --command 'git log -p'
expect_checker_rc "$bi_hook" 2 --command 'git show abc123:src/main/java/Foo.java'
expect_checker_rc "$bi_hook" 0 --command 'git diff --stat'
expect_checker_rc "$bi_hook" 0 --command 'git log --oneline -n 20 -- src/'
expect_checker_rc "$pw_hook" 2 --path 'src/x.java'
expect_checker_rc "$pw_hook" 2 --path '.claude/worktrees/workflow/issue-14/reports/plan.md'
expect_checker_rc "$pw_hook" 0 --path '.claude/worktrees/workflow/issue-14/plan.md'
expect_checker_rc "$pw_hook" 0 --path '/c/repo/.claude/worktrees/workflow/issue-14/plan.md'
expect_checker_rc "$pw_hook" 0 --path '.claude/worktrees/workflow/issue-14/plan/steps.md'
expect_checker_rc "$pw_hook" 0 --path 'C:\Users\r\.claude\worktrees\workflow\issue-14\plan\steps.md'
for p in plan/sub/x.md plan/../x.md plan/x.txt reports/plan.md plan.md.bak; do
  expect_checker_rc "$pw_hook" 2 --path ".claude/worktrees/workflow/issue-14/$p"
done
# A command that quotes a double quote or a backslash is escaped, never misparsed into an allow.
expect_checker_rc "$rq_hook" 2 --command 'make verify -Dmsg="a \ b"'
# The checkers refuse an unknown flag with the usage exit code instead of reading stdin.
for checker in "$rq_hook" "$bi_hook" "$pw_hook" "$fg_hook"; do
  set +e
  bash "$checker" --frobnicate x >/dev/null 2>&1 </dev/null
  hook_rc=$?
  set -e
  [[ "$hook_rc" -eq 64 ]] || { echo "$(basename "$checker") must exit 64 for an unknown flag (got $hook_rc)" >&2; exit 1; }
done

# [S35] Full gate authority (ISSUE-062): deny-full-gate.sh (gate id no-full-gate) blocks the
# complete verification gate for issue-implementer and implementation-fixer, delegates included.
# Every case runs with GIT_DIR=/nonexistent so the repository's .claude/settings.json is hidden and
# only the values given here count. Boundary rule: the gate blocks only as a whole command — the
# gate followed by more words of the same command (`make verify-docs`, `npm test -- foo`) is a
# different, focused command and passes.
expect_full_gate_rc() { # <expected-rc> <verify-cmd> <parallel-cmd or ''> <command>
  local rc
  set +e
  if [[ -n "$3" ]]; then
    env -u CLAUDE_ISSUE_VERIFY_PARALLEL_CMD GIT_DIR=/nonexistent CLAUDE_ISSUE_VERIFY_CMD="$2" CLAUDE_ISSUE_VERIFY_PARALLEL_CMD="$3" \
      bash "$fg_hook" --command "$4" >/dev/null 2>&1 </dev/null
  else
    env -u CLAUDE_ISSUE_VERIFY_PARALLEL_CMD GIT_DIR=/nonexistent CLAUDE_ISSUE_VERIFY_CMD="$2" \
      bash "$fg_hook" --command "$4" >/dev/null 2>&1 </dev/null
  fi
  rc=$?
  set -e
  [[ "$rc" -eq "$1" ]] || { echo "deny-full-gate.sh must exit $1 for '$4' (verify '$2', parallel '$3'; got $rc) (ISSUE-062)" >&2; exit 1; }
}
for fg_cmd in 'make verify' 'cd /wt && make  verify' 'bash /p/scripts/run-quiet.sh /l/01.log make verify' \
  'bash -c "$CLAUDE_ISSUE_VERIFY_CMD"' 'bash -c "${CLAUDE_ISSUE_VERIFY_PARALLEL_CMD}"' 'make verify-parallel' 'make verify | tail -5'; do
  expect_full_gate_rc 2 'make verify' 'make verify-parallel' "$fg_cmd"
done
for fg_cmd in 'bash /p/scripts/run-quiet.sh /l/01.log make test-unit' 'git status --short' 'make verify-docs'; do
  expect_full_gate_rc 0 'make verify' 'make verify-parallel' "$fg_cmd"
done
expect_full_gate_rc 2 'npm test' '' 'npm test'
expect_full_gate_rc 0 'npm test' '' 'npm test -- src/foo.test.ts'
repo_gate='for t in plugins/issue-workflow/tests/test-*.sh; do bash "$t" || exit 1; done'
expect_full_gate_rc 2 "$repo_gate" '' "$repo_gate"
expect_full_gate_rc 0 "$repo_gate" '' 'bash plugins/issue-workflow/tests/test-herdr-agent.sh'
# Parallel variant not configured: no error, and its former command is an ordinary command.
expect_full_gate_rc 0 'make verify' '' 'make verify-parallel'
# The hook form, as a delegated subagent's PreToolUse call carries it (agent_id/agent_type).
set +e
fg_out="$(printf '%s' '{"session_id":"s1","agent_id":"a1","agent_type":"codex:codex-rescue","tool_name":"Bash","tool_input":{"command":"make verify"}}' \
  | env -u CLAUDE_ISSUE_VERIFY_PARALLEL_CMD GIT_DIR=/nonexistent CLAUDE_ISSUE_VERIFY_CMD='make verify' bash "$fg_hook" 2>&1)"
fg_rc=$?
set -e
[[ "$fg_rc" -eq 2 && "$fg_out" == "blocked:"* ]] || { echo "deny-full-gate.sh must block the gate for a delegated subagent with one blocked: line (got $fg_rc: $fg_out) (ISSUE-062)" >&2; exit 1; }
# The checker stays jq-free and names no provider or model (S28).
if grep -v '^[[:space:]]*#' "$fg_hook" | grep -w jq >/dev/null; then
  echo "deny-full-gate.sh must not use jq (ISSUE-062)" >&2; exit 1
fi
if grep -Eiq '(^|[^a-z])(haiku|sonnet|opus|gpt-[0-9]|gemini|codex|claude-[0-9])([^a-z]|$)' "$fg_hook"; then
  echo "deny-full-gate.sh must name no provider or model (ISSUE-062)" >&2; exit 1
fi
# The adapters register it for implementer and fixer only; the verifier keeps the complete gate.
for fg_role in issue-implementer implementation-fixer; do
  grep -Fq 'command: bash "${CLAUDE_PLUGIN_ROOT}/scripts/hooks/deny-full-gate.sh"' "$agents/$fg_role.md" \
    || { echo "$agents/$fg_role.md must register the no-full-gate hook via CLAUDE_PLUGIN_ROOT (ISSUE-062)" >&2; exit 1; }
  for needle in 'no-full-gate' 'reason: TEST | path <p> | row <n> | plan-required integration' \
    'the same gate applies to the delegate' 'never by its literal command or `$CLAUDE_ISSUE_VERIFY_CMD`'; do
    grep -Fq -- "$needle" "$roles_dir/$fg_role.md" || { echo "roles/$fg_role.md must carry '$needle' (ISSUE-062)" >&2; exit 1; }
  done
done
if grep -Fq 'deny-full-gate.sh' "$agents/acceptance-verifier.md"; then
  echo "acceptance-verifier must not register the no-full-gate hook: it is the full-gate authority (ISSUE-062)" >&2; exit 1
fi
grep -Fq 'scripts/hooks/deny-full-gate.sh' "$codex_hooks" \
  || { echo "the codex gate hook adapter must install deny-full-gate.sh (ISSUE-062)" >&2; exit 1; }
# One authority: among the three test-running roles exactly one lacks no-full-gate, the verifier.
fg_free=()
for fg_role in issue-implementer implementation-fixer acceptance-verifier; do
  bash "$roles_sh" gates "$fg_role" | tr -d '\r' | grep -Fx 'no-full-gate' >/dev/null || fg_free+=("$fg_role")
done
[[ "${fg_free[*]}" == "acceptance-verifier" ]] \
  || { echo "exactly one role may run the complete gate, acceptance-verifier; without no-full-gate: '${fg_free[*]}' (ISSUE-062)" >&2; exit 1; }

# outline.sh prints declaration-level lines of Java files (signatures with continuation lines,
# fields, nested types) and never bodies, imports, comments or marker annotations.
ol_dir="$(fixture_tmpdir claude-outline-test)"
trap 'rm -rf "$skills_corpus_dir" "$rq_dir" "$ol_dir" || true' EXIT
mkdir -p "$ol_dir/sub"
cat > "$ol_dir/Sample.java" <<'EOF'
package sample;

import java.util.List;

/**
 * Javadoc with a brace { that must not count.
 */
@Component
public final class Sample {

  private final int count;

  @Override
  public Sample(
      int a, int b) {
    this.count = a + b;
  }

  public record Inner(
      String name, int x) {
    public Inner {
      Objects.requireNonNull(name);
    }
  }

  String sql() {
    return """
        select { from t
        """;
  }

  void lambdaMember() {
    Runnable r = () -> { hidden(); };
  }
}
EOF
printf 'package sample.sub;\r\n\r\npublic interface Other {\r\n  void run();\r\n}\r\n' > "$ol_dir/sub/Other.java"
printf 'notes\n' > "$ol_dir/notes.txt"
ol_out="$(cd "$ol_dir" && CLAUDE_PROJECT_DIR="$ol_dir" bash "$ol" "$ol_dir/Sample.java")"
[[ "$ol_out" == *"== Sample.java ($(wc -l < "$ol_dir/Sample.java" | tr -d ' ') lines)"* ]] || { echo "outline must print the project-relative header with the line count" >&2; exit 1; }
for want in '@Component' 'public final class Sample {' 'private final int count;' 'public Sample(' 'int a, int b) {' \
    'public record Inner(' 'String name, int x) {' 'public Inner {' 'String sql() {' 'void lambdaMember() {'; do
  [[ "$ol_out" == *"$want"* ]] || { echo "outline must print '$want'" >&2; exit 1; }
done
for bad in 'this.count' 'import ' '@Override' 'select {' 'Javadoc' 'requireNonNull' 'hidden()' 'package sample'; do
  [[ "$ol_out" != *"$bad"* ]] || { echo "outline must not print '$bad'" >&2; exit 1; }
done
[[ "$(printf '%s\n' "$ol_out" | grep -c '^[0-9]*: ')" -eq 10 ]] || { echo "outline must print exactly the declaration lines" >&2; exit 1; }
ol_out="$(CLAUDE_PROJECT_DIR="$ol_dir" bash "$ol" "$ol_dir")"
[[ "$ol_out" == *"Sample.java"* && "$ol_out" == *"sub/Other.java (5 lines)"* && "$ol_out" == *"void run();"* && "$ol_out" != *"notes.txt"* ]] || { echo "outline must walk directories for source files only" >&2; exit 1; }
[[ "$ol_out" != *$'\r'* ]] || { echo "outline must strip CR" >&2; exit 1; }
[[ "$(bash "$ol" "$ol_dir/notes.txt" | wc -l)" -eq 1 ]] || { echo "outline must print only the header of a non-source file" >&2; exit 1; }
ol_out="$(OUTLINE_MAX_LINES=3 bash "$ol" "$ol_dir")"
[[ "$(printf '%s\n' "$ol_out" | wc -l)" -le 4 && "$ol_out" == *"capped at 3"* ]] || { echo "outline must honour OUTLINE_MAX_LINES" >&2; exit 1; }
# The cap must not make the producer write into a closed pipe: with SIGPIPE ignored (as on CI
# runners) that showed up as `printf: write error: Broken pipe` on stderr.
ol_err="$(bash -c 'trap "" PIPE; OUTLINE_MAX_LINES=3 bash "$1" "$2" 2>&1 >/dev/null' _ "$ol" "$ol_dir")"
[[ -z "$ol_err" ]] || { echo "outline must not print errors when capped with SIGPIPE ignored: $ol_err" >&2; exit 1; }
expect_outline_rc() { # <expected-rc> [args...]
  local rc
  set +e
  bash "$ol" "${@:2}" >/dev/null 2>&1
  rc=$?
  set -e
  [[ "$rc" -eq "$1" ]] || { echo "outline must exit $1 for '${*:2}' (got $rc)" >&2; exit 1; }
}
expect_outline_rc 64
OUTLINE_MAX_LINES=x expect_outline_rc 64 "$ol_dir"
expect_outline_rc 2 "$ol_dir/missing.java"
[[ -z "$(bash "$ol" "$ol_dir/missing.java" 2>/dev/null)" ]] || { echo "outline must print nothing for a missing path" >&2; exit 1; }

# Other stacks: the extension list decides what is source, and the generic filter prints
# declarations of TypeScript and Python files.
cat > "$ol_dir/app.ts" <<'EOF'
import { x } from "./x";
// helper
export interface Config {
  name: string;
}
export class Service {
  private count = 0;
  constructor(private readonly cfg: Config) {}
  public async run(): Promise<void> {
    const local = 1;
    return;
  }
}
export function helper(a: number): number {
  return a + 1;
}
const secret = 42;
EOF
cat > "$ol_dir/mod.py" <<'EOF'
import os
# comment
class Thing:
    def run(self, x):
        y = x + 1
        return y
def helper(a):
    return a
EOF
load_stack npm
ol_out="$(CLAUDE_PROJECT_DIR="$ol_dir" bash "$ol" "$ol_dir")"
[[ "$ol_out" == *"app.ts"* && "$ol_out" != *"== Sample.java"* ]] || { echo "outline must follow CLAUDE_ISSUE_SOURCE_EXT when walking a directory" >&2; exit 1; }
for want in 'export interface Config {' 'export class Service {' 'public async run(): Promise<void> {' 'export function helper(a: number): number {' 'const secret = 42;'; do
  [[ "$ol_out" == *"$want"* ]] || { echo "outline must print '$want' for TypeScript" >&2; exit 1; }
done
for bad in 'import {' '// helper' 'return a + 1' 'const local'; do
  [[ "$ol_out" != *"$bad"* ]] || { echo "outline must not print '$bad' for TypeScript" >&2; exit 1; }
done
load_stack pytest
ol_out="$(CLAUDE_PROJECT_DIR="$ol_dir" bash "$ol" "$ol_dir/mod.py")"
[[ "$ol_out" == *"class Thing:"* && "$ol_out" == *"def run(self, x):"* && "$ol_out" == *"def helper(a):"* ]] || { echo "outline must print Python declarations" >&2; exit 1; }
[[ "$ol_out" != *"import os"* && "$ol_out" != *"# comment"* && "$ol_out" != *"y = x + 1"* ]] || { echo "outline must not print Python bodies" >&2; exit 1; }
expect_hook_rc "$bi_hook" 2 'cat src/mod.py'
expect_hook_rc "$bi_hook" 0 'cat src/Foo.java'
expect_hook_rc "$rq_hook" 2 'python -m pytest tests'
expect_hook_rc "$rq_hook" 0 './gradlew test'
rq_out="$(bash "$rq" "$ol_dir/py.log" bash -c 'echo collecting; echo "FAILED tests/test_a.py::test_x - AssertionError"; exit 1'; echo "rc=$?")"
[[ "$rq_out" == *"FAILED tests/test_a.py"* && "$rq_out" != *"collecting"* ]] || { echo "run-quiet must use the configured signal pattern" >&2; exit 1; }
rm -rf "$ol_dir"
load_stack gradle

grep -Fq "sort_by(.number) | .[0]" $scripts/select-issue.sh

mock_dir="$(fixture_tmpdir claude-workflow-test)"
trap 'rm -rf "$skills_corpus_dir" "$rq_dir" "$ol_dir" "$mock_dir" || true' EXIT

printf '%s\n' '#!/usr/bin/env bash' > "$mock_dir/gh"
printf '%s\n' 'set -euo pipefail' >> "$mock_dir/gh"
printf '%s\n' 'if [[ "$1 $2" == "issue list" ]]; then' >> "$mock_dir/gh"
printf '%s\n' '  printf '\''%s\n'\'' '\''{"number":1,"title":"oldest","state":"OPEN"}'\''' >> "$mock_dir/gh"
printf '%s\n' 'elif [[ "$1 $2 $3" == "issue view 7" ]]; then' >> "$mock_dir/gh"
printf '%s\n' '  printf '\''%s\n'\'' '\''{"number":7,"title":"manual","state":"OPEN"}'\''' >> "$mock_dir/gh"
printf '%s\n' 'elif [[ "$1 $2 $3" == "issue view 8" ]]; then' >> "$mock_dir/gh"
printf '%s\n' '  exit 0' >> "$mock_dir/gh"
printf '%s\n' 'else' >> "$mock_dir/gh"
printf '%s\n' '  echo "unexpected gh invocation: $*" >&2' >> "$mock_dir/gh"
printf '%s\n' '  exit 99' >> "$mock_dir/gh"
printf '%s\n' 'fi' >> "$mock_dir/gh"
chmod +x "$mock_dir/gh"

next_json="$(PATH="$mock_dir:$PATH" CLAUDE_ISSUE_REPO=owner/repo bash $scripts/select-issue.sh next)"
[[ "$next_json" == *'"number":1'* ]]

manual_json="$(PATH="$mock_dir:$PATH" CLAUDE_ISSUE_REPO=owner/repo bash $scripts/select-issue.sh 7)"
[[ "$manual_json" == *'"number":7'* ]]

if PATH="$mock_dir:$PATH" CLAUDE_ISSUE_REPO=owner/repo bash $scripts/select-issue.sh 8 >/dev/null 2>&1; then
  echo "closed issue should be rejected" >&2
  exit 1
fi

if PATH="$mock_dir:$PATH" CLAUDE_ISSUE_REPO=owner/repo bash $scripts/select-issue.sh invalid >/dev/null 2>&1; then
  echo "invalid selector should be rejected" >&2
  exit 1
fi

close_agent=$agents/issue-close.md
if grep -Eq '^tools:.*(Write|Edit)' "$close_agent"; then
  echo "issue-close must not edit files" >&2
  exit 1
fi

close_skill=$skills/close-issue/SKILL.md
grep -Fq '`issue-close`' "$close_skill" || { echo "close-issue skill does not reference issue-close" >&2; exit 1; }

grep -Fq 'gh issue close' $scripts/close-issue.sh
grep -Fq 'startswith(\"issue/' $scripts/close-issue.sh
grep -Fq 'git branch -D' $scripts/close-issue.sh
grep -Fq 'merge --ff-only' $scripts/close-issue.sh

close_mock_dir="$(fixture_tmpdir claude-close-test)"
trap 'rm -rf "$skills_corpus_dir" "$rq_dir" "$ol_dir" "$mock_dir" "$close_mock_dir" || true' EXIT

cat > "$close_mock_dir/gh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
marker_dir="$close_mock_dir"
case "\$1 \$2 \${3:-}" in
  "issue view 5"|"issue view 6"|"issue view 7"|"issue view 8")
    printf 'OPEN\thttps://example/issues/%s\n' "\$3" ;;
  "issue view 9")
    printf 'CLOSED\thttps://example/issues/9\n' ;;
  "issue view 10")
    echo "GraphQL: Could not resolve to an Issue" >&2
    exit 1 ;;
  "issue close "*)
    touch "\$marker_dir/closed-\$3" ;;
  "pr list "*)
    if [[ "\$*" == *'issue/5-'* ]]; then
      printf '50\tMERGED\tmaster\tissue/5-topic\t2026-09-01T00:00:00Z\thttps://example/pr/50\n'
      printf '49\tCLOSED\tmaster\tissue/5-first-try\t\thttps://example/pr/49\n'
    elif [[ "\$*" == *'issue/6-'* ]]; then
      printf '60\tOPEN\tmaster\tissue/6-topic\t\thttps://example/pr/60\n'
    elif [[ "\$*" == *'issue/8-'* ]]; then
      printf '80\tMERGED\tdevelop\tissue/8-topic\t2026-09-03T00:00:00Z\thttps://example/pr/80\n'
    elif [[ "\$*" == *'issue/9-'* ]]; then
      printf '90\tMERGED\tmaster\tissue/9-topic\t2026-09-04T00:00:00Z\thttps://example/pr/90\n'
    fi ;;
  "pr view 51")
    printf '51\tMERGED\tmaster\tissue/5-alt\t2026-09-02T00:00:00Z\thttps://example/pr/51\n' ;;
  "api repos/owner/repo/branches/issue/5-topic "*)
    exit 0 ;;
  "api repos/owner/repo/branches/issue/5-alt "*)
    exit 1 ;;
  "api repos/owner/repo/branches/issue/9-topic "*)
    exit 0 ;;
  "api --method "*)
    [[ "\$3" == "DELETE" ]] || exit 99
    case "\$4" in
      repos/owner/repo/git/refs/heads/issue/5-topic) touch "\$marker_dir/deleted-remote-issue-5-topic" ;;
      repos/owner/repo/git/refs/heads/issue/9-topic) touch "\$marker_dir/deleted-remote-issue-9-topic" ;;
      *) exit 99 ;;
    esac ;;
  *)
    echo "unexpected gh invocation: \$*" >&2
    exit 99 ;;
esac
EOF
chmod +x "$close_mock_dir/gh"

cat > "$close_mock_dir/git" <<EOF
#!/usr/bin/env bash
set -euo pipefail
marker_dir="$close_mock_dir"
case "\$*" in
  "show-ref --verify --quiet refs/heads/issue/5-topic") exit 0 ;;
  "show-ref --verify --quiet refs/heads/"*) exit 1 ;;
  "rev-parse refs/heads/issue/5-topic") echo abc123 ;;
  "rev-parse --verify --quiet refs/remotes/origin/issue/5-topic") echo abc123 ;;
  "rev-parse --abbrev-ref HEAD")
    if [[ -f "\$marker_dir/switched-master" ]]; then echo master; else echo issue/5-topic; fi ;;
  "switch master") touch "\$marker_dir/switched-master" ;;
  "branch -D issue/5-topic") touch "\$marker_dir/deleted-local-issue-5-topic" ;;
  "fetch --prune origin") exit 0 ;;
  "rev-parse --verify --quiet refs/heads/master") cat "\$marker_dir/master-sha" 2>/dev/null || echo old111 ;;
  "rev-parse --verify --quiet refs/remotes/origin/master") echo new222 ;;
  "merge --ff-only origin/master")
    echo new222 > "\$marker_dir/master-sha"
    touch "\$marker_dir/ff-master" ;;
  "fetch origin master:master")
    echo new222 > "\$marker_dir/master-sha"
    touch "\$marker_dir/fetched-master" ;;
  *)
    echo "unexpected git invocation: \$*" >&2
    exit 99 ;;
esac
EOF
chmod +x "$close_mock_dir/git"

run_close() {
  PATH="$close_mock_dir:$PATH" CLAUDE_ISSUE_REPO=owner/repo CLAUDE_ISSUE_BASE_BRANCH=master \
    bash $scripts/close-issue.sh "$@"
}

closed_json="$(run_close 5)"
[[ "$closed_json" == *'"pr":50'* ]] || { echo "issue 5 should close via PR 50" >&2; exit 1; }
[[ "$closed_json" == *'"action":"closed"'* ]]
[[ "$closed_json" == *'"localBranch":"deleted"'* ]]
[[ "$closed_json" == *'"remoteBranch":"deleted"'* ]]
[[ -f "$close_mock_dir/closed-5" ]] || { echo "issue 5 was not closed" >&2; exit 1; }
[[ -f "$close_mock_dir/switched-master" ]] || { echo "should switch to master before deleting current branch" >&2; exit 1; }
[[ -f "$close_mock_dir/deleted-local-issue-5-topic" ]] || { echo "local feature branch not deleted" >&2; exit 1; }
[[ -f "$close_mock_dir/deleted-remote-issue-5-topic" ]] || { echo "remote feature branch not deleted" >&2; exit 1; }
[[ "$closed_json" == *'"localBaseBranch":"updated"'* ]] || { echo "local master should be fast-forwarded" >&2; exit 1; }
[[ -f "$close_mock_dir/ff-master" ]] || { echo "checked-out master must be updated via merge --ff-only" >&2; exit 1; }
[[ ! -f "$close_mock_dir/fetched-master" ]] || { echo "checked-out master must not be updated via fetch refspec" >&2; exit 1; }

rm -f "$close_mock_dir/ff-master"
explicit_json="$(run_close 5 51)"
[[ "$explicit_json" == *'"pr":51'* ]] || { echo "explicit PR 51 should be used" >&2; exit 1; }
[[ "$explicit_json" == *'"localBranch":"absent"'* ]]
[[ "$explicit_json" == *'"remoteBranch":"absent"'* ]]
[[ "$explicit_json" == *'"localBaseBranch":"up-to-date"'* ]] || { echo "synced local master should be reported up-to-date" >&2; exit 1; }
[[ ! -f "$close_mock_dir/ff-master" ]] || { echo "up-to-date master must not be merged again" >&2; exit 1; }

if run_close 6 >/dev/null 2>&1; then
  echo "open PR must not close issue 6" >&2
  exit 1
fi
[[ ! -f "$close_mock_dir/closed-6" ]]

if run_close 7 >/dev/null 2>&1; then
  echo "issue without PR must not be closed" >&2
  exit 1
fi
[[ ! -f "$close_mock_dir/closed-7" ]]

if run_close 8 >/dev/null 2>&1; then
  echo "PR merged into a non-default branch must not close issue 8" >&2
  exit 1
fi
[[ ! -f "$close_mock_dir/closed-8" ]]

# Simulate another branch checked out with a stale local master.
rm -f "$close_mock_dir/switched-master" "$close_mock_dir/master-sha"
cleanup_json="$(run_close 9)"
[[ "$cleanup_json" == *'"action":"branch-cleanup"'* ]] || { echo "already-closed issue 9 should only clean up its branch" >&2; exit 1; }
[[ "$cleanup_json" == *'"remoteBranch":"deleted"'* ]]
[[ "$cleanup_json" == *'"localBaseBranch":"updated"'* ]] || { echo "stale local master should be fast-forwarded" >&2; exit 1; }
[[ -f "$close_mock_dir/fetched-master" ]] || { echo "non-checked-out master must be updated via fetch refspec" >&2; exit 1; }
[[ -f "$close_mock_dir/deleted-remote-issue-9-topic" ]] || { echo "branch of already-closed issue 9 not deleted" >&2; exit 1; }
[[ ! -f "$close_mock_dir/closed-9" ]] || { echo "already-closed issue 9 must not be closed again" >&2; exit 1; }

if run_close 10 >/dev/null 2>&1; then
  echo "missing issue should be rejected" >&2
  exit 1
fi

if run_close invalid >/dev/null 2>&1; then
  echo "invalid issue number should be rejected" >&2
  exit 1
fi

# [S33] ISSUE-032: atomic-pr.sh gate/merge behaviour with a gh mock. An empty or missing
# statusCheckRollup must fail the gate (exit 7) and must never reach `gh pr merge`.
gate_mock_dir="$(fixture_tmpdir claude-gate-test)"
trap 'rm -rf "$skills_corpus_dir" "$rq_dir" "$ol_dir" "$mock_dir" "$close_mock_dir" "$gate_mock_dir" || true' EXIT

# Fixed local HEAD of the mock git; every fixture's PR head equals it.
gate_sha=1111111111111111111111111111111111111111
# gate_fixture <n> <rollup-json-or-empty>: writes pr-<n>.json; an empty rollup argument omits the key.
gate_fixture() {
  local rollup=""
  [[ -n "$2" ]] && rollup=",\"statusCheckRollup\":$2"
  printf '{"number":%s,"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefName":"issue/74-gate","baseRefName":"master","headRefOid":"%s","url":"https://example/pr/%s","reviews":[]%s}\n' \
    "$1" "$gate_sha" "$1" "$rollup" >"$gate_mock_dir/pr-$1.json"
}
gate_fixture 1 '[]'
gate_fixture 2 '[{"name":"ci","status":"IN_PROGRESS","conclusion":""}]'
gate_fixture 3 '[{"name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]'
gate_fixture 4 '[{"name":"ci","status":"COMPLETED","conclusion":"SUCCESS"},{"name":"lint","status":"COMPLETED","conclusion":"SKIPPED"}]'
gate_fixture 5 ''
gate_fixture 6 'null'

cat > "$gate_mock_dir/gh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
marker_dir="$gate_mock_dir"
case "\$1 \$2" in
  "pr view")
    if [[ "\$*" == *--jq* ]]; then
      printf '{"merged":true,"pr":%s,"url":"https://example/pr/%s"}\n' "\$3" "\$3"
    elif [[ -f "\$marker_dir/merged-\$3" ]]; then
      # After `pr merge` the PR reads as merged (atomic-pr.sh merge confirms via mergedAt).
      jq -c '. + {state:"MERGED",mergedAt:"2026-01-01T00:00:00Z",mergeCommit:{oid:"2222222222222222222222222222222222222222"}}' "\$marker_dir/pr-\$3.json"
    else
      cat "\$marker_dir/pr-\$3.json"
    fi ;;
  "repo view")
    touch "\$marker_dir/repo-view"
    printf '{"mergeCommitAllowed":true,"squashMergeAllowed":false,"rebaseMergeAllowed":false}\n' ;;
  "pr merge")
    printf '%s\n' "\$*" >"\$marker_dir/merged-\$3" ;;
  *)
    echo "unexpected gh invocation: \$*" >&2
    exit 99 ;;
esac
EOF
chmod +x "$gate_mock_dir/gh"

cat > "$gate_mock_dir/git" <<EOF
#!/usr/bin/env bash
set -euo pipefail
case "\$*" in
  "rev-parse --show-toplevel") echo "$gate_mock_dir" ;;
  "rev-parse HEAD") echo "$gate_sha" ;;
  "branch --show-current") echo issue/74-gate ;;
  *)
    echo "unexpected git invocation: \$*" >&2
    exit 99 ;;
esac
EOF
chmod +x "$gate_mock_dir/git"

# The ISSUE-032 cases run without a configured CI check: the three CI keys are unset (a session
# exporting .claude/settings.json must not leak them in) and the mock root has no settings file.
[[ ! -e "$gate_mock_dir/.claude/settings.json" ]] || { echo "the gate mock root must not carry .claude/settings.json" >&2; exit 1; }
run_atomic() {
  env -u CLAUDE_ISSUE_CI_CHECK -u CLAUDE_ISSUE_CI_TIMEOUT_SECONDS -u CLAUDE_ISSUE_CI_POLL_SECONDS \
    PATH="$gate_mock_dir:$PATH" CLAUDE_ISSUE_REPO=owner/repo CLAUDE_ISSUE_BASE_BRANCH=master \
    bash "$scripts/atomic-pr.sh" "$@"
}

for gate_pr in 1 5 6; do
  gate_out="$(run_atomic gate 74 "$gate_pr" 2>/dev/null)" && gate_rc=0 || gate_rc=$?
  [[ "$gate_rc" -eq 7 ]] || { echo "gate on PR $gate_pr without checks must exit 7, got $gate_rc (S33, ISSUE-032)" >&2; exit 1; }
  [[ "$gate_out" == *'"checks":[]'* ]] || { echo "gate on PR $gate_pr must report \"checks\":[] (S33, ISSUE-032)" >&2; exit 1; }
done
for gate_pr in 2 3; do
  gate_out="$(run_atomic gate 74 "$gate_pr" 2>/dev/null)" && gate_rc=0 || gate_rc=$?
  [[ "$gate_rc" -eq 7 ]] || { echo "gate on PR $gate_pr with a pending/failed check must exit 7, got $gate_rc (S33, ISSUE-032)" >&2; exit 1; }
done
gate_out="$(run_atomic gate 74 4)" && gate_rc=0 || gate_rc=$?
[[ "$gate_rc" -eq 0 && "$gate_out" == *'"ready":true'* ]] \
  || { echo "gate on PR 4 with passing checks must exit 0 with ready:true, got $gate_rc (S33, ISSUE-032)" >&2; exit 1; }

gate_out="$(run_atomic merge 74 1 2>/dev/null)" && gate_rc=0 || gate_rc=$?
[[ "$gate_rc" -ne 0 ]] || { echo "merge on PR 1 without checks must fail (S33, ISSUE-032)" >&2; exit 1; }
[[ ! -f "$gate_mock_dir/merged-1" && ! -f "$gate_mock_dir/repo-view" ]] \
  || { echo "merge on PR 1 without checks must not reach gh repo view / gh pr merge (S33, ISSUE-032)" >&2; exit 1; }
# Control: the mock records a merge, so the negative above is not vacuous.
gate_out="$(run_atomic merge 74 4)" && gate_rc=0 || gate_rc=$?
[[ "$gate_rc" -eq 0 && -f "$gate_mock_dir/merged-4" && "$gate_out" == *'"merged":true'* ]] \
  || { echo "merge on PR 4 with passing checks must merge, got $gate_rc (S33, ISSUE-032)" >&2; exit 1; }
# ISSUE-036: the merge is pinned to the gated head.
grep -Fq -- "--match-head-commit $gate_sha" "$gate_mock_dir/merged-4" \
  || { echo "merge on PR 4 must pass --match-head-commit $gate_sha (S33, ISSUE-036)" >&2; exit 1; }

# [S33] ISSUE-036: atomic-pr.sh wait-ci / gate / merge with a configured CI check against a gh mock.
# wait-ci snapshots come from sequenced fixtures ci-<pr>-<n>.json (n = poll number, the last fixture
# repeats), counted in count-<pr>; every gh call is logged in gh-calls, `pr merge` stores its
# arguments in merged-<pr>, `repo view` leaves repo-view. Polls are 1 s, deadlines 2-5 s, on the
# clock shim tests/fakes/clock/sleep (returns at once, logs each interval to FAKE_SLEEP_LOG), so
# wait-ci is bounded by its virtual clock; one case marked `# REAL TIMING:` keeps the real sleep.
ci_mock_dir="$(fixture_tmpdir claude-ci-test)"
trap 'rm -rf "$skills_corpus_dir" "$rq_dir" "$ol_dir" "$mock_dir" "$close_mock_dir" "$gate_mock_dir" "$ci_mock_dir" || true' EXIT
printf '*\n!.gitignore\n.claude/worktrees/\n' >"$ci_mock_dir/.gitignore"
git -c init.defaultBranch=issue/79-ci -C "$ci_mock_dir" init -q
git -C "$ci_mock_dir" config user.email test@example.com
git -C "$ci_mock_dir" config user.name test
git -C "$ci_mock_dir" config core.autocrlf false
git -C "$ci_mock_dir" config commit.gpgsign false
git -C "$ci_mock_dir" add .gitignore
git -C "$ci_mock_dir" commit -q -m 'CI fixture base'
ci_other_sha="$(git -C "$ci_mock_dir" rev-parse HEAD)"
git -C "$ci_mock_dir" commit -q --allow-empty -m 'CI fixture head'
ci_sha="$(git -C "$ci_mock_dir" rev-parse HEAD)"
ci_ok='{"name":"required","status":"COMPLETED","conclusion":"SUCCESS"}'
ci_pending='{"name":"required","status":"IN_PROGRESS","conclusion":""}'
ci_green_other='{"name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}'
# ci_snap <pr> <poll> <head> <rollup-json>: the wait-ci snapshot of that poll.
ci_snap() {
  printf '{"headRefOid":"%s","statusCheckRollup":%s}\n' "$3" "$4" >"$ci_mock_dir/ci-$1-$2.json"
}
# ci_gate_fixture <pr> <head> <rollup-json>: the full gate snapshot.
ci_gate_fixture() {
  printf '{"number":%s,"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefName":"issue/79-ci","baseRefName":"master","headRefOid":"%s","url":"https://example/pr/%s","reviews":[],"statusCheckRollup":%s}\n' \
    "$1" "$2" "$1" "$3" >"$ci_mock_dir/pr-$1.json"
}

cat > "$ci_mock_dir/gh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
d="$ci_mock_dir"
printf '%s\n' "\$*" >>"\$d/gh-calls"
case "\$1 \$2" in
  "pr view")
    if [[ "\$*" == *"--json headRefOid,statusCheckRollup" ]]; then
      [[ -z "\${CI_GH_VIEW_DELAY_SECONDS:-}" ]] || command -p sleep "\$CI_GH_VIEW_DELAY_SECONDS"
      n=\$(( \$(cat "\$d/count-\$3" 2>/dev/null || echo 0) + 1 ))
      echo "\$n" >"\$d/count-\$3"
      k=\$n
      while [[ \$k -gt 1 && ! -f "\$d/ci-\$3-\$k.json" ]]; do k=\$((k - 1)); done
      cat "\$d/ci-\$3-\$k.json"
    elif [[ "\$*" == *--jq* ]]; then
      printf '{"merged":true,"pr":%s,"url":"https://example/pr/%s"}\n' "\$3" "\$3"
    elif [[ -f "\$d/merged-\$3" ]]; then
      # After `pr merge` the PR reads as merged (atomic-pr.sh merge confirms via mergedAt).
      jq -c '. + {state:"MERGED",mergedAt:"2026-01-01T00:00:00Z",mergeCommit:{oid:"2222222222222222222222222222222222222222"}}' "\$d/pr-\$3.json"
    else
      cat "\$d/pr-\$3.json"
    fi ;;
  "repo view")
    touch "\$d/repo-view"
    printf '{"mergeCommitAllowed":true,"squashMergeAllowed":false,"rebaseMergeAllowed":false}\n' ;;
  "pr merge")
    printf '%s\n' "\$*" >"\$d/merged-\$3" ;;
  "api repos/owner/repo/actions/workflows/ci.yml")
    [[ -f "\$d/wf-state" ]] || exit 1
    cat "\$d/wf-state" ;;
  "api repos/owner/repo/check-runs/"*)
    id="\${2#repos/owner/repo/check-runs/}"
    id="\${id%/annotations}"
    [[ "\$2" == "repos/owner/repo/check-runs/\$id/annotations" && -f "\$d/ann-\$id.json" ]] || exit 1
    cat "\$d/ann-\$id.json" ;;
  *)
    echo "unexpected gh invocation: \$*" >&2
    exit 99 ;;
esac
EOF
chmod +x "$ci_mock_dir/gh"

[[ ! -e "$ci_mock_dir/.claude/settings.json" ]] || { echo "the CI mock root must not carry .claude/settings.json" >&2; exit 1; }

# ci_env <VAR=value...> <command...>: runs with all CI keys unset unless set explicitly.
# The clock shim is on PATH only for this call (never globally) and logs to $ci_sleep_log;
# ci_real_clock=1 leaves it off so the real `sleep` runs.
ci_sleep_log="$ci_mock_dir/sleeps-none"
ci_real_clock=0
ci_env() {
  local ci_clock="$plugin_root/tests/fakes/clock:"
  [[ "$ci_real_clock" == 1 ]] && ci_clock=""
  (cd "$ci_mock_dir" && env -u CLAUDE_ISSUE_CI_CHECK -u CLAUDE_ISSUE_CI_WORKFLOW -u CLAUDE_ISSUE_CI_TIMEOUT_SECONDS -u CLAUDE_ISSUE_CI_POLL_SECONDS -u CLAUDE_ISSUE_CI_CLOCK \
    PATH="$ci_clock$ci_mock_dir:$PATH" FAKE_SLEEP_LOG="$ci_sleep_log" \
    CLAUDE_ISSUE_REPO=owner/repo CLAUDE_ISSUE_BASE_BRANCH=master "$@")
}
# ci_case <pr>: a fresh sleep log for the next case; ci_sleeps / ci_sleep_args read it back.
ci_case() { ci_sleep_log="$ci_mock_dir/sleeps-$1"; rm -f "$ci_sleep_log"; }
ci_sleeps() { if [[ -f "$ci_sleep_log" ]]; then grep -c . "$ci_sleep_log" || true; else echo 0; fi; }
ci_sleep_args() { if [[ -f "$ci_sleep_log" ]]; then tr '\n' ' ' <"$ci_sleep_log"; fi; }
# ci_wait <pr> <expected-head> [timeout-seconds]: wait-ci with check `required`, 1 s polls.
ci_wait() {
  local ci_clock_mode=virtual
  [[ "$ci_real_clock" == 1 ]] && ci_clock_mode=wall
  ci_env CLAUDE_ISSUE_CI_CHECK=required CLAUDE_ISSUE_CI_POLL_SECONDS=1 CLAUDE_ISSUE_CI_TIMEOUT_SECONDS="${3:-5}" CLAUDE_ISSUE_CI_CLOCK="$ci_clock_mode" \
    bash "$scripts/atomic-pr.sh" wait-ci 79 "$1" "$2"
}
ci_keyed() { ci_env CLAUDE_ISSUE_CI_CHECK=required bash "$scripts/atomic-pr.sh" "$@"; }
ci_polls() { cat "$ci_mock_dir/count-$1" 2>/dev/null || echo 0; }
# ci_only_pr_view: wait-ci is read-only, so every logged gh call is a `pr view`.
ci_only_pr_view() {
  ! grep -v '^pr view ' "$ci_mock_dir/gh-calls" 2>/dev/null | grep . >/dev/null \
    && [[ ! -e "$ci_mock_dir/repo-view" ]] && ! compgen -G "$ci_mock_dir/merged-*" >/dev/null
}

# (a) missing -> missing -> success: exit 0 after at least 3 polls and exactly 2 sleeps of 1 s.
ci_case 10
ci_snap 10 1 "$ci_sha" "[$ci_green_other]"
ci_snap 10 2 "$ci_sha" "[$ci_green_other]"
ci_snap 10 3 "$ci_sha" "[$ci_green_other,$ci_ok]"
ci_out="$(ci_wait 10 "$ci_sha")" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 0 && "$ci_out" == *'"result":"success"'* && "$(ci_polls 10)" -ge 3 ]] \
  || { echo "wait-ci missing->success must exit 0 after >=3 polls, got $ci_rc after $(ci_polls 10) (S33, ISSUE-036)" >&2; exit 1; }
[[ "$(ci_sleeps)" -eq 2 && "$(ci_sleep_args)" == '1 1 ' ]] \
  || { echo "wait-ci missing->success must sleep exactly twice for 1 s, got '$(ci_sleep_args)' (issue #119)" >&2; exit 1; }
# (b) pending -> success.
ci_case 11
ci_snap 11 1 "$ci_sha" "[$ci_pending]"
ci_snap 11 2 "$ci_sha" "[$ci_ok]"
ci_out="$(ci_wait 11 "$ci_sha")" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 0 && "$ci_out" == *'"result":"success"'* && "$(ci_polls 11)" -ge 2 ]] \
  || { echo "wait-ci pending->success must exit 0, got $ci_rc (S33, ISSUE-036)" >&2; exit 1; }
# REAL TIMING: (b) once more without the clock shim, so the wall-clock path of wait-ci
# (elapsed = max(SECONDS - start, slept)) stays covered by one real 1 s `sleep`.
ci_case 24
ci_snap 24 1 "$ci_sha" "[$ci_pending]"
ci_snap 24 2 "$ci_sha" "[$ci_ok]"
ci_out="$(ci_real_clock=1; ci_wait 24 "$ci_sha")" && ci_rc=0 || ci_rc=$?
ci_elapsed="$(jq -r '.elapsedSeconds' <<<"$ci_out" 2>/dev/null || echo -1)"
[[ "$ci_rc" -eq 0 && "$ci_out" == *'"result":"success"'* && "$(ci_polls 24)" -eq 2 && "$ci_out" == *'"polls":2'* \
   && "$ci_elapsed" =~ ^[0-9]+$ && "$ci_elapsed" -ge 1 && "$(ci_sleeps)" -eq 0 ]] \
  || { echo "wait-ci pending->success on the real clock must exit 0 after 2 polls with elapsedSeconds >= 1 and no shim sleep, got $ci_rc after $(ci_polls 24), elapsed '$ci_elapsed' (issue #119)" >&2; exit 1; }
# (c) a failed, cancelled, timed-out or action-required check stops with a diagnosis.
ci_pr=12
ci_case 12
for ci_conclusion in FAILURE CANCELLED TIMED_OUT ACTION_REQUIRED; do
  ci_snap "$ci_pr" 1 "$ci_sha" "[$ci_green_other,{\"name\":\"required\",\"status\":\"COMPLETED\",\"conclusion\":\"$ci_conclusion\"}]"
  ci_out="$(ci_wait "$ci_pr" "$ci_sha" 2>/dev/null)" && ci_rc=0 || ci_rc=$?
  [[ "$ci_rc" -eq 7 && "$ci_out" == *'"result":"failure"'* && "$ci_out" == *"\"conclusion\":\"$ci_conclusion\""* ]] \
    || { echo "wait-ci with conclusion $ci_conclusion must exit 7 with result failure and the check entry, got $ci_rc (S33, ISSUE-036)" >&2; exit 1; }
  ci_pr=$((ci_pr + 1))
done
# (d) the PR head changes during the wait; (d2) the head differs already at the start (no sleep).
ci_case 20
ci_snap 20 1 "$ci_sha" "[$ci_pending]"
ci_snap 20 2 "$ci_other_sha" "[$ci_pending]"
ci_out="$(ci_wait 20 "$ci_sha" 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && "$ci_out" == *'"result":"head_changed"'* ]] \
  || { echo "wait-ci with a head change must exit 7 head_changed, got $ci_rc (S33, ISSUE-036)" >&2; exit 1; }
ci_case 21
ci_snap 21 1 "$ci_other_sha" "[$ci_ok]"
ci_out="$(ci_wait 21 "$ci_sha" 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && "$ci_out" == *'"result":"head_mismatch"'* && "$(ci_polls 21)" -eq 1 && "$ci_out" == *'"polls":1'* ]] \
  || { echo "wait-ci with a head mismatch at the start must exit 7 head_mismatch after one poll, got $ci_rc (S33, ISSUE-036)" >&2; exit 1; }
[[ "$(ci_sleeps)" -eq 0 ]] || { echo "wait-ci with a head mismatch at the start must not sleep, got '$(ci_sleep_args)' (issue #119)" >&2; exit 1; }
# (e) always pending: deterministic timeout, bounded polls (no busy loop), read-only.
rm -f "$ci_mock_dir/gh-calls"
ci_case 22
ci_snap 22 1 "$ci_sha" "[$ci_pending]"
ci_out="$(ci_wait 22 "$ci_sha" 2 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && "$ci_out" == *'"result":"timeout"'* && "$(ci_polls 22)" -ge 2 && "$(ci_polls 22)" -le 4 ]] \
  || { echo "wait-ci always pending must exit 7 timeout within 2-4 polls, got $ci_rc after $(ci_polls 22) (S33, ISSUE-036)" >&2; exit 1; }
# On the virtual clock the bound is exact: timeout 2 s, poll 1 s -> 3 polls, 2 sleeps of 1 s.
[[ "$(ci_polls 22)" -eq 3 && "$ci_out" == *'"polls":3'* && "$(ci_sleeps)" -eq 2 && "$(ci_sleep_args)" == '1 1 ' ]] \
  || { echo "wait-ci always pending must time out after exactly 3 polls and 2 sleeps of 1 s, got $(ci_polls 22) polls, sleeps '$(ci_sleep_args)' (issue #119)" >&2; exit 1; }
ci_only_pr_view || { echo "wait-ci must only call gh pr view (no merge, no repo view) (S33, ISSUE-036)" >&2; exit 1; }
# Real GitHub latency must not advance the virtual clock when fake sleep returns immediately.
ci_case 25
ci_snap 25 1 "$ci_sha" "[$ci_pending]"
ci_out="$(CI_GH_VIEW_DELAY_SECONDS=1.1 ci_wait 25 "$ci_sha" 2 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && "$ci_out" == *'"result":"timeout"'* && "$(ci_polls 25)" -eq 3 \
   && "$ci_out" == *'"polls":3'* && "$(ci_sleeps)" -eq 2 && "$(ci_sleep_args)" == '1 1 ' ]] \
  || { echo "wait-ci virtual clock with slow gh must time out after exactly 3 polls and 2 sleeps of 1 s, got $ci_rc after $(ci_polls 25), sleeps '$(ci_sleep_args)'" >&2; exit 1; }
# (f) another check is green but `required` is missing: no PASS from wait-ci or the gate.
ci_case 23
ci_snap 23 1 "$ci_sha" "[$ci_green_other]"
ci_out="$(ci_wait 23 "$ci_sha" 2 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && "$ci_out" == *'"result":"timeout"'* && "$ci_out" == *'"state":"missing"'* ]] \
  || { echo "wait-ci with only another green check must exit 7 timeout, got $ci_rc (S33, ISSUE-036)" >&2; exit 1; }
ci_gate_fixture 23 "$ci_sha" "[$ci_green_other]"
ci_out="$(ci_keyed gate 79 23 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && "$ci_out" == *'"ciState":"missing"'* ]] \
  || { echo "gate with only another green check must exit 7 ciState missing, got $ci_rc (S33, ISSUE-036)" >&2; exit 1; }
# (g) key unset: not_configured, exit 3, zero gh calls.
rm -f "$ci_mock_dir/gh-calls"
ci_out="$(ci_env bash "$scripts/atomic-pr.sh" wait-ci 79 10 "$ci_sha")" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 3 && "$ci_out" == '{"result":"not_configured","ciCheck":null}' && ! -s "$ci_mock_dir/gh-calls" ]] \
  || { echo "wait-ci without CLAUDE_ISSUE_CI_CHECK must exit 3 not_configured without gh calls, got $ci_rc (S33, ISSUE-036)" >&2; exit 1; }
# Issue #189: only annotations proving every failed job was refused make CI unavailable.
ci_refused='[{"message":"Job was not started because the spending limit was reached"}]'
printf '%s\n' "$ci_refused" >"$ci_mock_dir/ann-501.json"
printf '%s\n' '[{"message":"Job was not started because payments have failed"}]' >"$ci_mock_dir/ann-502.json"
ci_failed_501='{"__typename":"CheckRun","name":"required","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://github.com/owner/repo/actions/runs/50/job/501"}'
ci_failed_502='{"__typename":"CheckRun","name":"required","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://github.com/owner/repo/actions/runs/50/job/502"}'
ci_failed_real='{"__typename":"CheckRun","name":"required","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://github.com/owner/repo/actions/runs/50/job/503"}'
printf '%s\n' '[{"message":"Tests failed"}]' >"$ci_mock_dir/ann-503.json"
ci_snap 34 1 "$ci_sha" "[$ci_failed_501,$ci_failed_502]"
ci_out="$(ci_wait 34 "$ci_sha" 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 5 && "$ci_out" == *'"result":"ci_unavailable"'* && "$ci_out" == *'"cause":"billing_refused"'* ]] \
  || { echo "wait-ci with only refused failed jobs must exit 5 billing_refused, got $ci_rc '$ci_out' (issue #189)" >&2; exit 1; }
ci_snap 35 1 "$ci_sha" "[$ci_failed_501,$ci_failed_real]"
ci_out="$(ci_wait 35 "$ci_sha" 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && "$ci_out" == *'"result":"failure"'* ]] \
  || { echo "wait-ci with a genuine failed job must exit 7 failure, got $ci_rc '$ci_out' (issue #189)" >&2; exit 1; }
ci_snap 36 1 "$ci_sha" '[{"__typename":"CheckRun","name":"required","status":"COMPLETED","conclusion":"FAILURE"}]'
ci_out="$(ci_wait 36 "$ci_sha" 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && "$ci_out" == *'"result":"failure"'* ]] \
  || { echo "wait-ci without a check-run detailsUrl must exit 7 failure, got $ci_rc '$ci_out' (issue #189)" >&2; exit 1; }
ci_snap 37 1 "$ci_sha" '[{"__typename":"CheckRun","name":"required","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://github.com/owner/repo/actions/runs/50/job/504"}]'
ci_out="$(ci_wait 37 "$ci_sha" 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && "$ci_out" == *'"result":"failure"'* ]] \
  || { echo "wait-ci with an annotation gh error must exit 7 failure, got $ci_rc '$ci_out' (issue #189)" >&2; exit 1; }
ci_snap 38 1 "$ci_sha" '[{"__typename":"StatusContext","context":"required","state":"FAILURE"}]'
ci_out="$(ci_wait 38 "$ci_sha" 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && "$ci_out" == *'"result":"failure"'* ]] \
  || { echo "wait-ci with a failed StatusContext must exit 7 failure, got $ci_rc '$ci_out' (issue #189)" >&2; exit 1; }
printf '%s\n' disabled_manually >"$ci_mock_dir/wf-state"
rm -f "$ci_mock_dir/gh-calls"
ci_out="$(ci_env CLAUDE_ISSUE_CI_CHECK=required CLAUDE_ISSUE_CI_WORKFLOW=ci.yml bash "$scripts/atomic-pr.sh" wait-ci 79 39 "$ci_sha" 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 5 && "$ci_out" == *'"result":"ci_unavailable"'* && "$ci_out" == *'"cause":"workflow_disabled"'* ]] \
  && ! grep -q '^pr view ' "$ci_mock_dir/gh-calls" \
  || { echo "wait-ci with a disabled workflow must exit 5 before pr view, got $ci_rc '$ci_out' (issue #189)" >&2; exit 1; }
rm -f "$ci_mock_dir/wf-state"
# (h) invalid timeout or poll interval: usage exit 64.
for ci_bad in 0 abc; do
  ci_env CLAUDE_ISSUE_CI_CHECK=required CLAUDE_ISSUE_CI_TIMEOUT_SECONDS="$ci_bad" \
    bash "$scripts/atomic-pr.sh" wait-ci 79 10 "$ci_sha" >/dev/null 2>&1 && ci_rc=0 || ci_rc=$?
  [[ "$ci_rc" -eq 64 ]] || { echo "wait-ci with timeout '$ci_bad' must exit 64, got $ci_rc (S33, ISSUE-036)" >&2; exit 1; }
  ci_env CLAUDE_ISSUE_CI_CHECK=required CLAUDE_ISSUE_CI_POLL_SECONDS="$ci_bad" \
    bash "$scripts/atomic-pr.sh" wait-ci 79 10 "$ci_sha" >/dev/null 2>&1 && ci_rc=0 || ci_rc=$?
  [[ "$ci_rc" -eq 64 ]] || { echo "wait-ci with poll '$ci_bad' must exit 64, got $ci_rc (S33, ISSUE-036)" >&2; exit 1; }
done
# An unknown clock mode is a usage error.
ci_env CLAUDE_ISSUE_CI_CHECK=required CLAUDE_ISSUE_CI_CLOCK=invalid \
  bash "$scripts/atomic-pr.sh" wait-ci 79 10 "$ci_sha" >/dev/null 2>&1 && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 64 ]] || { echo "wait-ci with invalid clock must exit 64, got $ci_rc" >&2; exit 1; }
# (i) gate with the key: named success on the local HEAD passes; another head or SKIPPED fails.
ci_gate_fixture 30 "$ci_sha" "[$ci_ok,$ci_green_other]"
ci_out="$(ci_keyed gate 79 30)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 0 && "$ci_out" == *'"ready":true'* && "$ci_out" == *"\"head\":\"$ci_sha\""* ]] \
  || { echo "gate with the named check green on the local HEAD must exit 0, got $ci_rc (S33, ISSUE-036)" >&2; exit 1; }
ci_gate_fixture 31 "$ci_other_sha" "[$ci_ok]"
ci_out="$(ci_keyed gate 79 31 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && "$ci_out" == *"\"expectedHead\":\"$ci_sha\""* ]] \
  || { echo "gate with a PR head other than the local HEAD must exit 7, got $ci_rc (S33, ISSUE-036)" >&2; exit 1; }
ci_gate_fixture 32 "$ci_sha" '[{"name":"required","status":"COMPLETED","conclusion":"SKIPPED"}]'
ci_out="$(ci_keyed gate 79 32 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && "$ci_out" == *'"ciState":"failure"'* ]] \
  || { echo "gate with the named check SKIPPED must exit 7, got $ci_rc (S33, ISSUE-036)" >&2; exit 1; }
# (j) merge with the key cannot bypass the wait: pending or head drift never reaches repo view / pr merge.
ci_gate_fixture 33 "$ci_sha" "[$ci_pending]"
rm -f "$ci_mock_dir/repo-view"
for ci_pr in 33 31; do
  ci_keyed merge 79 "$ci_pr" >/dev/null 2>&1 && ci_rc=0 || ci_rc=$?
  [[ "$ci_rc" -ne 0 && ! -e "$ci_mock_dir/merged-$ci_pr" && ! -e "$ci_mock_dir/repo-view" ]] \
    || { echo "merge on PR $ci_pr (pending or head drift) must fail before repo view / pr merge, got $ci_rc (S33, ISSUE-036)" >&2; exit 1; }
done
ci_out="$(ci_keyed merge 79 30)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 0 && "$ci_out" == *'"merged":true'* ]] \
  && grep -Fq -- "--match-head-commit $ci_sha" "$ci_mock_dir/merged-30" \
  || { echo "merge on PR 30 must pass --match-head-commit $ci_sha, got $ci_rc (S33, ISSUE-036)" >&2; exit 1; }
# Issue #80: full_gate_mode selects the full-gate mode from CLAUDE_ISSUE_CI_CHECK only: `local`
# without the key (environment unset, no settings file), `ci` with it (environment or settings).
fg_mode() { (cd "$ci_mock_dir" && ci_env "$@" bash -c "source '$scripts/config.sh' && full_gate_mode"); }
[[ "$(fg_mode)" == local ]] || { echo "full_gate_mode without CLAUDE_ISSUE_CI_CHECK must print local (issue #80)" >&2; exit 1; }
[[ "$(fg_mode CLAUDE_ISSUE_CI_CHECK=)" == local ]] || { echo "full_gate_mode with an empty CLAUDE_ISSUE_CI_CHECK must print local (issue #80)" >&2; exit 1; }
[[ "$(fg_mode CLAUDE_ISSUE_CI_CHECK=required)" == ci ]] || { echo "full_gate_mode with CLAUDE_ISSUE_CI_CHECK must print ci (issue #80)" >&2; exit 1; }
mkdir -p "$ci_mock_dir/.claude"
printf '{"env":{"CLAUDE_ISSUE_CI_CHECK":"required"}}\n' >"$ci_mock_dir/.claude/settings.json"
[[ "$(fg_mode)" == ci ]] || { echo "full_gate_mode must read CLAUDE_ISSUE_CI_CHECK from the settings file (issue #80)" >&2; exit 1; }
rm -f "$ci_mock_dir/.claude/settings.json"
# Issue #189: the workflow state changes full-gate mode only when the check is configured.
printf '%s\n' disabled_manually >"$ci_mock_dir/wf-state"
[[ "$(fg_mode CLAUDE_ISSUE_CI_CHECK=required CLAUDE_ISSUE_CI_WORKFLOW=ci.yml)" == local ]] \
  || { echo "full_gate_mode with a disabled workflow must print local (issue #189)" >&2; exit 1; }
printf '%s\n' active >"$ci_mock_dir/wf-state"
[[ "$(fg_mode CLAUDE_ISSUE_CI_CHECK=required CLAUDE_ISSUE_CI_WORKFLOW=ci.yml)" == ci ]] \
  || { echo "full_gate_mode with an active workflow must print ci (issue #189)" >&2; exit 1; }
# ISSUE-146 / ISSUE-167: repository settings keep the CI check and workflow configured, but the
# active branch policy makes issue PRs use the local gate. Without the policy keys, CI remains the
# authoritative full gate when the workflow is active.
repo_settings="$plugin_root/../../.claude/settings.json"
[[ "$(jq -r '.env.CLAUDE_ISSUE_CI_CHECK // empty' "$repo_settings" | tr -d '\r')" == required \
  && "$(jq -r '.env.CLAUDE_ISSUE_CI_WORKFLOW // empty' "$repo_settings" | tr -d '\r')" == ci.yml ]] \
  || { echo "the repository settings must set CLAUDE_ISSUE_CI_CHECK=required and CLAUDE_ISSUE_CI_WORKFLOW=ci.yml (ISSUE-146)" >&2; exit 1; }
[[ "$(jq -r '.env.CLAUDE_ISSUE_INTEGRATION_BRANCH // empty' "$repo_settings" | tr -d '\r')" == develop \
  && "$(jq -r '.env.CLAUDE_ISSUE_RELEASE_BRANCH // empty' "$repo_settings" | tr -d '\r')" == master \
  && "$(jq -r '.env.CLAUDE_ISSUE_RELEASE_CI_CHECK // empty' "$repo_settings" | tr -d '\r')" == required ]] \
  || { echo "the repository settings must set integration=develop, release=master, and release CI check=required (ISSUE-167)" >&2; exit 1; }
mkdir -p "$ci_mock_dir/.claude"
cp "$repo_settings" "$ci_mock_dir/.claude/settings.json"
[[ "$(fg_mode)" == local ]] \
  || { echo "full_gate_mode with the repository branch policy and an active workflow must print local (ISSUE-167)" >&2; exit 1; }
jq 'del(.env.CLAUDE_ISSUE_INTEGRATION_BRANCH, .env.CLAUDE_ISSUE_RELEASE_BRANCH, .env.CLAUDE_ISSUE_RELEASE_CI_CHECK)' \
  "$repo_settings" >"$ci_mock_dir/.claude/settings.json"
[[ "$(fg_mode)" == ci ]] \
  || { echo "full_gate_mode without the branch policy and with an active workflow must print ci (ISSUE-146)" >&2; exit 1; }
rm -f "$ci_mock_dir/.claude/settings.json"
unset repo_settings
rm -f "$ci_mock_dir/wf-state"
[[ "$(fg_mode CLAUDE_ISSUE_CI_CHECK=required CLAUDE_ISSUE_CI_WORKFLOW=ci.yml)" == ci ]] \
  || { echo "full_gate_mode with a workflow gh error must print ci (issue #189)" >&2; exit 1; }
rm -f "$ci_mock_dir/gh-calls"
[[ "$(fg_mode CLAUDE_ISSUE_CI_WORKFLOW=ci.yml)" == local && ! -s "$ci_mock_dir/gh-calls" ]] \
  || { echo "full_gate_mode without a check must not call the workflow API (issue #189)" >&2; exit 1; }
# Disabled-workflow gate accepts only exact, passing local evidence and refused failures.
fg_dir="$ci_mock_dir/.claude/worktrees/workflow/issue-79"
mkdir -p "$fg_dir"
ci_evidence="$fg_dir/full-gate-$ci_sha.json"
ci_other_evidence="$fg_dir/full-gate-$ci_other_sha.json"
ci_evidence_write() {
  local tree fingerprint
  tree="$(git -C "$ci_mock_dir" rev-parse "$2^{tree}")"
  fingerprint="$(ci_env CLAUDE_ISSUE_CI_CHECK=required CLAUDE_ISSUE_CI_WORKFLOW=ci.yml \
    bash "$scripts/full-gate-policy.sh" -C "$ci_mock_dir" fingerprint)"
  fingerprint="${fingerprint#CONFIG_FINGERPRINT: }"
  printf '{"issue":79,"pr":%s,"commit":"%s","tree":"%s","treeAfter":"%s","configFingerprint":"%s","configFingerprintAfter":"%s","command":"true","exitCode":%s,"result":"%s","startedAt":"2026-01-01T00:00:00Z","finishedAt":"2026-01-01T00:00:01Z","log":"logs/local-gate.log"}\n' \
    "$1" "$2" "$tree" "$tree" "$fingerprint" "$fingerprint" "$3" "$4" >"$5"
}
ci_fallback_gate() { ci_env CLAUDE_ISSUE_CI_CHECK=required CLAUDE_ISSUE_CI_WORKFLOW=ci.yml bash "$scripts/atomic-pr.sh" "$@"; }
printf '%s\n' disabled_manually >"$ci_mock_dir/wf-state"
ci_evidence_write 40 "$ci_sha" 0 PASS "$ci_evidence"
ci_gate_fixture 40 "$ci_sha" '[]'
ci_out="$(ci_fallback_gate gate 79 40 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 0 && "$ci_out" == *'"ready":true'* && "$ci_out" == *'"fullGateSource":"local"'* && "$ci_out" == *'"evidence":"'*'/.claude/worktrees/workflow/issue-79/full-gate-'"$ci_sha"'.json"'* ]] \
  || { echo "gate with empty checks and passing local evidence must be ready, got $ci_rc '$ci_out' (issue #189)" >&2; exit 1; }
ci_evidence_write 41 "$ci_sha" 0 PASS "$ci_evidence"
ci_gate_fixture 41 "$ci_sha" "[$ci_failed_501,$ci_failed_502]"
ci_out="$(ci_fallback_gate gate 79 41 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 0 && "$ci_out" == *'"ready":true'* && "$ci_out" == *'"fullGateSource":"local"'* ]] \
  || { echo "gate with only refused failed jobs and local evidence must pass, got $ci_rc '$ci_out' (issue #189)" >&2; exit 1; }
ci_gate_fixture 46 "$ci_sha" '[]'
jq 'del(.tree, .treeAfter)' "$ci_evidence" >"$ci_evidence.tmp"
mv "$ci_evidence.tmp" "$ci_evidence"
ci_out="$(ci_fallback_gate gate 79 46 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && "$ci_out" == *'"cause":"ci_pending"'* && "$ci_out" == *'"fullGateSource":"ci"'* ]] \
  || { echo "gate with missing tree fields must fall back to ci_pending, got $ci_rc '$ci_out' (issue #367)" >&2; exit 1; }
ci_evidence_write 47 "$ci_sha" 0 PASS "$ci_evidence"
ci_gate_fixture 47 "$ci_sha" '[]'
jq '.tree = "0000000000000000000000000000000000000000"' "$ci_evidence" >"$ci_evidence.tmp"
mv "$ci_evidence.tmp" "$ci_evidence"
ci_out="$(ci_fallback_gate gate 79 47 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && "$ci_out" == *'"cause":"ci_pending"'* && "$ci_out" == *'"fullGateSource":"ci"'* ]] \
  || { echo "gate with mismatched tree must fall back to ci_pending, got $ci_rc '$ci_out' (issue #367)" >&2; exit 1; }
ci_evidence_write 48 "$ci_sha" 0 PASS "$ci_evidence"
ci_gate_fixture 48 "$ci_sha" '[]'
jq '.configFingerprintAfter = "0000000000000000000000000000000000000000"' "$ci_evidence" >"$ci_evidence.tmp"
mv "$ci_evidence.tmp" "$ci_evidence"
ci_out="$(ci_fallback_gate gate 79 48 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && "$ci_out" == *'"cause":"ci_pending"'* && "$ci_out" == *'"fullGateSource":"ci"'* ]] \
  || { echo "gate with config fingerprint drift must fall back to ci_pending, got $ci_rc '$ci_out' (issue #367)" >&2; exit 1; }
ci_evidence_write 42 "$ci_other_sha" 0 PASS "$ci_other_evidence"
rm -f "$ci_evidence"
ci_gate_fixture 42 "$ci_sha" '[]'
ci_out="$(ci_fallback_gate gate 79 42 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 ]] || { echo "gate with evidence for another SHA must exit 7, got $ci_rc (issue #189)" >&2; exit 1; }
ci_evidence_write 43 "$ci_sha" 1 FAIL "$ci_evidence"
ci_gate_fixture 43 "$ci_sha" '[]'
ci_out="$(ci_fallback_gate gate 79 43 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 ]] || { echo "gate with failing evidence must exit 7, got $ci_rc (issue #189)" >&2; exit 1; }
rm -f "$ci_mock_dir/merged-43" "$ci_mock_dir/repo-view"
ci_fallback_gate merge 79 43 >/dev/null 2>&1 && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 && ! -e "$ci_mock_dir/merged-43" && ! -e "$ci_mock_dir/repo-view" ]] \
  || { echo "merge with failing evidence must stop before pr merge, got $ci_rc (issue #189)" >&2; exit 1; }
ci_evidence_write 44 "$ci_sha" 0 PASS "$ci_evidence"
ci_gate_fixture 44 "$ci_sha" '[]'
printf '%s\n' active >"$ci_mock_dir/wf-state"
ci_out="$(ci_fallback_gate gate 79 44 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 ]] || { echo "gate with active workflow and empty checks must exit 7, got $ci_rc (issue #189)" >&2; exit 1; }
rm -f "$ci_mock_dir/wf-state"
ci_out="$(ci_fallback_gate gate 79 44 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 ]] || { echo "gate with unreadable workflow state and empty checks must exit 7, got $ci_rc (issue #189)" >&2; exit 1; }
printf '%s\n' disabled_manually >"$ci_mock_dir/wf-state"
ci_gate_fixture 45 "$ci_sha" "[$ci_failed_501,$ci_failed_real]"
ci_evidence_write 45 "$ci_sha" 0 PASS "$ci_evidence"
ci_out="$(ci_fallback_gate gate 79 45 2>/dev/null)" && ci_rc=0 || ci_rc=$?
[[ "$ci_rc" -eq 7 ]] || { echo "gate with a genuine failed check must exit 7, got $ci_rc (issue #189)" >&2; exit 1; }
# Issue #80: atomic-pr.sh verified classifies the highest-numbered verification report without any
# gh call: PASS + bound FULL_GATE: PASS, or READY_FOR_CI + FULL_GATE: CI_PENDING with a configured check,
# exit 0; READY_FOR_CI without the check exit 7 full_gate_missing; anything else exit 7 not_verified.
fg_dir="$ci_mock_dir/.claude/worktrees/workflow/issue-79"
# fg_report <n> <full-gate> <verdict>: a fresh verification-<n>.md with FULL_GATE and VERIFICATION last.
fg_report() { mkdir -p "$fg_dir"; rm -rf "$fg_dir/verification-$1.d"; printf '# verification report\nCRITERIA: 1/0/0\nFULL_GATE: %s\nVERIFICATION: %s\n' "$2" "$3" >"$fg_dir/verification-$1.md"; }
fg_bound() {
  local evidence_dir="$fg_dir/verification-$1.d"
  shift
  mkdir -p "$evidence_dir"
  ci_env "$@" bash "$scripts/full-gate-policy.sh" -C "$ci_mock_dir" decide --mode local \
    --no-selection fixture --target legacy --out "$evidence_dir/full-gate.md" >/dev/null
  ci_env "$@" bash "$scripts/full-gate-policy.sh" -C "$ci_mock_dir" run-bound \
    --out "$evidence_dir/full-gate-run.md" -- true >/dev/null
}
# fg_verified <expected-rc> <expected-json-fragment> <label> [VAR=value...]
fg_verified() {
  local want_rc="$1" want="$2" label="$3" got rc; shift 3
  rm -f "$ci_mock_dir/gh-calls"
  got="$(cd "$ci_mock_dir" && ci_env "$@" bash "$scripts/atomic-pr.sh" verified 79 2>/dev/null)" && rc=0 || rc=$?
  [[ "$rc" -eq "$want_rc" && "$got" == *"$want"* ]] || { echo "atomic-pr.sh verified $label: want exit $want_rc with '$want', got $rc '$got' (issue #80)" >&2; exit 1; }
  [[ ! -s "$ci_mock_dir/gh-calls" ]] || { echo "atomic-pr.sh verified $label must not call gh (issue #80)" >&2; exit 1; }
}
rm -rf "$fg_dir"
fg_verified 7 '"result":"not_verified"' 'without a report'
fg_report 1 PASS PASS
fg_verified 7 '"fullGateBinding":"run_missing"' 'unbound local PASS'
fg_bound 1
fg_verified 0 '"verification":"PASS"' 'local PASS'
fg_bound 1 CLAUDE_ISSUE_CI_CHECK=required
fg_verified 0 '"fullGate":"PASS"' 'local PASS with the key' CLAUDE_ISSUE_CI_CHECK=required
fg_report 1 SKIPPED PASS
fg_verified 7 '"result":"not_verified"' 'PASS without FULL_GATE: PASS'
fg_report 1 CI_PENDING READY_FOR_CI
fg_verified 0 '"verification":"READY_FOR_CI"' 'READY_FOR_CI with the key' CLAUDE_ISSUE_CI_CHECK=required
fg_verified 7 '"result":"full_gate_missing"' 'READY_FOR_CI without the key'
fg_report 1 SKIPPED FAIL
fg_verified 7 '"result":"not_verified"' 'FAIL' CLAUDE_ISSUE_CI_CHECK=required
fg_report 1 SKIPPED BLOCKED
fg_verified 7 '"result":"not_verified"' 'BLOCKED' CLAUDE_ISSUE_CI_CHECK=required
# The highest attempt wins by number (10 > 2), never by name order.
fg_report 2 SKIPPED FAIL
fg_report 10 PASS PASS
fg_bound 10
fg_verified 0 '"verification":"PASS"' 'highest attempt PASS'
fg_report 10 SKIPPED FAIL
fg_report 2 PASS PASS
fg_verified 7 '"result":"not_verified"' 'highest attempt FAIL after an earlier PASS'
rm -rf "$ci_mock_dir/.claude"
rm -rf "$ci_mock_dir"
trap 'rm -rf "$skills_corpus_dir" "$rq_dir" "$ol_dir" "$mock_dir" "$close_mock_dir" "$gate_mock_dir" || true' EXIT

# [S4][S8][S14] work-packages.sh against a real temporary repository: create, merge, conflict, finalize, cleanup.
wp_dir="$(fixture_tmpdir claude-wp-test)"
trap 'rm -rf "$skills_corpus_dir" "$rq_dir" "$ol_dir" "$mock_dir" "$close_mock_dir" "$gate_mock_dir" "$wp_dir" || true' EXIT
wp_script="$plugin_root/scripts/work-packages.sh"
git -c init.defaultBranch=master init -q "$wp_dir/repo"
wp_repo="$wp_dir/repo"
git -C "$wp_repo" config user.email test@example.com
git -C "$wp_repo" config user.name test
git -C "$wp_repo" config core.autocrlf false
git -C "$wp_repo" config commit.gpgsign false
printf 'a\n' > "$wp_repo/a.txt"
printf 'b\n' > "$wp_repo/b.txt"
printf 'shared\n' > "$wp_repo/shared.txt"
git -C "$wp_repo" add -A
git -C "$wp_repo" commit -q -m base
git -C "$wp_repo" switch -q -c issue/9-topic
base_sha="$(git -C "$wp_repo" rev-parse HEAD)"

run_wp() {
  (cd "$wp_repo" && bash "$wp_script" "$@")
}
wp_a="$wp_repo/.claude/worktrees/issue-9/wp-a"
wp_b="$wp_repo/.claude/worktrees/issue-9/wp-b"
wp_integration="$wp_repo/.claude/worktrees/issue-9/integration"

create_json="$(run_wp create 9 HEAD a b)"
[[ "$create_json" == *'"branch":"issue/9-wp-a","path":".claude/worktrees/issue-9/wp-a"'* ]] || { echo "create must report package a" >&2; exit 1; }
[[ -d "$wp_a" && -d "$wp_b" ]] || { echo "create must add one worktree per package" >&2; exit 1; }
[[ "$(git -C "$wp_a" symbolic-ref --short HEAD)" == "issue/9-wp-a" ]]
[[ "$(git -C "$wp_repo" worktree list | wc -l)" -eq 3 ]]
if run_wp create 9 HEAD a >/dev/null 2>&1; then
  echo "create must reject an existing package" >&2
  exit 1
fi
if run_wp create 9 HEAD Bad_Id >/dev/null 2>&1; then
  echo "create must reject an invalid package id" >&2
  exit 1
fi
if (cd "$wp_a" && bash "$wp_script" status 9 >/dev/null 2>&1); then
  echo "script must refuse to run from a linked worktree" >&2
  exit 1
fi

mkdir -p "$wp_repo/.claude/worktrees/workflow/issue-9/packages"
cat > "$wp_repo/.claude/worktrees/workflow/issue-9/packages.ini" <<'EOF'
mode = parallel
issue = 9

[a]
goal = Package a
owns = a.txt
test = true

[b]
goal = Package b
owns = b.txt
test = true

[c]
goal = Package c
owns = shared.txt
test = true
EOF
: > "$wp_repo/.claude/worktrees/workflow/issue-9/packages/wp-a.md"
: > "$wp_repo/.claude/worktrees/workflow/issue-9/packages/wp-b.md"
: > "$wp_repo/.claude/worktrees/workflow/issue-9/packages/wp-c.md"

printf 'a2\n' > "$wp_a/a.txt"
git -C "$wp_a" commit -q -am "feat(a): package a"
set +e
run_wp merge 9 HEAD issue/9-wp-a issue/9-wp-b >/dev/null 2>&1
merge_rc=$?
set -e
[[ "$merge_rc" -eq 5 ]] || { echo "merge must reject a package without commits (exit 5, got $merge_rc)" >&2; exit 1; }
printf 'b2\n' > "$wp_b/b.txt"
set +e
run_wp merge 9 HEAD issue/9-wp-a issue/9-wp-b >/dev/null 2>&1
merge_rc=$?
set -e
[[ "$merge_rc" -eq 5 ]] || { echo "merge must reject a dirty package worktree (exit 5, got $merge_rc)" >&2; exit 1; }
git -C "$wp_b" commit -q -am "feat(b): package b"

merge_json="$(run_wp merge 9 HEAD issue/9-wp-a issue/9-wp-b)"
[[ "$merge_json" == *'"conflict":false'* ]] || { echo "disjoint packages must merge cleanly" >&2; exit 1; }
[[ "$merge_json" == *'"merged":["issue/9-wp-a","issue/9-wp-b"]'* ]]
[[ "$(cat "$wp_integration/a.txt")" == "a2" && "$(cat "$wp_integration/b.txt")" == "b2" ]] || { echo "integration must contain both packages" >&2; exit 1; }
[[ "$(git -C "$wp_repo" rev-parse HEAD)" == "$base_sha" ]] || { echo "merge must not move the issue branch" >&2; exit 1; }

# [S9] Second wave: a package based on the integration branch that conflicts with a later integration change.
run_wp create 9 issue/9-integration c >/dev/null
printf 'from-c\n' > "$wp_repo/.claude/worktrees/issue-9/wp-c/shared.txt"
git -C "$wp_repo/.claude/worktrees/issue-9/wp-c" commit -q -am "feat(c): package c"
printf 'from-integration\n' > "$wp_integration/shared.txt"
git -C "$wp_integration" commit -q -am "integration change"
set +e
conflict_json="$(run_wp merge 9 issue/9-integration~1 issue/9-wp-c 2>/dev/null)"
merge_rc=$?
set -e
[[ "$merge_rc" -eq 6 ]] || { echo "conflicting package must exit 6 (got $merge_rc)" >&2; exit 1; }
[[ "$conflict_json" == *'"conflict":true'* && "$conflict_json" == *'"paths":["shared.txt"]'* ]] || { echo "conflict report must name shared.txt" >&2; exit 1; }
[[ "$(git -C "$wp_integration" status --porcelain shared.txt)" == "UU shared.txt" ]] || { echo "conflict must stay in the integration worktree" >&2; exit 1; }
set +e
run_wp merge 9 issue/9-integration~1 issue/9-wp-c >/dev/null 2>&1
merge_rc=$?
set -e
[[ "$merge_rc" -eq 5 ]] || { echo "unresolved integration state must exit 5 (got $merge_rc)" >&2; exit 1; }
printf 'resolved\n' > "$wp_integration/shared.txt"
git -C "$wp_integration" add shared.txt
git -C "$wp_integration" commit -q -m "merge wp-c resolved"

# The merge fixture is no longer needed; preserve finalize's empty-directory check.
rm "$wp_repo/.claude/worktrees/workflow/issue-9/packages.ini" \
  "$wp_repo/.claude/worktrees/workflow/issue-9/packages/wp-a.md" \
  "$wp_repo/.claude/worktrees/workflow/issue-9/packages/wp-b.md" \
  "$wp_repo/.claude/worktrees/workflow/issue-9/packages/wp-c.md"
rmdir "$wp_repo/.claude/worktrees/workflow/issue-9/packages" \
  "$wp_repo/.claude/worktrees/workflow/issue-9" "$wp_repo/.claude/worktrees/workflow"

# [S10][S14] finalize: staged changes and overlapping dirty files block; unrelated dirty files do not.
printf 'x\n' > "$wp_repo/x.txt"
git -C "$wp_repo" add x.txt
set +e
run_wp finalize 9 issue/9-topic >/dev/null 2>&1
finalize_rc=$?
set -e
[[ "$finalize_rc" -eq 7 ]] || { echo "finalize must refuse staged changes (exit 7, got $finalize_rc)" >&2; exit 1; }
git -C "$wp_repo" reset -q x.txt
printf 'local\n' > "$wp_repo/shared.txt"
set +e
overlap_json="$(run_wp finalize 9 issue/9-topic 2>/dev/null)"
finalize_rc=$?
set -e
[[ "$finalize_rc" -eq 7 ]] || { echo "finalize must refuse overlapping dirty files (exit 7, got $finalize_rc)" >&2; exit 1; }
[[ "$overlap_json" == *'"overlap":["shared.txt"]'* ]]
[[ "$(cat "$wp_repo/shared.txt")" == "local" && -d "$wp_integration" ]] || { echo "blocked finalize must not touch anything" >&2; exit 1; }
git -C "$wp_repo" checkout -q shared.txt
if run_wp finalize 9 master >/dev/null 2>&1; then
  echo "finalize must require the issue branch to be checked out" >&2
  exit 1
fi

finalize_json="$(run_wp finalize 9 issue/9-topic)"
[[ "$finalize_json" == *'"staged":["a.txt","b.txt","shared.txt"]'* ]] || { echo "finalize must stage the integrated files" >&2; exit 1; }
[[ "$(git -C "$wp_repo" rev-parse HEAD)" == "$base_sha" ]] || { echo "finalize must not commit on the issue branch" >&2; exit 1; }
[[ "$(git -C "$wp_repo" diff --cached --name-only | tr '\n' ' ')" == "a.txt b.txt shared.txt " ]]
[[ "$(cat "$wp_repo/shared.txt")" == "resolved" ]]
[[ -f "$wp_repo/x.txt" ]] || { echo "finalize must keep unrelated untracked files" >&2; exit 1; }
[[ "$(git -C "$wp_repo" worktree list | wc -l)" -eq 1 ]] || { echo "finalize must remove all worktrees" >&2; exit 1; }
[[ -z "$(git -C "$wp_repo" branch --list 'issue/9-*' | grep -v topic)" ]] || { echo "finalize must delete temporary branches" >&2; exit 1; }
[[ ! -e "$wp_repo/.claude/worktrees" ]] || { echo "finalize must remove the empty worktree directory" >&2; exit 1; }
[[ "$(run_wp status 9)" == '{"issue":9,"entries":[]}' ]]

# [S11] cleanup keeps dirty worktrees and unmerged branches unless forced.
run_wp create 9 HEAD d >/dev/null
printf 'd\n' > "$wp_repo/.claude/worktrees/issue-9/wp-d/d.txt"
cleanup_json="$(run_wp cleanup 9 2>/dev/null)"
[[ "$cleanup_json" == *'"keptWorktrees":["issue/9-wp-d"]'* && "$cleanup_json" == *'"keptBranches":["issue/9-wp-d"]'* ]] || { echo "cleanup must keep dirty unmerged packages" >&2; exit 1; }
[[ -f "$wp_repo/.claude/worktrees/issue-9/wp-d/d.txt" ]]
forced_json="$(run_wp cleanup 9 --force)"
[[ "$forced_json" == *'"removedWorktrees":["issue/9-wp-d"]'* && "$forced_json" == *'"deletedBranches":["issue/9-wp-d"]'* ]]
[[ "$(git -C "$wp_repo" worktree list | wc -l)" -eq 1 ]]
[[ -z "$(git -C "$wp_repo" branch --list 'issue/9-wp-*')" ]]

# [S4][S5][S6] waves: manifest parsing, validation and dependency waves. The squashed result is
# committed first so that only the untracked x.txt remains dirty.
git -C "$wp_repo" commit -q -m "integrated"
mkdir -p "$wp_dir/packages"
: > "$wp_dir/packages/wp-a.md"
: > "$wp_dir/packages/wp-b.md"
: > "$wp_dir/packages/wp-c.md"
cat > "$wp_dir/valid.ini" <<'EOF'
mode = parallel
issue = 9
; comment lines and blank lines are ignored

[a]
goal = Package a
owns = a.txt ./src/a/
test = ./gradlew test --tests "*A*"

[b]
goal = Package b
owns = b.txt
depends =
test = true

[c]
goal = Package c
owns = shared.txt
depends = a b
steps = 3 4
rows = AC1
test = true
EOF
waves_json="$(run_wp waves 9 "$wp_dir/valid.ini")"
[[ "$waves_json" == *'"mode":"parallel"'* && "$waves_json" == *'"waves":[["a","b"],["c"]]'* ]] || { echo "waves must group packages by depends" >&2; exit 1; }
[[ "$waves_json" == *'"test":"./gradlew test --tests \"*A*\""'* ]] || { echo "waves must JSON-escape test commands" >&2; exit 1; }
[[ "$waves_json" == *'"owns":["a.txt","src/a"]'* ]] || { echo "waves must normalize owned paths" >&2; exit 1; }
[[ "$waves_json" == *'"depends":["a","b"]'* && "$waves_json" == *"\"spec\":\"$wp_dir/packages/wp-a.md\""* ]] || { echo "waves must report depends and spec paths" >&2; exit 1; }
# ISSUE-022: a spec index wp-<id>.md has its detail directory wp-<id>/ next to it; waves must accept
# it and report exactly the same JSON, and create must still succeed for such a package.
for id in a b c; do
  mkdir -p "$wp_dir/packages/wp-$id"
  printf '# Steps\n' > "$wp_dir/packages/wp-$id/steps.md"
done
waves_with_details="$(run_wp waves 9 "$wp_dir/valid.ini")" || { echo "waves must accept spec detail directories packages/wp-<id>/ (ISSUE-022)" >&2; exit 1; }
[[ "$waves_with_details" == "$waves_json" ]] || { echo "waves must report the same JSON with spec detail directories (ISSUE-022)" >&2; exit 1; }
run_wp create 9 HEAD a >/dev/null || { echo "create must succeed for a package with a spec detail directory (ISSUE-022)" >&2; exit 1; }
run_wp cleanup 9 --force >/dev/null
[[ "$(git -C "$wp_repo" worktree list | wc -l)" -eq 1 && -z "$(git -C "$wp_repo" branch --list 'issue/9-wp-*')" ]] || { echo "cleanup must remove the ISSUE-022 package again" >&2; exit 1; }

printf 'mode = single\nissue = 9\n' > "$wp_dir/single.ini"
[[ "$(run_wp waves 9 "$wp_dir/single.ini")" == '{"issue":9,"mode":"single"}' ]] || { echo "single manifest must yield mode single" >&2; exit 1; }

expect_waves_rc() { # <expected-rc> <manifest> <message>
  local rc
  set +e
  run_wp waves 9 "$2" >/dev/null 2>&1
  rc=$?
  set -e
  [[ "$rc" -eq "$1" ]] || { echo "$3 (exit $1, got $rc)" >&2; exit 1; }
}
cat > "$wp_dir/cycle.ini" <<'EOF'
mode = parallel
[a]
goal = a
owns = a.txt
depends = c
test = true
[c]
goal = c
owns = shared.txt
depends = a
test = true
EOF
expect_waves_rc 3 "$wp_dir/cycle.ini" "waves must reject a dependency cycle"
cat > "$wp_dir/overlap.ini" <<'EOF'
mode = parallel
[a]
goal = a
owns = src/a
test = true
[b]
goal = b
owns = src/a/Foo.java
test = true
EOF
expect_waves_rc 3 "$wp_dir/overlap.ini" "waves must reject nested owned paths"
cat > "$wp_dir/backslash.ini" <<'EOF'
mode = parallel
[a]
goal = a
owns = src\a
test = true
[b]
goal = b
owns = b.txt
test = true
EOF
expect_waves_rc 3 "$wp_dir/backslash.ini" "waves must reject backslash paths"
printf 'mode = parallel\n[Bad_Id]\ngoal = a\nowns = a.txt\ntest = true\n[b]\ngoal = b\nowns = b.txt\ntest = true\n' > "$wp_dir/badid.ini"
expect_waves_rc 3 "$wp_dir/badid.ini" "waves must reject an invalid package id"
printf 'mode = parallel\n[a]\ngoal = a\nowns = a.txt\ndepends = zz\ntest = true\n[b]\ngoal = b\nowns = b.txt\ntest = true\n' > "$wp_dir/unknown-dep.ini"
expect_waves_rc 3 "$wp_dir/unknown-dep.ini" "waves must reject an unknown dependency"
printf 'mode = parallel\n[a]\ngoal = a\nowns = a.txt\n[b]\ngoal = b\nowns = b.txt\ntest = true\n' > "$wp_dir/no-test.ini"
expect_waves_rc 3 "$wp_dir/no-test.ini" "waves must require a test command"
printf 'mode = parallel\n[a]\ngoal = a\nowns = a.txt\ntest = true\n[d]\ngoal = d\nowns = b.txt\ntest = true\n' > "$wp_dir/no-spec.ini"
expect_waves_rc 3 "$wp_dir/no-spec.ini" "waves must require a spec file per package"
printf 'mode = parallel\n[a]\ngoal = a\nowns = a.txt\ntest = true\n' > "$wp_dir/one.ini"
expect_waves_rc 3 "$wp_dir/one.ini" "waves must require at least two packages in parallel mode"
printf 'mode = single\n[a]\ngoal = a\nowns = a.txt\ntest = true\n' > "$wp_dir/single-with-package.ini"
expect_waves_rc 3 "$wp_dir/single-with-package.ini" "waves must reject packages in single mode"
printf 'mode = parallel\nissue = 8\n[a]\ngoal = a\nowns = a.txt\ntest = true\n[b]\ngoal = b\nowns = b.txt\ntest = true\n' > "$wp_dir/wrong-issue.ini"
expect_waves_rc 3 "$wp_dir/wrong-issue.ini" "waves must reject a manifest of another issue"
expect_waves_rc 2 "$wp_dir/missing.ini" "waves must fail on a missing manifest"
printf 'mode = parallel\n[a]\ngoal = a\nowns = x.txt\ntest = true\n[b]\ngoal = b\nowns = b.txt\ntest = true\n' > "$wp_dir/dirty.ini"
set +e
dirty_json="$(run_wp waves 9 "$wp_dir/dirty.ini" 2>/dev/null)"
dirty_rc=$?
set -e
[[ "$dirty_rc" -eq 7 && "$dirty_json" == *'"dirtyOwnedPaths":["x.txt"]'* ]] || { echo "waves must block on dirty owned paths (exit 7, got $dirty_rc)" >&2; exit 1; }
# [S7] Size caps: a package stays small enough for one implementer context.
printf 'mode = parallel\n[a]\ngoal = a\nowns = p1.txt p2.txt p3.txt p4.txt p5.txt p6.txt p7.txt p8.txt p9.txt\ntest = true\n[b]\ngoal = b\nowns = b.txt\ntest = true\n' > "$wp_dir/many-paths.ini"
expect_waves_rc 3 "$wp_dir/many-paths.ini" "waves must reject a package owning more than CLAUDE_ISSUE_MAX_PACKAGE_PATHS paths"
CLAUDE_ISSUE_MAX_PACKAGE_PATHS=9 run_wp waves 9 "$wp_dir/many-paths.ini" >/dev/null || { echo "waves must honour a raised CLAUDE_ISSUE_MAX_PACKAGE_PATHS" >&2; exit 1; }
printf 'mode = parallel\n[a]\ngoal = a\nowns = a.txt\nsteps = 1 2 3 4 5\ntest = true\n[b]\ngoal = b\nowns = b.txt\ntest = true\n' > "$wp_dir/many-steps.ini"
expect_waves_rc 3 "$wp_dir/many-steps.ini" "waves must reject a package with more than CLAUDE_ISSUE_MAX_PACKAGE_STEPS steps"
CLAUDE_ISSUE_MAX_PACKAGE_STEPS=5 run_wp waves 9 "$wp_dir/many-steps.ini" >/dev/null || { echo "waves must honour a raised CLAUDE_ISSUE_MAX_PACKAGE_STEPS" >&2; exit 1; }
printf 'mode = parallel\n[a]\ngoal = a\nowns = a.txt\nsteps = 4-9\ntest = true\n[b]\ngoal = b\nowns = b.txt\ntest = true\n' > "$wp_dir/step-range.ini"
expect_waves_rc 3 "$wp_dir/step-range.ini" "waves must reject step ranges"
CLAUDE_ISSUE_MAX_PACKAGE_PATHS=abc expect_waves_rc 2 "$wp_dir/valid.ini" "waves must reject an invalid CLAUDE_ISSUE_MAX_PACKAGE_PATHS"
CLAUDE_ISSUE_MAX_PACKAGE_STEPS=0 expect_waves_rc 2 "$wp_dir/valid.ini" "waves must reject an invalid CLAUDE_ISSUE_MAX_PACKAGE_STEPS"
mkdir -p "$wp_repo/.claude/worktrees/workflow/issue-9"
printf 'mode = single\n' > "$wp_repo/.claude/worktrees/workflow/issue-9/packages.ini"
[[ "$(run_wp waves 9)" == '{"issue":9,"mode":"single"}' ]] || { echo "waves must default to .claude/worktrees/workflow/issue-<n>/packages.ini" >&2; exit 1; }

# Issue #82 / #155: `route` reads the last FILES: and STEPS: lines of the plan index plus
# plan/files.md and plan/steps.md next to it and sends a plan to single mode only when every
# predicate passes (files up to CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES, one component, no risk path, at
# most three step groups, no unknown signal); everything else goes to the work-package planner with
# the failing reason codes in a fixed order. An invalid knob stops with exit 2. It is read-only and
# agent-free: no file, worktree or branch appears and no herdr, claude or codex is started.
route_plan() { # <dir> <FILES line or empty for none> [<path>:<steps>]... ; ROUTE_STEPS overrides STEPS
  local dir="$1" files_line="$2" entry path steps step max=1
  shift 2
  mkdir -p "$dir/plan"
  : > "$dir/plan/steps.md"
  { printf '# CHANGED FILES\n\n| Path | Steps |\n|---|---|\n'; } > "$dir/plan/files.md"
  for entry in "$@"; do
    path="${entry%:*}"
    steps="${entry##*:}"
    printf '| `%s` | %s |\n' "$path" "$steps" >> "$dir/plan/files.md"
    for step in ${steps//,/ }; do
      [[ "$step" =~ ^[0-9]+$ ]] && (( 10#$step > max )) && max=$((10#$step))
      printf 'Step %s changes `%s`.\n' "$step" "$path" >> "$dir/plan/steps.md"
    done
  done
  { printf '# Plan\n\nSTEPS: %s\n' "${ROUTE_STEPS:-$max}"; [[ -z "$files_line" ]] || printf '%s\n' "$files_line"; printf 'PLAN_STATUS: READY\n'; } > "$dir/plan.md"
}
expect_route() { # <expected JSON> <plan> <message>
  local got
  got="$(run_wp route 9 "$2")" || { echo "$3 (route exited non-zero)" >&2; exit 1; }
  [[ "$got" == "$1" ]] || { echo "$3: expected $1, got $got" >&2; exit 1; }
}
expect_route_rc() { # <expected rc> <expected stderr fragment> <plan> <message>
  local rc=0 err
  err="$(run_wp route 9 "$3" 2>&1 >/dev/null)" || rc=$?
  [[ "$rc" -eq "$1" ]] || { echo "$4: expected exit $1, got $rc ($err)" >&2; exit 1; }
  [[ "$err" == *"$2"* ]] || { echo "$4: expected '$2' in the diagnosis, got: $err" >&2; exit 1; }
}
route_pass='"reasons":["FILES_WITHIN_LIMIT","COMPONENTS_WITHIN_LIMIT","NO_RISK_PATH","STEP_GROUPS_WITHIN_LIMIT"]'
route_wpp='"route":"packages","decision":"WORK_PACKAGE_PLANNER"'
route_sfp='"route":"single","decision":"SINGLE_FAST_PATH"'
route_rd="$wp_dir/route"

# Read-only and agent-free: fake herdr, claude and codex first on PATH log every call; the log must
# stay empty and the worktree list, the issue branches and the working tree must not change.
route_fake_bin="$wp_dir/route-fake-bin"
route_agent_log="$wp_dir/route-agents.log"
mkdir -p "$route_fake_bin"
for route_agent in herdr claude codex; do
  printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" "%s" "$*" >> "%s"\nexit 0\n' "$route_agent" "$route_agent_log" > "$route_fake_bin/$route_agent"
  chmod +x "$route_fake_bin/$route_agent"
done
route_saved_path="$PATH"
export PATH="$route_fake_bin:$PATH"
[[ "$(command -v herdr)" == "$route_fake_bin/herdr" && "$(command -v claude)" == "$route_fake_bin/claude" && "$(command -v codex)" == "$route_fake_bin/codex" ]] \
  || { echo "the fake herdr, claude and codex must come first on PATH" >&2; exit 1; }
route_worktrees_before="$(git -C "$wp_repo" worktree list | wc -l)"
route_branches_before="$(git -C "$wp_repo" branch --list 'issue/9-*' | sort)"
route_status_before="$(git -C "$wp_repo" status --porcelain --untracked-files=all | sort)"

# Migrated #82 cases: same routing outcome, new fixtures (index + plan/files.md + plan/steps.md) and JSON.
route_plan "$route_rd/f1" 'FILES: 1' 'docs/guide/a.md:1'
expect_route "{\"issue\":9,$route_sfp,\"files\":1,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":1,\"maxStepGroups\":3,$route_pass}" "$route_rd/f1/plan.md" "route must send FILES: 1 to single mode"
route_plan "$route_rd/f5" 'FILES: 5' 'docs/guide/a.md:1' 'docs/guide/b.md:1' 'docs/guide/c.md:1' 'docs/guide/d.md:2' 'docs/guide/e.md:2'
expect_route "{\"issue\":9,$route_sfp,\"files\":5,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":2,\"maxStepGroups\":3,$route_pass}" "$route_rd/f5/plan.md" "route must send FILES at the default threshold 5 to single mode"
route_plan "$route_rd/f6" 'FILES: 6' 'docs/guide/a.md:1' 'docs/guide/b.md:1' 'docs/guide/c.md:1' 'docs/guide/d.md:1' 'docs/guide/e.md:1' 'docs/guide/f.md:1'
expect_route "{\"issue\":9,$route_wpp,\"files\":6,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":1,\"maxStepGroups\":3,\"reasons\":[\"FILES_OVER_LIMIT\"]}" "$route_rd/f6/plan.md" "route must send FILES: 6 to the work-package planner"
CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES=6 expect_route "{\"issue\":9,$route_sfp,\"files\":6,\"maxFiles\":6,\"components\":1,\"maxComponents\":1,\"stepGroups\":1,\"maxStepGroups\":3,$route_pass}" "$route_rd/f6/plan.md" "route must honour a raised CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES"
CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES=1 expect_route "{\"issue\":9,$route_wpp,\"files\":5,\"maxFiles\":1,\"components\":1,\"maxComponents\":1,\"stepGroups\":2,\"maxStepGroups\":3,\"reasons\":[\"FILES_OVER_LIMIT\"]}" "$route_rd/f5/plan.md" "route must honour a lowered CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES"
route_plan "$route_rd/big" 'FILES: 123456789012345678901234567890' 'docs/guide/a.md:1'
CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES=999999999 expect_route "{\"issue\":9,$route_wpp,\"files\":123456789012345678901234567890,\"maxFiles\":999999999,\"components\":null,\"maxComponents\":1,\"stepGroups\":null,\"maxStepGroups\":3,\"reasons\":[\"FILES_OVER_LIMIT\",\"UNKNOWN_SIGNAL\"]}" "$route_rd/big/plan.md" "route must treat a 30-digit FILES value as above the threshold without overflow"
route_invalid_n=0
for route_value in '0' '-3' 'three' '05' '' '2 files' '1.5' '+2'; do
  route_invalid_n=$((route_invalid_n + 1))
  route_plan "$route_rd/invalid-$route_invalid_n" "FILES: $route_value" 'docs/guide/a.md:1' 'docs/guide/b.md:1'
  expect_route "{\"issue\":9,$route_wpp,\"files\":null,\"maxFiles\":5,\"components\":null,\"maxComponents\":1,\"stepGroups\":null,\"maxStepGroups\":3,\"reasons\":[\"UNKNOWN_SIGNAL\"]}" "$route_rd/invalid-$route_invalid_n/plan.md" "route must never fast-path the malformed FILES value '$route_value'"
done
route_plan "$route_rd/missing" '' 'docs/guide/a.md:1' 'docs/guide/b.md:1'
expect_route "{\"issue\":9,$route_wpp,\"files\":null,\"maxFiles\":5,\"components\":null,\"maxComponents\":1,\"stepGroups\":null,\"maxStepGroups\":3,\"reasons\":[\"UNKNOWN_SIGNAL\"]}" "$route_rd/missing/plan.md" "route must never fast-path a plan without a FILES line"
route_plan "$route_rd/crlf" 'FILES: 3' 'docs/guide/a.md:1' 'docs/guide/b.md:1' 'docs/guide/c.md:1'
printf '# Plan\r\nSTEPS: 1 \r\nFILES: 3 \r\nPLAN_STATUS: READY\r\n' > "$route_rd/crlf/plan.md"
expect_route "{\"issue\":9,$route_sfp,\"files\":3,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":1,\"maxStepGroups\":3,$route_pass}" "$route_rd/crlf/plan.md" "route must strip CR and blanks from the FILES value"
route_plan "$route_rd/last" 'FILES: 7' 'docs/guide/a.md:1' 'docs/guide/b.md:1' 'docs/guide/c.md:1' 'docs/guide/d.md:1' 'docs/guide/e.md:1' 'docs/guide/f.md:1' 'docs/guide/g.md:1'
printf '# Plan\nSTEPS: 1\nFILES: 2\nnotes\nFILES: 7\n' > "$route_rd/last/plan.md"
expect_route "{\"issue\":9,$route_wpp,\"files\":7,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":1,\"maxStepGroups\":3,\"reasons\":[\"FILES_OVER_LIMIT\"]}" "$route_rd/last/plan.md" "route must use the last FILES line"
route_plan "$route_rd/indented" 'FILES: 2' 'docs/guide/a.md:1' 'docs/guide/b.md:1'
printf '# Plan\nSTEPS: 1\n  FILES: 2\nFILESX: 2\n' > "$route_rd/indented/plan.md"
expect_route "{\"issue\":9,$route_wpp,\"files\":null,\"maxFiles\":5,\"components\":null,\"maxComponents\":1,\"stepGroups\":null,\"maxStepGroups\":3,\"reasons\":[\"UNKNOWN_SIGNAL\"]}" "$route_rd/indented/plan.md" "route must read only a FILES line at the start of a line"
for route_knob in CLAUDE_ISSUE_SINGLE_MODE_MAX_FILES CLAUDE_ISSUE_SINGLE_MODE_MAX_COMPONENTS \
  CLAUDE_ISSUE_SINGLE_MODE_MAX_STEP_GROUPS CLAUDE_ISSUE_SINGLE_MODE_COMPONENT_DEPTH; do
  for route_threshold in 0 -1 abc 05 1234567890; do
    route_rc=0
    route_err="$(export "$route_knob=$route_threshold"; run_wp route 9 "$route_rd/f1/plan.md" 2>&1 >/dev/null)" || route_rc=$?
    [[ "$route_rc" -eq 2 ]] || { echo "route must stop with exit 2 on $route_knob=$route_threshold (got $route_rc)" >&2; exit 1; }
    [[ "$route_err" == *"$route_knob must be a positive integer, got '$route_threshold'"* ]] \
      || { echo "route must name $route_knob in its diagnosis for '$route_threshold', got: $route_err" >&2; exit 1; }
  done
done
for route_risk in 'nocategory' 'bogus=docs/*' 'ci=' 'ci=docs/*;=x' ' ; ; '; do
  CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS="$route_risk" expect_route_rc 2 'CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS' "$route_rd/f1/plan.md" "route must stop on the malformed CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS '$route_risk'"
done
expect_route_rc 2 'not found' "$route_rd/absent/plan.md" "route must stop with exit 2 on a missing plan"
route_rc=0
run_wp route 9 "$route_rd/f1/plan.md" extra >/dev/null 2>&1 || route_rc=$?
[[ "$route_rc" -eq 64 ]] || { echo "route must refuse extra arguments with exit 64 (got $route_rc)" >&2; exit 1; }
route_plan "$wp_repo/.claude/worktrees/workflow/issue-9" 'FILES: 4' 'docs/guide/a.md:1' 'docs/guide/b.md:1' 'docs/guide/c.md:2' 'docs/guide/d.md:2'
[[ "$(run_wp route 9)" == "{\"issue\":9,$route_sfp,\"files\":4,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":2,\"maxStepGroups\":3,$route_pass}" ]] \
  || { echo "route must default to .claude/worktrees/workflow/issue-<n>/plan.md and its plan/ directory" >&2; exit 1; }
[[ "$(cat "$wp_repo/.claude/worktrees/workflow/issue-9/packages.ini")" == 'mode = single' ]] \
  || { echo "route must not touch packages.ini" >&2; exit 1; }
route_plan "$wp_repo/.claude/worktrees/workflow/issue-12" 'FILES: 2' 'docs/guide/a.md:1' 'docs/guide/b.md:1'
[[ "$(run_wp route 12)" == "{\"issue\":12,$route_sfp,\"files\":2,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":1,\"maxStepGroups\":3,$route_pass}" ]] \
  || { echo "route must route issue 12 by its own plan" >&2; exit 1; }
[[ ! -e "$wp_repo/.claude/worktrees/workflow/issue-12/packages.ini" && ! -e "$wp_repo/.claude/worktrees/issue-12" ]] \
  || { echo "route must create no packages.ini and no worktree directory" >&2; exit 1; }
[[ -z "$(git -C "$wp_repo" branch --list 'issue/12-*')" ]] || { echo "route must create no branch" >&2; exit 1; }
rm -rf "$wp_repo/.claude/worktrees/workflow/issue-12" "$wp_repo/.claude/worktrees/workflow/issue-9/plan.md" "$wp_repo/.claude/worktrees/workflow/issue-9/plan"

# #155 behaviour. AC9/V1: three files in one local component without a risk path keep the fast path.
route_plan "$route_rd/local" 'FILES: 3' 'src/app/a.sh:1' 'src/app/b.sh:2' 'src/app/c.sh:3'
expect_route "{\"issue\":9,$route_sfp,\"files\":3,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":3,\"maxStepGroups\":3,$route_pass}" "$route_rd/local/plan.md" "route must keep three local risk-free files on the fast path"
# AC2/AC3/V2: few files over two independent modules go to the work-package planner.
route_plan "$route_rd/modules" 'FILES: 3' 'moda/x/a.sh:1' 'moda/x/b.sh:1' 'modb/y/c.sh:1'
expect_route "{\"issue\":9,$route_wpp,\"files\":3,\"maxFiles\":5,\"components\":2,\"maxComponents\":1,\"stepGroups\":1,\"maxStepGroups\":3,\"reasons\":[\"MULTI_COMPONENT\"]}" "$route_rd/modules/plan.md" "route must send three files in two components to the work-package planner"
CLAUDE_ISSUE_SINGLE_MODE_MAX_COMPONENTS=2 expect_route "{\"issue\":9,$route_sfp,\"files\":3,\"maxFiles\":5,\"components\":2,\"maxComponents\":2,\"stepGroups\":1,\"maxStepGroups\":3,$route_pass}" "$route_rd/modules/plan.md" "route must honour a raised CLAUDE_ISSUE_SINGLE_MODE_MAX_COMPONENTS"
route_plan "$route_rd/depth" 'FILES: 2' 'src/a/x.sh:1' 'src/b/y.sh:1'
expect_route "{\"issue\":9,$route_wpp,\"files\":2,\"maxFiles\":5,\"components\":2,\"maxComponents\":1,\"stepGroups\":1,\"maxStepGroups\":3,\"reasons\":[\"MULTI_COMPONENT\"]}" "$route_rd/depth/plan.md" "route must count components at the default depth 2"
CLAUDE_ISSUE_SINGLE_MODE_COMPONENT_DEPTH=1 expect_route "{\"issue\":9,$route_sfp,\"files\":2,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":1,\"maxStepGroups\":3,$route_pass}" "$route_rd/depth/plan.md" "route must honour CLAUDE_ISSUE_SINGLE_MODE_COMPONENT_DEPTH=1"
route_plan "$route_rd/root" 'FILES: 2' 'README.md:1' 'notes.txt:1'
expect_route "{\"issue\":9,$route_sfp,\"files\":2,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":1,\"maxStepGroups\":3,$route_pass}" "$route_rd/root/plan.md" "route must count root files as the one component ."
# AC4/V3-V7: two files on a risk path never bypass the work-package planner, one code per category.
route_risk_case() { # <name> <expected reason> <path> <path>
  route_plan "$route_rd/risk-$1" 'FILES: 2' "$3:1" "$4:1"
  expect_route "{\"issue\":9,$route_wpp,\"files\":2,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":1,\"maxStepGroups\":3,\"reasons\":[\"$2\"]}" "$route_rd/risk-$1/plan.md" "route must send $1 paths to the work-package planner with $2"
}
route_risk_case ci RISK_PATH_CI .github/workflows/ci.yml .github/workflows/lint.yml
route_risk_case migration RISK_PATH_MIGRATION db/migrations/001.sql db/migrations/002.sql
route_risk_case security RISK_PATH_SECURITY src/auth/login.sh src/auth/logout.sh
route_risk_case dependency RISK_PATH_DEPENDENCY package.json index.js
route_risk_case contract SHARED_CONTRACT_CHANGE src/api/types.proto src/api/client.sh
route_risk_case workflow RISK_PATH_WORKFLOW plugins/p/roles/a.md plugins/p/roles/b.md
route_risk_case case-insensitive RISK_PATH_CI .GitHub/Workflows/CI.yml .GitHub/Workflows/lint.yml
# A set CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS replaces the built-in globs; an empty one keeps them.
CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS='ci=nothing/*' expect_route "{\"issue\":9,$route_sfp,\"files\":2,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":1,\"maxStepGroups\":3,$route_pass}" "$route_rd/risk-security/plan.md" "a custom CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS must replace the built-in globs"
CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS=' contract = DOCS/GUIDE/* ;' expect_route "{\"issue\":9,$route_wpp,\"files\":1,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":1,\"maxStepGroups\":3,\"reasons\":[\"SHARED_CONTRACT_CHANGE\"]}" "$route_rd/f1/plan.md" "a custom CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS entry must match case-insensitively"
CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS='  ' expect_route "{\"issue\":9,$route_wpp,\"files\":2,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":1,\"maxStepGroups\":3,\"reasons\":[\"RISK_PATH_SECURITY\"]}" "$route_rd/risk-security/plan.md" "an empty CLAUDE_ISSUE_SINGLE_MODE_RISK_PATHS must keep the built-in globs"
# Topology: four steps without a common path are four groups; steps chained by shared paths are one.
route_plan "$route_rd/independent" 'FILES: 4' 'docs/guide/a.md:1' 'docs/guide/b.md:2' 'docs/guide/c.md:3' 'docs/guide/d.md:4'
expect_route "{\"issue\":9,$route_wpp,\"files\":4,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":4,\"maxStepGroups\":3,\"reasons\":[\"INDEPENDENT_STEPS\"]}" "$route_rd/independent/plan.md" "route must send four independent steps to the work-package planner"
CLAUDE_ISSUE_SINGLE_MODE_MAX_STEP_GROUPS=4 expect_route "{\"issue\":9,$route_sfp,\"files\":4,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":4,\"maxStepGroups\":4,$route_pass}" "$route_rd/independent/plan.md" "route must honour a raised CLAUDE_ISSUE_SINGLE_MODE_MAX_STEP_GROUPS"
route_plan "$route_rd/chained" 'FILES: 4' 'docs/guide/a.md:1,2' 'docs/guide/b.md:2, 3' 'docs/guide/c.md:3,4' 'docs/guide/d.md:4'
expect_route "{\"issue\":9,$route_sfp,\"files\":4,\"maxFiles\":5,\"components\":1,\"maxComponents\":1,\"stepGroups\":1,\"maxStepGroups\":3,$route_pass}" "$route_rd/chained/plan.md" "route must join steps that share a path into one step group"
# AC5/V8: a missing or inconsistent classification fails closed to the work-package planner.
route_unknown() { # <dir> <files JSON> <message>
  expect_route "{\"issue\":9,$route_wpp,\"files\":$2,\"maxFiles\":5,\"components\":null,\"maxComponents\":1,\"stepGroups\":null,\"maxStepGroups\":3,\"reasons\":[\"UNKNOWN_SIGNAL\"]}" "$1/plan.md" "$3"
}
route_plan "$route_rd/no-files-md" 'FILES: 2' 'docs/guide/a.md:1' 'docs/guide/b.md:1'
rm "$route_rd/no-files-md/plan/files.md"
route_unknown "$route_rd/no-files-md" 2 "route must never fast-path a plan without plan/files.md"
route_plan "$route_rd/no-steps-md" 'FILES: 2' 'docs/guide/a.md:1' 'docs/guide/b.md:1'
rm "$route_rd/no-steps-md/plan/steps.md"
route_unknown "$route_rd/no-steps-md" 2 "route must never fast-path a plan without plan/steps.md"
route_plan "$route_rd/bad-row" 'FILES: 2' 'docs/guide/a.md:1' 'docs/guide/b.md:1'
printf '| docs/guide/c.md | 1 |\n' >> "$route_rd/bad-row/plan/files.md"
route_unknown "$route_rd/bad-row" 2 "route must never fast-path a malformed plan/files.md row"
route_plan "$route_rd/no-header" 'FILES: 2' 'docs/guide/a.md:1' 'docs/guide/b.md:1'
printf '| Path | Steps |\n' >> "$route_rd/no-header/plan/files.md"
route_unknown "$route_rd/no-header" 2 "route must never fast-path a plan/files.md with two header lines"
route_plan "$route_rd/count" 'FILES: 3' 'docs/guide/a.md:1' 'docs/guide/b.md:1'
route_unknown "$route_rd/count" 3 "route must never fast-path a row count different from FILES"
route_plan "$route_rd/duplicate" 'FILES: 2' 'docs/guide/a.md:1' 'docs/guide/a.md:1'
route_unknown "$route_rd/duplicate" 2 "route must never fast-path a duplicate path"
ROUTE_STEPS=2 route_plan "$route_rd/step-high" 'FILES: 2' 'docs/guide/a.md:1' 'docs/guide/b.md:3'
route_unknown "$route_rd/step-high" 2 "route must never fast-path a step number above STEPS"
route_plan "$route_rd/step-zero" 'FILES: 2' 'docs/guide/a.md:1' 'docs/guide/b.md:0'
route_unknown "$route_rd/step-zero" 2 "route must never fast-path the step number 0"
route_plan "$route_rd/no-steps" 'FILES: 2' 'docs/guide/a.md:1' 'docs/guide/b.md:1'
printf '# Plan\nFILES: 2\nPLAN_STATUS: READY\n' > "$route_rd/no-steps/plan.md"
route_unknown "$route_rd/no-steps" 2 "route must never fast-path a plan without a STEPS line"
route_plan "$route_rd/not-in-steps" 'FILES: 2' 'docs/guide/a.md:1' 'docs/guide/b.md:1'
printf 'Step 1 changes `docs/guide/a.md`.\n' > "$route_rd/not-in-steps/plan/steps.md"
route_unknown "$route_rd/not-in-steps" 2 "route must never fast-path a path that plan/steps.md does not name"
route_invalid_n=0
for route_value in 'docs/../guide/a.md' 'docs/./a.md' '/docs/a.md' 'C:/docs/a.md' 'docs\guide\a.md' 'docs/guide/' 'docs//a.md' 'docs/a b.md'; do
  route_invalid_n=$((route_invalid_n + 1))
  route_plan "$route_rd/bad-path-$route_invalid_n" 'FILES: 2' 'docs/guide/a.md:1' "$route_value:1"
  route_unknown "$route_rd/bad-path-$route_invalid_n" 2 "route must never fast-path the invalid path '$route_value'"
done
# AC6/V9: several failing predicates at once give the reason codes in the fixed order, whatever the
# row order, and the same input routed three times gives byte-identical output.
route_plan "$route_rd/combined" 'FILES: 6' 'docs/guide/b.md:6' 'docs/guide/a.md:5' 'db/migrations/1.sql:4' 'src/auth/a.sh:3' 'plugins/p/roles/r.md:2' '.github/workflows/ci.yml:1'
route_combined="{\"issue\":9,$route_wpp,\"files\":6,\"maxFiles\":5,\"components\":5,\"maxComponents\":1,\"stepGroups\":6,\"maxStepGroups\":3,\"reasons\":[\"FILES_OVER_LIMIT\",\"MULTI_COMPONENT\",\"RISK_PATH_CI\",\"RISK_PATH_MIGRATION\",\"RISK_PATH_SECURITY\",\"RISK_PATH_WORKFLOW\",\"INDEPENDENT_STEPS\"]}"
expect_route "$route_combined" "$route_rd/combined/plan.md" "route must list every failing code in the fixed order"
for route_run in 1 2 3; do
  run_wp route 9 "$route_rd/combined/plan.md" > "$wp_dir/route-run-$route_run.out" || { echo "route must route the combined plan (run $route_run)" >&2; exit 1; }
done
cmp -s "$wp_dir/route-run-1.out" "$wp_dir/route-run-2.out" && cmp -s "$wp_dir/route-run-1.out" "$wp_dir/route-run-3.out" \
  || { echo "route must give byte-identical output for identical input" >&2; exit 1; }
[[ "$(cat "$wp_dir/route-run-1.out")" == "$route_combined" ]] || { echo "route must print the pinned JSON on every run" >&2; exit 1; }
for route_run in 1 2 3; do
  run_wp route 9 "$route_rd/local/plan.md" > "$wp_dir/route-fast-$route_run.out" || { echo "route must route the fast-path plan (run $route_run)" >&2; exit 1; }
done
cmp -s "$wp_dir/route-fast-1.out" "$wp_dir/route-fast-2.out" && cmp -s "$wp_dir/route-fast-1.out" "$wp_dir/route-fast-3.out" \
  || { echo "route must give byte-identical fast-path output for identical input" >&2; exit 1; }

# AC8/V10: no agent was started by any route call above, the fast path included, and nothing changed.
[[ ! -s "$route_agent_log" ]] || { echo "route must start no herdr, claude or codex agent: $(cat "$route_agent_log")" >&2; exit 1; }
export PATH="$route_saved_path"
[[ "$(git -C "$wp_repo" worktree list | wc -l)" == "$route_worktrees_before" ]] || { echo "route must create no worktree" >&2; exit 1; }
[[ "$(git -C "$wp_repo" branch --list 'issue/9-*' | sort)" == "$route_branches_before" ]] || { echo "route must create no branch" >&2; exit 1; }
[[ "$(git -C "$wp_repo" status --porcelain --untracked-files=all | sort)" == "$route_status_before" ]] \
  || { echo "route must leave the working tree unchanged" >&2; exit 1; }

# [S11][S14] Characterization of the plumbing's negative paths and isolation: usage and missing
# refs are refused before anything is touched, a dirty integration worktree blocks merge and
# finalize, non-forced cleanup keeps unintegrated work, cleanup is idempotent, and unrelated
# branches, worktrees and files survive it. At this point HEAD carries the "integrated" commit and
# only x.txt and .claude/worktrees/workflow/ are untracked.
expect_wp_rc() { # <expected-rc> <message> [args...]
  local rc
  set +e
  run_wp "${@:3}" >/dev/null 2>&1
  rc=$?
  set -e
  [[ "$rc" -eq "$1" ]] || { echo "$2 (exit $1, got $rc)" >&2; exit 1; }
}
expect_wp_rc 64 "work-packages must refuse a call without a command"
expect_wp_rc 64 "work-packages must refuse a non-numeric issue" status abc
expect_wp_rc 64 "work-packages must refuse an unknown command" bogus 9
expect_wp_rc 64 "create must require a base ref and at least one id" create 9 HEAD
expect_wp_rc 2 "create must reject a missing base ref" create 9 no-such-ref e
[[ ! -e "$wp_repo/.claude/worktrees/issue-9/wp-e" ]] || { echo "a rejected create must not add a worktree" >&2; exit 1; }
expect_wp_rc 2 "merge must reject a missing base ref" merge 9 no-such-ref issue/9-wp-e
expect_wp_rc 2 "finalize must require the integration branch" finalize 9 issue/9-topic
[[ "$(git -C "$wp_repo" worktree list | wc -l)" -eq 1 ]] || { echo "refused calls must not leave worktrees behind" >&2; exit 1; }

# Unrelated work that must survive every cleanup of issue 9.
git -C "$wp_repo" branch feature/keep
git -C "$wp_repo" worktree add -q "$wp_dir/other-wt" feature/keep
run_wp create 10 HEAD a >/dev/null
wp_other="$wp_repo/.claude/worktrees/issue-10/wp-a"
[[ -d "$wp_other" ]]

mkdir -p "$wp_repo/.claude/worktrees/workflow/issue-9/packages"
cat > "$wp_repo/.claude/worktrees/workflow/issue-9/packages.ini" <<'EOF'
mode = parallel
issue = 9

[e]
goal = Package e
owns = a.txt
test = true

[f]
goal = Package f
owns = b.txt
test = true
EOF
: > "$wp_repo/.claude/worktrees/workflow/issue-9/packages/wp-e.md"
: > "$wp_repo/.claude/worktrees/workflow/issue-9/packages/wp-f.md"

run_wp create 9 HEAD e f >/dev/null
expect_wp_rc 2 "merge must reject an unknown package branch" merge 9 HEAD issue/9-wp-nope
printf 'e\n' > "$wp_repo/.claude/worktrees/issue-9/wp-e/a.txt"
git -C "$wp_repo/.claude/worktrees/issue-9/wp-e" commit -q -am "feat(e): package e"
printf 'f\n' > "$wp_repo/.claude/worktrees/issue-9/wp-f/b.txt"
git -C "$wp_repo/.claude/worktrees/issue-9/wp-f" commit -q -am "feat(f): package f"
merge_json="$(run_wp merge 9 HEAD issue/9-wp-e issue/9-wp-f)"
[[ "$merge_json" == *'"merged":["issue/9-wp-e","issue/9-wp-f"]'* ]] || { echo "wave e/f must merge cleanly" >&2; exit 1; }
# [S8] A dirty integration worktree (uncommitted file, no merge in progress) blocks merge and finalize.
printf 'stray\n' > "$wp_integration/stray.txt"
expect_wp_rc 5 "merge must refuse a dirty integration worktree" merge 9 HEAD issue/9-wp-e
expect_wp_rc 5 "finalize must refuse a dirty integration worktree" finalize 9 issue/9-topic
[[ -f "$wp_integration/stray.txt" && "$(git -C "$wp_repo" diff --cached --name-only)" == "" ]] || { echo "a refused merge/finalize must not touch anything" >&2; exit 1; }
rm "$wp_integration/stray.txt"
printf 'mode = single\n' > "$wp_repo/.claude/worktrees/workflow/issue-9/packages.ini"

status_json="$(run_wp status 9)"
[[ "$status_json" == *'"branch":"issue/9-integration"'* && "$status_json" == *'"branch":"issue/9-wp-e"'* && "$status_json" != *'issue/10-wp-a'* ]] || { echo "status must list only the issue's own branches" >&2; exit 1; }

# Non-forced cleanup removes clean worktrees and merged package branches, keeps the integration
# branch (it still holds unintegrated work) and never touches another issue or unrelated refs.
cleanup_json="$(run_wp cleanup 9 2>/dev/null)"
[[ "$cleanup_json" == *'"force":false'* ]]
[[ "$cleanup_json" == *'"removedWorktrees":["issue/9-integration","issue/9-wp-e","issue/9-wp-f"]'* ]] || { echo "cleanup must remove clean worktrees (got $cleanup_json)" >&2; exit 1; }
[[ "$cleanup_json" == *'"deletedBranches":["issue/9-wp-e","issue/9-wp-f"]'* ]] || { echo "cleanup must delete merged package branches (got $cleanup_json)" >&2; exit 1; }
[[ "$cleanup_json" == *'"keptBranches":["issue/9-integration"]'* ]] || { echo "cleanup must keep the integration branch unless forced (got $cleanup_json)" >&2; exit 1; }
git -C "$wp_repo" show-ref --verify --quiet refs/heads/issue/9-integration || { echo "integration branch must survive a non-forced cleanup" >&2; exit 1; }
cleanup_again="$(run_wp cleanup 9 2>/dev/null)"
[[ "$cleanup_again" == *'"removedWorktrees":[]'* && "$cleanup_again" == *'"deletedBranches":[]'* && "$cleanup_again" == *'"keptBranches":["issue/9-integration"]'* ]] || { echo "a second cleanup must be a no-op (got $cleanup_again)" >&2; exit 1; }
forced_json="$(run_wp cleanup 9 --force)"
[[ "$forced_json" == *'"deletedBranches":["issue/9-integration"]'* && "$forced_json" == *'"removedWorktrees":[]'* ]] || { echo "forced cleanup must delete the integration branch (got $forced_json)" >&2; exit 1; }
forced_again="$(run_wp cleanup 9 --force)"
[[ "$forced_again" == '{"issue":9,"force":true,"removedWorktrees":[],"keptWorktrees":[],"deletedBranches":[],"keptBranches":[]}' ]] || { echo "a second forced cleanup must be a no-op (got $forced_again)" >&2; exit 1; }
[[ "$(run_wp status 9)" == '{"issue":9,"entries":[]}' ]]

git -C "$wp_repo" show-ref --verify --quiet refs/heads/feature/keep || { echo "cleanup must keep unrelated branches" >&2; exit 1; }
[[ -d "$wp_dir/other-wt" ]] && git -C "$wp_repo" worktree list | grep -F "other-wt" >/dev/null || { echo "cleanup must keep unrelated worktrees" >&2; exit 1; }
git -C "$wp_repo" show-ref --verify --quiet refs/heads/issue/10-wp-a && [[ -d "$wp_other" ]] || { echo "cleanup must keep another issue's package" >&2; exit 1; }
[[ -f "$wp_repo/x.txt" ]] || { echo "cleanup must keep untracked files" >&2; exit 1; }
[[ "$(git -C "$wp_repo" symbolic-ref --short HEAD)" == "issue/9-topic" ]] || { echo "cleanup must not switch branches" >&2; exit 1; }
[[ "$(git -C "$wp_repo" worktree list | wc -l)" -eq 3 ]] || { echo "only the main tree, other-wt and issue-10 must remain" >&2; exit 1; }
[[ "$(run_wp cleanup 10 --force)" == *'"removedWorktrees":["issue/10-wp-a"]'* ]]
[[ -d "$wp_dir/other-wt" && -f "$wp_repo/x.txt" ]] || { echo "cleanup of issue 10 must keep unrelated work too" >&2; exit 1; }

# Issue 163: merge enforces ownership before creating or touching integration.
wp_g="$wp_repo/.claude/worktrees/issue-13/wp-g"
wp_h="$wp_repo/.claude/worktrees/issue-13/wp-h"
wp_13_integration="$wp_repo/.claude/worktrees/issue-13/integration"
run_wp create 13 HEAD g h >/dev/null
expect_wp_rc 2 "merge must require a package manifest" merge 13 HEAD issue/13-wp-g issue/13-wp-h
if git -C "$wp_repo" show-ref --verify --quiet refs/heads/issue/13-integration; then
  echo "missing manifest must not create integration" >&2; exit 1
fi
[[ ! -e "$wp_13_integration" ]]
mkdir -p "$wp_repo/.claude/worktrees/workflow/issue-13/packages"
cat > "$wp_repo/.claude/worktrees/workflow/issue-13/packages.ini" <<'EOF'
mode = parallel
issue = 13

[g]
goal = Package g
owns = dir
test = true

[h]
goal = Package h
owns = h.txt
test = true
EOF
: > "$wp_repo/.claude/worktrees/workflow/issue-13/packages/wp-g.md"
: > "$wp_repo/.claude/worktrees/workflow/issue-13/packages/wp-h.md"

expect_wp_rc 2 "merge must reject a branch from another issue" merge 13 HEAD issue/9-topic
run_wp create 13 HEAD unknown >/dev/null
expect_wp_rc 3 "merge must reject an unknown package" merge 13 HEAD issue/13-wp-unknown
mkdir -p "$wp_g/dir/sub"
printf 'g\n' > "$wp_g/dir/sub/x.sh"
git -C "$wp_g" add dir/sub/x.sh
git -C "$wp_g" commit -q -m "owned directory descendant"
printf 'h\n' > "$wp_h/h.txt"
git -C "$wp_h" add h.txt
git -C "$wp_h" commit -q -m "owned file"
merge_json="$(run_wp merge 13 HEAD issue/13-wp-g issue/13-wp-h)"
[[ "$merge_json" == *'"conflict":false'* && "$merge_json" == *'"merged":["issue/13-wp-g","issue/13-wp-h"]'* ]] || { echo "owned packages must retain merge success shape" >&2; exit 1; }
run_wp cleanup 13 --force >/dev/null

# Fresh packages: a directory prefix without a slash is not ownership.
run_wp create 13 HEAD g h >/dev/null
mkdir -p "$wp_g/dir/sub" "$wp_g/dirx"
printf 'g\n' > "$wp_g/dir/sub/x.sh"
printf 'unowned\n' > "$wp_g/dirx/a"
git -C "$wp_g" add dir dirx
git -C "$wp_g" commit -q -m "directory prefix violation"
printf 'h\n' > "$wp_h/h.txt"
git -C "$wp_h" add h.txt
git -C "$wp_h" commit -q -m "owned file"
expect_ownership_block() {
  local expected="$1" got rc
  shift
  set +e
  got="$(run_wp merge 13 HEAD "$@" 2>/dev/null)"
  rc=$?
  set -e
  [[ "$rc" -eq 7 && "$got" == "$expected" ]] || { echo "ownership gate: expected exit 7 and $expected, got $rc $got" >&2; exit 1; }
}
expect_no_13_integration() {
  if git -C "$wp_repo" show-ref --verify --quiet refs/heads/issue/13-integration; then
    echo "ownership rejection must not create integration branch" >&2; exit 1
  fi
  [[ ! -e "$wp_13_integration" ]] || { echo "ownership rejection must not create integration worktree" >&2; exit 1; }
}
expect_ownership_block '{"issue":13,"blocked":true,"outOfScopePaths":{"g":["dirx/a"]}}' issue/13-wp-g issue/13-wp-h
expect_no_13_integration
printf 'other\n' > "$wp_h/other.txt"
git -C "$wp_h" add other.txt
git -C "$wp_h" commit -q -m "second ownership violation"
expect_ownership_block '{"issue":13,"blocked":true,"outOfScopePaths":{"g":["dirx/a"],"h":["other.txt"]}}' issue/13-wp-g issue/13-wp-h
expect_no_13_integration
expect_ownership_block '{"issue":13,"blocked":true,"outOfScopePaths":{"h":["other.txt"],"g":["dirx/a"]}}' issue/13-wp-h issue/13-wp-g
expect_no_13_integration
run_wp cleanup 13 --force >/dev/null

# A blocked merge must preserve an existing integration branch and clean worktree.
run_wp create 13 HEAD g h >/dev/null
mkdir -p "$wp_g/dir/sub"
printf 'g\n' > "$wp_g/dir/sub/x.sh"
git -C "$wp_g" add dir
git -C "$wp_g" commit -q -m "owned change"
printf 'h\n' > "$wp_h/h.txt"
git -C "$wp_h" add h.txt
git -C "$wp_h" commit -q -m "owned change"
run_wp merge 13 HEAD issue/13-wp-g issue/13-wp-h >/dev/null
integration_before="$(git -C "$wp_repo" rev-parse issue/13-integration)"
mkdir -p "$wp_g/dirx"
printf 'unowned\n' > "$wp_g/dirx/a"
git -C "$wp_g" add dirx
git -C "$wp_g" commit -q -m "unowned follow-up"
expect_ownership_block '{"issue":13,"blocked":true,"outOfScopePaths":{"g":["dirx/a"]}}' issue/13-wp-g issue/13-wp-h
[[ "$(git -C "$wp_repo" rev-parse issue/13-integration)" == "$integration_before" ]] || { echo "blocked merge must preserve integration head" >&2; exit 1; }
[[ -z "$(git -C "$wp_13_integration" status --porcelain --untracked-files=all)" ]] || { echo "blocked merge must leave integration clean" >&2; exit 1; }
run_wp cleanup 13 --force >/dev/null

# Disabling rename detection exposes the unowned source of a move into dir/.
run_wp create 13 HEAD g h >/dev/null
mkdir -p "$wp_g/dir"
git -C "$wp_g" mv a.txt dir/moved.txt
git -C "$wp_g" commit -q -m "move unowned source into owned directory"
expect_ownership_block '{"issue":13,"blocked":true,"outOfScopePaths":{"g":["a.txt"]}}' issue/13-wp-g
expect_no_13_integration
run_wp cleanup 13 --force >/dev/null
for doc in "$plugin_root/roles/implementation-merger.md" "$plugin_root/agents/implementation-merger.md" "$skills/develop-issue/SKILL.md"; do
  grep -Fq 'outOfScopePaths' "$doc" || { echo "$doc must describe ownership blockers" >&2; exit 1; }
done

# [S4] commit: the orchestrator commits a package on behalf of an implementer that does not commit
# itself. Only owned paths are staged, out-of-scope changes block without staging anything, a
# second call is a no-op, the message comes from the report (fallback: the goal) plus trailers.
mkdir -p "$wp_repo/.claude/worktrees/workflow/issue-11"
cat > "$wp_repo/.claude/worktrees/workflow/issue-11/packages.ini" <<'EOF'
mode = parallel
issue = 11

[p]
goal = Add the p feature to the a file
owns = a.txt src/p/
test = true

[q]
goal = Rework b
owns = b.txt
test = true
EOF
run_wp create 11 HEAD p q >/dev/null
wp_p="$wp_repo/.claude/worktrees/issue-11/wp-p"
wp_q="$wp_repo/.claude/worktrees/issue-11/wp-q"
report_p="$wp_dir/report-p.md"
report_q="$wp_dir/report-q.md"
printf 'notes\r\nIMPLEMENTATION_STATUS: BLOCKED\r\nCOMMIT_MESSAGE: feat(p): old\r\nIMPLEMENTATION_STATUS: READY_FOR_MERGE\r\nCOMMIT_MESSAGE:   feat(p): add the p feature  \r\n' > "$report_p"
printf 'IMPLEMENTATION_STATUS: READY_FOR_MERGE\n' > "$report_q"
expect_wp_rc 3 "commit must reject an unknown package id" commit 11 nope --report "$report_p"
expect_wp_rc 64 "commit must require --report" commit 11 p
expect_wp_rc 2 "commit must require an existing report" commit 11 p --report "$wp_dir/no-report.md"
printf 'IMPLEMENTATION_STATUS: READY_FOR_MERGE\nIMPLEMENTATION_STATUS: BLOCKED\n' > "$wp_dir/report-blocked.md"
expect_wp_rc 5 "commit must refuse a report that is not READY_FOR_MERGE" commit 11 p --report "$wp_dir/report-blocked.md"
p_head="$(git -C "$wp_p" rev-parse HEAD)"
printf 'p\n' > "$wp_p/a.txt"
mkdir -p "$wp_p/src/p"
printf 'new\n' > "$wp_p/src/p/new.txt"
printf 'stray\n' > "$wp_p/b.txt"
printf 'x\n' > "$wp_p/sp ace.txt"
set +e
scope_json="$(run_wp commit 11 p --report "$report_p" 2>/dev/null)"
rc=$?
set -e
[[ "$rc" -eq 7 ]] || { echo "commit must exit 7 on out-of-scope changes (got $rc)" >&2; exit 1; }
[[ "$scope_json" == '{"issue":11,"package":"p","blocked":true,"outOfScopePaths":["b.txt","sp ace.txt"]}' ]] || { echo "commit must list out-of-scope paths unquoted (got $scope_json)" >&2; exit 1; }
[[ "$(git -C "$wp_p" rev-parse HEAD)" == "$p_head" && -z "$(git -C "$wp_p" diff --cached --name-only)" ]] || { echo "a blocked commit must neither commit nor stage" >&2; exit 1; }
git -C "$wp_p" checkout -q -- b.txt
rm "$wp_p/sp ace.txt"
commit_json="$(run_wp commit 11 p --report "$report_p" --trailer "Co-Authored-By: Bot <bot@example.com>" --trailer "Refs: #11")"
p_commit="$(git -C "$wp_p" rev-parse HEAD)"
[[ "$commit_json" == "{\"issue\":11,\"package\":\"p\",\"committed\":true,\"commit\":\"$p_commit\"}" && "$p_commit" != "$p_head" ]] || { echo "commit must commit the package (got $commit_json)" >&2; exit 1; }
[[ "$(git -C "$wp_p" diff-tree --no-commit-id --name-only -r HEAD | tr '\n' ' ')" == "a.txt src/p/new.txt " ]] || { echo "commit must commit exactly the owned paths" >&2; exit 1; }
[[ "$(git -C "$wp_p" log -1 --format=%B)" == $'feat(p): add the p feature\n\nCo-Authored-By: Bot <bot@example.com>\nRefs: #11' ]] || { echo "commit message must be the last COMMIT_MESSAGE plus trailers (got $(git -C "$wp_p" log -1 --format=%B))" >&2; exit 1; }
[[ -z "$(git -C "$wp_p" status --porcelain --untracked-files=all)" ]] || { echo "commit must leave the package worktree clean" >&2; exit 1; }
again_json="$(run_wp commit 11 p --report "$report_p")"
[[ "$again_json" == "{\"issue\":11,\"package\":\"p\",\"committed\":false,\"commit\":\"$p_commit\"}" && "$(git -C "$wp_p" rev-parse HEAD)" == "$p_commit" ]] || { echo "a second commit must be a no-op (got $again_json)" >&2; exit 1; }
printf 'q\n' > "$wp_q/b.txt"
run_wp commit 11 q --report "$report_q" >/dev/null
[[ "$(git -C "$wp_q" log -1 --format=%s)" == "feat(wp-q): Rework b" ]] || { echo "commit must fall back to the goal as message" >&2; exit 1; }
git -C "$wp_q" switch -q -c elsewhere
expect_wp_rc 2 "commit must refuse a package worktree on the wrong branch" commit 11 q --report "$report_q"
git -C "$wp_q" switch -q issue/11-wp-q
run_wp cleanup 11 --force >/dev/null
git -C "$wp_repo" branch -D elsewhere >/dev/null
rm -rf "$wp_repo/.claude/worktrees/workflow/issue-11"
expect_wp_rc 3 "commit must reject a package of a single-mode manifest" commit 9 a --report "$report_q"

# Issue #119: timing tooling self-test. The clock shim and the timing harness live outside the
# tests/test-*.sh glob (tooling, no CI job of their own) and are proven here.
tt_shim="$plugin_root/tests/fakes/clock/sleep"
tt_profile="$plugin_root/tests/timing/profile-tests.sh"
for tt_file in "$tt_shim" "$tt_profile"; do
  [[ -f "$tt_file" && -x "$tt_file" ]] || { echo "$tt_file must exist and be executable (issue #119)" >&2; exit 1; }
  tt_rel="${tt_file#"$plugin_root/"}"
  [[ "$(git -C "$plugin_root" ls-files -s "$tt_rel" | cut -d' ' -f1)" == 100755 ]] \
    || { echo "$tt_rel must be committed with mode 100755 (issue #119)" >&2; exit 1; }
done
tt_dir="$(fixture_tmpdir claude-timing-test)"
trap 'rm -rf "$skills_corpus_dir" "$rq_dir" "$ol_dir" "$mock_dir" "$close_mock_dir" "$gate_mock_dir" "$wp_dir" "$tt_dir" || true' EXIT
# (a) the shim logs each requested interval verbatim, returns 0 at once and rejects a non-number.
tt_start=$SECONDS
FAKE_SLEEP_LOG="$tt_dir/sleeps" bash "$tt_shim" 0.100 || { echo "the clock shim must accept 0.100 (issue #119)" >&2; exit 1; }
FAKE_SLEEP_LOG="$tt_dir/sleeps" bash "$tt_shim" 1 || { echo "the clock shim must accept 1 (issue #119)" >&2; exit 1; }
FAKE_SLEEP_LOG="$tt_dir/sleeps" bash "$tt_shim" 5 || { echo "the clock shim must accept 5 (issue #119)" >&2; exit 1; }
(( SECONDS - tt_start < 5 )) || { echo "the clock shim must return without waiting (issue #119)" >&2; exit 1; }
[[ "$(cat "$tt_dir/sleeps")" == $'0.100\n1\n5' ]] || { echo "the clock shim must log each argument as one line, got '$(cat "$tt_dir/sleeps")' (issue #119)" >&2; exit 1; }
tt_rc=0; FAKE_SLEEP_LOG="$tt_dir/sleeps" bash "$tt_shim" abc 2>/dev/null || tt_rc=$?
[[ "$tt_rc" -eq 64 && "$(grep -c . "$tt_dir/sleeps")" -eq 3 ]] || { echo "the clock shim must reject 'abc' with 64 without logging, got $tt_rc (issue #119)" >&2; exit 1; }
# (b) the harness against throw-away tests: pass, fail, flaky (fails only on its second run).
printf '#!/usr/bin/env bash\nset -euo pipefail\nexit 0\n' >"$tt_dir/test-pass.sh"
printf '#!/usr/bin/env bash\nset -euo pipefail\necho broken\nexit 1\n' >"$tt_dir/test-fail.sh"
cat >"$tt_dir/test-flaky.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
n=\$(( \$(cat "$tt_dir/flaky-count" 2>/dev/null || echo 0) + 1 ))
echo "\$n" >"$tt_dir/flaky-count"
[[ "\$n" -ne 2 ]]
EOF
tt_rc=0
tt_out="$(bash "$tt_profile" --runs 3 --json "$tt_dir/out.json" "$tt_dir/test-pass.sh" "$tt_dir/test-fail.sh" "$tt_dir/test-flaky.sh" 2>"$tt_dir/err")" || tt_rc=$?
[[ "$tt_rc" -eq 1 ]] || { echo "profile-tests.sh with a failing run must exit 1, got $tt_rc (issue #119)" >&2; exit 1; }
grep -Fq 'test-fail.sh run 1/3 failed (exit 1)' "$tt_dir/err" || { echo "profile-tests.sh must report a failed run on stderr (issue #119)" >&2; exit 1; }
grep -Fxq '| file | runs | median ms | p95 ms | min ms | max ms | failed runs |' <<<"$tt_out" || { echo "profile-tests.sh must print the table header (issue #119)" >&2; exit 1; }
for tt_row in 'test-pass.sh 0' 'test-fail.sh 3' 'test-flaky.sh 1'; do
  tt_name="${tt_row% *}" tt_failed="${tt_row#* }"
  grep -Eq "^\| $tt_name \| 3 \| [0-9]+ \| [0-9]+ \| [0-9]+ \| [0-9]+ \| $tt_failed \|$" <<<"$tt_out" \
    || { echo "profile-tests.sh must list $tt_name with 3 runs and $tt_failed failed runs (issue #119)" >&2; exit 1; }
done
tt_medians="$(grep -E '^\| test-' <<<"$tt_out" | awk -F'|' '{ gsub(/ /, "", $4); print $4 }')"
[[ "$(grep -c . <<<"$tt_medians")" -eq 3 && "$tt_medians" == "$(sort -nr <<<"$tt_medians")" ]] \
  || { echo "profile-tests.sh must sort the table by median descending, got $(tr '\n' ' ' <<<"$tt_medians") (issue #119)" >&2; exit 1; }
grep -Eq '^sum of medians: [0-9]+ ms$' <<<"$tt_out" && grep -Eq '^critical path: [0-9]+ ms \(test-[a-z]+\.sh\)$' <<<"$tt_out" \
  || { echo "profile-tests.sh must print the sum of medians and the critical path (issue #119)" >&2; exit 1; }
jq -e 'type == "array" and length == 3
  and all(.[]; (.median | type) == "number" and (.p95 | type) == "number" and (.failedRuns | type) == "number")
  and ([.[] | {(.file): .failedRuns}] | add) == {"test-pass.sh": 0, "test-fail.sh": 3, "test-flaky.sh": 1}' \
  "$tt_dir/out.json" >/dev/null || { echo "profile-tests.sh --json must write median/p95/failedRuns per file (issue #119)" >&2; exit 1; }
[[ "$(grep -Ec '^platform: .+; bash [0-9].*; .+; .+ CPUs$' <<<"$tt_out")" -eq 1 ]] \
  || { echo "profile-tests.sh must print exactly one platform line (issue #132)" >&2; exit 1; }
grep -Fxq 'runs per file: 3' <<<"$tt_out" \
  || { echo "profile-tests.sh must print the runs-per-file line (issue #132)" >&2; exit 1; }
awk '/^platform: / { platform_line = NR } /^\| file \| runs \|/ { table_line = NR } END { exit !(platform_line > 0 && table_line > platform_line) }' <<<"$tt_out" \
  || { echo "profile-tests.sh must print the platform line before the table header (issue #132)" >&2; exit 1; }
jq -e 'all(.[]; (.platform | type) == "string" and (.platform | length) > 0)' "$tt_dir/out.json" >/dev/null \
  || { echo "profile-tests.sh --json must write a non-empty platform string per file (issue #132)" >&2; exit 1; }
tt_rc=0; bash "$tt_profile" --runs 2 "$tt_dir/test-pass.sh" >/dev/null 2>&1 || tt_rc=$?
[[ "$tt_rc" -eq 64 ]] || { echo "profile-tests.sh --runs 2 must exit 64, got $tt_rc (issue #119)" >&2; exit 1; }
tt_rc=0; tt_out="$(bash "$tt_profile" --runs 3 "$tt_dir/test-pass.sh" 2>/dev/null)" || tt_rc=$?
[[ "$tt_rc" -eq 0 && "$tt_out" == *'| test-pass.sh | 3 |'* ]] || { echo "profile-tests.sh with only passing runs must exit 0, got $tt_rc (issue #119)" >&2; exit 1; }

# Issue #119: the test-only timing overrides never change a production default, and no script
# references the clock shim. The strings are pinned exactly; never change a default to pass this.
# The wait round (120000, formerly 300000) and the report grace (15000) were changed
# deliberately by issue #134 together with the default of CLAUDE_ISSUE_HERDR_MAX_WAIT_ROUNDS (15).
for tt_pin in 'herdr-agent.sh|CLAUDE_ISSUE_HERDR_WAIT_MS:-120000' 'herdr-agent.sh|CLAUDE_ISSUE_HERDR_BUSY_POLL_MS:-5000' \
    'herdr-agent.sh|CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS:-15000' \
    'herdr-agent.sh|CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS:-2000' 'atomic-pr.sh|CLAUDE_ISSUE_CI_TIMEOUT_SECONDS:-1800' \
    'atomic-pr.sh|CLAUDE_ISSUE_CI_POLL_SECONDS:-30' 'dev-server.sh|CLAUDE_ISSUE_DEV_SERVER_TIMEOUT_MS:-60000'; do
  grep -Fq -- "\${${tt_pin#*|}}" "$scripts/${tt_pin%%|*}" \
    || { echo "${tt_pin%%|*} must keep the production default \${${tt_pin#*|}} (issue #119)" >&2; exit 1; }
done
if grep -rlE 'fakes/clock|FAKE_SLEEP_LOG' "$scripts" >/dev/null; then
  echo "no production script may reference the clock shim: $(grep -rlE 'fakes/clock|FAKE_SLEEP_LOG' "$scripts" | tr '\n' ' ') (issue #119)" >&2; exit 1
fi

# CI runs the deterministic regression (this test), every Herdr integration test against the fake
# (the glob keeps a new tests/test-herdr-*.sh from being forgotten), the self-skipping smoke test
# and the manifest validation, so the suite the README lists is the suite that gates a merge.
ci="$plugin_root/../../.github/workflows/ci.yml"
[[ -f "$ci" ]] || { echo "missing $ci" >&2; exit 1; }
grep -Fq 'bash plugins/issue-workflow/tests/test-issue-workflow.sh' "$ci" || { echo "CI must run the contract test" >&2; exit 1; }
grep -Fq 'plugins/issue-workflow/tests/test-herdr*.sh' "$ci" || { echo "CI must run every tests/test-herdr*.sh" >&2; exit 1; }
grep -Fq 'bash plugins/issue-workflow/tests/test-herdr-smoke.sh' "$ci" || { echo "CI must run the self-skipping smoke test" >&2; exit 1; }
grep -Fq 'claude plugin validate ./plugins/issue-workflow --strict' "$ci" || { echo "CI must validate the plugin manifest" >&2; exit 1; }
for t in tests/test-*.sh; do
  [[ -x "$t" ]] || { echo "$t must be executable" >&2; exit 1; }
  grep -Fq 'set -euo pipefail' "$t" || { echo "$t must fail fast" >&2; exit 1; }
done

# CI runs every check in its own parallel job (issue #77): each non-Herdr test exactly once, every
# Herdr test as one matrix job of its own, and the aggregate job `required` as the single gate.
for name in test-issue-workflow.sh test-herdr-smoke.sh test-profiles.sh test-codex-auth.sh test-dev-server.sh test-workflow-summary.sh test-select-issue.sh; do
  n="$(grep -Fc "bash plugins/issue-workflow/tests/$name" "$ci" || true)"
  [[ "$n" == 1 ]] || { echo "CI must run $name exactly once (found $n)" >&2; exit 1; }
done
for t in tests/test-*.sh; do
  name="${t#tests/}"
  case "$name" in test-herdr-smoke.sh) ;; test-herdr*.sh) continue ;; esac
  grep -Fq "bash plugins/issue-workflow/tests/$name" "$ci" || { echo "CI must run $name (neither a job of its own nor matched by the Herdr glob)" >&2; exit 1; }
done
for literal in 'fail-fast: false' 'fromJSON(needs.herdr-discover.outputs.tests)' 'bash "plugins/issue-workflow/tests/${{ matrix.test }}"' \
    '*/test-herdr-smoke.sh) continue' 'claude plugin validate .' '$1 != "100755"' '$1 != "i/lf"' \
    'if: always()' 'bash .github/scripts/ci-required.sh' 'NEEDS_JSON: ${{ toJSON(needs) }}' \
    'needs: [release-guard, contract, herdr-discover, herdr, herdr-smoke, profiles, codex-auth, dev-server, workflow-summary, select-issue, manifest, hygiene]'; do
  grep -Fq -- "$literal" "$ci" || { echo "CI must contain: $literal" >&2; exit 1; }
done
grep -Eq '^  required:$' "$ci" || { echo "CI must define the aggregate job required" >&2; exit 1; }
grep -Fxq '    name: required' "$ci" || { echo "the aggregate job must keep name: required (#285)" >&2; exit 1; }
# Release-only pipeline (#285): the first job release-guard decides through
# .github/scripts/ci-release-guard.sh whether this run is the release run; every
# other job except required is gated on its output, so an issue PR into master,
# a fork, a draft or a dispatch off master skips every test job and required
# fails closed (skipped needs fail).
grep -Eq '^  release-guard:$' "$ci" || { echo "CI must define the job release-guard (#285)" >&2; exit 1; }
for literal in 'release: ${{ steps.guard.outputs.release }}' \
    'id: guard' 'run: bash .github/scripts/ci-release-guard.sh' 'sparse-checkout: .github/scripts' \
    'EVENT_NAME: ${{ github.event_name }}' 'REF_NAME: ${{ github.ref_name }}' \
    'HEAD_SHA: ${{ github.sha }}' 'CANDIDATE: ${{ inputs.candidate }}' \
    'bash plugins/issue-workflow/tests/test-release-pr.sh'; do
  grep -Fq -- "$literal" "$ci" || { echo "CI must contain: $literal (#285, #502)" >&2; exit 1; }
done
# #502: HEAD_SHA/CANDIDATE reach both the guard and required (candidate binding of ci-required.sh);
# no PR_* input is left, since no pull_request event starts CI any more.
[[ "$(grep -Fc 'HEAD_SHA: ${{ github.sha }}' "$ci")" == 2 \
  && "$(grep -Fc 'CANDIDATE: ${{ inputs.candidate }}' "$ci")" == 2 ]] \
  || { echo "CI must pass HEAD_SHA and CANDIDATE to release-guard and required (#502)" >&2; exit 1; }
! grep -Eq '^ +PR_[A-Z_]+: ' "$ci" || { echo "CI must not pass pull-request inputs any more (#502)" >&2; exit 1; }
ci_gates="$(awk -v gate="if: needs.release-guard.outputs.release == 'true'" '
  /^jobs:/ { j = 1; next }
  j && /^[^ #]/ { j = 0 }
  !j { next }
  /^  [a-z0-9-]+:$/ { if (job != "") print job, gated, needs; job = $1; sub(/:$/, "", job); gated = 0; needs = 0; next }
  job != "" && index($0, "    " gate) == 1 && length($0) == length(gate) + 4 { gated = 1 }
  job != "" && /^    needs:/ { needs = 1 }
  END { if (job != "") print job, gated, needs }' "$ci")"
while read -r ci_job ci_gated ci_has_needs; do
  case "$ci_job" in
    release-guard) [[ "$ci_gated" == 0 && "$ci_has_needs" == 0 ]] || { echo "release-guard must be ungated and need nothing (#285)" >&2; exit 1; } ;;
    required) [[ "$ci_gated" == 0 ]] || { echo "required must not be gated on the release guard (#285)" >&2; exit 1; } ;;
    *) [[ "$ci_gated" == 1 && "$ci_has_needs" == 1 ]] || { echo "CI test job $ci_job must need release-guard and carry if: needs.release-guard.outputs.release == 'true' (#285)" >&2; exit 1; } ;;
  esac
done <<<"$ci_gates"
[[ "$(grep -Fxc '    needs: release-guard' "$ci")" == "$(( $(wc -l <<<"$ci_gates") - 3 ))" ]] \
  || { echo "every test job except herdr must carry needs: release-guard (#285)" >&2; exit 1; }
grep -Fxq '      - release-guard' "$ci" && grep -Fxq '      - herdr-discover' "$ci" \
  || { echo "herdr must use the block-list needs release-guard and herdr-discover (#285)" >&2; exit 1; }
[[ "$(grep -Ec '^    needs: \[' "$ci")" == 1 ]] || { echo "only required may carry a flow-list needs: [ (#285)" >&2; exit 1; }
unset ci_gates ci_gated ci_has_needs
ci_required="$plugin_root/../../.github/scripts/ci-required.sh"
[[ -f "$ci_required" ]] || { echo "missing $ci_required" >&2; exit 1; }
[[ "$(git -C "$plugin_root" ls-files -s ../../.github/scripts/ci-required.sh | cut -d' ' -f1)" == 100755 ]] || { echo "ci-required.sh must be executable in git" >&2; exit 1; }
expect_required() { # <expected-rc> <needs-json> <description> [expected output line]
  local rc=0 out
  out="$(NEEDS_JSON="$2" bash "$ci_required" 2>&1)" || rc=$?
  [[ "$rc" == "$1" ]] || { echo "ci-required.sh: $3 (expected $1, got $rc): $out" >&2; exit 1; }
  [[ -z "${4:-}" ]] || grep -Fxq -- "$4" <<<"$out" || { echo "ci-required.sh: $3 must print '$4': $out" >&2; exit 1; }
}
expect_required 0 '{"contract":{"result":"success"},"herdr":{"result":"success"},"required-a":{"result":"success"}}' "all-success must pass" "all 3 required jobs succeeded"
expect_required 1 '{"contract":{"result":"success"},"herdr":{"result":"failure"},"profiles":{"result":"success"}}' "a failed matrix case among successes must fail" "herdr: failure"
expect_required 1 '{"contract":{"result":"cancelled"},"herdr":{"result":"success"}}' "a cancelled job must fail" "contract: cancelled"
expect_required 1 '{"herdr-discover":{"result":"failure"},"herdr":{"result":"skipped"}}' "a skipped job must fail" "herdr: skipped"
expect_required 1 '{}' "an empty needs object must fail"
expect_required 1 'not json' "input that is no JSON object must fail"
# Release guard (#286, dispatch-only since #502): with the integration branch configured only a
# commit-bound dispatch (candidate == run commit) on develop, or on master, passes.
release_ok='{"contract":{"result":"success"}}'
release_sha=0123456789abcdef0123456789abcdef01234567
release_env() { env RELEASE_HEAD_REF=develop RELEASE_BASE_REF=master NEEDS_JSON="$release_ok" "$@" bash "$ci_required" 2>&1; }
out="$(release_env EVENT_NAME=workflow_dispatch REF_NAME=develop HEAD_SHA="$release_sha" CANDIDATE="$release_sha")" \
  || { echo "ci-required.sh: a commit-bound dispatch on develop must pass: $out" >&2; exit 1; }
out="$(release_env EVENT_NAME=workflow_dispatch REF_NAME=master HEAD_SHA="$release_sha" CANDIDATE=)" \
  || { echo "ci-required.sh: a dispatch on master with an empty candidate must pass: $out" >&2; exit 1; }
for release_case in "pull_request develop $release_sha pull_request runs carry no release gate evidence" \
    "push develop $release_sha event push carries no release gate evidence" \
    "workflow_dispatch issue/1-x $release_sha dispatch on issue/1-x is not a release ref" \
    "workflow_dispatch develop - candidate '' is not a 40-hex commit" \
    "workflow_dispatch develop fedcba9876543210fedcba9876543210fedcba98 does not match the run commit"; do
  read -r release_event release_ref release_cand release_msg <<<"$release_case"
  [[ "$release_cand" == - ]] && release_cand=
  rc=0; out="$(release_env EVENT_NAME="$release_event" REF_NAME="$release_ref" HEAD_SHA="$release_sha" CANDIDATE="$release_cand")" || rc=$?
  [[ "$rc" == 1 ]] && grep -Fq -- "$release_msg" <<<"$out" \
    || { echo "ci-required.sh: $release_event on $release_ref (candidate '$release_cand') must fail closed with '$release_msg' (got $rc): $out" >&2; exit 1; }
done
unset release_case release_event release_ref release_cand release_msg
out="$(RELEASE_HEAD_REF= EVENT_NAME=pull_request NEEDS_JSON="$release_ok" bash "$ci_required" 2>&1)" || { echo "ci-required.sh: an empty release guard must stay legacy: $out" >&2; exit 1; }
# #502: CI is dispatch-only. The on: block carries workflow_dispatch with the required input
# candidate and neither pull_request: nor push:.
ci_on="$(awk '/^on:/{o=1; next} o && /^[^ #]/{o=0} o' "$ci")"
grep -Eq '^  workflow_dispatch:' <<<"$ci_on" && ! grep -Eq '^  (pull_request|pull_request_target|push):' <<<"$ci_on" \
  && grep -Eq '^      candidate:$' <<<"$ci_on" && grep -Fq 'required: true' <<<"$ci_on" \
  || { echo "CI must be dispatch-only with the required input candidate (no pull_request:/push: in on:) (#502)" >&2; exit 1; }
! grep -Eq '^ *(pull_request|push):' "$ci" || { echo "CI must not carry a pull_request: or push: trigger anywhere (#502)" >&2; exit 1; }
for literal in 'RELEASE_HEAD_REF: ${{ vars.ISSUE_WORKFLOW_INTEGRATION_BRANCH }}' 'RELEASE_BASE_REF: master'; do
  grep -Fq -- "$literal" "$ci" || { echo "CI must contain: $literal" >&2; exit 1; }
done
# #502: release-attest.yml is the cheap dispatch-only alternative: it attests a local full-gate PASS
# for the candidate through ci-local-attest.sh in the job required (check name required, so the
# master ruleset stays satisfied) and runs no test job.
attest="$plugin_root/../../.github/workflows/release-attest.yml"
[[ -f "$attest" ]] || { echo "missing $attest (#502)" >&2; exit 1; }
attest_on="$(awk '/^on:/{o=1; next} o && /^[^ #]/{o=0} o' "$attest")"
grep -Fxq 'name: release-attest' "$attest" && grep -Eq '^  workflow_dispatch:' <<<"$attest_on" \
  && ! grep -Eq '^ *(pull_request|pull_request_target|push):' "$attest" && grep -Eq '^      candidate:$' <<<"$attest_on" \
  || { echo "release-attest.yml must be dispatch-only with the input candidate (#502)" >&2; exit 1; }
for literal in 'run: bash .github/scripts/ci-local-attest.sh' 'run: bash .github/scripts/ci-release-guard.sh' \
    'CANDIDATE: ${{ inputs.candidate }}' 'HEAD_SHA: ${{ github.sha }}' 'GUARD_RESULT: ${{ needs.release-guard.result }}'; do
  grep -Fq -- "$literal" "$attest" || { echo "release-attest.yml must contain: $literal (#502)" >&2; exit 1; }
done
attest_jobs="$(awk '/^jobs:/{j=1; next} j && /^[^ #]/{j=0} j && /^  [a-z0-9-]+:$/{sub(/^  /,""); sub(/:$/,""); print}' "$attest" | tr '\n' ' ')"
[[ "$attest_jobs" == 'release-guard required ' ]] || { echo "release-attest.yml must define only the jobs release-guard and required, got: $attest_jobs (#502)" >&2; exit 1; }
grep -Fxq '    name: required' "$attest" || { echo "release-attest.yml job required must keep name: required (#502)" >&2; exit 1; }
! grep -Eq 'plugins/issue-workflow/tests/|parallel-gate\.sh|wsl-gate\.sh' "$attest" \
  || { echo "release-attest.yml must run no test job (#502)" >&2; exit 1; }
[[ "$(cd "$plugin_root/../.." && git ls-files -s -- .github/scripts/ci-local-attest.sh | cut -d' ' -f1)" == 100755 ]] \
  || { echo ".github/scripts/ci-local-attest.sh must be committed with mode 100755 (#502)" >&2; exit 1; }
unset attest attest_on attest_jobs ci_on release_sha
unset -f release_env
# ISSUE-146: CI is startable on master by manual dispatch, still without a push trigger.
grep -Eq '^  workflow_dispatch:' "$ci" && ! grep -Eq '^  push:' "$ci" \
  || { echo "CI must offer a workflow_dispatch trigger and no push trigger (ISSUE-146)" >&2; exit 1; }
# ISSUE-146: the aggregate gate `required` needs every other top-level job.
# The needs: line is read from the required job block itself (#285: other jobs carry needs too).
ci_needs="$(awk '/^  required:$/{r=1; next} r && /^  [^ ]/{r=0} r && /^    needs: \[/{print; exit}' "$ci")"
[[ -n "$ci_needs" ]] || { echo "CI job required must list its needs (ISSUE-146)" >&2; exit 1; }
[[ " $(sed 's/.*\[//; s/\].*//; s/,/ /g' <<<"$ci_needs") " == *" release-guard "* ]] || { echo "CI job required must need release-guard (#285)" >&2; exit 1; }
for ci_job in $(awk '/^jobs:/{j=1; next} j && /^[^ #]/{j=0} j && /^  [a-z0-9-]+:$/{sub(/^  /,""); sub(/:$/,""); print}' "$ci"); do
  [[ "$ci_job" == required ]] && continue
  [[ " $(sed 's/.*\[//; s/\].*//; s/,/ /g' <<<"$ci_needs") " == *" $ci_job "* ]] || { echo "CI job required must need $ci_job (ISSUE-146)" >&2; exit 1; }
done
# ISSUE-146: every test script ci.yml references exists.
for ci_test in $(grep -oE 'plugins/issue-workflow/tests/test-[A-Za-z0-9_-]+\.sh' "$ci" | sort -u); do
  [[ -f "$plugin_root/../../$ci_test" ]] || { echo "CI references missing test script $ci_test (ISSUE-146)" >&2; exit 1; }
done
# ISSUE-146: the CI hygiene rule runs locally too, so a checkout with core.fileMode=false catches a
# missing executable bit before CI does.
ci_mode_missing="$(cd "$plugin_root/../.." && git ls-files -s plugins/*/scripts plugins/*/tests herdr-plugins/*/bin .github/scripts | awk '$1 != "100755" {print $4}')"
[[ -z "$ci_mode_missing" ]] || { echo "scripts and tests without executable bit in git (ISSUE-146): $ci_mode_missing" >&2; exit 1; }
# #285: the release guard, the ruleset reader and the release-PR script and test are committed executable.
for ci_exec in .github/scripts/ci-release-guard.sh .github/scripts/rulesets.sh plugins/issue-workflow/scripts/release-pr.sh plugins/issue-workflow/tests/test-release-pr.sh; do
  [[ "$(cd "$plugin_root/../.." && git ls-files -s -- "$ci_exec" | cut -d' ' -f1)" == 100755 ]] \
    || { echo "$ci_exec must be committed with mode 100755 (#285)" >&2; exit 1; }
done
unset ci_exec
unset ci_needs ci_job ci_test ci_mode_missing
unset release_ok head_ref base_ref refs
unset -f expect_required

# ISSUE-072: the README documents both ways to avoid routine permission prompts (Herdr profile mode
# `auto` and version-free allow rules), recommends the `ci` full-gate mode, marks local runtimes as
# platform-specific, and none of these sections names a permission bypass.
perm_section() { # <file> <heading>: the section body up to the next heading of level 1-3; empty when missing
  awk -v h="$2" '$0==h{f=1;next} f&&/^(#|##|###) /{f=0} f' "$1"
}
perm_docs_ok() { # <plugin-readme> <profiles-readme>
  local prompts gate profiles needle
  prompts="$(perm_section "$1" '### Avoiding routine permission prompts')"
  gate="$(perm_section "$1" '### Recommended full-gate mode and local runtimes')"
  profiles="$(perm_section "$2" '### Permission prompts')"
  [[ -n "$prompts" ]] || { echo "ISSUE-072: missing section 'Avoiding routine permission prompts' in $1" >&2; return 1; }
  for needle in 'mode = auto' '```ini' '```json' '"allow"' 'issue-workflow/*/scripts/' '.claude/worktrees/workflow/**'; do
    grep -Fq -- "$needle" <<<"$prompts" || { echo "ISSUE-072: prompts section of $1 lacks '$needle'" >&2; return 1; }
  done
  if grep -E 'Bash\(|Read\(' <<<"$prompts" | grep -E '[0-9]+\.[0-9]+\.[0-9]+' >/dev/null; then
    echo "ISSUE-072: an allow rule in $1 names a plugin version" >&2; return 1
  fi
  for needle in 'CLAUDE_ISSUE_CI_CHECK' '`ci`' 'platform-specific'; do
    grep -Fq -- "$needle" <<<"$gate" || { echo "ISSUE-072: full-gate section of $1 lacks '$needle'" >&2; return 1; }
  done
  for needle in 'mode = auto' '--permission-mode auto'; do
    grep -Fq -- "$needle" <<<"$profiles" || { echo "ISSUE-072: 'Permission prompts' section of $2 lacks '$needle'" >&2; return 1; }
  done
  if printf '%s\n%s\n%s\n' "$prompts" "$gate" "$profiles" | grep -Ei 'dangerously|bypassPermissions|skip-permissions|bypass-hook-trust' >/dev/null; then
    echo "ISSUE-072: a permission-prompt section names a permission bypass" >&2; return 1
  fi
}
perm_plugin_readme="$plugin_root/README.md"
perm_profiles_readme="$plugin_root/../../herdr-plugins/issue-workflow-profiles/README.md"
perm_docs_ok "$perm_plugin_readme" "$perm_profiles_readme" || exit 1
perm_dir="$(fixture_tmpdir claude-perm-test)"
# (a) a bypass flag inside the prompts section must fail
awk '{print} $0=="### Avoiding routine permission prompts"{print "Run claude --dangerously-skip-permissions."}' "$perm_plugin_readme" >"$perm_dir/bypass.md"
if perm_docs_ok "$perm_dir/bypass.md" "$perm_profiles_readme" 2>/dev/null; then
  echo "ISSUE-072: a bypass flag in the prompts section must fail" >&2; rm -rf "$perm_dir"; exit 1
fi
# (b) a versioned allow rule must fail
sed 's#issue-workflow/\*/scripts/#issue-workflow/0.9.0/scripts/#' "$perm_plugin_readme" >"$perm_dir/versioned.md"
if perm_docs_ok "$perm_dir/versioned.md" "$perm_profiles_readme" 2>/dev/null; then
  echo "ISSUE-072: an allow rule with a plugin version must fail" >&2; rm -rf "$perm_dir"; exit 1
fi
# (b2) an extra versioned rule next to the version-free one must fail on the version check itself
awk '{print} /"Bash\(bash .*issue-workflow\/\*\/scripts\/\*\)",/{print "      \"Bash(bash *.claude/plugins/cache/devtools/issue-workflow/0.9.0/scripts/*)\","}' "$perm_plugin_readme" >"$perm_dir/extra-versioned.md"
perm_err="$(perm_docs_ok "$perm_dir/extra-versioned.md" "$perm_profiles_readme" 2>&1)" && {
  echo "ISSUE-072: an additional versioned allow rule must fail" >&2; rm -rf "$perm_dir"; exit 1; }
grep -Fq 'names a plugin version' <<<"$perm_err" || { echo "ISSUE-072: versioned rule must fail on the version check: $perm_err" >&2; rm -rf "$perm_dir"; exit 1; }
# (c) a full-gate section without 'platform-specific' must fail
sed 's#platform-specific#local#g' "$perm_plugin_readme" >"$perm_dir/no-platform.md"
if perm_docs_ok "$perm_dir/no-platform.md" "$perm_profiles_readme" 2>/dev/null; then
  echo "ISSUE-072: a full-gate section without 'platform-specific' must fail" >&2; rm -rf "$perm_dir"; exit 1
fi
rm -rf "$perm_dir"
unset -f perm_section perm_docs_ok

# Issue #102: AUTO runs in its own issue worktree, resolves implementable planner decisions itself,
# replans an invalid manifest and repairs a blocked merge by a rebuild, each bounded. Every rule is
# AUTO-only: the APPROVE wording and the git-safety stops stay asserted next to them.
i102_skill_text="$(cat "$skills/develop-issue/SKILL.md")"
i102_need() { # i102_need <file label> <text> <needle...>
  local label="$1" text="$2"; shift 2
  local needle
  for needle in "$@"; do
    grep -Fq -- "$needle" <<<"$text" || { echo "issue #102: $label must carry '$needle'" >&2; exit 1; }
  done
}
# Step 3: the AUTO worktree replaces the main-tree dirt question; the branch switch stays APPROVE.
i102_need SKILL.md "$i102_skill_text" \
  'auto-worktree.sh" ensure <number> issue/<number>-<short-slug> <default base branch>' \
  'set <number> worktree=auto replans=0 mergeRepairs=0' \
  'its dirt is never a question or an AUTO gate' \
  'The following branch switch applies only to `APPROVE`.' \
  'never ask about main-tree dirt' \
  'the main tree may be dirty and is never an AUTO gate' \
  'In `AUTO`, after step 3, append `--worktree <auto>` for `role-merge`, `role-verify` and `role-fix`' \
  '`role-plan`, `role-wpp` and `role-close` retain their main-repository contexts' \
  'auto-worktree.sh" remove <number>' \
  'it removes only a clean AUTO worktree, never with force'
# Step 2: implementable decisions never block AUTO; only an impossible criterion stops.
i102_need SKILL.md "$i102_skill_text" \
  'add `MODE: AUTO` to every `issue-planner` prompt' \
  '`DECISIONS > 0` does not block AUTO' \
  'beginning `ACCEPTANCE_UNFULFILLABLE`, stop with `acceptance_unfulfillable`' \
  '`APPROVE` uses the existing prompt and decision gate.'
for i102_doc in roles/issue-planner.md agents/issue-planner.md; do
  i102_need "$i102_doc" "$(cat "$plugin_root/$i102_doc")" \
    'Optional input: `MODE: AUTO|APPROVE`. `APPROVE`, or no `MODE`, keeps the existing decision and blocking behavior.' \
    '`BLOCKER: ACCEPTANCE_UNFULFILLABLE: <criterion> - <why impossible>`' \
    'Use `PLAN_STATUS: BLOCKED` only for such an impossible criterion or unreadable inputs, never for an implementable decision.' \
    'under `## Technical defaults` in `plan/risks.md`' \
    'never count them in `DECISIONS`' \
    '`DECISIONS` counts only choices without evidence that require user input.'
done
# Step 3: bounded manifest replan through a fresh work-package planner.
i102_need SKILL.md "$i102_skill_text" \
  'add `MODE: AUTO` and `WORKTREE: <auto>` to the `work-package-planner` prompt' \
  'work-packages.sh waves <number> --worktree <auto>`, never main-tree status' \
  'The exit-3 and exit-7 responses above apply to `APPROVE`.' \
  'logs/waves-<r>.err' \
  '`REPLAN: <r>` and `MANIFEST_ERROR: <absolute path to logs/waves-<r>.err>`' \
  '`CLAUDE_ISSUE_MAX_REPLANS` (default `2`)' \
  'record `replans=<r>` in the run summary' \
  'stop with `replan_budget_exhausted`' \
  'A replan changes the manifest and specs only, never package work already started.' \
  'Ownership exit 7 still stops with the script'
for i102_doc in roles/work-package-planner.md agents/work-package-planner.md; do
  i102_need "$i102_doc" "$(cat "$plugin_root/$i102_doc")" \
    'Optional AUTO replan inputs: `REPLAN: <attempt>` and `MANIFEST_ERROR: <absolute path of the saved waves stderr>`.' \
    'rewrite `packages.ini` and every spec index completely with `Write`; do not patch them.' \
    'Without AUTO replan, follow the normal run unchanged.'
done
# Step 4b: a blocked merge is repaired by a rebuild and a fresh merger, never continued.
i102_need SKILL.md "$i102_skill_text" \
  'the issue branch `issue/<number>-<slug>` for wave 1 in `AUTO`' \
  'The blocked/no-verdict stop and "a merger is never continued and never re-run" instruction above apply to `APPROVE`.' \
  'For ownership exit 7 (`outOfScopePaths`), stop as `merger_blocked`; do not repair an ownership violation.' \
  'work-packages.sh" rebuild <number> <base-ref> <branch>...' \
  'Rebuild replaces the partial integration state; never continue it.' \
  'open a fresh `role-merge` context with `--worktree <auto>`' \
  'plus `REPAIR: <r>`' \
  '`CLAUDE_ISSUE_MAX_MERGE_REPAIRS` (default `2`)' \
  'record `mergeRepairs=<r>` in the summary' \
  'stop with `merge_repair_exhausted`' \
  'A failed rebuild stops with its script error; no partial integration is continued.' \
  'run step 5 again with the next attempt number in a fresh `acceptance-verifier` context' \
  'Every repaired integration and every fix ends in a new step-5 attempt with a fresh verifier context.'
for i102_doc in roles/implementation-merger.md agents/implementation-merger.md; do
  i102_need "$i102_doc" "$(cat "$plugin_root/$i102_doc")" \
    'Optional input: `REPAIR: <attempt>`.' \
    'rebuilt by `work-packages.sh rebuild` from `BASE_REF` and the known package branches' \
    'Never run `rebuild`, reset, or continue an older integration state yourself.' \
    'outOfScopePaths'
done
# Stop table: the AUTO-specific rows and their precedence over the general (APPROVE) rows.
i102_need SKILL.md "$i102_skill_text" \
  'the specific acceptance, replan and repair rows below take precedence over the general planner, package and merger rows; those general rows retain the `APPROVE` behavior' \
  '| `AUTO` planner reports `ACCEPTANCE_UNFULFILLABLE` (step 2) | `acceptance_unfulfillable` |' \
  '| `AUTO` manifest still invalid after bounded replans (step 3) | `replan_budget_exhausted` |' \
  '| `AUTO` merge still blocked or without verdict after bounded rebuilds (step 4b.6) | `merge_repair_exhausted` |'
# The AUTO completion runs from the AUTO worktree and removes it only when clean, before close.
i102_need "$auto_doc" "$(cat "$auto_doc")" \
  '`<auto>` its `.claude/worktrees/issue-<issue>/auto` worktree. Run A0 through A3 from `<auto>`' \
  'auto-worktree.sh" remove <issue>` from the main repository before A4' \
  'never by force' \
  'Worktree cleanup is best effort: on failure rerun removal once, report a second failure and continue with A4 without asking the user.' \
  'completion-state.sh' \
  '## Restart' \
  'sync-base' \
  'reconciled:true' \
  'never a blind merge'
i102_need auto-contract.md "$(cat auto-contract.md)" 'base_drift'
# The APPROVE wording stays: the merger is never re-run there and plan approval stays the user's.
i102_need SKILL.md "$i102_skill_text" \
  'a merger is never continued and never re-run' \
  '`APPROVE` retains the main-tree fixer below.' \
  '`APPROVE` retains the main-tree context and prompt below.'
unset -f i102_need
unset i102_skill_text i102_doc

# Issue #103: the AUTO verifier/fixer recovery keeps the verifier the only PASS authority. Verifier
# blockers are typed, criteria integrity is pinned, a replan never edits the plan or a criterion, and
# the APPROVE stops of steps 5 and 6 stay asserted next to the still-present no-verdict stop.
i103_skill_text="$(cat "$skills/develop-issue/SKILL.md")"
i103_need() { # i103_need <file label> <text> <needle...>
  local label="$1" text="$2"; shift 2
  local needle
  for needle in "$@"; do
    grep -Fq -- "$needle" <<<"$text" || { echo "issue #103: $label must carry '$needle'" >&2; exit 1; }
  done
}
for i103_doc in roles/acceptance-verifier.md agents/acceptance-verifier.md; do
  i103_need "$i103_doc" "$(cat "$plugin_root/$i103_doc")" \
    'When `BLOCKED`, put `BLOCKER_TYPE: ENVIRONMENT | RUNTIME | DEPENDENCY | ACCEPTANCE_UNFULFILLABLE` on its own report line next to `BLOCKER:`.' \
    'Criteria integrity: criteria come only from `ISSUE_JSON`; `CRITERIA` counts every issue criterion; a plan, replan or fix report that drops, skips, rewords or weakens a criterion, or a weakened, deleted or skipped test, makes that criterion `FAIL` and the verdict never `PASS` or `READY_FOR_CI`.'
done
for i103_doc in roles/implementation-fixer.md agents/implementation-fixer.md; do
  i103_need "$i103_doc" "$(cat "$plugin_root/$i103_doc")" \
    'Optional input: `REPLAN: <abs path of plan/replan-<r>.md>`.' \
    'For every fix, never edit `plan.md`, `plan/*.md`, `issue.json` or any acceptance criterion, including when `REPLAN` is present.'
done
for i103_doc in roles/issue-planner.md agents/issue-planner.md; do
  i103_need "$i103_doc" "$(cat "$plugin_root/$i103_doc")" \
    'the allowed form is `REPLAN_STATUS: READY | BLOCKED`' \
    'In replan mode, never modify `plan.md` or any other `plan/*.md`, and never change, drop or weaken an acceptance criterion.'
done
i103_need SKILL.md "$i103_skill_text" \
  'The blocked, no-verdict and dev-server stops above apply to `APPROVE`.' \
  'The fixer stops and the limit stop above apply to `APPROVE`.' \
  'Stop with exactly "verifier produced no verdict — Herdr/provider failure, not FAIL"'
unset -f i103_need
unset i103_skill_text i103_doc

# ISSUE-101: test fixtures must stay outside the checkout and honor the helper's base selection.
fx_pat='mktemp[^|]*(plugin''_root|repo''_root)'
fx_hits="$(grep -rnE "$fx_pat" "$plugin_root/tests/" || true)"
[[ -z "$fx_hits" ]] || { echo "ISSUE-101: repository-based temporary directory calls: $fx_hits" >&2; exit 1; }
fx_literal='${TMPDIR:-$'plugin_root
fx_hits="$(grep -nHF "$fx_literal" "$plugin_root"/tests/test-*.sh || true)"
[[ -z "$fx_hits" ]] || { echo "ISSUE-101: repository fallback in test scripts: $fx_hits" >&2; exit 1; }

(
  fx_d1="$(fixture_tmpdir claude-fx-tmp-base 2>/dev/null)" || { echo "ISSUE-101: cannot create TMPDIR base" >&2; exit 1; }
  trap 'rm -rf "$fx_d1" "${fx_d2:-}" "${fx_from_tmp:-}" "${fx_from_temp:-}" "${fx_from_default:-}" || true' EXIT
  fx_d2="$(fixture_tmpdir claude-fx-temp-base 2>/dev/null)" || { echo "ISSUE-101: cannot create TEMP base" >&2; exit 1; }
  fx_helper="$plugin_root/tests/lib/tmpdir.sh"
  fx_from_tmp="$(TMPDIR="$fx_d1" bash -c '. "$1"; fixture_tmpdir claude-fx-choice' _ "$fx_helper" 2>/dev/null)" \
    || { echo "ISSUE-101: TMPDIR fixture creation failed" >&2; exit 1; }
  [[ -d "$fx_from_tmp" && "$fx_from_tmp" == "$fx_d1"/claude-fx-choice.* ]] \
    || { echo "ISSUE-101: TMPDIR must select its directory" >&2; exit 1; }
  fx_from_temp="$(env -u TMPDIR TEMP="$fx_d2" bash -c '. "$1"; fixture_tmpdir claude-fx-choice' _ "$fx_helper" 2>/dev/null)" \
    || { echo "ISSUE-101: TEMP fixture creation failed" >&2; exit 1; }
  [[ -d "$fx_from_temp" && "$fx_from_temp" == "$fx_d2"/claude-fx-choice.* ]] \
    || { echo "ISSUE-101: TEMP must select its directory when TMPDIR is unset" >&2; exit 1; }
  fx_from_default="$(env -u TMPDIR -u TEMP bash -c '. "$1"; fixture_tmpdir claude-fx-choice' _ "$fx_helper" 2>/dev/null)" \
    || { echo "ISSUE-101: /tmp fixture creation failed" >&2; exit 1; }
  [[ -d "$fx_from_default" && "$fx_from_default" == /tmp/claude-fx-choice.* ]] \
    || { echo "ISSUE-101: /tmp must be the default directory" >&2; exit 1; }
  if bash -c '. "$1"; fixture_tmpdir ""' _ "$fx_helper" >/dev/null 2>&1; then
    echo "ISSUE-101: an empty prefix must fail" >&2; exit 1
  fi
)

# A forced stop skips the child test's EXIT trap. Its fixture must remain outside the checkout.
fx_repo="$(env -u GIT_DIR -u GIT_WORK_TREE git -C "$plugin_root" rev-parse --show-toplevel 2>/dev/null)" \
  || { echo "ISSUE-101: cannot find repository root" >&2; exit 1; }
fx_before="$(env -u GIT_DIR -u GIT_WORK_TREE git -C "$fx_repo" status --short --untracked-files=all 2>/dev/null)" \
  || { echo "ISSUE-101: cannot read initial repository status" >&2; exit 1; }
fx_base="$(fixture_tmpdir claude-fx-kill-test 2>/dev/null)" \
  || { echo "ISSUE-101: cannot create kill-test base" >&2; exit 1; }
trap 'rm -rf "$skills_corpus_dir" "$rq_dir" "$ol_dir" "$mock_dir" "$close_mock_dir" "$gate_mock_dir" "$wp_dir" "$tt_dir" "$fx_base" || true' EXIT
env -u TMPDIR TEMP="$fx_base" bash "$plugin_root/tests/test-herdr-agent.sh" >/dev/null 2>&1 </dev/null &
fx_pid=$!
fx_fixture=''
for ((fx_poll = 0; fx_poll < 600; fx_poll++)); do
  for fx_candidate in "$fx_base"/claude-herdr-agent-test.*; do
    if [[ -d "$fx_candidate" ]]; then fx_fixture="$fx_candidate"; break; fi
  done
  [[ -z "$fx_fixture" ]] || break
  if ! kill -0 "$fx_pid" 2>/dev/null; then
    wait "$fx_pid" 2>/dev/null || true
    echo "ISSUE-101: Herdr child exited before creating its fixture" >&2; exit 1
  fi
  sleep 0.1
done
if [[ -z "$fx_fixture" ]]; then
  kill -9 "$fx_pid" 2>/dev/null || true
  wait "$fx_pid" 2>/dev/null || true
  echo "ISSUE-101: timed out waiting for the Herdr fixture" >&2; exit 1
fi
kill -9 "$fx_pid" 2>/dev/null || true
wait "$fx_pid" 2>/dev/null || true
[[ -d "$fx_fixture" ]] || { echo "ISSUE-101: killed Herdr child did not leave its fixture" >&2; exit 1; }
fx_after="$(env -u GIT_DIR -u GIT_WORK_TREE git -C "$fx_repo" status --short --untracked-files=all 2>/dev/null)" \
  || { echo "ISSUE-101: cannot read final repository status" >&2; exit 1; }
[[ "$fx_after" == "$fx_before" ]] || { echo "ISSUE-101: Herdr fixture changed repository status" >&2; exit 1; }
rm -rf "$fx_base" || true

# ISSUE-104: every test loads the shared environment cleanup directly after tmpdir.
(
  helper="$plugin_root/tests/lib/clean-env.sh"
  [[ -f "$helper" && ( -x "$helper" || "$(env -u GIT_DIR -u GIT_WORK_TREE git -C "$plugin_root" ls-files -s -- tests/lib/clean-env.sh)" == '100755 '* ) ]] \
    || { echo "ISSUE-104: clean-env helper must exist and be executable" >&2; exit 1; }
  source_line='. "$plugin_root/tests/lib/clean-env.sh"'
  tmpdir_line='. "$plugin_root/tests/lib/tmpdir.sh"'
  for test_file in "$plugin_root"/tests/test-*.sh; do
    source_count="$(grep -cxF "$source_line" "$test_file" || true)"
    tmpdir_count="$(grep -cxF "$tmpdir_line" "$test_file" || true)"
    [[ "$source_count" -eq 1 && "$tmpdir_count" -eq 1 ]] \
      || { echo "ISSUE-104: $(basename "$test_file") must source each helper exactly once" >&2; exit 1; }
    source_match="$(grep -nxF "$source_line" "$test_file")"
    tmpdir_match="$(grep -nxF "$tmpdir_line" "$test_file")"
    [[ "${source_match%%:*}" -eq $(( ${tmpdir_match%%:*} + 1 )) ]] \
      || { echo "ISSUE-104: $(basename "$test_file") must source clean-env immediately after tmpdir" >&2; exit 1; }
  done

  expected_allowlist='clean_env_allowlist=(CLAUDE_ISSUE_HERDR_SMOKE CLAUDE_ISSUE_HERDR_SMOKE_CLAUDE CLAUDE_ISSUE_HERDR_SMOKE_KINDS CLAUDE_ISSUE_HERDR_BIN CLAUDE_ISSUE_BROWSER_SMOKE CLAUDE_ISSUE_BROWSER_SMOKE_TIMEOUT_S CLAUDE_ISSUE_BROWSER_SMOKE_DIR CLAUDE_ISSUE_AUTO_E2E_LIVE)'
  [[ "$(grep -cxF "$expected_allowlist" "$helper" || true)" -eq 1 && \
     "$(grep -Ec '^[[:space:]]*clean_env_allowlist=' "$helper" || true)" -eq 1 ]] \
    || { echo "ISSUE-104: clean-env allowlist changed" >&2; exit 1; }

  env_state="$(env CLAUDE_ISSUE_MAX_PACKAGE_STEPS=6 CLAUDE_ISSUE_ISSUE104_PROBE=x \
    CLAUDE_ISSUE_HERDR_SMOKE=1 CLAUDE_ISSUE_HERDR_BIN=/x/herdr \
    CLAUDE_ISSUE_HERDR_SMOKE_KINDS='a b' CLAUDE_ISSUE_HERDR_SMOKE_CLAUDE=1 OTHER_VAR=keep \
    bash -c 'set -euo pipefail; . "$1"; for name in CLAUDE_ISSUE_MAX_PACKAGE_STEPS CLAUDE_ISSUE_ISSUE104_PROBE CLAUDE_ISSUE_HERDR_SMOKE CLAUDE_ISSUE_HERDR_BIN CLAUDE_ISSUE_HERDR_SMOKE_KINDS CLAUDE_ISSUE_HERDR_SMOKE_CLAUDE OTHER_VAR; do printf "%s=%s\n" "$name" "${!name-<unset>}"; done' _ "$helper")" \
    || { echo "ISSUE-104: clean-env helper probe failed" >&2; exit 1; }
  expected_state=$'CLAUDE_ISSUE_MAX_PACKAGE_STEPS=<unset>\nCLAUDE_ISSUE_ISSUE104_PROBE=<unset>\nCLAUDE_ISSUE_HERDR_SMOKE=1\nCLAUDE_ISSUE_HERDR_BIN=/x/herdr\nCLAUDE_ISSUE_HERDR_SMOKE_KINDS=a b\nCLAUDE_ISSUE_HERDR_SMOKE_CLAUDE=1\nOTHER_VAR=keep'
  [[ "$env_state" == "$expected_state" ]] || { echo "ISSUE-104: clean-env helper changed the wrong variables" >&2; exit 1; }

  issue104_dir="$(fixture_tmpdir claude-issue104-test)" \
    || { echo "ISSUE-104: cannot create waves fixture" >&2; exit 1; }
  trap 'rm -rf "$issue104_dir" || true' EXIT
  git -c init.defaultBranch=master init -q "$issue104_dir/repo" \
    || { echo "ISSUE-104: cannot initialize waves fixture" >&2; exit 1; }
  printf 'mode = parallel\n[a]\ngoal = a\nowns = a.txt\nsteps = 1 2 3 4 5\ntest = true\n[b]\ngoal = b\nowns = b.txt\ntest = true\n' > "$issue104_dir/many-steps.ini"
  rc=0
  bash -c 'export CLAUDE_ISSUE_MAX_PACKAGE_STEPS=6; . "$1"; cd "$2"; bash "$3" waves 9 "$4"' \
    _ "$helper" "$issue104_dir/repo" "$wp_script" "$issue104_dir/many-steps.ini" >/dev/null 2>&1 || rc=$?
  [[ "$rc" -eq 3 ]] || { echo "ISSUE-104: cleaned waves must reject five steps with exit 3 (got $rc)" >&2; exit 1; }
)

echo "issue-workflow plugin checks passed"
