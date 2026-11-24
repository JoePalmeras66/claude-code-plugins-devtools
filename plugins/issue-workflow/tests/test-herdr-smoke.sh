#!/usr/bin/env bash
# Smoke test of the Herdr scripts against a REAL Herdr (opt-in, local only). It
# starts a throw-away named session server (`herdr --session iw-smoke-<pid>
# server`), points the boundary at it with CLAUDE_ISSUE_HERDR_SESSION, and runs
# the context lifecycle on a temporary repository: probe, work-packages.sh
# create, herdr-context.sh open/resolve, a command in the opened pane proving
# that Herdr sits in the git worktree, close, cleanup, and finally stops the
# server. Herdr's `agent start` only knows real agent kinds (claude, codex,
# gemini, ...; there is no plain-shell kind), so the agent lifecycle
# (herdr-agent.sh start/prompt/wait/observe) runs only when both
# CLAUDE_ISSUE_HERDR_SMOKE_CLAUDE=1 is set and `claude` is on the PATH; a
# startup dialog (workspace trust) is reported, never answered.
#
# CLAUDE_ISSUE_HERDR_SMOKE_KINDS="<kind> <kind>" additionally runs the opt-in
# multi-kind protocol: it needs the Herdr profile capability, two gate-free
# workflow roles whose profiles resolve to those two kinds and both runtime
# binaries on the PATH, and prints the missing prerequisite instead of running
# when one of them is absent. It never answers a dialog and never writes the
# user's Herdr configuration directory.
#
# Skips (exit 0, one line) unless CLAUDE_ISSUE_HERDR_SMOKE=1, jq and a Herdr
# binary (CLAUDE_ISSUE_HERDR_BIN or `herdr` on the PATH) are available, so CI
# runs it without a Herdr. Run locally:
#   CLAUDE_ISSUE_HERDR_SMOKE=1 CLAUDE_ISSUE_HERDR_BIN=~/.herdr/packages/standalone/current/herdr.exe \
#     bash plugins/issue-workflow/tests/test-herdr-smoke.sh
# issue-workflow: serial-only (drives a real Herdr server)
# issue-workflow: windows-only (starts a real Herdr server on Windows)
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
cd "$plugin_root"
scripts="$plugin_root/scripts"

skip() { echo "herdr smoke skipped: $*"; exit 0; }
[[ "${CLAUDE_ISSUE_HERDR_SMOKE:-}" == 1 ]] || skip "set CLAUDE_ISSUE_HERDR_SMOKE=1 to run it against a real Herdr"
jq --version >/dev/null 2>&1 || skip "jq is not available"
if [[ -n "${CLAUDE_ISSUE_HERDR_BIN:-}" ]]; then
  [[ -x "$CLAUDE_ISSUE_HERDR_BIN" ]] || skip "CLAUDE_ISSUE_HERDR_BIN is not executable: $CLAUDE_ISSUE_HERDR_BIN"
  bin="$CLAUDE_ISSUE_HERDR_BIN"
else
  bin="$(command -v herdr || true)"
  [[ -n "$bin" ]] || skip "no herdr on the PATH and CLAUDE_ISSUE_HERDR_BIN is unset"
fi

tmp="$(fixture_tmpdir claude-herdr-smoke)"
session="iw-smoke-$$"
export CLAUDE_ISSUE_HERDR_SESSION="$session"
export CLAUDE_ISSUE_HERDR_BIN="$bin"

server_pid=""
cleanup() {
  local rc=$?
  set +e
  "$bin" --session "$session" server stop >/dev/null 2>&1
  [[ -z "$server_pid" ]] || { kill "$server_pid" >/dev/null 2>&1; wait "$server_pid" 2>/dev/null; }
  if "$bin" --session "$session" status --json 2>/dev/null | jq -e '.server.running == true' >/dev/null 2>&1; then
    echo "smoke: the session server $session is still running after stop" >&2
    rc=1
  fi
  rm -rf "$tmp"
  exit "$rc"
}
trap cleanup EXIT

fail() { echo "smoke: $*" >&2; exit 1; }
call() { bash "$scripts/herdr.sh" call "$@"; }

# A throw-away named session server; nothing here touches the user's default session.
"$bin" --session "$session" server >"$tmp/server.log" 2>&1 </dev/null &
server_pid=$!
for _ in $(seq 1 30); do
  if "$bin" --session "$session" status --json 2>/dev/null | jq -e '.server.running == true' >/dev/null 2>&1; then break; fi
  sleep 1
