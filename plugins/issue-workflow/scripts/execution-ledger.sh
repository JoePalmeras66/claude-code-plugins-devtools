#!/usr/bin/env bash
# Execution ledger of one AUTO run, the resume authority (auto-contract.md).
# CLI and library: sourcing defines only ledger_* functions and LEDGER_*
# variables (plus the fence_* library it builds on) and runs nothing.
# Files below .claude/worktrees/workflow/issue-<issue>/ of the main repository
# (resolved through fence_paths, so linked worktrees reach the same files):
#   recovery/ledger.jsonl       one full snapshot per line, hash-chained
#   recovery/ledger-head.json   {schema,seq,hash}, written after the log
#   recovery/.ledger.lock       FENCE_LOCK, set in the CLI process only
# hash is the SHA-256 of the line printed by `jq -cS 'del(.hash)'`, including
# its newline; the first prevHash is genesis. head is never a stored field of
# its own: --head and --input-head are inputHeadSha, --commit is
# outputCommitSha. The begin record keeps the branch in key.
# begin <issue> --mode AUTO --input-head <sha> --branch <branch>
# transition <issue> [--phase p] [--role r] [--ctx c] [--state s] [--attempt-id a]
#   [--generation n] [--stall-deadline iso|epoch] [--profile-stage s]
#   [--use-fallback [true|false]] [--add-recovery]
# checkpoint <issue> <name> [--key k] [--pr n] [--head sha] [--commit sha] [--evidence ref...]
# heartbeat <issue> --ctx c --attempt-id a --generation n --kind k --stall-deadline iso|epoch
# stalled <issue> --ctx c --attempt-id a --generation n   once per attemptId
# finish <issue> <outcome>
# show <issue>, log <issue>, verify <issue>     read-only
# events <issue>   read-only: one projected line per record with prevState, the
#   completed runs ledger-<runId>.jsonl oldest first, then the current run; all
#   chains are checked before the first line, quarantined files are never read
# guard <issue> <prepare|merge|close>           before an irreversible step
# quarantine <issue>                            moves an invalid ledger aside
# resume <issue> [--pr n]                       reconciles and derives next
# ledger_hook <issue> <command> [args...]       library: no-op without a ledger;
#   a failure prints one stderr line and still returns 0.
# ledger_guard <issue> <step>                   library: 0 without a ledger or
#   when valid, otherwise the JSON of guard and its exit code.
# Exits: 0 ok, 3 no_ledger or not_corrupt, 4 invalid_value or
# invalid_configuration, 5 stale_attempt, 6 lock_timeout, github_transient or
# write_failed (nothing recorded), 7 ledger_corrupt, 64 usage.
# A refused value is never echoed; only the field is named.
# begin, transition and finish call the best-effort hook of notification-hook.sh
# after the write and the unlock; it changes neither stdout nor the exit code.

LEDGER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LEDGER_SCRIPT="$LEDGER_DIR/execution-ledger.sh"
# shellcheck source=attempt-fence.sh
source "$LEDGER_DIR/attempt-fence.sh"

# One source of truth for the record: append validates with it, verify rechecks.
LEDGER_DEFS='
def ledger_keys: ["schema","seq","at","event","checkpoint","key","source","runId","issue","pr","phase","role","ctx","attemptId","generation","startedAt","updatedAt","lastMaterialProgressAt","stallDeadline","state","inputHeadSha","outputCommitSha","evidenceRefs","recoveryCount","profile","finalOutcome","prevHash","hash"];
def deny: test("(^|[/._:-])(ghp_|gho_|ghs_|ghu_|ghr_|github_pat_|glpat-|sk-|xox|AKIA|Bearer)");
def pat($re): type == "string" and test($re) and (deny | not);
def oneof($set): . as $value | any($set[]; . == $value);
def count: type == "number" and . >= 0 and . == floor;
def sha: type == "string" and test("^[0-9a-f]{7,64}$");
def iso: type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$");
def safe: pat("^[A-Za-z0-9._/-]{1,200}$") and (contains("..") | not);
def nullor(f): . == null or f;
def attempt_id: pat("^[A-Za-z0-9._:-]{1,200}$");
def checkpoints: ["plan_accepted","package_complete","merge_complete","verifier_verdict","fixer_handoff","pr_created","ci_passed","merged","issue_closed"];
def phases: ["preflight","selection","planning","packagePlanning","implementation","integration","acceptanceVerification","fix","ciWait","merge","close"];
def key_valid($r):
  if $r.event == "heartbeat" then safe
  elif $r.event == "stalled" then . == "stall_budget_exceeded"
  elif $r.checkpoint == "verifier_verdict" then oneof(["PASS","READY_FOR_CI","FAIL"])
  elif $r.checkpoint == "merge_complete" then . == "final" or sha
  elif $r.checkpoint == "package_complete" then safe
  else nullor(safe) end;
