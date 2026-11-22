#!/usr/bin/env bash
# Explain an existing selector result without changing selection or task files.
set -euo pipefail
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$script_dir/config.sh"
export LC_ALL=C

usage() { printf 'usage: selection-report.sh explain --selection FILE --inventory JSON [--tasks FILE] [--evidence-dir DIR] --out FILE\n' >&2; exit 64; }
[[ ${1:-} == explain ]] || usage
shift
selection='' inventory='' tasks='' evidence='' out=''
while (( $# )); do
  case "$1" in
    --selection|--inventory|--tasks|--evidence-dir|--out)
      (( $# >= 2 )) && [[ -n $2 ]] || usage
      case "$1" in
        --selection) [[ -z $selection ]] || usage; selection=$2 ;;
        --inventory) [[ -z $inventory ]] || usage; inventory=$2 ;;
        --tasks) [[ -z $tasks ]] || usage; tasks=$2 ;;
        --evidence-dir) [[ -z $evidence ]] || usage; evidence=$2 ;;
        --out) [[ -z $out ]] || usage; out=$2 ;;
      esac
      shift 2 ;;
    *) usage ;;
  esac
done
[[ -n $selection && -n $inventory && -n $out && -r $selection && -r $inventory ]] || usage
[[ -z $tasks || -r $tasks ]] || usage
[[ -z $evidence || -d $evidence ]] || usage
command -v jq >/dev/null 2>&1 || usage
command -v sha1sum >/dev/null 2>&1 || usage

tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
awk '/^CHANGE / {sub(/^CHANGE /, ""); print}' "$selection" > "$tmp/changes"
trace_rc=0
bash "$script_dir/test-inventory.sh" trace "$inventory" --changes "$tmp/changes" > "$tmp/trace" || trace_rc=$?
[[ $trace_rc == 0 || $trace_rc == 3 ]] || exit "$trace_rc"

