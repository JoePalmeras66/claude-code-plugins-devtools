#!/usr/bin/env bash
# Tests of scripts/workflow-summary.sh (the schema-1 audit summary of one
# issue-workflow run) and of the audit fields that scripts/atomic-pr.sh adds
# to its prepare/merge output. A throw-away git repository with a bare origin
# and a fake `gh` (written into the temp dir, first on the PATH) replace
# GitHub; no network. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-workflow-summary.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
summary_sh="$plugin_root/scripts/workflow-summary.sh"
atomic_sh="$plugin_root/scripts/atomic-pr.sh"
[[ -x "$summary_sh" ]] || { echo "$summary_sh must exist and be executable" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "test-workflow-summary.sh: jq is required" >&2; exit 1; }

tmp="$(mktemp -d "${TMPDIR:-$plugin_root}/claude-workflow-summary-test.XXXXXX")"
repo="$tmp/repo"
cleanup() { rm -rf "$tmp" || true; }
trap cleanup EXIT
mkdir -p "$repo"
git -C "$repo" init -q

fail() { echo "test-workflow-summary.sh: $*" >&2; exit 1; }

run() {
  set +e
  out="$(cd "$repo" && bash "$summary_sh" "$@" 2>"$tmp/err")"
  rc=$?
  set -e
  out="${out//$'\r'/}"
}

# expect <rc> <args...>: run and require the exit code.
expect() {
  local want="$1"
  shift
  run "$@"
  [[ $rc -eq $want ]] || fail "'$*' must exit $want, got $rc (out: $out; err: $(cat "$tmp/err"))"
}

file_of() { printf '%s/.claude/worktrees/workflow/issue-%s/workflow-summary.json' "$repo" "$1"; }

digest() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum <"$1" | cut -d' ' -f1
  else cat "$1"
  fi
}

# same_bytes <file> <copy>: byte-identical (sha256sum, cmp as fallback).
same_bytes() {
  if command -v sha256sum >/dev/null 2>&1; then
    [[ "$(sha256sum <"$1" | cut -d' ' -f1)" == "$(sha256sum <"$2" | cut -d' ' -f1)" ]]
  else
    cmp -s "$1" "$2"
  fi
}

field() { jq -c ".$2" "$(file_of "$1")" | tr -d '\r'; }

keys='["schema","issue","mode","status","stopReason","planApproval","verification","commit","commitCreated","pr","prUrl","gateResult","mergeStrategy","mergedAt","closeResult"]'

assert_keys() {
  local got
  got="$(jq -c 'keys_unsorted' "$(file_of "$1")" | tr -d '\r')"
  [[ "$got" == "$keys" ]] || fail "issue $1: keys must be $keys in order, got $got"
}

assert_clean() {
  local f
  f="$(file_of "$1")"
  if grep -Eiq 'ghp_|gho_|github_pat_|token|password|diff --git|^@@' "$f"; then fail "issue $1: summary contains secret-like or diff text"; fi
  assert_keys "$1"
}

sha_a=0123456789abcdef0123456789abcdef01234567
url_a=https://github.com/acme/widgets/pull/12

# ---------------------------------------------------------------- contract

# Usage.
for bad in "" "start" "start 0 AUTO" "start x AUTO" "bogus 5" "start 5" "start 5 AUTO extra" "set 5" "stop 5" "complete" "show 5 extra"; do
  run $bad
  [[ $rc -eq 64 ]] || fail "'$bad' must exit 64, got $rc"
done

# No summary yet.
expect 3 show 5
[[ "$out" == '{"error":"no_summary"}' ]] || fail "show without summary: $out"
expect 3 set 5 verification=PASS
[[ "$out" == '{"error":"no_summary"}' ]] || fail "set without summary: $out"
expect 3 stop 5 gate_failed
expect 3 complete 5
[[ ! -e "$(file_of 5)" ]] || fail "failed commands must not create a summary"

# Invalid mode is rejected without a file.
expect 3 start 5 approve
[[ ! -e "$(file_of 5)" ]] || fail "invalid mode must not create a summary"

# start writes exactly the schema keys in order, all null but the header.
expect 0 start 5 APPROVE
assert_keys 5
[[ "$(jq -c . "$(file_of 5)" | tr -d '\r')" == '{"schema":1,"issue":5,"mode":"APPROVE","status":"running","stopReason":null,"planApproval":null,"verification":null,"commit":null,"commitCreated":null,"pr":null,"prUrl":null,"gateResult":null,"mergeStrategy":null,"mergedAt":null,"closeResult":null}' ]] \
  || fail "fresh summary wrong: $(cat "$(file_of 5)")"
