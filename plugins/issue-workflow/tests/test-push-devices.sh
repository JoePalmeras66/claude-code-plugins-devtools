#!/usr/bin/env bash
# Push devices (scripts/push-service.sh, push-devices.sh and push-ntfy.sh): consent, link
# rules, pairing, states, expiry, secrets, audit and the provider port, with a fake clock
# and tests/fixtures/push/fake-curl.sh. No network. Every case runs in its own subshell and
# directory and prints "pass: <label>" or "fail: <label>"; any failure makes the file exit
# non-zero. Assertions call die explicitly; a case never relies on errexit.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
command -v jq >/dev/null || { echo 'jq required' >&2; exit 1; }
tmp="$(fixture_tmpdir push-devices)"
trap 'rm -rf "${tmp:?}"' EXIT
scripts="$plugin_root/scripts"
contract="$plugin_root/push-contract.json"
prose="$plugin_root/push-contract.md"
start=1900000000
link=https://factory.tail1234.ts.net/issues

# A wrapper, because a checkout without file modes cannot run the stub itself.
printf '#!/usr/bin/env bash\nexec bash "%s" "$@"\n' "$plugin_root/tests/fixtures/push/fake-curl.sh" >"$tmp/curl"
chmod +x "$tmp/curl"
export CLAUDE_ISSUE_PUSH_CURL_BIN="$tmp/curl"

die() { echo "  $*"; exit 1; }
q() { jq "$@" | tr -d '\r'; }
failures=0
run_case() {
  local label="$1" dir="$tmp/$2" rc=0
  mkdir -p "$dir/fake" "$dir/home"
  (
    cd "$dir"
    export HOME="$dir/home" CLAUDE_ISSUE_PUSH_DIR="$dir/push" FAKE_CURL_DIR="$dir/fake" CLAUDE_ISSUE_PUSH_NOW="$start"
    set +e
    "$2"
  ) || rc=$?
  if (( rc == 0 )); then echo "pass: $label"; else echo "fail: $label"; failures=$((failures + 1)); fi
}

# push <expected exit> <args...>: sets out.
push() {
  local want="$1" rc=0
  shift
  out="$(bash "$scripts/push-service.sh" "$@" 2>"stderr")" || rc=$?
  [[ "$rc" == "$want" ]] || die "$1 ${2:-}: exit $rc instead of $want: $out $(<stderr)"
}
has() { q -e "$1" <<<"$out" >/dev/null || die "${2:-$1}: $out"; }
clock() { export CLAUDE_ISSUE_PUSH_NOW="$((start + $1))"; }
# Sets id and topic.
add() {
  push 0 device add --name 'My phone' --platform ios --link "$link" --consent "$@"
  id="$(q -r .id <<<"$out")"
  topic="$(q -r '.subscribe | split("/") | last' <<<"$out")"
}
# Sets code from the last message the provider got.
challenge() {
  push 0 device challenge --id "$id"
  [[ "$out" != *"$topic"* ]] || die 'challenge prints the topic'
  code="$(tail -n 1 fake/requests.jsonl | q -r '.body.message | capture("^Pairing number: (?<n>[0-9]{6})$").n')"
  [[ -n "$code" ]] || die 'no pairing number sent'
}
other_code() { [[ "$code" == 111111 ]] && echo 222222 || echo 111111; }
activate() { add "$@"; challenge; push 0 device confirm --id "$id" --code "$code"; }
events() { q -r .type push/audit.jsonl | paste -sd' ' -; }
lib() { . "$scripts/push-devices.sh"; . "$scripts/push-ntfy.sh"; push_paths; push_clock; trap push_unlock EXIT; }

consent() {
  push 4 device add --name Phone --platform ios --link "$link"
  has '.error == "consent_required" and .consent.version == 1'
  for word in topic 'fixed text' 'issue number' link 'host name' time; do
    [[ "$out" == *"$word"* ]] || die "consent text misses: $word"
  done
  [[ ! -e push && ! -s fake/argv.log ]] || die 'a refused add left something behind'
  add
  has '(keys | sort) == ["consent","id","state","subscribe"] and .state == "pending" and .consent.version == 1'
  has '.subscribe | test("^https://ntfy\\.sh/iw-[0-9a-f]{40}$")'
  [[ ! -s fake/argv.log ]] || die 'add called the provider'
  first="$topic"
  add
  [[ "$topic" != "$first" ]] || die 'topic is not random'
}

