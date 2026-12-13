#!/usr/bin/env bash
# Offline tests for the Herdr client decision (#431): contract-check against
# the #469 spike contract and the decision record, and design-check over the
# design references. Mutations run only on temporary copies; shipped files and
# design HTML are never changed. No network, Tailscale, SSH or Herdr access.
set -euo pipefail
plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
repo_root="$(cd "$plugin_root/../.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
tmp="$(fixture_tmpdir herdr-client-test)"
trap 'rm -rf "${tmp:?}"' EXIT
client="$plugin_root/scripts/herdr-client.sh"
contract="$plugin_root/herdr-client-contract.json"
spike="$plugin_root/herdr-artifact-contract.json"
doc="$plugin_root/herdr-client.md"
fail() { echo "test-herdr-client: $*" >&2; exit 1; }
run() { rc=0; "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?; }
ok() {
  [[ "$rc" == 0 ]] && jq -e '.ok == true and .errors == []' "$tmp/out" >/dev/null ||
    fail "expected success, got $rc: $(cat "$tmp/out") $(cat "$tmp/err")"
}
# Expects exit 1 and an error that contains $1.
errs() {
  [[ "$rc" == 1 ]] && jq -e --arg want "$1" '.ok == false and (.errors | any(contains($want)))' "$tmp/out" >/dev/null ||
    fail "expected error '$1' (exit 1), got $rc: $(cat "$tmp/out") $(cat "$tmp/err")"
}
usage_err() {
  [[ "$rc" == 2 ]] && jq -e '.ok == false' "$tmp/out" >/dev/null || fail "expected usage error (exit 2), got $rc: $(cat "$tmp/out")"
}

[[ -f "$client" && -f "$contract" && -f "$spike" && -f "$doc" ]] || fail 'owned or input files missing'
[[ -x "$client" && -x "$0" ]] || [[ "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* ]] || fail 'scripts must be executable'
bash -n "$client"
before="$(cat "$contract" "$spike" "$doc" | cksum)"

# --- positive: shipped contract, spike and record (AC-1, AC-3, N-10) ---
run bash "$client" contract-check; ok
run bash "$client" contract-check --file "$contract" --spike "$spike" --doc "$doc"; ok
jq -e '.decision.path == "blocked"' "$spike" >/dev/null || fail 'negative path only: spike decision must be blocked'
jq -e '.decision.path == "blocked" and .client.implemented == false' "$contract" >/dev/null || fail 'client must not be implemented'
jq -e '.platform_matrix | del(.source_cells) | length >= 5' "$contract" >/dev/null || fail 'platform matrix needs 5 platforms'
jq -e '.server_side_permissions | length > 0' "$contract" >/dev/null || fail 'server-side permissions missing'
jq -e '.criteria | length == 25' "$contract" >/dev/null || fail 'contract must list 25 criteria'

# The decision record lists every criterion id of the contract with its status.
while IFS=$'\t' read -r id status; do
  grep -qE "^\| *${id} *\|.*\| *${status} *\|" "$doc" || fail "record lacks criterion $id with status $status"
done < <(jq -r '.criteria[] | [.id, .status] | @tsv' "$contract" | tr -d '\r')

# --- positive: design references in the repository (V-1) ---
run bash "$client" design-check; ok
run bash "$client" design-check --file "$contract" --root "$repo_root"; ok

# --- negative: mutated contract copies ---
mutate() {
  jq "$1" "$contract" >"$tmp/mutated.json"
  run bash "$client" contract-check --file "$tmp/mutated.json" --spike "$spike" --doc "$doc"
  errs "$2"
}
mutate '.decision.path = "native"' 'differs from spike decision.path'
mutate '.client.implemented = true' 'client.implemented must be false'
mutate '(.criteria[] | select(.id == "S-1") | .gates) = []' 'blocked criterion S-1 has no gates'
mutate 'del(.criteria[] | select(.id == "D-3"))' 'criterion D-3 missing'
mutate '.criteria += [.criteria[0]]' 'criterion AC-1 duplicated'
mutate '.criteria += [{id:"X-1",summary:"x",status:"met",gates:[]}]' 'unknown criterion X-1'
mutate '(.criteria[] | select(.id == "N-4") | .status) = "maybe"' 'criterion N-4 has unknown status maybe'
mutate '(.criteria[] | select(.id == "S-4") | .status) = "met"' 'client criterion S-4 cannot be met'
mutate '.alternatives[0].status = "approved"' 'must be needs_approval'
mutate '.alternatives[1].status = "implemented"' 'must be needs_approval'
mutate '.alternatives += [{id:"web_client",status:"needs_approval"}]' 'alternative web_client is not in the spike'
mutate '.platform_matrix.claude_web.network = "yes"' 'platform_matrix.claude_web.network is yes'
mutate '.platform_matrix.claude_ios.auth = "maybe"' 'platform_matrix.claude_ios.auth must be yes or no'
mutate 'del(.platform_matrix.claude_android)' 'platform_matrix.claude_android missing'
mutate '.platform_matrix.source_cells.network += ["no_such_cell"]' 'source cell no_such_cell'
mutate '.server_side_permissions = []' 'server_side_permissions must be non-empty'
mutate '.design_refs[0].sha256 = "abc"' 'needs a path and a 64-hex sha256'
mutate '.contract = "other"' 'herdr-client version 1'

# A yes cell is accepted when every source cell is supported in the spike.
jq '.matrix.claude_web.local_network.status = "supported" | .matrix.claude_web.sandbox_csp_cors.status = "supported" | .matrix.claude_web.vpn_routes.status = "supported"' \
  "$spike" >"$tmp/spike-supported.json"
jq '.platform_matrix.claude_web.network = "yes"' "$contract" >"$tmp/yes.json"
run bash "$client" contract-check --file "$tmp/yes.json" --spike "$tmp/spike-supported.json" --doc "$doc"; ok
# A spike that turns native makes the blocked client decision inconsistent.
jq '.decision.path = "native"' "$spike" >"$tmp/spike-native.json"
run bash "$client" contract-check --file "$contract" --spike "$tmp/spike-native.json" --doc "$doc"; errs 'differs from spike decision.path'

# --- negative: planted secrets in copies (AC-3) ---
key_header="-----BEGIN OPENSSH PRIV""ATE KEY-----"
{ cat "$doc"; printf '%s\n' "$key_header"; } >"$tmp/record-key.md"
run bash "$client" contract-check --file "$contract" --spike "$spike" --doc "$tmp/record-key.md"; errs 'secret pattern found in record-key.md'
jq --arg k "$key_header" '.decision.note = $k' "$contract" >"$tmp/contract-key.json"
run bash "$client" contract-check --file "$tmp/contract-key.json" --spike "$spike" --doc "$doc"; errs 'secret pattern found in contract-key.json'
jq --arg t "gh""p_$(printf 'a%.0s' {1..24})" '.decision.note = $t' "$contract" >"$tmp/contract-token.json"
run bash "$client" contract-check --file "$tmp/contract-token.json" --spike "$spike" --doc "$doc"; errs 'secret pattern found'
{ cat "$doc"; printf 'pass''word=hunter2\n'; } >"$tmp/record-pw.md"
run bash "$client" contract-check --file "$contract" --spike "$spike" --doc "$tmp/record-pw.md"; errs 'secret pattern found in record-pw.md'

# --- negative: missing or invalid inputs ---
cp "$contract" "$tmp/lonely.json"
run bash "$client" contract-check --file "$tmp/lonely.json" --spike "$spike"; errs 'decision record not found'
run bash "$client" contract-check --file "$tmp/none.json"; errs 'contract file not found'
printf '{' >"$tmp/broken.json"
run bash "$client" contract-check --file "$tmp/broken.json" --doc "$doc"; errs 'not valid JSON'
run bash "$client" contract-check --spike "$tmp/none.json"; errs 'spike contract not found'

# --- design-check on a temporary copy of the design files ---
design_root="$tmp/root"
while IFS= read -r ref; do
  mkdir -p "$design_root/$(dirname "$ref")"
  cp "$repo_root/$ref" "$design_root/$ref"
done < <(jq -r '.design_refs[].path' "$contract" | tr -d '\r')
run bash "$client" design-check --root "$design_root"; ok
first="$(jq -r '.design_refs[0].path' "$contract" | tr -d '\r')"
second="$(jq -r '.design_refs[1].path' "$contract" | tr -d '\r')"
{ printf 'X'; tail -c +2 "$repo_root/$first"; } >"$design_root/$first"
run bash "$client" design-check --root "$design_root"; errs "design_hash_mismatch: $first"
rm -f "$design_root/${second:?}"
run bash "$client" design-check --root "$design_root"; errs "design_missing: $second"
jq '.design_refs[0].path = "../outside.html"' "$contract" >"$tmp/escape.json"
run bash "$client" design-check --file "$tmp/escape.json"; errs 'design_path_invalid'
jq '.design_refs = []' "$contract" >"$tmp/no-refs.json"
run bash "$client" design-check --file "$tmp/no-refs.json"; errs 'design_refs must be a non-empty array'

# --- usage errors (exit 2) ---
run bash "$client"; usage_err
run bash "$client" frobnicate; usage_err
run bash "$client" contract-check --bogus x; usage_err
run bash "$client" contract-check --file; usage_err
run bash "$client" contract-check --root "$repo_root"; usage_err
run bash "$client" design-check --spike "$spike"; usage_err
run bash "$client" design-check --doc "$doc"; usage_err

# Shipped inputs stay untouched.
[[ "$(cat "$contract" "$spike" "$doc" | cksum)" == "$before" ]] || fail 'shipped files changed'

echo 'test-herdr-client: ok'
