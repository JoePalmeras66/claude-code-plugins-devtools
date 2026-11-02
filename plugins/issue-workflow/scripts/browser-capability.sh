#!/usr/bin/env bash
# Browser capability of the acceptance-verifier (Claude in Chrome), checked
# before a verifier attempt that needs a browser. Stack-neutral: bash, jq and
# the APP_URL of the application under verification, nothing else.
#
#   browser-capability.sh classification <n>
#       yes | no | missing | malformed from the last `BROWSER_REQUIRED:` line
#       of the issue's plan.md (same rules as dev-server.sh); exit 0
#   browser-capability.sh static <n>
#       `no` -> {"browser":"not_required"}, exit 0, nothing else is called.
#       Otherwise the verifier profile (and its fallback) must resolve to kind
#       claude, else BROWSER_RUNTIME_UNSUPPORTED; the native-messaging host of
#       the Claude Code browser extension must be registered, else
#       CHROME_EXTENSION_NOT_INSTALLED. Exit 0 {"browser":"static_ok",...},
#       exit 7 {"browser":"unavailable","reason":"<code>",...}
#   browser-capability.sh probe-prompt <n> --url <APP_URL> [--marker <text>]
#       writes .claude/worktrees/workflow/issue-<n>/herdr/role-browser-probe.prompt.md,
#       the prompt of a probe start of the acceptance-verifier; exit 0 {"prompt":"<path>"}
#   browser-capability.sh result <n> [--main-reachable yes|no|unknown]
#       parses .claude/worktrees/workflow/issue-<n>/browser-probe.md. Exit 0
#       READY, 7 UNAVAILABLE with a browserReasons code, 3 missing, malformed,
#       unproven READY or secret-shaped content (never echoed)
#   browser-capability.sh main-probe <n>
#       diagnosis after a failed pane probe only: runs
#       `claude -p <prompt> --chrome --allowedTools mcp__claude-in-chrome__tabs_context_mcp`
#       outside Herdr (every HERDR_* variable removed) and prints yes | no;
#       exit 0, 3 when there is no failed pane probe to diagnose
#
# Configuration:
#   CLAUDE_ISSUE_CHROME_NATIVE_HOST_MANIFEST  path of the native-host manifest;
#                                             overrides the registry/path lookup
#   CLAUDE_ISSUE_CLAUDE_BIN                   claude binary (default claude)
#   CLAUDE_ISSUE_BROWSER_HERDR_SH             herdr.sh used for profile resolve
#                                             (default: the sibling herdr.sh)
#
# Secret values (messaging tokens, session ids, pipe or socket paths, cookies)
# are never printed or written; only variable names appear in output.
# Exit 64: usage error. The file can be sourced; it then only defines functions.

bc_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
bc_native_host="com.anthropic.claude_code_browser_extension"

bc_usage() {
  echo "usage: browser-capability.sh classification|static|main-probe <n> | probe-prompt <n> --url <APP_URL> [--marker <text>] | result <n> [--main-reachable yes|no|unknown]" >&2
  exit 64
}

# bc_workflow_dir <n>: the issue's runtime directory, relative to the repo root
# the CLI changed into.
bc_workflow_dir() { printf '.claude/worktrees/workflow/issue-%s' "$1"; }

# bc_trim <value>: CR removed, surrounding whitespace trimmed.
bc_trim() {
  local value="${1//$'\r'/}"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

# bc_field <file> <KEY>: trimmed value of the last `KEY:` line, empty if none.
bc_field() {
  local line
  line="$(grep -E "^$2:" "$1" 2>/dev/null | tail -n 1 || true)"
  [[ -n "$line" ]] || return 0
  bc_trim "${line#"$2":}"
}

# bc_classification <n>: yes | no | missing | malformed (dev-server.sh rules).
bc_classification() {
  local plan line value
  plan="$(bc_workflow_dir "$1")/plan.md"
  [[ -r "$plan" ]] || { echo missing; return 0; }
  line="$(grep -E '^BROWSER_REQUIRED:' "$plan" 2>/dev/null | tail -n 1 || true)"
  [[ -n "$line" ]] || { echo missing; return 0; }
  value="$(bc_trim "${line#BROWSER_REQUIRED:}")"
  case "$value" in
    yes|no) echo "$value" ;;
    *) echo malformed ;;
  esac
}

