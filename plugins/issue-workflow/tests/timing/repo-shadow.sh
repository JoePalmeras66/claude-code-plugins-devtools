#!/usr/bin/env bash
# Real-repository selective shadow evaluation (issue #282).
#  select  : per matrix scenario, a temp git repo with dummy files at the real
#            paths, change-impact.sh against the real inventory, selective-tasks.sh
#            build, then the scenario expectations and a reference oracle (every
#            tests/test-*.sh naming a changed file's basename must be selected).
#  compare : joins every scenario's selection with one parallel-gate.sh log of the
#            complete suite on the same HEAD (selective-shadow.sh compare/aggregate)
#            and records per-test duration sums, medians and p95 (all vs selected).
#  report  : deterministic Markdown/JSON report of the two phases.
# Runs no test file and never the verification command itself.
set -euo pipefail
export LC_ALL=C GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

plugin_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
repo_root="$(cd -- "$plugin_root/../.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
scripts="$plugin_root/scripts"
default_matrix="$plugin_root/tests/fixtures/selective-eval/repo-shadow-matrix.json"
default_inventory="$plugin_root/tests/inventory/test-inventory.json"
usage() { printf 'usage: repo-shadow.sh select [--matrix F] [--inventory F] --out-dir D | compare --out-dir D --gate-log F | report --out-dir D [--format md|json]\n' >&2; exit 64; }
die() { printf 'repo-shadow: %s\n' "$1" >&2; exit 3; }
jqr() { jq -r "$@" | tr -d '\r'; }

(( $# > 0 )) || usage
action="$1"; shift
matrix="$default_matrix" inventory="$default_inventory" out_dir='' gate_log='' format=md
while (( $# )); do
  (( $# >= 2 )) && [[ -n $2 ]] || usage
  case "$action:$1" in
    select:--matrix) matrix="$2" ;;
    select:--inventory) inventory="$2" ;;
    select:--out-dir|compare:--out-dir|report:--out-dir) out_dir="$2" ;;
    compare:--gate-log) gate_log="$2" ;;
    report:--format) format="$2" ;;
    *) usage ;;
  esac
  shift 2
done
[[ -n $out_dir ]] || usage
case "$action:$format" in select:md|compare:md|report:md|report:json) ;; *) usage ;; esac
[[ $action != compare || -n $gate_log ]] || usage
command -v jq >/dev/null && command -v git >/dev/null || die 'jq and git are required'

# ------------------------------------------------------------------ select
commit_n=1
# fast_import <repo> <ops...>: one commit on master; an op is "M <path>", "D <path>" or "R <old> <new>".
fast_import() {
  local repo="$1" op path content parent when; shift
  when=$commit_n; commit_n=$((commit_n+1))
  parent="$(git -C "$repo" rev-parse -q --verify HEAD 2>/dev/null || true)"
  {
    printf 'commit refs/heads/master\nauthor Test <test@example.com> %s +0000\ncommitter Test <test@example.com> %s +0000\ndata 6\ncommit\n' "$when" "$when"
    [[ -n $parent ]] && printf 'from %s\n' "$parent"
    for op in "$@"; do
      case $op in
        M\ *) path="${op#M }"; content="content $when $path"
              printf 'M 100644 inline %s\ndata %s\n%s\n' "$path" "$((${#content}+1))" "$content" ;;
        D\ *) printf 'D %s\n' "${op#D }" ;;
        R\ *) printf 'R %s\n' "${op#R }" ;;
      esac
    done
    printf '\n'
  } | git -C "$repo" fast-import --quiet
  git -C "$repo" read-tree -u --reset HEAD
}

