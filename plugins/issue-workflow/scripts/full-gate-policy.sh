#!/usr/bin/env bash
# Usage: full-gate-policy.sh [-C repo] fingerprint
#        full-gate-policy.sh [-C repo] tree
#        full-gate-policy.sh [-C repo] target --base <branch> [--head-ref <ref>]
#        full-gate-policy.sh [-C repo] decide --mode ci|local
#          (--selection selection-raw.md | --no-selection reason-token)
#          [--target legacy|integration|release] [--out file]
# target: BRANCH_TARGET legacy|integration|release|wrong_base (config.sh
# branch_target) and its FULL_GATE_REQUIREMENT; wrong_base = blocked, exit 7;
# base_conflict (config.sh effective_base_branch) = blocked, exit 2.
# decide --target integration: any RISK full trigger or a selective mode other
# than active = local_required, else selective_only; --target release always
# release_ci_required (never deferred_to_ci, never local). Default legacy.
# decide records TREE: (index + worktree incl. untracked non-ignored files via a
# temporary GIT_INDEX_FILE; the real index is unchanged), unavailable on error.
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
. "$script_dir/config.sh"
export LC_ALL=C

usage() { echo 'usage: full-gate-policy.sh [-C repo] fingerprint | tree | target --base branch [--head-ref ref] | decide --mode ci|local (--selection file | --no-selection reason-token) [--target legacy|integration|release] [--out file]' >&2; exit 64; }
repo=''
if [[ "${1:-}" == -C ]]; then
  [[ $# -ge 3 && -n "$2" ]] || usage
  repo="$2"; shift 2
fi
[[ -z "$repo" ]] || cd -- "$repo" 2>/dev/null || usage

# Tree that `git add -A` (atomic-pr.sh prepare) would commit, computed on a
# copy of the index; prints a 40-hex sha or `unavailable`, never fails.
worktree_tree() {
  local result
  result="$(
    set +e
    top="$(git rev-parse --show-toplevel 2>/dev/null)" || exit 1
    top="${top%$'\r'}"
    git_dir="$(git rev-parse --absolute-git-dir 2>/dev/null)" || exit 1
    git_dir="${git_dir%$'\r'}"
    index_path="$(git rev-parse --git-path index 2>/dev/null)" || exit 1
    index_path="${index_path%$'\r'}"
    [[ "$index_path" == /* || "$index_path" =~ ^[A-Za-z]: ]] || index_path="$PWD/$index_path"
    cd -- "$top" 2>/dev/null || exit 1
    tmp="$(mktemp "$git_dir/.full-gate-tree.XXXXXXXX" 2>/dev/null)" || exit 1
    tmp="${tmp%$'\r'}"
    trap 'rm -f -- "$tmp" "$tmp.lock"' EXIT
    if [[ -f "$index_path" ]]; then
      cp -- "$index_path" "$tmp" 2>/dev/null || exit 1
    else
      rm -f -- "$tmp"
      GIT_INDEX_FILE="$tmp" git read-tree HEAD >/dev/null 2>&1 || exit 1
    fi
    GIT_INDEX_FILE="$tmp" git add -A >/dev/null 2>&1 || exit 1
    sha="$(GIT_INDEX_FILE="$tmp" git write-tree 2>/dev/null)" || exit 1
    printf '%s\n' "${sha%$'\r'}"
  )" || result=''
  [[ "$result" =~ ^[0-9a-f]{40}$ ]] || result=unavailable
  printf '%s\n' "$result"
}

command="${1:-}"
[[ -n "$command" ]] || usage
shift
[[ "$(git rev-parse --is-inside-work-tree 2>/dev/null || true)" == true || "$command" == tree ]] || usage
case "$command" in
  tree)
    (( $# == 0 )) || usage
    tree="$(worktree_tree)"
    printf 'TREE: %s\n' "$tree"
    [[ "$tree" != unavailable ]] || exit 3
    exit 0 ;;
  fingerprint)
    (( $# == 0 )) || usage
    hash="$(config_fingerprint)" || exit 3
    [[ "$hash" =~ ^[0-9a-f]{40}$ ]] || exit 3
    printf 'CONFIG_FINGERPRINT: %s\n' "$hash"
    exit 0 ;;
  target)
    base='' head_ref='' base_set=false head_set=false
    while (( $# )); do
      case "$1" in
        --base|--head-ref)
          (( $# >= 2 )) && [[ -n "$2" && "$2" != --* ]] || usage
          case "$1" in
            --base) [[ "$base_set" == false ]] || usage; base="$2"; base_set=true ;;
            --head-ref) [[ "$head_set" == false ]] || usage; head_ref="$2"; head_set=true ;;
          esac
          shift 2 ;;
        *) usage ;;
      esac
    done
    [[ "$base_set" == true ]] || usage
    if ! effective_base_branch >/dev/null 2>&1; then
      printf 'BRANCH_TARGET: base_conflict\nBASE: %s\nFULL_GATE_REQUIREMENT: blocked\n' "$base"
      exit 2
    fi
    branch="$(branch_target "$base" "$head_ref")"
    case "$branch" in
      legacy) requirement=legacy ;;
      integration) requirement=local_selective ;;
      release) requirement=release_ci ;;
      *) requirement=blocked ;;
    esac
    printf 'BRANCH_TARGET: %s\nBASE: %s\nFULL_GATE_REQUIREMENT: %s\n' "$branch" "$base" "$requirement"
    [[ "$requirement" != blocked ]] || exit 7
    exit 0 ;;
  decide) ;;
  *) usage ;;
esac

mode='' selection='' no_selection='' out='' branch_target_arg=legacy
source_set=false mode_set=false out_set=false target_set=false
while (( $# )); do
  case "$1" in
    --mode|--selection|--no-selection|--out|--target)
      (( $# >= 2 )) && [[ -n "$2" && "$2" != --* ]] || usage
      case "$1" in
        --mode) [[ "$mode_set" == false ]] || usage; mode="$2"; mode_set=true ;;
        --selection) [[ "$source_set" == false ]] || usage; selection="$2"; source_set=true ;;
        --no-selection) [[ "$source_set" == false && "$2" != *[[:space:]]* ]] || usage; no_selection="$2"; source_set=true ;;
        --out) [[ "$out_set" == false ]] || usage; out="$2"; out_set=true ;;
        --target) [[ "$target_set" == false ]] || usage; branch_target_arg="$2"; target_set=true ;;
      esac
      shift 2 ;;
    *) usage ;;
  esac
done
[[ "$mode" == ci || "$mode" == local ]] || usage
[[ "$source_set" == true ]] || usage
case "$branch_target_arg" in legacy|integration|release) ;; *) usage ;; esac

head="$(git rev-parse --verify HEAD 2>/dev/null)" || usage
head="${head%$'\r'}"
hash="$(config_fingerprint)" || hash=unavailable
[[ "$hash" =~ ^[0-9a-f]{40}$ ]] || hash=unavailable

tree="$(worktree_tree)"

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

if [[ "$branch_target_arg" == release ]]; then
  decision=release_ci_required reason=release_full_gate_on_pr_head
elif [[ "$branch_target_arg" == integration ]]; then
  if [[ "$risk" == full ]]; then
    first_trigger="$(printf '%s\n' "${triggers[@]}" | sort -u | head -n 1)"
    decision=local_required reason="integration_unknown_impact:${first_trigger%% *}"
  elif [[ "$(selective_mode)" != active ]]; then
    decision=local_required reason=integration_selection_inactive
  else
    decision=selective_only reason=integration_selective
  fi
elif [[ "$mode" == local ]]; then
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
  printf 'FULL_GATE_POLICY: 1\nHEAD: %s\nTREE: %s\nCONFIG_FINGERPRINT: %s\nFULL_GATE_MODE: %s\nRISK: %s\n' "$head" "$tree" "$hash" "$mode" "$risk"
  [[ "$branch_target_arg" == legacy ]] || printf 'BRANCH_TARGET: %s\n' "$branch_target_arg"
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
