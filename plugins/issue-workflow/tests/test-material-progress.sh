#!/usr/bin/env bash
# Material progress of an AUTO role attempt (issue 152), end to end: the real
# hook and emitters write the spool, role-recovery.sh check decides, and the
# timelines of tests/fixtures/stall/scenarios.json are replayed against it.
#
#   test-material-progress.sh [<case>]    all cases, or the one named; an unknown
#                                         case exits 64
#
# All time is fake: CLAUDE_ISSUE_MONOTONIC_FILE is the monotonic clock and a
# `date` stub first on PATH the wall clock, so that no case sleeps.
#
# A replay step sets the clock, applies its actions and runs one check, whose
# exit is the verdict: 0 alive, 8 stalled. A stall where the fixture expects
# alive is a false positive, the reverse a false negative. Any other exit fails
# the test outright.
set -euo pipefail
trap 'echo "test-material-progress: failed at line $LINENO" >&2' ERR
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
scripts="$plugin_root/scripts"
chain="$scripts/role-recovery.sh"
ledger="$scripts/execution-ledger.sh"
material="$scripts/material-progress.sh"
context="$scripts/herdr-context.sh"
agent="$scripts/herdr-agent.sh"
hook="$scripts/hooks/record-tool-progress.sh"
profiles_root="$(cd "$plugin_root/../.." && pwd)/herdr-plugins/issue-workflow-profiles"
fixture="$plugin_root/tests/fixtures/stall/scenarios.json"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }

