#!/usr/bin/env bash
# Fixture for tests/test-spawn-profile.sh: a fixed, known set of process starts.
# Wrapped calls: jq 3x (2 direct, 1 in hot_helper), git 1x, sed 1x, grep 1x;
# the fake bin/herdr once by absolute path (a bash start of class herdr).
# Uses builtins everywhere else so the counts stay exact.
set -euo pipefail

here=${BASH_SOURCE[0]%/*}
missing=no

hot_helper() {
  jq -n --arg k "$1" '$k | length' >/dev/null
}

two=$(jq -n '1 + 1')
x=$(printf '{"x":2}' | jq -r '.x')
git --version >/dev/null
abc=$(printf 'abc\n' | sed 's/b/B/')
"$here/bin/herdr" ping >/dev/null
hot_helper 'ghp_FAKEFAKEFAKEFAKEFAKEFAKE0000'
# A failing wrapped call in a condition must not trip set -e.
if ! grep -q x /dev/null; then
  missing=yes
fi
printf 'values %s %s %s %s\n' "$two" "$x" "$abc" "$missing"
echo 'fixture checks passed'
