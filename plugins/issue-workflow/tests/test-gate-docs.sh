#!/usr/bin/env bash
# Contract and documentation pins of the parallel full gate (issue #117): the
# acceptance-verifier runs CLAUDE_ISSUE_VERIFY_PARALLEL_CMD in local mode instead
# of the complete verification command (exactly once, through run-quiet.sh, no
# serial retry on failure, serial fallback when unset), the setup skill asks for
# the optional key, the README documents parallel-gate.sh and gate-timing.sh,
# and the wave-1 scripts keep the literal rules the contract depends on. Epic
# #116 acceptance traceability and its cross-links are pinned below.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"

failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures + 1)); }

# has <file> <label> <fixed string> : the file contains the string literally.
has() {
  local file="$1" label="$2" needle="$3"
  if [[ -f "$file" ]] && grep -Fq -- "$needle" "$file"; then
    pass "$label"
  else
    fail "$label: $(basename "$file") lacks: $needle"
  fi
}

# step4 <file> : print phase 2 step 4 of a verifier contract (up to step 5).
step4() {
  awk '/^4\. Only when every phase-1 result is `PASS`/ { on = 1 } /^5\. / { on = 0 } on' "$1"
}

for verifier in "$plugin_root/roles/acceptance-verifier.md" "$plugin_root/agents/acceptance-verifier.md"; do
  name="${verifier#"$plugin_root/"}"
  has "$verifier" "$name: run-bound wrapper" 'run-bound'
  has "$verifier" "$name: full-gate run record" 'full-gate-run.md'
  has "$verifier" "$name: PASS requires run record" 'FULL_GATE_RUN_RESULT: PASS'
  body="$(step4 "$verifier")"
  [[ -n "$body" ]] && pass "$name: phase 2 step 4 found" || fail "$name: phase 2 step 4 found"
  for needle in \
    'This is local mode' \
    'when `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD` is configured' \
    'run that parallel verification command instead of the complete verification command, still exactly once and through `run-quiet.sh`' \
    'A failing parallel gate is `FULL_GATE: FAIL`' \
    'never retried serially' \
    'Fallback: otherwise run the complete verification command' \
    '`commands.md` records which of the two ran' \
    'In ci mode (`FULL_GATE_MODE: ci`) never run the complete verification command nor `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD`' \
    '`FULL_GATE: CI_PENDING` and `VERIFICATION: READY_FOR_CI`'; do
    if grep -Fq -- "$needle" <<<"$body"; then
      pass "$name step 4: $needle"
    else
      fail "$name step 4 lacks: $needle"
    fi
  done
done

if out="$(bash "$plugin_root/scripts/roles.sh" check-sync 2>&1)"; then
  pass 'roles.sh check-sync passes'
else
  fail "roles.sh check-sync passes: $out"
fi

# The setup corpus: SKILL.md with its triggered references inlined (issue 110).
. "$plugin_root/tests/lib/skill-corpus.sh"
corpus_dir="$(fixture_tmpdir gate-docs-corpus)"
trap 'rm -rf "${corpus_dir:?}" || true' EXIT
skill="$corpus_dir/setup-SKILL.md"
skill_corpus "$plugin_root/skills/setup" >"$skill"
has "$skill" 'setup: key table lists the optional parallel key' '| `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD` | optional parallel full gate'
has "$skill" 'setup: evidence runs stack-proposals.sh parallel' 'stack-proposals.sh" parallel <stack> .`'
has "$skill" 'setup: asks "Parallel full gate?"' '"Parallel full gate?" → `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD`'
has "$skill" 'setup: None is the default' '`None` (the default: keeps the serial gate)'
has "$skill" 'setup: proposal needs pytest-xdist' 'it needs pytest-xdist and a parallel-safe suite'
has "$skill" 'setup: never written without an answer, never guessed' 'never written without an answer and never guessed'
has "$skill" 'setup: confirm table shows the parallel key' 'plus `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD` when the user gave one'
has "$skill" 'setup: write removes the key on None' 'Apply it to `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD` as well'
has "$skill" 'setup: build pattern extended for the parallel command' 'When `CLAUDE_ISSUE_BUILD_PATTERN` does not match the parallel command'
has "$skill" 'setup: CLAUDE.md line' '- Parallel verification command: `<CLAUDE_ISSUE_VERIFY_PARALLEL_CMD>` (only when set; the verifier runs it instead of the complete verification command)'
has "$skill" 'setup: evidence runs stack-proposals.sh detect' 'stack-proposals.sh" detect .`'
has "$skill" 'setup: detected evidence table' 'Detected evidence and proposed capabilities'
has "$skill" 'setup: detection only proposes values' 'They are proposals only: detection never writes a value'
has "$skill" 'setup: monorepo directory question' 'When `detect` prints `MONOREPO: yes`, ask in the same call which detected directory and stack the complete verification command covers (or `Other`); the roots of the chosen directory become the source-root proposals.'
has "$skill" 'setup: unknown stack uses free text' 'When `detect` prints `DETECTED: unknown`, continue without proposals and ask for every value as an explicit free-text command (the `Other` path); nothing is guessed.'
has "$skill" 'setup: pytest proposal requires detection' 'Never apply a Python/pytest proposal unless pytest was detected'

