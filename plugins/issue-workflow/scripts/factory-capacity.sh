#!/usr/bin/env bash
# Factory capacity module, contract issue-workflow-capacity version 1
# (../capacity-contract.md and .json). CLI and library: sourcing defines only
# cap_* functions and CAP_* variables and runs nothing.
#
# Capacity owns budgets, slot pools (build, test, llm), leases, pressure and
# hysteresis state, fairness tickets, provider state and its own audit. The
# scheduler stays the only dispatcher; it consults capacity through `admit`.
# Capacity never calls herdr, never runs a mutating gh, never writes
# recovery/ledger.jsonl, starts no background process and has no polling loop.
#
# Storage (CLAUDE_ISSUE_CAPACITY_DIR, else .claude/worktrees/workflow/capacity/ of
# the main repository, resolved through the git common dir):
#   events.jsonl      source of truth, hash-chained like the scheduler: every line
#                     {schema:1,seq,eventId,type,at,payload,prevHash,hash};
#                     hash = SHA-256 of the `jq -cS 'del(.hash)'` line plus a newline,
#                     the first prevHash is "genesis"
#   events-head.json  {schema,seq,hash} of the last event, written after the log
#   state.json        fold cache {schema,format,revision,seq,hash,budget,budgetHash,
#                     fence,leases,tickets,pressure,providers,adapter,violations}
#   .capacity.lock    the attempt-fence.sh lock; every transaction holds it
#
# Budget: CLAUDE_ISSUE_CAPACITY_BUDGET (default <capacity dir>/budget.json; the
# built-in defaults below when absent; a file is merged over the defaults, its
# providers object replaces the default providers). Fields: cpu (cores), ramMb,
# io (concurrent heavy-I/O units), slots:{build,test,llm}, providers:{<id>:{slots}},
# testWorkers, watermarks:{high,low} (fractions, 0 < low < high <= 1),
# leaseTtlSeconds, perRepoShare (boolean: fair share on/off).
#
# Event types: budget_loaded, ticket_queued, lease_granted, lease_renewed,
# lease_released, lease_expired, lease_reclaimed, pressure_changed,
# provider_paused, provider_resumed, adapter_observed.
#
# Commands (JSON on stdout):
#   budget show | probe | pressure | show [<leaseId>] | log | verify | recover
#   reserve --holder h --class build|test|llm --repo r [--provider p] [--cpu n]
#           [--ram-mb n] [--io n] [--workers n] [--ttl s] [--pid n] [--event-id id]
#   renew <leaseId> --fence f
#   release <leaseId> --fence f [--event-id id]
#   admit --repo r --class build|test|llm [--provider p]   read-only check
#   provider pause|resume <provider> [--reason text] [--event-id id]
# Exits: 0 ok; 3 not_found; 4 {error:"backpressure",reason,retryAfter,ticket}
# (nothing granted); 5 {error:conflict,reason} (stale_fence, event_id_mismatch,
# invalid_transition, lease_expired); 6 lock_timeout|write_failed;
# 7 {error:capacity_corrupt,reason}; 64 usage or {error:invalid_argument,field}.
#
# Policy:
#   unknown metric  an unmeasurable CPU/RAM/I/O metric counts as at the high
#                   watermark; under backpressure only the per-class minimum of one
#                   slot is granted while nothing of that class is held
#   hysteresis      enter backpressure at usage >= high, leave only at usage <= low
#                   with every metric measured; pressure_changed only on transitions
#   fairness        FIFO tickets per class: a request is refused while the older live
#                   tickets of other holders fill the free slots (fifo); a repo
#                   holding >= ceil(slots / waiting repos) is refused while another
#                   repo's older ticket waits (fair_share); llm tickets queue per
#                   provider, so a full or paused provider never blocks another
#   leases          monotonic fence per lease, TTL; recover expires leases past their
#                   TTL and reclaims leases whose --pid no longer exists
#   providers       pause blocks new llm leases of that provider only
#   no overbooking  grants are decided under the lock; the fold records every grant
#                   that exceeded the budget in .violations and verify fails on it
#
# Knobs and ports:
#   CLAUDE_ISSUE_CAPACITY_NOW                  epoch seconds, clock override
#   CLAUDE_ISSUE_CAPACITY_METRICS_FILE         probe override {cpu,ram,io} as usage
#                                              fractions; a missing key or null is unknown
#   CLAUDE_ISSUE_CAPACITY_TEST_HARDWARE        optional adapter, run as
#                                              `bash <path> capacity`, prints
#                                              {schema:1,workers:n,available:bool}; unset =
#                                              local testWorkers only; a failing adapter
#                                              contributes 0 workers (fail closed)
#   CLAUDE_ISSUE_CAPACITY_TICKET_TTL_SECONDS   default 300: a ticket not refreshed by a
#                                              retry within this time no longer waits

CAP_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CAP_FENCE_SCRIPT="$CAP_SCRIPT_DIR/attempt-fence.sh"
CAP_CLASSES='["build","test","llm"]'

CAP_DEFAULT_BUDGET='{"schema":1,"cpu":8,"ramMb":16384,"io":4,"slots":{"build":2,"test":2,"llm":4},
"providers":{"claude":{"slots":4},"codex":{"slots":2}},"testWorkers":4,
"watermarks":{"high":0.85,"low":0.65},"leaseTtlSeconds":1800,"perRepoShare":true}'

# Prints the first invalid budget field, or nothing.
CAP_BUDGET_CHECK='def nonneg: type == "number" and . >= 0 and floor == .;
  def pos: nonneg and . >= 1;
  if (.cpu | pos | not) then "cpu"
  elif (.ramMb | pos | not) then "ramMb"
  elif (.io | nonneg | not) then "io"
  elif (.slots | type) != "object" or ([.slots.build, .slots.test, .slots.llm] | all(nonneg) | not) then "slots"
  elif (.providers | type) != "object"
    or (.providers | to_entries | all((.key | test("^[a-z0-9][a-z0-9_-]{0,31}$")) and (.value.slots | nonneg)) | not) then "providers"
  elif (.testWorkers | nonneg | not) then "testWorkers"
  elif (.watermarks.high | type) != "number" or (.watermarks.low | type) != "number"
    or .watermarks.low <= 0 or .watermarks.low >= .watermarks.high or .watermarks.high > 1 then "watermarks"
  elif (.leaseTtlSeconds | pos | not) then "leaseTtlSeconds"
  elif (.perRepoShare | type) != "boolean" then "perRepoShare"
  else empty end'

