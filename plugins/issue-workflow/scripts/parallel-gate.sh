#!/usr/bin/env bash
# Runs a set of independent test files with bounded parallelism and aggregates
# their results, so that the complete verification gate finishes in a fraction
# of the serial time.
#
#   parallel-gate.sh [--jobs N] [--log-dir DIR] [--events-dir DIR] [--list] <test file>...
#
# Partition: a file containing the line `# issue-workflow: serial-only` (at the
# start of a line) belongs to the serial-only group, every other file to the
# parallel group. The parallel group runs `bash <file>` with at most N
# concurrent workers (default: `nproc`, else `getconf _NPROCESSORS_ONLN`,
# else 4); the serial-only group runs afterwards, one file at a time. Each
# file runs exactly once (a duplicate argument is reported and runs once),
# with its own TMPDIR under a private temporary directory, stdin closed, and
# its complete output in `<log-dir>/<basename>.log` (default log dir: a new
# temporary directory that is kept).
#
# Output, in the order of the arguments: `PASS <file> exit=0 <ms>ms` or
# `FAIL <file> exit=<n> log=<path>` followed by the last 10 log lines, then
# `parallel-gate: files=<n> parallel=<p> serial=<s> failed=<f> jobs=<N>`.
# `--list` prints `parallel <file>` / `serial <file>` and runs nothing.
#
# Timing events (issue 332, runner-events.sh, iw.runner-event v1): the run
# directory is created under `--events-dir` (else CLAUDE_ISSUE_RUNNER_EVENTS_DIR,
# else `<log-dir>/events`). Every file gets QUEUED in argument order, START
# right before `bash <file>` (visible live) and END (PASS/FAIL, with its exit)
# right after it, each in its own `<key>.jsonl` written only by its worker. On
# INT/TERM the parent writes END `INT`/`TERM` (exit 130/143) to `run.jsonl` for
# every started file without a result, then RUN_END. After the summary line
# `runner-events.sh report` writes `<run dir>/timing.json` and one more line
# `parallel-gate: events=<run dir> timing=<run dir>/timing.json total_wall_ms=<n>`
# is printed (absent when CLAUDE_ISSUE_RUNNER_EVENTS=off).
#
# Exit code: 0 when every file passes, 1 when any file fails (all files still
# run, no early abort), 64 on usage errors (unknown option, invalid N, missing
# file, no files).
#
# Meant to run as one command under run-quiet.sh, e.g.
#   run-quiet.sh <log> bash plugins/issue-workflow/scripts/parallel-gate.sh plugins/issue-workflow/tests/test-*.sh
set -u

# shellcheck source=progress-note.sh
source "$(dirname "${BASH_SOURCE[0]}")/progress-note.sh"
# shellcheck source=runner-events.sh
source "$(dirname "${BASH_SOURCE[0]}")/runner-events.sh"

serial_marker='^# issue-workflow: serial-only'

usage() {
  [[ $# -gt 0 ]] && printf 'parallel-gate: %s\n' "$1" >&2
  echo "usage: parallel-gate.sh [--jobs N] [--log-dir DIR] [--events-dir DIR] [--list] <test file>..." >&2
  exit 64
}

jobs_n=""
log_dir=""
events_dir=""
list=false
args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --jobs) [[ $# -ge 2 ]] || usage "--jobs needs a value"; jobs_n="$2"; shift 2 ;;
    --jobs=*) jobs_n="${1#--jobs=}"; shift ;;
    --log-dir) [[ $# -ge 2 && -n $2 ]] || usage "--log-dir needs a value"; log_dir="$2"; shift 2 ;;
    --log-dir=*) log_dir="${1#--log-dir=}"; [[ -n $log_dir ]] || usage "--log-dir needs a value"; shift ;;
    --events-dir) [[ $# -ge 2 && -n $2 ]] || usage "--events-dir needs a value"; events_dir="$2"; shift 2 ;;
    --events-dir=*) events_dir="${1#--events-dir=}"; [[ -n $events_dir ]] || usage "--events-dir needs a value"; shift ;;
    --list) list=true; shift ;;
    --) shift; args+=("$@"); break ;;
    -*) usage "unknown option '$1'" ;;
    *) args+=("$1"); shift ;;
  esac
