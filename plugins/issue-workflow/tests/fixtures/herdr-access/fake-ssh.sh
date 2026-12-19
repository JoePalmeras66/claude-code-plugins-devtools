#!/usr/bin/env bash
set -euo pipefail
for arg in "$@"; do case "$arg" in -L*|-R*|-D*|-W*) echo 'Permission denied (publickey).' >&2; exit 255;; esac; done
while [[ "${1:-}" == -o ]]; do shift 2; done
target="${1:-}"
case "$target" in alice|bob|carol) identity="$target";; *) echo 'Permission denied (publickey).' >&2; exit 255;; esac
shift
export SSH_ORIGINAL_COMMAND="$*" SSH_CONNECTION='127.0.0.1 1 127.0.0.1 2'
rc=0
if [[ "${FAKE_SSH_DROP:-}" == before ]]; then
  echo 'Connection closed by remote host.' >&2
  exit 255
fi
if [[ "${FAKE_SSH_DROP:-}" == after ]]; then
  bash "$FAKE_SSH_HOST" --identity "$identity" >/dev/null || rc=$?
  exit 255
fi
bash "$FAKE_SSH_HOST" --identity "$identity" || rc=$?
exit "$rc"