readme="$plugin_root/README.md"
has "$readme" 'README: config row' '| `CLAUDE_ISSUE_VERIFY_PARALLEL_CMD` | optional, opt-in parallel full gate'
has "$readme" 'README: names parallel-gate.sh usage' 'scripts/parallel-gate.sh [--jobs N] [--order legacy|lpt] [--profile FILE] [--log-dir DIR] [--events-dir DIR] [--list] <test file>...'
has "$readme" 'README: names parallel-gate.sh order line' 'parallel-gate: order=<legacy|lpt> reason=<flag_off|ok|<reason>> jobs=<N> jobs_cap=<C>'
has "$readme" 'README: names parallel-gate.sh jobs cap clamp' 'parallel-gate: jobs <requested> capped to <cap>'
has "$readme" 'README: names the serial-only marker' '# issue-workflow: serial-only'
has "$readme" 'README: names gate-timing.sh' 'tests/timing/gate-timing.sh [--serial-cmd CMD] [--parallel-cmd CMD] [--json OUT]'
has "$readme" 'README: numbers tracked in #191' 'The measured numbers are tracked in #191'
has "$readme" 'README: links timing/full-gate.md' '[`timing/full-gate.md`](timing/full-gate.md)'
has "$readme" 'README: names full-gate-check.sh' 'tests/timing/full-gate-check.sh'
has "$readme" 'README: names tests/serial-only.txt' '`tests/serial-only.txt` lists every marked file with its reason'
full_gate="$plugin_root/timing/full-gate.md"
# shellcheck disable=SC2016
has "$full_gate" 'full-gate.md: serial command' 'for t in plugins/issue-workflow/tests/test-*.sh; do bash "$t" || exit 1; done'
has "$full_gate" 'full-gate.md: parallel command' 'bash plugins/issue-workflow/scripts/parallel-gate.sh plugins/issue-workflow/tests/test-*.sh'
has "$full_gate" 'full-gate.md: jobs' 'jobs=8'
has "$full_gate" 'full-gate.md: Flakes section' '## Flakes'
has "$full_gate" 'full-gate.md: Serial-only list section' '## Serial-only list'
has "$full_gate" 'full-gate.md: Raw data section' '## Raw data'
has "$readme" 'README: CI job layout unchanged' 'The CI job layout below (ISSUE-034) is unchanged by the parallel gate'
has "$readme" 'README: Test lists test-gate-docs.sh' 'bash plugins/issue-workflow/tests/test-gate-docs.sh'

# Read-only pins of wave-1 scripts this contract depends on.
agent_sh="$plugin_root/scripts/herdr-agent.sh"
# shellcheck disable=SC2016
has "$agent_sh" 'herdr-agent.sh: VERIFY_CMD allow rule' '[[ -z "${CLAUDE_ISSUE_VERIFY_CMD:-}" ]] || rules+=("Bash($CLAUDE_ISSUE_VERIFY_CMD)")'
# shellcheck disable=SC2016
has "$agent_sh" 'herdr-agent.sh: VERIFY_PARALLEL_CMD allow rule' '[[ -z "${CLAUDE_ISSUE_VERIFY_PARALLEL_CMD:-}" ]] || rules+=("Bash($CLAUDE_ISSUE_VERIFY_PARALLEL_CMD)")'
has "$plugin_root/scripts/hooks/deny-full-gate.sh" 'deny-full-gate.sh: loops over both gate variables' 'for gate_var in CLAUDE_ISSUE_VERIFY_CMD CLAUDE_ISSUE_VERIFY_PARALLEL_CMD; do'
has "$plugin_root/scripts/parallel-gate.sh" 'parallel-gate.sh: serial-only marker' '# issue-workflow: serial-only'

