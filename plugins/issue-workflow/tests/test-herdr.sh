#!/usr/bin/env bash
# Contract test of the Herdr CLI boundary (scripts/herdr.sh) against the
# deterministic fake in tests/fakes/herdr. No Herdr server is needed; jq is
# (the boundary's own prerequisite). Multi-line jq output is read through
# `tr -d '\r'` because the Windows build of jq writes CRLF. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-herdr.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
cd "$plugin_root"
herdr_sh="$plugin_root/scripts/herdr.sh"
fake="$plugin_root/tests/fakes/herdr"

jq --version >/dev/null 2>&1 || { echo "jq is required to run this test" >&2; exit 1; }
[[ -x "$herdr_sh" ]] || { echo "scripts/herdr.sh must exist and be executable" >&2; exit 1; }
[[ -x "$fake" ]] || { echo "tests/fakes/herdr must exist and be executable" >&2; exit 1; }
bash -n "$herdr_sh" "$fake"

tmp="$(fixture_tmpdir claude-herdr-test)"
trap 'rm -rf "$tmp" || true' EXIT
fake_dir="$tmp/fake"
mkdir -p "$fake_dir" "$tmp/bin" "$tmp/shim"
cp "$fake" "$tmp/bin/herdr"
chmod +x "$tmp/bin/herdr"

# A PATH without any `herdr`, so "missing binary" does not depend on the machine.
path_without_herdr() {
  local d out=""
  local IFS=:
  for d in $PATH; do
    [[ -x "$d/herdr" || -x "$d/herdr.exe" ]] && continue
    out="${out:+$out:}$d"
  done
  printf '%s' "$out"
}
base_path="$(path_without_herdr)"
export HERDR_FAKE_DIR="$fake_dir"
# CLAUDE_ISSUE_HERDR_BIN is allowlisted by clean-env.sh; unset it for the missing-binary and PATH-lookup cases.
unset CLAUDE_ISSUE_HERDR_BIN

# scenario <pattern> <exit> <stdout> [<stderr>]: appends one tab-separated record to the fake's scenario.
scenario() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$fake_dir/scenario"; }
reset_fake() { rm -f "$fake_dir/scenario" "$fake_dir/calls.jsonl"; }
# run_bin <args...>: herdr.sh with the fake on the PATH; stdout in $out, stderr in $err, status in $rc.
run_bin() {
  set +e
  PATH="$tmp/bin:$base_path" bash "$herdr_sh" "$@" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(cat "$tmp/out")"
  err="$(cat "$tmp/err")"
}
# run_env <VAR=value...> -- <args...>: like run_bin with extra environment and an explicit PATH.
run_env() {
  local vars=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do vars+=("$1"); shift; done
  shift
  set +e
  env "${vars[@]}" bash "$herdr_sh" "$@" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(cat "$tmp/out")"
  err="$(cat "$tmp/err")"
}
last_call() { tail -n 1 "$fake_dir/calls.jsonl"; }

# Usage: no command, unknown command, and `call` without arguments exit 64 with usage on stderr.
run_bin; [[ $rc -eq 64 && "$err" == *"usage: herdr.sh"* ]] || { echo "no command must exit 64 with usage" >&2; exit 1; }
run_bin frobnicate; [[ $rc -eq 64 && "$err" == *"usage: herdr.sh"* ]] || { echo "unknown command must exit 64" >&2; exit 1; }
run_bin call; [[ $rc -eq 64 ]] || { echo "call without arguments must exit 64" >&2; exit 1; }
[[ ! -f "$fake_dir/calls.jsonl" ]] || { echo "usage errors must never invoke herdr" >&2; exit 1; }

# Success passthrough: the JSON that Herdr prints reaches the caller unchanged (pretty-printing included).
reset_fake
scenario 'agent list' 0 '{\n  "type": "agent_list",\n  "agents": []\n}\n'
run_bin call agent list
[[ $rc -eq 0 ]] || { echo "successful call must exit 0: $err" >&2; exit 1; }
[[ "$out" == $'{\n  "type": "agent_list",\n  "agents": []\n}' ]] || { echo "stdout must be passed through unchanged, got: $out" >&2; exit 1; }
[[ -z "$err" ]] || { echo "successful call must not print to stderr: $err" >&2; exit 1; }
[[ "$(last_call)" == '["agent","list"]' ]] || { echo "argv must reach herdr verbatim: $(last_call)" >&2; exit 1; }

# Fake determinism: the same call twice gives byte-identical output and identical argv records.
run_bin call agent list; first="$out"
run_bin call agent list
[[ "$out" == "$first" ]] || { echo "fake must be deterministic" >&2; exit 1; }
[[ "$(wc -l <"$fake_dir/calls.jsonl")" -eq 3 && "$(sort -u "$fake_dir/calls.jsonl" | wc -l)" -eq 1 ]] || { echo "every call must be recorded" >&2; exit 1; }

# CLI envelope: the real Herdr CLI prints {"id":"cli:...","result":{...}} (seen on herdr 0.9.1);
# the boundary unwraps it so every caller sees the bare result object, while an object that only
# happens to carry "id" without "result" (an error-shaped success) is left alone.
reset_fake
scenario 'workspace get w1' 0 '{"id":"cli:workspace:get","result":{"type":"workspace_info","workspace":{"workspace_id":"w1"}}}\n'
scenario 'workspace get w2' 0 '{"id":"cli:workspace:get","type":"workspace_info"}\n'
run_bin call workspace get w1
[[ $rc -eq 0 && "$out" == '{"type":"workspace_info","workspace":{"workspace_id":"w1"}}' ]] || { echo "the CLI envelope must be unwrapped to its result, got: $out" >&2; exit 1; }
run_bin call workspace get w2
[[ $rc -eq 0 && "$out" == '{"id":"cli:workspace:get","type":"workspace_info"}' ]] || { echo "an object without result must pass through, got: $out" >&2; exit 1; }
[[ "$(printf '%s' "$out" | od -c | grep -c '\\r')" -eq 0 ]] || { echo "unwrapped output must not contain CR" >&2; exit 1; }

