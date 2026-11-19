#!/usr/bin/env bash
# Generation fence: identity, stale rejects, staged publish, lock, guards.
# Concurrency uses background calls and wait; every case prints "ok: <case>".
set -euo pipefail
trap 'echo "test-attempt-fence: failed at line $LINENO" >&2' ERR
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
fence="$plugin_root/scripts/attempt-fence.sh"
chain="$plugin_root/scripts/role-recovery.sh"
packages="$plugin_root/scripts/work-packages.sh"
close="$plugin_root/scripts/close-issue.sh"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
bash -n "$fence"
tmp="$(fixture_tmpdir attempt-fence-test)"
trap 'rm -rf "$tmp"' EXIT
repo="$tmp/repo"; mkdir -p "$repo" "$tmp/bin"
git -C "$repo" init -q
git -C "$repo" -c user.email=t@example.invalid -c user.name=t commit -q --allow-empty -m init
repo="$(cd "$repo" && pwd -P)"
run_in() {
  local where="$1"; shift
  set +e
  (cd "$where" && "$@") >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(tr -d '\r' <"$tmp/out")"
  err="$(tr -d '\r' <"$tmp/err")"
}
run() { run_in "$repo" bash "$@"; }
assert() { [[ "$1" == "$2" ]] || { echo "expected $2, got $1: ${3:-$out} $err" >&2; exit 1; }; }
json() { jq -e "$1" <<<"$out" >/dev/null || { echo "json mismatch $1: $out" >&2; exit 1; }; }
ok() { echo "ok: $1"; }
wf() { printf '%s\n' "$repo/.claude/worktrees/workflow/issue-$1"; }
token() { run "$fence" current "$1" "$2"; assert "$rc" 0; jq -r .token <<<"$out"; }
begin() { run "$chain" begin "$1" "$2" --role "$3"; assert "$rc" 0; }
next() { run "$chain" next "$1" "$2" --event "$3"; assert "$rc" 0; }
stage_write() { # issue ctx relative-path content
  run "$fence" stage "$1" "$2" "$(wf "$1")/$3"; assert "$rc" 0
  printf '%s\n' "$4" >"$out"
}
reject_count() { if [[ -f "$(wf "$1")/recovery/fence-rejects.jsonl" ]]; then wc -l <"$(wf "$1")/recovery/fence-rejects.jsonl" | tr -d ' '; else echo 0; fi; }

# unique monotone identity
begin 1 role-a issue-implementer
id1="$(jq -r .attemptId <"$(wf 1)/recovery/role-a.json" | tr -d '\r')"
next 1 role-a stalled
id2="$(jq -r .attemptId <"$(wf 1)/recovery/role-a.json" | tr -d '\r')"
assert "$(jq -r .generation "$(wf 1)/recovery/role-a.json" | tr -d '\r')" 2
begin 1 role-a issue-implementer
id3="$(jq -r .attemptId <<<"$out")"
json '.generation==3 and .attempt==1'
run "$chain" next 1 role-a --event dialog; assert "$rc" 0; json '.action=="resume"'
assert "$(jq -r .generation "$(wf 1)/recovery/role-a.json" | tr -d '\r')" 3
[[ "$id1" != "$id2" && "$id2" != "$id3" && "$id1" != "$id3" ]] || exit 1
[[ "$id1" =~ ^[0-9]+-[0-9a-f]{8}-role-a-g1$ ]] || exit 1
run "$fence" mint 1 role-z --role r; assert "$rc" 0
[[ "$(jq -r .runId <<<"$out")" == "${id1%-role-a-g1}" ]] || exit 1
ok 'unique monotone identity'

# restart invalidates older generations
begin 2 wp-a issue-implementer
begin 2 wp-b issue-implementer
t1="$(token 2 wp-a)"; sibling="$(token 2 wp-b)"
next 2 wp-a stalled; t2="$(token 2 wp-a)"
next 2 wp-a transient; t3="$(token 2 wp-a)"
for stale in "$t1" "$t2"; do
  run "$fence" check 2 wp-a --token "$stale" --operation report; assert "$rc" 5
  json '.error=="stale_attempt" and .reason=="STALE_ATTEMPT" and .current==3'
