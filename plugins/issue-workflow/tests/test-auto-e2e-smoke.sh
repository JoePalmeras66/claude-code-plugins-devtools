#!/usr/bin/env bash
# Disposable AUTO completion smoke. The default fixture uses real git and a
# scenario gh; the opt-in fixture uses a private GitHub repository.
# issue-workflow: serial-only
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
. "$plugin_root/tests/lib/interaction-sink.sh"
. "$plugin_root/tests/lib/auto-e2e.sh"

command -v jq >/dev/null || { echo 'missing jq' >&2; exit 1; }
fixture_dirs=()
live_repos=()
real_gh="$(command -v gh || true)"
original_path="$PATH"
die() { printf 'smoke: %s\n' "$*" >&2; exit 1; }
cleanup() {
  local status=$? repo dir
  trap - EXIT
  if [[ -n $real_gh ]]; then
    for repo in "${live_repos[@]}"; do
      if ! "$real_gh" repo delete "$repo" --yes >&2; then
        printf 'smoke: could not delete live repository %s\n' "$repo" >&2
        status=1
      fi
    done
  fi
  for dir in "${fixture_dirs[@]}"; do
    # fixture_tmpdir supplies absolute, owned directories under the temp root.
    [[ -d $dir && $dir == */auto-e2e-smoke.* ]] && rm -rf -- "$dir"
  done
  exit "$status"
}
trap cleanup EXIT

# Keep the harness's scenario responses and call log. Its merge response is
# backed by a real push and a merge commit in the disposable bare origin.
install_local_merge() {
  mv "$E2E_TMP/bin/gh" "$E2E_TMP/bin/gh-scenario"
  cat >"$E2E_TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} == pr && ${2:-} == merge ]]; then
  git -C "$E2E_REPO" push -q origin issue/105-demo
  git clone -q -b main "$E2E_TMP/origin.git" "$E2E_TMP/merge"
  git -C "$E2E_TMP/merge" config user.name Fixture
  git -C "$E2E_TMP/merge" config user.email fixture@example.invalid
  git -C "$E2E_TMP/merge" merge -q --no-ff --no-edit origin/issue/105-demo
  git -C "$E2E_TMP/merge" push -q origin main
fi
exec "$E2E_TMP/bin/gh-scenario" "$@"
GH
  chmod +x "$E2E_TMP/bin/gh"
}

local_case() {
  local label="$1" scenario="$2" first second base state result
  e2e_repo auto-e2e-smoke || die 'could not create local fixture'
  fixture_dirs+=("$E2E_TMP")
  e2e_fake_gh || die 'could not install fake gh'
  e2e_fake_sleep || die 'could not install fake sleep'
  install_local_merge
  sink_init "$E2E_TMP/interactions"
  first="$E2E_HEAD"
  result="$(e2e_drive_completion "$scenario")" || die "$label: completion driver failed"
  [[ $result == SUCCESS ]] || die "$label: $result"
  sink_assert "$label" 0 || die "$label: questions were asked"
  second="$(git -C "$E2E_TMP/origin.git" rev-parse refs/heads/issue/105-demo)"
  base="$(git -C "$E2E_TMP/origin.git" rev-parse refs/heads/main)"
  git -C "$E2E_TMP/origin.git" merge-base --is-ancestor "$second" "$base" || die "$label: origin main lacks the issue head"
  [[ $(git -C "$E2E_TMP/origin.git" rev-list --parents -n 1 "$base" | wc -w) -eq 3 ]] || die "$label: origin main is not a merge commit"
  [[ -f $E2E_GH_DIR/merged && -f $E2E_GH_DIR/closed ]] || die "$label: PR or issue was not closed"
  grep -q '^pr merge ' "$E2E_GH_DIR/calls" || die "$label: no merge call"
  grep -q '^issue close ' "$E2E_GH_DIR/calls" || die "$label: no close call"
  state="$(cd "$E2E_REPO" && bash "$plugin_root/scripts/ci-recovery.sh" show 105)"
  jq -e --arg head "$second" '.expect == "terminal" and .head == $head' <<<"$state" >/dev/null || die "$label: recovery did not finish on merged head"
  if [[ $scenario == 16 ]]; then
    [[ $first != "$second" ]] || die 'repair did not create a new head'
    [[ $(git -C "$E2E_TMP/origin.git" rev-parse refs/heads/issue/105-demo) == "$second" ]] || die 'repair head was not pushed'
    jq -e --arg head "$second" '.fixes == 1 and .greenHead == $head and
      ([.events[].event] | index("ci_failure") != null and index("ci_success") != null)' <<<"$state" >/dev/null || die 'repair state did not record failure and green fix'
    echo 'ok - ci self-repair'
  else
    [[ $first == "$second" ]] || die 'happy path unexpectedly changed head'
    echo 'ok - happy path merged and closed'
  fi
}

local_case happy 1
local_case repair 16