# The trace is the sole source of ownership and propagation facts. Each path
# search follows only edges it records and chooses a shortest, stable chain.
jq -nr --rawfile selector "$selection" --rawfile trace "$tmp/trace" --slurpfile inv "$inventory" '
  def lines($s): $s | split("\n") | map(gsub("\r$"; "") | select(length > 0));
  def field($prefix): [lines($selector)[] | select(startswith($prefix)) | .[($prefix|length):]][0] // "";
  def tracefield($prefix): [lines($trace)[] | select(startswith($prefix)) | .[($prefix|length):]][0] // "";
  def parts($prefix; $s): [lines($s)[] | select(startswith($prefix)) | .[($prefix|length):] | split(" ")];
  def route($start; $target; $edges):
    def walk($front; $seen):
      if ($front|length)==0 then []
      elif any($front[]; .[-1] == $target) then
        [$front[] | select(.[-1] == $target)] | sort_by(length, join(" > ")) | .[0]
      else
        ([$front[] as $chain | $edges[] | select(.from == $chain[-1]) |
          select(.to | IN($chain[]) | not) | $chain + [.to]] | unique) as $next |
        walk($next; $seen)
      end;
    walk([[$start]]; {});
  ($inv[0]) as $v |
  (parts("MAP "; $trace) | map({path: .[0], domain: .[1], kind: .[2]})) as $maps |
  (parts("VIA "; $trace) | map({to: .[0], from: .[1], depth: (.[2]|tonumber)})) as $edges |
  (parts("DECISION "; $selector) | map({id: .[0], decision: .[1], reason: .[2]})) as $decisions |
  ([$maps[] | select(.domain != "*" and .domain != "-") | .domain] | unique | sort) as $roots |
  ([$v.tests[] as $test |
    ([$maps[] | select(.domain != "*" and .domain != "-") | . as $m |
      route($m.domain; $test.domain; $edges) as $r |
      select(($r|length)>0) | {path: ($m.path + " > " + ($r|join(" > "))), root: $m.path}]
      | sort_by([(.path | split(" > ") | length), .path])) as $paths |
    ($decisions | map(select(.id == $test.id)) | .[0] // {decision:"missing",reason:"missing"}) as $decision |
    {id:$test.id, domain:$test.domain, cost:$test.cost, decision:$decision.decision,
     reason:$decision.reason, paths:$paths,
     impact:(if ($paths|length)>0 then $paths[0].path else "no path from {" + ($roots|join(",")) + "}" end)}
  ] | sort_by(.id)) as $rows |
  (tracefield("SELECTION=")) as $trace_mode |
  (field("SELECTION=")) as $mode |
  (tracefield("FALLBACK ") as $trace_fallback |
   if $trace_fallback != "" then $trace_fallback else "all:" + (parts("DIAG "; $selector)[0][0] // "selector") end) as $fallback |
  ([$rows[] | select((.decision == "selected") != (($mode == "all") or ((.paths|length)>0))) | .id] +
   [$rows[] | select(.decision == "selected" and (.paths|length)==0 and $mode != "all") | .id] +
   (if (($mode != "all" and $mode != $trace_mode) or ($decisions|length) != ($rows|length)) then ["selection"] else [] end)
   | unique | sort) as $inconsistent |
  ([$rows[] | select(.decision == "selected")] | length) as $selected |
  ([$maps[] | select(.kind == "shared")] | length > 0) as $shared |
  ([$maps[] | select(.domain == "-")] | length > 0) as $unmapped |
  (([$maps[] | select(.domain == "security") ] | length > 0) or
   ([$v.sharedPaths[]? | select(.reason | test("security"; "i")) | .path] as $security_paths |
    any($maps[]; .path as $p | any($security_paths[]; $p == . or ($p|startswith(. + "/")))))) as $security |
  ([$maps[] | select(.domain == "release") ] | length > 0) as $release |
  ([$v.sharedPaths[]? | select(.reason | contains("runner risk path")) | .path] as $runner_paths |
   any($maps[]; .path as $p | any($runner_paths[]; $p == . or ($p|startswith(. + "/"))))) as $runner |
  (if $runner then "runner" elif $unmapped or ([lines($trace)[] | select(startswith("DIAG "))]|length)>0 or ([lines($selector)[] | select(startswith("DIAG "))]|length)>0 then "unknown"
   elif $security then "security" elif $shared then "shared" elif $release then "release"
   elif ($roots|length)>1 then "multi-domain" else "-" end) as $class |
  "SELECTION_REPORT: 1", "FINGERPRINT: \(field("FINGERPRINT: "))", "SELECTION: \($mode)",
  "SELECTED: \($selected)/\($rows|length)",
  "| Test | Domain | Decision | Reason | Impact path | Fallback | Cost |",
  "| --- | --- | --- | --- | --- | --- | --- |",
  ($rows[] | "| \(.id) | \(.domain) | \(.decision) | \(.reason) | \(if .decision == "selected" and (.paths|length)==0 and $mode == "all" then $fallback else .impact end) | \(if $class == "-" then "-" else "conservative:" + $class end) | \(.cost) |"),
  ($v.domains | sort_by(.id)[] | .id as $domain |
    "MULTIPLIER \($domain) \([$rows[] | select(.domain == $domain) | .paths[].root] | unique | length) \([$rows[] | select(.domain == $domain)] | length)"),
  "EST_COST low=\([$rows[] | select(.decision == "selected" and .cost == "low")]|length) medium=\([$rows[] | select(.decision == "selected" and .cost == "medium")]|length) high=\([$rows[] | select(.decision == "selected" and .cost == "high")]|length)",
  (if ($inconsistent|length)>0 then "EXPLAIN_STATUS: INCONSISTENT \($inconsistent[0])" else "EXPLAIN_STATUS: OK" end)
' > "$tmp/report"

if [[ -n $tasks ]]; then
  awk -F '|' '/^\|/ && $2 !~ /^[[:space:]]*(Id|---)[[:space:]]*$/ && NF >= 7 {
    id=$2; cmd=$5; gsub(/^[[:space:]]+|[[:space:]]+$/, "", id); gsub(/^[[:space:]]+|[[:space:]]+$/, "", cmd);
    if (id != "" && cmd != "") print cmd "\t" id
  }' "$tasks" | LC_ALL=C sort > "$tmp/tasks"
  count="$(wc -l < "$tmp/tasks" | tr -d " ")"
  while IFS=$'\t' read -r command ids; do
    [[ -n $command ]] || continue
    group="$(awk -F '\t' -v c="$command" '$1==c {print $2}' "$tmp/tasks" | paste -sd, -)"
    [[ $group == *,* ]] || continue
    hash="$(printf '%s' "$command" | sha1sum)"; hash="${hash%% *}"
    printf 'DUPLICATE %s %s\n' "$hash" "$group" >> "$tmp/extra"
  done < <(cut -f1 "$tmp/tasks" | uniq)
  printf 'TASKS: %s\n' "$count" >> "$tmp/extra"
fi
if [[ -n $evidence ]]; then
  total=0
  while IFS= read -r file; do
    id="$(basename "$file" .md)"
    ms="$(awk -F '|' -v id="$id" '$2 ~ "^[[:space:]]*" id "[[:space:]]*$" && NF >= 8 {v=$7; gsub(/[[:space:]]/, "", v); if (v ~ /^[0-9]+$/) {print v; exit}}' "$file")"
    [[ -n $ms ]] || continue
    printf 'REAL_MS %s %s\n' "$id" "$ms" >> "$tmp/extra"
    total=$((total + ms))
  done < <(find "$evidence/tasks" -maxdepth 1 -type f -name '*.md' | LC_ALL=C sort)
  printf 'REAL_MS_TOTAL %s\n' "$total" >> "$tmp/extra"
fi
if [[ -f $tmp/extra ]]; then
  sed '$d' "$tmp/report" | sed '$d' > "$tmp/body"
  cat "$tmp/body" "$tmp/extra" > "$tmp/combined"
  tail -n 2 "$tmp/report" >> "$tmp/combined"
  mv "$tmp/combined" "$tmp/report"
fi
mkdir -p -- "$(dirname -- "$out")"
dest_tmp="$(mktemp "${out}.XXXXXX")"
cat "$tmp/report" > "$dest_tmp"
mv -f -- "$dest_tmp" "$out"
if grep -q '^EXPLAIN_STATUS: INCONSISTENT ' "$out"; then exit 3; fi