# Missing binary: no CLAUDE_ISSUE_HERDR_BIN and no herdr on the PATH exit 64 with a diagnostic naming both options.
run_env PATH="$base_path" -- call agent list
[[ $rc -eq 64 ]] || { echo "missing herdr must exit 64, got $rc" >&2; exit 1; }
[[ "$err" == *"CLAUDE_ISSUE_HERDR_BIN"* && "$err" == *"PATH"* ]] || { echo "missing-binary diagnostic must name CLAUDE_ISSUE_HERDR_BIN and PATH" >&2; exit 1; }
[[ -z "$out" ]] || { echo "missing herdr must print nothing on stdout" >&2; exit 1; }
run_env CLAUDE_ISSUE_HERDR_BIN="$tmp/does-not-exist" PATH="$tmp/bin:$base_path" -- call agent list
[[ $rc -eq 64 && "$err" == *"not executable"* ]] || { echo "a non-executable CLAUDE_ISSUE_HERDR_BIN must exit 64 even with herdr on the PATH" >&2; exit 1; }

# CLAUDE_ISSUE_HERDR_BIN wins over a herdr on the PATH: the PATH one is a decoy that must never run.
printf '#!/usr/bin/env bash\ntouch "%s/decoy-ran"\nexit 0\n' "$tmp" >"$tmp/shim/herdr"
chmod +x "$tmp/shim/herdr"
reset_fake
scenario 'agent list' 0 '{"type":"agent_list"}\n'
run_env CLAUDE_ISSUE_HERDR_BIN="$tmp/bin/herdr" PATH="$tmp/shim:$base_path" -- call agent list
[[ $rc -eq 0 && ! -f "$tmp/decoy-ran" && -f "$fake_dir/calls.jsonl" ]] || { echo "CLAUDE_ISSUE_HERDR_BIN must take precedence over the PATH" >&2; exit 1; }
rm -f "$tmp/shim/herdr"

# Herdr error (exit 1, JSON on stderr) is normalized to {"error":{"code","message"}} on stdout, exit 1.
reset_fake
scenario 'agent get *' 1 '' '{"id":"r1","error":{"code":"agent_blocked","message":"agent is waiting for approval"}}\n'
run_bin call agent get iw7-single
[[ $rc -eq 1 ]] || { echo "herdr error must exit 1, got $rc" >&2; exit 1; }
[[ "$out" == '{"error":{"code":"agent_blocked","message":"agent is waiting for approval"}}' ]] || { echo "error must be normalized on stdout, got: $out" >&2; exit 1; }
[[ "$(last_call)" == '["agent","get","iw7-single"]' ]] || { echo "argv of a failing call must still be recorded" >&2; exit 1; }

# Non-JSON stderr with exit 1 is wrapped as code herdr_error with the raw text as message.
reset_fake
scenario 'workspace close *' 1 '' 'something went wrong\nsecond line\n'
run_bin call workspace close ws-1
[[ $rc -eq 1 ]] || { echo "non-JSON herdr error must still exit 1" >&2; exit 1; }
[[ "$(printf '%s' "$out" | jq -r '.error.code')" == "herdr_error" ]] || { echo "non-JSON stderr must be wrapped as herdr_error: $out" >&2; exit 1; }
[[ "$(printf '%s' "$out" | jq -r '.error.message' | tr -d '\r')" == $'something went wrong\nsecond line' ]] || { echo "raw stderr must become the message: $out" >&2; exit 1; }
# JSON on stderr without an error object is wrapped the same way, never mistaken for a Herdr error.
reset_fake
scenario 'agent read *' 1 '' '{"warning":"x"}\n'
run_bin call agent read a
[[ $rc -eq 1 && "$(printf '%s' "$out" | jq -r '.error.code')" == "herdr_error" ]] || { echo "stderr JSON without .error must be wrapped" >&2; exit 1; }

# CLI syntax errors (exit 2) pass Herdr's stderr through and exit 2 without JSON on stdout.
reset_fake
scenario '--bogus' 2 '' 'unknown option: --bogus\nrun herdr --help for usage\n'
run_bin call --bogus
[[ $rc -eq 2 ]] || { echo "herdr syntax error must exit 2, got $rc" >&2; exit 1; }
[[ -z "$out" && "$err" == *"unknown option: --bogus"* ]] || { echo "syntax error must pass stderr through" >&2; exit 1; }

# Any other exit status is an unexpected runtime failure: diagnostic on stderr, exit 70.
reset_fake
scenario 'pane run *' 137 '' 'killed\n'
run_bin call pane run x
[[ $rc -eq 70 ]] || { echo "unexpected herdr exit must map to 70, got $rc" >&2; exit 1; }
[[ -z "$out" && "$err" == *"unexpected status 137"* && "$err" == *"killed"* ]] || { echo "70 must carry a diagnostic with the status and stderr" >&2; exit 1; }

# Exit 0 without valid JSON on stdout (prose, JSON null) is malformed output: exit 65.
reset_fake
scenario 'worktree list' 0 'not json at all\n'
scenario 'agent wait *' 0 'null\n'
for args in 'worktree list' 'agent wait a'; do
  # shellcheck disable=SC2086
  run_bin call $args
  [[ $rc -eq 65 ]] || { echo "malformed stdout for '$args' must exit 65, got $rc" >&2; exit 1; }
  [[ -z "$out" && "$err" == *"no valid JSON"* ]] || { echo "malformed output must be reported on stderr only" >&2; exit 1; }
done
# Exit 0 with an empty stdout is a result-less success (herdr 0.9.1 `pane run` prints nothing).
reset_fake
scenario 'pane run *' 0 ''
run_bin call pane run w1:p1 'echo hi'
[[ $rc -eq 0 && "$out" == '{"type":"ok"}' ]] || { echo "an empty stdout on success must become {\"type\":\"ok\"}, got $rc: $out" >&2; exit 1; }

