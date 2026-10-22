#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
script="$plugin_root/scripts/neutrality-matrix.sh"
matrix="$plugin_root/audit/neutrality-matrix.json"
markdown="$plugin_root/audit/neutrality-matrix.md"
command -v jq >/dev/null || { echo 'jq is required' >&2; exit 2; }
tmp="$(fixture_tmpdir neutrality-matrix)"
trap 'rm -rf -- "$tmp"' EXIT

fail() { echo "not ok - $*" >&2; exit 1; }
pass() { echo "ok - $*"; }
bash "$script" check "$matrix" > "$tmp/check.out" || fail 'committed matrix check'
grep -q 'neutrality-matrix: OK' "$tmp/check.out" || fail 'check success line'
pass 'committed matrix check'
bash "$script" render "$matrix" > "$tmp/render.md"
cmp -s "$markdown" "$tmp/render.md" || fail 'rendered Markdown differs'
pass 'render sync'
jq -e '.categories == ["STACK_NEUTRAL","STACK_SPECIFIC_EXAMPLE_ONLY","INTERNAL_IMPLEMENTATION_ONLY","OPEN_CORE_COUPLING","HISTORICAL_CORE_COUPLING","NEEDS_MULTI_STACK_PROOF"] and (["python","java","rust","js-ts"] - .referenceStacks == [])' "$matrix" >/dev/null || fail 'enum and reference stacks'
jq -e '[.issues[] | select(any(.categories[]; endswith("_CORE_COUPLING"))) | select(.targetIssue == null)] | length == 0' "$matrix" >/dev/null || fail 'coupling target'
jq -e '.snapshot.open > 0 and .snapshot.closed > 0' "$matrix" >/dev/null || fail 'both states present'
for state in OPEN CLOSED; do
  expected="$(jq -r ".snapshot.$(tr '[:upper:]' '[:lower:]' <<<"$state")" "$matrix")"
  heading="$(tr '[:upper:]' '[:lower:]' <<<"$state")"
  heading="${heading^}"
  actual="$(awk -v h="## $heading issues" '$0==h { in_table=1; next } /^## / { in_table=0 } in_table && /^\| #[0-9]+ \|/ { n++ } END { print n+0 }' "$markdown")"
  [[ "$expected" == "$actual" ]] || fail "$state table count"
done
pass 'enum, targets, and state tables'

negative() {
  local label="$1" filter="$2" rule="$3" rc=0
  jq "$filter" "$matrix" > "$tmp/bad.json"
  bash "$script" check "$tmp/bad.json" > "$tmp/bad.out" 2>&1 || rc=$?
  [[ $rc == 1 ]] || fail "$label exit $rc"
  grep -Fq "neutrality-matrix: $rule:" "$tmp/bad.out" || fail "$label rule $rule"
}
negative 'unknown category' '.issues[0].categories=["UNKNOWN"]' unknown_category
negative 'unknown stack' '.issues[0].stacks=["UNKNOWN"]' unknown_stack
negative 'coupling without target' '(.issues[]|select(.issue==116)|.targetIssue)=null' follow_up
negative 'target not open' '(.issues[]|select(.issue==116)|.targetIssue)=117' target_open
negative 'internal Bash coupling' '(.issues[]|select(.issue==116)|.stacks)=["shell-internal"]' shell_internal_only
negative 'snapshot mismatch' '.snapshot.total += 1' snapshot
negative 'duplicate issue' '.issues[1].issue=.issues[0].issue' duplicate_issue
negative 'missing reference stack' '.referenceStacks -= ["rust"]' referenceStacks
negative 'open coupling on closed row' '(.issues[]|select(.issue==117)|.categories)=["OPEN_CORE_COUPLING"]' coupling_state
pass 'negative check rules'

mkdir -p "$tmp/bin"
export GH_FAKE_DIR="$tmp/fake"
mkdir -p "$GH_FAKE_DIR"
cat > "$tmp/bin/gh" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$GH_FAKE_DIR/calls"
case "$1 $2" in
  'repo view') printf 'owner/repo\n' ;;
  'issue list') cat "$GH_FAKE_DIR/list.json" ;;
  *) exit 99 ;;