done
probe="$(bash "$scripts/herdr.sh" probe)"
printf '%s' "$probe" | jq -e '.server == true and (.version | type == "string")' >/dev/null || fail "probe must see the session server: $probe"
echo "smoke: probe $probe"

# Temporary repository with one package worktree from work-packages.sh.
repo="$tmp/repo"
git -c init.defaultBranch=master init -q "$repo"
git -C "$repo" config user.email test@example.com
git -C "$repo" config user.name test
git -C "$repo" config core.autocrlf false
git -C "$repo" config commit.gpgsign false
printf 'a\n' >"$repo/a.txt"
printf '.claude/worktrees/workflow/\n.claude/worktrees/\n' >"$repo/.gitignore"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
git -C "$repo" switch -q -c issue/9-topic
(cd "$repo" && bash "$scripts/work-packages.sh" create 9 HEAD a >/dev/null)
root="$(git -C "$repo" rev-parse --show-toplevel)"
wp_a="$root/.claude/worktrees/issue-9/wp-a"
records="$repo/.claude/worktrees/workflow/issue-9/herdr"

# Context lifecycle against the real Herdr: open (worktree open), resolve (workspace get), the
# pane's shell runs inside the git worktree, close (workspace close), cleanup is a no-op.
export CLAUDE_ISSUE_HERDR_TRUST_REPOSITORY=1
record="$(cd "$repo" && bash "$scripts/herdr-context.sh" open 9 wp-a)" || fail "herdr-context.sh open failed"
echo "smoke: opened $record"
ws="$(printf '%s' "$record" | jq -r '.workspaceId')"
pane="$(printf '%s' "$record" | jq -r '.paneId')"
[[ "$(printf '%s' "$record" | jq -r '.kind + " " + .branch')" == "worktree issue/9-wp-a" && -n "$ws" && "$pane" != null ]] || fail "record must name the workspace, pane and branch: $record"
(cd "$repo" && bash "$scripts/herdr-context.sh" resolve 9 wp-a >/dev/null) || fail "resolve must find the live context"
resolved="$(cd "$repo" && bash "$scripts/herdr-context.sh" open 9 wp-a)" || fail "a second open must resolve the live context"
[[ "$(printf '%s' "$resolved" | jq -r '.workspaceId')" == "$ws" ]] || fail "a second open must reuse the workspace: $resolved"

marker="iw-smoke-marker-$$"
call pane run "$pane" "git rev-parse --abbrev-ref HEAD; echo $marker" >/dev/null || fail "pane run failed"
found=""
for _ in $(seq 1 30); do
  text="$(call pane read "$pane" --source recent-unwrapped --lines 100 | jq -r '.read.text // ""' | tr -d '\r')"
  if [[ "$text" == *"$marker"* ]]; then found="$text"; break; fi
  sleep 1
done
[[ -n "$found" ]] || fail "the marker never appeared in the pane output"
printf '%s' "$found" | grep -F 'issue/9-wp-a' >/dev/null || fail "the pane's shell must run inside the package worktree (expected issue/9-wp-a in: $found)"
echo "smoke: pane $pane runs on issue/9-wp-a"

