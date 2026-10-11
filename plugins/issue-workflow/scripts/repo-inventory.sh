#!/usr/bin/env bash
# Mechanical repository inventory of the issue-workflow plugin (issue #121).
# Builds a paths-and-metadata inventory once per HEAD so the planner does not
# repeat the same repository survey on every run, and rebuilds it only when it
# is stale or malformed.
#
#   repo-inventory.sh ensure|check   run from the repository root
#
# File: <repo>/.claude/worktrees/workflow/inventory/inventory.md
#   INVENTORY_SCHEMA: 1 / HEAD: <sha> / FINGERPRINT: <sha1> / GENERATED: <utc>
#   / TRUNCATED: yes|no, then the sections Verification, Source roots, Test
#   roots, Instruction files, Build and config files, Plugin components, Path
#   index; the last line is INVENTORY_STATUS: COMPLETE.
#
# FINGERPRINT is `git hash-object` of schema, HEAD, every CLAUDE_ISSUE_* value
# the inventory uses, CLAUDE_ISSUE_INVENTORY_MAX_PATHS and
# `git status --porcelain --untracked-files=no`, so a new commit, a changed
# setting or a modified tracked file invalidates the inventory.
#
# check  : read-only. exit 0 {"valid":true,"inventory":"<path>","head":"<sha>"}
#          exit 3 {"valid":false,"reason":"missing|schema|stale_head|stale_fingerprint|malformed"}
# ensure : valid -> exit 0 {"inventory","state":"reused","reason":"fresh","head"}
#          without writing; otherwise builds into a temp file next to the target,
#          moves it in place and prints exit 0 {...,"state":"built","reason":"<check reason>",...}
# exit 5 : no HEAD commit ({"error":"no_head"})
# exit 64: usage, unconfigured project or an invalid CLAUDE_ISSUE_INVENTORY_MAX_PATHS
#
# Sources: only `git ls-tree -r -l --full-tree HEAD` (tracked paths and blob
# sizes). The script never reads a blob, issue.json or a plan, never lists
# untracked or ignored files and drops CLAUDE_ISSUE_IGNORE_DIRS,
# .claude/worktrees and secret-like paths (.env, .env.*, *.pem, *.key, *.p12,
# *.pfx, *id_rsa*, *secret*, *credential*, *token*, *.log; case-insensitive).
# It prints only the one JSON line.
set -euo pipefail

usage() {
  echo "usage: repo-inventory.sh ensure|check" >&2
  exit 64
}

