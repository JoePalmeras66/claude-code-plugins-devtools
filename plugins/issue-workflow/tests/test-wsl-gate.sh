#!/usr/bin/env bash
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
  printf '%s\n' "$3"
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
  rc=0
  output=$(cd "$repo" && bash plugins/issue-workflow/scripts/wsl-gate.sh "$@" 2>&1) || rc=$?
  output=${output//$'\r'/}
}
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
  [[ -n $tree && -z $left ]] && pass || fail "$label left a staged directory: $left"
}
check_code() {
  local label=$1 want=$2
  [[ $rc -eq $want ]] && pass || fail "$label: exit $rc, expected $want: $output"
}
check_hint() {
  local label=$1 reason=$2 want=$3 hints
  hints=$(grep -c '^wsl-gate: ' <<<"$output" || true)
  if [[ $rc -eq $want && $hints -eq 1 && $output == *"wsl-gate: $reason; running the native parallel-gate.sh"* &&
        $output != *'wsl-gate: distro='* &&
        $output == *'parallel-gate: files='* && $output != *'WSL_GATE_TREE:'* ]]; then pass
  else fail "$label: unexpected fallback: exit $rc: $output"; fi
}

before_status=$(status_now)
before_index=$(index_hash)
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
[[ $output == *"distro=Ubuntu tree=$clean_tree exit=0 wall_ms="* ]] && pass || fail 'clean pass lacks final timing line'

printf '#!/usr/bin/env bash\nexit 1\n' >"$repo/plugins/issue-workflow/tests/test-a.sh"
printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/plugins/issue-workflow/tests/test-c.sh"
printf 'ignore me\n' >"$repo/ignored.txt"
dirty_status=$(status_now)
dirty_index=$(index_hash)
run
check_code 'dirty WSL failure' 1
[[ $output == *'FAIL plugins/issue-workflow/tests/test-a.sh'* ]] && pass || fail 'modified test-a.sh did not fail'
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
[[ $output == *"distro=Ubuntu tree=$dirty_tree exit=1 wall_ms="* ]] && pass || fail 'dirty failure lacks final timing line'

run --jobs 0
check_code 'parallel gate usage passthrough' 64
[[ $output == *'exit=64 wall_ms='* ]] && pass || fail 'usage passthrough lacks final exit line'
run --jobs 3
check_code '--jobs 3 with failing test' 1
[[ $output == *'jobs=3'* ]] && pass || fail '--jobs 3 did not reach gate summary'
grep -Fq -- '--exec bash -c' "$STUB_LOG" && pass || fail 'parallel gate call did not use --exec'
[[ -z $(grep -v -- ' --exec ' "$STUB_LOG" || true) ]] && pass || fail 'a WSL call ran without --exec'
[[ -z $(grep -v '^conv=\* ' "$STUB_LOG" || true) ]] && pass || fail 'a WSL call kept MSYS path conversion'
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

CLAUDE_ISSUE_WSL_GATE_LAUNCHER=wsl-gate-missing.exe run
check_hint 'missing launcher' 'wsl.exe not found' 0
CLAUDE_ISSUE_WSL_DISTRO=Unknown run
check_hint 'unknown distro' 'distro Unknown not available' 0
STUB_NO_JQ=1 run
check_hint 'missing jq' 'jq missing in distro Ubuntu' 0
printf '#!/usr/bin/env bash\nexit 1\n' >"$repo/plugins/issue-workflow/tests/test-a.sh"
CLAUDE_ISSUE_WSL_GATE_LAUNCHER=wsl-gate-missing.exe run
check_hint 'native failure passthrough' 'wsl.exe not found' 1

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
