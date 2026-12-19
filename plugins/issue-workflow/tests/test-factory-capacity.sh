#!/usr/bin/env bash
# Factory capacity module (scripts/factory-capacity.sh, contract
# issue-workflow-capacity version 1): contract md/json consistency with the
# script, budget defaults and validation, separate slot pools, CPU/RAM/I/O/
# provider/test-worker exhaustion, unknown-metric policy, hysteresis, FIFO and
# fair share, leases (TTL, fence), backpressure, idempotent --event-id replay,
# crash release, provider pause/resume, the optional test-hardware adapter,
# chain and overbooking verify, contention, and a grep guard. Offline: every
# case runs in its own subshell with its own temp capacity dir
# (CLAUDE_ISSUE_CAPACITY_DIR), clock (CLAUDE_ISSUE_CAPACITY_NOW) and metrics
# (CLAUDE_ISSUE_CAPACITY_METRICS_FILE); the real capacity dir is never touched.
# Each case prints "pass: <label>" or "fail: <label>"; any failure makes the
# file exit non-zero. Concurrency waits on background pids; no sleep, no polling.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
cap_script="$plugin_root/scripts/factory-capacity.sh"
contract="$plugin_root/capacity-contract.json"
contract_md="$plugin_root/capacity-contract.md"
adapter_example="$plugin_root/examples/capacity/test-hardware-adapter.sh"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
tmp="$(fixture_tmpdir factory-capacity)"
trap 'rm -rf "${tmp:?}"' EXIT
NOW=1800000000

die() { printf '%s\n' "$*" >&2; exit 1; }

# new_case <name>: a fresh capacity dir, budget file, metrics file (all low) and clock.
new_case() {
  D="$tmp/$1"
  mkdir -p "$D"
  export CLAUDE_ISSUE_CAPACITY_DIR="$D/cap"
  export CLAUDE_ISSUE_CAPACITY_BUDGET="$D/budget.json"
  export CLAUDE_ISSUE_CAPACITY_METRICS_FILE="$D/metrics.json"
  export CLAUDE_ISSUE_CAPACITY_NOW="$NOW"
  unset CLAUDE_ISSUE_CAPACITY_TEST_HARDWARE
  metrics '{"cpu":0.1,"ram":0.1,"io":0.1}'
}
metrics() { printf '%s\n' "$1" >"$CLAUDE_ISSUE_CAPACITY_METRICS_FILE"; }
# budget [<override json>]: the test budget (TTL 600) merged with the override.
budget() {
  local o="${1:-}"
  [[ -n "$o" ]] || o='{}'
  jq -cn --argjson o "$o" '{cpu:8, ramMb:16384, io:4, slots:{build:2,test:2,llm:4},
    providers:{claude:{slots:4},codex:{slots:2}}, testWorkers:4,
    watermarks:{high:0.85,low:0.65}, leaseTtlSeconds:600, perRepoShare:true} * $o' >"$CLAUDE_ISSUE_CAPACITY_BUDGET"
}
# c <args...>: one capacity process; sets rc, out and err.
c() {
  rc=0
  bash "$cap_script" "$@" >"$D/out" 2>"$D/err" || rc=$?
  out="$(tr -d '\r' <"$D/out")"
  err="$(tr -d '\r' <"$D/err")"
}
want() { [[ "$rc" -eq "$1" ]] || die "expected exit $1, got $rc: $out $err"; }
json() { jq -e "$1" <<<"$out" >/dev/null || die "json mismatch $1: $out"; }
check() { want "$1"; json "$2"; }
val() { jq -r "$1" <<<"$out" | tr -d '\r'; }
# etype <type>: number of events of that type.
etype() {
  [[ -f "$CLAUDE_ISSUE_CAPACITY_DIR/events.jsonl" ]] || { echo 0; return; }
  jq -r --arg t "$1" 'select(.type == $t) | .type' "$CLAUDE_ISSUE_CAPACITY_DIR/events.jsonl" | grep -c '' || true
}
loglines() {
  if [[ -f "$CLAUDE_ISSUE_CAPACITY_DIR/events.jsonl" ]]; then grep -c '' "$CLAUDE_ISSUE_CAPACITY_DIR/events.jsonl" || true; else echo 0; fi
}
# grant <args...>: reserve that must succeed; sets lease and fence.
grant() {
  c reserve "$@"
  check 0 '.state == "active" and (.leaseId | startswith("l-"))'
  lease="$(val .leaseId)" fence="$(val .fence)"
}
# refuse <reason> <args...>: reserve that must exit 4 with that reason and grant nothing.
refuse() {
  local reason="$1" before
  shift
  before="$(etype lease_granted)"
  c reserve "$@"
  want 4
  jq -e --arg r "$reason" '.error == "backpressure" and .reason == $r and (.retryAfter | type == "number" and . >= 1)
    and (.ticket | type == "string")' <<<"$out" >/dev/null || die "expected backpressure $reason: $out"
  [[ "$(etype lease_granted)" == "$before" ]] || die "backpressure granted a lease: $out"
}
code_lines() { grep -vE '^[[:space:]]*#' "$cap_script"; }