cases=(
  ac1-text-only-stalls ac2-every-kind-updates-deadline ac3-clock-jump-ignored
  ac4-stalled-once-per-attempt ac5-stalled-fresh-restart ac6-scenarios
  t1-repeated-working-stalls t2-periodic-tool-progress-alive t3-clock-jump-fixture
  t4-identical-snapshots-no-progress t5-test-result-progress t6-stalled-event-exactly-once
)
if (( $# > 1 )); then echo 'usage: test-material-progress.sh [<case>]' >&2; exit 64; fi
selected="${1:-}"
if [[ -n "$selected" && " ${cases[*]} " != *" $selected "* ]]; then
  echo "test-material-progress: unknown case: $selected" >&2
  exit 64
fi

tmp="$(fixture_tmpdir material-progress-test)"
trap 'rm -rf "${tmp:?}"' EXIT
repo="$tmp/repo"; wt="$tmp/worktree"; fake_bin="$tmp/bin"
mkdir -p "$repo" "$wt" "$fake_bin" "$tmp/fake" "$tmp/gh" "$tmp/profiles"
git -C "$repo" init -q
git -C "$wt" init -q
git -C "$wt" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init

# Never note into the spool of a pane this test happens to run in.
unset HERDR_PANE_ID CLAUDE_PLUGIN_ROOT
export HERDR_FAKE_DIR="$tmp/fake" CLAUDE_ISSUE_HERDR_BIN="$plugin_root/tests/fakes/herdr"
export CLAUDE_ISSUE_HERDR_ANSWER_SETTLE_MS=0 GH_FAKE_DIR="$tmp/gh"
export CLAUDE_ISSUE_MONOTONIC_FILE="$tmp/monotonic" MATERIAL_TEST_WALL="$tmp/wall"
cp "$plugin_root/tests/fakes/gh" "$fake_bin/gh"
real_date="$(command -v date)"
date -u +%s >"$MATERIAL_TEST_WALL"
cat >"$fake_bin/date" <<EOF
#!/usr/bin/env bash
case " \$* " in
  *' -d '*|*' --date'*|*' -r '*) exec "$real_date" "\$@" ;;
esac
exec "$real_date" -d "@\$(<"\$MATERIAL_TEST_WALL")" "\$@"
EOF
chmod +x "$fake_bin/date" "$fake_bin/gh"
export PATH="$fake_bin:$PATH"
printf '%s\n' '[profile issue-implementer]' 'kind = claude' 'exhausted = usage limit' >"$tmp/profiles/profiles.ini"

workflow="$repo/.claude/worktrees/workflow"
recovery="$workflow/issue-9/recovery"
file="$recovery/role-test.json"
herdr_record="$workflow/issue-9/herdr/role-test.json"
ledger_log="$recovery/ledger.jsonl"
current_case=''
fixture_file="$fixture"
false_positives=0 false_negatives=0 checks=0 verdicts=''

die() { echo "test-material-progress: $current_case: $*" >&2; exit 1; }
run() {
  set +e
  (cd "$repo" && bash "$1" "${@:2}") >"$tmp/out" 2>"$tmp/err" </dev/null
  rc=$?
  set -e
  out="$(tr -d '\r' <"$tmp/out")"
  err="$(tr -d '\r' <"$tmp/err")"
}
assert() { [[ "$1" == "$2" ]] || die "expected $2, got $1: ${3:-$out} $err"; }
field() { jq -r "$1" "$file" | tr -d '\r'; }
tick() { printf '%s\n' "$1" >"$CLAUDE_ISSUE_MONOTONIC_FILE"; }
wall_now() { tr -d '\r' <"$MATERIAL_TEST_WALL"; }
wall_jump() { printf '%s\n' "$(( $(wall_now) + $1 ))" >"$MATERIAL_TEST_WALL"; }
check() { run "$chain" check 9 role-test --worktree "$wt" "$@"; }
begin() { run "$chain" begin 9 role-test --role issue-implementer; assert "$rc" 0; }
expect_json() { jq -e "$1" <<<"$out" >/dev/null || die "bad json for $1: $out"; }

# A clean run: no workflow state, no fake answers, budget 100 unless set.
fresh() {
  rm -rf "${repo:?}/.claude"
  rm -f "$HERDR_FAKE_DIR/scenario" "$HERDR_FAKE_DIR/calls.jsonl" "$GH_FAKE_DIR/scenario"
  mkdir -p "$workflow/issue-9/herdr"
  export CLAUDE_ISSUE_STALL_BUDGET_SECONDS="${1:-100}"
}
pane_record() {
  jq -cn --arg pane "$1" '{agentPaneId:$pane}' | tr -d '\r' >"$herdr_record"
}
ledger_begin() {
  run "$ledger" begin 9 --mode AUTO --input-head "$(printf 'a%.0s' {1..40})" --branch issue/9
  assert "$rc" 0
}
ledger_events() { jq -s --arg event "$1" '[.[] | select(.event==$event)] | length' "$ledger_log" | tr -d '\r'; }
last_entry() { tail -n 1 "$ledger_log" | tr -d '\r'; }
ledger_verify() { run "$ledger" verify 9; assert "$rc" "$1"; }

# The real sources of a spool line: the PostToolUse hook and the progress note.
note_tool() {
  local tool="$1" input="$2" pane="${3:-pane-a}"
  # tool_use_id and tool_response differ on every real call.
  printf '{"session_id":"s","tool_name":"%s","tool_input":{"value":"%s"},"tool_use_id":"id-%s","tool_response":{"n":"%s"}}' \
    "$tool" "$input" "$RANDOM$RANDOM" "$RANDOM" \
    | (cd "$repo" && HERDR_PANE_ID="$pane" bash "$hook")
}
note_kind() {
  (cd "$repo" && HERDR_PANE_ID="${2:-pane-a}" bash -c 'source "$1"; progress_note "$2"' _ "$scripts/progress-note.sh" "$1")
}
touch_file() { printf '%s\n' "$RANDOM$RANDOM" >"$wt/$1"; }
attempt_dir() { printf '%s/issue-9/attempts/role-test/g%s\n' "$workflow" "$(field .generation)"; }
write_checkpoint() { mkdir -p "$(attempt_dir)"; printf 'x\n' >"$(attempt_dir)/$1"; }
write_evidence() { mkdir -p "$(attempt_dir)/reports/wp.d"; printf 'x\n' >"$(attempt_dir)/reports/wp.d/$1"; }
gh_head() {
  printf 'pr view *\t0\t{"state":"OPEN","headRefOid":"%s","statusCheckRollup":[]}\\n\t\n' "$1" >"$GH_FAKE_DIR/scenario"
}
gh_fail() { printf 'pr view *\t1\t\tgh: api unavailable\\n\n' >"$GH_FAKE_DIR/scenario"; }

# Herdr answers, as in test-role-recovery.sh.
scenario() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$HERDR_FAKE_DIR/scenario"; }
reset_fake() { rm -f "$HERDR_FAKE_DIR/scenario"; }
profile_scenario() {
  scenario 'plugin list --json' 0 "$(jq -cn --arg root "$profiles_root" '{type:"plugin_list",plugins:[{plugin_id:"issue-workflow.profiles",enabled:true,plugin_root:$root}]}' | tr -d '\r')\n"
  scenario 'plugin config-dir issue-workflow.profiles' 0 "$tmp/profiles\n"
}
open_context() {
  reset_fake
  scenario 'workspace create *' 0 "$(jq -cn --arg ws "$1" --arg pane "$2" '{type:"workspace_created",workspace:{workspace_id:$ws},tab:{tab_id:"tab-a"},root_pane:{pane_id:$pane},already_open:false}' | tr -d '\r')\n"
  run "$context" open 9 role-test; assert "$rc" 0
  assert "$(jq -r .paneId "$herdr_record" | tr -d '\r')" "$2"
}
start_agent() {
  reset_fake; profile_scenario
  scenario "workspace get $1" 0 "$(jq -cn --arg ws "$1" '{type:"workspace_info",workspace:{workspace_id:$ws}}' | tr -d '\r')\n"
  scenario 'agent list' 0 '{"type":"agent_list","agents":[]}'$'\n'
  scenario 'agent start *' 0 "$(jq -cn --arg p "$2" '{type:"agent_started",agent:{name:"iw9-test",pane_id:$p,agent_status:"idle"}}' | tr -d '\r')\n"
  run "$agent" start 9 role-test --role issue-implementer; assert "$rc" 0
  assert "$(jq -r .agent.pane_id <<<"$out" | tr -d '\r')" "$2"
}
close_context() {
  reset_fake; scenario "workspace close $1" 0 '{"type":"ok"}'$'\n'
  run "$context" close 9 role-test; assert "$rc" 0
  [[ ! -e "$herdr_record" ]] || die 'context record survived close'
}
# The fake agent works and shows <text>; the orchestrator observes the pane.
observe_pane() {
  reset_fake; profile_scenario
  scenario 'agent get iw9-test' 0 '{"type":"agent_info","agent":{"name":"iw9-test","pane_id":"pane-a","agent_status":"working"}}'$'\n'
  scenario 'agent read *' 0 "$(jq -cn --arg text "$1" '{type:"pane_read",read:{text:$text}}' | tr -d '\r')\n"
  run "$agent" observe 9 role-test; assert "$rc" 0
  expect_json '.outcome == "working"'
  [[ "$out" == *"$1"* ]] || die "the pane did not show: $1: $out"
}

apply_action() {
  local type="$1" arg="$2" arg2="$3"
  case "$type" in
    tool) note_tool "$arg" "$arg2" ;;
    spool) note_kind "$arg" ;;
    file) touch_file "$arg" ;;
    checkpoint) write_checkpoint "$arg" ;;
    evidence) write_evidence "$arg" ;;
    gh) gh_head "$arg" ;;
    gh-fail) gh_fail ;;
    pane) observe_pane "$arg" ;;
    wall) wall_jump "$arg" ;;
    resume) run "$chain" next 9 role-test --event dialog; assert "$rc" 0; expect_json '.action == "resume"' ;;
    *) die "unknown fixture action: $type" ;;
  esac
}

