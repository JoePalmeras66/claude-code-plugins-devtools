#!/usr/bin/env bash
# Duration-history ordering for the parallel gate (issue #338).
#
# Subcommands:
#   gate-order.sh build --out FILE <timing.json>...
#     Reads iw.runner-timing v1 reports (runner-events.sh) and writes the profile
#       {"schema":"iw.gate-profile","version":1,"platform":"<uname -s>",
#        "created_epoch":<s>,"runs":<usable input files>,"durations":{"<key>":<median ms>}}
#     Only tasks with group == "parallel" and status == "PASS" and a positive
#     integer active_ms contribute. median = middle of the sorted values, lower
#     middle for even counts. Keys are sorted. Unreadable or foreign files are
#     skipped. Exit 0 written, 64 usage, 3 no usable input (no task contributed).
#
#   gate-order.sh order --profile FILE [--max-age-days N] [--bash-version MAJOR.MINOR] [--] <key>...
#     Prints exactly one decision line and exits 0 for both decisions:
#       ORDER lpt              followed by the 0-based key positions, one per
#                              line, by profile duration descending, ties by
#                              ascending position (deterministic), or
#       ORDER legacy <reason>  with reason, checked in this order:
#         shell_unsupported  --bash-version below 4.3 (minimum for wait -n)
#         jq_missing         jq is not on PATH
#         profile_missing    FILE does not exist or is not readable
#         profile_invalid    not JSON, wrong schema/version, durations not an
#                            object or platform not a string
#         invalid_value      a duration that is not a positive integer or a
#                            created_epoch that is not an integer
#         profile_stale      created_epoch older than the maximum age or in the future
#         platform_mismatch  profile platform != uname -s
#         key_missing        a given key has no duration in the profile
#     Maximum age: --max-age-days, else CLAUDE_ISSUE_GATE_PROFILE_MAX_AGE_DAYS,
#     else 14 days. Exit 64 on usage errors.
#
# Requires jq. Safe to source: only the functions are defined then.

gate_order_usage() {
  echo 'usage: gate-order.sh build --out FILE <timing.json>... | order --profile FILE [--max-age-days N] [--bash-version MAJOR.MINOR] [--] <key>...' >&2
  return 64
}

gate_order_jq() { local rc; jq "$@" | tr -d '\r'; rc=${PIPESTATUS[0]}; return "$rc"; }