case_syntax() { bash -n "$cap_script" || die 'bash -n failed'; [[ -x "$cap_script" ]] || die 'not executable'; }

case_source_inert() {
  local result
  result="$(cd "$tmp" && env -i PATH="$PATH" bash --norc --noprofile -c '
    before_f="$(declare -F | cut -d" " -f3)"; before_v="$(compgen -v)"
    . "$1"
    after_f="$(declare -F | cut -d" " -f3)"; after_v="$(compgen -v)"
    comm -13 <(sort <<<"$before_f") <(sort <<<"$after_f") | grep -v "^cap_" || true
    comm -13 <(sort <<<"$before_v") <(sort <<<"$after_v") | grep -vE "^(CAP_|before_|after_|BASH_|_$)" || true
    [[ -o errexit ]] && echo errexit-set
    true' _ "$cap_script")"
  [[ -z "$result" ]] || die "sourcing defined or ran more: $result"
}

case_contract() {
  local json_types script_types md_types code type json_cmds script_cmds json_exits script_exits json_reasons script_reasons
  jq -e '.contract == "issue-workflow-capacity" and .version == 1 and .prose == "capacity-contract.md"
    and .script == "scripts/factory-capacity.sh" and .ports.test_hardware.env == "CLAUDE_ISSUE_CAPACITY_TEST_HARDWARE"
    and .ports.test_hardware.optional == true and .storage.dir_override_env == "CLAUDE_ISSUE_CAPACITY_DIR"
    and .budget.file_env == "CLAUDE_ISSUE_CAPACITY_BUDGET"' "$contract" >/dev/null \
    || die 'contract name, version, script or ports'
  grep -q '^contract: issue-workflow-capacity$' "$contract_md" || die 'md contract name'
  grep -q '^version: 1$' "$contract_md" || die 'md not version 1'
  head -n 2 "$cap_script" | grep -q 'issue-workflow-capacity version 1$' || die 'script header not version 1'
  code="$(code_lines)"
  # Event types: json == script header == md table, and every type is emitted by the code.
  json_types="$(jq -r '.event.types | keys[]' "$contract" | tr -d '\r' | sort)"
  script_types="$(sed -n '/^# Event types:/,/^#$/p' "$cap_script" | sed 's/^# Event types://; s/^#//' \
    | tr ',.' '\n\n' | tr -d ' ' | grep -E '^[a-z_]+$' | sort)"
  md_types="$(awk '/^## Events/{on=1; next} /^## /{on=0} on' "$contract_md" | sed -nE 's/^\| `([a-z_]+)` \|.*/\1/p' | sort)"
  [[ -n "$json_types" && "$json_types" == "$script_types" ]] || die "event types json/script differ: $json_types / $script_types"
  [[ "$json_types" == "$md_types" ]] || die "event types json/md differ: $json_types / $md_types"
  for type in $json_types; do
    grep -qE "(\"|=)$type(\"|\$|;|[[:space:]])" <<<"$code" || die "event type $type not emitted by the script"
  done
  # Commands: json == the cap_main dispatch, and every command has an md row.
  json_cmds="$(jq -r '.commands | keys[] | split(" ")[0]' "$contract" | tr -d '\r' | sort -u)"
  script_cmds="$(sed -n '/^cap_main()/,/^}/p' "$cap_script" | sed -nE 's/^[[:space:]]+([a-z]+)\).*/\1/p' | sort -u)"
  [[ -n "$json_cmds" && "$json_cmds" == "$script_cmds" ]] || die "commands json/script differ: $json_cmds / $script_cmds"
  for type in $(jq -r '.commands | keys[]' "$contract" | tr -d '\r' | tr ' ' '_'); do
    grep -qF "| \`${type//_/ }" "$contract_md" || die "md lacks command ${type//_/ }"
  done
  # Exit codes: json == every code the script can exit with, and each has an md row.
  json_exits="$(jq -r '.exit_codes | keys[]' "$contract" | tr -d '\r' | sort -n)"
  script_exits="$(grep -oE '(exit|cap_die [a-z_]+) [0-9]+' <<<"$code" | awk '{print $NF}' | sort -nu)"
  [[ -n "$json_exits" && "$json_exits" == "$script_exits" ]] || die "exit codes json/script differ: $json_exits / $script_exits"
  for type in $json_exits; do
    grep -q "^| $type |" "$contract_md" || die "md lacks exit code $type"
  done
  # Backpressure reasons in decision order.
  json_reasons="$(jq -r '.backpressure_reasons[]' "$contract" | tr -d '\r')"
  script_reasons="$(sed -n '/^CAP_DECIDE=/,/^cap_jq()/p' "$cap_script" | grep -oE 'then "[a-z_]+"' | sed -E 's/then "(.*)"/\1/')"
  [[ -n "$json_reasons" && "$json_reasons" == "$script_reasons" ]] || die "backpressure reasons differ: $json_reasons / $script_reasons"
  for type in $json_reasons; do grep -q "\`$type\`" "$contract_md" || die "md lacks reason $type"; done
  # Conflict reasons are the ones the script raises.
  [[ "$(jq -r '.conflict_reasons[]' "$contract" | tr -d '\r' | sort)" \
    == "$(grep -oE 'cap_conflict [a-z_]+' <<<"$code" | awk '{print $2}' | sort -u)" ]] || die 'conflict reasons differ'
  # Default budget: json == the script's built-in defaults.
  new_case contract
  rm -f "$CLAUDE_ISSUE_CAPACITY_BUDGET"
  c budget show
  want 0
  jq -e --argjson d "$(jq -c '.budget.defaults' "$contract")" '(.budget | del(.schema)) == $d' <<<"$out" >/dev/null \
    || die "default budget differs from the contract: $out"
}

