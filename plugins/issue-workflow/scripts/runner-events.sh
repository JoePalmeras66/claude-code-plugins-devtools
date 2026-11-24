#!/usr/bin/env bash
# Sourceable library and CLI: objective timing events of one verification
# runner run (issue 332). Contract: runner-events-contract.md (iw.runner-event v1).
#
#   runner_events_init <dir> <runner>        RUN_START; sets RUNNER_EVENTS_RUN_DIR
#                                            (the run directory) and RUNNER_EVENTS_RUN_ID
#   runner_event_queued <key> <id> <group>   QUEUED  -> <run dir>/<key>.jsonl
#   runner_event_start <key> <id> <group>    START   -> <run dir>/<key>.jsonl
#   runner_event_end <key> <id> <group> <exit> <status> <start_ms> [reason] [platform] [backend] [fallback_reason]
#                                            END     -> <run dir>/<key>.jsonl
#   runner_event_fail_fast <trigger-id> <trigger-exit> <not-run-csv>
#                                            FAIL_FAST -> <run dir>/run.jsonl
#   runner_events_finish <exit> [status]     RUN_END -> <run dir>/run.jsonl
#
# Like progress-note.sh every function returns 0, never prints, never changes a
# shell option and starts no process on its hot path (no jq: builtin JSON
# escaping, one printf per line), also under `set -euo pipefail`. Only init
# creates the run directory. No command, argument, stdout/stderr content or
# length and no environment value other than the listed ids is ever written.
#
# CLI: runner-events.sh report <run dir> [--out FILE]   (jq)
#   exits 0 ok, 3 {"error":"malformed"}, 5 {"error":"stale_attempt"}, 64 usage.
#
# Knobs: CLAUDE_ISSUE_RUNNER_EVENTS=off (write nothing),
# CLAUDE_ISSUE_RUNNER_EVENTS_DIR (default <dir>), CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID,
# CLAUDE_ISSUE_RUNNER_FAKE_CLOCK=<file> (milliseconds read from that file).

RUNNER_EVENTS_RUN_DIR="${RUNNER_EVENTS_RUN_DIR:-}"
RUNNER_EVENTS_RUN_ID="${RUNNER_EVENTS_RUN_ID:-}"
_RE_KEY_UNSAFE='[^A-Za-z0-9_.-]'
_RE_CTRL=$'\x01\x02\x03\x04\x05\x06\x07\x08\x0b\x0c\x0e\x0f\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x1a\x1b\x1c\x1d\x1e\x1f\x7f'
_RE_COMMON=''
_RE_SEQ=0
_RE_NOW=0
_RE_CLOCK=date
_RE_JSON=''

# Sets _RE_JSON to the JSON string literal of $1.
_runner_events_json() {
  local s="${1-}"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  s="${s//[$_RE_CTRL]/?}"
  _RE_JSON="\"$s\""
  return 0
}

