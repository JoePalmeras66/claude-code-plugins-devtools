#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures+1)); }
check() {
  local label="$1" expected="$2" actual="$3"
  if grep -Fqx -- "$expected" <<<"$actual"; then pass "$label"; else fail "$label: expected $expected"; fi
}

tmp="$(fixture_tmpdir evidence-impact)"
trap 'rm -rf -- "$tmp"' EXIT
repo="$tmp/repo"
mkdir -p "$repo/src/a" "$repo/src/b" "$repo/tests" "$repo/.claude/worktrees/ignored"
printf 'a\n' > "$repo/src/a/main.txt"
printf 'b\n' > "$repo/src/b/main.txt"
printf 'test\n' > "$repo/tests/main.txt"
printf '{}\n' > "$repo/config.json"
git -C "$repo" init -q
git -C "$repo" config core.autocrlf false
git -C "$repo" config core.excludesfile /dev/null
for path in src/a/main.txt src/b/main.txt tests/main.txt config.json; do
  hash="$(git -C "$repo" hash-object -w -- "$repo/$path")"
  git -C "$repo" update-index --add --cacheinfo "100644,$hash,$path"
done
tree="$(git -C "$repo" write-tree)"
head="$(printf 'fixture\n' | git -C "$repo" -c user.name=Test -c user.email=test@example.com commit-tree "$tree")"
git -C "$repo" update-ref HEAD "$head"
resolver="$plugin_root/scripts/evidence-impact.sh"
snapshot="$tmp/snapshot.md"
evidence="$tmp/evidence.md"
out="$tmp/impact.md"
bash "$resolver" -C "$repo" snapshot --out "$snapshot"
printf 'ignored\n' > "$repo/.claude/worktrees/ignored/changed.txt"
bash "$resolver" -C "$repo" snapshot --out "$tmp/excluded.md"
if ! grep -Fq '.claude/worktrees' "$tmp/excluded.md"; then pass 'snapshot excludes worktrees'; else fail 'snapshot excludes worktrees'; fi

write_evidence() {
  {
    printf '| Criterion | Kind | Paths | Evidence | Head | Result | Reusable | Always | Source |\n|---|---|---|---|---|---|---|---|---|\n'
    printf '| A | test | `src/a` | command | %s | PASS | yes | no | verifier |\n' "$head"
    printf '| B | test | `src/b` | command | %s | PASS | yes | no | verifier |\n' "$head"
  } > "$evidence"
}
resolve() { bash "$resolver" -C "$repo" resolve --evidence "$evidence" --snapshot "$snapshot" "$@"; }
row() { printf '| %s | %s | %s | verifier | %s |' "$1" "$2" "$3" "$head"; }

write_evidence
printf 'changed\n' > "$repo/src/a/main.txt"
result="$(resolve --out "$out")"
check 'isolated module affected' "$(row A reverify path_changed:src/a/main.txt)" "$result"
check 'isolated module independent' "$(row B reuse unchanged)" "$result"
check 'isolated module reuse count' 'REUSE: 1' "$result"
check 'out mirrors stdout' "$result" "$(cat "$out")"

printf 'other\n' > "$repo/config.json"
result="$(resolve)"
check 'shared change root config' "$(row A reverify shared_change:config.json)" "$result"
check 'shared change root config all' "$(row B reverify shared_change:config.json)" "$result"
printf '{}\n' > "$repo/config.json"
printf 'claude\n' > "$repo/CLAUDE.md"
result="$(resolve)"
check 'shared change built-in' "$(row B reverify shared_change:CLAUDE.md)" "$result"
rm "$repo/CLAUDE.md"
result="$(CLAUDE_ISSUE_IMPACT_SHARED_PATHS=src/a resolve)"
check 'shared change configured' "$(row B reverify shared_change:src/a/main.txt)" "$result"