# Prints the scenario as tab-separated records: one S, then T (clock), A (action)
# and C (check) per step.
scenario_plan() {
  jq -r --arg name "$1" '.scenarios[] | select(.name == $name)
    | ["S", .budget, (.pr // "-"), (if .pane then 1 else 0 end), .start],
      (.steps[] | ["T", .mono], ((.do // [])[] | ["A", .type, (.arg // "-"), (.arg2 // "-")]),
        ["C", .expect, (.last // "-")])
    | @tsv' "$fixture_file" | tr -d '\r'
}
# replay <scenario>: sets verdicts and adds to the counters. A wrong verdict ends
# the scenario, because the rest of its timeline no longer means anything. A
# scenario that passed is not replayed again: one check costs seconds on Windows,
# and several cases name the same scenario.
declare -A replayed=()
replay() {
  local name="$1" record a b c d stalls=0 pr='-' verdict pane_rounds=0
  local -a pr_args=()
  if [[ "$fixture_file" == "$fixture" && -n "${replayed[$name]:-}" ]]; then
    verdicts="${replayed[$name]}"
    return 0
  fi
  verdicts=''
  while IFS=$'\t' read -r -u 3 record a b c d; do
    case "$record" in
      S)
        pr="$b"; fresh "$a"; tick "$d"
        begin
        if [[ "$c" == 1 ]]; then open_context ws-a pane-a; start_agent ws-a pane-a; else pane_record pane-a; fi
        pr_args=()
        if [[ "$pr" != - ]]; then pr_args=(--pr "$pr"); fi ;;
      T) tick "$a" ;;
      A)
        apply_action "$a" "$b" "$c"
        if [[ "$a" == pane ]]; then pane_rounds=$((pane_rounds + 1)); fi ;;
      C)
        check ${pr_args[@]+"${pr_args[@]}"}
        checks=$((checks + 1))
        case "$rc" in
          0) verdict=alive ;;
          8) verdict=stalled; stalls=$((stalls + 1)) ;;
          *) die "$name: check exited $rc: $out $err" ;;
        esac
        verdicts+="$verdict "
        if [[ "$verdict" != "$a" ]]; then
          if [[ "$verdict" == stalled ]]; then false_positives=$((false_positives + 1))
          else false_negatives=$((false_negatives + 1)); fi
          echo "test-material-progress: $name: expected $a, got $verdict at $(tr -d '\r' <"$CLAUDE_ISSUE_MONOTONIC_FILE")" >&2
          exec 3<&-
          return 0
        fi
        if [[ "$verdict" == alive && "$b" != - ]]; then
          assert "$(field .progress.lastMaterialMono)" "$b" "$name: lastMaterialMono"
        fi ;;
      *) die "$name: bad plan record: $record" ;;
    esac
  done 3< <(scenario_plan "$name")
  [[ -n "$verdicts" ]] || die "no such scenario: $name"
  assert "$(field '.stalledAttempts | length')" "$stalls" "$name: stalled attempts"
  # Pane text was really read, and none of it became a signal.
  if (( pane_rounds )); then
    assert "$(jq -s '[.[] | select(.[0]=="agent" and .[1]=="read")] | length' "$HERDR_FAKE_DIR/calls.jsonl" | tr -d '\r')" "$pane_rounds" "$name: pane reads"
    [[ ! -e "$workflow/progress/pane-a.spool" ]] || die "$name: pane text reached the spool"
  fi
  if [[ "$fixture_file" == "$fixture" ]]; then replayed[$name]="$verdicts"; fi
}
# replay_clean <scenario> <verdicts>: one scenario that must match exactly.
replay_clean() {
  local fp="$false_positives" fn="$false_negatives"
  replay "$1"
  [[ "$fp" == "$false_positives" && "$fn" == "$false_negatives" ]] || die "$1: wrong verdict"
  assert "${verdicts% }" "$2" "$1: verdicts"
}

