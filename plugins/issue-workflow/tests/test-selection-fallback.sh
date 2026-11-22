#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
export LC_ALL=C

tmp="$(fixture_tmpdir selection-fallback)"
trap 'rm -rf -- "$tmp"' EXIT
inventory="$plugin_root/tests/inventory/test-inventory.json"
resolver="$plugin_root/scripts/test-inventory.sh"
reporter="$plugin_root/scripts/selection-report.sh"
failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures+1)); }

total_domains="$(jq '.domains | length' "$inventory")"
total_tests="$(jq '.tests | length' "$inventory")"

run_case() {
  local name="$1" class="$2" mode="$3" selection_mode path kind id decision
  shift 3
  : > "$tmp/$name.changes"
  for path in "$@"; do
    kind=M
    [[ $path == new-unmapped.txt ]] && kind=A
    printf '%s %s\n' "$kind" "$path" >> "$tmp/$name.changes"
  done

  bash "$resolver" resolve "$inventory" --changes "$tmp/$name.changes" > "$tmp/$name.resolve" || return 1
  bash "$resolver" trace "$inventory" --changes "$tmp/$name.changes" > "$tmp/$name.trace" || return 1
  grep -Fqx "SELECTION=$mode" "$tmp/$name.resolve" || return 1
  grep -Fqx "SELECTION=$mode" "$tmp/$name.trace" || return 1
  selection_mode=$mode
  case "$class" in shared|security|runner) selection_mode=all ;; esac

  {
    printf 'SELECTION=%s\nFINGERPRINT: fallback-fixture\n' "$selection_mode"
    sed 's/^/CHANGE /' "$tmp/$name.changes"
    while IFS= read -r id; do
      decision=not_selected
      if grep -Fq "TEST $id " "$tmp/$name.resolve"; then decision=selected; fi
      printf 'DECISION %s %s fixture hash\n' "$id" "$decision"
    done < <(jq -r '.tests[].id' "$inventory" | tr -d '\r')
  } > "$tmp/$name.selection"

  bash "$reporter" explain --selection "$tmp/$name.selection" --inventory "$inventory" --out "$tmp/$name.report" || return 1
  grep -Fqx 'EXPLAIN_STATUS: OK' "$tmp/$name.report" || return 1
  grep -Fqx "SELECTION: $selection_mode" "$tmp/$name.report" || return 1
  if [[ $class == - ]]; then
    grep -Fq '| - |' "$tmp/$name.report" || return 1
  else
    grep -Fq "| conservative:$class |" "$tmp/$name.report" || return 1
  fi
  if awk -F '|' '$4 ~ /^[[:space:]]*not_selected[[:space:]]*$/ && $6 !~ /no path from \{/ {bad=1} END {exit bad}' "$tmp/$name.report"; then :; else return 1; fi
  if [[ $mode == all ]]; then
    [[ $(grep -c '^DOMAIN ' "$tmp/$name.resolve") == "$total_domains" ]] || return 1
    [[ $(grep -c '^TEST ' "$tmp/$name.resolve") == "$total_tests" ]] || return 1
    grep -Fqx "SELECTED: $total_tests/$total_tests" "$tmp/$name.report" || return 1
  fi
}

if run_case shared shared selective plugins/issue-workflow/failure-taxonomy.json &&
   grep -Fqx 'MAP plugins/issue-workflow/failure-taxonomy.json * shared' "$tmp/shared.trace" &&
   [[ $(grep -c '^DOMAIN .* shared$' "$tmp/shared.resolve") == "$total_domains" ]] &&
   [[ $(grep -c '^TEST ' "$tmp/shared.resolve") == "$total_tests" ]]; then
  pass 'shared fallback selects every domain'
else fail 'shared fallback'; fi

if run_case unknown unknown all new-unmapped.txt &&
   grep -Fqx 'DIAG unmapped_path new-unmapped.txt' "$tmp/unknown.resolve" &&
   grep -Fqx 'MAP new-unmapped.txt - unmapped' "$tmp/unknown.trace" &&
   grep -Fqx 'FALLBACK all:unmapped_path' "$tmp/unknown.trace"; then
  pass 'unknown fallback selects every domain'
else fail 'unknown fallback'; fi

