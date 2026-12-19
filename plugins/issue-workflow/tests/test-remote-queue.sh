#!/usr/bin/env bash
# Offline AC-3 end to end for the remote queue: herdr-gateway.sh (v2) -> fake ssh
# -> herdr-host.sh (forced command) -> remote-queue.sh -> issue-queue.sh, against
# a temp git repository, a temp queue directory, a gh stub and a fixed queue
# clock. No network, no wall-clock assertion. Each case prints "ok: <case>"; the
# first failure exits non-zero with the case name.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
command -v jq >/dev/null || { echo 'test-remote-queue: jq required' >&2; exit 1; }
tmp="$(fixture_tmpdir remote-queue)"
trap 'rm -rf "$tmp"' EXIT
gateway="$plugin_root/scripts/herdr-gateway.sh"
host="$plugin_root/scripts/herdr-host.sh"
access="$plugin_root/scripts/herdr-access.sh"
adapter="$plugin_root/scripts/remote-queue.sh"
queue="$plugin_root/scripts/issue-queue.sh"
mkdir -p "$tmp/bin" "$tmp/repo" "$tmp/access" "$tmp/queue" "$tmp/mock/issues"
: >"$tmp/gitconfig"
export GIT_CONFIG_GLOBAL="$tmp/gitconfig" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.autocrlf GIT_CONFIG_VALUE_0=false
git -C "$tmp/repo" init -q
git -C "$tmp/repo" -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m base

# gh stub: issue view / api repos/<o>/<r>/issues/<n> from $MOCK_DIR/issues.
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
filter=. previous='' repo=''
for arg in "$@"; do
  [[ "$previous" != --jq ]] || filter="$arg"
  [[ "$previous" != --repo ]] || repo="$arg"
  previous="$arg"
done
case "$1 ${2:-}" in
  "issue view")
    file="$MOCK_DIR/issues/${repo//\//__}__$3.json"
    [[ -f "$file" ]] || { echo 'Could not resolve to an Issue' >&2; exit 1; }
    jq -c '{number,title,body,url,state,createdAt,labels,assignees}' "$file" | jq -c "$filter" ;;
  api\ repos/*)
    path="${2#repos/}"
    name="${path%%/issues/*}"
    file="$MOCK_DIR/issues/${name//\//__}__${path##*/issues/}.json"
    [[ -f "$file" ]] || { echo 'HTTP 404: Not Found' >&2; exit 1; }
    jq -c '{number,title,body,state:(.state | ascii_downcase),state_reason:null,closed_at:null,locked:false}' "$file" | jq -r "$filter" ;;
  *) echo 'unexpected gh call' >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/gh"
issue() {
  jq -cn --argjson n "$2" '{number:$n,title:"title \($n)",body:"body \($n)",url:"https://example.invalid/\($n)",state:"OPEN",createdAt:"c",labels:[],assignees:[]}' \
    >"$tmp/mock/issues/${1//\//__}__$2.json"
}
issue owner/repo 491; issue owner/repo 492; issue owner/repo 493; issue other/repo 7

export PATH="$tmp/bin:$PATH" MOCK_DIR="$tmp/mock"
# The shared fake ssh knows alice, bob and carol; a local copy adds dave (revoked later).
sed 's/alice|bob|carol)/alice|bob|carol|dave)/' "$plugin_root/tests/fixtures/herdr-access/fake-ssh.sh" >"$tmp/bin/fake-ssh.sh"
grep -q 'carol|dave)' "$tmp/bin/fake-ssh.sh" || { echo 'test-remote-queue: fake ssh fixture changed' >&2; exit 1; }
# sed output is a new file without the executable bit (Linux/WSL/CI); the access layer execs it directly.
chmod +x "$tmp/bin/fake-ssh.sh"
[[ -x "$tmp/bin/fake-ssh.sh" ]] || { echo 'test-remote-queue: fake ssh copy is not executable' >&2; exit 1; }
export CLAUDE_ISSUE_SSH_BIN="$tmp/bin/fake-ssh.sh" FAKE_SSH_HOST="$host"
export CLAUDE_ISSUE_HERDR_ACCESS_DIR="$tmp/access" CLAUDE_ISSUE_HERDR_GATEWAY_GRANTS="$tmp/grants"
export CLAUDE_ISSUE_REMOTE_WORKFLOW_REPO="$tmp/repo" CLAUDE_ISSUE_QUEUE_DIR="$tmp/queue"
export CLAUDE_ISSUE_QUEUE_NOW=1800000000 CLAUDE_ISSUE_REMOTE_QUEUE_REPOS='owner/repo'
export CLAUDE_ISSUE_SCHEDULER_DIR="$tmp/scheduler" CLAUDE_ISSUE_NOTIFICATIONS_DIR="$tmp/notifications"

