#!/usr/bin/env bash
# Adapter values enter the generic mapper as opaque KEY=value records.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
adapter="$plugin_root/scripts/stack-proposals.sh"
resolver="$plugin_root/scripts/capabilities.sh"
tmp="$(fixture_tmpdir claude-capability-adapters-test)"
trap 'rm -rf "$tmp" || true' EXIT
mkdir -p "$tmp/norepo" "$tmp/xdist"
export GIT_DIR=/nonexistent

failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures + 1)); }

for stack in pytest gradle maven cargo npm pnpm yarn; do
  proposal="$(cd "$tmp/norepo" && bash "$adapter" "$stack")"
  mapped="$(cd "$tmp/norepo" && printf '%s\n' "$proposal" | bash "$resolver" map)"
  verify="$(printf '%s\n' "$proposal" | sed -n 's/^CLAUDE_ISSUE_VERIFY_CMD=//p')"
  focused="$(printf '%s\n' "$proposal" | sed -n 's/^CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX=//p')"
  roots="$(printf '%s\n' "$proposal" | sed -n 's/^CLAUDE_ISSUE_SOURCE_ROOTS=//p')"
  want="$(printf 'verify.full=%s\nverify.focused=%s\nsource_roots=%s' "$verify" "$focused" "$roots")"
  if [[ -n "$verify" && -n "$focused" && -n "$roots" && "$mapped" == "$want" ]]; then
    pass "$stack proposal maps verify and source roots in contract order"
  else
    fail "$stack proposal mapping (want '$want', got '$mapped')"
  fi
done

cat >"$tmp/xdist/pyproject.toml" <<'EOF'
[project]
name = "sample"
[project.optional-dependencies]
test = ["pytest-xdist>=3"]
EOF
parallel="$(cd "$tmp/norepo" && bash "$adapter" parallel pytest "$tmp/xdist" | bash "$resolver" map)"
[[ "$parallel" == 'verify.parallel=python -m pytest -n auto' ]] && pass 'xdist proposal maps to parallel capability' || fail "xdist parallel mapping (got '$parallel')"

for stack in gradle maven cargo npm pnpm yarn; do
  custom="acme-tool check --workers 3 --adapter=$stack"
  mapped="$(cd "$tmp/norepo" && printf 'CLAUDE_ISSUE_VERIFY_PARALLEL_CMD=%s\n' "$custom" | bash "$resolver" map)"
  [[ "$mapped" == "verify.parallel=$custom" ]] && pass "$stack custom parallel value maps opaquely" || fail "$stack custom parallel mapping (got '$mapped')"
done

if (( failures > 0 )); then printf '%s test(s) failed\n' "$failures" >&2; exit 1; fi
printf 'PASS: test-capability-adapters.sh\n'