[[ $# -eq 1 ]] || usage
mode="$1"
[[ "$mode" == ensure || "$mode" == check ]] || usage

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.sh
source "$script_dir/config.sh"
require_config CLAUDE_ISSUE_SOURCE_ROOTS CLAUDE_ISSUE_SOURCE_EXT CLAUDE_ISSUE_IGNORE_DIRS
load_settings_env CLAUDE_ISSUE_VERIFY_CMD CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX CLAUDE_ISSUE_INVENTORY_MAX_PATHS

max_paths="${CLAUDE_ISSUE_INVENTORY_MAX_PATHS:-1500}"
if [[ ! "$max_paths" =~ ^[1-9][0-9]*$ ]]; then
  echo "CLAUDE_ISSUE_INVENTORY_MAX_PATHS must be a positive integer" >&2
  exit 64
fi

toplevel="$(git rev-parse --show-toplevel | tr -d '\r')"
top="${toplevel//\\//}"
cd "$top"

head_sha="$( (git rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null | tr -d '\r') || true)"
if [[ ! "$head_sha" =~ ^[0-9a-f]{40,64}$ ]]; then
  echo '{"error":"no_head"}'
  exit 5
fi

inv_dir="$top/.claude/worktrees/workflow/inventory"
inventory="$inv_dir/inventory.md"

one_line() { printf '%s' "$1" | tr '\r\n\t' '   '; }

json_str() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '"%s"' "$s"
}

fingerprint() {
  {
    printf 'schema=1\n'
    printf 'head=%s\n' "$head_sha"
    printf 'CLAUDE_ISSUE_SOURCE_ROOTS=%s\n' "$(one_line "$CLAUDE_ISSUE_SOURCE_ROOTS")"
    printf 'CLAUDE_ISSUE_SOURCE_EXT=%s\n' "$(one_line "$CLAUDE_ISSUE_SOURCE_EXT")"
    printf 'CLAUDE_ISSUE_IGNORE_DIRS=%s\n' "$(one_line "$CLAUDE_ISSUE_IGNORE_DIRS")"
    printf 'CLAUDE_ISSUE_VERIFY_CMD=%s\n' "$(one_line "${CLAUDE_ISSUE_VERIFY_CMD:-}")"
    printf 'CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX=%s\n' "$(one_line "${CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX:-}")"
    printf 'CLAUDE_ISSUE_INVENTORY_MAX_PATHS=%s\n' "$max_paths"
    git status --porcelain --untracked-files=no | tr -d '\r'
  } | git hash-object --no-filters --stdin | tr -d '\r'
}

fp="$(fingerprint)"

# check_reason : prints "fresh" or the invalidity reason; never writes.
check_reason() {
  [[ -f "$inventory" ]] || { echo missing; return; }
  local first last file_head file_fp
  first="$(head -n 1 "$inventory" | tr -d '\r')"
  if [[ "$first" != "INVENTORY_SCHEMA: 1" ]]; then
    if [[ "$first" =~ ^INVENTORY_SCHEMA:\  ]]; then echo schema; else echo malformed; fi
    return
  fi
  last="$(tail -n 1 "$inventory" | tr -d '\r')"
  [[ "$last" == "INVENTORY_STATUS: COMPLETE" ]] || { echo malformed; return; }
  file_head="$( (grep -m 1 '^HEAD: ' "$inventory" | tr -d '\r') || true)"
  file_fp="$( (grep -m 1 '^FINGERPRINT: ' "$inventory" | tr -d '\r') || true)"
  file_head="${file_head#HEAD: }"
  file_fp="${file_fp#FINGERPRINT: }"
  if [[ ! "$file_head" =~ ^[0-9a-f]{40,64}$ || ! "$file_fp" =~ ^[0-9a-f]{40,64}$ ]]; then
    echo malformed
    return
  fi
  [[ "$file_head" == "$head_sha" ]] || { echo stale_head; return; }
  [[ "$file_fp" == "$fp" ]] || { echo stale_fingerprint; return; }
  echo fresh
}

# build_body : prints the TRUNCATED line and every section, from ls-tree only.
build_body() {
  git -c core.quotepath=off ls-tree -r -l -z --full-tree HEAD |
    awk -v roots="$(one_line "$CLAUDE_ISSUE_SOURCE_ROOTS")" \
      -v exts="$(one_line "$CLAUDE_ISSUE_SOURCE_EXT")" \
      -v ignores="$(one_line "$CLAUDE_ISSUE_IGNORE_DIRS")" \
      -v verify="$(one_line "${CLAUDE_ISSUE_VERIFY_CMD:-}")" \
      -v focused="$(one_line "${CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX:-}")" \
      -v max="$max_paths" '
function under(p, d) { return d == "." || p == d || index(p, d "/") == 1 }
function strip(d) { sub(/^\.\//, "", d); sub(/\/+$/, "", d); return d == "" ? "." : d }
function ignored(p,   i) {
  if (index(p, ".claude/worktrees/") == 1) return 1
  for (i = 1; i <= nign; i++)
    if (ign[i] != "." && (index(p, ign[i] "/") == 1 || index("/" p, "/" ign[i] "/") > 0)) return 1
  return 0
}
function secret(p,   l, b) {
  l = tolower(p); b = l; sub(/.*\//, "", b)
  if (b == ".env" || b ~ /^\.env\./) return 1
  if (b ~ /\.(pem|key|p12|pfx|log)$/) return 1
  if (l ~ /id_rsa|secret|credential|token/) return 1
  return 0
}
function buildcfg(p,   b) {
  if (p ~ /^\.github\/workflows\/[^\/]+$/) return 1
  if (index(p, "/") > 0) return 0
  b = p
  return b ~ /\.(json|toml|ini|yml|yaml)$/ || b == "Makefile" || b ~ /\.gradle/ || b == "pom.xml" || b == "go.mod"
}
function plugincomp(p) {
  return p ~ /\/skills\/[^\/]+\/SKILL\.md$/ || p ~ /\/agents\/[^\/]+\.md$/ || p ~ /\/roles\/[^\/]+\.md$/ || p ~ /\/scripts\// || p ~ /\/hooks\/[^\/]+$/
}
function orunset(v) { return v == "" ? "(unset)" : v }
BEGIN {
  RS = "\0"
  nroot = split(roots, root, /[ ]+/); nr = 0
  for (i = 1; i <= nroot; i++) if (root[i] != "") rt[++nr] = strip(root[i])
  next_ext = split(exts, ex, /[ ]+/)
  for (i = 1; i <= next_ext; i++) if (ex[i] != "") { e = ex[i]; sub(/^\./, "", e); extok[tolower(e)] = 1 }
  n = split(ignores, ig, /[ ]+/); nign = 0
  for (i = 1; i <= n; i++) if (ig[i] != "") ign[++nign] = strip(ig[i])
}
{
  tab = index($0, "\t"); if (tab == 0) next
  split(substr($0, 1, tab - 1), meta, /[ ]+/)
  if (meta[2] != "blob") next
  size = meta[4]; p = substr($0, tab + 1)
  if (p ~ /[\n\r]/ || ignored(p) || secret(p)) next
  b = p; sub(/.*\//, "", b)
  for (i = 1; i <= nr; i++) if (under(p, rt[i])) rootcount[i]++
  nseg = split(p, seg, "/"); d = ""
  for (i = 1; i < nseg; i++) {
    d = d == "" ? seg[i] : d "/" seg[i]
    if (seg[i] == "test" || seg[i] == "tests" || seg[i] == "__tests__" || seg[i] == "spec") {
      if (!(d in tcount)) torder[++nt] = d
      tcount[d]++
      break
    }
  }
  if (b == "CLAUDE.md" || b == "AGENTS.md") instr[++ni] = p
  if (buildcfg(p)) cfg[++nc] = p
  if (plugincomp(p)) comp[++nk] = p
  e = b; if (sub(/.*\./, "", e) && index(b, ".") > 0 && extok[tolower(e)]) {
    for (i = 1; i <= nr; i++) if (under(p, rt[i])) { total++; if (total <= max + 0) idx[total] = "- " p " (" size " B)"; break }
  }
}
END {
  print "TRUNCATED: " (total > max + 0 ? "yes" : "no")
  print ""
  print "## Verification"
  print ""
  print "- Verify command: " orunset(verify)
  print "- Focused test syntax: " orunset(focused)
  print "- Source roots: " orunset(roots)
  print "- Extensions: " orunset(exts)
  print "- Ignore dirs: " orunset(ignores)
  print ""
  print "## Source roots"
  print ""
  for (i = 1; i <= nr; i++) print "- " rt[i] " (" (rootcount[i] + 0) " files)"
  print ""
  print "## Test roots"
  print ""
  for (i = 1; i <= nt; i++) print "- " torder[i] " (" tcount[torder[i]] " files)"
  print ""
  print "## Instruction files"
  print ""
  for (i = 1; i <= ni; i++) print "- " instr[i]
  print ""
  print "## Build and config files"
  print ""
  for (i = 1; i <= nc; i++) print "- " cfg[i]
  print ""
  print "## Plugin components"
  print ""
  for (i = 1; i <= nk; i++) print "- " comp[i]
  print ""
  print "## Path index"
  print ""
  shown = total > max + 0 ? max + 0 : total
  for (i = 1; i <= shown; i++) print idx[i]
  if (total > max + 0) print "- ... " (total - max) " more paths omitted (CLAUDE_ISSUE_INVENTORY_MAX_PATHS=" max ")"
  print ""
}'
}

reason="$(check_reason)"

if [[ "$mode" == check ]]; then
  if [[ "$reason" == fresh ]]; then
    printf '{"valid":true,"inventory":%s,"head":"%s"}\n' "$(json_str "$inventory")" "$head_sha"
    exit 0
  fi
  printf '{"valid":false,"reason":"%s"}\n' "$reason"
  exit 3
fi

if [[ "$reason" == fresh ]]; then
  printf '{"inventory":%s,"state":"reused","reason":"fresh","head":"%s"}\n' "$(json_str "$inventory")" "$head_sha"
  exit 0
fi

mkdir -p "$inv_dir"
tmp="$(mktemp "$inv_dir/inventory.XXXXXX.md")"
cleanup() { rm -f "$tmp" 2>/dev/null || true; }
trap cleanup EXIT
{
  printf 'INVENTORY_SCHEMA: 1\n'
  printf 'HEAD: %s\n' "$head_sha"
  printf 'FINGERPRINT: %s\n' "$fp"
  printf 'GENERATED: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  build_body
  printf 'INVENTORY_STATUS: COMPLETE\n'
} >"$tmp"
mv -f "$tmp" "$inventory"
printf '{"inventory":%s,"state":"built","reason":"%s","head":"%s"}\n' "$(json_str "$inventory")" "$reason" "$head_sha"
exit 0
