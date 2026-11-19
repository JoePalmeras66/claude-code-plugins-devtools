#!/usr/bin/env bash
# Usage: full-gate-policy.sh [-C repo] fingerprint
#        full-gate-policy.sh [-C repo] tree
#        full-gate-policy.sh [-C repo] target --base <branch> [--head-ref <ref>]
#        full-gate-policy.sh [-C repo] decide --mode ci|local
#          (--selection selection-raw.md | --no-selection reason-token)
#          [--target legacy|integration|release] [--out file]
#        full-gate-policy.sh [-C repo] core-decide --policy full-gate.md
#          --core core-gate.md --phase1 PASS|FAIL|BLOCKED --out core-decision.md
#        full-gate-policy.sh [-C repo] run-bound --out file -- command [args...]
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

usage() { echo 'usage: full-gate-policy.sh [-C repo] fingerprint | tree | target --base branch [--head-ref ref] | decide --mode ci|local (--selection file | --no-selection reason-token) [--target legacy|integration|release] [--out file] | core-decide --policy file --core file --phase1 PASS|FAIL|BLOCKED --out file | run-bound --out file -- command [args...]' >&2; exit 64; }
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

current_snapshot() {
  head="$(git rev-parse --verify HEAD 2>/dev/null)" || head=unavailable
  head="${head%$'\r'}"
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || head=unavailable
  tree="$(worktree_tree)"
  hash="$(config_fingerprint)" || hash=unavailable
  hash="${hash%$'\r'}"
  [[ "$hash" =~ ^[0-9a-f]{40}$ ]] || hash=unavailable
}

# Read only fields that belong to the record format. Required fields must
# occur exactly once and have nonempty values; extra evidence lines are fine.
read_gate_record() {
  local file=$1 kind=$2 line key value field
  [[ -r "$file" && -f "$file" ]] || { malformed="${kind}_unreadable"; return 1; }
  if [[ "$kind" == policy ]]; then
    fields=(FULL_GATE_POLICY HEAD TREE CONFIG_FINGERPRINT FULL_GATE_MODE RISK FULL_GATE_DECISION REASON)
  else
    fields=(CORE_GATE_RESULT HEAD TREE CONFIG_FINGERPRINT MANIFEST_FINGERPRINT CORE_GATE CORE_REASON GATING_FAILURE)
  fi
  for field in "${fields[@]}"; do seen["$kind:$field"]=0; done
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" == *': '* ]] || continue
    key="${line%%: *}"; value="${line#*: }"
    case " $kind ${fields[*]} " in
      *" $key "*)
        [[ "${seen[$kind:$key]:-0}" == 0 && -n "$value" ]] || { malformed="${kind}_${key}"; return 1; }
        seen["$kind:$key"]=1; values["$kind:$key"]="$value" ;;
      *) ;;
    esac
    if [[ "$kind" == policy && "$key" == TRIGGER ]]; then
      case "$value" in
        ci_config_change\ *|runner_change\ *|security_change\ *|shared_change\ *|unknown_impact\ *|stale_selection\ *|selection_all\ *|unmapped_change\ *) risk_trigger=true ;;
      esac
    fi
    if [[ "$kind" == policy && "$key" == BRANCH_TARGET ]]; then
      [[ "$branch_seen" == false && -n "$value" ]] || { malformed=policy_BRANCH_TARGET; return 1; }
      branch_seen=true; branch_target_value="$value"
    fi
  done < "$file"
  for field in "${fields[@]}"; do
    [[ "${seen[$kind:$field]}" == 1 ]] || { malformed="${kind}_${field}"; return 1; }
  done
  [[ "${values[$kind:${fields[0]}]}" == 1 ]] || { malformed="${kind}_header"; return 1; }
  return 0
}

