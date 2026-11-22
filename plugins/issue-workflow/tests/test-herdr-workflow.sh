#!/usr/bin/env bash
# End-to-end fixture of the Herdr implementer path of develop-issue (ISSUE-009):
# the exact script chain the skill prescribes — work-packages.sh create ->
# herdr-context.sh open -> herdr-agent.sh start -> prompt -> wait -> herdr-result.sh
# collect -> herdr-context.sh close -> work-packages.sh merge/finalize/cleanup —
# runs against a disposable repository and the deterministic fake in
# tests/fakes/herdr. The fake's on-prompt hook plays the implementer: at the
# moment of delivery it commits into the package worktree and writes the
# report, or does nothing, or reports BLOCKED, exactly as the scenario says.
# Paths: normal (two waves, merged, finalized, cleaned up), blocked, stalled
# and timed-out delivery, failed (vanished) agent with bounded continuation,
# cleanup after failure, and single mode. Nothing here decides PASS: the
# verifier/fixer loop stays orchestrator prose (S12/S13). No Herdr server is
# needed; jq is. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-herdr-workflow.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
cd "$plugin_root"
scripts="$plugin_root/scripts"
ctx_sh="$scripts/herdr-context.sh"
agent_sh="$scripts/herdr-agent.sh"
result_sh="$scripts/herdr-result.sh"
wp_sh="$scripts/work-packages.sh"
fake="$plugin_root/tests/fakes/herdr"
skill="$plugin_root/skills/develop-issue/SKILL.md"
contract="$plugin_root/roles/issue-implementer.md"
merger_contract="$plugin_root/roles/implementation-merger.md"

# The simulated implementer follows the portable role contract only (ISSUE-016): no Claude agent
# frontmatter is involved anywhere in this fixture, and the status values it reports are grepped
# from the contract instead of being hardcoded here.
[[ -f "$contract" ]] || { echo "$contract must exist" >&2; exit 1; }
[[ -f "$merger_contract" ]] || { echo "$merger_contract must exist" >&2; exit 1; }
contract_text="$(cat "$contract")"
for status_value in READY_FOR_MERGE READY_FOR_VERIFICATION BLOCKED; do
  grep -Fq "IMPLEMENTATION_STATUS: $status_value" <<<"$contract_text" \
    || { echo "roles/issue-implementer.md must document IMPLEMENTATION_STATUS: $status_value" >&2; exit 1; }
done
ready_merge="$(grep -oE 'IMPLEMENTATION_STATUS: READY_FOR_MERGE' <<<"$contract_text" | sort -u)"
ready_verify="$(grep -oE 'IMPLEMENTATION_STATUS: READY_FOR_VERIFICATION' <<<"$contract_text" | sort -u)"
blocked_status="$(grep -oE 'IMPLEMENTATION_STATUS: BLOCKED' <<<"$contract_text" | sort -u)"

jq --version >/dev/null 2>&1 || { echo "jq is required to run this test" >&2; exit 1; }
for f in "$ctx_sh" "$agent_sh" "$result_sh" "$wp_sh" "$fake"; do
  [[ -x "$f" ]] || { echo "$f must exist and be executable" >&2; exit 1; }
done

tmp="$(fixture_tmpdir claude-herdr-workflow-test)"
trap 'rm -rf "$tmp" || true' EXIT
# The develop-issue corpus: SKILL.md with its triggered references inlined (issue 110).
. "$plugin_root/tests/lib/skill-corpus.sh"
skill="$tmp/develop-issue-corpus.md"
skill_corpus "$plugin_root/skills/develop-issue" >"$skill"
fake_dir="$tmp/fake"
mkdir -p "$fake_dir/effects" "$fake_dir/prompts"
export HERDR_FAKE_DIR="$fake_dir"
export CLAUDE_ISSUE_HERDR_BIN="$fake"
unset CLAUDE_PLUGIN_ROOT
# The prompt files below make every wait report-aware (issue #134); a grace of 0 keeps the
# scenario free of grace polls (no wall-time waits, issue #119).
export CLAUDE_ISSUE_HERDR_REPORT_GRACE_MS=0

# The fake's on-prompt hook: saves the delivered text per agent and runs the effect script of
# that agent (the simulated implementer), if the scenario installed one.
cat >"$fake_dir/on-prompt" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
while [[ "${1:-}" == "--session" ]]; do shift 2; done
name="$3"
printf '%s' "$4" >"$HERDR_FAKE_DIR/prompts/$name.txt"
if [[ -f "$HERDR_FAKE_DIR/effects/$name.sh" ]]; then
  bash "$HERDR_FAKE_DIR/effects/$name.sh"
fi
HOOK
chmod +x "$fake_dir/on-prompt"

# Disposable repository: three files, one per package, ignore lines as step 0 guarantees them.
repo="$tmp/repo"
git -c init.defaultBranch=master init -q "$repo"
git -C "$repo" config user.email test@example.com
git -C "$repo" config user.name test
git -C "$repo" config core.autocrlf false
git -C "$repo" config commit.gpgsign false
printf 'a\n' >"$repo/a.txt"
printf 'b\n' >"$repo/b.txt"
printf 'c\n' >"$repo/c.txt"
printf '.claude/worktrees/workflow/\n.claude/worktrees/\n' >"$repo/.gitignore"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
git -C "$repo" switch -q -c issue/9-topic
root="$(git -C "$repo" rev-parse --show-toplevel)"
base_sha="$(git -C "$repo" rev-parse HEAD)"
# An unrelated branch with its own worktree that no cleanup may touch.
git -C "$repo" branch feature/keep
git -C "$repo" worktree add --quiet "$tmp/keep-wt" feature/keep

# ---------------------------------------------------------------------------------------------
# Fake Herdr state per context: status[ctx], prompt[ctx], wait[ctx], text[ctx]; render_scenario
# writes the scenario file for the current issue $I from them.
declare -A status prompt wait text
I=9
name_of() { if [[ "$1" == single ]]; then printf 'iw%s-single' "$I"; else printf 'iw%s-wp-%s' "$I" "$1"; fi; }
ctx_of() { if [[ "$1" == single ]]; then printf 'single'; else printf 'wp-%s' "$1"; fi; }
wt_of() { printf '%s/.claude/worktrees/issue-%s/wp-%s' "$root" "$I" "$1"; }
agent_json() { local n="iw$I-wp-$1"; [[ "$1" == single ]] && n="iw$I-single"; printf '{"terminal_id":"t-%s","agent_status":"%s","workspace_id":"ws-%s","tab_id":"tab-%s","pane_id":"pane-%s","focused":false,"revision":3,"name":"%s","agent":"claude","display_agent":"Claude","interactive_ready":true,"launch_pending":false,"cwd":null,"state_labels":{},"tokens":{}}' "$1" "$2" "$1" "$1" "$1" "$n"; }
herdr_error() { printf '{"id":"r","error":{"code":"%s","message":"%s"}}\n' "$1" "$2"; }
status_event() { printf '{"type":"wait_matched","event":{"event":"pane_agent_status_changed","data":{"type":"pane_agent_status_changed","pane_id":"pane-%s","workspace_id":"ws-%s","agent_status":"%s","agent":"claude","display_agent":"Claude","title":null,"state_labels":{}}}}\n' "$1" "$1" "$2"; }
read_reply() { local reply slash='\\' doubled='\\\\'; reply="$(jq -cn --arg c "$1" --arg text "$2" '{type: "pane_read", read: {pane_id: ("pane-" + $c), workspace_id: ("ws-" + $c), tab_id: ("tab-" + $c), source: "recent_unwrapped", format: "text", text: $text, revision: 7, truncated: false}}')" || return; reply="${reply//$'\r'/}"; reply="${reply//$slash/$doubled}"; printf '%s\n\n' "$reply"; }
scenario() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$fake_dir/scenario"; }
# The profile capability (ISSUE-014): every `herdr-agent.sh start` of this fixture first asks Herdr
# which runtime the role gets. The fake points `plugin list --json` at the REAL
# herdr-plugins/issue-workflow-profiles of this repository, so the real resolver runs against the
# temporary profiles.ini below — the chain the skill prescribes is exercised end to end, resolver
# included, while only the Herdr server is faked.
profiles_plugin_root="$(cd "$plugin_root/../.." && pwd)/herdr-plugins/issue-workflow-profiles"
[[ -x "$profiles_plugin_root/bin/profiles.sh" ]] || { echo "$profiles_plugin_root/bin/profiles.sh must exist and be executable" >&2; exit 1; }
profiles_dir="$tmp/profiles"
mkdir -p "$profiles_dir"
# write_profiles <line>...: the whole profiles.ini, one argument per line.
write_profiles() { printf '%s\n' "$@" >"$profiles_dir/profiles.ini"; }
# The implementer of this fixture runs on a kind this plugin ships no adapter for (ISSUE-018):
# agent kind, model, execution mode and the start arguments all come from the profile, and
# `gates = hooks` is the machine owner's assertion that this runtime installs the run-quiet
# checker itself. Without that assertion `herdr-agent.sh start` refuses the gated role.
impl_profile=('[profile issue-implementer]' 'kind  = codex' 'model = gpt-6-astra' 'mode  = background'
  'args  = -m ${model} --profile background' 'gates = hooks'
  '[profile implementation-merger]' 'kind  = codex' 'model = gpt-6-astra'
  'args  = -m ${model} --profile background')
write_profiles "${impl_profile[@]}"
scenario_profiles() {
  scenario 'plugin list --json' 0 "$(jq -cn --arg r "$profiles_plugin_root" \
    '{type: "plugin_list", plugins: [{plugin_id: "issue-workflow.profiles", name: "issue-workflow profiles", version: "0.1.0", enabled: true, plugin_root: $r}]}' | tr -d '\r')\n"
  scenario 'plugin config-dir issue-workflow.profiles' 0 "$profiles_dir\n"
}
render_scenario() {
  local c n
  rm -f "$fake_dir/scenario"
  scenario_profiles
  scenario 'agent list' 0 '{"type":"agent_list","agents":[]}\n'
  for c in "$@"; do
    n="iw$I-wp-$c"; [[ "$c" == single ]] && n="iw$I-single"
    if [[ "$c" == single ]]; then
      scenario 'workspace create *' 0 "{\"type\":\"workspace_created\",\"workspace\":{\"workspace_id\":\"ws-single\",\"label\":\"issue-$I\"},\"tab\":{\"tab_id\":\"tab-single\"},\"root_pane\":{\"pane_id\":\"pane-single\"}}\n"
    else
      scenario "worktree open --cwd * --path $(wt_of "$c") --label issue-$I/wp-$c --no-focus" 0 \
        "{\"type\":\"worktree_opened\",\"workspace\":{\"workspace_id\":\"ws-$c\",\"label\":\"issue-$I/wp-$c\"},\"tab\":{\"tab_id\":\"tab-$c\"},\"root_pane\":{\"pane_id\":\"pane-$c\"},\"worktree\":{\"path\":\"$(wt_of "$c")\",\"branch\":\"issue/$I-wp-$c\"},\"already_open\":false}\n"
    fi
    scenario "workspace get ws-$c" 0 "{\"type\":\"workspace_info\",\"workspace\":{\"workspace_id\":\"ws-$c\"}}\n"
    scenario "workspace close ws-$c" 0 "{\"type\":\"workspace_closed\",\"workspace_id\":\"ws-$c\"}\n"
    scenario "agent start $n *" 0 "{\"type\":\"agent_started\",\"agent\":$(agent_json "$c" idle),\"argv\":[\"claude\"]}\n"
    case "${status[$c]:-idle}" in
      gone) scenario "agent get $n" 1 '' "$(herdr_error agent_not_found "agent target $n not found")" ;;
      *) scenario "agent get $n" 0 "{\"type\":\"agent_info\",\"agent\":$(agent_json "$c" "${status[$c]:-idle}")}\n" ;;
    esac
    case "${prompt[$c]:-idle}" in
      stalled) scenario "agent prompt $n *" 1 '' "$(herdr_error agent_prompt_stalled 'no activity within 5 s')" ;;
      timeout) scenario "agent prompt $n *" 1 '' "$(herdr_error timeout 'wait expired')" ;;
      gone) scenario "agent prompt $n *" 1 '' "$(herdr_error agent_not_found "agent target $n not found")" ;;
      *) scenario "agent prompt $n *" 0 "{\"type\":\"agent_prompted\",\"agent\":$(agent_json "$c" "${prompt[$c]:-idle}")}\n" ;;
    esac
    case "${wait[$c]:-idle}" in
      timeout) scenario "agent wait $n *" 1 '' "$(herdr_error timeout 'wait expired')" ;;
      gone) scenario "agent wait $n *" 1 '' "$(herdr_error agent_not_found "agent target $n not found")" ;;
      *) scenario "agent wait $n *" 0 "$(status_event "$c" "${wait[$c]:-idle}")" ;;
    esac
    scenario "agent read $n *" 0 "$(read_reply "$c" "${text[$c]:-$'Implementing...\n'}")"
  done
}
reset_calls() { rm -f "$fake_dir/calls.jsonl"; }
calls_joined() {
  local line
  if [[ -f "$fake_dir/calls.jsonl" ]]; then
    while IFS= read -r line; do
      line="${line//$'\r'/}"
      printf '%s|' "$line"
    done < <(jq -r 'join(" ")' "$fake_dir/calls.jsonl")
  fi
}
# verbs_of <ctx>: the interesting Herdr verbs (open/start/prompt/wait/close) that touched the context, in order.
verbs_of() {
  local n ws p label
  n="$(name_of "$1")"; ws="ws-$1"; p="$(wt_of "$1")"; label="issue-$I"; [[ "$1" == single ]] || label="issue-$I/wp-$1"
  jq -r --arg n "$n" --arg ws "$ws" --arg p "$p" --arg label "$label" '
    (if .[0] == "--session" then .[2:] else . end) as $a
    | select(any($a[]; . == $n or . == $ws or . == $p or . == $label))
    | ($a[0] + " " + $a[1])
    | select(. == "worktree open" or . == "workspace create" or . == "agent start" or . == "agent prompt" or . == "agent wait" or . == "workspace close" or . == "agent send-keys")' \
    "$fake_dir/calls.jsonl" | tr -d '\r' | tr '\n' '|'
}
count_calls() {
  local line count=0
  if [[ -f "$fake_dir/calls.jsonl" ]]; then
    while IFS= read -r line; do
      line="${line//$'\r'/}"
      if [[ "$line" =~ ^$1 ]]; then ((count+=1)); fi
    done < <(jq -r 'join(" ")' "$fake_dir/calls.jsonl")
  fi
  printf '%s\n' "$count"
}

# ---------------------------------------------------------------------------------------------
# The script chain as the skill prescribes it (one Bash call each; the orchestrator reads exit
# code and named fields only).
run() {
  set +e
  (cd "$repo" && bash "$@") >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(<"$tmp/out")"
  err="$(<"$tmp/err")"
}
field() { local value; value="$(jq -rc "$1" <<<"$out" && printf '\034')" || return; value="${value%$'\034'}"; printf '%s' "${value//$'\r'/}"; }
wp() { run "$wp_sh" "$@"; }
ctx_open() { local c="wp-$1"; [[ "$1" == single ]] && c=single; run "$ctx_sh" open "$I" "$c"; }
ctx_close() { local c="wp-$1"; [[ "$1" == single ]] && c=single; run "$ctx_sh" close "$I" "$c"; }
ctx_cleanup() { run "$ctx_sh" cleanup "$I"; }
report_of() { if [[ "$1" == single ]]; then printf '%s/.claude/worktrees/workflow/issue-%s/reports/single.md' "$root" "$I"; else printf '%s/.claude/worktrees/workflow/issue-%s/reports/wp-%s.md' "$root" "$I" "$1"; fi; }
prompt_file_of() { local c="wp-$1"; [[ "$1" == single ]] && c=single; printf '%s/.claude/worktrees/workflow/issue-%s/herdr/%s.prompt.md' "$root" "$I" "$c"; }
# write_prompt <ctx> <base> [CONTINUE]: the prompt file with exactly the inputs of step 4b.2 / 4a.2.
write_prompt() {
  local c="$1" base="${2:-}" f ctx="wp-$1" report="$root/.claude/worktrees/workflow/issue-$I/reports/wp-$1.md"
  if [[ "$c" == single ]]; then ctx=single; report="$root/.claude/worktrees/workflow/issue-$I/reports/single.md"; fi
  f="$root/.claude/worktrees/workflow/issue-$I/herdr/$ctx.prompt.md"
  mkdir -p "${f%/*}"
  if [[ "$c" == single ]]; then
    {
      printf 'MODE: single\nROLE: issue-implementer\nCONTRACT: %s\nREPO: %s\nISSUE: %s\nISSUE_JSON: %s/.claude/worktrees/workflow/issue-%s/issue.json\nPLAN: %s/.claude/worktrees/workflow/issue-%s/plan.md\nREPORT: %s\nBRANCH: %s\nSTATUS:\n' \
        "$contract" "$root" "$I" "$root" "$I" "$root" "$I" "$report" "$(git -C "$repo" symbolic-ref --short HEAD)"
      git -C "$repo" status --short
    } >"$f"
  else
    printf 'MODE: package\nROLE: issue-implementer\nCONTRACT: %s\nREPO: %s\nISSUE: %s\nPACKAGE: %s\nSPEC: %s/.claude/worktrees/workflow/issue-%s/packages/wp-%s.md\nWORKTREE: %s\nBRANCH: issue/%s-wp-%s\nBASE: %s\nTEST: true\nREPORT: %s\n' \
      "$contract" "$root" "$I" "$c" "$root" "$I" "$c" "$root/.claude/worktrees/issue-$I/wp-$c" "$I" "$c" "$base" "$report" >"$f"
  fi
  [[ "${3:-}" != CONTINUE ]] || printf 'CONTINUE: yes\n' >>"$f"
}
agent_start() { local c="wp-$1"; [[ "$1" == single ]] && c=single; run "$agent_sh" start "$I" "$c" --role issue-implementer; }
agent_prompt() { local c="wp-$1"; [[ "$1" == single ]] && c=single; run "$agent_sh" prompt "$I" "$c" --file "$root/.claude/worktrees/workflow/issue-$I/herdr/$c.prompt.md"; }
agent_wait() { local c="wp-$1"; [[ "$1" == single ]] && c=single; run "$agent_sh" wait "$I" "$c"; }
agent_observe() { local c="wp-$1"; [[ "$1" == single ]] && c=single; run "$agent_sh" observe "$I" "$c"; }
collect() { local c="$1" ctx="wp-$1" report="$root/.claude/worktrees/workflow/issue-$I/reports/wp-$1.md"; if [[ "$c" == single ]]; then ctx=single; report="$root/.claude/worktrees/workflow/issue-$I/reports/single.md"; fi; shift; run "$result_sh" collect "$I" "$ctx" --report "$report" "$@"; }
# effect_ready <ctx>: the simulated implementer commits a change in its worktree and reports READY.
effect_ready() {
  local c="$1" value="${2:-$1 2}" n="iw$I-wp-$1" report="$root/.claude/worktrees/workflow/issue-$I/reports/wp-$1.md" wt="$root/.claude/worktrees/issue-$I/wp-$1"
  [[ "$c" == single ]] && { n="iw$I-single"; report="$root/.claude/worktrees/workflow/issue-$I/reports/single.md"; }
  cat >"$fake_dir/effects/$n.sh" <<EOF
set -euo pipefail
printf '%s\n' "$value" >"$wt/$c.txt"
git -C "$wt" add -A
git -C "$wt" -c commit.gpgsign=false -c user.email=impl@example.com -c user.name=impl commit -q -m "feat(wp-$c): package $c"
mkdir -p "${report%/*}"
printf '# report\n## Progress\nDone: 1\n%s\n' "$ready_merge" >"$report"
EOF
}
effect_blocked() {
  local n="iw$I-wp-$1" report="$root/.claude/worktrees/workflow/issue-$I/reports/wp-$1.md"
  [[ "$1" == single ]] && { n="iw$I-single"; report="$root/.claude/worktrees/workflow/issue-$I/reports/single.md"; }
  cat >"$fake_dir/effects/$n.sh" <<EOF
set -euo pipefail
mkdir -p "${report%/*}"
printf '# report\n%s\nBLOCKER: spec impossible\n' "$blocked_status" >"$report"
EOF
}
effect_none() { local n="iw$I-wp-$1"; [[ "$1" == single ]] && n="iw$I-single"; rm -f "$fake_dir/effects/$n.sh"; }
effect_dirty() {
  local n="iw$I-wp-$1"
  [[ "$1" == single ]] && n="iw$I-single"
  cat >"$fake_dir/effects/$n.sh" <<EOF
set -euo pipefail
printf 'half done\n' >"$root/.claude/worktrees/issue-$I/wp-$1/$1.txt"
EOF
}
expect_rc() { [[ $rc -eq $1 ]] || { echo "$2: expected exit $1, got $rc: $out $err" >&2; exit 1; }; }
# Real timing (not the injectable clock): poll the wall clock every 0.05 s until its
# ISO second differs from $1 (a record's startedAt), bounded to 3 s, then fail.
wait_clock_past() {
  local since="$1" deadline=$((SECONDS + 3))
  while [[ "$(date -u +%Y-%m-%dT%H:%M:%SZ)" == "$since" ]]; do
    (( SECONDS < deadline )) || { echo "wait_clock_past: the clock did not move past $since within 3 s" >&2; exit 1; }; sleep 0.05
  done
}

