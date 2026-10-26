#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

plugin_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
scripts="$plugin_root/scripts"
default_matrix="$plugin_root/tests/fixtures/selective-eval/matrix.json"
usage() { printf 'usage: selective-eval.sh run [--matrix file] --out-dir dir | report --out-dir dir [--format json|md]\n' >&2; exit 64; }
die() { printf 'selective-eval: %s\n' "$1" >&2; exit 1; }

[[ $# -gt 0 ]] || usage
action="$1"; shift
matrix="$default_matrix" out_dir='' format=json
while (( $# )); do
  (( $# >= 2 )) || usage
  case "$action:$1" in
    run:--matrix) matrix="$2" ;;
    run:--out-dir|report:--out-dir) out_dir="$2" ;;
    report:--format) format="$2" ;;
    *) usage ;;
  esac
  shift 2
done
[[ -n "$out_dir" ]] || usage
case "$action:$format" in run:json|report:json|report:md) ;; *) usage;; esac
command -v jq >/dev/null && command -v git >/dev/null || die 'jq and git are required'

make_repo() {
  local repo="$1" changes="$2" line operation first second path parent
  mkdir -p "$repo"
  git -C "$repo" init -q
  git -C "$repo" config core.autocrlf false
  git -C "$repo" config core.excludesfile /dev/null
  {
    printf 'commit refs/heads/master\nauthor Eval <eval@example.com> 1 +0000\ncommitter Eval <eval@example.com> 1 +0000\ndata 8\ninitial\n'
    printf 'M 100644 inline README.md\ndata 9\noriginal\n'
    while IFS= read -r line; do
      read -r operation first second <<< "$line"
      case "$operation" in M|D|R) printf 'M 100644 inline %s\ndata 9\noriginal\n' "$first";; esac
    done <<< "$changes"
    printf '\n'
  } | git -C "$repo" fast-import --quiet
  parent="$(git -C "$repo" rev-parse HEAD)"
  {
    printf 'commit refs/heads/master\nauthor Eval <eval@example.com> 2 +0000\ncommitter Eval <eval@example.com> 2 +0000\ndata 7\nchange\n\nfrom %s\n' "$parent"
    while IFS= read -r line; do
      read -r operation first second <<< "$line"
      case "$operation" in
        A|M) printf 'M 100644 inline %s\ndata 8\nchanged\n' "$first" ;;
        D) printf 'D %s\n' "$first" ;;
        R) printf 'D %s\nM 100644 inline %s\ndata 9\noriginal\n' "$first" "$second" ;;
        *) die "invalid change: $line" ;;
      esac
    done <<< "$changes"
    printf '\n'
  } | git -C "$repo" fast-import --quiet
}

compare_one() {
  local repo="$1" inventory="$2" actual="$3" dir="$4" rc=0
  mkdir -p "$dir"
  if bash "$scripts/change-impact.sh" -C "$repo" select --inventory "$inventory" --base HEAD^ --head HEAD --no-worktree --out "$dir/raw.md" > /dev/null; then :; else
    rc=$?; [[ $rc == 3 ]] || die "selector failed ($rc)"
  fi
  cat > "$dir/mandatory.md" <<'EOF'
| Id | Criterion | Kind | Command | Depends | Mutates |
|---|---|---|---|---|---|
| ALWAYS-integrity | integrity | command | true | - | no |
EOF
  bash "$scripts/selective-tasks.sh" build --selection "$dir/raw.md" --inventory "$inventory" --mandatory "$dir/mandatory.md" --out "$dir/tasks.md" --decisions "$dir/decisions.md" || die 'task builder failed'
  bash "$scripts/full-gate-policy.sh" -C "$repo" decide --mode local --selection "$dir/raw.md" --out "$dir/full-gate.md" > /dev/null || die 'full-gate policy failed'
  grep -Fqx 'FULL_GATE_DECISION: local_required' "$dir/full-gate.md" || die 'full gate was skipped'
  if (cd "$repo" && bash "$scripts/selective-shadow.sh" compare --decisions "$dir/decisions.md" --actual "$actual" --full-gate PASS --out "$dir/shadow.md"); then rc=0; else rc=$?; fi
  case "$rc" in 0|1|7) ;; *) die "shadow compare failed ($rc)";; esac
  sed -n 's/^SHADOW_VERDICT: //p' "$dir/shadow.md"
}