done
run "$fence" check 2 wp-a --token "$t3" --operation report; assert "$rc" 0
json '.fence=="current" and .generation==3'
run "$fence" check 2 wp-b --token "$sibling" --operation report; assert "$rc" 0
run "$fence" check 2 wp-b --token "$t3" --operation report; assert "$rc" 64
run "$fence" check 2 wp-a --token "wp-a:3:forged" --operation report; assert "$rc" 5
run "$fence" check 2 wp-a --token "wp-a:9:forged" --operation report; assert "$rc" 5
ok 'restart invalidates older generations'

# g1 late write rejected
begin 3 role-impl issue-implementer
tg1="$(token 3 role-impl)"
stage_write 3 role-impl reports/single.md g1-report
g1_path="$(wf 3)/attempts/role-impl/g1/reports/single.md"
run "$chain" next 3 role-impl --event stalled; assert "$rc" 0; json '.action=="restart"'
tg2="$(token 3 role-impl)"
printf 'g1 late\n' >"$g1_path"
run "$fence" publish 3 role-impl --token "$tg1"; assert "$rc" 5
json '.error=="stale_attempt" and .reason=="STALE_ATTEMPT"'
[[ ! -e "$(wf 3)/reports/single.md" ]] || exit 1
ok 'g1 late write rejected'

# g2 write accepted
stage_write 3 role-impl reports/single.md g2-report
run "$fence" publish 3 role-impl --token "$tg2"; assert "$rc" 0; json '.published==true and .generation==2'
assert "$(cat "$(wf 3)/reports/single.md")" g2-report
assert "$(jq -r '.contexts["role-impl"].publishedGeneration' "$(wf 3)/recovery/generations.json" | tr -d '\r')" 2
run "$fence" publish 3 role-impl --token "$tg2"; assert "$rc" 0; json '.idempotent==true'
ok 'g2 write accepted'

# stale report overwrite: a late g1 changes nothing that g2 published
mkdir -p "$(wf 3)"; printf '{"verification":"PASS"}\n' >"$(wf 3)/summary.json"
for file in reports/single.md summary.json recovery/role-impl.json recovery/generations.json; do
  cp "$(wf 3)/$file" "$tmp/before-${file//\//-}"
done
printf 'g1 overwrite\n' >"$g1_path"
printf '{"verification":"FAIL"}\n' >"$(wf 3)/attempts/role-impl/g1/summary.json"
run "$fence" publish 3 role-impl --token "$tg1"; assert "$rc" 5
for file in reports/single.md summary.json recovery/role-impl.json recovery/generations.json; do
  cmp -s "$(wf 3)/$file" "$tmp/before-${file//\//-}"
done
ok 'stale report overwrite'

# reject audited: one record per reject, with the fields of the ledger
before="$(reject_count 3)"
run "$fence" check 3 role-impl --token "$tg1" --operation summary-set; assert "$rc" 5
assert "$(reject_count 3)" "$((before + 1))"
run "$fence" rejects 3; assert "$rc" 0
jq -e 'select(.operation=="summary-set") | .ctx=="role-impl" and .role=="issue-implementer" and .requested==1 and .current==2 and (.time|type)=="number" and .reason=="STALE_ATTEMPT"' <<<"$out" >/dev/null
assert "$(wc -l <<<"$out" | tr -d ' ')" "$((before + 1))"
ok 'reject audited'