# `agent read` and `pane read` print the terminal text itself (herdr 0.9.1): the boundary wraps
# it as a pane_read result with the requested source, keeping every line and byte of the text; an
# envelope with a pane_read result is unwrapped like any other reply.
reset_fake
scenario 'agent read iw9-wp-a *' 0 'line one\n  "quoted" {not: json}\n<!-- iw-delivery 9/wp-a/1 -->\n'
scenario 'pane read w1:p1 *' 0 '{"id":"cli:pane:read","result":{"type":"pane_read","read":{"text":"from json","source":"recent"}}}\n'
scenario 'pane read w1:p2' 0 '{"looks": "like json"}\n'
scenario 'pane read w1:p3' 0 '{"type":"pane_read","read":{"text":"bare","source":"visible"}}\n'
run_bin call agent read iw9-wp-a --source recent-unwrapped --lines 200
[[ $rc -eq 0 ]] || { echo "agent read must succeed on plain text, got $rc: $err" >&2; exit 1; }
[[ "$(printf '%s' "$out" | jq -r '.type + "|" + .read.source + "|" + .read.format')" == "pane_read|recent-unwrapped|text" ]] || { echo "plain read output must be wrapped as pane_read: $out" >&2; exit 1; }
[[ "$(printf '%s' "$out" | jq -r '.read.text' | tr -d '\r')" == $'line one\n  "quoted" {not: json}\n<!-- iw-delivery 9/wp-a/1 -->' ]] || { echo "the wrapped text must be byte-exact: $out" >&2; exit 1; }
run_bin call pane read w1:p1 --lines 5
[[ $rc -eq 0 && "$out" == '{"type":"pane_read","read":{"text":"from json","source":"recent"}}' ]] || { echo "a pane_read envelope must be unwrapped: $out" >&2; exit 1; }
run_bin call pane read w1:p2
[[ $rc -eq 0 && "$(printf '%s' "$out" | jq -r '.read.text' | tr -d '\r')" == '{"looks": "like json"}' && "$(printf '%s' "$out" | jq -r '.read.source')" == recent ]] || { echo "terminal text that happens to be JSON must still be wrapped as text: $out" >&2; exit 1; }
run_bin call pane read w1:p3
[[ $rc -eq 0 && "$out" == '{"type":"pane_read","read":{"text":"bare","source":"visible"}}' ]] || { echo "a bare pane_read object (the fake's shape) must pass through: $out" >&2; exit 1; }

# Arguments with spaces, quotes, dollar signs, backticks, backslashes, tabs and newlines reach Herdr
# verbatim, one argv element each.
reset_fake
scenario 'agent prompt *' 0 '{"type":"agent_prompted"}\n'
weird=$'say "hi" $HOME `x` \\ back\nsecond line\t tab'
run_bin call agent prompt iw7-single "$weird" --wait --timeout 20000
[[ $rc -eq 0 ]] || { echo "prompt call must succeed: $err" >&2; exit 1; }
last_call | jq -e --arg w "$weird" '. == ["agent","prompt","iw7-single",$w,"--wait","--timeout","20000"]' >/dev/null \
  || { echo "argv must be preserved exactly: $(last_call)" >&2; exit 1; }

# Byte-exact passthrough includes indentation and both trailing newlines.
reset_fake
pretty_reply='{\n  "type": "agent_list",\n  "agents": [\n    {"id": "a1"}\n  ]\n}\n\n'
scenario 'agent list' 0 "$pretty_reply"
printf '%b' "$pretty_reply" >"$tmp/expected-pretty"
run_bin call agent list
[[ $rc -eq 0 ]] || { echo "pretty JSON call must succeed: $err" >&2; exit 1; }
cmp -s "$tmp/expected-pretty" "$tmp/out" || { echo "pretty JSON reply must pass through byte-identically" >&2; exit 1; }

# A CLI envelope is compacted to .result and ends with one newline.
reset_fake
scenario 'workspace get byte-envelope' 0 '{ "id": "cli:workspace:get", "result": { "type": "workspace_info", "workspace": { "workspace_id": "byte-envelope" } } }\n'
printf '%s\n' '{"type":"workspace_info","workspace":{"workspace_id":"byte-envelope"}}' >"$tmp/expected-envelope"
run_bin call workspace get byte-envelope
[[ $rc -eq 0 ]] || { echo "envelope call must succeed: $err" >&2; exit 1; }
cmp -s "$tmp/expected-envelope" "$tmp/out" || { echo "envelope result must be compact with one trailing newline" >&2; exit 1; }

# Invalid JSON on an ordinary successful call is a malformed Herdr reply.
reset_fake
scenario 'workspace get invalid-json' 0 '{"type": invalid}\n'
run_bin call workspace get invalid-json
[[ $rc -eq 65 ]] || { echo "invalid JSON reply must exit 65, got $rc" >&2; exit 1; }

# Exit 1 puts normalized errors on stdout, for both JSON and plain-text stderr.
reset_fake
scenario 'agent get byte-error' 1 '' '{"id":"r2","error":{"code":"agent_blocked","message":"waiting"}}\n'
printf '%s\n' '{"error":{"code":"agent_blocked","message":"waiting"}}' >"$tmp/expected-json-error"
run_bin call agent get byte-error
[[ $rc -eq 1 ]] || { echo "JSON Herdr error must exit 1, got $rc" >&2; exit 1; }
cmp -s "$tmp/expected-json-error" "$tmp/out" || { echo "JSON Herdr error must have exact normalized stdout" >&2; exit 1; }
reset_fake
scenario 'workspace close byte-error' 1 '' 'plain failure\n'
printf '%s\n' '{"error":{"code":"herdr_error","message":"plain failure"}}' >"$tmp/expected-text-error"
run_bin call workspace close byte-error
[[ $rc -eq 1 ]] || { echo "plain Herdr error must exit 1, got $rc" >&2; exit 1; }
cmp -s "$tmp/expected-text-error" "$tmp/out" || { echo "plain Herdr error must have exact normalized stdout" >&2; exit 1; }

# Text replies are wrapped with the current field order, escaping, and final newline.
reset_fake
scenario 'agent read byte-text --source recent-unwrapped' 0 'line one\nline two\n'
printf '%s\n' '{"type":"pane_read","read":{"source":"recent-unwrapped","format":"text","text":"line one\nline two\n"}}' >"$tmp/expected-agent-read"
run_bin call agent read byte-text --source recent-unwrapped
[[ $rc -eq 0 ]] || { echo "agent read text call must succeed: $err" >&2; exit 1; }
cmp -s "$tmp/expected-agent-read" "$tmp/out" || { echo "agent read text must have exact wrapped stdout" >&2; exit 1; }
reset_fake
scenario 'plugin config-dir byte-plugin' 0 '  /tmp/herdr-config  \n'
printf '%s\n' '{"type":"plugin_config_dir","plugin_id":"byte-plugin","path":"/tmp/herdr-config"}' >"$tmp/expected-config-dir"
run_bin call plugin config-dir byte-plugin
[[ $rc -eq 0 ]] || { echo "plugin config-dir text call must succeed: $err" >&2; exit 1; }
cmp -s "$tmp/expected-config-dir" "$tmp/out" || { echo "plugin config-dir text must have exact wrapped stdout" >&2; exit 1; }