run_cases() {
  [[ -r "$matrix" ]] || die 'matrix is unreadable'
  jq -e '.cases | type == "array" and length > 0' "$matrix" >/dev/null || die 'invalid matrix'
  mkdir -p "$out_dir"
  out_dir="$(cd -- "$out_dir" && pwd)"
  cp "$matrix" "$out_dir/matrix.json"
  : > "$out_dir/results.jsonl"
  local case_json id inventory repo changes actual_file dir verdict mutation mutated mutation_verdict detected mutation_json selected_ids
  eval_work="$(fixture_tmpdir selective-eval)"
  trap 'rm -rf -- "$eval_work"' EXIT
  while IFS= read -r case_json; do
    id="$(jq -r .id <<< "$case_json" | tr -d '\r')"
    [[ $id =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die 'invalid case id'
    inventory="$plugin_root/$(jq -r .inventory <<< "$case_json" | tr -d '\r')"
    [[ -r "$inventory" ]] || die "missing inventory: $id"
    dir="$out_dir/cases/$id"; mkdir -p "$dir"
    repo="$eval_work/$id"
    changes="$(jq -r '.changes[]' <<< "$case_json" | tr -d '\r')"
    make_repo "$repo" "$changes"
    actual_file="$dir/actual.md"
    {
      printf '| Test | Result |\n|---|---|\n'
      jq -r '.actual | to_entries | sort_by(.key)[] | "| \(.key) | \(.value) |"' <<< "$case_json" | tr -d '\r'
    } > "$actual_file"
    verdict="$(compare_one "$repo" "$inventory" "$actual_file" "$dir")"
    mutation_json='[]'
    while IFS= read -r mutation; do
      [[ -n "$mutation" ]] || continue
      mutated="$dir/mutation-${mutation//:/-}.json"
      case "$mutation" in
        drop_consumes:*) jq --arg domain "${mutation#drop_consumes:}" '(.domains[] | select(.id == $domain) | .consumes) = []' "$inventory" > "$mutated" ;;
        drop_test:*) jq --arg id "${mutation#drop_test:}" '.tests |= map(select(.id != $id))' "$inventory" > "$mutated" ;;
        *) die "invalid mutation: $mutation" ;;
      esac
      mutation_verdict="$(compare_one "$repo" "$mutated" "$actual_file" "$dir/mutation-${mutation//:/-}")"
      detected=false; [[ $mutation_verdict != FAIL ]] || detected=true
      mutation_json="$(jq -cn --argjson old "$mutation_json" --arg name "$mutation" --arg verdict "$mutation_verdict" --argjson detected "$detected" '$old + [{name:$name,verdict:$verdict,detected:$detected}]')"
    done < <(jq -r '.mutations[]?' <<< "$case_json" | tr -d '\r')
    selected_ids="$(awk -F '|' '$3 ~ /selected/ && $3 !~ /not_selected/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); if ($2 != "Test") print $2}' "$dir/decisions.md" | jq -Rsc 'split("\n")|map(select(length>0))')"
    jq -cn --argjson c "$case_json" --arg verdict "$verdict" --argjson mutations "$mutation_json" --argjson inventory "$(cat "$inventory")" --argjson selected "$selected_ids" '$c + {verdict:$verdict,mutations:$mutations,selectedIds:$selected,tests:($inventory.tests|map({id,class}))}' >> "$out_dir/results.jsonl"
  done < <(jq -c '.cases | sort_by(.id)[]' "$matrix")
  report_cases json > "$out_dir/report.json"
  jq -e '.criticalFalseNegatives == 0 and .undetectedMutations == 0 and .unexpectedVerdicts == 0' "$out_dir/report.json" >/dev/null
}

