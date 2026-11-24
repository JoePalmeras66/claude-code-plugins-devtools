#!/usr/bin/env bash
# full_gate_command (scripts/config.sh): the optional parallel gate wins when
# configured, the serial CLAUDE_ISSUE_VERIFY_CMD is the fallback, both empty
# returns 1, and require_all_config never requires the parallel key.
# verify_task_parallel_enabled, verify_task_jobs, verify_task_fail_fast_enabled,
# verify_task_shared_evidence_enabled and verify_task_platform read optional settings.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
config_sh="$plugin_root/scripts/config.sh"
[[ -f "$config_sh" ]] || { echo "$config_sh must exist" >&2; exit 1; }

tmp="$(fixture_tmpdir claude-gate-config-test)"
trap 'rm -rf "$tmp" || true' EXIT

failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures + 1)); }

# run_gate <dir> [VAR=value...] : print "rc=<rc> out=<stdout>" of
# full_gate_command in a clean subshell started in <dir>.
run_gate() {
  local dir="$1"; shift
  (
    cd "$dir"
    unset CLAUDE_ISSUE_VERIFY_CMD CLAUDE_ISSUE_VERIFY_PARALLEL_CMD
    for assignment in "$@"; do export "$assignment"; done
    # shellcheck source=/dev/null
    . "$config_sh"
    out="$(full_gate_command)" && rc=0 || rc=$?
    printf 'rc=%s out=%s' "$rc" "$out"
  )
}

expect() {
  local label="$1" want="$2" got="$3"
  if [[ "$got" == "$want" ]]; then pass "$label"; else fail "$label (want '$want', got '$got')"; fi
}

# Hide the repository's own .claude/settings.json.
norepo="$tmp/norepo"
mkdir -p "$norepo"
export GIT_DIR=/nonexistent

expect 'parallel set -> parallel command' 'rc=0 out=par gate' \
  "$(run_gate "$norepo" 'CLAUDE_ISSUE_VERIFY_CMD=serial gate' 'CLAUDE_ISSUE_VERIFY_PARALLEL_CMD=par gate')"
expect 'parallel unset -> serial fallback' 'rc=0 out=serial gate' \
  "$(run_gate "$norepo" 'CLAUDE_ISSUE_VERIFY_CMD=serial gate')"
expect 'parallel empty -> serial fallback' 'rc=0 out=serial gate' \
  "$(run_gate "$norepo" 'CLAUDE_ISSUE_VERIFY_CMD=serial gate' 'CLAUDE_ISSUE_VERIFY_PARALLEL_CMD=')"
expect 'both empty -> rc 1' 'rc=1 out=' \
  "$(run_gate "$norepo" 'CLAUDE_ISSUE_VERIFY_CMD=' 'CLAUDE_ISSUE_VERIFY_PARALLEL_CMD=')"
expect 'both unset -> rc 1' 'rc=1 out=' "$(run_gate "$norepo")"

# require_all_config: the 7 required keys suffice, the parallel key stays optional.
required_rc="$(
  cd "$norepo"
  . "$config_sh"
  [[ "${#ISSUE_WORKFLOW_CONFIG_KEYS[@]}" -eq 7 ]] || { echo count; exit 0; }
  for key in "${ISSUE_WORKFLOW_CONFIG_KEYS[@]}"; do
    [[ "$key" != CLAUDE_ISSUE_VERIFY_PARALLEL_CMD ]] || { echo listed; exit 0; }
    export "$key=value"
  done
  unset CLAUDE_ISSUE_VERIFY_PARALLEL_CMD
  ( require_all_config ) 2>/dev/null && echo 0 || echo $?
)"
expect 'require_all_config requires only the 7 keys' '0' "$required_rc"

unset GIT_DIR

# Fixture repo whose .claude/settings.json holds the gate commands.
repo="$tmp/repo"
mkdir -p "$repo/.claude"
git -C "$repo" init -q
cat >"$repo/.claude/settings.json" <<'JSON'
{
  "env": {
    "CLAUDE_ISSUE_VERIFY_CMD": "bash serial.sh",
    "CLAUDE_ISSUE_VERIFY_PARALLEL_CMD": "bash parallel.sh -n auto"
  }
}
JSON
expect 'parallel only in settings.json -> read from the file' 'rc=0 out=bash parallel.sh -n auto' \
  "$(run_gate "$repo")"
expect 'environment wins over settings.json' 'rc=0 out=env par' \
  "$(run_gate "$repo" 'CLAUDE_ISSUE_VERIFY_PARALLEL_CMD=env par')"