values() {
  push 64 device add --platform ios --link "$link" --consent
  push 64 device add --name P --platform ios --link "$link" --consent --unknown x
  push 64 device
  push 64 nonsense
  push 64 status extra
  push 4 device add --name P --platform android --link "$link" --consent; has '.field == "platform"'
  push 4 device add --name $'a\nb' --platform ios --link "$link" --consent; has '.field == "name"'
  push 4 device add --name 'ghp_abc' --platform ios --link "$link" --consent; has '.field == "name"'
  push 4 device add --name P --platform ios --link https://example.com --consent; has '.field == "link"'
  push 4 device add --name P --platform ios --link "$link/token=x" --consent; has '.field == "link"'
  push 4 device add --name P --platform ios --link "$link" --server http://ntfy.sh --consent; has '.field == "server"'
  push 4 device add --name P --platform ios --link "$link" --days 366 --consent; has '.field == "days"'
  push 4 device add --name P --platform ios --link "$link" --days 0 --consent; has '.field == "days"'
  [[ ! -e push ]] || die 'a refused value left a store'
  push 3 device challenge --id d-0000000000000000; has '.error == "unknown_device"'
  push 3 device block --id '../x'
  add --server https://push.example.org:8443/ --days 365
  has '.subscribe | startswith("https://push.example.org:8443/iw-")'
  push 0 device list
  has '.expiresAt == (1900000000 + 365 * 86400 | todate) and .server == "https://push.example.org:8443"'
}

links() {
  lib
  for good in https://host.ts.net https://a.b.ts.net:8443/x/y ssh://joe@factory:22 ssh://factory \
    https://factory https://FACTORY.Tail1.ts.net/ https://100.64.0.1 ssh://joe@100.127.255.255:2222; do
    push_valid_link "$good" || die "refused: $good"
  done
  for bad in https://example.com https://ts.net https://evilts.net https://x.ts.net.evil.com https://100.63.0.1 \
    https://100.128.0.1 https://100.64.0.256 https://100.64.010.1 https://10.0.0.1 https://134744072 https://0x08080808 \
    https://localhost https://joe@host.ts.net ssh://joe:pw@host.ts.net https://joe:pw@host.ts.net \
    'https://host.ts.net/?a=b' 'https://host.ts.net?a' 'https://host.ts.net/#x' http://host.ts.net ftp://host.ts.net \
    javascript:alert https://host.ts.net:0 https://host.ts.net:65536 https://host.ts.net:99999999999999999999 \
    'https://host.ts.net/a b' 'https://host.ts.net\@evil.com' 'https://evil.com/@host.ts.net' https://-a.ts.net \
    'https://host.ts.net/%3Fa' $'https://host.ts.net\n' '' 'https://[::1]'; do
    ! push_valid_link "$bad" || die "accepted: $bad"
  done
}

pairing() {
  add
  push 5 device confirm --id "$id" --code 123456; has '.error == "no_challenge"'
  challenge
  has '.state == "pending" and .challengeExpiresAt == (1900000600 | todate)'
  [[ "$out" != *"$code"* ]] || die 'challenge prints the number'
  ! grep -rqF "$code" push || die 'the number is stored in clear text'
  push 4 device confirm --id "$id" --code 12345; has '.error == "invalid_value"'
  push 4 device confirm --id "$id" --code "$(other_code)"; has '.error == "wrong_code" and .triesLeft == 4'
  clock 599
  push 0 device confirm --id "$id" --code "$code"
  has '.state == "active"'
  push 5 device confirm --id "$id" --code "$code"; has '.error == "invalid_transition"'
  push 5 device challenge --id "$id"; has '.error == "invalid_transition"'
  [[ "$(events)" == 'device_added device_challenged device_challenge_failed device_activated' ]] || die "$(events)"
}

