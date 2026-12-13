#!/usr/bin/env bash
# Herdr client decision (#431): checks the client decision contract against the
# #469 spike contract and the design references. No client is implemented on
# the blocked path; this script never opens a connection, never starts a
# listener and never reads or writes secrets.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
plugin_root="$(cd "$script_dir/.." && pwd)"
repo_root="$(cd "$plugin_root/../.." && pwd)"
default_contract="$plugin_root/herdr-client-contract.json"
default_spike="$plugin_root/herdr-artifact-contract.json"

# One JSON line {ok, errors[]}; exit 0 ok, 1 contract errors, 2 usage errors.
emit() {
  local errors="$1"
  if [[ "$errors" == '[]' ]]; then
    jq -cn '{ok:true,errors:[]}'
    exit 0
  fi
  jq -cn --argjson errors "$errors" '{ok:false,errors:$errors}'
  exit 1
}

usage() {
  echo 'usage: herdr-client.sh contract-check [--file <contract.json>] [--spike <spike-contract.json>] [--doc <record.md>]' >&2
  echo '       herdr-client.sh design-check [--file <contract.json>] [--root <repo>]' >&2
  printf '{"ok":false,"errors":["usage"]}\n'
  exit 2
}

command -v jq >/dev/null 2>&1 || { echo 'herdr-client.sh: jq is required' >&2; printf '{"ok":false,"errors":["jq_missing"]}\n'; exit 2; }

command_name="${1:-}"
[[ -n "$command_name" ]] || usage
shift
file='' spike='' doc='' root=''
spike_set=0 doc_set=0 root_set=0
while (( $# )); do
  (( $# >= 2 )) || usage
  [[ -n "$2" ]] || usage
  case "$1" in
    --file) file="$2" ;;
    --spike) spike="$2"; spike_set=1 ;;
    --doc) doc="$2"; doc_set=1 ;;
    --root) root="$2"; root_set=1 ;;
    *) usage ;;
  esac
  shift 2
done
file="${file:-$default_contract}"

# Secret patterns (private key headers, GitHub and API tokens, inline passwords).
secret_regex='-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY|ghp_[A-Za-z0-9]{20}|sk-[A-Za-z0-9]{20}|password='

secret_errors() {
  local path
  for path in "$@"; do
    if grep -qE -e "$secret_regex" "$path"; then
      printf 'secret pattern found in %s\n' "$(basename "$path")"
    fi
  done
}