core_decide() {
  local policy_file='' core_file='' phase1='' out='' key value
  local policy_set=false core_set=false phase_set=false out_set=false
  local mode manifest validation='' validation_rc=0 fresh=unavailable base=unavailable risk=unavailable core_result=unavailable
  local decision=policy reason=core_inactive malformed='' branch_seen=false branch_target_value='' risk_trigger=false
  local field target_dir tmp record policy_dir
  local -a fields=()
  local -A seen=() values=()
  while (( $# )); do
    (( $# >= 2 )) && [[ -n "$2" && "$2" != --* ]] || usage
    key="$1"; value="$2"
    case "$key" in
      --policy) [[ "$policy_set" == false ]] || usage; policy_file="$value"; policy_set=true ;;
      --core) [[ "$core_set" == false ]] || usage; core_file="$value"; core_set=true ;;
      --phase1) [[ "$phase_set" == false ]] || usage; phase1="$value"; phase_set=true ;;
      --out) [[ "$out_set" == false ]] || usage; out="$value"; out_set=true ;;
      *) usage ;;
    esac
    shift 2
  done
  [[ "$policy_set" == true && "$core_set" == true && "$phase_set" == true && "$out_set" == true ]] || usage
  target_dir="$(cd -- "$(dirname -- "$out")" 2>/dev/null && pwd -P)" || exit 1
  policy_dir="$(cd -- "$(dirname -- "$policy_file")" 2>/dev/null && pwd -P)" || policy_dir=''
  [[ -z "$policy_dir" || "$target_dir/$(basename -- "$out")" != "$policy_dir/$(basename -- "$policy_file")" ]] || usage
  [[ ! "$out" -ef "$policy_file" ]] || usage
  current_snapshot
  read_gate_record "$policy_file" policy || :
  base="${values[policy:FULL_GATE_DECISION]:-unavailable}"
  risk="${values[policy:RISK]:-unavailable}"
  if [[ -z "$malformed" ]]; then read_gate_record "$core_file" core || :; fi
  core_result="${values[core:CORE_GATE]:-unavailable}"
  mode="$(core_gate_mode)"
  if [[ "$mode" == off ]]; then
    :
  else
    manifest="$(core_gate_manifest)"
    if [[ -n "$manifest" ]]; then
      validation="$(bash "$script_dir/core-gate.sh" validate --manifest "$manifest" 2>/dev/null)" || validation_rc=$?
      while IFS= read -r line; do
        line="${line%$'\r'}"
        [[ "$line" == MANIFEST_FINGERPRINT:\ * ]] && fresh="${line#MANIFEST_FINGERPRINT: }"
      done <<< "$validation"
      [[ "$fresh" =~ ^[0-9a-f]{40}$ ]] || fresh=unavailable
    fi
    if [[ -z "$manifest" || "$validation_rc" != 0 || "$validation" != *'CORE_GATE_CONFIG: VALID'* || "$fresh" == unavailable ]]; then
      reason=core_invalid
    else
      if [[ "$mode" == shadow ]]; then
        reason=core_shadow
      else
        case "$base" in release_ci_required|deferred_to_ci) protected=true ;; *) protected=false ;; esac
        [[ "$branch_target_value" != release ]] || protected=true
        case "$base" in local_required|selective_only|release_ci_required|deferred_to_ci) ;; *) [[ -n "$malformed" ]] || malformed=policy_FULL_GATE_DECISION ;; esac
        case "$core_result" in PASS|FAIL|BLOCKED) ;; *) [[ -n "$malformed" ]] || malformed=core_CORE_GATE ;; esac
        case "${values[policy:FULL_GATE_MODE]:-}" in local|ci) ;; *) [[ -n "$malformed" ]] || malformed=policy_FULL_GATE_MODE ;; esac
        if [[ "$phase1" != PASS && "$phase1" != FAIL && "$phase1" != BLOCKED ]]; then malformed=phase1; fi
        if [[ -n "$malformed" ]]; then
          if [[ "$protected" == true ]]; then decision=policy; reason="core_base_$base"
          else decision=escalate_full_gate; reason="core_malformed:$malformed"; fi
        elif [[ "$protected" == true || "$branch_target_value" == release ]]; then
          decision=policy; reason="core_base_$base"
        elif [[ "$head" == unavailable || "$tree" == unavailable || "$hash" == unavailable ||
                "${values[policy:HEAD]}" != "$head" || "${values[core:HEAD]}" != "$head" ||
                "${values[policy:TREE]}" != "$tree" || "${values[core:TREE]}" != "$tree" ||
                "${values[policy:CONFIG_FINGERPRINT]}" != "$hash" || "${values[core:CONFIG_FINGERPRINT]}" != "$hash" ||
                "${values[core:MANIFEST_FINGERPRINT]}" != "$fresh" ]]; then
          decision=escalate_full_gate; reason=core_drift
        elif [[ "$core_result" == FAIL ]]; then
          if [[ "${values[policy:FULL_GATE_MODE]}" == local ]]; then
            decision=diagnostic_full_gate; reason=core_assertion_failure
          else reason=core_fail_ci_mode; fi
        elif [[ "$core_result" == BLOCKED ]]; then
          decision=escalate_full_gate; reason="core_blocked:${values[core:CORE_REASON]}"
        elif [[ "$phase1" == PASS && ( "$risk" == isolated || "$risk" == domain ) && "$risk_trigger" == false &&
                ( "$base" == selective_only || ( "$base" == local_required && "${values[policy:REASON]}" == no_required_ci ) ) ]]; then
          decision=core_gate_only; reason=core_pass
        else
          reason=core_not_eligible
        fi
      fi
    fi
  fi
  record="$(printf 'FULL_GATE_CORE: 1\nHEAD: %s\nTREE: %s\nCONFIG_FINGERPRINT: %s\nMANIFEST_FINGERPRINT: %s\nBASE_DECISION: %s\nRISK: %s\nCORE_GATE: %s\nFULL_GATE_DECISION: %s\nREASON: %s\n' "$head" "$tree" "$hash" "$fresh" "$base" "$risk" "$core_result" "$decision" "$reason")"
  target_dir="$(dirname -- "$out")"
  tmp="$(mktemp "$target_dir/.full-gate-core.XXXXXXXX")" || exit 1
  trap 'rm -f -- "$tmp"' EXIT
  printf '%s\n' "$record" > "$tmp"
  mv -f -- "$tmp" "$out"
  trap - EXIT
  printf '%s\n' "$record"
}

