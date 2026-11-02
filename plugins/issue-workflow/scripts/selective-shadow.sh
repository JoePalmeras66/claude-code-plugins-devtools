#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
. "$script_dir/config.sh"

usage() { printf 'usage: selective-shadow.sh compare --decisions FILE [--actual FILE] --full-gate PASS|FAIL|BLOCKED --out FILE | aggregate SHADOW...\n' >&2; exit 64; }
malformed() { printf 'malformed %s\n' "$1" >&2; exit 3; }
trim() { local v="$1"; v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"; printf '%s' "$v"; }
hash40() { [[ $1 =~ ^[0-9a-fA-F]{40}$ ]]; }
id_ok() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; }
number() { [[ $1 =~ ^(0|[1-9][0-9]*)$ ]]; }

# Parse a fixed-width Markdown row into the global cells array.
row() {
  local line="$1" width="$2" value
  [[ $line == '|'* && $line == *'|' ]] || return 1
  value="${line//[^|]/}"
  [[ ${#value} -eq $((width+1)) ]] || return 1
  IFS='|' read -r -a cells <<< "$line"
  [[ ${#cells[@]} -eq $((width+1)) ]] || return 1
  for ((column=1; column<=width; column++)); do cells[$column]="$(trim "${cells[$column]}")"; done
}

parse_selection() {
  local file="$1" line state=0 id decision reason hash expected selected=0 skipped=0 started=false
  [[ -r $file ]] || malformed selection
  declare -gA decisions=()
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line != *$'\r'* ]] || malformed selection
    case "$state" in
      0) [[ $line == 'SELECTION: selective' || $line == 'SELECTION: all' ]] || malformed selection
         selection="${line#SELECTION: }"; state=1 ;;
      1) [[ $line == 'FINGERPRINT: '* ]] && hash40 "${line#FINGERPRINT: }" || malformed selection
         fingerprint="${line#FINGERPRINT: }"; state=2 ;;
      2) [[ -z $line ]] || malformed selection; state=3 ;;
      3) [[ $line == '| Test | Decision | Reason | Fingerprint | Task | Evidence |' ]] || malformed selection; state=4 ;;
      4) row "$line" 6 || malformed selection
         for ((column=1; column<=6; column++)); do [[ ${cells[$column]} =~ ^:?-+:?$ ]] || malformed selection; done
         state=5 ;;
      5) row "$line" 6 || malformed selection
         id="${cells[1]}"; decision="${cells[2]}"; reason="${cells[3]}"; hash="${cells[4]}"
         id_ok "$id" && [[ -z ${decisions[$id]+x} && -n $reason && $reason != *'|'* ]] && hash40 "$hash" || malformed selection
         expected="$(printf '%s %s' "$fingerprint" "$id" | git hash-object --stdin 2>/dev/null)" || malformed selection
         [[ $hash == "$expected" ]] || malformed selection
         case "$decision" in
           selected) [[ ${cells[5]} == "SEL-$id" && ${cells[6]} == executed ]] || malformed selection; selected=$((selected+1)) ;;
           not_selected) [[ ${cells[5]} == - && ${cells[6]} == not_selected ]] || malformed selection; skipped=$((skipped+1)) ;;
           *) malformed selection ;;
         esac
         decisions[$id]="$decision"; started=true ;;
    esac
  done < "$file"
  [[ $state == 5 ]] || malformed selection
}

parse_actual() {
  local file="$1" line state=0 id result
  [[ -r $file ]] || malformed actual
  declare -gA actuals=()
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line != *$'\r'* ]] || malformed actual
    case "$state" in
      0) [[ $line == '| Test | Result |' ]] || malformed actual; state=1 ;;
      1) row "$line" 2 && [[ ${cells[1]} =~ ^:?-+:?$ && ${cells[2]} =~ ^:?-+:?$ ]] || malformed actual; state=2 ;;
      2) row "$line" 2 || malformed actual
         id="${cells[1]}"; result="${cells[2]}"
         id_ok "$id" && [[ -n ${decisions[$id]+x} && -z ${actuals[$id]+x} ]] || malformed actual
         case "$result" in PASS|FAIL|FLAKY|MISSING) ;; *) malformed actual ;; esac
         actuals[$id]="$result" ;;
    esac
  done < "$file"
  [[ $state == 2 ]] || malformed actual
}