case_budget() {
  new_case budget
  rm -f "$CLAUDE_ISSUE_CAPACITY_BUDGET"
  c budget show
  check 0 '.source == "defaults" and .path == null and .budget.slots == {build:2,test:2,llm:4}
    and .budget.providers.codex.slots == 2 and .budget.watermarks.high == 0.85 and (.hash | length) == 64'
  printf '%s\n' '{"slots":{"build":1},"providers":{"claude":{"slots":1}}}' >"$CLAUDE_ISSUE_CAPACITY_BUDGET"
  c budget show
  check 0 '.source == "file" and .budget.slots == {build:1,test:2,llm:4} and (.budget.providers | keys) == ["claude"]'
  printf '%s\n' '{"watermarks":{"high":0.5,"low":0.6}}' >"$CLAUDE_ISSUE_CAPACITY_BUDGET"
  c budget show
  check 64 '.error == "invalid_argument" and .field == "budget.watermarks"'
  printf '%s\n' '{"cpu":0}' >"$CLAUDE_ISSUE_CAPACITY_BUDGET"
  c budget show
  check 64 '.field == "budget.cpu"'
  printf '%s\n' '{"providers":{"Bad Id":{"slots":1}}}' >"$CLAUDE_ISSUE_CAPACITY_BUDGET"
  c budget show
  check 64 '.field == "budget.providers"'
  printf '%s\n' '[1]' >"$CLAUDE_ISSUE_CAPACITY_BUDGET"
  c budget show
  check 64 '.field == "budget"'
  [[ ! -e "$CLAUDE_ISSUE_CAPACITY_DIR" ]] || die 'budget show created the capacity dir'
  # A changed budget is recorded once by the next mutating command.
  budget
  grant --holder a --class build --repo r
  grant --holder b --class llm --repo r --provider claude
  [[ "$(etype budget_loaded)" == 1 ]] || die 'budget_loaded not recorded exactly once'
  budget '{"slots":{"build":3}}'
  grant --holder c --class build --repo r
  [[ "$(etype budget_loaded)" == 2 ]] || die 'changed budget not recorded'
}

case_usage() {
  new_case usage
  budget
  c; want 64
  c frobnicate; want 64
  c reserve --holder a --class gpu --repo r; check 64 '.field == "class"'
  c reserve --holder a --class llm --repo r; check 64 '.field == "provider"'
  c reserve --holder a --class llm --repo r --provider gemini; check 64 '.field == "provider"'
  c reserve --holder 'a b' --class build --repo r; check 64 '.field == "holder"'
  c reserve --holder a --class build --repo r --cpu x; check 64 '.field == "cpu"'
  c renew l-1 --fence abc; check 64 '.field == "fence"'
  c show nope; check 64 '.field == "leaseId"'
  c provider pause gemini; check 64 '.field == "provider"'
  [[ "$(loglines)" == 0 ]] || die 'invalid arguments wrote events'
}