# Sets _RE_NOW (epoch milliseconds) and _RE_CLOCK.
_runner_events_now() {
  local v='' s f
  if [[ -n "${CLAUDE_ISSUE_RUNNER_FAKE_CLOCK:-}" ]]; then
    _RE_CLOCK=fake
    { read -r v <"$CLAUDE_ISSUE_RUNNER_FAKE_CLOCK"; } 2>/dev/null || true
    v="${v//[!0-9]/}"
    [[ -n "$v" ]] || v=0
    _RE_NOW=$((10#$v))
    return 0
  fi
  if [[ "${EPOCHREALTIME:-}" == [0-9]*[.,][0-9]* ]]; then
    s="${EPOCHREALTIME%%[.,]*}"
    f="${EPOCHREALTIME#*[.,]}000"
    _RE_CLOCK=epochrealtime
    _RE_NOW=$((10#$s * 1000 + 10#${f:0:3}))
    return 0
  fi
  _RE_CLOCK=date
  v="$(date +%s 2>/dev/null)" || v=''
  v="${v//[!0-9]/}"
  [[ -n "$v" ]] || v=0
  _RE_NOW=$((10#$v * 1000))
  return 0
}

# _runner_events_write <key> <event> <id json> <group json> <extra fields>
# Appends one line at time _RE_NOW; the caller ran _runner_events_now.
_runner_events_write() {
  local key="${1:-}" event="${2:-}" id="${3:-null}" group="${4:-null}" extra="${5:-}"
  [[ -n "$RUNNER_EVENTS_RUN_DIR" && -n "$key" ]] || return 0
  _RE_SEQ=$((_RE_SEQ + 1))
  { printf '{"schema":"iw.runner-event","version":1,"event":"%s",%s,"id":%s,"group":%s,"seq":%d,"clock":"%s","t_ms":%d%s}\n' \
      "$event" "$_RE_COMMON" "$id" "$group" "$_RE_SEQ" "$_RE_CLOCK" "$_RE_NOW" "$extra" \
      >>"$RUNNER_EVENTS_RUN_DIR/$key.jsonl"; } 2>/dev/null || true
  return 0
}

# Sets _RE_KEY to the file key of $1 (empty when unusable).
_runner_events_key() {
  _RE_KEY="${1:-}"
  _RE_KEY="${_RE_KEY//$_RE_KEY_UNSAFE/_}"
  [[ "$_RE_KEY" != run ]] || _RE_KEY=_run
  return 0
}

# Sets _RE_ID and _RE_GROUP to the JSON values of an id and a group.
_runner_events_task() {
  _runner_events_json "${1-}"
  _RE_ID="$_RE_JSON"
  case "${2:-}" in
    parallel | serial) _RE_GROUP="\"$2\"" ;;
    *) _RE_GROUP=null ;;
  esac
  return 0
}

# Sets _RE_INT to the JSON integer of $1, or null.
_runner_events_int() {
  local v="${1-}"
  if [[ "$v" =~ ^[0-9]{1,15}$ ]]; then
    _RE_INT=$((10#$v))
  elif [[ "$v" =~ ^-[0-9]{1,15}$ ]]; then
    _RE_INT="-$((10#${v#-}))"
  else
    _RE_INT=null
  fi
  return 0
}

runner_events_init() {
  local dir="${1:-}" runner="${2:-}" run_id parent attempt pane
  RUNNER_EVENTS_RUN_DIR=''
  RUNNER_EVENTS_RUN_ID=''
  [[ "${CLAUDE_ISSUE_RUNNER_EVENTS:-}" != off ]] || return 0
  [[ -n "$dir" ]] || dir="${CLAUDE_ISSUE_RUNNER_EVENTS_DIR:-}"
  [[ -n "$dir" ]] || return 0
  case "$runner" in
    parallel-gate | verify-tasks | local-gate) ;;
    *) return 0 ;;
  esac
  _runner_events_now
  run_id="$runner-$_RE_NOW-${BASHPID:-$$}"
  [[ -d "$dir/$run_id" ]] || mkdir -p "$dir/$run_id" 2>/dev/null || return 0
  [[ -d "$dir/$run_id" && -w "$dir/$run_id" ]] || return 0

  parent=null
  if [[ -n "${CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID:-}" ]]; then
    _runner_events_json "$CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID"
    parent="$_RE_JSON"
  fi
  attempt=null
  if [[ "${CLAUDE_ISSUE_ATTEMPT_FENCE:-}" =~ ^([a-z][a-z0-9-]*):([1-9][0-9]{0,8}):([^:[:space:]]+)$ ]]; then
    local ctx="${BASH_REMATCH[1]}" generation="${BASH_REMATCH[2]}" attempt_id="${BASH_REMATCH[3]}"
    _runner_events_json "$attempt_id"
    attempt="{\"ctx\":\"$ctx\",\"generation\":$generation,\"attemptId\":$_RE_JSON}"
  fi
  pane=null
  if [[ -n "${HERDR_PANE_ID:-}" ]]; then
    _runner_events_json "$HERDR_PANE_ID"
    pane="$_RE_JSON"
  fi
  _runner_events_json "$run_id"
  _RE_COMMON="\"run_id\":$_RE_JSON,\"parent_run_id\":$parent,\"runner\":\"$runner\",\"attempt\":$attempt,\"herdr_pane\":$pane"
  _RE_SEQ=0
  RUNNER_EVENTS_RUN_DIR="$dir/$run_id"
  RUNNER_EVENTS_RUN_ID="$run_id"
  _runner_events_write run RUN_START null null ''
  return 0
}

runner_event_queued() {
  [[ -n "$RUNNER_EVENTS_RUN_DIR" ]] || return 0
  _runner_events_key "${1:-}"
  _runner_events_task "${2-}" "${3:-}"
  _runner_events_now
  _runner_events_write "$_RE_KEY" QUEUED "$_RE_ID" "$_RE_GROUP" ''
  return 0
}

runner_event_start() {
  [[ -n "$RUNNER_EVENTS_RUN_DIR" ]] || return 0
  _runner_events_key "${1:-}"
  _runner_events_task "${2-}" "${3:-}"
  _runner_events_now
  _runner_events_write "$_RE_KEY" START "$_RE_ID" "$_RE_GROUP" ''
  return 0
}

runner_event_end() {
  local status="${5:-}" reason="${7-}" reason_field='' platform_field='' backend_field='' fallback_reason_field='' exit start duration=null
  [[ -n "$RUNNER_EVENTS_RUN_DIR" ]] || return 0
  _runner_events_key "${1:-}"
  _runner_events_task "${2-}" "${3:-}"
  case "$status" in
    PASS | FAIL | BLOCKED | TERM | INT | TIMEOUT) ;;
    *) status=FAIL ;;
  esac
  _runner_events_int "${4-}"
  exit="$_RE_INT"
  _runner_events_int "${6-}"
  start="$_RE_INT"
  [[ "$start" != -* ]] || start=null
  _runner_events_now
  # A task that did not run has no duration, and a non-PASS one never 0 ms.
  if [[ "$status" != BLOCKED && "$start" != null ]]; then
    duration=$((_RE_NOW - start))
    if ((duration < 0)) || [[ "$duration" == 0 && "$status" != PASS ]]; then duration=null; fi
  fi
  if [[ "$reason" =~ ^[a-z_]+$ ]]; then reason_field=",\"reason\":\"$reason\""; fi
  case "${8-}" in
    native | wsl) platform_field=",\"platform\":\"$8\"" ;;
  esac
  case "${9-}" in
    git-bash | wsl) backend_field=",\"backend\":\"$9\"" ;;
  esac
  if [[ "${10-}" =~ ^[a-z_]+$ ]]; then fallback_reason_field=",\"fallback_reason\":\"${10}\""; fi
  _runner_events_write "$_RE_KEY" END "$_RE_ID" "$_RE_GROUP" \
    ",\"start_ms\":$start,\"duration_ms\":$duration,\"exit\":$exit,\"status\":\"$status\"$reason_field$platform_field$backend_field$fallback_reason_field"
  return 0
}