pairing_late() {
  add
  challenge
  clock 600
  push 5 device confirm --id "$id" --code "$code"; has '.error == "challenge_expired"'
  clock 0
  push 5 device confirm --id "$id" --code "$code"; has '.error == "no_challenge"'
  old="$code"
  challenge
  while [[ "$code" == "$old" ]]; do challenge; done
  push 4 device confirm --id "$id" --code "$old"; has '.error == "wrong_code"'
}

pairing_tries() {
  add
  challenge
  for left in 4 3 2 1 0; do
    push 4 device confirm --id "$id" --code "$(other_code)"
    has ".triesLeft == $left"
  done
  push 5 device confirm --id "$id" --code "$code"; has '.error == "no_challenge"'
  push 0 device list; has '.state == "pending"'
}

pairing_provider() {
  add
  echo 503 >fake/mode
  push 6 device challenge --id "$id"; has '.error == "provider_unavailable" and .code == "503"'
  echo 403 >"fake/mode.$topic"
  push 6 device challenge --id "$id"; has '.error == "provider_rejected" and .code == "403"'
  push 0 device list; has '.state == "pending"'
}

states() {
  add
  push 5 device block --id "$id"; has '.error == "invalid_transition"'
  push 5 device unblock --id "$id"
  challenge
  push 0 device confirm --id "$id" --code "$code"
  push 5 device unblock --id "$id"
  push 0 device block --id "$id"; has '.state == "blocked"'
  push 5 device block --id "$id"
  push 0 device unblock --id "$id"; has '.state == "active"'
  [[ -f "push/secrets/$id" ]] || die 'no secret before revoke'
  push 0 device revoke --id "$id"; has '.state == "revoked" and .effectiveState == "revoked"'
  [[ ! -e "push/secrets/$id" ]] || die 'revoke kept the secret'
  for action in block unblock revoke challenge; do push 5 device "$action" --id "$id"; done
  push 5 device renew --id "$id" --consent
  push 5 device confirm --id "$id" --code "$code"
  [[ "$(events)" == 'device_added device_challenged device_activated device_blocked device_unblocked device_revoked' ]] || die "$(events)"
  add
  push 0 device revoke --id "$id"; has '.state == "revoked"' 'pending to revoked'
  push 0 status
  has '.devices == {total:2,pending:0,active:0,blocked:0,revoked:2,expired:0}'
}

expiry() {
  activate --days 1
  clock 86399
  push 0 device list; has '.effectiveState == "active"'
  clock 86400
  push 0 device list; has '.state == "active" and .effectiveState == "expired"'
  push 5 enable; has '.error == "no_active_device"'
  push 4 device renew --id "$id"; has '.error == "consent_required"'
  push 0 device renew --id "$id" --days 2 --consent
  has '.effectiveState == "active" and .expiresAt == (1900000000 + 3 * 86400 | todate)'
  push 0 device list; has '.consent.at == (1900086400 | todate)'
  add --days 1
  clock 172800
  push 5 device challenge --id "$id"; has '.error == "device_expired"'
}

enable_refused() {
  push 5 enable; has '.error == "no_active_device"'
  add
  push 5 enable; has '.error == "no_active_device"'
  activate
  push 0 device block --id "$id"
  push 5 enable; has '.error == "no_active_device"'
}