role_agent_json() {
  # <short> <status> <name>
  printf '{"terminal_id":"t-%s","agent_status":"%s","workspace_id":"ws-%s","tab_id":"tab-%s","pane_id":"pane-%s","focused":false,"revision":3,"name":"%s","agent":"claude","display_agent":"Claude","interactive_ready":true,"launch_pending":false,"cwd":null,"state_labels":{},"tokens":{}}' \
    "$1" "$2" "$1" "$1" "$1" "$3"
}
# role_scenarios <short> <label> <agent name>: every reply the role lifecycle needs.
role_scenarios() {
  local sh="$1" label="$2" n="$3"
  scenario "workspace create --cwd * --label $label --no-focus" 0 \
    "{\"type\":\"workspace_created\",\"workspace\":{\"workspace_id\":\"ws-$sh\",\"label\":\"$label\"},\"tab\":{\"tab_id\":\"tab-$sh\"},\"root_pane\":{\"pane_id\":\"pane-$sh\"},\"already_open\":false}\n"
  scenario "workspace get ws-$sh" 0 "{\"type\":\"workspace_info\",\"workspace\":{\"workspace_id\":\"ws-$sh\"}}\n"
  scenario "workspace close ws-$sh" 0 "{\"type\":\"workspace_closed\",\"workspace_id\":\"ws-$sh\"}\n"
  scenario "agent start $n *" 0 "{\"type\":\"agent_started\",\"agent\":$(role_agent_json "$sh" idle "$n"),\"argv\":[\"claude\"]}\n"
  scenario "agent get $n" 0 "{\"type\":\"agent_info\",\"agent\":$(role_agent_json "$sh" idle "$n")}\n"
  scenario "agent prompt $n *" 0 "{\"type\":\"agent_prompted\",\"agent\":$(role_agent_json "$sh" idle "$n")}\n"
  scenario "agent wait $n *" 0 "$(status_event "$sh" idle)"
  scenario "agent read $n *" 0 "$(read_reply "$sh" $'Working...\n')"
}
# role_verbs <short> <agent name> <label>: the interesting verbs of one role context, in order.
role_verbs() {
  jq -r --arg n "$2" --arg ws "ws-$1" --arg label "$3" '
    (if .[0] == "--session" then .[2:] else . end) as $a
    | select(any($a[]; . == $n or . == $ws or . == $label))
    | ($a[0] + " " + $a[1])
    | select(. == "workspace create" or . == "agent start" or . == "agent prompt" or . == "agent wait" or . == "workspace close" or . == "agent send-keys")' \
    "$fake_dir/calls.jsonl" | tr -d '\r' | tr '\n' '|'
}
# The role lifecycle of section R, one function per phase, exactly as the skill prescribes it.
role_open() { run "$ctx_sh" open "$1" "role-$2"; }
role_close() { run "$ctx_sh" close "$1" "role-$2"; }
role_start() { run "$agent_sh" start "$1" "role-$2" --role "$3"; }
role_prompt() { run "$agent_sh" prompt "$1" "role-$2" --file "$4"; }

# ---------------------------------------------------------------------------------------------
# The merger is a Herdr role as well (ISSUE-018): the context role-merge on the repository root,
# one prompt per wave, the MERGE_STATUS read from merge-<wave>.md by `herdr-result.sh role`, and
# the context closed after every wave. The simulated merger does exactly what its contract
# prescribes — all git plumbing through work-packages.sh, never git itself — and writes the report.
merge_report_of() { printf '%s/.claude/worktrees/workflow/issue-%s/merge-%s.md' "$root" "$I" "$1"; }
merge_prompt_of() { printf '%s/.claude/worktrees/workflow/issue-%s/herdr/role-merge.prompt.md' "$root" "$I"; }
# write_merge_prompt <wave> <base-ref> <packages> <finalize yes|no>: exactly the lines of step 4b.6.
write_merge_prompt() {
  local f="$root/.claude/worktrees/workflow/issue-$I/herdr/role-merge.prompt.md"
  mkdir -p "${f%/*}"
  printf 'ROLE: implementation-merger\nCONTRACT: %s\nISSUE: %s\nISSUE_JSON: %s/.claude/worktrees/workflow/issue-%s/issue.json\nPLAN: %s/.claude/worktrees/workflow/issue-%s/plan.md\nREPO: %s\nISSUE_BRANCH: %s\nBASE_REF: %s\nWAVE: %s\nPACKAGES: %s\nREPORTS: %s/.claude/worktrees/workflow/issue-%s/reports/\nREPORT: %s\nFINALIZE: %s\n' \
    "$merger_contract" "$I" "$root" "$I" "$root" "$I" "$root" "$issue_branch" "$2" "$1" "$3" "$root" "$I" "$root/.claude/worktrees/workflow/issue-$I/merge-$1.md" "$4" >"$f"
}
# effect_merge <wave> <status> <finalize yes|no> <base-ref> <branch>...
effect_merge() {
  local wave="$1" status="$2" fin="$3" base="$4" report="$root/.claude/worktrees/workflow/issue-$I/merge-$1.md"
  shift 4
  {
    echo 'set -euo pipefail'
    echo "cd '$repo'"
    echo "bash '$wp_sh' merge $I '$base' $* >/dev/null"
    [[ "$fin" != yes ]] || echo "bash '$wp_sh' finalize $I '$issue_branch' >/dev/null"
    echo "mkdir -p '${report%/*}'"
    echo "printf '# merge report\\nMERGED: $*\\nCONFLICTS: 0\\nINTEGRATION_FIXES: no\\nMERGE_STATUS: $status\\n' > '$report'"
  } >"$fake_dir/effects/iw$I-merge.sh"
}
# effect_merge_silent: a merger that settles without writing a report at all.
effect_merge_silent() { printf 'set -euo pipefail\n:\n' >"$fake_dir/effects/iw$I-merge.sh"; }
# merge_result <wave>: the reader of step 4b.6, with the accepted values of the contract.
merge_result() {
  run "$result_sh" role "$I" role-merge --report "$root/.claude/worktrees/workflow/issue-$I/merge-$1.md" \
    --status-key MERGE_STATUS --accept 'READY_FOR_VERIFICATION|READY_FOR_NEXT_WAVE'
}

# ---------------------------------------------------------------------------------------------
# (a) Normal path, issue 9: wave 1 = a b, wave 2 = c (depends on a and b); every implementer
# reports READY_FOR_MERGE; merged wave by wave, finalized, cleaned up.
I=9
mkdir -p "$repo/.claude/worktrees/workflow/issue-9"
cat >"$repo/.claude/worktrees/workflow/issue-9/packages.ini" <<'EOF'
mode = parallel
issue = 9

[a]
goal = Package a
owns = a.txt
test = true

[b]
goal = Package b
owns = b.txt
test = true

[c]
goal = Package c
owns = c.txt
depends = a b
test = true
EOF
mkdir -p "$repo/.claude/worktrees/workflow/issue-9/packages"
for c in a b c; do printf '# Package %s
' "$c" >"$repo/.claude/worktrees/workflow/issue-9/packages/wp-$c.md"; done
wp waves 9; expect_rc 0 "waves"
[[ "$out" == *'"waves":[["a","b"],["c"]]'* ]] || { echo "waves must be [[a,b],[c]]: $out" >&2; exit 1; }

wp create 9 HEAD a b; expect_rc 0 "create wave 1"
[[ -d "$(wt_of a)" && -d "$(wt_of b)" ]] || { echo "create must make the package worktrees" >&2; exit 1; }
status[a]=idle; status[b]=idle; prompt[a]=working; prompt[b]=working; wait[a]=idle; wait[b]=idle
render_scenario a b
effect_ready a; effect_ready b
reset_calls
# Open, write the prompt, start and prompt every context of the batch before waiting on any.
for c in a b; do
  ctx_open "$c"; expect_rc 0 "open wp-$c"
  [[ "$(field .paneId)" == "pane-$c" && "$(field .path)" == "$(wt_of "$c")" ]] || { echo "the context must record Herdr's pane and the git worktree path: $out" >&2; exit 1; }
  write_prompt "$c" "$base_sha"
  agent_start "$c"; expect_rc 0 "start wp-$c"
  [[ "$(field .agent.name)" == "$(name_of "$c")" && "$(field .alreadyStarted)" == false ]] || { echo "start must print the agent name: $out" >&2; exit 1; }
  # The runtime is the profile's, and the gates of the implementer are confirmed by it (ISSUE-018).
  jq -e '.agentKind == "codex" and .profile.model == "gpt-6-astra" and .profile.mode == "background"
    and .gates == ["run-quiet","no-full-gate"] and .gatesEnforcedBy == "profile:hooks" and .adapter == "none"
    and .argv == ["-m","gpt-6-astra","--profile","background"]' \
    "$root/.claude/worktrees/workflow/issue-9/herdr/wp-$c.json" >/dev/null \
    || { echo "wp-$c must run on the profile's runtime with confirmed gates: $(cat "$root/.claude/worktrees/workflow/issue-9/herdr/wp-$c.json")" >&2; exit 1; }
  agent_prompt "$c"; expect_rc 0 "prompt wp-$c"
  [[ "$(field .outcome)" == working && "$(field .seq)" == 1 ]] || { echo "a delivered prompt to a working agent must be outcome working: $out" >&2; exit 1; }
  status[$c]=working
done
render_scenario a b
# The delivered text is exactly the prompt file plus the marker as its last line: paths only.
delivered="$(cat "$fake_dir/prompts/iw9-wp-a.txt")"
[[ "$delivered" == "$(cat "$(prompt_file_of a)")"$'\n''<!-- iw-delivery 9/wp-a/1 -->' ]] || { echo "the delivered text must be the prompt file plus the marker: $delivered" >&2; exit 1; }
set +o pipefail  # grep -q stops reading early; printf would die of SIGPIPE
for line in 'MODE: package' 'ROLE: issue-implementer' "CONTRACT: $contract" "REPO: $root" 'ISSUE: 9' 'PACKAGE: a' "SPEC: $root/.claude/worktrees/workflow/issue-9/packages/wp-a.md" "WORKTREE: $(wt_of a)" 'BRANCH: issue/9-wp-a' "BASE: $base_sha" 'TEST: true' "REPORT: $(report_of a)"; do
  printf '%s\n' "$delivered" | grep -Fxq "$line" || { echo "the prompt must carry the line '$line'" >&2; exit 1; }
done
set -o pipefail
if printf '%s' "$delivered" | grep -Eq '^(a|b|c)$|^diff |^\+\+\+ '; then echo "the prompt must never carry file contents or diffs" >&2; exit 1; fi
# The contract travels as a path, never as text: not one of its sections may be in the prompt.
if printf '%s' "$delivered" | grep -Eq '^## Gates|^# Role: |^## Report protocol'; then
  echo "the prompt must carry the CONTRACT path, never the contract text" >&2; exit 1
fi
# One bounded wait round per context per pass until every context of the batch settled.
for c in a b; do
  agent_wait "$c"; expect_rc 0 "wait wp-$c"
  [[ "$(field .outcome)" == settled ]] || { echo "wait must settle: $out" >&2; exit 1; }
  status[$c]=idle
done
render_scenario a b
for c in a b; do
  collect "$c" --base "$base_sha"; expect_rc 0 "collect wp-$c"
  [[ "$(field .status)" == READY_FOR_MERGE && "$(field .evidence.commits)" == 1 && "$(field .evidence.dirty)" == false ]] || { echo "a committed READY package must collect as READY_FOR_MERGE: $out" >&2; exit 1; }
  # The logical role of the started agent travels into the collected result (ISSUE-013, diagnostic only).
  [[ "$(field .role)" == issue-implementer ]] || { echo "the collected result of wp-$c must carry the role it was started with: $out" >&2; exit 1; }
  [[ "$(jq -r '.role' "$repo/.claude/worktrees/workflow/issue-$I/herdr/wp-$c.json" | tr -d '\r')" == issue-implementer ]] || { echo "the record of wp-$c must carry the role" >&2; exit 1; }
done
[[ "$(cat "$(wt_of a)/a.txt")" == "a 2" ]] || { echo "the simulated implementer must have committed in the worktree" >&2; exit 1; }
# Contexts are closed before the merger touches git.
for c in a b; do ctx_close "$c"; expect_rc 0 "close wp-$c"; done
[[ ! -f "$repo/.claude/worktrees/workflow/issue-9/herdr/wp-a.json" && ! -f "$repo/.claude/worktrees/workflow/issue-9/herdr/wp-b.json" ]] || { echo "close must delete the records" >&2; exit 1; }
for c in a b; do
  [[ "$(verbs_of "$c")" == "worktree open|agent start|agent prompt|agent wait|workspace close|" ]] || { echo "argv sequence of wp-$c must be open, start, prompt, wait, close; got $(verbs_of "$c")" >&2; exit 1; }
done
[[ "$(calls_joined)" != *"send-keys"* ]] || { echo "the normal path must never send keys" >&2; exit 1; }
[[ "$(count_calls 'agent prompt')" -eq 2 ]] || { echo "exactly one prompt per context, got $(count_calls 'agent prompt')" >&2; exit 1; }
# worktree open used the worktree that work-packages.sh create made.
[[ "$(jq -r --arg p "$(wt_of a)" 'select(.[0] == "worktree" and .[1] == "open" and .[5] == $p) | .[4]' "$fake_dir/calls.jsonl" | tr -d '\r')" == "--path" ]] || { echo "worktree open must use the git-created worktree path: $(calls_joined)" >&2; exit 1; }
worktrees="$(git -C "$repo" worktree list --porcelain)"
grep -Fxq "worktree $(wt_of a)" <<<"$worktrees" || { echo "the opened path must be a linked worktree of the repository" >&2; exit 1; }
# The merger of wave 1 runs as the Herdr role implementation-merger in the context role-merge
# (ISSUE-018), after every package context was closed and before any git plumbing.
issue_branch="issue/9-topic"
role_scenarios merge "issue-$I/role-merge" "iw$I-merge"
effect_merge 1 READY_FOR_NEXT_WAVE no "$base_sha" issue/9-wp-a issue/9-wp-b
role_open "$I" merge; expect_rc 0 "open role-merge"
[[ "$(field .kind)" == workspace && "$(field .path)" == "$root" ]] || { echo "role-merge must be a workspace on the repository root: $out" >&2; exit 1; }
write_merge_prompt 1 "$base_sha" "a b" no
role_start "$I" merge implementation-merger; expect_rc 0 "start iw$I-merge"
jq -e '.role == "implementation-merger" and .agentKind == "codex" and .gates == [] and .gatesEnforcedBy == null
  and (.argv | index("--agent")) == null' "$root/.claude/worktrees/workflow/issue-$I/herdr/role-merge.json" >/dev/null \
  || { echo "the merger record must name the role and the profile runtime: $(cat "$root/.claude/worktrees/workflow/issue-$I/herdr/role-merge.json")" >&2; exit 1; }
role_prompt "$I" merge implementation-merger "$(merge_prompt_of)"; expect_rc 0 "prompt iw$I-merge"
merge_delivered="$(cat "$fake_dir/prompts/iw$I-merge.txt")"
set +o pipefail  # grep -q stops reading early; printf would die of SIGPIPE
for line in 'ROLE: implementation-merger' "CONTRACT: $merger_contract" 'ISSUE: 9' "REPO: $root" \
  "ISSUE_BRANCH: $issue_branch" "BASE_REF: $base_sha" 'WAVE: 1' 'PACKAGES: a b' \
  "REPORTS: $root/.claude/worktrees/workflow/issue-9/reports/" "REPORT: $(merge_report_of 1)" 'FINALIZE: no'; do
  printf '%s\n' "$merge_delivered" | grep -Fxq "$line" || { echo "the merger prompt must carry the line '$line'" >&2; exit 1; }
done
set -o pipefail
merge_result 1; expect_rc 0 "role role-merge wave 1"
[[ "$(field .status)" == READY_FOR_NEXT_WAVE ]] || { echo "wave 1 must be READY_FOR_NEXT_WAVE: $out" >&2; exit 1; }
git -C "$repo" show-ref --verify --quiet refs/heads/issue/9-integration || { echo "the merger must have merged wave 1 through work-packages.sh" >&2; exit 1; }
role_close "$I" merge; expect_rc 0 "close role-merge after wave 1"
[[ ! -f "$root/.claude/worktrees/workflow/issue-$I/herdr/role-merge.json" ]] || { echo "the merger record must be gone after close" >&2; exit 1; }

# Wave 2 on top of the integration branch.
wp create 9 issue/9-integration c; expect_rc 0 "create wave 2"
status[c]=idle; prompt[c]=idle; wait[c]=idle
render_scenario c
effect_ready c
reset_calls
ctx_open c; expect_rc 0 "open wp-c"
write_prompt c issue/9-integration
agent_start c; expect_rc 0 "start wp-c"
agent_prompt c; expect_rc 0 "prompt wp-c"
[[ "$(field .outcome)" == settled ]] || { echo "an idle reply is settled: $out" >&2; exit 1; }
collect c --base issue/9-integration; expect_rc 0 "collect wp-c"
[[ "$(field .status)" == READY_FOR_MERGE && "$(field .evidence.commits)" == 1 ]] || { echo "wave-2 package must be READY_FOR_MERGE with one commit over the integration branch: $out" >&2; exit 1; }
ctx_close c; expect_rc 0 "close wp-c"
[[ "$(verbs_of c)" == "worktree open|agent start|agent prompt|workspace close|" ]] || { echo "argv sequence of wp-c wrong: $(verbs_of c)" >&2; exit 1; }
# The last wave finalizes: same role, same context, FINALIZE: yes.
role_scenarios merge "issue-$I/role-merge" "iw$I-merge"
effect_merge 2 READY_FOR_VERIFICATION yes issue/9-integration issue/9-wp-c
role_open "$I" merge; expect_rc 0 "reopen role-merge for wave 2"
write_merge_prompt 2 issue/9-integration c yes
role_start "$I" merge implementation-merger; expect_rc 0 "start iw$I-merge for wave 2"
role_prompt "$I" merge implementation-merger "$(merge_prompt_of)"; expect_rc 0 "prompt iw$I-merge for wave 2"
grep -Fxq 'FINALIZE: yes' "$fake_dir/prompts/iw$I-merge.txt" || { echo "the last wave must ask the merger to finalize" >&2; exit 1; }
merge_result 2; expect_rc 0 "role role-merge wave 2"
[[ "$(field .status)" == READY_FOR_VERIFICATION ]] || { echo "the finalizing wave must be READY_FOR_VERIFICATION: $out" >&2; exit 1; }
role_close "$I" merge; expect_rc 0 "close role-merge after wave 2"
[[ "$(cat "$repo/a.txt")" == "a 2" && "$(cat "$repo/b.txt")" == "b 2" && "$(cat "$repo/c.txt")" == "c 2" ]] || { echo "finalize must stage every package's result" >&2; exit 1; }
[[ "$(git -C "$repo" diff --cached --name-only | sort | tr '\n' ' ')" == "a.txt b.txt c.txt " ]] || { echo "the result must be staged, not committed" >&2; exit 1; }
[[ "$(git -C "$repo" rev-parse HEAD)" == "$base_sha" ]] || { echo "finalize must not commit" >&2; exit 1; }
[[ "$(git -C "$repo" worktree list | grep -c 'issue-9')" -eq 0 ]] || { echo "finalize must remove the package and integration worktrees" >&2; exit 1; }
git -C "$repo" show-ref --verify --quiet refs/heads/feature/keep && [[ -d "$tmp/keep-wt" ]] || { echo "the unrelated branch and worktree must survive" >&2; exit 1; }
ctx_cleanup; expect_rc 0 "context cleanup after finalize"
[[ "$out" == '{"closed":0}' ]] || { echo "nothing is left to close after the normal path: $out" >&2; exit 1; }
wp cleanup 9; expect_rc 0 "cleanup"; first="$out"
wp cleanup 9; expect_rc 0 "cleanup twice"
[[ "$out" == "$first" && "$out" == *'"removedWorktrees":[]'* ]] || { echo "cleanup must be an idempotent no-op after finalize: $out" >&2; exit 1; }
git -C "$repo" reset -q --hard "$base_sha"
git -C "$repo" switch -q -c issue/10-topic

# ---------------------------------------------------------------------------------------------
# (b) Blocked path, issue 10: a reports READY; b's implementer reports BLOCKED, and a second
# variant of b sits at a dialog (Herdr status blocked). No key is ever sent, the contexts are
# closed, and the non-forced cleanup keeps every package's work.
I=10
wp create 10 HEAD a b; expect_rc 0 "create issue 10"
status[a]=idle; status[b]=idle; prompt[a]=idle; prompt[b]=idle; wait[a]=idle; wait[b]=idle
render_scenario a b
effect_ready a; effect_blocked b
reset_calls
for c in a b; do
  ctx_open "$c"; expect_rc 0 "open"
  write_prompt "$c" "$base_sha"
  agent_start "$c"; expect_rc 0 "start"
  agent_prompt "$c"; expect_rc 0 "prompt"
