#!/usr/bin/env bash
# Herdr artifact spike (#469): contract check, read-only tailnet preflight, the
# pure bridge policy decision, the artifact probe page and the tailnet PoC.
# This script never starts a listener, never binds a port and never changes
# tailnet, ACL, firewall or SSH configuration (no-listener rule, herdr-access.md).
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
plugin_root="$(cd "$script_dir/.." && pwd)"
contract="${CLAUDE_ISSUE_ARTIFACT_CONTRACT:-$plugin_root/herdr-artifact-contract.json}"
access_contract="$plugin_root/herdr-access-contract.json"
tailscale_bin="${CLAUDE_ISSUE_TAILSCALE_BIN:-tailscale}"
remote_script="${CLAUDE_ISSUE_ARTIFACT_REMOTE_SCRIPT:-$script_dir/herdr-remote.sh}"
ssh_bin="${CLAUDE_ISSUE_SSH_BIN:-ssh}"

usage() {
  echo 'usage: herdr-artifact.sh contract-check [--file <contract.json>]' >&2
  echo '       herdr-artifact.sh preflight --target <ssh-target>' >&2
  echo '       herdr-artifact.sh bridge-policy --origin <origin> [--nonce <nonce>] --op <operation>' >&2
  echo '       herdr-artifact.sh probe-page [--bridge-url <url>] [--tailnet-host <host>]' >&2
  echo '       herdr-artifact.sh poc --target <ssh-target> --session <name> [--bridge-url <loopback-url>]' >&2
  exit 2
}

command -v jq >/dev/null 2>&1 || { echo 'herdr-artifact.sh: jq is required' >&2; exit 2; }

# One JSON error line; the exit code comes from the contract's negative_codes.
fail() {
  local code="$1" message="$2" exit_code
  exit_code="$(jq -r --arg c "$code" '.negative_codes[$c].exit // 1' "$contract" 2>/dev/null || echo 1)"
  [[ "$exit_code" =~ ^[0-9]+$ ]] || exit_code=1
  jq -cn --arg code "$code" --arg message "$message" '{ok:false,error:{code:$code,message:$message}}'
  exit "$exit_code"
}