# Optional agent lifecycle with a real `claude` (opt-in: it needs credentials and may show a
# workspace trust dialog, which is reported and never answered).
if [[ "${CLAUDE_ISSUE_HERDR_SMOKE_CLAUDE:-}" == 1 ]] && command -v claude >/dev/null 2>&1; then
  export CLAUDE_PLUGIN_ROOT="$plugin_root"
  set +e
  started="$(cd "$repo" && bash "$scripts/herdr-agent.sh" start 9 wp-a --role issue-implementer --timeout 90000 2>"$tmp/start.err")"
  rc=$?
  set -e
  case "$rc" in
    0)
      echo "smoke: agent started $(printf '%s' "$started" | jq -c '{agent: .agent.name, status: .agent.agent_status}')"
      printf 'Reply with exactly the word SMOKE_OK and nothing else. Do not run any tool.\nSecond line of the prompt.\n' >"$tmp/prompt.md"
      set +e
      prompted="$(cd "$repo" && bash "$scripts/herdr-agent.sh" prompt 9 wp-a --file "$tmp/prompt.md" --wait-timeout 60000 2>"$tmp/prompt.err")"
      rc=$?
      set -e
      echo "smoke: prompt exit $rc $prompted $(cat "$tmp/prompt.err")"
      [[ $rc -eq 0 || $rc -eq 7 || $rc -eq 8 ]] || fail "prompt ended with $rc"
      set +e
      (cd "$repo" && bash "$scripts/herdr-agent.sh" wait 9 wp-a --timeout 120000 >"$tmp/wait.out" 2>&1)
      echo "smoke: wait exit $? $(cat "$tmp/wait.out")"
      observed="$(cd "$repo" && bash "$scripts/herdr-agent.sh" observe 9 wp-a --lines 300 2>"$tmp/observe.err")"
      rc=$?
      set -e
      echo "smoke: observe exit $rc $(printf '%s' "$observed" | jq -c '{status, delivered, interactive}' 2>/dev/null || printf '%s' "$observed")"
      echo "smoke: marker visible in pane read: $(printf '%s' "$observed" | jq -r '.delivered' 2>/dev/null)"
      grep -Fq 'SMOKE_OK' "$records/wp-a.output.txt" && echo "smoke: the agent answered SMOKE_OK" || echo "smoke: SMOKE_OK not (yet) in the pane output"
      ;;
    5)
      echo "smoke: agent start reported a startup dialog (startup_blocked) — not answered: $(cat "$tmp/start.err")"
      echo "smoke: pane shows: $(call agent read iw9-wp-a --source recent-unwrapped --lines 40 | jq -r '.read.text' | tail -n 15)"
      ;;
    *) fail "agent start failed with $rc: $(cat "$tmp/start.err")" ;;
  esac
else
  echo "smoke: agent lifecycle skipped (set CLAUDE_ISSUE_HERDR_SMOKE_CLAUDE=1 with claude on the PATH)"
fi