done
collect a --base "$base_sha"; expect_rc 0 "collect a"
collect b --base "$base_sha"; expect_rc 7 "a BLOCKED report collects as BLOCKED (7)"
[[ "$(field .status)" == BLOCKED && "$(field .reportStatus)" == BLOCKED ]] || { echo "collect must report BLOCKED from the report line: $out" >&2; exit 1; }
# Variant: the agent of b is blocked at a dialog. prompt refuses (7, nothing sent), wait and
# observe report blocked (7); blocked is distinct from settled (a) and from ambiguous/exited.
printf 'dialog\n' >"$(wt_of b)/b.txt"
status[b]=blocked; text[b]=$'Do you want to allow this? [y/n]\n'
render_scenario a b
agent_prompt b; expect_rc 7 "prompt to a blocked agent"
[[ "$(field .outcome)" == blocked ]] || { echo "prompt to a blocked agent must be outcome blocked: $out" >&2; exit 1; }
agent_wait b; expect_rc 7 "wait on a blocked agent"
agent_observe b; expect_rc 7 "observe of a blocked agent"
[[ "$(field .outcome)" == blocked && "$(field .interactive)" == true ]] || { echo "observe must report blocked with a visible dialog: $out" >&2; exit 1; }
[[ -f "$repo/.claude/worktrees/workflow/issue-10/herdr/wp-b.output.txt" ]] || { echo "observe must save the screen for the user" >&2; exit 1; }
[[ "$(count_calls 'agent prompt')" -eq 2 ]] || { echo "a blocked agent must not receive another prompt, got $(count_calls 'agent prompt') prompts" >&2; exit 1; }
[[ "$(calls_joined)" != *"send-keys"* ]] || { echo "the blocked path must never send keys" >&2; exit 1; }
# Step 4c.4 on a non-claude runtime (ISSUE-015): the user decided `approve`, and how that decision
# is expressed is the Herdr profile's answer — for kind `codex` two keys, delivered in ONE
# send-keys call. The agent stays blocked, so answer exits 7 and the orchestrator asks again; it
# never repeats the decision on its own, so exactly one send-keys call exists afterwards.
b_record="$repo/.claude/worktrees/workflow/issue-10/herdr/wp-b.json"
write_profiles "${impl_profile[@]}" '' '[dialog codex]' 'approve = y enter' 'reject = esc' 'cancel = esc'
jq -c '.agentKind = "codex"' "$b_record" | tr -d '\r' >"$b_record.tmp" && mv "$b_record.tmp" "$b_record"
render_scenario a b
scenario 'agent send-keys *' 0 '{"type":"ok"}\n'
reset_calls
CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS=0 run "$agent_sh" answer 10 wp-b --decision approve --expect 'Do you want to allow this?'
expect_rc 7 "an agent still blocked after the user's decision"
[[ "$(field .answered)" == true && "$(field '.keys | join(",")')" == "y,enter" ]] || { echo "answer must send the profile's keys of the decision: $out" >&2; exit 1; }
[[ "$(count_calls 'agent send-keys')" -eq 1 ]] || { echo "one decision is exactly one send-keys call, got $(count_calls 'agent send-keys')" >&2; exit 1; }
send_argv="$(jq -c 'select(.[0] == "agent" and .[1] == "send-keys")' "$fake_dir/calls.jsonl" | tr -d '\r')"
[[ "$send_argv" == '["agent","send-keys","iw10-wp-b","y","enter"]' ]] || { echo "both keys must travel in one call, got $send_argv" >&2; exit 1; }
[[ "$(jq -rc '.lastAnswer.keys | join(",")' "$b_record" | tr -d '\r')" == "y,enter" ]] || { echo "the record must keep the keys of the answer: $(cat "$b_record")" >&2; exit 1; }
write_profiles "${impl_profile[@]}"
# The user cancels (step 4c.5): contexts closed, worktrees left for inspection.
ctx_cleanup; expect_rc 0 "cleanup contexts"
[[ "$out" == '{"closed":2}' ]] || { echo "cleanup must close both contexts: $out" >&2; exit 1; }
ctx_cleanup; expect_rc 0 "cleanup contexts twice"
[[ "$out" == '{"closed":0}' ]] || { echo "context cleanup must be idempotent: $out" >&2; exit 1; }
[[ "$(count_calls 'workspace close')" -eq 2 ]] || { echo "each workspace is closed once" >&2; exit 1; }
wp status 10; expect_rc 0 "status"
[[ "$out" == *'"branch":"issue/10-wp-b"'*'"dirty":true'* ]] || { echo "status must show the dirty package: $out" >&2; exit 1; }
wp cleanup 10; expect_rc 0 "non-forced cleanup"
[[ -d "$(wt_of b)" && "$(cat "$(wt_of b)/b.txt")" == "dialog" ]] || { echo "non-forced cleanup must keep the dirty worktree of b" >&2; exit 1; }
git -C "$repo" show-ref --verify --quiet refs/heads/issue/10-wp-a || { echo "non-forced cleanup must keep the unmerged branch of a" >&2; exit 1; }
[[ "$(git -C "$(wt_of a)" log --oneline "$base_sha"..HEAD 2>/dev/null | wc -l)" -eq 1 || "$(git -C "$repo" rev-list --count "$base_sha"..issue/10-wp-a)" -eq 1 ]] || { echo "the committed work of a must survive" >&2; exit 1; }
wp cleanup 10 --force; expect_rc 0 "forced cleanup"
[[ ! -d "$(wt_of b)" ]] || { echo "forced cleanup removes the dirty worktree" >&2; exit 1; }
git -C "$repo" show-ref --verify --quiet refs/heads/feature/keep && [[ -d "$tmp/keep-wt" ]] || { echo "the unrelated branch and worktree must survive every cleanup" >&2; exit 1; }
[[ "$(cat "$repo/a.txt")" == "a" && -z "$(git -C "$repo" status --porcelain)" ]] || { echo "the main working tree must be untouched by the blocked path" >&2; exit 1; }

# ---------------------------------------------------------------------------------------------
# (c) Stalled and timed-out delivery, issue 11: a's prompt stalls (8) although the text arrived;
# prompting again is refused (9) until observe proves delivery by the marker; then wait and
# collect READY. b's prompt times out (working, 0), one wait round times out (working), the next
# settles; collect READY. Neither context ever receives a second `agent prompt` for seq 1.
I=11
git -C "$repo" switch -q -c issue/11-topic
wp create 11 HEAD a b; expect_rc 0 "create issue 11"
mkdir -p "$repo/.claude/worktrees/workflow/issue-11"
printf 'mode = parallel\nissue = %s\n\n[a]\ngoal = Package a\nowns = a.txt\ntest = true\n\n[b]\ngoal = Package b\nowns = b.txt\ntest = true\n' "$I" >"$repo/.claude/worktrees/workflow/issue-11/packages.ini"
status[a]=idle; status[b]=idle; prompt[a]=stalled; prompt[b]=timeout; wait[a]=idle; wait[b]=timeout
render_scenario a b
effect_ready a; effect_ready b
reset_calls
for c in a b; do
  ctx_open "$c"; expect_rc 0 "open"
  write_prompt "$c" "$base_sha"
  agent_start "$c"; expect_rc 0 "start"
done
agent_prompt a; expect_rc 8 "stalled delivery"
[[ "$(field .outcome)" == ambiguous && "$(field .recorded)" == ambiguous ]] || { echo "a stall is ambiguous, never not-delivered: $out" >&2; exit 1; }
agent_prompt a; expect_rc 9 "duplicate refused"
[[ "$err" == *duplicate_prompt* ]] || { echo "the second prompt must be refused as duplicate_prompt: $err" >&2; exit 1; }
[[ "$(count_calls 'agent prompt iw11-wp-a')" -eq 1 ]] || { echo "an ambiguous prompt must never be resent" >&2; exit 1; }
status[a]=working; text[a]=$'Working on a\n<!-- iw-delivery 11/wp-a/1 -->\nstill working\n'
render_scenario a b
agent_observe a; expect_rc 0 "observe after stall"
[[ "$(field .delivered)" == true && "$(field .interactive)" == false ]] || { echo "observe must prove delivery by the marker: $out" >&2; exit 1; }
[[ "$(jq -r '.lastPrompt.outcome' "$repo/.claude/worktrees/workflow/issue-11/herdr/wp-a.json" | tr -d '\r')" == delivered ]] || { echo "observe must resolve the prompt to delivered" >&2; exit 1; }
agent_wait a; expect_rc 0 "wait a"
[[ "$(field .outcome)" == settled ]] || { echo "wait a must settle: $out" >&2; exit 1; }
status[a]=idle
render_scenario a b
collect a --base "$base_sha"; expect_rc 0 "collect a after stall"
[[ "$(field .status)" == READY_FOR_MERGE ]] || { echo "the stalled-but-delivered package must be READY: $out" >&2; exit 1; }
agent_prompt b; expect_rc 0 "timed-out delivery"
[[ "$(field .outcome)" == working && "$(field .recorded)" == delivered ]] || { echo "a timeout is delivered and working: $out" >&2; exit 1; }
status[b]=working
render_scenario a b
agent_wait b; expect_rc 0 "wait round 1 (timeout)"
[[ "$(field .outcome)" == working ]] || { echo "a timed-out wait round is working, never ambiguous: $out" >&2; exit 1; }
wait[b]=idle
render_scenario a b
agent_wait b; expect_rc 0 "wait round 2"
[[ "$(field .outcome)" == settled ]] || { echo "the second round settles: $out" >&2; exit 1; }
status[b]=idle
render_scenario a b
collect b --base "$base_sha"; expect_rc 0 "collect b"
[[ "$(field .status)" == READY_FOR_MERGE ]] || { echo "b must be READY: $out" >&2; exit 1; }
[[ "$(count_calls 'agent prompt iw11-wp-b')" -eq 1 && "$(count_calls 'agent prompt iw11-wp-a')" -eq 1 ]] || { echo "exactly one prompt per context on the stall/timeout path" >&2; exit 1; }
[[ "$(count_calls 'agent wait iw11-wp-b')" -eq 2 ]] || { echo "b needs two wait rounds" >&2; exit 1; }
[[ "$(calls_joined)" != *"send-keys"* ]] || { echo "the stall path must never send keys" >&2; exit 1; }
for c in a b; do ctx_close "$c"; expect_rc 0 "close"; done
wp merge 11 "$base_sha" issue/11-wp-a issue/11-wp-b; expect_rc 0 "merge issue 11"
wp finalize 11 issue/11-topic; expect_rc 0 "finalize issue 11"
git -C "$repo" reset -q --hard "$base_sha"

# ---------------------------------------------------------------------------------------------
# (d) Failed agent, issue 12: the agent vanishes while working (wait -> exited 10), collect is
# MISSING; the continuation closes and reopens the context and starts a fresh agent with
# CONTINUE: yes (bounded by max_continuations = 2). A stale BLOCKED predecessor report must
# stay MISSING; the agent vanishes again, so the merger refuses the package (no commits, exit 5).
I=12
git -C "$repo" switch -q -c issue/12-topic
wp create 12 HEAD a; expect_rc 0 "create issue 12"
mkdir -p "$repo/.claude/worktrees/workflow/issue-12"
printf 'mode = parallel\nissue = %s\n\n[a]\ngoal = Package a\nowns = a.txt\ntest = true\n\n[b]\ngoal = Package b\nowns = b.txt\ntest = true\n' "$I" >"$repo/.claude/worktrees/workflow/issue-12/packages.ini"
status[a]=idle; prompt[a]=working; wait[a]=gone
render_scenario a
effect_none a
reset_calls
ctx_open a; expect_rc 0 "open"
write_prompt a "$base_sha"
agent_start a; expect_rc 0 "start"
first_start="$(jq -r '.startedAt' "$repo/.claude/worktrees/workflow/issue-12/herdr/wp-a.json" | tr -d '\r')"
agent_prompt a; expect_rc 0 "prompt"
status[a]=working
render_scenario a
agent_wait a; expect_rc 10 "wait on a vanished agent"
[[ "$(field .outcome)" == exited ]] || { echo "a vanished agent is exited: $out" >&2; exit 1; }
status[a]=gone
render_scenario a
collect a --base "$base_sha"; expect_rc 3 "collect after exit"
[[ "$(field .status)" == MISSING && "$(field .evidence.agentStatus)" == gone ]] || { echo "no report after an exit is MISSING: $out" >&2; exit 1; }
max_continuations=2
for n in 1 2; do
  prev_start="$(jq -r '.startedAt' "$repo/.claude/worktrees/workflow/issue-12/herdr/wp-a.json" | tr -d '\r')"
  ctx_close a; expect_rc 0 "close before continuation $n"
  status[a]=idle; wait[a]=gone
  render_scenario a
  if [[ "$n" -eq 1 ]]; then
    report="$(report_of a)"
    mkdir -p "${report%/*}"
    printf '# report\n%s\nBLOCKER: first attempt\n' "$blocked_status" >"$report"
  fi
  wait_clock_past "$prev_start"
  if [[ "$n" -eq 1 ]]; then wait_clock_past "$(date -u -r "$report" +%Y-%m-%dT%H:%M:%SZ)"; fi
  ctx_open a; expect_rc 0 "reopen for continuation $n"
  write_prompt a "$base_sha" CONTINUE
  agent_start a; expect_rc 0 "fresh start $n"
  [[ "$(field .alreadyStarted)" == false ]] || { echo "the continuation must start a fresh agent" >&2; exit 1; }
  collect a --base "$base_sha"; expect_rc 3 "collect after fresh start $n"
  [[ "$(field .status)" == MISSING && "$(field .evidence.reportStale)" == true ]] || { echo "a fresh continuation must treat the predecessor report as stale: $out" >&2; exit 1; }
  [[ "$(field .evidence.reportMtime)" != null && "$(field .evidence.startedAt)" != null ]] || { echo "stale report evidence must include mtime and start time: $out" >&2; exit 1; }
  agent_prompt a; expect_rc 0 "prompt continuation $n"
  grep -Fxq 'CONTINUE: yes' "$fake_dir/prompts/iw12-wp-a.txt" || { echo "the continuation prompt must carry CONTINUE: yes" >&2; exit 1; }
  status[a]=working
  render_scenario a
  agent_wait a; expect_rc 10 "wait continuation $n"
  status[a]=gone
  render_scenario a
  collect a --base "$base_sha"; expect_rc 3 "collect continuation $n"
  [[ "$(field .status)" == MISSING ]] || { echo "still MISSING: $out" >&2; exit 1; }
  [[ "$(field .evidence.reportStale)" == true ]] || { echo "the predecessor report must remain stale after continuation $n: $out" >&2; exit 1; }
done
[[ "$(jq -r '.startedAt' "$repo/.claude/worktrees/workflow/issue-12/herdr/wp-a.json" | tr -d '\r')" != "$first_start" ]] || { echo "the record must belong to the fresh agent" >&2; exit 1; }
[[ "$(count_calls 'agent start iw12-wp-a')" -eq 3 && "$(count_calls 'agent prompt iw12-wp-a')" -eq 3 ]] || { echo "one start and one prompt per attempt (1 + 2 continuations)" >&2; exit 1; }
[[ "$(count_calls 'workspace close ws-a')" -eq 2 && "$(count_calls 'worktree open')" -eq 3 ]] || { echo "each continuation closes and reopens the context" >&2; exit 1; }
# Budget exhausted after 2 continuations -> BLOCKED: contexts closed, merge refused.
ctx_cleanup; expect_rc 0 "cleanup after failure"
[[ "$out" == '{"closed":1}' ]] || { echo "cleanup closes the last context: $out" >&2; exit 1; }
wp merge 12 "$base_sha" issue/12-wp-a; expect_rc 5 "merge of a package without commits is refused"
[[ "$err" == *"no commits"* ]] || { echo "merge must name the missing commits: $err" >&2; exit 1; }
[[ "$(calls_joined)" != *"send-keys"* ]] || { echo "the failed-agent path must never send keys" >&2; exit 1; }

# ---------------------------------------------------------------------------------------------
# (e) Cleanup after failure: idempotent, non-destructive; dirty work, unrelated branches and
# worktrees and untracked files survive; only --force removes the package worktree.
printf 'unfinished\n' >"$(wt_of a)/a.txt"
printf 'x\n' >"$repo/x.txt"
ctx_cleanup; expect_rc 0 "context cleanup again"
[[ "$out" == '{"closed":0}' ]] || { echo "context cleanup must be idempotent: $out" >&2; exit 1; }
wp cleanup 12; expect_rc 0 "cleanup"
# The refused merge had created a clean integration worktree; the first call removes it, keeps
# the dirty package worktree and its branch, and the second call changes nothing.
[[ "$(field .keptWorktrees)" == '["issue/12-wp-a"]' && "$(field .keptBranches)" == *'"issue/12-wp-a"'* ]] || { echo "cleanup must keep the dirty package and its branch: $out" >&2; exit 1; }
wp cleanup 12; expect_rc 0 "cleanup twice"; first="$out"
[[ "$(field .removedWorktrees)" == '[]' && "$(field .deletedBranches)" == '[]' ]] || { echo "the second cleanup must change nothing: $out" >&2; exit 1; }
wp cleanup 12; expect_rc 0 "cleanup thrice"
[[ "$out" == "$first" ]] || { echo "cleanup must be idempotent" >&2; exit 1; }
[[ -d "$(wt_of a)" && "$(cat "$(wt_of a)/a.txt")" == "unfinished" ]] || { echo "cleanup must keep the dirty worktree" >&2; exit 1; }
[[ -f "$repo/x.txt" ]] || { echo "cleanup must keep untracked files of the main tree" >&2; exit 1; }
git -C "$repo" show-ref --verify --quiet refs/heads/feature/keep && [[ -d "$tmp/keep-wt" ]] || { echo "the unrelated branch and worktree must survive" >&2; exit 1; }
wp cleanup 12 --force; expect_rc 0 "forced cleanup"; first="$out"
wp cleanup 12 --force; expect_rc 0 "forced cleanup twice"
[[ ! -d "$(wt_of a)" && "$out" == *'"removedWorktrees":[]'* ]] || { echo "forced cleanup must remove once and then be a no-op" >&2; exit 1; }
[[ -f "$repo/x.txt" && -d "$tmp/keep-wt" ]] || { echo "forced cleanup must still keep unrelated things" >&2; exit 1; }
rm -f "$repo/x.txt"

# ---------------------------------------------------------------------------------------------
# (g) Single mode, issue 13: one workspace on the main working tree, the implementer works
# uncommitted, collect is READY_FOR_VERIFICATION although the tree is dirty (that is what the
# verifier expects), the context is closed before the verifier.
I=13
git -C "$repo" switch -q -c issue/13-topic
status[single]=idle; prompt[single]=idle
render_scenario single
cat >"$fake_dir/effects/iw13-single.sh" <<EOF
set -euo pipefail
printf 'single change\n' >"$repo/a.txt"
mkdir -p "$(dirname "$(report_of single)")"
printf '# report\n%s\n' "$ready_verify" >"$(report_of single)"
EOF
reset_calls
ctx_open single; expect_rc 0 "open single"
[[ "$(field .kind)" == workspace && "$(field .path)" == "$root" ]] || { echo "single mode opens a workspace on the main tree: $out" >&2; exit 1; }
write_prompt single
agent_start single; expect_rc 0 "start single"
agent_prompt single; expect_rc 0 "prompt single"
grep -Fxq 'MODE: single' "$fake_dir/prompts/iw13-single.txt" && grep -Fxq 'ROLE: issue-implementer' "$fake_dir/prompts/iw13-single.txt" && grep -Fxq "CONTRACT: $contract" "$fake_dir/prompts/iw13-single.txt" && grep -Fq "REPORT: $(report_of single)" "$fake_dir/prompts/iw13-single.txt" || { echo "the single prompt must carry MODE: single, the contract path and the report path" >&2; exit 1; }
collect single; expect_rc 0 "collect single"
[[ "$(field .status)" == READY_FOR_VERIFICATION && "$(field .evidence.dirty)" == true ]] || { echo "single mode collects READY_FOR_VERIFICATION on a dirty main tree: $out" >&2; exit 1; }
ctx_close single; expect_rc 0 "close single"
[[ "$(verbs_of single)" == "workspace create|agent start|agent prompt|workspace close|" ]] || { echo "single sequence wrong: $(verbs_of single)" >&2; exit 1; }
[[ "$(cat "$repo/a.txt")" == "single change" ]] || { echo "the single implementer's change must be in the main tree" >&2; exit 1; }
git -C "$repo" checkout -q -- a.txt

# ---------------------------------------------------------------------------------------------
# (f) The verifier/fixer loop stays orchestrator prose and the only PASS authority: nothing in
# the script chain emits a verdict, and the skill keeps the bounded fix loop with a fresh verifier.
for f in "$scripts"/herdr*.sh "$wp_sh" "$fake"; do
  if grep -Eq 'WORKFLOW_RESULT|VERIFICATION: PASS' "$f"; then echo "$f must never emit a verdict" >&2; exit 1; fi
done
grep -Fq 'fresh `acceptance-verifier` context' "$skill" && grep -Fq 'Never call the work complete' "$skill" \
  && grep -Fq 'remains the only PASS authority' "$skill" || { echo "the skill must keep the verifier/fixer loop as the only PASS authority" >&2; exit 1; }
grep -Fq 'herdr-agent.sh" start <number> <ctx>' "$skill" && grep -Fq 'herdr-result.sh" collect <number> <ctx> --report' "$skill" \
  || { echo "the skill must run the chain this fixture exercises" >&2; exit 1; }
# The chain never runs git commands that the skill reserves for work-packages.sh
# (`git worktree list` is a read-only query and stays allowed).
for f in "$ctx_sh" "$agent_sh" "$result_sh"; do
  code="$(grep -v '^[[:space:]]*#' "$f")"
  if grep -Eq 'git worktree (add|remove|prune|move|lock|unlock|repair)|branch -D|git switch|git checkout|git reset|git clean|git merge|git commit|git push' <<<"$code"; then
    echo "$f must leave git to work-packages.sh" >&2; exit 1
  fi
done

# ---------------------------------------------------------------------------------------------
# (g) The selection and planning roles on Herdr (ISSUE-017): selector -> planner -> work-package
# planner, each in its own role context, each result read from the report file the role wrote.
# The planner's first run is cut off before it writes its status line, so the reader exits 3 and
# the orchestrator closes the context, reopens it and starts ONE fresh agent with CONTINUE: yes.
I=9
sel_contract="$plugin_root/roles/issue-selector.md"
plan_contract="$plugin_root/roles/issue-planner.md"
wpp_contract="$plugin_root/roles/work-package-planner.md"
for f in "$sel_contract" "$plan_contract" "$wpp_contract"; do
  [[ -f "$f" ]] || { echo "$f must exist" >&2; exit 1; }
done
select_dir="$root/.claude/worktrees/workflow/select"
issue_dir="$root/.claude/worktrees/workflow/issue-$I"
rm -rf "$select_dir" "$issue_dir/herdr" "$issue_dir/reports"
select_report="$select_dir/select.md"
plan_file="$issue_dir/plan.md"
packages_report="$issue_dir/reports/packages.md"
rm -f "$plan_file"


write_profiles '[profile issue-implementer]' 'kind = claude' \
  '[profile issue-selector]' 'kind = claude' \
  '[profile issue-planner]' 'kind = claude' \
  '[profile work-package-planner]' 'kind = claude'

rm -f "$fake_dir/scenario"
scenario_profiles
scenario 'agent list' 0 '{"type":"agent_list","agents":[]}\n'
role_scenarios sel "select/role-sel" iwselect-sel
role_scenarios plan "issue-$I/role-plan" "iw$I-plan"
role_scenarios wpp "issue-$I/role-wpp" "iw$I-wpp"
reset_calls

# The simulated roles: each writes its report file at the moment the prompt is delivered.
cat >"$fake_dir/effects/iwselect-sel.sh" <<EOF
set -euo pipefail
mkdir -p "$issue_dir" "$select_dir"
printf '{"number":$I,"title":"topic"}\n' >"$issue_dir/issue.json"
printf 'ISSUE_SELECTION: READY\nISSUE_NUMBER: $I\nISSUE_JSON: $issue_dir/issue.json\nTITLE: topic\n' >"$select_report"
EOF
# The planner is cut off in its first run: it writes the checkpoint but no PLAN_STATUS line.
cat >"$fake_dir/effects/iw$I-plan.sh" <<EOF
set -euo pipefail
mkdir -p "$issue_dir"
if [[ -f "$plan_file" ]]; then
  mkdir -p "$issue_dir/plan"
  printf '1. Change src/a.sh\n' >"$issue_dir/plan/steps.md"
  printf '# Plan for issue #$I\n\n## Sections\n\n| Section | File | Bytes | Summary |\n|---|---|---|---|\n| CURRENT STATE | plan/current-state.md | 1234 | STATUS: two modules |\n| IMPLEMENTATION STEPS | plan/steps.md | 19 | three steps |\n\n## Acceptance criteria\n\n- AC1 the index lists every section file\n\nSTEPS: 3\nFILES: 4\nPLAN_STATUS: READY\n' >"$plan_file"
else
  printf '# Plan for issue #$I\n\n## Progress\n\nNext: section 2\n' >"$plan_file"
