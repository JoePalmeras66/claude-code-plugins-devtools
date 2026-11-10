#!/usr/bin/env bash
# Compare jq process starts and wall time for the frozen and batched task builders.
# This file lives outside tests/test-*.sh; it is timing tooling, not a suite member.
set -euo pipefail
export LC_ALL=C

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
real_jq="$(command -v jq)"
base="${TMPDIR:-${TEMP:-/tmp}}"
if [[ $base == *\\* || $base == [A-Za-z]:* ]] && command -v cygpath >/dev/null 2>&1; then
  base="$(cygpath -u "$base")"
fi
tmp="$(mktemp -d "${base%/}/selective-tasks-jq.XXXXXX")"
trap 'rm -rf -- "${tmp:?}"' EXIT

cp -R "$plugin_root/scripts" "$tmp/legacy-scripts"
cp "$plugin_root/tests/fixtures/selective-tasks/legacy-selective-tasks.sh" "$tmp/legacy-scripts/selective-tasks.sh"
mkdir -p "$tmp/bin"
cat > "$tmp/bin/jq" <<'EOF'
#!/usr/bin/env bash
printf '1\n' >> "$JQ_COUNT_LOG"
exec "$REAL_JQ" "$@"
EOF
chmod +x "$tmp/bin/jq"
export REAL_JQ="$real_jq"

cat > "$tmp/mandatory.md" <<'EOF'
| Id | Criterion | Kind | Command | Depends | Mutates |
|---|---|---|---|---|---|
| ALWAYS-integrity | integrity | command | true | - | no |
EOF
cat > "$tmp/small-inventory.json" <<'EOF'
{"tests":[
  {"id":"a-test","adapter":"shell-internal","command":{"explicit":"true"}},
  {"id":"b-test","adapter":"shell-internal","command":{"explicit":"true"}}
]}
EOF

now_ms() {
  if [[ -n ${EPOCHREALTIME:-} ]]; then
    local t="${EPOCHREALTIME/[.,]/}"
    printf '%s\n' "$(( 10#$t / 1000 ))"
  else
    local ns
    ns="$(date +%s%N)"
    printf '%s\n' "$(( ns / 1000000 ))"
  fi
}

head_hash="$(git rev-parse HEAD)"
fp="$(printf '%s' 'issue-337-selective-tasks-jq' | git hash-object --stdin)"
write_selection() {
  local mode="$1" file="$2" selected=0 omitted=0 id decision reason hash
  shift 2
  {
    printf 'SELECTION=%s\nBASE: %s\nHEAD: %s\nWORKTREE: excluded\nFINGERPRINT: %s\n' \
      "$mode" "$head_hash" "$head_hash" "$fp"
    for id in "$@"; do
      if [[ $mode == all || $id == a-test ]]; then
        decision=selected; reason=all_or_changed; selected=$((selected + 1))
      else
        decision=not_selected; reason=unaffected; omitted=$((omitted + 1))
      fi
      hash="$(printf '%s %s' "$fp" "$id" | git hash-object --stdin)"
      printf 'DECISION %s %s %s %s\n' "$id" "$decision" "$reason" "$hash"
    done
    printf 'SELECTED: %s\nNOT_SELECTED: %s\n' "$selected" "$omitted"
  } > "$file"
}

run_builder() {
  local builder="$1" scenario="$2" variant="$3" inventory="$4" start end log
  log="$tmp/$scenario-$variant-jq.log"
  : > "$log"
  start="$(now_ms)"
  if ! JQ_COUNT_LOG="$log" PATH="$tmp/bin:$PATH" bash "$builder" build \
    --selection "$tmp/$scenario-selection.md" --inventory "$inventory" \
    --mandatory "$tmp/mandatory.md" --out "$tmp/$scenario-$variant-tasks.md" \
    --decisions "$tmp/$scenario-$variant-decisions.md" \
    > "$tmp/$scenario-$variant.stdout" 2> "$tmp/$scenario-$variant.stderr"; then
    printf 'selective-tasks-jq: %s %s builder failed\n' "$scenario" "$variant" >&2
    cat "$tmp/$scenario-$variant.stderr" >&2
    return 1
  fi
  end="$(now_ms)"
  if [[ ! -s "$tmp/$scenario-$variant-tasks.md" ]]; then
    printf 'selective-tasks-jq: %s %s builder wrote no tasks file\n' "$scenario" "$variant" >&2
    return 1
  fi
  run_ms=$((end - start))
  run_starts="$(wc -l < "$log")"
  run_starts="${run_starts//[[:space:]]/}"
}

# jq-1.8.2 on Git Bash writes CRLF: remove CR from each inventory ID.
"$real_jq" -r '.tests[].id' "$plugin_root/tests/inventory/test-inventory.json" > "$tmp/full-ids.txt"
full_ids=()
while IFS= read -r id; do
  id="${id%$'\r'}"
  [[ -n $id ]] && full_ids+=("$id")
done < "$tmp/full-ids.txt"
[[ ${#full_ids[@]} -gt 0 ]] || { printf 'selective-tasks-jq: empty repo inventory\n' >&2; exit 1; }

printf '| Scenario | Selected | Legacy jq starts | New jq starts | Legacy ms | New ms |\n'
printf '|---|---:|---:|---:|---:|---:|\n'
new_max=0
for scenario in small full-fallback; do
  if [[ $scenario == small ]]; then
    inventory="$tmp/small-inventory.json"; selected=1
    write_selection selective "$tmp/$scenario-selection.md" a-test b-test
  else
    inventory="$plugin_root/tests/inventory/test-inventory.json"
    selected="${#full_ids[@]}"
    write_selection all "$tmp/$scenario-selection.md" "${full_ids[@]}"
  fi
  run_builder "$tmp/legacy-scripts/selective-tasks.sh" "$scenario" legacy "$inventory"
  legacy_ms="$run_ms"; legacy_starts="$run_starts"
  run_builder "$plugin_root/scripts/selective-tasks.sh" "$scenario" new "$inventory"
  new_ms="$run_ms"; new_starts="$run_starts"
  (( new_starts <= 1 )) || { printf 'selective-tasks-jq: new builder started jq %s times\n' "$new_starts" >&2; exit 1; }
  (( new_starts > new_max )) && new_max="$new_starts"
  printf '| %s | %s | %s | %s | %s | %s |\n' \
    "$scenario" "$selected" "$legacy_starts" "$new_starts" "$legacy_ms" "$new_ms"
done
printf 'JQ_STARTS_NEW_MAX: %s\n' "$new_max"