case_ac1-text-only-stalls() {
  replay_clean text-only 'alive alive alive stalled'
}

case_t1-repeated-working-stalls() {
  replay_clean repeated-working 'alive alive stalled'
}

case_ac2-every-kind-updates-deadline() {
  local kind mono=1000 budget=100 deadline lines
  fresh "$budget"; tick "$mono"; pane_record pane-a; ledger_begin
  gh_head head-1
  begin
  check --pr 5; assert "$rc" 0
  for kind in tool command test file checkpoint evidence github; do
    mono=$((mono + 10)); tick "$mono"; wall_jump 5
    case "$kind" in
      tool) note_tool Read kind.txt ;;
      command)
        (cd "$repo" && HERDR_PANE_ID=pane-a CLAUDE_ISSUE_SIGNAL_PATTERN=FAILED \
          bash "$scripts/run-quiet.sh" "$tmp/run-quiet.log" true) >/dev/null ;;
      test) note_kind test ;;
      file) touch_file kind.txt ;;
      checkpoint) write_checkpoint kind.md ;;
      evidence) write_evidence kind.md ;;
      github) gh_head head-2 ;;
    esac
    check --pr 5; assert "$rc" 0
    assert "$(field .progress.lastMaterialMono)" "$mono" "$kind: lastMaterialMono"
    jq -e --arg kind "$kind" '.event == "heartbeat" and .key == $kind' <<<"$(last_entry)" >/dev/null \
      || die "$kind: last ledger entry: $(last_entry)"
    deadline="$(jq -r '.stallDeadline | fromdate' <<<"$(last_entry)" | tr -d '\r')"
    assert "$deadline" "$(( $(wall_now) + budget ))" "$kind: ledger deadline"
  done
  assert "$(ledger_events heartbeat)" 7 'heartbeats of check'
  # The event command takes the same seven kinds and nothing else.
  for kind in tool command test file checkpoint evidence github; do
    wall_jump 5
    run "$material" event 9 role-test --kind "$kind"; assert "$rc" 0
    jq -e --arg kind "$kind" '.event == "heartbeat" and .key == $kind' <<<"$(last_entry)" >/dev/null \
      || die "$kind: event entry: $(last_entry)"
    deadline="$(jq -r '.stallDeadline | fromdate' <<<"$(last_entry)" | tr -d '\r')"
    assert "$deadline" "$(( $(wall_now) + budget ))" "$kind: event deadline"
  done
  lines="$(wc -l <"$ledger_log")"
  for kind in text status pane; do
    run "$material" event 9 role-test --kind "$kind"; assert "$rc" 4
    [[ "$err" == *invalid_kind* ]] || die "$kind: $err"
  done
  assert "$(wc -l <"$ledger_log")" "$lines" 'refused kinds wrote to the ledger'
  ledger_verify 0
}