runner_event_fail_fast() {
  local trigger trigger_exit csv="${3-}" id not_run='['
  [[ -n "$RUNNER_EVENTS_RUN_DIR" ]] || return 0
  _runner_events_json "${1-}"
  trigger="$_RE_JSON"
  _runner_events_int "${2-}"
  trigger_exit="$_RE_INT"
  if [[ -n "$csv" ]]; then
    while :; do
      id="${csv%%,*}"
      _runner_events_json "$id"
      [[ "$not_run" == '[' ]] || not_run+=','
      not_run+="$_RE_JSON"
      [[ "$csv" == *,* ]] || break
      csv="${csv#*,}"
    done
  fi
  not_run+=']'
  _runner_events_now
  _runner_events_write run FAIL_FAST null null \
    ",\"trigger\":$trigger,\"trigger_exit\":$trigger_exit,\"not_run\":$not_run"
  return 0
}

runner_events_finish() {
  local status="${2:-}" exit
  [[ -n "$RUNNER_EVENTS_RUN_DIR" ]] || return 0
  _runner_events_int "${1-}"
  exit="$_RE_INT"
  case "$status" in
    PASS | FAIL | BLOCKED | TERM | INT | TIMEOUT) ;;
    *)
      case "$exit" in
        0) status=PASS ;;
        124) status=TIMEOUT ;;
        130) status=INT ;;
        143) status=TERM ;;
        *) status=FAIL ;;
      esac
      ;;
  esac
  _runner_events_now
  _runner_events_write run RUN_END null null ",\"exit\":$exit,\"status\":\"$status\""
  return 0
}

# ---------------------------------------------------------------- report (CLI)

