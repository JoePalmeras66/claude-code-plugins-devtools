#!/usr/bin/env bash
# issue-workflow: windows-only (stub launcher tests Windows to WSL behavior)
# The WSL gate is exercised only in a temporary repository with a stub launcher.
set -euo pipefail

plugin_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
source_root=$(cd "$plugin_root/../.." && pwd)
command -v git >/dev/null 2>&1 || { echo 'test-wsl-gate: git is required' >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo 'test-wsl-gate: jq is required' >&2; exit 1; }

tmp=$(fixture_tmpdir claude-wsl-gate-test)
trap 'rm -rf -- "$tmp"' EXIT
repo=$tmp/repo
bin=$tmp/bin
mkdir -p "$repo/plugins/issue-workflow/scripts" "$repo/plugins/issue-workflow/tests" "$tmp/fake-root" "$bin"
cp "$plugin_root/scripts/"{wsl-gate.sh,parallel-gate.sh,config.sh,progress-note.sh,runner-events.sh} "$repo/plugins/issue-workflow/scripts/"
printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/plugins/issue-workflow/tests/test-a.sh"
printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/plugins/issue-workflow/tests/test-b.sh"
# The gate's MSYS conversion override must never reach a test (native fallback or WSL).
printf '#!/usr/bin/env bash\n[[ -z ${MSYS2_ARG_CONV_EXCL+x} ]]\n' >"$repo/plugins/issue-workflow/tests/test-msys.sh"
printf 'ignored.txt\n' >"$repo/.gitignore"
git -C "$repo" init -q
git -C "$repo" config user.name 'WSL Gate Test'
git -C "$repo" config user.email 'wsl-gate@example.invalid'
git -C "$repo" add -A
git -C "$repo" commit -qm fixture
older_commit=$(git -C "$repo" rev-parse HEAD)
cat >"$repo/plugins/issue-workflow/tests/test-b.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
git rev-parse 'HEAD^{tree}' >"$STUB_PROBE.tree"
git rev-parse HEAD^ >"$STUB_PROBE.parent"
git cat-file -e "$STUB_OLDER^{commit}"
git rev-parse "$STUB_OLDER^{commit}" >"$STUB_PROBE.older"
git status --porcelain >"$STUB_PROBE.status"
env | grep -E '^CLAUDE_ISSUE_(RUNNER|GATE)_' >"$STUB_PROBE.env" || true
EOF
git -C "$repo" add -A
git -C "$repo" commit -qm 'fixture history'
fixture_head=$(git -C "$repo" rev-parse HEAD)

