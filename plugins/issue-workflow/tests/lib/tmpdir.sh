# Temporary fixtures must never use a path inside the repository; the base is
# $TMPDIR, else $TEMP, else /tmp.
# Usage: source this file from the tests/lib directory.

fixture_tmpdir() {
  local base

  if (( $# != 1 )) || [[ -z $1 || $1 == */* ]]; then
    printf 'fixture_tmpdir: prefix must be nonempty and contain no slash\n' >&2
    return 1
  fi

  base="${TMPDIR:-${TEMP:-/tmp}}"
  # Git Bash exports TEMP in Windows form (C:\...); mktemp needs a POSIX path.
  if [[ $base == *\\* || $base == [A-Za-z]:* ]] && command -v cygpath >/dev/null 2>&1; then
    base="$(cygpath -u "$base")"
  fi
  while [[ $base == */ && $base != / ]]; do
    base="${base%/}"
  done

  mktemp -d "$base/$1.XXXXXX"
}