select_run() {
  [[ -r $matrix ]] || die "matrix not readable: $matrix"
  [[ -r $inventory ]] || die "inventory not readable: $inventory"
  jq -e '.schemaVersion == 1 and (.scenarios | type == "array" and length > 0)
         and ([.scenarios[].id] == ([.scenarios[].id] | sort))
         and ([.scenarios[].id] | length == (unique | length))' "$matrix" >/dev/null || die 'malformed matrix'
  mkdir -p "$out_dir"
  local total id class kind expect_kind fewer raw sel selected n base_paths=() ops=() op path base f tid
  tmp="$(fixture_tmpdir repo-shadow)"
  trap 'rm -rf -- "${tmp:?}"' EXIT
  total="$(jqr '.tests | length' "$inventory")"
  mapfile -t base_paths < <(jqr '[.scenarios[].changes[] | sub("^[MD] "; "") | split(" ")[]] | unique[]' "$matrix")
  local -A excluded=() is_sel=() test_ids=()
  # test file name -> inventory id, loaded once
  while IFS=$'	' read -r f tid; do [[ -n $f ]] && test_ids[$f]="$tid"; done     < <(jqr '.tests[] | [(.command.args | sub(".*/"; "")), .id] | @tsv' "$inventory")
  while IFS= read -r tid; do [[ -n $tid ]] && excluded[$tid]=1; done < <(jqr '(.oracleExclude // [])[].test' "$matrix")
  { printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n|---|---|---|---|---|---|\n'
    printf '| ALWAYS-1 | always | command | true | - | no |\n'; } > "$tmp/mandatory.md"
  : > "$tmp/results.jsonl"
  local failures=0
  while IFS= read -r id; do
    class="$(jqr --arg i "$id" '.scenarios[] | select(.id == $i) | .class' "$matrix")"
    expect_kind="$(jqr --arg i "$id" '.scenarios[] | select(.id == $i) | .expect.selection' "$matrix")"
    fewer="$(jqr --arg i "$id" '.scenarios[] | select(.id == $i) | .expect.fewerThanAll' "$matrix")"
    mapfile -t ops < <(jqr --arg i "$id" '.scenarios[] | select(.id == $i) | .changes[]' "$matrix")
    local repo="$tmp/repo-$id" dir="$out_dir/$id"
    mkdir -p "$repo" "$dir"
    git -C "$repo" init -q
    git -C "$repo" config core.autocrlf false
    git -C "$repo" config core.excludesfile /dev/null
    local base_ops=()
    for path in "${base_paths[@]}"; do base_ops+=("M $path"); done
    fast_import "$repo" "${base_ops[@]}"
    fast_import "$repo" "${ops[@]}"
    raw="$dir/selection-raw.md"; sel="$dir/selection.md"
    bash "$scripts/change-impact.sh" -C "$repo" select --inventory "$inventory" --base HEAD~1 --head HEAD --no-worktree --out "$raw" >/dev/null \
      || die "change-impact.sh failed for $id"
    bash "$scripts/selective-tasks.sh" build --selection "$raw" --inventory "$inventory" --mandatory "$tmp/mandatory.md" \
      --out "$tmp/tasks-$id.md" --decisions "$sel" >/dev/null || die "selective-tasks.sh build failed for $id"
    kind="$(sed -n 's/^SELECTION: *//p; s/^SELECTION=//p' "$raw" | sed -n 1p | tr -d '\r')"
    mapfile -t selected < <(sed -n 's/^| \([^ |]*\) | selected | .*/\1/p' "$sel" | tr -d '\r' | sort)
    n=${#selected[@]}
    is_sel=()
    for tid in "${selected[@]}"; do is_sel[$tid]=1; done
    # expectations
    local missing=() oracle=() verdict=PASS
    while IFS= read -r tid; do [[ -n $tid && -z ${is_sel[$tid]+x} ]] && missing+=("$tid"); done \
      < <(jqr --arg i "$id" '.scenarios[] | select(.id == $i) | .expect.mustSelect[]' "$matrix")
    [[ $kind == "$expect_kind" ]] || verdict=FAIL
    ((${#missing[@]} == 0)) || verdict=FAIL
    if [[ $fewer == true ]]; then (( n < total )) || verdict=FAIL; fi
    if [[ $kind == all ]]; then (( n == total )) || verdict=FAIL; fi
    # reference oracle: every test file naming a changed basename must be selected
    for op in "${ops[@]}"; do
      for path in ${op#? }; do
        while IFS= read -r f; do
          [[ -n $f ]] || continue
          tid="${test_ids[${f##*/}]:-}"
          [[ -n $tid && -z ${excluded[$tid]+x} && -z ${is_sel[$tid]+x} ]] || continue
          [[ " ${oracle[*]-} " == *" $tid "* ]] || oracle+=("$tid")
        done < <(grep -lF -- "${path##*/}" "$plugin_root"/tests/test-*.sh || true)
      done
    done
    ((${#oracle[@]} == 0)) || verdict=FAIL
    [[ $verdict == PASS ]] || failures=$((failures+1))
    jq -nc --arg id "$id" --arg class "$class" --arg kind "$kind" --arg expect "$expect_kind" \
      --argjson total "$total" --argjson selected "$n" --arg verdict "$verdict" \
      --arg diag "$(sed -n 's/^DIAG \([^ ]*\).*/\1/p' "$raw" | tr -d '\r' | sort -u | paste -sd, -)" \
      --arg changed "$(sed -n 's/^DOMAIN \([^ ]*\) changed$/\1/p' "$raw" | tr -d '\r' | sort -u | paste -sd, -)" \
      --arg consumers "$(sed -n 's/^DOMAIN \([^ ]*\) consumer$/\1/p' "$raw" | tr -d '\r' | sort -u | paste -sd, -)" \
      --arg missing "${missing[*]-}" --arg oracle "$(printf '%s\n' "${oracle[@]-}" | sed '/^$/d' | sort | paste -sd' ' -)" \
      '{id: $id, class: $class, selection: $kind, expected: $expect, total: $total, selected: $selected,
        diag: ($diag | split(",") | map(select(length > 0))), changed: ($changed | split(",") | map(select(length > 0))),
        consumers: ($consumers | split(",") | map(select(length > 0))),
        missing: ($missing | split(" ") | map(select(length > 0))), oracleMisses: ($oracle | split(" ") | map(select(length > 0))),
        verdict: $verdict}' >> "$tmp/results.jsonl"
  done < <(jqr '.scenarios[].id' "$matrix")
  jq -s --argjson failures "$failures" '{scenarios: ., failures: $failures, verdict: (if $failures == 0 then "PASS" else "FAIL" end)}' \
    "$tmp/results.jsonl" | tr -d '\r' > "$out_dir/select.json"
  rm -f -- "${out_dir:?}/compare.json"
  jqr '.scenarios[] | "SCENARIO \(.id) \(.selection) \(.selected)/\(.total) \(.verdict)" + (if (.missing|length) > 0 then " missing=" + (.missing|join(",")) else "" end) + (if (.oracleMisses|length) > 0 then " false_negative=" + (.oracleMisses|join(",")) else "" end)' "$out_dir/select.json"
  printf 'REPO_SHADOW_SELECT: %s\n' "$(jqr .verdict "$out_dir/select.json")"
  ((failures == 0))
}

# ------------------------------------------------------------------ compare
compare_run() {
  [[ -r $out_dir/select.json ]] || die 'run select first'
  [[ -r $gate_log ]] || die "gate log not readable: $gate_log"
  local id f status ms rc shadows=() gate=PASS line
  tmp="$(fixture_tmpdir repo-shadow-compare)"
  trap 'rm -rf -- "${tmp:?}"' EXIT
  inventory="$default_inventory"
  # gate log -> id<TAB>result<TAB>ms
  : > "$tmp/gate.tsv"
  while IFS= read -r line; do
    line="${line%$'\r'}"
    if [[ $line =~ ^(PASS|FAIL)\ (([^ ]*/)?test-([A-Za-z0-9_.-]+)\.sh)\ exit=([0-9]+)(\ ([0-9]+)ms)? ]]; then
      status="${BASH_REMATCH[1]}"; id="iw-${BASH_REMATCH[4]}"; ms="${BASH_REMATCH[7]:-}"
      [[ $status == PASS ]] || gate=FAIL
      printf '%s\t%s\t%s\n' "$id" "$status" "$ms" >> "$tmp/gate.tsv"
    fi
  done < "$gate_log"
  { printf '| Test | Result |\n|---|---|\n'
    while IFS= read -r id; do
      status="$(awk -F '\t' -v i="$id" '$1 == i {print $2; exit}' "$tmp/gate.tsv")"
      printf '| %s | %s |\n' "$id" "${status:-MISSING}"
    done < <(jqr '.tests[].id' "$inventory" | sort); } > "$out_dir/actual.md"
  : > "$tmp/compare.jsonl"
  while IFS= read -r id; do
    if (cd -- "$repo_root" && bash "$scripts/selective-shadow.sh" compare --decisions "$out_dir/$id/selection.md" \
          --actual "$out_dir/actual.md" --full-gate "$gate" --out "$out_dir/$id/shadow.md"); then rc=0; else rc=$?; fi
    case $rc in 0|1|7) ;; *) die "selective-shadow.sh compare exit $rc for $id" ;; esac
    shadows+=("$out_dir/$id/shadow.md")
    sed -n 's/^| \([^ |]*\) | selected | .*/\1/p' "$out_dir/$id/selection.md" | tr -d '\r' > "$tmp/sel"
    jq -Rn --arg id "$id" --rawfile sel "$tmp/sel" --rawfile gate "$tmp/gate.tsv" --rawfile shadow "$out_dir/$id/shadow.md" '
      def stats: sort as $s | ($s | length) as $n
        | {count: $n, sumMs: ($s | add // 0),
           medianMs: (if $n == 0 then 0 else $s[(($n - 1) / 2 | floor)] end),
           p95Ms: (if $n == 0 then 0 else $s[((($n * 95 + 99) / 100 | floor) - 1)] end)};
      ($sel | split("\n") | map(select(length > 0))) as $selected
      | [$gate | split("\n")[] | select(length > 0) | split("\t") | select(.[2] != "") | {id: .[0], ms: (.[2] | tonumber)}] as $rows
      | ($shadow | split("\n")) as $lines
      | def field($k): ($lines[] | select(startswith($k + ": ")) | ltrimstr($k + ": "));
      {id: $id, falseNegatives: (field("FALSE_NEGATIVES") | tonumber), escalations: (field("ESCALATIONS") | tonumber),
       shadowVerdict: field("SHADOW_VERDICT"),
       all: ([$rows[].ms] | stats), selectedTests: ([$rows[] | select(.id as $i | $selected | index($i)) | .ms] | stats)}' \
      | tr -d '\r' >> "$tmp/compare.jsonl"
  done < <(jqr '.scenarios[].id' "$out_dir/select.json")
  if bash "$scripts/selective-shadow.sh" aggregate "${shadows[@]}" > "$out_dir/aggregate.txt"; then rc=0; else rc=$?; fi
  tr -d '\r' < "$out_dir/aggregate.txt" > "$tmp/agg" && cat "$tmp/agg" > "$out_dir/aggregate.txt"
  jq -s --arg gate "$gate" --rawfile agg "$out_dir/aggregate.txt" '
    ($agg | split("\n") | map(select(contains(": ")) | split(": ") | {key: .[0], value: .[1]}) | from_entries) as $a
    | {fullGate: $gate, fullGateRuns: ($a.FULL_GATE_RUNS | tonumber), falseNegatives: ($a.FALSE_NEGATIVES | tonumber),
       escalations: ($a.ESCALATIONS | tonumber), aggregate: $a.SHADOW_AGGREGATE, scenarios: .}' "$tmp/compare.jsonl" \
    | tr -d '\r' > "$out_dir/compare.json"
  cat "$out_dir/aggregate.txt"
  return "$rc"
}

# ------------------------------------------------------------------ report
report_run() {
  [[ -r $out_dir/select.json ]] || die 'run select first'
  local compare='null'
  [[ -r $out_dir/compare.json ]] && compare="$(tr -d '\r' < "$out_dir/compare.json")"
  if [[ $format == json ]]; then
    jq -S --argjson c "$compare" '{select: ., compare: $c}' "$out_dir/select.json" | tr -d '\r'
    return
  fi
  jqr --argjson c "$compare" '
    def reasons: if (.diag | length) > 0 then "DIAG " + (.diag | join(","))
                 else "changed " + (.changed | join(",")) + (if (.consumers | length) > 0 then "; consumers " + (.consumers | join(",")) else "" end) end;
    def lst: if length == 0 then "-" else join(",") end;
    (.scenarios) as $s
    | (if $c == null then
        "| Scenario | Class | Selection | Selected/Total | Reasons | Missing | Oracle misses | Verdict |",
        "|---|---|---|---|---|---|---|---|",
        ($s[] | "| \(.id) | \(.class) | \(.selection) | \(.selected)/\(.total) | \(reasons) | \(.missing | lst) | \(.oracleMisses | lst) | \(.verdict) |")
      else
        "| Scenario | Class | Selection | Selected/Total | Reasons | Oracle misses | False negatives | Escalations | All median/p95 ms | Selected median/p95 ms | Verdict |",
        "|---|---|---|---|---|---|---|---|---|---|---|",
        ($s[] | . as $r | ($c.scenarios[] | select(.id == $r.id)) as $g
          | "| \($r.id) | \($r.class) | \($r.selection) | \($r.selected)/\($r.total) | \($r | reasons) | \($r.oracleMisses | lst) | \($g.falseNegatives) | \($g.escalations) | \($g.all.medianMs)/\($g.all.p95Ms) | \($g.selectedTests.medianMs)/\($g.selectedTests.p95Ms) | \($r.verdict)/\($g.shadowVerdict) |")
      end),
      "",
      "SCENARIOS: \($s | length)",
      "SELECTIVE_FEWER_THAN_ALL: \([$s[] | select(.selection == "selective" and .selected < .total)] | length)",
      "CONSERVATIVE_ALL: \([$s[] | select(.selection == "all")] | length)",
      "ORACLE_MISSES: \([$s[].oracleMisses[]] | length)",
      "REPO_SHADOW_SELECT: \(.verdict)",
      (if $c == null then empty else
        "FULL_GATE: \($c.fullGate)", "FULL_GATE_RUNS: \($c.fullGateRuns)", "FALSE_NEGATIVES: \($c.falseNegatives)",
        "ESCALATIONS: \($c.escalations)", "SHADOW_AGGREGATE: \($c.aggregate)" end)' "$out_dir/select.json"
}

case "$action" in
  select) select_run ;;
  compare) compare_run ;;
  report) report_run ;;
  *) usage ;;
esac
