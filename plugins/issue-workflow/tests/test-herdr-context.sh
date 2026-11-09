#!/usr/bin/env bash
# Contract test of the Herdr execution-context lifecycle (scripts/herdr-context.sh)
# against a temporary repository whose package worktrees come from
# work-packages.sh and against the deterministic fake in tests/fakes/herdr. No
# Herdr server is needed; jq is. Multi-line jq output is read through
# `tr -d '\r'` because the Windows build of jq writes CRLF. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-herdr-context.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
cd "$plugin_root"
ctx_sh="$plugin_root/scripts/herdr-context.sh"
wp_sh="$plugin_root/scripts/work-packages.sh"
fake="$plugin_root/tests/fakes/herdr"

jq --version >/dev/null 2>&1 || { echo "jq is required to run this test" >&2; exit 1; }
real_jq="$(type -P jq)"
[[ -x "$ctx_sh" ]] || { echo "scripts/herdr-context.sh must exist and be executable" >&2; exit 1; }
[[ -x "$fake" ]] || { echo "tests/fakes/herdr must exist and be executable" >&2; exit 1; }
bash -n "$ctx_sh"

tmp="$(fixture_tmpdir claude-herdr-ctx-test)"
trap 'rm -rf "$tmp" || true' EXIT
fake_dir="$tmp/fake"
mkdir -p "$fake_dir"
export HERDR_FAKE_DIR="$fake_dir"
export CLAUDE_ISSUE_HERDR_BIN="$fake"

# Temporary repository with two package worktrees created by work-packages.sh (the only place that
# creates them); the context script must find them there.
repo="$tmp/repo"
git -c init.defaultBranch=master init -q "$repo"
git -C "$repo" config user.email test@example.com
git -C "$repo" config user.name test
git -C "$repo" config core.autocrlf false
git -C "$repo" config commit.gpgsign false
printf 'a\n' >"$repo/a.txt"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
git -C "$repo" switch -q -c issue/9-topic
(cd "$repo" && bash "$wp_sh" create 9 HEAD a b >/dev/null)
# Paths as git prints them (on Git Bash `C:/...`, not `/c/...`): the script derives its paths from git.
root="$(git -C "$repo" rev-parse --show-toplevel)"
wp_a="$root/.claude/worktrees/issue-9/wp-a"
wp_b="$root/.claude/worktrees/issue-9/wp-b"
records="$repo/.claude/worktrees/workflow/issue-9/herdr"

scenario() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$fake_dir/scenario"; }
reset_fake() { rm -f "$fake_dir/scenario" "$fake_dir/calls.jsonl"; }
# run_ctx <args...>: herdr-context.sh from the main working tree; stdout in $out, stderr in $err, status in $rc.
run_ctx() {
  set +e
  (cd "$repo" && bash "$ctx_sh" "$@") >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(cat "$tmp/out")"
  err="$(cat "$tmp/err")"
}

# A stale marker must probe the new PATH; a matching marker skips the probe.
failing_jq_dir="$tmp/failing-jq"
forwarding_jq_dir="$tmp/forwarding-jq"
mkdir -p "$failing_jq_dir" "$forwarding_jq_dir"
printf '#!/usr/bin/env bash\nexit 1\n' >"$failing_jq_dir/jq"
cat >"$forwarding_jq_dir/jq" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$HERDR_TEST_JQ_LOG"
"$HERDR_TEST_REAL_JQ" "$@"
SH
chmod +x "$failing_jq_dir/jq" "$forwarding_jq_dir/jq"
PATH="$failing_jq_dir:$PATH" IW_HERDR_JQ_CHECKED=stale run_ctx cleanup 11
[[ $rc -eq 64 && "$err" == *"jq is required by the Herdr scripts of the issue-workflow plugin"* ]] \
  || { echo "stale jq marker must recheck jq: rc=$rc $err" >&2; exit 1; }
shim_path="$forwarding_jq_dir:$PATH"
HERDR_TEST_REAL_JQ="$real_jq" HERDR_TEST_JQ_LOG="$tmp/jq-calls" \
  PATH="$shim_path" IW_HERDR_JQ_CHECKED="$shim_path" run_ctx cleanup 11
[[ $rc -eq 0 && "$out" == '{"closed":0}' && ! -e "$tmp/jq-calls" ]] \
  || { echo "matching jq marker must skip the version probe: rc=$rc $err" >&2; exit 1; }
HERDR_TEST_REAL_JQ="$real_jq" HERDR_TEST_JQ_LOG="$tmp/jq-calls" PATH="$shim_path" jq -n '1' >"$tmp/jq-out"
[[ "$(tr -d '\r' <"$tmp/jq-out")" == 1 && "$(cat "$tmp/jq-calls")" == '-n 1' ]] \
  || { echo "logging jq shim must forward to the real jq without a version call" >&2; exit 1; }

ncalls() { if [[ -f "$fake_dir/calls.jsonl" ]]; then wc -l <"$fake_dir/calls.jsonl" | tr -d ' '; else echo 0; fi; }
call_n() { sed -n "${1}p" "$fake_dir/calls.jsonl"; }
# calls_joined: one line per call, argv joined with spaces, lines separated by `|`.
calls_joined() { if [[ -f "$fake_dir/calls.jsonl" ]]; then jq -r 'join(" ")' "$fake_dir/calls.jsonl" | tr -d '\r' | tr '\n' '|'; fi; }

