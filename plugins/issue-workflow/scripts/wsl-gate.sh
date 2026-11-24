#!/usr/bin/env bash
# Usage: wsl-gate.sh [--jobs N | --jobs=N]
# Exit: parallel-gate.sh status (WSL or native fallback); 64 bad usage;
#       1 staging failure.
# Environment: CLAUDE_ISSUE_WSL_DISTRO (default Ubuntu),
#              CLAUDE_ISSUE_WSL_GATE_LAUNCHER (default wsl.exe).
# Non-empty CLAUDE_ISSUE_RUNNER_EVENTS, CLAUDE_ISSUE_RUNNER_EVENTS_DIR and
# CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID are forwarded; the events directory is
# translated with wslpath -a. Non-empty CLAUDE_ISSUE_GATE_ORDER,
# CLAUDE_ISSUE_GATE_MAX_JOBS and CLAUDE_ISSUE_GATE_PROFILE_MAX_AGE_DAYS are
# forwarded verbatim; CLAUDE_ISSUE_GATE_PROFILE is translated with wslpath -a
# and dropped when untranslatable (the gate then falls back to profile_missing).
# Logs and events are written through the WSL mount
# into a kept Windows directory under ${TMPDIR:-${TEMP:-/tmp}} named
# wsl-gate-logs.XXXXXX; output paths are rewritten to their Windows form.
# WSL TMPDIR is a per-run iw-gate-tmp.<tree>.XXXXXXXX directory removed on exit,
# so no parallel-gate* directory remains in the distro's /tmp.
# Every WSL call uses --exec (no shell re-splitting) and disables MSYS path
# conversion for that call only, so the native fallback keeps the default
# conversion. Each run stages into its own mktemp directory in the distro, so
# concurrent runs on the same tree never share or remove each other's staging.
set -uo pipefail

