#!/usr/bin/env bash
# Run verification tasks against one staged WSL snapshot.
# Exit 69 means that WSL or the Windows/WSL transfer is unavailable.
set -uo pipefail

usage() { printf 'usage: wsl-tasks.sh {stage|exec|check|cleanup} ...\n' >&2; exit 64; }
unavailable() { printf 'WSL_TASKS_UNAVAILABLE: %s\n' "$1"; exit 69; }
wsl=${CLAUDE_ISSUE_WSL_GATE_LAUNCHER:-wsl.exe}
distro=${CLAUDE_ISSUE_WSL_DISTRO:-Ubuntu}
wslx() {
  local cd_args=()
  if [[ ${1-} == --cd ]]; then cd_args=(--cd "$2"); shift 2; fi
  MSYS2_ARG_CONV_EXCL='*' "$wsl" -d "$distro" "${cd_args[@]}" --exec "$@"
}
win_path() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s\n' "$1"; fi; }
absolute_wsl() { [[ $1 == /* && $1 != *$'\n'* && $1 != *$'\r'* ]]; }
one_line() { [[ $1 != *$'\n'* && $1 != *$'\r'* ]]; }
translate() {
  local result
  result=$(wslx wslpath -a "$1" 2>/dev/null) || return 1
  result=${result%$'\r'}
  absolute_wsl "$result" || return 1
  printf '%s\n' "$result"
}
transfer_ok() {
  local local_dir=$1 wsl_dir=$2 probe=".wsl-tasks-transfer.$$"
  wslx sh -c 'printf transfer > "$1"' wsl-tasks "$wsl_dir/$probe" >/dev/null 2>&1 || return 1
  if [[ ! -f $local_dir/$probe ]]; then return 1; fi
  rm -f -- "$local_dir/$probe"
}

# Use a private index; the caller's index and its staging state are untouched.
worktree_tree() (
  local top git_dir index_path tmp sha
  top=$(git rev-parse --show-toplevel 2>/dev/null) || return 1
  git_dir=$(git rev-parse --absolute-git-dir 2>/dev/null) || return 1
  index_path=$(git rev-parse --git-path index 2>/dev/null) || return 1
  [[ $index_path == /* || $index_path =~ ^[A-Za-z]: ]] || index_path="$PWD/$index_path"
  cd -- "$top" || return 1
  tmp=$(mktemp "$git_dir/.wsl-tasks-tree.XXXXXXXX") || return 1
  trap 'rm -f -- "$tmp" "$tmp.lock"' EXIT
  if [[ -f $index_path ]]; then cp -- "$index_path" "$tmp" || return 1; else
    rm -f -- "$tmp"
    GIT_INDEX_FILE="$tmp" git read-tree HEAD >/dev/null 2>&1 || return 1
  fi
  git ls-files -co --exclude-standard -z | GIT_INDEX_FILE="$tmp" git update-index -z --add --remove --stdin >/dev/null 2>&1 || return 1
  sha=$(GIT_INDEX_FILE="$tmp" git write-tree 2>/dev/null) || return 1
  printf '%s\n' "${sha%$'\r'}"
)

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
# shellcheck source=config.sh
source "$script_dir/config.sh"
root=$(git rev-parse --show-toplevel 2>/dev/null) || exit 1
cd -- "$root" || exit 1

attempt_token() {
  local fence=${CLAUDE_ISSUE_ATTEMPT_FENCE:-}
  if [[ $fence =~ ^[a-z][a-z0-9-]*:[1-9][0-9]{0,8}:([^:[:space:]]+)$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  fi
}
snapshot() {
  HEAD=$(git rev-parse --verify HEAD 2>/dev/null) || HEAD=
  HEAD=${HEAD%$'\r'}
  TREE=$(worktree_tree) || return 1
  CONFIG=$(config_fingerprint) || return 1
  CONFIG=${CONFIG%$'\r'}
  ATTEMPT=$(attempt_token)
}

session_dir=
log_dir=
id=
log_file=
blocked_file=
script=
command=${1-}
[[ -n $command ]] || usage
shift
while (($#)); do
  (($# >= 2)) || usage
  case $1 in
    --session-dir) session_dir=$2 ;;
    --log-dir) log_dir=$2 ;;
    --id) id=$2 ;;
    --log) log_file=$2 ;;
    --blocked-file) blocked_file=$2 ;;
    --script) script=$2 ;;
    *) usage ;;
  esac
  shift 2
done
[[ -n $session_dir ]] || usage
case $command in
  stage) [[ -n $log_dir && -z $id$log_file$blocked_file$script ]] || usage ;;
  exec) [[ -n $id && -n $log_file && -n $blocked_file && -n $script && -z $log_dir ]] || usage ;;
  check|cleanup) [[ -z $log_dir$id$log_file$blocked_file$script ]] || usage ;;
  *) usage ;;
esac

# Parse only the fixed session keys. Never evaluate or source session contents.
read_session() {
  local key value line
  local -A seen=()
  DISTRO= HEAD= TREE= CONFIG= ATTEMPT= DEST= TMPROOT= WSL_LOGS= WIN_LOGS= WSL_EVENTS= WIN_EVENTS=
  [[ -f $session_dir/session ]] || return 1
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == *=* ]] || return 1
    key=${line%%=*}; value=${line#*=}
    case $key in DISTRO|HEAD|TREE|CONFIG|ATTEMPT|DEST|TMPROOT|WSL_LOGS|WIN_LOGS|WSL_EVENTS|WIN_EVENTS) ;; *) return 1 ;; esac
    [[ ! ${seen[$key]+present} ]] || return 1
    one_line "$value" || return 1
    seen[$key]=1
    printf -v "$key" '%s' "$value"
  done < "$session_dir/session"
  ((${#seen[@]} == 11)) || return 1
  [[ -n $DISTRO && $DISTRO != *[[:space:]]* ]] || return 1
  [[ -z $HEAD || $HEAD =~ ^[0-9a-f]{40,64}$ ]] || return 1
  [[ $TREE =~ ^[0-9a-f]{40,64}$ && $CONFIG =~ ^[0-9a-f]{40,64}$ ]] || return 1
  absolute_wsl "$DEST" && absolute_wsl "$TMPROOT" && absolute_wsl "$WSL_LOGS" || return 1
  [[ -z $WSL_EVENTS ]] || absolute_wsl "$WSL_EVENTS" || return 1
  [[ -n $WIN_LOGS ]] || return 1
  [[ -z $WSL_EVENTS && -z $WIN_EVENTS || -n $WSL_EVENTS && -n $WIN_EVENTS ]] || return 1
  [[ ${DEST##*/} == iw-tasks.* && ${TMPROOT##*/} == iw-tasks-tmp.* ]] || return 1
  distro=$DISTRO
  return 0
}

case $command in
  stage)
    exec 2>/dev/null
    command -v "$wsl" >/dev/null 2>&1 || unavailable wsl_missing
    wslx true >/dev/null 2>&1 || unavailable distro_unavailable
    wslx sh -c 'command -v "$1"' wsl-tasks jq >/dev/null 2>&1 || unavailable jq_missing
    wslx sh -c 'command -v "$1"' wsl-tasks git >/dev/null 2>&1 || unavailable git_missing
    wslx sh -c 'command -v "$1"' wsl-tasks setsid >/dev/null 2>&1 || unavailable staging_failed
    snapshot || unavailable staging_failed
    common_dir=$(git rev-parse --path-format=absolute --git-common-dir) || unavailable staging_failed
    parent_args=()
    [[ -z $HEAD ]] || parent_args=(-p "$HEAD")
    dest= tmp_root=
    stage_cleanup() {
      [[ -z $tmp_root ]] || wslx rm -rf -- "$tmp_root" >/dev/null 2>&1 || true
      [[ -z $dest ]] || wslx rm -rf -- "$dest" >/dev/null 2>&1 || true
    }
    stage_fail() { stage_cleanup; unavailable "$1"; }
    dest=$(wslx mktemp -d --tmpdir "iw-tasks.$TREE.XXXXXXXX" 2>/dev/null) || { dest=; stage_fail staging_failed; }
    dest=${dest%$'\r'}
    absolute_wsl "$dest" || { dest=; stage_fail staging_failed; }
    git archive --format=tar "$TREE" | wslx tar -x -C "$dest" >/dev/null 2>&1 || stage_fail staging_failed
    wslx --cd "$dest" git init -q >/dev/null 2>&1 || stage_fail staging_failed
    objects=$(translate "$common_dir/objects") || stage_fail staging_failed
    printf '%s\n' "$objects" | wslx --cd "$dest" tee .git/objects/info/alternates >/dev/null 2>&1 || stage_fail staging_failed
    commit=$(wslx --cd "$dest" git -c user.name=wsl-tasks -c user.email=wsl-tasks@localhost commit-tree "$TREE" "${parent_args[@]}" -m 'wsl-tasks snapshot' 2>/dev/null) || stage_fail staging_failed
    commit=${commit%$'\r'}
    wslx --cd "$dest" git update-ref HEAD "$commit" >/dev/null 2>&1 || stage_fail staging_failed
    wslx --cd "$dest" git read-tree "$commit" >/dev/null 2>&1 || stage_fail staging_failed
    wslx --cd "$dest" git update-index -q --refresh >/dev/null 2>&1 || stage_fail staging_failed
    tmp_root=$(wslx mktemp -d --tmpdir "iw-tasks-tmp.$TREE.XXXXXXXX" 2>/dev/null) || { tmp_root=; stage_fail staging_failed; }
    tmp_root=${tmp_root%$'\r'}
    absolute_wsl "$tmp_root" || { tmp_root=; stage_fail staging_failed; }
    wslx mkdir -p -- "$tmp_root/pgids" >/dev/null 2>&1 || stage_fail staging_failed
    mkdir -p -- "$log_dir" "$session_dir" || stage_fail log_transfer_failed
    win_logs=$(win_path "$log_dir") || stage_fail log_transfer_failed
    wsl_logs=$(translate "$win_logs") || stage_fail log_transfer_failed
    transfer_ok "$log_dir" "$wsl_logs" || stage_fail log_transfer_failed
    win_events= wsl_events=
    if [[ -n ${CLAUDE_ISSUE_RUNNER_EVENTS_DIR:-} ]]; then
      mkdir -p -- "$CLAUDE_ISSUE_RUNNER_EVENTS_DIR" || stage_fail log_transfer_failed
      win_events=$(win_path "$CLAUDE_ISSUE_RUNNER_EVENTS_DIR") || stage_fail log_transfer_failed
      wsl_events=$(translate "$win_events") || stage_fail log_transfer_failed
      transfer_ok "$CLAUDE_ISSUE_RUNNER_EVENTS_DIR" "$wsl_events" || stage_fail log_transfer_failed
    fi
    for value in "$distro" "$HEAD" "$TREE" "$CONFIG" "$ATTEMPT" "$dest" "$tmp_root" "$wsl_logs" "$win_logs" "$wsl_events" "$win_events"; do
      one_line "$value" || stage_fail staging_failed
    done
    session_tmp="$session_dir/session.tmp.$$"
    {
      printf 'DISTRO=%s\nHEAD=%s\nTREE=%s\nCONFIG=%s\nATTEMPT=%s\n' "$distro" "$HEAD" "$TREE" "$CONFIG" "$ATTEMPT"
      printf 'DEST=%s\nTMPROOT=%s\nWSL_LOGS=%s\nWIN_LOGS=%s\nWSL_EVENTS=%s\nWIN_EVENTS=%s\n' "$dest" "$tmp_root" "$wsl_logs" "$win_logs" "$wsl_events" "$win_events"
    } > "$session_tmp" || { rm -f -- "$session_tmp"; stage_fail log_transfer_failed; }
    mv -f -- "$session_tmp" "$session_dir/session" || { rm -f -- "$session_tmp"; stage_fail log_transfer_failed; }
    ;;
  exec)
    [[ $id =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || exit 64
    [[ $script != /* && $script == *.sh && $script != *..* && $script != *\\* && $script != *$'\n'* ]] || exit 64
    [[ $script =~ ^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$ ]] || exit 64
    read_session || unavailable staging_failed
    # A tree lookup rejects paths absent from the staged snapshot, even if they exist locally now.
    mode=$(git ls-tree "$TREE" -- "$script" 2>/dev/null) || exit 64
    [[ $mode =~ ^100(644|755)[[:space:]]blob[[:space:]][0-9a-f]{40,64}[[:space:]] ]] || exit 64
    [[ -f $log_file || ! -e $log_file ]] || unavailable log_transfer_failed
    win_exit=$(win_path "$log_file.exit") || unavailable log_transfer_failed
    win_blocked=$(win_path "$blocked_file") || unavailable log_transfer_failed
    wsl_exit=$(translate "$win_exit") || unavailable log_transfer_failed
    wsl_blocked=$(translate "$win_blocked") || unavailable log_transfer_failed
    rm -f -- "$log_file.exit" || unavailable log_transfer_failed
    env_args=("TMPDIR=$TMPROOT/$id" "VERIFY_TASK_BLOCKED_FILE=$wsl_blocked")
    for name in CLAUDE_ISSUE_RUNNER_EVENTS CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID; do
      value=${!name:-}
      [[ -z $value ]] || env_args+=("$name=$value")
    done
    [[ -z $WSL_EVENTS ]] || env_args+=("CLAUDE_ISSUE_RUNNER_EVENTS_DIR=$WSL_EVENTS")
    wslx mkdir -p -- "$TMPROOT/$id" >/dev/null 2>&1 || unavailable staging_failed
    # Without --wait, setsid forks under wsl.exe --exec and wsl.exe returns before the task ends.
    wslx --cd "$DEST" env "${env_args[@]}" setsid --wait bash -c '
      printf "%s\n" "$$" > "$1" || exit 69
      bash "$2"; rc=$?
      printf "%s\n" "$rc" > "$3" || exit 69
      exit "$rc"
    ' wsl-tasks "$TMPROOT/pgids/$id" "$script" "$wsl_exit" > "$log_file" 2>&1 </dev/null || true
    [[ -f $log_file.exit ]] || unavailable log_transfer_failed
    rc=$(<"$log_file.exit")
    [[ $rc =~ ^(0|[1-9][0-9]{0,2})$ ]] || unavailable log_transfer_failed
    ((rc <= 255)) || unavailable log_transfer_failed
    exit "$rc"
    ;;
  check)
    read_session || unavailable staging_failed
    saved_head=$HEAD saved_tree=$TREE saved_config=$CONFIG saved_attempt=$ATTEMPT
    snapshot || unavailable staging_failed
    for name in head tree config attempt; do
      case $name in head) old=$saved_head; new=$HEAD ;; tree) old=$saved_tree; new=$TREE ;; config) old=$saved_config; new=$CONFIG ;; attempt) old=$saved_attempt; new=$ATTEMPT ;; esac
      if [[ $old != "$new" ]]; then printf 'WSL_TASKS_SNAPSHOT: drift %s\n' "$name"; exit 5; fi
    done
    printf 'WSL_TASKS_SNAPSHOT: ok\n'
    ;;
  cleanup)
    if read_session; then
      # TERM first, then KILL, before removing either directory.
      wslx bash -c '
        for file in "$1"/pgids/*; do
          [ -f "$file" ] || continue
          IFS= read -r pgid < "$file" || continue
          case "$pgid" in *[!0-9]*|"") continue ;; esac
          kill -TERM -- "-$pgid" 2>/dev/null || :
        done
        sleep 1
        for file in "$1"/pgids/*; do
          [ -f "$file" ] || continue
          IFS= read -r pgid < "$file" || continue
          case "$pgid" in *[!0-9]*|"") continue ;; esac
          kill -KILL -- "-$pgid" 2>/dev/null || :
        done
      ' wsl-tasks "$TMPROOT" >/dev/null 2>&1 || true
      wslx rm -rf -- "$DEST" "$TMPROOT" >/dev/null 2>&1 || true
    fi
    exit 0
    ;;
esac