# concurrent completion: both publish at once, g2 wins, g1 rejects once
begin 4 role-impl issue-implementer
tg1="$(token 4 role-impl)"
stage_write 4 role-impl reports/r.md from-g1
next 4 role-impl stalled
tg2="$(token 4 role-impl)"
stage_write 4 role-impl reports/r.md from-g2
for round in 1 2 3 4 5; do
  rejects_before="$(reject_count 4)"
  rm -f "$(wf 4)/reports/r.md"
  jq -c '.contexts["role-impl"].publishedGeneration=null' "$(wf 4)/recovery/generations.json" | tr -d '\r' >"$tmp/generations"
  cp "$tmp/generations" "$(wf 4)/recovery/generations.json"
  (cd "$repo" && bash "$fence" publish 4 role-impl --token "$tg1") >"$tmp/p1" 2>&1 & p1=$!
  (cd "$repo" && bash "$fence" publish 4 role-impl --token "$tg2") >"$tmp/p2" 2>&1 & p2=$!
  rc1=0; wait "$p1" || rc1=$?
  rc2=0; wait "$p2" || rc2=$?
  assert "$rc1" 5 "$(cat "$tmp/p1")"; assert "$rc2" 0 "$(cat "$tmp/p2")"
  assert "$(cat "$(wf 4)/reports/r.md")" from-g2
  assert "$(reject_count 4)" "$((rejects_before + 1))"
done
ok 'concurrent completion'

# parallel siblings: concurrent mints of different contexts lose no bump
pids=()
for n in 1 2 3 4; do
  for sibling in wp-x wp-y; do
    (cd "$repo" && bash "$fence" mint 5 "$sibling" --role issue-implementer) >/dev/null 2>&1 & pids+=("$!")
  done
done
for pid in "${pids[@]}"; do wait "$pid"; done
jq -e '.contexts["wp-x"].generation==4 and .contexts["wp-y"].generation==4' "$(wf 5)/recovery/generations.json" >/dev/null
[[ ! -e "$(wf 5)/recovery/.fence.lock" ]] || exit 1
ok 'parallel siblings'

# non-exclusive mkdir (uutils mkdir 0.8.0 on Ubuntu 25.10): a mkdir(1) that
# checks, waits and then creates must still admit one lock holder at a time.
mkdir -p "$tmp/racy-bin"
cat >"$tmp/racy-bin/mkdir" <<EOF
#!/usr/bin/env bash
last="\${!#}"
[[ "\$1" == -p ]] && exec $(command -v mkdir) "\$@"
[[ -e "\$last" ]] && exit 1
sleep 0.2
exec $(command -v mkdir) -p "\$last"
EOF
chmod +x "$tmp/racy-bin/mkdir"
pids=()
for n in 1 2 3; do
  for sibling in wp-r wp-s; do
    (cd "$repo" && PATH="$tmp/racy-bin:$PATH" bash "$fence" mint 47 "$sibling" --role issue-implementer) >/dev/null 2>&1 & pids+=("$!")
  done
done
for pid in "${pids[@]}"; do wait "$pid"; done
jq -e '.contexts["wp-r"].generation==3 and .contexts["wp-s"].generation==3' "$(wf 47)/recovery/generations.json" >/dev/null
[[ ! -e "$(wf 47)/recovery/.fence.lock" && ! -e "$(wf 47)/recovery/.fence.lock.claim" ]] || exit 1
ok 'non-exclusive mkdir'

# stale claim: a claim left by a killed caller is reaped once it is old enough.
mkdir -p "$(wf 48)/recovery"
printf '999999\n' >"$(wf 48)/recovery/.fence.lock.claim"
touch -d '2000-01-01T00:00:00Z' "$(wf 48)/recovery/.fence.lock.claim"
run "$fence" mint 48 wp-z --role issue-implementer; assert "$rc" 0
[[ ! -e "$(wf 48)/recovery/.fence.lock.claim" && ! -e "$(wf 48)/recovery/.fence.lock" ]] || exit 1
[[ -z "$(compgen -G "$(wf 48)/recovery/.fence.lock.claim.reap.*" || true)" ]] || exit 1
ok 'stale claim reaped'

# reap race: when the claim turns out fresh after the rename (another caller
# re-claimed after the old mtime was read), it is put back, not deleted.
(
  # shellcheck source=/dev/null
  source "$fence"
  dir="$tmp/reap-race/lock"; mkdir -p "$tmp/reap-race"
  printf 'fresh\n' >"$dir.claim"
  # fence_mtime runs in a command substitution, so the call count lives in a file.
  fence_mtime() { echo x >>"$tmp/reap-race/calls"; if (( $(wc -l <"$tmp/reap-race/calls") == 1 )); then echo 0; else date -u +%s; fi; }
  if fence_mkdir_excl "$dir" 30; then exit 1; fi
  [[ "$(cat "$dir.claim")" == fresh && ! -e "$dir" ]] || exit 1
  [[ -z "$(compgen -G "$dir.claim.reap.*" || true)" ]] || exit 1
)
ok 'fresh claim put back'

