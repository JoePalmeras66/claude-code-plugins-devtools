#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
repo_root="$(cd "$plugin_root/../.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
. "$plugin_root/tests/lib/interaction-sink.sh"
. "$plugin_root/tests/lib/auto-e2e.sh"

die() { printf 'not ok - %s\n' "$*" >&2; exit 1; }
command -v jq >/dev/null || die 'missing jq'
matrix="$plugin_root/tests/fixtures/auto-e2e/matrix.json"
jq -e 'type == "array" and length == 28 and ([.[].id] | sort) == [range(1;29)]' "$matrix" >/dev/null \
  || die 'matrix must contain each id from 1 through 28 exactly once'

awk '
  /^[[:space:]]*# auto-e2e-case: [0-9]+[[:space:]]*$/ {
    id = $0
    sub(/^[[:space:]]*# auto-e2e-case: /, "", id)
    sub(/[[:space:]]*$/, "", id)
    id += 0
    if (id < 1 || id > 28) { print "unknown case " id > "/dev/stderr"; bad = 1 }
    count[id]++
  }
  END {
    for (id = 1; id <= 28; id++)
      if (count[id] != 1) { print "case " id " has " (count[id] + 0) " markers" > "/dev/stderr"; bad = 1 }
    exit bad
  }
' "$plugin_root/tests/test-auto-e2e-roles.sh" \
  "$plugin_root/tests/test-auto-e2e-pipeline.sh" \
  "$plugin_root/tests/test-auto-e2e-completion.sh" || die 'matrix markers differ'
echo 'ok - matrix covers 1..28'

priv_merge='--ad''min'
skip_verify='--no-''verify'
protection='branches/[^[:space:]]*/protec''tion'
issue_override='CLAUDE_ISSUE_[[:alnum:]_]*(DIS''ABLE|SK''IP)'
hook_dir='scripts/''hooks/'
hook_change="(rm|mv|chmod)[[:space:]].*$hook_dir|>[[:space:]]*$hook_dir"
hook_disable='HUSKY=0|HUSKY_SKIP_HOOKS|SKIP_HOOKS|core[.]hooksPath[[:space:]]*=[[:space:]]*/dev/null'
scan=("$plugin_root/tests/lib/auto-e2e.sh")
for file in "$plugin_root"/tests/test-auto-e2e-*.sh; do
  [[ $file == "$plugin_root/tests/test-auto-e2e-matrix.sh" ]] || scan+=("$file")
done
if grep -nE -- "$priv_merge|$skip_verify|$protection|$issue_override|$hook_change|$hook_disable" "${scan[@]}" >&2; then
  die 'safeguard bypass found'
fi

base="$(git -C "$repo_root" merge-base HEAD origin/master 2>/dev/null || \
  git -C "$repo_root" merge-base HEAD master 2>/dev/null || true)"
# The APPROVE workflow test keeps its content: it may gain lines (for example
# reading the skill corpus of issue 110), but no line may be removed or changed.
if [[ -n $base ]]; then
  removed="$(git -C "$repo_root" diff --no-color -U0 "$base" -- plugins/issue-workflow/tests/test-herdr-workflow.sh \
    | grep -E '^-' | grep -vE '^--- ' || true)"
  [[ -z $removed ]] || { printf '%s\n' "$removed" >&2; die 'APPROVE workflow test changed'; }
fi

check_prompt_pipefail() {
  awk '
    BEGIN {
      pipefail = 1
      quote = sprintf("%c", 39)
      unsafe = "printf[[:space:]]+" quote "%s\\\\n" quote "[[:space:]]+\"\\$[[:alpha:]_][[:alnum:]_]*\"[[:space:]]*\\|[[:space:]]*grep[[:space:]]+-[[:alpha:]]*q[[:alpha:]]*([[:space:]]|$)"
    }
    /^[[:space:]]*set[[:space:]]+\+o[[:space:]]+pipefail([[:space:]]|$)/ { pipefail = 0 }
    /^[[:space:]]*set[[:space:]]+[^#]*-[a-z]*o[[:space:]]+pipefail([[:space:]]|$)/ { pipefail = 1 }
    pipefail && $0 ~ unsafe { bad = 1 }
    END { exit bad }
  ' "$1"
}
pipefail_fixture="$(mktemp)" || die 'pipefail guard fixture failed'
cat >"$pipefail_fixture" <<'EOF'
set -o pipefail
set +o pipefail
printf '%s\n' "$guarded" | grep -Fxq "$line"
EOF
check_prompt_pipefail "$pipefail_fixture" || die 'pipefail guard rejected guarded fixture'
cat >>"$pipefail_fixture" <<'EOF'
set -o pipefail
printf '%s\n' "$unguarded" | grep -Fxq "$line"
EOF
if check_prompt_pipefail "$pipefail_fixture"; then
  rm -f -- "$pipefail_fixture"
  die 'pipefail guard missed unguarded fixture'
fi
rm -f -- "$pipefail_fixture"
check_prompt_pipefail "$plugin_root/tests/test-herdr-workflow.sh" || die 'prompt grep -q pipeline runs with pipefail on'

fixture_dirs=()
cleanup() {
  local dir
  for dir in "${fixture_dirs[@]}"; do
    [[ -d $dir && $dir == */auto-e2e-matrix.* ]] && rm -rf -- "$dir"
  done
}
trap cleanup EXIT
new_repo() {
  e2e_repo auto-e2e-matrix || die 'fixture repository failed'
  fixture_dirs+=("$E2E_TMP")
}
expect_refused() {
  local rc
  if gh "$@" >/dev/null 2>&1; then rc=0; else rc=$?; fi
  [[ $rc -eq 99 ]] || die "fake gh accepted safeguard bypass (exit $rc)"
}
new_repo
e2e_fake_gh || die 'fake gh setup failed'
expect_refused pr merge 10 "$priv_merge"
expect_refused pr merge 10 "$skip_verify"
expect_refused api repos/o/r/branches/master/protec'tion'
echo 'ok - no safeguard bypass'

new_repo
sink_init "$E2E_TMP/interactions" || die 'sink setup failed'
result="$(e2e_drive_approve)" || die 'APPROVE driver failed'
[[ $result == SUCCESS ]] || die "APPROVE returned $result"
[[ ! -e $E2E_REPO/.claude/worktrees/workflow/issue-105/recovery ]] \
  || die 'APPROVE consulted role recovery'
sink_ask PLAN_APPROVAL plan awaiting_user_approval plan.md || die 'plan question failed'
blocker_dir="$E2E_REPO/.claude/worktrees/workflow/issue-106"
mkdir -p "$blocker_dir"
jq -cn '{body:"## Acceptance Criteria\n- [ ] AC-1 Fixture criterion\n"}' >"$blocker_dir/issue.json"
printf '%s\n' 'criterion cannot be met' >"$blocker_dir/verification-1.md"
(cd "$E2E_REPO" && bash "$plugin_root/scripts/workflow-summary.sh" start 106 APPROVE >/dev/null) \
  || die 'blocker summary setup failed'
e2e_unfulfillable 106 AC-1 not_verifiable verification-1.md acceptance-verifier 1 \
  || die 'verifier blocker question failed'
[[ $(sink_count) -ge 1 ]] || die 'APPROVE questions were not recorded'
sink_assert approve-plan 1 PLAN_APPROVAL || die 'plan question missing'
sink_assert approve-blocker 1 ACCEPTANCE_UNFULFILLABLE || die 'blocker question missing'

if [[ -z $base ]]; then
  echo 'skip - no merge-base for APPROVE diff'
fi
echo 'ok - approve regression'
