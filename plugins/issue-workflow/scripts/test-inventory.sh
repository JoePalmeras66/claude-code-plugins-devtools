#!/usr/bin/env bash
# Usage: test-inventory.sh validate|graph <inventory.json>
#        test-inventory.sh resolve <inventory.json> --changes <file>
#        test-inventory.sh trace <inventory.json> --changes <file>
# Exit 0: resolved; 3: invalid inventory; 64: invalid usage.
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$script_dir/config.sh"
contract="$script_dir/../capabilities.json"
export LC_ALL=C

usage() { echo 'usage: test-inventory.sh validate|graph <inventory.json> | resolve|trace <inventory.json> --changes <file>' >&2; exit 64; }
command -v jq >/dev/null 2>&1 || { echo 'issue-workflow test inventory requires jq' >&2; exit 64; }
case "${1:-}" in
  validate|graph) [[ $# -eq 2 ]] || usage; changes_file="$2" ;;
  resolve|trace) [[ $# -eq 4 && "$3" == --changes ]] || usage; changes_file="$4" ;;
  *) usage ;;
esac
[[ -r "$contract" ]] || { echo 'issue-workflow capability contract is unreadable' >&2; exit 64; }
[[ -r "$2" ]] || { printf 'DIAG format inventory\n'; exit 3; }
if [[ ( "$1" == resolve || "$1" == trace ) && ! -r "$changes_file" ]]; then
  printf 'SELECTION=all\nDIAG invalid_change changes\n'
  exit 3
fi
# The change list goes to jq as a file, not as an argument: a long list
# exceeds the Windows command-line limit ("Argument list too long").
changes_args=(--arg changes '')
[[ "$1" != resolve && "$1" != trace ]] || changes_args=(--rawfile changes "$changes_file")

filter=$(cat <<'JQ'
def arr: if type == "array" then . else [] end;
def str: if type == "string" then . else "" end;
def ident: type == "string" and length > 0 and (test("[[:space:]]") | not);
def valid_path:
  type == "string" and length > 0 and
  (startswith("/") | not) and (test("^[A-Za-z]:") | not) and
  (contains("\\") | not) and (contains("|") | not) and
  (contains("`") | not) and (test("[\t\n]") | not) and
  (endswith("/") | not) and (contains("//") | not) and
  (split("/") | all(.[]; . != "." and . != ".."));
def inside($path; $prefix): $path == $prefix or ($path | startswith($prefix + "/"));
def diag($code; $subject): "DIAG \($code) \($subject)";
def path_entries($d):
  [$d.paths, $d.configPaths, $d.testPaths] | map(arr) | add;
def edges($ds):
  [$ds[] as $d | ($d.consumes | arr)[] | {from: ., to: $d.id}] | unique | sort_by(.from, .to);
def topo($nodes; $links; $done):
  if ($nodes | length) == 0 then $done
  else
    [$nodes[] | select(. as $id | any($links[]; .to == $id and (.from | IN($nodes[]))))] as $blocked |
    ([$nodes[] | select(. | IN($blocked[]) | not)] | sort) as $ready |
    if ($ready | length) == 0 then $done
    else ($ready[0]) as $next | topo([$nodes[] | select(. != $next)]; $links; $done + [$next]) end
  end;
def reachable($start; $links):
  def walk($front; $seen):
    if ($front | length) == 0 then $seen
    else ([$links[] | select(.from | IN($front[])) | .to] | unique) as $next |
      walk([$next[] | select(. | IN($seen[]) | not)]; ($seen + $front | unique))
    end;
  walk([$start]; []);
def cycle_ids($nodes; $links):
  [$nodes[] as $id | select(any($links[]; .to == $id and (.from | IN((reachable($id; $links))[])))) | $id] | unique | sort;
def owner($path; $ds; $overrides):
  ([$overrides[] | select(inside($path; .path))] | sort_by(.path | length) | reverse) as $os |
  if ($os | length) > 0 then {ids: [$os[0].domain], ambiguous: false}
  else
    [$ds[] as $d | path_entries($d)[] | select(inside($path; .)) | {id: $d.id, length: length}] as $claims |
    if ($claims | length) == 0 then {ids: [], ambiguous: false}
    else ($claims | map(.length) | max) as $depth |
      ([$claims[] | select(.length == $depth) | .id] | unique | sort) as $ids |
      {ids: $ids, ambiguous: (($ids | length) > 1)}
    end
  end;
def parse_changes($raw):
  [$raw | split("\n")[] | gsub("\r$"; "") | select(length > 0) |
    (split(" ") | map(select(length > 0))) as $parts |
    if (($parts | length) == 2 and ($parts[0] | IN("A", "M", "D")) and ($parts[1] | valid_path))
    then {paths: [$parts[1]], bad: false}
    elif (($parts | length) == 3 and $parts[0] == "R" and ($parts[1] | valid_path) and ($parts[2] | valid_path))
    then {paths: [$parts[1], $parts[2]], bad: false}
    else {paths: [], bad: true} end];

($inv[0] // {}) as $v |
($v.domains | arr) as $ds |
($v.tests | arr) as $ts |
($v.sharedPaths | arr) as $shared |
($v.overrides | arr) as $overrides |
($caps[0].capabilities | arr | map(.id)) as $capids |
($ds | map(.id)) as $ids |
edges($ds) as $links |
($ids | unique | sort) as $nodes |
(
  (if $v.format == "issue-workflow.test-inventory" then [] else [diag("format"; "inventory")] end) +
  (if $v.schemaVersion == 1 then [] else [diag("schema_version"; "inventory")] end) +
  [["domains", "tests", "sharedPaths", "overrides"][] | select(($v[.] | type) != "array") | diag("format"; .)] +
  [$ds[] | . as $d |
    (if (.id | ident) then empty else diag("format"; "domain") end),
    (["paths", "configPaths", "testPaths", "interfaces", "consumes"][] as $key |
      if ($d[$key] | type) == "array" then empty else diag("format"; ($d.id | str) + "." + $key) end),
    (path_entries(.)[] | select(valid_path | not) | diag("invalid_path"; (. | tostring))),
    ((.consumes | arr)[] | select(. | IN($ids[]) | not) | diag("unknown_domain"; (. | tostring)))
  ] +
  [$ts[] | . as $t |
    (if (.id | ident) then empty else diag("format"; "test") end),
    (if (.domain | IN($ids[])) then empty else diag("unknown_test_domain"; (.id | str)) end),
    (if (.class | IN("unit", "integration", "contract", "e2e")) then empty else diag("invalid_class"; (.id | str)) end),
    (if (.cost | IN("low", "medium", "high")) then empty else diag("invalid_cost"; (.id | str)) end),
    (if (.adapter | type == "string" and test("^[a-z][a-z0-9-]*$")) then empty else diag("invalid_adapter"; (.id | str)) end),
    (if (.command | type) != "object" then diag("missing_command"; (.id | str))
      elif (.adapter == "unknown" and ((.command.explicit | type) != "string" or (.command.explicit | length) == 0)) then diag("unknown_command"; (.id | str))
      elif ((.command | keys) == ["explicit"] and (.command.explicit | type) == "string" and (.command.explicit | length) > 0) then empty
      elif ((.command | keys) == ["args", "capability"] and (.command.args | type) == "string" and (.command.capability | type) == "string") then
        if (.command.capability | IN($capids[])) then empty else diag("unknown_capability"; (.id | str)) end
      else diag("missing_command"; (.id | str)) end)
  ] +
  [($ds | map(.id) | group_by(.)[] | select(length > 1) | diag("duplicate_id"; (.[0] | tostring))),
   ($ts | map(.id) | group_by(.)[] | select(length > 1) | diag("duplicate_id"; (.[0] | tostring)))] +
  [$shared[] | (if (.path | valid_path) then empty else diag("invalid_path"; (.path | tostring)) end),
    (if (.reason | type == "string" and (gsub("[[:space:]]"; "") | length) > 0) then empty else diag("shared_reason_missing"; (.path | tostring)) end)] +
  [$overrides[] | (if (.path | valid_path) then empty else diag("invalid_path"; (.path | tostring)) end),
    (if (.domain | IN($ids[])) then empty else diag("unknown_domain"; (.path | tostring)) end),
    (if (.reason | type == "string" and (gsub("[[:space:]]"; "") | length) > 0) then empty else diag("override_reason_missing"; (.path | tostring)) end)] +
  ([ $ds[] as $d | path_entries($d)[] | {path: ., id: $d.id}] | group_by(.path) |
    [.[] | select((map(.id) | unique | length) > 1) | .[0].path as $p |
      select(any($overrides[]; inside($p; .path)) | not) | diag("ambiguous_owner"; $p)]) +
  (cycle_ids($nodes; $links) as $cyc | if ($cyc | length) > 0 then [diag("cycle"; ($cyc | join(" ")))] else [] end)
  | unique | sort
) as $errors |
if $mode == "validate" then
  if ($errors | length) > 0 then $errors[]
  else "INVENTORY: OK \($ds | length) \($ts | length)" end
elif $mode == "graph" then
  if ($errors | length) > 0 then $errors[]
  else ([$links[] | "EDGE \(.from) \(.to)"] | sort | .[]),
       "ORDER \(topo($nodes; $links; []) | join(" "))" end
else
  parse_changes($changes) as $records |
  ([$records[] | select(.bad)] | length > 0) as $bad |
  ([$records[] | .paths[]] | unique | sort) as $paths |
  [$paths[] as $p |
    if any($shared[]; inside($p; .path)) then {path: $p, ids: $nodes, kind: "shared", ambiguous: false}
    else owner($p; $ds; $overrides) as $o | {path: $p, ids: $o.ids, kind: "changed", ambiguous: $o.ambiguous} end
  ] as $mapped |
  ([$mapped[] | select(.ids | length == 0) | diag("unmapped_path"; .path)] +
   (if any($errors[]; startswith("DIAG ambiguous_owner ")) then []
    else [$mapped[] | select(.ambiguous) | diag("ambiguous_owner"; .path)] end) +
   (if $bad then [diag("invalid_change"; "changes")] else [] end)) as $change_errors |
  (($errors + $change_errors + [$ts[] | select(.adapter == "unknown") | select(.domain | IN($nodes[])) | diag("unknown_command"; .id)]) | unique | sort) as $all_errors |
  (($errors | length) > 0 or ($change_errors | length) > 0) as $widen |
  (if $widen then $nodes
   else
     def close($selected):
       ([$links[] | select(.from | IN($selected[])) | .to] + $selected | unique | sort) as $next |
       if $next == $selected then $selected else close($next) end;
     close([$mapped[] | .ids[]] | unique | sort)
   end) as $selected |
  "SELECTION=\(if $widen then "all" else "selective" end)",
  ([$all_errors[] | select(. | startswith("DIAG unknown_command ") | not)] +
   [$ts[] | select(.adapter == "unknown") | select(.domain | IN($selected[])) | diag("unknown_command"; .id)] | unique | sort | .[]),
  (if $mode == "trace" then
    ([$mapped[] | . as $m |
      if (.ids | length) == 0 then "MAP \(.path) - unmapped"
      elif .kind == "shared" then "MAP \(.path) * shared"
      else .ids[] | "MAP \($m.path) \(.) changed" end] | sort | .[]),
    ([$mapped[] | .ids[]] | unique) as $roots |
    (def depths($front; $seen; $depth):
      if ($front | length) == 0 then $seen
      else (reduce $front[] as $id ($seen; .[$id] = $depth)) as $next_seen |
        ([$links[] | select(.from | IN($front[])) | .to | select($next_seen[.] == null)] | unique | sort) as $next |
        depths($next; $next_seen; $depth + 1) end;
     depths($roots; {}; 0)) as $depths |
    ([$links[] | select((.from | IN($selected[])) and (.to | IN($selected[]))) |
      select($depths[.from] != null and $depths[.to] != null and $depths[.from] < $depths[.to]) |
      "VIA \(.to) \(.from) \($depths[.to])"] | sort | .[]),
    (if $widen then "FALLBACK all:\(([$all_errors[] | select(startswith("DIAG "))][0] | split(" ")[1]) // "unknown")" else empty end)
   else
  ([$selected[] as $id |
    (if $widen then "changed"
     elif any($mapped[]; .kind == "shared" and (.ids | index($id) != null)) then "shared"
     elif any($mapped[]; .kind == "changed" and (.ids | index($id) != null)) then "changed"
     else "consumer" end) as $kind |
    "DOMAIN \($id) \($kind)"] | sort | .[]),
  ([$ts[] | select(.domain | IN($selected[])) | "TEST \(.id) \(.domain) \(.class) \(.cost)"] | sort | .[])
   end)
end
JQ
)

output=''
if ! output="$(jq -nr --arg mode "$1" "${changes_args[@]}" --slurpfile inv "$2" --slurpfile caps "$contract" "$filter" 2>/dev/null | tr -d '\r')"; then
  if [[ "$1" == resolve || "$1" == trace ]]; then printf 'SELECTION=all\n'; fi
  printf 'DIAG format inventory\n'
  exit 3
fi
printf '%s\n' "$output"
if [[ "$1" == validate || "$1" == graph ]]; then
  [[ "$output" != *'DIAG '* ]] || exit 3
elif [[ "$output" == *'DIAG format '* || "$output" == *'DIAG cycle '* || "$output" == *'DIAG schema_version '* || "$output" == *'DIAG unknown_domain '* || "$output" == *'DIAG unknown_test_domain '* || "$output" == *'DIAG unknown_capability '* || "$output" == *'DIAG duplicate_id '* || "$output" == *'DIAG invalid_path '* || "$output" == *'DIAG invalid_class '* || "$output" == *'DIAG invalid_cost '* || "$output" == *'DIAG invalid_adapter '* || "$output" == *'DIAG missing_command '* || "$output" == *'DIAG override_reason_missing '* || "$output" == *'DIAG shared_reason_missing '* || "$output" == *'DIAG ambiguous_owner '* ]] ||
  jq -e 'any(.tests[]; .adapter == "unknown" and ((.command.explicit | type) != "string" or (.command.explicit | length) == 0))' "$2" >/dev/null 2>&1; then
  exit 3
fi