opened_a='{"type":"worktree_opened","workspace":{"workspace_id":"ws-a","number":2,"label":"issue-9/wp-a","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-a","agent_status":"unknown"},"tab":{"tab_id":"tab-a","workspace_id":"ws-a","number":1,"label":"","focused":true,"pane_count":1,"agent_status":"unknown"},"root_pane":{"pane_id":"pane-a","terminal_id":"t-a","workspace_id":"ws-a","tab_id":"tab-a","focused":true,"agent_status":"unknown","revision":1},"worktree":{"path":"WT","branch":"issue/9-wp-a","is_bare":false,"is_detached":false,"is_prunable":false,"is_linked_worktree":true,"label":"issue-9/wp-a"},"already_open":false}'
info_a='{"type":"workspace_info","workspace":{"workspace_id":"ws-a","number":2,"label":"issue-9/wp-a","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-a","agent_status":"idle"}}'
closed_a='{"type":"workspace_closed","workspace_id":"ws-a","workspace":null}'
not_found='{"id":"r","error":{"code":"not_found","message":"workspace not found"}}'

# Usage: missing/invalid arguments exit 64 before anything touches Herdr or the file system.
run_ctx; [[ $rc -eq 64 && "$err" == *"usage: herdr-context.sh"* ]] || { echo "no command must exit 64 with usage" >&2; exit 1; }
run_ctx open; [[ $rc -eq 64 ]] || { echo "open without issue must exit 64" >&2; exit 1; }
run_ctx open abc wp-a; [[ $rc -eq 64 ]] || { echo "non-numeric issue must exit 64" >&2; exit 1; }
run_ctx frob 9 wp-a; [[ $rc -eq 64 ]] || { echo "unknown command must exit 64" >&2; exit 1; }
run_ctx open 9; [[ $rc -eq 64 ]] || { echo "open without context must exit 64" >&2; exit 1; }
for bad in a Wp-A wp-Bad_Id wp- wp-a/x single-x; do
  run_ctx open 9 "$bad"; [[ $rc -eq 64 ]] || { echo "context '$bad' must be rejected with 64, got $rc" >&2; exit 1; }
done
run_ctx cleanup 9 extra; [[ $rc -eq 64 ]] || { echo "cleanup takes no extra argument" >&2; exit 1; }
[[ "$(ncalls)" -eq 0 && ! -e "$records" ]] || { echo "usage errors must never call Herdr or write records" >&2; exit 1; }

# Preconditions of `open wp-<id>`: the package worktree must exist, be a linked worktree and be on
# issue/<n>-wp-<id>; each violation exits 2 without a Herdr call and without a record.
reset_fake
run_ctx open 9 wp-zzz
[[ $rc -eq 2 && "$err" == *"does not exist"* ]] || { echo "missing package worktree must exit 2, got $rc: $err" >&2; exit 1; }
mkdir -p "$repo/.claude/worktrees/issue-9/wp-plain"
run_ctx open 9 wp-plain
[[ $rc -eq 2 && "$err" == *"no linked worktree"* ]] || { echo "a plain directory must not pass as a package worktree (exit 2), got $rc: $err" >&2; exit 1; }
git -C "$repo" worktree add --quiet .claude/worktrees/issue-9/wp-other -b other/branch HEAD
run_ctx open 9 wp-other
[[ $rc -eq 2 ]] || { echo "a worktree on the wrong branch must exit 2, got $rc: $err" >&2; exit 1; }
git -C "$repo" worktree add --quiet "$tmp/elsewhere" -b issue/9-wp-moved HEAD
mkdir -p "$repo/.claude/worktrees/issue-9/wp-moved"
run_ctx open 9 wp-moved
[[ $rc -eq 2 && "$err" == *"not at the package worktree"* ]] || { echo "a package branch checked out elsewhere must exit 2, got $rc: $err" >&2; exit 1; }
[[ "$(ncalls)" -eq 0 && ! -e "$records" ]] || { echo "precondition failures must not call Herdr or write records" >&2; exit 1; }

# Running from a linked worktree is refused (2), like work-packages.sh.
set +e
(cd "$wp_a" && bash "$ctx_sh" open 9 wp-a) >/dev/null 2>"$tmp/err"; rc=$?
set -e
[[ $rc -eq 2 && "$(cat "$tmp/err")" == *"main working tree"* ]] || { echo "the script must refuse to run from a linked worktree (exit 2), got $rc" >&2; exit 1; }
[[ "$(ncalls)" -eq 0 ]] || { echo "the worktree refusal must not call Herdr" >&2; exit 1; }

# open wp-a: exact argv (order included), record fields, output equals the record.
reset_fake
scenario 'worktree open *' 0 "$opened_a\n"
printf 'scratch\n' >"$wp_a/scratch.txt"
status_before="$(cd "$repo" && bash "$wp_sh" status 9)"
run_ctx open 9 wp-a
[[ $rc -eq 0 ]] || { echo "open wp-a must succeed: $err" >&2; exit 1; }
[[ "$(ncalls)" -eq 1 ]] || { echo "open must make exactly one Herdr call, got $(ncalls)" >&2; exit 1; }
call_n 1 | jq -e --arg root "$root" --arg path "$wp_a" \
  '. == ["worktree","open","--cwd",$root,"--path",$path,"--label","issue-9/wp-a","--no-focus"]' >/dev/null \
  || { echo "worktree open argv wrong: $(call_n 1)" >&2; exit 1; }
