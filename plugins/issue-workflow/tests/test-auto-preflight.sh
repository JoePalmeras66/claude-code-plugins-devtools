#!/usr/bin/env bash
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
tmp="$(fixture_tmpdir auto-preflight)"
trap 'rm -rf "$tmp"' EXIT
repo="$tmp/repo"; mkdir -p "$repo" "$tmp/bin" "$tmp/herdr" "$tmp/gh" "$tmp/profiles" "$tmp/codex-home"
git -C "$repo" init -q
printf '.claude/worktrees/\n' >"$repo/.gitignore"
git -C "$repo" config user.email test@example.invalid
git -C "$repo" config user.name Test
export HERDR_FAKE_DIR="$tmp/herdr" GH_FAKE_DIR="$tmp/gh"
export CLAUDE_ISSUE_HERDR_BIN="$plugin_root/tests/fakes/herdr"
export PATH="$tmp/bin:$PATH"
export CLAUDE_ISSUE_CLAUDE_BIN=claude CLAUDE_ISSUE_CODEX_BIN=codex
export CLAUDE_ISSUE_CLAUDE_CONFIG="$tmp/claude.json" CODEX_HOME="$tmp/codex-home"
export CLAUDE_ISSUE_REPO=owner/repo CLAUDE_ISSUE_BASE_BRANCH=main CLAUDE_ISSUE_CI_CHECK=ci
export CLAUDE_ISSUE_VERIFY_CMD=true CLAUDE_ISSUE_BUILD_PATTERN=build CLAUDE_ISSUE_SIGNAL_PATTERN=PASS
export CLAUDE_ISSUE_SOURCE_EXT=sh CLAUDE_ISSUE_SOURCE_ROOTS=src CLAUDE_ISSUE_IGNORE_DIRS=dist
export CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX='bash test.sh'
# Native-messaging host of the browser extension: a fixture file, never the host's registry.
printf '{}\n' >"$tmp/native-host.json"
export CLAUDE_ISSUE_CHROME_NATIVE_HOST_MANIFEST="$tmp/native-host.json"
cat >"$tmp/bin/codex" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$TEST_CALLS"
[[ "$*" == 'login status' ]] || exit 70
case "$(cat "$CODEX_STATE")" in
  chatgpt) echo 'Logged in using ChatGPT';;
  none) echo 'Not logged in' >&2; exit 1;;
  *) echo 'unrecognized credential state'; exit 1;;