def invalid_field($outcomes):
  . as $r
  | [["at", ($r.at | iso)],
     ["event", ($r.event | oneof(["begin","transition","checkpoint","reconcile","revoke","reopen","finish","heartbeat","stalled"]))],
     ["checkpoint", (if ($r.event | oneof(["checkpoint","reconcile","revoke"])) then ($r.checkpoint | oneof(checkpoints)) else $r.checkpoint == null end)],
     ["key", ($r.key | key_valid($r))],
     ["source", ($r.source | oneof(["local","github"]))],
     ["runId", ($r.runId | type == "string" and test("^[0-9]+-[0-9a-f]+$"))],
     ["issue", ($r.issue | count and . > 0)],
     ["pr", ($r.pr | nullor(count and . > 0))],
     ["phase", ($r.phase | nullor(oneof(phases)))],
     ["role", ($r.role | nullor(pat("^[a-z][a-z0-9:-]{0,63}$")))],
     ["ctx", ($r.ctx | nullor(pat("^[a-z][a-z0-9-]{0,63}$")))],
     ["attemptId", ($r.attemptId | if ($r.event | oneof(["heartbeat","stalled"])) then attempt_id else nullor(attempt_id) end)],
     ["generation", ($r.generation | nullor(count))],
     ["startedAt", ($r.startedAt | iso)],
     ["updatedAt", ($r.updatedAt | iso)],
     ["lastMaterialProgressAt", ($r.lastMaterialProgressAt | iso)],
     ["stallDeadline", ($r.stallDeadline | nullor(iso))],
     ["state", ($r.state | oneof(["running","recovering","paused","stopped","completed"]))],
     ["inputHeadSha", ($r.inputHeadSha | nullor(sha))],
     ["outputCommitSha", ($r.outputCommitSha | nullor(sha))],
     ["evidenceRefs", ($r.evidenceRefs | type == "array" and length <= 16 and all(.[]; safe and (startswith("/") | not)))],
     ["recoveryCount", ($r.recoveryCount | count)],
     ["profile", ($r.profile | (.stage | nullor(pat("^[a-z][a-z0-9_-]{0,31}$"))) and (.useFallback | type == "boolean"))],
     ["finalOutcome", ($r.finalOutcome | nullor(oneof($outcomes)))],
     ["prevHash", ($r.prevHash | . == "genesis" or (sha and length == 64))]]
  | map(select(.[1] | not)) | .[0][0] // null;
def legal($from; $to):
  $from == $to or ([$from, $to] | oneof([["running","recovering"],["recovering","running"],["running","paused"],["running","stopped"],["running","completed"],["recovering","paused"],["recovering","stopped"],["recovering","completed"],["paused","running"],["paused","stopped"],["stopped","running"]]));
def head_reason($head; $seq; $last; $penult):
  (try ($head | fromjson) catch null) as $h
  | if $head == "" then (if $seq == 1 then null else "truncated" end)
    elif ($h | type) != "object" or ($h.seq | type) != "number" then "truncated"
    elif $h.seq == $seq then (if $h.hash == $last then null else "truncated" end)
    elif $h.seq == $seq - 1 then (if $h.hash == $penult then null else "truncated" end)
    else "truncated" end;