verdict_exit() { case "$1" in PASS) exit 0;; FAIL) exit 1;; ESCALATE) exit 7;; esac; }

compare() {
  local decisions_file='' actual_file='' gate='' out='' option id predicted result outcome
  local tests=0 selected=0 false_negatives=0 escalations=0 verdict=PASS head
  declare -A supplied=()
  while (( $# )); do
    option="$1"
    case "$option" in --decisions|--actual|--full-gate|--out) ;; *) usage ;; esac
    (( $# >= 2 )) && [[ -n $2 && -z ${supplied[$option]+x} ]] || usage
    supplied[$option]=1
    case "$option" in
      --decisions) decisions_file="$2";; --actual) actual_file="$2";; --full-gate) gate="$2";; --out) out="$2";;
    esac
    shift 2
  done
  [[ -n $decisions_file && -n $out ]] || usage
  case "$gate" in PASS|FAIL|BLOCKED) ;; *) usage ;; esac
  command -v jq >/dev/null 2>&1 && command -v git >/dev/null 2>&1 || usage
  parse_selection "$decisions_file"
  declare -A actuals=()
  [[ -z $actual_file ]] || parse_actual "$actual_file"
  head="$(git rev-parse --verify HEAD 2>/dev/null || true)"
  hash40 "$head" || head=0000000000000000000000000000000000000000
  {
    printf 'SHADOW: 1\nHEAD: %s\nFINGERPRINT: %s\nSELECTION: %s\nFULL_GATE: %s\n\n' "$head" "$fingerprint" "$selection" "$gate"
    printf '| Test | Predicted | Actual | Outcome |\n|---|---|---|---|\n'
    while IFS= read -r id; do
      [[ -n $id ]] || continue
      tests=$((tests+1)); predicted="${decisions[$id]}"
      [[ $predicted != selected ]] || selected=$((selected+1))
      if [[ -n $actual_file ]]; then result="${actuals[$id]:-MISSING}"
      elif [[ $gate == PASS ]]; then result=PASS
      else result=MISSING; fi
      case "$result:$predicted" in
        FAIL:selected) outcome=caught ;;
        PASS:selected) outcome=extra ;;
        PASS:not_selected) outcome=saved ;;
        FAIL:not_selected) outcome=false_negative; false_negatives=$((false_negatives+1)) ;;
        *) outcome=escalate; escalations=$((escalations+1)) ;;
      esac
      printf '| %s | %s | %s | %s |\n' "$id" "$predicted" "$result" "$outcome"
    done < <(printf '%s\n' "${!decisions[@]}" | sort)
    if (( false_negatives > 0 )); then verdict=FAIL
    elif (( escalations > 0 )); then verdict=ESCALATE; fi
    printf 'TESTS: %s\nSELECTED: %s\nFALSE_NEGATIVES: %s\nESCALATIONS: %s\nSHADOW_VERDICT: %s\n' "$tests" "$selected" "$false_negatives" "$escalations" "$verdict"
  } > "$out" || malformed output
  verdict_exit "$verdict"
}

