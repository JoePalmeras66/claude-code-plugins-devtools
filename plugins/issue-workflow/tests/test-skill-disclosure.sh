#!/usr/bin/env bash
# Issue #110: progressive disclosure and reference architecture of the workflow skills.
# (a) size of every core SKILL.md against the audit guideline, (b) reference integrity,
# (c) develop-issue phase coverage, (d) before/after instruction-loading dry runs, and
# (e) negative self-tests on temporary copies. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-skill-disclosure.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
. "$plugin_root/tests/lib/skill-corpus.sh"
command -v jq >/dev/null 2>&1 || { echo 'test-skill-disclosure: jq is required' >&2; exit 2; }
tmp="$(fixture_tmpdir skill-disclosure)"
trap 'rm -rf "${tmp:?}" || true' EXIT

matrix="$plugin_root/audit/compliance-matrix.json"
fixtures="$plugin_root/tests/fixtures/skill-loading"
skills=(develop-issue setup atomic-commits-and-open-PR close-issue github-issue-creator)

failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures + 1)); }

max_bytes="$(jq -r '.skillDisclosure.maxCoreBytes' "$matrix" | tr -d '\r')"
max_lines="$(jq -r '.skillDisclosure.maxCoreLines' "$matrix" | tr -d '\r')"
max_depth="$(jq -r '.skillDisclosure.maxReferenceDepth' "$matrix" | tr -d '\r')"
prefix="$(jq -r '.skillDisclosure.triggerPrefix' "$matrix" | tr -d '\r')"
load_tags="$(jq -r '.skillDisclosure.loadTags[]' "$matrix" | tr -d '\r')"
[[ $max_bytes =~ ^[0-9]+$ && $max_lines =~ ^[0-9]+$ && $max_depth == 1 && $prefix == 'Read when ' ]] \
  || { echo 'test-skill-disclosure: skillDisclosure guideline missing or unexpected in the audit' >&2; exit 1; }
pass "guideline: core <= $max_bytes bytes and <= $max_lines lines, references one level deep"