[[ "$out" == "$(jq -c . "$(file_of 5)" | tr -d '\r')" ]] || fail "start must print the summary as one compact line"
[[ "$(tail -c 1 "$(file_of 5)" | od -An -c | tr -d ' ')" == '\n' ]] || fail "summary must end with a newline"
grep -q $'\r' "$(file_of 5)" && fail "summary must use LF line endings"

# Every enum value and pattern is accepted.
for v in manual auto-approved; do expect 0 set 5 planApproval=$v; done
for v in PASS FAIL BLOCKED; do expect 0 set 5 verification=$v; done
for v in true false; do expect 0 set 5 commitCreated=$v; done
[[ "$(field 5 commitCreated)" == false ]] || fail "commitCreated must be a JSON bool"
for v in PASS FAIL; do expect 0 set 5 gateResult=$v; done
for v in merge squash rebase; do expect 0 set 5 mergeStrategy=$v; done
for v in CLOSED SKIPPED BLOCKED MISSING MALFORMED; do expect 0 set 5 closeResult=$v; done
expect 0 set 5 commit=$sha_a pr=12 prUrl=$url_a mergedAt=2026-10-06T12:34:56Z
[[ "$(field 5 pr)" == 12 ]] || fail "pr must be a JSON int"
[[ "$(field 5 commit)" == "\"$sha_a\"" ]] || fail "commit not stored"
for v in AUTO APPROVE; do expect 0 ensure 5 $v; done
[[ "$(field 5 commit)" == "\"$sha_a\"" ]] || fail "ensure must keep every other value"
for r in awaiting_manual_pr awaiting_manual_merge plan_rejected plan_blocked planner_budget_exhausted work_packages_blocked implementation_blocked merger_blocked dev_server_failed verification_blocked verifier_no_verdict fix_blocked fix_limit_reached runtime_failure user_cancelled prepare_failed gate_failed merge_failed merge_unconfirmed close_skipped close_blocked close_no_verdict; do
  expect 0 stop 5 $r
  [[ "$(field 5 stopReason)" == "\"$r\"" && "$(field 5 status)" == '"stopped"' ]] || fail "stop $r not recorded"
done
assert_keys 5

# Invalid values, null, unknown or protected keys and free text: exit 3, file byte-identical.
cp "$(file_of 5)" "$tmp/before"
for bad in \
  verification=pass verification=null verification= planApproval=yes commit=abc commit=${sha_a^^} \
  commitCreated=yes commitCreated=1 pr=0 pr=-1 pr=1.5 pr=x prUrl=https://example.com/a/b/pull/1 \
  prUrl=http://github.com/a/b/pull/1 gateResult=SKIP mergeStrategy=fast mergedAt=2026-10-06 \
  mergedAt=2026-10-06T12:34:56+02:00 closeResult=OPEN status=completed stopReason=gate_failed \
  schema=2 issue=6 mode=AUTO foo=bar noequals \
  "verification=PASS please" "planApproval=manual token=abc" "closeResult=ghp_abcdefghijklmnop" \
  "commit=$sha_a"$'\n'"diff --git a/x b/x" "verification=PASS"$'\n' "prUrl=$url_a?token=x"; do
  expect 3 set 5 "$bad"
  [[ "$out" == '{"error":"invalid_value"}' ]] || fail "invalid set must print invalid_value, got $out"
  same_bytes "$(file_of 5)" "$tmp/before" || fail "rejected set '$bad' changed the file"
done
# One bad pair rejects the whole set.
expect 3 set 5 verification=PASS "gateResult=PASS password=x"
same_bytes "$(file_of 5)" "$tmp/before" || fail "a partly invalid set must not write anything"
for bad in unknown_reason "gate failed" "" GATE_FAILED "gate_failed token=x"; do
  expect 3 stop 5 "$bad"
  same_bytes "$(file_of 5)" "$tmp/before" || fail "rejected stop '$bad' changed the file"
done
for bad in auto "AUTO token=x"; do
  expect 3 ensure 5 "$bad"
  same_bytes "$(file_of 5)" "$tmp/before" || fail "rejected ensure '$bad' changed the file"
done
assert_clean 5

# Idempotency: repeating start/set/stop/ensure gives identical bytes.
expect 0 start 8 AUTO
h1="$(digest "$(file_of 8)")"
expect 0 start 8 AUTO
[[ "$(digest "$(file_of 8)")" == "$h1" ]] || fail "repeated start must be byte-identical"
expect 0 set 8 planApproval=auto-approved verification=PASS
h2="$(digest "$(file_of 8)")"
expect 0 set 8 planApproval=auto-approved verification=PASS
[[ "$(digest "$(file_of 8)")" == "$h2" ]] || fail "repeated set must be byte-identical"
expect 0 stop 8 verification_blocked
h3="$(digest "$(file_of 8)")"
expect 0 stop 8 verification_blocked
[[ "$(digest "$(file_of 8)")" == "$h3" ]] || fail "repeated stop must be byte-identical"
expect 0 ensure 8 AUTO
[[ "$(digest "$(file_of 8)")" == "$h3" ]] || fail "ensure with the same mode must be byte-identical"
# start resets a run.
expect 0 start 8 AUTO
[[ "$(digest "$(file_of 8)")" == "$h1" ]] || fail "start must write a fresh summary"
ls -A "$repo/.claude/worktrees/workflow/issue-8" | grep -q '^\.workflow-summary' && fail "no temp file may remain"