fi
EOF
cat >"$fake_dir/effects/iw$I-wpp.sh" <<EOF
set -euo pipefail
mkdir -p "$issue_dir/reports"
printf 'WORK PACKAGES: 2 packages in 1 waves\nMANIFEST: .claude/worktrees/workflow/issue-$I/packages.ini\nWAVES: [["a","b"]]\n' >"$packages_report"
EOF

# 1. Select: the literal issue `select`, the context role-sel, the report under workflow/select/.
role_open select sel; expect_rc 0 "open select role-sel"
[[ "$(field .kind)" == workspace && "$(field .path)" == "$root" && "$(field .ctx)" == "role-sel" ]] \
  || { echo "role-sel must be a workspace on the repository root: $out" >&2; exit 1; }
sel_prompt="$select_dir/herdr/role-sel.prompt.md"
mkdir -p "$(dirname "$sel_prompt")"
printf 'ROLE: issue-selector\nCONTRACT: %s\nSELECTOR: next\nWORKFLOW_DIR: %s/.claude/worktrees/workflow\nREPORT: %s\n' \
  "$sel_contract" "$root" "$select_report" >"$sel_prompt"
role_start select sel issue-selector; expect_rc 0 "start iwselect-sel"
role_prompt select sel issue-selector "$sel_prompt"; expect_rc 0 "prompt iwselect-sel"
grep -Fxq "CONTRACT: $sel_contract" "$fake_dir/prompts/iwselect-sel.txt" \
  && grep -Fxq "REPORT: $select_report" "$fake_dir/prompts/iwselect-sel.txt" \
  || { echo "the selector prompt must carry the contract and the report path" >&2; exit 1; }
run "$result_sh" role select role-sel --report "$select_report" --status-key ISSUE_SELECTION --accept 'READY'
expect_rc 0 "role select role-sel"
[[ "$(field .status)" == READY && "$(field .fields.ISSUE_NUMBER)" == "$I" ]] || { echo "the selector result is wrong: $out" >&2; exit 1; }
[[ "$(field .fields.ISSUE_JSON)" == "$issue_dir/issue.json" && -f "$issue_dir/issue.json" ]] || { echo "the selector must save issue.json: $out" >&2; exit 1; }
role_close select sel; expect_rc 0 "close select role-sel"
[[ "$(role_verbs sel iwselect-sel "select/role-sel")" == "workspace create|agent start|agent prompt|workspace close|" ]] \
  || { echo "the selector sequence is wrong: $(role_verbs sel iwselect-sel "select/role-sel")" >&2; exit 1; }
[[ ! -f "$select_dir/herdr/role-sel.json" ]] || { echo "the selector record must be gone after close" >&2; exit 1; }

# 2. Plan: the first run writes no PLAN_STATUS line -> exit 3, one bounded continuation with a
# fresh agent (close, reopen, CONTINUE: yes) -> READY. The planner writes nothing but the plan.
plan_prompt="$issue_dir/herdr/role-plan.prompt.md"
write_plan_prompt() {
  mkdir -p "$(dirname "$plan_prompt")"
  printf 'ROLE: issue-planner\nCONTRACT: %s\nREPO: %s\nISSUE: %s\nISSUE_JSON: %s/issue.json\nPLAN: %s\nREPORT: %s\n' \
    "$plan_contract" "$root" "$I" "$issue_dir" "$plan_file" "$plan_file" >"$plan_prompt"
  [[ "${1:-}" != CONTINUE ]] || printf 'CONTINUE: yes\n' >>"$plan_prompt"
}
role_open "$I" plan; expect_rc 0 "open role-plan"
write_plan_prompt
role_start "$I" plan issue-planner; expect_rc 0 "start iw$I-plan"
jq -e '.role == "issue-planner" and .adapter == "claude-agent" and (.gates | index("plan-write"))' "$issue_dir/herdr/role-plan.json" >/dev/null \
  || { echo "the planner record must name its role, adapter and gates: $(cat "$issue_dir/herdr/role-plan.json")" >&2; exit 1; }
role_prompt "$I" plan issue-planner "$plan_prompt"; expect_rc 0 "prompt iw$I-plan"
run "$result_sh" role "$I" role-plan --report "$plan_file" --status-key PLAN_STATUS --accept 'READY'
[[ $rc -eq 3 && "$(field .status)" == MALFORMED ]] || { echo "an interrupted planner must exit 3: $rc $out" >&2; exit 1; }
role_close "$I" plan; expect_rc 0 "close role-plan after the interruption"
# The continuation: a fresh agent, the same inputs plus CONTINUE: yes, within the bound.
role_open "$I" plan; expect_rc 0 "reopen role-plan"
write_plan_prompt CONTINUE
role_start "$I" plan issue-planner; expect_rc 0 "start the continuation of iw$I-plan"
role_prompt "$I" plan issue-planner "$plan_prompt"; expect_rc 0 "prompt the continuation of iw$I-plan"
grep -Fxq 'CONTINUE: yes' "$fake_dir/prompts/iw$I-plan.txt" || { echo "the continuation must carry CONTINUE: yes" >&2; exit 1; }
run "$result_sh" role "$I" role-plan --report "$plan_file" --status-key PLAN_STATUS --accept 'READY'
expect_rc 0 "role role-plan after the continuation"
[[ "$(field .status)" == READY && "$(field .fields.STEPS)" == 3 ]] || { echo "the continued planner must be READY: $out" >&2; exit 1; }
# ISSUE-021: the plan is an index; its table rows and acceptance list never become result fields.
[[ "$(field '.fields | keys | join(",")')" == 'FILES,PLAN_STATUS,STEPS' ]] || { echo "the index table must not leak into the planner fields: $out" >&2; exit 1; }
# The gate of the plan presentation, unchanged: no ## Progress block, PLAN_STATUS: READY last.
progress_lines="$(grep -c '^## Progress' "$plan_file" || true)"
[[ "$progress_lines" -eq 0 ]] || { echo "the finished plan must carry no ## Progress block" >&2; exit 1; }
[[ "$(tail -n 1 "$plan_file" | tr -d '\r')" == 'PLAN_STATUS: READY' ]] || { echo "PLAN_STATUS: READY must be the last line of the plan" >&2; exit 1; }
role_close "$I" plan; expect_rc 0 "close role-plan"
[[ "$(count_calls "agent start iw$I-plan")" -eq 2 ]] || { echo "the planner must have been started exactly twice, got $(count_calls "agent start iw$I-plan")" >&2; exit 1; }
[[ "$(role_verbs plan "iw$I-plan" "issue-$I/role-plan")" == "workspace create|agent start|agent prompt|workspace close|workspace create|agent start|agent prompt|workspace close|" ]] \
  || { echo "the planner sequence is wrong: $(role_verbs plan "iw$I-plan" "issue-$I/role-plan")" >&2; exit 1; }
[[ ! -f "$issue_dir/herdr/role-plan.json" ]] || { echo "the planner record must be gone after close" >&2; exit 1; }
# The planner wrote nothing but the plan: no report of its own, no source change.
[[ ! -f "$issue_dir/reports/plan.md" ]] || { echo "the planner must write no second report file" >&2; exit 1; }

# 3. Split: the work-package planner reports into reports/packages.md, with a key that has a space.
wpp_prompt="$issue_dir/herdr/role-wpp.prompt.md"
role_open "$I" wpp; expect_rc 0 "open role-wpp"
mkdir -p "$(dirname "$wpp_prompt")"
printf 'ROLE: work-package-planner\nCONTRACT: %s\nREPO: %s\nISSUE: %s\nISSUE_JSON: %s/issue.json\nPLAN: %s\nHEAD: %s\nREPORT: %s\n' \
  "$wpp_contract" "$root" "$I" "$issue_dir" "$plan_file" "$(git -C "$repo" rev-parse HEAD)" "$packages_report" >"$wpp_prompt"
role_start "$I" wpp work-package-planner; expect_rc 0 "start iw$I-wpp"
role_prompt "$I" wpp work-package-planner "$wpp_prompt"; expect_rc 0 "prompt iw$I-wpp"
run "$result_sh" role "$I" role-wpp --report "$packages_report" --status-key 'WORK PACKAGES' --accept 'single|[0-9]+ packages in [0-9]+ waves'
expect_rc 0 "role role-wpp"
[[ "$(field .status)" == "2 packages in 1 waves" ]] || { echo "the work-package planner result is wrong: $out" >&2; exit 1; }
role_close "$I" wpp; expect_rc 0 "close role-wpp"
[[ "$(role_verbs wpp "iw$I-wpp" "issue-$I/role-wpp")" == "workspace create|agent start|agent prompt|workspace close|" ]] \
  || { echo "the work-package planner sequence is wrong: $(role_verbs wpp "iw$I-wpp" "issue-$I/role-wpp")" >&2; exit 1; }
[[ ! -f "$issue_dir/herdr/role-wpp.json" ]] || { echo "the work-package planner record must be gone after close" >&2; exit 1; }
# No key was ever sent to a role agent, and cleanup finds nothing left to close.
if grep -Fq 'agent send-keys' <<<"$(calls_joined)"; then echo "no key may be sent to a role agent" >&2; exit 1; fi
ctx_cleanup; expect_rc 0 "cleanup after the roles"
[[ "$(field .closed)" == 0 ]] || { echo "every role context must already be closed: $out" >&2; exit 1; }

# A merger that settles without writing its report is not a result (ISSUE-018): the reader exits 3
# MISSING, the workflow stops with the report path, and the merger is never prompted again — a
# half-merged integration worktree is not a state to resume blindly. That stop is the APPROVE
# path; in AUTO the same exit 3 closes role-merge, `work-packages.sh rebuild` replaces the partial
# integration from the package branch commits, and a fresh role-merge context (REPAIR: <r>) is
# prompted — the old merger context is still never prompted twice.
I=9
issue_branch="issue/9-topic"
write_profiles "${impl_profile[@]}"
rm -f "$(merge_report_of 3)"
role_scenarios merge "issue-$I/role-merge" "iw$I-merge"
effect_merge_silent
reset_calls
role_open "$I" merge; expect_rc 0 "open role-merge for the missing report"
write_merge_prompt 3 issue/9-integration "a b" no
role_start "$I" merge implementation-merger; expect_rc 0 "start the silent merger"
role_prompt "$I" merge implementation-merger "$(merge_prompt_of)"; expect_rc 0 "prompt the silent merger"
merge_result 3; expect_rc 3 "a merger without a report must exit 3"
[[ "$(field .status)" == MISSING && "$(field .reportStatus)" == null ]] || { echo "a missing merger report must be MISSING: $out" >&2; exit 1; }
[[ "$(field .reportFile)" == "$(merge_report_of 3)" ]] || { echo "the reader must name the report path: $out" >&2; exit 1; }
role_close "$I" merge; expect_rc 0 "close role-merge after the missing report"
[[ "$(count_calls "agent prompt")" -eq 1 ]] || { echo "a merger is never prompted twice: $(calls_joined)" >&2; exit 1; }

# A planner profile on a kind without the gate adapter is refused before Herdr is called: the
# planner's gates (run-quiet, bounded inspection, plan-only writes) are never dropped.
write_profiles '[profile issue-implementer]' 'kind = claude' \
  '[profile issue-planner]' 'kind = codex' 'args = --model gpt-x'
reset_calls
role_open "$I" plan; expect_rc 0 "open role-plan for the refusal"
role_start "$I" plan issue-planner
[[ $rc -eq 64 && "$err" == *gates_unenforceable* ]] || { echo "a planner on a kind without gates must be refused with 64: $rc $err" >&2; exit 1; }
[[ "$(count_calls "agent start")" -eq 0 ]] || { echo "the refusal must happen before any agent start" >&2; exit 1; }
role_close "$I" plan; expect_rc 0 "close role-plan after the refusal"
write_profiles "${impl_profile[@]}"

# ---------------------------------------------------------------------------------------------
# (h) Verification, fixing and close as Herdr roles (ISSUE-019): the verifier runs in role-verify,
# the fixer in role-fix, and every verdict comes from the report file the role wrote. FAIL -> fix ->
# a FRESH verifier context -> PASS; a BLOCKED verifier stops with exit 7; a verifier that vanished
# without a report is exit 3 MISSING with the agent evidence and is never read as FAIL; and an
# exhausted fix budget never turns into PASS.
I=9
verifier_contract="$plugin_root/roles/acceptance-verifier.md"
fixer_contract="$plugin_root/roles/implementation-fixer.md"
for f in "$verifier_contract" "$fixer_contract"; do
  [[ -f "$f" ]] || { echo "$f must exist" >&2; exit 1; }
done
issue_dir="$root/.claude/worktrees/workflow/issue-$I"
verify_report_of() { printf '%s/verification-%s.md' "$issue_dir" "$1"; }
fix_report_of() { printf '%s/fix-%s.md' "$issue_dir" "$1"; }
verify_prompt_of() { printf '%s/herdr/role-verify.prompt.md' "$issue_dir"; }
fix_prompt_of() { printf '%s/herdr/role-fix.prompt.md' "$issue_dir"; }
# write_verify_prompt <attempt> <implementation report> [ci|local]: exactly the lines of step 5,
# FULL_GATE_MODE included in every attempt (default local, the fail-closed mode; issue #80).
write_verify_prompt() {
  local f="$issue_dir/herdr/role-verify.prompt.md"
  mkdir -p "${f%/*}"
  printf 'ROLE: acceptance-verifier\nCONTRACT: %s\nREPO: %s\nISSUE: %s\nISSUE_JSON: %s/issue.json\nPLAN: %s/plan.md\nIMPLEMENTATION_REPORT: %s\nREPORT: %s\nFULL_GATE_MODE: %s\n' \
    "$verifier_contract" "$root" "$I" "$issue_dir" "$issue_dir" "$2" "$issue_dir/verification-$1.md" "${3:-local}" >"$f"
}
# write_fix_prompt <attempt> <verification report>: exactly the lines of step 6.1.
write_fix_prompt() {
  local f="$issue_dir/herdr/role-fix.prompt.md"
  mkdir -p "${f%/*}"
  printf 'ROLE: implementation-fixer\nCONTRACT: %s\nREPO: %s\nISSUE: %s\nISSUE_JSON: %s/issue.json\nPLAN: %s/plan.md\nVERIFICATION_REPORT: %s\nREPORT: %s\n' \
    "$fixer_contract" "$root" "$I" "$issue_dir" "$issue_dir" "$2" "$issue_dir/fix-$1.md" >"$f"
}
# effect_verify <attempt> <PASS|FAIL|BLOCKED>: the simulated verifier writes its report only. A
# BLOCKED verdict never ran the full gate, so its FULL_GATE line is SKIPPED, never BLOCKED.
effect_verify() {
  local report="$issue_dir/verification-$1.md" gate
  gate="$2"; [[ "$2" == BLOCKED ]] && gate=SKIPPED
  {
    echo 'set -euo pipefail'
    echo "mkdir -p '$issue_dir'"
    echo "printf '# verification report\\nCRITERIA: 2/1/0\\nFULL_GATE: $gate\\nVERIFICATION: $2\\n' > '$report'"
  } >"$fake_dir/effects/iw$I-verify.sh"
}
effect_verify_silent() { printf 'set -euo pipefail\n:\n' >"$fake_dir/effects/iw$I-verify.sh"; }
# effect_fix <attempt> <status>: the simulated fixer writes fix-<attempt>.md and nothing else.
effect_fix() {
  local report="$issue_dir/fix-$1.md"
  {
    echo 'set -euo pipefail'
    echo "mkdir -p '$issue_dir'"
    echo "printf '# fix report\\nCHANGED_PATHS: 1\\nROOT_CAUSE: off by one\\nFIX_STATUS: $2\\n' > '$report'"
  } >"$fake_dir/effects/iw$I-fix.sh"
}
# verify_result <attempt> [ci|local]: the reader of step 5; ci mode accepts READY_FOR_CI instead of
# PASS, so a verdict of the other mode is MALFORMED (issue #80).
verify_result() {
  if [[ "${2:-local}" == ci ]]; then
    run "$result_sh" role "$I" role-verify --report "$issue_dir/verification-$1.md" \
      --status-key VERIFICATION --accept 'READY_FOR_CI|FAIL'
  else
    run "$result_sh" role "$I" role-verify --report "$issue_dir/verification-$1.md" \
      --status-key VERIFICATION --accept 'PASS|FAIL'
  fi
}
fix_result() {
  run "$result_sh" role "$I" role-fix --report "$issue_dir/fix-$1.md" \
    --status-key FIX_STATUS --accept READY_FOR_REVERIFICATION
}
# run_verify <attempt> <verdict>: the whole lifecycle of step 5 for one attempt.
run_verify() {
  role_open "$I" verify; expect_rc 0 "open role-verify attempt $1"
  write_verify_prompt "$1" "$issue_dir/reports/single.md"
  effect_verify "$1" "$2"
  role_start "$I" verify acceptance-verifier; expect_rc 0 "start iw$I-verify attempt $1"
  role_prompt "$I" verify acceptance-verifier "$(verify_prompt_of)"; expect_rc 0 "prompt iw$I-verify attempt $1"
  verify_result "$1"
}

# The verifier and the fixer get their runtime from their profiles like every other role. The
# verifier declares no gate; the fixer declares `no-full-gate`, so its codex profile asserts `gates = hooks`.
write_profiles '[profile acceptance-verifier]' 'kind  = gemini' 'model = provider-model-x' \
  'args  = --model ${model}' \
  '[profile implementation-fixer]' 'kind  = codex' 'model = gpt-6-astra' 'mode  = background' \
  'args  = -m ${model} --profile background' 'gates = hooks'
rm -rf "$issue_dir/herdr"
rm -f "$(verify_report_of 1)" "$(verify_report_of 2)" "$(verify_report_of 3)" "$(fix_report_of 1)"
mkdir -p "$issue_dir/reports"
printf 'IMPLEMENTATION_STATUS: READY_FOR_VERIFICATION\n' >"$issue_dir/reports/single.md"
rm -f "$fake_dir/scenario"
scenario_profiles
scenario 'agent list' 0 '{"type":"agent_list","agents":[]}\n'
role_scenarios verify "issue-$I/role-verify" "iw$I-verify"
role_scenarios fix "issue-$I/role-fix" "iw$I-fix"
reset_calls

# Attempt 1: FAIL. The verdict is the report line, not the agent state (the fake reports idle).
run_verify 1 FAIL; expect_rc 0 "role role-verify attempt 1"
[[ "$(field .status)" == FAIL ]] || { echo "the first verdict must be FAIL: $out" >&2; exit 1; }
[[ "$(field .reportFile)" == "$(verify_report_of 1)" ]] || { echo "the reader must name verification-1.md: $out" >&2; exit 1; }
role_close "$I" verify; expect_rc 0 "close role-verify after attempt 1"
[[ ! -f "$issue_dir/herdr/role-verify.json" ]] || { echo "the verifier record must be gone after close" >&2; exit 1; }

# The fixer runs in its own context and reports READY_FOR_REVERIFICATION - never a verdict.
role_open "$I" fix; expect_rc 0 "open role-fix"
write_fix_prompt 1 "$(verify_report_of 1)"
effect_fix 1 READY_FOR_REVERIFICATION
role_start "$I" fix implementation-fixer; expect_rc 0 "start iw$I-fix"
jq -e '.role == "implementation-fixer" and .profile.mode == "background" and .gates == ["no-full-gate"] and .gatesEnforcedBy == "profile:hooks"
  and (.argv | index("--agent")) == null' "$issue_dir/herdr/role-fix.json" >/dev/null \
  || { echo "the fixer record must name the role and the profile runtime: $(cat "$issue_dir/herdr/role-fix.json")" >&2; exit 1; }
role_prompt "$I" fix implementation-fixer "$(fix_prompt_of)"; expect_rc 0 "prompt iw$I-fix"
fix_result 1; expect_rc 0 "role role-fix attempt 1"
[[ "$(field .status)" == READY_FOR_REVERIFICATION ]] || { echo "the fixer result is wrong: $out" >&2; exit 1; }
role_close "$I" fix; expect_rc 0 "close role-fix"
fix_report_text="$(cat "$(fix_report_of 1)")"
if grep -Eq 'VERIFICATION: (PASS|FAIL|BLOCKED)' <<<"$fix_report_text"; then
  echo "the fixer must never write a verdict of its own" >&2; exit 1
fi

# Attempt 2: a FRESH verifier context judges the fix and reports PASS.
run_verify 2 PASS; expect_rc 0 "role role-verify attempt 2"
[[ "$(field .status)" == PASS ]] || { echo "the second verdict must be PASS: $out" >&2; exit 1; }
role_close "$I" verify; expect_rc 0 "close role-verify after attempt 2"
[[ "$(count_calls "agent start iw$I-verify")" -eq 2 ]] \
  || { echo "the verifier must have been started exactly twice, got $(count_calls "agent start iw$I-verify")" >&2; exit 1; }
[[ "$(role_verbs verify "iw$I-verify" "issue-$I/role-verify")" == "workspace create|agent start|agent prompt|workspace close|workspace create|agent start|agent prompt|workspace close|" ]] \
  || { echo "each verification attempt must run in a fresh context: $(role_verbs verify "iw$I-verify" "issue-$I/role-verify")" >&2; exit 1; }
[[ -f "$(verify_report_of 1)" && -f "$(verify_report_of 2)" ]] \
  || { echo "the report paths verification-<attempt>.md must be kept" >&2; exit 1; }
if grep -Fq 'agent send-keys' <<<"$(calls_joined)"; then echo "no key may be sent to a verifier or fixer" >&2; exit 1; fi

# A BLOCKED verifier is exit 7 and stops the workflow - it never enters the fix loop.
run_verify 3 BLOCKED; expect_rc 7 "a BLOCKED verifier must exit 7"
[[ "$(field .status)" == BLOCKED ]] || { echo "a BLOCKED verifier must report BLOCKED: $out" >&2; exit 1; }
role_close "$I" verify; expect_rc 0 "close role-verify after BLOCKED"

# A verifier whose agent is gone and that wrote no report is a runtime failure, never a FAIL:
# exit 3 MISSING, with the vanished agent as evidence and the report path named.
rm -f "$(verify_report_of 4)"
rm -f "$fake_dir/scenario"
scenario_profiles
scenario 'agent list' 0 '{"type":"agent_list","agents":[]}\n'
scenario "agent get iw$I-verify" 1 '' "$(herdr_error agent_not_found "agent target iw$I-verify not found")"
role_scenarios verify "issue-$I/role-verify" "iw$I-verify"
effect_verify_silent
reset_calls
role_open "$I" verify; expect_rc 0 "open role-verify for the vanished agent"
write_verify_prompt 4 "$issue_dir/reports/single.md"
role_start "$I" verify acceptance-verifier; expect_rc 0 "start the silent verifier"
role_prompt "$I" verify acceptance-verifier "$(verify_prompt_of)"
expect_rc 10 "a vanished verifier must be reported as exited, not as a verdict"
[[ "$err" == *agent_gone* ]] || { echo "the exited verifier must name the Herdr failure: $err" >&2; exit 1; }
verify_result 4; expect_rc 3 "a verifier without a report must exit 3"
[[ "$(field .status)" == MISSING && "$(field .reportStatus)" == null ]] \
  || { echo "a missing verification report must be MISSING, never FAIL: $out" >&2; exit 1; }
