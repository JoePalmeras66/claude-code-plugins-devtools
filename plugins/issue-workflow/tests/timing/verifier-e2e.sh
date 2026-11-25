#!/usr/bin/env bash
# End-to-end verifier timing harness for issue #339 (raw schema iw.verifier-e2e v1).
# Tooling outside the tests/test-*.sh suite glob.
#
#   run --scenario selective|full-gate|fail-fast --variant NAME=KEY=VAL[,KEY=VAL...]|NAME=-
#       [--variant ...] --runs N (>=3) --out DIR [--tasks FILE] [--files FILE] [--jobs N]
#       [--run-timeout SECONDS] [--profile-children] [-C REPO]
#     Runs every variant N times, interleaved per run index (A1 B1 A2 B2 ...), and
#     appends one JSON object per run to DIR/runs.jsonl. Each run gets its own
#     private dir DIR/runs/<scenario>-<variant>-<run>, TMPDIR and stdin /dev/null;
#     every CLAUDE_ISSUE_* variable is unset, so variants differ only in their keys.
#     Gain-relevant time is the outer wallMs only. Guards: a pre-existing non-empty
#     run dir -> stale_output (never read); --run-timeout -> timeout; processes
#     whose command line carries the run's private dir after the run -> killed,
#     orphan; HEAD/tree/inventory differing from the first run -> fingerprint_drift.
#     No guard ever turns a non-complete run into PASS. --profile-children adds one
#     extra profiled:true run per variant (BASH_ENV spawn-profile hook) whose bash
#     process count is childProcesses; profiled runs never enter wall statistics.
#     Children that are not bash (sh, git hooks, native exes) are a known gap.
#   summarize --in FILE [--json OUT] [--budget FILE]
#   compare --in FILE --scenario S --baseline A --candidate B [--budget FILE] [--strict]
#     FILE is runs.jsonl or an archive object {"schema":"iw.verifier-e2e",...,"runs":[...]}.
#     Statistics: only status=="complete" and not profiled runs; median, nearest-rank
#     p95, spread = max - min. gain needs the candidate median lower by more than
#     both the baseline spread and minDeltaMs with p95 not higher; refuted when the
#     candidate median is >= the baseline median; else inconclusive.
#
# Exit codes: 0 ok (also with warnings), 2 parity failure or fingerprint drift,
# 3 insufficient_runs, 4 warnings under --strict (local only), 64 usage, 69 jq missing.
# Output of this harness is measurement only and has no evidence authority.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
default_budget="$plugin_root/timing/benchmark-budget.json"
hook="$plugin_root/tests/timing/spawn-profile-hook.sh"

usage() {
  cat >&2 <<'EOF'
usage: verifier-e2e.sh run --scenario selective|full-gate|fail-fast --variant NAME=SPEC [--variant ...]
                           --runs N --out DIR [--tasks FILE] [--files FILE] [--jobs N]
                           [--run-timeout SECONDS] [--profile-children] [-C REPO]
       verifier-e2e.sh summarize --in FILE [--json OUT] [--budget FILE]
       verifier-e2e.sh compare --in FILE --scenario S --baseline A --candidate B [--budget FILE] [--strict]
EOF
  exit 64
}

command -v jq >/dev/null 2>&1 || { printf 'verifier-e2e: jq is required\n' >&2; exit 69; }

now_ms() { local us="${EPOCHREALTIME/[.,]/}"; printf '%s' "$((us / 1000))"; }
abs_path() { local p="$1"; printf '%s/%s' "$(cd "$(dirname "$p")" && pwd)" "$(basename "$p")"; }
sha1_of() { sha1sum | cut -d' ' -f1; }