esac
FAKE
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"
unset CLAUDE_ISSUE_REPO
cat > "$GH_FAKE_DIR/list.json" <<'JSON'
[{"number":1,"state":"OPEN","title":"pytest task","body":"run pytest"},{"number":2,"state":"CLOSED","title":"cargo task","body":"run cargo"}]
JSON
open_sha="$(printf 'pytest task\nrun pytest' | sha256sum | cut -d' ' -f1)"
closed_sha="$(printf 'cargo task\nrun cargo' | sha256sum | cut -d' ' -f1)"
jq -n --arg open "$open_sha" --arg closed "$closed_sha" '{issues:[{issue:1,state:"OPEN",contentSha:$open},{issue:2,state:"CLOSED",contentSha:$closed}]}' > "$tmp/remote-matrix.json"
remote() { bash "$script" remote-check "$tmp/remote-matrix.json" > "$tmp/remote.out" 2>&1; }
remote || fail 'equal remote set'
grep -q 'REMOTE OK 2 issues' "$tmp/remote.out" || fail 'remote success line'
jq '.[1:]' "$GH_FAKE_DIR/list.json" > "$tmp/list-next.json"
cp "$tmp/list-next.json" "$GH_FAKE_DIR/list.json"
if remote; then fail 'missing issue accepted'; fi
grep -q 'MISSING 1' "$tmp/remote.out" || fail 'missing issue diagnostic'
jq '. + [{number:3,state:"OPEN",title:"new",body:"new"}]' "$GH_FAKE_DIR/list.json" > "$tmp/list-next.json"
cp "$tmp/list-next.json" "$GH_FAKE_DIR/list.json"
if remote; then fail 'extra issue accepted'; fi
grep -q 'EXTRA 3' "$tmp/remote.out" || fail 'extra issue diagnostic'
cat > "$GH_FAKE_DIR/list.json" <<'JSON'
[{"number":1,"state":"OPEN","title":"pytest task","body":"run pytest"},{"number":2,"state":"CLOSED","title":"cargo task","body":"changed cargo"}]
JSON
if remote; then fail 'closed mutation accepted'; fi
grep -q 'CLOSED_MUTATED 2' "$tmp/remote.out" || fail 'closed mutation diagnostic'
cat > "$GH_FAKE_DIR/list.json" <<'JSON'
[{"number":1,"state":"CLOSED","title":"pytest task","body":"edited pytest"},{"number":2,"state":"CLOSED","title":"cargo task","body":"run cargo"}]
JSON
remote || fail 'open edit and state drift should be informational'
grep -q 'STATE_DRIFT 1 OPEN->CLOSED' "$tmp/remote.out" || fail 'state drift diagnostic'
grep -q 'OPEN_EDITED 1' "$tmp/remote.out" || fail 'open edit diagnostic'
cat > "$GH_FAKE_DIR/list.json" <<'JSON'
[{"number":1,"state":"OPEN","title":"pytest task","body":"run pytest"},{"number":2,"state":"CLOSED","title":"cargo task","body":"run cargo"}]
JSON
bash "$script" scan > "$tmp/scan.json"
jq -e '.[0].hits|index("python")!=null' "$tmp/scan.json" >/dev/null || fail 'pytest scan hit'
jq -e '.[1].hits|index("rust")!=null' "$tmp/scan.json" >/dev/null || fail 'cargo scan hit'
if grep -Ev '^(repo view|issue list) ' "$GH_FAKE_DIR/calls"; then fail 'unexpected gh call'; fi
if grep -Eq 'gh issue (edit|close|reopen|comment|delete|transfer|lock)|gh api .* (-X|--method)' "$script"; then fail 'mutating gh call in source'; fi
pass 'fake gh scan, remote comparison, and read-only calls'