# The fake records every argv byte through jq, including an empty argument.
reset_fake
scenario 'agent prompt *' 0 '{"type":"agent_prompted"}\n'
boundary_special=$'quote " slash \\ tab \t newline \n CR \r control \x01 UTF-8 \u00e4\u20ac'
boundary_argv=(agent prompt byte-argv "$boundary_special" '')
run_bin call "${boundary_argv[@]}"
[[ $rc -eq 0 ]] || { echo "special-byte argv call must succeed: $err" >&2; exit 1; }
jq -cn '$ARGS.positional' --args -- "${boundary_argv[@]}" | tr -d '\r' >"$tmp/expected-call"
cmp -s "$tmp/expected-call" "$fake_dir/calls.jsonl" || { echo "calls.jsonl must record the exact special-byte argv" >&2; exit 1; }

# Session scoping: CLAUDE_ISSUE_HERDR_SESSION is prepended as `--session <name>` before every command.
reset_fake
scenario '--session iw-test agent list' 0 '{"type":"agent_list","agents":[]}\n'
run_env CLAUDE_ISSUE_HERDR_SESSION=iw-test PATH="$tmp/bin:$base_path" -- call agent list
[[ $rc -eq 0 ]] || { echo "session-scoped call must succeed: $err" >&2; exit 1; }
[[ "$(last_call)" == '["--session","iw-test","agent","list"]' ]] || { echo "session must be the first argv pair: $(last_call)" >&2; exit 1; }
run_bin call agent list
[[ $rc -eq 1 && "$(last_call)" == '["agent","list"]' ]] || { echo "without the variable no --session may be sent" >&2; exit 1; }

# Herdr never reads the caller's stdin: a call with stdin attached neither consumes nor forwards it.
reset_fake
scenario 'agent list' 0 '{"type":"agent_list"}\n'
printf 'stdin-data\n' | PATH="$tmp/bin:$base_path" bash "$herdr_sh" call agent list >/dev/null
[[ "$(last_call)" == '["agent","list"]' ]] || { echo "stdin must not change the call" >&2; exit 1; }

# probe: {"bin","version","jq","server"} from --version and status --json; a stopped server is false, not an error.
reset_fake
scenario '--version' 0 'herdr 9.9.9\n'
scenario 'status --json' 0 '{"client":{"version":"9.9.9"},"server":{"status":"not_running","running":false}}\n'
run_bin probe
[[ $rc -eq 0 ]] || { echo "probe must exit 0 with a stopped server: $err" >&2; exit 1; }
printf '%s' "$out" | jq -e --arg bin "$tmp/bin/herdr" '.bin == $bin and .version == "9.9.9" and (.jq | startswith("jq-")) and .server == false' >/dev/null \
  || { echo "probe shape/values wrong: $out" >&2; exit 1; }
[[ "$(printf '%s' "$out" | jq -c 'keys')" == '["bin","jq","profiles","server","version"]' ]] || { echo "probe must print exactly bin/jq/profiles/server/version" >&2; exit 1; }
# The profile capability is probe evidence, best effort: without a `plugin list` reply it is simply absent.
printf '%s' "$out" | jq -e '.profiles.plugin == "issue-workflow.profiles" and .profiles.installed == false and .profiles.enabled == false
  and .profiles.root == null and .profiles.config == null and .profiles.protocol == null' >/dev/null \
  || { echo "probe must report an unknown profile capability as not installed: $out" >&2; exit 1; }
[[ "$(jq -r 'join(" ")' "$fake_dir/calls.jsonl" | tr -d '\r' | tr '\n' '|')" == '--version|status --json|plugin list --json|' ]] || { echo "probe must call --version, status --json and plugin list --json only" >&2; exit 1; }
reset_fake
scenario '--version' 0 'herdr 9.9.9\n'
scenario 'status --json' 0 '{"server":{"status":"running","running":true}}\n'
run_bin probe
[[ $rc -eq 0 && "$(printf '%s' "$out" | jq -r '.server')" == "true" ]] || { echo "probe must report a running server as true" >&2; exit 1; }
reset_fake
scenario '--version' 0 'herdr 9.9.9\n'
scenario 'status --json' 1 '' '{"error":{"code":"server_not_running","message":"no server"}}\n'
run_bin probe
[[ $rc -eq 0 && "$(printf '%s' "$out" | jq -r '.server')" == "false" ]] || { echo "a failing status must give server false, not a probe failure" >&2; exit 1; }
run_bin probe extra; [[ $rc -eq 64 ]] || { echo "probe takes no arguments" >&2; exit 1; }
reset_fake
scenario '--version' 1 '' 'not herdr\n'
run_bin probe
[[ $rc -eq 70 && "$err" == *"--version"* ]] || { echo "a binary that cannot answer --version must exit 70" >&2; exit 1; }
run_env PATH="$base_path" -- probe
[[ $rc -eq 64 ]] || { echo "probe without herdr must exit 64" >&2; exit 1; }
# probe honours the session too.
reset_fake
scenario '--version' 0 'herdr 9.9.9\n'
scenario '--session iw-test status --json' 0 '{"server":{"running":true}}\n'
run_env CLAUDE_ISSUE_HERDR_SESSION=iw-test PATH="$tmp/bin:$base_path" -- probe
[[ $rc -eq 0 && "$(printf '%s' "$out" | jq -r '.server')" == "true" ]] || { echo "probe must query the status of the configured session" >&2; exit 1; }

# Missing jq: the boundary refuses with exit 64 and a diagnostic naming jq, for call and probe alike, before
# touching Herdr. Absence is simulated by a `jq` shim that fails (herdr.sh checks `jq --version`, not the
# mere presence of a file on the PATH), because removing the real jq from a PATH that also holds the core
# tools is not portable between Git Bash and Linux.
printf '#!/usr/bin/env bash\nexit 127\n' >"$tmp/shim/jq"
chmod +x "$tmp/shim/jq"
for sub in "call agent list" probe; do
  reset_fake
  # shellcheck disable=SC2086
  run_env PATH="$tmp/shim:$tmp/bin:$base_path" -- $sub
  [[ $rc -eq 64 ]] || { echo "herdr.sh $sub without jq must exit 64, got $rc" >&2; exit 1; }
  [[ "$err" == *"jq is required"* ]] || { echo "no-jq diagnostic must name jq: $err" >&2; exit 1; }
  [[ -z "$out" && ! -f "$fake_dir/calls.jsonl" ]] || { echo "without jq herdr must not be invoked" >&2; exit 1; }
