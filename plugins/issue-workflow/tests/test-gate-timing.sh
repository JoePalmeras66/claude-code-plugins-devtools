#!/usr/bin/env bash
# Tests of tests/timing/gate-timing.sh (issue #117): the serial-vs-parallel
# gate timer. Only fake gate commands (`true`, `sleep 0`, `exit 3`) are timed;
# the real verification gate never runs. Every case runs in a temporary
# directory outside any git repository, so no .claude/settings.json fallback
# applies. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-gate-timing.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
timer="$plugin_root/tests/timing/gate-timing.sh"
[[ -x "$timer" ]] || { echo "$timer must exist and be executable" >&2; exit 1; }

tmp="$(fixture_tmpdir claude-gate-timing-test)"
trap 'rm -rf "$tmp" || true' EXIT
mkdir -p "$tmp/work" "$tmp/tmp"
export TMPDIR="$tmp/tmp"
# Keep git from finding a repository above the fixture directory.
export GIT_CEILING_DIRECTORIES="$tmp"

failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
pass() { echo "ok: $*"; }

# run_timer <args...> : sets out, rc.
run_timer() {
  rc=0
  out="$(cd "$tmp/work" && bash "$timer" "$@" 2>"$tmp/stderr")" || rc=$?
  out="${out//$'\r'/}"
}

json_re='^\{"platform":"[^"]+","serial":\{"ms":([0-9]+),"exit":([0-9]+)\},"parallel":\{"ms":([0-9]+),"exit":([0-9]+)\}\}$'

# expect <case> <rc> <serial exit> <parallel exit>
expect() {
  local name="$1" want_rc="$2" want_s="$3" want_p="$4"
  if [[ "$rc" -ne "$want_rc" ]]; then
    fail "$name: exit $rc, want $want_rc"
    return 0
  fi
  if [[ ! "$out" =~ $json_re ]]; then
    fail "$name: output is not one JSON line of the expected shape: $out"
    return 0
  fi
  if [[ "${BASH_REMATCH[2]}" != "$want_s" || "${BASH_REMATCH[4]}" != "$want_p" ]]; then
    fail "$name: exits serial=${BASH_REMATCH[2]} parallel=${BASH_REMATCH[4]}, want $want_s/$want_p"
    return 0
  fi
  pass "$name"
}

# 1. Both gates pass -> exit 0.
run_timer --serial-cmd true --parallel-cmd 'sleep 0'
expect "both pass" 0 0 0

# 2. Parallel gate fails -> exit 1, its exit code recorded.
run_timer --serial-cmd true --parallel-cmd 'exit 3'
expect "parallel fails" 1 0 3

# 3. Serial gate fails -> exit 1, the parallel gate still runs.
run_timer --serial-cmd 'exit 3' --parallel-cmd true
expect "serial fails" 1 3 0

# 4. Each gate gets its own TMPDIR inside the timer's private directory.
run_timer --serial-cmd 'case "$TMPDIR" in */gate-timing.*/tmp-serial) ;; *) exit 5 ;; esac' \
  --parallel-cmd 'case "$TMPDIR" in */gate-timing.*/tmp-parallel) ;; *) exit 5 ;; esac'
expect "own TMPDIR per gate" 0 0 0

# 5. Gate output goes to the log, not to stdout.
run_timer --serial-cmd 'echo noisy-serial' --parallel-cmd 'echo noisy-parallel >&2'
expect "output only in logs" 0 0 0
if [[ "$out" == *noisy* ]] || grep -q noisy "$tmp/stderr"; then
  fail "gate output leaked to the timer's stdout or stderr"
fi

# 6. A missing parallel command exits 64.
run_timer --serial-cmd true
if [[ "$rc" -eq 64 && -z "$out" ]]; then pass "missing parallel command"; else fail "missing parallel command: exit $rc, out '$out'"; fi

# 7. A missing serial command exits 64.
run_timer --parallel-cmd true
if [[ "$rc" -eq 64 ]]; then pass "missing serial command"; else fail "missing serial command: exit $rc"; fi

# 8. Usage errors exit 64.
run_timer --bogus
if [[ "$rc" -eq 64 ]]; then pass "unknown option"; else fail "unknown option: exit $rc"; fi
run_timer --serial-cmd
if [[ "$rc" -eq 64 ]]; then pass "option without value"; else fail "option without value: exit $rc"; fi

# 9. --json writes the same line to the file.
run_timer --serial-cmd true --parallel-cmd 'sleep 0' --json "$tmp/out.json"
expect "--json stdout" 0 0 0
if [[ -f "$tmp/out.json" ]] && [[ "$(tr -d '\r' <"$tmp/out.json")" == "$out" ]]; then
  pass "--json writes the file"
else
  fail "--json did not write the JSON line to the file"
fi

# 10. Commands default to the configured settings keys.
rc=0
out="$(cd "$tmp/work" && CLAUDE_ISSUE_VERIFY_CMD=true CLAUDE_ISSUE_VERIFY_PARALLEL_CMD='exit 3' bash "$timer" 2>"$tmp/stderr")" || rc=$?
out="${out//$'\r'/}"
expect "defaults from settings keys" 1 0 3

# 11. Defaults come from .claude/settings.json through load_settings_env.
repo="$tmp/repo"
mkdir -p "$repo/.claude"
git -C "$repo" init -q
cat >"$repo/.claude/settings.json" <<'JSON'
{
  "env": {
    "CLAUDE_ISSUE_VERIFY_CMD": "sleep 0",
    "CLAUDE_ISSUE_VERIFY_PARALLEL_CMD": "exit 3"
  }
}
JSON
rc=0
out="$(cd "$repo" && bash "$timer" 2>"$tmp/stderr")" || rc=$?
out="${out//$'\r'/}"
expect "defaults from settings.json" 1 0 3

if [[ "$failures" -gt 0 ]]; then
  echo "$failures failure(s)" >&2
  exit 1
fi
echo "all gate-timing tests passed"
