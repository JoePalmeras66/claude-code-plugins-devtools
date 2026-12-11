#!/usr/bin/env bash
set -euo pipefail
[[ "$*" == 'issue list --state open --json number,title --limit 100' ]] || exit 1
printf '[{"number":434,"title":"Remote workflow ghp_secret"}]\n'