[[ "$(field .reportFile)" == "$(verify_report_of 4)" ]] || { echo "the reader must name the report path: $out" >&2; exit 1; }
[[ "$(field .evidence.agentStatus)" == gone ]] \
  || { echo "the vanished verifier must show up as evidence.agentStatus gone: $out" >&2; exit 1; }
role_close "$I" verify; expect_rc 0 "close role-verify after the runtime failure"

# An exhausted fix budget never becomes PASS: three FAIL verdicts in a row stay FAIL, and no
# verification report of this run carries a PASS line the orchestrator could mistake for one.
rm -f "$fake_dir/scenario"
scenario_profiles
scenario 'agent list' 0 '{"type":"agent_list","agents":[]}\n'
role_scenarios verify "issue-$I/role-verify" "iw$I-verify"
role_scenarios fix "issue-$I/role-fix" "iw$I-fix"
reset_calls
for attempt in 5 6 7; do
  rm -f "$(verify_report_of "$attempt")"
  run_verify "$attempt" FAIL; expect_rc 0 "role role-verify attempt $attempt"
  [[ "$(field .status)" == FAIL ]] || { echo "attempt $attempt must stay FAIL: $out" >&2; exit 1; }
  role_close "$I" verify; expect_rc 0 "close role-verify attempt $attempt"
  [[ ! -f "$issue_dir/herdr/role-verify.json" ]] || { echo "the verifier record must be gone after attempt $attempt" >&2; exit 1; }
done
for attempt in 5 6 7; do
  attempt_text="$(cat "$(verify_report_of "$attempt")")"
  if grep -Fq 'VERIFICATION: PASS' <<<"$attempt_text"; then
    echo "an exhausted fix budget must never produce a PASS" >&2; exit 1
  fi
done
grep -Fq 'defaulting to `5`' "$skill" || { echo "the fix loop must stay bounded by CLAUDE_ISSUE_MAX_FIX_ATTEMPTS" >&2; exit 1; }

# Sentinel full gate (ISSUE-078): the verifier runs phase 1 (the focused tests and every acceptance
# criterion) completely, and the complete verification gate only when phase 1 is all green. The
# full gate is a sentinel script that counts its calls; scenario A (focused test fails) and B
# (criterion FAIL with green focused tests) end FAIL, C (criterion BLOCKED) ends BLOCKED - all
# three with FULL_GATE: SKIPPED and 0 sentinel calls - and D (all green) calls it exactly once.
gate_fixture="$root/.claude/worktrees/workflow/issue-$I/full-gate-fixture"
rm -rf "$gate_fixture"
mkdir -p "$gate_fixture"
gate_calls="$gate_fixture/full-gate.calls"
printf '#!/usr/bin/env bash\necho call >>"%s"\nexit 0\n' "$gate_calls" >"$gate_fixture/full-gate.sh"
printf '#!/usr/bin/env bash\nexit 0\n' >"$gate_fixture/focused-pass.sh"
printf '#!/usr/bin/env bash\nexit 1\n' >"$gate_fixture/focused-fail.sh"
gate_call_count() { if [[ -f "$gate_calls" ]]; then wc -l <"$gate_calls" | tr -d ' \r'; else echo 0; fi; }
verify_commands_of() { local r; r="$(verify_report_of "$1")"; printf '%s.d/commands.md' "${r%.md}"; }
# effect_verify_phased <attempt> <focused script> <criterion: PASS|FAIL|BLOCKED>: the simulated
# verifier runs every phase-1 check without stopping at the first failure, records each command
# and its exit code in verification-<attempt>.d/commands.md, runs full-gate.sh only when phase 1
# is all PASS (otherwise records FULL_GATE: SKIPPED with the reason) and writes the report index
# with CRITERIA, FULL_GATE and VERIFICATION as its last line. The mode comes from the
# FULL_GATE_MODE line of its prompt file (issue #80): `ci` never calls full-gate.sh and ends a
# green phase 1 with FULL_GATE: CI_PENDING and READY_FOR_CI; absent or any other value is local.
effect_verify_phased() {
  local report commands; report="$(verify_report_of "$1")"; commands="$(verify_commands_of "$1")"
  cat >"$fake_dir/effects/iw$I-verify.sh" <<EOF
set -uo pipefail
mode=\$(tr -d '\r' <'$(verify_prompt_of)' | sed -nE 's/^FULL_GATE_MODE: (ci|local)$/\1/p' | head -n 1)
[[ "\$mode" == ci ]] || mode=local
mkdir -p '$(dirname "$commands")'
: >'$commands'
focused_rc=0
bash '$2' || focused_rc=\$?
printf 'bash %s | exit %s | phase 1\n' '$2' "\$focused_rc" >>'$commands'
criterion='$3'
case "\$criterion" in PASS) criterion_rc=0 ;; BLOCKED) criterion_rc=2 ;; *) criterion_rc=1 ;; esac
printf 'criterion AC1 | exit %s | %s | phase 1\n' "\$criterion_rc" "\$criterion" >>'$commands'
if [[ "\$criterion" == BLOCKED ]]; then
  verdict=BLOCKED; gate=SKIPPED; counts=0/0/1
  printf 'FULL_GATE: SKIPPED | reason: phase 1 has a BLOCKED criterion\n' >>'$commands'
elif [[ \$focused_rc -ne 0 || "\$criterion" != PASS ]]; then
  verdict=FAIL; gate=SKIPPED
  if [[ "\$criterion" == PASS ]]; then counts=1/0/0; else counts=0/1/0; fi
  printf 'FULL_GATE: SKIPPED | reason: phase 1 not green (focused exit %s, criterion %s)\n' "\$focused_rc" "\$criterion" >>'$commands'
elif [[ "\$mode" == ci ]]; then
  counts=1/0/0; gate=CI_PENDING; verdict=READY_FOR_CI
  printf 'FULL_GATE: CI_PENDING | reason: FULL_GATE_MODE ci, deferred to the required PR-CI check\n' >>'$commands'
else
  gate_rc=0
  bash '$gate_fixture/full-gate.sh' || gate_rc=\$?
  printf 'bash %s | exit %s | full gate\n' '$gate_fixture/full-gate.sh' "\$gate_rc" >>'$commands'
  counts=1/0/0
  if [[ \$gate_rc -eq 0 ]]; then gate=PASS; verdict=PASS; else gate=FAIL; verdict=FAIL; fi
  printf 'FULL_GATE: %s | reason: phase 1 all green\n' "\$gate" >>'$commands'
fi
printf '# verification report\nCRITERIA: %s\nFULL_GATE: %s\nVERIFICATION: %s\n' "\$counts" "\$gate" "\$verdict" >'$report'
EOF
}
# run_verify_phased <attempt> <focused script> <criterion> [ci|local]: run_verify with the phased
# verifier; the mode goes into the prompt's FULL_GATE_MODE line and selects the --accept string.
run_verify_phased() {
  rm -f "$gate_calls" "$(verify_report_of "$1")"
  rm -rf "$(dirname "$(verify_commands_of "$1")")"
  role_open "$I" verify; expect_rc 0 "open role-verify attempt $1"
  write_verify_prompt "$1" "$issue_dir/reports/single.md" "${4:-local}"
  effect_verify_phased "$1" "$2" "$3"
  role_start "$I" verify acceptance-verifier; expect_rc 0 "start iw$I-verify attempt $1"
  role_prompt "$I" verify acceptance-verifier "$(verify_prompt_of)"; expect_rc 0 "prompt iw$I-verify attempt $1"
  verify_result "$1" "${4:-local}"
}
# expect_skipped <attempt> <scenario>: FULL_GATE: SKIPPED in the report and with its reason in
# commands.md, after every phase-1 command; the sentinel was never called.
expect_skipped() {
  local report commands; report="$(verify_report_of "$1")"; commands="$(verify_commands_of "$1")"
  grep -qx 'FULL_GATE: SKIPPED' "$report" || { echo "scenario $2: the report must say FULL_GATE: SKIPPED: $(cat "$report")" >&2; exit 1; }
  [[ "$(tail -n 1 "$report" | tr -d '\r')" == VERIFICATION:* ]] || { echo "scenario $2: VERIFICATION must be the last line" >&2; exit 1; }
  [[ "$(gate_call_count)" -eq 0 ]] || { echo "scenario $2: the full gate must not run, got $(gate_call_count) calls" >&2; exit 1; }
  grep -Eq '^FULL_GATE: SKIPPED \| reason: .+' "$commands" || { echo "scenario $2: commands.md must give the skip reason: $(cat "$commands")" >&2; exit 1; }
  grep -Fq 'full gate' "$commands" && { echo "scenario $2: commands.md must not list a full-gate run" >&2; exit 1; }
  [[ "$(grep -c '| phase 1$' "$commands")" -eq 2 ]] || { echo "scenario $2: every phase-1 check must have run: $(cat "$commands")" >&2; exit 1; }
  return 0
}
rm -f "$fake_dir/scenario"
scenario_profiles
scenario 'agent list' 0 '{"type":"agent_list","agents":[]}\n'
role_scenarios verify "issue-$I/role-verify" "iw$I-verify"
role_scenarios fix "issue-$I/role-fix" "iw$I-fix"
reset_calls

# Scenario A: the focused test fails. The criterion is still evaluated (no fail-fast inside phase
# 1), the verdict is FAIL, the full gate is skipped and never called.
run_verify_phased 8 "$gate_fixture/focused-fail.sh" PASS; expect_rc 0 "scenario A: role role-verify"
[[ "$(field .status)" == FAIL ]] || { echo "scenario A: a failed focused test must be FAIL: $out" >&2; exit 1; }
expect_skipped 8 A
grep -Fq "bash $gate_fixture/focused-fail.sh | exit 1 | phase 1" "$(verify_commands_of 8)" \
  || { echo "scenario A: commands.md must name the focused command with exit 1: $(cat "$(verify_commands_of 8)")" >&2; exit 1; }
grep -Fq 'criterion AC1 | exit 0 | PASS | phase 1' "$(verify_commands_of 8)" \
  || { echo "scenario A: the criterion must still be evaluated after the focused failure" >&2; exit 1; }
role_close "$I" verify; expect_rc 0 "scenario A: close role-verify"
# The fixer receives the proven failure, then a FRESH verifier context judges the fix (scenario D).
role_open "$I" fix; expect_rc 0 "scenario A: open role-fix"
rm -f "$(fix_report_of 8)"
write_fix_prompt 8 "$(verify_report_of 8)"
effect_fix 8 READY_FOR_REVERIFICATION
role_start "$I" fix implementation-fixer; expect_rc 0 "scenario A: start iw$I-fix"
role_prompt "$I" fix implementation-fixer "$(fix_prompt_of)"; expect_rc 0 "scenario A: prompt iw$I-fix"
fix_result 8; expect_rc 0 "scenario A: role role-fix"
[[ "$(field .status)" == READY_FOR_REVERIFICATION ]] || { echo "scenario A: the fixer result is wrong: $out" >&2; exit 1; }
role_close "$I" fix; expect_rc 0 "scenario A: close role-fix"
[[ "$(gate_call_count)" -eq 0 ]] || { echo "scenario A: the fixer must not run the full gate" >&2; exit 1; }

# Scenario D: phase 1 all green -> the sentinel full gate runs exactly once, after phase 1, and
# only then is the verdict PASS.
run_verify_phased 9 "$gate_fixture/focused-pass.sh" PASS; expect_rc 0 "scenario D: role role-verify"
[[ "$(field .status)" == PASS ]] || { echo "scenario D: all green must be PASS: $out" >&2; exit 1; }
grep -qx 'FULL_GATE_MODE: local' "$(verify_prompt_of)" || { echo "scenario D: the local fallback prompt must carry FULL_GATE_MODE: local (issue #80)" >&2; exit 1; }
[[ "$(gate_call_count)" -eq 1 ]] || { echo "scenario D: the full gate must run exactly once, got $(gate_call_count)" >&2; exit 1; }
grep -qx 'FULL_GATE: PASS' "$(verify_report_of 9)" || { echo "scenario D: PASS requires FULL_GATE: PASS: $(cat "$(verify_report_of 9)")" >&2; exit 1; }
[[ "$(tail -n 1 "$(verify_report_of 9)" | tr -d '\r')" == 'VERIFICATION: PASS' ]] || { echo "scenario D: VERIFICATION must be the last line" >&2; exit 1; }
[[ "$(sed -n 3p "$(verify_commands_of 9)" | tr -d '\r')" == "bash $gate_fixture/full-gate.sh | exit 0 | full gate" ]] \
  || { echo "scenario D: the full gate must run after both phase-1 checks: $(cat "$(verify_commands_of 9)")" >&2; exit 1; }
grep -Eq '^FULL_GATE: PASS \| reason: ' "$(verify_commands_of 9)" || { echo "scenario D: commands.md must say why the full gate ran" >&2; exit 1; }
role_close "$I" verify; expect_rc 0 "scenario D: close role-verify"
[[ "$(count_calls "agent start iw$I-verify")" -eq 2 ]] \
  || { echo "scenario A/D: the re-verification must start a fresh verifier, got $(count_calls "agent start iw$I-verify") starts" >&2; exit 1; }
[[ "$(role_verbs verify "iw$I-verify" "issue-$I/role-verify")" == "workspace create|agent start|agent prompt|workspace close|workspace create|agent start|agent prompt|workspace close|" ]] \
  || { echo "scenario A/D: each verification must run in a fresh context: $(role_verbs verify "iw$I-verify" "issue-$I/role-verify")" >&2; exit 1; }

# Scenario B: the focused tests are green but an acceptance criterion fails -> FAIL, gate skipped.
run_verify_phased 10 "$gate_fixture/focused-pass.sh" FAIL; expect_rc 0 "scenario B: role role-verify"
[[ "$(field .status)" == FAIL ]] || { echo "scenario B: a failed criterion must be FAIL: $out" >&2; exit 1; }
expect_skipped 10 B
grep -Fq "bash $gate_fixture/focused-pass.sh | exit 0 | phase 1" "$(verify_commands_of 10)" \
  || { echo "scenario B: commands.md must name the green focused command" >&2; exit 1; }
grep -Fq 'criterion AC1 | exit 1 | FAIL | phase 1' "$(verify_commands_of 10)" \
  || { echo "scenario B: commands.md must name the failed criterion" >&2; exit 1; }
role_close "$I" verify; expect_rc 0 "scenario B: close role-verify"

# Scenario C: a BLOCKED criterion -> exit 7 BLOCKED, gate skipped, and no fixer is started.
reset_calls
run_verify_phased 11 "$gate_fixture/focused-pass.sh" BLOCKED; expect_rc 7 "scenario C: a BLOCKED verifier must exit 7"
[[ "$(field .status)" == BLOCKED ]] || { echo "scenario C: a BLOCKED criterion must be BLOCKED: $out" >&2; exit 1; }
expect_skipped 11 C
role_close "$I" verify; expect_rc 0 "scenario C: close role-verify"
[[ "$(count_calls "agent start iw$I-fix")" -eq 0 ]] || { echo "scenario C: a BLOCKED verdict must not start a fixer" >&2; exit 1; }

# Scenario E (issue #80): the fix loop in ci mode (FULL_GATE_MODE: ci, a required PR-CI check is
# configured). The first attempt fails, the fixer runs, a FRESH verifier context re-verifies and
# ends READY_FOR_CI with FULL_GATE: CI_PENDING; the sentinel full gate is never called in the whole
# loop - the complete gate is owed by the PR-CI check on the pushed head, not run before the PR.
reset_calls
run_verify_phased 12 "$gate_fixture/focused-fail.sh" PASS ci; expect_rc 0 "scenario E: role role-verify attempt 12"
[[ "$(field .status)" == FAIL ]] || { echo "scenario E: a failed focused test must be FAIL in ci mode: $out" >&2; exit 1; }
grep -qx 'FULL_GATE_MODE: ci' "$(verify_prompt_of)" || { echo "scenario E: the verifier prompt must carry FULL_GATE_MODE: ci" >&2; exit 1; }
expect_skipped 12 E
role_close "$I" verify; expect_rc 0 "scenario E: close role-verify attempt 12"
role_open "$I" fix; expect_rc 0 "scenario E: open role-fix"
rm -f "$(fix_report_of 12)"
write_fix_prompt 12 "$(verify_report_of 12)"
effect_fix 12 READY_FOR_REVERIFICATION
role_start "$I" fix implementation-fixer; expect_rc 0 "scenario E: start iw$I-fix"
role_prompt "$I" fix implementation-fixer "$(fix_prompt_of)"; expect_rc 0 "scenario E: prompt iw$I-fix"
fix_result 12; expect_rc 0 "scenario E: role role-fix"
[[ "$(field .status)" == READY_FOR_REVERIFICATION ]] || { echo "scenario E: the fixer result is wrong: $out" >&2; exit 1; }
role_close "$I" fix; expect_rc 0 "scenario E: close role-fix"
[[ "$(gate_call_count)" -eq 0 ]] || { echo "scenario E: the fixer must not run the full gate" >&2; exit 1; }
run_verify_phased 13 "$gate_fixture/focused-pass.sh" PASS ci; expect_rc 0 "scenario E: role role-verify attempt 13"
[[ "$(field .status)" == READY_FOR_CI ]] || { echo "scenario E: all green in ci mode must be READY_FOR_CI: $out" >&2; exit 1; }
[[ "$(gate_call_count)" -eq 0 ]] || { echo "scenario E: ci mode must never call the full gate, got $(gate_call_count)" >&2; exit 1; }
grep -qx 'FULL_GATE: CI_PENDING' "$(verify_report_of 13)" || { echo "scenario E: READY_FOR_CI requires FULL_GATE: CI_PENDING: $(cat "$(verify_report_of 13)")" >&2; exit 1; }
grep -qx 'FULL_GATE: PASS' "$(verify_report_of 13)" && { echo "scenario E: ci mode must never report FULL_GATE: PASS" >&2; exit 1; }
[[ "$(tail -n 1 "$(verify_report_of 13)" | tr -d '\r')" == 'VERIFICATION: READY_FOR_CI' ]] || { echo "scenario E: VERIFICATION must be the last line" >&2; exit 1; }
grep -Eq '^FULL_GATE: CI_PENDING \| reason: FULL_GATE_MODE ci' "$(verify_commands_of 13)" || { echo "scenario E: commands.md must say why the full gate was deferred" >&2; exit 1; }
grep -Fq 'full gate' "$(verify_commands_of 13)" && { echo "scenario E: commands.md must not list a full-gate run" >&2; exit 1; }
[[ "$(grep -c '| phase 1$' "$(verify_commands_of 13)")" -eq 2 ]] || { echo "scenario E: phase 1 must run completely in ci mode" >&2; exit 1; }
# A verdict of the other mode is no verdict: READY_FOR_CI read with the local accept string is
# MALFORMED (exit 3), never a PASS.
verify_result 13 local; expect_rc 3 "scenario E: READY_FOR_CI read in local mode must be MALFORMED"
[[ "$(field .status)" == MALFORMED ]] || { echo "scenario E: a cross-mode verdict must be MALFORMED: $out" >&2; exit 1; }
role_close "$I" verify; expect_rc 0 "scenario E: close role-verify attempt 13"
[[ "$(count_calls "agent start iw$I-verify")" -eq 2 ]] \
  || { echo "scenario E: the re-verification must start a fresh verifier, got $(count_calls "agent start iw$I-verify") starts" >&2; exit 1; }
[[ "$(role_verbs verify "iw$I-verify" "issue-$I/role-verify")" == "workspace create|agent start|agent prompt|workspace close|workspace create|agent start|agent prompt|workspace close|" ]] \
  || { echo "scenario E: each verification must run in a fresh context: $(role_verbs verify "iw$I-verify" "issue-$I/role-verify")" >&2; exit 1; }
grep -Fq "FULL_GATE_MODE: <full-gate-mode>" "$skill" || { echo "the skill must pass FULL_GATE_MODE to every verifier attempt" >&2; exit 1; }

# ---------------------------------------------------------------------------------------------
# (k) Mixed-kind end-to-end workflow, issue 20 (ISSUE-020): ONE workflow whose roles resolve to
# THREE different agent kinds — selector, planner, work-package planner and merger on `claude`,
# implementer and fixer on `codex` (both with `gates = hooks`, because both declare gates),
# verifier on a third, gate-free kind. Per agent the test asserts the `--kind` Herdr was asked for
# and that the argv tail is exactly what the resolver returned, and in the same run it re-proves
# that nothing else changed: reports and worktree evidence decide (a READY report without a commit
# is INCOMPLETE, never READY), a blocked implementer is never auto-answered (exactly one
# user-decided answer, with the keys of ITS kind), continuations stay bounded (the planner is
# continued exactly once, by a fresh agent), the verifier stays the only PASS authority
# (FAIL -> fix -> fresh verifier -> PASS) and no record is left behind in herdr/.
I=20
issue_branch="issue/$I-topic"
git -C "$repo" reset -q --hard "$base_sha"
git -C "$repo" switch -q -c "$issue_branch"
issue_dir="$root/.claude/worktrees/workflow/issue-$I"
select_dir="$root/.claude/worktrees/workflow/select"
rm -rf "$issue_dir" "$select_dir"
mixed_profiles=(
  '[profile issue-selector]' 'kind  = claude' 'args  = --verbose'
  '[profile issue-planner]' 'kind  = claude' 'args  = --verbose'
  '[profile work-package-planner]' 'kind  = claude' 'args  = --verbose'
  '[profile implementation-merger]' 'kind  = claude' 'args  = --verbose'
  '[profile issue-implementer]' 'kind  = codex' 'model = gpt-6-astra' 'mode  = background'
  'args  = -m ${model} --profile background' 'gates = hooks'
  '[profile implementation-fixer]' 'kind  = codex' 'model = gpt-6-astra' 'mode  = background'
  'args  = -m ${model} --profile background' 'gates = hooks'
  '[profile acceptance-verifier]' 'kind  = gemini' 'model = provider-model-x'
  'args  = --model ${model}'
  '' '[dialog codex]' 'approve = y enter' 'reject = esc' 'cancel = esc'
)
write_profiles "${mixed_profiles[@]}"