# skill_violations <root> <skill>: print one line per violation of the size and integrity rules.
skill_violations() {
  local root="$1" skill="$2" dir core bytes lines ref name tags line count path conds
  dir="$root/skills/$skill"; core="$dir/SKILL.md"
  bytes="$(wc -c <"$core" | tr -d ' ')"; lines="$(wc -l <"$core" | tr -d ' ')"
  (( bytes <= max_bytes )) || echo "oversize: $skill/SKILL.md has $bytes bytes (max $max_bytes)"
  (( lines <= max_lines )) || echo "oversize: $skill/SKILL.md has $lines lines (max $max_lines)"
  # Every line that links into references/ must be a well-formed trigger line.
  while IFS= read -r line; do
    [[ $line =~ $SKILL_TRIGGER_ERE ]] || echo "malformed trigger: $skill/SKILL.md: ${line:0:80}"
  done < <(tr -d '\r' <"$core" | grep -E '\]\(references/' || true)
  conds="$(tr -d '\r' <"$core" | grep -E "$SKILL_TRIGGER_ERE" | sed -E 's/: \[references\/.*$//' | LC_ALL=C sort | uniq -d || true)"
  [[ -z $conds ]] || echo "duplicate trigger condition: $skill: $conds"
  while IFS=$'\t' read -r name tags line; do
    [[ -n $name ]] || continue
    [[ -f $dir/references/$name.md ]] || echo "dangling link: $skill/SKILL.md:$line references/$name.md"
    local tag
    for tag in ${tags//,/ }; do
      grep -Fxq -- "$tag" <<<"$load_tags" || echo "unknown load tag: $skill/SKILL.md:$line $tag"
    done
  done < <(skill_trigger_lines "$core")
  [[ -d $dir/references ]] || return 0
  if find "$dir/references" -mindepth 1 -type d | grep -q .; then
    echo "nested reference directory: $skill/references"
  fi
  while IFS= read -r ref; do
    name="$(basename "$ref" .md)"
    count="$(skill_trigger_lines "$core" | awk -F'\t' -v n="$name" '$1 == n { c++ } END { print c + 0 }')"
    [[ $count == 1 ]] || echo "orphan reference: $skill/references/$name.md has $count trigger lines (expected 1)"
    [[ "$(head -n 1 "$ref" | tr -d '\r')" == '# '* ]] || echo "reference title: $skill/references/$name.md must start with '# '"
    if tr -d '\r' <"$ref" | grep -q '^## '; then echo "reference heading: $skill/references/$name.md has a '## ' line"; fi
    if tr -d '\r' <"$ref" | grep -q 'references/'; then echo "nested link: $skill/references/$name.md links references/"; fi
  done < <(find "$dir/references" -mindepth 1 -maxdepth 1 -type f -name '*.md' | LC_ALL=C sort)
  if find "$dir/references" -mindepth 1 -maxdepth 1 -type f ! -name '*.md' | grep -q .; then
    echo "foreign file: $skill/references holds a non-Markdown file"
  fi
  # Every plugin path named by the core or a reference exists.
  while IFS= read -r path; do
    path="${path#\$\{CLAUDE_PLUGIN_ROOT\}/}"
    [[ -e $root/$path ]] || echo "missing plugin path: $skill names \${CLAUDE_PLUGIN_ROOT}/$path"
  done < <(cat "$core" "$dir"/references/*.md 2>/dev/null | tr -d '\r' | grep -oE '\$\{CLAUDE_PLUGIN_ROOT\}/[A-Za-z0-9._/-]*[A-Za-z0-9_-]' | LC_ALL=C sort -u)
  return 0
}

# (a) + (b) on the committed skills.
for skill in "${skills[@]}"; do
  out="$(skill_violations "$plugin_root" "$skill")"
  if [[ -z $out ]]; then
    pass "$skill: core $(wc -c <"$plugin_root/skills/$skill/SKILL.md" | tr -d ' ') bytes, $(wc -l <"$plugin_root/skills/$skill/SKILL.md" | tr -d ' ') lines; links intact"
  else
    fail "$skill: $out"
  fi
  while IFS=$'\t' read -r name tags _; do
    [[ -n $name ]] && pass "$skill: references/$name.md behind one trigger [$tags]"
  done < <(skill_trigger_lines "$plugin_root/skills/$skill/SKILL.md")
done
for skill in develop-issue setup atomic-commits-and-open-PR; do
  [[ -n "$(skill_trigger_lines "$plugin_root/skills/$skill/SKILL.md")" ]] && pass "$skill: has references" || fail "$skill: has no references/ trigger"
done
grep -q 'required before' "$plugin_root/skills/develop-issue/SKILL.md" && pass 'develop-issue: safety references are required before their step' \
  || fail 'develop-issue: no required-before trigger'
[[ "$(grep -c 'ask-scope: acceptance-unfulfillable' "$plugin_root/skills/develop-issue/SKILL.md")" == 1 ]] \
  && pass 'develop-issue: the acceptance-unfulfillable ask-scope stays in the core' \
  || fail 'develop-issue: the core must hold exactly one acceptance-unfulfillable ask-scope'

# (c) every develop-issue phase stays covered: headings in core order, timing phases in the corpus.
core="$plugin_root/skills/develop-issue/SKILL.md"
# test-issue-workflow.sh requires a single collect call site.
collect_lines="$(grep -Fh -- 'herdr-result.sh" collect' "$core" "$plugin_root/skills/develop-issue/references/"*.md | wc -l | tr -d ' ' || true)"
if [[ $collect_lines == 1 ]] && grep -Fq -- 'herdr-result.sh" collect' "$core"; then
  pass 'develop-issue: exactly one collect call site, in the core'
else
  fail 'develop-issue: expected exactly one collect call site in the core'
fi
# test-herdr-workflow.sh is byte-pinned by the #106 guard and greps this core file.
# Keep its safety contract visible here, even when detail also lives in references.
for needle in \
  'fresh `acceptance-verifier` context' \
  'Never call the work complete' \
  'remains the only PASS authority' \
  'herdr-result.sh" collect <number> <ctx> --report' \
  'defaulting to `5`' \
  'FULL_GATE_MODE: <full-gate-mode>' \
  'verifier produced no verdict — Herdr/provider failure, not FAIL' \
  'Never read a missing or malformed report as `FAIL`' \
  "--status-key VERIFICATION --accept 'PASS|FAIL'" \
  "--status-key VERIFICATION --accept 'READY_FOR_CI|FAIL'" \
  '--status-key FIX_STATUS --accept READY_FOR_REVERIFICATION' \
  'herdr-agent.sh" start <number> <ctx>'; do
  grep -Fq -- "$needle" "$core" && pass "develop-issue core: $needle" \
    || fail "develop-issue core missing: $needle"
done
if grep -Fq -- "--accept 'PASS|READY_FOR_CI" "$core"; then
  fail 'develop-issue core: mixed local/CI accepted verdicts'
else
  pass 'develop-issue core: local and CI verdicts stay separate'
fi
step0r="$(sed -n '/^## 0\. Configuration gate/,/^## 1\. Select/p' "$core")"
previous=0
for needle in 'roles.sh" profiles' 'roles.sh" codex-required' 'codex-auth.sh" ensure' \
  'herdr-context.sh" open' 'herdr-agent.sh" start'; do
  if [[ $step0r == *"$needle"* ]]; then
    before="${step0r%%"$needle"*}"
    at=${#before}
  else
    at=0
  fi
  if (( at > previous )); then
    pass "develop-issue step 0/R order: $needle"
    previous="$at"
  else
    fail "develop-issue step 0/R missing or out of order: $needle"
  fi
done
for needle in 'Codex authentication missing' '! codex login --device-auth'; do
  grep -Fq -- "$needle" <<<"$step0r" && pass "develop-issue step 0/R: $needle" \
    || fail "develop-issue step 0/R missing: $needle"
done
corpus="$(skill_corpus "$plugin_root" develop-issue "$tmp")"
prev=0
while IFS= read -r phase; do
  phase="${phase%$'\r'}"
  [[ -n $phase ]] || continue
  if [[ $phase == '#'* ]]; then
    at="$(tr -d '\r' <"$core" | grep -nFx -- "$phase" | head -n 1 | cut -d: -f1)"
    if [[ -z $at ]]; then fail "phase heading missing in the core: $phase"; continue; fi
    (( at > prev )) || fail "phase heading out of order: $phase"
    prev="$at"
    body="$(tr -d '\r' <"$corpus" | awk -v h="$phase" '$0 == h { f = 1; next } f && /^#{1,3} / && $0 !~ /^# / { exit } f && NF { n++ } END { print n + 0 }')"
    (( body > 0 )) && pass "phase: $phase" || fail "phase heading without body: $phase"
  else
    grep -Eq "timing <number> (start|finish|skip) $phase( |\$|\`)" "$corpus" && pass "phase timing: $phase" \
      || fail "phase timing missing in the corpus: $phase"
  fi
done <"$fixtures/develop-issue-phases.txt"

# (d) dry runs: bytes loaded before (the whole old SKILL.md) and after (core + matching references).
loaded_refs() { # loaded_refs <skill> <tags csv>: names of the references a scenario loads
  local skill="$1" want=",$2," name tags tag
  while IFS=$'\t' read -r name tags _; do
    for tag in ${tags//,/ }; do
      [[ $want == *",$tag,"* ]] && { printf '%s\n' "$name"; break; }
    done
  done < <(skill_trigger_lines "$plugin_root/skills/$skill/SKILL.md")
  return 0
}
declare -A seen_refs=()
while IFS=$'\t' read -r skill name tags; do
  before="$(jq -r --arg s "$skill" '.before[$s]' "$fixtures/scenarios.json" | tr -d '\r')"
  after="$(wc -c <"$plugin_root/skills/$skill/SKILL.md" | tr -d ' ')"
  total="$(skill_trigger_lines "$plugin_root/skills/$skill/SKILL.md" | wc -l | tr -d ' ')"
  refs="$(loaded_refs "$skill" "$tags")"
  count=0
  while IFS= read -r ref; do
    [[ -n $ref ]] || continue
    after=$((after + $(wc -c <"$plugin_root/skills/$skill/references/$ref.md" | tr -d ' ')))
    seen_refs["$skill/$ref"]=1
    count=$((count + 1))
  done <<<"$refs"
  printf 'dry-run %s %s [%s]: before %s bytes, after %s bytes, references %s/%s\n' "$skill" "$name" "$tags" "$before" "$after" "$count" "$total"
  (( after < before )) && pass "dry-run $name: after < before" || fail "dry-run $name: after $after >= before $before"
  if [[ $name == *-single-pass ]]; then
    (( count < total )) && pass "dry-run $name loads fewer than all references" || fail "dry-run $name loads every reference"
  fi
  printf '%s\n' "$refs" >"$tmp/scenario-$name.refs"
done < <(jq -r '.scenarios[] | [.skill, .name, (.tags | join(","))] | @tsv' "$fixtures/scenarios.json" | tr -d '\r')
for skill in develop-issue setup atomic-commits-and-open-PR; do
  while IFS=$'\t' read -r name _ _; do
    [[ -n ${seen_refs["$skill/$name"]:-} ]] && pass "dry-run coverage: $skill/references/$name.md" \
      || fail "dry-run coverage: no scenario loads $skill/references/$name.md"
  done < <(skill_trigger_lines "$plugin_root/skills/$skill/SKILL.md")
done
cmp -s "$tmp/scenario-approve-single-pass.refs" "$tmp/scenario-auto-single-pass.refs" \
  && fail 'dry-run: AUTO and APPROVE load the same references' || pass 'dry-run: AUTO and APPROVE load different references'
cmp -s "$tmp/scenario-atomic-approve.refs" "$tmp/scenario-atomic-auto.refs" \
  && fail 'dry-run: atomic AUTO and APPROVE load the same references' || pass 'dry-run: atomic AUTO and APPROVE load different references'

# (e) negative self-tests: each broken copy must be detected.
negative() { # negative <label> <expected text> <mutation command...>
  local label="$1" expect="$2" root out
  shift 2
  root="$tmp/neg-$label"
  mkdir -p "$root"
  cp -R "$plugin_root/skills" "$root/skills"
  cp -R "$plugin_root/scripts" "$root/scripts"
  for doc in "$plugin_root"/*.md "$plugin_root"/*.json; do cp "$doc" "$root/"; done
  ( cd "$root/skills/develop-issue" && "$@" )
  out="$(skill_violations "$root" develop-issue)"
  [[ $out == *"$expect"* ]] && pass "negative $label detected" || fail "negative $label undetected: ${out:-no violation}"
}
first_ref="$(skill_trigger_lines "$plugin_root/skills/develop-issue/SKILL.md" | head -n 1 | cut -f1)"
negative oversize 'oversize:' bash -c 'head -c 20000 /dev/zero | tr "\0" "x" >>SKILL.md'
negative orphan 'orphan reference:' bash -c 'printf "# Orphan\n\nNo trigger links this file.\n" >references/orphan.md'
negative dangling 'dangling link:' bash -c 'printf "Read when nothing else applies: [references/missing.md](references/missing.md) <!-- load: always -->\n" >>SKILL.md'
negative nested 'nested link:' bash -c "printf 'See [references/x.md](references/x.md).\n' >>references/$first_ref.md"
negative heading "reference heading:" bash -c "printf '## Not allowed\n' >>references/$first_ref.md"
negative duplicate-condition 'duplicate trigger condition:' bash -c "grep -m 1 -E '^Read when ' SKILL.md | sed 's#references/[a-z-]*\\.md#references/dup.md#g' >>SKILL.md && printf '# Dup\n' >references/dup.md"
negative missing-path 'missing plugin path:' bash -c "printf 'Run \`bash \"\${CLAUDE_PLUGIN_ROOT}/scripts/no-such-script.sh\"\`.\n' >>references/$first_ref.md"

if (( failures > 0 )); then
  printf 'test-skill-disclosure: %d failure(s)\n' "$failures" >&2
  exit 1
fi
echo 'skill disclosure checks passed'