# old evidence readable: read-only commands log nothing and grant nothing
rejects_before="$(reject_count 3)"
cp "$(wf 3)/recovery/generations.json" "$tmp/generations-before"
run "$fence" evidence 3 role-impl --generation 1; assert "$rc" 0
assert "$out" "$(wf 3)/attempts/role-impl/g1"
assert "$(cat "$out/reports/single.md")" 'g1 overwrite'
run "$fence" rejects 3; assert "$rc" 0
run "$fence" current 3 role-impl; assert "$rc" 0
assert "$(reject_count 3)" "$rejects_before"
cmp -s "$(wf 3)/recovery/generations.json" "$tmp/generations-before"
run "$fence" publish 3 role-impl --token "role-impl:1:$(jq -r '.contexts["role-impl"].attemptId' "$(wf 3)/recovery/generations.json" | tr -d '\r' | sed 's/g2$/g1/')"
assert "$rc" 5
ok 'old evidence readable'

# verifier and fixer restart, in their own contexts
for pair in 'role-verify acceptance-verifier' 'role-fix implementation-fixer'; do
  ctx="${pair% *}" role="${pair#* }"
  begin 6 "$ctx" "$role"
  old="$(token 6 "$ctx")"
  stage_write 6 "$ctx" "reports/$ctx.md" old
  next 6 "$ctx" stalled
  new="$(token 6 "$ctx")"
  stage_write 6 "$ctx" "reports/$ctx.md" new
  run "$fence" publish 6 "$ctx" --token "$old"; assert "$rc" 5
  run "$fence" publish 6 "$ctx" --token "$new"; assert "$rc" 0
  assert "$(cat "$(wf 6)/reports/$ctx.md")" new
  case "$ctx" in role-verify) ok 'verifier restart' ;; role-fix) ok 'fixer restart' ;; esac
done

# single attempt path: one generation, one publish, no reject
begin 7 role-impl issue-implementer
only="$(token 7 role-impl)"
stage_write 7 role-impl reports/single.md single
run "$fence" check 7 role-impl --token "$only" --operation report; assert "$rc" 0
run "$fence" publish 7 role-impl --token "$only"; assert "$rc" 0
assert "$(cat "$(wf 7)/reports/single.md")" single
assert "$(reject_count 7)" 0
run "$chain" fence 7 role-impl --attempt 1; assert "$rc" 0; assert "$out" '{"fence":"current","attempt":1}'
ok 'single attempt path'

# no chain is unchanged
canonical="$(wf 8)/reports/x.md"
run "$fence" stage 8 role-none "$canonical"; assert "$rc" 0; assert "$out" "$canonical"
[[ ! -e "$(wf 8)" ]] || exit 1
run "$fence" publish 8 role-none --token role-none:1:x; assert "$rc" 0; json '.published==false'
[[ ! -e "$(wf 8)" ]] || exit 1
run "$fence" current 8 role-none; assert "$rc" 3; assert "$out" '{"error":"no_chain"}'
run "$fence" check 8 role-none --token role-none:1:x --operation o; assert "$rc" 3
run "$fence" evidence 8 role-none --generation 1; assert "$rc" 3
run "$fence" rejects 8; assert "$rc" 0; assert "$out" ''
ok 'no chain is unchanged'