_RE_REPORT_JQ='
def valid_status: . as $s | ["PASS","FAIL","BLOCKED","TERM","INT","TIMEOUT"] | index($s) != null;
def num: if type == "number" then . else null end;
def union_ms:
  if length == 0 then null
  else sort_by(.[0])
    | reduce .[] as $iv ([];
        if length > 0 and $iv[0] <= .[-1][1]
        then .[-1][1] = ([.[-1][1], $iv[1]] | max)
        else . + [$iv] end)
    | map(.[1] - .[0]) | add
  end;

[inputs | rtrimstr("\r") | select(test("\\S"))] as $lines
| [$lines[] | (try fromjson catch null)] as $parsed
| [$parsed[] | select(type == "object" and .schema == "iw.runner-event" and .version == 1
    and (.event | type) == "string" and (.t_ms | type) == "number")] as $valid
| (($parsed | length) - ($valid | length)) as $invalid
| ([$valid[] | select(.event == "RUN_START")] | sort_by(.t_ms, .seq) | first) as $rs
| if $rs == null then error("no_run_start") else . end
| [$valid[] | select(.run_id == $rs.run_id)] as $ev
| ([$ev[] | select(.event == "RUN_END")] | sort_by(.t_ms, .seq) | last) as $re
| ([$ev[] | select(.event == "FAIL_FAST")] | sort_by(.t_ms, .seq) | last) as $ff
| (if $re == null then "MISSING_END"
   elif ($re.status | valid_status) then $re.status else "FAIL" end) as $run_status
