#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
. "$plugin_root/tests/lib/skill-corpus.sh"
tmp="$(fixture_tmpdir auto-contract-test)"
trap 'rm -rf "${tmp:?}" || true' EXIT

failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures + 1)); }
require() {
  command -v "$1" >/dev/null 2>&1 || { printf 'test-auto-contract: %s required\n' "$1" >&2; exit 1; }
}
require jq

# The develop-issue corpus: SKILL.md with its triggered references inlined, so the
# ask-scope and AUTO-answer checks cover core plus references (issue 110).
mkdir -p "$tmp/corpus/skills/develop-issue"
skill="$tmp/corpus/skills/develop-issue/SKILL.md"
skill_corpus "$plugin_root/skills/develop-issue" >"$skill"
completion="$plugin_root/auto-completion.md"
contract="$plugin_root/auto-contract.md"
taxonomy="$plugin_root/failure-taxonomy.json"
readme="$plugin_root/README.md"
architecture="$plugin_root/workflow-architecture.md"
safeguards="$plugin_root/safeguards.md"

# Print every forbidden question and every malformed scope, with its line number.
ask_violations() {
  local file="$1" allow_acceptance=0 require_acceptance=0
  case "$file" in
    */skills/develop-issue/SKILL.md) allow_acceptance=1; require_acceptance=1 ;;
    */skills/*/references/*.md) allow_acceptance=1 ;;
    */auto-contract.md|*/README.md|*/workflow-architecture.md|*/safeguards.md) allow_acceptance=1 ;;
  esac
  tr -d '\r' <"$file" | awk -v allow="$allow_acceptance" -v required="$require_acceptance" '
    /<!--[[:space:]]*ask-scope: (approve-only|acceptance-unfulfillable)[[:space:]]*-->/ {
      if (scope != "") print NR ": nested ask-scope: " $0
      if (scope == "") {
        scope = $0
        if ($0 ~ /ask-scope: acceptance-unfulfillable/) {
          count++
          if (!allow || (required && count > 1)) print NR ": disallowed acceptance-unfulfillable scope"
        }
      }
      next
    }
    /<!--[[:space:]]*\/ask-scope[[:space:]]*-->/ {
      if (scope == "") print NR ": stray ask-scope close"
      else scope = ""
      next
    }
    {
      lower = tolower($0)
      wait_question = lower ~ /keep waiting|continue waiting|weiter warten/ && lower !~ /never asks whether to keep waiting/
      if (scope == "" && ($0 ~ /AskUserQuestion|[Aa]sk the user|user question/ || wait_question)) print NR ": " $0
    }
    END {
      if (scope != "") print NR ": unclosed ask-scope"
      if (required && count != 1) print "acceptance-unfulfillable scope count: " count " (expected 1)"
    }
  '
}

# Print AUTO lines outside approval scopes that name the forbidden dialog action.
auto_answer_violations() {
  tr -d '\r' <"$1" | awk '
    /<!--[[:space:]]*ask-scope: approve-only[[:space:]]*-->/ { approve=1; next }
    /<!--[[:space:]]*\/ask-scope[[:space:]]*-->/ { approve=0; next }
    !approve && /AUTO/ && tolower($0) ~ /(^|[^[:alnum:]_])answer([^[:alnum:]_]|$)/ { print NR ": " $0 }
  '
}

