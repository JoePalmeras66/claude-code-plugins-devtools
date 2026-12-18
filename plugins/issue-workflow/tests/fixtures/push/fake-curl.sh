#!/usr/bin/env bash
# curl stub behind CLAUDE_ISSUE_PUSH_CURL_BIN: an ntfy server without a network. It is
# controlled only by files in FAKE_CURL_DIR:
#   argv.log        the arguments, one line per call
#   requests.jsonl  {"method","server","topic","body"} per call
#   cache.jsonl     accepted messages, returned for a poll=1 read whatever its since is
#   mode, mode.<topic> (wins)  an HTTP status, offline (exit 7) or hang (exit 28 at the
#                   time limit); a missing file means 200
set -euo pipefail
dir="${FAKE_CURL_DIR:?}"
printf '%s\n' "$*" >>"$dir/argv.log"
limit=3 format='' output='' config=''
while (( $# > 0 )); do
  case "$1" in
    --max-time) limit="$2"; shift ;;
    --write-out) format="$2"; shift ;;
    --output) output="$2"; shift ;;
    --config) config="$2"; shift ;;
    --connect-timeout|--proto) shift ;;
    -q|--silent) ;;
    *) echo "fake-curl: unexpected argument $1" >&2; exit 2 ;;
  esac
  shift
done
[[ "$config" == - ]] || { echo 'fake-curl: config on stdin expected' >&2; exit 2; }

url='' data=''
while IFS= read -r line; do
  value="${line#* = \"}" value="${value%\"}"
  # Undo the quoting of a curl config: \" and \\.
  value="${value//\\\\/$'\001'}" value="${value//\\\"/\"}" value="${value//$'\001'/\\}"
  case "$line" in
    'url = '*) url="$value" ;;
    'data-raw = '*) data="$value" ;;
    'header = '*) ;;
    *) echo 'fake-curl: unexpected config line' >&2; exit 2 ;;
  esac
done
[[ "$url" =~ ^(https://[^/]+)/(.*)$ ]] || exit 3
server="${BASH_REMATCH[1]}" path="${BASH_REMATCH[2]}"
if [[ -n "$data" ]]; then method=POST topic="$(jq -r .topic <<<"$data" | tr -d '\r')"
else method=GET topic="${path%%/*}" data=null; fi
# Through the environment: tests check that no jq argv holds the topic.
export FAKE_CURL_TOPIC="$topic"
jq -c --arg method "$method" --arg server "$server" \
  '{method:$method, server:$server, topic:env.FAKE_CURL_TOPIC, body:.}' <<<"$data" | tr -d '\r' >>"$dir/requests.jsonl"

mode=200
if [[ -f "$dir/mode.$topic" ]]; then mode="$(<"$dir/mode.$topic")"
elif [[ -f "$dir/mode" ]]; then mode="$(<"$dir/mode")"; fi
status="$mode" rc=0 answer=''
case "$mode" in
  offline) status=000 rc=7 ;;
  hang) sleep "$limit"; status=000 rc=28 ;;
  2??)
    if [[ "$method" == POST ]]; then
      answer="$(jq -c --argjson time "$(date -u +%s)" '{id:"fake", time:$time, event:"message"} + .' <<<"$data" | tr -d '\r')"
      printf '%s\n' "$answer" >>"$dir/cache.jsonl"
    elif [[ "$path" == */json\?*poll=1* && -f "$dir/cache.jsonl" ]]; then
      answer="$(jq -c 'select(.topic == env.FAKE_CURL_TOPIC)' "$dir/cache.jsonl" | tr -d '\r')"
    fi ;;
  *) answer='{"error":"fake"}' ;;
esac
[[ -n "$output" || -z "$answer" ]] || printf '%s\n' "$answer"
format="${format//'%{http_code}'/$status}"
printf '%b' "$format"
exit "$rc"