done

# A jq marker is valid only for the exact PATH it records. A stale marker must
# still probe the failing shim before either subcommand can invoke Herdr.
for sub in "call agent list" probe; do
  reset_fake
  stale_tmp="$tmp/stale-jq-${sub%% *}"
  mkdir -p "$stale_tmp"
  # shellcheck disable=SC2086
  run_env TMPDIR="$stale_tmp" IW_HERDR_JQ_CHECKED="$base_path" PATH="$tmp/shim:$tmp/bin:$base_path" -- $sub
  [[ $rc -eq 64 && "$err" == *"jq is required"* ]] || { echo "stale jq marker must not bypass the $sub prerequisite: $rc $err" >&2; exit 1; }
  [[ -z "$out" && ! -f "$fake_dir/calls.jsonl" ]] || { echo "stale jq marker must not invoke Herdr" >&2; exit 1; }
done
rm -f "$tmp/shim/jq"

# A matching marker skips only the version probe; an absent marker probes once.
real_jq="$(command -v jq)"
count_path="$tmp/shim:$tmp/bin:$base_path"
cat >"$tmp/shim/jq" <<'JQ_SHIM'
#!/usr/bin/env bash
if [[ ${1:-} == --version ]]; then printf 'version\n' >>"$IW_TEST_JQ_LOG"; fi
exec "$IW_TEST_REAL_JQ" "$@"
JQ_SHIM
chmod +x "$tmp/shim/jq"
for marker in matching absent; do
  reset_fake
  scenario 'agent list' 0 '{"type":"agent_list"}\n'
  count_tmp="$tmp/count-jq-$marker"
  mkdir -p "$count_tmp"
  count_log="$count_tmp/versions"
  if [[ $marker == matching ]]; then
    run_env TMPDIR="$count_tmp" PATH="$count_path" IW_HERDR_JQ_CHECKED="$count_path" \
      IW_TEST_JQ_LOG="$count_log" IW_TEST_REAL_JQ="$real_jq" -- call agent list
    [[ ! -s "$count_log" ]] || { echo "a matching jq marker must skip --version" >&2; exit 1; }
  else
    unset IW_HERDR_JQ_CHECKED
    run_env TMPDIR="$count_tmp" PATH="$count_path" IW_TEST_JQ_LOG="$count_log" \
      IW_TEST_REAL_JQ="$real_jq" -- call agent list
    [[ -f "$count_log" && "$(wc -l <"$count_log")" -eq 1 ]] || { echo "an absent jq marker must probe --version exactly once" >&2; exit 1; }
  fi
  [[ $rc -eq 0 && "$out" == '{"type":"agent_list"}' ]] || { echo "counting jq shim must preserve a successful call: $rc $err" >&2; exit 1; }
done
rm -f "$tmp/shim/jq"

# Each call gets its own TMPDIR; all three temporary file types must disappear
# on every exit path, including malformed JSON and unexpected Herdr failures.
no_call_temps() {
  local leftover=( "$1"/herdr-call.* )
  [[ ! -e "${leftover[0]}" ]] || { echo "call left temporary files in $1" >&2; exit 1; }
}
reset_fake
passthrough_reply='{"type":"agent_list"}\r\n{"type":"second"}'
scenario 'agent list' 0 "$passthrough_reply"
call_tmp="$tmp/call-passthrough"; mkdir -p "$call_tmp"
printf '%b' "$passthrough_reply" >"$call_tmp/expected"
run_env TMPDIR="$call_tmp" PATH="$tmp/bin:$base_path" -- call agent list
[[ $rc -eq 0 ]] || { echo "CRLF passthrough call must succeed: $rc $err" >&2; exit 1; }
cmp -s "$call_tmp/expected" "$tmp/out" || { echo "CRLF reply without trailing newline must pass through byte-identically" >&2; exit 1; }
no_call_temps "$call_tmp"

reset_fake
scenario 'workspace get stream' 0 '{"id":"a","result":{"type":"first"}}\n{"id":"b","result":{"type":"second"}}\n'
call_tmp="$tmp/call-envelope-stream"; mkdir -p "$call_tmp"
printf '%s\n' '{"type":"first"}' '{"type":"second"}' >"$call_tmp/expected"
run_env TMPDIR="$call_tmp" PATH="$tmp/bin:$base_path" -- call workspace get stream
[[ $rc -eq 0 ]] || { echo "envelope stream call must succeed: $rc $err" >&2; exit 1; }
cmp -s "$call_tmp/expected" "$tmp/out" || { echo "envelope stream must print the same compact lines" >&2; exit 1; }
no_call_temps "$call_tmp"

reset_fake
scenario 'agent get cleanup' 1 '' '{"id":"r1","error":{"code":"agent_blocked","message":"waiting"}}\n'
call_tmp="$tmp/call-error"; mkdir -p "$call_tmp"
printf '%s\n' '{"error":{"code":"agent_blocked","message":"waiting"}}' >"$call_tmp/expected"
run_env TMPDIR="$call_tmp" PATH="$tmp/bin:$base_path" -- call agent get cleanup
[[ $rc -eq 1 ]] || { echo "JSON error call must exit 1: $rc $err" >&2; exit 1; }
cmp -s "$call_tmp/expected" "$tmp/out" || { echo "exit-1 error JSON must stay normalized" >&2; exit 1; }
no_call_temps "$call_tmp"

reset_fake
scenario '--cleanup-error' 2 '' 'unknown option: --cleanup-error\n'
call_tmp="$tmp/call-syntax"; mkdir -p "$call_tmp"
run_env TMPDIR="$call_tmp" PATH="$tmp/bin:$base_path" -- call --cleanup-error
[[ $rc -eq 2 && "$err" == 'unknown option: --cleanup-error' && -z "$out" ]] || { echo "syntax error must pass stderr through and exit 2: $rc $err" >&2; exit 1; }
no_call_temps "$call_tmp"

reset_fake
scenario 'workspace get cleanup-invalid' 0 '{invalid json}\n' 'extra stderr\n'
call_tmp="$tmp/call-invalid"; mkdir -p "$call_tmp"
run_env TMPDIR="$call_tmp" PATH="$tmp/bin:$base_path" -- call workspace get cleanup-invalid
[[ $rc -eq 65 && -z "$out" && "$err" == *"no valid JSON"* && "$err" == *"--- stdout ---"* && "$err" == *"{invalid json}"* && "$err" == *"--- stderr ---"* && "$err" == *"extra stderr"* ]] || { echo "invalid JSON must exit 65 with stdout/stderr dump: $rc $err" >&2; exit 1; }
no_call_temps "$call_tmp"