case_separate_pools() {
  new_case pools
  budget '{"slots":{"build":1,"test":1,"llm":1}}'
  grant --holder a --class build --repo r
  [[ "$fence" == 1 && "$lease" == l-1 ]] || die "first lease l-1 fence 1: $out"
  jq -e '.expiresAtEpoch == 1800000600 and .cpu == 1 and .workers == 0 and .pid == null' <<<"$out" >/dev/null || die "lease record: $out"
  refuse class_slots --holder b --class build --repo r
  json '.retryAfter == 600 and .pressure == "normal"'
  grant --holder c --class test --repo r
  grant --holder d --class llm --repo r --provider claude
  jq -e '.cpu == 0 and .provider == "claude"' <<<"$out" >/dev/null || die "llm lease: $out"
  refuse class_slots --holder e --class llm --repo r --provider codex
  refuse class_slots --holder f --class test --repo r
  [[ "$(etype lease_granted)" == 3 && "$(etype ticket_queued)" == 3 ]] || die 'grants or tickets miscounted'
}

case_dimensions() {
  new_case dimensions
  budget '{"cpu":2,"ramMb":1000,"io":1,"slots":{"build":4,"test":4}}'
  grant --holder a --class build --repo r --cpu 2
  refuse cpu --holder b --class test --repo r --cpu 1
  c release "$lease" --fence "$fence"; check 0 '.state == "released"'
  grant --holder a --class build --repo r --cpu 0 --ram-mb 1000
  refuse ram --holder b --class test --repo r --cpu 0 --ram-mb 1
  c release "$lease" --fence "$fence"; want 0
  grant --holder a --class build --repo r --cpu 0 --io 1
  refuse io --holder b --class test --repo r --cpu 0 --io 1
  c release "$lease" --fence "$fence"; want 0
  grant --holder b --class test --repo r --cpu 2 --ram-mb 1000 --io 1
}

case_provider_slots() {
  new_case provider-slots
  budget
  grant --holder x1 --class llm --repo r --provider codex
  grant --holder x2 --class llm --repo r --provider codex
  refuse provider_slots --holder x3 --class llm --repo r --provider codex
  # A full provider never blocks another provider: its tickets queue per provider.
  grant --holder y1 --class llm --repo r --provider claude
  grant --holder y2 --class llm --repo r2 --provider claude
}

case_test_workers_adapter() {
  new_case adapter
  budget '{"testWorkers":1,"slots":{"test":4}}'
  grant --holder t1 --class test --repo r
  local t1="$lease" f1="$fence"
  refuse test_workers --holder t2 --class test --repo r
  [[ "$(etype adapter_observed)" == 0 ]] || die 'adapter unset still recorded an observation'
  export CLAUDE_ISSUE_CAPACITY_TEST_HARDWARE="$adapter_example"
  export CLAUDE_ISSUE_CAPACITY_ADAPTER_WORKERS=2 CLAUDE_ISSUE_CAPACITY_ADAPTER_AVAILABLE=false
  refuse test_workers --holder t2 --class test --repo r
  CLAUDE_ISSUE_CAPACITY_ADAPTER_AVAILABLE=true
  grant --holder t2 --class test --repo r
  local t2="$lease" f2="$fence"
  c show
  check 0 '.adapter.configured == true and .adapter.available == true and .adapter.workers == 2'
  refuse test_workers --holder t3 --class test --repo r --workers 2
  # A failing adapter contributes 0 workers (fail closed) and is no error.
  export CLAUDE_ISSUE_CAPACITY_ADAPTER_FAIL=1
  refuse test_workers --holder t3 --class test --repo r
  c show
  check 0 '.adapter.error == "adapter_failed" and .adapter.workers == 0 and .adapter.available == false'
  c probe
  check 0 '.adapter.error == "adapter_failed"'
  grant --holder b1 --class build --repo r
  c release "$t1" --fence "$f1"; want 0
  c release "$t2" --fence "$f2"; want 0
  grant --holder t3 --class test --repo r
}