# kind_of_start <agent name>: the --kind of the last `agent start` of that agent.
kind_of_start() {
  jq -r --arg n "$1" '(if .[0] == "--session" then .[2:] else . end) as $a
    | select($a[0] == "agent" and $a[1] == "start" and $a[2] == $n)
    | ($a | index("--kind")) as $i | $a[$i + 1]' "$fake_dir/calls.jsonl" | tr -d '\r' | tail -n 1
}
# argv_of_start <agent name>: everything after the `--` of the last `agent start` of that agent.
argv_of_start() {
  jq -c --arg n "$1" '(if .[0] == "--session" then .[2:] else . end) as $a
    | select($a[0] == "agent" and $a[1] == "start" and $a[2] == $n)
    | (($a | index("--")) // -1) as $i
    | if $i < 0 then [] else $a[$i + 1:] end' "$fake_dir/calls.jsonl" | tr -d '\r' | tail -n 1
}
# assert_runtime <role> <agent name> <expected kind>: the kind Herdr was asked for is the profile's,
# and the tail of the argv is byte for byte what `herdr.sh profile resolve <role>` returned - the
# plugin adds the adapter's arguments in front of it and composes nothing else.
assert_runtime() {
  local role="$1" name="$2" want_kind="$3" got_kind resolved_args started_argv
  got_kind="$(kind_of_start "$name")"
  [[ "$got_kind" == "$want_kind" ]] \
    || { echo "$role must be started on the kind of its profile ($want_kind), got '$got_kind'" >&2; exit 1; }
  run "$scripts/herdr.sh" profile resolve "$role"
  expect_rc 0 "profile resolve $role"
  resolved_args="$(printf '%s' "$out" | jq -c '.args' | tr -d '\r')"
  started_argv="$(argv_of_start "$name")"
  [[ "$(jq -cn --argjson a "$started_argv" --argjson r "$resolved_args" \
    '(($a | length) - ($r | length)) as $i | $a[$i:] == $r')" == true ]] \
    || { echo "the argv tail of $role must be the resolver's args $resolved_args, got $started_argv" >&2; exit 1; }
}

# --- 1. Selection and planning on kind claude -------------------------------------------------
select_report="$select_dir/select.md"
plan_file="$issue_dir/plan.md"
packages_report="$issue_dir/reports/packages.md"
rm -f "$fake_dir/scenario"
scenario_profiles
scenario 'agent list' 0 '{"type":"agent_list","agents":[]}\n'
role_scenarios sel "select/role-sel" iwselect-sel
role_scenarios plan "issue-$I/role-plan" "iw$I-plan"
role_scenarios wpp "issue-$I/role-wpp" "iw$I-wpp"
reset_calls
cat >"$fake_dir/effects/iwselect-sel.sh" <<EOF
set -euo pipefail
mkdir -p "$issue_dir" "$select_dir"
printf '{"number":$I,"title":"mixed"}\n' >"$issue_dir/issue.json"
printf 'ISSUE_SELECTION: READY\nISSUE_NUMBER: $I\nISSUE_JSON: $issue_dir/issue.json\nTITLE: mixed\n' >"$select_report"
EOF
cat >"$fake_dir/effects/iw$I-plan.sh" <<EOF
set -euo pipefail
mkdir -p "$issue_dir"
if [[ -f "$plan_file" ]]; then
  printf '# Plan for issue #$I\n\n## Sections\n\n| Section | File | Bytes | Summary |\n|---|---|---|---|\n| ISSUE | plan/issue.md | 512 | mixed kinds |\n| IMPLEMENTATION STEPS | plan/steps.md | 256 | two steps |\n\n## Acceptance criteria\n\n- AC1 every kind reports through its file\n\nSTEPS: 2\nPLAN_STATUS: READY\n' >"$plan_file"
else
  printf '# Plan for issue #$I\n\n## Progress\n\nNext: section 2\n' >"$plan_file"
fi
EOF
cat >"$fake_dir/effects/iw$I-wpp.sh" <<EOF
set -euo pipefail
mkdir -p "$issue_dir/reports"
printf 'WORK PACKAGES: 2 packages in 1 waves\nMANIFEST: .claude/worktrees/workflow/issue-$I/packages.ini\nWAVES: [["a","b"]]\n' >"$packages_report"
EOF

role_open select sel; expect_rc 0 "k: open role-sel"
sel_prompt="$select_dir/herdr/role-sel.prompt.md"
mkdir -p "$(dirname "$sel_prompt")"
printf 'ROLE: issue-selector\nCONTRACT: %s\nSELECTOR: %s\nWORKFLOW_DIR: %s/.claude/worktrees/workflow\nREPORT: %s\n' \
  "$sel_contract" "$I" "$root" "$select_report" >"$sel_prompt"
role_start select sel issue-selector; expect_rc 0 "k: start the selector"
jq -e '.role == "issue-selector" and .agentKind == "claude" and .adapter == "claude-agent" and .gatesEnforcedBy == "claude-agent"' \
  "$select_dir/herdr/role-sel.json" >/dev/null \
  || { echo "k: the selector must run on the claude adapter: $(cat "$select_dir/herdr/role-sel.json")" >&2; exit 1; }
role_prompt select sel issue-selector "$sel_prompt"; expect_rc 0 "k: prompt the selector"
run "$result_sh" role select role-sel --report "$select_report" --status-key ISSUE_SELECTION --accept 'READY'
expect_rc 0 "k: the selector result"
[[ "$(field .status)" == READY && "$(field .fields.ISSUE_NUMBER)" == "$I" ]] || { echo "k: the selector result is wrong: $out" >&2; exit 1; }
role_close select sel; expect_rc 0 "k: close role-sel"

# The planner is cut off in its first run: no PLAN_STATUS line -> exit 3 MISSING, ONE continuation
# with a FRESH agent (close, reopen, CONTINUE: yes) -> READY. Exactly two starts, never more.
plan_prompt="$issue_dir/herdr/role-plan.prompt.md"
write_plan_prompt() {
  mkdir -p "$(dirname "$plan_prompt")"
  printf 'ROLE: issue-planner\nCONTRACT: %s\nREPO: %s\nISSUE: %s\nISSUE_JSON: %s/issue.json\nPLAN: %s\nREPORT: %s\n' \
    "$plan_contract" "$root" "$I" "$issue_dir" "$plan_file" "$plan_file" >"$plan_prompt"
  [[ "${1:-}" != CONTINUE ]] || printf 'CONTINUE: yes\n' >>"$plan_prompt"
}
plan_result() { run "$result_sh" role "$I" role-plan --report "$plan_file" --status-key PLAN_STATUS --accept 'READY'; }
role_open "$I" plan; expect_rc 0 "k: open role-plan"
write_plan_prompt
role_start "$I" plan issue-planner; expect_rc 0 "k: start the planner"
role_prompt "$I" plan issue-planner "$plan_prompt"; expect_rc 0 "k: prompt the planner"
plan_result; expect_rc 3 "k: a planner without a status line must exit 3"
[[ "$(field .status)" == MISSING || "$(field .status)" == MALFORMED ]] || { echo "k: the cut-off planner must be MISSING/MALFORMED: $out" >&2; exit 1; }
role_close "$I" plan; expect_rc 0 "k: close role-plan before the continuation"
role_open "$I" plan; expect_rc 0 "k: reopen role-plan for the continuation"
write_plan_prompt CONTINUE
role_start "$I" plan issue-planner; expect_rc 0 "k: start the fresh planner"
role_prompt "$I" plan issue-planner "$plan_prompt"; expect_rc 0 "k: prompt the fresh planner"
grep -Fxq 'CONTINUE: yes' "$fake_dir/prompts/iw$I-plan.txt" || { echo "k: the continuation must carry CONTINUE: yes" >&2; exit 1; }
plan_result; expect_rc 0 "k: the continued planner"
[[ "$(field .status)" == READY && "$(field '.fields | keys | join(",")')" == 'PLAN_STATUS,STEPS' ]] || { echo "k: the continued planner must be READY without index fields: $out" >&2; exit 1; }
role_close "$I" plan; expect_rc 0 "k: close role-plan"
[[ "$(count_calls "agent start iw$I-plan")" -eq 2 ]] \
  || { echo "k: the planner must be continued exactly once, got $(count_calls "agent start iw$I-plan") starts" >&2; exit 1; }

wpp_prompt="$issue_dir/herdr/role-wpp.prompt.md"
mkdir -p "$(dirname "$wpp_prompt")"
printf 'ROLE: work-package-planner\nCONTRACT: %s\nREPO: %s\nISSUE: %s\nPLAN: %s\nREPORT: %s\n' \
  "$wpp_contract" "$root" "$I" "$plan_file" "$packages_report" >"$wpp_prompt"
role_open "$I" wpp; expect_rc 0 "k: open role-wpp"
role_start "$I" wpp work-package-planner; expect_rc 0 "k: start the work-package planner"
role_prompt "$I" wpp work-package-planner "$wpp_prompt"; expect_rc 0 "k: prompt the work-package planner"
run "$result_sh" role "$I" role-wpp --report "$packages_report" --status-key 'WORK PACKAGES' --accept 'single|[0-9]+ packages in [0-9]+ waves'
expect_rc 0 "k: the work-package planner result"
role_close "$I" wpp; expect_rc 0 "k: close role-wpp"

# --- 2. The implementers on kind codex, gates asserted by the profile --------------------------
wp create "$I" HEAD a b; expect_rc 0 "k: create the packages"
mkdir -p "$repo/.claude/worktrees/workflow/issue-$I"
printf 'mode = parallel\nissue = %s\n\n[a]\ngoal = Package a\nowns = a.txt\ntest = true\n\n[b]\ngoal = Package b\nowns = b.txt\ntest = true\n' "$I" >"$repo/.claude/worktrees/workflow/issue-$I/packages.ini"
status[a]=idle; status[b]=idle; prompt[a]=idle; prompt[b]=idle; wait[a]=idle; wait[b]=idle
text[a]=$'Implementing...\n'; text[b]=$'Implementing...\n'
render_scenario a b
effect_ready a
# b claims READY without committing anything: the report is not the evidence.
cat >"$fake_dir/effects/$(name_of b).sh" <<EOF
set -euo pipefail
mkdir -p "$(dirname "$(report_of b)")"
printf '# report\n%s\n' "$ready_merge" >"$(report_of b)"
EOF
for c in a b; do
  ctx_open "$c"; expect_rc 0 "k: open wp-$c"
  write_prompt "$c" "$base_sha"
  agent_start "$c"; expect_rc 0 "k: start wp-$c"
  agent_prompt "$c"; expect_rc 0 "k: prompt wp-$c"
done
jq -e '.role == "issue-implementer" and .agentKind == "codex" and .adapter == "none"
  and .gates == ["run-quiet","no-full-gate"] and .gatesEnforcedBy == "profile:hooks"
  and (.argv | index("--agent")) == null and (.argv | index("--permission-mode")) == null' \
  "$issue_dir/herdr/wp-a.json" >/dev/null \
  || { echo "k: the implementer must run on the profile's kind with the profile's gate assertion: $(cat "$issue_dir/herdr/wp-a.json")" >&2; exit 1; }
collect a --base "$base_sha"; expect_rc 0 "k: collect wp-a"
[[ "$(field .status)" == READY_FOR_MERGE && "$(field .evidence.commits)" == 1 ]] \
  || { echo "k: a committed READY package must collect as READY_FOR_MERGE: $out" >&2; exit 1; }
collect b --base "$base_sha"; expect_rc 3 "k: a READY report without a commit must not collect as READY"
[[ "$(field .status)" == INCOMPLETE && "$(field .reportStatus)" == READY_FOR_MERGE && "$(field .evidence.commits)" == 0 ]] \
  || { echo "k: the worktree evidence must beat the report line: $out" >&2; exit 1; }

# b's agent then sits at a dialog. Nothing is sent without the user, and the user's decision is
# expressed in the keys of b's OWN kind, in exactly one send-keys call.
status[b]=blocked; text[b]=$'Do you want to allow this? [y/n]\n'
render_scenario a b
scenario 'agent send-keys *' 0 '{"type":"ok"}\n'
agent_prompt b; expect_rc 7 "k: a blocked implementer must not be prompted again"
[[ "$(calls_joined)" != *"send-keys"* ]] || { echo "k: nothing may be sent to a blocked implementer before the user decided" >&2; exit 1; }
CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS=0 run "$agent_sh" answer "$I" wp-b --decision approve --expect 'Do you want to allow this?'
expect_rc 7 "k: the agent is still blocked after the answer"
[[ "$(field '.keys | join(",")')" == "y,enter" ]] || { echo "k: the answer must use the keys of the implementer's own kind: $out" >&2; exit 1; }
[[ "$(count_calls 'agent send-keys')" -eq 1 ]] \
  || { echo "k: one user decision is exactly one send-keys call, got $(count_calls 'agent send-keys')" >&2; exit 1; }
# The user let it continue: now b really commits, and only then does the evidence say READY.
git -C "$(wt_of b)" -c commit.gpgsign=false -c user.email=impl@example.com -c user.name=impl commit -q --allow-empty -m "feat(wp-b): package b"
collect b --base "$base_sha"; expect_rc 0 "k: collect wp-b after the commit"
[[ "$(field .status)" == READY_FOR_MERGE && "$(field .evidence.commits)" == 1 ]] \
  || { echo "k: only the commit makes wp-b READY: $out" >&2; exit 1; }
for c in a b; do ctx_close "$c"; expect_rc 0 "k: close wp-$c"; done

# --- 3. The merger on kind claude, then the verifier and the fixer on two more kinds -----------
role_scenarios merge "issue-$I/role-merge" "iw$I-merge"
role_scenarios verify "issue-$I/role-verify" "iw$I-verify"
role_scenarios fix "issue-$I/role-fix" "iw$I-fix"
effect_merge 1 READY_FOR_VERIFICATION yes "$base_sha" "issue/$I-wp-a" "issue/$I-wp-b"
role_open "$I" merge; expect_rc 0 "k: open role-merge"
write_merge_prompt 1 "$base_sha" "a b" yes
role_start "$I" merge implementation-merger; expect_rc 0 "k: start the merger"
jq -e '.role == "implementation-merger" and .agentKind == "claude" and .adapter == "claude-agent"' \
  "$issue_dir/herdr/role-merge.json" >/dev/null \
  || { echo "k: the merger must run on the claude adapter: $(cat "$issue_dir/herdr/role-merge.json")" >&2; exit 1; }
role_prompt "$I" merge implementation-merger "$(merge_prompt_of)"; expect_rc 0 "k: prompt the merger"
merge_result 1; expect_rc 0 "k: the merge result"
[[ "$(field .status)" == READY_FOR_VERIFICATION ]] || { echo "k: the merge must be READY_FOR_VERIFICATION: $out" >&2; exit 1; }
role_close "$I" merge; expect_rc 0 "k: close role-merge"

verify_report_of() { printf '%s/verification-%s.md' "$issue_dir" "$1"; }
fix_report_of() { printf '%s/fix-%s.md' "$issue_dir" "$1"; }
verify_prompt_of() { printf '%s/herdr/role-verify.prompt.md' "$issue_dir"; }
fix_prompt_of() { printf '%s/herdr/role-fix.prompt.md' "$issue_dir"; }
mkdir -p "$issue_dir/reports"
printf 'IMPLEMENTATION_STATUS: READY_FOR_VERIFICATION\n' >"$issue_dir/reports/single.md"
run_verify() {
  role_open "$I" verify; expect_rc 0 "k: open role-verify attempt $1"
  write_verify_prompt "$1" "$issue_dir/reports/single.md"
  effect_verify "$1" "$2"
  role_start "$I" verify acceptance-verifier; expect_rc 0 "k: start the verifier attempt $1"
  role_prompt "$I" verify acceptance-verifier "$(verify_prompt_of)"; expect_rc 0 "k: prompt the verifier attempt $1"
  verify_result "$1"
}
run_verify 1 FAIL; expect_rc 0 "k: the first verdict"
[[ "$(field .status)" == FAIL ]] || { echo "k: the first verdict must be FAIL: $out" >&2; exit 1; }
jq -e '.role == "acceptance-verifier" and .agentKind == "gemini" and .adapter == "none"
  and .gates == [] and .gatesEnforcedBy == null' "$issue_dir/herdr/role-verify.json" >/dev/null \
  || { echo "k: the verifier must run gate-free on its own kind: $(cat "$issue_dir/herdr/role-verify.json")" >&2; exit 1; }
role_close "$I" verify; expect_rc 0 "k: close role-verify after the FAIL"
role_open "$I" fix; expect_rc 0 "k: open role-fix"
write_fix_prompt 1 "$(verify_report_of 1)"
effect_fix 1 READY_FOR_REVERIFICATION
role_start "$I" fix implementation-fixer; expect_rc 0 "k: start the fixer"
role_prompt "$I" fix implementation-fixer "$(fix_prompt_of)"; expect_rc 0 "k: prompt the fixer"
fix_result 1; expect_rc 0 "k: the fix result"
[[ "$(field .status)" == READY_FOR_REVERIFICATION ]] || { echo "k: the fixer must report READY_FOR_REVERIFICATION: $out" >&2; exit 1; }
if grep -Eq 'VERIFICATION: (PASS|FAIL|BLOCKED)' "$(fix_report_of 1)"; then
  echo "k: the fixer must never write a verdict of its own" >&2; exit 1
fi
role_close "$I" fix; expect_rc 0 "k: close role-fix"
run_verify 2 PASS; expect_rc 0 "k: the second verdict"
[[ "$(field .status)" == PASS ]] || { echo "k: the second verdict must be PASS: $out" >&2; exit 1; }
role_close "$I" verify; expect_rc 0 "k: close role-verify after the PASS"
[[ "$(count_calls "agent start iw$I-verify")" -eq 2 ]] \
  || { echo "k: every re-verification needs a fresh verifier, got $(count_calls "agent start iw$I-verify") starts" >&2; exit 1; }

# --- 4. What the mix did NOT change ------------------------------------------------------------
# Three kinds in one workflow, each the answer of the role's own profile, each with the resolver's
# own words as the tail of the argv and nothing else composed by the plugin.
assert_runtime issue-selector iwselect-sel claude
assert_runtime issue-planner "iw$I-plan" claude
assert_runtime work-package-planner "iw$I-wpp" claude
assert_runtime implementation-merger "iw$I-merge" claude
assert_runtime issue-implementer "$(name_of a)" codex
assert_runtime issue-implementer "$(name_of b)" codex
assert_runtime acceptance-verifier "iw$I-verify" gemini
assert_runtime implementation-fixer "iw$I-fix" codex
mixed_kinds="$(jq -r '(if .[0] == "--session" then .[2:] else . end) as $a
  | select($a[0] == "agent" and $a[1] == "start")
  | ($a | index("--kind")) as $i | $a[$i + 1]' "$fake_dir/calls.jsonl" | tr -d '\r' | sort -u | tr '\n' ' ')"
[[ "$mixed_kinds" == "claude codex gemini " ]] \
  || { echo "k: this one workflow must have used three different agent kinds, got: $mixed_kinds" >&2; exit 1; }
# Exactly one key was ever sent in the whole mixed run, and it carried the user's decision.
[[ "$(count_calls 'agent send-keys')" -eq 1 ]] \
  || { echo "k: exactly one answer may exist in the whole run, got $(count_calls 'agent send-keys')" >&2; exit 1; }
# Nothing is left behind: every context record is gone, the prompt files stay for the user.
# Only the context records matter here: the `<ctx>.result.json` files are the collected results the
# orchestrator keeps, and the prompt files stay for the user.
leftover_records="$(find "$issue_dir/herdr" "$select_dir/herdr" -maxdepth 1 -name '*.json' ! -name '*.result.json' 2>/dev/null || true)"
[[ -z "$leftover_records" ]] || { echo "k: no record may be left in herdr/ at the end: $leftover_records" >&2; exit 1; }
ctx_cleanup; expect_rc 0 "k: context cleanup"
[[ "$out" == '{"closed":0}' ]] || { echo "k: nothing may be left to close: $out" >&2; exit 1; }
wp cleanup "$I" --force; expect_rc 0 "k: package cleanup"
git -C "$repo" show-ref --verify --quiet refs/heads/feature/keep && [[ -d "$tmp/keep-wt" ]] \
  || { echo "k: the unrelated branch and worktree must survive the mixed run" >&2; exit 1; }
write_profiles "${impl_profile[@]}"

# ---------------------------------------------------------------------------------------------
# (l) Delegated execution, issue 21 (ISSUE-024, [S30]): the implementer's profile is an outer
# `claude` role with a delegate subagent (`delegate_agent`, `background`) and `commit = orchestrator`.
# The skill appends COMMIT and the DELEGATE_* lines from the record; the simulated outer role starts
# the delegate, waits for it, then itself checks the scope, runs the focused test and writes the
# report. The workflow is unchanged behind it: READY_FOR_COMMIT, work-packages.sh commit, merge.
# Negative fixture b: the delegate is missing, the outer role reports BLOCKED and edits nothing.
I=21
issue_dir="$root/.claude/worktrees/workflow/issue-$I"
rm -rf "$issue_dir"
l_base="$(git -C "$repo" rev-parse HEAD | tr -d '\r')"
mkdir -p "$issue_dir/packages" "$tmp/delegates"
printf 'mode = parallel\nissue = %s\n\n[a]\ngoal = Package a\nowns = a.txt\ntest = true\n\n[b]\ngoal = Package b\nowns = b.txt\ntest = true\n' "$I" >"$issue_dir/packages.ini"
for c in a b; do printf '# Package %s\n' "$c" >"$issue_dir/packages/wp-$c.md"; done
write_profiles '[profile issue-implementer]' 'kind           = claude' 'commit         = orchestrator' \
  'delegate_agent = tools:edit-helper' 'delegate_mode  = background' 'delegate_args  = --effort high "fix it now"'
# effect_delegated <ctx>: the outer role of the contract's "Delegated execution" rules. The delegate
# exists when $tmp/delegates/<agent> exists; every step is logged to the order file of the context.
effect_delegated() {
  local c="$1" name wt report order
  name="$(name_of "$c")"; wt="$(wt_of "$c")"; report="$(report_of "$c")"; order="$tmp/l-order-$c"
  cat >"$fake_dir/effects/$name.sh" <<EOF
set -euo pipefail
prompt="$fake_dir/prompts/$name.txt"
agent="\$(tr -d '\r' <"\$prompt" | sed -n 's/^DELEGATE_AGENT: //p')"
mode="\$(tr -d '\r' <"\$prompt" | sed -n 's/^DELEGATE_MODE: //p')"
args="\$(tr -d '\r' <"\$prompt" | sed -n 's/^DELEGATE_ARGS: //p')"
mkdir -p "$(dirname "$report")"
printf 'delegate-start %s %s %s\n' "\$agent" "\$mode" "\$args" >>"$order"
if [[ -z "\$agent" || ! -f "$tmp/delegates/\$agent" ]]; then
  printf 'delegate-failed\n' >>"$order"
  printf '# report\n## Progress\nDone: none\nCOMMITS: none\nBLOCKER: delegate %s unavailable\n%s\n' "\$agent" "$blocked_status" >"$report"
  printf 'report\n' >>"$order"
  exit 0
fi
printf '%s delegated\n' "$c" >"$wt/$c.txt"
printf 'delegate-done\n' >>"$order"
[[ "\$(git -C "$wt" status --short | tr -d '\r' | sed 's/^...//')" == "$c.txt" ]]
printf 'scope-check\n' >>"$order"
(cd "$wt" && CLAUDE_ISSUE_SIGNAL_PATTERN=FAIL bash "$scripts/run-quiet.sh" "$tmp/l-focused-$c.log" true >/dev/null)
printf 'focused-test\n' >>"$order"
printf '# report\n## Progress\nDone: 1\nCOMMITS: none\nCOMMIT_MESSAGE: feat(wp-$c): delegated package $c\n%s\n' "$ready_merge" >"$report"
printf 'report\n' >>"$order"
EOF
}
# append_record_lines <ctx>: step 4e.1 of the skill - COMMIT and the DELEGATE_* lines from the
# record, each only once. DELEGATE_ARGS re-quotes an element with whitespace or a quote.
render_delegate='.delegate | "DELEGATE_AGENT: \(.agent)", "DELEGATE_MODE: \(.mode)",
  "DELEGATE_ARGS: " + (.args | map(if test("\"") then "'\''" + . + "'\''" elif test("[\\s'\'']") then "\"" + . + "\"" else . end) | join(" "))'
append_record_lines() {
  local rec="$issue_dir/herdr/$(ctx_of "$1").json" f line
  f="$(prompt_file_of "$1")"
  [[ "$(jq -r .commit "$rec" | tr -d '\r')" != orchestrator ]] || grep -Fxq 'COMMIT: orchestrator' "$f" || printf 'COMMIT: orchestrator\n' >>"$f"
  [[ "$(jq -c .delegate "$rec" | tr -d '\r')" != null ]] || return 0
  while IFS= read -r line; do
    grep -Fxq -- "$line" "$f" || printf '%s\n' "$line" >>"$f"
  done < <(jq -r "$render_delegate" "$rec" | tr -d '\r')
}
wp create "$I" "$l_base" a b; expect_rc 0 "l: create the packages"
status[a]=idle; status[b]=idle; prompt[a]=idle; prompt[b]=idle; wait[a]=idle; wait[b]=idle
text[a]=$'Implementing...\n'; text[b]=$'Implementing...\n'
render_scenario a b
effect_delegated a; effect_delegated b
reset_calls
for c in a b; do
  if [[ "$c" == a ]]; then : >"$tmp/delegates/tools:edit-helper"; else rm -f "$tmp/delegates/tools:edit-helper"; fi
  ctx_open "$c"; expect_rc 0 "l: open wp-$c"
  write_prompt "$c" "$l_base"
  agent_start "$c"; expect_rc 0 "l: start wp-$c"
  jq -e '.agentKind == "claude" and .commit == "orchestrator"
    and .delegate == {agent: "tools:edit-helper", mode: "background", args: ["--effort", "high", "fix it now"]}' \
    "$issue_dir/herdr/wp-$c.json" >/dev/null || { echo "l: the record must carry the delegate: $(cat "$issue_dir/herdr/wp-$c.json")" >&2; exit 1; }
  append_record_lines "$c"; append_record_lines "$c"
  agent_prompt "$c"; expect_rc 0 "l: prompt wp-$c"
  l_delivered="$(tr -d '\r' <"$fake_dir/prompts/$(name_of "$c").txt")"
  for line in 'COMMIT: orchestrator' 'DELEGATE_AGENT: tools:edit-helper' 'DELEGATE_MODE: background' 'DELEGATE_ARGS: --effort high "fix it now"'; do
    [[ "$(grep -Fxc -- "$line" <<<"$l_delivered")" -eq 1 ]] || { echo "l: the prompt of wp-$c must carry '$line' exactly once: $l_delivered" >&2; exit 1; }
  done
done
# The outer role's order: the delegate first, then scope check, focused test and report by itself.
[[ "$(cat "$tmp/l-order-a")" == $'delegate-start tools:edit-helper background --effort high "fix it now"\ndelegate-done\nscope-check\nfocused-test\nreport' ]] \
  || { echo "l: the delegated steps of wp-a ran out of order: $(cat "$tmp/l-order-a")" >&2; exit 1; }
collect a --base "$l_base"; expect_rc 0 "l: collect wp-a"
[[ "$(field .status)" == READY_FOR_COMMIT && "$(field .reportStatus)" == READY_FOR_MERGE && "$(field .evidence.dirty)" == true ]] \
  || { echo "l: the delegated package must collect as READY_FOR_COMMIT: $out" >&2; exit 1; }
wp commit "$I" a --report "$(report_of a)" --trailer "Co-Authored-By: Bot <bot@example.com>"; expect_rc 0 "l: work-packages.sh commit wp-a"
collect a --base "$l_base"; expect_rc 0 "l: collect wp-a after the commit"
[[ "$(field .status)" == READY_FOR_MERGE && "$(field .evidence.commits)" == 1 && "$(field .evidence.dirty)" == false ]] \
  || { echo "l: the committed package must collect as READY_FOR_MERGE: $out" >&2; exit 1; }
[[ "$(git -C "$repo" log -1 --format=%s "issue/$I-wp-a" | tr -d '\r')" == 'feat(wp-a): delegated package a' ]] \
  || { echo "l: the commit must carry the outer role's COMMIT_MESSAGE" >&2; exit 1; }
# Negative fixture: no delegate, no self-implementation - BLOCKED, and the worktree has no diff.
[[ "$(cat "$tmp/l-order-b")" == $'delegate-start tools:edit-helper background --effort high "fix it now"\ndelegate-failed\nreport' ]] \
  || { echo "l: a missing delegate must go straight to the BLOCKED report: $(cat "$tmp/l-order-b")" >&2; exit 1; }
collect b --base "$l_base"; expect_rc 7 "l: a missing delegate collects as BLOCKED"
[[ "$(field .status)" == BLOCKED ]] && tr -d '\r' <"$(report_of b)" | grep -Fxq 'BLOCKER: delegate tools:edit-helper unavailable' \
  || { echo "l: the missing delegate must be the BLOCKER: $out" >&2; exit 1; }
[[ -z "$(git -C "$(wt_of b)" status --porcelain | tr -d '\r')" && "$(git -C "$repo" rev-list --count "$l_base..issue/$I-wp-b" | tr -d '\r')" -eq 0 ]] \
  || { echo "l: a missing delegate must leave no source diff in the package worktree" >&2; exit 1; }
for c in a b; do ctx_close "$c"; expect_rc 0 "l: close wp-$c"; done
# The merge is unchanged: the committed delegated package merges like any other.
wp merge "$I" "$l_base" "issue/$I-wp-a"; expect_rc 0 "l: merge wp-a"
[[ "$(git -C "$repo" show "issue/$I-integration:a.txt" | tr -d '\r')" == 'a delegated' ]] \
  || { echo "l: the integration branch must carry the delegated change" >&2; exit 1; }
ctx_cleanup; expect_rc 0 "l: context cleanup"
wp cleanup "$I" --force; expect_rc 0 "l: package cleanup"
write_profiles "${impl_profile[@]}"

# ---------------------------------------------------------------------------------------------
# (m) Codex auth preflight (ISSUE-025): `roles.sh codex-required` decides from the resolved
# profiles alone whether step 0 must run `codex-auth.sh ensure`. A trap `codex` first on the PATH
# proves that the decision never calls the Codex CLI, so a pure Claude workflow needs none.
roles_sh="$scripts/roles.sh"
mkdir -p "$tmp/codex-trap"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s/codex-trap.log"\nexit 97\n' "$tmp" >"$tmp/codex-trap/codex"
chmod +x "$tmp/codex-trap/codex"
# all_claude_profiles <extra line>...: every workflow role on kind claude, then the extra lines.
all_claude_profiles() {
  local r lines=()
  for r in $(bash "$roles_sh" list | tr -d '\r'); do
    [[ "$r" == issue-implementer ]] || lines+=("[profile $r]" 'kind = claude')
  done
  write_profiles "${lines[@]}" "$@"
}
codex_required() {
  rm -f "$fake_dir/scenario"; scenario_profiles; reset_calls
  set +e
  out="$(PATH="$tmp/codex-trap:$PATH" bash "$roles_sh" codex-required 2>"$tmp/m-err")"
  rc=$?
  set -e
  out="$(tr -d '\r' <<<"$out")"; err="$(tr -d '\r' <"$tmp/m-err")"
}
# The ISSUE-024 delegate fixture with a Codex delegate: required.
all_claude_profiles '[profile issue-implementer]' 'kind           = claude' 'commit         = orchestrator' \
  'delegate_agent = codex:codex-rescue' 'delegate_mode  = background' 'delegate_args  = --fresh --effort high "fix it now"'
codex_required; expect_rc 0 "m: codex-required with a codex: delegate"
[[ "$out" == '{"required":true,"roles":["issue-implementer"]}' ]] || { echo "m: a codex: delegate requires Codex auth: $out" >&2; exit 1; }
# The same fixture with a non-Codex delegate (tools:edit-helper of section l): not required.
all_claude_profiles '[profile issue-implementer]' 'kind           = claude' 'commit         = orchestrator' \
  'delegate_agent = tools:edit-helper' 'delegate_mode  = background'
codex_required; expect_rc 0 "m: codex-required with a non-Codex delegate"
[[ "$out" == '{"required":false,"roles":[]}' ]] || { echo "m: a non-Codex delegate must not require Codex: $out" >&2; exit 1; }
# A pure Claude workflow: not required, and no codex binary is ever called.
all_claude_profiles '[profile issue-implementer]' 'kind = claude'
codex_required; expect_rc 0 "m: codex-required on a pure Claude workflow"
[[ "$out" == '{"required":false,"roles":[]}' ]] || { echo "m: a pure Claude workflow must not require Codex: $out" >&2; exit 1; }
# A kind=codex role: required.
all_claude_profiles '[profile issue-implementer]' 'kind = codex' 'gates = hooks'
codex_required; expect_rc 0 "m: codex-required with a kind=codex role"
[[ "$out" == '{"required":true,"roles":["issue-implementer"]}' ]] || { echo "m: a kind=codex role requires Codex auth: $out" >&2; exit 1; }
# A Claude role whose only Codex use is its fallback profile: required.
all_claude_profiles '[profile issue-implementer]' 'kind = claude' 'fallback = impl-codex' \
  '[profile impl-codex]' 'kind = codex' 'gates = hooks'
codex_required; expect_rc 0 "m: codex-required with a Codex fallback"
[[ "$out" == '{"required":true,"roles":["issue-implementer"]}' ]] || { echo "m: a Codex fallback requires Codex auth: $out" >&2; exit 1; }
[[ "$(count_calls 'agent start')" -eq 0 && "$(count_calls 'workspace create')" -eq 0 && "$(count_calls 'worktree open')" -eq 0 ]] \
  || { echo "m: codex-required must open and start nothing: $(calls_joined)" >&2; exit 1; }
# A role without a profile passes the preflight's exit 3 through.
write_profiles '[profile issue-implementer]' 'kind = codex'
codex_required; expect_rc 3 "m: codex-required with an unresolvable role"
[[ ! -f "$tmp/codex-trap.log" ]] || { echo "m: codex-required must never call the codex binary: $(cat "$tmp/codex-trap.log")" >&2; exit 1; }
write_profiles "${impl_profile[@]}"
# Step 0 orders the chain: profile resolution -> Codex auth -> context open -> agent start.
skill_step0_r="$(sed -n '/^## 0\. Configuration gate/,/^## 1\. Select/p' "$skill")"
offset_of() { local head="${skill_step0_r%%"$1"*}"; [[ "$head" != "$skill_step0_r" ]] || { echo "m: step 0/R of the skill must name '$1'" >&2; exit 1; }; printf '%s' "${#head}"; }
m_prev=-1
for m_needle in 'roles.sh" profiles' 'roles.sh" codex-required' 'codex-auth.sh" ensure' 'herdr-context.sh" open' 'herdr-agent.sh" start'; do
  m_at="$(offset_of "$m_needle")"
  [[ "$m_at" -gt "$m_prev" ]] || { echo "m: '$m_needle' is out of order in step 0/R of the skill" >&2; exit 1; }
  m_prev="$m_at"
done
grep -Fq 'Codex authentication missing' <<<"$skill_step0_r" || { echo "m: step 0 must name the failure domain 'Codex authentication missing'" >&2; exit 1; }
grep -Fq '! codex login --device-auth' <<<"$skill_step0_r" || { echo "m: step 0 must relay the device-auth fallback" >&2; exit 1; }

# ---------------------------------------------------------------------------------------------
# (n) Codex rescue bridge, issue 22 (ISSUE-026, [S32]): the README profiles - implementer and fixer
# as outer `claude` roles with the `codex:codex-rescue` delegate (`--fresh`, background), the
# implementer with `commit = orchestrator`. Herdr only ever sees Claude agents. The simulated outer
# role follows "Delegated execution": the read-only `codex-auth.sh status` first (a fake `codex` on
# the PATH), the `--fresh`/no-resume check, the delegate, then scope check, focused test and report
# by itself. Packages: a b normal and parallel, c without the delegate, d with the Codex auth lost,
# e with an out-of-scope edit, f cut off and continued. Then merge, FAIL -> delegated fix -> PASS.
I=22
issue_branch="issue/$I-topic"
git -C "$repo" switch -q -c "$issue_branch" "$base_sha"
issue_dir="$root/.claude/worktrees/workflow/issue-$I"
rm -rf "$issue_dir"
n_pkgs=(a b c d e f)
mkdir -p "$issue_dir/packages" "$tmp/delegates" "$tmp/n-bin" "$tmp/n-codex"
{ printf 'mode = parallel\nissue = %s\n' "$I"
  for c in "${n_pkgs[@]}"; do printf '\n[%s]\ngoal = Package %s\nowns = %s.txt\ntest = true\n' "$c" "$c" "$c"; done
} >"$issue_dir/packages.ini"
for c in "${n_pkgs[@]}"; do printf '# Package %s\n' "$c" >"$issue_dir/packages/wp-$c.md"; done
n_args_impl='--fresh --model gpt-6-astra --effort high'
n_args_fix='--fresh --model gpt-6-astra --effort medium'
n_profiles=()
for r in issue-selector issue-planner work-package-planner implementation-merger acceptance-verifier issue-close; do
  n_profiles+=("[profile $r]" 'kind = claude')
done
write_profiles "${n_profiles[@]}" \
  '[profile issue-implementer]' 'kind           = claude' 'delegate_agent = codex:codex-rescue' 'delegate_mode  = background' \
  "delegate_args  = $n_args_impl" 'commit         = orchestrator' 'fallback       = implementer-claude' \
  '[profile implementation-fixer]' 'kind           = claude' 'delegate_agent = codex:codex-rescue' 'delegate_mode  = background' \
  "delegate_args  = $n_args_fix" \
  '[profile implementer-claude]' 'kind   = claude' 'commit = self' \
  '[dialog claude]' 'approve = enter' 'reject  = esc' 'cancel  = esc'
# The fake `codex` (pattern of test-codex-auth.sh): logs every call; `login status` answers from the
# state file (chatgpt | none); anything else is unexpected.
cat >"$tmp/n-bin/codex" <<FAKE
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/n-codex/calls.log"
if [[ "\$*" == "login status" ]]; then
  case "\$(cat "$tmp/n-codex/state")" in
    chatgpt) echo "Logged in using ChatGPT"; exit 0 ;;
    *) echo "Not logged in" >&2; exit 1 ;;
  esac