usage() { printf 'usage: wsl-gate.sh [--jobs N | --jobs=N]\n' >&2; exit 64; }
options=()
while (($#)); do
  case $1 in
    --jobs) (($# >= 2)) || usage; options+=("$1" "$2"); shift 2 ;;
    --jobs=*) options+=("$1"); shift ;;
    *) usage ;;
  esac
done

root=$(git rev-parse --show-toplevel) || exit 1
cd -- "$root" || exit 1
wsl=${CLAUDE_ISSUE_WSL_GATE_LAUNCHER:-wsl.exe}
distro=${CLAUDE_ISSUE_WSL_DISTRO:-Ubuntu}
now_ms() { if [[ -n ${EPOCHREALTIME:-} ]]; then local t=${EPOCHREALTIME/[.,]/}; printf '%s\n' "$((10#$t / 1000))"; else date +%s000; fi; }
start=$(now_ms)
# One WSL call: no MSYS conversion of Linux paths, no shell between wsl.exe and the command.
wslx() {
  local cd_args=()
  if [[ ${1-} == --cd ]]; then cd_args=(--cd "$2"); shift 2; fi
  MSYS2_ARG_CONV_EXCL='*' "$wsl" -d "$distro" "${cd_args[@]}" --exec "$@"
}
win_path() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s\n' "$1"; fi; }
summary() { printf 'wsl-gate: distro=%s tree=%s exit=%s wall_ms=%s\n' "$1" "$2" "$3" "$(( $(now_ms) - start ))"; }
# The fallback prints exactly one wsl-gate: line (the hint) and no summary line.
fallback() {
  local rc=0
  printf 'wsl-gate: %s; running the native parallel-gate.sh\n' "$1"
  bash plugins/issue-workflow/scripts/parallel-gate.sh "${options[@]}" plugins/issue-workflow/tests/test-*.sh || rc=$?
  exit "$rc"
}

command -v "$wsl" >/dev/null 2>&1 || fallback 'wsl.exe not found'
wslx true >/dev/null 2>&1 || fallback "distro $distro not available"
wslx sh -c 'command -v "$1"' wsl-gate jq >/dev/null 2>&1 || fallback "jq missing in distro $distro"
wslx sh -c 'command -v "$1"' wsl-gate git >/dev/null 2>&1 || fallback "git missing in distro $distro"

worktree_tree() (
  local top git_dir index_path tmp sha
  top=$(git rev-parse --show-toplevel 2>/dev/null) || return 1
  git_dir=$(git rev-parse --absolute-git-dir 2>/dev/null) || return 1
  index_path=$(git rev-parse --git-path index 2>/dev/null) || return 1
  [[ $index_path == /* || $index_path =~ ^[A-Za-z]: ]] || index_path="$PWD/$index_path"
  cd -- "$top" || return 1
  tmp=$(mktemp "$git_dir/.wsl-gate-tree.XXXXXXXX") || return 1
  trap 'rm -f -- "$tmp" "$tmp.lock"' EXIT
  if [[ -f $index_path ]]; then cp -- "$index_path" "$tmp" || return 1; else
    rm -f -- "$tmp"
    GIT_INDEX_FILE="$tmp" git read-tree HEAD >/dev/null 2>&1 || return 1
  fi
  GIT_INDEX_FILE="$tmp" git add -A >/dev/null 2>&1 || return 1
  sha=$(GIT_INDEX_FILE="$tmp" git write-tree 2>/dev/null) || return 1
  printf '%s\n' "${sha%$'\r'}"
)

tree=$(worktree_tree) || { printf 'wsl-gate: staging failed\n'; exit 1; }
printf 'WSL_GATE_TREE: %s\n' "$tree"
common_dir=$(git rev-parse --path-format=absolute --git-common-dir) || exit 1
real_head=$(git rev-parse --verify HEAD 2>/dev/null) || real_head=
real_head=${real_head%$'\r'}
parent_args=()
[[ -z $real_head ]] || parent_args=(-p "$real_head")
dest=
gate_tmp=
cleanup() {
  [[ -z $gate_tmp ]] || wslx rm -rf -- "$gate_tmp" >/dev/null 2>&1 || true
  [[ -z $dest ]] || wslx rm -rf -- "$dest" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
stage_failed() { printf 'wsl-gate: staging failed\n'; exit 1; }

# A per-run directory in the distro's temp dir: writable for any default user.
dest=$(wslx mktemp -d --tmpdir "iw-gate.$tree.XXXXXXXX") || { dest=; stage_failed; }
dest=${dest%$'\r'}
[[ $dest == /* ]] || { dest=; stage_failed; }
git archive --format=tar "$tree" | wslx tar -x -C "$dest" || stage_failed
wslx --cd "$dest" git init -q || stage_failed
objects=$(wslx wslpath -a "$common_dir/objects") || stage_failed
objects=${objects%$'\r'}
printf '%s\n' "$objects" | wslx --cd "$dest" tee .git/objects/info/alternates >/dev/null || stage_failed
snapshot_commit=$(wslx --cd "$dest" git -c user.name=wsl-gate -c user.email=wsl-gate@localhost commit-tree "$tree" "${parent_args[@]}" -m 'wsl-gate snapshot') || stage_failed
snapshot_commit=${snapshot_commit%$'\r'}
wslx --cd "$dest" git update-ref HEAD "$snapshot_commit" || stage_failed
wslx --cd "$dest" git read-tree "$snapshot_commit" || stage_failed
wslx --cd "$dest" git update-index -q --refresh || stage_failed

gate_tmp=$(wslx mktemp -d --tmpdir "iw-gate-tmp.$tree.XXXXXXXX") || { gate_tmp=; stage_failed; }
gate_tmp=${gate_tmp%$'\r'}
[[ $gate_tmp == /* ]] || { gate_tmp=; stage_failed; }
win_logs=$(mktemp -d "${TMPDIR:-${TEMP:-/tmp}}/wsl-gate-logs.XXXXXX") || stage_failed
win_logs=$(win_path "$win_logs") || stage_failed
wsl_logs=$(wslx wslpath -a "$win_logs") || stage_failed
wsl_logs=${wsl_logs%$'\r'}
[[ $wsl_logs == /* ]] || stage_failed

env_args=("TMPDIR=$gate_tmp")
for name in CLAUDE_ISSUE_RUNNER_EVENTS CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID \
  CLAUDE_ISSUE_GATE_ORDER CLAUDE_ISSUE_GATE_MAX_JOBS CLAUDE_ISSUE_GATE_PROFILE_MAX_AGE_DAYS; do
  value=${!name:-}
  [[ -z $value ]] || env_args+=("$name=$value")
done
# An untranslatable profile path is dropped; the gate then reports profile_missing.
if [[ -n ${CLAUDE_ISSUE_GATE_PROFILE:-} ]]; then
  wsl_profile=$(wslx wslpath -a "$(win_path "$CLAUDE_ISSUE_GATE_PROFILE")" 2>/dev/null) || wsl_profile=
  wsl_profile=${wsl_profile%$'\r'}
  [[ $wsl_profile != /* ]] || env_args+=("CLAUDE_ISSUE_GATE_PROFILE=$wsl_profile")
fi
win_events=
wsl_events=
if [[ -n ${CLAUDE_ISSUE_RUNNER_EVENTS_DIR:-} ]]; then
  mkdir -p -- "$CLAUDE_ISSUE_RUNNER_EVENTS_DIR" || stage_failed
  win_events=$(win_path "$CLAUDE_ISSUE_RUNNER_EVENTS_DIR") || stage_failed
  wsl_events=$(wslx wslpath -a "$win_events") || stage_failed
  wsl_events=${wsl_events%$'\r'}
  [[ $wsl_events == /* ]] || stage_failed
  env_args+=("CLAUDE_ISSUE_RUNNER_EVENTS_DIR=$wsl_events")
fi
rewrite_paths() {
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    [[ -z $wsl_events ]] || line=${line//"$wsl_events"/"$win_events"}
    line=${line//"$wsl_logs"/"$win_logs"}
    printf '%s\n' "$line"
  done
}
rc=0
wslx --cd "$dest" env "${env_args[@]}" bash -c 'bash plugins/issue-workflow/scripts/parallel-gate.sh "$@" plugins/issue-workflow/tests/test-*.sh' wsl-gate --log-dir "$wsl_logs" "${options[@]}" | rewrite_paths
rc=${PIPESTATUS[0]}
summary "$distro" "$tree" "$rc"
exit "$rc"