# --------------------------------------------------------------- scenarios

# (a) APPROVE run up to the manual merge stop.
expect 0 start 21 APPROVE
expect 0 set 21 planApproval=manual
expect 0 set 21 verification=PASS
expect 0 stop 21 awaiting_manual_pr
expect 0 ensure 21 APPROVE
[[ "$(field 21 stopReason)" == '"awaiting_manual_pr"' && "$(field 21 verification)" == '"PASS"' ]] || fail "(a) ensure must keep values"
expect 0 set 21 commit=$sha_a commitCreated=true pr=12 prUrl=$url_a gateResult=PASS
expect 0 stop 21 awaiting_manual_merge
[[ "$(jq -c '[.mode,.status,.stopReason,.planApproval,.verification,.commit,.commitCreated,.pr,.prUrl,.gateResult,.mergeStrategy,.mergedAt,.closeResult]' "$(file_of 21)" | tr -d '\r')" \
  == "[\"APPROVE\",\"stopped\",\"awaiting_manual_merge\",\"manual\",\"PASS\",\"$sha_a\",true,12,\"$url_a\",\"PASS\",null,null,null]" ]] \
  || fail "(a) final summary wrong: $(cat "$(file_of 21)")"
assert_clean 21

# (b) successful AUTO run.
expect 0 start 22 AUTO
expect 0 set 22 planApproval=auto-approved
expect 0 set 22 verification=PASS
expect 0 ensure 22 AUTO
expect 0 set 22 commit=$sha_a commitCreated=false pr=12 prUrl=$url_a
expect 0 set 22 gateResult=PASS
expect 0 set 22 mergeStrategy=merge mergedAt=2026-10-06T12:34:56Z
cp "$(file_of 22)" "$tmp/before"
expect 7 complete 22
[[ "$out" == '{"error":"not_complete"}' ]] || fail "(b) complete before close must print not_complete"
same_bytes "$(file_of 22)" "$tmp/before" || fail "(b) refused complete changed the file"
expect 0 set 22 closeResult=CLOSED
expect 0 complete 22
[[ "$(jq -c '[.mode,.status,.stopReason,.planApproval,.verification,.commit,.commitCreated,.pr,.prUrl,.gateResult,.mergeStrategy,.mergedAt,.closeResult]' "$(file_of 22)" | tr -d '\r')" \
  == "[\"AUTO\",\"completed\",null,\"auto-approved\",\"PASS\",\"$sha_a\",false,12,\"$url_a\",\"PASS\",\"merge\",\"2026-10-06T12:34:56Z\",\"CLOSED\"]" ]] \
  || fail "(b) final summary wrong: $(cat "$(file_of 22)")"
assert_clean 22

# (c) AUTO gate failure keeps the summary with an unambiguous stop reason.
expect 0 start 23 AUTO
expect 0 set 23 planApproval=auto-approved verification=PASS
expect 0 set 23 commit=$sha_a commitCreated=true pr=12 prUrl=$url_a
expect 0 set 23 gateResult=FAIL
expect 0 stop 23 gate_failed
expect 3 stop 23 not_a_reason
[[ "$(jq -c '[.mode,.status,.stopReason,.planApproval,.verification,.commit,.commitCreated,.pr,.prUrl,.gateResult,.mergeStrategy,.mergedAt,.closeResult]' "$(file_of 23)" | tr -d '\r')" \
  == "[\"AUTO\",\"stopped\",\"gate_failed\",\"auto-approved\",\"PASS\",\"$sha_a\",true,12,\"$url_a\",\"FAIL\",null,null,null]" ]] \
  || fail "(c) final summary wrong: $(cat "$(file_of 23)")"
expect 7 complete 23
assert_clean 23

# ------------------------------------------- atomic-pr.sh audit output fields