fi
exit 99
FAKE
chmod +x "$tmp/n-bin/codex"
echo chatgpt >"$tmp/n-codex/state"
: >"$tmp/n-codex/calls.log"
: >"$tmp/delegates/codex:codex-rescue"
# effect_codex <agent name> <order file> <report> <blocked status line> <body>: the outer role's
# prelude of the contract (auth status, --fresh check, delegate start), then <body>.
effect_codex() {
  cat >"$fake_dir/effects/$1.sh" <<EOF
set -euo pipefail
prompt="$fake_dir/prompts/$1.txt"
agent="\$(tr -d '\r' <"\$prompt" | sed -n 's/^DELEGATE_AGENT: //p')"
mode="\$(tr -d '\r' <"\$prompt" | sed -n 's/^DELEGATE_MODE: //p')"
args="\$(tr -d '\r' <"\$prompt" | sed -n 's/^DELEGATE_ARGS: //p')"
mkdir -p "$(dirname "$3")"
block() { printf 'delegate-failed %s\n' "\$1" >>"$2"; printf '# report\nCOMMITS: none\nBLOCKER: %s\n%s\n' "\$1" "$4" >"$3"; exit 0; }
if [[ "\$agent" == codex:* ]]; then
  state="\$(PATH="$tmp/n-bin:\$PATH" CLAUDE_ISSUE_CODEX_BIN= OPENAI_API_KEY= bash "$scripts/codex-auth.sh" status 2>/dev/null | tr -d '\r' | jq -r .state)" || true
  printf 'auth %s\n' "\$state" >>"$2"
  [[ "\$state" == authenticated ]] || block 'delegate codex auth lost'
  [[ " \$args " == *" --fresh "* ]] || block 'delegate args --fresh'
  for flag in --resume --resume-last --background --wait; do [[ " \$args " != *" \$flag "* ]] || block "delegate args \$flag"; done
fi
printf 'delegate-start %s %s %s\n' "\$agent" "\$mode" "\$args" >>"$2"
[[ -f "$tmp/delegates/\$agent" ]] || block "delegate \$agent unavailable"
$5
EOF
}
# effect_n <ctx> <ok|oos|partial|finish>: the implementer body after the delegate started.
effect_n() {
  local c="$1" wt report body finish
  wt="$(wt_of "$c")"; report="$(report_of "$c")"
  finish="printf 'delegate-done\n' >>'$tmp/n-order-$c'
[[ \"\$(git -C '$wt' status --short | tr -d '\r' | sed 's/^...//')\" == '$c.txt' ]]
printf 'scope-check\n' >>'$tmp/n-order-$c'
(cd '$wt' && CLAUDE_ISSUE_SIGNAL_PATTERN=FAIL bash '$scripts/run-quiet.sh' '$tmp/n-focused-$c.log' true >/dev/null)
printf 'focused-test\n' >>'$tmp/n-order-$c'
printf '# report\n## Progress\nDone: 1\nCOMMITS: none\nCOMMIT_MESSAGE: feat(wp-$c): codex package $c\n%s\n' '$ready_merge' >'$report'
printf 'report\n' >>'$tmp/n-order-$c'"
  case "$2" in
    ok) body="printf '$c codex\n' >'$wt/$c.txt'
$finish" ;;
    # The delegate ignored the task text and the scope check was skipped: work-packages.sh commit is the backstop.
    oos) body="printf '$c codex\n' >'$wt/$c.txt'; printf 'stray\n' >'$wt/stray.txt'
printf '# report\nCOMMITS: none\n%s\n' '$ready_merge' >'$report'" ;;
    partial) body="printf '$c partial\n' >'$wt/$c.txt'" ;;
    # The continuation takes its state from the existing worktree only.
    finish) body="[[ \"\$(tr -d '\r' <'$wt/$c.txt')\" == '$c partial' ]]
printf '$c codex\n' >'$wt/$c.txt'
$finish" ;;
  esac
  effect_codex "$(name_of "$c")" "$tmp/n-order-$c" "$report" "$blocked_status" "$body"
}
wp create "$I" "$base_sha" "${n_pkgs[@]}"; expect_rc 0 "n: create the packages"
for c in "${n_pkgs[@]}"; do status[$c]=idle; prompt[$c]=idle; wait[$c]=idle; text[$c]=$'Implementing...\n'; rm -f "$tmp/n-order-$c"; done
prompt[f]=working; wait[f]=gone
render_scenario "${n_pkgs[@]}"
effect_n a ok; effect_n b ok; effect_n c ok; effect_n d ok; effect_n e oos; effect_n f partial
reset_calls
n_delegate="{\"agent\":\"codex:codex-rescue\",\"mode\":\"background\",\"args\":$(jq -cn --arg a "$n_args_impl" '$a | split(" ")')}"
for c in "${n_pkgs[@]}"; do
  if [[ "$c" == c ]]; then rm -f "$tmp/delegates/codex:codex-rescue"; else : >"$tmp/delegates/codex:codex-rescue"; fi
  if [[ "$c" == d ]]; then echo none >"$tmp/n-codex/state"; else echo chatgpt >"$tmp/n-codex/state"; fi
  ctx_open "$c"; expect_rc 0 "n: open wp-$c"
  write_prompt "$c" "$base_sha"
  agent_start "$c"; expect_rc 0 "n: start wp-$c"
  jq -e --argjson d "$n_delegate" '.agentKind == "claude" and .commit == "orchestrator" and .delegate == $d' "$issue_dir/herdr/wp-$c.json" >/dev/null \
    || { echo "n: the record of wp-$c must carry the codex delegate: $(cat "$issue_dir/herdr/wp-$c.json")" >&2; exit 1; }
  append_record_lines "$c"; append_record_lines "$c"
  agent_prompt "$c"; expect_rc 0 "n: prompt wp-$c"
  [[ "$(tr -d '\r' <"$fake_dir/prompts/$(name_of "$c").txt" | grep -Fxc -- "DELEGATE_ARGS: $n_args_impl")" -eq 1 ]] \
    || { echo "n: the prompt of wp-$c must carry DELEGATE_ARGS exactly once" >&2; exit 1; }
done
: >"$tmp/delegates/codex:codex-rescue"; echo chatgpt >"$tmp/n-codex/state"
# 1. Herdr saw Claude agents only, one start each; two separate delegate tasks, each after its own check.
[[ "$(calls_joined)" != *"--kind codex"* && "$(kind_of_start "$(name_of a)")" == claude && "$(kind_of_start "$(name_of b)")" == claude ]] \
  || { echo "n: Herdr must see only Claude agents: $(calls_joined)" >&2; exit 1; }