case_unknown_metric() {
  new_case unknown
  budget
  metrics '{"cpu":0.1,"ram":0.1}'
  c probe
  check 0 '.state == "backpressure" and .unknown == ["io"] and .usage == 0.85 and .changed == true'
  grant --holder a --class build --repo r
  refuse pressure --holder b --class build --repo r
  # The minimum of one slot per class: test and llm still get one each.
  grant --holder c --class test --repo r
  grant --holder d --class llm --repo r --provider claude
  refuse pressure --holder e --class llm --repo r --provider claude
  # Missing metrics file: everything unknown.
  export CLAUDE_ISSUE_CAPACITY_METRICS_FILE="$D/missing.json"
  c probe
  check 0 '.state == "backpressure" and (.unknown | sort) == ["cpu","io","ram"]'
}

case_hysteresis() {
  new_case hysteresis
  budget
  metrics '{"cpu":0.9,"ram":0.1,"io":0.1}'
  c probe; check 0 '.state == "backpressure" and .changed == true'
  metrics '{"cpu":0.7,"ram":0.1,"io":0.1}'
  c probe; check 0 '.state == "backpressure" and .changed == false'
  metrics '{"cpu":0.6,"ram":0.6}'
  c probe; check 0 '.state == "backpressure" and .changed == false and .unknown == ["io"]'
  metrics '{"cpu":0.6,"ram":0.6,"io":0.6}'
  c probe; check 0 '.state == "normal" and .changed == true'
  metrics '{"cpu":0.8,"ram":0.1,"io":0.1}'
  c probe; check 0 '.state == "normal" and .changed == false'
  [[ "$(etype pressure_changed)" == 2 ]] || die 'pressure flapped or missed a transition'
  c pressure; check 0 '.state == "normal"'
  metrics '{"cpu":0.85,"ram":0.1,"io":0.1}'
  grant --holder a --class build --repo r
  refuse pressure --holder b --class build --repo r
  [[ "$(etype pressure_changed)" == 3 ]] || die 'reserve did not record the transition'
}

case_fifo() {
  new_case fifo
  budget '{"slots":{"build":1}}'
  grant --holder a --class build --repo r1
  refuse class_slots --holder b --class build --repo r2
  local tb
  tb="$(val .ticket)"
  c release "$lease" --fence "$fence"; want 0
  # The older ticket of another repo wins the free slot.
  refuse fifo --holder c --class build --repo r1
  grant --holder b --class build --repo r2
  [[ "$(val .ticket)" == "$tb" ]] || die "grant did not consume ticket $tb: $out"
  c show; want 0
  jq -e --arg t "$tb" '.tickets[$t] == null' <<<"$out" >/dev/null || die 'ticket kept after the grant'
  c release "$lease" --fence "$fence"; want 0
  # A ticket not refreshed within the ticket TTL no longer waits.
  export CLAUDE_ISSUE_CAPACITY_NOW=$((NOW + 301))
  grant --holder d --class build --repo r3
}

case_fair_share() {
  new_case fair
  budget '{"slots":{"build":4}}'
  local i l3 f3 l4 f4
  for i in 1 2 3 4; do grant --holder "h$i" --class build --repo r1; done
  l4="$lease" f4="$fence"
  c show
  l3="$(jq -r '.leases | to_entries[] | select(.value.holder == "h3") | .key' <<<"$out" | tr -d '\r')"
  f3="${l3#l-}"
  refuse class_slots --holder x --class build --repo r2
  c release "$l3" --fence "$f3"; want 0
  c release "$l4" --fence "$f4"; want 0
  # r1 holds 2 >= ceil(4 / 2) while r2's older ticket waits.
  refuse fair_share --holder h5 --class build --repo r1
  grant --holder x --class build --repo r2
  grant --holder h5 --class build --repo r1
  new_case fair-off
  budget '{"slots":{"build":4},"perRepoShare":false}'
  for i in 1 2 3 4; do grant --holder "h$i" --class build --repo r1; done
  l4="$lease" f4="$fence"
  refuse class_slots --holder x --class build --repo r2
  c release "$l4" --fence "$f4"; want 0
  c release l-3 --fence 3; want 0
  grant --holder h5 --class build --repo r1
}