secrecy() {
  activate
  saved="$topic"
  push 0 device list; [[ "$out" != *"$saved"* ]] || die 'list prints the topic'
  has 'has("effectiveState") and (has("topic") or has("hash") | not)'
  push 0 status; [[ "$out" != *"$saved"* ]] || die 'status prints the topic'
  push 0 log; [[ "$out" != *"$saved"* ]] || die 'log prints the topic'
  [[ "$(grep -rlF "$saved" push)" == "push/secrets/$id" ]] || die 'the topic is stored outside of secrets'
  [[ -s fake/argv.log ]] || die 'no argv recorded'
  ! grep -qF -e "$saved" -e "$code" fake/argv.log || die 'the topic or number is in an argv'
  q -e --arg t "$saved" '.method == "POST" and .topic == $t and ([.body.title, .body.message, .body.click] | all(contains($t) | not))' \
    fake/requests.jsonl >/dev/null || die 'request'
  # Nothing but the push directory is written: no queue, ledger, summary or outbox.
  [[ -z "$(find home -type f)" && "$(find . -type f ! -path './push/*' ! -path './fake/*' | sort)" == ./stderr ]] \
    || die "foreign files: $(find . -type f)"
  # Every jq call of add, recorded through a wrapper.
  mkdir bin
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s/jq.log"\nexec "%s" "$@"\n' "$PWD" "$(command -v jq)" >bin/jq
  chmod +x bin/jq
  PATH="$PWD/bin:$PATH" activate
  [[ -s jq.log ]] || die 'jq wrapper unused'
  ! grep -qF -e "$topic" -e "Pairing number: $code" jq.log || die 'the topic or number is in a jq argv'
}

modes() {
  mkdir probe && chmod 700 probe
  if [[ "$(stat -c %a probe 2>/dev/null || stat -f %Lp probe)" != 700 ]]; then
    echo '  file modes are not supported here'; return 0
  fi
  activate
  for path in push push/secrets; do
    [[ "$(stat -c %a "$path" 2>/dev/null || stat -f %Lp "$path")" == 700 ]] || die "mode of $path"
  done
  for path in push/devices.json push/audit.jsonl push/audit-head.json "push/secrets/$id"; do
    [[ "$(stat -c %a "$path" 2>/dev/null || stat -f %Lp "$path")" == 600 ]] || die "mode of $path"
  done
}

directory() {
  mkdir -p repo/.git repo/sub
  for path in repo repo/sub/new repo/.git/push; do
    CLAUDE_ISSUE_PUSH_DIR="$PWD/$path" push 4 status
    has '.error == "push_dir_in_git_work_tree"'
  done
  CLAUDE_ISSUE_PUSH_DIR=relative push 4 status
  push 0 status
  push 0 device list
  push 0 verify
  [[ ! -e push ]] || die 'a read-only command created the store'
  CLAUDE_ISSUE_PUSH_DIR='' push 0 device add --name P --platform macos --link "$link" --consent
  [[ -f home/.claude/issue-workflow-push/devices.json ]] || die 'default directory'
}

tamper() {
  activate
  push 0 verify; has '.ok and .seq == 3'
  cp push/audit.jsonl saved; cp push/audit-head.json saved-head
  requests="$(wc -l <fake/requests.jsonl)"
  broken() {
    push 7 verify; has ".ok == false and .reason == \"$1\""
    push 7 device list; has '.error == "audit_corrupt"'
    cp saved push/audit.jsonl; cp saved-head push/audit-head.json
  }
  sed -i.bak '1s/"ios"/"macos"/' push/audit.jsonl; broken hash_mismatch
  sed '2d' saved >push/audit.jsonl; broken seq_gap
  sed -n 1p saved >push/audit.jsonl; broken head_mismatch
  echo '{' >>push/audit.jsonl; broken invalid_json
  rm push/audit.jsonl; broken truncated
  add
  sed -i.bak '1s/"ios"/"macos"/' push/audit.jsonl
  push 7 device challenge --id "$id"
  push 7 enable
  [[ "$(wc -l <fake/requests.jsonl)" == "$requests" ]] || die 'sent with a broken chain'
}

interrupted_append() {
  add
  cp push/audit-head.json before
  push 0 device revoke --id "$id"
  cp before push/audit-head.json
  push 0 verify; has '.seq == 2'
  add
  push 0 verify; has '.seq == 3'
  q -e '.seq == 3' push/audit-head.json >/dev/null || die 'head not healed'
}

