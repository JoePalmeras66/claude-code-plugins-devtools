#!/usr/bin/env bash
# Unit test of the Herdr plugin `issue-workflow.profiles`, the single resolver
# that turns a logical workflow role into a runtime (agent kind, model, mode,
# native start arguments) and a semantic dialog decision into agent keys:
# herdr-plugins/issue-workflow-profiles/bin/profiles.sh.
#
# It pins the contract the Claude Code plugin depends on: the shape and exit
# code of every command, the quote-aware `args` splitting with `${model}`
# expansion and without any shell evaluation, the fallback/exhausted/busy keys, and
# every error code as {"error":{"code","message"}} on stderr with an empty
# stdout. No Herdr binary, no server and no linked plugin are involved: the
# resolver is run directly with HERDR_PLUGIN_CONFIG_DIR pointing at a temporary
# configuration directory this test writes. jq is required (the resolver's own
# prerequisite); its Windows build writes CRLF, so every command is also checked
# to be free of CR. Run from anywhere:
#   bash plugins/issue-workflow/tests/test-profiles.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
cd "$plugin_root"
repo_root="$(cd "$plugin_root/../.." && pwd)"
profiles_sh="$repo_root/herdr-plugins/issue-workflow-profiles/bin/profiles.sh"

jq --version >/dev/null 2>&1 || { echo "jq is required to run this test" >&2; exit 1; }
[[ -f "$profiles_sh" ]] || { echo "herdr-plugins/issue-workflow-profiles/bin/profiles.sh must exist" >&2; exit 1; }
bash -n "$profiles_sh"

# The owner's `args` are split, never evaluated: no `eval` outside the comments.
code="$(grep -v '^[[:space:]]*#' "$profiles_sh")"
eval_hits="$(grep -c -w eval <<<"$code" || true)"
[[ "$eval_hits" -eq 0 ]] || { echo "profiles.sh must never use eval on an owner-supplied value" >&2; exit 1; }

tmp="$(fixture_tmpdir claude-profiles-test)"
trap 'rm -rf "$tmp" || true' EXIT
# The setup corpus: SKILL.md with its triggered references inlined (issue 110).
. "$plugin_root/tests/lib/skill-corpus.sh"
skill_corpus "$plugin_root/skills/setup" >"$tmp/setup-SKILL.md"
config_dir="$tmp/config"
mkdir -p "$config_dir"
config="$config_dir/profiles.ini"
export HERDR_PLUGIN_CONFIG_DIR="$config_dir"
# The resolver names "$HERDR_PLUGIN_CONFIG_DIR/profiles.ini" in its output, and
# it builds that string with jq. jq is a native Windows program under Git Bash,
# so MSYS rewrites an absolute POSIX path handed to it as a `--arg`; the same
# round trip gives the string the resolver really prints (a no-op elsewhere).
expected_config="$(jq -rn --arg config "$config" '$config' | tr -d '\r')"

# write_config: the heredoc on stdin becomes the whole profiles.ini.
write_config() { cat >"$config"; }

# write_good_config: the example configuration of the plugin README.
write_good_config() {
  write_config <<'INI'
[profile issue-implementer]
kind           = claude
delegate_agent = codex:codex-rescue
delegate_mode  = background
delegate_args  = --fresh --model gpt-6-astra --effort high
commit         = orchestrator
fallback       = implementer-claude

[profile implementation-fixer]
kind           = claude
delegate_agent = codex:codex-rescue
delegate_mode  = background
delegate_args  = --fresh --model gpt-6-astra --effort medium

[profile implementer-claude]
kind   = claude
commit = self

[profile issue-selector]
kind = claude

[dialog codex]
approve = y enter
reject  = n enter
cancel  = esc

[dialog claude]
approve = enter
reject  = esc
cancel  = esc
INI
}

# run_profiles <args...>: stdout in $out, stderr in $err, status in $rc.
run_profiles() {
  set +e
  bash "$profiles_sh" "$@" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out="$(cat "$tmp/out")"
  err="$(cat "$tmp/err")"
}

# no_cr <file> <what>: nothing this resolver prints may carry a CR. The bytes
# are counted through `od -c`, because the text-mode grep of Git Bash strips a
# CR from the line ending before it can ever match one.
no_cr() {
  local count
  count="$(od -c <"$1" | grep -c '\\r' || true)"
  [[ "$count" -eq 0 ]] || { echo "$2 must not contain CR" >&2; exit 1; }
}

# assert_ok <what>: exit 0, empty stderr, exactly one CR-free JSON object on stdout.
assert_ok() {
  local what="$1" lines
  [[ $rc -eq 0 ]] || { echo "$what must exit 0, got $rc: $err" >&2; exit 1; }
  [[ -z "$err" ]] || { echo "$what must not print to stderr: $err" >&2; exit 1; }
  lines="$(wc -l <"$tmp/out")"
  [[ "$lines" -eq 1 ]] || { echo "$what must print exactly one line, got $lines" >&2; exit 1; }
  no_cr "$tmp/out" "$what"
  jq -e 'type == "object"' <<<"$out" >/dev/null || { echo "$what must print one JSON object, got: $out" >&2; exit 1; }
}