bc_herdr_sh() { printf '%s' "${CLAUDE_ISSUE_BROWSER_HERDR_SH:-$bc_script_dir/herdr.sh}"; }

# bc_verifier_kind_ok: the acceptance-verifier profile and, when it names one,
# its fallback resolve to kind claude (same rule as auto-preflight.sh).
bc_verifier_kind_ok() {
  local herdr profile fallback
  herdr="$(bc_herdr_sh)"
  profile="$(bash "$herdr" profile resolve acceptance-verifier </dev/null 2>/dev/null)" || return 1
  jq -e '.kind == "claude"' <<<"$profile" >/dev/null 2>&1 || return 1
  fallback="$(jq -r '.fallback // empty' <<<"$profile" 2>/dev/null)"
  [[ -n "$fallback" ]] || return 0
  profile="$(bash "$herdr" profile resolve acceptance-verifier --fallback </dev/null 2>/dev/null)" || return 1
  jq -e '.kind == "claude"' <<<"$profile" >/dev/null 2>&1
}

bc_is_windows() {
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
  esac
  [[ "${OS:-}" == Windows_NT ]]
}

# bc_native_host_present: the native-messaging host of the Claude Code browser
# extension is registered for Chrome.
bc_native_host_present() {
  local manifest="${CLAUDE_ISSUE_CHROME_NATIVE_HOST_MANIFEST:-}" candidate
  if [[ -n "$manifest" ]]; then
    [[ -r "$manifest" ]]
    return
  fi
  if bc_is_windows; then
    MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' \
      reg query "HKCU\\Software\\Google\\Chrome\\NativeMessagingHosts\\$bc_native_host" >/dev/null 2>&1
    return
  fi
  for candidate in \
    "$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts/$bc_native_host.json" \
    "$HOME/.config/google-chrome/NativeMessagingHosts/$bc_native_host.json" \
    "$HOME/.config/chromium/NativeMessagingHosts/$bc_native_host.json"; do
    [[ -r "$candidate" ]] && return 0
  done
  return 1
}

bc_static() {
  local issue="$1" classification
  classification="$(bc_classification "$issue")"
  if [[ "$classification" == no ]]; then
    printf '{"browser":"not_required"}\n'
    return 0
  fi
  if ! bc_verifier_kind_ok; then
    jq -cn --arg c "$classification" '{browser:"unavailable",reason:"BROWSER_RUNTIME_UNSUPPORTED",classification:$c}'
    return 7
  fi
  if ! bc_native_host_present; then
    jq -cn --arg c "$classification" '{browser:"unavailable",reason:"CHROME_EXTENSION_NOT_INSTALLED",classification:$c}'
    return 7
  fi
  jq -cn --arg c "$classification" '{browser:"static_ok",classification:$c,kind:"claude",nativeHost:"present"}'
}

