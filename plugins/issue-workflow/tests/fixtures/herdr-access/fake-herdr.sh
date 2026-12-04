#!/usr/bin/env bash
set -euo pipefail
[[ -n "${FAKE_HERDR_COUNTER:-}" ]] || exit 1
args=("$@")
[[ "${args[0]:-}" != --session ]] || args=("${args[@]:2}")
case "${args[*]}" in
  --version) echo 'herdr 0.9.1';;
  'session list') echo 'demo running';;
  'workspace list') echo '{"result":{"workspaces":[]}}';;
  'pane list') echo '{"result":{"panes":[]}}';;
  'agent list') echo '{"result":{"agents":[]}}';;
  'pane read '* ) echo 'safe output';;
  'pane layout '* ) echo '{"width":80}';;
  'workspace create '* ) echo 'mutation' >>"$FAKE_HERDR_COUNTER"; echo '{"result":{"workspace":{"id":"w1"},"root_pane":{"id":"p1"}}}';;
  'pane run '*|'pane send-text '*|'pane send-keys '*|'pane resize '*|'workspace close '* ) echo 'mutation' >>"$FAKE_HERDR_COUNTER"; echo '{"type":"ok"}';;
  *) exit 1;;
esac