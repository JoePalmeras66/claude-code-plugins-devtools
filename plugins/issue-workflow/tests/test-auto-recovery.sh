#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
auto_sh="$plugin_root/scripts/auto-worktree.sh"
packages_sh="$plugin_root/scripts/work-packages.sh"
atomic_sh="$plugin_root/scripts/atomic-pr.sh"
tmp="$(fixture_tmpdir claude-auto-recovery-test)"
trap 'rm -rf "$tmp" || true' EXIT

fail() { echo "auto recovery: $*" >&2; exit 1; }
run_from() {
  local cwd="$1"; shift
  rc=0
  out="$(cd "$cwd" && "$@" 2>"$tmp/err")" || rc=$?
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
  printf 'original\n' >"$repo/dirty.txt"
  printf 'original\n' >"$repo/staged.txt"
  git -C "$repo" add .gitignore dirty.txt staged.txt
  git -C "$repo" commit -qm initial
  git -C "$repo" config core.excludesfile "$tmp/empty-ignore"
  printf 'empty\n' >"$tmp/empty-ignore"
  base="$(git -C "$repo" rev-parse HEAD)"
  git -C "$repo" branch "issue/$issue-demo"
  auto="$repo/.claude/worktrees/issue-$issue/auto"
  integration="$repo/.claude/worktrees/issue-$issue/integration"
  workflow="$repo/.claude/worktrees/workflow/issue-$issue"
  mkdir -p "$workflow/packages"
}
dirty_main() {
  printf 'changed\n' >"$repo/dirty.txt"
  printf 'staged change\n' >"$repo/staged.txt"
  git -C "$repo" add staged.txt
  printf 'untracked\n' >"$repo/untracked.txt"
}
snapshot() {
  local dest="$1"
  git -C "$repo" status --porcelain --untracked-files=all >"$dest.status"
  git -C "$repo" diff >"$dest.diff"
  git -C "$repo" diff --cached >"$dest.cached"
  git -C "$repo" hash-object "$repo/dirty.txt" "$repo/staged.txt" "$repo/untracked.txt" >"$dest.hashes"
}
expect_main_unchanged() {
  local suffix
  snapshot "$tmp/after"
  for suffix in status diff cached hashes; do
    cmp "$tmp/before.$suffix" "$tmp/after.$suffix" >/dev/null || fail "$1: main $suffix changed"
  done
}
manifest() {
  cat >"$workflow/packages.ini" <<EOF
mode = parallel
issue = $issue
[alpha]
goal = Alpha
owns = $1
test = test-alpha
[beta]
goal = Beta
owns = $2
test = test-beta
EOF
  printf 'Alpha package\n' >"$workflow/packages/wp-alpha.md"
  printf 'Beta package\n' >"$workflow/packages/wp-beta.md"
}
package_commit() {
  local id="$1" path="$2" content="$3" worktree
  worktree="$repo/.claude/worktrees/issue-$issue/wp-$id"
  mkdir -p "$(dirname "$worktree/$path")"
  printf '%s\n' "$content" >"$worktree/$path"
  git -C "$worktree" add "$path"
  git -C "$worktree" commit -qm "$id"
}

# Rows 2 and 8: the parallel AUTO chain leaves the dirty main tree intact.
issue=7
new_repo parallel
git -C "$repo" switch -q -c "issue/$issue-plan"
dirty_main
snapshot "$tmp/before"
run_from "$repo" bash "$auto_sh" ensure "$issue" "issue/$issue-demo" "$base"
expect_rc 0 'AUTO ensure'
expect_main_unchanged 'AUTO ensure'
manifest alpha.txt beta.txt
run_from "$repo" bash "$packages_sh" create "$issue" "$base" alpha beta
expect_rc 0 'create from issue branch'
package_commit alpha alpha.txt alpha
package_commit beta beta.txt beta
run_from "$repo" bash "$packages_sh" waves "$issue" --worktree "$auto"
expect_rc 0 'waves ignores main dirt'
expect_text "$out" '"waves":[["alpha","beta"]]' 'parallel waves'
printf 'blocking\n' >"$auto/alpha.txt"
run_from "$repo" bash "$packages_sh" waves "$issue" --worktree "$auto"
expect_rc 7 'waves blocks AUTO dirt'
rm "$auto/alpha.txt"
run_from "$repo" bash "$packages_sh" merge "$issue" "$base" "issue/$issue-wp-alpha" "issue/$issue-wp-beta"
expect_rc 0 'parallel merge'
printf 'overlap\n' >"$auto/alpha.txt"
run_from "$repo" bash "$packages_sh" finalize "$issue" "issue/$issue-demo"
expect_rc 7 'finalize blocks AUTO overlap'
rm "$auto/alpha.txt"
run_from "$repo" bash "$packages_sh" finalize "$issue" "issue/$issue-demo"
expect_rc 0 'finalize into AUTO'
[[ -n "$(git -C "$auto" diff --cached --name-only)" ]] || fail 'finalize did not stage AUTO changes'
expect_main_unchanged 'finalize'

