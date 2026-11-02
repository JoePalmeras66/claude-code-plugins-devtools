#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"

tmp="$(fixture_tmpdir claude-plugin-version-bump-test)"
trap 'rm -rf "$tmp"' EXIT

version_bump_check() {
  local repo="$1" top settings base_branch="${CLAUDE_ISSUE_BASE_BRANCH:-}"
  local candidate base_ref="" merge_base changed old_json old_version new_version
  local old_major old_minor old_patch new_major new_minor new_patch

  top="$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null)" || {
    echo 'skip: no reachable base'
    return 3
  }
  settings="$top/.claude/settings.json"
  if [[ -z "$base_branch" && -r "$settings" ]]; then
    base_branch="$(jq -r '.env.CLAUDE_ISSUE_BASE_BRANCH // empty' "$settings" 2>/dev/null)" || base_branch=""
  fi

  if [[ -n "$base_branch" ]]; then
    candidate="origin/$base_branch"
    if git -C "$repo" rev-parse --verify --quiet "$candidate^{commit}" >/dev/null 2>&1; then
      base_ref="$candidate"
    fi
  fi
  if [[ -z "$base_ref" ]]; then
    candidate="$(git -C "$repo" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)" || candidate=""
    if [[ -n "$candidate" ]] && git -C "$repo" rev-parse --verify --quiet "$candidate^{commit}" >/dev/null 2>&1; then
      base_ref="$candidate"
    fi
  fi
  if [[ -z "$base_ref" ]] && git -C "$repo" rev-parse --verify --quiet 'origin/master^{commit}' >/dev/null 2>&1; then
    base_ref=origin/master
  fi
  if [[ -z "$base_ref" ]]; then
    echo 'skip: no reachable base'
    return 3
  fi
  merge_base="$(git -C "$repo" merge-base HEAD "$base_ref" 2>/dev/null)" || {
    echo 'skip: no reachable base'
    return 3
  }

  changed="$(git -C "$repo" diff --name-only "$merge_base" -- plugins/issue-workflow/ ':(exclude)plugins/issue-workflow/tests/')"
  if [[ -z "$changed" ]]; then
    echo "skip: no change under plugins/issue-workflow/ since $merge_base"
    return 3
  fi

  if ! git -C "$repo" cat-file -e "$merge_base:plugins/issue-workflow/.claude-plugin/plugin.json" 2>/dev/null; then
    echo 'pass: new plugin'
    return 0
  fi
  old_json="$(git -C "$repo" show "$merge_base:plugins/issue-workflow/.claude-plugin/plugin.json" 2>/dev/null)" || old_json=""
  old_version="$(jq -r '.version' <<<"$old_json" 2>/dev/null)" || old_version=""
  new_version="$(jq -r '.version' "$top/plugins/issue-workflow/.claude-plugin/plugin.json" 2>/dev/null)" || new_version=""
  if [[ ! "$old_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$new_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo 'fail: malformed version'
    return 1
  fi

  IFS=. read -r old_major old_minor old_patch <<<"$old_version"
  IFS=. read -r new_major new_minor new_patch <<<"$new_version"
  if (( 10#$new_major == 10#$old_major && 10#$new_minor == 10#$old_minor && 10#$new_patch == 10#$old_patch )); then
    echo "fail: plugins/issue-workflow/ changed without version bump ($new_version)"
    return 1
  fi
  if (( 10#$new_major < 10#$old_major ||
        (10#$new_major == 10#$old_major && 10#$new_minor < 10#$old_minor) ||
        (10#$new_major == 10#$old_major && 10#$new_minor == 10#$old_minor && 10#$new_patch < 10#$old_patch) )); then
    echo "fail: version $new_version is not greater than $old_version"
    return 1
  fi
  echo "pass: $old_version -> $new_version"
  return 0
}

make_repo() {
  local name="$1" version="${2:-0.10.1}" r="$tmp/$1" base
  mkdir -p "$r/plugins/issue-workflow/.claude-plugin" "$r/plugins/issue-workflow/scripts"
  git -C "$r" init -q
  git -C "$r" config user.name 'Fixture User'
  git -C "$r" config user.email 'fixture@example.invalid'
  git -C "$r" config commit.gpgsign false
  git -C "$r" config core.autocrlf false
  printf '{"version":"%s"}\n' "$version" >"$r/plugins/issue-workflow/.claude-plugin/plugin.json"
  printf 'original\n' >"$r/plugins/issue-workflow/scripts/a.sh"
  git -C "$r" add plugins/issue-workflow/.claude-plugin/plugin.json plugins/issue-workflow/scripts/a.sh
  git -C "$r" commit -qm base
  base="$(git -C "$r" rev-parse HEAD)"
  if [[ "$name" != i ]]; then
    git -C "$r" update-ref refs/remotes/origin/master "$base"
  fi
  git -C "$r" switch -q -c "case-$name" "$base"
  printf '%s\n' "$r"
}

expect_case() {
  local name="$1" r="$2" expected_rc="$3" expected_line="$4" out rc
  out="$(version_bump_check "$r")" && rc=0 || rc=$?
  if [[ "$rc" -ne "$expected_rc" || "$out" != "$expected_line" ]]; then
    echo "$name: expected rc $expected_rc and '$expected_line'; got rc $rc and '$out'" >&2
    exit 1
  fi
}

r="$(make_repo a)"
printf 'changed\n' >"$r/plugins/issue-workflow/scripts/a.sh"
expect_case a "$r" 1 'fail: plugins/issue-workflow/ changed without version bump (0.10.1)'

r="$(make_repo b)"
printf 'changed\n' >"$r/plugins/issue-workflow/scripts/a.sh"
printf '{"version":"0.10.0"}\n' >"$r/plugins/issue-workflow/.claude-plugin/plugin.json"
expect_case b "$r" 1 'fail: version 0.10.0 is not greater than 0.10.1'

r="$(make_repo c)"
printf 'changed\n' >"$r/plugins/issue-workflow/scripts/a.sh"
printf '{"version":"0.9.9"}\n' >"$r/plugins/issue-workflow/.claude-plugin/plugin.json"
expect_case c "$r" 1 'fail: version 0.9.9 is not greater than 0.10.1'

r="$(make_repo d)"
printf 'changed\n' >"$r/plugins/issue-workflow/scripts/a.sh"
printf '{"version":"0.10.2"}\n' >"$r/plugins/issue-workflow/.claude-plugin/plugin.json"
expect_case d "$r" 0 'pass: 0.10.1 -> 0.10.2'

r="$(make_repo e 0.9.9)"
printf 'changed\n' >"$r/plugins/issue-workflow/scripts/a.sh"
printf '{"version":"0.10.0"}\n' >"$r/plugins/issue-workflow/.claude-plugin/plugin.json"
expect_case e "$r" 0 'pass: 0.9.9 -> 0.10.0'

r="$(make_repo f)"
base="$(git -C "$r" rev-parse HEAD)"
expect_case f "$r" 3 "skip: no change under plugins/issue-workflow/ since $base"

r="$(make_repo g)"
mkdir -p "$r/plugins/issue-workflow/tests"
printf 'changed\n' >"$r/plugins/issue-workflow/tests/x.sh"
git -C "$r" add plugins/issue-workflow/tests/x.sh
git -C "$r" commit -qm tests-only
base="$(git -C "$r" rev-parse origin/master)"
expect_case g "$r" 3 "skip: no change under plugins/issue-workflow/ since $base"

r="$(make_repo h)"
printf 'changed\n' >"$r/outside.txt"
git -C "$r" add outside.txt
git -C "$r" commit -qm outside-only
base="$(git -C "$r" rev-parse origin/master)"
expect_case h "$r" 3 "skip: no change under plugins/issue-workflow/ since $base"

r="$(make_repo i)"
expect_case i "$r" 3 'skip: no reachable base'

live_repo="$(git -C "$plugin_root" rev-parse --show-toplevel)"
live_out="$(version_bump_check "$live_repo")" && live_rc=0 || live_rc=$?
if [[ "$live_rc" -eq 1 ]]; then
  printf '%s\n' "$live_out" >&2
  exit 1
fi
printf '%s\n' "$live_out"
exit 0