case_ac3-clock-jump-ignored() {
  fresh; tick 1000; pane_record pane-a; ledger_begin
  begin
  check; assert "$rc" 0
  # The monotonic clock stands still; only the wall clock moves.
  wall_jump 7200; tick 1010
  check; assert "$rc" 0; assert "$out" ''
  assert "$(field .progress.lastMaterialMono)" 1000 'forward jump'
  wall_jump -86400
  check; assert "$rc" 0; assert "$out" ''
  assert "$(field .progress.lastMaterialMono)" 1000 'backward jump'
  # A far past wall clock delays nothing.
  tick 1100; check; assert "$rc" 8
  expect_json '.action == "restart" and .reason == "stalled"'
  # The monotonic clock itself goes back: rebase, no stall, a full budget again.
  fresh; tick 5000; pane_record pane-a
  begin
  check; assert "$rc" 0
  tick 7; check; assert "$rc" 0; assert "$out" ''
  assert "$(field .progress.lastMaterialMono)" 7 'rebase'
  assert "$(field '.stalledAttempts | length')" 0 'rebase stalled'
  tick 106; check; assert "$rc" 0
  tick 107; check; assert "$rc" 8
}

case_ac4-stalled-once-per-attempt() {
  local i rcs stalled_id
  fresh; tick 1000; pane_record pane-a; ledger_begin
  begin
  check; assert "$rc" 0
  stalled_id="$(field .attemptId)"
  tick 2000
  for i in 1 2 3; do
    (rc=0; cd "$repo"; bash "$chain" check 9 role-test --worktree "$wt" >"$tmp/concurrent-$i.out" 2>/dev/null </dev/null || rc=$?
      echo "$rc" >"$tmp/concurrent-$i.rc") &
  done
  (rc=0; cd "$repo"; bash "$chain" next 9 role-test --event stalled --attempt 1 >"$tmp/concurrent-4.out" 2>/dev/null </dev/null || rc=$?
    echo "$rc" >"$tmp/concurrent-4.rc") &
  wait
  rcs="$(cat "$tmp"/concurrent-[123].rc | tr -d '\r' | sort -u | tr '\n' ' ')"
  case "$rcs" in
    '0 '|'8 '|'0 8 ') ;;
    *) die "concurrent checks exited: $rcs" ;;
  esac
  assert "$(tr -d '\r' <"$tmp/concurrent-4.rc")" 0 'concurrent next'
  assert "$(field '[.events[] | select(.event=="stalled")] | length')" 1 'chain events'
  assert "$(field '.stalledAttempts | tostring')" '[1]' 'stalled attempts'
  assert "$(field .attempt)" 2 'attempt'
  assert "$(field .stallRestarts)" 1 'budget spent'
  assert "$(ledger_events stalled)" 1 'ledger events'
  # Repeats change nothing, in any order.
  cp "$file" "$tmp/chain-before"
  run "$chain" next 9 role-test --event stalled --attempt 1; assert "$rc" 0
  expect_json '.replayed == true and .attempt == 2'
  cmp -s "$tmp/chain-before" "$file" || die 'a repeated next changed the chain'
  check; assert "$rc" 0; assert "$out" ''
  assert "$(field .attempt)" 2 'attempt after the repeated check'
  assert "$(ledger_events stalled)" 1 'ledger events after the repeats'
  jq -e --arg id "$stalled_id" 'select(.event == "stalled") | .attemptId == $id' "$ledger_log" >/dev/null \
    || die 'the ledger names another attempt'
  ledger_verify 0
}