if [[ ${CLAUDE_ISSUE_AUTO_E2E_LIVE:-0} != 1 ]] || [[ -z $real_gh ]] || ! "$real_gh" auth status >/dev/null 2>&1; then
  echo 'skip: live'
  exit 0
fi
export PATH="$original_path"
unset CLAUDE_ISSUE_CI_CLOCK

# A live run uses a freshly created private repository. All its actions are
# scoped by --repo, and the EXIT trap deletes it even when a check fails.
live_case() {
  local name full owner issue pr first second out rc round branch
  name="auto-e2e-smoke-$(date +%s)-$$-$RANDOM"
  owner="$("$real_gh" api user --jq .login)"
  [[ -n $owner ]] || die 'could not identify GitHub owner'
  full="$owner/$name"
  "$real_gh" repo create "$name" --private --confirm >/dev/null
  live_repos+=("$full")
  e2e_repo auto-e2e-smoke || die 'could not create live fixture'
  fixture_dirs+=("$E2E_TMP")
  sink_init "$E2E_TMP/interactions"
  cat >"$E2E_TMP/askpass" <<'ASKPASS'
#!/usr/bin/env bash
case "$1" in
  *Username*) printf '%s\n' x-access-token ;;
  *) "$AUTO_E2E_REAL_GH" auth token ;;
esac
ASKPASS
  chmod +x "$E2E_TMP/askpass"
  export AUTO_E2E_REAL_GH="$real_gh" GIT_ASKPASS="$E2E_TMP/askpass" GIT_TERMINAL_PROMPT=0
  mkdir -p "$E2E_TMP/seed/.github/workflows"
  cat >"$E2E_TMP/seed/.github/workflows/smoke.yml" <<'YAML'
name: smoke
on: [push, pull_request]
jobs:
  smoke:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: grep -q fixed issue.txt