bin="$tmp/bin"
mkdir -p "$bin"
cat >"$bin/gh" <<'EOF'
#!/usr/bin/env bash
# Fake gh for atomic-pr.sh: canned JSON, --jq applied with the real jq.
set -euo pipefail
filter=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  [[ "${args[$i]}" == --jq ]] && filter="${args[$((i + 1))]}"
done
case "$1 $2" in
  "issue view") json='{"title":"Audit summary – record the run"}' ;;
  "pr list") json='[]' ;;
  "pr create") echo "https://github.com/acme/widgets/pull/12"; exit 0 ;;
  "pr merge") exit 0 ;;
  "pr view")
    json="$(jq -n --arg head "$FAKE_GH_HEAD" '{number:12,url:"https://github.com/acme/widgets/pull/12",state:"OPEN",isDraft:false,mergeable:"MERGEABLE",mergeStateStatus:"CLEAN",headRefName:$head,baseRefName:"master",statusCheckRollup:[{name:"ci",status:"COMPLETED",conclusion:"SUCCESS"}],reviews:[],mergedAt:"2026-10-06T12:34:56Z",mergeCommit:{oid:"fedcba9876543210fedcba9876543210fedcba98"}}')" ;;
  "repo view") json="$FAKE_GH_METHODS" ;;
  *) echo "fake gh: unexpected call: $*" >&2; exit 1 ;;
esac
if [[ -n "$filter" ]]; then jq -r "$filter" <<<"$json"; else printf '%s\n' "$json"; fi
EOF
chmod +x "$bin/gh"

work="$tmp/work"
git init -q --bare "$tmp/origin.git"
git init -q -b master "$work" 2>/dev/null || { git init -q "$work"; git -C "$work" checkout -q -b master; }
git -C "$work" config user.email test@example.com
git -C "$work" config user.name test
git -C "$work" config core.autocrlf false
git -C "$work" remote add origin "$tmp/origin.git"
printf 'base\n' >"$work/README.md"
git -C "$work" add README.md
git -C "$work" commit -q -m base
git -C "$work" push -q origin master 2>/dev/null
git -C "$work" checkout -q -b issue/66-audit-summary
printf 'change\n' >"$work/feature.txt"

atomic() {
  set +e
  out="$(cd "$work" && PATH="$bin:$PATH" CLAUDE_ISSUE_REPO=acme/widgets CLAUDE_ISSUE_BASE_BRANCH=master \
    FAKE_GH_HEAD=issue/66-audit-summary FAKE_GH_METHODS="$methods" bash "$atomic_sh" "$@" 2>"$tmp/err" | tail -n 1)"
  rc=$?
  set -e
  out="${out//$'\r'/}"
  [[ $rc -eq 0 ]] || fail "atomic-pr.sh $* exited $rc: $(cat "$tmp/err")"
}

methods='{"mergeCommitAllowed":true,"squashMergeAllowed":false,"rebaseMergeAllowed":false}'
atomic prepare 66
head_sha="$(git -C "$work" rev-parse HEAD | tr -d '\r')"
[[ "$head_sha" =~ ^[0-9a-f]{40}$ ]] || fail "HEAD sha unexpected: $head_sha"
[[ "$(jq -c '[.pr,.commit,.commitCreated]' <<<"$out" | tr -d '\r')" == "[12,\"$head_sha\",true]" ]] \
  || fail "prepare on a dirty tree must print commit and commitCreated true: $out"
[[ "$(jq -r '.url' <<<"$out" | tr -d '\r')" == https://github.com/acme/widgets/pull/12 ]] || fail "prepare must keep its fields: $out"
atomic prepare 66
[[ "$(jq -c '[.commit,.commitCreated]' <<<"$out" | tr -d '\r')" == "[\"$head_sha\",false]" ]] \
  || fail "prepare on a clean tree must print commitCreated false: $out"
# The prepare values are accepted by the summary.
prepared="$out"
expect 0 start 66 AUTO
expect 0 set 66 commit="$(jq -r .commit <<<"$prepared" | tr -d '\r')" commitCreated="$(jq -r .commitCreated <<<"$prepared" | tr -d '\r')" pr=12 prUrl="$(jq -r .url <<<"$prepared" | tr -d '\r')"

atomic merge 66 12
[[ "$(jq -c '[.merged,.pr,.mergeStrategy]' <<<"$out" | tr -d '\r')" == '[true,12,"merge"]' ]] || fail "merge must print mergeStrategy merge: $out"
for m in squash rebase; do
  methods="$(jq -nc --arg m "$m" '{mergeCommitAllowed:false,squashMergeAllowed:($m=="squash"),rebaseMergeAllowed:($m=="rebase")}')"
  atomic merge 66 12
  [[ "$(jq -r .mergeStrategy <<<"$out" | tr -d '\r')" == "$m" ]] || fail "merge must print mergeStrategy $m: $out"
done
merged="$out"
expect 0 set 66 mergeStrategy="$(jq -r .mergeStrategy <<<"$merged" | tr -d '\r')" mergedAt="$(jq -r .mergedAt <<<"$merged" | tr -d '\r')"
assert_clean 66

echo "test-workflow-summary.sh: all tests passed"