# assert_error <what> <exit> <code>: the error shape on stderr, stdout empty.
assert_error() {
  local what="$1" want_rc="$2" want_code="$3" lines got
  [[ $rc -eq "$want_rc" ]] || { echo "$what must exit $want_rc, got $rc ($err)" >&2; exit 1; }
  [[ ! -s "$tmp/out" ]] || { echo "$what must leave stdout empty, got: $out" >&2; exit 1; }
  lines="$(wc -l <"$tmp/err")"
  [[ "$lines" -eq 1 ]] || { echo "$what must print exactly one error line, got $lines: $err" >&2; exit 1; }
  no_cr "$tmp/err" "$what error"
  jq -e '(type == "object") and (.error | type == "object") and (.error | has("code")) and ((.error.message // "") | length > 0)' <<<"$err" >/dev/null \
    || { echo "$what must print an {\"error\":{\"code\",\"message\"}} line, got: $err" >&2; exit 1; }
  got="$(jq -r '.error.code' <<<"$err")"
  [[ "$got" == "$want_code" ]] || { echo "$what must report code $want_code, got $got" >&2; exit 1; }
}

# assert_usage <what>: a usage error is exit 64, a diagnostic on stderr, no stdout.
assert_usage() {
  local what="$1"
  [[ $rc -eq 64 ]] || { echo "$what must exit 64, got $rc ($err)" >&2; exit 1; }
  [[ ! -s "$tmp/out" ]] || { echo "$what must leave stdout empty, got: $out" >&2; exit 1; }
  [[ -n "$err" ]] || { echo "$what must print a diagnostic on stderr" >&2; exit 1; }
}

# --- capabilities ----------------------------------------------------------
# The capability answer is the plugin's handshake: it must work before anything
# is configured, so Herdr can list the plugin and the workflow refuse early.
[[ ! -f "$config" ]] || { echo "the test must start without a profiles.ini" >&2; exit 1; }
run_profiles capabilities
assert_ok "capabilities without a profiles.ini"
jq -e --arg config "$expected_config" \
  '. == {plugin: "issue-workflow.profiles", protocol: 1, resolve: true, respond: true, config: $config}' <<<"$out" >/dev/null \
  || { echo "capabilities shape wrong, got: $out" >&2; exit 1; }
[[ "$(jq -c 'keys_unsorted' <<<"$out")" == '["plugin","protocol","resolve","respond","config"]' ]] \
  || { echo "capabilities must print plugin/protocol/resolve/respond/config in that order: $out" >&2; exit 1; }
run_profiles capabilities extra
assert_usage "capabilities with an argument"

# Every other command needs the configuration: a missing file is never a default.
run_profiles resolve issue-implementer
assert_error "resolve without a profiles.ini" 4 config_missing
run_profiles doctor
[[ $rc -eq 4 ]] || { echo "doctor without a profiles.ini must exit 4, got $rc" >&2; exit 1; }
[[ "$(jq -r '.errors[0].code' <<<"$out")" == "config_missing" ]] || { echo "doctor must report config_missing, got: $out" >&2; exit 1; }

# --- resolve: the README example -------------------------------------------
write_good_config
run_profiles resolve issue-implementer
assert_ok "resolve issue-implementer"
jq -e '. == {profile: "issue-implementer", kind: "claude", model: null, mode: null, args: [],
             gates: null, commit: "orchestrator",
             delegate: {agent: "codex:codex-rescue", mode: "background",
                        args: ["--fresh", "--model", "gpt-6-astra", "--effort", "high"]},
             fallback: "implementer-claude", exhausted: null, busy: null, prompt: "inline", fallbackOf: null}' <<<"$out" >/dev/null \
  || { echo "resolve issue-implementer must match the README example, got: $out" >&2; exit 1; }
[[ "$(jq -c '.delegate.args' <<<"$out")" == '["--fresh","--model","gpt-6-astra","--effort","high"]' ]] \
  || { echo "the implementer delegate_args must be split literally, got: $out" >&2; exit 1; }

run_profiles resolve implementation-fixer
assert_ok "resolve implementation-fixer"
jq -e '. == {profile: "implementation-fixer", kind: "claude", model: null, mode: null, args: [],
             gates: null, commit: "self",
             delegate: {agent: "codex:codex-rescue", mode: "background",
                        args: ["--fresh", "--model", "gpt-6-astra", "--effort", "medium"]},
             fallback: null, exhausted: null, busy: null, prompt: "inline", fallbackOf: null}' <<<"$out" >/dev/null \
  || { echo "resolve implementation-fixer must match the README example, got: $out" >&2; exit 1; }
[[ "$(jq -c '.delegate.args' <<<"$out")" == '["--fresh","--model","gpt-6-astra","--effort","medium"]' ]] \
  || { echo "the fixer delegate_args must be split literally, got: $out" >&2; exit 1; }
[[ "$(jq -r '.gates' <<<"$out")" == "null" ]] || { echo "a profile without gates must report null: $out" >&2; exit 1; }

