#!/usr/bin/env bash
# Integration test of scripts/select-issue-save.sh (ISSUE-081): the
# deterministic issue selection of develop-issue. A temporary git repository
# under mktemp -d is the working directory; a fake `gh` on the PATH logs every
# argv and answers from fixtures (applying --jq with the real jq), a fake
# `herdr` logs and fails. No network, no real GitHub. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-select-issue.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
save_sh="$plugin_root/scripts/select-issue-save.sh"
select_sh="$plugin_root/scripts/select-issue.sh"
[[ -x "$save_sh" ]] || { echo "$save_sh must exist and be executable" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

tmp="$(fixture_tmpdir claude-select-issue-test)"
trap 'rm -rf "$tmp" || true' EXIT
export GH_FAKE_DIR="$tmp/fake"
mkdir -p "$tmp/bin" "$GH_FAKE_DIR" "$tmp/repo"
export CLAUDE_ISSUE_REPO=owner/repo
body_marker="SECRET-BODY-TEXT-81"

# Fixtures: open issues 3,1,2 (unsorted), open 7, closed 8; 9 does not exist.
cat >"$GH_FAKE_DIR/list.json" <<JSON
[{"number":3,"title":"third","body":"$body_marker three","url":"u3","state":"OPEN","createdAt":"c","labels":[],"assignees":[]},
 {"number":1,"title":"oldest\r\nsecond line","body":"$body_marker one","url":"u1","state":"OPEN","createdAt":"c","labels":[],"assignees":[]},
 {"number":2,"title":"second","body":"$body_marker two","url":"u2","state":"OPEN","createdAt":"c","labels":[],"assignees":[]}]
JSON
cat >"$GH_FAKE_DIR/7.json" <<JSON
{"number":7,"title":"manual","body":"$body_marker seven","url":"u7","state":"OPEN","createdAt":"c","labels":[],"assignees":[]}
JSON
cat >"$GH_FAKE_DIR/8.json" <<JSON
{"number":8,"title":"closed","body":"$body_marker eight","url":"u8","state":"CLOSED","createdAt":"c","labels":[],"assignees":[]}
JSON

# The fake gh. $GH_FAKE_DIR/mode: ok | auth.
cat >"$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_FAKE_DIR/gh.log"
if [[ "$(cat "$GH_FAKE_DIR/mode" 2>/dev/null)" == auth ]]; then
  echo "To get started with GitHub CLI, please run:  gh auth login" >&2
  exit 4
fi
expr=.
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  [[ "${args[$i]}" == --jq ]] && expr="${args[$((i + 1))]}"
done
case "$1 $2" in
  "repo view") echo "owner/repo" ;;
  "issue list") jq -c "$expr" "$GH_FAKE_DIR/list.json" ;;
  "issue view")
    if [[ -f "$GH_FAKE_DIR/$3.json" ]]; then
      jq -c "$expr" "$GH_FAKE_DIR/$3.json"
    else
      echo "GraphQL: Could not resolve to an Issue with the number of $3. (repository.issue)" >&2
      exit 1
    fi
    ;;
  *) echo "unexpected gh invocation: $*" >&2; exit 99 ;;
esac
FAKE
cat >"$tmp/bin/herdr" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_FAKE_DIR/herdr.log"
exit 1
FAKE
chmod +x "$tmp/bin/gh" "$tmp/bin/herdr"
export PATH="$tmp/bin:$PATH"

git -C "$tmp/repo" init -q
git -C "$tmp/repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
printf '%s\n' '.claude/' >"$tmp/repo/.gitignore"
git -C "$tmp/repo" add .gitignore
git -C "$tmp/repo" -c user.name=t -c user.email=t@t commit -q -m ignore
wf="$(git -C "$tmp/repo" rev-parse --show-toplevel | tr -d '\r')/.claude/worktrees/workflow"

fail() { echo "FAIL: $*" >&2; exit 1; }
out="" rc=0
run_save() {
  rc=0
  out="$(cd "$tmp/repo" && bash "$save_sh" "$@" 2>"$tmp/stderr")" || rc=$?
  out="${out//$'\r'/}"
}
has_line() { grep -Fxq -- "$1" <<<"$out" || fail "missing line '$1' in: $out"; }
check_no_temp() {
  local left
  left="$(find "$wf/select" -maxdepth 1 -name 'issue.*.json' 2>/dev/null | head -n 1)"
  [[ -z "$left" ]] || fail "leftover temp file $left"
}
check_no_body() { [[ "$out" != *"$body_marker"* ]] || fail "stdout leaks the issue body"; }
check_report() {
  local file
  file="$(tr -d '\r' <"$wf/select/select.md")"
  [[ "$file" == "$out" ]] || fail "select.md differs from stdout: $file"
}