# Step 10: verified reads the main repository; prepare commits and pushes AUTO only.
printf 'FULL_GATE: PASS\nVERIFICATION: PASS\n' >"$workflow/verification-1.md"
run_from "$auto" bash "$atomic_sh" verified "$issue"
expect_rc 0 'AUTO verified'
expect_text "$out" '"verification":"PASS"' 'AUTO verified'
other="$repo/.claude/worktrees/issue-$issue/other"
git -C "$repo" worktree add --quiet "$other" -b "issue/$issue-other" "$base"
run_from "$other" env CLAUDE_ISSUE_REPO=fixture/repo CLAUDE_ISSUE_BASE_BRANCH=main bash "$atomic_sh" prepare "$issue"
expect_rc 2 'prepare rejects another linked worktree'
[[ -z "$(git -C "$other" status --porcelain)" ]] || fail 'rejected prepare changed other worktree'
fakebin="$tmp/fakebin"
mkdir -p "$fakebin"
cat >"$fakebin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  'issue view') printf 'Fixture issue\n' ;;
  'pr list') printf '\n' ;;
  'pr create') printf 'https://example.invalid/pull/1\n' ;;
  'pr view')
    if [[ "$3" == https:* ]]; then printf '1\n'
    else printf '{"number":1,"url":"https://example.invalid/pull/1","headRefName":"issue/7-demo","baseRefName":"main","mergeStateStatus":"CLEAN","isDraft":false,"statusCheckRollup":[]}\n'; fi ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$fakebin/gh"
origin="$tmp/origin.git"
git init -q --bare "$origin"
git -C "$repo" remote add origin "$origin"
run_from "$auto" env PATH="$fakebin:$PATH" CLAUDE_ISSUE_REPO=fixture/repo CLAUDE_ISSUE_BASE_BRANCH=main bash "$atomic_sh" prepare "$issue"
expect_rc 0 'AUTO prepare'
expect_text "$out" '"commitCreated":true' 'AUTO prepare'
[[ -z "$(git -C "$auto" status --porcelain)" ]] || fail 'prepare left AUTO dirty'
for path in alpha.txt beta.txt; do
  git -C "$auto" cat-file -e "HEAD:$path" || fail "prepare omitted $path"
done
[[ "$(git -C "$auto" show HEAD:dirty.txt)" == original ]] || fail 'prepare included unstaged main change'
[[ "$(git -C "$auto" show HEAD:staged.txt)" == original ]] || fail 'prepare included staged main change'
! git -C "$auto" cat-file -e HEAD:untracked.txt 2>/dev/null || fail 'prepare included untracked main file'
stat="$(git -C "$auto" show --stat --format= HEAD)"
[[ "$stat" != *dirty.txt* && "$stat" != *staged.txt* && "$stat" != *untracked.txt* ]] \
  || fail 'prepare commit includes main tree files'
[[ "$(git --git-dir="$origin" rev-parse refs/heads/issue/7-demo)" == "$(git -C "$auto" rev-parse HEAD)" ]] \
  || fail 'prepare did not push the AUTO commit'
expect_main_unchanged 'prepare'

# Rows 4 and 9: invalid manifest is recoverable by rewriting it.
issue=8
new_repo invalid
manifest alpha.txt beta.txt
printf 'mode = invalid\n' >"$workflow/packages.ini"
run_from "$repo" bash "$packages_sh" waves "$issue"
expect_rc 3 'invalid manifest'
expect_text "$err" 'packages.ini:' 'invalid manifest'
manifest alpha.txt beta.txt
run_from "$repo" bash "$packages_sh" waves "$issue"
expect_rc 0 'rewritten manifest'

# Rows 5 and 10: a new base conflicts with a package; rebuild starts fresh.
issue=9
new_repo conflict
printf 'base\n' >"$repo/shared.txt"
git -C "$repo" add shared.txt
git -C "$repo" commit -qm shared-base
base="$(git -C "$repo" rev-parse HEAD)"
manifest shared.txt later.txt
run_from "$repo" bash "$packages_sh" create "$issue" "$base" alpha beta
expect_rc 0 'conflict create'
package_commit alpha shared.txt package
package_commit beta later.txt later
printf 'new base\n' >"$repo/shared.txt"
git -C "$repo" add shared.txt
git -C "$repo" commit -qm new-base
new_base="$(git -C "$repo" rev-parse HEAD)"
run_from "$repo" bash "$packages_sh" merge "$issue" "$new_base" "issue/$issue-wp-alpha"
expect_rc 6 'initial conflict'
run_from "$repo" bash "$packages_sh" rebuild "$issue" "$new_base" "issue/$issue-wp-alpha"
expect_rc 6 'fresh rebuild conflict'
expect_text "$out" '"rebuilt":true' 'fresh rebuild conflict'
[[ "$(git -C "$integration" rev-parse HEAD)" == "$new_base" ]] || fail 'rebuild inherited partial commits'
printf 'resolved\n' >"$integration/shared.txt"
git -C "$integration" add shared.txt
git -C "$integration" commit -qm resolve
run_from "$repo" bash "$packages_sh" merge "$issue" "$new_base" "issue/$issue-wp-beta"
expect_rc 0 'merge remaining package after resolution'

