#!/usr/bin/env bash
# Shared verification evidence contract tests.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
runner="$plugin_root/scripts/verify-tasks.sh"
tmp="$(fixture_tmpdir claude-verify-shared-test)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/fx" "$tmp/state"
export VT_SHARED_STATE="$tmp/state"
failures=0
check() { local name="$1"; shift; if "$@"; then printf 'ok %s\n' "$name"; else printf 'FAIL: %s\n' "$name" >&2; failures=$((failures+1)); fi; }
invoke() { local output="$1"; shift; local rc=0; bash "$runner" "$@" >"$output" 2>&1 </dev/null || rc=$?; printf '%s' "$rc"; }
table() { local file="$1"; shift; { printf '| Id | Criterion | Kind | Command | Depends | Mutates |\n|---|---|---|---|---|---|\n'; printf '%s\n' "$@"; } > "$file"; }
row() { printf '| %s | %s | %s | %s | %s | %s |' "$1" "$2" "$3" "$4" "$5" "$6"; }
count() { if [[ -f $1 ]]; then wc -l < "$1" | tr -d ' '; else printf 0; fi; }
field() { awk -F'|' -v c="$2" 'NR == 3 { v=$c; gsub(/^ +| +$/, "", v); print v }' "$1"; }
reset_counter() { rm -f "$VT_SHARED_STATE/count"; }

cat > "$tmp/fx/count.sh" <<'EOF'
#!/usr/bin/env bash
printf 'run\n' >> "$VT_SHARED_STATE/count"
EOF
cat > "$tmp/fx/fail.sh" <<'EOF'
#!/usr/bin/env bash
printf 'run\n' >> "$VT_SHARED_STATE/count"
exit 5
EOF
cat > "$tmp/fx/serial.sh" <<'EOF'
#!/usr/bin/env bash
printf 'run\n' >> "$VT_SHARED_STATE/count"
EOF
sed -i '2i# issue-workflow: serial-only' "$tmp/fx/serial.sh"
command="bash $tmp/fx/count.sh"
table "$tmp/four.md" \
  "$(row AC-1 first test "$command" - no)" \
  "$(row AC-2 second test "$command" - no)" \
  "$(row AC-3 third test "$command" - no)" \
  "$(row AC-4 fourth test "$command" - no)"
export CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE=on
reset_counter
rc="$(invoke "$tmp/on.out" run --tasks "$tmp/four.md" --out-dir "$tmp/on" --jobs 2)"
check 'shared run passes' test "$rc" = 0
check 'shared command runs once' test "$(count "$VT_SHARED_STATE/count")" = 1
check 'shared summary' grep -qx 'verify-tasks: shared_evidence=on groups=1 members=3' "$tmp/on.out"
check 'shared aggregate' grep -qx 'TASKS: 4/0/0' "$tmp/on/aggregate.md"
check 'shared count' grep -qx 'SHARED: 3' "$tmp/on/aggregate.md"
fp="$(sed -n 's/^Fingerprint: //p' "$tmp/on/tasks/AC-1.md")"
check 'leader fingerprint' test -n "$fp"
check 'leader members' grep -qx 'Shared-Members: AC-2,AC-3,AC-4' "$tmp/on/tasks/AC-1.md"
for id in 1 2 3 4; do
  file="$tmp/on/tasks/AC-$id.md"
  check "AC-$id criterion" test "$(field "$file" 3)" = "$(case $id in 1) echo first;; 2) echo second;; 3) echo third;; 4) echo fourth;; esac)"
  check "AC-$id fingerprint" grep -qx "Fingerprint: $fp" "$file"
  if (( id > 1 )); then
    check "AC-$id shared leader" grep -qx 'Shared: AC-1' "$file"
    check "AC-$id leader log" test "$(field "$file" 10)" = "$tmp/on/logs/AC-1.log"
  fi
done

for mode in off unset; do
  if [[ $mode == unset ]]; then unset CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE; else export CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE=off; fi
  reset_counter
  rc="$(invoke "$tmp/$mode.out" run --tasks "$tmp/four.md" --out-dir "$tmp/$mode" --jobs 2)"
  check "$mode run passes" test "$rc" = 0
  check "$mode four executions" test "$(count "$VT_SHARED_STATE/count")" = 4
  check "$mode summary" grep -qx 'verify-tasks: shared_evidence=off' "$tmp/$mode.out"
  check "$mode no shared aggregate" test "$(grep -c '^SHARED:' "$tmp/$mode/aggregate.md" || true)" = 0
done
export CLAUDE_ISSUE_VERIFY_TASK_SHARED_EVIDENCE=on