library() {
  add
  lib
  nid=n-00000000000000000000000000000001
  push_open
  push_append send_started "{\"device\":\"$id\",\"id\":\"$nid\",\"attempt\":1}"
  push_append send_failed "{\"device\":\"$id\",\"id\":\"$nid\",\"attempt\":1,\"code\":\"503\"}"
  push_unlock
  push_open
  push_append sent "{\"device\":\"$id\",\"id\":\"$nid\",\"attempt\":2}"
  push_append sent "{\"device\":\"$id\",\"id\":\"n-other\",\"attempt\":1}"
  push_unlock
  [[ "$(push_receipts "$nid" | q -r '"\(.type) \(.attempt)"' | paste -sd, -)" == 'send_started 1,send_failed 1,sent 2' ]] || die receipts
  push_receipts "$nid" | q -se 'all(.[]; keys == ["at","attempt","device","id","type"])' >/dev/null || die 'receipt fields'
  push_secret_read "$id" && [[ "$PUSH_TOPIC" == "$topic" ]] || die secret
  rc=0; push_secret_read d-0000000000000000 || rc=$?
  [[ "$rc" == 3 && -z "$PUSH_TOPIC" ]] || die 'secret of an unknown device'
  rc=0; push_device_get d-0000000000000000 || rc=$?
  [[ "$rc" == 3 ]] || die 'unknown device'
  push_device_get "$id" | q -e '.effectiveState == "pending"' >/dev/null || die get
  size="$(wc -c <push/audit.jsonl)"
  rc=0; (push_append sent '{}') >/dev/null || rc=$?
  [[ "$rc" == 6 ]] || die 'append without the lock'
  push_open
  for payload in '{"x":"ghp_a"}' '{"x":"token=1"}' "{\"x\":\"$topic\"}"; do
    rc=0; (trap - EXIT; push_append sent "$payload") >/dev/null || rc=$?
    [[ "$rc" == 4 ]] || die 'unsafe payload'
  done
  rc=0; (trap - EXIT; push_append unknown '{}') >/dev/null || rc=$?
  [[ "$rc" == 4 && "$(wc -c <push/audit.jsonl)" == "$size" ]] || die 'unknown event type'
  # This process lives and holds the lock, so another one gets nothing.
  CLAUDE_ISSUE_FENCE_LOCK_SECONDS=1 push 6 status; has '.error == "lock_timeout"'
  push_unlock
  push_crash sent
  rc=0; (CLAUDE_ISSUE_PUSH_CRASH_AFTER=send_started; push_crash provider_accepted; push_crash send_started) || rc=$?
  [[ "$rc" == 99 ]] || die 'crash hook'
}