run_profiles resolve implementer-claude
assert_ok "resolve implementer-claude"
jq -e '. == {profile: "implementer-claude", kind: "claude", model: null, mode: null, args: [],
             gates: null, commit: "self", delegate: null, fallback: null, exhausted: null, busy: null, prompt: "inline", fallbackOf: null}' <<<"$out" >/dev/null \
  || { echo "resolve implementer-claude must match the README example, got: $out" >&2; exit 1; }

# A profile without model/mode/args reports null and an empty argument list.
run_profiles resolve issue-selector
assert_ok "resolve issue-selector"
jq -e '. == {profile: "issue-selector", kind: "claude", model: null, mode: null, args: [],
             gates: null, commit: "self", delegate: null, fallback: null, exhausted: null, busy: null, prompt: "inline", fallbackOf: null}' <<<"$out" >/dev/null \
  || { echo "a bare profile must report nulls and an empty args array, got: $out" >&2; exit 1; }

# --- fallback and exhausted ------------------------------------------------
# Both are returned by the plain resolve, so the workflow can watch the pane for
# the exhaustion pattern and knows there is somewhere to go.
run_profiles resolve issue-implementer --fallback
assert_ok "resolve issue-implementer --fallback"
jq -e '. == {profile: "implementer-claude", kind: "claude", model: null, mode: null,
             args: [], gates: null, commit: "self", delegate: null, fallback: null, exhausted: null,
             busy: null, prompt: "inline", fallbackOf: "issue-implementer"}' <<<"$out" >/dev/null \
  || { echo "--fallback must return the fallback profile itself, got: $out" >&2; exit 1; }
# A profile without a fallback deliberately says so; it never invents one.
run_profiles resolve implementation-fixer --fallback
assert_error "resolve implementation-fixer --fallback" 3 no_fallback
run_profiles resolve issue-selector --fallback
assert_error "resolve issue-selector --fallback" 3 no_fallback

# --- busy -------------------------------------------------------------------
# The pane text that means "the turn ended but a background shell/task of the
# agent still runs" passes through verbatim, right after exhausted.
write_config <<'INI'
[profile issue-implementer]
kind = claude
busy = · [0-9]+ shells? ·|[0-9]+ shells? still running
INI
run_profiles resolve issue-implementer
assert_ok "resolve of a profile with busy"
jq -e '. == {profile: "issue-implementer", kind: "claude", model: null, mode: null, args: [],
             gates: null, commit: "self", delegate: null, fallback: null, exhausted: null,
             busy: "· [0-9]+ shells? ·|[0-9]+ shells? still running", prompt: "inline", fallbackOf: null}' <<<"$out" >/dev/null   || { echo "resolve of a profile with busy is wrong, got: $out" >&2; exit 1; }
[[ "$(jq -c 'keys_unsorted' <<<"$out")" == '["profile","kind","model","mode","args","gates","commit","delegate","fallback","exhausted","busy","prompt","fallbackOf"]' ]]   || { echo "busy must follow exhausted in the key order, got: $out" >&2; exit 1; }
write_good_config

# --- prompt -----------------------------------------------------------------
# `prompt = file` asks the workflow to send one line naming the prompt file;
# the default is inline, any other value is refused.
write_config <<'INI'
[profile issue-implementer]
kind = codex
prompt = file
INI
run_profiles resolve issue-implementer
assert_ok "resolve of a profile with prompt = file"
[[ "$(jq -r '.prompt' <<<"$out")" == file ]] || { echo "prompt = file must resolve to file, got: $out" >&2; exit 1; }
write_config <<'INI'
[profile issue-implementer]
kind = codex
prompt = paste
INI
run_profiles resolve issue-implementer
assert_error "resolve of a profile with an unknown prompt value" 4 invalid_profile
write_good_config

# Keep every suggested busy ERE aligned with the resolver fixture and the pane
# forms it is meant to recognize. Mirror profiles.sh's whitespace comment rule.
trim_doc_busy() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

strip_doc_busy_comment() {
  local s="$1"
  s="${s%%[[:space:]]#*}"
  s="${s%%[[:space:]];*}"
  printf '%s' "$s"
}