case_ac5-stalled-fresh-restart() {
  local generation attempt_id
  fresh; tick 1000
  begin
  open_context ws-old pane-old; start_agent ws-old pane-old
  check; assert "$rc" 0
  generation="$(field .generation)"; attempt_id="$(field .attemptId)"
  tick 1100
  check; assert "$rc" 8
  expect_json '.action == "restart" and .stage == "primary" and .attempt == 2 and .class == "STALLED" and has("replayed") == false'
  assert "$(field .generation)" "$((generation + 1))" 'generation'
  [[ "$(field .attemptId)" != "$attempt_id" ]] || die 'the attemptId stayed'
  assert "$(field .progress.lastMaterialMono)" 1100 'fresh budget'
  assert "$(field '.progress.fingerprints | length')" 0 'fresh fingerprints'
  # What the workflow does on exit 8.
  close_context ws-old
  open_context ws-new pane-new
  start_agent ws-new pane-new
  assert "$(jq -r .agentPaneId "$herdr_record" | tr -d '\r')" pane-new 'agent pane'
  jq -s -e '([.[] | select(.[0]=="workspace" and .[1]=="close" and .[2]=="ws-old")] | length) == 1
    and ([.[] | select(.[0]=="workspace" and .[1]=="create")] | length) == 2
    and ([.[] | select(.[0]=="agent" and .[1]=="start")] | length) == 2' "$HERDR_FAKE_DIR/calls.jsonl" >/dev/null \
    || die 'close, open and start calls'
  # The new attempt reads the spool of its pane; the old pane no longer counts.
  note_tool Read new-baseline.txt pane-new
  tick 1110; check; assert "$rc" 0
  assert "$(field .progress.spoolPane)" pane-new 'spool pane'
  assert "$(field .progress.lastMaterialMono)" 1100 'baseline of the new attempt'
  note_tool Read late.txt pane-old
  tick 1120; check; assert "$rc" 0
  assert "$(field .progress.lastMaterialMono)" 1100 'a late note of the old pane'
  note_tool Read work.txt pane-new
  tick 1130; check; assert "$rc" 0
  assert "$(field .progress.lastMaterialMono)" 1130 'progress of the new pane'
}