n_ok="auth authenticated"$'\n'"delegate-start codex:codex-rescue background $n_args_impl"$'\n'"delegate-done"$'\n'"scope-check"$'\n'"focused-test"$'\n'"report"
for c in a b; do
  [[ "$(count_calls "agent start $(name_of "$c")")" -eq 1 && "$(cat "$tmp/n-order-$c")" == "$n_ok" ]] \
    || { echo "n: wp-$c must run one delegate task after the auth check: $(cat "$tmp/n-order-$c")" >&2; exit 1; }
  collect "$c" --base "$base_sha"; expect_rc 0 "n: collect wp-$c"
  [[ "$(field .status)" == READY_FOR_COMMIT ]] || { echo "n: wp-$c must collect as READY_FOR_COMMIT: $out" >&2; exit 1; }
  wp commit "$I" "$c" --report "$(report_of "$c")"; expect_rc 0 "n: work-packages.sh commit wp-$c"
  [[ "$(git -C "$repo" rev-list --count "$base_sha..issue/$I-wp-$c" | tr -d '\r')" -eq 1 \
    && "$(git -C "$repo" log -1 --format=%s "issue/$I-wp-$c" | tr -d '\r')" == "feat(wp-$c): codex package $c" ]] \
    || { echo "n: wp-$c must have exactly one commit with the outer role's message" >&2; exit 1; }
done
# n_untouched <ctx>: no commit and no diff in the package worktree.
n_untouched() {
  [[ -z "$(git -C "$(wt_of "$1")" status --porcelain | tr -d '\r')" && "$(git -C "$repo" rev-list --count "$base_sha..issue/$I-wp-$1" | tr -d '\r')" -eq 0 ]] \
    || { echo "n: wp-$1 must leave no diff and no commit" >&2; exit 1; }
}
# 2. and 3. A missing delegate and a lost Codex login end BLOCKED, without self-implementation or login.
[[ "$(cat "$tmp/n-order-c")" == "auth authenticated"$'\n'"delegate-start codex:codex-rescue background $n_args_impl"$'\n'"delegate-failed delegate codex:codex-rescue unavailable" ]] \
  || { echo "n: a missing delegate must go straight to BLOCKED: $(cat "$tmp/n-order-c")" >&2; exit 1; }
[[ "$(cat "$tmp/n-order-d")" == $'auth not_authenticated\ndelegate-failed delegate codex auth lost' ]] \
  || { echo "n: a lost Codex login must block before any delegate starts: $(cat "$tmp/n-order-d")" >&2; exit 1; }
for c in c d; do
  collect "$c" --base "$base_sha"; expect_rc 7 "n: wp-$c collects as BLOCKED"
  [[ "$(field .status)" == BLOCKED ]] || { echo "n: wp-$c must be BLOCKED: $out" >&2; exit 1; }
  n_untouched "$c"
done
tr -d '\r' <"$(report_of d)" | grep -Fxq 'BLOCKER: delegate codex auth lost' || { echo "n: the auth loss must be the BLOCKER" >&2; exit 1; }
[[ "$(grep -cx 'login' "$tmp/n-codex/calls.log" || true)" -eq 0 && "$(grep -c 'device-auth' "$tmp/n-codex/calls.log" || true)" -eq 0 \
  && "$(grep -cx 'login status' "$tmp/n-codex/calls.log")" -ge 5 ]] \
  || { echo "n: the outer role may only run the read-only status, never a login: $(cat "$tmp/n-codex/calls.log")" >&2; exit 1; }
[[ "$(count_calls "agent start iw$I-verify")" -eq 0 ]] || { echo "n: no verifier may start for a blocked package" >&2; exit 1; }
# 4. An out-of-scope edit is refused by work-packages.sh commit; nothing is staged or committed.
wp commit "$I" e --report "$(report_of e)"; expect_rc 7 "n: an out-of-scope edit blocks the commit"
[[ "$(field '.outOfScopePaths | index("stray.txt")')" != null && -z "$(git -C "$(wt_of e)" diff --cached --name-only | tr -d '\r')" \
  && "$(git -C "$repo" rev-list --count "$base_sha..issue/$I-wp-e" | tr -d '\r')" -eq 0 ]] \
  || { echo "n: the out-of-scope path must be named and nothing committed: $out" >&2; exit 1; }
# 5. Continuation: the cut-off agent left a partial edit; a fresh agent gets a NEW --fresh delegate task.
status[f]=working; render_scenario "${n_pkgs[@]}"
agent_wait f; expect_rc 10 "n: wait on the cut-off wp-f"
status[f]=gone; render_scenario "${n_pkgs[@]}"
collect f --base "$base_sha"; expect_rc 3 "n: collect the cut-off wp-f"
ctx_close f; expect_rc 0 "n: close wp-f before the continuation"
status[f]=idle; prompt[f]=idle; wait[f]=idle; render_scenario "${n_pkgs[@]}"
effect_n f finish
ctx_open f; expect_rc 0 "n: reopen wp-f"
write_prompt f "$base_sha" CONTINUE
agent_start f; expect_rc 0 "n: fresh start wp-f"
append_record_lines f
agent_prompt f; expect_rc 0 "n: prompt the continuation"
n_cont="$(tr -d '\r' <"$fake_dir/prompts/$(name_of f).txt")"
[[ "$(grep -Fxc 'CONTINUE: yes' <<<"$n_cont")" -eq 1 && "$(grep -Fxc -- "DELEGATE_ARGS: $n_args_impl" <<<"$n_cont")" -eq 1 && "$n_cont" != *--resume* ]] \
  || { echo "n: the continuation must carry CONTINUE and --fresh, never --resume: $n_cont" >&2; exit 1; }
[[ "$(tail -n 6 "$tmp/n-order-f")" == "$n_ok" && "$(count_calls "agent start $(name_of f)")" -eq 2 ]] \
  || { echo "n: the continuation must finish with a new delegate task: $(cat "$tmp/n-order-f")" >&2; exit 1; }
collect f --base "$base_sha"; expect_rc 0 "n: collect the continued wp-f"
[[ "$(field .status)" == READY_FOR_COMMIT ]] || { echo "n: the continued wp-f must be READY_FOR_COMMIT: $out" >&2; exit 1; }
for c in "${n_pkgs[@]}"; do ctx_close "$c"; expect_rc 0 "n: close wp-$c"; done
# 6. and 7. Planner, merger, verifier and close keep .delegate null; the fixer delegates with its own
# args, and only a fresh verifier says PASS.
rm -f "$fake_dir/scenario"; scenario_profiles
scenario 'agent list' 0 '{"type":"agent_list","agents":[]}\n'
for r in plan merge verify fix close; do role_scenarios "$r" "issue-$I/role-$r" "iw$I-$r"; done
n_no_delegate() { jq -e '.delegate == null' "$issue_dir/herdr/role-$1.json" >/dev/null || { echo "n: role-$1 must have no delegate" >&2; exit 1; }; }
role_open "$I" plan; expect_rc 0 "n: open role-plan"
role_start "$I" plan issue-planner; expect_rc 0 "n: start the planner"; n_no_delegate plan
role_close "$I" plan; expect_rc 0 "n: close role-plan"
effect_merge 1 READY_FOR_VERIFICATION no "$base_sha" "issue/$I-wp-a" "issue/$I-wp-b"
role_open "$I" merge; expect_rc 0 "n: open role-merge"
write_merge_prompt 1 "$base_sha" "a b" no
role_start "$I" merge implementation-merger; expect_rc 0 "n: start the merger"; n_no_delegate merge
role_prompt "$I" merge implementation-merger "$(merge_prompt_of)"; expect_rc 0 "n: prompt the merger"
merge_result 1; expect_rc 0 "n: the merge result"
role_close "$I" merge; expect_rc 0 "n: close role-merge"
[[ "$(git -C "$repo" show "issue/$I-integration:a.txt" | tr -d '\r')" == 'a codex' && "$(git -C "$repo" show "issue/$I-integration:b.txt" | tr -d '\r')" == 'b codex' ]] \
  || { echo "n: both delegated packages must be merged" >&2; exit 1; }
mkdir -p "$issue_dir/reports"
printf 'IMPLEMENTATION_STATUS: READY_FOR_VERIFICATION\n' >"$issue_dir/reports/single.md"
run_verify 1 FAIL; expect_rc 0 "n: the first verdict"; n_no_delegate verify
[[ "$(field .status)" == FAIL ]] || { echo "n: the first verdict must be FAIL: $out" >&2; exit 1; }
role_close "$I" verify; expect_rc 0 "n: close role-verify after the FAIL"
rm -f "$tmp/n-order-fix"
effect_codex "iw$I-fix" "$tmp/n-order-fix" "$(fix_report_of 1)" 'FIX_STATUS: BLOCKED' \
  "printf 'delegate-done\n' >>'$tmp/n-order-fix'; printf '# fix report\nCHANGED_PATHS: 1\nFIX_STATUS: READY_FOR_REVERIFICATION\n' >'$(fix_report_of 1)'"
role_open "$I" fix; expect_rc 0 "n: open role-fix"
write_fix_prompt 1 "$(verify_report_of 1)"
role_start "$I" fix implementation-fixer; expect_rc 0 "n: start the fixer"
jq -e '.delegate.agent == "codex:codex-rescue" and .delegate.args[-2:] == ["--effort", "medium"] and .delegate.args[0] == "--fresh"' \
  "$issue_dir/herdr/role-fix.json" >/dev/null || { echo "n: the fixer record must carry its codex delegate: $(cat "$issue_dir/herdr/role-fix.json")" >&2; exit 1; }
jq -r "$render_delegate" "$issue_dir/herdr/role-fix.json" | tr -d '\r' >>"$(fix_prompt_of)"
role_prompt "$I" fix implementation-fixer "$(fix_prompt_of)"; expect_rc 0 "n: prompt the fixer"
[[ "$(tr -d '\r' <"$fake_dir/prompts/iw$I-fix.txt" | grep -Fxc -- "DELEGATE_ARGS: $n_args_fix")" -eq 1 \
  && "$(cat "$tmp/n-order-fix")" == "auth authenticated"$'\n'"delegate-start codex:codex-rescue background $n_args_fix"$'\n'"delegate-done" ]] \
  || { echo "n: the fixer must delegate with its own args: $(cat "$tmp/n-order-fix")" >&2; exit 1; }
fix_result 1; expect_rc 0 "n: the fix result"
[[ "$(field .status)" == READY_FOR_REVERIFICATION ]] || { echo "n: the fixer must report READY_FOR_REVERIFICATION: $out" >&2; exit 1; }
role_close "$I" fix; expect_rc 0 "n: close role-fix"
run_verify 2 PASS; expect_rc 0 "n: the second verdict"; n_no_delegate verify
[[ "$(field .status)" == PASS && "$(count_calls "agent start iw$I-verify")" -eq 2 ]] \
  || { echo "n: a fresh verifier must say PASS: $out" >&2; exit 1; }
role_close "$I" verify; expect_rc 0 "n: close role-verify after the PASS"
role_open "$I" close; expect_rc 0 "n: open role-close"
role_start "$I" close issue-close; expect_rc 0 "n: start issue-close"; n_no_delegate close
role_close "$I" close; expect_rc 0 "n: close role-close"
[[ "$(calls_joined)" != *"--kind codex"* ]] || { echo "n: no role may start on kind codex" >&2; exit 1; }
ctx_cleanup; expect_rc 0 "n: context cleanup"
wp cleanup "$I" --force; expect_rc 0 "n: package cleanup"
write_profiles "${impl_profile[@]}"

# The skill distinguishes the runtime failure from a FAIL in so many words, and close runs as a
# Herdr role through close-issue.sh only.
close_skill="$plugin_root/skills/close-issue/SKILL.md"
[[ -f "$close_skill" ]] || { echo "$close_skill must exist" >&2; exit 1; }
skill_text_019="$(cat "$skill")"
close_text_019="$(cat "$close_skill")"
grep -Fq 'verifier produced no verdict — Herdr/provider failure, not FAIL' <<<"$skill_text_019" \
  || { echo "the skill must report a verdictless verifier as a runtime failure, not as FAIL" >&2; exit 1; }
grep -Fq 'Never read a missing or malformed report as `FAIL`' <<<"$skill_text_019" \
  || { echo "the skill must forbid reading a missing report as FAIL" >&2; exit 1; }
grep -Fq -- "--status-key VERIFICATION --accept 'PASS|FAIL'" <<<"$skill_text_019" \
  || { echo "the skill must read the verdict with --status-key VERIFICATION" >&2; exit 1; }
grep -Fq -- "--status-key VERIFICATION --accept 'READY_FOR_CI|FAIL'" <<<"$skill_text_019" \
  || { echo "the skill must read the ci-mode verdict with --accept 'READY_FOR_CI|FAIL' (issue #80)" >&2; exit 1; }
if grep -Fq -- "--accept 'PASS|READY_FOR_CI" <<<"$skill_text_019"; then
  echo "the skill must never accept PASS and READY_FOR_CI in one reader (issue #80)" >&2; exit 1
fi
grep -Fq -- '--status-key FIX_STATUS --accept READY_FOR_REVERIFICATION' <<<"$skill_text_019" \
  || { echo "the skill must read the fixer with --status-key FIX_STATUS" >&2; exit 1; }
grep -Fq -- "--status-key ISSUE_CLOSE --accept 'CLOSED|SKIPPED'" <<<"$close_text_019" \
  || { echo "the close skill must read the result with --status-key ISSUE_CLOSE" >&2; exit 1; }
grep -Fq 'scripts/close-issue.sh' <<<"$close_text_019" \
  || { echo "the close skill must keep close-issue.sh as the only state change" >&2; exit 1; }
# Nothing in the plugin's scripts - the Herdr chain, the role list and the profile resolver - ever
# emits a verdict of its own.
for f in "$scripts"/herdr*.sh "$scripts/roles.sh" "$wp_sh" "$fake" "$profiles_plugin_root/bin/profiles.sh"; do
  if grep -Eq 'WORKFLOW_RESULT|VERIFICATION: PASS' "$f"; then echo "$f must never emit a verdict" >&2; exit 1; fi
done

# ---------------------------------------------------------------------------------------------
# (o) AUTO single mode on a dirty main tree, issue 23 (issue #102): the main working tree carries
# unrelated user work (an unstaged edit, a staged edit, an untracked file); AUTO never touches it.
# The chain is auto-worktree.sh ensure -> herdr-context.sh open single --worktree <auto> ->
# herdr-agent.sh start/prompt/wait (the on-prompt hook edits the AUTO worktree) -> herdr-result.sh
# collect (READY_FOR_VERIFICATION) -> atomic-pr.sh verified from <auto>. No question is ever put
# to the user (no answer, no keys), and the main tree is byte-identical before and after.
I=23
issue_dir="$root/.claude/worktrees/workflow/issue-$I"
auto_sh="$scripts/auto-worktree.sh"
atomic_sh="$scripts/atomic-pr.sh"
full_gate_sh="$scripts/full-gate-policy.sh"
[[ -x "$auto_sh" && -x "$atomic_sh" ]] || { echo "o: auto-worktree.sh and atomic-pr.sh must exist and be executable" >&2; exit 1; }
printf 'user edit\n' >"$repo/a.txt"
printf 'user staged\n' >"$repo/b.txt"
git -C "$repo" add b.txt
printf 'user notes\n' >"$repo/notes.txt"
# main_snapshot: status, both diffs, HEAD, branch and the hash of every tracked or untracked file.
main_snapshot() {
  (
    cd "$repo"
    git status --porcelain --untracked-files=all
    git diff
    git diff --cached
    git rev-parse HEAD
    git symbolic-ref -q HEAD || true
    git ls-files -co --exclude-standard | while IFS= read -r f; do printf '%s %s\n' "$(git hash-object -- "$f")" "$f"; done
  ) | tr -d '\r'
}
main_before="$(main_snapshot)"
[[ "$main_before" == *notes.txt* && -n "$(git -C "$repo" diff --cached)" && -n "$(git -C "$repo" diff)" ]] \
  || { echo "o: the main tree must start dirty (unstaged, staged and untracked)" >&2; exit 1; }
main_branch="$(git -C "$repo" symbolic-ref --short HEAD)"

run "$auto_sh" ensure "$I" "issue/$I-topic" "$base_sha"; expect_rc 0 "o: auto-worktree ensure"
[[ "$(field .state)" == created && "$(field .branch)" == "issue/$I-topic" && "$(field .dirty)" == false ]] \
  || { echo "o: ensure must create a clean AUTO worktree on the issue branch: $out" >&2; exit 1; }
auto="$(field .path)"
[[ -d "$auto" && "$(cat "$auto/a.txt")" == a ]] || { echo "o: the AUTO worktree must hold the base, not the user's edit: $auto" >&2; exit 1; }
auto_phys="$(cd "$auto" && pwd -P)"

status[single]=idle; prompt[single]=idle; wait[single]=idle
render_scenario single
cat >"$fake_dir/effects/iw$I-single.sh" <<EOF
set -euo pipefail
printf 'auto change\n' >"$auto/a.txt"
mkdir -p "$(dirname "$(report_of single)")"
printf '# report\n%s\n' "$ready_verify" >"$(report_of single)"
EOF
reset_calls
run "$ctx_sh" open "$I" single --worktree "$auto"; expect_rc 0 "o: open single --worktree"
[[ "$(field .kind)" == workspace && "$(field .branch)" == "issue/$I-topic" && "$(cd "$(field .path)" && pwd -P)" == "$auto_phys" ]] \
  || { echo "o: the AUTO single context must record the AUTO worktree and its branch: $out" >&2; exit 1; }
create_cwd="$(jq -r '(if .[0] == "--session" then .[2:] else . end) as $a | select($a[0] == "workspace" and $a[1] == "create") | $a[($a | index("--cwd")) + 1]' "$fake_dir/calls.jsonl" | tr -d '\r')"
[[ -n "$create_cwd" && -d "$create_cwd" && "$(cd "$create_cwd" && pwd -P)" == "$auto_phys" ]] \
  || { echo "o: the workspace must be created on the AUTO worktree: $create_cwd" >&2; exit 1; }
# The prompt of step 4a in AUTO: REPO and BRANCH of <auto>, status of <auto>.
mkdir -p "$issue_dir/herdr"
{
  printf 'MODE: single\nROLE: issue-implementer\nCONTRACT: %s\nREPO: %s\nISSUE: %s\nISSUE_JSON: %s/issue.json\nPLAN: %s/plan.md\nREPORT: %s\nBRANCH: %s\nSTATUS:\n' \
    "$contract" "$auto" "$I" "$issue_dir" "$issue_dir" "$(report_of single)" "issue/$I-topic"
  git -C "$auto" status --short
} >"$(prompt_file_of single)"
agent_start single; expect_rc 0 "o: start single"
agent_prompt single; expect_rc 0 "o: prompt single"
grep -Fxq "REPO: $auto" "$fake_dir/prompts/iw$I-single.txt" && grep -Fxq "BRANCH: issue/$I-topic" "$fake_dir/prompts/iw$I-single.txt" \
  || { echo "o: the AUTO single prompt must name the AUTO worktree and the issue branch" >&2; exit 1; }
agent_wait single; expect_rc 0 "o: wait single"
[[ "$(field .outcome)" == settled ]] || { echo "o: the AUTO single agent must settle: $out" >&2; exit 1; }
collect single; expect_rc 0 "o: collect single"
[[ "$(field .status)" == READY_FOR_VERIFICATION && "$(field .evidence.dirty)" == true ]] \
  || { echo "o: AUTO single mode collects READY_FOR_VERIFICATION on the dirty AUTO worktree: $out" >&2; exit 1; }
[[ "$(cat "$auto/a.txt")" == "auto change" && "$(cat "$repo/a.txt")" == "user edit" ]] \
  || { echo "o: the implementer's change belongs to the AUTO worktree, the user's edit to the main tree" >&2; exit 1; }
ctx_close single; expect_rc 0 "o: close single"
# The report already exists when wait runs, so the report-aware wait settles without `agent wait`.
[[ "$(verbs_of single)" == "workspace create|agent start|agent prompt|workspace close|" ]] \
  || { echo "o: AUTO single sequence wrong: $(verbs_of single)" >&2; exit 1; }
# No user-question path: no dialog answer, no key, no observe of a blocked agent.
[[ "$(count_calls 'agent send-keys')" -eq 0 && "$(calls_joined)" != *"agent observe"* ]] \
  || { echo "o: AUTO single mode must never take a user-question path: $(calls_joined)" >&2; exit 1; }
[[ ! -f "$issue_dir/herdr/single.json" ]] || { echo "o: the single record must be gone after close" >&2; exit 1; }

# The verifier's PASS lives in the main repository's workflow directory; `atomic-pr.sh verified`
# runs from <auto> and finds it there.
printf '# verification\nFULL_GATE: PASS\nVERIFICATION: PASS\n' >"$issue_dir/verification-1.md"
mkdir -p "$issue_dir/verification-1.d"
bash "$full_gate_sh" -C "$auto" decide --mode local --no-selection fixture --out "$issue_dir/verification-1.d/full-gate.md" > /dev/null
bash "$full_gate_sh" -C "$auto" run-bound --out "$issue_dir/verification-1.d/full-gate-run.md" -- true > /dev/null
set +e
(cd "$auto" && env -u CLAUDE_ISSUE_CI_CHECK bash "$atomic_sh" verified "$I") >"$tmp/out" 2>"$tmp/err"
rc=$?
set -e
out="$(<"$tmp/out")"; err="$(<"$tmp/err")"
expect_rc 0 "o: atomic-pr.sh verified from the AUTO worktree"
[[ "$(field .verification)" == PASS && "$(field .fullGate)" == PASS ]] \
  || { echo "o: verified must read the PASS of the main workflow directory: $out" >&2; exit 1; }

main_after="$(main_snapshot)"
[[ "$main_after" == "$main_before" && "$(git -C "$repo" symbolic-ref --short HEAD)" == "$main_branch" ]] \
  || { echo "o: the main tree must be byte-identical after the AUTO run" >&2; diff <(printf '%s\n' "$main_before") <(printf '%s\n' "$main_after") >&2 || true; exit 1; }
ctx_cleanup; expect_rc 0 "o: context cleanup"
[[ "$(field .closed)" == 0 ]] || { echo "o: every context must already be closed: $out" >&2; exit 1; }
git -C "$auto" checkout -q -- a.txt
run "$auto_sh" remove "$I"; expect_rc 0 "o: remove the AUTO worktree"
git -C "$repo" restore -q --staged b.txt
git -C "$repo" checkout -q -- a.txt b.txt
rm -f "$repo/notes.txt"

echo "herdr workflow checks passed"
