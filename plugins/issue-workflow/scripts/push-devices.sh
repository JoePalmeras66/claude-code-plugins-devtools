#!/usr/bin/env bash
# Push device store, contract issue-workflow-push version 1 (../push-contract.md and
# .json). Library: sourcing defines only push_* and fence_* functions and PUSH_* and
# FENCE_* variables and runs nothing.
#
# Storage (CLAUDE_ISSUE_PUSH_DIR, else $HOME/.claude/issue-workflow-push), directories
# mode 700, files mode 600, never inside a git work tree:
#   devices.json       {schema:1, devices:{<id>:<record>}, challenges:{<id>:{hash,expiresAt,tries}}}
#   secrets/<id>       the topic of the device. It is a bearer secret: it never reaches an
#                      argv, the audit or any output except once the one of `device add`
#   audit.jsonl        hash-chained: {schema:1,seq,type,at,payload,prevHash,hash}; hash =
#                      SHA-256 of the `jq -cS 'del(.hash)'` line plus a newline, the first
#                      prevHash is "genesis"
#   audit-head.json    {schema,seq,hash}, written after the log. A head exactly one event
#                      behind is an interrupted append; the next append heals it
#   .push.lock         the attempt-fence.sh lock
#
# push_paths                   sets PUSH_DIR, the lock variables and umask 077; exit 4
#                              inside a git work tree
# push_clock                   sets PUSH_NOW (epoch seconds)
# push_open                    takes the lock and verifies the chain; exit 6 without the
#                              lock, exit 7 on a broken chain. Not in a subshell
# push_unlock                  releases the lock; also the caller's EXIT trap. Not in a subshell
# push_append <type> <payload> one audit event under the lock of push_open
# push_device_get <id>         the record plus effectiveState; returns 3 when unknown
# push_devices_list            all records in that form as JSON lines
# push_receipts <id>           receipts {type,device,id,at,attempt} of a notification
# push_secret_read <id>        sets PUSH_TOPIC, prints nothing; returns 3 without a secret
# push_crash <point>           test hook, exit 99
# Failures print {"error":<code>} and exit: 4 invalid value, 6 lock, write or store
# unavailable, 7 audit corrupt.

PUSH_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PUSH_ACCESS_CONTRACT="$PUSH_SCRIPT_DIR/../herdr-access-contract.json"
PUSH_RECEIPT_TYPES='["send_started","sent","send_failed","send_rejected","skipped_before_binding"]'
PUSH_DEVICE_EVENTS='["device_added","device_challenged","device_challenge_failed","device_activated","device_blocked","device_unblocked","device_renewed","device_revoked"]'

# shellcheck source=attempt-fence.sh
. "$PUSH_SCRIPT_DIR/attempt-fence.sh"

# The exit code is that of jq, with and without pipefail in the caller.
push_jq() { jq "$@" | tr -d '\r'; return "${PIPESTATUS[0]}"; }

push_die() { printf '{"error":"%s"}\n' "$1"; exit "$2"; }
# Names the rejected field, never its value.
push_bad() { printf '{"error":"invalid_value","field":"%s"}\n' "$1"; exit 4; }

