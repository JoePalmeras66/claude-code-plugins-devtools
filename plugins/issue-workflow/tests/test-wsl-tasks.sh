#!/usr/bin/env bash
# issue-workflow: windows-only (Windows-host wsl.exe stub test)
# Fixture tests for the WSL task snapshot backend.
set -euo pipefail
plugin_root=$(cd "$(dirname "$0")/.." && pwd)
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
tmp=$(fixture_tmpdir iw-wsl-tasks-test)
trap 'rm -rf -- "$tmp"' EXIT
repo=$tmp/repo; bin=$tmp/bin
mkdir -p "$repo/plugins/issue-workflow/scripts" "$repo/plugins/issue-workflow/tests" "$bin" "$tmp/distro/tmp"
cp "$plugin_root/scripts/"{wsl-tasks.sh,config.sh,dependency-manifests.txt} "$repo/plugins/issue-workflow/scripts/"
printf '#!/usr/bin/env bash\n# Real setsid forks and returns at once without --wait under wsl.exe --exec.\nif [[ ${1-} == --wait ]]; then shift; exec "$@"; fi\nexit 0\n' >"$bin/setsid"
chmod +x "$bin/setsid"
export PATH="$bin:$PATH"
cat >"$bin/wsl.exe" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%q ' "$@" >>"$STUB_LOG"; printf '\n' >>"$STUB_LOG"
[[ $1 == -d && $2 == "${STUB_DISTRO:-Ubuntu}" ]] || exit 1
shift 2
if [[ ${1:-} == --cd ]]; then cd "$2"; shift 2; fi
[[ $1 == --exec ]] || exit 64
shift
export TMPDIR="$STUB_ROOT/tmp"
unset SECRET_ONLY_WINDOWS
if [[ ${STUB_NO_JQ:-} == 1 && $1 == sh && ${2:-} == -c && ${!#} == jq ]]; then exit 1; fi
if [[ ${STUB_NO_GIT:-} == 1 && $1 == sh && ${2:-} == -c && ${!#} == git ]]; then exit 1; fi
if [[ ${STUB_NO_SETSID:-} == 1 && $1 == sh && ${2:-} == -c && ${!#} == setsid ]]; then exit 1; fi
if [[ $1 == sh && ${2:-} == -c && ${!#} == setsid ]]; then printf '/usr/bin/setsid\n'; exit 0; fi
if [[ $1 == wslpath && ${2:-} == -a ]]; then
  [[ ${STUB_BAD_TRANSFER:-} != 1 ]] || { printf '/unmapped'; exit 0; }
  if [[ $3 == */objects ]]; then printf '/root/objects\n'; exit 0; fi
  if command -v cygpath >/dev/null 2>&1; then cygpath -u "$3"; else printf '%s\n' "$3"; fi
  exit 0
fi
if [[ $1 == tee && ${2:-} == .git/objects/info/alternates ]]; then
  # A Linux host (the WSL gate, Ubuntu CI) has no cygpath: the repository path is already native.
  if command -v cygpath >/dev/null 2>&1; then repo_path=$(cygpath -m "$STUB_REPO"); else repo_path=$STUB_REPO; fi
  printf '%s/.git/objects\n' "$repo_path" >"$2"
  exit 0
fi
if [[ ${STUB_DROP_EXIT:-} == 1 && $1 == env ]]; then
  # Exercise the backend's missing exit-file guard without launching a task.
  exit 0
fi
if [[ $1 == git && " $* " == *' commit-tree '* ]]; then
  "$@" 2>"$STUB_ROOT/git-error" || { cat "$STUB_ROOT/git-error" >>"$STUB_LOG"; exit 1; }
  exit 0
fi
exec "$@"
STUB
chmod +x "$bin/wsl.exe"
cat >"$repo/plugins/issue-workflow/tests/pass.sh" <<'TASK'
#!/usr/bin/env bash
[[ -f untracked.txt && ! -e ignored.txt && -z ${SECRET_ONLY_WINDOWS:-} ]]
TASK
cat >"$repo/plugins/issue-workflow/tests/blocked.sh" <<'TASK'
#!/usr/bin/env bash
printf 'fixture_blocked\n' >"$VERIFY_TASK_BLOCKED_FILE"
exit 7
TASK
printf 'ignored.txt\n' >"$repo/.gitignore"
git -C "$repo" init -q
git -C "$repo" config user.name Fixture
git -C "$repo" config user.email fixture@example.invalid
git -C "$repo" add -A
git -C "$repo" commit -qm fixture
printf 'untracked\n' >"$repo/untracked.txt"
printf 'ignored\n' >"$repo/ignored.txt"
export STUB_ROOT="$tmp/distro" STUB_REPO="$repo" STUB_LOG="$tmp/argv.log" CLAUDE_ISSUE_WSL_GATE_LAUNCHER="$bin/wsl.exe"
backend=plugins/issue-workflow/scripts/wsl-tasks.sh
cd "$repo"
failures=0
check() { local label=$1; shift; if "$@"; then printf 'ok %s\n' "$label"; else printf 'FAIL %s\n' "$label" >&2; failures=$((failures+1)); fi; }
call() { rc=0; output=$(bash "$backend" "$@" 2>&1) || rc=$?; output=${output//$'\r'/}; }
session=$tmp/session; logs=$tmp/logs
call stage --session-dir "$session" --log-dir "$logs"
check stage test "$rc" = 0
if ((rc != 0)); then printf '%s\n' "$output" >&2; cat "$STUB_LOG" >&2; exit 1; fi
dest=$(sed -n 's/^DEST=//p' "$session/session")
root=$(sed -n 's/^TMPROOT=//p' "$session/session")
check 'untracked staged' test -f "$dest/untracked.txt"
check 'ignored excluded' test ! -e "$dest/ignored.txt"
SECRET_ONLY_WINDOWS=secret call exec --session-dir "$session" --id pass --log "$logs/pass.log" --blocked-file "$tmp/pass.blocked" --script plugins/issue-workflow/tests/pass.sh
check 'exec pass and env isolation' test "$rc" = 0
call exec --session-dir "$session" --id blocked --log "$logs/blocked.log" --blocked-file "$tmp/blocked" --script plugins/issue-workflow/tests/blocked.sh
check 'blocked code and file' test "$rc" = 7 -a "$(cat "$tmp/blocked")" = fixture_blocked
call exec --session-dir "$session" --id '../bad' --log "$logs/bad.log" --blocked-file "$tmp/bad" --script plugins/issue-workflow/tests/pass.sh
check 'bad id' test "$rc" = 64
call exec --session-dir "$session" --id bad --log "$logs/bad.log" --blocked-file "$tmp/bad" --script ../bad.sh
check 'bad path' test "$rc" = 64
STUB_DROP_EXIT=1 call exec --session-dir "$session" --id missing --log "$logs/missing.log" --blocked-file "$tmp/missing" --script plugins/issue-workflow/tests/pass.sh
check 'missing exit transfer' test "$rc" = 69 -a "$output" = 'WSL_TASKS_UNAVAILABLE: log_transfer_failed'
call check --session-dir "$session"
check 'unchanged snapshot' test "$rc" = 0
printf 'change\n' >>plugins/issue-workflow/tests/pass.sh
call check --session-dir "$session"
check 'tracked drift' test "$rc" = 5 -a "${output##*$'\n'}" = 'WSL_TASKS_SNAPSHOT: drift tree'
git show HEAD:plugins/issue-workflow/tests/pass.sh >plugins/issue-workflow/tests/pass.sh
printf 'new\n' >new.txt
call check --session-dir "$session"
check 'untracked drift' test "$rc" = 5 -a "${output##*$'\n'}" = 'WSL_TASKS_SNAPSHOT: drift tree'
rm new.txt
CLAUDE_ISSUE_VERIFY_TASK_JOBS=2 call check --session-dir "$session"
check 'config drift' test "$rc" = 5 -a "${output##*$'\n'}" = 'WSL_TASKS_SNAPSHOT: drift config'
CLAUDE_ISSUE_ATTEMPT_FENCE=issue:1:changed call check --session-dir "$session"
check 'attempt drift' test "$rc" = 5 -a "${output##*$'\n'}" = 'WSL_TASKS_SNAPSHOT: drift attempt'
call cleanup --session-dir "$session"
check 'cleanup stage' test ! -e "$dest" -a ! -e "$root"
for mode in missing distro jq git setsid transfer; do
  case $mode in
    missing) CLAUDE_ISSUE_WSL_GATE_LAUNCHER=no-such-wsl.exe call stage --session-dir "$tmp/$mode-session" --log-dir "$tmp/$mode-logs"; reason=wsl_missing ;;
    distro) STUB_DISTRO=Other call stage --session-dir "$tmp/$mode-session" --log-dir "$tmp/$mode-logs"; reason=distro_unavailable ;;
    jq) STUB_NO_JQ=1 call stage --session-dir "$tmp/$mode-session" --log-dir "$tmp/$mode-logs"; reason=jq_missing ;;
    git) STUB_NO_GIT=1 call stage --session-dir "$tmp/$mode-session" --log-dir "$tmp/$mode-logs"; reason=git_missing ;;
    setsid) STUB_NO_SETSID=1 call stage --session-dir "$tmp/$mode-session" --log-dir "$tmp/$mode-logs"; reason=staging_failed ;;
    transfer) STUB_BAD_TRANSFER=1 call stage --session-dir "$tmp/$mode-session" --log-dir "$tmp/$mode-logs"; reason=log_transfer_failed ;;
  esac
  check "$mode unavailable" test "$rc" = 69 -a "$output" = "WSL_TASKS_UNAVAILABLE: $reason"
  check "$mode no stage left" test -z "$(find "$STUB_ROOT/tmp" -maxdepth 1 \( -name 'iw-tasks.*' -o -name 'iw-tasks-tmp.*' \) -print)"
done
((failures == 0)) || exit 1
printf 'test-wsl-tasks: passed\n'