YAML
  git -C "$E2E_TMP/seed" add .github/workflows/smoke.yml
  git -C "$E2E_TMP/seed" commit -qm 'Add smoke check'
  git -C "$E2E_TMP/seed" push -q origin main
  git -C "$E2E_REPO" fetch -q origin main
  git -C "$E2E_REPO" merge -q --no-edit origin/main
  git -C "$E2E_TMP/seed" remote set-url origin "https://github.com/$full.git"
  git -C "$E2E_REPO" remote set-url origin "https://github.com/$full.git"
  git -C "$E2E_TMP/seed" push -q origin main
  issue="$("$real_gh" issue create --repo "$full" --title 'Smoke fixture' --body 'Disposable AUTO smoke' | sed -n 's@.*/@@p')"
  [[ $issue =~ ^[0-9]+$ ]] || die 'could not create live issue'
  branch="issue/$issue-smoke"
  git -C "$E2E_REPO" branch -m "$branch"
  git -C "$E2E_REPO" push -q origin "$branch"
  "$real_gh" api -X PATCH "repos/$full" -F allow_merge_commit=true -F allow_squash_merge=false -F allow_rebase_merge=false >/dev/null
  pr="$("$real_gh" pr create --repo "$full" --base main --head "$branch" --title 'Smoke fixture' --body 'Disposable AUTO smoke' | sed -n 's@.*/@@p')"
  [[ $pr =~ ^[0-9]+$ ]] || die 'could not create live PR'
  export CLAUDE_ISSUE_REPO="$full" CLAUDE_ISSUE_BASE_BRANCH=main CLAUDE_ISSUE_CI_CHECK=smoke
  export CLAUDE_ISSUE_CI_POLL_SECONDS=5 CLAUDE_ISSUE_CI_TIMEOUT_SECONDS=300
  first="$(git -C "$E2E_REPO" rev-parse HEAD)"
  (cd "$E2E_REPO" && bash "$plugin_root/scripts/ci-recovery.sh" begin "$issue" "$pr" "$first") >/dev/null
  for ((round=1; round<=20; round++)); do
    out="$(cd "$E2E_REPO" && bash "$plugin_root/scripts/atomic-pr.sh" wait-ci "$issue" "$pr" "$first")" && rc=0 || rc=$?
    [[ $rc == 7 && $(jq -r '.result // empty' <<<"$out") == failure ]] && break
    [[ $rc == 7 && $(jq -r '.result // empty' <<<"$out") == timeout ]] || die "live first check: $out"
  done
  (( round <= 20 )) || die 'live first check did not fail'
  out="$(cd "$E2E_REPO" && bash "$plugin_root/scripts/ci-recovery.sh" next "$issue" --event ci_failure --head "$first")"
  [[ $(jq -r '.action' <<<"$out") == fix ]] || die 'live recovery did not request a fix'
  printf 'fixed\n' >>"$E2E_REPO/issue.txt"
  git -C "$E2E_REPO" add issue.txt
  git -C "$E2E_REPO" commit -qm fix
  second="$(git -C "$E2E_REPO" rev-parse HEAD)"
  (cd "$E2E_REPO" && bash "$plugin_root/scripts/ci-recovery.sh" next "$issue" --event fix_ready) >/dev/null
  (cd "$E2E_REPO" && bash "$plugin_root/scripts/ci-recovery.sh" next "$issue" --event verified) >/dev/null
  git -C "$E2E_REPO" push -q origin "$branch"
  (cd "$E2E_REPO" && bash "$plugin_root/scripts/ci-recovery.sh" next "$issue" --event pushed --head "$second") >/dev/null
  for ((round=1; round<=20; round++)); do
    out="$(cd "$E2E_REPO" && bash "$plugin_root/scripts/atomic-pr.sh" wait-ci "$issue" "$pr" "$second")" && rc=0 || rc=$?
    [[ $rc == 0 && $(jq -r '.result // empty' <<<"$out") == success ]] && break
    [[ $rc == 7 && $(jq -r '.result // empty' <<<"$out") == timeout ]] || die "live repaired check: $out"
  done
  (( round <= 20 )) || die 'live repaired check did not pass'
  (cd "$E2E_REPO" && bash "$plugin_root/scripts/ci-recovery.sh" next "$issue" --event ci_success --head "$second") >/dev/null
  out="$(cd "$E2E_REPO" && bash "$plugin_root/scripts/atomic-pr.sh" gate "$issue" "$pr")" || die "live gate: $out"
  (cd "$E2E_REPO" && bash "$plugin_root/scripts/ci-recovery.sh" next "$issue" --event gate_pass --head "$second") >/dev/null
  out="$(cd "$E2E_REPO" && bash "$plugin_root/scripts/atomic-pr.sh" merge "$issue" "$pr")" || die "live merge: $out"
  jq -e '.merged == true' <<<"$out" >/dev/null || die 'live PR was not merged'
  (cd "$E2E_REPO" && bash "$plugin_root/scripts/ci-recovery.sh" next "$issue" --event merged --head "$second") >/dev/null
  (cd "$E2E_REPO" && bash "$plugin_root/scripts/close-issue.sh" "$issue" "$pr") >/dev/null
  [[ $("$real_gh" issue view "$issue" --repo "$full" --json state --jq .state) == CLOSED ]] || die 'live issue was not closed'
  sink_assert live-repair 0 || die 'live repair asked questions'
  echo 'ok - live ci self-repair merged and closed'

  # A second issue starts green and follows the ordinary AUTO completion path.
  issue="$("$real_gh" issue create --repo "$full" --title 'Happy fixture' --body 'Disposable AUTO smoke' | sed -n 's@.*/@@p')"
  [[ $issue =~ ^[0-9]+$ ]] || die 'could not create live happy issue'
  branch="issue/$issue-happy"
  git -C "$E2E_REPO" switch -qc "$branch" main
  printf 'happy\n' >>"$E2E_REPO/issue.txt"
  git -C "$E2E_REPO" add issue.txt
  git -C "$E2E_REPO" commit -qm 'Happy fixture'
  git -C "$E2E_REPO" push -q origin "$branch"
  pr="$("$real_gh" pr create --repo "$full" --base main --head "$branch" --title 'Happy fixture' --body 'Disposable AUTO smoke' | sed -n 's@.*/@@p')"
  [[ $pr =~ ^[0-9]+$ ]] || die 'could not create live happy PR'
  first="$(git -C "$E2E_REPO" rev-parse HEAD)"
  (cd "$E2E_REPO" && bash "$plugin_root/scripts/ci-recovery.sh" begin "$issue" "$pr" "$first") >/dev/null
  out="$(cd "$E2E_REPO" && bash "$plugin_root/scripts/atomic-pr.sh" wait-ci "$issue" "$pr" "$first")" || die "live happy check: $out"
  jq -e '.result == "success"' <<<"$out" >/dev/null || die 'live happy check did not pass'
  (cd "$E2E_REPO" && bash "$plugin_root/scripts/ci-recovery.sh" next "$issue" --event ci_success --head "$first") >/dev/null
  out="$(cd "$E2E_REPO" && bash "$plugin_root/scripts/atomic-pr.sh" gate "$issue" "$pr")" || die "live happy gate: $out"
  (cd "$E2E_REPO" && bash "$plugin_root/scripts/ci-recovery.sh" next "$issue" --event gate_pass --head "$first") >/dev/null
  out="$(cd "$E2E_REPO" && bash "$plugin_root/scripts/atomic-pr.sh" merge "$issue" "$pr")" || die "live happy merge: $out"
  jq -e '.merged == true' <<<"$out" >/dev/null || die 'live happy PR was not merged'
  (cd "$E2E_REPO" && bash "$plugin_root/scripts/ci-recovery.sh" next "$issue" --event merged --head "$first") >/dev/null
  (cd "$E2E_REPO" && bash "$plugin_root/scripts/close-issue.sh" "$issue" "$pr") >/dev/null
  [[ $("$real_gh" issue view "$issue" --repo "$full" --json state --jq .state) == CLOSED ]] || die 'live happy issue was not closed'
  sink_assert live-happy 0 || die 'live happy path asked questions'
  echo 'ok - live happy path merged and closed'
}

live_case