push_paths() {
  local dir="${CLAUDE_ISSUE_PUSH_DIR:-}" probe
  [[ -n "$dir" ]] || dir="${HOME:+$HOME/.claude/issue-workflow-push}"
  if [[ "$dir" == [A-Za-z]:* ]] && command -v cygpath >/dev/null 2>&1; then dir="$(cygpath -u "$dir")"; fi
  while [[ "$dir" == */ && "$dir" != / ]]; do dir="${dir%/}"; done
  [[ "$dir" == /?* && "/$dir/" != */../* ]] || push_bad CLAUDE_ISSUE_PUSH_DIR
  # The physical path of the nearest existing ancestor decides. Looking for .git itself
  # also works without git and where git refuses a repository of another owner.
  probe="$dir"
  while [[ ! -d "$probe" ]]; do probe="${probe%/*}"; probe="${probe:-/}"; done
  probe="$(cd "$probe" 2>/dev/null && pwd -P)" || push_die store_unavailable 6
  while :; do
    [[ ! -e "${probe%/}/.git" ]] || push_die push_dir_in_git_work_tree 4
    [[ "$probe" != / ]] || break
    probe="${probe%/*}"; probe="${probe:-/}"
  done
  fence_lock_seconds_valid || push_bad CLAUDE_ISSUE_FENCE_LOCK_SECONDS
  if command -v sha256sum >/dev/null 2>&1; then PUSH_HASH=(sha256sum)
  elif command -v shasum >/dev/null 2>&1; then PUSH_HASH=(shasum -a 256)
  else push_die hash_tool_missing 6; fi
  umask 077
  PUSH_DIR="$dir"
  PUSH_LOG="$PUSH_DIR/audit.jsonl"
  PUSH_HEAD="$PUSH_DIR/audit-head.json"
  PUSH_STORE="$PUSH_DIR/devices.json"
  PUSH_SECRETS="$PUSH_DIR/secrets"
  PUSH_SEEN=''
  FENCE_RECOVERY="$PUSH_DIR"
  FENCE_LOCK="$PUSH_DIR/.push.lock"
}

push_clock() {
  PUSH_NOW="${CLAUDE_ISSUE_PUSH_NOW:-$(date -u +%s)}"
  [[ "$PUSH_NOW" =~ ^[1-9][0-9]{0,11}$ ]] || push_bad CLAUDE_ISSUE_PUSH_NOW
}

push_crash() { [[ "${CLAUDE_ISSUE_PUSH_CRASH_AFTER:-}" != "$1" ]] || exit 99; }

push_valid_device() { [[ "$1" =~ ^d-[0-9a-f]{16}$ ]]; }

# push_random_hex <bytes>
push_random_hex() {
  local hex
  hex="$(od -An -v -N"$1" -tx1 /dev/urandom | tr -d ' \n\r')"
  (( ${#hex} == $1 * 2 )) || return 1
  printf '%s\n' "$hex"
}

# SHA-256 of stdin.
push_sha256() { "${PUSH_HASH[@]}" | cut -d' ' -f1; }

push_write_file() {
  local tmp
  tmp="${1%/*}/.${1##*/}.$$"
  { printf '%s\n' "$2" >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$1"; } || push_die write_failed 6
}

# --- Audit ------------------------------------------------------------------------------

# Re-hashes the whole chain and checks the head. Sets PUSH_SEQ, PUSH_SEQ_HASH,
# PUSH_HEALED (0 when the head lags one event) or PUSH_REASON. Returns 0 or 7.
push_verify() {
  local tmp i n prev before seq expected stored head
  local -a lines=() meta=() hashes=()
  PUSH_REASON='' PUSH_SEQ=0 PUSH_SEQ_HASH=genesis PUSH_HEALED=1
  if [[ ! -f "$PUSH_LOG" ]]; then
    [[ ! -f "$PUSH_HEAD" ]] || { PUSH_REASON=truncated; return 7; }
    return 0
  fi
  mapfile -t lines < <(rc=0; push_jq -cS 'if type == "object" then del(.hash) else error("not an object") end' "$PUSH_LOG" 2>/dev/null || rc=$?; echo "rc=$rc")
  [[ "${lines[-1]}" == rc=0 ]] || { PUSH_REASON=invalid_json; return 7; }
  unset 'lines[-1]'
  n="${#lines[@]}"
  (( n > 0 )) || { PUSH_REASON=empty_log; return 7; }
  mapfile -t meta < <(push_jq -r '"\(.seq)\t\(.prevHash)\t\(.hash)"' "$PUSH_LOG")
  [[ "$(grep -c '' "$PUSH_LOG")" == "$n" && "${#meta[@]}" == "$n" ]] || { PUSH_REASON=invalid_json; return 7; }
  tmp="$(mktemp -d)" || push_die write_failed 6
  for ((i = 0; i < n; i++)); do
    printf '%s\n' "${lines[$i]}" >"$tmp/$i" || { rm -rf "${tmp:?}"; push_die write_failed 6; }
  done
  mapfile -t hashes < <(cd "$tmp" && for ((i = 0; i < n; i++)); do printf '%s\n' "$i"; done | xargs "${PUSH_HASH[@]}" | cut -d' ' -f1)
  rm -rf "${tmp:?}"
  prev=genesis before=genesis
  for ((i = 0; i < n; i++)); do
    IFS=$'\t' read -r seq expected stored <<<"${meta[$i]}"
    [[ "$seq" == "$((i + 1))" ]] || { PUSH_REASON=seq_gap; return 7; }
    [[ "$expected" == "$prev" ]] || { PUSH_REASON=prev_hash; return 7; }
    [[ "$stored" == "${hashes[$i]:-}" ]] || { PUSH_REASON=hash_mismatch; return 7; }
    before="$prev" prev="$stored"
  done
  if [[ -f "$PUSH_HEAD" ]]; then
    head="$(push_jq -r '"\(.seq) \(.hash)"' "$PUSH_HEAD" 2>/dev/null)" || { PUSH_REASON=head_mismatch; return 7; }
  else head='0 genesis'; fi
  if [[ "$head" == "$((n - 1)) $before" ]]; then PUSH_HEALED=0
  elif [[ "$head" != "$n $prev" ]]; then PUSH_REASON=head_mismatch; return 7; fi
  PUSH_SEQ="$n" PUSH_SEQ_HASH="$prev"
}

# Identifies the log this process verified last, so a process that opens the store several
# times verifies the chain once unless another process appended in between.
push_mark() {
  [[ -f "$PUSH_LOG" && -f "$PUSH_HEAD" ]] || return 0
  printf '%s %s\n' "$(wc -c <"$PUSH_LOG")" "$(<"$PUSH_HEAD")"
}

push_lock() {
  { mkdir -p "$PUSH_SECRETS" && chmod 700 "$PUSH_DIR" "$PUSH_SECRETS"; } 2>/dev/null || push_die write_failed 6
  fence_lock_acquire || push_die lock_timeout 6
}

push_open() {
  push_lock
  [[ -z "$PUSH_SEEN" || "$(push_mark)" != "$PUSH_SEEN" ]] || return 0
  PUSH_SEEN=''
  push_verify || { printf '{"error":"audit_corrupt","reason":"%s"}\n' "$PUSH_REASON"; exit 7; }
  (( ! PUSH_HEALED )) || PUSH_SEEN="$(push_mark)"
}

push_unlock() { fence_lock_release; }

# push_safe: true when the JSON value on stdin contains no redaction pattern. Without a
# readable pattern list nothing is safe.
push_safe() {
  # shellcheck disable=SC2016
  push_jq -e --slurpfile access "$PUSH_ACCESS_CONTRACT" '
    ($access[0].redaction_patterns | select(type == "array" and length > 0)) as $patterns
    | [.. | strings, (objects | keys[])] | all(.[]; . as $s | all($patterns[]; . as $p | $s | contains($p) | not))' \
    >/dev/null 2>&1
}

push_append() {
  local canon hash line tmp file topic seq=$((PUSH_SEQ + 1))
  [[ -n "$FENCE_LOCK_HELD" ]] || push_die lock_required 6
  push_safe <<<"$2" || push_die unsafe_payload 4
  for file in "$PUSH_SECRETS"/*; do
    [[ -f "$file" ]] || continue
    topic="$(<"$file")"
    [[ -z "$topic" || "$2" != *"$topic"* ]] || push_die unsafe_payload 4
  done
  # shellcheck disable=SC2016
  canon="$(push_jq -cS --argjson seq "$seq" --arg type "$1" --arg prev "$PUSH_SEQ_HASH" --argjson now "$PUSH_NOW" \
    --argjson types "$PUSH_RECEIPT_TYPES" --argjson events "$PUSH_DEVICE_EVENTS" '
    if type == "object" and ($types + $events | index($type)) != null
    then {schema:1, seq:$seq, type:$type, at:($now | todate), payload:., prevHash:$prev}
    else error("invalid event") end' <<<"$2" 2>/dev/null)" || push_die invalid_event 4
  hash="$(printf '%s\n' "$canon" | push_sha256)"
  [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || push_die hash_failed 6
  # shellcheck disable=SC2016
  line="$(push_jq -cS --arg h "$hash" '. + {hash:$h}' <<<"$canon")" || push_die write_failed 6
  tmp="$PUSH_DIR/.audit.jsonl.$$"
  { { [[ ! -f "$PUSH_LOG" ]] || cat "$PUSH_LOG"; } && printf '%s\n' "$line"; } >"$tmp" || push_die write_failed 6
  { chmod 600 "$tmp" && mv -f "$tmp" "$PUSH_LOG"; } || push_die write_failed 6
  PUSH_SEQ="$seq" PUSH_SEQ_HASH="$hash"
  push_write_file "$PUSH_HEAD" "{\"schema\":1,\"seq\":$seq,\"hash\":\"$hash\"}"
  PUSH_SEEN="$(push_mark)"
}

push_receipts() {
  [[ -f "$PUSH_LOG" ]] || return 0
  # shellcheck disable=SC2016
  push_jq -c --arg id "$1" --argjson types "$PUSH_RECEIPT_TYPES" '
    select(.type as $t | $types | index($t) != null) | select(.payload.id == $id)
    | {type, device:.payload.device, id:.payload.id, at, attempt:.payload.attempt}' "$PUSH_LOG"
}

# --- Devices ----------------------------------------------------------------------------

# push_store <filter> [jq args...]: reads devices.json.
push_store() {
  local filter="$1"
  shift
  if [[ -f "$PUSH_STORE" ]]; then push_jq "$@" "$filter" "$PUSH_STORE" 2>/dev/null
  else push_jq "$@" "$filter" <<<'{"schema":1,"devices":{},"challenges":{}}'; fi
}

# push_store_update <filter> [jq args...]: replaces devices.json; the caller holds the lock.
push_store_update() {
  local store
  store="$(push_store "$@" -c)" && [[ -n "$store" ]] || push_die store_corrupt 6
  push_write_file "$PUSH_STORE" "$store"
}

# shellcheck disable=SC2016
PUSH_EFFECTIVE='. + {effectiveState:(if .state != "revoked" and (.expiresAt | fromdate) <= $now then "expired" else .state end)}'

push_device_get() {
  local record
  push_valid_device "$1" || return 3
  # shellcheck disable=SC2016
  record="$(push_store ".devices[\$id] // empty | $PUSH_EFFECTIVE" -c --arg id "$1" --argjson now "$PUSH_NOW")" \
    || push_die store_corrupt 6
  [[ -n "$record" ]] || return 3
  printf '%s\n' "$record"
}

push_devices_list() {
  push_store ".devices[] | $PUSH_EFFECTIVE" -c --argjson now "$PUSH_NOW" || push_die store_corrupt 6
}

push_secret_read() {
  PUSH_TOPIC=''
  push_valid_device "$1" && [[ -f "$PUSH_SECRETS/$1" ]] || return 3
  PUSH_TOPIC="$(<"$PUSH_SECRETS/$1")"
  [[ "$PUSH_TOPIC" =~ ^[A-Za-z0-9_-]{22,64}$ ]] || { PUSH_TOPIC=''; return 3; }
}

# The topic carries 160 random bits; printf is a builtin, so it reaches no argv.
push_secret_create() {
  local hex
  hex="$(push_random_hex 20)" || push_die random_failed 6
  PUSH_TOPIC="iw-$hex"
  push_write_file "$PUSH_SECRETS/$1" "$PUSH_TOPIC"
}

push_secret_delete() {
  rm -f "${PUSH_SECRETS:?}/${1:?}" && [[ ! -e "$PUSH_SECRETS/$1" ]] || push_die write_failed 6
}

# --- Values -----------------------------------------------------------------------------

push_valid_port() { [[ -z "$1" ]] || { [[ "$1" =~ ^:[1-9][0-9]{0,4}$ ]] && (( ${1#:} <= 65535 )); }; }

# push_valid_link <link>: the link rules of the contract. A host of digits only or with a
# leading digit is refused as a name, because clients read it as an IP address. A percent
# sign is refused, because an encoded text would pass the redaction patterns.
push_valid_link() {
  local LC_ALL=C scheme user host port part
  local -a parts
  local label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
  [[ "$1" =~ ^(https|ssh)://([A-Za-z0-9._-]+@)?([A-Za-z0-9.-]+)(:[0-9]+)?(/[A-Za-z0-9._~/+,=-]*)?$ ]] || return 1
  scheme="${BASH_REMATCH[1]}" user="${BASH_REMATCH[2]}" host="${BASH_REMATCH[3],,}" port="${BASH_REMATCH[4]}"
  (( ${#1} <= 256 )) || return 1
  [[ -z "$user" || "$scheme" == ssh ]] || return 1
  push_valid_port "$port" || return 1
  [[ ! "$host" =~ ^($label\.)+ts\.net$ ]] || return 0
  if [[ "$host" =~ ^100\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    parts=("${BASH_REMATCH[@]:1}")
    for part in "${parts[@]}"; do
      [[ "$part" =~ ^(0|[1-9][0-9]*)$ ]] && (( part <= 255 )) || return 1
    done
    (( parts[0] >= 64 && parts[0] <= 127 )) || return 1
    return 0
  fi
  [[ "$host" != localhost && "$host" =~ ^[a-z] && "$host" =~ ^$label$ ]]
}

# push_valid_server <url>: https origin without user, path, query or fragment.
push_valid_server() {
  local LC_ALL=C
  [[ "$1" =~ ^https://[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?(:[0-9]+)?$ ]] || return 1
  push_valid_port "${BASH_REMATCH[2]}"
}