budget_block() {
  local file="$1"
  jq -c '(.verifierE2e // {}) as $b
    | {decision: ($b.decision // "warn"), minRuns: ($b.minRuns // 3), medianPct: ($b.medianPct // 10),
       p95Pct: ($b.p95Pct // 25), minDeltaMs: ($b.minDeltaMs // 2000), noiseRule: ($b.noiseRule // "spread")}' \
    <"$file" | tr -d '\r'
}

load_runs() {
  jq -c 'if type == "object" and has("runs") then .runs[] else . end' <"$1" | tr -d '\r'
}

# ---------------------------------------------------------------------- run
cmd_run() {
  local scenario='' runs='' out='' tasks='' files='' jobs=4 run_timeout='' profile=false repo=''
  local -a variant_names=() variant_specs=()
  while (( $# )); do
    case "$1" in
      --scenario) (( $# >= 2 )) || usage; case "$2" in selective|full-gate|fail-fast) ;; *) usage ;; esac; scenario="$2"; shift 2 ;;
      --variant) (( $# >= 2 )) && [[ $2 =~ ^[A-Za-z0-9_.-]+=(-|[A-Za-z_][A-Za-z0-9_]*=[^,]*(,[A-Za-z_][A-Za-z0-9_]*=[^,]*)*)$ ]] || usage
        variant_names+=("${2%%=*}"); variant_specs+=("${2#*=}"); shift 2 ;;
      --runs) (( $# >= 2 )) && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage; runs="$((10#$2))"; shift 2 ;;
      --out) (( $# >= 2 )) && [[ -n $2 ]] || usage; out="$2"; shift 2 ;;
      --tasks) (( $# >= 2 )) && [[ -n $2 ]] || usage; tasks="$2"; shift 2 ;;
      --files) (( $# >= 2 )) && [[ -n $2 ]] || usage; files="$2"; shift 2 ;;
      --jobs) (( $# >= 2 )) && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage; jobs="$((10#$2))"; shift 2 ;;
      --run-timeout) (( $# >= 2 )) && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage; run_timeout="$((10#$2))"; shift 2 ;;
      --profile-children) profile=true; shift ;;
      -C) (( $# >= 2 )) && [[ -d $2 ]] || usage; repo="$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  [[ -n $scenario && -n $out && -n $runs ]] && (( runs >= 3 && ${#variant_names[@]} >= 1 )) || usage
  local n
  for (( n=0; n<${#variant_names[@]}; n++ )); do
    local m
    for (( m=0; m<n; m++ )); do [[ ${variant_names[$m]} != "${variant_names[$n]}" ]] || usage; done
  done
  [[ -n $repo ]] || repo="$(cd "$plugin_root/../.." && pwd)"
  repo="$(cd "$repo" && pwd)"
  if [[ $scenario == full-gate ]]; then
    [[ -n $files && -f $files ]] || usage
    files="$(abs_path "$files")"
  else
    [[ -n $tasks ]] || tasks="$plugin_root/tests/fixtures/verifier-e2e/tasks-$scenario.md"
    [[ -f $tasks ]] || usage
    tasks="$(abs_path "$tasks")"
  fi
  [[ -n $run_timeout ]] && ! command -v timeout >/dev/null 2>&1 && { printf 'verifier-e2e: timeout(1) missing\n' >&2; exit 69; }
  mkdir -p "$out/runs"
  out="$(cd "$out" && pwd)"
  local jsonl="$out/runs.jsonl"
  touch "$jsonl"

  local platform cpus test_list_sha inventory_file
  platform="$(uname -s)"
  cpus="$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || echo 0)"
  if [[ $scenario == full-gate ]]; then
    test_list_sha="$(tr -d '\r' <"$files" | sed '/^[[:space:]]*$/d' | sort | sha1_of)"
  else
    test_list_sha="$(tr -d '\r' <"$tasks" | sha1_of)"
  fi
  inventory_file="${CLAUDE_ISSUE_TEST_INVENTORY:-$repo/plugins/issue-workflow/tests/inventory/test-inventory.json}"
  [[ $inventory_file == /* || $inventory_file == [A-Za-z]:* ]] || inventory_file="$repo/$inventory_file"

  local -a unset_args=()
  local var
  while IFS= read -r var; do unset_args+=(-u "$var"); done < <(compgen -e | grep '^CLAUDE_ISSUE_' || true)

  local first_fp=''
  one_run() {
    local name="$1" spec="$2" idx="$3" profiled="$4"
    local slug="$scenario-$name-$idx"
    [[ $profiled == true ]] && slug="$slug-profiled"
    local dir="$out/runs/$slug" status=complete
    local head tree inv cfg load
    head="$(git -C "$repo" rev-parse HEAD 2>/dev/null | tr -d '\r')" || head=unavailable
    tree="$(cd "$repo" && bash "$plugin_root/scripts/full-gate-policy.sh" tree 2>/dev/null | sed -n 's/^TREE: //p' | tr -d '\r')" || tree=''
    [[ -n $tree ]] || tree=unavailable
    if [[ -f $inventory_file ]]; then inv="$(git hash-object "$inventory_file" 2>/dev/null | tr -d '\r')" || inv=unavailable
    else inv=unavailable; fi
    local -a env_pairs=()
    if [[ $spec != - ]]; then IFS=',' read -r -a env_pairs <<<"$spec"; fi
    if (( ${#env_pairs[@]} )); then cfg="$(printf '%s\n' "${env_pairs[@]}" | sort | sha1_of)"
    else cfg="$(printf '' | sha1_of)"; fi
    load="$(ps -e 2>/dev/null | tail -n +2 | wc -l | tr -d ' ')"
    local fp="$head $tree $inv"
    [[ -n $first_fp ]] || first_fp="$fp"

    if [[ -e $dir ]] && [[ -n $(ls -A "$dir" 2>/dev/null) ]]; then
      jq -cn --arg scenario "$scenario" --arg variant "$name" --argjson run "$idx" --arg platform "$platform" \
        --argjson cpus "$cpus" --arg head "$head" --arg tree "$tree" --arg inv "$inv" --arg cfg "$cfg" \
        --arg tl "$test_list_sha" --argjson load "${load:-0}" --argjson profiled "$profiled" '
        {schema: "iw.verifier-e2e", scenario: $scenario, variant: $variant, run: $run, platform: $platform,
         cpus: $cpus, head: $head, tree: $tree, inventorySha: $inv, configFingerprint: $cfg, testListSha: $tl,
         loadProcs: $load, wallMs: null, runnerWallMs: null, criticalPathMs: null, sumTaskMs: null, exit: null,
         verdict: null, tasks: {}, assertions: {}, notRun: [], childProcesses: null, status: "stale_output",
         profiled: $profiled}' | tr -d '\r' >>"$jsonl"
      printf 'verifier-e2e: %s status=stale_output (run dir not empty: %s)\n' "$slug" "$dir" >&2
      return 0
    fi
    mkdir -p "$dir/tmp" "$dir/logs" "$dir/events"
    local spawn_log="$dir/spawn.tsv"
    local -a extra=(TMPDIR="$dir/tmp")
    if [[ $profiled == true ]]; then : >"$spawn_log"; extra+=(BASH_ENV="$hook" IW_SPAWN_PROFILE_LOG="$spawn_log"); fi
    local -a runner
    if [[ $scenario == full-gate ]]; then
      local -a gate_files=()
      mapfile -t gate_files < <(tr -d '\r' <"$files" | sed '/^[[:space:]]*$/d')
      runner=(bash "$plugin_root/scripts/parallel-gate.sh" --jobs "$jobs" --log-dir "$dir/logs" --events-dir "$dir/events" "${gate_files[@]}")
    else
      runner=(bash "$plugin_root/scripts/verify-tasks.sh" run --tasks "$tasks" --out-dir "$dir/out" --jobs "$jobs")
    fi
    local -a tpre=()
    [[ -z $run_timeout ]] || tpre=(timeout -k 5 "$run_timeout")
    local start end rc=0
    start="$(now_ms)"
    (cd "$repo" && "${tpre[@]}" env "${unset_args[@]}" -u BASH_ENV -u IW_SPAWN_PROFILE_LOG "${extra[@]}" "${env_pairs[@]}" \
      "${runner[@]}" >"$dir/runner.log" 2>"$dir/runner.err.log" </dev/null) || rc=$?
    end="$(now_ms)"
    local wall=$((end - start))
    if [[ -n $run_timeout ]] && (( rc == 124 || rc == 137 )); then status=timeout; fi

    # Orphan guard: only processes carrying this run's private dir marker.
    local -a markers=("$dir")
    if command -v cygpath >/dev/null 2>&1; then markers+=("$(cygpath -m "$dir")" "$(cygpath -w "$dir")"); fi
    # A marked process's descendants (e.g. its sleep child) are killed with it,
    # but only marked processes are counted.
    local orphans=0 line pid ppid mk ps_snapshot
    local -A kill_set=()
    ps_snapshot="$(ps -ef 2>/dev/null | tail -n +2 || true)"
    while IFS= read -r line; do
      [[ -n $line ]] || continue
      for mk in "${markers[@]}"; do
        [[ $line == *"$mk"* ]] || continue
        pid="$(awk '{print $2}' <<<"$line")"
        [[ $pid =~ ^[0-9]+$ && $pid != "$$" && $pid != "$BASHPID" ]] || continue
        kill_set[$pid]=1
        orphans=$((orphans + 1))
        break
      done
    done <<<"$ps_snapshot"
    if (( orphans > 0 )); then
      local added=1
      while (( added )); do
        added=0
        while read -r _ pid ppid _; do
          [[ $pid =~ ^[0-9]+$ && $ppid =~ ^[0-9]+$ && -n ${kill_set[$ppid]+x} && -z ${kill_set[$pid]+x} ]] || continue
          kill_set[$pid]=1; added=1
        done <<<"$ps_snapshot"
      done
      for pid in "${!kill_set[@]}"; do kill -9 "$pid" 2>/dev/null || true; done
    fi
    if (( orphans > 0 )) && [[ $status == complete ]]; then status=orphan; fi
    if [[ $fp != "$first_fp" && $status == complete ]]; then status=fingerprint_drift; fi

    local timing='' verdict='' aggregate=''
    if [[ $scenario == full-gate ]]; then
      timing="$(ls -d "$dir"/events/*/timing.json 2>/dev/null | head -1 || true)"
    else
      timing="$dir/out/timing.json"; aggregate="$dir/out/aggregate.md"
    fi
    if [[ -n $aggregate && -f $aggregate ]]; then
      verdict="$(sed -n 's/^TASKS_VERDICT: //p' "$aggregate" | tr -d '\r' | head -1)"
    elif [[ $scenario == full-gate && -n $timing && -f $timing ]]; then
      verdict="$(jq -r '.status // ""' <"$timing" | tr -d '\r')"
    fi
    if [[ $status == complete ]]; then
      if [[ -z $timing || ! -f $timing ]] || ! jq -e '(.total_wall_ms | type == "number") and (.tasks | type == "array")' <"$timing" >/dev/null 2>&1; then
        status=failed_run
      elif ! { [[ $rc == 0 && $verdict == PASS ]] || [[ $rc == 1 && $verdict == FAIL ]]; }; then
        status=failed_run
      fi
    fi

    # Per-task assertion counts from the log each task's evidence names.
    local assertions_file="$dir/assertions.jsonl" id log count
    : >"$assertions_file"
    if [[ -n $timing && -f $timing ]]; then
      while IFS= read -r id; do
        log=''
        if [[ $scenario == full-gate ]]; then
          log="$dir/logs/$(basename "$id").log"
        elif [[ -f $dir/out/tasks/$id.md ]]; then
          log="$(awk -F'|' 'NR==3 {gsub(/^[ \t]+|[ \t]+$/, "", $10); print $10}' "$dir/out/tasks/$id.md" | tr -d '\r')"
        fi
        count=0
        if [[ -n $log && -f $log ]]; then count="$(grep -cE '^(PASS|ok)([[:space:]]|$)' "$log" || true)"; fi
        jq -cn --arg id "$id" --argjson c "${count:-0}" '{($id): $c}' | tr -d '\r' >>"$assertions_file"
      done < <(jq -r '.tasks[].id' <"$timing" | tr -d '\r')
    fi
    local children=null
    if [[ $profiled == true ]]; then
      if [[ -s $spawn_log ]]; then children="$(grep -c "^bash"$'\t' "$spawn_log" || true)"; else children=null; fi
    fi
    local timing_json='{}'
    if [[ -n $timing && -f $timing ]] && jq -e . <"$timing" >/dev/null 2>&1; then timing_json="$(tr -d '\r' <"$timing")"; fi
    local exit_json="$rc"

    jq -cn --arg scenario "$scenario" --arg variant "$name" --argjson run "$idx" --arg platform "$platform" \
      --argjson cpus "$cpus" --arg head "$head" --arg tree "$tree" --arg inv "$inv" --arg cfg "$cfg" \
      --arg tl "$test_list_sha" --argjson load "${load:-0}" --argjson wall "$wall" --argjson exit "$exit_json" \
      --arg verdict "$verdict" --argjson children "$children" --arg status "$status" \
      --argjson profiled "$profiled" --argjson orphans "$orphans" \
      --slurpfile asserts "$assertions_file" --argjson t "$timing_json" '
      ($t.fail_fast.not_run // []) as $nr
      | {schema: "iw.verifier-e2e", scenario: $scenario, variant: $variant, run: $run, platform: $platform,
         cpus: $cpus, head: $head, tree: $tree, inventorySha: $inv, configFingerprint: $cfg, testListSha: $tl,
         loadProcs: $load, wallMs: $wall,
         runnerWallMs: ($t.total_wall_ms // null),
         criticalPathMs: (if ($t.tasks // []) | map(.end_ms | numbers) | length > 0 and ($t.run_start_ms | type == "number")
                          then (($t.tasks | map(.end_ms | numbers) | max) - $t.run_start_ms) else null end),
         sumTaskMs: (if ($t.tasks // []) | length > 0 then ($t.tasks | map(.active_ms // 0) | add) else null end),
         exit: $exit,
         verdict: (if $verdict == "" then null else $verdict end),
         tasks: (($t.tasks // []) | map({(.id): (if (.id as $i | $nr | index($i)) != null then "NOT_RUN" else .status end)}) | add // {}),
         assertions: ($asserts | add // {}),
         notRun: $nr,
         childProcesses: $children,
         status: $status,
         profiled: $profiled}
      | if $status == "orphan" then . + {orphanCount: $orphans} else . end' | tr -d '\r' >>"$jsonl"
    printf 'verifier-e2e: %s status=%s wallMs=%s exit=%s verdict=%s\n' "$slug" "$status" "$wall" "$rc" "${verdict:--}" >&2
  }

  local idx v
  for (( idx=1; idx<=runs; idx++ )); do
    for (( v=0; v<${#variant_names[@]}; v++ )); do
      one_run "${variant_names[$v]}" "${variant_specs[$v]}" "$idx" false
    done
  done
  if [[ $profile == true ]]; then
    for (( v=0; v<${#variant_names[@]}; v++ )); do
      one_run "${variant_names[$v]}" "${variant_specs[$v]}" 1 true
    done
  fi
  printf 'verifier-e2e: runs=%s\n' "$jsonl"
}

# ------------------------------------------------------------- statistics
jq_defs='
def stat(f):
  (map(f) | map(select(type == "number")) | sort) as $v
  | ($v | length) as $n
  | if $n == 0 then {n: 0, median: "unavailable", p95: "unavailable", min: "unavailable", max: "unavailable", spread: "unavailable"}
    else {n: $n,
          median: (($v[(($n - 1) / 2 | floor)] + $v[($n / 2 | floor)]) / 2),
          p95: $v[(($n * 0.95 | ceil) - 1)],
          min: $v[0], max: $v[-1], spread: ($v[-1] - $v[0])} end;
def counted: map(select(.status == "complete" and ((.profiled // false) | not)));
def profiledComplete: map(select(.status == "complete" and (.profiled // false)));
'

cmd_summarize() {
  local in='' json_out='' budget="$default_budget"
  while (( $# )); do
    case "$1" in
      --in) (( $# >= 2 )) && [[ -f $2 ]] || usage; in="$2"; shift 2 ;;
      --json) (( $# >= 2 )) && [[ -n $2 ]] || usage; json_out="$2"; shift 2 ;;
      --budget) (( $# >= 2 )) && [[ -f $2 ]] || usage; budget="$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  [[ -n $in ]] || usage
  local b result
  b="$(budget_block "$budget")"
  result="$(load_runs "$in" | jq -cs --argjson b "$b" "$jq_defs"'
    group_by([.scenario, .variant]) | map(
      (counted) as $c | (profiledComplete) as $p
      | {scenario: .[0].scenario, variant: .[0].variant, runs: length, n: ($c | length),
         status: (if ($c | length) < $b.minRuns then "insufficient_runs" else "ok" end),
         wallMs: ($c | stat(.wallMs)), criticalPathMs: ($c | stat(.criticalPathMs)),
         sumTaskMs: ($c | stat(.sumTaskMs)), childProcesses: ($p | stat(.childProcesses)),
         nonComplete: (map(select(.status != "complete")) | map({run, status, profiled: (.profiled // false)}))})
    | {schema: "iw.verifier-e2e-summary", version: 1, minRuns: $b.minRuns, groups: .,
       status: (if any(.[]; .status == "insufficient_runs") or length == 0 then "insufficient_runs" else "ok" end)}' | tr -d '\r')"
  printf '%s\n' "$result"
  [[ -z $json_out ]] || printf '%s\n' "$result" >"$json_out"
  [[ $(jq -r '.status' <<<"$result" | tr -d '\r') == ok ]] || exit 3
}

cmd_compare() {
  local in='' scenario='' baseline='' candidate='' budget="$default_budget" strict=false
  while (( $# )); do
    case "$1" in
      --in) (( $# >= 2 )) && [[ -f $2 ]] || usage; in="$2"; shift 2 ;;
      --scenario) (( $# >= 2 )) && [[ -n $2 ]] || usage; scenario="$2"; shift 2 ;;
      --baseline) (( $# >= 2 )) && [[ -n $2 ]] || usage; baseline="$2"; shift 2 ;;
      --candidate) (( $# >= 2 )) && [[ -n $2 ]] || usage; candidate="$2"; shift 2 ;;
      --budget) (( $# >= 2 )) && [[ -f $2 ]] || usage; budget="$2"; shift 2 ;;
      --strict) strict=true; shift ;;
      *) usage ;;
    esac
  done
  [[ -n $in && -n $scenario && -n $baseline && -n $candidate && $baseline != "$candidate" ]] || usage
  local b result
  b="$(budget_block "$budget")"
  result="$(load_runs "$in" | jq -cs --argjson b "$b" --arg s "$scenario" --arg base "$baseline" --arg cand "$candidate" "$jq_defs"'
    map(select(.scenario == $s and ((.profiled // false) | not))) as $all
    | ($all | map(select(.variant == $base))) as $braw | ($all | map(select(.variant == $cand))) as $craw
    | ($braw | counted) as $bc | ($craw | counted) as $cc | ($bc + $cc) as $both
    | ($bc | stat(.wallMs)) as $bw | ($cc | stat(.wallMs)) as $cw
    | (($braw + $craw) | any(.[]; .status == "fingerprint_drift")) as $drift
    | ($bc | map(.tasks) | unique) as $btasks
    | ([$both[] | .notRun[]?] | unique) as $nr
    | {scenario: $s, baseline: $base, candidate: $cand,
       parity: {
         sameTestList: (($both | map(.testListSha) | unique | length) == 1),
         sameFingerprint: ((($both | map([.head, .tree, .inventorySha, .platform]) | unique | length) == 1) and ($drift | not)),
         sameVerdict: (($both | map(.verdict) | unique | length) == 1),
         sameTaskResults: (if $s == "fail-fast" then
             (($btasks | length) == 1) and all($cc[]; . as $r | ($r.tasks | keys) == ($btasks[0] | keys)
               and all($r.tasks | to_entries[]; .value == $btasks[0][.key]
                 or (.value == "NOT_RUN" and ($r.tasks | to_entries | any(.value == "FAIL")))))
           else (($both | map(.tasks) | unique | length) == 1) end),
         sameAssertions: (($both | map(.assertions | with_entries(select(.key as $k | $nr | index($k) | not))) | unique | length) == 1),
         sameCoverage: ((($both | map(.tasks | keys) | unique | length) == 1) and (($both | map(.inventorySha) | unique | length) == 1))},
       nBaseline: ($bc | length), nCandidate: ($cc | length),
       baselineMedianMs: $bw.median, candidateMedianMs: $cw.median,
       baselineP95Ms: $bw.p95, candidateP95Ms: $cw.p95, baselineSpreadMs: $bw.spread}
    | if .nBaseline < $b.minRuns or .nCandidate < $b.minRuns then . + {status: "insufficient_runs"}
      else . + {status: "ok"} end
    | if .status == "ok" then
        . + {deltaMedianMs: (.baselineMedianMs - .candidateMedianMs),
             deltaMedianPct: (if .baselineMedianMs == 0 then null else ((.baselineMedianMs - .candidateMedianMs) * 100 / .baselineMedianMs) end),
             deltaP95Ms: (.baselineP95Ms - .candidateP95Ms),
             deltaP95Pct: (if .baselineP95Ms == 0 then null else ((.baselineP95Ms - .candidateP95Ms) * 100 / .baselineP95Ms) end)}
        | . + {hypothesis: (if (.deltaMedianMs > .baselineSpreadMs) and (.deltaMedianMs > $b.minDeltaMs) and (.candidateP95Ms <= .baselineP95Ms) then "gain"
                            elif .candidateMedianMs >= .baselineMedianMs then "refuted" else "inconclusive" end)}
        | . + {recommendation: (if .hypothesis == "gain" then "recommend opt-in" elif .hypothesis == "refuted" then "refuted" else "keep opt-in" end)}
        | . + {warnings: ([
            (if (.candidateMedianMs - .baselineMedianMs) > $b.minDeltaMs and .baselineMedianMs > 0
                and ((.candidateMedianMs - .baselineMedianMs) * 100 / .baselineMedianMs) > $b.medianPct
             then "median regression \(.candidateMedianMs - .baselineMedianMs)ms > \($b.medianPct)% of baseline" else empty end),
            (if (.candidateP95Ms - .baselineP95Ms) > $b.minDeltaMs and .baselineP95Ms > 0
                and ((.candidateP95Ms - .baselineP95Ms) * 100 / .baselineP95Ms) > $b.p95Pct
             then "p95 regression \(.candidateP95Ms - .baselineP95Ms)ms > \($b.p95Pct)% of baseline" else empty end)])}
      else . + {deltaMedianMs: null, deltaMedianPct: null, deltaP95Ms: null, deltaP95Pct: null,
                hypothesis: "inconclusive", recommendation: "keep opt-in", warnings: ["insufficient_runs"]} end
    | . + {decision: $b.decision, evidenceAuthority: "none"}' | tr -d '\r')"
  printf '%s\n' "$result"
  jq -r '"| Scenario | Baseline | Candidate | Median base ms | Median cand ms | Delta median ms | P95 base ms | P95 cand ms | Spread base ms | Hypothesis | Parity |",
         "|---|---|---|---|---|---|---|---|---|---|---|",
         "| \(.scenario) | \(.baseline) | \(.candidate) | \(.baselineMedianMs) | \(.candidateMedianMs) | \(.deltaMedianMs) | \(.baselineP95Ms) | \(.candidateP95Ms) | \(.baselineSpreadMs) | \(.hypothesis) | \(if (.parity | all(.[]; .)) then "ok" else "FAIL" end) |"' \
    <<<"$result" | tr -d '\r'
  local w
  while IFS= read -r w; do
    [[ -n $w ]] && printf 'verifier-e2e: warn %s\n' "$w"
  done < <(jq -r '.warnings[]' <<<"$result" | tr -d '\r')
  local status parity_ok warn_count
  status="$(jq -r '.status' <<<"$result" | tr -d '\r')"
  parity_ok="$(jq -r '.parity | all(.[]; .)' <<<"$result" | tr -d '\r')"
  warn_count="$(jq -r '.warnings | length' <<<"$result" | tr -d '\r')"
  [[ $status == ok ]] || exit 3
  [[ $parity_ok == true ]] || { printf 'verifier-e2e: parity failure or fingerprint drift\n' >&2; exit 2; }
  if [[ $strict == true ]] && (( warn_count > 0 )); then exit 4; fi
  exit 0
}

(( $# >= 1 )) || usage
sub="$1"; shift
case "$sub" in
  run) cmd_run "$@" ;;
  summarize) cmd_summarize "$@" ;;
  compare) cmd_compare "$@" ;;
  *) usage ;;
esac