# Opt-in multi-kind protocol (ISSUE-020): prove against a REAL Herdr that the roles of one workflow
# can run on two different agent kinds at the same time. What it needs, and what it prints when one
# of them is missing, so that a skip always names its reason:
#   1. CLAUDE_ISSUE_HERDR_SMOKE_KINDS="<kind> <kind>" - the two agent kinds to try, opt-in like the
#      rest of this test; without it nothing of this block runs.
#   2. The Herdr plugin `issue-workflow.profiles` installed AND enabled (`herdr.sh probe` reports it
#      under `.profiles`), because it is the only resolver of a role's runtime.
#   3. Two gate-free workflow roles whose profiles resolve to those two kinds (`herdr.sh profile
#      resolve <role>`). Gate-free on purpose: a role that declares gates needs the machine owner's
#      `gates = hooks` assertion, which this test must not add.
#   4. The runtime binary of each kind on the PATH, because Herdr starts a real process.
# It then starts ONE throw-away agent per kind, each in its own role context on the temporary
# repository, reads the kind back from the context record and closes the context again. It never
# answers a dialog (a startup dialog is reported and the context is closed) and it never writes the
# user's Herdr configuration directory: the profiles it reads are the ones the owner already wrote.
multi_kind_skip() { echo "smoke: multi-kind protocol skipped — $*"; }
run_multi_kind() {
  local kinds_raw="${CLAUDE_ISSUE_HERDR_SMOKE_KINDS:-}" kind role short bin_of_kind picked_role picked_kind
  local -a kinds=() picked_roles=() picked_kinds=()
  local -A short_of=(
    [issue-selector]=sel [work-package-planner]=wpp [implementation-merger]=merge
    [acceptance-verifier]=verify [implementation-fixer]=fix [issue-close]=close
  )
  [[ -n "$kinds_raw" ]] || { multi_kind_skip 'set CLAUDE_ISSUE_HERDR_SMOKE_KINDS="<kind> <kind>" to run it'; return 0; }
  read -r -a kinds <<<"$kinds_raw"
  [[ "${#kinds[@]}" -ge 2 ]] || { multi_kind_skip "CLAUDE_ISSUE_HERDR_SMOKE_KINDS needs two different kinds, got '$kinds_raw'"; return 0; }
  [[ "${kinds[0]}" != "${kinds[1]}" ]] || { multi_kind_skip "the two kinds must differ, got '$kinds_raw'"; return 0; }
  printf '%s' "$probe" | jq -e '.profiles.installed == true and .profiles.enabled == true' >/dev/null 2>&1 \
    || { multi_kind_skip "the Herdr plugin issue-workflow.profiles is not installed or not enabled: $(printf '%s' "$probe" | jq -c '.profiles')"; return 0; }
  local profiles_json
  profiles_json="$(cd "$repo" && bash "$scripts/roles.sh" profiles 2>/dev/null || true)"
  [[ -n "$profiles_json" ]] || { multi_kind_skip 'roles.sh profiles returned nothing'; return 0; }
  for kind in "${kinds[0]}" "${kinds[1]}"; do
    picked_role=""
    for role in "${!short_of[@]}"; do
      [[ "$(printf '%s' "$profiles_json" | jq -r --arg r "$role" '.profiles[$r].kind // ""' | tr -d '\r')" == "$kind" ]] || continue
      picked_role="$role"
      break
    done
    [[ -n "$picked_role" ]] || { multi_kind_skip "no gate-free workflow role resolves to kind '$kind' — configure one [profile <role>] with kind = $kind"; return 0; }
    bin_of_kind="$(command -v "$kind" || true)"
    [[ -n "$bin_of_kind" ]] || { multi_kind_skip "the runtime binary '$kind' is not on the PATH"; return 0; }
    picked_roles+=("$picked_role")
    picked_kinds+=("$kind")
  done
  local i rc started short_ctx
  for i in 0 1; do
    role="${picked_roles[$i]}"
    picked_kind="${picked_kinds[$i]}"
    short_ctx="${short_of[$role]}"
    (cd "$repo" && bash "$scripts/herdr-context.sh" open 9 "role-$short_ctx" >/dev/null) \
      || fail "multi-kind: opening role-$short_ctx failed"
    set +e
    started="$(cd "$repo" && bash "$scripts/herdr-agent.sh" start 9 "role-$short_ctx" --role "$role" --timeout 90000 2>"$tmp/mk-$short_ctx.err")"
    rc=$?
    set -e
    case "$rc" in
      0)
        [[ "$(jq -r '.agentKind' "$repo/.claude/worktrees/workflow/issue-9/herdr/role-$short_ctx.json" | tr -d '\r')" == "$picked_kind" ]] \
          || fail "multi-kind: $role must have started on kind $picked_kind: $(cat "$repo/.claude/worktrees/workflow/issue-9/herdr/role-$short_ctx.json")"
        echo "smoke: multi-kind started $role on kind $picked_kind $(printf '%s' "$started" | jq -c '{agent: .agent.name, status: .agent.agent_status}')"
        ;;
      5) echo "smoke: multi-kind $role on kind $picked_kind reported a startup dialog — not answered: $(cat "$tmp/mk-$short_ctx.err")" ;;
      *) fail "multi-kind: starting $role on kind $picked_kind failed with $rc: $(cat "$tmp/mk-$short_ctx.err")" ;;
    esac
    (cd "$repo" && bash "$scripts/herdr-context.sh" close 9 "role-$short_ctx" >/dev/null) \
      || fail "multi-kind: closing role-$short_ctx failed"
    [[ ! -f "$repo/.claude/worktrees/workflow/issue-9/herdr/role-$short_ctx.json" ]] \
      || fail "multi-kind: close must delete the record of role-$short_ctx"
  done
  echo "smoke: multi-kind protocol ran ${picked_roles[0]} on ${picked_kinds[0]} and ${picked_roles[1]} on ${picked_kinds[1]}"
}
run_multi_kind

(cd "$repo" && bash "$scripts/herdr-context.sh" close 9 wp-a) || fail "close failed"
[[ ! -f "$records/wp-a.json" ]] || fail "close must delete the record"
if call workspace get "$ws" >"$tmp/get.out" 2>&1; then fail "the workspace must be gone after close: $(cat "$tmp/get.out")"; fi
[[ "$(jq -r '.error.code' "$tmp/get.out")" == workspace_not_found ]] || fail "workspace get after close must report workspace_not_found: $(cat "$tmp/get.out")"
summary="$(cd "$repo" && bash "$scripts/herdr-context.sh" cleanup 9)"
[[ "$summary" == '{"closed":0}' ]] || fail "cleanup after close must be a no-op: $summary"
(cd "$repo" && bash "$scripts/work-packages.sh" cleanup 9 --force >/dev/null) || fail "work-packages.sh cleanup failed"
[[ ! -d "$wp_a" ]] || fail "the package worktree must be removed by work-packages.sh"

echo "herdr smoke checks passed"