gate_order_build() {
  local out="" f line tmp
  local -a files=() rows=()
  while (( $# )); do
    case "$1" in
      --out) [[ $# -ge 2 && -n $2 && -z $out ]] || { gate_order_usage; return; }; out="$2"; shift 2 ;;
      --) shift; files+=("$@"); break ;;
      -*) gate_order_usage; return ;;
      *) files+=("$1"); shift ;;
    esac
  done
  [[ -n $out && ${#files[@]} -gt 0 ]] || { gate_order_usage; return; }
  command -v jq >/dev/null 2>&1 || { echo 'gate-order: jq_missing' >&2; return 3; }
  for f in "${files[@]}"; do
    [[ -f $f && -r $f ]] || continue
    line="$(gate_order_jq -c 'select(type == "object" and .schema == "iw.runner-timing" and .version == 1)
      | [(.tasks // [])[]? | select(type == "object" and .group == "parallel" and .status == "PASS"
          and (.id | type) == "string" and (.active_ms | type) == "number"
          and .active_ms > 0 and .active_ms == (.active_ms | floor))
        | {id, ms: .active_ms}]' < "$f" 2>/dev/null)" || continue
    [[ -n $line ]] && rows+=("$line")
  done
  [[ ${#rows[@]} -gt 0 ]] || { echo 'gate-order: no usable input' >&2; return 3; }
  local platform now
  platform="$(uname -s)"; now="$(date +%s)"
  tmp="$(mktemp "$(dirname -- "$out")/.gate-order.XXXXXX")" || { echo "gate-order: cannot write $out" >&2; return 3; }
  if ! printf '%s\n' "${rows[@]}" | gate_order_jq -s -S --arg platform "$platform" --argjson now "$now" '
      length as $runs
      | (add | group_by(.id)
         | map({key: .[0].id, value: (map(.ms) | sort | .[((length - 1) / 2 | floor)])})
         | from_entries) as $d
      | if ($d | length) == 0 then error("empty") else . end
      | {schema: "iw.gate-profile", version: 1, platform: $platform,
         created_epoch: $now, runs: $runs, durations: $d}' > "$tmp" 2>/dev/null; then
    rm -f -- "$tmp"
    echo 'gate-order: no usable input' >&2
    return 3
  fi
  mv -f -- "$tmp" "$out" || { rm -f -- "$tmp"; echo "gate-order: cannot write $out" >&2; return 3; }
  return 0
}

gate_order_legacy() { printf 'ORDER legacy %s\n' "$1"; return 0; }

gate_order_order() {
  local profile="" have_profile=0 max_age="" bash_version=""
  local -a keys=()
  while (( $# )); do
    case "$1" in
      --profile) [[ $# -ge 2 && -n $2 && $have_profile == 0 ]] || { gate_order_usage; return; }; profile="$2"; have_profile=1; shift 2 ;;
      --max-age-days) [[ $# -ge 2 && $2 =~ ^[0-9]+$ && -z $max_age ]] || { gate_order_usage; return; }; max_age="$2"; shift 2 ;;
      --bash-version) [[ $# -ge 2 && $2 =~ ^[0-9]+\.[0-9]+$ && -z $bash_version ]] || { gate_order_usage; return; }; bash_version="$2"; shift 2 ;;
      --) shift; keys+=("$@"); break ;;
      -*) gate_order_usage; return ;;
      *) keys+=("$1"); shift ;;
    esac
  done
  [[ $have_profile == 1 ]] || { gate_order_usage; return; }
  if [[ -z $max_age ]]; then
    max_age="${CLAUDE_ISSUE_GATE_PROFILE_MAX_AGE_DAYS:-14}"
    [[ $max_age =~ ^[0-9]+$ ]] || { echo "gate-order: invalid CLAUDE_ISSUE_GATE_PROFILE_MAX_AGE_DAYS: $max_age" >&2; return 64; }
  fi
  max_age=$((10#$max_age))
  if [[ -n $bash_version ]]; then
    local major="${bash_version%%.*}" minor="${bash_version#*.}"
    major=$((10#$major)); minor=$((10#$minor))
    if (( major < 4 || (major == 4 && minor < 3) )); then gate_order_legacy shell_unsupported; return; fi
  fi
  command -v jq >/dev/null 2>&1 || { gate_order_legacy jq_missing; return; }
  [[ -f $profile && -r $profile ]] || { gate_order_legacy profile_missing; return; }
  local now platform verdict
  now="$(date +%s)"; platform="$(uname -s)"
  verdict="$(gate_order_jq -r -n \
      --slurpfile p "$profile" \
      --argjson now "$now" --argjson maxage "$max_age" --arg platform "$platform" '
    def posint: type == "number" and . > 0 and . == floor;
    $ARGS.positional as $keys
    | if ($p | length) != 1 then "ORDER legacy profile_invalid"
      else $p[0] as $pr
      | if ($pr | type) != "object" or $pr.schema != "iw.gate-profile" or $pr.version != 1
           or ($pr.durations | type) != "object" or ($pr.platform | type) != "string"
        then "ORDER legacy profile_invalid"
        elif ($pr.created_epoch | (type == "number" and . == floor) | not)
             or ([$pr.durations[] | posint] | all | not)
        then "ORDER legacy invalid_value"
        elif $pr.created_epoch > $now or ($now - $pr.created_epoch) > ($maxage * 86400)
        then "ORDER legacy profile_stale"
        elif $pr.platform != $platform then "ORDER legacy platform_mismatch"
        elif ([$keys[] | . as $key | $pr.durations | has($key)] | all | not)
        then "ORDER legacy key_missing"
        else "ORDER lpt",
          ([range(0; $keys | length) | {p: ., d: $pr.durations[$keys[.]]}]
           | sort_by(-.d, .p) | .[].p)
        end
      end' --args "${keys[@]+"${keys[@]}"}" 2>/dev/null)" || verdict=""
  [[ -n $verdict ]] || { gate_order_legacy profile_invalid; return; }
  printf '%s\n' "$verdict"
  return 0
}

gate_order_main() {
  [[ $# -gt 0 ]] || { gate_order_usage; return; }
  local action="$1"; shift
  case "$action" in
    build) gate_order_build "$@" ;;
    order) gate_order_order "$@" ;;
    *) gate_order_usage ;;
  esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  set -u
  export LC_ALL=C
  gate_order_main "$@"
  exit $?
fi
