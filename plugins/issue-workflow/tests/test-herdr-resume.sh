#!/usr/bin/env bash
# Focused policy-driven resume tests against the shared fake Herdr binary.
# Run from anywhere: bash plugins/issue-workflow/tests/test-herdr-resume.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
agent_sh="$plugin_root/scripts/herdr-agent.sh"
fake="$plugin_root/tests/fakes/herdr"
profiles_plugin_root="$(cd "$plugin_root/../.." && pwd)/herdr-plugins/issue-workflow-profiles"
jq --version >/dev/null 2>&1 || { echo "jq is required" >&2; exit 1; }
bash -n "$agent_sh"

tmp="$(fixture_tmpdir claude-herdr-resume-test)"
trap 'rm -rf "$tmp" || true' EXIT
repo="$tmp/repo"
fake_dir="$tmp/fake"
profiles_dir="$tmp/profiles"
mkdir -p "$repo" "$fake_dir" "$profiles_dir" "$repo/.claude/worktrees/workflow/issue-9/herdr"
git -C "$repo" init -q
record="$repo/.claude/worktrees/workflow/issue-9/herdr/wp-a.json"
export HERDR_FAKE_DIR="$fake_dir"
export CLAUDE_ISSUE_HERDR_BIN="$fake"
export CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS=0
unset CLAUDE_PLUGIN_ROOT

scenario() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$fake_dir/scenario"; }
reset_fake() { rm -f "$fake_dir/scenario" "$fake_dir/calls.jsonl"; }
agent_info() { printf '{"type":"agent_info","agent":{"name":"iw9-wp-a","pane_id":"pane-a","agent_status":"%s"}}\n' "$1"; }
read_reply() {
  local json
  json="$(jq -cn --arg text "$1" '{type:"pane_read",read:{text:$text}}' | tr -d '\r')"
  printf '%s\n\n' "${json//\\/\\\\}"
}
profiles() {
  printf '[dialog claude]\napprove = enter\n' >"$profiles_dir/profiles.ini"
  if [[ "${1:-safe}" == safe ]]; then
    printf 'safe = %s\ncontinue = enter\n' "${2:-Press Enter to continue}" >>"$profiles_dir/profiles.ini"
  fi
  scenario 'plugin list --json' 0 "$(jq -cn --arg r "$profiles_plugin_root" '{type:"plugin_list",plugins:[{plugin_id:"issue-workflow.profiles",enabled:true,plugin_root:$r}]}' | tr -d '\r')\n"
  scenario 'plugin config-dir issue-workflow.profiles' 0 "$profiles_dir\n"
}
stub_broad_policy() {
  local stub="$tmp/stub"
  mkdir -p "$stub/bin"
  cat >"$stub/bin/profiles.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' '{"kind":"claude","decision":"continue","keys":["enter"],"safe":".*"}'
STUB
  scenario 'plugin list --json' 0 "$(jq -cn --arg r "$stub" '{type:"plugin_list",plugins:[{plugin_id:"issue-workflow.profiles",enabled:true,plugin_root:$r}]}' | tr -d '\r')\n"
  scenario 'plugin config-dir issue-workflow.profiles' 0 "$profiles_dir\n"
}
put_record() { printf '{"agentName":"iw9-wp-a","agentPaneId":"pane-a","agentKind":"claude","agentStatus":"blocked"}\n' >"$record"; }
run_agent() {
  set +e
  (cd "$repo" && bash "$agent_sh" "$@") >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(<"$tmp/out")"
  err="$(<"$tmp/err")"
}
nsend() { if [[ -f "$fake_dir/calls.jsonl" ]]; then jq -s 'map(select(.[0] == "agent" and .[1] == "send-keys")) | length' "$fake_dir/calls.jsonl" | tr -d '\r'; else printf '0\n'; fi; }
refused() {
  [[ $rc -eq "$1" && "$err" == *"$2"* && "$(nsend)" -eq 0 ]] \
    || { echo "expected exit $1 $2 with no key, got $rc: $err; calls: $(cat "$fake_dir/calls.jsonl" 2>/dev/null || true)" >&2; exit 1; }
}

# Safe dialog: one profile key in one Herdr call; the record counts it once.
put_record
reset_fake
profiles
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply 'Press Enter to continue')"
scenario 'agent send-keys *' 0 '{"type":"ok"}\n'
run_agent resume 9 wp-a
[[ $rc -eq 0 ]] || { echo "safe resume failed: $err" >&2; exit 1; }
printf '%s' "$out" | jq -e '.outcome == "continued" and .agent == "iw9-wp-a" and .keys == ["enter"] and .safeContinues == 1' >/dev/null \
  || { echo "resume output wrong: $out" >&2; exit 1; }
[[ "$(nsend)" -eq 1 ]] && jq -e '.safeContinues == 1' "$record" >/dev/null \
  || { echo "resume must send once and count once" >&2; exit 1; }
jq -c 'select(.[0] == "agent" and .[1] == "send-keys")' "$fake_dir/calls.jsonl" | jq -e '. == ["agent","send-keys","iw9-wp-a","enter"]' >/dev/null \
  || { echo "resume sent wrong keys" >&2; exit 1; }

put_record
reset_fake
profiles
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply 'An unfamiliar blocked dialog')"
run_agent resume 9 wp-a
refused 7 unknown_state

put_record
reset_fake
profiles absent
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply 'Press Enter to continue')"
run_agent resume 9 wp-a
refused 7 unknown_state

put_record
reset_fake
stub_broad_policy
scenario 'agent get iw9-wp-a' 0 "$(agent_info blocked)"
scenario 'agent read *' 0 "$(read_reply 'Is this a project you created or one you trust?')"
run_agent resume 9 wp-a
refused 7 protected_state

put_record
reset_fake
profiles
scenario 'agent get iw9-wp-a' 0 "$(agent_info idle)"
scenario 'agent read *' 0 "$(read_reply 'All done')"
run_agent resume 9 wp-a
refused 5 not_interactive

put_record
jq -c 'del(.agentKind)' "$record" >"$record.tmp" && mv "$record.tmp" "$record"
reset_fake
run_agent resume 9 wp-a
refused 64 no_dialog_profile

put_record
reset_fake
profiles
scenario 'agent get iw9-wp-a' 1 '' '{"id":"r","error":{"code":"agent_not_found","message":"gone"}}\n'
run_agent resume 9 wp-a
refused 10 agent_gone

echo "test-herdr-resume: ok"
