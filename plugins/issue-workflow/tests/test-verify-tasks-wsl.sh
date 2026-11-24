#!/usr/bin/env bash
# issue-workflow: windows-only (Windows-host wsl.exe stub test)
# Selective runner parity on a disposable repository with a fake Ubuntu launcher.
set -euo pipefail
plugin_root=$(cd "$(dirname "$0")/.." && pwd)
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
tmp=$(fixture_tmpdir iw-verify-wsl-test)
trap 'rm -rf -- "$tmp"' EXIT
repo=$tmp/repo; bin=$tmp/bin
mkdir -p "$repo/plugins/issue-workflow/scripts" "$repo/plugins/issue-workflow/tests" "$bin" "$tmp/distro/tmp"
cp "$plugin_root/scripts/"{verify-tasks.sh,wsl-tasks.sh,runner-events.sh,config.sh,progress-note.sh,dependency-manifests.txt} "$repo/plugins/issue-workflow/scripts/"
printf '#!/usr/bin/env bash\n# Real setsid forks and returns at once without --wait under wsl.exe --exec.\nif [[ ${1-} == --wait ]]; then shift; exec "$@"; fi\nexit 0\n' >"$bin/setsid"; chmod +x "$bin/setsid"
export PATH="$bin:$PATH"
cat >"$bin/wsl.exe" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%q ' "$@" >>"$STUB_LOG"; printf '\n' >>"$STUB_LOG"
[[ $1 == -d && $2 == Ubuntu ]] || exit 1
shift 2
if [[ ${1:-} == --cd ]]; then cd "$2"; shift 2; fi
[[ $1 == --exec ]] || exit 64; shift
export TMPDIR="$STUB_ROOT/tmp"
if [[ ${STUB_NO_JQ:-} == 1 && $1 == sh && ${2:-} == -c && ${!#} == jq ]]; then exit 1; fi
if [[ $1 == sh && ${2:-} == -c && ${!#} == setsid ]]; then printf '/usr/bin/setsid\n'; exit 0; fi
if [[ $1 == wslpath && ${2:-} == -a ]]; then
  if [[ ${STUB_BAD_TRANSFER:-} == 1 ]]; then printf '/unmapped\n'; exit 0; fi
  if [[ $3 == */objects ]]; then printf '/root/objects\n'
  elif command -v cygpath >/dev/null 2>&1; then cygpath -u "$3"
  else printf '%s\n' "$3"; fi
  exit 0
fi
if [[ $1 == tee && ${2:-} == .git/objects/info/alternates ]]; then
  # A Linux host (the WSL gate, Ubuntu CI) has no cygpath: the repository path is already native.
  if command -v cygpath >/dev/null 2>&1; then repo_path=$(cygpath -m "$STUB_REPO"); else repo_path=$STUB_REPO; fi
  printf '%s/.git/objects\n' "$repo_path" >"$2"; exit 0
fi
if [[ ${STUB_DROP_EXIT:-} == 1 && $1 == env ]]; then exit 0; fi
if [[ ${STUB_DRIFT:-} == 1 && $1 == env ]]; then
  printf '\n# host drift\n' >>"$STUB_REPO/plugins/issue-workflow/tests/pass.sh"
fi
exec "$@"
STUB
chmod +x "$bin/wsl.exe"
for name in pass fail blocked untracked windows winwhy; do
  case $name in
    pass) body='exit 0' ;;
    fail) body='exit 3' ;;
    blocked) body='echo fixture_blocked >"$VERIFY_TASK_BLOCKED_FILE"; exit 7' ;;
    untracked) body='test -f untracked.txt' ;;
    windows|winwhy) body='exit 0' ;;
  esac
  printf '#!/usr/bin/env bash\n%s\n' "$body" >"$repo/plugins/issue-workflow/tests/$name.sh"
done
cp "$repo/plugins/issue-workflow/tests/pass.sh" "$repo/plugins/issue-workflow/tests/mutates.sh"
cp "$repo/plugins/issue-workflow/tests/pass.sh" "$repo/plugins/issue-workflow/tests/serial.sh"
sed -i '2i# issue-workflow: serial-only' "$repo/plugins/issue-workflow/tests/serial.sh"
sed -i '2i# issue-workflow: windows-only' "$repo/plugins/issue-workflow/tests/windows.sh"
sed -i '2i# issue-workflow: windows-only (documented reason form)' "$repo/plugins/issue-workflow/tests/winwhy.sh"
git -C "$repo" init -q
git -C "$repo" config user.name Fixture
git -C "$repo" config user.email fixture@example.invalid
git -C "$repo" add -A
git -C "$repo" commit -qm fixture
printf 'visible\n' >"$repo/untracked.txt"
export STUB_ROOT="$tmp/distro" STUB_REPO="$repo" STUB_LOG="$tmp/argv.log" CLAUDE_ISSUE_WSL_GATE_LAUNCHER="$bin/wsl.exe" CLAUDE_ISSUE_RUNNER_EVENTS=on
cat >"$tmp/tasks.md" <<'TASKS'
| Id | Criterion | Kind | Command | Depends | Mutates |
|---|---|---|---|---|---|
| pass | pass | test | bash plugins/issue-workflow/tests/pass.sh | - | no |
| fail | fail | test | bash plugins/issue-workflow/tests/fail.sh | - | no |
| blocked | blocked | test | bash plugins/issue-workflow/tests/blocked.sh | - | no |
| dependent | dependent | test | bash plugins/issue-workflow/tests/pass.sh | fail | no |
| untracked | untracked | test | bash plugins/issue-workflow/tests/untracked.sh | - | no |
| windows | windows | test | bash plugins/issue-workflow/tests/windows.sh | - | no |
| winwhy | winwhy | test | bash plugins/issue-workflow/tests/winwhy.sh | - | no |
| serial | serial | test | bash plugins/issue-workflow/tests/serial.sh | - | no |
| mutates | mutates | test | bash plugins/issue-workflow/tests/mutates.sh | - | yes |
TASKS
cd "$repo"
runner=plugins/issue-workflow/scripts/verify-tasks.sh
failures=0
check() { local label=$1; shift; if "$@"; then printf 'ok %s\n' "$label"; else printf 'FAIL %s\n' "$label" >&2; failures=$((failures+1)); fi; }
invoke() { local mode=$1 dir=$2; rc=0; CLAUDE_ISSUE_VERIFY_TASK_PLATFORM="$mode" bash "$runner" run --tasks "$tmp/tasks.md" --out-dir "$dir" --jobs 3 >"$dir.log" 2>&1 || rc=$?; }
invoke native "$tmp/native"
native_rc=$rc
invoke require-wsl "$tmp/wsl"
check 'matching exit' test "$native_rc" = "$rc"
for id in pass fail blocked dependent untracked windows winwhy serial mutates; do
  n=$(awk -F'|' 'NR==3 {gsub(/ /,"",$8); print $8}' "$tmp/native/tasks/$id.md")
  w=$(awk -F'|' 'NR==3 {gsub(/ /,"",$8); print $8}' "$tmp/wsl/tasks/$id.md")
  check "$id parity" test "$n" = "$w"
done
check 'verdict parity' test "$(sed -n 's/^TASKS_VERDICT: //p' "$tmp/native/aggregate.md")" = "$(sed -n 's/^TASKS_VERDICT: //p' "$tmp/wsl/aggregate.md")"
check 'windows task native' grep -q '^Platform: native$' "$tmp/wsl/tasks/windows.md"
check 'no windows exec' test "$(grep -c 'setsid.*windows.sh' "$STUB_LOG" || true)" = 0
check 'windows-only marker with reason native' grep -q '^Platform: native$' "$tmp/wsl/tasks/winwhy.md"
check 'no winwhy exec' test "$(grep -c 'setsid.*winwhy.sh' "$STUB_LOG" || true)" = 0
# Regression (issue 401 verification 1): Windows-host wsl.exe stub tests fail in real Ubuntu and must stay native.
for stub_test in test-wsl-tasks.sh test-verify-tasks-wsl.sh test-wsl-gate.sh; do
  check "$stub_test windows-only marker" grep -Eq '^# issue-workflow: windows-only( \(.*\))?[[:space:]]*$' "$plugin_root/tests/$stub_test"
done
check 'WSL task evidence' grep -q '^Platform: wsl$' "$tmp/wsl/tasks/pass.md"
check 'WSL timing platforms' jq -e '.platforms.wsl > 0' "$tmp/wsl/timing.json"
check 'WSL event' jq -e 'select(.event=="END" and .platform=="wsl")' "$tmp/wsl/events"/verify-tasks-*/pass.jsonl
printf '\n# post-run drift\n' >>plugins/issue-workflow/tests/pass.sh
aggregate_rc=0
CLAUDE_ISSUE_VERIFY_TASK_PLATFORM=require-wsl bash "$runner" aggregate --tasks "$tmp/tasks.md" --out-dir "$tmp/wsl" >"$tmp/aggregate.log" 2>&1 || aggregate_rc=$?
check 'post-run aggregate drift' grep -Eq '^WSL_DRIFT: [1-9]' "$tmp/wsl/aggregate.md"
check 'post-run PASS revoked' grep -q '| pass | BLOCKED |' "$tmp/wsl/aggregate.md"
git show HEAD:plugins/issue-workflow/tests/pass.sh >plugins/issue-workflow/tests/pass.sh
CLAUDE_ISSUE_VERIFY_TASK_PLATFORM=native bash "$runner" classify --tasks "$tmp/tasks.md" >"$tmp/native.class"
env -u CLAUDE_ISSUE_VERIFY_TASK_PLATFORM bash "$runner" classify --tasks "$tmp/tasks.md" >"$tmp/unset.class"
check 'unset classify unchanged' cmp -s "$tmp/native.class" "$tmp/unset.class"
STUB_DRIFT=1 invoke require-wsl "$tmp/drift"
check 'run drift blocked' grep -Rq '^Reason: wsl_snapshot_drift$' "$tmp/drift/tasks"
git show HEAD:plugins/issue-workflow/tests/pass.sh >plugins/issue-workflow/tests/pass.sh
for failure in launcher distro jq transfer exitfile; do
  case $failure in
    launcher) CLAUDE_ISSUE_WSL_GATE_LAUNCHER=missing-wsl.exe invoke require-wsl "$tmp/$failure"; reason=wsl_missing ;;
    distro) CLAUDE_ISSUE_WSL_DISTRO=Other invoke require-wsl "$tmp/$failure"; reason=distro_unavailable ;;
    jq) STUB_NO_JQ=1 invoke require-wsl "$tmp/$failure"; reason=jq_missing ;;
    transfer) STUB_BAD_TRANSFER=1 invoke require-wsl "$tmp/$failure"; reason=log_transfer_failed ;;
    exitfile) STUB_DROP_EXIT=1 invoke require-wsl "$tmp/$failure"; reason=log_transfer_failed ;;
  esac
  check "$failure blocks WSL" grep -q "^Reason: wsl_$reason$" "$tmp/$failure/tasks/pass.md"
  check "$failure no stage left" test -z "$(find "$STUB_ROOT/tmp" -maxdepth 1 \( -name 'iw-tasks.*' -o -name 'iw-tasks-tmp.*' \) -print)"
