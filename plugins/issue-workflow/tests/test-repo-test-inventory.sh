#!/usr/bin/env bash
# Coverage and impact checks for the repository's own test inventory
# (tests/inventory/test-inventory.json, issue #281):
#  - static: validate/graph, every tests/test-*.sh listed exactly once with the
#    right adapter/command/owner, every tracked plugin file owned or shared,
#    project config points at the inventory in active mode (issue #282) with the
#    local full gate still required and the rollback to shadow documented;
#  - change impact: real inventory against temp git repos holding dummy files
#    at the real paths (isolated, shared, mixed, runner, security, config,
#    worktree, delete and rename changes);
#  - determinism and verdicts: identical output on reruns, not_selected never PASS.
set -euo pipefail

plugin_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
repo_root="$(cd -- "$plugin_root/../.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 LC_ALL=C

tmp="$(fixture_tmpdir repo-test-inventory)"
trap 'rm -rf -- "$tmp"' EXIT
P=plugins/issue-workflow
inventory_rel="$P/tests/inventory/test-inventory.json"
inventory="$repo_root/$inventory_rel"
resolver="$plugin_root/scripts/test-inventory.sh"
selector="$plugin_root/scripts/change-impact.sh"
builder="$plugin_root/scripts/selective-tasks.sh"
failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures+1)); }
has() { grep -Fqx -- "$2" <<< "$1"; }
jqr() { jq -r "$@" | tr -d '\r'; }

# ---------------------------------------------------------------- static checks
# a. validate and graph
if out="$(bash "$resolver" validate "$inventory")"; then rc=0; else rc=$?; fi
if [[ $rc == 0 && $out =~ ^INVENTORY:\ OK\ [0-9]+\ [0-9]+$ ]] && ! grep -q '^DIAG' <<< "$out"; then
  pass "validate: $out"
else fail "validate rc=$rc: $out"; fi
if out="$(bash "$resolver" graph "$inventory")"; then rc=0; else rc=$?; fi
if [[ $rc == 0 ]] && grep -q '^ORDER ' <<< "$out" && ! grep -q '^DIAG' <<< "$out"; then
  pass 'graph: acyclic, ORDER present, no DIAG'
else fail "graph rc=$rc: $out"; fi