[[ -f "$records/wp-a.json" ]] || { echo "open must write the record" >&2; exit 1; }
[[ "$out" == "$(cat "$records/wp-a.json")" ]] || { echo "open must print the record it wrote" >&2; exit 1; }
jq -e --arg path "$wp_a" '
  .issue == 9 and .ctx == "wp-a" and .kind == "worktree" and .path == $path and .branch == "issue/9-wp-a"
  and .workspaceId == "ws-a" and .tabId == "tab-a" and .paneId == "pane-a" and .label == "issue-9/wp-a"
  and (.openedAt | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T")) and .alreadyOpen == false' "$records/wp-a.json" >/dev/null \
  || { echo "record fields wrong: $(cat "$records/wp-a.json")" >&2; exit 1; }
[[ "$(jq -c 'keys' "$records/wp-a.json")" == '["alreadyOpen","branch","ctx","issue","kind","label","openedAt","paneId","path","tabId","workspaceId"]' ]] \
  || { echo "record must carry exactly the documented keys: $(jq -c keys "$records/wp-a.json")" >&2; exit 1; }
[[ "$(wc -l <"$records/wp-a.json" | tr -d ' ')" -eq 1 ]] || { echo "record must be one JSON line" >&2; exit 1; }
if grep -q $'\r' "$records/wp-a.json"; then echo "record must not contain CR" >&2; exit 1; fi

# open twice: the second run resolves the record through `workspace get` and never opens again.
reset_fake
scenario 'workspace get ws-a' 0 "$info_a\n"
run_ctx open 9 wp-a
[[ $rc -eq 0 && "$out" == "$(cat "$records/wp-a.json")" ]] || { echo "second open must print the existing record: rc=$rc $err" >&2; exit 1; }
[[ "$(calls_joined)" == 'workspace get ws-a|' ]] || { echo "second open must only call workspace get, got: $(calls_joined)" >&2; exit 1; }

# A stale record (Herdr does not know the workspace any more) is reopened, not reused.
reset_fake
scenario 'workspace get ws-a' 1 '' "$not_found\n"
scenario 'worktree open *' 0 "${opened_a/ws-a\"/ws-a2\"}\n"
run_ctx open 9 wp-a
[[ $rc -eq 0 && "$(jq -r .workspaceId "$records/wp-a.json")" == "ws-a2" ]] || { echo "open with a stale record must reopen: rc=$rc $err $(cat "$records/wp-a.json")" >&2; exit 1; }
[[ "$(calls_joined)" == "workspace get ws-a|worktree open --cwd $root --path $wp_a --label issue-9/wp-a --no-focus|" ]] || { echo "stale open sequence wrong: $(calls_joined)" >&2; exit 1; }
[[ "$err" == *"reopening"* ]] || { echo "stale reopen must be reported on stderr" >&2; exit 1; }
# Put the record back on ws-a for the rest of the test.
jq -c '.workspaceId = "ws-a"' "$records/wp-a.json" | tr -d '\r' >"$records/wp-a.json.tmp" && mv "$records/wp-a.json.tmp" "$records/wp-a.json"

# CLAUDE_ISSUE_HERDR_TRUST_REPOSITORY=1 appends --trust-repository; anything else does not.
reset_fake
scenario 'worktree open *' 0 "${opened_a//wp-a/wp-b}\n"
scenario 'workspace get ws-a' 0 "$info_a\n"
rm -f "$records/wp-b.json"
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_TRUST_REPOSITORY=1 bash "$ctx_sh" open 9 wp-b) >/dev/null 2>"$tmp/err"; rc=$?
set -e
[[ $rc -eq 0 ]] || { echo "open wp-b with trust must succeed: $(cat "$tmp/err")" >&2; exit 1; }
call_n 1 | jq -e '.[-1] == "--trust-repository" and .[-2] == "--no-focus"' >/dev/null || { echo "trust flag must be appended: $(call_n 1)" >&2; exit 1; }
rm -f "$records/wp-b.json"
reset_fake
scenario 'worktree open *' 0 "${opened_a//wp-a/wp-b}\n"
run_ctx open 9 wp-b
[[ $rc -eq 0 && "$(call_n 1)" != *trust-repository* ]] || { echo "without the variable no --trust-repository may be sent" >&2; exit 1; }
[[ "$(jq -r '.branch + " " + .label' "$records/wp-b.json")" == "issue/9-wp-b issue-9/wp-b" ]] || { echo "wp-b record wrong" >&2; exit 1; }

