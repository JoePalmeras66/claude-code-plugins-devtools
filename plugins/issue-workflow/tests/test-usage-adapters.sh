#!/usr/bin/env bash
# Provider usage observations from saved pane fixtures. Covers AC-16, V-1,
# and V-4 without starting either provider or sending a prompt.
set -euo pipefail
trap 'echo "test-usage-adapters: failed at line $LINENO" >&2' ERR

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
adapter="$plugin_root/scripts/usage-adapters.sh"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
for script in "$adapter" "$plugin_root/scripts/usage-adapters/claude.sh" "$plugin_root/scripts/usage-adapters/codex.sh"; do bash -n "$script"; done
tmp="$(fixture_tmpdir usage-adapters-test)"
trap 'rm -rf "$tmp"' EXIT
pane="$tmp/pane.txt"
export TZ=UTC
berlin_8am=1700035200
[[ ! -f /usr/share/zoneinfo/Europe/Berlin ]] || berlin_8am=1700031600

run() {
  set +e
  bash "$adapter" "$@" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(tr -d '\r' <"$tmp/out")"
  [[ "$(wc -l <"$tmp/out")" -eq 1 ]] || { echo "expected one JSON line: $out" >&2; exit 1; }
  jq -e . <<<"$out" >/dev/null
}
expect_reset() {
  local kind="$1" text="$2" expected="$3" source="$4"
  printf '%s\n' "$text" >"$pane"
  run reset-at "$kind" --pane-file "$pane" --now 1700000000
  [[ "$rc" -eq 0 ]] || exit 1
  jq -e --argjson reset "$expected" --argjson source "$source" \
    '.resetAt == $reset and .resetSource == $source' <<<"$out" >/dev/null
}
expect_capacity() {
  local kind="$1" text="$2" ere="$3" expected="$4"
  printf '%s\n' "$text" >"$pane"
  USAGE_EXHAUSTED_ERE="$ere" run capacity "$kind" --pane-file "$pane"
  [[ "$rc" -eq 0 ]] || exit 1
  jq -e --arg value "$expected" '.capacity == $value' <<<"$out" >/dev/null
}

