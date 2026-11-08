#!/usr/bin/env bash
# Fixture-only test for tests/timing/spawn-profile.sh and its BASH_ENV hook
# tests/timing/spawn-profile-hook.sh (issue #333). Asserts counts, shapes and
# exit codes only, never wall-clock times.
# Run from anywhere:
#   bash plugins/issue-workflow/tests/test-spawn-profile.sh
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
tool="$plugin_root/tests/timing/spawn-profile.sh"
hook="$plugin_root/tests/timing/spawn-profile-hook.sh"
fixtures="$plugin_root/tests/fixtures/spawn-profile"
for f in "$tool" "$hook" "$fixtures/fixture-ok.sh" "$fixtures/fixture-fail.sh" "$fixtures/bin/herdr"; do
  [[ -x $f ]] || { echo "$f must exist and be executable" >&2; exit 1; }
done
command -v jq >/dev/null 2>&1 || { echo 'test-spawn-profile: jq is required' >&2; exit 1; }
unset -v BASH_ENV IW_SPAWN_PROFILE_LOG

tmp="$(fixture_tmpdir claude-spawn-profile-test)"
trap 'rm -rf "$tmp" || true' EXIT

failures=0
fail() { printf 'FAIL: %s\n' "$*" >&2; failures=$((failures + 1)); }
pass() { printf 'ok: %s\n' "$*"; }

# (a) usage errors exit 64.
for args in 'run --out x --runs 2 f' 'run --bogus' 'report --bogus' 'bogus' ''; do
  rc=0
  # shellcheck disable=SC2086
  bash "$tool" $args >"$tmp/usage.out" 2>&1 </dev/null || rc=$?
  [[ $rc == 64 ]] && pass "usage '$args' exit 64" || fail "usage '$args' exit $rc"
done

# (b) both variants, 3 runs each, identical results.
out="$tmp/run-ok"
rc=0
bash "$tool" run --out "$out" --variant both --runs 3 "$fixtures/fixture-ok.sh" >"$tmp/run.out" 2>"$tmp/run.err" </dev/null || rc=$?
[[ $rc == 0 ]] && pass 'run both exit 0' || fail "run both exit $rc: $(cat "$tmp/run.err")"
[[ $(wc -l <"$out/runs.jsonl" | tr -d ' ') == 6 ]] && pass 'six runs.jsonl lines' || fail "runs.jsonl lines: $(wc -l <"$out/runs.jsonl")"
jq -e 'has("head") and has("tree") and has("worktreeClean") and has("platform") and has("bashVersion")
       and has("jqVersion") and has("gitVersion") and has("host") and has("cpus") and has("command")
       and (.head | test("^[0-9a-f]{40}$")) and (.tree | test("^[0-9a-f]{40}$"))' "$out/meta.json" >/dev/null \
  && pass 'meta.json keys' || fail 'meta.json keys'
jq -se '[.[] | select(.variant == "baseline")] | length == 3' "$out/runs.jsonl" >/dev/null \
  && jq -se '[.[] | select(.variant == "profiled")] | length == 3' "$out/runs.jsonl" >/dev/null \
  && pass 'three runs per variant' || fail 'three runs per variant'
jq -se '[.[].variant] == ["baseline","profiled","baseline","profiled","baseline","profiled"]' "$out/runs.jsonl" >/dev/null \
  && pass 'variants interleaved' || fail 'variants not interleaved'
jq -se 'map({exit, marker, logLines}) | unique | length == 1 and .[0].exit == 0 and .[0].marker == true' "$out/runs.jsonl" >/dev/null \
  && pass 'identical exit/marker/logLines in both variants' || fail 'variant results differ'
sha=$(git -C "$plugin_root" hash-object "$fixtures/fixture-ok.sh")
jq -se --arg s "$sha" 'all(.[]; .testSha == $s and .file == "plugins/issue-workflow/tests/fixtures/spawn-profile/fixture-ok.sh")' "$out/runs.jsonl" >/dev/null \
  && pass 'testSha and repo-relative file' || fail 'testSha or file'