# stage boundaries and seeds
begin 10 role-impl issue-implementer
mkdir -p "$(wf 10)/reports/sub"; printf 'seed\n' >"$(wf 10)/reports/sub/a.md"; printf 'plan\n' >"$(wf 10)/plan.md"
run "$fence" stage 10 role-impl "$repo/outside.md"; assert "$rc" 64
run "$fence" stage 10 role-impl "$(wf 10)/../issue-11/x.md"; assert "$rc" 64
run "$fence" stage 10 role-impl "$(wf 10)/recovery/generations.json"; assert "$rc" 64
run "$fence" stage 10 role-impl "$(wf 10)/attempts/x"; assert "$rc" 64
run "$fence" stage 10 role-impl "$(wf 10)/r.md" --seed "$repo/outside.md"; assert "$rc" 64
run "$fence" stage 10 role-impl "$(wf 10)/r.md" --bogus; assert "$rc" 64
run "$fence" stage 10 role-impl ".claude/worktrees/workflow/issue-10/reports/rel.md"; assert "$rc" 0
assert "$out" "$(wf 10)/attempts/role-impl/g1/reports/rel.md"
run "$fence" stage 10 role-impl "$(wf 10)/reports/n.md" --seed "$(wf 10)/reports" --seed "$(wf 10)/plan.md" --seed "$(wf 10)/missing.md"
assert "$rc" 0
dir1="$(wf 10)/attempts/role-impl/g1"
assert "$(cat "$dir1/reports/sub/a.md")" seed; assert "$(cat "$dir1/plan.md")" plan
printf 'edited\n' >"$dir1/plan.md"
run "$fence" stage 10 role-impl "$(wf 10)/plan.md" --seed "$(wf 10)/plan.md"; assert "$rc" 0
assert "$(cat "$dir1/plan.md")" edited
next 10 role-impl stalled
run "$fence" stage 10 role-impl "$(wf 10)/reports/m.md" --seed-previous; assert "$rc" 0
assert "$(cat "$(wf 10)/attempts/role-impl/g2/plan.md")" edited
export CLAUDE_ISSUE_ATTEMPT_FENCE="role-impl:1:late"
run "$fence" stage 10 role-impl "$(wf 10)/reports/late.md"; assert "$rc" 0
assert "$out" "$dir1/reports/late.md"
unset CLAUDE_ISSUE_ATTEMPT_FENCE
ok 'stage boundaries and seeds'

# linked worktree reaches the same files
git -C "$repo" worktree add -q "$tmp/linked" -b linked
run_in "$tmp/linked" bash "$fence" current 10 role-impl; assert "$rc" 0; json '.generation==2'
run_in "$tmp/linked/" bash "$fence" stage 10 role-impl "$(wf 10)/reports/w.md"; assert "$rc" 0
assert "$out" "$(wf 10)/attempts/role-impl/g2/reports/w.md"
ok 'linked worktree'

# lock: timeout writes nothing, a live holder is never broken, a dead one is
begin 12 role-impl issue-implementer
live="$(token 12 role-impl)"
lock="$(wf 12)/recovery/.fence.lock"
stage_write 12 role-impl reports/l.md locked
mkdir "$lock"; printf '%s\n' "$$" >"$lock/owner"
touch -d '2000-01-01' "$lock"
cp "$(wf 12)/recovery/generations.json" "$tmp/generations-before"
export CLAUDE_ISSUE_FENCE_LOCK_SECONDS=1
run "$fence" publish 12 role-impl --token "$live"; assert "$rc" 6; assert "$out" '{"error":"lock_timeout"}'
[[ ! -e "$(wf 12)/reports/l.md" && -d "$lock" ]] || exit 1
cmp -s "$(wf 12)/recovery/generations.json" "$tmp/generations-before"
run "$fence" mint 12 role-impl --role issue-implementer; assert "$rc" 6
run "$chain" next 12 role-impl --event stalled; assert "$rc" 6; assert "$out" '{"error":"lock_timeout"}'
assert "$(jq -r .generation "$(wf 12)/recovery/role-impl.json" | tr -d '\r')" 1
dead="$(bash -c 'echo $$')"
printf '%s\n' "$dead" >"$lock/owner"
touch -d '2000-01-01' "$lock"
run "$fence" publish 12 role-impl --token "$live"; assert "$rc" 0
assert "$(cat "$(wf 12)/reports/l.md")" locked
[[ ! -e "$lock" && ! -e "$lock.break" ]] || exit 1
ok 'lock timeout and stale break'
mkdir "$lock"
run "$fence" check 12 role-impl --token "$live" --operation young; assert "$rc" 0
rm -rf "${lock:?}"
for bad in 0 abc; do
  export CLAUDE_ISSUE_FENCE_LOCK_SECONDS="$bad"
  run "$fence" current 12 role-impl; assert "$rc" 4; assert "$out" '{"error":"invalid_configuration"}'