esac
EOF
cat >"$tmp/bin/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$TEST_CALLS"
[[ "$*" == 'auth status --json' ]] || exit 70
cat "$CLAUDE_STATE"
EOF
cp "$plugin_root/tests/fakes/gh" "$tmp/bin/gh"
chmod +x "$tmp/bin/codex" "$tmp/bin/claude" "$tmp/bin/gh"
export TEST_CALLS="$tmp/calls" CODEX_STATE="$tmp/codex-state" CLAUDE_STATE="$tmp/claude-state"
printf 'chatgpt\n' >"$CODEX_STATE"
printf '{"loggedIn":true}\n' >"$CLAUDE_STATE"
profiles_root="$(cd "$plugin_root/../.." && pwd)/herdr-plugins/issue-workflow-profiles"
scenario() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$5"; }
herdr_scenario() {
  : >"$HERDR_FAKE_DIR/scenario"
  scenario '--version' 0 'herdr 0.9.1\n' '' "$HERDR_FAKE_DIR/scenario"
  scenario 'status --json' 0 '{"server":{"running":true}}\n' '' "$HERDR_FAKE_DIR/scenario"
  local list
  list="$(jq -cn --arg r "$profiles_root" --argjson e "${1:-true}" \
    '{plugins:[{plugin_id:"issue-workflow.profiles",plugin_root:$r,enabled:$e}]}')"
  scenario 'plugin list --json' 0 "$list\n" '' "$HERDR_FAKE_DIR/scenario"
  scenario 'plugin config-dir issue-workflow.profiles' 0 "$tmp/profiles\n" '' "$HERDR_FAKE_DIR/scenario"
}
gh_scenario() {
  : >"$GH_FAKE_DIR/scenario"
  scenario 'auth status' 0 '' '' "$GH_FAKE_DIR/scenario"
  scenario 'repo view owner/repo --json nameWithOwner,defaultBranchRef,viewerPermission' 0 \
    '{"nameWithOwner":"owner/repo","defaultBranchRef":{"name":"main"},"viewerPermission":"WRITE"}\n' '' "$GH_FAKE_DIR/scenario"
  scenario 'api repos/owner/repo/rules/branches/main' 0 '[]\n' '' "$GH_FAKE_DIR/scenario"
  scenario 'api repos/owner/repo/branches/main' 0 '{"protected":false}\n' '' "$GH_FAKE_DIR/scenario"
  scenario 'repo view owner/repo --json mergeCommitAllowed,squashMergeAllowed,rebaseMergeAllowed' 0 \
    '{"mergeCommitAllowed":false,"squashMergeAllowed":true,"rebaseMergeAllowed":false}\n' '' "$GH_FAKE_DIR/scenario"
}
profiles() {
  local role
  : >"$tmp/profiles/profiles.ini"
  for role in issue-planner work-package-planner issue-implementer implementation-merger acceptance-verifier implementation-fixer issue-close; do
    printf '[profile %s]\nkind = claude\nmodel = sonnet\nargs = --model ${model}\n\n' "$role" >>"$tmp/profiles/profiles.ini"
  done
}
set_profile() {
  # Replace one profile section without changing the other role fixtures.
  local role=$1 body=$2
  awk -v r="$role" 'BEGIN{drop=0} $0=="[profile " r "]" {drop=1;next} /^\[profile / {drop=0} !drop {print}' \
    "$tmp/profiles/profiles.ini" >"$tmp/profiles/next"
  mv "$tmp/profiles/next" "$tmp/profiles/profiles.ini"
  printf '[profile %s]\n%s\n\n' "$role" "$body" >>"$tmp/profiles/profiles.ini"
}
trust() {
  jq -cn --arg p "$repo" '{projects:{($p):{hasTrustDialogAccepted:true}}}' >"$CLAUDE_ISSUE_CLAUDE_CONFIG"
  printf '[projects."%s"]\ntrust_level = "trusted"\n' "$repo" >"$CODEX_HOME/config.toml"
}
snapshot() {
  git -C "$repo" status --porcelain --ignored || return
  git -C "$repo" worktree list --porcelain || return
  find "$repo" -type f -print | LC_ALL=C sort | while IFS= read -r f; do cksum "$f"; done
}
run_case() {
  local name=$1 stage=$2 expected_rc=$3 expected_code=$4 before after rc
  [[ -z ${PREFLIGHT_ONLY_CASE:-} || $name == "$PREFLIGHT_ONLY_CASE" ]] || return 0
  before="$(snapshot)" || { echo "$name snapshot before preflight failed" >&2; exit 1; }
  set +e
  output="$(cd "$repo" && bash "$plugin_root/scripts/auto-preflight.sh" $stage 2>"$tmp/err")"; rc=$?
  set -e
  after="$(snapshot)" || { echo "$name snapshot after preflight failed" >&2; exit 1; }
  [[ $before == "$after" ]] || { echo "$name changed repository" >&2; exit 1; }
  if [[ $stage == global && -e .claude/worktrees ]]; then echo "$name created worktrees" >&2; exit 1; fi
  [[ $rc == "$expected_rc" ]] || { echo "$name exit $rc expected $expected_rc: $output $(cat "$tmp/err")" >&2; exit 1; }
  [[ $(printf '%s\n' "$output" | wc -l) == 1 && $output != *$'\r'* ]] || { echo "$name JSON framing" >&2; exit 1; }
  printf '%s' "$output" | jq -e --arg code "$expected_code" \
    '.stage and .result and .checks and (if $code=="" then .result=="PASS" and .failureClass==null else .result=="AUTO_PRECONDITION_FAILED" and .failureClass=="AUTO_PRECONDITION_FAILED" and (.failed|index($code)!=null) end)' >/dev/null \
    || { echo "$name result: $output" >&2; exit 1; }
  if [[ $name == non_ui ]]; then
    printf '%s' "$output" | jq -e '.browser=="not_required" and ([.checks[].status]|all(.=="skip"))' >/dev/null \
      || { echo "$name did not skip browser checks" >&2; exit 1; }
  fi
  if [[ -n ${EXPECT_EXTENSION:-} ]]; then
    printf '%s' "$output" | jq -e --arg s "$EXPECT_EXTENSION" 'any(.checks[]; .id=="browser_extension" and .status==$s)' >/dev/null \
      || { echo "$name browser_extension not $EXPECT_EXTENSION: $output" >&2; exit 1; }
  fi
  ! grep -Eq '^login$|^auth login($| )|plugin (link|enable)' "$TEST_CALLS" "$HERDR_FAKE_DIR/calls.jsonl" 2>/dev/null \
    || { echo "$name invoked interactive action" >&2; exit 1; }
  echo "ok $name"
}
cd "$repo"
herdr_scenario; gh_scenario; profiles; trust
run_case green global 0 ''
set_profile issue-implementer $'kind = codex\nmodel = gpt-6-astra\ngates = hooks\nexhausted = quota\nfallback = rescue'
printf '[profile rescue]\nkind = claude\nmodel = sonnet\n' >>"$tmp/profiles/profiles.ini"
run_case fallback_green global 0 ''
set_profile rescue $'kind = codex\nmodel = gpt-6-astra'
run_case fallback_gates global 7 gates_unenforceable
set_profile rescue $'kind = codex\nmodel = gpt-6-astra\ngates = hooks'
run_case fallback_codex global 0 ''
printf 'none\n' >"$CODEX_STATE"; run_case codex_missing global 7 runtime_login_missing
printf 'garbage\n' >"$CODEX_STATE"; run_case codex_unverifiable global 7 runtime_login_unverifiable
printf 'chatgpt\n' >"$CODEX_STATE"
printf '{"loggedIn":false}\n' >"$CLAUDE_STATE"; run_case claude_missing global 7 runtime_login_missing
printf 'garbage\n' >"$CLAUDE_STATE"; run_case claude_unverifiable global 7 runtime_login_unverifiable
printf '{"loggedIn":true}\n' >"$CLAUDE_STATE"
mv "$CLAUDE_ISSUE_CLAUDE_CONFIG" "$tmp/trust-backup"; run_case trust_missing global 7 repository_untrusted
mv "$tmp/trust-backup" "$CLAUDE_ISSUE_CLAUDE_CONFIG"
# Codex's own key format: single quotes, backslashes, lowercase on drive-letter roots.
codex_root="$(git rev-parse --show-toplevel)"; codex_key="${codex_root//\//\\}"
[[ $codex_root =~ ^[A-Za-z]: ]] && codex_key="${codex_key,,}"
printf "[projects.'%s']\ntrust_level = \"trusted\"\n" "$codex_key" >"$CODEX_HOME/config.toml"
run_case codex_trust_native global 0 ''
printf '[projects."%s-other"]\ntrust_level = "trusted"\n' "$codex_root" >"$CODEX_HOME/config.toml"
run_case codex_trust_missing global 7 repository_untrusted
printf '[projects."%s"]\ntrust_level = "untrusted"\n' "$codex_root" >"$CODEX_HOME/config.toml"
run_case codex_trust_untrusted global 7 repository_untrusted
trust
printf '\n' >.gitignore; run_case gitignore_missing global 7 worktree_unignored
printf '.claude/worktrees/\n' >.gitignore
profiles
set_profile issue-planner $'kind = claude\nmodel = sonnet\nexhausted = quota'
run_case fallback_missing global 7 fallback_missing
set_profile issue-planner $'kind = claude\nmodel = sonnet\nfallback = absent'
run_case fallback_invalid global 7 profile_invalid
set_profile issue-planner $'kind = BAD\nmodel = sonnet'
run_case profile_invalid global 7 profile_invalid
set_profile issue-planner $'kind = claude\nmodel = sonnet'
sed -i '/\[profile issue-planner\]/,+2d' "$tmp/profiles/profiles.ini"
run_case profile_unknown global 7 profile_unknown
profiles; herdr_scenario false
run_case capability_missing global 7 profile_capability_missing
herdr_scenario
mkdir -p .claude/worktrees/workflow/issue-1
printf 'BROWSER_REQUIRED: no\n' >.claude/worktrees/workflow/issue-1/plan.md
set_profile acceptance-verifier $'kind = codex\nmodel = gpt-6-astra'
export CLAUDE_ISSUE_CHROME_NATIVE_HOST_MANIFEST="$tmp/absent-native-host.json"
: >"$HERDR_FAKE_DIR/calls.jsonl"
EXPECT_EXTENSION=skip run_case non_ui 'issue 1' 0 ''
# Not required: no profile resolve and no extension lookup at all (AC-10).
[[ ! -s $HERDR_FAKE_DIR/calls.jsonl ]] || { echo "non_ui called herdr" >&2; exit 1; }
export CLAUDE_ISSUE_CHROME_NATIVE_HOST_MANIFEST="$tmp/native-host.json"
printf 'BROWSER_REQUIRED: yes\n' >.claude/worktrees/workflow/issue-1/plan.md
EXPECT_EXTENSION=skip run_case ui_codex 'issue 1' 7 browser_verifier_unavailable
set_profile acceptance-verifier $'kind = claude\nmodel = sonnet'
EXPECT_EXTENSION=pass run_case ui_no_server 'issue 1' 7 dev_server_unconfigured
export CLAUDE_ISSUE_DEV_SERVER_CMD='npm run dev' CLAUDE_ISSUE_DEV_SERVER_URL=http://localhost:3000
EXPECT_EXTENSION=pass run_case ui_green 'issue 1' 0 ''
export CLAUDE_ISSUE_CHROME_NATIVE_HOST_MANIFEST="$tmp/absent-native-host.json"
EXPECT_EXTENSION=fail run_case ui_extension_missing 'issue 1' 7 chrome_extension_not_installed
export CLAUDE_ISSUE_CHROME_NATIVE_HOST_MANIFEST="$tmp/native-host.json"
printf 'BROWSER_REQUIRED: maybe\n' >.claude/worktrees/workflow/issue-1/plan.md
EXPECT_EXTENSION=pass run_case ui_malformed 'issue 1' 0 ''
printf 'auto-preflight tests passed\n'
