#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
packages_sh="$plugin_root/scripts/work-packages.sh"
tmp="$(fixture_tmpdir work-packages-rebuild-test)"
trap 'rm -rf "$tmp" || true' EXIT

fail() { echo "work packages rebuild: $*" >&2; exit 1; }
run_wp() {
  rc=0
  out="$(cd "$repo" && bash "$packages_sh" "$@" 2>"$tmp/err")" || rc=$?
  err="$(cat "$tmp/err")"
}
expect_rc() { [[ "$rc" -eq "$1" ]] || fail "$2: expected $1, got $rc ($out $err)"; }
expect_text() { [[ "$1" == *"$2"* ]] || fail "$3: missing '$2' in '$1'"; }
new_repo() {
  repo="$tmp/$1"
  mkdir -p "$repo"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.name 'Fixture User'
  git -C "$repo" config user.email 'fixture@example.invalid'
  git -C "$repo" config commit.gpgsign false
  git -C "$repo" config core.autocrlf false
  printf '.claude/worktrees/\n' >"$repo/.gitignore"
  git -C "$repo" add .gitignore
  git -C "$repo" commit -qm initial
  issue_branch="issue/$issue-demo"
  git -C "$repo" branch "$issue_branch"
  integration="$repo/.claude/worktrees/issue-$issue/integration"
  workflow="$repo/.claude/worktrees/workflow/issue-$issue"
  mkdir -p "$workflow/packages"
}
manifest() {
  local id
  cat >"$workflow/packages.ini" <<EOF
mode = parallel
issue = $issue
[alpha]
goal = Alpha
owns = alpha.txt
test = test-alpha
[beta]
goal = Beta
owns = beta.txt
test = test-beta
EOF
  if [[ "${1:-}" == three ]]; then
    cat >>"$workflow/packages.ini" <<'EOF'
depends = alpha
[gamma]
goal = Gamma
owns = gamma.txt
depends = beta
test = test-gamma
EOF
  fi
  for id in alpha beta ${1:+gamma}; do
    printf '%s package\n' "$id" >"$workflow/packages/wp-$id.md"
  done
}
package_commit() {
  local id="$1" path="$2" worktree
  worktree="$repo/.claude/worktrees/issue-$issue/wp-$id"
  printf '%s\n' "$id" >"$worktree/$path"
  git -C "$worktree" add "$path"
  git -C "$worktree" commit -qm "$id"
}
branch() { printf 'issue/%s-wp-%s' "$issue" "$1"; }
tree() { git -C "$repo" rev-parse "issue/$issue-integration^{tree}"; }

# AC-1: each later wave starts on the integration branch from the preceding wave.
issue=253
new_repo three-waves
manifest three
run_wp create "$issue" "$issue_branch" alpha
expect_rc 0 'create alpha'
expect_text "$out" '"packages":[{"id":"alpha"' 'create JSON shape'
package_commit alpha alpha.txt
alpha_sha="$(git -C "$repo" rev-parse "$(branch alpha)")"
run_wp merge "$issue" "$issue_branch" "$(branch alpha)"
expect_rc 0 'merge alpha'
run_wp create "$issue" "issue/$issue-integration" beta
expect_rc 0 'create beta'
package_commit beta beta.txt
beta_sha="$(git -C "$repo" rev-parse "$(branch beta)")"
run_wp merge "$issue" "$issue_branch" "$(branch beta)"
expect_rc 0 'merge beta'
run_wp create "$issue" "issue/$issue-integration" gamma
expect_rc 0 'create gamma'
package_commit gamma gamma.txt
gamma_sha="$(git -C "$repo" rev-parse "$(branch gamma)")"
run_wp merge "$issue" "$issue_branch" "$(branch gamma)"
expect_rc 0 'merge gamma'
expected_tree="$(tree)"
run_wp rebuild "$issue" "$issue_branch" "$(branch alpha)" "$(branch beta)" "$(branch gamma)"
expect_rc 0 'three-wave rebuild'
expect_text "$out" '"rebuilt":true' 'three-wave rebuild JSON'
[[ "$(tree)" == "$expected_tree" ]] || fail 'three-wave rebuild changed the tree'
[[ "$(git -C "$repo" rev-parse "$(branch alpha)")" == "$alpha_sha" \
  && "$(git -C "$repo" rev-parse "$(branch beta)")" == "$beta_sha" \
  && "$(git -C "$repo" rev-parse "$(branch gamma)")" == "$gamma_sha" ]] \
  || fail 'rebuild changed a package branch'