run_bound() {
  local out='' out_set=false before_head before_tree before_hash
  local after_head=unavailable after_tree=unavailable after_hash=unavailable
  local command_rc='-' result reason status target_dir tmp record
  while (( $# )); do
    case "$1" in
      --out)
        [[ "$out_set" == false && $# -ge 2 && -n "$2" && "$2" != --* ]] || usage
        out="$2"; out_set=true; shift 2 ;;
      --) shift; break ;;
      *) usage ;;
    esac
  done
  [[ "$out_set" == true && $# -gt 0 ]] || usage

  current_snapshot
  before_head="$head"; before_tree="$tree"; before_hash="$hash"
  if [[ "$before_head" == unavailable || "$before_tree" == unavailable || "$before_hash" == unavailable ]]; then
    result=BLOCKED; reason=snapshot_unavailable; status=3
  else
    if "$@" >&2; then command_rc=0; else command_rc=$?; fi
    current_snapshot
    after_head="$head"; after_tree="$tree"; after_hash="$hash"
    if [[ "$after_head" == unavailable || "$after_tree" == unavailable || "$after_hash" == unavailable ]]; then
      result=BLOCKED; reason=snapshot_unavailable; status=3
    elif [[ "$before_head" != "$after_head" ]]; then
      result=DRIFT; reason=head_changed; status=7
    elif [[ "$before_tree" != "$after_tree" ]]; then
      result=DRIFT; reason=tree_changed; status=7
    elif [[ "$before_hash" != "$after_hash" ]]; then
      result=DRIFT; reason=config_changed; status=7
    elif (( command_rc == 0 )); then
      result=PASS; reason=gate_passed; status=0
    else
      result=FAIL; reason=gate_failed; status="$command_rc"
    fi
  fi

  record="$(printf 'FULL_GATE_RUN: 1\nHEAD: %s\nTREE: %s\nCONFIG_FINGERPRINT: %s\nHEAD_AFTER: %s\nTREE_AFTER: %s\nCONFIG_FINGERPRINT_AFTER: %s\nEXIT_CODE: %s\nFULL_GATE_RUN_RESULT: %s\nREASON: %s\n' \
    "$before_head" "$before_tree" "$before_hash" "$after_head" "$after_tree" "$after_hash" "$command_rc" "$result" "$reason")"
  target_dir="$(dirname -- "$out")"
  tmp="$(mktemp "$target_dir/.full-gate-run.XXXXXXXX")" || exit 1
  trap 'rm -f -- "$tmp"' EXIT
  printf '%s\n' "$record" > "$tmp"
  mv -f -- "$tmp" "$out"
  trap - EXIT
  printf '%s\n' "$record"
  return "$status"
}

command="${1:-}"
[[ -n "$command" ]] || usage
shift
[[ "$(git rev-parse --is-inside-work-tree 2>/dev/null || true)" == true || "$command" == tree || "$command" == run-bound ]] || usage
case "$command" in
  run-bound) run_bound "$@"; exit 0 ;;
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
  core-decide) core_decide "$@"; exit 0 ;;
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

current_snapshot
[[ "$head" != unavailable ]] || usage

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
    first_trigger="$(printf '%s\n' "${triggers[@]}" | sort -u | sed -n 1p)"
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
