#!/usr/bin/env bash
set -euo pipefail
if [[ "$1 $2" == 'agent list' ]]; then
  jq -cn --arg pane "${FAKE_RW_PANE:-p1}" --arg status "${FAKE_RW_STATUS:-idle}" '{result:{agents:[{pane_id:$pane,agent_status:$status}]}}'
elif [[ "$1" == pane && ( "$2" == send-text || "$2" == send-keys ) ]]; then
  printf '%s\n' "$*" >>"$FAKE_RW_MUTATIONS"
  echo '{"type":"ok"}'
else
  exit 1
fi
