#!/usr/bin/env bash
# Core gate vs. parallel full gate wall clock (issue #388).
#
# Usage:
#   core-gate-timing.sh [--manifest FILE] [--full-cmd CMD] [--jobs N] [--json OUT]
#
# One measurement run on the current HEAD, from the repository top level:
#   1. core gate: `core-gate.sh tasks` turns the manifest into a verifier task
#      table, `verify-tasks.sh run` executes it, `core-gate.sh evaluate` writes
#      core-gate.md (exit 0 PASS, 1 FAIL, 7 BLOCKED);
#   2. full gate: `bash -c CMD` (default CLAUDE_ISSUE_VERIFY_PARALLEL_CMD from
#      the environment or .claude/settings.json through load_settings_env).
# Each variant gets its own TMPDIR inside a private work directory, which is
# kept and reported on stderr. Prints one JSON line
#   {"platform":"<uname -s>","head":"<sha>",
#    "core":{"ms":N,"exit":N,"nodes":N,"skipped":N},
#    "full":{"ms":N,"exit":N,"files":N,"failed":N}}
# (on one line). `nodes` counts the core evidence records, `skipped` the ones
# with `SKIP: yes`; `files` and `failed` come from the
# `parallel-gate: files=<n> ... failed=<f>` summary line (-1 when absent).
# `--json OUT` also writes the line to OUT.
#
# Defaults: --manifest is tests/inventory/core-gate.json of this plugin
# (repository-relative, the pilot manifest), --jobs is the verifier default.
#
# Runs the complete gate, so it is run by the user in the main session, never
# by a workflow role (precedent: timing/full-gate.md). The numbers belong to
# timing/core-gate.md and are checked by core-gate-check.sh.
#
# Exit codes: 0 both variants passed, 1 either failed or was blocked, 64 usage
# error, missing tool or missing command.
#
# This file lives outside the tests/test-*.sh glob on purpose: it is tooling,
# not a suite member, and is not run by CI.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

usage() {
  printf 'usage: %s [--manifest FILE] [--full-cmd CMD] [--jobs N] [--json OUT]\n' "$(basename "$0")" >&2
  exit 64
}
die() { printf 'core-gate-timing: %s\n' "$*" >&2; exit 64; }

