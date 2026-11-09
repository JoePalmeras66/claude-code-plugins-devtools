#!/usr/bin/env bash
set -euo pipefail

checkout=$(git -C "$PWD" rev-parse --show-toplevel)
target=README.md
if [[ ! -f $checkout/$target ]]; then
  mapfile -t tracked < <(git -C "$checkout" ls-files)
  [[ ${#tracked[@]} -gt 0 ]] || exit 1
  target=${tracked[0]}
fi

printf 'linux pilot mutation fixture\n' >> "$checkout/$target"
printf 'ok 1\n'