# (a) next with unsorted open issues 3,1,2 -> 1, byte-identical save.
run_save next
[[ $rc -eq 0 ]] || fail "(a) exit $rc: $out $(cat "$tmp/stderr")"
has_line "ISSUE_SELECTION: READY"
has_line "ISSUE_NUMBER: 1"
has_line "ISSUE_JSON: $wf/issue-1/issue.json"
has_line "TITLE: oldest"
[[ -f "$wf/issue-1/issue.json" ]] || fail "(a) issue-1/issue.json missing"
(cd "$tmp/repo" && bash "$select_sh" next >"$tmp/direct-next.json")
cmp -s "$tmp/direct-next.json" "$wf/issue-1/issue.json" || fail "(a) saved issue.json is not byte-identical"
check_report; check_no_temp; check_no_body

# (b) explicit open 7.
run_save 7
[[ $rc -eq 0 ]] || fail "(b) exit $rc: $out"
has_line "ISSUE_NUMBER: 7"
has_line "TITLE: manual"
(cd "$tmp/repo" && bash "$select_sh" 7 >"$tmp/direct-7.json")
cmp -s "$tmp/direct-7.json" "$wf/issue-7/issue.json" || fail "(b) saved issue.json is not byte-identical"
check_report; check_no_temp; check_no_body

# (c) closed 8 -> select-issue.sh exit 4 -> BLOCKED.
run_save 8
[[ $rc -eq 7 ]] || fail "(c) expected exit 7, got $rc"
has_line "ISSUE_SELECTION: BLOCKED"
grep -q '^BLOCKER: select-issue.sh exit 4: ' <<<"$out" || fail "(c) BLOCKER must name exit 4: $out"
[[ ! -e "$wf/issue-8" ]] || fail "(c) issue-8/ must not exist"
check_report; check_no_temp; check_no_body

# (d) nonexistent 9 -> gh failure -> BLOCKED.
run_save 9
[[ $rc -eq 7 ]] || fail "(d) expected exit 7, got $rc"
has_line "ISSUE_SELECTION: BLOCKED"
grep -q '^BLOCKER: select-issue.sh exit 1: .*Could not resolve to an Issue' <<<"$out" || fail "(d) BLOCKER: $out"
[[ ! -e "$wf/issue-9" ]] || fail "(d) issue-9/ must not exist"
check_report; check_no_temp

# (e) auth failure for every gh call.
echo auth >"$GH_FAKE_DIR/mode"
rm -rf "$wf/issue-1"
run_save next
[[ $rc -eq 7 ]] || fail "(e) expected exit 7, got $rc"
has_line "ISSUE_SELECTION: BLOCKED"
grep -q '^BLOCKER: select-issue.sh exit 4: .*gh auth login' <<<"$out" || fail "(e) BLOCKER must carry the auth message: $out"
[[ ! -e "$wf/issue-1" ]] || fail "(e) issue-1/ must not exist"
check_report; check_no_temp
rm -f "$GH_FAKE_DIR/mode"

# (f) invalid selectors -> 64, no select.md written.
for bad in invalid 0; do
  rm -f "$wf/select/select.md"
  run_save "$bad"
  [[ $rc -eq 64 ]] || fail "(f) '$bad' expected exit 64, got $rc"
  [[ ! -e "$wf/select/select.md" ]] || fail "(f) '$bad' must not write select.md"
  [[ -z "$out" ]] || fail "(f) '$bad' must print nothing on stdout"
done
run_save
[[ $rc -eq 64 ]] || fail "(f) missing selector expected exit 64, got $rc"

# (g) no leftover temp files at all.
check_no_temp
left="$(find "$wf/select" -maxdepth 1 -name 'select*.*' ! -name select.md 2>/dev/null | head -n 1)"
[[ -z "$left" ]] || fail "(g) leftover temp file $left"

# (h) read-only gh calls, no herdr, no tracked change.
while IFS= read -r call; do
  case "$call" in
    "repo view"*|"issue list"*|"issue view"*) ;;
    *) fail "(h) unexpected gh call: $call" ;;
  esac
done <"$GH_FAKE_DIR/gh.log"
grep -Eq '(^| )(edit|close|comment|label|assign|create|delete|reopen)( |$)' "$GH_FAKE_DIR/gh.log" && fail "(h) mutating gh call"
[[ ! -s "$GH_FAKE_DIR/herdr.log" ]] || fail "(h) herdr must not be called"
[[ -z "$(git -C "$tmp/repo" status --porcelain)" ]] || fail "(h) tracked change in the repository"

# select-issue.sh itself stays the read-only selector this wrapper relies on.
grep -Fq "sort_by(.number) | .[0]" "$select_sh" || fail "select-issue.sh changed its next selection"

echo "test-select-issue: all checks passed"
