#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 LC_ALL=C

tmp="$(fixture_tmpdir change-impact)"
trap 'rm -rf -- "$tmp"' EXIT
selector="$plugin_root/scripts/change-impact.sh"
fixture="$plugin_root/tests/fixtures/test-inventory"
failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n' "$1" >&2; failures=$((failures+1)); }
assert_line() { grep -Fqx -- "$2" <<< "$output" || { fail "$1: missing $2"; return 1; }; }
assert_absent() { if grep -Fqx -- "$2" <<< "$output"; then fail "$1: unexpected $2"; return 1; fi; }
run() {
  local expected="$1"; shift
  if output="$(bash "$selector" -C "$repo" select --inventory "$inventory" "$@")"; then code=0; else code=$?; fi
  if [[ "$code" != "$expected" ]]; then fail "exit code: expected $expected, got $code"; return 1; fi
  if grep -Eq 'PASS|FAIL|VERIFICATION:' <<< "$output"; then fail 'verdict leaked into selector output'; return 1; fi
  local total selected not_selected
  selected="$(sed -n 's/^SELECTED: //p' <<< "$output")"
  not_selected="$(sed -n 's/^NOT_SELECTED: //p' <<< "$output")"
  total="$(jq '.tests | length' "$inventory" 2>/dev/null || printf 0)"
  if (( selected + not_selected != total )); then fail 'decision count'; return 1; fi
  if grep -Fqx 'SELECTION=all' <<< "$output"; then
    if (( selected != total || not_selected != 0 )); then fail 'escalation did not select every test'; return 1; fi
  fi
}
new_repo() {
  local label="$1" paths=(src/lib/x src/lib-extra/a src/api/a src/ui/a tests/vendor/t.sh config/shared.ini README.md)
  repo="$tmp/$label"; mkdir -p "$repo"
  inventory="$tmp/$label.inventory.json"
  cp "$fixture/base.json" "$inventory"
  git -C "$repo" init -q
  git -C "$repo" config core.autocrlf false
  git -C "$repo" config core.excludesfile /dev/null
  local path
  for path in "${paths[@]}"; do mkdir -p "$repo/$(dirname "$path")"; printf 'original\n' > "$repo/$path"; done
  {
    printf 'commit refs/heads/master\nauthor Test <test@example.com> 1 +0000\ncommitter Test <test@example.com> 1 +0000\ndata 8\ninitial\n'
    for path in "${paths[@]}"; do printf 'M 100644 inline %s\ndata 9\noriginal\n' "$path"; done
    printf '\n'
  } | git -C "$repo" fast-import --quiet
  git -C "$repo" read-tree HEAD
}
commit_file() {
  local path="$1" content="$2"
  parent="$(git -C "$repo" rev-parse HEAD)"
  printf '%s\n' "$content" > "$repo/$path"
  {
    printf 'commit refs/heads/master\nauthor Test <test@example.com> 2 +0000\ncommitter Test <test@example.com> 2 +0000\ndata 7\nchange\n\nfrom %s\n' "$parent"
    printf 'M 100644 inline %s\ndata %s\n%s\n\n' "$path" "$((${#content}+1))" "$content"
  } | git -C "$repo" fast-import --quiet
  git -C "$repo" read-tree HEAD
}

new_repo first
printf 'edited\n' > "$repo/src/lib-extra/a"
run 0
assert_line first 'SELECTION=selective'
assert_line first "DECISION lib-extra-test selected domain_changed:lib-extra $(printf '%s %s' "$(sed -n 's/^FINGERPRINT: //p' <<< "$output")" lib-extra-test | git hash-object --stdin)"
for id in lib-test api-test ui-test vendor-test; do grep -Eq "^DECISION $id not_selected not_impacted [0-9a-f]{40}$" <<< "$output" || fail "first run independent $id"; done
pass 'positive first run'

