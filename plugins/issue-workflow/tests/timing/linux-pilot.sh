#!/usr/bin/env bash
# Optional Windows/WSL timing pilot. Pilot output is never gate evidence.
# Usage: linux-pilot.sh --help
#        linux-pilot.sh fingerprint [-C repo] --tests LIST --jobs N
#        linux-pilot.sh stage --fingerprint FILE --dest LINUX_DIR [--distro NAME]
#        linux-pilot.sh run --variant windows|linux --fingerprint FILE --runs N --jobs N --out DIR [--dest LINUX_DIR] [--distro NAME] --tests LIST
#        linux-pilot.sh report --in DIR [--in DIR ...] --json FILE --md FILE
# Exit: 0 success; 1 internal/secret scan; 3 drift; 5 unsupported;
#       6 disabled; 64 usage. This tooling is outside tests/test-*.sh.
set -euo pipefail
export LC_ALL=C
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd -- "$script_dir/../../../.." && pwd)
relative_script=plugins/issue-workflow/tests/timing/linux-pilot.sh
plugin_script=plugins/issue-workflow/scripts
secret_pattern='gh[pousr]_[A-Za-z0-9]{20,}|sk-[A-Za-z0-9]{20,}|(TOKEN|SECRET|PASSWORD|API_KEY)='
wsl=${CLAUDE_ISSUE_LINUX_PILOT_WSL:-wsl.exe}