run_wp rebuild "$issue" "$issue_branch" "$(branch gamma)" "$(branch beta)" "$(branch alpha)"
expect_rc 0 'reverse-order rebuild'
[[ "$(tree)" == "$expected_tree" ]] || fail 'reverse-order rebuild changed the tree'
expect_text "$out" '"merged":["issue/253-wp-alpha","issue/253-wp-beta","issue/253-wp-gamma"]' 'wave order'

# AC-2: an out-of-scope edit in a later wave blocks before integration changes.
issue=254
new_repo blocked
manifest three
run_wp create "$issue" "$issue_branch" alpha
expect_rc 0 'blocked create alpha'
package_commit alpha alpha.txt
run_wp merge "$issue" "$issue_branch" "$(branch alpha)"
expect_rc 0 'blocked merge alpha'
run_wp create "$issue" "issue/$issue-integration" beta
expect_rc 0 'blocked create beta'
package_commit beta beta.txt
run_wp merge "$issue" "$issue_branch" "$(branch beta)"
expect_rc 0 'blocked merge beta'
run_wp create "$issue" "issue/$issue-integration" gamma
expect_rc 0 'blocked create gamma'
package_commit gamma gamma.txt
package_commit beta alpha.txt
before_head="$(git -C "$repo" rev-parse "issue/$issue-integration")"
run_wp rebuild "$issue" "$issue_branch" "$(branch alpha)" "$(branch beta)" "$(branch gamma)"
expect_rc 7 'out-of-scope later wave'
expect_text "$out" '"outOfScopePaths":{"beta":["alpha.txt"]}' 'out-of-scope package key'
[[ "$(git -C "$repo" rev-parse "issue/$issue-integration")" == "$before_head" ]] \
  || fail 'blocked rebuild changed integration'

# AC-3: same-base packages retain their merged tree; a legacy branch falls back.
issue=255
new_repo single-wave
manifest
run_wp create "$issue" "$issue_branch" alpha beta
expect_rc 0 'single-wave create'
package_commit alpha alpha.txt
package_commit beta beta.txt
run_wp merge "$issue" "$issue_branch" "$(branch alpha)" "$(branch beta)"
expect_rc 0 'single-wave merge'
expected_tree="$(tree)"
run_wp rebuild "$issue" "$issue_branch" "$(branch beta)" "$(branch alpha)"
expect_rc 0 'single-wave rebuild'
[[ "$(tree)" == "$expected_tree" ]] || fail 'single-wave rebuild changed the tree'
expect_text "$out" '"merged":["issue/255-wp-alpha","issue/255-wp-beta"]' 'single-wave manifest order'
git -C "$repo" config --unset "branch.$(branch beta).issueWorkflowBase"
run_wp rebuild "$issue" "$issue_branch" "$(branch alpha)" "$(branch beta)"
expect_rc 0 'legacy package rebuild'
[[ "$(tree)" == "$expected_tree" ]] || fail 'legacy package rebuild changed the tree'
run_wp cleanup "$issue" --force
expect_rc 0 'cleanup'
if git -C "$repo" config --list | grep -i 'issueworkflowbase' >/dev/null; then
  fail 'cleanup left a package base in git config'
fi

setup_finalize_fixture() {
  new_repo "finalize-$issue"
  manifest
  auto="$repo/.claude/worktrees/issue-$issue/auto"
  mkdir -p "$(dirname "$auto")"
  git -C "$repo" worktree add -q "$auto" "$issue_branch"
  run_wp create "$issue" "$issue_branch" alpha beta
  expect_rc 0 "issue $issue create"
  package_commit alpha alpha.txt
  package_commit beta beta.txt
  run_wp merge "$issue" "$issue_branch" "$(branch alpha)" "$(branch beta)"
  expect_rc 0 "issue $issue merge"
  expected_tree="$(tree)"
}
expect_staged_squash() {
  [[ "$(git -C "$auto" write-tree)" == "$expected_tree" ]] || fail "issue $issue staged tree differs (rc $rc: $err)"
  [[ "$(git -C "$auto" diff --cached --name-only)" == $'alpha.txt\nbeta.txt' ]] \
    || fail "issue $issue staged names differ"
}
expect_branches_gone() {
  local ref
  for ref in "$(branch alpha)" "$(branch beta)" "issue/$issue-integration"; do
    if git -C "$repo" show-ref --verify --quiet "refs/heads/$ref"; then
      fail "issue $issue kept $ref"
    fi
  done
}
aborted_finalize() {
  touch "$WP_FAIL_MARKER"
  run_wp finalize "$issue" "$issue_branch"
  [[ "$rc" -ne 0 ]] || fail "issue $issue finalize should abort"
  expect_staged_squash
  rm "$WP_FAIL_MARKER"
}
snapshot_auto() {
  local dest="$1" path
  mkdir -p "$dest"
  git -C "$auto" diff --cached >"$dest/cached"
  git -C "$auto" diff >"$dest/unstaged"
  git -C "$auto" status --porcelain >"$dest/status"
  (cd "$auto" && for path in alpha.txt beta.txt foreign.txt; do
    [[ ! -f "$path" ]] || sha256sum "$path"
  done) >"$dest/hashes"
}