for kind in claude codex; do
  # AC-16: there is no documented recovery event available to this CLI adapter.
  run native-events "$kind"
  [[ "$rc" -eq 0 ]] || exit 1
  jq -e '.supported == false and (.evidence | type == "string" and length > 20)' <<<"$out" >/dev/null

  # V-1: the profile's ERE, not a provider-specific hard-coded pattern,
  # supplies usage-limit detection. Both providers use identical semantics.
  expect_capacity "$kind" 'quota gone' 'quota gone|out of tokens' exhausted
  expect_capacity "$kind" 'ordinary ready pane' 'quota gone|out of tokens' available
  expect_capacity "$kind" '' 'quota gone' unknown
  expect_capacity "$kind" 'ordinary ready pane' '' unknown
  expect_capacity "$kind" 'quota gone' 'out of tokens' available
  expect_capacity "$kind" 'quota gone' '[' unknown

  # V-4: absolute UTC and offset timestamps, relative waits, past times,
  # and absent/invalid reset data have deterministic results.
  expect_reset "$kind" 'Resets at 2023-11-14T22:15:00Z' 1700000100 '"reset_timestamp"'
  expect_reset "$kind" 'Resets at 2023-11-14T23:15:00+01:00' 1700000100 '"reset_timestamp"'
  expect_reset "$kind" 'Retry-After: 120' 1700000120 '"retry_after"'
  expect_reset "$kind" 'Try again in 2 minutes 5 seconds' 1700000125 '"retry_after"'
  expect_reset "$kind" 'Resets at 2020-01-01T00:00:00Z' 1577836800 '"reset_timestamp"'
  expect_reset "$kind" 'No reset time shown' null null
  expect_reset "$kind" 'Resets at yesterday' null null
  expect_reset "$kind" 'Resets at 2023-99-99T25:00:00Z' null null
  expect_reset "$kind" 'Resets at 2023-11-14T22:15:00' null null
  expect_reset "$kind" 'Resets at 2023-11-14T22:15:00Zgarbage' null null
  expect_reset "$kind" 'Retry-After: nonsense' null null
  expect_reset "$kind" 'Retry-After: 120 nonsense' null null
  expect_reset "$kind" 'Try again in 5' null null
  expect_reset "$kind" 'Try again in 5 minutes nonsense' null null

  # Clock times as the CLIs print them; now is 22:13:20 in the host zone (UTC).
  expect_reset "$kind" "You've hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/codex/settings/usage to purchase more credits or try again at 11:39 PM." 1700005140 '"reset_timestamp"'
  expect_reset "$kind" 'limit reached, resets 11pm' 1700002800 '"reset_timestamp"'
  expect_reset "$kind" 'limit reached, resets 12am' 1700006400 '"reset_timestamp"'
  expect_reset "$kind" 'limit reached, resets 8am (Europe/Berlin)' "$berlin_8am" '"reset_timestamp"'
  expect_reset "$kind" 'limit reached, resets 8am (No/Such_Zone)' 1700035200 '"reset_timestamp"'
  # With a date, as Codex prints a reset on another day.
  expect_reset "$kind" 'purchase more credits or try again at Nov 16th, 2023 3:39 PM.' 1700149140 '"reset_timestamp"'
  expect_reset "$kind" 'resets November 16, 2023 at 3pm' 1700146800 '"reset_timestamp"'
  expect_reset "$kind" 'resets Nov 16, 3pm (UTC)' 1700146800 '"reset_timestamp"'
  expect_reset "$kind" 'resets Jan 2, 3pm' 1704207600 '"reset_timestamp"'
  expect_reset "$kind" 'try again at Feb 31st, 2023 3:39 PM.' null null
  # Passed minutes or hours ago: an old message, not tomorrow.
  expect_reset "$kind" 'try again at 3:39 PM.' null null
  expect_reset "$kind" 'try again at 10:00 PM.' null null
  # The same after midnight (00:43:20): 11:15 PM was yesterday, not tonight.
  printf 'try again at 11:15 PM.\n' >"$pane"
  run reset-at "$kind" --pane-file "$pane" --now 1700009000
  jq -e '.resetAt == null' <<<"$out" >/dev/null
  expect_reset "$kind" 'try again at 13:00 PM.' null null
  expect_reset "$kind" 'try again at 3:75 PM.' null null
  expect_reset "$kind" 'try again at 3:39 PM or later' null null
  # The newest message is the last one.
  expect_reset "$kind" $'Retry-After: 120\nmore work\nRetry-After: 300' 1700000300 '"retry_after"'
done

run capacity unknown --pane-file "$pane"
[[ "$rc" -eq 3 && "$out" == '{"error":"unknown_provider"}' ]] || exit 1
run native-events unknown
[[ "$rc" -eq 3 && "$out" == '{"error":"unknown_provider"}' ]] || exit 1
run capacity claude --now nonsense
[[ "$rc" -eq 64 && "$out" == '{"error":"usage"}' ]] || exit 1

# The library can be sourced without running its CLI entry point.
# Known limit lines are removed once each; an equal line below newer output stays.
source "$adapter"
old=$'working\nquota gone\n> idle'
known="$(usage_known_limits "$old" 'quota gone')"
[[ "$(jq length <<<"$known" | tr -d '\r')" == 1 ]] || exit 1
[[ "$(usage_strip_known "$old" 'quota gone' "$known")" == $'working\n> idle' ]] || exit 1
[[ "$(usage_strip_known "$old"$'\ncontinue\nquota gone' 'quota gone' "$known")" == $'working\n> idle\ncontinue\nquota gone' ]] || exit 1
twice=$'a\nb\nquota gone\na\nb\nquota gone'
known="$(usage_known_limits $'a\nb\nquota gone' 'quota gone')"
[[ "$(usage_strip_known "$twice" 'quota gone' "$known" | grep -c 'quota gone')" == 1 ]] || exit 1
# The context above a known line can have scrolled out of the read.
[[ -z "$(usage_strip_known 'quota gone' 'quota gone' "$known")" ]] || exit 1
[[ "$(usage_known_limits 'ready' 'quota gone')" == '[]' && "$(usage_strip_known 'quota gone' 'quota gone' '[]')" == 'quota gone' ]] || exit 1

lib_out="$(bash -c 'source "$1"; usage_adapter_load claude; usage_capacity "ready" "exhausted"' _ "$adapter")"
[[ "$lib_out" == available ]] || exit 1
echo 'test-usage-adapters: ok'