# Ineligible rows are each unique commands or excluded by their task properties.
table "$tmp/excluded.md" \
  "$(row AC-1 mutable test "$command" - yes)" \
  "$(row AC-2 dependent test "$command" AC-1 no)" \
  "$(row AC-3 parent test "$command" - no)" \
  "$(row AC-4 child test "$command" AC-3 no)" \
  "$(row AC-5 agent subagent "$command" - no)" \
  "$(row AC-6 browser browser "$command" - no)" \
  "$(row SEL-1 selective test "$command" - no)" \
  "$(row ALWAYS-1 always test "$command" - no)" \
  "$(row AC-7 serial test "bash $tmp/fx/serial.sh" - no)" \
  "$(row AC-8 serial test "bash $tmp/fx/serial.sh" - no)" \
  "$(row AC-9 different test "$command one" - no)" \
  "$(row AC-10 different test "$command two" - no)"
rc="$(invoke "$tmp/excluded.out" run --tasks "$tmp/excluded.md" --out-dir "$tmp/excluded" --jobs 2)"
check 'excluded zero shared groups' grep -qx 'verify-tasks: shared_evidence=on groups=0 members=0' "$tmp/excluded.out"
check 'excluded no Shared metadata' test -z "$(grep -l '^Shared:' "$tmp/excluded/tasks/"*.md || true)"
table "$tmp/mutating-command.md" "$(row AC-1 first command 'git commit --help' - no)" "$(row AC-2 second command 'git commit --help' - no)"
rc="$(invoke "$tmp/mutating-command.out" classify --tasks "$tmp/mutating-command.md")"
check 'mutating command classifies serial' test "$(grep -c 'reason=mutating-command' "$tmp/mutating-command.out")" = 2

table "$tmp/fail.md" "$(row AC-1 first test "bash $tmp/fx/fail.sh" - no)" "$(row AC-2 second test "bash $tmp/fx/fail.sh" - no)"
reset_counter
rc="$(invoke "$tmp/fail.out" run --tasks "$tmp/fail.md" --out-dir "$tmp/fail" --jobs 2)"
check 'failed leader exit' test "$rc" = 1
check 'failed leader once' test "$(count "$VT_SHARED_STATE/count")" = 1
check 'failed member FAIL' test "$(field "$tmp/fail/tasks/AC-2.md" 8)" = FAIL
check 'failed aggregate' grep -qx 'TASKS: 0/2/0' "$tmp/fail/aggregate.md"

# Use a dedicated temporary repository so a mutating fixture cannot alter this worktree.
git -c safe.directory='*' clone -q --no-hardlinks "$(git -c safe.directory='*' rev-parse --show-toplevel)" "$tmp/repo"
table "$tmp/drift.md" "$(row AC-1 first test "bash $tmp/fx/drift.sh" - no)" "$(row AC-2 second test "bash $tmp/fx/drift.sh" - no)"
# The drift script writes an untracked file inside the temporary repository.
cat > "$tmp/fx/drift.sh" <<'EOF'
#!/usr/bin/env bash
printf 'drift\n' >> tracked.txt
EOF
rc=0; (cd "$tmp/repo" && bash "$runner" run --tasks "$tmp/drift.md" --out-dir "$tmp/drift" --jobs 2 >"$tmp/drift.out" 2>&1) || rc=$?
check 'fingerprint drift exit' test "$rc" = 7
check 'fingerprint drift member BLOCKED' test "$(field "$tmp/drift/tasks/AC-2.md" 8)" = BLOCKED
check 'fingerprint drift reason' grep -qx 'Reason: shared_fingerprint_drift' "$tmp/drift/tasks/AC-2.md"
check 'fingerprint drift aggregate' grep -qx 'TASKS: 1/0/1' "$tmp/drift/aggregate.md"

for tamper in fingerprint leader members; do
  mkdir -p "$tmp/tamper-$tamper/tasks"
  cp "$tmp/on/tasks/"*.md "$tmp/tamper-$tamper/tasks/"
  for file in "$tmp/tamper-$tamper/tasks/"*.md; do sed -i "s|$tmp/on/logs/|$tmp/tamper-$tamper/logs/|g" "$file"; done
  case "$tamper" in
    fingerprint) sed -i 's/^Fingerprint: .*/Fingerprint: changed/' "$tmp/tamper-$tamper/tasks/AC-2.md" ;;
    leader) rm "$tmp/tamper-$tamper/tasks/AC-1.md" ;;
    members) sed -i 's/^Shared-Members: .*/Shared-Members: AC-3,AC-4/' "$tmp/tamper-$tamper/tasks/AC-1.md" ;;
  esac
  rc="$(invoke "$tmp/tamper-$tamper.out" aggregate --tasks "$tmp/four.md" --out-dir "$tmp/tamper-$tamper")"
  check "$tamper aggregate blocks" test "$rc" = 7
  check "$tamper member BLOCKED" grep -q '^| AC-2 | BLOCKED |' "$tmp/tamper-$tamper/aggregate.md"
done

if (( failures )); then printf 'test-verify-tasks-shared: %s failure(s)\n' "$failures" >&2; exit 1; fi
printf 'test-verify-tasks-shared: all passed\n'