redaction_patterns=()
load_redaction() {
  (( ${#redaction_patterns[@]} )) && return 0
  mapfile -t redaction_patterns < <(jq -r '.redaction_patterns[]' "$access_contract" | tr -d '\r')
}
# Prints the text, or [redacted] when it contains any access redaction pattern.
redact() {
  local text="$1" pattern
  load_redaction
  for pattern in "${redaction_patterns[@]}"; do
    if [[ -n "$pattern" && "$text" == *"$pattern"* ]]; then
      echo '[redacted]'
      return 0
    fi
  done
  printf '%s\n' "$text"
}

safe_target() { [[ -n "$1" && "$1" =~ ^[A-Za-z0-9._@:-]+$ ]]; }
safe_host() { [[ -n "$1" && "$1" =~ ^[A-Za-z0-9.:-]+$ ]]; }
safe_url() { [[ -n "$1" && "$1" =~ ^https?://(\[[0-9A-Fa-f:]+\]|[A-Za-z0-9.-]+)(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$ ]]; }

command_name="${1:-}"
[[ -n "$command_name" ]] || usage
shift
file='' target='' session='' origin='' nonce='' op='' bridge_url='' tailnet_host=''
nonce_set=0
while (( $# )); do
  (( $# >= 2 )) || usage
  case "$1" in
    --file) file="$2" ;;
    --target) target="$2" ;;
    --session) session="$2" ;;
    --origin) origin="$2" ;;
    --nonce) nonce="$2"; nonce_set=1 ;;
    --op) op="$2" ;;
    --bridge-url) bridge_url="$2" ;;
    --tailnet-host) tailnet_host="$2" ;;
    *) usage ;;
  esac
  shift 2
done

contract_check() {
  local path="${file:-$contract}" patterns errors
  [[ -f "$path" ]] || fail contract_invalid "contract file not found"
  jq -e . "$path" >/dev/null 2>&1 || fail contract_invalid "contract is not valid JSON"
  patterns="$(jq -c '.redaction_patterns' "$access_contract")"
  errors="$(jq -c --argjson patterns "$patterns" '
    def caps: ["local_network","sandbox_csp_cors","auth","streaming","terminal","lifecycle","vpn_routes"];
    def plats: ["claude_web","claude_desktop_windows","claude_desktop_macos","claude_ios","claude_android"];
    def forbidden_ops: ["shell","exec","pane.run","port_forward","public_bind"];
    . as $c
    | [ (if $c.contract != "herdr-artifact" or $c.version != 1 then "contract must be herdr-artifact version 1" else empty end),
        (if ($c.platforms // []) != plats then "platforms must be exactly " + (plats|join(",")) else empty end),
        (if ($c.capabilities // []) != caps then "capabilities must be exactly " + (caps|join(",")) else empty end),
        (($c.evidence // []) | map(.case)) as $cases
        | (plats[] as $p | caps[] as $k | ($c.matrix[$p][$k] // null) as $cell
          | if $cell == null then "missing cell \($p).\($k)"
            elif ($cell.status | IN("supported","unsupported","unknown","blocked")) | not then "bad status in \($p).\($k)"
            elif ($cell.sources | type) != "array" then "sources missing in \($p).\($k)"
            elif any($cell.sources[]; ((.url // "") | test("^https://") | not) or ((.retrieved // "") | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$") | not)) then "source without https url or retrieval date in \($p).\($k)"
            elif $cell.status == "supported" and (($cell.sources | length) == 0) then "supported without source in \($p).\($k)"
            elif $cell.status == "supported" and (($cell.evidence | type) != "string" or (($cell.evidence) as $e | $cases | index($e)) == null) then "supported without evidence case in \($p).\($k)"
            elif $cell.status == "blocked" and ((($cell.prerequisite // "") | length) == 0) then "blocked without prerequisite in \($p).\($k)"
            else empty end),
        (if ($c.decision.path // "" | IN("native","bridge","blocked")) | not then "decision.path must be native, bridge or blocked" else empty end),
        (if (($c.decision.reason // "") | length) == 0 then "decision.reason missing" else empty end),
        (if $c.decision.path == "bridge" and ($c.bridge.evaluated != true) then "bridge decision without evaluated bridge" else empty end),
        (if $c.bridge.bind != "127.0.0.1" then "bridge.bind must be 127.0.0.1" else empty end),
        (if any(($c.bridge.allowed_ops // [])[]; IN(forbidden_ops[])) then "bridge.allowed_ops contains a forbidden operation" else empty end),
        (if (forbidden_ops - ($c.bridge.forbidden // [])) != [] then "bridge.forbidden must list " + (forbidden_ops|join(",")) else empty end),
        (if (($c.alternatives // []) | length) == 0 or any($c.alternatives[]; .status != "needs_approval") then "alternatives must be non-empty and all needs_approval" else empty end),
        ($c.evidence // [] | .[] | select(
            ((.head // "") | test("^[0-9a-f]{40}$") | not)
            or ((.result // "") | IN("PASS","FAIL","BLOCKED") | not)
            or (((.case // "") | length) == 0)
            or ((.platform // "") | IN(plats[], "host") | not)
            or (((.client_version // "") | length) == 0)
            or ((.host_versions | type) != "object")
            or (((.ts // "") | length) == 0))
          | "evidence row \(.case // "?") needs case, platform, client_version, host_versions, 40-hex head, result and ts"),
        # Every row binds the content it ran: git blob ids of the used files,
        # keyed by repository-relative path, including scripts/herdr-artifact.sh.
        ($c.evidence // [] | .[] | select(
            ((.blobs | type) != "object")
            or ((.blobs | has("plugins/issue-workflow/scripts/herdr-artifact.sh")) | not)
            or any(.blobs | to_entries[]; (.key | test("^[A-Za-z0-9._/-]+$") | not) or (.key | test("(^|/)\\.\\.?(/|$)")) or ((.value | tostring) | test("^[0-9a-f]{40}$") | not)))
          | "evidence row \(.case // "?") needs blobs with a 40-hex blob id per repository path, including plugins/issue-workflow/scripts/herdr-artifact.sh"),
        ([paths(type == "string") as $p | $c | getpath($p)] as $strings
          | $patterns[] as $pat | select(any($strings[]; contains($pat))) | "string matches redaction pattern \($pat)")
      ]' "$path")"
  if [[ "$errors" != '[]' ]]; then
    exit_code="$(jq -r '.negative_codes.contract_invalid.exit // 1' "$contract" 2>/dev/null || echo 1)"
    jq -cn --argjson details "$errors" '{ok:false,error:{code:"contract_invalid",message:"contract check failed",details:$details}}'
    exit "${exit_code:-1}"
  fi
  jq -cn --arg file "$path" '{ok:true,result:{contract:"herdr-artifact",checked:"matrix, decision, bridge, alternatives, evidence, redaction"}}'
}

# Read-only: `tailscale status --json` and `ssh -G` (config parsing, no connection).
tailscale_json=''
preflight_check() {
  local host resolved
  safe_target "$target" || usage
  tailscale_json="$("$tailscale_bin" status --json 2>/dev/null)" || fail vpn_unavailable 'tailscale status --json failed or tailscale is missing'
  tailscale_json="${tailscale_json//$'\r'/}"
  jq -e '.BackendState == "Running"' >/dev/null 2>&1 <<<"$tailscale_json" ||
    fail vpn_unavailable 'tailscale backend is not Running'
  host="${target##*@}"
  resolved="$("$ssh_bin" -G "$target" 2>/dev/null | awk '$1 == "hostname" {print $2; exit}' | tr -d '\r')" || resolved=''
  [[ -n "$resolved" ]] && safe_host "$resolved" && host="$resolved"
  host="${host%.}"
  preflight_host="$host"
  local lower="${host,,}"
  if [[ "$lower" == *.ts.net ]]; then return 0; fi
  if [[ "$lower" =~ ^100\.([0-9]{1,3})\.[0-9]{1,3}\.[0-9]{1,3}$ ]] && (( BASH_REMATCH[1] >= 64 && BASH_REMATCH[1] <= 127 )); then
    return 0
  fi
  if [[ "$lower" == fd7a:115c:a1e0:* ]]; then return 0; fi
  # MagicDNS short names of this tailnet, read from the status JSON.
  if jq -e --arg h "$lower" '
      [.Self, (.Peer // {} | .[])] | map(select(. != null))
      | any(((.HostName // "") | ascii_downcase) == $h
            or (((.DNSName // "") | ascii_downcase | split(".")[0]) == $h)
            or (((.TailscaleIPs // []) | map(ascii_downcase)) | index($h)) != null)' >/dev/null 2>&1 <<<"$tailscale_json"; then
    return 0
  fi
  fail target_not_tailnet "target host is not a tailnet name or address"
}

preflight() {
  preflight_check
  jq -cn --arg host "$preflight_host" --arg version "$(jq -r '.Version // "unknown"' <<<"$tailscale_json")" \
    '{ok:true,result:{host:$host,tailnet:true,backend:"Running",tailscale_version:$version}}'
}

bridge_policy() {
  [[ -n "$origin" && -n "$op" ]] || usage
  jq -e --arg o "$origin" '(.bridge.origins // []) | index($o) != null' "$contract" >/dev/null 2>&1 ||
    fail origin_forbidden 'origin is not in bridge.origins'
  if (( ! nonce_set )) || [[ ! "$nonce" =~ ^[A-Za-z0-9_-]{16,}$ ]]; then
    fail auth_missing 'per-launch nonce missing or malformed'
  fi
  if jq -e --arg op "$op" '(.bridge.forbidden // []) | index($op) != null' "$contract" >/dev/null 2>&1; then
    fail unknown_operation 'operation is forbidden for the bridge'
  fi
  jq -e --arg op "$op" '(.bridge.allowed_ops // []) | index($op) != null' "$contract" >/dev/null 2>&1 ||
    fail unknown_operation 'operation is not in bridge.allowed_ops'
  jq -cn --arg op "$op" '{ok:true,result:{decision:"allow",op:$op}}'
}

probe_page() {
  local targets='[]'
  if [[ -n "$bridge_url" ]]; then
    safe_url "$bridge_url" || usage
    targets="$(jq -c --arg u "$bridge_url" '. + [{label:"bridge",url:$u}]' <<<"$targets")"
  fi
  if [[ -n "$tailnet_host" ]]; then
    safe_host "$tailnet_host" || usage
    targets="$(jq -c --arg u "http://$tailnet_host/" '. + [{label:"tailnet",url:$u}]' <<<"$targets")"
  fi
  # Only URLs from the arguments appear in the page; it carries no credential.
  cat <<HTML
<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><title>Herdr artifact probe</title></head>
<body>
<h1>Herdr artifact probe</h1>
<p>Reports the real outcome of network attempts from this artifact runtime. It carries no key or credential.</p>
<pre id="result">running</pre>
<script>
(function () {
  var targets = ${targets};
  var report = {origin: String(location.origin), protocol: String(location.protocol), userAgent: navigator.userAgent, csp: [], results: []};
  document.addEventListener('securitypolicyviolation', function (e) {
    report.csp.push({blocked: String(e.blockedURI), directive: String(e.violatedDirective)});
  });
  function show() { document.getElementById('result').textContent = JSON.stringify(report, null, 2); }
  function withTimeout(promise, ms) {
    return Promise.race([promise, new Promise(function (resolve) { setTimeout(function () { resolve({outcome: 'timeout'}); }, ms); })]);
  }
  function tryFetch(t) {
    var attempt = fetch(t.url, {mode: 'cors', cache: 'no-store', credentials: 'omit'})
      .then(function (r) { return {outcome: 'resolved', status: r.status}; })
      .catch(function (err) { return {outcome: 'error', error: String(err && err.name), message: String(err && err.message)}; });
    return withTimeout(attempt, 5000).then(function (r) { r.label = t.label; r.kind = 'fetch'; r.url = t.url; return r; });
  }
  function tryWebSocket(t) {
    var attempt = new Promise(function (resolve) {
      var ws;
      try { ws = new WebSocket(t.url.replace(/^http/, 'ws')); } catch (err) { resolve({outcome: 'error', error: String(err && err.name), message: String(err && err.message)}); return; }
      ws.onopen = function () { ws.close(); resolve({outcome: 'opened'}); };
      ws.onerror = function () { resolve({outcome: 'error', error: 'websocket_error'}); };
    });
    return withTimeout(attempt, 5000).then(function (r) { r.label = t.label; r.kind = 'websocket'; r.url = t.url; return r; });
  }
  var jobs = [];
  targets.forEach(function (t) { jobs.push(tryFetch(t)); jobs.push(tryWebSocket(t)); });
  Promise.all(jobs).then(function (results) { report.results = results; report.done = true; show(); });
  show();
})();
</script>
</body>
</html>
HTML
}

# A TCP connect to the loopback bridge; nothing is bound or listened on.
bridge_reachable() {
  local hostport host port
  [[ "$bridge_url" =~ ^http://(127\.0\.0\.1|localhost|\[::1\]):([0-9]{1,5})(/.*)?$ ]] ||
    fail bridge_not_loopback 'bridge url must be http on 127.0.0.1, localhost or [::1] with a port'
  host="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[2]}"
  [[ "$host" == '[::1]' ]] && host='::1'
  hostport="$host $port"
  if command -v timeout >/dev/null 2>&1; then
    timeout 3 bash -c 'exec 3<>"/dev/tcp/$0/$1"' $hostport 2>/dev/null
  else
    bash -c 'exec 3<>"/dev/tcp/$0/$1"' $hostport 2>/dev/null
  fi
}

# A failed negative_auth step whose SSH text names a missing transport
# prerequisite (unknown host key, unreachable host) is BLOCKED, not FAIL. The
# text is only matched, never printed. Any other negative_auth failure (for
# example a session without authentication) stays FAIL.
transport_prerequisite() {
  case "$1" in
    *'Host key verification failed'*|*'REMOTE HOST IDENTIFICATION HAS CHANGED'*|*'No ED25519 host key is known'*|*'host key for'*'not known'*)
      echo host_key_unverified ;;
    *'Could not resolve hostname'*|*'Connection timed out'*|*'Connection refused'*|*'No route to host'*|*'Network is unreachable'*|*'Operation timed out'*)
      echo ssh_unreachable ;;
    *) echo '' ;;
  esac
}

# Git blob ids (as `git hash-object` stores them) of the files a PoC run used,
# keyed by repository-relative path: the evidence stays bound to the exact
# content even when the files are not yet committed at HEAD.
evidence_blobs() {
  local prefix='' blobs='{}' rel blob
  prefix="$(git -C "$plugin_root" rev-parse --show-prefix 2>/dev/null | tr -d '\r')" || prefix=''
  for rel in scripts/herdr-artifact.sh scripts/herdr-remote.sh; do
    [[ -f "$plugin_root/$rel" ]] || continue
    blob="$(git -C "$plugin_root" hash-object -- "$rel" 2>/dev/null | tr -d '\r')" || blob=''
    [[ "$blob" =~ ^[0-9a-f]{40}$ ]] || continue
    blobs="$(jq -c --arg k "$prefix$rel" --arg v "$blob" '. + {($k): $v}' <<<"$blobs")"
  done
  printf '%s\n' "$blobs"
}

poc() {
  local output='' rc=0 line name ok detail result='' result_code='' final code herdr_version=unknown head=''
  local blocker='' blocker_exit
  safe_target "$target" || usage
  [[ -n "$session" && "$session" =~ ^[A-Za-z0-9._@-]+$ ]] || usage
  preflight_check
  jq -cn --arg detail "tailnet target with tailscale Running" '{case:"preflight",ok:true,detail:$detail}'
  if [[ -n "$bridge_url" ]]; then
    bridge_reachable || fail bridge_unreachable 'loopback bridge did not accept a connection'
    jq -cn '{case:"bridge",ok:true,detail:"loopback bridge accepted a TCP connection"}'
  fi
  output="$(bash "$remote_script" poc --target "$target" --session "$session" 2>/dev/null)" || rc=$?
  output="${output//$'\r'/}"
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$line" || continue
    if jq -e 'has("result")' >/dev/null <<<"$line"; then
      result="$(jq -r '.result | tostring' <<<"$line")"
      result_code="$(jq -r '.code // empty | tostring' <<<"$line")"
      continue
    fi
    name="$(jq -r '.case // .step // empty | tostring' <<<"$line")"
    [[ "$name" =~ ^[a-z0-9_]+$ ]] || continue
    ok="$(jq -r 'if .ok == true then "true" else "false" end' <<<"$line")"
    # Only the request description or fixed detail text is kept, never pane output.
    detail="$(redact "$(jq -r '.detail // .request // "" | tostring' <<<"$line")")"
    if [[ "$name" == negative_auth && "$ok" == false ]]; then
      blocker="$(transport_prerequisite "$(jq -r '.response // "" | tostring' <<<"$line")")"
    fi
    if [[ "$name" == version && "$ok" == true ]]; then
      herdr_version="$(jq -r '.response // .detail // "" | tostring' <<<"$line" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)" || herdr_version=''
      [[ -n "$herdr_version" ]] || herdr_version=unknown
    fi
    jq -cn --arg case "$name" --argjson ok "$ok" --arg detail "$detail" '{case:$case,ok:$ok,detail:$detail}'
  done <<<"$output"
  # The status comes only from the real exit code of the remote PoC.
  if (( rc == 0 )) && [[ "$result" == PASS ]]; then
    final=PASS; code=0
  elif (( rc == 3 || rc == 4 )); then
    final=BLOCKED; code="$rc"
  elif (( rc == 6 )) && [[ -n "$blocker" ]]; then
    # Remote negative_auth exit 6 caused by a missing SSH prerequisite.
    blocker_exit="$(jq -r --arg c "$blocker" '.negative_codes[$c].exit // empty' "$contract" 2>/dev/null | tr -d '\r')" || blocker_exit=''
    [[ "$blocker_exit" =~ ^[0-9]+$ ]] || blocker_exit=3
    final=BLOCKED; code="$blocker_exit"
  else
    final=FAIL; code="$rc"; (( code != 0 )) || code=5
  fi
  [[ "$final" == BLOCKED ]] || blocker=''
  : "$result_code"
  head="$(git -C "$plugin_root" rev-parse HEAD 2>/dev/null | tr -d '\r')" || head=''
  jq -cn --arg result "$final" --argjson code "$code" --arg blocker "$blocker" --arg head "$head" \
    --argjson blobs "$(evidence_blobs)" \
    --arg tailscale "$(jq -r '.Version // "unknown"' <<<"$tailscale_json")" \
    --arg herdr "$herdr_version" --arg bash "${BASH_VERSION:-unknown}" --arg os "$(uname -s 2>/dev/null || echo unknown)" \
    '{result:$result,code:$code}
     + (if $blocker != "" then {blocker:$blocker} else {} end)
     + {head:$head,blobs:$blobs,versions:{contract:1,tailscale:$tailscale,herdr:$herdr,bash:$bash,os:$os}}'
  exit "$code"
}

case "$command_name" in
  contract-check) [[ -z "$target$session$origin$op$bridge_url$tailnet_host" ]] || usage; contract_check ;;
  preflight) [[ -n "$target" ]] || usage; preflight ;;
  bridge-policy) bridge_policy ;;
  probe-page) probe_page ;;
  poc) [[ -n "$target" && -n "$session" ]] || usage; poc ;;
  *) usage ;;
esac