# open failure: a Herdr error leaves no record, exits 1 and names the error code on stderr.
reset_fake
rm -rf "$repo/.claude/worktrees/workflow/issue-9/herdr/wp-b.json"
scenario 'worktree open *' 1 '' '{"id":"r","error":{"code":"repository_not_trusted","message":"trust the repository first"}}\n'
run_ctx open 9 wp-b
[[ $rc -eq 1 ]] || { echo "Herdr error on open must exit 1, got $rc" >&2; exit 1; }
[[ "$err" == *"repository_not_trusted"* && "$err" == *"trust the repository first"* ]] || { echo "open failure must name the Herdr error: $err" >&2; exit 1; }
[[ ! -f "$records/wp-b.json" && -z "$out" ]] || { echo "a failed open must not leave a record or stdout" >&2; exit 1; }

# Malformed replies: wrong type, missing workspace id, non-JSON stdout -> 65 and no record.
for reply in '{"type":"workspace_created","workspace":{"workspace_id":"x"}}\n' '{"type":"worktree_opened","workspace":{}}\n' 'not json\n'; do
  reset_fake
  scenario 'worktree open *' 0 "$reply"
  run_ctx open 9 wp-b
  [[ $rc -eq 65 ]] || { echo "unexpected reply '$reply' must exit 65, got $rc" >&2; exit 1; }
  [[ ! -f "$records/wp-b.json" && -z "$out" && -n "$err" ]] || { echo "a malformed reply must leave no record and explain on stderr" >&2; exit 1; }
done
# Boundary failures pass through: an unexpected Herdr exit is 70.
reset_fake
scenario 'worktree open *' 137 '' 'killed\n'
run_ctx open 9 wp-b
[[ $rc -eq 70 && ! -f "$records/wp-b.json" ]] || { echo "unexpected Herdr exit must pass 70 through without a record, got $rc" >&2; exit 1; }
# Missing binary is 64 from the boundary.
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_BIN="$tmp/none" bash "$ctx_sh" open 9 wp-b) >/dev/null 2>&1; rc=$?
set -e
[[ $rc -eq 64 ]] || { echo "missing Herdr binary must exit 64, got $rc" >&2; exit 1; }

# single mode: workspace create on the main tree, record kind workspace with the current branch.
reset_fake
scenario 'workspace create *' 0 '{"type":"workspace_created","workspace":{"workspace_id":"ws-s","number":3,"label":"issue-9","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-s","agent_status":"unknown"},"tab":{"tab_id":"tab-s","workspace_id":"ws-s","number":1,"label":"","focused":true,"pane_count":1,"agent_status":"unknown"},"root_pane":{"pane_id":"pane-s","terminal_id":"t","workspace_id":"ws-s","tab_id":"tab-s","focused":true,"agent_status":"unknown","revision":1}}\n'
run_ctx open 9 single
[[ $rc -eq 0 ]] || { echo "open single must succeed: $err" >&2; exit 1; }
call_n 1 | jq -e --arg root "$root" '. == ["workspace","create","--cwd",$root,"--label","issue-9","--no-focus"]' >/dev/null \
  || { echo "workspace create argv wrong: $(call_n 1)" >&2; exit 1; }
jq -e --arg root "$root" '.ctx == "single" and .kind == "workspace" and .path == $root and .branch == "issue/9-topic" and .workspaceId == "ws-s" and .tabId == "tab-s" and .paneId == "pane-s" and .label == "issue-9"' "$records/single.json" >/dev/null \
  || { echo "single record wrong: $(cat "$records/single.json")" >&2; exit 1; }
# Optional tab/root_pane in the reply become null, never a failure.
reset_fake
rm -f "$records/single.json"
scenario 'workspace create *' 0 '{"type":"workspace_created","workspace":{"workspace_id":"ws-s"}}\n'
run_ctx open 9 single
[[ $rc -eq 0 && "$(jq -c '[.tabId, .paneId]' "$records/single.json")" == '[null,null]' ]] || { echo "missing tab/pane must be recorded as null: rc=$rc $err" >&2; exit 1; }
# A Herdr error on workspace create leaves no record either.
reset_fake
rm -f "$records/single.json"
scenario 'workspace create *' 1 '' '{"error":{"code":"server_not_running","message":"no server"}}\n'
run_ctx open 9 single
[[ $rc -eq 1 && ! -f "$records/single.json" && "$err" == *"server_not_running"* ]] || { echo "failed workspace create must leave no record, got $rc" >&2; exit 1; }

# An AUTO worktree may host single and role workspaces only when its branch belongs to the issue.
auto="$root/.claude/worktrees/issue-9/auto"
git -C "$repo" worktree add --quiet "$auto" -b other/auto HEAD
reset_fake
run_ctx open 9 single --worktree "$wp_a"
[[ $rc -eq 2 && "$err" == *"--worktree must point to"* ]] || { echo "a non-AUTO path must exit 2, got $rc: $err" >&2; exit 1; }
run_ctx open 9 single --worktree .claude/worktrees/issue-9/auto
[[ $rc -eq 2 && "$err" == *"issue/9-* branch"* ]] || { echo "AUTO on a wrong branch must exit 2, got $rc: $err" >&2; exit 1; }
run_ctx open 9 wp-a --worktree "$auto"
[[ $rc -eq 64 ]] || { echo "wp-a --worktree must exit 64, got $rc: $err" >&2; exit 1; }
run_ctx open select role-sel --worktree "$auto"
[[ $rc -eq 64 ]] || { echo "select --worktree must exit 64, got $rc: $err" >&2; exit 1; }
[[ "$(ncalls)" -eq 0 && ! -f "$records/single.json" ]] || { echo "refused AUTO opens must not call Herdr or write a record" >&2; exit 1; }

