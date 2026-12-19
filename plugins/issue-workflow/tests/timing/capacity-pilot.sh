#!/usr/bin/env bash
# Capacity pilot: real concurrent Rust/Next.js builds through factory-capacity.sh.
# Pilot output is never gate evidence (evidenceAuthority "none").
# Usage: capacity-pilot.sh [--dry-run] [--repos FILE] [--work DIR] [--out DIR] [--metrics FILE]
#        capacity-pilot.sh --print-fingerprint | --help
# Scenarios (each on its own isolated CLAUDE_ISSUE_CAPACITY_DIR, budget of 2 build slots):
#   overload     all repo builds requested at once; excess requests get backpressure
#                and run later; never more than 2 build leases at a time
#   crash        build slots filled by holders, one holder is killed with kill -9,
#                `recover` reclaims its lease and the waiting build starts
#   usage_limit  an llm lease of provider claude is held, `provider pause claude`
#                blocks new claude llm leases (codex stays admitted), `provider
#                resume claude` admits them again with the same provider id
# `verify` (no overbooking) runs after every scenario.
# Repos are cloned with `git clone --local --depth 1` into the work dir
# (default <main repo>/.claude/worktrees/workflow/capacity-pilot/); no user repo
# is modified. --dry-run replaces every build command by a stub sleep and writes
# its evidence to <work>/out unless --out is given; a real run writes
# plugins/issue-workflow/timing/capacity-pilot.json and .md.
# Knobs: CLAUDE_ISSUE_CAPACITY_PILOT_BUILD_TIMEOUT (seconds per build, default 2700),
#        CLAUDE_ISSUE_CAPACITY_PILOT_STUB_SECONDS (dry-run build length, default 8),
#        CLAUDE_ISSUE_CAPACITY_PILOT_POLL_SECONDS (retry interval on backpressure, default 1),
#        CLAUDE_ISSUE_CAPACITY_PILOT_TOOLS (real-run toolchain, default "cargo node npm npx timeout curl"),
#        CLAUDE_ISSUE_CAPACITY_PILOT_NETWORK (off skips the registry reachability probe).
# Exit: 0 all scenarios PASS; 1 a scenario failed; 2 BLOCKED: <prerequisite>; 64 usage.
set -uo pipefail
export LC_ALL=C
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd -- "$script_dir/../../../.." && pwd)
cap_script="$repo_root/plugins/issue-workflow/scripts/factory-capacity.sh"
fp_files=(plugins/issue-workflow/scripts/factory-capacity.sh plugins/issue-workflow/capacity-contract.md plugins/issue-workflow/capacity-contract.json)
build_slots=2

usage() { printf 'usage: capacity-pilot.sh [--dry-run] [--repos FILE] [--work DIR] [--out DIR] [--metrics FILE] | --print-fingerprint | --help\n' >&2; exit 64; }

fingerprint() {
  local f
  for f in "${fp_files[@]}"; do
    [[ -f $repo_root/$f ]] || return 1
    printf '== %s\n' "$f"; tr -d '\r' <"$repo_root/$f"
  done | sha256sum | cut -d' ' -f1
}

now_ms() { if [[ -n ${EPOCHREALTIME:-} ]]; then local t=${EPOCHREALTIME/[.,]/}; printf '%s\n' "$((10#$t / 1000))"; else printf '%s000\n' "$(date +%s)"; fi; }