done
unset CLAUDE_ISSUE_FENCE_LOCK_SECONDS
printf 'broken' >"$(wf 12)/recovery/generations.json"
run "$fence" current 12 role-impl; assert "$rc" 4; assert "$out" '{"error":"invalid_generations"}'
run "$fence" mint 12 role-impl --role r; assert "$rc" 4
ok 'lock knob and broken state'

# usage
for args in '' 'bogus 1 c' 'mint 0 c --role r' 'mint 1 Bad --role r' 'mint 1 c' 'check 1 c --token bad --operation o' \
  'check 1 c --token other:1:x --operation o' 'publish 1 c --token bad' 'evidence 1 c --generation 0' 'rejects' 'stage 1 c'; do
  # shellcheck disable=SC2086
  run "$fence" $args; assert "$rc" 64
done
ok 'usage'

# fence_guard: no-op without the variable, otherwise check, silent when current
begin 13 role-merge implementation-merger
good="$(token 13 role-merge)"
next 13 role-merge stalled
newest="$(token 13 role-merge)"
guard_rc() { (cd "$repo" && . "$fence" && fence_guard 13 merge); }
unset CLAUDE_ISSUE_ATTEMPT_FENCE
rc=0; output="$(guard_rc)" || rc=$?; assert "$rc" 0; assert "$output" ''
before="$(reject_count 13)"
rc=0; output="$(CLAUDE_ISSUE_ATTEMPT_FENCE="$newest" guard_rc)" || rc=$?; assert "$rc" 0; assert "$output" ''
rc=0; output="$(CLAUDE_ISSUE_ATTEMPT_FENCE="$good" guard_rc)" || rc=$?; assert "$rc" 5
[[ "$output" == *STALE_ATTEMPT* ]] || exit 1
assert "$(reject_count 13)" "$((before + 1))"
ok 'fence_guard'

# stale merger: merge and finalize transition nothing
before_branches="$(git -C "$repo" for-each-ref --format='%(refname)' | tr -d '\r')"
export CLAUDE_ISSUE_ATTEMPT_FENCE="$good"
run "$packages" merge 13 master wp-a; assert "$rc" 5; json '.reason=="STALE_ATTEMPT" and .operation=="merge"'
run "$packages" finalize 13 issue/13-x; assert "$rc" 5; json '.reason=="STALE_ATTEMPT" and .operation=="finalize"'
unset CLAUDE_ISSUE_ATTEMPT_FENCE
assert "$(git -C "$repo" for-each-ref --format='%(refname)' | tr -d '\r')" "$before_branches"
[[ ! -e "$repo/.claude/worktrees/issue-13" ]] || exit 1
run "$packages" finalize 13 issue/13-x; assert "$rc" 2
export CLAUDE_ISSUE_ATTEMPT_FENCE="$newest"
run "$packages" finalize 13 issue/13-x; assert "$rc" 2
unset CLAUDE_ISSUE_ATTEMPT_FENCE
ok 'stale merger transitions nothing'

# stale close: no GitHub write, an unset variable closes as before
cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
case "$1 ${2:-}" in
  'issue view') printf 'OPEN\thttps://example.invalid/issues/13\n' ;;
  'pr list') printf '7\tMERGED\tdevelop\tissue/13-x\t2026-01-01T00:00:00Z\thttps://example.invalid/pull/7\n' ;;
  'issue close') ;;
  'api '*) [[ "$*" == *DELETE* ]] || exit 1 ;;