provider() {
  . "$scripts/push-ntfy.sh"
  send() { rc=0; push_ntfy_send https://ntfy.sh "$1" 'Software Factory' 'A "b" \ c' "$link" n-1 || rc=$?; }
  send topic-a
  [[ "$rc $PUSH_NTFY_CODE" == '0 200' ]] || die "send: $rc $PUSH_NTFY_CODE"
  q -e --arg link "$link" '.server == "https://ntfy.sh" and .body == {topic:"topic-a", title:"Software Factory", message:"A \"b\" \\ c", click:$link, sequence_id:"n-1"}' \
    fake/requests.jsonl >/dev/null || die 'request body'
  for want in '408 75' '425 75' '429 75' '500 75' '503 75' '400 65' '403 65' '404 65' '302 65' '201 0'; do
    echo "${want% *}" >fake/mode
    send topic-b
    [[ "$rc $PUSH_NTFY_CODE" == "${want#* } ${want% *}" ]] || die "class of $want: $rc $PUSH_NTFY_CODE"
  done
  echo offline >fake/mode; send topic-b
  [[ "$rc $PUSH_NTFY_CODE" == '75 curl_7' ]] || die "offline: $rc $PUSH_NTFY_CODE"
  echo hang >fake/mode.topic-c; send topic-c
  [[ "$rc $PUSH_NTFY_CODE" == '75 curl_28' ]] || die "hang: $rc $PUSH_NTFY_CODE"
  for arg in '--proto =https' '--connect-timeout 2' '--max-time 3'; do
    ! grep -vqF -e "$arg" fake/argv.log || die "curl without $arg"
  done
  ! grep -qE -e 'topic-|--location|-L' fake/argv.log || die 'argv'
  rc=0; push_ntfy_send http://ntfy.sh t a b c d || rc=$?
  [[ "$rc $PUSH_NTFY_CODE" == '65 invalid_request' ]] || die 'http accepted'
  seen() { rc=0; seen_out="$(push_ntfy_seen https://ntfy.sh "$1" "$2" "$start")" || rc=$?; [[ -z "$seen_out" ]] || die 'seen prints'; }
  seen topic-a n-1; [[ "$rc" == 75 ]] || die 'seen offline'
  rm fake/mode
  seen topic-a n-1; [[ "$rc" == 0 ]] || die "seen present: $rc"
  seen topic-a n-2; [[ "$rc" == 1 ]] || die "seen absent: $rc"
  seen topic-z n-1; [[ "$rc" == 1 ]] || die "seen empty: $rc"
  echo 403 >fake/mode; seen topic-a n-1; [[ "$rc" == 75 ]] || die "seen refused: $rc"
}

parity() {
  q -e '.contract == "issue-workflow-push" and .version == 1' "$contract" >/dev/null || die contract
  grep -qx 'contract: issue-workflow-push' "$prose" && grep -qx 'version: 1' "$prose" || die 'prose head'
  while IFS= read -r word; do
    grep -qF -- "\`$word\`" "$prose" || die "prose misses $word"
  done < <(q -r '.device.fields[], .device.platforms[], .device.states[], .message.fields[], .message.title, .message.texts[],
    (.message.texts | keys[]), .link.schemes[], .receipts[], .audit.device_events[], (.knobs | keys[]),
    (.exits.adapter, .exits.cli | keys[]), (.device.lifetime_days[] | tostring)' "$contract")
  while IFS= read -r row; do
    grep -qF -- "$row" "$prose" || die "prose misses row $row"
  done < <(q -r '(.device.transitions | to_entries[] | "| `\(.key)` | " + (if .value == [] then "none" else (.value | map("`\(.)`") | join(", ")) end)),
    (.message.texts | to_entries[] | "| `\(.key)` | `\(.value)` |"),
    (.exits.adapter, .exits.cli | to_entries[] | "| `\(.key)` | \(.value) |")' "$contract")
  # The code against the contract.
  . "$scripts/push-devices.sh"
  q -e --argjson r "$PUSH_RECEIPT_TYPES" --argjson e "$PUSH_DEVICE_EVENTS" '.receipts == $r and .audit.device_events == $e' \
    "$contract" >/dev/null || die 'event types'
  add
  push 0 device list
  q -e --slurpfile c "$contract" 'del(.effectiveState) | (keys == ($c[0].device.fields | sort)) and (.consent | keys == ($c[0].device.consent_fields | sort))
    and ((.expiresAt | fromdate) - (.createdAt | fromdate) == $c[0].device.lifetime_days.default * 86400)' <<<"$out" >/dev/null || die 'device fields'
}

outbound_only() {
  ! grep -nEi '(^|[^a-z])(listen|serve|funnel|authorize|approve)([^a-z]|$)|nc -l' "$scripts"/push-*.sh || die 'forbidden command'
}

run_case 'add needs consent and prints the address once' consent
run_case 'usage and invalid values' values
run_case 'link rules' links
run_case 'pairing: wrong, reused and valid number' pairing
run_case 'pairing: late and replaced number' pairing_late
run_case 'pairing: too many tries' pairing_tries
run_case 'pairing: provider failure' pairing_provider
run_case 'state changes and revoke' states
run_case 'expiry and renew' expiry
run_case 'enable refuses without an active device' enable_refused
run_case 'topic and number stay secret' secrecy
run_case 'file modes' modes
run_case 'push directory' directory
run_case 'tampered audit' tamper
run_case 'interrupted append' interrupted_append
run_case 'store library' library
run_case 'provider port' provider
run_case 'contract parity' parity
run_case 'outbound only' outbound_only

(( failures == 0 )) || { echo "$failures case(s) failed"; exit 1; }
echo 'push devices: all cases passed'
