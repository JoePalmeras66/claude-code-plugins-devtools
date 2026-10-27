# Sourced interaction recorder. sink_init <dir>; sink_ask <type> <criterion>
# <reason> <evidence>; sink_count [type]; sink_assert <case> <expected> [type].

sink_init() {
  (( $# == 1 )) && [[ -n $1 ]] || return 64
  mkdir -p -- "$1" || return
  SINK_JSONL="$1/questions.jsonl"
  : >"$SINK_JSONL"
}

sink_ask() {
  (( $# == 4 )) && [[ -n ${SINK_JSONL:-} && -f $SINK_JSONL && -n $1 ]] || return 64
  if [[ $1 == ACCEPTANCE_UNFULFILLABLE ]]; then
    [[ -n $2 && -n $3 && -n $4 ]] || return 3
  fi
  jq -cn --arg type "$1" --arg criterion "$2" --arg reason "$3" --arg evidence "$4" \
    '{type:$type,criterion:$criterion,reason:$reason,evidence:$evidence}' >>"$SINK_JSONL"
}

sink_count() {
  (( $# <= 1 )) && [[ -n ${SINK_JSONL:-} && -f $SINK_JSONL ]] || return 64
  if (( $# )); then
    jq -sc --arg type "$1" '[.[] | select(.type == $type)] | length' "$SINK_JSONL"
  else
    jq -sc 'length' "$SINK_JSONL"
  fi
}

sink_assert() {
  (( $# == 2 || $# == 3 )) && [[ $2 =~ ^[0-9]+$ ]] || return 64
  local actual
  if (( $# == 3 )); then actual="$(sink_count "$3")" || return
  else actual="$(sink_count)" || return; fi
  if [[ $actual != "$2" ]]; then
    printf 'case %s: expected %s questions, got %s\n' "$1" "$2" "$actual" >&2
    return 1
  fi
}