epic="$plugin_root/timing/epic-116.md"
has "$epic" 'epic #116: title' '# Epic #116 – wall-clock reduction traceability (ISSUE-060)'
has "$epic" 'epic #116: Children' '## Children'
has "$epic" 'epic #116: Acceptance criteria' '## Acceptance criteria'
has "$epic" 'epic #116: Performance target' '## Performance target'
has "$epic" 'epic #116: Open items' '## Open items'
has "$epic" 'epic #116: Safety invariants' '## Safety invariants'
for number in 117 118 119 120 121 122 123 131 156 201; do
  has "$epic" "epic #116: child #$number" "#$number"
done
has "$epic" 'epic #116: real runs pending' 'real runs pending'
has "$epic" 'epic #116: benchmark link' '[`benchmark.md`](benchmark.md)'
has "$readme" 'README: links epic-116.md' 'timing/epic-116.md'
has "$plugin_root/timing/benchmark.md" 'benchmark.md: links epic-116.md' '[epic-116.md](epic-116.md)'

epic206="$plugin_root/timing/epic-206.md"
has "$epic206" 'epic #206: title' '# Epic #206 – change-impact test selection traceability (ISSUE-118)'
has "$epic206" 'epic #206: Children' '## Children'
has "$epic206" 'epic #206: Acceptance criteria' '## Acceptance criteria'
has "$epic206" 'epic #206: Safety invariants' '## Safety invariants'
has "$epic206" 'epic #206: Open items' '## Open items'
for number in 207 208 209 210 211 281 282; do
  has "$epic206" "epic #206: child #$number" "#$number"
done
for criterion in AC-1 AC-2 AC-3 AC-4 AC-5; do
  has "$epic206" "epic #206: criterion $criterion" "$criterion"
done
has "$epic206" 'epic #206: selective-active link' '[`selective-active.md`](selective-active.md)'
has "$readme" 'README: links epic-206.md' 'timing/epic-206.md'
has "$plugin_root/timing/selective-active.md" 'selective-active.md: links epic-206.md' '[epic-206.md](epic-206.md)'

# Epic #331 verifier shell acceleration traceability.
epic331="$plugin_root/timing/epic-331.md"
has "$epic331" 'epic #331: title' '# Epic #331 – verifier shell acceleration traceability (ISSUE-173)'
for heading in '## Children' '## Acceptance criteria' '## Verification items' '## Safety invariants' '## Open items'; do
  has "$epic331" "epic #331: $heading" "$heading"
done
for number in 335 336 337 338 339 401 394; do
  has "$epic331" "epic #331: child #$number" "#$number"
done
for criterion in AC-1 AC-2 AC-3 AC-4 AC-5 T-1 T-2 T-3 T-4 T-5 T-6 T-7; do
  has "$epic331" "epic #331: item $criterion" "$criterion"
done
has "$epic331" 'epic #331: verifier-e2e-339 link' '[`verifier-e2e-339.md`](verifier-e2e-339.md)'
has "$epic331" 'epic #331: linux-pilot link' '[`linux-pilot.md`](linux-pilot.md)'
has "$readme" 'README: links epic-331.md' 'timing/epic-331.md'
has "$plugin_root/timing/verifier-e2e-339.md" 'verifier-e2e-339.md: links epic-331.md' '[epic-331.md](epic-331.md)'

