#!/usr/bin/env bash
set -u

cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
export LC_ALL=C

if (( $# == 0 )); then
  check_files=(checks/*.check)
else
  check_files=("$@")
fi

failed=0
for check_file in "${check_files[@]}"; do
  name=${check_file##*/}
  name=${name%.check}

  if [[ ! -f "$check_file" ]]; then
    printf 'CHECK FAIL %s\n' "$name"
    failed=1
    continue
  fi

  if [[ "$name" == intentional-failure && "${ISSUE_WORKFLOW_FIXTURE_FAIL:-}" != 1 ]]; then
    printf 'CHECK SKIP %s\n' "$name"
    continue
  fi

  check_failed=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "${line//[[:space:]]/}" || "$line" == \#* ]] && continue

    if [[ "$line" =~ ^expect[[:space:]]+([^[:space:]]+)[[:space:]]+(.+)$ ]]; then
      target=${BASH_REMATCH[1]}
      expected=${BASH_REMATCH[2]}
      if [[ ! -f "$target" ]] || ! grep -qF -- "$expected" "$target"; then
        check_failed=1
      fi
    else
      check_failed=1
    fi
  done < "$check_file"

  if (( check_failed )); then
    printf 'CHECK FAIL %s\n' "$name"
    failed=1
  else
    printf 'CHECK PASS %s\n' "$name"
  fi
done

if (( failed )); then
  printf 'VERIFY FAILED\n'
  exit 1
fi

printf 'VERIFY OK\n'
exit 0