case_leases() {
  new_case leases
  budget '{"slots":{"build":1}}'
  grant --holder a --class build --repo r
  local l="$lease" f="$fence"
  export CLAUDE_ISSUE_CAPACITY_NOW=$((NOW + 100))
  c renew "$l" --fence "$f"; check 0 '.expiresAtEpoch == 1800000700 and .state == "active"'
  c renew "$l" --fence 99; check 5 '.error == "conflict" and .reason == "stale_fence"'
  c release "$l" --fence 99; check 5 '.reason == "stale_fence"'
  c renew l-999 --fence 1; check 3 '.error == "not_found"'
  c show l-999; want 3
  c show "$l"; check 0 '.state == "active"'
  export CLAUDE_ISSUE_CAPACITY_NOW=$((NOW + 800))
  c renew "$l" --fence "$f"; check 5 '.reason == "lease_expired"'
  c recover; want 0
  jq -e --arg l "$l" '.expired == [$l] and .reclaimed == []' <<<"$out" >/dev/null || die "recover did not expire $l: $out"
  c show "$l"; check 0 '.state == "expired"'
  c release "$l" --fence "$f"; check 5 '.reason == "invalid_transition"'
  grant --holder b --class build --repo r
  [[ "$fence" == 2 ]] || die "fence not monotonic: $fence"
  c release "$lease" --fence "$fence"; check 0 '.state == "released"'
  c release "$lease" --fence "$fence"; check 5 '.reason == "invalid_transition"'
  # reserve expires a lease past its TTL on its own.
  grant --holder c --class build --repo r
  export CLAUDE_ISSUE_CAPACITY_NOW=$((NOW + 1500))
  grant --holder d --class build --repo r
  [[ "$(etype lease_expired)" == 2 ]] || die 'reserve did not expire the lease past its TTL'
}

case_idempotent() {
  new_case idempotent
  budget
  grant --holder a --class build --repo r --event-id e1
  local l="$lease" f="$fence"
  c reserve --holder a --class build --repo r --event-id e1
  want 0
  jq -e --arg l "$l" '.leaseId == $l and .idempotent == true' <<<"$out" >/dev/null || die "reserve replay: $out"
  [[ "$(etype lease_granted)" == 1 ]] || die 'replay granted twice'
  c reserve --holder a --class build --repo r --cpu 2 --event-id e1
  check 5 '.reason == "event_id_mismatch"'
  c release "$l" --fence "$f" --event-id e2; check 0 '.state == "released"'
  c release "$l" --fence "$f" --event-id e2; check 0 '.state == "released" and .idempotent == true'
  c release "$l" --fence "$f" --event-id e1; check 5 '.reason == "event_id_mismatch"'
  [[ "$(etype lease_released)" == 1 ]] || die 'release replay appended'
  c provider pause codex --event-id p1; check 0 '.state == "paused" and .changed == true'
  c provider pause codex --event-id p1; check 0 '.state == "paused" and .idempotent == true'
  c provider resume codex --event-id p1; check 5 '.reason == "event_id_mismatch"'
  [[ "$(etype provider_paused)" == 1 ]] || die 'pause replay appended'
  c reserve --holder a --class build --repo r --event-id 'bad id'; check 64 '.field == "eventId"'
}

case_provider_pause() {
  new_case provider
  budget
  grant --holder k1 --class llm --repo r --provider codex
  local kept="$lease"
  c provider pause codex --reason 'rate limit'; check 0 '.provider == "codex" and .state == "paused" and .changed == true and .held == 1'
  c provider pause codex; check 0 '.changed == false and .state == "paused"'
  refuse provider_paused --holder k2 --class llm --repo r --provider codex
  # Only new llm leases of that provider are blocked.
  grant --holder c1 --class llm --repo r --provider claude
  grant --holder b1 --class build --repo r
  c show "$kept"; check 0 '.state == "active" and .provider == "codex"'
  c provider resume codex; check 0 '.state == "active" and .changed == true and .held == 1'
  c provider resume codex; check 0 '.changed == false'
  grant --holder k2 --class llm --repo r --provider codex
  jq -e '.provider == "codex"' <<<"$out" >/dev/null || die "resume changed the provider id: $out"
  [[ "$(etype provider_paused)" == 1 && "$(etype provider_resumed)" == 1 ]] || die 'pause/resume events miscounted'
}