fail() { echo "test-remote-queue: FAIL $*" >&2; exit 1; }
pass() { echo "ok: $1"; }
run() { rc=0; "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?; tr -d '\r' <"$tmp/out" >"$tmp/out.n"; mv "$tmp/out.n" "$tmp/out"; }
ok() { [[ "$rc" == 0 ]] && jq -e '.ok == true and .version == 2' "$tmp/out" >/dev/null || fail "$1: expected success, got $rc: $(cat "$tmp/out") $(cat "$tmp/err")"; }
err() { [[ "$rc" == "$3" ]] && jq -e --arg code "$2" '.error.code == $code' "$tmp/out" >/dev/null || fail "$1: expected $2/$3, got $rc: $(cat "$tmp/out") $(cat "$tmp/err")"; }
is() { local name="$1"; shift; jq -e "$@" "$tmp/out" >/dev/null || fail "$name: ${*: -1} on $(cat "$tmp/out")"; }
events() { if [[ -f "$tmp/queue/events.jsonl" ]]; then grep -c '' "$tmp/queue/events.jsonl"; else echo 0; fi; }
same_events() { [[ "$(events)" == "$2" ]] || fail "$1: queue events $(events), expected $2"; }
connect() { run bash "$gateway" connect --target "$1" --session demo; ok "connect $1"; jq -r '.result.session_id' "$tmp/out"; }
# request <identity> <sid> <op> [args...]: one v2 request in session demo.
request() { local who="$1" sid="$2" op="$3"; shift 3; run bash "$gateway" request --contract-version 2 --target "$who" --session demo --session-id "$sid" --op "$op" --request-id req1 "$@"; }
job_field() { (cd "$tmp/repo" && bash "$queue" show "$1") | tr -d '\r' | jq -r "$2"; }
rq_eid() { printf 'rq-%s\n' "$(printf '%s\n%s\n' "$1" "$2" | sha256sum | cut -c1-40)"; }
grants_all='host alice\nhost bob\nhost carol\nhost dave\nqueue.enqueue demo\nqueue.prioritize demo\nqueue.pause demo\nqueue.resume demo\nqueue.cancel demo\n'
printf "$grants_all" >"$tmp/grants"

bash -n "$gateway" "$host" "$adapter" "$queue"
for spec in alice:admin bob:observer carol:operator dave:admin; do
  run bash "$access" identity add --id "${spec%%:*}" --role "${spec#*:}" --session demo; [[ "$rc" == 0 ]] || fail "identity ${spec%%:*}"
done
alice_sid="$(connect alice)"; bob_sid="$(connect bob)"; carol_sid="$(connect carol)"; dave_sid="$(connect dave)"

# --- contract consistency: ops, roles, binding fields and error exits.
gw_contract="$plugin_root/herdr-gateway-contract.json"
ac_contract="$plugin_root/herdr-access-contract.json"
rq_contract="$plugin_root/remote-queue-contract.json"
jq -e '.contract == "issue-workflow-remote-queue" and .version == 1 and .gateway_version == 2 and (.ack | keys == (["eventId","idempotent","jobId","repo","revision","status"]))' "$rq_contract" >/dev/null || fail contract_shape
[[ "$(jq -c '[.operations[].op] | sort' "$rq_contract")" == "$(jq -c '[.operations[] | select(.op | startswith("queue.")) | .op] | sort' "$gw_contract")" ]] || fail contract_ops
jq -e '[.operations[] | select(.op | startswith("queue.")) | .versions == [2]] | length == 7 and all' "$gw_contract" >/dev/null || fail contract_versions
[[ "$(jq -c '[.operations[] | {op,kind}] | sort' "$rq_contract")" == "$(jq -c '[.operations[] | select(.op | startswith("queue.")) | {op,kind}] | sort' "$gw_contract")" ]] || fail contract_kinds
[[ "$(jq -cS '.roles | map_values(sort)' "$rq_contract")" == "$(jq -cS '.roles | map_values(map(select(startswith("queue."))) | sort)' "$ac_contract")" ]] || fail contract_roles
[[ "$(jq -cS '.binding_fields' "$rq_contract")" == "$(jq -cS '.binding_fields | with_entries(select(.key | startswith("queue.")))' "$ac_contract")" ]] || fail contract_binding
jq -e --slurpfile gw "$gw_contract" '.errors | all(. as $e | $gw[0].errors | any(.code == $e.code and .exit == $e.exit))' "$rq_contract" >/dev/null || fail contract_error_exits
[[ "$(jq -c '[.errors[] | select(.exit >= 30) | .code] | sort' "$rq_contract")" == "$(jq -c '[.errors[] | select(.exit >= 30) | .code] | sort' "$gw_contract")" ]] || fail contract_new_errors
jq -e --slurpfile rq "$rq_contract" '[.operations[] | select(.op | startswith("queue.")) | .errors[]] | unique | all(. as $c | ($rq[0].errors | any(.code == $c)) or ($c | IN("unsupported_version","unauthenticated","private_transport_required","herdr_unavailable","herdr_error")))' "$gw_contract" >/dev/null || fail contract_op_errors
pass contract_consistency

# --- happy paths: enqueue, list, prioritize, pause, resume, cancel with ACKs.
ack_ok() { is "$1" '.result.ack | (.jobId | test("^q-[0-9a-f]{16}$")) and .repo == "owner/repo" and (.revision | type == "number") and (.status | type == "string") and (.eventId | test("^rq-[0-9a-f]{40}$")) and (.idempotent | type == "boolean")'; }
request alice "$alice_sid" queue.enqueue --repo owner/repo --issue 491 --workflow-mode AUTO --priority P2 --action-id enq1; ok enqueue
ack_ok enqueue; is enqueue '.result.ack.status == "queued" and .result.ack.idempotent == false'
job="$(jq -r '.result.ack.jobId' "$tmp/out")"; rev="$(jq -r '.result.ack.revision' "$tmp/out")"
[[ "$(jq -r '.result.ack.eventId' "$tmp/out")" == "$(rq_eid alice enq1)" ]] || fail enqueue_event_id
[[ "$(job_field "$job" '.authorized // null | tostring')" == null || "$(job_field "$job" '.authorized | tostring')" == false ]] || fail enqueue_authorized
same_events enqueue 1
pass enqueue
request bob "$bob_sid" queue.list --repo owner/repo; ok list
is list --arg j "$job" '.result.contract == "issue-workflow-remote-queue" and .result.headSeq == 1 and ([.result.jobs[] | select(.jobId == $j and .priority == "P2" and .held == false)] | length == 1)'
pass list
request carol "$carol_sid" queue.prioritize --repo owner/repo --job-id "$job" --revision "$rev" --priority P0 --action-id prio1; ok prioritize
ack_ok prioritize; rev2="$(jq -r '.result.ack.revision' "$tmp/out")"; (( rev2 > rev )) || fail prioritize_revision
[[ "$(job_field "$job" .priority)" == P0 ]] || fail prioritize_queue
same_events prioritize 2; pass prioritize
request carol "$carol_sid" queue.pause --repo owner/repo --job-id "$job" --revision "$rev2" --action-id pause1; ok pause
ack_ok pause; rev3="$(jq -r '.result.ack.revision' "$tmp/out")"
[[ "$(job_field "$job" .held)" == true ]] || fail pause_queue
same_events pause 3; pass pause
request carol "$carol_sid" queue.resume --repo owner/repo --job-id "$job" --revision "$rev3" --action-id resume1; ok resume
ack_ok resume; rev4="$(jq -r '.result.ack.revision' "$tmp/out")"
[[ "$(job_field "$job" .held)" == false ]] || fail resume_queue
same_events resume 4; pass resume
request alice "$alice_sid" queue.enqueue --repo owner/repo --issue 492 --workflow-mode APPROVE --action-id enq2; ok enqueue_default_priority
job2="$(jq -r '.result.ack.jobId' "$tmp/out")"; rev_j2="$(jq -r '.result.ack.revision' "$tmp/out")"
[[ "$(job_field "$job2" .priority)" == P2 ]] || fail enqueue_default_priority
request alice "$alice_sid" queue.cancel --repo owner/repo --job-id "$job2" --revision "$rev_j2" --action-id cancel1; ok cancel
ack_ok cancel
[[ "$(job_field "$job2" .status)" == cancelled ]] || fail cancel_status
same_events cancel 6; pass cancel
request alice "$alice_sid" queue.prioritize --repo owner/repo --job-id "$job2" --revision "$(job_field "$job2" .revision)" --priority P1 --action-id term1; err job_terminal job_terminal 33
same_events job_terminal 6; pass job_terminal

# --- unauthorized: observer action, operator enqueue/cancel, missing grant, revoked identity, foreign session.
n="$(events)"
request bob "$bob_sid" queue.pause --repo owner/repo --job-id "$job" --revision "$rev4" --action-id obs1; err observer_action unauthorized 14
request carol "$carol_sid" queue.cancel --repo owner/repo --job-id "$job" --revision "$rev4" --action-id op_cancel; err operator_cancel unauthorized 14
request carol "$carol_sid" queue.enqueue --repo owner/repo --issue 493 --workflow-mode AUTO --action-id op_enq; err operator_enqueue unauthorized 14
printf 'host alice\nhost bob\nhost carol\nhost dave\nqueue.enqueue demo\nqueue.prioritize demo\nqueue.pause demo\nqueue.resume demo\n' >"$tmp/grants"
request alice "$alice_sid" queue.cancel --repo owner/repo --job-id "$job" --revision "$rev4" --action-id no_grant; err missing_grant unauthorized 14
printf "$grants_all" >"$tmp/grants"
run bash "$access" revoke --id dave; [[ "$rc" == 0 ]] || fail revoke
request dave "$dave_sid" queue.pause --repo owner/repo --job-id "$job" --revision "$rev4" --action-id revoked1; err revoked access_revoked 19
run bash "$gateway" request --contract-version 2 --target carol --session other --session-id "$carol_sid" --op queue.pause --request-id req1 --repo owner/repo --job-id "$job" --revision "$rev4" --action-id foreign1
[[ "$rc" == 23 || "$rc" == 14 ]] && jq -e '.error.code == "session_mismatch" or .error.code == "unauthorized"' "$tmp/out" >/dev/null || fail "foreign_session: $rc $(cat "$tmp/out")"
run bash "$gateway" connect --target bob --session demo --resume "$carol_sid"; err foreign_resume session_mismatch 23
same_events unauthorized "$n"; pass unauthorized

# --- wrong repo: not allowlisted, job of another repo, no allowlist.
request alice "$alice_sid" queue.enqueue --repo other/repo --issue 7 --workflow-mode AUTO --action-id wr1; err repo_not_allowlisted repo_not_allowed 30
request bob "$bob_sid" queue.list --repo other/repo; err list_not_allowlisted repo_not_allowed 30
other_job="$( (cd "$tmp/repo" && bash "$queue" enqueue other/repo 7 --mode AUTO) | tr -d '\r' | jq -r .jobId)"
n="$(events)"
request alice "$alice_sid" queue.pause --repo owner/repo --job-id "$other_job" --revision 1 --action-id wr2; err job_of_other_repo repo_not_allowed 30
request bob "$bob_sid" queue.list; ok list_filtered
is list_filtered --arg j "$other_job" '[.result.jobs[] | select(.jobId == $j)] | length == 0'
CLAUDE_ISSUE_REMOTE_QUEUE_REPOS='' request alice "$alice_sid" queue.pause --repo owner/repo --job-id "$job" --revision "$rev4" --action-id wr3; err no_allowlist repo_not_allowed 30
CLAUDE_ISSUE_REMOTE_QUEUE_REPOS='' request bob "$bob_sid" queue.list; err no_allowlist_list repo_not_allowed 30
printf '# allowlist\nowner/repo\n' >"$tmp/access/queue-repos"
CLAUDE_ISSUE_REMOTE_QUEUE_REPOS='' request bob "$bob_sid" queue.list --repo owner/repo; ok allowlist_file
rm -f "$tmp/access/queue-repos"
same_events wrong_repo "$n"; pass wrong_repo

# --- stale revision: old revision refused, no event.
request carol "$carol_sid" queue.pause --repo owner/repo --job-id "$job" --revision "$rev" --action-id stale1; err stale stale_revision 31
request bob "$bob_sid" queue.events --repo owner/repo --after-seq 999; err events_beyond_head stale_revision 31
same_events stale_revision "$n"; pass stale_revision

# --- double click: same action id twice, then a second action id with the old revision.
request carol "$carol_sid" queue.prioritize --repo owner/repo --job-id "$job" --revision "$rev4" --priority P1 --action-id dbl1; ok double_first
first_ack="$(jq -cS '.result.ack' "$tmp/out")"; rev5="$(jq -r '.result.ack.revision' "$tmp/out")"
request carol "$carol_sid" queue.prioritize --repo owner/repo --job-id "$job" --revision "$rev4" --priority P1 --action-id dbl1; ok double_second
is double_second '.duplicate == true'
[[ "$(jq -cS '.result.ack' "$tmp/out")" == "$first_ack" ]] || fail double_identical_ack
same_events double_click $((n + 1))
request carol "$carol_sid" queue.prioritize --repo owner/repo --job-id "$job" --revision "$rev4" --priority P1 --action-id dbl2; err double_old_revision stale_revision 31
request carol "$carol_sid" queue.prioritize --repo owner/repo --job-id "$job" --revision "$rev4" --priority P3 --action-id dbl1; err double_changed_binding action_binding_mismatch 21
same_events double_click $((n + 1)); pass double_click

# --- lost ACK: the host applies the action, the reply is lost; the retry is a duplicate.
n="$(events)"
FAKE_SSH_DROP=after request carol "$carol_sid" queue.pause --repo owner/repo --job-id "$job" --revision "$rev5" --action-id lost1; err lost_ack herdr_unavailable 16
is lost_ack '.error.retryable == true and .action_id == "lost1"'
same_events lost_ack_applied $((n + 1))
request carol "$carol_sid" queue.pause --repo owner/repo --job-id "$job" --revision "$rev5" --action-id lost1; ok lost_ack_retry
is lost_ack_retry '.duplicate == true and .result.ack.status != null'
[[ "$(jq -r '.result.ack.eventId' "$tmp/out")" == "$(rq_eid carol lost1)" ]] || fail lost_ack_event_id
rev6="$(jq -r '.result.ack.revision' "$tmp/out")"
same_events lost_ack_once $((n + 1)); [[ "$(job_field "$job" .held)" == true ]] || fail lost_ack_held
pass lost_ack

# --- client disconnect: nothing reaches the host; reconnect and read the missed events.
n="$(events)"
FAKE_SSH_DROP=before request carol "$carol_sid" queue.resume --repo owner/repo --job-id "$job" --revision "$rev6" --action-id drop1; err disconnect herdr_unavailable 16
same_events disconnect "$n"
seen="$n"
(cd "$tmp/repo" && bash "$queue" unhold "$job" --expect-revision "$rev6") >/dev/null   # a change made while the client was away
run bash "$gateway" connect --target carol --session demo --resume "$carol_sid"; ok reconnect
is reconnect --arg s "$carol_sid" '.result.session_id == $s'
request carol "$carol_sid" queue.events --repo owner/repo --after-seq "$seen"; ok reconnect_events
is reconnect_events --argjson s "$seen" '.result.headSeq == ($s + 1) and (.result.events | length == 1) and .result.events[0].seq == ($s + 1)'
request carol "$carol_sid" queue.resume --repo owner/repo --job-id "$job" --revision "$rev6" --action-id drop1; err disconnect_retry_stale stale_revision 31
pass reconnect

# --- running job: a claimed job is refused for every queue action; no event.
(cd "$tmp/repo" && bash "$queue" authorize "$job" --mode AUTO --by local-admin) >/dev/null
claim="$( (cd "$tmp/repo" && bash "$queue" claim "$job" --by scheduler-test) | tr -d '\r')"
[[ "$(job_field "$job" .status)" == claimed ]] || fail "running_setup: $claim"
rev_c="$(job_field "$job" .revision)"; n="$(events)"
request carol "$carol_sid" queue.pause --repo owner/repo --job-id "$job" --revision "$rev_c" --action-id run1; err running_pause job_started 32
request alice "$alice_sid" queue.cancel --repo owner/repo --job-id "$job" --revision "$rev_c" --action-id run2; err running_cancel job_started 32
request carol "$carol_sid" queue.prioritize --repo owner/repo --job-id "$job" --revision "$rev_c" --priority P3 --action-id run3; err running_prioritize job_started 32
same_events running_job "$n"; pass running_job

# --- gateway v1 has no queue operations.
run bash "$gateway" request --contract-version 1 --target alice --session demo --op queue.list --request-id req1; err v1 unknown_operation 11
pass v1_unknown_operation

# --- no second dispatch authority.
remote_events="$(jq -c 'select(.eventId // "" | startswith("rq-"))' "$tmp/queue/events.jsonl")"
[[ -n "$remote_events" ]] || fail no_remote_events
jq -e -s 'all(.type | IN("claimed","released","authorized") | not)' <<<"$remote_events" >/dev/null || fail remote_dispatch_event
[[ "$(jq -r 'select(.type == "claimed") | .eventId // ""' "$tmp/queue/events.jsonl")" != rq-* ]] || fail remote_claim
[[ ! -e "$tmp/scheduler" && ! -e "$tmp/repo/.claude/worktrees/workflow/scheduler" ]] || fail scheduler_dir_created
! grep -nE '\b(claim|release|authorize)\b|factory-scheduler|herdr-remote|develop-issue' "$adapter" >/dev/null || fail adapter_dispatch_reference
pass no_dispatch_authority

# --- audit linkage: both chains valid, queue.* allow/deny/duplicate audited, eventId recomputable.
run bash "$access" audit verify; [[ "$rc" == 0 ]] || fail "audit_verify: $(cat "$tmp/out") $(cat "$tmp/err")"
run bash "$access" audit show; [[ "$rc" == 0 ]] || fail audit_show
for decision in allow deny duplicate; do
  jq -e -s --arg d "$decision" 'any(.op // "" | startswith("queue.")) and any((.op // "" | startswith("queue.")) and .decision == $d)' "$tmp/out" >/dev/null || fail "audit_$decision"
done
jq -e -s 'any(.op == "queue.prioritize" and .action_id == "dbl1" and .decision == "duplicate")' "$tmp/out" >/dev/null || fail audit_duplicate_link
(cd "$tmp/repo" && bash "$queue" verify) | tr -d '\r' | jq -e '.valid == true' >/dev/null || fail queue_verify
for link in alice:enq1 carol:prio1 carol:pause1 carol:resume1 alice:cancel1 carol:dbl1 carol:lost1; do
  eid="$(rq_eid "${link%%:*}" "${link#*:}")"
  [[ "$(jq -r --arg e "$eid" 'select(.eventId == $e) | .eventId' "$tmp/queue/events.jsonl" | grep -c '')" == 1 ]] || fail "audit_event_id $link"
done
pass audit
echo 'test-remote-queue: PASS'