cat >"$bin/wsl.exe" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'conv=%s %s\n' "${MSYS2_ARG_CONV_EXCL-unset}" "$*" >>"$STUB_LOG"
# Windows environment does not cross into WSL; staging uses the distro's temp dir.
unset MSYS2_ARG_CONV_EXCL
unset CLAUDE_ISSUE_RUNNER_EVENTS CLAUDE_ISSUE_RUNNER_EVENTS_DIR CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID
unset CLAUDE_ISSUE_GATE_ORDER CLAUDE_ISSUE_GATE_MAX_JOBS CLAUDE_ISSUE_GATE_PROFILE CLAUDE_ISSUE_GATE_PROFILE_MAX_AGE_DAYS
export TMPDIR="$STUB_ROOT/tmp"
mkdir -p "$TMPDIR"
[[ $# -ge 4 && $1 == -d && -n $2 ]] || exit 64
distro=$2
shift 2
cd_dir=
if [[ ${1-} == --cd ]]; then
  [[ $# -ge 3 && -n $2 ]] || exit 64
  cd_dir=$2
  shift 2
fi
[[ $# -ge 2 ]] || exit 64
case $1 in --exec|--) launcher_mode=$1 ;; *) exit 64 ;; esac
shift
[[ $distro == "${STUB_DISTRO:-Ubuntu}" ]] || exit 1
map_path() {
  local value=$1
  if [[ $value == /root/* ]]; then value="$STUB_ROOT$value"; fi
  printf '%s' "$value"
}
if [[ -n $cd_dir ]]; then
  cd_dir=$(map_path "$cd_dir")
  mkdir -p "$cd_dir"
  cd "$cd_dir"
fi
if [[ $# -eq 1 && $1 == true ]]; then exit 0; fi
if [[ $1 == command && ${2-} == -v ]]; then
  [[ $# -eq 3 ]] || exit 64
  [[ ${STUB_NO_JQ:-} == 1 && $3 == jq ]] && exit 1
  command -v "$3"
  exit $?
fi
if [[ $1 == sh && ${2-} == -c && ${!#} == jq && ${STUB_NO_JQ:-} == 1 ]]; then exit 1; fi
if [[ $1 == wslpath && ${2-} == -a && $# -eq 3 ]]; then
  printf 'wslpath %s\n' "$3" >>"$STUB_LOG"
  [[ $3 != *untranslatable* ]] || exit 1
  if [[ $3 == */objects ]]; then
    printf '%s\n' "$3"
  else
    path=$3
    if command -v cygpath >/dev/null 2>&1; then path=$(cygpath -u "$path"); fi
    printf '%s/.\n' "$path"
  fi
  exit 0
fi
cmd=$(map_path "$1")
shift
args=()
previous=
for arg in "$@"; do
  mapped=$(map_path "$arg")
  [[ $cmd == tar && $previous == -C ]] && mkdir -p "$mapped"
  args+=("$mapped")
  previous=$arg
done
if [[ $launcher_mode == --exec || $cmd == git ]]; then
  exec "$cmd" "${args[@]}"
fi
joined="$cmd ${args[*]}"
exec bash -c "$joined"
EOF
chmod +x "$bin/wsl.exe"
export CLAUDE_ISSUE_WSL_GATE_LAUNCHER="$bin/wsl.exe"
export CLAUDE_ISSUE_RUNNER_EVENTS=off STUB_ROOT="$tmp/fake-root" STUB_LOG="$tmp/stub.log"
export STUB_PROBE="$tmp/staged-probe" STUB_OLDER="$older_commit"
unset STUB_DISTRO STUB_NO_JQ CLAUDE_ISSUE_WSL_DISTRO || true

checks=0
failures=0
pass() { checks=$((checks+1)); }
fail() { printf 'FAIL: %s\n' "$*" >&2; failures=$((failures+1)); }
check() { local name=$1; shift; if "$@"; then pass; else fail "$name"; fi; }
run() {
  local distro_tmp_before
  distro_tmp_before=$(count_distro_tmp)
  rc=0
  output=$(cd "$repo" && TMPDIR="$tmp/win-tmp" bash plugins/issue-workflow/scripts/wsl-gate.sh "$@" 2>&1) || rc=$?
  output=${output//$'\r'/}
  [[ $(count_distro_tmp) -eq $distro_tmp_before ]] && pass || fail 'gate run left distro parallel-gate temp'
}
mkdir -p "$tmp/win-tmp" "$tmp/fake-root/tmp"
count_distro_tmp() { find "$tmp/fake-root/tmp" -maxdepth 1 -name 'parallel-gate*' | wc -l; }
count_win_logs() { find "$tmp/win-tmp" -maxdepth 1 -name 'wsl-gate-logs.*' | wc -l; }
to_win() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s\n' "$1"; fi; }
to_unix() { if command -v cygpath >/dev/null 2>&1; then cygpath -u "$1"; else printf '%s\n' "$1"; fi; }
tree_from_output() { sed -n 's/^WSL_GATE_TREE: //p' <<<"$output" | sed -n 1p; }
index_hash() { git -C "$repo" hash-object "$(git -C "$repo" rev-parse --git-path index)"; }
status_now() { git -C "$repo" status --porcelain; }
check_unchanged() {
  local label=$1 status=$2 hash=$3
  [[ $(status_now) == "$status" && $(index_hash) == "$hash" ]] && pass || fail "$label changed the real index or status"
}
check_cleanup() {
  local label=$1 tree=$2
  local left
  left=$(compgen -G "$tmp/fake-root/tmp/iw-gate.$tree.*" || true)
  left+=$(compgen -G "$tmp/fake-root/tmp/iw-gate-tmp.$tree.*" || true)
  [[ -n $tree && -z $left ]] && pass || fail "$label left a staged directory: $left"
}
check_code() {
  local label=$1 want=$2
  [[ $rc -eq $want ]] && pass || fail "$label: exit $rc, expected $want: $output"
}
check_hint() {
  local label=$1 reason=$2 want=$3 hints before_tmp=$4 before_logs=$5
  hints=$(grep -c '^wsl-gate: ' <<<"$output" || true)
  if [[ $rc -eq $want && $hints -eq 1 && $output == *"wsl-gate: $reason; running the native parallel-gate.sh"* &&
        $output != *'wsl-gate: distro='* &&
        $output == *'parallel-gate: files='* && $output != *'WSL_GATE_TREE:'* &&
        $(count_distro_tmp) -eq $before_tmp && $(count_win_logs) -eq $before_logs ]]; then pass
  else fail "$label: unexpected fallback: exit $rc: $output"; fi
}

before_status=$(status_now)
before_index=$(index_hash)
before_tmp=$(count_distro_tmp)
run
check_code 'clean WSL pass' 0
[[ $output == *'failed=0'* ]] && pass || fail 'clean pass lacks failed=0 summary'
clean_tree=$(tree_from_output)
[[ $clean_tree =~ ^[0-9a-f]{40}$ ]] && pass || fail "invalid clean tree: $clean_tree"
[[ $(cat "$STUB_PROBE.tree") == "$clean_tree" ]] && pass || fail 'staged HEAD tree differs from WSL_GATE_TREE'
[[ $(cat "$STUB_PROBE.parent") == "$fixture_head" ]] && pass || fail 'staged HEAD parent differs from fixture HEAD'
[[ $(cat "$STUB_PROBE.older") == "$older_commit" ]] && pass || fail 'older fixture commit is not resolvable'
[[ -f $STUB_PROBE.status && ! -s $STUB_PROBE.status ]] && pass || fail 'staged repo status is not clean'
check_unchanged 'clean pass' "$before_status" "$before_index"
check_cleanup 'clean pass' "$clean_tree"
[[ $(count_distro_tmp) -eq $before_tmp ]] && pass || fail 'clean pass left distro parallel-gate temp'
[[ $output == *"distro=Ubuntu tree=$clean_tree exit=0 wall_ms="* ]] && pass || fail 'clean pass lacks final timing line'

# Runner settings are passed explicitly into the distro only when supplied.
unset CLAUDE_ISSUE_RUNNER_EVENTS CLAUDE_ISSUE_RUNNER_EVENTS_DIR CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID
unset CLAUDE_ISSUE_GATE_ORDER CLAUDE_ISSUE_GATE_MAX_JOBS CLAUDE_ISSUE_GATE_PROFILE CLAUDE_ISSUE_GATE_PROFILE_MAX_AGE_DAYS
: >"$STUB_LOG"
before_tmp=$(count_distro_tmp)
run
check_code 'unset runner variables' 0
[[ ! -s $STUB_PROBE.env ]] && pass || fail 'unset runner variables reached WSL'
! grep -q 'CLAUDE_ISSUE_RUNNER_' "$STUB_LOG" && pass || fail 'unset runner variables appeared in launcher argv'
! grep -q 'CLAUDE_ISSUE_GATE_' "$STUB_LOG" && pass || fail 'unset gate variables appeared in launcher argv'
[[ $(count_distro_tmp) -eq $before_tmp ]] && pass || fail 'unset runner run left distro temp'

export CLAUDE_ISSUE_RUNNER_EVENTS=off
before_tmp=$(count_distro_tmp)
run
check_code 'events off' 0
[[ $output != *'parallel-gate: events='* ]] && pass || fail 'events off printed an events line'
grep -Fxq 'CLAUDE_ISSUE_RUNNER_EVENTS=off' "$STUB_PROBE.env" && pass || fail 'events off did not reach WSL'
[[ $(count_distro_tmp) -eq $before_tmp ]] && pass || fail 'events off left distro temp'

export CLAUDE_ISSUE_RUNNER_EVENTS=on CLAUDE_ISSUE_RUNNER_EVENTS_DIR="$tmp/win-events"
before_tmp=$(count_distro_tmp)
run
check_code 'explicit events directory' 0
event_dir=$(sed -n 's/^parallel-gate: events=\([^ ]*\) timing=.*/\1/p' <<<"$output")
event_dir_unix=$(to_unix "$event_dir")
[[ $event_dir == "$(to_win "$tmp/win-events")"/parallel-gate-* && -f $event_dir_unix/run.jsonl && -f $event_dir_unix/timing.json ]] && pass || fail 'events directory lacks run and timing files'
[[ $output != *'/./'* ]] && pass || fail 'events output kept WSL path spelling'
grep -Fxq "CLAUDE_ISSUE_RUNNER_EVENTS_DIR=$tmp/win-events/." "$STUB_PROBE.env" && pass || fail 'events directory was not translated'
grep -Fq "wslpath $(to_win "$tmp/win-events")" "$STUB_LOG" && pass || fail 'events directory did not use wslpath'
[[ $(count_distro_tmp) -eq $before_tmp ]] && pass || fail 'events directory run left distro temp'

export CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID=parent-397
before_tmp=$(count_distro_tmp)
run
check_code 'parent run ID' 0
event_dir=$(sed -n 's/^parallel-gate: events=\([^ ]*\) timing=.*/\1/p' <<<"$output")
event_dir_unix=$(to_unix "$event_dir")
[[ -f $event_dir_unix/run.jsonl ]] && jq -e 'select(.event == "RUN_START" and .parent_run_id == "parent-397")' "$event_dir_unix/run.jsonl" >/dev/null && pass || fail 'RUN_START lacks parent run ID'
[[ $(count_distro_tmp) -eq $before_tmp ]] && pass || fail 'parent ID run left distro temp'
unset CLAUDE_ISSUE_RUNNER_EVENTS_DIR CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID

# Gate order, worker cap and profile settings reach the distro only when supplied.
export CLAUDE_ISSUE_RUNNER_EVENTS=off CLAUDE_ISSUE_GATE_ORDER=lpt CLAUDE_ISSUE_GATE_MAX_JOBS=3
export CLAUDE_ISSUE_GATE_PROFILE="$tmp/gate-profile.json" CLAUDE_ISSUE_GATE_PROFILE_MAX_AGE_DAYS=7
: >"$STUB_LOG"
before_tmp=$(count_distro_tmp)
run
check_code 'gate variables' 0
grep -Fxq 'CLAUDE_ISSUE_GATE_ORDER=lpt' "$STUB_PROBE.env" && pass || fail 'gate order did not reach WSL'
grep -Fxq 'CLAUDE_ISSUE_GATE_MAX_JOBS=3' "$STUB_PROBE.env" && pass || fail 'gate worker cap did not reach WSL'
grep -Fxq 'CLAUDE_ISSUE_GATE_PROFILE_MAX_AGE_DAYS=7' "$STUB_PROBE.env" && pass || fail 'gate profile age did not reach WSL'
grep -Fxq "CLAUDE_ISSUE_GATE_PROFILE=$tmp/gate-profile.json/." "$STUB_PROBE.env" && pass || fail 'gate profile was not translated'
grep -Fq "wslpath $(to_win "$tmp/gate-profile.json")" "$STUB_LOG" && pass || fail 'gate profile did not use wslpath'
grep -Fq 'CLAUDE_ISSUE_GATE_MAX_JOBS=3' "$STUB_LOG" && pass || fail 'gate worker cap missing from launcher argv'
[[ $(count_distro_tmp) -eq $before_tmp ]] && pass || fail 'gate variables run left distro temp'

unset CLAUDE_ISSUE_GATE_ORDER CLAUDE_ISSUE_GATE_MAX_JOBS CLAUDE_ISSUE_GATE_PROFILE_MAX_AGE_DAYS
export CLAUDE_ISSUE_GATE_PROFILE="$tmp/untranslatable/gate-profile.json"
: >"$STUB_LOG"
run
check_code 'untranslatable gate profile' 0
! grep -q '^CLAUDE_ISSUE_GATE_' "$STUB_PROBE.env" && pass || fail 'untranslatable profile or unset gate variables reached WSL'
grep -Fq 'wslpath ' "$STUB_LOG" && ! grep -q 'CLAUDE_ISSUE_GATE_' <(grep -v '^wslpath ' "$STUB_LOG") && pass || fail 'untranslatable profile appeared in launcher argv'
[[ $output != *'staging failed'* ]] && pass || fail 'untranslatable profile failed staging'
unset CLAUDE_ISSUE_GATE_PROFILE

printf '#!/usr/bin/env bash\necho wsl-gate-fail-marker\nexit 1\n' >"$repo/plugins/issue-workflow/tests/test-a.sh"
printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/plugins/issue-workflow/tests/test-c.sh"
printf 'ignore me\n' >"$repo/ignored.txt"
dirty_status=$(status_now)
dirty_index=$(index_hash)
before_tmp=$(count_distro_tmp)
CLAUDE_ISSUE_RUNNER_EVENTS=on run
check_code 'dirty WSL failure' 1
[[ $output == *'FAIL plugins/issue-workflow/tests/test-a.sh'* ]] && pass || fail 'modified test-a.sh did not fail'
fail_log=$(sed -n 's/^FAIL plugins\/issue-workflow\/tests\/test-a.sh .* log=\(.*\)$/\1/p' <<<"$output")
fail_event_dir=$(sed -n 's/^parallel-gate: events=\([^ ]*\) timing=.*/\1/p' <<<"$output")
fail_log_unix=$(to_unix "$fail_log")
[[ $fail_log == "$(to_win "$tmp/win-tmp")"/wsl-gate-logs.*/* && $fail_log != *'/./'* && $fail_log != "$tmp/fake-root"/* && -r $fail_log_unix ]] && pass || fail 'FAIL log is not Windows readable'
[[ -n $fail_log ]] && grep -Fq 'wsl-gate-fail-marker' "$fail_log_unix" && pass || fail 'FAIL log lacks fixture output'
[[ $fail_event_dir == "${fail_log%/*}/events"/parallel-gate-* ]] && pass || fail 'default events dir is outside kept logs'
dirty_tree=$(tree_from_output)
[[ $dirty_tree =~ ^[0-9a-f]{40}$ ]] && pass || fail "invalid dirty tree: $dirty_tree"
for name in a c; do
  path="plugins/issue-workflow/tests/test-$name.sh"
  blob=$(git -C "$repo" hash-object "$repo/$path")
  listed=$(git -C "$repo" ls-tree "$dirty_tree" "$path")
  [[ $listed == *"$blob"* ]] && pass || fail "$path missing or wrong in snapshot"
done
[[ -z $(git -C "$repo" ls-tree "$dirty_tree" ignored.txt) ]] && pass || fail 'ignored.txt entered snapshot'
check_unchanged 'dirty failure' "$dirty_status" "$dirty_index"
check_cleanup 'dirty failure' "$dirty_tree"
[[ $(count_distro_tmp) -eq $before_tmp ]] && pass || fail 'dirty failure left distro parallel-gate temp'
[[ $output == *"distro=Ubuntu tree=$dirty_tree exit=1 wall_ms="* ]] && pass || fail 'dirty failure lacks final timing line'

run --jobs 0
check_code 'parallel gate usage passthrough' 64
[[ $output == *'exit=64 wall_ms='* ]] && pass || fail 'usage passthrough lacks final exit line'
run --jobs 3
check_code '--jobs 3 with failing test' 1
[[ $output == *'jobs=3'* ]] && pass || fail '--jobs 3 did not reach gate summary'
grep -E -- '--exec env .* bash -c ' "$STUB_LOG" >/dev/null && pass || fail 'parallel gate call did not use --exec env'
[[ -z $(grep '^conv=' "$STUB_LOG" | grep -v -- ' --exec ' || true) ]] && pass || fail 'a WSL call ran without --exec'
[[ -z $(grep '^conv=' "$STUB_LOG" | grep -v '^conv=\* ' || true) ]] && pass || fail 'a WSL call kept MSYS path conversion'
! grep -q '/root' "$STUB_LOG" && pass || fail 'staging still assumes /root'
grep -q -- '--jobs 3' "$STUB_LOG" && pass || fail '--jobs 3 absent from stub argv log'
run --bogus
check_code 'wsl-gate unknown argument' 64
[[ $output == *'usage: wsl-gate.sh'* && $output != *'WSL_GATE_TREE:'* ]] && pass || fail 'unknown argument did not stop before snapshot'

printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/plugins/issue-workflow/tests/test-a.sh"
export CLAUDE_ISSUE_WSL_DISTRO=Other STUB_DISTRO=Other
run
check_code 'alternate distro' 0
[[ $output == *'WSL_GATE_TREE:'* && $output == *'distro=Other tree='* ]] && pass || fail 'alternate distro skipped WSL'
grep -q -- '-d Other' "$STUB_LOG" && pass || fail 'alternate distro absent from stub log'
unset CLAUDE_ISSUE_WSL_DISTRO STUB_DISTRO

before_tmp=$(count_distro_tmp); before_logs=$(count_win_logs)
CLAUDE_ISSUE_WSL_GATE_LAUNCHER=wsl-gate-missing.exe run
check_hint 'missing launcher' 'wsl.exe not found' 0 "$before_tmp" "$before_logs"
before_tmp=$(count_distro_tmp); before_logs=$(count_win_logs)
CLAUDE_ISSUE_WSL_DISTRO=Unknown run
check_hint 'unknown distro' 'distro Unknown not available' 0 "$before_tmp" "$before_logs"
before_tmp=$(count_distro_tmp); before_logs=$(count_win_logs)
STUB_NO_JQ=1 run
check_hint 'missing jq' 'jq missing in distro Ubuntu' 0 "$before_tmp" "$before_logs"
printf '#!/usr/bin/env bash\nexit 1\n' >"$repo/plugins/issue-workflow/tests/test-a.sh"
before_tmp=$(count_distro_tmp); before_logs=$(count_win_logs)
CLAUDE_ISSUE_WSL_GATE_LAUNCHER=wsl-gate-missing.exe run
check_hint 'native failure passthrough' 'wsl.exe not found' 1 "$before_tmp" "$before_logs"

grep -Fq 'wsl-gate-logs.' "$plugin_root/scripts/wsl-gate.sh" && pass || fail 'wsl-gate header lacks kept logs'
grep -Fq 'CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID' "$plugin_root/scripts/wsl-gate.sh" && pass || fail 'wsl-gate header lacks parent ID'
grep -Fq 'wsl-gate-logs.' "$plugin_root/README.md" && pass || fail 'README lacks kept logs'
grep -Fq 'CLAUDE_ISSUE_RUNNER_PARENT_RUN_ID' "$plugin_root/README.md" && pass || fail 'README lacks parent ID'

settings="$source_root/.claude/settings.json"
verify=$(jq -r '.env.CLAUDE_ISSUE_VERIFY_CMD' "$settings")
parallel=$(jq -r '.env.CLAUDE_ISSUE_VERIFY_PARALLEL_CMD' "$settings")
pattern=$(jq -r '.env.CLAUDE_ISSUE_BUILD_PATTERN' "$settings")
[[ $parallel == 'bash plugins/issue-workflow/scripts/wsl-gate.sh' ]] && pass || fail 'settings parallel command'
[[ $verify == 'for t in plugins/issue-workflow/tests/test-*.sh; do bash "$t" || exit 1; done' ]] && pass || fail 'settings serial command changed'
grep -Eq "$pattern" <<<'bash plugins/issue-workflow/scripts/wsl-gate.sh' && pass || fail 'build pattern misses wsl-gate.sh'
grep -Fq 'Parallel verification command: `bash plugins/issue-workflow/scripts/wsl-gate.sh`' "$source_root/CLAUDE.md" && pass || fail 'CLAUDE.md command'
export CLAUDE_ISSUE_VERIFY_CMD="$verify" CLAUDE_ISSUE_VERIFY_PARALLEL_CMD="$parallel"
hook="$source_root/plugins/issue-workflow/scripts/hooks/deny-full-gate.sh"
for command_line in "$parallel" "bash plugins/issue-workflow/scripts/run-quiet.sh gate.log $parallel"; do
  hook_rc=0
  bash "$hook" --command "$command_line" >/dev/null 2>&1 || hook_rc=$?
  [[ $hook_rc -eq 2 ]] && pass || fail "hook allowed gate: $command_line (exit $hook_rc)"
done
hook_rc=0
bash "$hook" --command 'bash plugins/issue-workflow/tests/test-wsl-gate.sh' >/dev/null 2>&1 || hook_rc=$?
[[ $hook_rc -eq 0 ]] && pass || fail "hook blocked focused test (exit $hook_rc)"

if ((failures)); then printf 'test-wsl-gate: %d failed, %d passed\n' "$failures" "$checks" >&2; exit 1; fi
printf 'test-wsl-gate: %d checks passed\n' "$checks"