reset_fake
scenario 'pane run cleanup' 137 '' 'killed\n'
call_tmp="$tmp/call-unexpected"; mkdir -p "$call_tmp"
run_env TMPDIR="$call_tmp" PATH="$tmp/bin:$base_path" -- call pane run cleanup
[[ $rc -eq 70 && "$err" == *"unexpected status 137"* ]] || { echo "unexpected Herdr status must exit 70: $rc $err" >&2; exit 1; }
no_call_temps "$call_tmp"

# Profile only exec calls made by herdr.sh: the fake may use jq and tr itself.
reset_fake
scenario 'agent list' 0 '{"type":"agent_list"}\n'
spawn_tmp="$tmp/call-spawn"; mkdir -p "$spawn_tmp"
spawn_log="$spawn_tmp/spawn.tsv"
run_env TMPDIR="$spawn_tmp" PATH="$tmp/bin:$base_path" IW_HERDR_JQ_CHECKED="$tmp/bin:$base_path" \
  BASH_ENV="$plugin_root/tests/timing/spawn-profile-hook.sh" IW_SPAWN_PROFILE_LOG="$spawn_log" -- call agent list
[[ $rc -eq 0 && "$out" == '{"type":"agent_list"}' && -f "$spawn_log" ]] || { echo "profiled passthrough call must succeed: $rc $err" >&2; exit 1; }
awk -F '\t' '$1 == "exec" && $5 ~ /(^|[\\/])herdr[.]sh:[0-9]+$/ {
  if ($2 == "jq") jq_count++
  if ($2 ~ /^(mktemp|dirname|cat|tr)$/) forbidden = forbidden " " $2
} END {
  if (jq_count != 1 || forbidden != "") {
    printf "herdr.sh spawn budget: jq=%d forbidden=%s\n", jq_count, forbidden > "/dev/stderr"
    exit 1
  }
}' "$spawn_log"
no_call_temps "$spawn_tmp"

# The fake itself: no HERDR_FAKE_DIR exits 70, an unmatched argv answers like a Herdr error (exit 1, JSON
# stderr), comment and empty lines in the scenario are ignored, and the first matching record wins.
set +e
env -u HERDR_FAKE_DIR "$fake" agent list >/dev/null 2>&1; rc=$?
set -e
[[ $rc -eq 70 ]] || { echo "fake without HERDR_FAKE_DIR must exit 70" >&2; exit 1; }
reset_fake
printf '# comment\n\n' >>"$fake_dir/scenario"
scenario 'agent *' 0 '{"first":true}\n'
scenario 'agent list' 0 '{"second":true}\n'
run_bin call agent list
[[ $rc -eq 0 && "$out" == '{"first":true}' ]] || { echo "first matching scenario record must win" >&2; exit 1; }
run_bin call worktree list
[[ $rc -eq 1 && "$(printf '%s' "$out" | jq -r '.error.code')" == "fake_no_scenario" ]] || { echo "unmatched argv must become a normalized fake_no_scenario error" >&2; exit 1; }

# --- the profile capability (ISSUE-014) ------------------------------------------------------
# The runtime of a logical role — agent kind, model, execution mode, native start arguments — is
# resolved by the Herdr plugin issue-workflow.profiles and by nothing in this repository's plugin.
# The fake answers `plugin list --json` with the REAL herdr-plugins/issue-workflow-profiles, so the
# real resolver runs here against a temporary profiles.ini; only the Herdr server is faked.
profiles_plugin_root="$(cd "$plugin_root/../.." && pwd)/herdr-plugins/issue-workflow-profiles"
[[ -x "$profiles_plugin_root/bin/profiles.sh" ]] || { echo "$profiles_plugin_root/bin/profiles.sh must exist and be executable" >&2; exit 1; }
profiles_dir="$tmp/profiles"
mkdir -p "$profiles_dir"
write_profiles() { printf '%s\n' "$@" >"$profiles_dir/profiles.ini"; }
scenario_profiles() {
  scenario 'plugin list --json' 0 "$(jq -cn --arg r "$profiles_plugin_root" --argjson e "${1:-true}" \
    '{type: "plugin_list", plugins: [{plugin_id: "issue-workflow.profiles", name: "issue-workflow profiles", version: "0.1.0", enabled: $e, plugin_root: $r}]}' | tr -d '\r')\n"
  scenario 'plugin config-dir issue-workflow.profiles' 0 "$profiles_dir\n"
}
write_profiles '[profile issue-implementer]' 'kind      = codex' 'model     = gpt-6-astra' 'mode      = background' \
  'args      = -m ${model} --profile background' 'gates     = hooks' 'exhausted = usage limit|quota' \
  'fallback  = implementer-fallback' \
  '' '[profile implementer-fallback]' 'kind  = claude' 'model = sonnet' 'args  = --model ${model}' \
  '' '[dialog codex]' 'approve = y enter' 'reject  = n enter' 'cancel  = esc' \
  'safe = Press Enter to continue' 'continue = enter'

# `plugin config-dir <id>` answers plain text (herdr 0.9.1): the boundary wraps it like `agent read`,
# and installed/enabled is never derived from it.
reset_fake
scenario 'plugin config-dir issue-workflow.profiles' 0 "  $profiles_dir  \n"
run_bin call plugin config-dir issue-workflow.profiles
[[ $rc -eq 0 ]] || { echo "plugin config-dir must succeed on plain text: $err" >&2; exit 1; }
# The path is compared in the shell, not with `jq --arg`: Git Bash rewrites a POSIX path in an
# argument of a native jq into its Windows form, which would make the comparison lie.
[[ "$(printf '%s' "$out" | jq -r '.type + "|" + .plugin_id')" == 'plugin_config_dir|issue-workflow.profiles' ]] \
  && [[ "$(printf '%s' "$out" | jq -r '.path')" == "$profiles_dir" ]] \
  || { echo "plugin config-dir must be wrapped with a trimmed path: $out" >&2; exit 1; }
[[ "$(last_call)" == '["plugin","config-dir","issue-workflow.profiles"]' ]] || { echo "config-dir argv wrong: $(last_call)" >&2; exit 1; }