case_crash_release() {
  new_case crash
  budget
  local dead
  bash -c 'exit 0' &
  dead=$!
  wait "$dead" || true
  grant --holder a --class build --repo r --pid "$dead"
  local la="$lease"
  grant --holder b --class build --repo r --pid "$$"
  local lb="$lease"
  refuse class_slots --holder c --class build --repo r
  c recover
  want 0
  jq -e --arg l "$la" '.reclaimed == [$l] and .expired == []' <<<"$out" >/dev/null || die "recover reclaim: $out"
  c show "$la"; check 0 '.state == "reclaimed"'
  c show "$lb"; check 0 '.state == "active"'
  grant --holder c --class build --repo r
  # Temp leftovers removed, a missing state.json rebuilt.
  : >"$CLAUDE_ISSUE_CAPACITY_DIR/.events.jsonl.12345"
  rm -f "$CLAUDE_ISSUE_CAPACITY_DIR/state.json"
  c recover; check 0 '.removedTemp == 1 and .rebuilt == true'
  [[ -f "$CLAUDE_ISSUE_CAPACITY_DIR/state.json" && ! -e "$CLAUDE_ISSUE_CAPACITY_DIR/.events.jsonl.12345" ]] || die 'recover did not clean up'
  c verify; check 0 '.ok == true'
}

case_admit() {
  new_case admit
  budget '{"slots":{"build":1}}'
  c admit --repo r --class build; check 0 '.admit == true and .repo == "r" and .class == "build"'
  [[ "$(loglines)" == 0 ]] || die 'admit wrote events'
  grant --holder a --class build --repo r
  local before
  before="$(loglines)"
  c admit --repo r --class build; check 4 '.error == "backpressure" and .reason == "class_slots" and .ticket == null'
  c admit --repo r --class llm; check 0 '.admit == true'
  [[ "$(loglines)" == "$before" ]] || die 'admit wrote events'
  export CLAUDE_ISSUE_CAPACITY_NOW=$((NOW + 601))
  c admit --repo r --class build; check 0 '.admit == true'
  [[ "$(loglines)" == "$before" ]] || die 'admit expired a lease in the log'
}

case_verify_chain() {
  new_case chain
  budget
  grant --holder a --class build --repo r
  grant --holder b --class llm --repo r --provider claude
  c verify; check 0 '.ok == true and .overbooking == false'
  [[ "$(val .seq)" == "$(loglines)" ]] || die 'verify seq differs from the log'
  c log; want 0
  [[ "$(grep -c '' <<<"$out")" == "$(loglines)" ]] || die 'log does not print the history'
  local dir="$CLAUDE_ISSUE_CAPACITY_DIR" copy="$D/copy"
  cp -r "$dir" "$copy"
  sed -i '2s/"repo":"r"/"repo":"x"/' "$dir/events.jsonl"
  c verify; check 7 '.ok == false and .reason == "hash_mismatch"'
  c reserve --holder c --class build --repo r; check 7 '.error == "capacity_corrupt"'
  rm -rf "${dir:?}"; cp -r "$copy" "$dir"
  rm -f "$dir/events-head.json"
  c verify; check 7 '.reason == "head_missing"'
  rm -rf "${dir:?}"; cp -r "$copy" "$dir"
  sed -i '2d' "$dir/events.jsonl"
  c verify; check 7 '.reason == "seq_gap"'
  rm -rf "${dir:?}"; cp -r "$copy" "$dir"
  head -n 2 "$copy/events.jsonl" >"$dir/events.jsonl"
  c verify; check 7 '.reason == "head_mismatch"'
  rm -rf "${dir:?}"; cp -r "$copy" "$dir"
  c verify; check 0 '.ok == true'
}

case_overbooking() {
  new_case overbook
  budget '{"slots":{"build":1}}'
  grant --holder a --class build --repo r
  c verify; check 0 '.ok == true'
  # Forge a correctly hashed second build grant over the budget of one slot.
  local log="$CLAUDE_ISSUE_CAPACITY_DIR/events.jsonl" last seq prev canon hash
  last="$(jq -c 'select(.type == "lease_granted")' "$log" | tail -n 1 | tr -d '\r')"
  seq="$(tail -n 1 "$log" | jq -r .seq | tr -d '\r')"
  prev="$(tail -n 1 "$log" | jq -r .hash | tr -d '\r')"
  canon="$(jq -cS --argjson s "$((seq + 1))" --arg p "$prev" 'del(.hash) | .seq = $s | .prevHash = $p | .eventId = null
    | .payload.lease.leaseId = "l-99" | .payload.lease.fence = 99 | .payload.lease.holder = "forged"' <<<"$last" | tr -d '\r')"
  hash="$(printf '%s\n' "$canon" | sha256sum | cut -d' ' -f1)"
  jq -cS --arg h "$hash" '. + {hash:$h}' <<<"$canon" | tr -d '\r' >>"$log"
  printf '{"schema":1,"seq":%s,"hash":"%s"}\n' "$((seq + 1))" "$hash" >"$CLAUDE_ISSUE_CAPACITY_DIR/events-head.json"
  c verify; check 7 '.ok == false and .reason == "overbooking" and .leases == ["l-99"]'
}

