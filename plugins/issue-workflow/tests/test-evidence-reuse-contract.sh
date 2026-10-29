#!/usr/bin/env bash
# Issue #120: evidence reuse contract pins and fix-loop E2E.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
. "$plugin_root/tests/lib/skill-corpus.sh"
corpus_dir="$(fixture_tmpdir claude-skill-corpus)"
trap 'rm -rf "$corpus_dir" || true' EXIT
develop_corpus="$(skill_corpus "$plugin_root" develop-issue "$corpus_dir")"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures + 1)); }
has() {
  local file="$1" label="$2" needle="$3"
  if [[ -f "$file" ]] && grep -Fq -- "$needle" "$file"; then
    pass "$label"
  else
    fail "$label: $(basename "$file") lacks: $needle"
  fi
}
contains() {
  local label="$1" needle="$2" output="$3"
  if grep -Fq -- "$needle" <<<"$output"; then pass "$label"; else fail "$label: lacks: $needle"; fi
}
count_is() {
  local label="$1" file="$2" expected="$3" actual=0
  if [[ -f "$file" ]]; then actual="$(cat "$file")"; fi
  actual="${actual//$'\r'/}"
  if [[ "$actual" == "$expected" ]]; then pass "$label"; else fail "$label: expected $expected, got $actual"; fi
}

for verifier in "$plugin_root/roles/acceptance-verifier.md" "$plugin_root/agents/acceptance-verifier.md"; do
  name="${verifier#"$plugin_root/"}"
  for needle in \
    PREVIOUS_VERIFICATION FIX_REPORT evidence.md snapshot.md REUSED: \
    'never reuse a `reverify` row' \
    'the full gate (local or `CI_PENDING`) is never skipped because of reuse' \
    'Run the test-integrity check of step 1 and every `Always: yes` row in every attempt' \
    'The fresh verifier is the only `PASS` authority' \
    'reused from verification-<n>.md, head <sha>, evidence <ref>' \
    'Source: verification-<n>'; do
    has "$verifier" "$name: $needle" "$needle"
  done
done
for fixer in "$plugin_root/roles/implementation-fixer.md" "$plugin_root/agents/implementation-fixer.md"; do
  has "$fixer" "${fixer#"$plugin_root/"}: changed path format" '- `<repository-relative path>`'
done
skill="$develop_corpus"
for needle in PREVIOUS_VERIFICATION: FIX_REPORT: evidenceReused= evidenceReverified=; do
  has "$skill" "develop-issue: $needle" "$needle"
done
for file in "$plugin_root/scripts/config.sh" "$plugin_root/README.md"; do
  for needle in CLAUDE_ISSUE_EVIDENCE_REUSE CLAUDE_ISSUE_IMPACT_SHARED_PATHS CLAUDE_ISSUE_IMPACT_UI_PATHS; do
    has "$file" "$(basename "$file"): $needle" "$needle"
  done
done
if bash "$plugin_root/scripts/roles.sh" check-sync >/dev/null; then
  pass 'roles.sh check-sync'
else
  fail 'roles.sh check-sync'
fi

tmp="$(fixture_tmpdir evidence-reuse-contract)"
trap 'rm -rf -- "$corpus_dir" "$tmp"' EXIT
repo="$tmp/repo"
mkdir -p "$repo/src/a" "$repo/src/b"
printf 'good\n' > "$repo/src/a/main.txt"
printf 'good\n' > "$repo/src/b/main.txt"
git -C "$repo" init -q
git -C "$repo" config user.name Test
git -C "$repo" config user.email test@example.com
git -C "$repo" config core.autocrlf false
git -C "$repo" config core.excludesfile /dev/null
git -C "$repo" add src/a/main.txt src/b/main.txt
git -C "$repo" commit -qm 'initial modules'
head="$(git -C "$repo" rev-parse HEAD)"
head="${head//$'\r'/}"
resolver="$plugin_root/scripts/evidence-impact.sh"
snapshot="$tmp/snapshot.md"
evidence="$tmp/evidence.md"
changed="$tmp/changed-paths.md"

make_check() {
  local module="$1"
  {
    printf '#!/usr/bin/env bash\nset -euo pipefail\n'
    printf 'counter=%q\nsource=%q\n' "$tmp/count-$module" "$repo/src/$module/main.txt"
    printf 'n=0\nif [[ -f "$counter" ]]; then n="$(cat "$counter")"; fi\nprintf "%%s\\n" "$((n + 1))" > "$counter"\n'
    printf '[[ "$(cat "$source")" == good ]]\n'
  } > "$tmp/check-$module.sh"
}
make_check a
make_check b
run_check() { bash "$tmp/check-$1.sh"; }
write_evidence() {
  local file="$1" row_head="$2"
  {
    printf '| Criterion | Kind | Paths | Evidence | Head | Result | Reusable | Always | Source |\n'
    printf '|---|---|---|---|---|---|---|---|---|\n'
    printf '| A | test | `src/a` | check-a.sh | %s | PASS | yes | no | verification-1 |\n' "$row_head"
    printf '| B | test | `src/b` | check-b.sh | %s | PASS | yes | no | verification-1 |\n' "$row_head"
  } > "$file"
}
resolve() {
  local evidence_file="$1" snapshot_file="$2"
  shift 2
  bash "$resolver" -C "$repo" resolve --evidence "$evidence_file" --snapshot "$snapshot_file" "$@"
}

