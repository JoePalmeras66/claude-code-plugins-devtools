#!/usr/bin/env bash
# Shared configuration contract of the issue-workflow plugin. Sourced by the
# scripts and hooks that depend on a project's tech stack. The plugin has no
# built-in stack profile: every value below is written per project by
# `/issue-workflow:setup` into `.claude/settings.json` -> "env" and reaches the
# scripts through the session environment. A missing value is an error (exit
# 64 with a pointer to the setup skill), never a guess.
#
#   source "${CLAUDE_PLUGIN_ROOT}/scripts/config.sh"
#   require_config CLAUDE_ISSUE_SIGNAL_PATTERN CLAUDE_ISSUE_SOURCE_EXT
#
# Required keys (all written by setup):
#   CLAUDE_ISSUE_VERIFY_CMD          complete verification command of the project
#   CLAUDE_ISSUE_BUILD_PATTERN       ERE of build/test commands that must run through run-quiet.sh
#   CLAUDE_ISSUE_SIGNAL_PATTERN      ERE of log lines run-quiet.sh surfaces from build output
#   CLAUDE_ISSUE_SOURCE_EXT          space-separated source file extensions (without dot)
#   CLAUDE_ISSUE_SOURCE_ROOTS        space-separated directories that hold source, docs, scripts
#   CLAUDE_ISSUE_IGNORE_DIRS         space-separated build-output directories agents never read
#   CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX example of a focused test command of the project
#
# Optional keys (same "env" block, never required by require_config):
#   CLAUDE_ISSUE_ID_PREFIX           domain-ID prefix of new issues (github-issue-creator), default ISSUE

ISSUE_WORKFLOW_CONFIG_KEYS=(
  CLAUDE_ISSUE_VERIFY_CMD
  CLAUDE_ISSUE_BUILD_PATTERN
  CLAUDE_ISSUE_SIGNAL_PATTERN
  CLAUDE_ISSUE_SOURCE_EXT
  CLAUDE_ISSUE_SOURCE_ROOTS
  CLAUDE_ISSUE_IGNORE_DIRS
  CLAUDE_ISSUE_FOCUSED_TEST_SYNTAX
)

# require_config VAR... : exit 64 when any named variable is unset or empty.
require_config() {
  local var missing=()
  for var in "$@"; do
    [[ -n "${!var:-}" ]] || missing+=("$var")
  done
  if [[ "${#missing[@]}" -gt 0 ]]; then
    echo "issue-workflow is not configured for this project (missing ${missing[*]}); run /issue-workflow:setup and restart the session" >&2
    exit 64
  fi
}

# require_all_config : exit 64 unless every key of the contract is set.
require_all_config() {
  require_config "${ISSUE_WORKFLOW_CONFIG_KEYS[@]}"
}
