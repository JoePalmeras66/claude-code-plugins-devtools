# Claude Code exports settings 'env' blocks into every command it runs, so tests
# must not inherit CLAUDE_ISSUE_* values from those blocks.
# Usage: source this right after tests/lib/tmpdir.sh, before the first test case:
# . "$plugin_root/tests/lib/clean-env.sh"
# Opt-in test switches kept: CLAUDE_ISSUE_HERDR_SMOKE,
# CLAUDE_ISSUE_HERDR_SMOKE_CLAUDE, CLAUDE_ISSUE_HERDR_SMOKE_KINDS,
# CLAUDE_ISSUE_HERDR_BIN, CLAUDE_ISSUE_BROWSER_SMOKE,
# CLAUDE_ISSUE_BROWSER_SMOKE_TIMEOUT_S, CLAUDE_ISSUE_BROWSER_SMOKE_DIR,
# CLAUDE_ISSUE_AUTO_E2E_LIVE.
# Sourcing this file runs the cleanup once at source time.

clean_env_allowlist=(CLAUDE_ISSUE_HERDR_SMOKE CLAUDE_ISSUE_HERDR_SMOKE_CLAUDE CLAUDE_ISSUE_HERDR_SMOKE_KINDS CLAUDE_ISSUE_HERDR_BIN CLAUDE_ISSUE_BROWSER_SMOKE CLAUDE_ISSUE_BROWSER_SMOKE_TIMEOUT_S CLAUDE_ISSUE_BROWSER_SMOKE_DIR CLAUDE_ISSUE_AUTO_E2E_LIVE)

clean_claude_issue_env() {
  local -a exported_names=()
  local name allowed keep

  mapfile -t exported_names < <(compgen -e || true)
  for name in "${exported_names[@]}"; do
    [[ $name == CLAUDE_ISSUE_* ]] || continue

    keep=false
    for allowed in "${clean_env_allowlist[@]}"; do
      if [[ $name == "$allowed" ]]; then
        keep=true
        break
      fi
    done

    if [[ $keep == false ]]; then
      unset -v "$name" || true
    fi
  done

  return 0
}

clean_claude_issue_env