serial_repo="$tmp/serial-repo"
mkdir -p "$serial_repo/.claude"
git -C "$serial_repo" init -q
cat >"$serial_repo/.claude/settings.json" <<'JSON'
{
  "env": {
    "CLAUDE_ISSUE_VERIFY_CMD": "bash serial.sh",
    "CLAUDE_ISSUE_VERIFY_PARALLEL_CMD": ""
  }
}
JSON
expect 'empty parallel in settings.json -> serial fallback' 'rc=0 out=bash serial.sh' \
  "$(run_gate "$serial_repo")"

# run_verify_task <dir> <helper> [VAR=value...] : print "rc=<rc> out=<stdout>"
# from a clean subshell started in <dir>.
run_verify_task() {
  local dir="$1" helper="$2"; shift 2
  (
    cd "$dir"
    unset CLAUDE_ISSUE_VERIFY_TASK_PARALLEL CLAUDE_ISSUE_VERIFY_TASK_JOBS CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE CLAUDE_ISSUE_VERIFY_TASK_PLATFORM
    for assignment in "$@"; do export "$assignment"; done
    # shellcheck source=/dev/null
    . "$config_sh"
    out="$("$helper")" && rc=0 || rc=$?
    printf 'rc=%s out=%s' "$rc" "$out"
  )
}

verify_repo="$tmp/verify-repo"
mkdir -p "$verify_repo/.claude"
git -C "$verify_repo" init -q
cat >"$verify_repo/.claude/settings.json" <<'JSON'
{"env": {}}
JSON

expect 'task parallel unset -> enabled' 'rc=0 out=' \
  "$(run_verify_task "$verify_repo" verify_task_parallel_enabled)"
expect 'task parallel empty -> enabled' 'rc=0 out=' \
  "$(run_verify_task "$verify_repo" verify_task_parallel_enabled 'CLAUDE_ISSUE_VERIFY_TASK_PARALLEL=')"
expect 'task parallel on -> enabled' 'rc=0 out=' \
  "$(run_verify_task "$verify_repo" verify_task_parallel_enabled 'CLAUDE_ISSUE_VERIFY_TASK_PARALLEL=on')"
expect 'task parallel off -> disabled' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_parallel_enabled 'CLAUDE_ISSUE_VERIFY_TASK_PARALLEL=off')"
expect 'task parallel yes -> disabled' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_parallel_enabled 'CLAUDE_ISSUE_VERIFY_TASK_PARALLEL=yes')"

expect 'task jobs unset -> default 4' 'rc=0 out=4' \
  "$(run_verify_task "$verify_repo" verify_task_jobs)"
expect 'task jobs empty -> default 4' 'rc=0 out=4' \
  "$(run_verify_task "$verify_repo" verify_task_jobs 'CLAUDE_ISSUE_VERIFY_TASK_JOBS=')"
expect 'task jobs 3 -> 3' 'rc=0 out=3' \
  "$(run_verify_task "$verify_repo" verify_task_jobs 'CLAUDE_ISSUE_VERIFY_TASK_JOBS=3')"
expect 'task jobs 1 -> serial' 'rc=0 out=1' \
  "$(run_verify_task "$verify_repo" verify_task_jobs 'CLAUDE_ISSUE_VERIFY_TASK_JOBS=1')"
expect 'task jobs 0 -> invalid' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_jobs 'CLAUDE_ISSUE_VERIFY_TASK_JOBS=0')"
expect 'task jobs -1 -> invalid' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_jobs 'CLAUDE_ISSUE_VERIFY_TASK_JOBS=-1')"
expect 'task jobs abc -> invalid' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_jobs 'CLAUDE_ISSUE_VERIFY_TASK_JOBS=abc')"

expect 'task fail-fast unset -> disabled' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_fail_fast_enabled)"
expect 'task fail-fast empty -> disabled' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_fail_fast_enabled 'CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=')"
expect 'task fail-fast off -> disabled' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_fail_fast_enabled 'CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=off')"
expect 'task fail-fast ON -> disabled' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_fail_fast_enabled 'CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=ON')"
expect 'task fail-fast yes -> disabled' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_fail_fast_enabled 'CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=yes')"
expect 'task fail-fast 1 -> disabled' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_fail_fast_enabled 'CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=1')"
expect 'task fail-fast on -> enabled' 'rc=0 out=' \
  "$(run_verify_task "$verify_repo" verify_task_fail_fast_enabled 'CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST=on')"