done
CLAUDE_ISSUE_WSL_GATE_LAUNCHER=missing-wsl.exe invoke wsl "$tmp/fallback"
check 'optional WSL native fallback' grep -q '^Fallback-Reason: wsl_missing$' "$tmp/fallback/tasks/pass.md"
check 'fallback platform native' grep -q '^Platform: native$' "$tmp/fallback/tasks/pass.md"
cat >"$tmp/smoke-tasks.md" <<'TASKS'
| Id | Criterion | Kind | Command | Depends | Mutates |
|---|---|---|---|---|---|
| pass | pass | test | bash plugins/issue-workflow/tests/pass.sh | - | no |
TASKS
tool="$plugin_root/tests/timing/wsl-tasks-ab.sh"
smoke_rc=0
bash "$tool" run --tasks "$tmp/smoke-tasks.md" --out "$tmp/smoke" --runs 3 --jobs 2 >"$tmp/smoke.log" 2>&1 || smoke_rc=$?
check 'A/B smoke exit' test "$smoke_rc" = 0
if ((smoke_rc == 0)); then
  check 'A/B smoke runs' jq -e '.runs_per_side==3 and (.native.total_wall_ms|length)==3 and (.wsl.total_wall_ms|length)==3' "$tmp/smoke/wsl-tasks-ab.json"
else cat "$tmp/smoke.log" >&2; fi
[[ $failures == 0 ]] || exit 1
printf 'test-verify-tasks-wsl: passed\n'