# (c) exact spawn counts per profiled run.
shopt -s nullglob
spawn_logs=("$out"/*.spawn.tsv)
shopt -u nullglob
[[ ${#spawn_logs[@]} == 3 ]] && pass 'three spawn logs' || fail "spawn logs: ${#spawn_logs[@]}"
for log in "${spawn_logs[@]}"; do
  counts=$(awk -F'\t' '$1 == "exec" { n[$2]++ } $1 == "bash" { b++; if ($3 == "herdr") h++ }
    END { printf "jq=%d git=%d sed=%d herdr=%d bash=%d", n["jq"], n["git"], n["sed"], h, b }' "$log")
  [[ $counts =~ ^jq=3\ git=1\ sed=1\ herdr=1\ bash=([0-9]+)$ ]] && (( BASH_REMATCH[1] >= 2 )) \
    && pass "exact counts ${log##*/}" || fail "counts ${log##*/}: $counts"
done

report_json="$tmp/report.json"
report_md="$tmp/report.md"
rc=0
bash "$tool" report --in "$out" --json "$report_json" --md "$report_md" >"$tmp/report.out" 2>"$tmp/report.err" </dev/null || rc=$?
[[ $rc == 0 ]] && pass 'report exit 0' || fail "report exit $rc: $(cat "$tmp/report.err")"

# (d) hotspot ranking names the helper's call site.
jq -e '.hotspots | any(.[]; .exe == "jq" and .function == "hot_helper"
        and (.callsite | test("^plugins/issue-workflow/tests/fixtures/spawn-profile/fixture-ok\\.sh:[0-9]+$")))' \
  "$report_json" >/dev/null && pass 'hot_helper call site ranked' || fail 'hot_helper call site missing'
jq -e '.exeClasses | (map(select(.class == "jq"))[0].count == 3) and (map(select(.class == "herdr"))[0].count == 1)
        and (map(select(.class == "git"))[0].count == 1)' "$report_json" >/dev/null \
  && pass 'exeClasses counts' || fail 'exeClasses counts'

# (e) baseline leaves no spawn log; the hook is inert without IW_SPAWN_PROFILE_LOG.
jq -se 'all(.[] | select(.variant == "baseline"); .spawnLog == "none")' "$out/runs.jsonl" >/dev/null \
  && ! compgen -G "$out/*.b[0-9]*.spawn.tsv" >/dev/null \
  && pass 'baseline has no spawn log' || fail 'baseline wrote a spawn log'
rc=0
env -u IW_SPAWN_PROFILE_LOG -u BASH_ENV bash -c '. "$1"; declare -F jq >/dev/null' _ "$hook" || rc=$?
[[ $rc != 0 ]] && pass 'inert hook defines no wrapper' || fail 'hook defined wrappers without IW_SPAWN_PROFILE_LOG'

# (f) a failing test file makes run exit 1 with its exit code recorded.
rc=0
bash "$tool" run --out "$tmp/run-fail" --variant baseline --runs 3 "$fixtures/fixture-fail.sh" >"$tmp/fail.out" 2>&1 </dev/null || rc=$?
[[ $rc == 1 ]] && pass 'failing fixture exit 1' || fail "failing fixture exit $rc"
jq -se 'length == 3 and all(.[]; .exit == 3 and .marker == false)' "$tmp/run-fail/runs.jsonl" >/dev/null \
  && pass 'exit 3 recorded' || fail 'exit 3 not recorded'