# Shared definitions: active leases and the over-budget check of one lease.
CAP_DEFS='def cap_active: [.leases[] | select(.state == "active")];
  def cap_test_capacity($b; $ad): ($b.testWorkers // 0) + (if ($ad.available // false) then ($ad.workers // 0) else 0 end);
  def cap_over($id):
    (.budget // {}) as $b | cap_active as $a | .leases[$id] as $l
    | ([$a[] | select(.class == $l.class)] | length) > ($b.slots[$l.class] // 0)
      or ($a | map(.cpu) | add // 0) > ($b.cpu // 0)
      or ($a | map(.ramMb) | add // 0) > ($b.ramMb // 0)
      or ($a | map(.io) | add // 0) > ($b.io // 0)
      or ($l.class == "llm" and ([$a[] | select(.class == "llm" and .provider == $l.provider)] | length) > ($b.providers[$l.provider].slots // 0))
      or ($l.class == "test" and ([$a[] | select(.class == "test") | .workers] | add // 0) > cap_test_capacity($b; .adapter));'

# The pure fold of the event list into the state.
CAP_FOLD="$CAP_DEFS"'
  reduce .[] as $e ({schema:1, format:"factory-capacity-state", revision:0, seq:0, hash:"genesis",
    budget:null, budgetHash:null, fence:0, leases:{}, tickets:{},
    pressure:{state:"normal", metrics:null, unknown:[], usage:null, at:null},
    providers:{}, adapter:null, violations:[]};
  .seq = $e.seq | .revision = $e.seq | .hash = $e.hash | $e.payload as $p | ($e.at | fromdate) as $t |
  if $e.type == "budget_loaded" then .budget = $p.budget | .budgetHash = $p.hash
  elif $e.type == "ticket_queued" then
    (if .tickets[$p.ticketId] == null then
      .tickets[$p.ticketId] = {ticketId:$p.ticketId, holder:$p.holder, class:$p.class, repo:$p.repo,
        provider:($p.provider // null), order:$e.seq, queuedAt:$e.at}
    else . end)
    | .tickets[$p.ticketId].lastSeenEpoch = $t | .tickets[$p.ticketId].reason = $p.reason
  elif $e.type == "lease_granted" then .fence = ([.fence, $p.lease.fence] | max)
    | .leases[$p.lease.leaseId] = $p.lease
    | (if $p.lease.ticket != null then del(.tickets[$p.lease.ticket]) else . end)
    | (if cap_over($p.lease.leaseId) then .violations += [$p.lease.leaseId] else . end)
  elif .leases[$p.leaseId // ""] != null and ($e.type | test("^lease_")) then
    .leases[$p.leaseId] |= (if .state != "active" then .
      elif $e.type == "lease_renewed" then .expiresAtEpoch = $p.expiresAtEpoch | .updatedAt = $e.at
      elif $e.type == "lease_released" then .state = "released" | .updatedAt = $e.at
      elif $e.type == "lease_expired" then .state = "expired" | .updatedAt = $e.at
      elif $e.type == "lease_reclaimed" then .state = "reclaimed" | .updatedAt = $e.at
      else . end)
  elif $e.type == "pressure_changed" then
    .pressure = {state:$p.state, metrics:$p.metrics, unknown:$p.unknown, usage:$p.usage, at:$e.at}
  elif $e.type == "provider_paused" then .providers[$p.provider] = {state:"paused", reason:($p.reason // null), at:$e.at}
  elif $e.type == "provider_resumed" then .providers[$p.provider] = {state:"active", at:$e.at}
  elif $e.type == "adapter_observed" then .adapter = ($p + {at:$e.at})
  else . end)'

# Pressure with hysteresis. Inputs: $m metrics {cpu,ram,io} (null = unknown),
# $w watermarks, $prev the current pressure state.
CAP_PRESSURE='(["cpu","ram","io"] | map(select($m[.] == null))) as $u
  | ([$m[] | select(. != null)] | max) as $mx
  | (if ($u | length) > 0 then ([$mx // 0, $w.high] | max) else $mx end) as $usage
  | (if $prev == "backpressure" then
       (if ($u | length) == 0 and $usage <= $w.low then "normal" else "backpressure" end)
     elif $usage >= $w.high then "backpressure" else "normal" end) as $next
  | {state:$next, previous:$prev, changed:($next != $prev), metrics:$m, unknown:$u, usage:$usage, watermarks:$w}'

# Admission decision over the state (input). Inputs: $b budget, $r request
# {holder,class,repo,provider,cpu,ramMb,io,workers}, $now, $tt ticket ttl,
# $pressure the effective pressure state.
CAP_DECIDE="$CAP_DEFS"'
  . as $s | cap_active as $a
  | [$a[] | select(.class == $r.class)] as $ac
  | ($b.slots[$r.class] // 0) as $slots
  | [$s.tickets[] | select(.class == $r.class and .lastSeenEpoch + $tt > $now)
      | select(.class != "llm" or (.provider == $r.provider
          and (($s.providers[.provider // ""].state // "active") != "paused")))] as $live
  | ([$live[] | select(.holder == $r.holder and .repo == $r.repo)] | first) as $mine
  | [$live[] | select((.holder == $r.holder and .repo == $r.repo) | not)
      | select($mine == null or .order < $mine.order)] as $older
  | [$a[] | select(.class == "llm" and .provider == $r.provider)] as $ap
  | (if $r.class == "llm" then [$slots - ($ac | length), ($b.providers[$r.provider].slots // 0) - ($ap | length)] | min
     else $slots - ($ac | length) end) as $free
  | ([$live[].repo, $r.repo] | unique | length) as $wrepos
  | (($slots + $wrepos - 1) / $wrepos | floor) as $share
  | ([$ac[] | select(.repo == $r.repo)] | length) as $repoHeld
  | (if ($ac | length) + 1 > $slots then "class_slots"
     elif $pressure == "backpressure" and ($ac | length) > 0 then "pressure"
     elif ($a | map(.cpu) | add // 0) + $r.cpu > $b.cpu then "cpu"
     elif ($a | map(.ramMb) | add // 0) + $r.ramMb > $b.ramMb then "ram"
     elif ($a | map(.io) | add // 0) + $r.io > $b.io then "io"
     elif $r.class == "llm" and (($s.providers[$r.provider].state // "active") == "paused") then "provider_paused"
     elif $r.class == "llm" and ($ap | length) + 1 > ($b.providers[$r.provider].slots // 0) then "provider_slots"
     elif $r.class == "test" and ([$ac[].workers] | add // 0) + $r.workers > cap_test_capacity($b; $s.adapter) then "test_workers"
     elif ($older | length) >= $free then "fifo"
     elif $b.perRepoShare and ([$older[] | select(.repo != $r.repo)] | length) > 0 and $repoHeld >= $share then "fair_share"
     else null end) as $reason
  | (if $reason == null then 0
     else (if ($reason == "cpu" or $reason == "ram" or $reason == "io") then $a
           elif $reason == "provider_slots" then $ap
           elif ($reason == "pressure" or $reason == "provider_paused") then []
           else $ac end)
       | (map(.expiresAtEpoch - $now) | min) as $m
       | if $m == null then 30 elif $m < 1 then 1 else $m end end) as $retry
  | {grant:($reason == null), reason:$reason, retryAfter:$retry, ticket:($mine.ticketId // null),
     pressure:$pressure, fairShare:$share, free:$free}'

cap_jq() { jq "$@" | tr -d '\r'; }

cap_usage() {
  echo 'usage: factory-capacity.sh budget show | probe | pressure | show [<leaseId>] | log | verify | recover | reserve --holder h --class build|test|llm --repo r [--provider p] [--cpu n] [--ram-mb n] [--io n] [--workers n] [--ttl s] [--pid n] [--event-id id] | renew <leaseId> --fence f | release <leaseId> --fence f [--event-id id] | admit --repo r --class build|test|llm [--provider p] | provider pause|resume <provider> [--reason text] [--event-id id]' >&2
  exit 64
}

cap_die() { printf '{"error":"%s"}\n' "$1"; exit "$2"; }
cap_bad() { printf '{"error":"invalid_argument","field":"%s"}\n' "$1"; exit 64; }
cap_conflict() { printf '{"error":"conflict","reason":"%s"}\n' "$1"; exit 5; }

cap_paths() {
  local common root
  if [[ -n "${CLAUDE_ISSUE_CAPACITY_DIR:-}" ]]; then
    CAP_DIR="$CLAUDE_ISSUE_CAPACITY_DIR"
  else
    common="$(git rev-parse --git-common-dir 2>/dev/null)" || return 64
    root="$(cd "$common/.." && pwd -P)" || return 64
    CAP_DIR="$root/.claude/worktrees/workflow/capacity"
  fi
  CAP_LOG="$CAP_DIR/events.jsonl"
  CAP_HEAD="$CAP_DIR/events-head.json"
  CAP_STATE="$CAP_DIR/state.json"
  CAP_BUDGET_FILE="${CLAUDE_ISSUE_CAPACITY_BUDGET:-$CAP_DIR/budget.json}"
  FENCE_RECOVERY="$CAP_DIR"
  FENCE_LOCK="$CAP_DIR/.capacity.lock"
}

cap_config() {
  CAP_NOW="${CLAUDE_ISSUE_CAPACITY_NOW:-$(date -u +%s)}"
  [[ "$CAP_NOW" =~ ^[1-9][0-9]*$ ]] || cap_bad CLAUDE_ISSUE_CAPACITY_NOW
  CAP_TICKET_TTL="${CLAUDE_ISSUE_CAPACITY_TICKET_TTL_SECONDS:-300}"
  [[ "$CAP_TICKET_TTL" =~ ^[1-9][0-9]{0,6}$ ]] || cap_bad CLAUDE_ISSUE_CAPACITY_TICKET_TTL_SECONDS
}

cap_hash_tool() {
  if command -v sha256sum >/dev/null 2>&1; then CAP_HASH=(sha256sum)
  elif command -v shasum >/dev/null 2>&1; then CAP_HASH=(shasum -a 256)
  else return 1; fi
}

cap_sha() { printf '%s\n' "$1" | "${CAP_HASH[@]}" | cut -d' ' -f1; }

cap_valid_holder() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._@:/-]{0,127}$ ]]; }
cap_valid_repo() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$ ]]; }
cap_valid_event_id() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$ ]]; }
cap_valid_lease() { [[ "$1" =~ ^l-[1-9][0-9]{0,15}$ ]]; }
cap_valid_fence() { [[ "$1" =~ ^[1-9][0-9]{0,15}$ ]]; }
cap_valid_class() { [[ "$1" == build || "$1" == test || "$1" == llm ]]; }
cap_valid_provider() { [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,31}$ ]]; }
cap_valid_count() { [[ "$1" =~ ^[0-9]{1,7}$ ]]; }

# Loads and validates the budget into CAP_BUDGET (canonical), CAP_BUDGET_SOURCE
# and CAP_BUDGET_HASH. Exits 64 on an invalid file.
cap_load_budget() {
  local file='{}' field
  CAP_BUDGET_SOURCE=defaults
  if [[ -f "$CAP_BUDGET_FILE" ]]; then
    file="$(cap_jq -c 'if type == "object" then . else error("not an object") end' "$CAP_BUDGET_FILE" 2>/dev/null)" \
      || cap_bad budget
    CAP_BUDGET_SOURCE=file
  fi
  # The file is merged over the defaults; its providers object replaces the defaults.
  CAP_BUDGET="$(cap_jq -cS --argjson d "$CAP_DEFAULT_BUDGET" \
    '. as $f | ($d * $f) | (if ($f | has("providers")) then .providers = $f.providers else . end) | .schema = 1' <<<"$file")"
  field="$(cap_jq -r "$CAP_BUDGET_CHECK" <<<"$CAP_BUDGET")"
  [[ -z "$field" ]] || cap_bad "budget.$field"
  CAP_BUDGET_HASH="$(cap_sha "$CAP_BUDGET")"
}

# Prints the usage fractions {cpu,ram,io}; an unmeasurable metric is null.
cap_metrics() {
  local cpu=null ram=null io=null load n total avail some
  if [[ -n "${CLAUDE_ISSUE_CAPACITY_METRICS_FILE:-}" ]]; then
    cap_jq -c '{cpu:(.cpu // null), ram:(.ram // null), io:(.io // null)}
      | with_entries(if (.value | type) == "number" and .value >= 0 then . else .value = null end)' \
      "$CLAUDE_ISSUE_CAPACITY_METRICS_FILE" 2>/dev/null || echo '{"cpu":null,"ram":null,"io":null}'
    return 0
  fi
  if [[ -r /proc/loadavg ]]; then
    n="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo '')"
    load="$(cut -d' ' -f1 /proc/loadavg 2>/dev/null || true)"
    if [[ "$n" =~ ^[1-9][0-9]*$ && "$load" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
      cpu="$(awk -v l="$load" -v n="$n" 'BEGIN { printf "%.4f", l / n }')"
    fi
  fi
  if [[ -r /proc/meminfo ]]; then
    total="$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo 2>/dev/null || true)"
    avail="$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null || true)"
    if [[ "$total" =~ ^[1-9][0-9]*$ && "$avail" =~ ^[0-9]+$ ]]; then
      ram="$(awk -v t="$total" -v a="$avail" 'BEGIN { u = 1 - a / t; if (u < 0) u = 0; printf "%.4f", u }')"
    fi
  fi
  if [[ -r /proc/pressure/io ]]; then
    some="$(awk '/^some/ { for (i = 1; i <= NF; i++) if ($i ~ /^avg10=/) { sub(/^avg10=/, "", $i); print $i } }' /proc/pressure/io 2>/dev/null || true)"
    if [[ "$some" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
      io="$(awk -v s="$some" 'BEGIN { printf "%.4f", s / 100 }')"
    fi
  fi
  printf '{"cpu":%s,"ram":%s,"io":%s}\n' "$cpu" "$ram" "$io"
}

# Prints the adapter observation {configured,workers,available[,error]}. A failing
# adapter contributes no workers.
cap_adapter() {
  local path="${CLAUDE_ISSUE_CAPACITY_TEST_HARDWARE:-}" out
  if [[ -z "$path" ]]; then
    echo '{"available":false,"configured":false,"workers":0}'
    return 0
  fi
  if out="$(bash "$path" capacity 2>/dev/null)" \
    && out="$(cap_jq -cS 'select(type == "object" and .schema == 1 and (.workers | type) == "number"
          and .workers >= 0 and (.workers | floor) == .workers and (.available | type) == "boolean")
        | {configured:true, workers:.workers, available:.available}' <<<"$out" 2>/dev/null)" \
    && [[ -n "$out" ]]; then
    printf '%s\n' "$out"
  else
    echo '{"available":false,"configured":true,"error":"adapter_failed","workers":0}'
  fi
}

# Re-hashes the whole chain and checks the head. Sets CAP_HEAD_SEQ, CAP_HEAD_HASH
# and, when invalid, CAP_REASON. Returns 0 or 7.
cap_verify() {
  local tmp i n prev expected stored seq hashes=() files=() lines=() meta=() head
  CAP_REASON='' CAP_HEAD_SEQ=0 CAP_HEAD_HASH=genesis
  if [[ ! -f "$CAP_LOG" ]]; then
    [[ ! -f "$CAP_HEAD" ]] || { CAP_REASON=truncated; return 7; }
    return 0
  fi
  [[ -f "$CAP_HEAD" ]] || { CAP_REASON=head_missing; return 7; }
  mapfile -t lines < <(cap_jq -cS 'if type == "object" then del(.hash) else error("not an object") end' "$CAP_LOG" 2>/dev/null; echo "rc=$?")
  [[ "${lines[-1]}" == rc=0 ]] || { CAP_REASON=invalid_json; return 7; }
  unset 'lines[-1]'
  mapfile -t meta < <(cap_jq -r '"\(.seq)\t\(.prevHash)\t\(.hash)"' "$CAP_LOG")
  n="${#lines[@]}"
  (( n > 0 )) || { CAP_REASON=empty_log; return 7; }
  [[ "$(grep -c '' "$CAP_LOG")" == "$n" && "${#meta[@]}" == "$n" ]] || { CAP_REASON=invalid_json; return 7; }
  tmp="$(mktemp -d)"
  for ((i = 0; i < n; i++)); do
    printf '%s\n' "${lines[$i]}" >"$tmp/$i"
    files+=("$i")
  done
  mapfile -t hashes < <(cd "$tmp" && "${CAP_HASH[@]}" "${files[@]}" | cut -d' ' -f1 | tr -d '\\')
  rm -rf "${tmp:?}"
  prev=genesis
  for ((i = 0; i < n; i++)); do
    IFS=$'\t' read -r seq expected stored <<<"${meta[$i]}"
    [[ "$seq" == "$((i + 1))" ]] || { CAP_REASON=seq_gap; return 7; }
    [[ "$expected" == "$prev" ]] || { CAP_REASON=prev_hash; return 7; }
    [[ "$stored" == "${hashes[$i]}" ]] || { CAP_REASON=hash_mismatch; return 7; }
    prev="$stored"
  done
  head="$(cap_jq -r '"\(.seq) \(.hash)"' "$CAP_HEAD" 2>/dev/null)" || { CAP_REASON=head_mismatch; return 7; }
  [[ "$head" == "$n $prev" ]] || { CAP_REASON=head_mismatch; return 7; }
  CAP_HEAD_SEQ="$n" CAP_HEAD_HASH="$prev"
}

cap_verify_or_die() {
  cap_verify || { printf '{"error":"capacity_corrupt","reason":"%s"}\n' "$CAP_REASON"; exit 7; }
}

cap_lock() {
  fence_lock_acquire || cap_die lock_timeout 6
  cap_verify_or_die
}

cap_unlock() { fence_lock_release; }

cap_fold() {
  if [[ -f "$CAP_LOG" ]]; then cap_jq -cs "$CAP_FOLD" "$CAP_LOG"
  else cap_jq -cn "[] | $CAP_FOLD"; fi
}

cap_state_current() {
  [[ -f "$CAP_STATE" ]] || return 1
  [[ "$(cap_jq -r '"\(.seq) \(.hash)"' "$CAP_STATE" 2>/dev/null)" == "$CAP_HEAD_SEQ $CAP_HEAD_HASH" ]]
}

# The state of the verified events: state.json when current, else the fold.
cap_state() {
  if cap_state_current; then cap_jq -c . "$CAP_STATE"; else cap_fold; fi
}

cap_write_file() {
  local tmp
  tmp="$(dirname "$1")/.$(basename "$1").$$"
  printf '%s\n' "$2" >"$tmp" || cap_die write_failed 6
  mv -f "$tmp" "$1" || cap_die write_failed 6
}

# Appends one event {type,eventId?,payload} under the lock. The log is written
# first, then events-head.json, then state.json. Sets CAP_STATE_JSON.
cap_append() {
  local canon hash line tmp seq=$((CAP_HEAD_SEQ + 1))
  canon="$(cap_jq -cS --argjson seq "$seq" --arg prev "$CAP_HEAD_HASH" --argjson now "$CAP_NOW" \
    '{schema:1, seq:$seq, eventId:(.eventId // null), type, at:($now | todate),
      payload:(.payload // {}), prevHash:$prev}' <<<"$1")"
  hash="$(cap_sha "$canon")"
  line="$(cap_jq -cS --arg h "$hash" '. + {hash:$h}' <<<"$canon")"
  tmp="$CAP_DIR/.events.jsonl.$$"
  { if [[ -f "$CAP_LOG" ]]; then cat "$CAP_LOG"; fi; printf '%s\n' "$line"; } >"$tmp" || cap_die write_failed 6
  mv -f "$tmp" "$CAP_LOG" || cap_die write_failed 6
  CAP_HEAD_SEQ="$seq" CAP_HEAD_HASH="$hash"
  cap_write_file "$CAP_HEAD" "{\"schema\":1,\"seq\":$seq,\"hash\":\"$hash\"}"
  CAP_STATE_JSON="$(cap_fold)"
  cap_write_file "$CAP_STATE" "$CAP_STATE_JSON"
}

# Prints the earlier event with that eventId; returns 1 when there is none.
cap_idempotent() {
  local found
  [[ -n "$1" && -f "$CAP_LOG" ]] || return 1
  found="$(cap_jq -c --arg id "$1" 'select(.eventId == $id)' "$CAP_LOG" | head -n 1)"
  [[ -n "$found" ]] || return 1
  printf '%s\n' "$found"
}

# Replays the stored result of the same request, or refuses another payload.
cap_replay() {
  local event="$1" request="$2"
  [[ "$(cap_jq -cS '.payload.request' <<<"$event")" == "$(cap_jq -cS . <<<"$request")" ]] \
    || cap_conflict event_id_mismatch
  cap_jq -c --argjson s "$CAP_STATE_JSON" '
    if .type == "lease_granted" then ($s.leases[.payload.lease.leaseId] // .payload.lease) + {idempotent:true}
    elif .type == "lease_released" then ($s.leases[.payload.leaseId] // {}) + {idempotent:true}
    elif (.type == "provider_paused" or .type == "provider_resumed") then
      {provider:.payload.provider, state:($s.providers[.payload.provider].state // "active"), idempotent:true}
    else {idempotent:true} end' <<<"$event"
  exit 0
}

# Under the lock: appends budget_loaded when the budget changed.
cap_sync_budget_locked() {
  [[ "$(cap_jq -r '.budgetHash // ""' <<<"$CAP_STATE_JSON")" == "$CAP_BUDGET_HASH" ]] && return 0
  cap_append "$(cap_jq -cn --argjson b "$CAP_BUDGET" --arg h "$CAP_BUDGET_HASH" --arg src "$CAP_BUDGET_SOURCE" \
    '{type:"budget_loaded", payload:{budget:$b, hash:$h, source:$src}}')"
}

# Under the lock: appends adapter_observed when the observation changed.
cap_sync_adapter_locked() {
  local observed="$1"
  [[ "$(cap_jq -cS '(.adapter // {available:false,configured:false,workers:0}) | del(.at)' <<<"$CAP_STATE_JSON")" \
    == "$(cap_jq -cS . <<<"$observed")" ]] && return 0
  cap_append "$(cap_jq -cn --argjson a "$observed" '{type:"adapter_observed", payload:$a}')"
}

# Under the lock: expires every active lease past its TTL. Sets CAP_EXPIRED.
cap_expire_locked() {
  local id ids
  CAP_EXPIRED='[]'
  ids="$(cap_jq -r --argjson now "$CAP_NOW" '.leases[] | select(.state == "active" and .expiresAtEpoch <= $now) | .leaseId' <<<"$CAP_STATE_JSON")"
  for id in $ids; do
    cap_append "$(cap_jq -cn --arg id "$id" '{type:"lease_expired", payload:{leaseId:$id, reason:"ttl"}}')"
    CAP_EXPIRED="$(cap_jq -c --arg id "$id" '. + [$id]' <<<"$CAP_EXPIRED")"
  done
}

# Under the lock: computes the pressure of the metrics and records a transition.
# Sets CAP_PRESSURE_JSON.
cap_pressure_locked() {
  local metrics="$1" prev
  prev="$(cap_jq -r '.pressure.state' <<<"$CAP_STATE_JSON")"
  CAP_PRESSURE_JSON="$(cap_jq -cn --argjson m "$metrics" --argjson w "$(cap_jq -c .watermarks <<<"$CAP_BUDGET")" \
    --arg prev "$prev" "$CAP_PRESSURE")"
  if [[ "$(cap_jq -r .changed <<<"$CAP_PRESSURE_JSON")" == true ]]; then
    cap_append "$(cap_jq -c '{type:"pressure_changed", payload:{state, previous, metrics, unknown, usage}}' <<<"$CAP_PRESSURE_JSON")"
  fi
}

# Under the lock: removes temp leftovers and rebuilds a missing or stale state.json.
cap_rebuild_locked() {
  local file
  CAP_REBUILT=false CAP_REMOVED=0
  for file in "$CAP_DIR"/.events.jsonl.* "$CAP_DIR"/.state.json.* "$CAP_DIR"/.events-head.json.*; do
    [[ -e "$file" ]] || continue
    rm -f "${file:?}"
    CAP_REMOVED=$((CAP_REMOVED + 1))
  done
  if [[ -f "$CAP_LOG" ]] && ! cap_state_current; then
    cap_write_file "$CAP_STATE" "$(cap_fold)"
    CAP_REBUILT=true
  fi
}

cap_decide() {
  cap_jq -c --argjson b "$CAP_BUDGET" --argjson r "$1" --argjson now "$CAP_NOW" --argjson tt "$CAP_TICKET_TTL" \
    --arg pressure "$2" "$CAP_DECIDE" <<<"$CAP_STATE_JSON"
}

cap_cmd_reserve() {
  local holder='' class='' repo='' provider='' cpu='' ram=0 io=0 workers='' ttl='' pid='' event_id=''
  local request metrics adapter='' decision event ticket fence lease
  while (( $# > 0 )); do
    case "$1" in
      --holder) (( $# >= 2 )) || cap_usage; holder="$2"; shift 2 ;;
      --class) (( $# >= 2 )) || cap_usage; class="$2"; shift 2 ;;
      --repo) (( $# >= 2 )) || cap_usage; repo="$2"; shift 2 ;;
      --provider) (( $# >= 2 )) || cap_usage; provider="$2"; shift 2 ;;
      --cpu) (( $# >= 2 )) || cap_usage; cpu="$2"; shift 2 ;;
      --ram-mb) (( $# >= 2 )) || cap_usage; ram="$2"; shift 2 ;;
      --io) (( $# >= 2 )) || cap_usage; io="$2"; shift 2 ;;
      --workers) (( $# >= 2 )) || cap_usage; workers="$2"; shift 2 ;;
      --ttl) (( $# >= 2 )) || cap_usage; ttl="$2"; shift 2 ;;
      --pid) (( $# >= 2 )) || cap_usage; pid="$2"; shift 2 ;;
      --event-id) (( $# >= 2 )) || cap_usage; event_id="$2"; shift 2 ;;
      *) cap_usage ;;
    esac
  done
  cap_valid_holder "$holder" || cap_bad holder
  cap_valid_class "$class" || cap_bad class
  cap_valid_repo "$repo" || cap_bad repo
  [[ -z "$event_id" ]] || cap_valid_event_id "$event_id" || cap_bad eventId
  if [[ "$class" == llm ]]; then cap_valid_provider "$provider" || cap_bad provider
  elif [[ -n "$provider" ]]; then cap_valid_provider "$provider" || cap_bad provider; fi
  [[ -n "$cpu" ]] || { if [[ "$class" == llm ]]; then cpu=0; else cpu=1; fi; }
  [[ -n "$workers" ]] || { if [[ "$class" == test ]]; then workers=1; else workers=0; fi; }
  cap_valid_count "$cpu" || cap_bad cpu
  cap_valid_count "$ram" || cap_bad ramMb
  cap_valid_count "$io" || cap_bad io
  cap_valid_count "$workers" || cap_bad workers
  [[ -z "$pid" || "$pid" =~ ^[1-9][0-9]{0,9}$ ]] || cap_bad pid
  cap_load_budget
  [[ -n "$ttl" ]] || ttl="$(cap_jq -r .leaseTtlSeconds <<<"$CAP_BUDGET")"
  [[ "$ttl" =~ ^[1-9][0-9]{0,7}$ ]] || cap_bad ttl
  if [[ "$class" == llm ]]; then
    [[ "$(cap_jq -r --arg p "$provider" '.providers | has($p)' <<<"$CAP_BUDGET")" == true ]] || cap_bad provider
  fi
  request="$(cap_jq -cnS --arg h "$holder" --arg c "$class" --arg r "$repo" --arg p "$provider" \
    --argjson cpu "$cpu" --argjson ram "$ram" --argjson io "$io" --argjson w "$workers" --argjson ttl "$ttl" --arg pid "$pid" \
    '{cmd:"reserve", holder:$h, class:$c, repo:$r, provider:(if $p == "" then null else $p end), cpu:$cpu, ramMb:$ram,
      io:$io, workers:$w, ttl:$ttl, pid:(if $pid == "" then null else ($pid | tonumber) end)}')"
  # Probes and the adapter run outside the lock.
  metrics="$(cap_metrics)"
  [[ "$class" != test ]] || adapter="$(cap_adapter)"
  cap_lock
  CAP_STATE_JSON="$(cap_state)"
  if [[ -n "$event_id" ]] && event="$(cap_idempotent "$event_id")"; then cap_replay "$event" "$request"; fi
  cap_sync_budget_locked
  [[ -z "$adapter" ]] || cap_sync_adapter_locked "$adapter"
  cap_expire_locked
  cap_pressure_locked "$metrics"
  decision="$(cap_decide "$request" "$(cap_jq -r .state <<<"$CAP_PRESSURE_JSON")")"
  ticket="$(cap_jq -r '.ticket // ""' <<<"$decision")"
  if [[ "$(cap_jq -r .grant <<<"$decision")" == true ]]; then
    fence=$(( $(cap_jq -r .fence <<<"$CAP_STATE_JSON") + 1 ))
    lease="$(cap_jq -cn --argjson q "$request" --argjson f "$fence" --argjson now "$CAP_NOW" --arg t "$ticket" \
      '$q | del(.cmd) + {leaseId:"l-\($f)", fence:$f, state:"active", grantedAt:($now | todate),
        updatedAt:($now | todate), expiresAtEpoch:($now + .ttl), ticket:(if $t == "" then null else $t end)}')"
    cap_append "$(cap_jq -cn --argjson q "$request" --argjson l "$lease" --arg id "$event_id" \
      '{type:"lease_granted", eventId:(if $id == "" then null else $id end), payload:{request:$q, lease:$l}}')"
    cap_jq -c --arg id "$(cap_jq -r .leaseId <<<"$lease")" '.leases[$id]' <<<"$CAP_STATE_JSON"
    return 0
  fi
  [[ -n "$ticket" ]] || ticket="t-$((CAP_HEAD_SEQ + 1))"
  cap_append "$(cap_jq -cn --argjson q "$request" --argjson d "$decision" --arg t "$ticket" \
    '{type:"ticket_queued", payload:{ticketId:$t, holder:$q.holder, class:$q.class, repo:$q.repo,
      provider:$q.provider, reason:$d.reason}}')"
  cap_jq -c --arg t "$ticket" '{error:"backpressure", reason, retryAfter, ticket:$t, pressure}' <<<"$decision"
  exit 4
}

# Parses <leaseId> --fence f [--event-id id] into CAP_ARG_*.
cap_lease_args() {
  local allow_event="$1"; shift
  CAP_ARG_LEASE="${1:-}" CAP_ARG_FENCE='' CAP_ARG_EVENT=''
  (( $# >= 1 )) || cap_usage
  shift
  while (( $# > 0 )); do
    case "$1" in
      --fence) (( $# >= 2 )) || cap_usage; CAP_ARG_FENCE="$2"; shift 2 ;;
      --event-id) [[ "$allow_event" == yes ]] && (( $# >= 2 )) || cap_usage; CAP_ARG_EVENT="$2"; shift 2 ;;
      *) cap_usage ;;
    esac
  done
  cap_valid_lease "$CAP_ARG_LEASE" || cap_bad leaseId
  cap_valid_fence "$CAP_ARG_FENCE" || cap_bad fence
  [[ -z "$CAP_ARG_EVENT" ]] || cap_valid_event_id "$CAP_ARG_EVENT" || cap_bad eventId
}

# Sets CAP_RECORD to the lease and checks fence and state; exits 3 or 5.
cap_require_active_lease() {
  CAP_RECORD="$(cap_jq -c --arg id "$1" '.leases[$id] // empty' <<<"$CAP_STATE_JSON")"
  [[ -n "$CAP_RECORD" ]] || cap_die not_found 3
  [[ "$(cap_jq -r .fence <<<"$CAP_RECORD")" == "$2" ]] || cap_conflict stale_fence
  [[ "$(cap_jq -r .state <<<"$CAP_RECORD")" == active ]] || cap_conflict invalid_transition
}

cap_cmd_renew() {
  local ttl expires
  cap_lease_args no "$@"
  cap_lock
  CAP_STATE_JSON="$(cap_state)"
  cap_require_active_lease "$CAP_ARG_LEASE" "$CAP_ARG_FENCE"
  [[ "$(cap_jq -r --argjson now "$CAP_NOW" '.expiresAtEpoch <= $now' <<<"$CAP_RECORD")" == false ]] \
    || cap_conflict lease_expired
  ttl="$(cap_jq -r .ttl <<<"$CAP_RECORD")"
  expires=$((CAP_NOW + ttl))
  cap_append "$(cap_jq -cn --arg id "$CAP_ARG_LEASE" --argjson f "$CAP_ARG_FENCE" --argjson x "$expires" \
    '{type:"lease_renewed", payload:{leaseId:$id, fence:$f, expiresAtEpoch:$x}}')"
  cap_jq -c --arg id "$CAP_ARG_LEASE" '.leases[$id]' <<<"$CAP_STATE_JSON"
}

cap_cmd_release() {
  local request event
  cap_lease_args yes "$@"
  request="$(cap_jq -cnS --arg id "$CAP_ARG_LEASE" --argjson f "$CAP_ARG_FENCE" '{cmd:"release", leaseId:$id, fence:$f}')"
  cap_lock
  CAP_STATE_JSON="$(cap_state)"
  if [[ -n "$CAP_ARG_EVENT" ]] && event="$(cap_idempotent "$CAP_ARG_EVENT")"; then cap_replay "$event" "$request"; fi
  cap_require_active_lease "$CAP_ARG_LEASE" "$CAP_ARG_FENCE"
  cap_append "$(cap_jq -cn --argjson q "$request" --arg id "$CAP_ARG_EVENT" \
    '{type:"lease_released", eventId:(if $id == "" then null else $id end), payload:{request:$q, leaseId:$q.leaseId, fence:$q.fence}}')"
  cap_jq -c --arg id "$CAP_ARG_LEASE" '.leases[$id]' <<<"$CAP_STATE_JSON"
}

# Read-only admission check for the scheduler port: would a default reserve of
# this class and repo be granted now? Writes nothing.
cap_cmd_admit() {
  local repo='' class='' provider='' metrics adapter request prev pressure decision
  while (( $# > 0 )); do
    case "$1" in
      --repo) (( $# >= 2 )) || cap_usage; repo="$2"; shift 2 ;;
      --class) (( $# >= 2 )) || cap_usage; class="$2"; shift 2 ;;
      --provider) (( $# >= 2 )) || cap_usage; provider="$2"; shift 2 ;;
      *) cap_usage ;;
    esac
  done
  cap_valid_repo "$repo" || cap_bad repo
  cap_valid_class "$class" || cap_bad class
  cap_load_budget
  if [[ "$class" == llm ]]; then
    [[ -n "$provider" ]] || provider="$(cap_jq -r '.providers | keys[0] // ""' <<<"$CAP_BUDGET")"
    cap_valid_provider "$provider" || cap_bad provider
  fi
  request="$(cap_jq -cn --arg r "$repo" --arg c "$class" --arg p "$provider" \
    '{holder:"admit:\($r)", class:$c, repo:$r, provider:(if $p == "" then null else $p end),
      cpu:(if $c == "llm" then 0 else 1 end), ramMb:0, io:0, workers:(if $c == "test" then 1 else 0 end)}')"
  metrics="$(cap_metrics)"
  cap_lock
  CAP_STATE_JSON="$(cap_state)"
  cap_unlock
  if [[ "$class" == test ]]; then
    adapter="$(cap_adapter)"
    CAP_STATE_JSON="$(cap_jq -c --argjson a "$adapter" '.adapter = $a' <<<"$CAP_STATE_JSON")"
  fi
  # Read-only view: leases past their TTL no longer count.
  CAP_STATE_JSON="$(cap_jq -c --argjson now "$CAP_NOW" \
    '.leases |= map_values(if .state == "active" and .expiresAtEpoch <= $now then .state = "expired" else . end)' <<<"$CAP_STATE_JSON")"
  prev="$(cap_jq -r .pressure.state <<<"$CAP_STATE_JSON")"
  pressure="$(cap_jq -cn --argjson m "$metrics" --argjson w "$(cap_jq -c .watermarks <<<"$CAP_BUDGET")" \
    --arg prev "$prev" "$CAP_PRESSURE" | cap_jq -r .state)"
  decision="$(cap_decide "$request" "$pressure")"
  if [[ "$(cap_jq -r .grant <<<"$decision")" == true ]]; then
    cap_jq -c --arg r "$repo" --arg c "$class" '{admit:true, repo:$r, class:$c, pressure, free}' <<<"$decision"
    return 0
  fi
  cap_jq -c '{error:"backpressure", reason, retryAfter, ticket:null, pressure}' <<<"$decision"
  exit 4
}

cap_cmd_provider() {
  local action="${1:-}" provider="${2:-}" reason='' event_id='' request event current type
  (( $# >= 2 )) || cap_usage
  shift 2
  while (( $# > 0 )); do
    case "$1" in
      --reason) (( $# >= 2 )) || cap_usage; reason="$2"; shift 2 ;;
      --event-id) (( $# >= 2 )) || cap_usage; event_id="$2"; shift 2 ;;
      *) cap_usage ;;
    esac
  done
  [[ "$action" == pause || "$action" == resume ]] || cap_usage
  cap_valid_provider "$provider" || cap_bad provider
  [[ -z "$event_id" ]] || cap_valid_event_id "$event_id" || cap_bad eventId
  [[ ${#reason} -le 200 ]] || cap_bad reason
  cap_load_budget
  [[ "$(cap_jq -r --arg p "$provider" '.providers | has($p)' <<<"$CAP_BUDGET")" == true ]] || cap_bad provider
  request="$(cap_jq -cnS --arg a "$action" --arg p "$provider" '{cmd:"provider", action:$a, provider:$p}')"
  cap_lock
  CAP_STATE_JSON="$(cap_state)"
  if [[ -n "$event_id" ]] && event="$(cap_idempotent "$event_id")"; then cap_replay "$event" "$request"; fi
  cap_sync_budget_locked
  current="$(cap_jq -r --arg p "$provider" '.providers[$p].state // "active"' <<<"$CAP_STATE_JSON")"
  if [[ "$action" == pause && "$current" != paused ]] || [[ "$action" == resume && "$current" == paused ]]; then
    if [[ "$action" == pause ]]; then type=provider_paused; else type=provider_resumed; fi
    cap_append "$(cap_jq -cn --arg t "$type" --argjson q "$request" --arg r "$reason" --arg id "$event_id" \
      '{type:$t, eventId:(if $id == "" then null else $id end),
        payload:{request:$q, provider:$q.provider, reason:(if $r == "" then null else $r end)}}')"
    cap_jq -c --arg p "$provider" '{provider:$p, state:.providers[$p].state, changed:true,
      held:([.leases[] | select(.state == "active" and .class == "llm" and .provider == $p)] | length)}' <<<"$CAP_STATE_JSON"
  else
    cap_jq -c --arg p "$provider" --arg s "$current" '{provider:$p, state:$s, changed:false,
      held:([.leases[] | select(.state == "active" and .class == "llm" and .provider == $p)] | length)}' <<<"$CAP_STATE_JSON"
  fi
}

cap_cmd_recover() {
  local id ids reclaimed='[]' pid
  cap_load_budget
  cap_lock
  cap_rebuild_locked
  CAP_STATE_JSON="$(cap_state)"
  cap_sync_budget_locked
  cap_expire_locked
  ids="$(cap_jq -r '.leases[] | select(.state == "active" and .pid != null) | "\(.leaseId):\(.pid)"' <<<"$CAP_STATE_JSON")"
  for id in $ids; do
    pid="${id#*:}" id="${id%%:*}"
    kill -0 "$pid" 2>/dev/null && continue
    cap_append "$(cap_jq -cn --arg id "$id" --argjson pid "$pid" '{type:"lease_reclaimed", payload:{leaseId:$id, pid:$pid, reason:"holder_dead"}}')"
    reclaimed="$(cap_jq -c --arg id "$id" '. + [$id]' <<<"$reclaimed")"
  done
  cap_jq -cn --argjson e "$CAP_EXPIRED" --argjson r "$reclaimed" --argjson rebuilt "$CAP_REBUILT" \
    --argjson removed "$CAP_REMOVED" --argjson seq "$CAP_HEAD_SEQ" \
    '{expired:$e, reclaimed:$r, rebuilt:$rebuilt, removedTemp:$removed, seq:$seq}'
}

cap_cmd_probe() {
  local metrics adapter
  cap_load_budget
  metrics="$(cap_metrics)"
  adapter="$(cap_adapter)"
  cap_lock
  CAP_STATE_JSON="$(cap_state)"
  cap_sync_budget_locked
  cap_sync_adapter_locked "$adapter"
  cap_pressure_locked "$metrics"
  cap_jq -c --argjson a "$adapter" '. + {adapter:$a}' <<<"$CAP_PRESSURE_JSON"
}

cap_cmd_verify() {
  local violations
  fence_lock_acquire || cap_die lock_timeout 6
  if ! cap_verify; then
    printf '{"ok":false,"error":"capacity_corrupt","reason":"%s"}\n' "$CAP_REASON"
    exit 7
  fi
  violations="$(cap_fold | cap_jq -c .violations)"
  if [[ "$violations" != '[]' ]]; then
    printf '{"ok":false,"error":"capacity_corrupt","reason":"overbooking","leases":%s}\n' "$violations"
    exit 7
  fi
  printf '{"ok":true,"seq":%s,"hash":"%s","overbooking":false}\n' "$CAP_HEAD_SEQ" "$CAP_HEAD_HASH"
}

cap_main() {
  local cmd="${1:-}"
  command -v jq >/dev/null 2>&1 || cap_usage
  [[ -n "$cmd" ]] || cap_usage
  shift
  # shellcheck source=attempt-fence.sh
  . "$CAP_FENCE_SCRIPT"
  fence_lock_seconds_valid || cap_bad CLAUDE_ISSUE_FENCE_LOCK_SECONDS
  cap_hash_tool || cap_die write_failed 6
  cap_config
  cap_paths || cap_usage
  trap fence_lock_release EXIT
  case "$cmd" in
    budget)
      [[ $# == 1 && "$1" == show ]] || cap_usage
      cap_load_budget
      cap_jq -cn --argjson b "$CAP_BUDGET" --arg src "$CAP_BUDGET_SOURCE" --arg path "$CAP_BUDGET_FILE" --arg h "$CAP_BUDGET_HASH" \
        '{schema:1, source:$src, path:(if $src == "file" then $path else null end), hash:$h, budget:$b}'
      return 0 ;;
  esac
  mkdir -p "$CAP_DIR" || cap_die write_failed 6
  case "$cmd" in
    show)
      (( $# <= 1 )) || cap_usage
      [[ $# == 0 ]] || cap_valid_lease "$1" || cap_bad leaseId
      cap_lock
      CAP_STATE_JSON="$(cap_state)"
      if (( $# == 1 )); then
        CAP_RECORD="$(cap_jq -c --arg id "$1" '.leases[$id] // empty' <<<"$CAP_STATE_JSON")"
        [[ -n "$CAP_RECORD" ]] || cap_die not_found 3
        printf '%s\n' "$CAP_RECORD"
      else
        printf '%s\n' "$CAP_STATE_JSON"
      fi ;;
    log)
      (( $# == 0 )) || cap_usage
      cap_lock
      [[ ! -f "$CAP_LOG" ]] || cap_jq -c . "$CAP_LOG" ;;
    verify) (( $# == 0 )) || cap_usage; cap_cmd_verify ;;
    pressure)
      (( $# == 0 )) || cap_usage
      cap_lock
      cap_state | cap_jq -c '.pressure' ;;
    probe) (( $# == 0 )) || cap_usage; cap_cmd_probe ;;
    reserve) cap_cmd_reserve "$@" ;;
    renew) cap_cmd_renew "$@" ;;
    release) cap_cmd_release "$@" ;;
    admit) cap_cmd_admit "$@" ;;
    provider) cap_cmd_provider "$@" ;;
    recover) (( $# == 0 )) || cap_usage; cap_cmd_recover ;;
    *) cap_usage ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  cap_main "$@"
fi