new_repo large_resolver_output
jq '.tests += [range(48) | {id: ("bulk-" + tostring + ("0" * 1600)), domain: "lib-extra", class: "unit", cost: "low", adapter: "shell-internal", command: {capability: "verify.focused", args: "--domain lib-extra"}}]' "$inventory" > "$tmp/large.inventory.json"
inventory="$tmp/large.inventory.json"
printf 'edited\n' > "$repo/src/lib-extra/a"
large_out="$tmp/large.selection.out"
run 0 --out "$large_out"
assert_line large_resolver_output 'SELECTION=selective'
assert_line large_resolver_output 'SELECTED: 49'
assert_line large_resolver_output 'NOT_SELECTED: 4'
large_fingerprint="$(sed -n 's/^FINGERPRINT: //p' <<< "$output")"
large_suffix="$(printf '%01600d' 0)"
for id in "bulk-0$large_suffix" "bulk-47$large_suffix" lib-extra-test; do
  assert_line large_resolver_output "DECISION $id selected domain_changed:lib-extra $(printf '%s %s' "$large_fingerprint" "$id" | git hash-object --stdin)"
done
assert_line large_resolver_output "DECISION api-test not_selected not_impacted $(printf '%s %s' "$large_fingerprint" api-test | git hash-object --stdin)"
[[ -f "$large_out" ]] || fail 'large resolver output file missing'
cmp -s "$large_out" <(printf '%s\n' "$output") || fail 'large resolver output bytes differ'
pass 'large resolver output keeps selective decisions and writes --out'

new_repo transitive
commit_file src/lib/x changed
run 0 --base "$parent"
assert_line transitive 'SELECTION=selective'
grep -Eq '^DECISION lib-test selected domain_changed:lib ' <<< "$output" || fail 'lib owner'
for id in api-test ui-test; do grep -Eq "^DECISION $id selected consumer_of_changed:${id%-test} " <<< "$output" || fail "consumer $id"; done
for id in lib-extra-test vendor-test; do grep -Eq "^DECISION $id not_selected not_impacted " <<< "$output" || fail "independent $id"; done
new_repo provider
commit_file src/api/a changed
run 0 --base "$parent"
grep -Eq '^DECISION lib-test not_selected not_impacted ' <<< "$output" || fail 'provider selected by consumer'
pass 'transitive cross-domain and provider direction'

new_repo rename
rm "$repo/src/lib-extra/a"
printf 'original\n' > "$repo/src/ui/renamed"
cat > "$tmp/rename.patch" <<'PATCH'
diff --git a/src/lib-extra/a b/src/lib-extra/a
deleted file mode 100644
--- a/src/lib-extra/a
+++ /dev/null
@@ -1 +0,0 @@
-original
diff --git a/src/ui/renamed b/src/ui/renamed
new file mode 100644
--- /dev/null
+++ b/src/ui/renamed
@@ -0,0 +1 @@
+original
PATCH
git -C "$repo" apply --cached "$tmp/rename.patch"
run 0
grep -Fqx 'CHANGE R src/lib-extra/a src/ui/renamed' <<< "$output" || fail 'rename change line'
for id in lib-extra-test ui-test; do grep -Eq "^DECISION $id selected " <<< "$output" || fail "rename selected $id"; done
pass 'staged rename across domains'

new_repo delete
rm "$repo/tests/vendor/t.sh"
run 0
grep -Eq '^DECISION vendor-test selected domain_changed:vendor ' <<< "$output" || fail 'tracked deletion'
pass 'tracked test deletion'

new_repo untracked
printf 'new\n' > "$repo/src/lib-extra/z"
run 0
assert_line untracked 'SELECTION=all'
assert_line untracked 'DIAG untracked_path src/lib-extra/z'
first_output="$output"
run 0
[[ "$output" == "$first_output" ]] || fail 'untracked repeat changed output'
printf 'other\n' > "$repo/src/lib-extra/y"
run 0
two_output="$output"
rm "$repo/src/lib-extra/y" "$repo/src/lib-extra/z"
printf 'new\n' > "$repo/src/lib-extra/z"
printf 'other\n' > "$repo/src/lib-extra/y"
run 0
[[ "$output" == "$two_output" ]] || fail 'untracked creation order changed output'
printf 'different\n' > "$repo/src/lib-extra/z"
run 0
[[ "$(sed -n 's/^FINGERPRINT: //p' <<< "$output")" != "$(sed -n 's/^FINGERPRINT: //p' <<< "$two_output")" ]] || fail 'content did not change fingerprint'
pass 'untracked escalation and deterministic fingerprints'