done

if [[ -z $jobs_n ]]; then
  jobs_n="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
  [[ $jobs_n =~ ^[1-9][0-9]*$ ]] || jobs_n=4
fi
[[ $jobs_n =~ ^[1-9][0-9]*$ ]] || usage "--jobs must be a positive integer, got '$jobs_n'"

[[ ${#args[@]} -gt 0 ]] || usage "no test files given"

# De-duplicate by resolved path; keep the first spelling for the output.
files=()
declare -A seen=()
for f in "${args[@]}"; do
  [[ -f $f && -r $f ]] || usage "no such test file '$f'"
  key="$(cd "$(dirname -- "$f")" && pwd -P)/$(basename -- "$f")"
  if [[ -n ${seen[$key]:-} ]]; then
    printf 'parallel-gate: duplicate %s runs once\n' "$f"
    continue
  fi
  seen[$key]=1
  files+=("$f")
done

parallel_idx=()
serial_idx=()
for i in "${!files[@]}"; do
  if grep -q -- "$serial_marker" "${files[$i]}"; then
    serial_idx+=("$i")
  else
    parallel_idx+=("$i")
  fi
done

if [[ $list == true ]]; then
  for i in "${!files[@]}"; do
    if grep -q -- "$serial_marker" "${files[$i]}"; then
      printf 'serial %s\n' "${files[$i]}"
    else
      printf 'parallel %s\n' "${files[$i]}"
    fi
  done
  exit 0
fi

tmp_base="${TMPDIR:-${TEMP:-/tmp}}"
if [[ $tmp_base == *\\* || $tmp_base == [A-Za-z]:* ]] && command -v cygpath >/dev/null 2>&1; then
  tmp_base="$(cygpath -u "$tmp_base")"
fi
work="$(mktemp -d "$tmp_base/parallel-gate.XXXXXX")" || { echo "parallel-gate: cannot create a temporary directory" >&2; exit 64; }
if [[ -z $log_dir ]]; then
  log_dir="$(mktemp -d "$tmp_base/parallel-gate-logs.XXXXXX")" || { echo "parallel-gate: cannot create a log directory" >&2; exit 64; }
fi
mkdir -p "$log_dir" || usage "cannot create log dir '$log_dir'"
mkdir -p "$work/tmp" "$work/res"

cleanup() {
  local pids
  pids="$(jobs -pr)"
  [[ -n $pids ]] && kill $pids 2>/dev/null
  rm -rf "$work" 2>/dev/null
  return 0
}

# abort <status> <exit>: kills the workers without waiting for them, writes a
# best-effort END for every started file without a result (parent file
# run.jsonl only), then RUN_END and the timing report, and exits.
abort() {
  local st="$1" code="$2" pids i key
  trap '' INT TERM
  pids="$(jobs -pr)"
  [[ -n $pids ]] && kill $pids 2>/dev/null
  if [[ -n $RUNNER_EVENTS_RUN_DIR ]]; then
    for i in "${!files[@]}"; do
      [[ -e $work/res/$i ]] && continue
      key="$RUNNER_EVENTS_RUN_DIR/${keys[$i]:-}.jsonl"
      [[ -f $key ]] && grep -q '"event":"START"' "$key" 2>/dev/null || continue
      grep -q '"event":"END"' "$key" 2>/dev/null && continue
      _runner_events_task "${files[$i]}" "${groups[$i]}"
      _runner_events_int "$code"
      _runner_events_now
      _runner_events_write run END "$_RE_ID" "$_RE_GROUP" \
        ",\"start_ms\":null,\"duration_ms\":null,\"exit\":$_RE_INT,\"status\":\"$st\""
    done
    runner_events_finish "$code" "$st"
    runner_events_report "$RUNNER_EVENTS_RUN_DIR" >/dev/null 2>&1 || true
  fi
  exit "$code"
}
trap cleanup EXIT
trap 'abort INT 130' INT
trap 'abort TERM 143' TERM

# One log per file; a basename that repeats in another directory gets a suffix.
# The log name is also the event key of the file (its own <key>.jsonl).
logs=()
keys=()
groups=()
declare -A log_names=()
for i in "${!files[@]}"; do
  name="$(basename -- "${files[$i]}")"
  if [[ -n ${log_names[$name]:-} ]]; then
    name="$name.$i"
  fi
  log_names[$name]=1
  logs[$i]="$log_dir/$name.log"
  keys[$i]="$name"
  groups[$i]=parallel
done
for i in "${serial_idx[@]}"; do
  groups[$i]=serial
done

[[ -n $events_dir ]] || events_dir="${CLAUDE_ISSUE_RUNNER_EVENTS_DIR:-$log_dir/events}"
runner_events_init "$events_dir" parallel-gate
for i in "${!files[@]}"; do
  runner_event_queued "${keys[$i]}" "${files[$i]}" "${groups[$i]}"
done

now_ms() {
  if [[ -n ${EPOCHREALTIME:-} ]]; then
    local t="${EPOCHREALTIME/[.,]/}"
    printf '%s\n' "$(( 10#$t / 1000 ))"
  else
    printf '%s000\n' "$(date +%s)"
  fi
}

# run_one <index>: runs the file with its own TMPDIR, writes "<rc> <ms>" and
# notes one test result: here, not in the parent, because the final `wait`
# reaps every remaining worker at once and the serial group has no reaper.
run_one() {
  local i="$1" t start rc st=FAIL ev_start
  t="$work/tmp/$i"
  mkdir -p "$t"
  start="$(now_ms)"
  runner_event_start "${keys[$i]}" "${files[$i]}" "${groups[$i]}"
  ev_start="$_RE_NOW"
  TMPDIR="$t" bash "${files[$i]}" >"${logs[$i]}" 2>&1 </dev/null
  rc=$?
  [[ $rc == 0 ]] && st=PASS
  runner_event_end "${keys[$i]}" "${files[$i]}" "${groups[$i]}" "$rc" "$st" "$ev_start"
  printf '%s %s\n' "$rc" "$(( $(now_ms) - start ))" >"$work/res/$i"
  progress_note test
}

for i in "${parallel_idx[@]}"; do
  while [[ $(jobs -pr | wc -l) -ge $jobs_n ]]; do
    wait -n 2>/dev/null || true
  done
  run_one "$i" &
done
wait

# In the background so that INT/TERM interrupt `wait` instead of waiting for
# the serial file to finish.
for i in "${serial_idx[@]}"; do
  run_one "$i" &
  wait "$!"
done

failed=0
for i in "${!files[@]}"; do
  rc=1 ms=0
  if [[ -r $work/res/$i ]]; then
    read -r rc ms <"$work/res/$i"
  fi
  if [[ $rc == 0 ]]; then
    printf 'PASS %s exit=0 %sms\n' "${files[$i]}" "$ms"
  else
    failed=$((failed + 1))
    printf 'FAIL %s exit=%s log=%s\n' "${files[$i]}" "$rc" "${logs[$i]}"
    tail -n 10 "${logs[$i]}" 2>/dev/null | tr -d '\r' | sed 's/^/  | /'
  fi
done

printf 'parallel-gate: files=%s parallel=%s serial=%s failed=%s jobs=%s\n' \
  "${#files[@]}" "${#parallel_idx[@]}" "${#serial_idx[@]}" "$failed" "$jobs_n"
gate_rc=0
[[ $failed -eq 0 ]] || gate_rc=1
if [[ -n $RUNNER_EVENTS_RUN_DIR ]]; then
  runner_events_finish "$gate_rc"
  total_wall_ms=null
  report="$(runner_events_report "$RUNNER_EVENTS_RUN_DIR" 2>/dev/null)" || report=''
  [[ $report =~ \"total_wall_ms\":([0-9]+) ]] && total_wall_ms="${BASH_REMATCH[1]}"
  printf 'parallel-gate: events=%s timing=%s/timing.json total_wall_ms=%s\n' \
    "$RUNNER_EVENTS_RUN_DIR" "$RUNNER_EVENTS_RUN_DIR" "$total_wall_ms"
fi
exit "$gate_rc"