| ($re != null and ($run_status == "TERM" or $run_status == "INT")) as $is_aborted
| ([$ev[] | select((.event == "QUEUED" or .event == "START" or .event == "END") and (.id | type) == "string")]
   | group_by(.id)
   | map(
       sort_by(.t_ms, .seq) as $e
       | ([$e[] | select(.event == "QUEUED")] | first) as $q
       | ([$e[] | select(.event == "START")] | first) as $s
       | ([$e[] | select(.event == "END")] | first) as $end
       | (if $end != null then (if ($end.status | valid_status) then $end.status else "FAIL" end)
          elif $s != null then "MISSING_END" else "NOT_STARTED" end) as $st
       | (if $end != null and $st != "BLOCKED"
          then (($end.duration_ms | num) // (if $s != null then $end.t_ms - $s.t_ms else null end))
          else null end) as $d0
       | (if $d0 == null or $d0 < 0 or ($d0 == 0 and $st != "PASS") then null else $d0 end) as $d
       | {id: $e[0].id,
          group: ([$e[].group | select(. == "parallel" or . == "serial")] | first),
          status: $st,
          exit: (if $end != null then ($end.exit | num) else null end),
          reason: $end.reason,
          platform: $end.platform,
          backend: $end.backend,
          fallback_reason: $end.fallback_reason,
          queued_ms: $q.t_ms,
          start_ms: $s.t_ms,
          end_ms: $end.t_ms,
          queue_wait_ms: (if $q != null and $s != null then $s.t_ms - $q.t_ms else null end),
          active_ms: $d,
          span: (if $s != null and $end != null and $d != null then [$s.t_ms, $end.t_ms] else null end)}
     )) as $tasks
| ([$tasks[] | select(.status == "MISSING_END") | .id]) as $missing_end
| ([$ev[] | .seq | num] | max) as $max_seq
| {schema: "iw.runner-timing", version: 1,
   run_id: $rs.run_id, runner: $rs.runner,
   status: $run_status,
   pass: ($run_status == "PASS" and $invalid == 0 and $ff == null and all($tasks[]; .status == "PASS")),
   fail_fast: (if $ff != null then {trigger: $ff.trigger, trigger_exit: $ff.trigger_exit, not_run: $ff.not_run} else null end),
   exit: (if $re != null then ($re.exit | num) else null end),
   run_start_ms: $rs.t_ms,
   run_end_ms: (if $re != null then $re.t_ms else null end),
   total_wall_ms: (if $re != null then $re.t_ms - $rs.t_ms else null end),
   parallel_span_ms: ([$tasks[] | select(.group == "parallel") | .span | select(. != null)] | union_ms),
   serial_ms: ([$tasks[] | select(.group == "serial") | .span | select(. != null)] | union_ms),
   report_end_ms: $report_end,
   queue_wait_ms: ($tasks | map({(.id): .queue_wait_ms}) | add // {}),
   active_ms: ($tasks | map({(.id): .active_ms}) | add // {}),
   tasks: ($tasks | map(del(.span))),
   platforms: ([$tasks[] | .platform | select(. == "native" or . == "wsl")] | group_by(.) | map({(.[0]): length}) | add // {}),
   missing: (if $is_aborted then [] else $missing_end end),
   aborted: (if $is_aborted then $missing_end else [] end),
   not_started: [$tasks[] | select(.status == "NOT_STARTED") | .id],
   invalid_lines: $invalid,
   correlation: {run_id: $rs.run_id, parent_run_id: $rs.parent_run_id, runner: $rs.runner,
                 attempt: $rs.attempt, herdr_pane: $rs.herdr_pane, clock: $rs.clock}}
| [., {schema: "iw.runner-event", version: 1, event: "REPORT_END",
       run_id: $rs.run_id, parent_run_id: $rs.parent_run_id, runner: $rs.runner,
       attempt: $rs.attempt, herdr_pane: $rs.herdr_pane, id: null, group: null,
       seq: (($max_seq // 0) + 1), clock: $clock, t_ms: $report_end}]
'

_runner_events_usage() {
  echo 'usage: runner-events.sh report <run dir> [--out FILE]' >&2
  return 64
}

_runner_events_malformed() { printf '{"error":"malformed"}\n'; return 3; }

runner_events_report() {
  local dir="${1:-}" out='' both report line existing current temp f
  [[ -n "$dir" ]] || { _runner_events_usage; return 64; }
  shift
  while (($#)); do
    case "$1" in
      --out)
        [[ $# -ge 2 && -n "$2" ]] || { _runner_events_usage; return 64; }
        out="$2"
        shift 2
        ;;
      *) _runner_events_usage; return 64 ;;
    esac
  done
  dir="${dir%/}"
  [[ -n "$out" ]] || out="$dir/timing.json"
  [[ -d "$dir" && -f "$dir/run.jsonl" ]] || { _runner_events_malformed; return 3; }
  command -v jq >/dev/null 2>&1 || { _runner_events_malformed; return 3; }

  _runner_events_now
  both="$(
    {
      cat "$dir/run.jsonl"; printf '\n'
      for f in "$dir"/*.jsonl; do
        [[ "$f" == "$dir/run.jsonl" || ! -f "$f" ]] && continue
        cat "$f"; printf '\n'
      done
    } | jq -cnR --argjson report_end "$_RE_NOW" --arg clock "$_RE_CLOCK" "$_RE_REPORT_JQ" 2>/dev/null | tr -d '\r'
  )" || both=''
  report="$(jq -c '.[0] // empty' <<<"$both" 2>/dev/null | tr -d '\r')" || report=''
  line="$(jq -c '.[1] // empty' <<<"$both" 2>/dev/null | tr -d '\r')" || line=''
  [[ -n "$report" && -n "$line" ]] || { _runner_events_malformed; return 3; }

  # Stale guard: a higher generation of the same context is never overwritten.
  current="$(jq -r '.correlation.attempt | if type == "object" then "\(.ctx) \(.generation)" else "" end' <<<"$report" | tr -d '\r')"
  if [[ -n "$current" && -f "$out" ]]; then
    existing="$(jq -r '(.correlation.attempt // .attempt) | if type == "object" then "\(.ctx) \(.generation)" else "" end' "$out" 2>/dev/null | tr -d '\r')" || existing=''
    if [[ "$existing" =~ ^([^[:space:]]+)\ ([0-9]+)$ && "${BASH_REMATCH[1]}" == "${current% *}" ]] &&
      ((BASH_REMATCH[2] > ${current##* })); then
      printf '{"error":"stale_attempt"}\n'
      return 5
    fi
  fi

  temp="$(mktemp "$(dirname "$out")/.timing.json.XXXXXX" 2>/dev/null)" || { _runner_events_malformed; return 3; }
  if ! printf '%s\n' "$report" >"$temp" || ! mv -f "$temp" "$out"; then
    rm -f "${temp:?}"
    _runner_events_malformed
    return 3
  fi
  { printf '%s\n' "$line" >>"$dir/run.jsonl"; } 2>/dev/null || true
  printf '%s\n' "$report"
  return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  case "${1:-}" in
    report) shift; runner_events_report "$@"; exit $? ;;
    *) _runner_events_usage; exit 64 ;;
  esac
fi