check_documented_busy() {
  local what="$1" minimum="$2" file="$3" form="$4" line value rc count=0
  local placeholder_re='^<[^>]*>$'
  local -a lines=()
  if [[ "$form" == ini ]]; then
    mapfile -t lines < <(LC_ALL=C.UTF-8 grep -E '^busy[[:space:]]*=' "$file" || true)
  else
    mapfile -t lines < <(LC_ALL=C.UTF-8 grep -oE 'busy[[:space:]]*=[[:space:]]*[^`]*' "$file" || true)
  fi
  for line in "${lines[@]}"; do
    value="$(trim_doc_busy "${line#*=}")"
    value="$(trim_doc_busy "$(strip_doc_busy_comment "$value")")"
    [[ "$value" =~ $placeholder_re ]] && continue
    ((count+=1))
    [[ "$value" == '· [0-9]+ shells? ·|[0-9]+ shells? still running' ]] \
      || { echo "$what has an unexpected busy value: $value" >&2; exit 1; }
    if LC_ALL=C.UTF-8 grep -Eq -- "$value" <<<''; then rc=0; else rc=$?; fi
    [[ $rc -ne 2 ]] || { echo "$what has an invalid busy ERE: $value" >&2; exit 1; }
    if LC_ALL=C.UTF-8 grep -Eq -- "$value" <<< '  Ran 1 shell command'; then
      echo "$what busy value matched shell transcript prose: $value" >&2; exit 1
    fi
    LC_ALL=C.UTF-8 grep -Eq -- "$value" <<< '1 shell still running' \
      || { echo "$what busy value missed the running status: $value" >&2; exit 1; }
    LC_ALL=C.UTF-8 grep -Eq -- "$value" <<< '· 1 shell ·' \
      || { echo "$what busy value missed the shell status: $value" >&2; exit 1; }
  done
  [[ $count -ge $minimum ]] || { echo "$what must document at least $minimum busy value(s)" >&2; exit 1; }
}

check_documented_busy 'profile README' 6 "$repo_root/herdr-plugins/issue-workflow-profiles/README.md" ini
check_documented_busy 'workflow README' 1 "$plugin_root/README.md" suggestion
check_documented_busy 'setup skill' 1 "$tmp/setup-SKILL.md" suggestion

# README guidance must keep exhaustion on the active profile; resolver behavior below is unchanged.
profiles_readme="$repo_root/herdr-plugins/issue-workflow-profiles/README.md"
for pin in 'pauses that context and resumes the same role and profile' 'does not choose `fallback` for exhaustion' 'recovery after a stall or blocked delegate'; do
  grep -Fq -- "$pin" "$profiles_readme" || { echo "profile README must state: $pin" >&2; exit 1; }
done
for obsolete in provider_exhausted CLAUDE_ISSUE_CIRCUIT_OPEN_MINUTES; do
  if grep -Fq -- "$obsolete" "$profiles_readme"; then
    echo "profile README must not contain $obsolete" >&2; exit 1
  fi
done

# --- the documented kind = codex alternative ---------------------------------
# Not the recommendation, but still a valid configuration: ${model} is expanded
# in args, a trailing comment is stripped, exhausted and fallback pass through.
write_config <<'INI'
[profile issue-implementer]
kind      = codex
model     = gpt-6-astra
mode      = background
args      = -m ${model} --profile background
gates     = hooks        # owner installed adapters/codex/hooks.json and trusted it
exhausted = usage limit|quota|rate limit|no available tokens
fallback  = implementer-sonnet

[profile implementer-sonnet]
kind  = claude
model = sonnet
args  = --model ${model}
INI
run_profiles resolve issue-implementer
assert_ok "resolve of the kind = codex alternative"
jq -e '. == {profile: "issue-implementer", kind: "codex", model: "gpt-6-astra", mode: "background",
             args: ["-m", "gpt-6-astra", "--profile", "background"], gates: "hooks", commit: "self", delegate: null,
             fallback: "implementer-sonnet",
             exhausted: "usage limit|quota|rate limit|no available tokens", busy: null, prompt: "inline", fallbackOf: null}' <<<"$out" >/dev/null \
  || { echo "resolve of the kind = codex alternative is wrong, got: $out" >&2; exit 1; }
[[ "$(jq -c '.args' <<<"$out")" == '["-m","gpt-6-astra","--profile","background"]' ]] \
  || { echo "the args must be split with \${model} expanded, got: $out" >&2; exit 1; }
[[ "$(jq -r '.gates' <<<"$out")" == "hooks" ]] || { echo "gates must survive the trailing comment: $out" >&2; exit 1; }
run_profiles resolve issue-implementer --fallback
assert_ok "resolve --fallback of the kind = codex alternative"
[[ "$(jq -r '.profile + "|" + .kind + "|" + .model + "|" + .fallbackOf' <<<"$out")" == "implementer-sonnet|claude|sonnet|issue-implementer" ]] \
  || { echo "--fallback must carry the asked role in fallbackOf, got: $out" >&2; exit 1; }
[[ "$(jq -c '.args' <<<"$out")" == '["--model","sonnet"]' ]] || { echo "the fallback args must expand its own \${model}: $out" >&2; exit 1; }
write_good_config

# An unknown role is a deterministic "not configured", with nothing on stdout.
run_profiles resolve nobody-configured-this
assert_error "resolve of an unknown role" 3 unknown_profile

# --- fallback graphs that cannot be trusted --------------------------------
write_config <<'INI'
[profile alpha]
kind     = codex
fallback = beta

[profile beta]
kind     = codex
fallback = alpha
INI
run_profiles resolve alpha
assert_error "a fallback cycle" 4 invalid_profile

write_config <<'INI'
[profile alpha]
kind     = codex
fallback = alpha
INI
run_profiles resolve alpha
assert_error "a self-referencing fallback" 4 invalid_profile

write_config <<'INI'
[profile alpha]
kind     = codex
fallback = nowhere
INI
run_profiles resolve alpha
assert_error "a fallback naming no profile" 4 invalid_profile

write_config <<'INI'
[profile alpha]
kind     = codex
fallback = beta

[profile beta]
kind     = codex
fallback = gamma