contract_check() {
  local spike_path="${spike:-$default_spike}" doc_path errors secrets
  doc_path="${doc:-$(dirname "$file")/herdr-client.md}"
  [[ -f "$file" ]] || emit '["contract file not found"]'
  jq -e . "$file" >/dev/null 2>&1 || emit '["contract is not valid JSON"]'
  [[ -f "$spike_path" ]] || emit '["spike contract not found"]'
  jq -e . "$spike_path" >/dev/null 2>&1 || emit '["spike contract is not valid JSON"]'
  [[ -f "$doc_path" ]] || emit '["decision record not found"]'
  errors="$(jq -c --slurpfile spike "$spike_path" '
    def ids: ["AC-1","AC-2","AC-3","AC-4","S-1","S-2","S-3","S-4","S-5","S-6",
              "D-1","D-2","D-3","D-4","D-5",
              "N-1","N-2","N-3","N-4","N-5","N-6","N-7","N-8","N-9","N-10"];
    def statuses: ["met","not_triggered","blocked"];
    def groups: ["network","auth","terminal"];
    # Criteria that describe a working client; on the blocked path none may be met.
    def client_ids: ids - ["AC-1","AC-2","AC-3","AC-4","S-6","N-10"];
    $spike[0] as $s
    | . as $c
    | ($c.criteria // []) as $crit
    | [ (if $c.contract != "herdr-client" or $c.version != 1 then "contract must be herdr-client version 1" else empty end),
        (if ($crit | type) != "array" then "criteria must be an array" else empty end),
        (ids[] as $id | ([$crit[] | select(.id == $id)] | length) as $n
          | if $n == 0 then "criterion \($id) missing"
            elif $n > 1 then "criterion \($id) duplicated"
            else empty end),
        ($crit[] | select((.id // "") as $id | ids | index($id) == null) | "unknown criterion \(.id // "?")"),
        ($crit[] | select((.status // "") | IN(statuses[]) | not) | "criterion \(.id // "?") has unknown status \(.status // "null")"),
        ($crit[] | select(((.summary // "") | length) == 0) | "criterion \(.id // "?") needs a summary"),
        ($crit[] | select((.gates | type) != "array") | "criterion \(.id // "?") needs a gates array"),
        ($crit[] | select(.status == "blocked" and (((.gates // []) | length) == 0)) | "blocked criterion \(.id) has no gates"),
        (if ($c.decision.path // "") != ($s.decision.path // "") then "decision.path \($c.decision.path // "null") differs from spike decision.path \($s.decision.path // "null")" else empty end),
        (if (($c.decision.reason // "") | length) == 0 then "decision.reason missing" else empty end),
        (if ($c.decision.path == "blocked") and ($c.client.implemented != false) then "client.implemented must be false on the blocked path" else empty end),
        (if $c.decision.path == "blocked" then
           ($crit[] | select((.id // "") as $id | (client_ids | index($id)) != null) | select(.status == "met")
            | "client criterion \(.id) cannot be met on the blocked path")
         else empty end),
        (if (($c.alternatives // []) | length) == 0 then "alternatives must be non-empty" else empty end),
        (($c.alternatives // [])[] | select(.status != "needs_approval") | "alternative \(.id // "?") must be needs_approval"),
        (($c.alternatives // [])[] | select((.id // "") as $id | ([$s.alternatives[]?.id] | index($id)) == null) | "alternative \(.id // "?") is not in the spike alternatives"),
        (if (($c.server_side_permissions // []) | length) == 0 then "server_side_permissions must be non-empty" else empty end),
        (if (($c.design_refs // []) | length) == 0 then "design_refs must be non-empty" else empty end),
        (($c.design_refs // [])[] | select(((.path // "") | length) == 0 or ((.sha256 // "") | test("^[0-9a-f]{64}$") | not)) | "design_ref \(.path // "?") needs a path and a 64-hex sha256"),
        (if (($c.reentry // []) | length) == 0 then "reentry must be non-empty" else empty end),
        ($c.platform_matrix.source_cells // {}) as $cells
        | (if ($cells | keys | sort) != (groups | sort) then "platform_matrix.source_cells must be exactly " + (groups | join(",")) else empty end),
          (groups[] as $g | ($cells[$g] // [])[] | select(. as $k | ($s.capabilities // []) | index($k) == null) | "source cell \(.) of \($g) is not a spike capability"),
          (($s.platforms // [])[] as $p
            | if ($c.platform_matrix[$p] | type) != "object" then "platform_matrix.\($p) missing"
              else (groups[] as $g | ($c.platform_matrix[$p][$g] // null) as $v
                | if ($v | IN("yes","no")) | not then "platform_matrix.\($p).\($g) must be yes or no"
                  elif $v == "yes" and any(($cells[$g] // [])[]; ($s.matrix[$p][.].status // "") != "supported")
                    then "platform_matrix.\($p).\($g) is yes over a cell that is not supported in the spike"
                  else empty end)
              end),
          ($c.platform_matrix | keys[] | select(. != "source_cells") | select(. as $p | ($s.platforms // []) | index($p) == null) | "platform_matrix.\(.) is not a spike platform")
      ]' "$file")"
  secrets="$(secret_errors "$file" "$doc_path" | jq -R . | jq -cs .)"
  emit "$(jq -cn --argjson a "$errors" --argjson b "$secrets" '$a + $b')"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -- "$1" | cut -d' ' -f1
  else
    shasum -a 256 -- "$1" | cut -d' ' -f1
  fi
}

design_check() {
  local base="${root:-$repo_root}" path want got errors=()
  [[ -f "$file" ]] || emit '["contract file not found"]'
  jq -e '(.design_refs | type) == "array" and (.design_refs | length) > 0' "$file" >/dev/null 2>&1 || emit '["design_refs must be a non-empty array"]'
  [[ -d "$base" ]] || emit '["design root not found"]'
  while IFS=$'\t' read -r path want; do
    if [[ -z "$path" || "$path" == /* || "$path" =~ (^|/)\.\.(/|$) ]]; then
      errors+=("design_path_invalid: $path")
    elif [[ ! -f "$base/$path" ]]; then
      errors+=("design_missing: $path")
    else
      got="$(sha256_of "$base/$path")"
      [[ "$got" == "$want" ]] || errors+=("design_hash_mismatch: $path")
    fi
  done < <(jq -r '.design_refs[] | [(.path // ""), (.sha256 // "")] | @tsv' "$file" | tr -d '\r')
  if (( ${#errors[@]} )); then
    emit "$(printf '%s\n' "${errors[@]}" | jq -R . | jq -cs .)"
  fi
  emit '[]'
}

case "$command_name" in
  contract-check) (( root_set == 0 )) || usage; contract_check ;;
  design-check) (( spike_set == 0 && doc_set == 0 )) || usage; design_check ;;
  *) usage ;;
esac