# Rows 6 and 11: damaged integration is discarded, package branches preserved.
issue=10
new_repo damaged
manifest alpha.txt beta.txt
run_from "$repo" bash "$packages_sh" create "$issue" "$base" alpha beta
expect_rc 0 'damage create'
package_commit alpha alpha.txt alpha
package_commit beta beta.txt beta
alpha_sha="$(git -C "$repo" rev-parse "issue/$issue-wp-alpha")"
beta_sha="$(git -C "$repo" rev-parse "issue/$issue-wp-beta")"
run_from "$repo" bash "$packages_sh" merge "$issue" "$base" "issue/$issue-wp-alpha" "issue/$issue-wp-beta"
expect_rc 0 'damage initial merge'
expected_tree="$(git -C "$integration" rev-parse 'HEAD^{tree}')"
printf 'stray\n' >"$integration/stray-commit.txt"
git -C "$integration" add stray-commit.txt
git -C "$integration" commit -qm stray
stray_sha="$(git -C "$integration" rev-parse HEAD)"
printf 'dirty\n' >"$integration/stray-file.txt"
git_dir="$(git -C "$integration" rev-parse --absolute-git-dir)"
: >"$git_dir/MERGE_HEAD"
run_from "$repo" bash "$packages_sh" merge "$issue" "$base" "issue/$issue-wp-alpha"
expect_rc 5 'damaged merge refusal'
run_from "$repo" bash "$packages_sh" rebuild "$issue" "$base" "issue/$issue-wp-alpha" "issue/$issue-wp-beta"
expect_rc 0 'damaged rebuild'
[[ "$(git -C "$integration" rev-parse 'HEAD^{tree}')" == "$expected_tree" ]] || fail 'rebuild tree differs from packages'
! git -C "$repo" merge-base --is-ancestor "$stray_sha" "issue/$issue-integration" || fail 'rebuild inherited stray commit'
[[ "$(git -C "$repo" rev-parse "issue/$issue-wp-alpha")" == "$alpha_sha" && "$(git -C "$repo" rev-parse "issue/$issue-wp-beta")" == "$beta_sha" ]] \
  || fail 'rebuild changed package branches'
before_head="$(git -C "$repo" rev-parse "issue/$issue-integration")"
before_refs="$(git -C "$repo" for-each-ref --format='%(refname) %(objectname)' refs/heads)"
run_from "$repo" bash "$packages_sh" rebuild "$issue" "$base" "issue/$issue-wp-unknown"
expect_rc 2 'unknown branch rebuild'
[[ "$(git -C "$repo" rev-parse "issue/$issue-integration")" == "$before_head" ]] || fail 'unknown branch changed integration'
[[ "$(git -C "$repo" for-each-ref --format='%(refname) %(objectname)' refs/heads)" == "$before_refs" ]] \
  || fail 'unknown branch changed refs'
printf 'outside\n' >"$repo/.claude/worktrees/issue-$issue/wp-beta/outside.txt"
git -C "$repo/.claude/worktrees/issue-$issue/wp-beta" add outside.txt
git -C "$repo/.claude/worktrees/issue-$issue/wp-beta" commit -qm outside
before_refs="$(git -C "$repo" for-each-ref --format='%(refname) %(objectname)' refs/heads)"
run_from "$repo" bash "$packages_sh" rebuild "$issue" "$base" "issue/$issue-wp-beta"
expect_rc 7 'out-of-scope branch rebuild'
[[ "$(git -C "$repo" rev-parse "issue/$issue-integration")" == "$before_head" ]] || fail 'out-of-scope branch changed integration'
[[ "$(git -C "$repo" for-each-ref --format='%(refname) %(objectname)' refs/heads)" == "$before_refs" ]] \
  || fail 'out-of-scope branch changed refs'
rm -rf "$integration"
run_from "$repo" bash "$packages_sh" rebuild "$issue" "$base" "issue/$issue-wp-alpha"
expect_rc 0 'deleted integration worktree rebuild'

echo 'auto recovery checks passed'