if run_case security security selective \
     plugins/issue-workflow/scripts/hooks/require-run-quiet.sh \
     plugins/issue-workflow/scripts/roles.sh &&
   grep -Fqx 'MAP plugins/issue-workflow/scripts/hooks/require-run-quiet.sh * shared' "$tmp/security.trace" &&
   grep -Fqx 'MAP plugins/issue-workflow/scripts/roles.sh * shared' "$tmp/security.trace" &&
   [[ $(grep -c '^DOMAIN .* shared$' "$tmp/security.resolve") == "$total_domains" ]] &&
   [[ $(grep -c '^TEST ' "$tmp/security.resolve") == "$total_tests" ]]; then
  pass 'security fallback selects every domain'
else fail 'security fallback'; fi

if run_case release release selective plugins/issue-workflow/.claude-plugin/plugin.json &&
   grep -Fqx 'DOMAIN release changed' "$tmp/release.resolve" &&
   grep -Fqx 'DOMAIN workflow-contract consumer' "$tmp/release.resolve" &&
   grep -Fqx 'MAP plugins/issue-workflow/.claude-plugin/plugin.json release changed' "$tmp/release.trace" &&
   jq -r 'def closure($ids): ([.domains[] | select(.consumes as $cs | any($cs[]; . as $c | any($ids[]; . == $c))) | .id] + $ids | unique) as $next | if $next == $ids then $ids else closure($next) end; closure(["release"])[]' "$inventory" | tr -d '\r' | sort > "$tmp/release.expected" &&
   sed -n 's/^DOMAIN \([^ ]*\) .*/\1/p' "$tmp/release.resolve" | sort > "$tmp/release.actual" &&
   cmp -s "$tmp/release.expected" "$tmp/release.actual"; then
  pass 'release fallback selects full consumer closure'
else fail 'release fallback'; fi

if run_case runner runner selective \
     plugins/issue-workflow/scripts/verify-tasks.sh \
     plugins/issue-workflow/scripts/run-quiet.sh &&
   grep -Fqx 'MAP plugins/issue-workflow/scripts/verify-tasks.sh * shared' "$tmp/runner.trace" &&
   grep -Fqx 'MAP plugins/issue-workflow/scripts/run-quiet.sh * shared' "$tmp/runner.trace" &&
   [[ $(grep -c '^DOMAIN .* shared$' "$tmp/runner.resolve") == "$total_domains" ]] &&
   [[ $(grep -c '^TEST ' "$tmp/runner.resolve") == "$total_tests" ]]; then
  pass 'runner fallback selects every domain'
else fail 'runner fallback'; fi

planning=plugins/issue-workflow/scripts/work-packages.sh
herdr=plugins/issue-workflow/scripts/herdr.sh
if run_case planning '-' selective "$planning" &&
   run_case herdr '-' selective "$herdr" &&
   run_case multi multi-domain selective "$planning" "$herdr" &&
   grep -Fqx "MAP $planning planning changed" "$tmp/multi.trace" &&
   grep -Fqx "MAP $herdr herdr changed" "$tmp/multi.trace"; then
  sed -n 's/^TEST \([^ ]*\) .*/\1/p' "$tmp/planning.resolve" | sort -u > "$tmp/planning.ids"
  sed -n 's/^TEST \([^ ]*\) .*/\1/p' "$tmp/herdr.resolve" | sort -u > "$tmp/herdr.ids"
  sed -n 's/^TEST \([^ ]*\) .*/\1/p' "$tmp/multi.resolve" | sort -u > "$tmp/multi.ids"
  cat "$tmp/planning.ids" "$tmp/herdr.ids" | sort -u > "$tmp/union.ids"
  if cmp -s "$tmp/union.ids" "$tmp/multi.ids" &&
     [[ $(wc -l < "$tmp/multi.ids") -ge $(wc -l < "$tmp/planning.ids") ]] &&
     [[ $(wc -l < "$tmp/multi.ids") -ge $(wc -l < "$tmp/herdr.ids") ]]; then
    pass 'multi-domain fallback is union of both closures'
  else fail 'multi-domain closure'; fi
else fail 'multi-domain fallback'; fi

(( failures == 0 ))