bc_probe_prompt() {
  local issue="$1" url="" marker="" have_marker=false dir prompt report
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --url) [[ $# -ge 2 ]] || bc_usage; url="$2"; shift 2 ;;
      --marker) [[ $# -ge 2 ]] || bc_usage; marker="$2"; have_marker=true; shift 2 ;;
      *) bc_usage ;;
    esac
  done
  [[ "$url" =~ ^https?://[^[:space:]]+$ ]] || { echo "browser-capability.sh: --url must be an http(s) URL without whitespace" >&2; exit 64; }
  if $have_marker && [[ -z "$marker" || "$marker" == *$'\n'* || "$marker" == *$'\r'* ]]; then
    echo "browser-capability.sh: --marker must be one nonempty line" >&2; exit 64
  fi
  dir="$(bc_workflow_dir "$issue")"
  prompt="$dir/herdr/role-browser-probe.prompt.md"
  report="$dir/browser-probe.md"
  mkdir -p "$dir/herdr"
  {
    printf 'ROLE: acceptance-verifier\n'
    printf 'ISSUE: %s\n' "$issue"
    printf 'BROWSER_PROBE: yes\n'
    printf 'APP_URL: %s\n' "$url"
    $have_marker && printf 'BROWSER_MARKER: %s\n' "$marker"
    cat <<EOF

This is a browser capability probe, not a verification attempt: verify no
acceptance criterion and change no file except the report. Everything you need
is in this prompt: read or search no other file and run no command beyond the
steps below; when a step fails, pick its reason code from this text and go on
to step 4.

1. Load the Claude in Chrome tools in one ToolSearch call and call
   mcp__claude-in-chrome__tabs_context_mcp. If no mcp__claude-in-chrome__* tool
   is found or the call fails, the reason is CHROME_TOOL_DISCOVERY_FAILED (or
   CHROME_EXTENSION_NOT_INSTALLED when the extension reports it is missing,
   CHROME_PROFILE_SESSION_MISMATCH when it answers for another profile,
   session or account).
2. Open a new tab and navigate to APP_URL. A refusal by the extension's site
   access is CHROME_SITE_ACCESS_BLOCKED; never change site access yourself.
3. Read the page text. When BROWSER_MARKER is given, record whether it appears.
4. Write the report with these lines, nothing secret (no token, session id,
   pipe or socket path, cookie or extension id):
   BROWSER_CAPABILITY: READY | UNAVAILABLE
   BROWSER_REASON: <code>   (only when UNAVAILABLE)
   APP_URL: <the URL above>
   BROWSER_MARKER_OBSERVED: yes | no
   and as the last line VERIFICATION: BROWSER_READY, or VERIFICATION: BLOCKED
   preceded by BLOCKER: browser automation unavailable and
   BLOCKER_TYPE: ENVIRONMENT.

EOF
    printf 'REPORT: %s\n' "$report"
  } >"$prompt"
  jq -cn --arg p "$prompt" '{prompt:$p}'
}

# bc_secret_shaped <file>: the report carries a secret value or the shape of one.
bc_secret_shaped() {
  grep -Eqi 'CLAUDE_CODE_MESSAGING_TOKEN|[A-Z0-9_]+_TOKEN[[:space:]]*=|cc-msg-|\\\\[.?]\\pipe\\|//[.?]/pipe/|[^[:space:]]+\.sock([^[:alnum:]]|$)|set-cookie|cookie[[:space:]]*[:=]' "$1"
}

bc_reason_known() {
  jq -e --arg r "$1" '(.browserReasons // []) | index($r) != null' "$bc_script_dir/../failure-taxonomy.json" >/dev/null 2>&1
}

bc_result() {
  local issue="$1" main=unknown dir report prompt capability reason verification observed marker mapped
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --main-reachable)
        [[ $# -ge 2 && "$2" =~ ^(yes|no|unknown)$ ]] || bc_usage
        main="$2"; shift 2 ;;
      *) bc_usage ;;
    esac
  done
  dir="$(bc_workflow_dir "$issue")"
  report="$dir/browser-probe.md"
  prompt="$dir/herdr/role-browser-probe.prompt.md"
  [[ -r "$report" ]] || { jq -cn --arg r "$report" '{state:"missing",report:$r}'; return 3; }
  if bc_secret_shaped "$report"; then
    jq -cn --arg r "$report" '{state:"refused",reason:"secret_shaped_data",report:$r}'
    return 3
  fi
  capability="$(bc_field "$report" BROWSER_CAPABILITY)"
  reason="$(bc_field "$report" BROWSER_REASON)"
  verification="$(bc_field "$report" VERIFICATION)"
  observed="$(bc_field "$report" BROWSER_MARKER_OBSERVED)"
  marker=""
  [[ -r "$prompt" ]] && marker="$(bc_field "$prompt" BROWSER_MARKER)"
  case "$capability" in
    READY)
      [[ "$verification" == BROWSER_READY ]] || { jq -cn '{state:"malformed",reason:"verification_line"}'; return 3; }
      if [[ -n "$marker" && "$observed" != yes ]]; then
        jq -cn '{state:"malformed",reason:"marker_not_observed"}'
        return 3
      fi
      jq -cn --arg m "$main" '{capability:"READY",reason:null,mainReachable:$m}'
      return 0 ;;
    UNAVAILABLE)
      [[ "$verification" == BLOCKED ]] || { jq -cn '{state:"malformed",reason:"verification_line"}'; return 3; }
      if [[ -z "$reason" ]] || ! bc_reason_known "$reason"; then
        jq -cn '{state:"malformed",reason:"unknown_browser_reason"}'
        return 3
      fi
      mapped="$reason"
      case "$reason" in
        CHROME_TOOL_DISCOVERY_FAILED|CHROME_EXTENSION_NOT_INSTALLED)
          [[ "$main" != yes ]] || mapped=CHROME_EXTENSION_UNREACHABLE_FROM_HERDR_PANE ;;
      esac
      jq -cn --arg r "$mapped" --arg p "$reason" --arg m "$main" \
        '{capability:"UNAVAILABLE",reason:$r,probeReason:$p,mainReachable:$m}'
      return 7 ;;
    *)
      jq -cn '{state:"malformed",reason:"capability_line"}'
      return 3 ;;
  esac
}