def verify_step($line; $outcomes):
  ($line[0:64]) as $computed | ($line[65:]) as $text | (try ($text | fromjson) catch null) as $r
  | if ($r | type) != "object" or ($r | tojson) != $text then .reason = "malformed_line"
    elif ($r | keys_unsorted) != ledger_keys or $r.schema != 1 or ($r.profile | type) != "object"
      or ($r.profile | keys_unsorted) != ["stage","useFallback"] then .reason = "schema"
    elif $r.seq != .seq + 1 then .reason = "seq_gap"
    elif $r.hash != $computed then .reason = "hash_mismatch"
    elif $r.prevHash != (.last // "genesis") then .reason = "chain_break"
    elif .seq > 0 and ($r.runId != .runId or $r.issue != .issue) then .reason = "run_mismatch"
    elif (.seq == 0 and ($r.event != "begin" or $r.state != "running"))
      or (.seq > 0 and ($r.event == "begin" or (legal(.state; $r.state) | not)))
      or ($r.event == "stalled" and any(.stalled[]; . == $r.attemptId)) then .reason = "illegal_transition"
    elif ($r | invalid_field($outcomes)) != null or ($text | utf8bytelength) > 4096 then .reason = "invalid_value"
    else .penult = .last | .last = $r.hash | .seq = $r.seq | .runId = $r.runId | .issue = $r.issue | .state = $r.state
      | .stalled += (if $r.event == "stalled" then [$r.attemptId] else [] end) end;
def ledger_fold:
  . as $all
  | (reduce $all[] as $r ([];
      if ($r.event == "checkpoint" or $r.event == "reconcile") then
        . + [{checkpoint:$r.checkpoint,key:$r.key,head:$r.inputHeadSha,seq:$r.seq}]
      elif $r.event == "revoke" then
        map(select((.checkpoint == $r.checkpoint and .key == $r.key and .head == $r.inputHeadSha) | not))
      else . end)) as $held
  | $all[-1] + {held:$held,
      head:([$all[] | select(.event != "revoke")][-1].inputHeadSha),
      completed:($held | map(.checkpoint) | reduce .[] as $c ([]; if index($c) then . else . + [$c] end)),
      completedPackages:($held | map(select(.checkpoint == "package_complete") | .key) | reduce .[] as $k ([]; if index($k) then . else . + [$k] end)),
      lastSafeCheckpoint:($held | last | .checkpoint)};
def held($c): any(.held[]; .checkpoint == $c);
def same_head($a; $b): ($a | startswith($b)) or ($b | startswith($a));
def resume_ops($cs; $pr):
  . as $fold | $cs.head as $prHead
  | def other: $prHead != null and .head != null and (same_head(.head; $prHead) | not);
    def adopt($c): {event:"reconcile",source:"github",checkpoint:$c,pr:$pr} + (if $prHead != null then {inputHeadSha:$prHead} else {} end);
    ($fold.held | map(select(
        ($cs.prState == "OPEN" and ($fold | held("merged")) and (.checkpoint == "merged" or .checkpoint == "ci_passed"))
        or ($cs.issueState == "OPEN" and .checkpoint == "issue_closed")
        or (.checkpoint == "ci_passed" and other)
        or ($cs.prState == "OPEN" and .checkpoint == "verifier_verdict" and (.key == "PASS" or .key == "READY_FOR_CI") and other)))
      | map({event:"revoke",source:"github",checkpoint:.checkpoint,key:.key,inputHeadSha:.head,pr:$pr}))
    + [if ($fold | held("pr_created") | not) then adopt("pr_created") else empty end,
       if $cs.prState == "MERGED" and ($fold | held("merged") | not) then adopt("merged") else empty end,
       if $cs.issueState == "CLOSED" and ($fold | held("issue_closed") | not) then adopt("issue_closed") else empty end]
  | .[];
def resume_next($cs):
  . as $fold
  | (.held | map(select(.checkpoint == "verifier_verdict")) | last) as $verdict
  | (.held | map(select((.checkpoint == "verifier_verdict" and .key == "FAIL") or .checkpoint == "fixer_handoff")) | last) as $latest
  | if $cs != null and $cs.prState == "CLOSED" then "stop"
    elif $fold.finalOutcome == "completed" then "done"
    elif held("merged") then ({close:"close",cleanup:"cleanup",done:"complete"}[$cs.next // "close"] // "close")
    elif held("ci_passed") then "gate"
    elif held("pr_created") then "ci"
    elif $verdict.key == "PASS" or $verdict.key == "READY_FOR_CI" then "prepare"
    elif $latest != null then (if $latest.checkpoint == "fixer_handoff" then "verify" else "fix" end)
    elif any(.held[]; (.checkpoint == "merge_complete" and .key == "final") or (.checkpoint == "package_complete" and .key == "single")) then "verify"
    elif held("package_complete") or held("merge_complete") or held("plan_accepted") then "implement"
    else (if .state == "paused" then "implement" else "plan" end) end;
'

ledger_jq() { jq "$@" | tr -d '\r'; }

ledger_usage() {
  echo 'usage: execution-ledger.sh begin <issue> --mode AUTO --input-head <sha> --branch <branch> | transition <issue> [--phase p] [--role r] [--ctx c] [--state s] [--attempt-id a] [--generation n] [--stall-deadline t] [--profile-stage s] [--use-fallback [true|false]] [--add-recovery] | checkpoint <issue> <name> [--key k] [--pr n] [--head sha] [--commit sha] [--evidence ref...] | heartbeat <issue> --ctx c --attempt-id a --generation n --kind k --stall-deadline t | stalled <issue> --ctx c --attempt-id a --generation n | finish <issue> <outcome> | show|log|events|verify|quarantine <issue> | guard <issue> <prepare|merge|close> | resume <issue> [--pr n]' >&2
  exit 64
}

ledger_die() { printf '{"error":"%s"}\n' "$1"; exit "$2"; }
ledger_refuse() { printf '{"error":"invalid_value","field":"%s"}\n' "$1"; exit 4; }
ledger_corrupt() { printf '{"error":"ledger_corrupt","reason":"%s"}\n' "$1"; exit 7; }
ledger_lock() { fence_lock_acquire || ledger_die lock_timeout 6; }
ledger_fence() { fence_guard "$1" ledger || exit $?; }
ledger_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

ledger_hash_tool() {
  if command -v sha256sum >/dev/null 2>&1; then LEDGER_HASH=(sha256sum)
  elif command -v shasum >/dev/null 2>&1; then LEDGER_HASH=(shasum -a 256)
  else ledger_die invalid_configuration 4; fi
}

# Sets LEDGER_REASON. Returns 0 when valid, 3 without a ledger, 7 when invalid.
# All canonical forms come from one jq and all hashes from one hash process per
# chunk, so a full verify stays cheap on hosts with slow process creation.
ledger_verify() {
  local tmp rc=0 stored
  LEDGER_REASON=''
  LEDGER_VERDICT=''
  if [[ ! -f "$LEDGER_LOG" ]]; then
    [[ -f "$LEDGER_HEAD" ]] || return 3
    # begin archives the log first, so a kill can leave only the head behind.
    stored="$(ledger_jq -r '.hash // empty' "$LEDGER_HEAD" 2>/dev/null || true)"
    if [[ -n "$stored" ]] && grep -qsF "\"hash\":\"$stored\"" "$FENCE_RECOVERY"/ledger-[0-9]*.jsonl; then return 3; fi
    LEDGER_REASON=truncated
    return 7
  fi
  tmp="$(mktemp -d)"
  ledger_verify_files "$tmp" || rc=$?
  rm -rf "${tmp:?}"
  return "$rc"
}

ledger_verify_files() {
  local tmp="$1" stored=''
  tr -d '\r' <"$LEDGER_LOG" >"$tmp/lines"
  if [[ ! -s "$tmp/lines" ]]; then LEDGER_REASON=truncated; return 7; fi
  ledger_jq -cSR 'try (fromjson | if type == "object" then del(.hash) else null end) catch null' "$tmp/lines" >"$tmp/canon"
  mkdir "$tmp/parts"
  (cd "$tmp/parts" && split -l 1 -a 6 ../canon r && printf '%s\n' r* | xargs -n 400 "${LEDGER_HASH[@]}") \
    | tr -d '\r' | awk '{print $1}' >"$tmp/hashes"
  paste -d ' ' "$tmp/hashes" "$tmp/lines" >"$tmp/joined"
  [[ ! -f "$LEDGER_HEAD" ]] || stored="$(tr -d '\r' <"$LEDGER_HEAD")"
  LEDGER_VERDICT="$(ledger_jq -cRn --arg head "$stored" --argjson outcomes "$LEDGER_OUTCOMES" "$LEDGER_DEFS"'
    reduce inputs as $line ({seq:0,last:null,penult:null,runId:null,issue:null,state:null,reason:null,stalled:[]};
      if .reason then . else verify_step($line; $outcomes) end)
    | if .reason == null then .reason = head_reason($head; .seq; .last; .penult) else . end
    | if .reason then {valid:false,reason:.reason} else {valid:true,seq:.seq,records:.seq} end' "$tmp/joined")"
  # This runs in a || context, so set -e does not stop a failed step: fail closed.
  if [[ -z "$LEDGER_VERDICT" ]]; then LEDGER_REASON=malformed_line; return 7; fi
  LEDGER_REASON="$(ledger_jq -r '.reason // empty' <<<"$LEDGER_VERDICT")"
  [[ -z "$LEDGER_REASON" ]] || return 7
}

# Sets LEDGER_LAST to the last line after checking it against the head.
ledger_tail() {
  local stored='' reason
  LEDGER_LAST="$(tail -n 1 "$LEDGER_LOG" | tr -d '\r')"
  [[ ! -f "$LEDGER_HEAD" ]] || stored="$(tr -d '\r' <"$LEDGER_HEAD")"
  reason="$(ledger_jq -rn --arg line "$LEDGER_LAST" --arg head "$stored" "$LEDGER_DEFS"'
    (try ($line | fromjson) catch null) as $r
    | if ($r | type) != "object" or ($r.seq | type) != "number" then "malformed_line"
      else (head_reason($head; $r.seq; $r.hash; $r.prevHash) // "") end')"
  [[ -z "$reason" ]] || ledger_corrupt "$reason"
}

# Prints the fold; a line jq cannot parse is corrupt.
ledger_fold() {
  ledger_jq -cs "$LEDGER_DEFS"'ledger_fold' "$LEDGER_LOG" 2>/dev/null || ledger_corrupt malformed_line
}

# Builds the next record from LEDGER_LAST (empty: a new run) and LEDGER_OVER
# into LEDGER_LINE. Writes nothing; a refusal exits 4.
ledger_build() {
  local base='null' field hash canon from
  if [[ -n "$LEDGER_LAST" ]]; then
    base="$LEDGER_LAST"
    if [[ "$base" == *'"event":"revoke"'* ]]; then
      # A revoke carries the head it revokes; the run stays on its own head.
      base="$(ledger_jq -c --argjson kept "$(grep -vF '"event":"revoke"' "$LEDGER_LOG" | tail -n 1 | tr -d '\r')" \
        '.inputHeadSha = $kept.inputHeadSha' <<<"$base")"
    fi
  fi
  LEDGER_LINE="$(ledger_jq -c --arg now "$(ledger_now)" --argjson over "$LEDGER_OVER" '
    . as $base
    | ($over | del(.profileStage, .useFallback, .addRecovery)) as $set
    | ((if $base == null then
          {runId:null,issue:null,pr:null,phase:null,role:null,ctx:null,attemptId:null,generation:null,
           startedAt:$now,lastMaterialProgressAt:$now,stallDeadline:null,state:"running",inputHeadSha:null,
           outputCommitSha:null,recoveryCount:0,profile:{stage:null,useFallback:false},finalOutcome:null}
        else $base end) + {event:null,checkpoint:null,key:null,source:"local",evidenceRefs:[]} + $set) as $m
    | {schema:1,seq:(($base.seq // 0) + 1),at:$now,event:$m.event,checkpoint:$m.checkpoint,key:$m.key,
       source:$m.source,runId:$m.runId,issue:$m.issue,pr:$m.pr,phase:$m.phase,role:$m.role,ctx:$m.ctx,
       attemptId:$m.attemptId,generation:$m.generation,startedAt:$m.startedAt,updatedAt:$now,
       lastMaterialProgressAt:(if $m.event == "checkpoint" or $m.event == "heartbeat" then $now else $m.lastMaterialProgressAt end),
       stallDeadline:$m.stallDeadline,state:$m.state,inputHeadSha:$m.inputHeadSha,
       outputCommitSha:$m.outputCommitSha,evidenceRefs:$m.evidenceRefs,
       recoveryCount:($m.recoveryCount + (if $m.event == "reopen" or $over.addRecovery then 1 else 0 end)),
       profile:{stage:(if ($over | has("profileStage")) then $over.profileStage else $m.profile.stage end),
                useFallback:(if ($over | has("useFallback")) then $over.useFallback else $m.profile.useFallback end)},
       finalOutcome:$m.finalOutcome,prevHash:($base.hash // "genesis")}' <<<"$base")"
  field="$(ledger_jq -r --argjson outcomes "$LEDGER_OUTCOMES" "$LEDGER_DEFS"'invalid_field($outcomes) // empty' <<<"$LEDGER_LINE")"
  [[ -z "$field" ]] || ledger_refuse "$field"
  if [[ -n "$LEDGER_LAST" ]]; then
    from="$(ledger_jq -r '.state' <<<"$LEDGER_LAST")"
    ledger_jq -e --arg from "$from" "$LEDGER_DEFS"'legal($from; .state)' <<<"$LEDGER_LINE" >/dev/null || ledger_refuse state
  fi
  canon="$(ledger_jq -cS 'del(.hash)' <<<"$LEDGER_LINE")"
  hash="$(printf '%s\n' "$canon" | "${LEDGER_HASH[@]}" | tr -d '\r' | awk '{print $1}')"
  LEDGER_LINE="$(ledger_jq -c --arg hash "$hash" '. + {hash:$hash}' <<<"$LEDGER_LINE")"
  LEDGER_LINE_HASH="$hash"
  (( ${#LEDGER_LINE} <= 4096 )) || ledger_refuse record
}

# Atomic: a same-directory temp file, the line, mv -f, then the head file, so a
# kill leaves no torn line and at worst a head one record behind.
ledger_write() {
  local temp seq
  seq="$(ledger_jq -r '.seq' <<<"$LEDGER_LINE")"
  temp="$(mktemp "$FENCE_RECOVERY/.ledger.jsonl.XXXXXX")"
  if ! { if [[ -f "$LEDGER_LOG" ]]; then cat "$LEDGER_LOG"; fi; printf '%s\n' "$LEDGER_LINE"; } >"$temp" \
    || ! mv -f "$temp" "$LEDGER_LOG"; then
    rm -f "${temp:?}"
    ledger_die write_failed 6
  fi
  temp="$(mktemp "$FENCE_RECOVERY/.ledger-head.json.XXXXXX")"
  if ! printf '{"schema":1,"seq":%s,"hash":"%s"}\n' "$seq" "$LEDGER_LINE_HASH" >"$temp" \
    || ! mv -f "$temp" "$LEDGER_HEAD"; then
    # The record is durable; the next append repairs a head one behind.
    rm -f "${temp:?}"
  fi
  LEDGER_LAST="$LEDGER_LINE"
  LEDGER_SEQ="$seq"
}

ledger_set_str() { LEDGER_OVER="$(ledger_jq -c --arg k "$1" --arg v "$2" '.[$k] = $v' <<<"$LEDGER_OVER")"; }

ledger_set_int() {
  [[ "$2" =~ ^(0|[1-9][0-9]{0,8})$ ]] || ledger_refuse "$1"
  LEDGER_OVER="$(ledger_jq -c --arg k "$1" --argjson v "$2" '.[$k] = $v' <<<"$LEDGER_OVER")"
}

ledger_set_deadline() {
  ledger_set_str stallDeadline "$1"
  if [[ "$1" =~ ^[0-9]{1,10}$ ]]; then
    LEDGER_OVER="$(ledger_jq -c '.stallDeadline |= (tonumber | todate)' <<<"$LEDGER_OVER")"
  fi
}

ledger_cmd_begin() {
  local issue="$1" mode='' head='' branch='' state rc=0 run resumed=false
  shift
  while (( $# )); do
    (( $# >= 2 )) || ledger_usage
    case "$1" in
      --mode) mode="$2" ;;
      --input-head) head="$2" ;;
      --branch) branch="$2" ;;
      *) ledger_usage ;;
    esac
    shift 2
  done
  [[ -n "$mode" && -n "$head" && -n "$branch" ]] || ledger_usage
  [[ "$mode" == AUTO ]] || ledger_refuse mode
  ledger_fence "$issue"
  ledger_lock
  ledger_verify || rc=$?
  (( rc != 7 )) || ledger_corrupt "$LEDGER_REASON"
  # The new-run record is built first, so that a refusal leaves everything as it is.
  run="$(date -u +%s)-$(printf '%04x%04x' "$RANDOM" "$RANDOM")"
  LEDGER_OVER='{"event":"begin"}'
  ledger_set_str runId "$run"
  ledger_set_int issue "$issue"
  ledger_set_str inputHeadSha "$head"
  ledger_set_str key "$branch"
  LEDGER_LAST=''
  ledger_build
  local line="$LEDGER_LINE" line_hash="$LEDGER_LINE_HASH"
  if (( rc == 0 )); then
    state="$(tail -n 1 "$LEDGER_LOG" | ledger_jq -r '.state')"
    case "$state" in
      running|recovering|paused|stopped)
        ledger_tail
        run="$(ledger_jq -r '.runId' <<<"$LEDGER_LAST")"
        resumed=true
        if [[ "$state" == stopped ]]; then
          LEDGER_OVER='{"event":"reopen","state":"running","finalOutcome":null}'
          ledger_build
          ledger_write
        fi
        ;;
      completed)
        local archive
        archive="$FENCE_RECOVERY/ledger-$(tail -n 1 "$LEDGER_LOG" | ledger_jq -r '.runId').jsonl"
        mv -f "$LEDGER_LOG" "$archive" || ledger_die write_failed 6
        rm -f "${LEDGER_HEAD:?}"
        ;;
    esac
  else
    rm -f "${LEDGER_HEAD:?}"
  fi
  if [[ "$resumed" == false ]]; then
    LEDGER_LINE="$line"
    LEDGER_LINE_HASH="$line_hash"
    ledger_write
  fi
  ledger_jq -cn --arg runId "$run" --argjson resumed "$resumed" '{runId:$runId,resumed:$resumed}'
}

# The commands that append to an existing ledger share this start.
ledger_open_append() {
  ledger_fence "$1"
  ledger_lock
  [[ -f "$LEDGER_LOG" ]] || ledger_die no_ledger 3
  ledger_tail
}

ledger_record() {
  ledger_build
  ledger_write
  ledger_jq -cn --argjson seq "$LEDGER_SEQ" '{recorded:true,seq:$seq}'
}

ledger_cmd_transition() {
  local issue="$1" value
  shift
  LEDGER_OVER='{"event":"transition"}'
  while (( $# )); do
    case "$1" in
      --add-recovery)
        LEDGER_OVER="$(ledger_jq -c '.addRecovery = true' <<<"$LEDGER_OVER")"
        shift
        continue
        ;;
      --use-fallback)
        value=true
        if (( $# >= 2 )) && [[ "$2" != --* ]]; then
          [[ "$2" == true || "$2" == false ]] || ledger_refuse profile
          value="$2"
          shift
        fi
        LEDGER_OVER="$(ledger_jq -c --argjson v "$value" '.useFallback = $v' <<<"$LEDGER_OVER")"
        shift
        continue
        ;;
    esac
    (( $# >= 2 )) || ledger_usage
    case "$1" in
      --phase) ledger_set_str phase "$2" ;;
      --role) ledger_set_str role "$2" ;;
      --ctx) ledger_set_str ctx "$2" ;;
      --state) ledger_set_str state "$2" ;;
      --attempt-id) ledger_set_str attemptId "$2" ;;
      --generation) ledger_set_int generation "$2" ;;
      --profile-stage) ledger_set_str profileStage "$2" ;;
      --stall-deadline) ledger_set_deadline "$2" ;;
      *) ledger_usage ;;
    esac
    shift 2
  done
  ledger_open_append "$issue"
  ledger_record
}

ledger_cmd_checkpoint() {
  local issue="$1" name="${2:-}" duplicate fold rc=0
  (( $# >= 2 )) || ledger_usage
  shift 2
  LEDGER_OVER='{"event":"checkpoint"}'
  ledger_set_str checkpoint "$name"
  while (( $# )); do
    (( $# >= 2 )) || ledger_usage
    case "$1" in
      --key) ledger_set_str key "$2"; shift 2 ;;
      --pr) ledger_set_int pr "$2"; shift 2 ;;
      --head) ledger_set_str inputHeadSha "$2"; shift 2 ;;
      --commit) ledger_set_str outputCommitSha "$2"; shift 2 ;;
      --evidence)
        shift
        while (( $# )) && [[ "$1" != --* ]]; do
          LEDGER_OVER="$(ledger_jq -c --arg v "$1" '.evidenceRefs += [$v]' <<<"$LEDGER_OVER")"
          shift
        done
        ;;
      *) ledger_usage ;;
    esac
  done
  ledger_open_append "$issue"
  # Validate first: a refused value stays refused on a repeat of a held checkpoint.
  ledger_build
  fold="$(ledger_fold)" || rc=$?
  if (( rc != 0 )); then printf '%s\n' "$fold"; exit "$rc"; fi
  duplicate="$(ledger_jq -r --argjson o "$LEDGER_OVER" '
    . as $fold | any(.held[]; .checkpoint == $o.checkpoint and .key == $o.key and .head == ($o.inputHeadSha // $fold.head))' <<<"$fold")"
  if [[ "$duplicate" == true ]]; then
    printf '{"recorded":false,"duplicate":true}\n'
    return 0
  fi
  ledger_write
  ledger_jq -cn --argjson seq "$LEDGER_SEQ" '{recorded:true,seq:$seq}'
}

# Sets LEDGER_OVER for heartbeat and stalled: every option is required.
ledger_liveness_args() {
  local event="$1" ctx='' attempt='' generation='' kind='' deadline=''
  shift
  while (( $# )); do
    (( $# >= 2 )) || ledger_usage
    case "$1" in
      --ctx) ctx="$2" ;;
      --attempt-id) attempt="$2" ;;
      --generation) generation="$2" ;;
      --kind) [[ "$event" == heartbeat ]] || ledger_usage; kind="$2" ;;
      --stall-deadline) [[ "$event" == heartbeat ]] || ledger_usage; deadline="$2" ;;
      *) ledger_usage ;;
    esac
    shift 2
  done
  [[ -n "$ctx" && -n "$attempt" && -n "$generation" ]] || ledger_usage
  [[ "$event" == stalled || ( -n "$kind" && -n "$deadline" ) ]] || ledger_usage
  LEDGER_OVER="{\"event\":\"$event\"}"
  ledger_set_str ctx "$ctx"
  ledger_set_str attemptId "$attempt"
  ledger_set_int generation "$generation"
  if [[ "$event" == heartbeat ]]; then
    ledger_set_str key "$kind"
    ledger_set_deadline "$deadline"
  else
    ledger_set_str key stall_budget_exceeded
  fi
}

ledger_cmd_heartbeat() {
  local issue="$1"
  shift
  ledger_liveness_args heartbeat "$@"
  ledger_open_append "$issue"
  ledger_record
}

ledger_cmd_stalled() {
  local issue="$1" duplicate
  shift
  ledger_liveness_args stalled "$@"
  ledger_open_append "$issue"
  # Validate first: a refused value stays refused on a repeat for the attempt.
  ledger_build
  duplicate="$(ledger_jq -s --argjson o "$LEDGER_OVER" \
    'any(.[]; .event == "stalled" and .attemptId == $o.attemptId)' "$LEDGER_LOG" 2>/dev/null)" \
    || ledger_corrupt malformed_line
  if [[ "$duplicate" == true ]]; then
    printf '{"recorded":false,"duplicate":true}\n'
    return 0
  fi
  ledger_write
  ledger_jq -cn --argjson seq "$LEDGER_SEQ" '{recorded:true,seq:$seq}'
}

ledger_cmd_finish() {
  local issue="$1" outcome="${2:-}" state=stopped
  (( $# == 2 )) || ledger_usage
  [[ "$outcome" != completed ]] || state=completed
  LEDGER_OVER='{"event":"finish"}'
  ledger_set_str finalOutcome "$outcome"
  ledger_set_str state "$state"
  ledger_open_append "$issue"
  ledger_record
}

ledger_cmd_verify() {
  local rc=0
  [[ -f "$LEDGER_LOG" || -f "$LEDGER_HEAD" ]] || ledger_die no_ledger 3
  ledger_lock
  ledger_verify || rc=$?
  (( rc != 3 )) || ledger_die no_ledger 3
  if (( rc == 7 )); then
    ledger_jq -cn --arg reason "$LEDGER_REASON" '{valid:false,reason:$reason}'
    exit 7
  fi
  printf '%s\n' "$LEDGER_VERDICT"
}

# Prints the archived runs, oldest first: by the start second in the runId, then
# by file time for runs of the same second.
ledger_archives() {
  [[ -d "$FENCE_RECOVERY" ]] || return 0
  # shellcheck disable=SC2010  # the names are filtered to one safe pattern
  (cd "$FENCE_RECOVERY" && ls -tr) | { grep -E '^ledger-[0-9]+-[0-9a-f]+\.jsonl$' || true; } | sort -s -t- -k2,2n
}

# Checks one archived run like ledger_verify. begin removes the head of an archived
# run, so its last line stands in; only a completed run is ever archived.
ledger_verify_archive() {
  local LEDGER_LOG="$FENCE_RECOVERY/$1" LEDGER_HEAD tmp rc=0 run="${1#ledger-}" end
  LEDGER_REASON=''
  tmp="$(mktemp -d)"
  LEDGER_HEAD="$tmp/head"
  end="$(tail -n 1 "$LEDGER_LOG" | ledger_jq -c '{seq,hash,runId,state}' 2>/dev/null)" || end=''
  printf '%s\n' "$end" >"$LEDGER_HEAD"
  ledger_verify_files "$tmp" || rc=$?
  rm -rf "${tmp:?}"
  (( rc == 0 )) || return "$rc"
  [[ "$end" == *"\"runId\":\"${run%.jsonl}\""* ]] || { LEDGER_REASON=run_mismatch; return 7; }
  [[ "$end" == *'"state":"completed"'* ]] || { LEDGER_REASON=truncated; return 7; }
}

ledger_cmd_events() {
  local rc=0 name names files=()
  [[ -f "$LEDGER_LOG" || -f "$LEDGER_HEAD" || -n "$(ledger_archives)" ]] || ledger_die no_ledger 3
  ledger_lock
  names="$(ledger_archives)"
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    ledger_verify_archive "$name" || ledger_corrupt "$LEDGER_REASON"
    files+=("$FENCE_RECOVERY/$name")
  done <<<"$names"
  ledger_verify || rc=$?
  (( rc != 7 )) || ledger_corrupt "$LEDGER_REASON"
  (( rc != 0 )) || files+=("$LEDGER_LOG")
  (( ${#files[@]} > 0 )) || ledger_die no_ledger 3
  # A run starts with its only begin record, which has no previous state.
  ledger_jq -cn 'foreach inputs as $r ({state:null,prev:null};
      {state:$r.state,prev:(if $r.event == "begin" then null else .state end)};
      {schema:1,seq:$r.seq,at:$r.at,event:$r.event,runId:$r.runId,issue:$r.issue,pr:$r.pr,ctx:$r.ctx,
       attemptId:$r.attemptId,generation:$r.generation,state:$r.state,prevState:.prev,
       finalOutcome:$r.finalOutcome,hash:$r.hash})' "${files[@]}"
}

ledger_cmd_guard() {
  local step="${1:-}" rc=0 fold
  (( $# == 1 )) || ledger_usage
  [[ "$step" == prepare || "$step" == merge || "$step" == close ]] || ledger_usage
  if [[ ! -f "$LEDGER_LOG" && ! -f "$LEDGER_HEAD" ]]; then printf '{"result":"no_ledger"}\n'; return 0; fi
  ledger_lock
  ledger_verify || rc=$?
  if (( rc == 3 )); then printf '{"result":"no_ledger"}\n'; return 0; fi
  if (( rc == 7 )); then
    ledger_jq -cn --arg reason "$LEDGER_REASON" '{result:"ledger_corrupt",reason:$reason}'
    exit 7
  fi
  if [[ "$step" == prepare ]]; then
    fold="$(ledger_fold)"
    if ledger_jq -e "$LEDGER_DEFS"'held("merged")' <<<"$fold" >/dev/null; then
      printf '{"result":"already_merged"}\n'
      exit 7
    fi
  fi
  printf '{"result":"valid"}\n'
}

ledger_cmd_quarantine() {
  local issue="$1" rc=0 epoch target
  [[ -f "$LEDGER_LOG" || -f "$LEDGER_HEAD" ]] || ledger_die no_ledger 3
  ledger_fence "$issue"
  ledger_lock
  ledger_verify || rc=$?
  (( rc != 3 )) || ledger_die no_ledger 3
  (( rc != 0 )) || ledger_die not_corrupt 3
  epoch="$(date -u +%s)"
  while [[ -e "$FENCE_RECOVERY/ledger-corrupt-$epoch.jsonl" || -e "$FENCE_RECOVERY/ledger-corrupt-$epoch.head.json" ]]; do
    epoch=$((epoch + 1))
  done
  target="$FENCE_RECOVERY/ledger-corrupt-$epoch.jsonl"
  if [[ -f "$LEDGER_LOG" ]]; then mv -f "$LEDGER_LOG" "$target" || ledger_die write_failed 6; fi
  if [[ -f "$LEDGER_HEAD" ]]; then
    mv -f "$LEDGER_HEAD" "$FENCE_RECOVERY/ledger-corrupt-$epoch.head.json" || ledger_die write_failed 6
  fi
  printf '%s\n' "$target"
}

ledger_resume_verify() {
  local rc=0
  ledger_verify || rc=$?
  (( rc != 3 )) || ledger_die no_ledger 3
  if (( rc == 7 )); then
    ledger_jq -cn --arg reason "$LEDGER_REASON" \
      '{action:"technical_recovery",stopReason:"ledger_corrupt",class:"AUTO_TECHNICAL_FAILED",reason:$reason}'
    exit 7
  fi
}

# Prints the highest PR number of the branch of the run, nothing without a PR.
ledger_find_pr() {
  local branch="$1" retries="${CLAUDE_ISSUE_MAX_GH_RETRIES:-3}" attempt output
  local -a repo=()
  [[ "$retries" =~ ^[1-9][0-9]*$ ]] || ledger_die invalid_configuration 4
  [[ -z "${CLAUDE_ISSUE_REPO:-}" ]] || repo=(--repo "$CLAUDE_ISSUE_REPO")
  for ((attempt = 1; attempt <= retries; attempt++)); do
    if output="$(gh pr list "${repo[@]}" --state all --head "$branch" --json number 2>/dev/null)" \
      && output="$(ledger_jq -er 'map(.number) | max // ""' 2>/dev/null <<<"$output")"; then
      printf '%s\n' "$output"
      return 0
    fi
    if (( attempt < retries )); then sleep 1; fi
  done
  ledger_die github_transient 6
}

ledger_cmd_resume() {
  local issue="$1" pr='' cs=null fold ops op branch next reconciled='[]' revoked='[]' pr_json rc=0
  shift
  while (( $# )); do
    (( $# >= 2 )) && [[ "$1" == --pr ]] || ledger_usage
    [[ "$2" =~ ^[1-9][0-9]{0,8}$ ]] || ledger_refuse pr
    pr="$2"
    shift 2
  done
  [[ -f "$LEDGER_LOG" || -f "$LEDGER_HEAD" ]] || ledger_die no_ledger 3
  ledger_lock
  ledger_resume_verify
  fold="$(ledger_fold)"
  branch="$(head -n 1 "$LEDGER_LOG" | ledger_jq -r '.key // empty')"
  # GitHub is asked without the lock: a slow query must not time out the hooks.
  fence_lock_release
  [[ -n "$pr" ]] || pr="$(ledger_jq -r '.pr // empty' <<<"$fold")"
  if [[ -z "$pr" && -n "$branch" ]]; then
    pr="$(ledger_find_pr "$branch")" || rc=$?
    if (( rc != 0 )); then printf '%s\n' "$pr"; exit "$rc"; fi
  fi
  if [[ -n "$pr" ]]; then
    # A failed query never counts as state, whatever its exit code.
    cs="$(bash "$LEDGER_DIR/completion-state.sh" "$issue" "$pr" 2>/dev/null)" || ledger_die github_transient 6
    ledger_jq -e '.prState and .issueState' <<<"$cs" >/dev/null 2>&1 || ledger_die github_transient 6
  fi
  pr_json="${pr:-null}"
  ledger_lock
  ledger_resume_verify
  fold="$(ledger_fold)"
  if [[ "$cs" != null ]]; then
    ops="$(ledger_jq -c --argjson cs "$cs" --argjson pr "$pr_json" "$LEDGER_DEFS"'resume_ops($cs; $pr)' <<<"$fold")"
    if [[ -n "$ops" ]]; then
      ledger_fence "$issue"
      ledger_tail
      while IFS= read -r op; do
        LEDGER_OVER="$op"
        ledger_build
        ledger_write
      done <<<"$ops"
      reconciled="$(ledger_jq -cs 'map(select(.event == "reconcile") | .checkpoint)' <<<"$ops")"
      revoked="$(ledger_jq -cs 'map(select(.event == "revoke") | .checkpoint)' <<<"$ops")"
      fold="$(ledger_fold)"
    fi
  fi
  next="$(ledger_jq -r --argjson cs "$cs" "$LEDGER_DEFS"'resume_next($cs)' <<<"$fold")"
  ledger_jq -c --arg next "$next" --argjson cs "$cs" --argjson pr "$pr_json" \
    --argjson reconciled "$reconciled" --argjson revoked "$revoked" "$LEDGER_DEFS"'
    . as $fold
    | {runId,
       action:(if $next == "stop" or $next == "done" then $next else "resume" end),
       next:$next,lastSafeCheckpoint,completed,completedPackages,
       pr:($pr // $fold.pr),head:($cs.head // $fold.head),
       reconciled:$reconciled,revoked:$revoked,
       skip:([if held("pr_created") then "pr_create" else empty end,
              if held("merged") then "merge" else empty end,
              if held("issue_closed") then "close" else empty end]),
       class:"AUTO_RECOVERABLE"}
    + (if .state == "paused" then {paused:(if .ctx == null then [] else [.ctx] end)} else {} end)
    + (if $next == "stop" then {stopReason:"merge_failed"} else {} end)' <<<"$fold"
}

# Best-effort notification after the record is durable. The lock is released first:
# the service reads `events`, which takes the same lock. Never fails.
ledger_notify() {
  fence_lock_release
  [[ -f "$LEDGER_DIR/notification-hook.sh" ]] || return 0
  # shellcheck source=notification-hook.sh
  . "$LEDGER_DIR/notification-hook.sh" || return 0
  notify_hook "${FENCE_WORKFLOW%/*}" ledger "$1" || return 0
}

ledger_main() {
  local cmd="${1:-}" issue="${2:-}"
  case "$cmd" in
    begin|transition|checkpoint|heartbeat|stalled|finish|show|log|events|verify|guard|quarantine|resume) ;;
    *) ledger_usage ;;
  esac
  [[ "$issue" =~ ^[1-9][0-9]{0,8}$ ]] || ledger_usage
  command -v jq >/dev/null 2>&1 || ledger_usage
  case "$cmd" in
    show|log|events|verify|quarantine) (( $# == 2 )) || ledger_usage ;;
  esac
  fence_lock_seconds_valid || ledger_die invalid_configuration 4
  fence_paths "$issue" || ledger_usage
  FENCE_LOCK="$FENCE_RECOVERY/.ledger.lock"
  LEDGER_LOG="$FENCE_RECOVERY/ledger.jsonl"
  LEDGER_HEAD="$FENCE_RECOVERY/ledger-head.json"
  LEDGER_OUTCOMES="$(ledger_jq -ce '[.classes[].finalOutcome | strings] + ["completed"] | unique' \
    "$LEDGER_DIR/../failure-taxonomy.json" 2>/dev/null)" || ledger_die invalid_configuration 4
  ledger_hash_tool
  trap fence_lock_release EXIT
  shift 2
  case "$cmd" in
    begin) ledger_cmd_begin "$issue" "$@" ;;
    transition) ledger_cmd_transition "$issue" "$@" ;;
    checkpoint) ledger_cmd_checkpoint "$issue" "$@" ;;
    heartbeat) ledger_cmd_heartbeat "$issue" "$@" ;;
    stalled) ledger_cmd_stalled "$issue" "$@" ;;
    finish) ledger_cmd_finish "$issue" "$@" ;;
    show)
      [[ -f "$LEDGER_LOG" ]] || ledger_die no_ledger 3
      ledger_fold
      ;;
    log)
      [[ -f "$LEDGER_LOG" ]] || ledger_die no_ledger 3
      tr -d '\r' <"$LEDGER_LOG"
      ;;
    events) ledger_cmd_events ;;
    verify) ledger_cmd_verify ;;
    guard) ledger_cmd_guard "$@" ;;
    quarantine) ledger_cmd_quarantine "$issue" ;;
    resume) ledger_cmd_resume "$issue" "$@" ;;
  esac
  case "$cmd" in
    begin|transition|finish) ledger_notify "$issue" ;;
  esac
}

# Runs the CLI in its own process, so FENCE_LOCK of the caller stays untouched.
# <command> [args...]: the issue goes behind the command, as in the CLI.
ledger_hook() {
  local issue="$1" command="${2:-}" rc=0
  shift 2 || return 0
  ( fence_paths "$issue" && [[ -f "$FENCE_RECOVERY/ledger.jsonl" ]] ) 2>/dev/null || return 0
  bash "$LEDGER_SCRIPT" "$command" "$issue" "$@" >/dev/null 2>&1 || rc=$?
  (( rc == 0 )) || echo "execution-ledger: $command of issue $issue failed with exit $rc; resume reconciles it" >&2
  return 0
}

ledger_guard() {
  local output rc=0
  output="$(bash "$LEDGER_SCRIPT" guard "$@" 2>/dev/null)" || rc=$?
  (( rc == 0 )) && return 0
  printf '%s\n' "$output"
  return "$rc"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  ledger_main "$@"
fi