manifest=""
full_cmd=""
jobs=""
json_out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --manifest) [[ $# -ge 2 && -n $2 ]] || usage; manifest="$2"; shift 2 ;;
    --full-cmd) [[ $# -ge 2 && -n $2 ]] || usage; full_cmd="$2"; shift 2 ;;
    --jobs) [[ $# -ge 2 && $2 =~ ^[1-9][0-9]*$ ]] || usage; jobs="$2"; shift 2 ;;
    --json) [[ $# -ge 2 && -n $2 ]] || usage; json_out="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
done

command -v jq >/dev/null 2>&1 || die "jq is required"
top="$(git -C "$plugin_root" rev-parse --show-toplevel 2>/dev/null | tr -d '\r')" || die "not inside a git repository"
[[ -n $top ]] || die "not inside a git repository"
if [[ -n $json_out && $json_out != /* && ! $json_out =~ ^[A-Za-z]: ]]; then
  json_out="$PWD/$json_out"
fi
cd -- "$top"

[[ -n $manifest ]] || manifest="plugins/issue-workflow/tests/inventory/core-gate.json"
[[ -f $manifest ]] || die "manifest not found: $manifest"

# shellcheck source=../../scripts/config.sh
. "$plugin_root/scripts/config.sh"
if [[ -z $full_cmd ]]; then
  load_settings_env CLAUDE_ISSUE_VERIFY_PARALLEL_CMD || true
  full_cmd="${CLAUDE_ISSUE_VERIFY_PARALLEL_CMD:-}"
fi
[[ -n $full_cmd ]] || die "no full gate command: pass --full-cmd or set CLAUDE_ISSUE_VERIFY_PARALLEL_CMD"

bash "$plugin_root/scripts/core-gate.sh" validate --manifest "$manifest" >/dev/null \
  || die "invalid manifest: $manifest"

base="${TMPDIR:-${TEMP:-/tmp}}"
if [[ $base == *\\* || $base == [A-Za-z]:* ]] && command -v cygpath >/dev/null 2>&1; then
  base="$(cygpath -u "$base")"
fi
work="$(mktemp -d "${base%/}/cgt.XXXXXX")"

# now_ms : wall clock in milliseconds.
now_ms() {
  if [[ -n "${EPOCHREALTIME:-}" ]]; then
    local t="${EPOCHREALTIME/,/.}"
    local s="${t%.*}" f="${t#*.}000"
    printf '%s\n' "$(( s * 1000 + 10#${f:0:3} ))"
  else
    local ns
    ns="$(date +%s%N)"
    printf '%s\n' "$(( ns / 1000000 ))"
  fi
}

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/ }"
  s="${s//$'\r'/}"
  printf '%s' "$s"
}

head_sha="$(git rev-parse HEAD | tr -d '\r')"

# Core gate: tasks -> verify-tasks run -> evaluate, with its own TMPDIR.
core_out="$work/core"
mkdir -p "$core_out" "$work/c"
tasks="$core_out/tasks.md"
printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n|---|---|---|---|---|---|\n' > "$tasks"
start="$(now_ms)"
core_exit=0
(
  export TMPDIR="$work/c"
  bash "$plugin_root/scripts/core-gate.sh" tasks --manifest "$manifest" --tasks "$tasks" --out-dir "$core_out" || exit 7
  rc=0
  if [[ -n $jobs ]]; then
    bash "$plugin_root/scripts/verify-tasks.sh" run --tasks "$tasks" --out-dir "$core_out" --jobs "$jobs" || rc=$?
  else
    bash "$plugin_root/scripts/verify-tasks.sh" run --tasks "$tasks" --out-dir "$core_out" || rc=$?
  fi
  [[ $rc == 0 || $rc == 1 ]] || exit 7
  bash "$plugin_root/scripts/core-gate.sh" evaluate --manifest "$manifest" --out-dir "$core_out" --out "$core_out/core-gate.md"
) >"$work/core.log" 2>&1 </dev/null || core_exit=$?
end="$(now_ms)"
core_ms=$(( end - start ))
core_nodes=0
core_skipped=0
if [[ -d $core_out/core ]]; then
  for f in "$core_out"/core/*.md; do
    [[ -f $f ]] || continue
    core_nodes=$(( core_nodes + 1 ))
    if tr -d '\r' <"$f" | grep -x 'SKIP: yes' >/dev/null; then core_skipped=$(( core_skipped + 1 )); fi
  done
fi

# Full gate with its own TMPDIR.
mkdir -p "$work/f"
start="$(now_ms)"
full_exit=0
TMPDIR="$work/f" bash -c "$full_cmd" >"$work/full.log" 2>&1 </dev/null || full_exit=$?
end="$(now_ms)"
full_ms=$(( end - start ))
summary="$(tr -d '\r' <"$work/full.log" | grep -E '^parallel-gate: files=[0-9]+ .*failed=[0-9]+' | tail -n 1 || true)"
full_files=-1
full_failed=-1
if [[ -n $summary ]]; then
  full_files="$(sed -E 's/^parallel-gate: files=([0-9]+).*/\1/' <<<"$summary")"
  full_failed="$(sed -E 's/.* failed=([0-9]+).*/\1/' <<<"$summary")"
fi

platform="$(json_escape "$(uname -s 2>/dev/null || echo unknown)")"
line="$(printf '{"platform":"%s","head":"%s","core":{"ms":%s,"exit":%s,"nodes":%s,"skipped":%s},"full":{"ms":%s,"exit":%s,"files":%s,"failed":%s}}' \
  "$platform" "$head_sha" "$core_ms" "$core_exit" "$core_nodes" "$core_skipped" \
  "$full_ms" "$full_exit" "$full_files" "$full_failed")"
printf '%s\n' "$line"
if [[ -n $json_out ]]; then
  printf '%s\n' "$line" >"$json_out"
fi
echo "core-gate-timing: logs in $work" >&2

[[ $core_exit -eq 0 && $full_exit -eq 0 ]] || exit 1
exit 0