# The happy path: the boundary's answer is byte-identical to the resolver's own, and the resolver saw
# exactly the configuration directory Herdr named (never a repository path).
reset_fake
scenario_profiles
run_bin profile resolve issue-implementer
[[ $rc -eq 0 ]] || { echo "profile resolve must succeed: $err" >&2; exit 1; }
direct="$(HERDR_PLUGIN_CONFIG_DIR="$profiles_dir" bash "$profiles_plugin_root/bin/profiles.sh" resolve issue-implementer | tr -d '\r')"
[[ "$out" == "$direct" ]] || { echo "the boundary must pass the resolver's answer through unchanged: $out vs $direct" >&2; exit 1; }
printf '%s' "$out" | jq -e '.kind == "codex" and .args == ["-m","gpt-6-astra","--profile","background"] and .gates == "hooks"
  and .fallback == "implementer-fallback" and .exhausted == "usage limit|quota"' >/dev/null \
  || { echo "resolve must carry kind, expanded args, gates, fallback and the exhaustion pattern: $out" >&2; exit 1; }
[[ "$(jq -r 'join(" ")' "$fake_dir/calls.jsonl" | tr -d '\r' | tr '\n' '|')" == 'plugin list --json|plugin config-dir issue-workflow.profiles|' ]] \
  || { echo "the resolver must be discovered through plugin list and plugin config-dir only: $(jq -r 'join(" ")' "$fake_dir/calls.jsonl" | tr -d '\r' | tr '\n' '|')" >&2; exit 1; }
reset_fake
scenario_profiles
run_bin profile resolve issue-implementer --fallback
[[ $rc -eq 0 && "$(printf '%s' "$out" | jq -r '.profile + "|" + .kind + "|" + .fallbackOf')" == "implementer-fallback|claude|issue-implementer" ]] \
  || { echo "--fallback must resolve the configured fallback profile: $rc $out" >&2; exit 1; }
reset_fake
scenario_profiles
run_bin profile respond codex approve
[[ $rc -eq 0 && "$(printf '%s' "$out" | jq -c '.keys')" == '["y","enter"]' ]] || { echo "respond must return the configured keys: $rc $out" >&2; exit 1; }
reset_fake
scenario_profiles
run_bin profile respond codex continue
[[ $rc -eq 0 ]] || { echo "continue must pass through: $rc $err" >&2; exit 1; }
direct="$(HERDR_PLUGIN_CONFIG_DIR="$profiles_dir" bash "$profiles_plugin_root/bin/profiles.sh" respond codex continue | tr -d '\r')"
[[ "$out" == "$direct" ]] && printf '%s' "$out" | jq -e '.kind == "codex" and .decision == "continue" and .keys == ["enter"] and .safe == "Press Enter to continue"' >/dev/null \
  || { echo "continue reply must carry configured keys and safe ERE unchanged: $out" >&2; exit 1; }
reset_fake
scenario_profiles
run_bin profile capabilities
[[ $rc -eq 0 && "$(printf '%s' "$out" | jq -r '.plugin')" == "issue-workflow.profiles" && "$(printf '%s' "$out" | jq -r '.protocol')" == "1" ]] \
  || { echo "capabilities must describe the resolver: $rc $out" >&2; exit 1; }
# A stub resolver proves that HERDR_PLUGIN_CONFIG_DIR is exactly the config-dir reply and that the
# plugin root comes from Herdr, not from this repository.
stub_root="$tmp/stub-plugin"
mkdir -p "$stub_root/bin"
cat >"$stub_root/bin/profiles.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$HERDR_PLUGIN_CONFIG_DIR" >"$STUB_SEEN"
jq -cn --arg root "$HERDR_PLUGIN_ROOT" --arg id "$HERDR_PLUGIN_ID" '{kind: "claude", args: [], root: $root, id: $id}'
STUB
chmod +x "$stub_root/bin/profiles.sh"
reset_fake
scenario 'plugin list --json' 0 "$(jq -cn --arg r "$stub_root" '{type: "plugin_list", plugins: [{plugin_id: "issue-workflow.profiles", enabled: true, plugin_root: $r}]}' | tr -d '\r')\n"
scenario 'plugin config-dir issue-workflow.profiles' 0 "$profiles_dir\n"
run_env STUB_SEEN="$tmp/stub-seen" PATH="$tmp/bin:$base_path" HERDR_FAKE_DIR="$fake_dir" -- profile resolve issue-implementer
[[ $rc -eq 0 ]] || { echo "the boundary must run the plugin root Herdr named: $err" >&2; exit 1; }
[[ "$(cat "$tmp/stub-seen")" == "$profiles_dir" ]] || { echo "HERDR_PLUGIN_CONFIG_DIR must be the config-dir reply, got $(cat "$tmp/stub-seen")" >&2; exit 1; }
[[ "$(printf '%s' "$out" | jq -r '.root')" == *stub-plugin && "$(printf '%s' "$out" | jq -r '.id')" == "issue-workflow.profiles" ]] \
  || { echo "the resolver must see HERDR_PLUGIN_ROOT and HERDR_PLUGIN_ID: $out" >&2; exit 1; }
# A shape the boundary cannot accept is 65, never a silently wrong runtime.
printf '#!/usr/bin/env bash\nprintf %s "{\\"kind\\":42}"\n' >"$stub_root/bin/profiles.sh"
chmod +x "$stub_root/bin/profiles.sh"
run_env PATH="$tmp/bin:$base_path" HERDR_FAKE_DIR="$fake_dir" -- profile resolve issue-implementer
[[ $rc -eq 65 ]] || { echo "an unusable resolver answer must exit 65, got $rc: $err" >&2; exit 1; }
printf '#!/usr/bin/env bash\nprintf %s "{\\"kind\\":\\"codex\\",\\"decision\\":\\"continue\\",\\"keys\\":[\\"enter\\"]}"\n' >"$stub_root/bin/profiles.sh"
run_env PATH="$tmp/bin:$base_path" HERDR_FAKE_DIR="$fake_dir" -- profile respond codex continue
[[ $rc -eq 65 && "$err" == *"shape this boundary does not accept"* ]] || { echo "continue without safe must exit 65, got $rc: $err" >&2; exit 1; }