dry_run=no repos_file="$script_dir/capacity-pilot-repos.json" work= out= metrics=
case ${1:-} in
  --help) sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  --print-fingerprint) [[ $# -eq 1 ]] || usage; fingerprint || { printf 'BLOCKED: capacity_module_missing\n'; exit 2; }; exit 0 ;;
esac
while (($#)); do case $1 in
  --dry-run) dry_run=yes; shift ;;
  --repos) [[ $# -ge 2 ]] || usage; repos_file=$2; shift 2 ;;
  --work) [[ $# -ge 2 ]] || usage; work=$2; shift 2 ;;
  --out) [[ $# -ge 2 ]] || usage; out=$2; shift 2 ;;
  --metrics) [[ $# -ge 2 && -f $2 ]] || usage; metrics=$2; shift 2 ;;
  *) usage ;;
esac; done

build_timeout=${CLAUDE_ISSUE_CAPACITY_PILOT_BUILD_TIMEOUT:-2700}
stub_seconds=${CLAUDE_ISSUE_CAPACITY_PILOT_STUB_SECONDS:-8}
poll=${CLAUDE_ISSUE_CAPACITY_PILOT_POLL_SECONDS:-1}
tools=${CLAUDE_ISSUE_CAPACITY_PILOT_TOOLS:-cargo node npm npx timeout curl}
[[ $build_timeout =~ ^[1-9][0-9]*$ && $stub_seconds =~ ^[0-9]+$ ]] || usage
ttl=$((build_timeout + 600))

blocker=
blocked() {
  blocker=$1
  printf 'BLOCKED: %s\n' "$1"
  if [[ $dry_run == no && -n ${out:-} ]] && command -v jq >/dev/null 2>&1; then
    mkdir -p "$out" && write_evidence BLOCKED '[]' '[]'
  fi
  exit 2
}

# Prerequisites: base tools, capacity module, repos, toolchain, network.
for t in git jq sha256sum; do command -v "$t" >/dev/null 2>&1 || { printf 'BLOCKED: missing_tool %s\n' "$t"; exit 2; }; done
[[ -f $repos_file ]] || usage
common=$(git -C "$repo_root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || { printf 'BLOCKED: missing_git_repo\n'; exit 2; }
main_root=$(cd -- "$common/.." && pwd)
[[ -n $work ]] || work="$main_root/.claude/worktrees/workflow/capacity-pilot"
if [[ -z $out ]]; then
  if [[ $dry_run == yes ]]; then out="$work/out"; else out="$repo_root/plugins/issue-workflow/timing"; fi
fi
mkdir -p "$work" "$out" || { printf 'BLOCKED: work_dir_not_writable\n'; exit 2; }
work=$(cd -- "$work" && pwd); out=$(cd -- "$out" && pwd)
head=$(git -C "$repo_root" rev-parse --verify HEAD 2>/dev/null | tr -d '\r') || head=absent
fp=$(fingerprint) || { printf 'BLOCKED: capacity_module_missing\n'; exit 2; }

mapfile -t repo_rows < <(jq -r '.repos[] | [.name, .kind, .source, (.dir // "."), .build] | @tsv' "$repos_file" | tr -d '\r')
((${#repo_rows[@]} >= 1)) || usage

write_evidence() { # result scenarios-json builds-json
  local result=$1 scenarios=$2 repos
  repos=$(jq -c '[.repos[] | {name, kind, source, dir:(.dir // "."), build}]' "$repos_file" | tr -d '\r')
  jq -n --arg result "$result" --arg blocker "$blocker" --arg mode "$([[ $dry_run == yes ]] && echo dry-run || echo real)" \
    --arg head "$head" --arg fp "$fp" --argjson files "$(printf '%s\n' "${fp_files[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')" \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg platform "$(uname -s)" --arg cpus "$(nproc 2>/dev/null || echo 0)" \
    --arg metrics "$([[ -n $metrics ]] && echo file || echo probe)" --argjson slots "$build_slots" \
    --argjson repos "$repos" --argjson scenarios "$scenarios" --argjson timeout "$build_timeout" '
    {kind:"iw.capacity-pilot", schema:1, evidenceAuthority:"none", reusable:false, mode:$mode, result:$result,
     blocker:(if $blocker == "" then null else $blocker end), head:$head, fingerprint:$fp, fingerprintFiles:$files,
     generatedAt:$at, host:{platform:$platform, cpus:($cpus | tonumber)}, metricsSource:$metrics,
     budget:{build:$slots}, buildTimeoutSeconds:$timeout, repos:$repos, scenarios:$scenarios,
     overbooked:([$scenarios[] | .overbooked] | any)}' >"$out/capacity-pilot.json.tmp" || return 1
  mv -f -- "$out/capacity-pilot.json.tmp" "$out/capacity-pilot.json"
  jq -r '"# Capacity pilot", "",
    "Evidence authority: none (pilot output, not gate evidence). Mode: \(.mode). Result: \(.result)\(if .blocker then " (BLOCKED: \(.blocker))" else "" end).", "",
    "- HEAD: \(.head)", "- Fingerprint (SHA-256 over \(.fingerprintFiles | join(", "))): \(.fingerprint)",
    "- Generated: \(.generatedAt) on \(.host.platform), \(.host.cpus) CPUs; metrics source: \(.metricsSource)",
    "- Budget: \(.budget.build) build slots; per-build timeout \(.buildTimeoutSeconds) s", "",
    "## Repositories", "", "| name | kind | source | build |", "|---|---|---|---|",
    (.repos[] | "| \(.name) | \(.kind) | \(.source)/\(.dir) | `\(.build)` |"), "",
    "## Scenarios", "", "| scenario | result | maxConcurrentBuild | budget | overbooked | backpressure | notes |", "|---|---|---:|---:|---|---:|---|",
    (.scenarios[] | "| \(.name) | \(.result) | \(.maxConcurrentBuild) | \(.budget) | \(.overbooked) | \(.backpressure) | \(.notes) |"), "",
    "## Builds", "", "| scenario | repo | exit | build ms | wait ms | backpressure |", "|---|---|---:|---:|---:|---:|",
    (.scenarios[] | .name as $s | .builds[]? | "| \($s) | \(.repo) | \(.exit) | \(.ms) | \(.waitMs) | \(.backpressure) |"), "",
    "Overbooked: \(.overbooked)"' "$out/capacity-pilot.json" | tr -d '\r' >"$out/capacity-pilot.md"
}

declare -a names kinds sources dirs builds
for row in "${repo_rows[@]}"; do
  IFS=$'\t' read -r n k s d b <<<"$row"
  [[ $n =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,60}$ ]] || usage
  [[ $s == /* || $s =~ ^[A-Za-z]: ]] || s="$main_root/$s"
  git -C "$s" rev-parse --verify HEAD >/dev/null 2>&1 || blocked "missing_repo $n"
  names+=("$n"); kinds+=("$k"); sources+=("$s"); dirs+=("$d"); builds+=("$b")
done
if [[ $dry_run == no ]]; then
  for t in $tools; do command -v "$t" >/dev/null 2>&1 || blocked "missing_toolchain $t"; done
  if [[ ${CLAUDE_ISSUE_CAPACITY_PILOT_NETWORK:-on} != off ]]; then
    curl -sfI --max-time 20 https://index.crates.io/config.json >/dev/null 2>&1 || blocked "network crates.io"
    curl -sfI --max-time 20 https://registry.npmjs.org/ >/dev/null 2>&1 || blocked "network registry.npmjs.org"
  fi
fi

# Clone every repo fresh; the user repos are only read.
clones="$work/repos"
mkdir -p "$clones"
for i in "${!names[@]}"; do
  rm -rf -- "${clones:?}/${names[$i]:?}"
  git clone -q --local --depth 1 "${sources[$i]}" "$clones/${names[$i]}" >"$work/clone-${names[$i]}.log" 2>&1 || blocked "clone_failed ${names[$i]}"
  [[ -d $clones/${names[$i]}/${dirs[$i]} ]] || blocked "missing_build_dir ${names[$i]}/${dirs[$i]}"
done

budget="$work/budget.json"
jq -n --argjson s "$build_slots" '{schema:1, cpu:8, ramMb:16384, io:4, slots:{build:$s, test:2, llm:4},
  providers:{claude:{slots:4}, codex:{slots:2}}, testWorkers:4, watermarks:{high:0.85, low:0.65},
  leaseTtlSeconds:1800, perRepoShare:true}' >"$budget"
export CLAUDE_ISSUE_CAPACITY_BUDGET="$budget"
[[ -z $metrics ]] || export CLAUDE_ISSUE_CAPACITY_METRICS_FILE="$metrics"
run="$work/run"
rm -rf -- "${run:?}"; mkdir -p "$run"

worker_pids=()
cleanup() {
  local p
  for p in "${worker_pids[@]}"; do kill -9 "$p" 2>/dev/null || true; done
}
trap cleanup EXIT

cap() { bash "$cap_script" "$@" 2>&1 | tr -d '\r'; return "${PIPESTATUS[0]}"; }
CAP_OUT= CAP_RC=0
capq() { CAP_RC=0; CAP_OUT=$(cap "$@") || CAP_RC=$?; }

# One build holder: reserve (retry on backpressure), build, release.
build_worker() { # scenario index
  local sc=$1 i=$2 name=${names[$2]} out_json="$run/$1/${names[$2]}.json" t0 start end brc=0 rc bp=0 locks=0 lease fence deadline cmd
  # Start barrier: every holder of a scenario requests its lease at the same moment.
  while [[ -f $run/$sc/hold ]]; do sleep 0.1; done
  t0=$(now_ms); deadline=$(( $(date +%s) + ttl * ${#names[@]} ))
  while :; do
    rc=0; CAP_OUT=$(cap reserve --holder "pilot-$sc-$name" --class build --repo "$name" --ttl "$ttl" --pid "$BASHPID") || rc=$?
    ((rc == 0)) && break
    if ((rc == 4)) && (( $(date +%s) < deadline )); then bp=$((bp + 1)); sleep "$poll"; continue; fi
    # A contended capacity lock (exit 6 lock_timeout) grants nothing; the holder retries.
    if ((rc == 6)) && [[ $CAP_OUT == *lock_timeout* ]] && (( $(date +%s) < deadline )); then locks=$((locks + 1)); sleep "$poll"; continue; fi
    jq -n --arg r "$name" --argjson rc "$rc" --arg o "$CAP_OUT" '{repo:$r, exit:null, ms:null, waitMs:null, backpressure:0, error:"reserve exit \($rc): \($o)"}' >"$out_json"
    return 0
  done
  lease=$(jq -r .leaseId <<<"$CAP_OUT" | tr -d '\r'); fence=$(jq -r .fence <<<"$CAP_OUT" | tr -d '\r')
  start=$(now_ms); printf 'start %s %s\n' "$start" "$name" >>"$run/$sc/intervals"
  if [[ $dry_run == yes ]]; then cmd="sleep $stub_seconds"; else cmd=${builds[$i]}; fi
  (cd -- "$clones/$name/${dirs[$i]}" && timeout "$build_timeout" bash -c "$cmd") >"$run/$sc/$name.build.log" 2>&1 </dev/null || brc=$?
  end=$(now_ms); printf 'end %s %s\n' "$end" "$name" >>"$run/$sc/intervals"
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    rc=0; cap release "$lease" --fence "$fence" >"$run/$sc/$name.release.out" || rc=$?
    ((rc == 6)) && grep -q lock_timeout "$run/$sc/$name.release.out" || break
    locks=$((locks + 1)); sleep "$poll"
  done
  jq -n --arg r "$name" --arg k "${kinds[$i]}" --argjson e "$brc" --argjson ms "$((end - start))" --argjson w "$((start - t0))" \
    --argjson bp "$bp" --argjson locks "$locks" --arg l "$lease" --argjson rel "$rc" \
    '{repo:$r, kind:$k, exit:$e, ms:$ms, waitMs:$w, backpressure:$bp, lockRetries:$locks, leaseId:$l, releaseExit:$rel}' >"$out_json"
}

# Highest number of simultaneously active build leases in the scenario's capacity log
# and in the measured build intervals.
max_concurrent() { # scenario
  local sc=$1 leases intervals=0
  leases=$(cap log | jq -s '[foreach .[] as $e ({a:{}, n:0};
      if $e.type == "lease_granted" and $e.payload.lease.class == "build" then .a[$e.payload.lease.leaseId] = true
      elif ($e.type | test("^lease_(released|expired|reclaimed)$")) then del(.a[$e.payload.leaseId // ""])
      else . end; (.a | length))] | max // 0' | tr -d '\r')
  if [[ -f $run/$sc/intervals ]]; then
    intervals=$(sort -k2,2n -k1,1 "$run/$sc/intervals" | awk '$1 == "end" { n-- } $1 == "start" { n++; if (n > m) m = n } END { print m + 0 }')
  fi
  echo $((leases > intervals ? leases : intervals))
}

verify_ok() { local v; v=$(cap verify) && [[ $(jq -r '.ok == true and .overbooking == false' <<<"$v" | tr -d '\r') == true ]]; }

scenario_json() { # name result maxc backpressure notes extra-json
  jq -cn --arg n "$1" --arg r "$2" --argjson m "$3" --argjson bp "$4" --arg notes "$5" --argjson x "$6" --argjson s "$build_slots" --argjson ob "$7" \
    '{name:$n, result:$r, maxConcurrentBuild:$m, budget:$s, overbooked:$ob, backpressure:$bp, notes:$notes} + $x' | tr -d '\r'
}

scenario_dir() { export CLAUDE_ISSUE_CAPACITY_DIR="$run/$1/capacity"; mkdir -p "$run/$1"; }

overload() {
  local i p builds_json bp maxc ok=yes ob=false notes
  scenario_dir overload
  worker_pids=()
  : >"$run/overload/hold"
  for i in "${!names[@]}"; do build_worker overload "$i" & worker_pids+=("$!"); done
  rm -f -- "$run/overload/hold"
  for p in "${worker_pids[@]}"; do wait "$p" || true; done
  worker_pids=()
  builds_json=$(cat "$run"/overload/*.json 2>/dev/null | jq -sc '.' | tr -d '\r')
  bp=$(jq '[.[].backpressure] | add // 0' <<<"$builds_json" | tr -d '\r')
  maxc=$(max_concurrent overload)
  verify_ok || { ok=no; ob=true; }
  [[ $(jq --argjson n "${#names[@]}" 'length == $n and all(.exit == 0 and .releaseExit == 0)' <<<"$builds_json" | tr -d '\r') == true ]] || ok=no
  ((maxc <= build_slots)) || { ok=no; ob=true; }
  if ((${#names[@]} > build_slots)) && ((bp == 0)); then ok=no; fi
  notes="${#names[@]} builds at once; excess requests refused with backpressure and run later"
  scenario_json overload "$([[ $ok == yes ]] && echo PASS || echo FAIL)" "$maxc" "$bp" "$notes" "{\"builds\":$builds_json}" "$ob"
}

crash() {
  local i pid victims=() leases=() fences=() bp=0 ok=yes ob=false reclaimed waiting=0 maxc b notes
  scenario_dir crash
  for ((i = 1; i <= build_slots; i++)); do
    capq admit --repo "crash-holder-$i" --class build
    ((CAP_RC == 0)) || break
    sleep 3600 & pid=$!
    capq reserve --holder "pilot-crash-holder-$i" --class build --repo "crash-holder-$i" --ttl "$ttl" --pid "$pid"
    if ((CAP_RC != 0)); then kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; break; fi
    victims+=("$pid"); leases+=("$(jq -r .leaseId <<<"$CAP_OUT" | tr -d '\r')"); fences+=("$(jq -r .fence <<<"$CAP_OUT" | tr -d '\r')")
  done
  ((${#victims[@]} >= 1)) || ok=no
  # The waiting build is refused while the slots are held.
  capq reserve --holder "pilot-crash-${names[0]}" --class build --repo "${names[0]}" --ttl "$ttl"
  if ((CAP_RC == 4)); then waiting=1; bp=1; else ok=no; [[ $CAP_RC != 0 ]] || cap release "$(jq -r .leaseId <<<"$CAP_OUT")" --fence "$(jq -r .fence <<<"$CAP_OUT")" >/dev/null; fi
  kill -9 "${victims[0]}" 2>/dev/null; wait "${victims[0]}" 2>/dev/null
  capq recover
  reclaimed=$(jq -c '.reclaimed // []' <<<"$CAP_OUT" 2>/dev/null | tr -d '\r'); [[ -n $reclaimed ]] || reclaimed='[]'
  [[ $(jq --arg l "${leases[0]:-none}" 'index($l) != null' <<<"$reclaimed" | tr -d '\r') == true ]] || ok=no
  build_worker crash 0
  b=$(jq -c '.' "$run/crash/${names[0]}.json" | tr -d '\r')
  [[ $(jq '.exit == 0 and .releaseExit == 0' <<<"$b" | tr -d '\r') == true ]] || ok=no
  for ((i = 1; i < ${#victims[@]}; i++)); do
    cap release "${leases[$i]}" --fence "${fences[$i]}" >/dev/null || ok=no
    kill -9 "${victims[$i]}" 2>/dev/null; wait "${victims[$i]}" 2>/dev/null
  done
  [[ $(cap show | jq '[.leases[] | select(.state == "active")] | length' | tr -d '\r') == 0 ]] || ok=no
  maxc=$(max_concurrent crash)
  verify_ok || { ok=no; ob=true; }
  ((maxc <= build_slots)) || { ok=no; ob=true; }
  notes="${#victims[@]} holder(s) filled the slots; holder pid ${victims[0]:-none} killed -9; recover reclaimed $reclaimed; waiting build ${names[0]} started"
  scenario_json crash "$([[ $ok == yes ]] && echo PASS || echo FAIL)" "$maxc" "$bp" "$notes" \
    "{\"reclaimed\":$reclaimed,\"waitingRefused\":$((waiting == 1)),\"builds\":[$b]}" "$ob"
}

usage_limit() {
  local ok=yes ob=false l1 f1 l2 f2 paused_reason='' held=0 survived=false codex=false provider='' maxc steps=()
  scenario_dir usage_limit
  capq reserve --holder pilot-llm-1 --class llm --repo usage-limit --provider claude --ttl "$ttl"
  ((CAP_RC == 0)) || { ok=no; steps+=("llm-1 reserve exit $CAP_RC"); }
  l1=$(jq -r '.leaseId // empty' <<<"$CAP_OUT" 2>/dev/null | tr -d '\r'); f1=$(jq -r '.fence // empty' <<<"$CAP_OUT" 2>/dev/null | tr -d '\r')
  capq provider pause claude --reason usage_limit
  [[ $(jq -r '.state' <<<"$CAP_OUT" | tr -d '\r') == paused ]] || ok=no
  held=$(jq -r '.held // 0' <<<"$CAP_OUT" | tr -d '\r')
  # The held lease survives the pause; the session finishes its work and releases it.
  [[ -n $l1 && $(cap show "$l1" | jq -r .state | tr -d '\r') == active ]] && survived=true || ok=no
  [[ -z $l1 ]] || cap release "$l1" --fence "$f1" >/dev/null || ok=no
  capq reserve --holder pilot-llm-2 --class llm --repo usage-limit --provider claude --ttl "$ttl"
  if ((CAP_RC == 4)); then paused_reason=$(jq -r .reason <<<"$CAP_OUT" | tr -d '\r'); fi
  [[ $paused_reason == provider_paused ]] || { ok=no; steps+=("llm-2 while paused exit $CAP_RC"); }
  capq reserve --holder pilot-llm-codex --class llm --repo usage-limit --provider codex --ttl "$ttl"
  if ((CAP_RC == 0)); then codex=true; cap release "$(jq -r .leaseId <<<"$CAP_OUT" | tr -d '\r')" --fence "$(jq -r .fence <<<"$CAP_OUT" | tr -d '\r')" >/dev/null || ok=no; else ok=no; fi
  capq provider resume claude
  [[ $(jq -r '.state' <<<"$CAP_OUT" | tr -d '\r') == active ]] || ok=no
  capq reserve --holder pilot-llm-2 --class llm --repo usage-limit --provider claude --ttl "$ttl"
  if ((CAP_RC == 0)); then
    provider=$(jq -r .provider <<<"$CAP_OUT" | tr -d '\r'); l2=$(jq -r .leaseId <<<"$CAP_OUT" | tr -d '\r'); f2=$(jq -r .fence <<<"$CAP_OUT" | tr -d '\r')
    cap release "$l2" --fence "$f2" >/dev/null || ok=no
  else ok=no; steps+=("llm-2 after resume exit $CAP_RC"); fi
  [[ $provider == claude ]] || ok=no
  maxc=$(max_concurrent usage_limit)
  verify_ok || { ok=no; ob=true; }
  ((maxc <= build_slots)) || { ok=no; ob=true; }
  scenario_json usage_limit "$([[ $ok == yes ]] && echo PASS || echo FAIL)" "$maxc" "$([[ $paused_reason == provider_paused ]] && echo 1 || echo 0)" \
    "claude paused with $held held lease(s); new claude lease refused ($paused_reason); codex admitted: $codex; after resume granted provider ${provider:-none}${steps:+; ${steps[*]}}" \
    "{\"heldDuringPause\":$held,\"heldLeaseSurvived\":$survived,\"pausedReason\":\"$paused_reason\",\"otherProviderAdmitted\":$codex,\"resumedProvider\":\"$provider\"}" "$ob"
}

s1=$(overload); s2=$(crash); s3=$(usage_limit)
scenarios=$(printf '%s\n%s\n%s\n' "$s1" "$s2" "$s3" | jq -sc '.' | tr -d '\r')
result=PASS
[[ $(jq 'all(.result == "PASS")' <<<"$scenarios" | tr -d '\r') == true ]] || result=FAIL
write_evidence "$result" "$scenarios" || { printf 'capacity-pilot: cannot write evidence\n' >&2; exit 1; }
jq -r '.scenarios[] | "\(.name): \(.result) maxConcurrentBuild=\(.maxConcurrentBuild) budget=\(.budget) overbooked=\(.overbooked)"' "$out/capacity-pilot.json" | tr -d '\r'
printf 'PILOT: %s %s\n' "$result" "$out/capacity-pilot.json"
[[ $result == PASS ]]
