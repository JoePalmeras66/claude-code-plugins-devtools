#!/usr/bin/env bash
# Offline stand-in for `tailscale status --json`; never touches the network.
# FAKE_TAILSCALE_STATE: running (default) | stopped | missing
set -euo pipefail
case "${FAKE_TAILSCALE_STATE:-running}" in
  running)
    printf '%s\n' '{"BackendState":"Running","Self":{"TailscaleIPs":["100.101.102.103"],"DNSName":"host.example.ts.net."}}'
    ;;
  stopped)
    printf '%s\n' '{"BackendState":"Stopped"}'
    ;;
  missing)
    exit 127
    ;;
  *)
    echo "fake-tailscale: unknown FAKE_TAILSCALE_STATE ${FAKE_TAILSCALE_STATE}" >&2
    exit 2
    ;;
esac