git -C "$auto" switch -q -c issue/9-auto
reset_fake
scenario 'workspace create *' 0 '{"type":"workspace_created","workspace":{"workspace_id":"ws-auto"}}\n'
run_ctx open 9 single --worktree .claude/worktrees/issue-9/auto
[[ $rc -eq 0 && "$(ncalls)" -eq 1 ]] || { echo "single on AUTO must make one Herdr call: $rc $err" >&2; exit 1; }
call_n 1 | jq -e --arg auto "$auto" '. == ["workspace","create","--cwd",$auto,"--label","issue-9","--no-focus"]' >/dev/null \
  || { echo "single AUTO argv wrong: $(call_n 1)" >&2; exit 1; }
jq -e --arg auto "$auto" '.kind == "workspace" and .path == $auto and .branch == "issue/9-auto"' "$records/single.json" >/dev/null \
  || { echo "single AUTO record wrong: $(cat "$records/single.json")" >&2; exit 1; }

reset_fake
scenario 'workspace create *' 0 '{"type":"workspace_created","workspace":{"workspace_id":"ws-verify"}}\n'
run_ctx open 9 role-verify --worktree "$auto"
[[ $rc -eq 0 && "$(ncalls)" -eq 1 ]] || { echo "role-verify on AUTO must make one Herdr call: $rc $err" >&2; exit 1; }
call_n 1 | jq -e --arg auto "$auto" '. == ["workspace","create","--cwd",$auto,"--label","issue-9/role-verify","--no-focus"]' >/dev/null \
  || { echo "role-verify AUTO argv wrong: $(call_n 1)" >&2; exit 1; }
jq -e --arg auto "$auto" '.kind == "workspace" and .path == $auto and .branch == "issue/9-auto"' "$records/role-verify.json" >/dev/null \
  || { echo "role-verify AUTO record wrong: $(cat "$records/role-verify.json")" >&2; exit 1; }
rm -f "$records/single.json" "$records/role-verify.json"

# resolve: missing record 2 (no Herdr call), live record printed, stale record 5 (record kept).
reset_fake
run_ctx resolve 9 wp-c
[[ $rc -eq 2 && "$err" == *"no context record"* && "$(ncalls)" -eq 0 ]] || { echo "resolve without record must exit 2 without a Herdr call, got $rc" >&2; exit 1; }
scenario 'workspace get ws-a' 0 "$info_a\n"
run_ctx resolve 9 wp-a
[[ $rc -eq 0 && "$out" == "$(cat "$records/wp-a.json")" ]] || { echo "resolve must print the live record: rc=$rc $err" >&2; exit 1; }
[[ "$(calls_joined)" == 'workspace get ws-a|' ]] || { echo "resolve must call workspace get once: $(calls_joined)" >&2; exit 1; }
reset_fake
scenario 'workspace get ws-a' 1 '' "$not_found\n"
run_ctx resolve 9 wp-a
[[ $rc -eq 5 && "$err" == *"stale_context"* && "$err" == *"not_found"* ]] || { echo "stale record must exit 5 with stale_context, got $rc: $err" >&2; exit 1; }
[[ -f "$records/wp-a.json" && -z "$out" ]] || { echo "resolve must keep a stale record so close can delete it" >&2; exit 1; }
reset_fake
scenario 'workspace get ws-a' 0 '{"type":"workspace_list","workspaces":[]}\n'
run_ctx resolve 9 wp-a
[[ $rc -eq 65 ]] || { echo "unexpected workspace get reply must exit 65, got $rc" >&2; exit 1; }