# b. coverage_check <inventory> <test-dir>: prints one line per problem, fails on any.
coverage_check() {
  local inv="$1" dir="$2" problems=() name domain paths o
  local files listed
  files="$(cd -- "$dir" && for f in test-*.sh; do [[ -e $f ]] && printf '%s\n' "$f"; done | sort)"
  listed="$(jqr '.tests[].command.args // empty' "$inv" | sed 's#.*/##' | sort)"
  while IFS= read -r name; do [[ -n $name ]] && problems+=("unlisted $name"); done < <(comm -23 <(printf '%s\n' "$files") <(printf '%s\n' "$listed" | sort -u))
  while IFS= read -r name; do [[ -n $name ]] && problems+=("stale $name"); done < <(comm -13 <(printf '%s\n' "$files") <(printf '%s\n' "$listed" | sort -u))
  while IFS= read -r name; do [[ -n $name ]] && problems+=("duplicate $name"); done < <(printf '%s\n' "$listed" | uniq -d)
  while IFS= read -r name; do [[ -n $name ]] && problems+=("command $name"); done < <(jqr --arg p "$P/tests/" '.tests[]
    | select(.adapter != "shell-internal" or .command.capability != "verify.focused"
             or (.command.args | type) != "string" or (.command.args | startswith($p) | not)
             or .id != ("iw-" + (.command.args | sub(".*/test-"; "") | sub("\\.sh$"; ""))))
    | .id' "$inv")
  # owner: all test paths of one domain resolve to that domain alone.
  while IFS= read -r domain; do
    [[ -n $domain ]] || continue
    jqr --arg d "$domain" '.tests[] | select(.domain == $d) | "M " + .command.args' "$inv" > "$tmp/owner.chg"
    o="$(bash "$resolver" resolve "$inv" --changes "$tmp/owner.chg" 2>&1 || true)"
    if grep -q '^DIAG' <<< "$o" || [[ "$(grep '^DOMAIN .* changed$' <<< "$o")" != "DOMAIN $domain changed" ]]; then
      problems+=("owner $domain: $(grep -E '^(DIAG|DOMAIN .* changed)' <<< "$o" | tr '\n' ' ')")
    fi
  done < <(jqr '[.tests[].domain] | unique[]' "$inv")
  if ((${#problems[@]})); then printf '%s\n' "${problems[@]}"; return 1; fi
}
if out="$(coverage_check "$inventory" "$plugin_root/tests")"; then
  pass "coverage: every tests/test-*.sh listed once, shell-internal verify.focused, owned by its domain"
else fail "coverage of the real inventory: $out"; fi
# negative: a test entry missing from the inventory
jq '.tests |= map(select(.id != "iw-herdr-agent"))' "$inventory" > "$tmp/missing.json"
if out="$(coverage_check "$tmp/missing.json" "$plugin_root/tests")"; then fail 'missing entry not reported'
elif has "$out" 'unlisted test-herdr-agent.sh'; then pass 'coverage reports a test missing from the inventory'
else fail "missing entry: $out"; fi
# negative: a new test file nobody listed
mkdir -p "$tmp/tests"
for f in "$plugin_root"/tests/test-*.sh; do : > "$tmp/tests/${f##*/}"; done
: > "$tmp/tests/test-unlisted.sh"
if out="$(coverage_check "$inventory" "$tmp/tests")"; then fail 'unlisted test file not reported'
elif has "$out" 'unlisted test-unlisted.sh'; then pass 'coverage reports an unlisted new test file'
else fail "unlisted file: $out"; fi
# negative: a stale entry for a deleted test
rm -f "$tmp/tests/test-unlisted.sh" "$tmp/tests/test-profiles.sh"
if out="$(coverage_check "$inventory" "$tmp/tests")"; then fail 'stale entry not reported'
elif has "$out" 'stale test-profiles.sh'; then pass 'coverage reports a stale inventory entry'
else fail "stale entry: $out"; fi

# c. ownership of every tracked plugin file outside sharedPaths, and reasons
mapfile -t shared < <(jqr '.sharedPaths[].path' "$inventory")
git -C "$repo_root" ls-files plugins herdr-plugins | tr -d '\r' | while IFS= read -r path; do
  for s in "${shared[@]}"; do [[ $path == "$s" || $path == "$s"/* ]] && continue 2; done
  printf 'M %s\n' "$path"
done > "$tmp/owned.chg"
# The resolver passes the change list to jq as one argument; batches keep it below the
# Windows command-line limit (32767 characters). Ownership is decided per path, and every
# batch must resolve on its own.
split -l 100 -- "$tmp/owned.chg" "$tmp/owned-batch."
out='' owned_bad=0
for batch in "$tmp"/owned-batch.*; do
  batch_out="$(bash "$resolver" resolve "$inventory" --changes "$batch" 2>&1 || true)"
  has "$batch_out" 'SELECTION=selective' || owned_bad=1
  out+="$batch_out"$'\n'
done
if [[ -s $tmp/owned.chg ]] && ((owned_bad == 0)) && ! grep -Eq '^DIAG (unmapped_path|ambiguous_owner)' <<< "$out"; then
  pass "ownership: $(wc -l < "$tmp/owned.chg" | tr -d ' ') tracked files owned without unmapped_path/ambiguous_owner"
else fail "ownership: $(grep '^DIAG' <<< "$out" | sed -n 1,5p | tr '\n' ' ')"; fi
if jq -e '(.sharedPaths | all(.reason | type == "string" and length > 0))
          and (.overrides | all(.reason | type == "string" and length > 0))
          and (.domains | all(.interfaces | length > 0))' "$inventory" >/dev/null; then
  pass 'every sharedPaths/overrides entry has a reason, every domain an interface'
else fail 'missing reason or interface'; fi

# d. project configuration
settings="$repo_root/.claude/settings.json"
cfg_inv="$(jqr '.env.CLAUDE_ISSUE_TEST_INVENTORY // empty' "$settings")"
cfg_mode="$(jqr '.env.CLAUDE_ISSUE_SELECTIVE_MODE // empty' "$settings")"
if [[ $cfg_inv == "$inventory_rel" && -r $repo_root/$cfg_inv ]]; then pass 'settings: CLAUDE_ISSUE_TEST_INVENTORY points at the inventory'
else fail "settings: CLAUDE_ISSUE_TEST_INVENTORY=$cfg_inv"; fi
cfg_ci="$(jqr '.env.CLAUDE_ISSUE_CI_CHECK // empty' "$settings")"
if [[ $cfg_mode == active ]]; then pass 'settings: selective mode active (issue #282)'
else fail "settings: selective mode ${cfg_mode:-unset}, expected active"; fi
# Active selection never removes the full gate: without a PR-CI check the local full gate stays required.
if [[ -z $cfg_ci ]]; then
  if out="$(CLAUDE_ISSUE_SELECTIVE_MODE="$cfg_mode" bash "$plugin_root/scripts/full-gate-policy.sh" -C "$repo_root" decide --mode local --no-selection settings_check 2>&1)" \
     && grep -qx 'FULL_GATE_DECISION: local_required' <<< "$(tr -d '\r' <<< "$out")"; then
    pass 'settings: CLAUDE_ISSUE_CI_CHECK empty, local full gate stays required'
  else fail "settings: local full gate not required: $out"; fi
else pass "settings: CLAUDE_ISSUE_CI_CHECK=$cfg_ci, the PR-CI full run stays required"; fi
active_doc="$plugin_root/timing/selective-active.md"
if [[ -r $active_doc ]] && grep -Fq 'CLAUDE_ISSUE_SELECTIVE_MODE' "$active_doc" && grep -q '^## Rollback' "$active_doc" \
   && grep -Fq '`shadow`' "$active_doc"; then pass 'timing/selective-active.md documents the rollback to shadow'
else fail 'timing/selective-active.md must document the rollback to shadow'; fi
if grep -Fq "$inventory_rel" "$repo_root/CLAUDE.md"; then pass 'CLAUDE.md names the inventory'
else fail 'CLAUDE.md does not name the inventory'; fi

# ------------------------------------------------------- change-impact scenarios
dummy_paths=(
  "$P/scripts/herdr-agent.sh" "$P/scripts/atomic-pr.sh" "$P/roles/issue-planner.md"
  "$P/failure-taxonomy.json" "$P/scripts/run-quiet.sh" "$P/scripts/hooks/require-run-quiet.sh"
  "$P/tests/lib/tmpdir.sh" "$P/tests/fixtures/browser/a" ".claude/settings.json" ".github/workflows/ci.yml"
)
commit_n=1
# fast_import <ops...>: one commit on master; an op is "M <path>", "D <path>" or "R <old> <new>".
fast_import() {
  local op path content parent="" when
  when=$commit_n; commit_n=$((commit_n+1))
  parent="$(git -C "$repo" rev-parse -q --verify HEAD 2>/dev/null || true)"
  {
    printf 'commit refs/heads/master\nauthor Test <test@example.com> %s +0000\ncommitter Test <test@example.com> %s +0000\ndata 6\ncommit\n' "$when" "$when"
    [[ -n $parent ]] && printf 'from %s\n' "$parent"
    for op in "$@"; do
      case $op in
        M\ *) path="${op#M }"; content="content $when $path"
              printf 'M 100644 inline %s\ndata %s\n%s\n' "$path" "$((${#content}+1))" "$content" ;;
        D\ *) printf 'D %s\n' "${op#D }" ;;
        R\ *) printf 'R %s\n' "${op#R }" ;;
      esac
    done
    printf '\n'
  } | git -C "$repo" fast-import --quiet
  git -C "$repo" read-tree -u --reset HEAD
}
new_repo() {
  repo="$tmp/repo-$1"; mkdir -p "$repo"
  git -C "$repo" init -q
  git -C "$repo" config core.autocrlf false
  git -C "$repo" config core.excludesfile /dev/null
  local ops=() p
  for p in "${dummy_paths[@]}"; do ops+=("M $p"); done
  fast_import "${ops[@]}"
  base="$(git -C "$repo" rev-parse HEAD)"
}
# select <args...>: runs the selector against $repo; checks the exit code, the decision count and that no verdict leaks.
total="$(jq '.tests | length' "$inventory" | tr -d '\r')"
select_impact() {
  if output="$(bash "$selector" -C "$repo" select --inventory "$inventory" "$@")"; then code=0; else code=$?; fi
  output="$(tr -d '\r' <<< "$output")"
  local s n
  s="$(sed -n 's/^SELECTED: //p' <<< "$output")"; n="$(sed -n 's/^NOT_SELECTED: //p' <<< "$output")"
  [[ $code == 0 ]] || { fail "selector exit $code: $(grep '^DIAG' <<< "$output" | tr '\n' ' ')"; return 1; }
  (( s + n == total )) || { fail "SELECTED $s + NOT_SELECTED $n != $total"; return 1; }
  if grep -Eq 'PASS|FAIL|VERIFICATION:' <<< "$output"; then fail 'verdict leaked into selector output'; return 1; fi
  if has "$output" 'SELECTION=all' && (( n != 0 )); then fail 'SELECTION=all left tests unselected'; return 1; fi
}
committed() { select_impact --base "$base" --head HEAD --no-worktree; }
expect_all() { # <label> <diag code>
  if has "$output" 'SELECTION=all' && grep -q "^DIAG $2 " <<< "$output" && has "$output" 'NOT_SELECTED: 0'; then
    pass "$1 -> SELECTION=all (DIAG $2)"
  else fail "$1: expected SELECTION=all with DIAG $2: $(grep -E '^(SELECTION|DIAG)' <<< "$output" | tr '\n' ' ')"; fi
}
domain_tests() { jqr --arg d "$1" '.tests[] | select(.domain == $d) | .id' "$inventory"; }
expect_herdr_selective() { # <label>
  local id bad=0
  has "$output" 'SELECTION=selective' && has "$output" 'DOMAIN herdr changed' || bad=1
  while IFS= read -r id; do grep -Eq "^DECISION $id selected domain_changed:herdr [0-9a-f]{40}$" <<< "$output" || bad=1; done < <(domain_tests herdr)
  [[ $(sed -n 's/^NOT_SELECTED: //p' <<< "$output") -gt 0 ]] || bad=1
  ((bad == 0)) && pass "$1 -> selective herdr" || fail "$1: $(grep -E '^(SELECTION|DIAG|DOMAIN|SELECTED|NOT_SELECTED)' <<< "$output" | tr '\n' ' ')"
}

# a. isolated herdr-agent.sh change
new_repo isolated
fast_import "M $P/scripts/herdr-agent.sh"
if committed; then
  expect_herdr_selective 'isolated herdr-agent.sh'
  consumers="$(sed -n 's/^DOMAIN \(.*\) consumer$/\1/p' <<< "$output" | tr '\n' ' ')"
  expected_consumers='audit auto-e2e contract-tests herdr-workflow notification preflight queue scheduler security workflow-contract '
  [[ $consumers == "$expected_consumers" ]] && pass "herdr consumers: $consumers" || fail "herdr consumers: $consumers"
  bad=0
  for d in $consumers; do
    while IFS= read -r id; do grep -Eq "^DECISION $id selected consumer_of_changed:[a-z0-9-]+ [0-9a-f]{40}$" <<< "$output" || { bad=1; printf "missing consumer decision %s
" "$id" >&2; }; done < <(domain_tests "$d")
  done
  for id in iw-test-inventory iw-profiles iw-plugin-version-bump iw-select-issue iw-gate-timing; do
    grep -Eq "^DECISION $id not_selected not_impacted [0-9a-f]{40}$" <<< "$output" || { bad=1; printf "missing not_impacted decision %s
" "$id" >&2; }
  done
  ((bad == 0)) && pass 'consumer tests selected, unrelated tests not_selected not_impacted' || fail 'consumer/not_impacted decisions'
  isolated_output="$output"
fi

# b. shared contract
new_repo shared
fast_import "M $P/failure-taxonomy.json"
committed && expect_all 'shared failure-taxonomy.json' shared_change

# c. mixed change: selective union, then an unmapped path widens to all
new_repo mixed
fast_import "M $P/scripts/herdr-agent.sh" "M $P/scripts/atomic-pr.sh" "M $P/roles/issue-planner.md"
if committed; then
  if has "$output" 'SELECTION=selective' && has "$output" 'DOMAIN herdr changed' && has "$output" 'DOMAIN pr changed' \
     && has "$output" 'DOMAIN contracts changed' && ! has "$output" 'NOT_SELECTED: 0'; then
    pass "mixed herdr+pr+contracts -> selective union ($(grep -E '^(SELECTED|NOT_SELECTED):' <<< "$output" | tr '\n' ' '))"
  else fail "mixed: $(grep -E '^(SELECTION|DIAG|DOMAIN)' <<< "$output" | tr '\n' ' ')"; fi
  mixed_output="$output"
fi
fast_import "M $P/new-dir/x.md"
committed && expect_all 'mixed plus unmapped new-dir/x.md' unmapped_path

# d. runner, security, config drift, CI, test library
for spec in "$P/scripts/run-quiet.sh:shared_change" "$P/scripts/hooks/require-run-quiet.sh:shared_change" \
            ".claude/settings.json:repo_shared_path" ".github/workflows/ci.yml:repo_shared_path" "$P/tests/lib/tmpdir.sh:shared_change"; do
  path="${spec%:*}"; want="${spec##*:}"
  new_repo "d-${path//\//-}"
  fast_import "M $path"
  committed && expect_all "$path" "$want"
done

# e. worktree mode: staged, unstaged, untracked
new_repo worktree
printf 'staged\n' > "$repo/$P/scripts/herdr-agent.sh"; git -C "$repo" add -- "$P/scripts/herdr-agent.sh"
if select_impact; then has "$output" 'WORKTREE: included' && expect_herdr_selective 'staged herdr-agent.sh' || fail 'staged: worktree not included'; fi
git -C "$repo" reset -q
printf 'unstaged\n' > "$repo/$P/scripts/herdr-agent.sh"
if select_impact; then has "$output" 'WORKTREE: included' && expect_herdr_selective 'unstaged herdr-agent.sh' || fail 'unstaged: worktree not included'; fi
git -C "$repo" checkout -q -- .
printf 'new\n' > "$repo/$P/scripts/herdr-untracked.sh"
select_impact && expect_all 'untracked file' untracked_path

# f. delete and renames
new_repo delete
fast_import "D $P/scripts/herdr-agent.sh"
if committed; then
  has "$output" "CHANGE D $P/scripts/herdr-agent.sh" && expect_herdr_selective 'deleted herdr-agent.sh' \
    || fail "delete: $(grep '^CHANGE' <<< "$output" | tr '\n' ' ')"
fi
new_repo rename-in
fast_import "R $P/tests/fixtures/browser/a $P/tests/fixtures/browser/b"
if committed; then
  has "$output" "CHANGE R $P/tests/fixtures/browser/a $P/tests/fixtures/browser/b" && expect_herdr_selective 'rename inside herdr' \
    || fail "rename inside: $(grep '^CHANGE' <<< "$output" | tr '\n' ' ')"
fi
new_repo rename-out
fast_import "R $P/scripts/herdr-agent.sh $P/scripts/herdr-agent2.sh"
if committed; then
  has "$output" "CHANGE R $P/scripts/herdr-agent.sh $P/scripts/herdr-agent2.sh" && expect_all 'rename to an unowned path' unmapped_path \
    || fail "rename out: $(grep '^CHANGE' <<< "$output" | tr '\n' ' ')"
fi

# ------------------------------------------------------ determinism and verdicts
repo="$tmp/repo-isolated"; base="$(git -C "$repo" rev-list --max-parents=0 HEAD)"
if [[ -n ${isolated_output:-} ]] && committed; then
  [[ $output == "$isolated_output" ]] && pass 'rerun is byte-identical (same FINGERPRINT and DECISION lines)' || fail 'rerun differs'
  decisions="$(grep '^DECISION ' <<< "$output")"
  [[ $decisions == "$(LC_ALL=C sort <<< "$decisions")" ]] && pass 'DECISION lines sorted' || fail 'DECISION lines not sorted'
  bash "$selector" -C "$repo" select --inventory "$inventory" --base "$base" --head HEAD --no-worktree --out "$tmp/selection.raw" >/dev/null
  { printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n|---|---|---|---|---|---|\n'
    printf '| AC-1 | AC-1 | command | true | - | no |\n'; } > "$tmp/mandatory.md"
  if bash "$builder" build --selection "$tmp/selection.raw" --inventory "$inventory" --mandatory "$tmp/mandatory.md" \
       --out "$tmp/tasks.md" --decisions "$tmp/selection.md" >/dev/null 2>&1; then
    bad=0
    while IFS= read -r id; do
      grep -Eq "^\| $id \| not_selected \| not_impacted \| [0-9a-f]{40} \| - \| not_selected \|$" "$tmp/selection.md" || bad=1
      grep -Fq "| SEL-$id |" "$tmp/tasks.md" && bad=1
    done < <(sed -n 's/^DECISION \([^ ]*\) not_selected .*/\1/p' <<< "$output")
    grep -q 'PASS' "$tmp/selection.md" && bad=1
    ((bad == 0)) && pass 'selection.md: not_selected rows have Task - and Evidence not_selected, no SEL- task, no PASS' \
      || fail 'not_selected rows in selection.md/tasks.md'
  else fail 'selective-tasks.sh build failed on the isolated selection'; fi
fi

if ((failures)); then printf '%s failure(s)\n' "$failures" >&2; exit 1; fi
printf 'test-repo-test-inventory: all checks passed\n'