case_ac6-scenarios() {
  local name fp fn
  local -a names=()
  for name in steady-test-results-long-gate event-one-second-before-budget event-exactly-at-budget \
    text-only identical-repeated-tool-calls failing-gh baseline-first-probe reboot-rebase \
    wall-clock-jump-forward wall-clock-jump-backward resume-near-budget; do
    jq -e --arg name "$name" 'any(.scenarios[]; .name == $name)' "$fixture" >/dev/null \
      || die "missing scenario: $name"
  done
  jq -e 'any(.scenarios[].steps[]; .expect == "stalled") and any(.scenarios[].steps[]; .expect == "alive")
    and all(.scenarios[].steps[]; .expect == "stalled" or .expect == "alive")' "$fixture" >/dev/null \
    || die 'the fixture must expect both verdicts and nothing else'
  mapfile -t names < <(jq -r '.scenarios[].name' "$fixture" | tr -d '\r')
  for name in "${names[@]}"; do replay "$name"; done
  fp="$false_positives"; fn="$false_negatives"
  printf 'scenarios=%s checks=%s false_positives=%s false_negatives=%s\n' "${#names[@]}" "$checks" "$fp" "$fn"
  (( fp == 0 && fn == 0 )) || die 'wrong verdicts'
  # The counters do count: a doctored timeline is caught in both directions, and
  # then only the two of the doctored runs have moved.
  jq '(.scenarios[] | select(.name == "silence-exactly-at-budget").steps[-1].expect) = "alive"
    | (.scenarios[] | select(.name == "event-exactly-at-budget").steps[1].expect) = "stalled"' \
    "$fixture" | tr -d '\r' >"$tmp/doctored.json"
  fixture_file="$tmp/doctored.json"
  replay silence-exactly-at-budget 2>/dev/null
  replay event-exactly-at-budget 2>/dev/null
  fixture_file="$fixture"
  assert "$false_positives" 1 'doctored false positive'
  assert "$false_negatives" 1 'doctored false negative'
  false_positives=0 false_negatives=0
}

case_t2-periodic-tool-progress-alive() {
  replay_clean periodic-distinct-tool-calls 'alive alive alive alive alive alive'
  # Replay pinned lastMaterialMono per step; the point is the age of the attempt.
  jq -e '.scenarios[] | select(.name == "periodic-distinct-tool-calls")
    | (.steps[-1].mono - .start) > .budget' "$fixture" >/dev/null || die 'the timeline must outlast the budget'
}

case_t3-clock-jump-fixture() {
  local want='alive alive alive stalled'
  replay_clean wall-clock-none "$want"
  replay_clean wall-clock-jump-forward "$want"
  replay_clean wall-clock-jump-backward "$want"
}

case_t4-identical-snapshots-no-progress() {
  local generation diff
  fresh; tick 1000; pane_record pane-a; ledger_begin
  begin
  generation="$(field .generation)"
  diff="$(cd "$repo" && source "$material"
    first="$(progress_probe 9 role-test "$generation" --worktree "$wt")"
    second="$(progress_probe 9 role-test "$generation" --worktree "$wt")"
    [[ "$(wc -l <<<"$first")" -eq 7 ]] || echo "bad probe: $first"
    progress_diff "$first" "$second"
    # A baseline reports nothing, whatever it finds.
    progress_diff '' "$second")"
  assert "$diff" '' 'identical probes'
  check; assert "$rc" 0
  local heartbeats; heartbeats="$(ledger_events heartbeat)"
  tick 1010; check; assert "$rc" 0
  tick 1020; check; assert "$rc" 0
  assert "$(ledger_events heartbeat)" "$heartbeats" 'heartbeats of identical snapshots'
  assert "$(field .progress.lastMaterialMono)" 1000 'lastMaterialMono'
  # The same comparison does see a real change.
  diff="$(cd "$repo" && source "$material"
    first="$(progress_probe 9 role-test "$generation" --worktree "$wt")"
    note_tool Read t4.txt; touch_file t4.txt
    second="$(progress_probe 9 role-test "$generation" --worktree "$wt")"
    progress_diff "$first" "$second")"
  assert "$(tr -d '\r' <<<"$diff" | tr '\n' ' ')" 'tool file ' 'a real change'
}

