#!/usr/bin/env bash
# Process-start profiler for the issue-workflow tests (issue #333).
#
# Usage:
#   spawn-profile.sh run --out <dir> [--runs N] [--variant baseline|profiled|both]
#                        <test file>...
#   spawn-profile.sh report --in <dir> [--in <dir>...] --json <out.json>
#                           --md <out.md> [--top N]
#
# `run` executes every test file N times (default 3, must be >= 3) with
# `bash <file>`, each run with a private TMPDIR, stdin from /dev/null and every
# CLAUDE_ISSUE_* variable unset. `both` (the default) interleaves baseline and
# profiled runs per index (B1 P1 B2 P2 B3 P3) to spread host drift. A profiled
# run exports BASH_ENV=tests/timing/spawn-profile-hook.sh and
# IW_SPAWN_PROFILE_LOG=<dir>/<slug>.p<i>.spawn.tsv; a baseline run exports
# neither. User/sys CPU comes from the `times` children line of the run's
# subshell; waitMs = wall - user - sys (floor 0) is an estimate. On Linux
# /usr/bin/time (when present) adds fs inputs/outputs and context switches;
# elsewhere they are null with a gap. Per run one JSON line goes to
# <dir>/runs.jsonl; <dir>/meta.json describes HEAD, tree, worktree state, host,
# platform, tool versions, CPUs, load and the command line. Logs stay in <dir>
# and are never copied into the repository.
#
# `report` (jq required) aggregates one or more run dirs into a JSON and a
# Markdown report: per file and variant median/p95/min/max of wall/user/sys/
# wait, the instrumentation cost per file, process starts per exe class
# (bash, herdr, jq, git, coreutils = the other wrapped names, sleep), a hotspot
# ranking per call site and a `gaps` array naming every null value and why.
# Call-site and command-line paths are made repo-relative; paths outside the
# repository become <tmp>/<basename>. A secret scan runs over both outputs; a
# match removes them and exits 1.
#
# Exit codes: 0 success; 1 a run failed, baseline and profiled results
# (exit/marker/logLines) differ for a file, or the report found a secret;
# 64 usage error.
#
# This file lives outside the tests/test-*.sh glob on purpose: it is tooling,
# not a suite member, and is not run by CI.
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$script_dir/../../../.." && pwd)
hook="$script_dir/spawn-profile-hook.sh"
secret_pattern='gh[pousr]_[A-Za-z0-9]{20,}|sk-[A-Za-z0-9]{20,}|(TOKEN|SECRET|PASSWORD|API_KEY)='

usage() {
  printf 'usage: %s run --out <dir> [--runs N] [--variant baseline|profiled|both] <test file>...\n' "$(basename "$0")" >&2
  printf '       %s report --in <dir> [--in <dir>...] --json <out.json> --md <out.md> [--top N]\n' "$(basename "$0")" >&2
  exit 64
}

die_usage() {
  printf 'spawn-profile: %s\n' "$1" >&2
  usage
}

need_jq() {
  command -v jq >/dev/null 2>&1 || die_usage 'jq is required'
}