printf '| Unknown | test | unknown | command | %s | PASS | yes | no | verifier |\n' "$head" >> "$evidence"
printf '| Empty | test |  | command | %s | PASS | yes | no | verifier |\n' "$head" >> "$evidence"
printf '| Wildcard | test | * | command | %s | PASS | yes | no | verifier |\n' "$head" >> "$evidence"
result="$(resolve)"
check 'unknown paths' "$(row Unknown reverify unknown_paths)" "$result"
check 'empty paths' "$(row Empty reverify unknown_paths)" "$result"
check 'wildcard paths' "$(row Wildcard reverify unknown_paths)" "$result"
printf 'new\n' > "$repo/src/extra.txt"
result="$(resolve)"
check 'unknown unmapped change' "$(row B reverify unmapped_change:src/extra.txt)" "$result"
rm "$repo/src/extra.txt"

printf '| Security | test | `tests` | command | %s | PASS | yes | yes | verifier |\n' "$head" >> "$evidence"
printf 'a\n' > "$repo/src/a/main.txt"
result="$(resolve)"
check 'always_reverify without changes' "$(row Security reverify always_reverify)" "$result"
printf '| Failure | test | `src/b` | command | %s | FAIL | yes | no | verifier |\n' "$head" >> "$evidence"
result="$(resolve)"
check 'previous FAIL' "$(row Failure reverify previous_not_pass)" "$result"

fake=0000000000000000000000000000000000000000
printf '| Old | test | `src/b` | command | %s | PASS | yes | no | verifier |\n' "$fake" >> "$evidence"
result="$(resolve)"
check 'stale head' "| Old | reverify | stale_head | verifier | $fake |" "$result"
orphan="$(printf 'unrelated\n' | git -C "$repo" -c user.name=Test -c user.email=test@example.com commit-tree "$tree")"
printf '| Orphan | test | `src/b` | command | %s | PASS | yes | no | verifier |\n' "$orphan" >> "$evidence"
result="$(resolve)"
check 'non-ancestor row head' "| Orphan | reverify | stale_head | verifier | $orphan |" "$result"
sed "s/^HEAD: .*/HEAD: $orphan/" "$snapshot" > "$tmp/stale.md"
result="$(bash "$resolver" -C "$repo" resolve --evidence "$evidence" --snapshot "$tmp/stale.md")"
check 'stale snapshot' "$(row B reverify stale_snapshot)" "$result"

printf 'css\n' > "$repo/src/ui.css"
printf '| Browser | browser | `src/b` `src/ui.css` | command | %s | PASS | yes | no | verifier |\n' "$head" >> "$evidence"
result="$(CLAUDE_ISSUE_IMPACT_UI_PATHS=src/ui.css resolve)"
check 'browser UI change' "$(row Browser reverify ui_change:src/ui.css)" "$result"
rm "$repo/src/ui.css"

printf 'dirty\n' > "$repo/src/a/main.txt"
printf '%s\n' '- `tests/main.txt`' > "$tmp/changed.md"
result="$(resolve --changed "$tmp/changed.md")"
check 'unlisted dirty edit' "$(row A reverify path_changed:src/a/main.txt)" "$result"
result="$(resolve --changed "$tmp/missing.md")"
check 'unknown changes' "$(row B reverify unknown_changes)" "$result"
result="$(CLAUDE_ISSUE_EVIDENCE_REUSE=off resolve)"
check 'reuse disabled' "$(row B reverify reuse_disabled)" "$result"

if output="$(bash "$resolver" -C "$repo" resolve --evidence "$tmp/missing.md" --snapshot "$snapshot")"; then
  fail 'missing evidence exit 3'
else
  code=$?
  [[ "$code" == 3 ]] && check 'missing evidence exit 3' 'REUSE: 0' "$output" || fail "missing evidence exit 3: $code"
fi
printf 'invalid evidence\n' > "$tmp/malformed.md"
if output="$(bash "$resolver" -C "$repo" resolve --evidence "$tmp/malformed.md" --snapshot "$snapshot")"; then
  fail 'malformed evidence exit 3'
else
  code=$?
  [[ "$code" == 3 ]] && check 'malformed evidence exit 3' 'REUSE: 0' "$output" || fail "malformed evidence exit 3: $code"
fi
if bash "$resolver" -C "$repo" snapshot >/dev/null 2>&1; then fail 'usage exit 64'; else
  code=$?; [[ "$code" == 64 ]] && pass 'usage exit 64' || fail "usage exit 64: $code"
fi

if (( failures > 0 )); then printf '%s test(s) failed\n' "$failures" >&2; exit 1; fi
printf 'test-evidence-impact: all tests passed\n'