bc_main_probe() {
  local issue="$1" report claude out name
  local -a unset_args=() runner=()
  report="$(bc_workflow_dir "$issue")/browser-probe.md"
  if [[ ! -r "$report" || "$(bc_field "$report" BROWSER_CAPABILITY)" != UNAVAILABLE ]]; then
    echo "browser-capability.sh: main-probe only diagnoses a failed pane probe ($report)" >&2
    return 3
  fi
  claude="${CLAUDE_ISSUE_CLAUDE_BIN:-claude}"
  while IFS= read -r name; do
    [[ "$name" == HERDR_* ]] && unset_args+=(-u "$name")
  done < <(compgen -e)
  command -v timeout >/dev/null 2>&1 && runner=(timeout 180)
  out="$(env "${unset_args[@]}" "${runner[@]}" "$claude" -p \
    'Call the tool mcp__claude-in-chrome__tabs_context_mcp exactly once. Reply with exactly one line: BROWSER_MAIN_REACHABLE: yes when it returned tab context, otherwise BROWSER_MAIN_REACHABLE: no.' \
    --chrome --allowedTools mcp__claude-in-chrome__tabs_context_mcp </dev/null 2>/dev/null || true)"
  if grep -Eq '^[[:space:]]*BROWSER_MAIN_REACHABLE:[[:space:]]*yes[[:space:]]*$' <<<"${out//$'\r'/}"; then
    echo yes
  else
    echo no
  fi
}

bc_main() {
  local command_name="${1:-}" issue="${2:-}" root
  [[ $# -ge 2 && "$issue" =~ ^[1-9][0-9]*$ ]] || bc_usage
  case "$command_name" in
    classification|static|main-probe) [[ $# -eq 2 ]] || bc_usage ;;
    probe-prompt|result) ;;
    *) bc_usage ;;
  esac
  root="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "browser-capability.sh: not inside a git repository" >&2; exit 64; }
  cd "$root"
  shift 2
  case "$command_name" in
    classification) bc_classification "$issue" ;;
    static) bc_static "$issue" ;;
    probe-prompt) bc_probe_prompt "$issue" "$@" ;;
    result) bc_result "$issue" "$@" ;;
    main-probe) bc_main_probe "$issue" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  bc_main "$@"
fi