esac
GH
chmod +x "$tmp/bin/gh"
export GH_LOG="$tmp/gh.log" CLAUDE_ISSUE_REPO=o/r CLAUDE_ISSUE_BASE_BRANCH=develop CLAUDE_ISSUE_CLOSE_RETRY_SECONDS=0
: >"$GH_LOG"
close_run() { run_in "$repo" env PATH="$tmp/bin:$PATH" bash "$close" 13; }
export CLAUDE_ISSUE_ATTEMPT_FENCE="$good"
close_run; assert "$rc" 5; json '.reason=="STALE_ATTEMPT" and .operation=="close"'
if grep -qE 'issue close|DELETE' "$GH_LOG"; then echo 'stale close reached GitHub' >&2; exit 1; fi
export CLAUDE_ISSUE_ATTEMPT_FENCE="$newest"
close_run; assert "$rc" 0
grep -q 'issue close' "$GH_LOG"
unset CLAUDE_ISSUE_ATTEMPT_FENCE
: >"$GH_LOG"
close_run; assert "$rc" 0
grep -q 'issue close' "$GH_LOG"
unset GH_LOG CLAUDE_ISSUE_REPO CLAUDE_ISSUE_BASE_BRANCH CLAUDE_ISSUE_CLOSE_RETRY_SECONDS
ok 'stale close transitions nothing'

# Recovery state must be authorized under the same lock as its write.
begin 14 role-a issue-implementer
old="$(token 14 role-a)"
next 14 role-a stalled
current="$(token 14 role-a)"
role_state="$(wf 14)/recovery/role-a.json"
generations="$(wf 14)/recovery/generations.json"
rejects="$(wf 14)/recovery/fence-rejects.jsonl"
assert_stale_recovery() {
  local state="$1" operation="$2" before_state before_generations before_rejects
  shift 2
  before_state="$(sha1sum "$state" | cut -d' ' -f1)"
  before_generations="$(sha1sum "$generations" | cut -d' ' -f1)"
  before_rejects="$(reject_count 14)"
  run "$@"; assert "$rc" 5
  json '.error=="stale_attempt" and .reason=="STALE_ATTEMPT"'
  assert "$(sha1sum "$state" | cut -d' ' -f1)" "$before_state"
  assert "$(sha1sum "$generations" | cut -d' ' -f1)" "$before_generations"
  assert "$(reject_count 14)" "$((before_rejects + 1))"
  jq -e --arg op "$operation" '.operation==$op and .requested==1 and .current==2' < <(tail -n 1 "$rejects") >/dev/null
}
export CLAUDE_ISSUE_ATTEMPT_FENCE="$old"
assert_stale_recovery "$role_state" role-next "$chain" next 14 role-a --event transient
assert_stale_recovery "$role_state" role-next "$chain" next 14 role-a --event auto_deny --countdown 5
assert_stale_recovery "$role_state" role-begin "$chain" begin 14 role-a --role issue-implementer
export CLAUDE_ISSUE_ATTEMPT_FENCE="$current"
run "$chain" next 14 role-a --event dialog; assert "$rc" 0
unset CLAUDE_ISSUE_ATTEMPT_FENCE
run "$chain" next 14 role-a --event dialog; assert "$rc" 0

mkdir -p "$(wf 14)/plan"
jq -cn --arg body $'## Acceptance criteria\n- [ ] One' '{body:$body}' >"$(wf 14)/issue.json"
printf '%s\n' '| Criterion | Test |' '| AC-1 | check |' >"$(wf 14)/plan/acceptance-matrix.md"
verify="$plugin_root/scripts/verify-recovery.sh"
run "$verify" begin 14; assert "$rc" 0
verify_state="$(wf 14)/recovery/verify-loop.json"
export CLAUDE_ISSUE_ATTEMPT_FENCE="$old"
assert_stale_recovery "$verify_state" verify-next "$verify" next 14 --event no_verdict
assert_stale_recovery "$verify_state" verify-begin "$verify" begin 14
export CLAUDE_ISSUE_ATTEMPT_FENCE="$current"
run "$verify" next 14 --event no_verdict; assert "$rc" 0
run "$verify" begin 14; assert "$rc" 0
unset CLAUDE_ISSUE_ATTEMPT_FENCE
run "$verify" begin 14; assert "$rc" 0
run "$verify" next 14 --event no_verdict; assert "$rc" 0
ok 'recovery state rejects stale tokens and accepts current or absent tokens'

echo 'test-attempt-fence: ok'