# close: live workspace closed exactly once, record gone; second close is a no-op without Herdr.
reset_fake
scenario 'workspace close ws-a' 0 "$closed_a\n"
run_ctx close 9 wp-a
[[ $rc -eq 0 && -z "$out" ]] || { echo "close must succeed silently: rc=$rc $err" >&2; exit 1; }
[[ "$(calls_joined)" == 'workspace close ws-a|' ]] || { echo "close must call workspace close once: $(calls_joined)" >&2; exit 1; }
[[ ! -f "$records/wp-a.json" ]] || { echo "close must delete the record" >&2; exit 1; }
run_ctx close 9 wp-a
[[ $rc -eq 0 && "$(ncalls)" -eq 1 ]] || { echo "closing twice must be a no-op without a Herdr call, got rc=$rc calls=$(ncalls)" >&2; exit 1; }
# close of a workspace Herdr no longer knows: record gone, exit 0; any other error keeps the record.
reset_fake
scenario 'workspace close ws-b' 1 '' "${not_found/workspace not found/gone}\n"
[[ -f "$records/wp-b.json" ]] || { printf '%s\n' "${opened_a//wp-a/wp-b}" | jq -c --arg p "$wp_b" '{issue:9,ctx:"wp-b",kind:"worktree",path:$p,branch:"issue/9-wp-b",workspaceId:"ws-b",tabId:null,paneId:null,label:"issue-9/wp-b",openedAt:"t",alreadyOpen:false}' | tr -d '\r' >"$records/wp-b.json"; }
jq -c '.workspaceId = "ws-b"' "$records/wp-b.json" | tr -d '\r' >"$records/wp-b.json.tmp" && mv "$records/wp-b.json.tmp" "$records/wp-b.json"
run_ctx close 9 wp-b
[[ $rc -eq 0 && ! -f "$records/wp-b.json" ]] || { echo "close of an unknown workspace must succeed and drop the record, got $rc: $err" >&2; exit 1; }
# herdr 0.9.1 spells that error `workspace_not_found` (seen by tests/test-herdr-smoke.sh).
reset_fake
scenario 'workspace close ws-b' 1 '' '{"error":{"code":"workspace_not_found","message":"workspace ws-b not found"},"id":"cli:workspace:close"}\n'
printf '%s\n' "${opened_a//wp-a/wp-b}" | jq -c --arg p "$wp_b" '{issue:9,ctx:"wp-b",kind:"worktree",path:$p,branch:"issue/9-wp-b",workspaceId:"ws-b",tabId:null,paneId:null,label:"issue-9/wp-b",openedAt:"t",alreadyOpen:false}' | tr -d '\r' >"$records/wp-b.json"
run_ctx close 9 wp-b
[[ $rc -eq 0 && ! -f "$records/wp-b.json" ]] || { echo "close on workspace_not_found must succeed and drop the record, got $rc: $err" >&2; exit 1; }
reset_fake
scenario 'workspace create *' 0 '{"type":"workspace_created","workspace":{"workspace_id":"ws-s"}}\n'
run_ctx open 9 single; [[ $rc -eq 0 ]] || { echo "reopen single: $err" >&2; exit 1; }
reset_fake
scenario 'workspace close ws-s' 1 '' '{"error":{"code":"server_not_running","message":"no server"}}\n'
run_ctx close 9 single
[[ $rc -eq 1 && -f "$records/single.json" && "$err" == *"server_not_running"* ]] || { echo "a real close failure must keep the record and exit 1, got $rc" >&2; exit 1; }

# The dirty work in the package worktree and the package plumbing are untouched by open/close.
[[ -f "$wp_a/scratch.txt" && -d "$wp_a" && -d "$wp_b" ]] || { echo "open/close must never touch the package worktrees" >&2; exit 1; }
[[ "$(cd "$repo" && bash "$wp_sh" status 9)" == "$status_before" ]] || { echo "work-packages.sh status must be unchanged by the context lifecycle" >&2; exit 1; }
git -C "$repo" show-ref --verify --quiet refs/heads/issue/9-wp-a || { echo "package branches must survive" >&2; exit 1; }

# cleanup: closes every record of the issue, leaves other issues alone, is idempotent.
reset_fake
scenario 'worktree open *' 0 "$opened_a\n"
run_ctx open 9 wp-a; [[ $rc -eq 0 ]] || { echo "reopen wp-a: $err" >&2; exit 1; }
mkdir -p "$repo/.claude/worktrees/workflow/issue-10/herdr"
printf '{"issue":10,"ctx":"single","kind":"workspace","path":"%s","branch":"x","workspaceId":"ws-10","tabId":null,"paneId":null,"label":"issue-10","openedAt":"t","alreadyOpen":false}\n' "$root" >"$repo/.claude/worktrees/workflow/issue-10/herdr/single.json"
# herdr-result.sh keeps <ctx>.result.json next to the records (ISSUE-008); it is not a context.
printf '{"status":"READY_FOR_MERGE"}\n' >"$records/wp-a.result.json"
reset_fake
scenario 'workspace close ws-a' 0 "$closed_a\n"
scenario 'workspace close ws-s' 0 "${closed_a//ws-a/ws-s}\n"
run_ctx cleanup 9
[[ $rc -eq 0 && "$out" == '{"closed":2}' ]] || { echo "cleanup must close both contexts and skip result files: rc=$rc out=$out $err" >&2; exit 1; }
[[ -f "$records/wp-a.result.json" ]] || { echo "cleanup must leave the result file alone" >&2; exit 1; }
rm -f "$records/wp-a.result.json"
rmdir "$records" 2>/dev/null || true
verb_counts="$(jq -r '.[0] + " " + .[1]' "$fake_dir/calls.jsonl" | tr -d '\r' | sort | uniq -c)"
[[ "$(ncalls)" -eq 2 ]] && grep -q '2 workspace close' <<<"$verb_counts" \
  || { echo "cleanup must call workspace close once per record: $(calls_joined)" >&2; exit 1; }