case_contention() {
  new_case contention
  budget '{"slots":{"build":3}}'
  export CLAUDE_ISSUE_FENCE_LOCK_SECONDS=600
  local i pids=() granted=0 refused=0 r
  for i in $(seq 1 20); do
    ( rc=0; bash "$cap_script" reserve --holder "h$i" --class build --repo "r$((i % 4))" >"$D/out.$i" 2>"$D/err.$i" || rc=$?
      echo "$rc" >"$D/rc.$i" ) &
    pids+=($!)
  done
  for i in "${pids[@]}"; do wait "$i" || true; done
  for i in $(seq 1 20); do
    r="$(tr -d '\r\n' <"$D/rc.$i")"
    case "$r" in
      0) granted=$((granted + 1)) ;;
      4) refused=$((refused + 1)) ;;
      *) die "reserve $i exited $r: $(cat "$D/out.$i" "$D/err.$i")" ;;
    esac
  done
  [[ "$granted" == 3 && "$refused" == 17 ]] || die "granted $granted refused $refused"
  c verify; check 0 '.ok == true and .overbooking == false'
  c show
  check 0 '([.leases[] | select(.state == "active" and .class == "build")] | length) == 3
    and ([.leases[].fence] | unique | length) == 3 and .violations == []'
}

case_grep_guard() {
  local code
  code="$(code_lines)"
  ! grep -niE 'herdr' <<<"$code" || die 'factory-capacity.sh calls herdr'
  ! grep -nE '(^|[^A-Za-z0-9_./-])gh([[:space:]]|$)' <<<"$code" || die 'factory-capacity.sh runs gh'
  ! grep -niE 'ledger' <<<"$code" || die 'factory-capacity.sh touches the ledger'
  ! grep -nE '(^|[^A-Za-z_])(sleep|nohup|disown|setsid)([[:space:]]|$)|while[[:space:]]+(true|:)' <<<"$code" \
    || die 'factory-capacity.sh polls or starts background processes'
  ! grep -nE '[^&>]&[[:space:]]*$' <<<"$code" || die 'factory-capacity.sh starts a background job'
}

failed=0
case_index=0
t() {
  local status
  case_index=$((case_index + 1))
  set +e
  ( set -e; "$2" )
  status=$?
  set -e
  if (( status == 0 )); then
    echo "pass: $1"
  else
    echo "fail: $1"
    failed=1
  fi
}

t 'script syntax and executable' case_syntax
t 'sourcing defines only cap_* functions and runs nothing' case_source_inert
t 'contract md/json version 1, event types, commands, exit codes, reasons and defaults match the script' case_contract
t 'budget defaults, file merge, validation, budget_loaded once per change' case_budget
t 'usage and invalid arguments exit 64 without writing' case_usage
t 'separate build/test/llm slot pools, exit 4 backpressure without a grant' case_separate_pools
t 'CPU, RAM and I/O exhaustion' case_dimensions
t 'provider slot exhaustion blocks only that provider' case_provider_slots
t 'test workers with the adapter absent, unavailable, available and failing' case_test_workers_adapter
t 'unknown metric: conservative grant of at most one slot per class' case_unknown_metric
t 'hysteresis enters at high, leaves at low with every metric measured, no flapping' case_hysteresis
t 'FIFO: older ticket of another repo wins, stale tickets stop waiting' case_fifo
t 'fair share refusal and perRepoShare off' case_fair_share
t 'leases: renew, stale fence, not found, expiry, invalid transition, monotonic fence' case_leases
t 'idempotent --event-id replay and mismatch conflict' case_idempotent
t 'provider pause blocks only new llm leases of that provider, resume keeps the provider id' case_provider_pause
t 'crash release: dead pid reclaimed, live pid kept, temp files and state rebuilt' case_crash_release
t 'admit is a read-only check' case_admit
t 'verify detects a broken chain (exit 7), log prints the history' case_verify_chain
t 'verify detects an overbooked fold' case_overbooking
t '20 concurrent reserves against a budget of 3 grant exactly 3' case_contention
t 'grep guard: no herdr, no gh, no ledger, no polling or background process' case_grep_guard

if (( failed )); then
  echo 'test-factory-capacity: failed' >&2
  exit 1
fi
echo 'test-factory-capacity: all cases passed'