# Unknown profile -> 3, invalid configuration -> 4, both with the resolver's own code on stdout.
reset_fake
scenario_profiles
run_bin profile resolve issue-close
[[ $rc -eq 3 && "$(printf '%s' "$out" | jq -r '.error.code')" == "unknown_profile" ]] || { echo "an unknown profile must exit 3 unknown_profile, got $rc: $out" >&2; exit 1; }
reset_fake
scenario_profiles
run_bin profile resolve implementer-fallback --fallback
[[ $rc -eq 3 && "$(printf '%s' "$out" | jq -r '.error.code')" == "no_fallback" ]] || { echo "a profile without a fallback must exit 3 no_fallback, got $rc: $out" >&2; exit 1; }
reset_fake
scenario_profiles
run_bin profile respond gemini approve
[[ $rc -eq 3 && "$(printf '%s' "$out" | jq -r '.error.code')" == "dialog_unsupported" ]] || { echo "an unknown dialog kind must exit 3 dialog_unsupported, got $rc: $out" >&2; exit 1; }
write_profiles '[profile issue-implementer]' 'model = x'
reset_fake
scenario_profiles
run_bin profile resolve issue-implementer
[[ $rc -eq 4 && "$(printf '%s' "$out" | jq -r '.error.code')" == "invalid_profile" ]] || { echo "an invalid profile must exit 4 invalid_profile, got $rc: $out" >&2; exit 1; }
rm -f "$profiles_dir/profiles.ini"
reset_fake
scenario_profiles
run_bin profile resolve issue-implementer
[[ $rc -eq 4 && "$(printf '%s' "$out" | jq -r '.error.code')" == "config_missing" ]] || { echo "a missing profiles.ini must exit 4 config_missing, got $rc: $out" >&2; exit 1; }

# No capability: not installed, disabled, or a plugin root without the resolver — always 64
# profile_capability_missing with the link hint, never a default runtime.
reset_fake
scenario 'plugin list --json' 0 '{"type":"plugin_list","plugins":[]}\n'
run_bin profile resolve issue-implementer
[[ $rc -eq 64 && "$err" == *"profile_capability_missing"* && "$err" == *"herdr plugin link"* && "$err" == *"issue-workflow-profiles"* && -z "$out" ]] \
  || { echo "a missing profile plugin must exit 64 with the link hint, got $rc: $err" >&2; exit 1; }
[[ "$(last_call)" == '["plugin","list","--json"]' ]] || { echo "a missing capability must be decided from plugin list alone: $(last_call)" >&2; exit 1; }
reset_fake
scenario_profiles false
run_bin profile resolve issue-implementer
[[ $rc -eq 64 && "$err" == *"profile_capability_missing"* && "$err" == *"disabled"* ]] || { echo "a disabled profile plugin must exit 64, got $rc: $err" >&2; exit 1; }
reset_fake
scenario 'plugin list --json' 0 "$(jq -cn --arg r "$tmp/no-such-plugin" '{type: "plugin_list", plugins: [{plugin_id: "issue-workflow.profiles", enabled: true, plugin_root: $r}]}' | tr -d '\r')\n"
run_bin profile resolve issue-implementer
[[ $rc -eq 64 && "$err" == *"bin/profiles.sh"* ]] || { echo "a plugin root without bin/profiles.sh must exit 64, got $rc: $err" >&2; exit 1; }
# Usage of the subcommand itself.
for bad_profile in "profile" "profile bogus" "profile resolve" "profile resolve a b" "profile respond claude" "profile respond claude maybe" "profile capabilities x"; do
  reset_fake
  # shellcheck disable=SC2086
  run_bin $bad_profile
  [[ $rc -eq 64 && "$err" == *"usage: herdr.sh"* ]] || { echo "\`$bad_profile\` must exit 64 with usage, got $rc" >&2; exit 1; }
  [[ ! -f "$fake_dir/calls.jsonl" ]] || { echo "\`$bad_profile\` must not call herdr" >&2; exit 1; }
done
# probe reports the capability when it is there, with the config directory Herdr named.
write_profiles '[profile issue-implementer]' 'kind = claude'
reset_fake
scenario '--version' 0 'herdr 9.9.9\n'
scenario 'status --json' 0 '{"server":{"running":true}}\n'
scenario_profiles
run_bin probe
[[ $rc -eq 0 ]] || { echo "probe with a linked profile plugin must succeed: $err" >&2; exit 1; }
printf '%s' "$out" | jq -e '.profiles.installed == true and .profiles.enabled == true and .profiles.protocol == 1
  and (.profiles.root | endswith("herdr-plugins/issue-workflow-profiles")) and (.profiles.config | endswith("/profiles"))' >/dev/null \
  || { echo "probe must report the linked profile capability: $out" >&2; exit 1; }
reset_fake
scenario '--version' 0 'herdr 9.9.9\n'
scenario 'status --json' 0 '{"server":{"running":true}}\n'
scenario_profiles false
run_bin probe
[[ $rc -eq 0 && "$(printf '%s' "$out" | jq -r '.profiles.installed')" == true && "$(printf '%s' "$out" | jq -r '.profiles.enabled')" == false ]] \
  || { echo "probe must report a disabled plugin as installed but not enabled: $out" >&2; exit 1; }

# Boundary discipline: herdr.sh never hard-codes an install path, the skill runs its implementers on
# Herdr (ISSUE-009), and the pre-existing scripts stay jq-free.
if grep -Eq '\.herdr/|packages/standalone|AppData' "$herdr_sh"; then
  echo "herdr.sh must not hard-code a Herdr install path" >&2; exit 1
fi
# The develop-issue corpus: SKILL.md with its triggered references inlined (issue 110).
. "$plugin_root/tests/lib/skill-corpus.sh"
develop_skill_corpus="$(skill_corpus "$plugin_root/skills/develop-issue")"
grep -Fq 'herdr-agent.sh" start <number> <ctx>' <<<"$develop_skill_corpus" || { echo "skills/develop-issue/SKILL.md must start its implementers on Herdr (ISSUE-009)" >&2; exit 1; }
if grep -Eq 'Delegate to `issue-implementer`|Start all `issue-implementer`' <<<"$develop_skill_corpus"; then
  echo "skills/develop-issue/SKILL.md must not run implementers as subagents after the cutover (ISSUE-009)" >&2; exit 1
fi
for f in scripts/config.sh scripts/work-packages.sh scripts/run-quiet.sh scripts/outline.sh scripts/hooks/*.sh; do
  code="$(grep -v '^[[:space:]]*#' "$f")"
  if grep -Eq '(^|[^a-z-])jq($|[^a-z-])' <<<"$code"; then
    echo "$f must stay jq-free; jq is a prerequisite of the Herdr scripts only" >&2; exit 1
  fi
done

echo "herdr boundary checks passed"