docs=("$skill" "$completion" "$contract" "$readme" "$architecture" "$safeguards" "$plugin_root"/roles/*.md "$plugin_root"/agents/*.md)
for file in "$plugin_root"/skills/develop-issue/references/*.md; do
  [[ -f "$file" ]] && docs+=("$file")
done
for file in "${docs[@]}"; do
  if [[ ! -f "$file" ]]; then fail "missing document: $file"; continue; fi
  violations="$(ask_violations "$file")"
  if [[ -z "$violations" ]]; then pass "ask scopes: ${file#"$plugin_root/"}"
  else fail "ask scopes: ${file#"$plugin_root/"}: $violations"; fi
done

# Keep each public AUTO overview aligned with the single contract source.
doc_contract_pins() {
  local file="$1" pin
  for pin in 'auto-contract.md' 'ACCEPTANCE_UNFULFILLABLE' 'AUTO_TECHNICAL_FAILED' 'STALLED' 'attempt fenc' 'Execution Ledger' 'usage-pause-contract.md'; do
    grep -Fq -- "$pin" "$file" || return 1
  done
}
for file in "$readme" "$architecture" "$safeguards"; do
  if doc_contract_pins "$file"; then pass "AUTO contract overview: ${file#"$plugin_root/"}"
  else fail "AUTO contract overview missing term: ${file#"$plugin_root/"}"; fi
  sed 's/attempt fencing/removed fencing/g' "$file" >"$tmp/contract-copy.md"
  if doc_contract_pins "$tmp/contract-copy.md"; then fail "removed AUTO contract term undetected: ${file#"$plugin_root/"}"
  else pass "removed AUTO contract term detected: ${file#"$plugin_root/"}"; fi
done

# The fencing text of the contract and of each overview (issue 150).
contract_section() { tr -d '\r' <"$contract" | awk -v heading="## $1" '$0 == heading { on = 1; next } /^## / { on = 0 } on'; }
fencing_section="$(contract_section 'Attempt fencing')"
for pin in 'recovery/generations.json' '<ctx>:<generation>:<attemptId>' 'attempts/<ctx>/g<generation>/' \
  'attempt-fence.sh stage' 'attempt-fence.sh publish' 'STALE_ATTEMPT' '`stale_attempt`' '`AUTO_RECOVERABLE`' \
  'CLAUDE_ISSUE_FENCE_LOCK_SECONDS' 'fence_guard' 'CLAUDE_ISSUE_ATTEMPT_FENCE' 'workflow-summary.sh' \
  'work-packages.sh' '`merge`' '`finalize`' 'close-issue.sh' 'herdr-result.sh' \
  'recovery/fence-rejects.jsonl' 'Live worktree edits are not fenced' 'drops the token' \
  'role-recovery.sh fence <issue> <ctx> --attempt <n>' 'execution-ledger.sh'; do
  if [[ "$fencing_section" == *"$pin"* ]]; then pass "Attempt fencing pin: $pin"
  else fail "Attempt fencing lacks: $pin"; fi
done
ledger_section="$(contract_section 'Execution ledger')"
for pin in 'recovery/generations.json' 'recovery/fence-rejects.jsonl' 'recovery/ledger.jsonl' \
  'execution-ledger.sh resume' 'ledger_corrupt' 'execution-ledger.sh guard' 'quarantine' \
  'GitHub wins for external state' 'No free text and no secrets' 'A ledger hook failure never changes a gate'; do
  if [[ "$ledger_section" == *"$pin"* ]]; then pass "Execution ledger pin: $pin"
  else fail "Execution ledger lacks: $pin"; fi
done
if jq -e '.. | objects | select(has("stale_attempt")) | .stale_attempt == "AUTO_RECOVERABLE"' "$taxonomy" >/dev/null; then
  pass 'stale_attempt stays AUTO_RECOVERABLE in the taxonomy'
else fail 'stale_attempt is not AUTO_RECOVERABLE in the taxonomy'; fi
for file in "$readme" "$architecture" "$safeguards"; do
  for pin in 'attempt-fence.sh' 'STALE_ATTEMPT' '`stale_attempt`' 'recovery/fence-rejects.jsonl' 'live worktree edits' 'drops the token'; do
    if grep -Fq -- "$pin" "$file"; then pass "fencing overview pin ${file#"$plugin_root/"}: $pin"
    else fail "fencing overview ${file#"$plugin_root/"} lacks: $pin"; fi
  done
done
if grep -Fq 'CLAUDE_ISSUE_FENCE_LOCK_SECONDS' "$readme"; then pass 'README names the fence lock knob'
else fail 'README lacks the fence lock knob'; fi
lifecycle="$plugin_root/skills/develop-issue/references/role-lifecycle.md"
for pin in 'every attempt writes into its own generation directory' \
  'attempt-fence.sh" stage <number> <ctx> <canonical report path>' '--seed-previous' \
  'ATTEMPT_FENCE: <token>' 'downstream steps read canonical paths only' \
  '`herdr-result.sh` exit 5 `STALE_ATTEMPT` means discard' \
  "CLAUDE_ISSUE_ATTEMPT_FENCE='<token>'"; do
  if grep -Fq -- "$pin" "$lifecycle"; then pass "role lifecycle fencing pin: $pin"
  else fail "role lifecycle lacks: $pin"; fi
done

mkdir -p "$tmp/skills/develop-issue"
copy="$tmp/skills/develop-issue/SKILL.md"
tr -d '\r' <"$skill" >"$copy"
printf '\nAskUserQuestion outside scope\n' >>"$copy"
[[ "$(ask_violations "$copy")" == *'AskUserQuestion outside scope'* ]] && pass 'outside question detected' || fail 'outside question undetected'
tr -d '\r' <"$skill" >"$copy"
printf '\nAsk whether to keep waiting for another round.\n' >>"$copy"
[[ "$(ask_violations "$copy")" == *'Ask whether to keep waiting'* ]] && pass 'outside wait question detected' || fail 'outside wait question undetected'
tr -d '\r' <"$skill" >"$copy"
printf '\nIn AUTO, call herdr-agent.sh answer for this dialog.\n' >>"$copy"
[[ "$(auto_answer_violations "$copy")" == *'herdr-agent.sh answer'* ]] && pass 'AUTO answer action detected' || fail 'AUTO answer action undetected'
tr -d '\r' <"$skill" >"$copy"
printf '\n<!-- ask-scope: acceptance-unfulfillable -->\n<!-- /ask-scope -->\n' >>"$copy"
[[ "$(ask_violations "$copy")" == *'disallowed acceptance-unfulfillable scope'* ]] && pass 'second acceptance scope detected' || fail 'second acceptance scope undetected'
tr -d '\r' <"$skill" >"$copy"
printf '\n<!-- ask-scope: approve-only -->\n' >>"$copy"
[[ "$(ask_violations "$copy")" == *'unclosed ask-scope'* ]] && pass 'unclosed scope detected' || fail 'unclosed scope undetected'
tr -d '\r' <"$skill" | awk '/^## 5\. Verify independently$/ { print; print "AskUserQuestion for a verifier blocker outside scope"; next } { print }' >"$copy"
[[ "$(ask_violations "$copy")" == *'AskUserQuestion for a verifier blocker outside scope'* ]] && pass 'step-5 outside question detected' || fail 'step-5 outside question undetected'
auto_answers="$(auto_answer_violations "$skill")"
if [[ -z "$auto_answers" ]]; then pass 'AUTO has no answer action'
else fail "AUTO names answer action: $auto_answers"; fi

# Extract only the named stop tables, plus the backticked reason codes in
# auto-completion's Outcomes run-summary paragraph.
tr -d '\r' <"$skill" | awk '
  /^\| Stop \| Reason \|$/ { table=1; next }
  table && /^\|/ { if (match($0, /\| `[a-z][a-z0-9_]*` \|$/)) {
      code=substr($0, RSTART+3, RLENGTH-6); print code
    }; next }
  table { exit }
' >"$tmp/skill-codes"
tr -d '\r' <"$completion" | awk '
  /^\| Outcome \| Reason \|$/ { table=1; next }
  table && /^\|/ { if (match($0, /\| `[a-z][a-z0-9_]*` \|$/)) {
      code=substr($0, RSTART+3, RLENGTH-6); print code
    }; next }
  table { table=0 }
  /^Run summary of each outcome,/ { summary=1 }
  summary {
    line=substr($0, index($0, "reason code"))
    while (match(line, /`[a-z][a-z0-9_]*`/)) {
      code=substr(line, RSTART+1, RLENGTH-2)
      if (code != "verified") print code # verified is the A0 command, not a stop reason
      line=substr(line, RSTART+RLENGTH)
    }
    if ($0 ~ /The summary is an audit index only/) summary=0
  }
' >"$tmp/completion-codes"
jq -r '.stopReasons | keys[]' "$taxonomy" | tr -d '\r' >"$tmp/taxonomy-codes"
for source in skill completion; do
  if [[ ! -s "$tmp/$source-codes" ]]; then fail "$source stop extraction is empty"; continue; fi
  unknown="$(grep -Fxv -f "$tmp/taxonomy-codes" "$tmp/$source-codes" || true)"
  if [[ -z "$unknown" ]]; then pass "$source stop codes belong to taxonomy"
  else fail "$source stop codes absent from taxonomy: $unknown"; fi
done
for code in invalid_configuration preflight_failed runtime_dialog stalled runtime_invariant; do
  if grep -Fxq "$code" "$tmp/skill-codes"; then pass "SKILL stop row: $code"
  else fail "SKILL stop row missing: $code"; fi
done

tr -d '\r' <"$contract" | awk -F '|' '
  NF == 5 && $2 ~ /^ `[a-z][a-z0-9_]*` $/ && $3 ~ /^ `[A-Z][A-Z_]*` $/ {
    code=$2; class=$3
    gsub(/^[ `]+|[ `]+$/, "", code)
    gsub(/^[ `]+|[ `]+$/, "", class)
    print code "\t" class
  }
' >"$tmp/contract-rows"
jq -r '.stopReasons | to_entries[] | [.key, .value] | @tsv' "$taxonomy" | tr -d '\r' >"$tmp/taxonomy-rows"
sort "$tmp/contract-rows" >"$tmp/contract-sorted"
sort "$tmp/taxonomy-rows" >"$tmp/taxonomy-sorted"
duplicates="$(cut -f1 "$tmp/contract-rows" | sort | uniq -d)"
if [[ -z "$duplicates" ]]; then pass 'contract stop codes are unique'
else fail "contract duplicate stop codes: $duplicates"; fi
if [[ "$(wc -l <"$tmp/contract-rows")" -eq 37 ]] &&
   [[ "$(wc -l <"$tmp/taxonomy-rows")" -eq 37 ]] &&
   cmp -s "$tmp/contract-sorted" "$tmp/taxonomy-sorted"; then
  pass 'contract has exactly the 37 taxonomy codes and classes'
else
  fail 'contract stop codes or classes differ from the 37 taxonomy entries'
fi

contract_body="$(tr -d '\r' <"$contract")"
for pin in 'preflight_failed' '| `preflight_failed` | `AUTO_PRECONDITION_FAILED` | develop-issue steps 0 and 3, via `auto-preflight.sh` |'; do
  if [[ "$contract_body" == *"$pin"* ]]; then pass "contract pin: $pin"
  else fail "contract lacks: $pin"; fi
done
for pin in 'role-recovery.sh next' '--event stalled' 'herdr-agent.sh resume' '`exhausted` | `pause`' 'PAUSED_USAGE_LIMIT' 'usage-pause.sh pause|await|wake|resume' 'capacity_restored' 'runtime_invariant' 'CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES' 'verify-recovery.sh' 'verificationBlockerTypes' 'detectedBy=acceptance-verifier' 'acceptance_integrity_violation' 'CLAUDE_ISSUE_MAX_FIX_REPLANS'; do
  if [[ "$contract_body" == *"$pin"* ]]; then pass "contract pin: $pin"
  else fail "contract lacks: $pin"; fi
done
for pin in '--event auto_deny' 'auto_deny_pending' 'CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS'; do
  if [[ "$contract_body" == *"$pin"* ]]; then pass "contract pin: $pin"
  else fail "contract lacks: $pin"; fi
done

for file in "$plugin_root/roles/issue-planner.md" "$plugin_root/agents/issue-planner.md"; do
  body="$(tr -d '\r' <"$file")"
  for pin in 'AC-<k>' 'unfulfillableReasons'; do
    if [[ "$body" == *"$pin"* ]]; then pass "${file#"$plugin_root/"}: $pin"
    else fail "${file#"$plugin_root/"} lacks $pin"; fi
  done
done
for file in "$plugin_root/roles/issue-implementer.md" "$plugin_root/agents/issue-implementer.md" "$plugin_root/roles/implementation-fixer.md" "$plugin_root/agents/implementation-fixer.md" "$plugin_root/roles/work-package-planner.md" "$plugin_root/agents/work-package-planner.md"; do
  for pin in 'file-writing tool' '`${VAR:?}`'; do
    if grep -Fq -- "$pin" "$file"; then pass "${file#"$plugin_root/"}: $pin"
    else fail "${file#"$plugin_root/"} lacks $pin"; fi
  done
done
skill_body="$(tr -d '\r' <"$skill")"
for pin in \
  'workflow-summary.sh" unfulfillable <number>' \
  'recover <number> STALLED' \
  'CLAUDE_ISSUE_MAX_STALL_RESTARTS' \
  'role-recovery.sh" next' \
  '--event stalled' \
  '--event exhausted' \
  'herdr-agent.sh" resume' \
  'usage-pause.sh" pause <number> <ctx>' \
  'runtime_invariant' \
  'CLAUDE_ISSUE_MAX_ROLE_RUNTIME_MINUTES' \
  '--event auto_deny' \
  'auto_deny_pending' \
  'CLAUDE_ISSUE_AUTO_DENY_GRACE_SECONDS' \
  'never asks whether to keep waiting' \
  'auto-preflight.sh" global' \
  'auto-preflight.sh" issue <number>' \
  'verify-recovery.sh" begin <number>' \
  '--event no_verdict' \
  '--event fix_blocked' \
  'detectedBy=acceptance-verifier' \
  'REPLAN_STATUS' \
  'without `CONTINUE: yes`' \
  '| `AUTO` capability preflight fails after selection (step 3) | `preflight_failed` |' \
  'Ask with AskUserQuestion, offering exactly `approve`, `reject`, `cancel`, `inspect` and `done in pane`' \
  'In `APPROVE` mode, obtain explicit user approval exactly as before.'; do
  if [[ "$skill_body" == *"$pin"* ]]; then pass "SKILL pin: $pin"
  else fail "SKILL lacks: $pin"; fi
done

if [[ -f "$plugin_root/scripts/usage-pause.sh" ]]; then pass 'usage-pause.sh shipped'
else fail 'usage-pause.sh missing'; fi

# Exhaustion pauses the active context; the stall and delegate fallback paths stay separate.
for pin in '--event exhausted' 'decides `pause`' 'usage-pause.sh" await <number>' 'usage-pause.sh" wake <number> <ctx> --event <id>' 'usage-pause.sh" resume <number> <ctx>'; do
  if [[ "$skill_body" == *"$pin"* ]]; then pass "SKILL usage pause: $pin"
  else fail "SKILL lacks usage pause: $pin"; fi
done
for file in "$contract" "$readme" "$architecture" "$safeguards" "$plugin_root/usage-pause-contract.md" "$plugin_root/skills/develop-issue/SKILL.md" "$plugin_root"/skills/develop-issue/references/*.md "$plugin_root/../../herdr-plugins/issue-workflow-profiles/README.md"; do
  for obsolete in provider_exhausted CLAUDE_ISSUE_CIRCUIT_OPEN_MINUTES; do
    if grep -Fq -- "$obsolete" "$file"; then fail "obsolete $obsolete in ${file#"$plugin_root/"}"
    else pass "no $obsolete in ${file#"$plugin_root/"}"; fi
  done
done

for context in 'first `herdr-agent.sh start` for that chain' 'to that first `herdr-agent.sh start`'; do
  mapfile -t fallback_lines < <(grep -F 'useFallback:true' "$skill" | grep -F "$context" || true)
  if (( ${#fallback_lines[@]} == 1 )) &&
     [[ "${fallback_lines[0]}" == *--fallback* && "${fallback_lines[0]}" == *role-recovery.sh* && "${fallback_lines[0]}" == *'For `fallback`'* ]]; then
    pass "SKILL role recovery fallback decision: $context"
  else
    fail "SKILL role recovery fallback decision missing or malformed: $context (requires useFallback:true, --fallback, role-recovery.sh, and For \`fallback\`)"
  fi
done

unbound_escalations="$(tr -d '\r' <"$skill" | awk 'tolower($0) ~ /escalate/ && $0 !~ /verify-recovery[.]sh/ { print NR ": " $0 }')"
if [[ -z "$unbound_escalations" ]]; then pass 'SKILL escalation requires verify-recovery.sh'
else fail "SKILL escalation without verify-recovery.sh: $unbound_escalations"; fi

# Stall rules of issue 152. Only the contract and the safeguard matrix are read here.
for pin in \
  'is the only AUTO stall authority' \
  '`max_wait_rounds` is not an AUTO limit and keeps its APPROVE meaning' \
  'a new tool call with a successful result (`tool`)' \
  'a completed command (`command`)' \
  'a new test or verification result (`test`)' \
  'a relevant file change (`file`)' \
  'a new structured role checkpoint (`checkpoint`)' \
  'new evidence (`evidence`)' \
  'defined GitHub or PR state progress (`github`)' \
  'repeated status messages' \
  'identical observe output' \
  'a `working` or `still thinking` status' \
  'pure token or text production' \
  'Pane text and agent status are never an input' \
  '| 8 | Stalled; the printed decision is `restart` or `fallback` |' \
  '| 7 | The printed decision is `fail`' \
  'never also call `next --event stalled`' \
  'exactly once per attempt' \
  'at most one `stalled` event' \
  '`replayed:true`' \
  'CLAUDE_ISSUE_STALL_BUDGET_SECONDS_<ROLE>' \
  'Pure liveness never writes a heartbeat'; do
  if [[ "$contract_body" == *"$pin"* ]]; then pass "contract stall pin: $pin"
  else fail "contract lacks stall pin: $pin"; fi
done
for gone in 'Visible progress never extends' 'next --event stalled` unconditionally' 'deterministic per-attempt wait limit'; do
  if [[ "$contract_body" == *"$gone"* ]]; then fail "contract keeps the old stall rule: $gone"
  else pass "contract dropped: $gone"; fi
done
s39_row="$(tr -d '\r' <"$safeguards" | grep -E '^\| S39 \|' || true)"
for pin in 'role-recovery.sh check' 'tool, command, test, file, checkpoint, evidence, github' 'exit 8' 'exit 7' 'exactly once' '`replayed:true`' 'ISSUE-085'; do
  if [[ "$s39_row" == *"$pin"* ]]; then pass "S39 pin: $pin"
  else fail "S39 row lacks: $pin"; fi
done
if [[ -n "$s39_row" ]] && (( $(awk -F'|' '{print NF}' <<<"$s39_row") == 7 )); then pass 'S39 row has the five matrix columns'
else fail 'S39 row must have the five matrix columns'; fi

if (( failures > 0 )); then
  printf '%s test(s) failed\n' "$failures" >&2
  exit 1
fi
echo 'test-auto-contract: all tests passed'