# Release scenarios, rollout and E2E runbook (issue #287).
release_e2e="$plugin_root/timing/release-e2e.md"
has "$release_e2e" 'release-e2e: title' '# Develop-to-master release: scenarios, rollout and E2E runbook (issue #287)'
for heading in '## Platform scope (phase 1)' '## Scenario matrix' '## Epic #283 acceptance mapping' '## Full-gate count' \
  '## Configuration checklist' '## Migration' '## Rollback' '## Measurements' '## Manual E2E runbook (user-only)' \
  '## Evidence template' '## Integration phase record (2026-11-04)' '## Safety invariants' '## Open items'; do
  has "$release_e2e" "release-e2e: section $heading" "$heading"
done
for field in 'Windows Server 2022' 'Issue links' 'PR links' 'Git SHAs' 'Test inventory fingerprint' \
  'Configuration fingerprint' 'CI run IDs' 'Timings' 'median' 'p95'; do
  has "$release_e2e" "release-e2e: evidence field $field" "$field"
done
has "$release_e2e" 'release-e2e: user starts the release' 'release-pr.sh start'
has "$release_e2e" 'release-e2e: user-only' 'user-only'
has "$release_e2e" 'release-e2e: rollback deletes the repository variable' 'gh variable delete ISSUE_WORKFLOW_INTEGRATION_BRANCH'
has "$release_e2e" 'release-e2e: selective-active link' '[selective-active.md](selective-active.md)'
has "$release_e2e" 'release-e2e: full-gate link' '[full-gate.md](full-gate.md)'
has "$readme" 'README: links release-e2e.md' 'timing/release-e2e.md'
# Epic #283: platform scope, explicit release start and the open release phase.
has "$release_e2e" 'release-e2e: later target platforms' 'Linux and macOS are later target platforms'
has "$readme" 'README: authoritative phase 1 platform' 'Windows Server 2022 is the authoritative phase 1 acceptance platform; Linux and macOS are later target platforms'
has "$readme" 'README: explicit release start' 'Explicit release start: the user alone runs'
has "$release_e2e" 'release-e2e: release phase tracked in Gate C' 'epic #297 Gate C'
# Epic #283: one mapping row per acceptance criterion.
for k in $(seq 1 11); do
  if grep -Eq "^\| AC-$k \|" "$release_e2e"; then
    pass "release-e2e: acceptance row AC-$k"
  else
    fail "release-e2e: acceptance row AC-$k missing"
  fi
done
ac5_row="$(grep -E '^\| AC-5 \|' "$release_e2e" 2>/dev/null | sed -n 1p || true)"
for id in S-07 S-09 S-11 S-13; do
  if grep -Fq -- "$id" <<<"$ac5_row"; then
    pass "release-e2e: AC-5 names $id"
  else
    fail "release-e2e: AC-5 lacks $id"
  fi
done
# Traceability: every scenario row names an existing test file that still
# contains its needle (protects against silent coverage loss).
repo_root="$(cd "$plugin_root/../.." && pwd)"
for n in $(seq -w 1 15); do
  id="S-$n"
  row="$(grep -E "^\| $id \|" "$release_e2e" 2>/dev/null | sed -n 1p || true)"
  if [[ -z "$row" ]]; then
    fail "release-e2e: scenario row $id missing"
    continue
  fi
  IFS='|' read -r _ _ _ _ evidence needle _ <<<"$row"
  evidence="${evidence//\`/}"; evidence="${evidence#"${evidence%%[![:space:]]*}"}"; evidence="${evidence%"${evidence##*[![:space:]]}"}"
  needle="${needle#"${needle%%[![:space:]]*}"}"; needle="${needle%"${needle##*[![:space:]]}"}"
  needle="${needle#\`}"; needle="${needle%\`}"
  if [[ -z "$evidence" || -z "$needle" ]]; then
    fail "release-e2e: scenario $id lacks evidence or needle"
  elif [[ ! -f "$repo_root/$evidence" ]]; then
    fail "release-e2e: scenario $id evidence missing: $evidence"
  elif ! grep -Fq -- "$needle" "$repo_root/$evidence"; then
    fail "release-e2e: scenario $id needle not in $evidence: $needle"
  else
    pass "release-e2e: scenario $id traced to $evidence"
  fi
done

if [[ "$failures" -gt 0 ]]; then
  printf '%s test(s) failed\n' "$failures" >&2
  exit 1
fi
echo 'test-gate-docs: all tests passed'