if grep -q 'ws-10' "$fake_dir/calls.jsonl"; then echo "cleanup must not touch other issues' workspaces" >&2; exit 1; fi
[[ ! -e "$records" ]] || { echo "cleanup must remove the empty record directory" >&2; exit 1; }
[[ -f "$repo/.claude/worktrees/workflow/issue-10/herdr/single.json" ]] || { echo "cleanup must leave other issues' records alone" >&2; exit 1; }
run_ctx cleanup 9
[[ $rc -eq 0 && "$out" == '{"closed":0}' && "$(ncalls)" -eq 2 ]] || { echo "cleanup twice must be a no-op, got rc=$rc out=$out calls=$(ncalls)" >&2; exit 1; }
run_ctx cleanup 11
[[ $rc -eq 0 && "$out" == '{"closed":0}' ]] || { echo "cleanup of an issue without contexts must exit 0" >&2; exit 1; }
[[ -f "$wp_a/scratch.txt" && "$(git -C "$repo" worktree list | wc -l)" -ge 3 ]] || { echo "cleanup must never remove git worktrees" >&2; exit 1; }
# A failing close inside cleanup stops with 1 and keeps that record for a retry.
reset_fake
scenario 'worktree open *' 0 "$opened_a\n"
run_ctx open 9 wp-a
reset_fake
scenario 'workspace close ws-a' 1 '' '{"error":{"code":"server_not_running","message":"no server"}}\n'
run_ctx cleanup 9
[[ $rc -eq 1 && -f "$records/wp-a.json" ]] || { echo "cleanup must keep a record whose close failed, got $rc" >&2; exit 1; }

# Session scoping reaches Herdr through the boundary.
reset_fake
scenario '--session iw-t workspace close ws-a' 0 "$closed_a\n"
set +e
(cd "$repo" && CLAUDE_ISSUE_HERDR_SESSION=iw-t bash "$ctx_sh" close 9 wp-a) >/dev/null 2>"$tmp/err"; rc=$?
set -e
[[ $rc -eq 0 && "$(call_n 1)" == '["--session","iw-t","workspace","close","ws-a"]' ]] || { echo "session must reach Herdr: rc=$rc $(call_n 1) $(cat "$tmp/err")" >&2; exit 1; }

# Role contexts (ISSUE-017): role-<short> opens a workspace on the repository root, exactly like
# single, and is closed by close/cleanup. The literal issue `select` runs the selection role before
# an issue number exists and keeps its records under .claude/worktrees/workflow/select/.
role_records="$repo/.claude/worktrees/workflow/issue-9/herdr"
select_records="$repo/.claude/worktrees/workflow/select/herdr"
created_plan='{"type":"workspace_created","workspace":{"workspace_id":"ws-plan","number":3,"label":"issue-9/role-plan","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-plan","agent_status":"unknown"},"tab":{"tab_id":"tab-plan"},"root_pane":{"pane_id":"pane-plan"},"already_open":false}'
created_sel='{"type":"workspace_created","workspace":{"workspace_id":"ws-sel","number":4,"label":"select/role-sel","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-sel","agent_status":"unknown"},"tab":{"tab_id":"tab-sel"},"root_pane":{"pane_id":"pane-sel"},"already_open":false}'

# Invalid role contexts and the misuse of `select` are refused with 64, before any Herdr call.
reset_fake
for bad in role- role-Sel role-plan1 role-a_b ROLE-sel role-browser- role--probe role-browser-probe1; do
  run_ctx open 9 "$bad"; [[ $rc -eq 64 ]] || { echo "context '$bad' must be rejected with 64, got $rc" >&2; exit 1; }
done
run_ctx open select wp-a; [[ $rc -eq 64 ]] || { echo "the issue 'select' must be refused with a package context, got $rc" >&2; exit 1; }
run_ctx open select single; [[ $rc -eq 64 ]] || { echo "the issue 'select' must be refused with the single context, got $rc" >&2; exit 1; }
run_ctx open select role-plan; [[ $rc -eq 64 ]] || { echo "the issue 'select' must only run role-sel, got $rc" >&2; exit 1; }
run_ctx open selected role-sel; [[ $rc -eq 64 ]] || { echo "only the exact literal 'select' is an issue, got $rc" >&2; exit 1; }
[[ "$(ncalls)" -eq 0 ]] || { echo "refused role contexts must never call Herdr" >&2; exit 1; }

# open 9 role-plan: a workspace on the repository root, like single, with its own label and record.
reset_fake
scenario 'workspace create *' 0 "$created_plan\n"
run_ctx open 9 role-plan
[[ $rc -eq 0 ]] || { echo "open 9 role-plan must succeed: $err" >&2; exit 1; }
call_n 1 | jq -e --arg root "$root" '. == ["workspace","create","--cwd",$root,"--label","issue-9/role-plan","--no-focus"]' >/dev/null \
  || { echo "role-plan must open a workspace on the repository root: $(call_n 1)" >&2; exit 1; }
jq -e --arg root "$root" '.issue == 9 and .ctx == "role-plan" and .kind == "workspace" and .path == $root and .workspaceId == "ws-plan" and .label == "issue-9/role-plan"' \
  "$role_records/role-plan.json" >/dev/null || { echo "the role-plan record is wrong: $(cat "$role_records/role-plan.json")" >&2; exit 1; }

# A hyphenated <short> is a role context too: step 5 runs the browser probe in role-browser-probe.
reset_fake
scenario 'workspace create *' 0 '{"type":"workspace_created","workspace":{"workspace_id":"ws-probe","number":5,"label":"issue-9/role-browser-probe","focused":false,"pane_count":1,"tab_count":1,"active_tab_id":"tab-probe","agent_status":"unknown"},"tab":{"tab_id":"tab-probe"},"root_pane":{"pane_id":"pane-probe"},"already_open":false}\n'
run_ctx open 9 role-browser-probe
[[ $rc -eq 0 ]] || { echo "open 9 role-browser-probe must succeed: $err" >&2; exit 1; }
jq -e '.ctx == "role-browser-probe" and .workspaceId == "ws-probe"' "$role_records/role-browser-probe.json" >/dev/null \
  || { echo "the role-browser-probe record is wrong: $(cat "$role_records/role-browser-probe.json")" >&2; exit 1; }
