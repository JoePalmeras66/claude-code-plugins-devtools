#!/usr/bin/env bash
# Prints an API digest of source files so that an agent can inventory a package
# without reading whole files: per file a header `== <path> (<n> lines)`, then
# declaration-level lines numbered as `<line>: <text>`.
#
#   outline.sh <path>...
#
# Which files count as source comes from the project's CLAUDE_ISSUE_SOURCE_EXT
# (space-separated extensions written by /issue-workflow:setup); files with
# other extensions print only the header. For `java` files a brace-aware
# state machine prints type declarations with their annotations, fields,
# constructor and method signatures including continuation lines and nested
# types, and omits bodies, lambdas, initializers, imports, comments and bare
# marker annotations. For every other extension a declaration-keyword filter
# prints lines that start a class, interface, type, function, method, struct,
# enum, trait, module or exported/public member (bodies are not tracked).
#
# A directory is walked recursively. Output stops after OUTLINE_MAX_LINES
# (default 400) with a trailer; call it per package rather than per module.
# Paths print relative to CLAUDE_PROJECT_DIR (or the current directory).
# Exit code: 0; 64 on usage errors or missing configuration; 2 when a path is
# missing.
set -u

# shellcheck source=config.sh
source "$(dirname "${BASH_SOURCE[0]}")/config.sh"
require_config CLAUDE_ISSUE_SOURCE_EXT

[[ $# -ge 1 ]] || { echo "usage: outline.sh <path>..." >&2; exit 64; }
max_lines="${OUTLINE_MAX_LINES:-400}"
[[ "$max_lines" =~ ^[1-9][0-9]*$ ]] || { echo "OUTLINE_MAX_LINES must be a positive integer, got '$max_lines'" >&2; exit 64; }
for path in "$@"; do
  [[ -e "$path" ]] || { echo "outline.sh: no such path: $path" >&2; exit 2; }
done
root="$(cd "${CLAUDE_PROJECT_DIR:-$PWD}" && pwd)"
read -r -a source_exts <<< "$CLAUDE_ISSUE_SOURCE_EXT"

# Declaration-level filter for Java. A `{` opens a type body when the statement
# that contains it named a type (`pending`); lines are printed only while the
# innermost open brace is a type body. Literals, text blocks and comments are
# stripped before braces are counted. Only POSIX awk features are used so that
# gawk (Git Bash) and mawk (Ubuntu) behave the same.
java_awk=$(cat <<'AWK'
function strip(s,    n, seg, i, code) {
  n = split(s, seg, /"""/); code = ""
  for (i = 1; i <= n; i++) { if (!intb) code = code seg[i]; if (i < n) intb = !intb }
  gsub(/"([^"\\]|\\.)*"/, "\"\"", code)
  gsub(/'([^'\\]|\\.)*'/, "''", code)
  sub(/\/\/.*/, "", code)
  gsub(/\/\*([^*]|\*+[^*\/])*\*+\//, "", code)
  if (incomment) { if (sub(/.*\*\//, "", code)) incomment = 0; else code = "" }
  if (code ~ /\/\*/) { sub(/\/\*.*/, "", code); incomment = 1 }
  return code
}
FNR == 1 { depth = 0; pending = 0; intb = 0; incomment = 0 }
{
  sub(/\r$/, ""); raw = $0
  wastb = intb; wascomment = incomment
  code = strip(raw)
  t = raw; sub(/^[ \t]+/, "", t)
  attype = (depth == 0 || istype[depth])
  if (attype && !wastb && !wascomment && t != "" && t !~ /^}/ && t !~ /^(package|import) / \
      && t !~ /^(\/\*|\*|\/\/)/ && !(depth > 0 && t ~ /^@[A-Za-z0-9_.]+$/))
    printf "%d: %s\n", FNR, raw
  if (attype && code ~ /(^|[^A-Za-z0-9_])(class|interface|enum|record|@interface)[ \t]+[A-Za-z_]/) pending = 1
  n = length(code)
  for (i = 1; i <= n; i++) {
    c = substr(code, i, 1)
    if (c == "{") { depth++; istype[depth] = pending; pending = 0 }
    else if (c == "}") { if (depth > 0) depth-- }
    else if (c == ";" && (depth == 0 || istype[depth]) ) pending = 0
  }
}
AWK
)

# Declaration-keyword filter for every other language: a line whose first
# token (after optional export/visibility/modifier words) is a type, function
# or method keyword at any indentation, a decorator, or an unindented
# variable/constant declaration (indented ones are locals, not API).
generic_awk=$(cat <<'AWK'
{
  sub(/\r$/, ""); raw = $0
  t = raw; sub(/^[ \t]+/, "", t)
  if (t == "" || t ~ /^(\/\/|#|\/\*|\*|--|\/\/\/)/) next
  if (t ~ /^(export[ \t]+)?(default[ \t]+)?(declare[ \t]+)?(pub(\([a-z]+\))?[ \t]+)?(public|private|protected|internal|static|abstract|final|sealed|open|override|async|unsafe|extern|partial|readonly|virtual|data|inline|const|suspend)?[ \t]*(class|interface|type|enum|struct|trait|impl|mod|module|namespace|record|object|fun|func|function|def|fn|protocol|extension|actor|delegate|event|typedef|union)[ \t<(:]/) {
    printf "%d: %s\n", FNR, raw; next
  }
  if (raw ~ /^(export[ \t]+)?(const|let|var|val|lateinit[ \t]+var|static[ \t]+(const|let|var))[ \t]+[A-Za-z_$][A-Za-z0-9_$]*[ \t]*[:=(<]/) { printf "%d: %s\n", FNR, raw; next }
  if (t ~ /^@[A-Za-z_][A-Za-z0-9_.]*/) { printf "%d: %s\n", FNR, raw; next }
  if (t ~ /^(public|private|protected|internal|static|abstract|final|override|async)[ \t]+[A-Za-z_<][A-Za-z0-9_<>,.\[\] ?]*[ \t]+[A-Za-z_][A-Za-z0-9_]*[ \t]*\(/) { printf "%d: %s\n", FNR, raw; next }
}
AWK
)

relative() { # <file> -> project-relative path with forward slashes
  local abs
  abs="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
  printf '%s\n' "${abs#"$root"/}"
}

is_source() { # <file>
  local ext
  for ext in "${source_exts[@]}"; do
    [[ "$1" == *."$ext" ]] && return 0
  done
  return 1
}

outline_file() { # <file>
  printf '== %s (%s lines)\n' "$(relative "$1")" "$(wc -l < "$1" | tr -d ' ')"
  is_source "$1" || return 0
  if [[ "$1" == *.java ]]; then
    awk "$java_awk" "$1"
  else
    awk "$generic_awk" "$1"
  fi
}

produce() {
  local path file
  shopt -s globstar nullglob
  for path in "$@"; do
    if [[ -d "$path" ]]; then
      for file in $(printf '%s\n' "${path%/}"/**/* | LC_ALL=C sort); do
        [[ -f "$file" ]] && is_source "$file" && outline_file "$file"
      done
    else
      outline_file "$path"
    fi
  done
}

# The consumer keeps reading after the cap instead of exiting, so the producer
# never writes into a closed pipe: on runners that ignore SIGPIPE that would
# surface as `printf: write error: Broken pipe` noise on stderr.
produce "$@" | awk -v max="$max_lines" '
  NR <= max { print; next }
  NR == max + 1 { printf "... capped at %d lines; call outline.sh with fewer paths or grep -n the file\n", max }'
exit 0