# (g) report keys, fields, and a gaps entry for every null value.
jq -e '(keys | sort) == (["exeClasses","gaps","hotspots","instrumentation","meta","runs"])
  and (.meta | has("head") and has("tree") and has("worktreeClean") and has("platforms"))
  and all(.runs[]; has("file") and has("variant") and has("run") and has("wallMs") and has("userMs") and has("sysMs")
          and has("waitMs") and has("ioReadBlocks") and has("ioWriteBlocks") and has("exit") and has("marker")
          and has("logLines") and has("testSha"))
  and all(.instrumentation[]; has("file") and has("baselineRuns") and has("profiledRuns") and has("baselineMedianMs")
          and has("profiledMedianMs") and has("deltaMs") and has("deltaPct") and has("sameHost"))
  and all(.exeClasses[]; has("platform") and has("file") and has("class") and (has("count") and has("totalMs") and has("meanMs") or has("gap")))
  and all(.hotspots[]; has("callsite") and has("function") and has("exe") and has("count") and has("totalMs") and has("rank"))' \
  "$report_json" >/dev/null && pass 'report schema' || fail 'report schema'
missing=$(jq -r '([.gaps[].path]) as $g
  | [paths(. == null) | map(if type == "number" then "[\(.)]" else ".\(.)" end) | join("")]
  | map(select(. as $p | $g | index($p) | not)) | .[]' "$report_json")
[[ -z $missing ]] && pass 'every null has a gaps entry' || fail "nulls without gap: $missing"

# (h) no fake secret and no temp path in the outputs.
tmp_win=$(cygpath -m "$tmp" 2>/dev/null || printf '%s' "$tmp")
if grep -Fq 'ghp_FAKE' "$report_json" "$report_md" || grep -Fq "$tmp" "$report_json" "$report_md" \
  || grep -Fq "$tmp_win" "$report_json" "$report_md" || grep -Fq "${tmp##*/}/" "$report_json" "$report_md"; then
  fail 'secret or temp path in report'
else
  pass 'no secret or temp path in report'
fi

# (i) a planted secret makes report exit 1 and removes the outputs.
cp -R "$out" "$tmp/run-secret"
jq '.command += ["sk-PLANTEDPLANTEDPLANTED000"]' "$out/meta.json" >"$tmp/run-secret/meta.json"
rc=0
bash "$tool" report --in "$tmp/run-secret" --json "$tmp/secret.json" --md "$tmp/secret.md" >/dev/null 2>&1 </dev/null || rc=$?
[[ $rc == 1 && ! -e $tmp/secret.json && ! -e $tmp/secret.md ]] && pass 'planted secret exit 1' || fail "planted secret exit $rc"

# (j) Markdown sections.
for section in '## Method' '## Hosts and inputs' '## Instrumentation cost' '## Process starts per exe class' \
  '## Hotspot ranking' '## Measurement gaps'; do
  grep -qx "$section" "$report_md" && pass "md has $section" || fail "md lacks $section"
done

# (k) wrappers keep the exact rc, set -e semantics and stdout.
k_log="$tmp/k.tsv"
rc=0
k_out=$(IW_SPAWN_PROFILE_LOG="$k_log" BASH_ENV="$hook" bash -c '
  set -euo pipefail
  if ! grep -q x /dev/null; then echo cond-ok; fi
  rc=0; jq -n "\"x\" | halt_error(7)" 2>/dev/null || rc=$?
  echo "rc=$rc"
  printf "a\nb\n" | sort -r | head -n 1
  grep -q x /dev/null
  echo not-reached' 2>/dev/null) || rc=$?
[[ $rc == 1 ]] && pass 'set -e stops at failing wrapped call' || fail "set -e rc $rc"
[[ $k_out == $'cond-ok\nrc=7\nb' ]] && pass 'stdout and rc preserved' || fail "stdout: $k_out"
[[ $(awk -F'\t' '$1 == "exec" && $2 == "jq" && $4 == "7"' "$k_log" | wc -l | tr -d ' ') == 1 ]] \
  && pass 'rc recorded' || fail 'rc 7 not recorded'

if (( failures > 0 )); then
  echo "test-spawn-profile: $failures failure(s)" >&2
  exit 1
fi
echo 'spawn profile checks passed'