WP_REAL_GIT="$(command -v git)"
WP_FAIL_MARKER="$tmp/block-beta"
export WP_REAL_GIT WP_FAIL_MARKER
mkdir -p "$tmp/git-stub"
cat >"$tmp/git-stub/git" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == worktree && "$2" == remove && "$*" == *wp-beta* && -e "$WP_FAIL_MARKER" ]]; then
  exit 255
fi
exec "$WP_REAL_GIT" "$@"
EOF
chmod +x "$tmp/git-stub/git"
PATH="$tmp/git-stub:$PATH"
export PATH

# AC-1/T-3: direct finalize resumes the exact staged squash after cleanup aborts.
issue=256
setup_finalize_fixture
(cd "$repo" && bash "$plugin_root/scripts/execution-ledger.sh" begin "$issue" --mode AUTO \
  --input-head "$(git -C "$repo" rev-parse "$issue_branch")" --branch "$issue_branch") >/dev/null
aborted_finalize
run_wp finalize "$issue" "$issue_branch"
expect_rc 0 'direct finalize resume'
for field in '"issueBranch":"issue/256-demo"' '"squashedFrom":' '"staged":["alpha.txt","beta.txt"]' \
  '"removedWorktrees":' '"deletedBranches":'; do
  expect_text "$out" "$field" 'direct finalize JSON'
done
expect_staged_squash
expect_branches_gone
tail -n 1 "$workflow/recovery/ledger.jsonl" | jq -e '.checkpoint == "merge_complete" and .key == "final"' >/dev/null \
  || fail 'direct finalize did not checkpoint merge_complete/final'

# AC-2/T-1: rebuild may recreate integration without clearing the staged squash.
issue=257
setup_finalize_fixture
aborted_finalize
run_wp rebuild "$issue" "$issue_branch" "$(branch alpha)" "$(branch beta)"
expect_rc 0 'rebuild after abort'
run_wp finalize "$issue" "$issue_branch"
expect_rc 0 'finalize after rebuild'
expect_staged_squash
expect_branches_gone

# AC-3/T-2: foreign staged content remains untouched and exits 7.
for issue in 258 259; do
  setup_finalize_fixture
  aborted_finalize
  run_wp rebuild "$issue" "$issue_branch" "$(branch alpha)" "$(branch beta)"
  expect_rc 0 "issue $issue rebuild"
  if [[ "$issue" -eq 258 ]]; then
    printf 'foreign\n' >"$auto/foreign.txt"
    git -C "$auto" add foreign.txt
  else
    printf 'changed alpha\n' >"$auto/alpha.txt"
    git -C "$auto" add alpha.txt
  fi
  snapshot_auto "$tmp/before-$issue"
  run_wp finalize "$issue" "$issue_branch"
  expect_rc 7 "issue $issue foreign staged change"
  expect_text "$err" 'AUTO worktree has staged changes; unstage or commit them before finalize' \
    "issue $issue staged error"
  snapshot_auto "$tmp/after-$issue"
  for part in cached unstaged status hashes; do
    cmp "$tmp/before-$issue/$part" "$tmp/after-$issue/$part" \
      || fail "issue $issue changed $part on rejected finalize"
  done
done

# AC-4: the main working tree keeps its existing staged-change diagnostic.
issue=260
new_repo finalize-main
manifest
git -C "$repo" switch -q "$issue_branch"
run_wp create "$issue" "$issue_branch" alpha beta
expect_rc 0 'main create'
package_commit alpha alpha.txt
package_commit beta beta.txt
run_wp merge "$issue" "$issue_branch" "$(branch alpha)" "$(branch beta)"
expect_rc 0 'main merge'
printf 'foreign\n' >"$repo/foreign.txt"
git -C "$repo" add foreign.txt
run_wp finalize "$issue" "$issue_branch"
expect_rc 7 'main staged change'
expect_text "$err" 'main working tree has staged changes; unstage or commit them before finalize' 'main staged error'

echo 'work packages rebuild checks passed'