case_t5-test-result-progress() {
  local spool="$workflow/progress/pane-a.spool"
  fresh; tick 1000; pane_record pane-a; ledger_begin
  begin
  check; assert "$rc" 0
  printf '#!/usr/bin/env bash\nexit 0\n' >"$tmp/test-one.sh"
  cp "$tmp/test-one.sh" "$tmp/test-two.sh"
  (cd "$repo" && HERDR_PANE_ID=pane-a bash "$scripts/parallel-gate.sh" --log-dir "$tmp/gate-logs" "$tmp/test-one.sh" "$tmp/test-two.sh") >/dev/null </dev/null
  assert "$(tr -d '\r' <"$spool" | sort | uniq -c | tr -s ' ' | tr '\n' ';')" ' 2 test;' 'spool of parallel-gate.sh'
  tick 1050; check; assert "$rc" 0
  assert "$(field .progress.lastMaterialMono)" 1050 'parallel-gate.sh'
  jq -e '.event == "heartbeat" and .key == "test"' <<<"$(last_entry)" >/dev/null || die "ledger: $(last_entry)"
  { printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n|---|---|---|---|---|---|\n'
    printf '| T1 | T1 | test | true | - | no |\n| T2 | T2 | test | true | - | no |\n'; } >"$tmp/tasks.md"
  (cd "$repo" && HERDR_PANE_ID=pane-a bash "$scripts/verify-tasks.sh" run --tasks "$tmp/tasks.md" --out-dir "$tmp/tasks" --jobs 1) >/dev/null </dev/null
  assert "$(tr -d '\r' <"$spool" | sort | uniq -c | tr -s ' ' | tr '\n' ';')" ' 4 test;' 'spool of verify-tasks.sh'
  tick 1100; check; assert "$rc" 0
  assert "$(field .progress.lastMaterialMono)" 1100 'verify-tasks.sh'
  assert "$(ledger_events heartbeat)" 2 'heartbeats'
}

case_t6-stalled-event-exactly-once() {
  local stalled_id stalled_generation next_id line head="$recovery/ledger-head.json"
  fresh; tick 1000; pane_record pane-a; ledger_begin
  begin
  check; assert "$rc" 0
  stalled_id="$(field .attemptId)"; stalled_generation="$(field .generation)"
  tick 1100; check; assert "$rc" 8
  tick 1101; check; assert "$rc" 0
  next_id="$(field .attemptId)"
  assert "$(ledger_events stalled)" 1 'one stalled event'
  jq -e --arg id "$stalled_id" 'select(.event == "stalled") | .key == "stall_budget_exceeded" and .attemptId == $id' \
    "$ledger_log" >/dev/null || die 'stalled record'
  # The direct call refuses the attempt as well.
  run "$ledger" stalled 9 --ctx role-test --attempt-id "$stalled_id" --generation "$stalled_generation"
  assert "$rc" 0; expect_json '.recorded == false and .duplicate == true'
  assert "$(ledger_events stalled)" 1 'after the direct repeat'
  ledger_verify 0
  # forge <attemptId>: a well-chained stalled record, as a forger would append it.
  forge() {
    line="$(jq -c --arg id "$1" '.seq += 1 | .prevHash = .hash | .event = "stalled"
      | .key = "stall_budget_exceeded" | .attemptId = $id' <<<"$(last_entry)" | tr -d '\r')"
    line="$(jq -c --arg hash "$(jq -cS 'del(.hash)' <<<"$line" | tr -d '\r' | sha256sum | awk '{print $1}')" \
      '.hash = $hash' <<<"$line" | tr -d '\r')"
    printf '%s\n' "$line" >>"$ledger_log"
    jq -c '{schema:1,seq,hash}' <<<"$line" | tr -d '\r' >"$head"
  }
  # The chain itself accepts the record of an attempt that did not stall yet, so
  # only the second stall of one attempt can be what verify refuses below.
  forge "$next_id"
  ledger_verify 0
  forge "$stalled_id"
  ledger_verify 7
  expect_json '.valid == false and .reason == "illegal_transition"'
}

ran=0
for label in "${cases[@]}"; do
  [[ -z "$selected" || "$selected" == "$label" ]] || continue
  current_case="$label"
  "case_$label"
  printf 'ok - %s\n' "$label"
  ran=$((ran + 1))
done
printf 'test-material-progress: %s case(s) passed\n' "$ran"