new_repo shared
printf 'changed\n' > "$repo/config/shared.ini"
run 0
assert_line shared 'SELECTION=all'
grep -Eq '^DOMAIN lib shared$' <<< "$output" || fail 'shared domain classification'
grep -Eq '^DECISION lib-test selected shared_change:lib ' <<< "$output" || fail 'shared decision reason'
pass 'shared configuration escalation'

new_repo root
printf 'changed\n' > "$repo/README.md"
run 0
assert_line root 'DIAG repo_shared_path README.md'
pass 'root shared escalation'
new_repo github
mkdir -p "$repo/.github"; printf 'new\n' > "$repo/.github/x.yml"
run 0
assert_line github 'DIAG repo_shared_path .github/x.yml'
pass 'repository configuration escalation'

new_repo unmapped
mkdir -p "$repo/docs"; printf 'new\n' > "$repo/docs/x"
run 0
assert_line unmapped 'DIAG unmapped_path docs/x'
pass 'unmapped escalation'

new_repo overlap
cp "$fixture/overlap.json" "$inventory"
run 3
assert_line overlap 'SELECTION=all'
grep -Fq 'DIAG ambiguous_owner src/shared' <<< "$output" || fail 'overlap diagnostic'
pass 'invalid overlap inventory'

new_repo malformed
inventory="$tmp/missing.json"
run 3
assert_line missing 'DIAG format inventory'
[[ "$(grep -c '^DECISION ' <<< "$output" || true)" == 0 ]] || fail 'missing inventory decisions'
inventory="$tmp/malformed.inventory.json"
run 3 --base nosuchref
assert_line ref 'DIAG unresolved_ref base'
if bash "$selector" -C "$repo" select --inventory "$inventory" --bogus >/dev/null 2>&1; then fail 'bad arguments accepted'; else [[ $? == 64 ]] || fail 'bad arguments exit'; fi
pass 'malformed inputs and usage'

new_repo reuse
evidence_script="$plugin_root/scripts/evidence-impact.sh"
snapshot="$tmp/snapshot.md"; evidence="$tmp/evidence.md"
bash "$evidence_script" -C "$repo" snapshot --out "$snapshot"
head="$(git -C "$repo" rev-parse HEAD)"
printf '| Criterion | Kind | Paths | Evidence | Head | Result | Reusable | Always | Source |\n|---|---|---|---|---|---|---|---|---|\n| A | test | `src/lib` | command | %s | PASS | yes | no | verifier |\n' "$head" > "$evidence"
printf 'edited\n' > "$repo/src/lib-extra/a"
before="$(bash "$evidence_script" -C "$repo" resolve --evidence "$evidence" --snapshot "$snapshot" | grep -E '^(REUSE|REVERIFY):')"
status_before="$(git -C "$repo" status --porcelain)"
run 0 --out "$tmp/selection.out"
cmp -s "$tmp/selection.out" <(printf '%s\n' "$output") || fail 'out bytes differ'
after="$(bash "$evidence_script" -C "$repo" resolve --evidence "$evidence" --snapshot "$snapshot" | grep -E '^(REUSE|REVERIFY):')"
[[ "$before" == "$after" ]] || fail 'evidence decision counts changed'
[[ "$status_before" == "$(git -C "$repo" status --porcelain)" ]] || fail 'selector changed repository files'
if grep -Eq 'evidence-impact\.sh|REUSE:|REVERIFY:' "$selector"; then fail 'selector references evidence mechanism'; fi
pass 'reuse and reverify isolation'

if (( failures )); then printf '%s test(s) failed\n' "$failures" >&2; exit 1; fi
printf 'test-change-impact: all tests passed\n'