if run_check a && run_check b; then pass 'attempt 1: both criteria PASS'; else fail 'attempt 1: both criteria PASS'; fi
count_is 'attempt 1: A ran once' "$tmp/count-a" 1
count_is 'attempt 1: B ran once' "$tmp/count-b" 1
bash "$resolver" -C "$repo" snapshot --out "$snapshot"
write_evidence "$evidence" "$head"

cp "$evidence" "$tmp/always-evidence.md"
printf '| Integrity | test | `src/b` | integrity check | %s | PASS | yes | yes | verification-1 |\n' "$head" >> "$tmp/always-evidence.md"
if always_result="$(resolve "$tmp/always-evidence.md" "$snapshot")"; then
  always_result="${always_result//$'\r'/}"
  contains 'Always: yes reruns without changes' '| Integrity | reverify | always_reverify | verification-1 |' "$always_result"
else
  fail 'Always: yes resolve exit 0'
fi

printf 'defective\n' > "$repo/src/a/main.txt"
git -C "$repo" add src/a/main.txt
git -C "$repo" commit -qm 'introduce A defect'
printf '%s\n' '- `src/a/main.txt`' > "$changed"
if impact="$(resolve "$evidence" "$snapshot" --changed "$changed")"; then
  impact="${impact//$'\r'/}"
  contains 'attempt 2: reuse count' 'REUSE: 1' "$impact"
  contains 'attempt 2: reverify count' 'REVERIFY: 1' "$impact"
  contains 'attempt 2: A reverified' '| A | reverify | path_changed:src/a/main.txt | verification-1 |' "$impact"
  contains 'attempt 2: B reused' '| B | reuse | unchanged | verification-1 |' "$impact"

  attempt_verdict=PASS
  a_result=BLOCKED
  if grep -Fq '| A | reverify |' <<<"$impact"; then
    if run_check a; then a_result=PASS; else a_result=FAIL; attempt_verdict=FAIL; fi
  else
    attempt_verdict=FAIL
  fi
  if grep -Fq '| B | reverify |' <<<"$impact"; then
    if run_check b; then :; else attempt_verdict=FAIL; fi
  elif ! grep -Fq '| B | reuse |' <<<"$impact"; then
    attempt_verdict=FAIL
  fi
  if [[ "$a_result" == FAIL && "$attempt_verdict" == FAIL ]]; then
    pass 'no false PASS for the defective module'
  else
    fail 'no false PASS for the defective module'
  fi
  if [[ "$(cat "$tmp/count-a")" == 2 && "$(cat "$tmp/count-b")" == 1 ]]; then
    pass 'fix loop saves one expensive command'
  else
    fail 'fix loop saves one expensive command'
  fi
else
  fail 'attempt 2: resolve exit 0'
fi

tree="$(git -C "$repo" rev-parse "$head^{tree}")"
tree="${tree//$'\r'/}"
stale_head="$(printf 'side commit\n' | git -C "$repo" commit-tree "$tree")"
stale_head="${stale_head//$'\r'/}"
write_evidence "$tmp/stale-evidence.md" "$stale_head"
if stale="$(resolve "$tmp/stale-evidence.md" "$snapshot" --changed "$changed")"; then
  stale="${stale//$'\r'/}"
  contains 'stale head: A reverify' '| A | reverify | stale_head | verification-1 |' "$stale"
  contains 'stale head: B reverify' '| B | reverify | stale_head | verification-1 |' "$stale"
  contains 'stale head: no reuse' 'REUSE: 0' "$stale"
  contains 'stale head: two reverified' 'REVERIFY: 2' "$stale"
  for module in a b; do
    if grep -Fq "| ${module^^} | reverify |" <<<"$stale"; then run_check "$module" || true; fi
  done
  count_is 'stale head reruns A' "$tmp/count-a" 3
  count_is 'stale head reruns B' "$tmp/count-b" 2
else
  fail 'stale head: resolve exit 0'
fi

if (( failures > 0 )); then printf '%s test(s) failed\n' "$failures" >&2; exit 1; fi
printf 'test-evidence-reuse-contract: all tests passed\n'