expect 'task shared evidence unset -> disabled' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_shared_evidence_enabled)"
expect 'task shared evidence empty -> disabled' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_shared_evidence_enabled 'CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE=')"
expect 'task shared evidence off -> disabled' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_shared_evidence_enabled 'CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE=off')"
expect 'task shared evidence ON -> disabled' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_shared_evidence_enabled 'CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE=ON')"
expect 'task shared evidence yes -> disabled' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_shared_evidence_enabled 'CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE=yes')"
expect 'task shared evidence on -> enabled' 'rc=0 out=' \
  "$(run_verify_task "$verify_repo" verify_task_shared_evidence_enabled 'CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE=on')"

expect 'task platform unset -> native' 'rc=0 out=native' \
  "$(run_verify_task "$verify_repo" verify_task_platform)"
expect 'task platform native -> native' 'rc=0 out=native' \
  "$(run_verify_task "$verify_repo" verify_task_platform 'CLAUDE_ISSUE_VERIFY_TASK_PLATFORM=native')"
expect 'task platform wsl -> wsl' 'rc=0 out=wsl' \
  "$(run_verify_task "$verify_repo" verify_task_platform 'CLAUDE_ISSUE_VERIFY_TASK_PLATFORM=wsl')"
expect 'task platform require-wsl -> require-wsl' 'rc=0 out=require-wsl' \
  "$(run_verify_task "$verify_repo" verify_task_platform 'CLAUDE_ISSUE_VERIFY_TASK_PLATFORM=require-wsl')"
expect 'task platform WSL -> native' 'rc=0 out=native' \
  "$(run_verify_task "$verify_repo" verify_task_platform 'CLAUDE_ISSUE_VERIFY_TASK_PLATFORM=WSL')"
expect 'task platform empty -> native' 'rc=0 out=native' \
  "$(run_verify_task "$verify_repo" verify_task_platform 'CLAUDE_ISSUE_VERIFY_TASK_PLATFORM=')"

fingerprint_without_platform="$(run_verify_task "$verify_repo" config_fingerprint)"
fingerprint_empty_platform="$(run_verify_task "$verify_repo" config_fingerprint 'CLAUDE_ISSUE_VERIFY_TASK_PLATFORM=')"
fingerprint_wsl_platform="$(run_verify_task "$verify_repo" config_fingerprint 'CLAUDE_ISSUE_VERIFY_TASK_PLATFORM=wsl')"
if [[ "$fingerprint_without_platform" =~ ^rc=0\ out=[0-9a-f]{40}$ && "$fingerprint_wsl_platform" =~ ^rc=0\ out=[0-9a-f]{40}$ ]]; then
  pass 'task platform fingerprints are valid hashes'
else
  fail 'task platform fingerprints are not valid hashes'
fi
expect 'task platform unset keeps fingerprint without key' "$fingerprint_without_platform" "$fingerprint_empty_platform"
if [[ "$fingerprint_wsl_platform" != "$fingerprint_without_platform" ]]; then
  pass 'task platform wsl changes config fingerprint'
else
  fail 'task platform wsl does not change config fingerprint'
fi
if awk '/^  local -a keys=\(/ { in_keys=1; next } in_keys && /^  \)/ { exit } in_keys && $1 == "CLAUDE_ISSUE_VERIFY_TASK_PLATFORM" { found=1 } END { exit found }' "$config_sh"; then
  pass 'task platform is absent from unconditional fingerprint keys'
else
  fail 'task platform is in unconditional fingerprint keys'
fi
if awk '/^  local -a keys=\(/ { in_keys=1; next } in_keys && /^  \)/ { exit } in_keys && $1 == "CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE" { found=1 } END { exit !found }' "$config_sh"; then
  pass 'task shared evidence is in config fingerprint settings keys'
else
  fail 'task shared evidence is missing from config fingerprint settings keys'
fi

cat >"$verify_repo/.claude/settings.json" <<'JSON'
{
  "env": {
    "CLAUDE_ISSUE_VERIFY_TASK_JOBS": "2",
    "CLAUDE_ISSUE_VERIFY_TASK_PARALLEL": "off",
    "CLAUDE_ISSUE_VERIFY_TASK_FAIL_FAST": "on"
  }
}
JSON
expect 'task jobs from settings.json -> 2' 'rc=0 out=2' \
  "$(run_verify_task "$verify_repo" verify_task_jobs)"
expect 'task parallel from settings.json -> disabled' 'rc=1 out=' \
  "$(run_verify_task "$verify_repo" verify_task_parallel_enabled)"
expect 'task fail-fast from settings.json -> enabled' 'rc=0 out=' \
  "$(run_verify_task "$verify_repo" verify_task_fail_fast_enabled)"

if [[ "$failures" -gt 0 ]]; then
  printf '%s test(s) failed\n' "$failures" >&2
  exit 1
fi
echo 'test-gate-config: all tests passed'