[profile gamma]
kind = codex
INI
run_profiles resolve alpha
assert_error "a fallback chain deeper than one level" 4 invalid_profile

# --- commit: who commits the agent's work -----------------------------------
# Optional; absent means "self" (never null), "orchestrator" is passed through.
write_config <<'INI'
[profile issue-implementer]
kind     = codex
commit   = orchestrator   # the orchestrator commits after the agent reports
fallback = implementer-sonnet

[profile implementer-sonnet]
kind   = claude
commit = self
INI
run_profiles resolve issue-implementer
assert_ok "resolve with commit = orchestrator"
[[ "$(jq -r '.commit' <<<"$out")" == "orchestrator" ]] || { echo "commit = orchestrator must be reported: $out" >&2; exit 1; }
run_profiles resolve issue-implementer --fallback
assert_ok "resolve --fallback with commit = self"
[[ "$(jq -r '.commit' <<<"$out")" == "self" ]] || { echo "the fallback profile must report its own commit: $out" >&2; exit 1; }
run_profiles doctor
assert_ok "doctor with valid commit values"
[[ "$(jq -c '.errors' <<<"$out")" == '[]' ]] || { echo "doctor must accept commit = self|orchestrator: $out" >&2; exit 1; }
write_good_config

# --- delegate: a Claude-Code subagent the outer claude role hands editing to --
# Optional; absent is null. delegate_args are split like args but never
# evaluated and never given ${model}: $HOME, $(...), backticks stay literal, and
# a $(touch ...) in them must not create anything.
write_config <<'INI'
[profile issue-implementer]
kind     = codex
fallback = implementer-sonnet

[profile implementer-sonnet]
kind           = claude
model          = sonnet
args           = --model ${model}
delegate_agent = codex:codex-rescue
delegate_mode  = background
delegate_args  = --fresh --x "a b" 'c d' $HOME $(id) `id` ${model} $(touch iw-delegate-marker)

[profile implementation-fixer]
kind           = claude
delegate_agent = fixer-helper   # the subagent that edits
delegate_mode  = foreground
INI
rm -f "$plugin_root/iw-delegate-marker" "$tmp/iw-delegate-marker"
run_profiles resolve issue-implementer
assert_ok "resolve of a profile without delegate keys"
[[ "$(jq -c '.delegate' <<<"$out")" == 'null' ]] || { echo "a profile without delegate_agent must report delegate null: $out" >&2; exit 1; }
run_profiles resolve issue-implementer --fallback
assert_ok "resolve --fallback of a delegating profile"
want_delegate_args="$(jq -cn '$ARGS.positional' --args -- '--fresh' '--x' 'a b' 'c d' '$HOME' '$(id)' '`id`' '${model}' '$(touch' 'iw-delegate-marker)' | tr -d '\r')"
jq -e --argjson want "$want_delegate_args" \
  '. == {profile: "implementer-sonnet", kind: "claude", model: "sonnet", mode: null, args: ["--model", "sonnet"],
         gates: null, commit: "self", delegate: {agent: "codex:codex-rescue", mode: "background", args: $want},
         fallback: null, exhausted: null, busy: null, prompt: "inline", fallbackOf: "issue-implementer"}' <<<"$out" >/dev/null \
  || { echo "the fallback profile must carry its own literal delegate, got: $out (want args $want_delegate_args)" >&2; exit 1; }
[[ "$(jq -c 'keys_unsorted' <<<"$out")" == '["profile","kind","model","mode","args","gates","commit","delegate","fallback","exhausted","busy","prompt","fallbackOf"]' ]] \
  || { echo "delegate must follow commit in the resolve answer: $out" >&2; exit 1; }
[[ ! -e "$plugin_root/iw-delegate-marker" && ! -e "$tmp/iw-delegate-marker" ]] \
  || { echo "delegate_args must never be evaluated: \$(touch ...) created a file" >&2; exit 1; }