usage() { printf 'usage: linux-pilot.sh --help | fingerprint [-C repo] --tests LIST --jobs N | stage --fingerprint FILE --dest LINUX_DIR [--distro NAME] | run --variant windows|linux --fingerprint FILE --runs N --jobs N --out DIR [--dest LINUX_DIR] [--distro NAME] --tests LIST | report --in DIR [--in DIR ...] --json FILE --md FILE\n' >&2; exit 64; }
unsupported() { printf 'PILOT: UNSUPPORTED %s\n' "$1" >&2; exit 5; }
drift() { printf 'PILOT: DRIFT %s %s\n' "$1" "$2" >&2; exit 3; }
need_jq() { command -v jq >/dev/null 2>&1 || unsupported missing_jq; }
need_git() { command -v git >/dev/null 2>&1 || unsupported missing_git; }
need_bash() { command -v bash >/dev/null 2>&1 || unsupported missing_bash; }
positive() { [[ $1 =~ ^[1-9][0-9]*$ ]] || usage; }
field() { sed -n "s/^$2: //p" "$1" | head -n 1 | tr -d '\r'; }
now_ms() { if [[ -n ${EPOCHREALTIME:-} ]]; then local t=${EPOCHREALTIME/[.,]/}; printf '%s\n' "$((10#$t / 1000))"; else date +%s000; fi; }
native_dest() { [[ $1 == /* && $1 != /mnt && $1 != /mnt/* ]] || unsupported dest_not_native; }
probe_wsl() {
  command -v "$wsl" >/dev/null 2>&1 || unsupported missing_launcher
  "$wsl" -d "$distro" -- true >/dev/null 2>&1 || unsupported unknown_distro
  local tool
  for tool in bash git jq; do "$wsl" -d "$distro" -- command -v "$tool" >/dev/null 2>&1 || unsupported "missing_$tool"; done
}

# Copy the index before git add -A, exactly as full-gate-policy.sh does.
worktree_tree() (
  local top git_dir index_path tmp sha
  top=$(git rev-parse --show-toplevel 2>/dev/null) || return 1
  git_dir=$(git rev-parse --absolute-git-dir 2>/dev/null) || return 1
  index_path=$(git rev-parse --git-path index 2>/dev/null) || return 1
  [[ $index_path == /* || $index_path =~ ^[A-Za-z]: ]] || index_path="$PWD/$index_path"
  cd -- "$top"
  tmp=$(mktemp "$git_dir/.linux-pilot-tree.XXXXXXXX") || return 1
  trap 'rm -f -- "$tmp" "$tmp.lock"' EXIT
  if [[ -f $index_path ]]; then cp -- "$index_path" "$tmp"; else
    rm -f -- "$tmp"
    GIT_INDEX_FILE="$tmp" git read-tree HEAD >/dev/null 2>&1 || return 1
  fi
  GIT_INDEX_FILE="$tmp" git add -A >/dev/null 2>&1 || return 1
  sha=$(GIT_INDEX_FILE="$tmp" git write-tree 2>/dev/null) || return 1
  printf '%s\n' "${sha%$'\r'}"
)

# The fixed fields are independently checked in a copied repository, whose
# temporary git init intentionally has no source HEAD.
snapshot() (
  local root=$1 inventory config tree head inv_path
  cd -- "$root"
  head=$(git rev-parse --verify HEAD 2>/dev/null) || head=absent
  tree=$(worktree_tree) || unsupported missing_git
  config=$(bash "$plugin_script/full-gate-policy.sh" fingerprint 2>/dev/null) || { printf 'PILOT: UNSUPPORTED config\n' >&2; exit 5; }
  config=${config#CONFIG_FINGERPRINT: }
  inv_path=${CLAUDE_ISSUE_TEST_INVENTORY:-}
  if [[ -z $inv_path ]]; then
    inv_path=$(jq -r '.env.CLAUDE_ISSUE_TEST_INVENTORY // .CLAUDE_ISSUE_TEST_INVENTORY // empty' .claude/settings.json 2>/dev/null || true)
  fi
  inventory=absent
  if [[ -n $inv_path && -f $inv_path ]]; then inventory=$(git hash-object -- "$inv_path"); fi
  printf 'HEAD: %s\nTREE: %s\nINVENTORY: %s\nCONFIG_FINGERPRINT: %s\n' "${head%$'\r'}" "${tree%$'\r'}" "$inventory" "$config"
)

test_lines() {
  [[ -f $1 ]] || usage
  sed 's/\r$//; /^[[:space:]]*$/d; /^[[:space:]]*#/d' "$1" | LC_ALL=C sort -u
}
test_hash() { test_lines "$1" | git hash-object --stdin; }
verify_record() {
  local file=$1 stage=$2 expected actual
  [[ $(sed -n '1p' "$file" | tr -d '\r') == 'PILOT_FINGERPRINT: 1' ]] || drift "$stage" FINGERPRINT
  [[ $(sed -n '8p' "$file" | tr -d '\r') == 'EVIDENCE_AUTHORITY: none' ]] || drift "$stage" FINGERPRINT
  expected=$(field "$file" FINGERPRINT)
  actual=$(sed -n '1,8p' "$file" | git hash-object --stdin)
  [[ -n $expected && $expected == "$actual" ]] || drift "$stage" FINGERPRINT
}
compare_snapshot() {
  local expected=$1 actual=$2 stage=$3 skip_head=${4:-no} key old new
  for key in HEAD TREE INVENTORY CONFIG_FINGERPRINT; do
    [[ $key == HEAD && $skip_head == yes ]] && continue
    old=$(field "$expected" "$key"); new=$(field "$actual" "$key")
    [[ -n $old && $old == "$new" ]] || drift "$stage" "$key"
  done
}
check_tests_jobs() {
  local expected=$1 list=$2 jobs=$3 stage=$4
  [[ $(field "$expected" TESTS) == "$(test_hash "$list")" ]] || drift "$stage" TESTS
  [[ $(field "$expected" JOBS) == "$jobs" ]] || drift "$stage" JOBS
}
secret_scan() {
  local paths=("$@")
  if grep -EIq "$secret_pattern" "${paths[@]}" 2>/dev/null; then
    rm -f -- "${paths[@]}"
    printf 'linux-pilot: secret-like content found; outputs removed\n' >&2
    exit 1
  fi
}

cmd_fingerprint() {
  local root=$repo_root list= jobs= snap canonical hash
  if [[ ${1:-} == -C ]]; then [[ $# -ge 2 && -n $2 ]] || usage; root=$2; shift 2; fi
  while (($#)); do case $1 in
    --tests) [[ $# -ge 2 ]] || usage; list=$2; shift 2 ;;
    --jobs) [[ $# -ge 2 ]] || usage; jobs=$2; shift 2 ;;
    *) usage ;;
  esac; done
  [[ -n $list && -n $jobs ]] || usage; positive "$jobs"; need_git; need_jq
  [[ -f $list ]] || usage
  snap=$(snapshot "$root")
  canonical=$(printf 'PILOT_FINGERPRINT: 1\n%s\nTESTS: %s\nJOBS: %s\nEVIDENCE_AUTHORITY: none\n' "$snap" "$(test_hash "$list")" "$jobs")
  hash=$(printf '%s\n' "$canonical" | git hash-object --stdin)
  printf '%s\nFINGERPRINT: %s\n' "$canonical" "$hash"
}

cmd_stage() {
  local fingerprint= dest= distro=Ubuntu src actual key
  while (($#)); do case $1 in
    --fingerprint) [[ $# -ge 2 ]] || usage; fingerprint=$2; shift 2 ;;
    --dest) [[ $# -ge 2 ]] || usage; dest=$2; shift 2 ;;
    --distro) [[ $# -ge 2 ]] || usage; distro=$2; shift 2 ;;
    *) usage ;;
  esac; done
  [[ -f $fingerprint && -n $dest ]] || usage
  native_dest "$dest"; need_git; need_jq; probe_wsl
  verify_record "$fingerprint" source
  src=$(mktemp); actual=$(mktemp)
  trap 'rm -f -- "$src" "$actual"' RETURN
  snapshot "$repo_root" >"$src"
  compare_snapshot "$fingerprint" "$src" source
  # The archive names the exact tree recorded in the fingerprint.
  "$wsl" -d "$distro" -- mkdir -p "$dest"
  git -C "$repo_root" archive --format=tar "$(field "$fingerprint" TREE)" | "$wsl" -d "$distro" -- tar -x -C "$dest"
  "$wsl" -d "$distro" --cd "$dest" -- git init -q
  "$wsl" -d "$distro" --cd "$dest" -- git add -A
  "$wsl" -d "$distro" --cd "$dest" -- git write-tree >/dev/null
  "$wsl" -d "$distro" --cd "$dest" -- env CLAUDE_ISSUE_LINUX_PILOT=on bash "$relative_script" internal-snapshot >"$actual"
  compare_snapshot "$fingerprint" "$actual" copy yes
  # stdin is passed through by the launcher; no Linux path translation is needed.
  "$wsl" -d "$distro" --cd "$dest" -- env CLAUDE_ISSUE_LINUX_PILOT=on bash "$relative_script" internal-save-fingerprint <"$fingerprint"
}

check_checkout() {
  local expected=$1 variant=$2 dest=$3 distro=$4 list=$5 jobs=$6 stage=$7 actual
  actual=$(mktemp)
  if [[ $variant == windows ]]; then snapshot "$repo_root" >"$actual"; else
    "$wsl" -d "$distro" --cd "$dest" -- env CLAUDE_ISSUE_LINUX_PILOT=on bash "$relative_script" internal-snapshot >"$actual"
  fi
  if [[ $variant == windows ]]; then compare_snapshot "$expected" "$actual" "$stage"; else compare_snapshot "$expected" "$actual" "$stage" yes; fi
  rm -f -- "$actual"
  check_tests_jobs "$expected" "$list" "$jobs" "$stage"
}

# Internal worker is invoked in the selected checkout. It prints one JSON run.
internal_run() {
  local variant=$1 jobs=$2 list=$3 i=$4 fingerprint=$5 out=$6
  local work log_dir gate_log start end rc=0 result file status exit_n ms assertions log name line platform cpus
  need_jq; work=$(mktemp -d "${TMPDIR:-/tmp}/linux-pilot.XXXXXX")
  [[ $out != - ]] || out=$work
  log_dir="$out/logs-$i"; mkdir -p "$log_dir" "$work/tmp"
  gate_log="$out/gate-$i.log"
  mapfile -t tests < <(test_lines "$list")
  start=$(now_ms)
  (
    for name in $(compgen -e); do [[ $name == CLAUDE_ISSUE_* ]] && unset -v "$name"; done
    unset -v BASH_ENV
    export CLAUDE_ISSUE_RUNNER_EVENTS=off TMPDIR="$work/tmp"
    bash "$plugin_script/parallel-gate.sh" --jobs "$jobs" --log-dir "$log_dir" "${tests[@]}" >"$gate_log" 2>&1 </dev/null
  ) || rc=$?
  end=$(now_ms); result=PASS; ((rc == 0)) || result=FAIL
  local files='[]'
  for file in "${tests[@]}"; do
    line=$(grep -F " $file exit=" "$gate_log" | grep -E '^(PASS|FAIL) ' | head -n 1 || true)
    status=FAIL; exit_n=1; ms=null
    if [[ $line =~ ^(PASS|FAIL)[[:space:]] ]]; then status=${BASH_REMATCH[1]}; fi
    if [[ $line =~ exit=([0-9]+) ]]; then exit_n=${BASH_REMATCH[1]}; fi
    if [[ $line =~ [[:space:]]([0-9]+)ms ]]; then ms=${BASH_REMATCH[1]}; fi
    name=${file##*/}; log="$log_dir/$name.log"
    assertions=null
    if [[ -f $log ]]; then assertions=$(grep -Ec '^(ok|PASS)' "$log" || true); fi
    files=$(jq -nc --argjson a "$files" --arg file "$file" --arg result "$status" --argjson exit "$exit_n" --argjson ms "$ms" --argjson assertions "$assertions" '$a + [{file:$file,result:$result,exit:$exit,ms:$ms,assertions:$assertions}]')
  done
  platform=$(uname -s); cpus=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
  jq -nc --arg variant "$variant" --arg fingerprint "$fingerprint" --arg result "$result" --arg platform "$platform" --arg distro "${IW_PILOT_DISTRO:-}" --argjson cpus "$cpus" --argjson run "$i" --argjson wallMs "$((end-start))" --argjson files "$files" '{kind:"iw.linux-pilot",evidenceAuthority:"none",reusable:false,variant:$variant,fingerprint:$fingerprint,result:$result,run:$run,wallMs:$wallMs,platform:$platform,cpus:$cpus,distro:$distro,files:$files}'
  rm -rf -- "$work"
}

cmd_run() {
  local variant= fingerprint= runs= jobs= out= dest= distro=Ubuntu list= i record rc=0 old fp linux_list
  while (($#)); do case $1 in
    --variant) [[ $# -ge 2 ]] || usage; variant=$2; shift 2 ;;
    --fingerprint) [[ $# -ge 2 ]] || usage; fingerprint=$2; shift 2 ;;
    --runs) [[ $# -ge 2 ]] || usage; runs=$2; shift 2 ;;
    --jobs) [[ $# -ge 2 ]] || usage; jobs=$2; shift 2 ;;
    --out) [[ $# -ge 2 ]] || usage; out=$2; shift 2 ;;
    --dest) [[ $# -ge 2 ]] || usage; dest=$2; shift 2 ;;
    --distro) [[ $# -ge 2 ]] || usage; distro=$2; shift 2 ;;
    --tests) [[ $# -ge 2 ]] || usage; list=$2; shift 2 ;;
    *) usage ;;
  esac; done
  [[ $variant == windows || $variant == linux ]] || usage
  [[ -f $fingerprint && -n $runs && -n $jobs && -n $out && -n $list ]] || usage
  positive "$runs"; positive "$jobs"; ((runs >= 3)) || unsupported runs_lt_3
  need_jq; need_git; need_bash
  verify_record "$fingerprint" before
  [[ $variant == windows ]] || { [[ -n $dest ]] || usage; native_dest "$dest"; probe_wsl; }
  linux_list=$list
  if [[ $variant == linux && $list == "$repo_root/"* ]]; then linux_list=${list#"$repo_root/"}; fi
  if [[ $variant == linux && $linux_list == /* ]]; then unsupported tests_not_staged; fi
  if [[ $variant == linux ]]; then linux_list="$dest/$linux_list"; fi
  mkdir -p "$out"; out=$(cd "$out" && pwd)
  fp=$(field "$fingerprint" FINGERPRINT); [[ -n $fp ]] || drift before FINGERPRINT
  check_checkout "$fingerprint" "$variant" "$dest" "$distro" "$list" "$jobs" before
  jq -nc --arg variant "$variant" --arg fingerprint "$fp" --argjson jobs "$jobs" --argjson tests "$(test_lines "$list" | jq -Rsc 'split("\n") | map(select(length>0))')" '{kind:"iw.linux-pilot",evidenceAuthority:"none",reusable:false,variant:$variant,fingerprint:$fingerprint,jobs:$jobs,tests:$tests}' >"$out/meta.json"
  : >"$out/runs.jsonl"
  for ((i=1; i<=runs; i++)); do
    check_checkout "$fingerprint" "$variant" "$dest" "$distro" "$list" "$jobs" before
    if [[ $variant == windows ]]; then
      (cd "$repo_root"; internal_run "$variant" "$jobs" "$list" "$i" "$fp" "$out") >"$out/run-$i.json"
    else
      # Output and test-list paths are Linux paths in the staged checkout.
      "$wsl" -d "$distro" --cd "$dest" -- env CLAUDE_ISSUE_LINUX_PILOT=on bash "$relative_script" internal-run "$variant" "$jobs" "$linux_list" "$i" "$fp" - >"$out/run-$i.json"
    fi
    record="$out/run-$i.json"
  if ! (check_checkout "$fingerprint" "$variant" "$dest" "$distro" "$list" "$jobs" after); then
      jq -c '.result="DRIFT" | .reusable=false' "$record" >>"$out/runs.jsonl"
      secret_scan "$out/meta.json" "$out/runs.jsonl"
      return 3
    fi
    cat "$record" >>"$out/runs.jsonl"
    [[ $(jq -r .result "$record") == PASS ]] || rc=1
  done
  secret_scan "$out/meta.json" "$out/runs.jsonl"
  return "$rc"
}

cmd_report() {
  local json= md= d fp= tests= jobs= variant count work manifest
  local -a inputs=()
  while (($#)); do case $1 in
    --in) [[ $# -ge 2 ]] || usage; inputs+=("$2"); shift 2 ;;
    --json) [[ $# -ge 2 ]] || usage; json=$2; shift 2 ;;
    --md) [[ $# -ge 2 ]] || usage; md=$2; shift 2 ;;
    *) usage ;;
  esac; done
  [[ ${#inputs[@]} -gt 0 && -n $json && -n $md ]] || usage; need_jq
  work=$(mktemp -d); trap 'rm -rf -- "$work"' RETURN
  : >"$work/runs.jsonl"; : >"$work/metas.jsonl"
  for d in "${inputs[@]}"; do
    [[ -f $d/meta.json && -f $d/runs.jsonl ]] || usage
    if [[ -n $fp && $fp != "$(jq -r .fingerprint "$d/meta.json")" ]]; then drift report FINGERPRINT; fi
    if [[ -n $tests && $tests != "$(jq -c .tests "$d/meta.json")" ]]; then drift report TESTS; fi
    if [[ -n $jobs && $jobs != "$(jq -r .jobs "$d/meta.json")" ]]; then drift report JOBS; fi
    fp=$(jq -r .fingerprint "$d/meta.json"); tests=$(jq -c .tests "$d/meta.json"); jobs=$(jq -r .jobs "$d/meta.json")
    cat "$d/meta.json" >>"$work/metas.jsonl"; cat "$d/runs.jsonl" >>"$work/runs.jsonl"
  done
  for variant in windows linux; do
    count=$(jq -s --arg v "$variant" '[.[]|select(.variant==$v)]|length' "$work/runs.jsonl")
    ((count >= 3)) || unsupported runs_lt_3
  done
  manifest="$repo_root/plugins/issue-workflow/tests/timing/linux-pilot-platform-only.txt"
  if [[ -f $manifest ]]; then sed -n 's/^\([^:#]*\):.*/\1/p' "$manifest" >"$work/platform-only"; else : >"$work/platform-only"; fi
  jq -s --arg fp "$fp" --slurpfile metas "$work/metas.jsonl" --rawfile platform "$work/platform-only" '
    def stats($v): [ .[] | select(.variant==$v) ] as $r | ($r|map(.wallMs)|sort) as $t |
      {variant:$v,runs:($r|length),medianMs:(($t[($t|length)/2|floor] + $t[(($t|length)-1)/2|floor])/2),p95Ms:$t[((($t|length)*0.95|ceil)-1)],minMs:$t[0],maxMs:$t[-1],failedRuns:($r|map(select(.result!="PASS"))|length)};
    . as $all | [stats("windows"),stats("linux")] as $v |
    ($platform|split("\n")|map(select(length>0))) as $po |
    ($metas[0].tests // []) as $tests |
    [ $tests[] as $f | {file:$f,windows:([$all[]|select(.variant=="windows")|.files[]|select(.file==$f)|{result,assertions}]),linux:([$all[]|select(.variant=="linux")|.files[]|select(.file==$f)|{result,assertions}])} ] as $matrix |
    ([ $matrix[] | select((.file|split("/")|last) as $base | ($po|index($base))==null) | select((.windows|map(.result)|unique)!=(.linux|map(.result)|unique) or (.windows|map(.assertions)|unique)!=(.linux|map(.assertions)|unique)) | .file ] | first) as $bad |
    ($v[0].medianMs-$v[1].medianMs) as $delta |
    {kind:"iw.linux-pilot",evidenceAuthority:"none",reusable:false,fingerprint:$fp,variants:$v,difference:{ms:$delta,percent:(if $v[0].medianMs==0 then null else $delta*100/$v[0].medianMs end)},matrix:$matrix,parity:(if $bad then "MISMATCH \($bad)" else "PARITY" end),platformOnly:[$matrix[]|select((.file|split("/")|last) as $base|($po|index($base))!=null)],hypothesis:(if $bad==null and $v[0].medianMs>0 and $delta*100/$v[0].medianMs>=10 then "confirmed" else "negative" end)}
  ' "$work/runs.jsonl" >"$work/report.json"
  jq -r '. as $r | "# Linux pilot", "", "FINGERPRINT: \(.fingerprint)", "", "| variant | runs | median | p95 | min | max | failed |", "|---|---:|---:|---:|---:|---:|---:|", (.variants[]|"| \(.variant) | \(.runs) | \(.medianMs) | \(.p95Ms) | \(.minMs) | \(.maxMs) | \(.failedRuns) |"), "", "Difference: \(.difference.ms) ms (\(.difference.percent)%)", "", "## Result and assertion matrix", "", "| file | windows | linux |", "|---|---|---|", (.matrix[]|select(.file as $f|($r.platformOnly|map(.file)|index($f))==null)|"| \(.file) | \(.windows|map("\(.result)/\(.assertions)")|join(", ")) | \(.linux|map("\(.result)/\(.assertions)")|join(", ")) |"), "", .parity, "", "## platform-only", "", "| file | windows | linux |", "|---|---|---|", (.platformOnly[]|"| \(.file) | \(.windows|map("\(.result)/\(.assertions)")|join(", ")) | \(.linux|map("\(.result)/\(.assertions)")|join(", ")) |"), "", "HYPOTHESIS: \(.hypothesis)"' "$work/report.json" >"$work/report.md"
  if grep -EIq "$secret_pattern" "$work/report.json" "$work/report.md"; then
    rm -f -- "$json" "$md"
    printf 'linux-pilot: secret-like content found; outputs removed\n' >&2
    return 1
  fi
  cp -- "$work/report.json" "$json"; cp -- "$work/report.md" "$md"
}

[[ ${1:-} == --help ]] && { printf 'Usage: linux-pilot.sh --help | fingerprint [-C repo] --tests LIST --jobs N | stage --fingerprint FILE --dest LINUX_DIR [--distro NAME] | run --variant windows|linux --fingerprint FILE --runs N --jobs N --out DIR [--dest LINUX_DIR] [--distro NAME] --tests LIST | report --in DIR [--in DIR ...] --json FILE --md FILE\n'; exit 0; }
[[ ${CLAUDE_ISSUE_LINUX_PILOT:-} == on ]] || { printf 'PILOT: DISABLED\n'; exit 6; }
[[ $# -gt 0 ]] || usage
sub=$1; shift
case $sub in
  fingerprint) cmd_fingerprint "$@" ;;
  stage) cmd_stage "$@" ;;
  run) cmd_run "$@" ;;
  report) cmd_report "$@" ;;
  internal-snapshot) [[ $# -eq 0 ]] || usage; need_jq; snapshot "$repo_root" ;;
  internal-save-fingerprint) [[ $# -eq 0 ]] || usage; cat >.pilot-fingerprint; printf '/.pilot-fingerprint\n' >>.git/info/exclude ;;
  internal-run) [[ $# -eq 6 ]] || usage; internal_run "$@" ;;
  *) usage ;;
esac
