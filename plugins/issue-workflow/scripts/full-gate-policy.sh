#!/usr/bin/env bash
# Usage: full-gate-policy.sh [-C repo] fingerprint
#        full-gate-policy.sh [-C repo] decide --mode ci|local
#          (--selection selection-raw.md | --no-selection reason-token) [--out file]
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
. "$script_dir/config.sh"
export LC_ALL=C

usage() { echo 'usage: full-gate-policy.sh [-C repo] fingerprint | decide --mode ci|local (--selection file | --no-selection reason-token) [--out file]' >&2; exit 64; }
repo=''
if [[ "${1:-}" == -C ]]; then
  [[ $# -ge 3 && -n "$2" ]] || usage
  repo="$2"; shift 2
fi
[[ -z "$repo" ]] || cd -- "$repo" 2>/dev/null || usage
[[ "$(git rev-parse --is-inside-work-tree 2>/dev/null || true)" == true ]] || usage

command="${1:-}"
[[ -n "$command" ]] || usage
shift
case "$command" in
  fingerprint)
    (( $# == 0 )) || usage
    hash="$(config_fingerprint)" || exit 3
    [[ "$hash" =~ ^[0-9a-f]{40}$ ]] || exit 3
    printf 'CONFIG_FINGERPRINT: %s\n' "$hash"
    exit 0 ;;
  decide) ;;
  *) usage ;;
esac

mode='' selection='' no_selection='' out=''
source_set=false mode_set=false out_set=false
while (( $# )); do
  case "$1" in
    --mode|--selection|--no-selection|--out)
      (( $# >= 2 )) && [[ -n "$2" && "$2" != --* ]] || usage
      case "$1" in
        --mode) [[ "$mode_set" == false ]] || usage; mode="$2"; mode_set=true ;;
        --selection) [[ "$source_set" == false ]] || usage; selection="$2"; source_set=true ;;
        --no-selection) [[ "$source_set" == false && "$2" != *[[:space:]]* ]] || usage; no_selection="$2"; source_set=true ;;
        --out) [[ "$out_set" == false ]] || usage; out="$2"; out_set=true ;;
      esac
      shift 2 ;;
    *) usage ;;
  esac
done
[[ "$mode" == ci || "$mode" == local ]] || usage
[[ "$source_set" == true ]] || usage

head="$(git rev-parse --verify HEAD 2>/dev/null)" || usage
head="${head%$'\r'}"
hash="$(config_fingerprint)" || hash=unavailable
[[ "$hash" =~ ^[0-9a-f]{40}$ ]] || hash=unavailable

declare -a triggers=() changed_domains=() consumer_domains=() paths=() patterns=()
add_trigger() { triggers+=("$1 $2"); }
if risk_text="$(risk_paths)"; then
  mapfile -t patterns <<< "$risk_text"
else
  add_trigger unknown_impact risk_paths_malformed
fi
if [[ -n "$no_selection" ]]; then
  add_trigger unknown_impact "$no_selection"
elif [[ ! -r "$selection" ]]; then
  add_trigger unknown_impact malformed_selection
else
  selection_head='' selection_kind='' first_diag='' changes=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    case "$line" in
      HEAD:\ *) selection_head="${line#HEAD: }" ;;
      SELECTION=*) selection_kind="${line#SELECTION=}" ;;
      DIAG\ *)
        rest="${line#DIAG }"; code="${rest%% *}"; subject="${rest#* }"
        [[ -n "$first_diag" ]] || first_diag="$code"
        case "$code" in
          repo_shared_path|shared_change) add_trigger shared_change "$subject" ;;
        esac ;;
      CHANGE\ *)
        changes=$((changes + 1))
        read -r _ kind first second <<< "$line"
        [[ -n "${first:-}" ]] && paths+=("$first")
        [[ "$kind" == R && -n "${second:-}" ]] && paths+=("$second") ;;
      DOMAIN\ *)
        read -r _ id state <<< "$line"
        case "$state" in
          changed) changed_domains+=("$id") ;;
          consumer|shared) consumer_domains+=("$id") ;;
        esac ;;
    esac
  done < "$selection"
  if [[ -z "$selection_head" ]]; then
    add_trigger unknown_impact malformed_selection
  elif [[ "$selection_head" != "$head" ]]; then
    add_trigger stale_selection "$selection_head"
  else
    if [[ "$selection_kind" == all ]]; then
      add_trigger selection_all "${first_diag:-invalid_change}"
    elif [[ "$selection_kind" != selective ]]; then
      add_trigger unknown_impact malformed_selection
    fi
    if (( ${#patterns[@]} > 0 )); then
      for path in "${paths[@]}"; do
        for entry in "${patterns[@]}"; do
          category="${entry%%=*}"; glob="${entry#*=}"
          if [[ "$path" == $glob ]]; then
            case "$category" in
              ci) add_trigger ci_config_change "$path" ;;
              runner) add_trigger runner_change "$path" ;;
              security) add_trigger security_change "$path" ;;
            esac
          fi
        done
      done
    fi
    if (( changes > 0 && ${#changed_domains[@]} == 0 )); then
      add_trigger unknown_impact unmapped_change
    fi
  fi
fi

if (( ${#triggers[@]} > 0 )); then
  risk=full
else
  changed_count="${#changed_domains[@]}"
  if (( changes == 0 )); then
    risk=isolated; add_trigger no_changes -
  elif (( changed_count == 1 )); then
    if (( ${#consumer_domains[@]} > 0 )); then
      risk=domain
      ids="$(printf '%s\n' "${consumer_domains[@]}" | sort -u | paste -sd, -)"
      add_trigger consumer_domains "$ids"
    else
      risk=isolated; add_trigger single_domain "${changed_domains[0]}"
    fi
  else
    risk=cross-domain
    ids="$(printf '%s\n' "${changed_domains[@]}" | sort -u | paste -sd, -)"
    add_trigger multiple_domains "$ids"
  fi
fi

if [[ "$mode" == local ]]; then
  decision=local_required reason=no_required_ci
else
  decision=deferred_to_ci reason=required_ci_on_head
  for trigger in "${triggers[@]}"; do
    case "$trigger" in
      ci_config_change\ *) decision=local_required; reason=required_ci_unreliable:ci_config_change; break ;;
      runner_change\ *) decision=local_required; reason=required_ci_unreliable:runner_change ;;
      'unknown_impact risk_paths_malformed')
        [[ "$decision" == local_required ]] || { decision=local_required; reason=required_ci_unreliable:risk_paths_malformed; } ;;
    esac
  done
fi

record="$(
  printf 'FULL_GATE_POLICY: 1\nHEAD: %s\nCONFIG_FINGERPRINT: %s\nFULL_GATE_MODE: %s\nRISK: %s\n' "$head" "$hash" "$mode" "$risk"
  printf '%s\n' "${triggers[@]}" | sort -u | sed 's/^/TRIGGER: /'
  printf 'FULL_GATE_DECISION: %s\nREASON: %s\n' "$decision" "$reason"
)"
if [[ "$out_set" == true ]]; then
  target_dir="$(dirname -- "$out")"
  tmp="$(mktemp "$target_dir/.full-gate-policy.XXXXXXXX")" || exit 1
  trap 'rm -f -- "$tmp"' EXIT
  printf '%s\n' "$record" > "$tmp"
  mv -f -- "$tmp" "$out"
  trap - EXIT
fi
printf '%s\n' "$record"