report_cases() {
  local requested="$1" aggregate_file="$out_dir/aggregate.txt" rc=0
  [[ -s "$out_dir/results.jsonl" && -r "$out_dir/matrix.json" ]] || die 'run output is missing'
  out_dir="$(cd -- "$out_dir" && pwd)"
  mapfile -t shadows < <(jq -r '.id' "$out_dir/results.jsonl" | tr -d '\r' | sort | sed "s#^#$out_dir/cases/#; s#\$#/shadow.md#")
  if bash "$scripts/selective-shadow.sh" aggregate "${shadows[@]}" > "$aggregate_file"; then :; else
    rc=$?; [[ $rc == 1 || $rc == 7 ]] || die "shadow aggregate failed ($rc)"
  fi
  local report_json="$out_dir/.report.json"
  jq -n --slurpfile cases "$out_dir/results.jsonl" --slurpfile matrix "$out_dir/matrix.json" --rawfile aggregate "$aggregate_file" '
    def stat($a): ($a|sort) as $v | ($v|length) as $n
      | {median:(if $n==0 then null elif $n%2==1 then $v[($n-1)/2] else (($v[$n/2-1]+$v[$n/2])/2) end),
         p95:(if $n==0 then null else $v[((95*$n+99)/100|floor)-1] end)};
    def num($key): ($aggregate | capture("(?m)^"+$key+": (?<n>[0-9]+)$").n | tonumber);
    ($matrix[0].durationsMs) as $d
    | [$cases[] | . as $c | .tests[] | . as $t | {case:$c.id, class:$t.class, duration:$d[$t.id], actual:$c.actual[$t.id], selected:($c.selectedIds | index($t.id) != null)}] as $items
    | ($items | map(select(.actual=="FAIL"))) as $failures
    | ($items | map(select(.actual=="FAIL" and .selected))) as $caught
    | ($items | map(select(.actual=="FAIL" and (.selected|not)))) as $missed
    | (["unit","integration"] | map(. as $class | {class:$class,before:stat([$items[]|select(.class==$class)|.duration]),after:stat([$items[]|select(.class==$class and .selected)|.duration])})) as $classes
    | {cases:($cases|map({id,family,kind,critical,expect,verdict,mutations})|sort_by(.id)),
       families:([$cases[].family]|unique), kinds:([$cases[].kind]|unique),
       beforeTests:($items|length), afterTests:([$items[]|select(.selected)]|length),
       caught:($caught|length), falseNegatives:($missed|length),
       criticalFalseNegatives:([$cases[]|select(.critical)|.id] as $ids | [$missed[]|select(.case as $id|$ids|index($id)!=null)]|length),
       selectedShare:(([$items[]|select(.selected)]|length)*100/($items|length)),
       coverage:(if ($failures|length)==0 then "0/0" else "\($caught|length)/\($failures|length)" end),
       classes:$classes,
       endToEnd:{before:stat([$cases[]|. as $c|[ $c.tests[]|$d[.id] ]|add]),after:stat([$cases[]|. as $c|[ $c.selectedIds[]|$d[.] ]|add])},
       fullGateRuns:num("FULL_GATE_RUNS"), escalations:num("ESCALATIONS"), shadowRuns:num("SHADOW_RUNS"),
       detectedMutations:([$cases[].mutations[]?|select(.detected)]|length),
       undetectedMutations:([$cases[].mutations[]?|select(.detected|not)]|length),
       unexpectedVerdicts:([$cases[]|select(.verdict != .expect)]|length)}
  ' > "$report_json"
  if [[ $requested == json ]]; then jq -S . "$report_json"; else
    jq -r '
      "# Selective shadow evaluation\n",
      "| Measure | Before | After |", "|---|---:|---:|",
      "| Test count | \(.beforeTests) | \(.afterTests) |",
      "| Coverage (caught / failures) | \(.coverage) | \(.coverage) |",
      "| Selected share of tests | 100% | \(.selectedShare|floor)% |",
      "| Full-gate runs | \(.fullGateRuns) | \(.fullGateRuns) |",
      "\nmedian: middle per-test duration in milliseconds",
      "p95: 95th-percentile per-test duration in milliseconds",
      "\n| Test class | Before median ms | Before p95 ms | After median ms | After p95 ms |",
      "|---|---:|---:|---:|---:|",
      (.classes[] | "| \(.class) | \(.before.median) | \(.before.p95) | \(.after.median) | \(.after.p95) |"),
      "| end-to-end | \(.endToEnd.before.median) | \(.endToEnd.before.p95) | \(.endToEnd.after.median) | \(.endToEnd.after.p95) |",
      "\n| Outcome | Count |", "|---|---:|",
      "| False negatives | \(.falseNegatives) |", "| Escalations | \(.escalations) |",
      "| Mutations detected | \(.detectedMutations) |", "| Mutations undetected | \(.undetectedMutations) |"
    ' "$report_json" | tr -d '\r'
  fi
  jq -e '.criticalFalseNegatives == 0 and .undetectedMutations == 0 and .unexpectedVerdicts == 0' "$report_json" >/dev/null
}

case "$action" in run) run_cases;; report) report_cases "$format";; *) usage;; esac