parse_shadow() {
  local file="$1" line state=0 id predicted result outcome expected
  local tests=0 selected=0 false_negatives=0 escalations=0 prior=''
  local declared_tests declared_selected declared_false declared_escalations declared_verdict full_gate
  [[ -r $file ]] || malformed shadow
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line != *$'\r'* ]] || malformed shadow
    case "$state" in
      0) [[ $line == 'SHADOW: 1' ]] || malformed shadow; state=1 ;;
      1) [[ $line == 'HEAD: '* ]] && hash40 "${line#HEAD: }" || malformed shadow; state=2 ;;
      2) [[ $line == 'FINGERPRINT: '* ]] && hash40 "${line#FINGERPRINT: }" || malformed shadow; state=3 ;;
      3) [[ $line == 'SELECTION: selective' || $line == 'SELECTION: all' ]] || malformed shadow; state=4 ;;
      4) full_gate="${line#FULL_GATE: }"; [[ $line == 'FULL_GATE: '* ]] || malformed shadow
         case "$full_gate" in PASS|FAIL) full_gate_runs=$((full_gate_runs+1));; BLOCKED) ;; *) malformed shadow;; esac
         state=5 ;;
      5) [[ -z $line ]] || malformed shadow; state=6 ;;
      6) [[ $line == '| Test | Predicted | Actual | Outcome |' ]] || malformed shadow; state=7 ;;
      7) row "$line" 4 || malformed shadow
         for ((column=1; column<=4; column++)); do [[ ${cells[$column]} =~ ^:?-+:?$ ]] || malformed shadow; done
         state=8 ;;
      8) if [[ $line == 'TESTS: '* ]]; then declared_tests="${line#TESTS: }"; number "$declared_tests" || malformed shadow; state=9
         else
           row "$line" 4 || malformed shadow
           id="${cells[1]}"; predicted="${cells[2]}"; result="${cells[3]}"; outcome="${cells[4]}"
           id_ok "$id" && [[ -z $prior || $prior < $id ]] || malformed shadow
           prior="$id"
           case "$predicted:$result" in
             selected:FAIL) expected=caught;; selected:PASS) expected=extra;; not_selected:PASS) expected=saved;;
             not_selected:FAIL) expected=false_negative; false_negatives=$((false_negatives+1));;
             selected:FLAKY|selected:MISSING|not_selected:FLAKY|not_selected:MISSING) expected=escalate; escalations=$((escalations+1));;
             *) malformed shadow;;
           esac
           [[ $outcome == "$expected" ]] || malformed shadow
           tests=$((tests+1)); [[ $predicted != selected ]] || selected=$((selected+1))
         fi ;;
      9) [[ $line == 'SELECTED: '* ]] || malformed shadow; declared_selected="${line#SELECTED: }"; number "$declared_selected" || malformed shadow; state=10 ;;
      10) [[ $line == 'FALSE_NEGATIVES: '* ]] || malformed shadow; declared_false="${line#FALSE_NEGATIVES: }"; number "$declared_false" || malformed shadow; state=11 ;;
      11) [[ $line == 'ESCALATIONS: '* ]] || malformed shadow; declared_escalations="${line#ESCALATIONS: }"; number "$declared_escalations" || malformed shadow; state=12 ;;
      12) [[ $line == 'SHADOW_VERDICT: '* ]] || malformed shadow; declared_verdict="${line#SHADOW_VERDICT: }"
          if (( false_negatives > 0 )); then expected=FAIL; elif (( escalations > 0 )); then expected=ESCALATE; else expected=PASS; fi
          [[ $declared_verdict == "$expected" ]] || malformed shadow; state=13 ;;
      *) malformed shadow ;;
    esac
  done < "$file"
  [[ $state == 13 && $declared_tests == "$tests" && $declared_selected == "$selected" && $declared_false == "$false_negatives" && $declared_escalations == "$escalations" ]] || malformed shadow
  total_tests=$((total_tests+tests)); total_selected=$((total_selected+selected))
  total_false=$((total_false+false_negatives)); total_escalations=$((total_escalations+escalations))
}

aggregate() {
  (( $# > 0 )) || usage
  local file verdict
  total_tests=0 total_selected=0 total_false=0 total_escalations=0 full_gate_runs=0
  for file in "$@"; do parse_shadow "$file"; done
  if (( total_false > 0 )); then verdict=FAIL
  elif (( total_escalations > 0 )); then verdict=ESCALATE
  else verdict=PASS; fi
  printf 'SHADOW_RUNS: %s\nTESTS: %s\nSELECTED: %s\nNOT_SELECTED: %s\nFALSE_NEGATIVES: %s\nESCALATIONS: %s\nFULL_GATE_RUNS: %s\nSHADOW_AGGREGATE: %s\n' \
    "$#" "$total_tests" "$total_selected" "$((total_tests-total_selected))" "$total_false" "$total_escalations" "$full_gate_runs" "$verdict"
  verdict_exit "$verdict"
}

(( $# > 0 )) || usage
action="$1"; shift
case "$action" in compare) compare "$@";; aggregate) aggregate "$@";; *) usage;; esac