home_value_d="${HOME:-}"
if [[ ${#home_value_d} -gt 4 ]]; then
  [[ "$out" != *"$home_value_d"* ]] || { echo "\$HOME must never be expanded in delegate_args, got: $out" >&2; exit 1; }
fi
run_profiles resolve implementation-fixer
assert_ok "resolve of a foreground delegate without args"
jq -e '.delegate == {agent: "fixer-helper", mode: "foreground", args: []}' <<<"$out" >/dev/null \
  || { echo "a delegate without delegate_args must report args [], got: $out" >&2; exit 1; }
run_profiles doctor
assert_ok "doctor with valid delegate keys"
[[ "$(jq -c '.errors' <<<"$out")" == '[]' ]] || { echo "doctor must accept the delegate keys: $out" >&2; exit 1; }

# assert_delegate_invalid <what>: the config on stdin is invalid_profile (exit 4).
assert_delegate_invalid() {
  write_config
  run_profiles resolve issue-implementer
  assert_error "$1" 4 invalid_profile
}
assert_delegate_invalid "delegate_mode without delegate_agent" <<'INI'
[profile issue-implementer]
kind          = claude
delegate_mode = background
INI
assert_delegate_invalid "delegate_args without delegate_agent" <<'INI'
[profile issue-implementer]
kind          = claude
delegate_args = --x
INI
assert_delegate_invalid "an unknown delegate_mode" <<'INI'
[profile issue-implementer]
kind           = claude
delegate_agent = helper
delegate_mode  = sometimes
INI
[[ "$err" == *"delegate_mode 'sometimes'"* ]] || { echo "the diagnostic must name the bad delegate_mode: $err" >&2; exit 1; }
assert_delegate_invalid "delegate_agent without delegate_mode" <<'INI'
[profile issue-implementer]
kind           = claude
delegate_agent = helper
INI
assert_delegate_invalid "delegate_agent on a codex profile" <<'INI'
[profile issue-implementer]
kind           = codex
delegate_agent = helper
delegate_mode  = background
INI
[[ "$err" == *"kind 'claude'"* ]] || { echo "the diagnostic must say a delegate needs kind claude: $err" >&2; exit 1; }
assert_delegate_invalid "delegate_agent with whitespace" <<'INI'
[profile issue-implementer]
kind           = claude
delegate_agent = two words
delegate_mode  = background
INI
assert_delegate_invalid "delegate_args with an unbalanced quote" <<'INI'
[profile issue-implementer]
kind           = claude
delegate_agent = helper
delegate_mode  = background
delegate_args  = --x "a b
INI

# --- delegate_agent = codex:codex-rescue: always a fresh task ---------------
# Parallel packages must never share an implicit "latest" rescue thread, and the
# role waits through the subagent tool's background execution itself: --fresh is
# required, --resume/--resume-last/--background/--wait are refused (exact
# elements, and their --flag=value form).
assert_delegate_invalid "a codex-rescue delegate without --fresh" <<'INI'
[profile issue-implementer]
kind           = claude
delegate_agent = codex:codex-rescue
delegate_mode  = background
delegate_args  = --model gpt-6-astra --effort high
INI
[[ "$err" == *"--fresh"* ]] || { echo "the diagnostic must ask for --fresh: $err" >&2; exit 1; }
assert_delegate_invalid "a codex-rescue delegate without any delegate_args" <<'INI'
[profile issue-implementer]
kind           = claude
delegate_agent = codex:codex-rescue
delegate_mode  = background
INI
for forbidden in --resume --resume-last --background --wait --resume=last; do
  assert_delegate_invalid "a codex-rescue delegate with $forbidden" <<INI
[profile issue-implementer]
kind           = claude
delegate_agent = codex:codex-rescue
delegate_mode  = background
delegate_args  = --fresh $forbidden --model gpt-6-astra --effort high
INI
  [[ "$err" == *"'$forbidden'"* ]] || { echo "the diagnostic must name $forbidden: $err" >&2; exit 1; }
done
# Only an exact element counts: a quoted word that merely mentions a flag is fine.
write_config <<'INI'
[profile issue-implementer]
kind           = claude
delegate_agent = codex:codex-rescue
delegate_mode  = foreground
delegate_args  = --fresh --model gpt-6-astra --effort medium --note "no --resume here"
INI
run_profiles resolve issue-implementer
assert_ok "a codex-rescue delegate with --fresh and a quoted mention of --resume"
# Other delegate agents are not bound by the codex-rescue rule.
write_config <<'INI'
[profile issue-implementer]
kind           = claude
delegate_agent = fixer-helper
delegate_mode  = background
delegate_args  = --resume --background --wait
INI
run_profiles resolve issue-implementer
assert_ok "a non-codex delegate without --fresh"
jq -e '.delegate == {agent: "fixer-helper", mode: "background", args: ["--resume", "--background", "--wait"]}' <<<"$out" >/dev/null \
  || { echo "a non-codex delegate must keep its args untouched, got: $out" >&2; exit 1; }
# A plain claude profile without delegate_* is unchanged.
write_config <<'INI'
[profile issue-implementer]
kind  = claude
model = sonnet
args  = --model ${model} --resume
INI
run_profiles resolve issue-implementer
assert_ok "a plain claude profile without delegate keys"
jq -e '. == {profile: "issue-implementer", kind: "claude", model: "sonnet", mode: null, args: ["--model", "sonnet", "--resume"],
             gates: null, commit: "self", delegate: null, fallback: null, exhausted: null, busy: null, prompt: "inline", fallbackOf: null}' <<<"$out" >/dev/null \
  || { echo "a plain claude profile must resolve as before, got: $out" >&2; exit 1; }
write_good_config

# --- configurations that cannot be trusted ---------------------------------
write_config <<'INI'
[profile issue-implementer]
model = gpt-6-astra
INI
run_profiles resolve issue-implementer
assert_error "a profile without kind" 4 invalid_profile

write_config <<'INI'
[profile issue-implementer]
kind   = codex
modell = gpt-6-astra
INI
run_profiles resolve issue-implementer
assert_error "an unknown profile key" 4 invalid_profile

write_config <<'INI'
[profile issue-implementer]
kind = codex
env  = OPENAI_API_KEY=secret
INI
run_profiles resolve issue-implementer
assert_error "an env key" 4 env_unsupported

write_config <<'INI'
[bogus x]
INI
run_profiles resolve issue-implementer
assert_error "an unknown section" 4 invalid_profile

write_config <<'INI'
[profile Bad]
INI
run_profiles resolve issue-implementer
assert_error "a section name that is no role id" 4 invalid_profile

write_config <<'INI'
[profile issue-implementer]
kind      = codex
exhausted = [unclosed
INI
run_profiles resolve issue-implementer
assert_error "an exhausted pattern that is no ERE" 4 invalid_profile

write_config <<'INI'
[profile issue-implementer]
kind = claude
busy = [unclosed
INI
run_profiles resolve issue-implementer
assert_error "a busy pattern that is no ERE" 4 invalid_profile
[[ "$(jq -r '.error.message' <<<"$err")" == *"busy '[unclosed'"* ]]   || { echo "the invalid busy pattern error must name busy, got: $err" >&2; exit 1; }

write_config <<'INI'
[profile issue-implementer]
kind = codex
args = -m "gpt-6-astra
INI
run_profiles resolve issue-implementer
assert_error "args with an unbalanced quote" 4 invalid_profile

write_config <<'INI'
[profile issue-implementer]
kind   = codex
commit = sometimes
INI
run_profiles resolve issue-implementer
assert_error "an unknown commit value" 4 invalid_profile
[[ "$err" == *"commit 'sometimes'"* ]] || { echo "the diagnostic must name the bad commit value: $err" >&2; exit 1; }
run_profiles doctor
[[ $rc -eq 4 ]] || { echo "doctor on an unknown commit value must exit 4, got $rc" >&2; exit 1; }
jq -e '[.errors[] | select(.code == "invalid_profile" and (.message | contains("commit")))] | length == 1' <<<"$out" >/dev/null   || { echo "doctor must report the unknown commit value: $out" >&2; exit 1; }

rm -f "$config"
run_profiles respond codex approve
assert_error "respond without a profiles.ini" 4 config_missing

# --- args are split, never evaluated ---------------------------------------
# A quoted word stays one argument and the quotes are removed, but nothing
# inside it is expanded: $HOME, the inner quotes and the spaces stay literal.
write_config <<'INI'
[profile quoted]
kind  = codex
model = gpt-6-astra
args  = --say "say $HOME 'x'" --model ${model}
INI
run_profiles resolve quoted
assert_ok "resolve of a profile with quoted args"
want_args="$(jq -cn '$ARGS.positional' --args -- '--say' "say \$HOME 'x'" '--model' 'gpt-6-astra' | tr -d '\r')"
jq -e --argjson want "$want_args" '.args == $want' <<<"$out" >/dev/null \
  || { echo "a quoted arg must stay one literal element, got: $out (want $want_args)" >&2; exit 1; }
[[ "$(jq '.args | length' <<<"$out")" -eq 4 ]] || { echo "these args must split into four words: $out" >&2; exit 1; }
[[ "$out" == *'$HOME'* ]] || { echo "\$HOME must stay literal in the args, got: $out" >&2; exit 1; }
home_value="${HOME:-}"
if [[ ${#home_value} -gt 4 ]]; then
  [[ "$out" != *"$home_value"* ]] || { echo "\$HOME must never be expanded, got: $out" >&2; exit 1; }
fi

# --- respond ---------------------------------------------------------------
write_good_config
run_profiles respond codex approve
assert_ok "respond codex approve"
jq -e '. == {kind: "codex", decision: "approve", keys: ["y", "enter"]}' <<<"$out" >/dev/null \
  || { echo "respond codex approve must map to y enter, got: $out" >&2; exit 1; }
run_profiles respond codex reject
assert_ok "respond codex reject"
[[ "$(jq -c '.keys' <<<"$out")" == '["n","enter"]' ]] || { echo "respond codex reject wrong: $out" >&2; exit 1; }
run_profiles respond claude cancel
assert_ok "respond claude cancel"
[[ "$(jq -c '.keys' <<<"$out")" == '["esc"]' ]] || { echo "respond claude cancel wrong: $out" >&2; exit 1; }
# Continue is unsupported unless that kind has both parts of a safe policy.
run_profiles respond claude continue
assert_error "respond continue without a policy" 3 dialog_unsupported
write_config <<'INI'
[dialog claude]
approve  = enter
reject   = esc
cancel   = esc
safe     = Press Enter to continue\?
continue = Enter space
INI
run_profiles respond claude continue
assert_ok "respond claude continue with a safe policy"
jq -e '. == {kind: "claude", decision: "continue", keys: ["Enter", "space"], safe: "Press Enter to continue\\?"}' <<<"$out" >/dev/null \
  || { echo "respond claude continue must return the keys and escaped safe ERE, got: $out" >&2; exit 1; }
run_profiles respond claude approve
assert_ok "respond claude approve with a safe policy"
jq -e '. == {kind: "claude", decision: "approve", keys: ["enter"]}' <<<"$out" >/dev/null \
  || { echo "approve output must remain unchanged with a safe policy, got: $out" >&2; exit 1; }

write_config <<'INI'
[dialog claude]
safe = Press Enter to continue
INI
run_profiles respond claude continue
assert_error "safe without continue" 4 invalid_profile
write_config <<'INI'
[dialog claude]
continue = Enter
INI
run_profiles respond claude continue
assert_error "continue without safe" 4 invalid_profile
write_config <<'INI'
[dialog claude]
safe     = [unclosed
continue = Enter
INI
run_profiles respond claude continue
assert_error "an invalid safe ERE" 4 invalid_profile
write_config <<'INI'
[dialog claude]
safe     = trust|proceed
continue = Enter
INI
run_profiles respond claude continue
assert_error "safe matching a trust prompt" 4 invalid_profile
write_config <<'INI'
[dialog claude]
safe     = Allow
continue = Enter
INI
run_profiles respond claude continue
assert_error "safe matching an allow prompt" 4 invalid_profile
write_config <<'INI'
[dialog claude]
safe     = .*
continue = Enter
INI
run_profiles respond claude continue
assert_error "safe matching every prompt" 4 invalid_profile
write_good_config
# An agent kind without a [dialog] section must be answered by hand, not guessed.
run_profiles respond gemini approve
assert_error "respond for an unknown agent kind" 3 dialog_unsupported
# Only the configured semantic decisions and safe continue exist; anything else is a usage error.
run_profiles respond codex maybe
assert_usage "respond with a decision that is not approve/reject/cancel"
run_profiles respond codex
assert_usage "respond without a decision"

# --- doctor ----------------------------------------------------------------
run_profiles doctor
assert_ok "doctor on a good configuration"
[[ "$(jq -c '.errors' <<<"$out")" == '[]' ]] || { echo "doctor must report no errors on a good configuration: $out" >&2; exit 1; }
[[ "$(jq -c '.profiles' <<<"$out")" == '["issue-implementer","implementation-fixer","implementer-claude","issue-selector"]' ]] \
  || { echo "doctor must list every [profile] section name: $out" >&2; exit 1; }
[[ "$(jq -c '.dialogs' <<<"$out")" == '["codex","claude"]' ]] || { echo "doctor must list every [dialog] section name: $out" >&2; exit 1; }
[[ "$(jq -r '.config' <<<"$out")" == "$expected_config" ]] || { echo "doctor must name the configuration file: $out" >&2; exit 1; }
run_profiles doctor extra
assert_usage "doctor with an argument"

write_config <<'INI'
[profile issue-implementer]
model = gpt-6-astra

[dialog codex]
approve = y enter
INI
run_profiles doctor
[[ $rc -eq 4 ]] || { echo "doctor on a broken configuration must exit 4, got $rc" >&2; exit 1; }
[[ -z "$err" ]] || { echo "doctor must report through its own stdout report, not stderr: $err" >&2; exit 1; }
[[ "$(wc -l <"$tmp/out")" -eq 1 ]] || { echo "doctor must print exactly one line" >&2; exit 1; }
no_cr "$tmp/out" "doctor on a broken configuration"
jq -e '(.errors | length) > 0 and (.errors[0].code == "invalid_profile") and ((.errors[0].message // "") | length > 0)' <<<"$out" >/dev/null \
  || { echo "doctor must list the problems it found: $out" >&2; exit 1; }
[[ "$(jq -c '.profiles' <<<"$out")" == '["issue-implementer"]' ]] || { echo "doctor must still list the profile sections it saw: $out" >&2; exit 1; }
[[ "$(jq -c '.dialogs' <<<"$out")" == '["codex"]' ]] || { echo "doctor must still list the dialog sections it saw: $out" >&2; exit 1; }

# --- usage errors ----------------------------------------------------------
write_good_config
run_profiles
assert_usage "no arguments"
[[ "$err" == *"usage: profiles.sh"* ]] || { echo "a usage error must print the usage: $err" >&2; exit 1; }
run_profiles frobnicate
assert_usage "an unknown subcommand"
run_profiles resolve
assert_usage "resolve without a role"
run_profiles resolve --fallback
assert_usage "resolve with only a flag"
run_profiles resolve issue-implementer --bogus
assert_usage "resolve with an unknown flag"

# Herdr sets HERDR_PLUGIN_CONFIG_DIR for every plugin command; without it the
# resolver refuses instead of guessing a path.
set +e
env -u HERDR_PLUGIN_CONFIG_DIR bash "$profiles_sh" capabilities >"$tmp/out" 2>"$tmp/err"
rc=$?
set -e
out="$(cat "$tmp/out")"
err="$(cat "$tmp/err")"
assert_usage "an unset HERDR_PLUGIN_CONFIG_DIR"
[[ "$err" == *"HERDR_PLUGIN_CONFIG_DIR"* ]] || { echo "the diagnostic must name HERDR_PLUGIN_CONFIG_DIR: $err" >&2; exit 1; }
set +e
env -u HERDR_PLUGIN_CONFIG_DIR bash "$profiles_sh" resolve issue-implementer >"$tmp/out" 2>"$tmp/err"
rc=$?
set -e
out="$(cat "$tmp/out")"
err="$(cat "$tmp/err")"
assert_usage "resolve without HERDR_PLUGIN_CONFIG_DIR"

echo "profiles resolver checks passed"