# Repo-relative path, or <tmp>/<basename> for any other absolute path.
norm_path() {
  local p=$1
  if [[ $p == "$repo_root"/* ]]; then
    printf '%s' "${p#"$repo_root"/}"
  elif [[ $p == /* || $p == [A-Za-z]:* ]]; then
    printf '<tmp>/%s' "${p##*/}"
  else
    printf '%s' "$p"
  fi
}

platform_kind() {
  local s
  s=$(uname -s)
  s=${s%%_*}
  printf '%s' "${s,,}"
}

load_avg() {
  if [[ -r /proc/loadavg ]]; then
    local a _
    read -r a _ </proc/loadavg
    printf '%s' "$a"
  else
    printf 'null'
  fi
}

# `times` children line "0m1.234s 0m0.567s" -> "<user_ms> <sys_ms>".
parse_times() {
  local line out=() t re='^([0-9]+)m([0-9]+)[.,]([0-9]+)s$' frac
  line=$(sed -n 2p "$1")
  for t in $line; do
    if [[ $t =~ $re ]]; then
      frac="${BASH_REMATCH[3]}000"
      out+=($((10#${BASH_REMATCH[1]} * 60000 + 10#${BASH_REMATCH[2]} * 1000 + 10#${frac:0:3})))
    else
      out+=(0)
    fi
  done
  printf '%s %s\n' "${out[0]:-0}" "${out[1]:-0}"
}

run_one() {
  local f=$1 rel=$2 slug=$3 variant=$4 i=$5
  local tag log tdir tfile gtime spawn='' t0 t1 rc=0 wall user sys wait io_r=null io_w=null vcs=null ics=null
  local marker=false lines sha reasons='{}' last
  tag="${variant:0:1}$i"
  log="$out/$slug.$tag.log"
  tdir="$out/tmp/$slug.$tag"
  tfile="$out/$slug.$tag.times"
  gtime="$out/$slug.$tag.gtime"
  mkdir -p "$tdir"
  if [[ $variant == profiled ]]; then
    spawn="$slug.$tag.spawn.tsv"
    : >"$out/$spawn"
  fi
  t0=${EPOCHREALTIME/[.,]/}
  (
    set +e
    for n in $(compgen -e); do
      [[ $n == CLAUDE_ISSUE_* ]] && unset -v "$n"
    done
    unset -v BASH_ENV IW_SPAWN_PROFILE_LOG
    export TMPDIR="$tdir"
    if [[ -n $spawn ]]; then
      export BASH_ENV="$hook" IW_SPAWN_PROFILE_LOG="$out/$spawn"
    fi
    if [[ $use_gtime == yes ]]; then
      /usr/bin/time -o "$gtime" -f '%I %O %w %c' bash "$f" >"$log" 2>&1 </dev/null
    else
      bash "$f" >"$log" 2>&1 </dev/null
    fi
    rc=$?
    times >"$tfile"
    exit "$rc"
  ) || rc=$?
  t1=${EPOCHREALTIME/[.,]/}
  wall=$(((t1 - t0) / 1000))
  read -r user sys < <(parse_times "$tfile")
  if [[ $kind == mingw* ]] && (( user + sys == 0 && wall > 1000 )); then
    wait=null
    reasons=$(jq -c '. + {waitMs: "cpu-unreliable-mingw64", userMs: "cpu-unreliable-mingw64", sysMs: "cpu-unreliable-mingw64"}' <<<"$reasons")
    user=null
    sys=null
  else
    wait=$((wall - user - sys))
    (( wait >= 0 )) || wait=0
  fi
  if [[ $use_gtime == yes && -s $gtime ]]; then
    read -r io_r io_w vcs ics < <(tail -n 1 "$gtime")
  else
    reasons=$(jq -c --arg r "io-unavailable-$kind" '. + {ioReadBlocks: $r, ioWriteBlocks: $r, volCtxSwitches: $r, invCtxSwitches: $r}' <<<"$reasons")
  fi
  last=$(tail -n 1 "$log" || true)
  [[ $last == *'checks passed'* ]] && marker=true
  lines=$(wc -l <"$log" | tr -d ' ')
  sha=$(git -C "$repo_root" hash-object "$f")
  jq -nc --arg file "$rel" --arg variant "$variant" --argjson run "$i" \
    --argjson wallMs "$wall" --argjson userMs "$user" --argjson sysMs "$sys" --argjson waitMs "$wait" \
    --argjson ioReadBlocks "$io_r" --argjson ioWriteBlocks "$io_w" \
    --argjson volCtxSwitches "$vcs" --argjson invCtxSwitches "$ics" \
    --argjson exit "$rc" --argjson marker "$marker" --argjson logLines "$lines" --arg testSha "$sha" \
    --arg spawnLog "$spawn" --argjson nullReasons "$reasons" \
    '{file: $file, variant: $variant, run: $run, wallMs: $wallMs, userMs: $userMs, sysMs: $sysMs,
      waitMs: $waitMs, waitIsEstimate: true, ioReadBlocks: $ioReadBlocks, ioWriteBlocks: $ioWriteBlocks,
      volCtxSwitches: $volCtxSwitches, invCtxSwitches: $invCtxSwitches, exit: $exit, marker: $marker,
      logLines: $logLines, testSha: $testSha,
      spawnLog: (if $spawnLog == "" then "none" else $spawnLog end), nullReasons: $nullReasons}' \
    >>"$out/runs.jsonl"
  printf '%s %s run %s: exit %s, %s ms\n' "$rel" "$variant" "$i" "$rc" "$wall"
  (( rc == 0 )) || failed=1
}

cmd_run() {
  local runs=3 variant=both files=() f abs rel slug i v variants=() argv_norm=() a
  out=
  local orig=("$@")
  while [[ $# -gt 0 ]]; do
    case $1 in
      --out)
        [[ $# -ge 2 && -n $2 ]] || die_usage '--out needs a directory'
        out=$2
        shift 2
        ;;
      --runs)
        [[ $# -ge 2 ]] || die_usage '--runs needs a value'
        runs=$2
        shift 2
        ;;
      --variant)
        [[ $# -ge 2 ]] || die_usage '--variant needs a value'
        variant=$2
        shift 2
        ;;
      -h|--help) usage ;;
      --) shift; files+=("$@"); break ;;
      -*) die_usage "unknown option: $1" ;;
      *) files+=("$1"); shift ;;
    esac
  done
  [[ -n $out ]] || die_usage 'run needs --out <dir>'
  [[ $runs =~ ^[0-9]+$ ]] || die_usage "--runs must be an integer, got '$runs'"
  runs=$((10#$runs))
  (( runs >= 3 )) || die_usage "--runs must be >= 3, got $runs"
  case $variant in
    baseline|profiled) variants=("$variant") ;;
    both) variants=(baseline profiled) ;;
    *) die_usage "--variant must be baseline, profiled or both, got '$variant'" ;;
  esac
  (( ${#files[@]} > 0 )) || die_usage 'run needs at least one test file'
  for f in "${files[@]}"; do
    [[ -f $f ]] || die_usage "no such test file: $f"
  done
  need_jq

  mkdir -p "$out"
  out=$(cd "$out" && pwd)
  : >"$out/runs.jsonl"
  kind=$(platform_kind)
  use_gtime=no
  [[ $kind == linux && -x /usr/bin/time ]] && use_gtime=yes
  failed=0

  local utc_start load_start head tree clean
  utc_start=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  load_start=$(load_avg)
  head=$(git -C "$repo_root" rev-parse HEAD)
  tree=$(git -C "$repo_root" rev-parse 'HEAD^{tree}')
  if [[ -z $(git -C "$repo_root" status --porcelain) ]]; then clean=true; else clean=false; fi
  for a in "${orig[@]}"; do
    argv_norm+=("$(norm_path "$a")")
  done
  local rels=()

  for f in "${files[@]}"; do
    abs="$(cd "$(dirname "$f")" && pwd)/$(basename "$f")"
    rel=$(norm_path "$abs")
    rels+=("$rel")
    slug=${rel//\//__}
    slug=${slug//</}
    slug=${slug//>/}
    for ((i = 1; i <= runs; i++)); do
      for v in "${variants[@]}"; do
        run_one "$abs" "$rel" "$slug" "$v" "$i"
      done
    done
  done

  local load_end utc_end cpus reasons='{}'
  load_end=$(load_avg)
  utc_end=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  cpus=$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf '%s' "${NUMBER_OF_PROCESSORS:-0}")
  [[ $load_start != null ]] || reasons="{\"loadStart\":\"load-unavailable-$kind\",\"loadEnd\":\"load-unavailable-$kind\"}"
  jq -n --arg head "$head" --arg tree "$tree" --argjson worktreeClean "$clean" \
    --arg host "$(hostname 2>/dev/null || printf unknown)" --arg platform "$(uname -srm)" --arg platformKind "$kind" \
    --arg bashVersion "$BASH_VERSION" --arg jqVersion "$(jq --version 2>&1)" --arg gitVersion "$(git --version 2>&1)" \
    --argjson cpus "${cpus:-0}" --argjson loadStart "$load_start" --argjson loadEnd "$load_end" \
    --arg utcStart "$utc_start" --arg utcEnd "$utc_end" --argjson runsPerFile "$runs" --arg variant "$variant" \
    --argjson nullReasons "$reasons" \
    --argjson argv "$(printf '%s\n' "${argv_norm[@]}" | jq -R . | jq -sc .)" \
    --argjson files "$(printf '%s\n' "${rels[@]}" | jq -R . | jq -sc .)" \
    '{head: $head, tree: $tree, worktreeClean: $worktreeClean, host: $host, platform: $platform,
      platformKind: $platformKind, bashVersion: $bashVersion, jqVersion: $jqVersion, gitVersion: $gitVersion,
      cpus: $cpus, loadStart: $loadStart, loadEnd: $loadEnd, utcStart: $utcStart, utcEnd: $utcEnd,
      runsPerFile: $runsPerFile, variant: $variant, ioSource: (if $platformKind == "linux" then "/usr/bin/time" else "none" end),
      command: (["spawn-profile.sh", "run"] + $argv), files: $files, nullReasons: $nullReasons}' \
    >"$out/meta.json"

  # Baseline and profiled must behave identically per file.
  local diffs
  diffs=$(jq -rs '
    group_by(.file)[]
    | (map(select(.variant == "baseline") | "exit=\(.exit) marker=\(.marker) logLines=\(.logLines)") | unique) as $b
    | (map(select(.variant == "profiled") | "exit=\(.exit) marker=\(.marker) logLines=\(.logLines)") | unique) as $p
    | select(($b | length) > 0 and ($p | length) > 0 and $b != $p)
    | "\(.[0].file): baseline \($b | join(", ")) / profiled \($p | join(", "))"' "$out/runs.jsonl")
  if [[ -n $diffs ]]; then
    printf 'spawn-profile: baseline and profiled results differ:\n%s\n' "$diffs" >&2
    failed=1
  fi
  if (( failed )); then
    printf 'spawn-profile: at least one run failed; logs in %s\n' "$out" >&2
    return 1
  fi
  return 0
}

cmd_report() {
  local ins=() json_out='' md_out='' top=20 d line spawn tmpf
  while [[ $# -gt 0 ]]; do
    case $1 in
      --in)
        [[ $# -ge 2 && -n $2 ]] || die_usage '--in needs a directory'
        ins+=("$2")
        shift 2
        ;;
      --json)
        [[ $# -ge 2 && -n $2 ]] || die_usage '--json needs an output path'
        json_out=$2
        shift 2
        ;;
      --md)
        [[ $# -ge 2 && -n $2 ]] || die_usage '--md needs an output path'
        md_out=$2
        shift 2
        ;;
      --top)
        [[ $# -ge 2 ]] || die_usage '--top needs a value'
        top=$2
        shift 2
        ;;
      -h|--help) usage ;;
      *) die_usage "unknown argument: $1" ;;
    esac
  done
  (( ${#ins[@]} > 0 )) || die_usage 'report needs --in <dir>'
  [[ -n $json_out && -n $md_out ]] || die_usage 'report needs --json <out.json> and --md <out.md>'
  [[ $top =~ ^[0-9]+$ ]] && (( 10#$top >= 1 )) || die_usage "--top must be a positive integer, got '$top'"
  for d in "${ins[@]}"; do
    [[ -f $d/meta.json && -f $d/runs.jsonl ]] || die_usage "not a run directory (meta.json, runs.jsonl): $d"
  done
  need_jq

  work=$(mktemp -d "${TMPDIR:-/tmp}/spawn-profile-report.XXXXXX")
  trap 'rm -rf "${work:?}"' EXIT
  : >"$work/runs.jsonl"
  : >"$work/metas.jsonl"
  tmpf="$work/spawn.json"
  for d in "${ins[@]}"; do
    jq -c . "$d/meta.json" >>"$work/metas.jsonl"
    while IFS= read -r line; do
      [[ -n $line ]] || continue
      spawn=$(jq -r '.spawnLog' <<<"$line")
      if [[ $spawn != none && -f $d/$spawn ]]; then
        jq -Rn '[inputs | select(length > 0) | split("\t")]' "$d/$spawn" >"$tmpf"
      else
        printf 'null' >"$tmpf"
      fi
      jq -c --slurpfile s "$tmpf" --slurpfile m "$d/meta.json" \
        '. + {platform: $m[0].platformKind, host: $m[0].host, spawn: $s[0]}' <<<"$line" >>"$work/runs.jsonl"
    done <"$d/runs.jsonl"
  done

  cat >"$work/report.jq" <<'JQ'
# Git Bash hands /c/x to bash but C:/x to a native jq: compare one form.
def canon: gsub("\\\\"; "/") | sub("^/(?<d>[A-Za-z])/"; "\(.d | ascii_upcase):/")
  | sub("^(?<d>[a-z]):/"; "\(.d | ascii_upcase):/");
def norm: canon as $p | ($root | canon) as $r
  | if $p == "?" then $p
  elif ($p | startswith($r + "/")) then ($p | ltrimstr($r + "/"))
  elif ($p | test("^(/|[A-Za-z]:)")) then "<tmp>/" + ($p | split("/") | last)
  else $p end;
def ms: (. / 1000 * 1000 | round) / 1000;
def med: sort | if length == 0 then null
  elif length % 2 == 1 then .[length / 2 | floor]
  else ((.[length / 2 - 1] + .[length / 2]) / 2) end;
def p95: sort | if length == 0 then null else .[((length * 0.95) | ceil) - 1] end;
def stat: map(select(. != null)) | if length == 0 then null
  else {median: med, p95: p95, min: min, max: max} end;
def execlass: if . == "jq" or . == "git" or . == "sleep" then . else "coreutils" end;
# Per run: list of {class, us} (us null when the bash process has no end record).
def events: (.spawn // []) as $s
  | ([$s[] | select(.[0] == "end") | {key: .[1], value: ((.[2] | tonumber) - (.[1] | tonumber))}] | from_entries) as $ends
  | [$s[] | if .[0] == "bash" then {class: .[2], us: $ends[.[1]]}
            elif .[0] == "exec" then {class: (.[1] | execlass), us: (.[2] | tonumber)}
            else empty end];

($metas[0]) as $m0
| ($runs | map(del(.spawn, .spawnLog))) as $plain
| {
  meta: ($m0 | del(.nullReasons) + {
      platforms: ([$metas[].platform] | unique),
      inputs: [$metas[] | {host, platform, platformKind, head, tree, worktreeClean, utcStart, utcEnd,
                           loadStart, loadEnd, cpus, bashVersion, jqVersion, gitVersion, command, nullReasons}],
      nullReasons: ($metas[0].nullReasons // {})}),
  runs: $plain,
  instrumentation: [$plain | group_by(.file)[]
    | (map(select(.variant == "baseline"))) as $b | (map(select(.variant == "profiled"))) as $p
    | ($b | map(.wallMs) | med) as $bm | ($p | map(.wallMs) | med) as $pm
    | {file: .[0].file, baselineRuns: ($b | length), profiledRuns: ($p | length),
       baselineMedianMs: $bm, profiledMedianMs: $pm,
       deltaMs: (if $bm == null or $pm == null then null else $pm - $bm end),
       deltaPct: (if $bm == null or $pm == null or $bm == 0 then null else (($pm - $bm) * 1000 / $bm | round) / 10 end),
       spreadOverlap: (if ($b | length) == 0 or ($p | length) == 0 then null
         else (($b | map(.wallMs) | max) >= ($p | map(.wallMs) | min) and ($p | map(.wallMs) | max) >= ($b | map(.wallMs) | min)) end),
       sameHost: ((map(.host) | unique | length) == 1),
       gap: (if ($b | length) == 0 or ($p | length) == 0 then "variant-missing"
             elif $bm == 0 then "baseline-zero" else null end),
       variants: ({baseline: $b, profiled: $p} | map_values(
         if length == 0 then null else
           {wallMs: (map(.wallMs) | stat), userMs: (map(.userMs) | stat),
            sysMs: (map(.sysMs) | stat), waitMs: (map(.waitMs) | stat)} end))}
    | if .gap == null then del(.gap) else . end],
  exeClasses: [$runs | map(select(.variant == "profiled" and .spawn != null))
    | group_by([.platform, .file])[]
    | . as $rs
    | ($rs | map(events)) as $ev
    | ([$ev[][].class] | unique)[] as $c
    | ($ev | map(map(select(.class == $c)))) as $per
    | ([$per[][]] ) as $all
    | {platform: $rs[0].platform, file: $rs[0].file, class: $c, runs: ($rs | length),
       count: ($per | map(length) | med)}
      + (if any($all[]; .us == null)
         then {totalMs: null, meanMs: null, gap: "exit-trap-owned"}
         else {totalMs: ($per | map(map(.us) | add // 0) | med | ms),
               meanMs: (if ($all | length) == 0 then 0 else (($all | map(.us) | add) / ($all | length) | ms) end)} end)],
  hotspots: ([$runs[] | select(.variant == "profiled") | (.spawn // [])[] | select(.[0] == "exec")
      | (.[4] | capture("^(?<f>.*):(?<l>[0-9]+)$") // {f: ., l: "0"}) as $cs
      | {callsite: "\($cs.f | norm):\($cs.l)", function: .[5], exe: .[1], us: (.[2] | tonumber)}]
    | group_by([.callsite, .function, .exe])
    | map({callsite: .[0].callsite, function: .[0].function, exe: .[0].exe, count: length,
           totalMs: (map(.us) | add | ms)})
    | sort_by(-.totalMs, .callsite) | .[:$top] | to_entries | map(.value + {rank: (.key + 1)}))
}
| . as $doc
| ([$doc.runs[].nullReasons // {}, $doc.meta.nullReasons] | add // {}) as $byKey
| def pstr: map(if type == "number" then "[\(.)]" else ".\(.)" end) | join("");
  def bykey($k): if ($k | type) == "string" then $byKey[$k] else null end;
  def reason($p):
    (if $p[0] == "runs" then (bykey($p[-1]) as $g | ($doc.runs[$p[1]].nullReasons // {}) as $r
                              | if ($p[-1] | type) == "string" then ($r[$p[-1]] // $g) else $g end)
     elif $p[0] == "exeClasses" then $doc.exeClasses[$p[1]].gap
     elif $p[0] == "instrumentation" then ($doc.instrumentation[$p[1]].gap // bykey($p[-1]) // bykey($p[-2]))
     elif $p[0] == "meta" then bykey($p[-1])
     else null end) // "unknown";
  .gaps = ([paths(. == null) | {path: pstr, reason: reason(.)}]
    + [{path: ".exeClasses", reason: "uncounted: exec <cmd>, calls by absolute path, command <name>, env -i, xargs/timeout/find -exec children and non-bash children"},
       {path: ".runs[].waitMs", reason: "estimate: wall - user - sys, floor 0"}])
JQ
  jq -n --slurpfile metas "$work/metas.jsonl" --slurpfile runs "$work/runs.jsonl" \
    --arg root "$repo_root" --argjson top "$((10#$top))" -f "$work/report.jq" >"$work/report.json"

  cat >"$work/report-md.jq" <<'JQ'
def cell: if . == null then "null" else tostring end;
"# Spawn profile",
"",
"## Method",
"",
"Each test file runs as `bash <file>` with a private TMPDIR, stdin from /dev/null and no CLAUDE_ISSUE_* variables. Baseline runs are unprofiled; profiled runs source `tests/timing/spawn-profile-hook.sh` through BASH_ENV, which counts every bash process start and wraps common external commands to time each call. User/sys CPU is the `times` children line; wait is wall - user - sys (an estimate). Values that cannot be measured are null and listed under Measurement gaps; nothing is estimated in their place.",
"",
"## Hosts and inputs",
"",
"| host | platform | HEAD | tree | clean worktree | bash | jq | git | CPUs | load start/end | UTC start/end |",
"|---|---|---|---|---|---|---|---|---:|---|---|",
(.meta.inputs[] | "| \(.host) | \(.platform // .platformKind) | \(.head) | \(.tree) | \(.worktreeClean) | \(.bashVersion) | \(.jqVersion) | \(.gitVersion) | \(.cpus) | \(.loadStart | cell)/\(.loadEnd | cell) | \(.utcStart)/\(.utcEnd) |"),
"",
"Command: `\(.meta.command | join(" "))`",
"",
"## Instrumentation cost",
"",
"| file | baseline runs | profiled runs | baseline median ms | profiled median ms | delta ms | delta % | spread overlaps | same host |",
"|---|---:|---:|---:|---:|---:|---:|---|---|",
(.instrumentation[] | "| \(.file) | \(.baselineRuns) | \(.profiledRuns) | \(.baselineMedianMs | cell) | \(.profiledMedianMs | cell) | \(.deltaMs | cell) | \(.deltaPct | cell) | \(.spreadOverlap | cell) | \(.sameHost) |"),
"",
"## Process starts per exe class",
"",
"| platform | file | class | starts (median per run) | total ms (median per run) | mean ms per start |",
"|---|---|---|---:|---:|---:|",
(.exeClasses[] | "| \(.platform) | \(.file) | \(.class) | \(.count) | \(.totalMs | cell) | \(.meanMs | cell)\(if .gap then " (gap: \(.gap))" else "" end) |"),
"",
"## Hotspot ranking",
"",
"Top \($top) call sites by total ms over all profiled runs.",
"",
"| rank | call site | function | exe | count | total ms |",
"|---:|---|---|---|---:|---:|",
(.hotspots[] | "| \(.rank) | \(.callsite) | \(.function) | \(.exe) | \(.count) | \(.totalMs) |"),
"",
"## Measurement gaps",
"",
(.gaps[] | "- `\(.path)`: \(.reason)")
JQ
  jq -r --argjson top "$((10#$top))" -f "$work/report-md.jq" "$work/report.json" >"$work/report.md"

  if grep -EIq "$secret_pattern" "$work/report.json" "$work/report.md"; then
    rm -f -- "$json_out" "$md_out"
    printf 'spawn-profile: secret-like content found in the report; outputs removed\n' >&2
    return 1
  fi
  cp "$work/report.json" "$json_out"
  cp "$work/report.md" "$md_out"
  printf 'spawn-profile: wrote %s and %s\n' "$json_out" "$md_out"
}

[[ $# -ge 1 ]] || usage
sub=$1
shift
case $sub in
  run) cmd_run "$@" ;;
  report) cmd_report "$@" ;;
  -h|--help) usage ;;
  *) die_usage "unknown subcommand: $sub" ;;
esac