reset_fake
scenario 'workspace close ws-probe' 0 '{"type":"workspace_closed","workspace_id":"ws-probe"}\n'
run_ctx close 9 role-browser-probe
[[ $rc -eq 0 && ! -f "$role_records/role-browser-probe.json" ]] || { echo "close 9 role-browser-probe must close the workspace and delete the record: $rc $err" >&2; exit 1; }

# open select role-sel: the selection role before an issue number exists, under workflow/select/.
reset_fake
scenario 'workspace create *' 0 "$created_sel\n"
run_ctx open select role-sel
[[ $rc -eq 0 ]] || { echo "open select role-sel must succeed: $err" >&2; exit 1; }
call_n 1 | jq -e --arg root "$root" '. == ["workspace","create","--cwd",$root,"--label","select/role-sel","--no-focus"]' >/dev/null \
  || { echo "role-sel must open a workspace on the repository root: $(call_n 1)" >&2; exit 1; }
[[ -f "$select_records/role-sel.json" ]] || { echo "the selector record must live under .claude/worktrees/workflow/select/herdr" >&2; exit 1; }
jq -e '.issue == "select" and .ctx == "role-sel" and .kind == "workspace" and .workspaceId == "ws-sel"' "$select_records/role-sel.json" >/dev/null \
  || { echo "the role-sel record is wrong: $(cat "$select_records/role-sel.json")" >&2; exit 1; }

# resolve and close work for both; close deletes the record and closes the workspace.
reset_fake
scenario 'workspace get ws-sel' 0 '{"type":"workspace_info","workspace":{"workspace_id":"ws-sel"}}\n'
run_ctx resolve select role-sel
[[ $rc -eq 0 ]] || { echo "resolve select role-sel must succeed: $err" >&2; exit 1; }
reset_fake
scenario 'workspace close ws-sel' 0 '{"type":"workspace_closed","workspace_id":"ws-sel"}\n'
run_ctx close select role-sel
[[ $rc -eq 0 && ! -f "$select_records/role-sel.json" ]] || { echo "close select role-sel must close the workspace and delete the record: $rc $err" >&2; exit 1; }

# cleanup closes leftover role-* records of an issue next to the package contexts.
reset_fake
scenario 'workspace close ws-plan' 0 '{"type":"workspace_closed","workspace_id":"ws-plan"}\n'
printf '%s\n' '{"note":"not a context record"}' >"$role_records/role-plan.result.json"
run_ctx cleanup 9
[[ $rc -eq 0 ]] || { echo "cleanup 9 must succeed: $err" >&2; exit 1; }
[[ ! -f "$role_records/role-plan.json" ]] || { echo "cleanup must close leftover role contexts" >&2; exit 1; }
[[ -f "$role_records/role-plan.result.json" ]] || { echo "cleanup must leave <ctx>.result.json alone" >&2; exit 1; }
rm -f "$role_records/role-plan.result.json"
[[ "$(calls_joined)" == *"workspace close ws-plan"* ]] || { echo "cleanup must close the role workspace: $(calls_joined)" >&2; exit 1; }

# Contracts: the context script never runs destructive git commands or the Herdr binary directly, and
# the skill runs its implementers on Herdr (ISSUE-009).
if grep -Eq 'git worktree (remove|add|prune)|branch -D|git switch|git checkout|git reset|git clean' "$ctx_sh"; then
  echo "herdr-context.sh must never create or destroy git worktrees or branches" >&2; exit 1
fi
ctx_code="$(grep -v '^[[:space:]]*#' "$ctx_sh")"
if grep -Eq '\.herdr/|packages/standalone|AppData|CLAUDE_ISSUE_HERDR_BIN|\$CLAUDE_ISSUE_HERDR|command -v herdr' <<<"$ctx_code"; then
  echo "herdr-context.sh must reach Herdr only through herdr.sh" >&2; exit 1
fi
grep -Fq 'herdr.sh' "$ctx_sh" || { echo "herdr-context.sh must use scripts/herdr.sh" >&2; exit 1; }
# The develop-issue corpus: SKILL.md with its triggered references inlined (issue 110).
. "$plugin_root/tests/lib/skill-corpus.sh"
develop_skill_corpus="$(skill_corpus "$plugin_root/skills/develop-issue")"
grep -Fq 'herdr-agent.sh" start <number> <ctx>' <<<"$develop_skill_corpus" || { echo "skills/develop-issue/SKILL.md must start its implementers on Herdr (ISSUE-009)" >&2; exit 1; }
if grep -Eq 'Delegate to `issue-implementer`|Start all `issue-implementer`' <<<"$develop_skill_corpus"; then
  echo "skills/develop-issue/SKILL.md must not run implementers as subagents after the cutover (ISSUE-009)" >&2; exit 1
fi

echo "herdr context checks passed"
