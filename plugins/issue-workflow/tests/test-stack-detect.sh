#!/usr/bin/env bash
# Marker-based stack detection and capability proposals. Fixtures stay outside
# the repository; detection must leave every fixture unchanged.
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$plugin_root/tests/lib/tmpdir.sh"
. "$plugin_root/tests/lib/clean-env.sh"
sp="$plugin_root/scripts/stack-proposals.sh"
resolver="$plugin_root/scripts/capabilities.sh"
command -v jq >/dev/null 2>&1 || { echo 'jq is required' >&2; exit 1; }
export GIT_DIR=/nonexistent
tmp="$(fixture_tmpdir claude-stack-detect-test)"
trap 'rm -rf "$tmp" || true' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
has() { grep -Fqx -- "$1" <<<"$out" || fail "missing '$1' in $fixture: $out"; }
contains() { grep -Fq -- "$1" <<<"$out" || fail "missing '$1' in $fixture: $out"; }
absent() { ! grep -Eq -- "$1" <<<"$out" || fail "unexpected '$1' in $fixture: $out"; }
snapshot() {
  (cd "$1" && find . -print | LC_ALL=C sort && find . -type f -exec sha256sum {} + | LC_ALL=C sort)
}
run_fixture() {
  fixture="$1"
  local before after rc=0
  before="$(snapshot "$tmp/$fixture")"
  out="$(bash "$sp" detect "$tmp/$fixture")" || rc=$?
  [[ $rc -eq 0 ]] || fail "$fixture exited $rc"
  after="$(snapshot "$tmp/$fixture")"
  [[ "$before" == "$after" ]] || fail "$fixture was modified"
  absent '^CLAUDE_ISSUE_[A-Z_]+='
  # The only allowed parallel flag is the evidence-gated xdist line.
  if [[ "$fixture" == python-xdist ]]; then
    local rest
    rest="$(grep -vF 'CAPABILITY: pytest dir=. verify.parallel=python -m pytest -n auto (proposal, requires a parallel-safe suite)' <<<"$out" || true)"
    ! grep -Eq -- '--parallel|-T |--maxWorkers|--workers|--test-threads|(^|[[:space:]])-j([[:space:]]|$)|(^|[[:space:]])-n auto' <<<"$rest" || fail "extra parallel flag in $fixture"
  else
    absent --parallel\|-T\ \|--maxWorkers\|--workers\|--test-threads\|-j\|-n\ auto
    absent 'verify\.parallel='
  fi
  if [[ "$fixture" != python-* && "$fixture" != monorepo ]]; then absent 'pytest|python'; fi
}
shape() { # <stack> <dir> <family> <verify command>
  has "DETECTED: $1 dir=$2 family=$3"
  has "CAPABILITY: $1 dir=$2 verify.full=$4"
}

mkdir -p "$tmp/python-xdist" "$tmp/python-basic" "$tmp/python-manifest"
cat >"$tmp/python-xdist/pyproject.toml" <<'EOF'
[project]
dependencies = ["pytest>=8", "pytest-xdist>=3"]
EOF
cat >"$tmp/python-basic/pyproject.toml" <<'EOF'
[project]
dependencies = ["pytest>=8"]
EOF
cat >"$tmp/python-manifest/pyproject.toml" <<'EOF'
[project]
name = "plain-python"
EOF
run_fixture python-xdist
shape pytest . python 'make verify'
has 'EVIDENCE: pytest dir=. pytest evidence'
has 'CAPABILITY: pytest dir=. verify.parallel=python -m pytest -n auto (proposal, requires a parallel-safe suite)'
run_fixture python-basic
shape pytest . python 'make verify'
has 'EVIDENCE: pytest dir=. pytest evidence'
run_fixture python-manifest
has 'DETECTED: unknown dir=. family=unknown'
has 'EVIDENCE: pytest dir=. python manifest without pytest'
absent 'CAPABILITY: pytest'

mkdir -p "$tmp/spring-boot-gradle/app" "$tmp/spring-boot-maven"
cat >"$tmp/spring-boot-gradle/settings.gradle" <<'EOF'
include 'app'
EOF
cat >"$tmp/spring-boot-gradle/build.gradle.kts" <<'EOF'
plugins { id("org.springframework.boot") }
tasks.test { useJUnitPlatform() }
EOF
printf 'plugins { java }\n' >"$tmp/spring-boot-gradle/app/build.gradle.kts"
printf '#!/bin/sh\n' >"$tmp/spring-boot-gradle/gradlew"
run_fixture spring-boot-gradle
shape gradle . java './gradlew --console=plain build'
for evidence in 'gradle wrapper gradlew present' spring-boot junit-platform 'module app'; do has "EVIDENCE: gradle dir=. $evidence"; done
[[ $(grep -c '^DETECTED:' <<<"$out") -eq 1 ]] || fail 'Gradle module detected twice'

cat >"$tmp/spring-boot-maven/pom.xml" <<'EOF'
<project><parent><artifactId>spring-boot-starter-parent</artifactId></parent>
<artifactId>maven-surefire-plugin</artifactId><artifactId>maven-failsafe-plugin</artifactId>
<artifactId>junit-jupiter</artifactId></project>
EOF
printf '#!/bin/sh\n' >"$tmp/spring-boot-maven/mvnw"
run_fixture spring-boot-maven
shape maven . java './mvnw --batch-mode verify'
for evidence in 'maven wrapper mvnw present' spring-boot surefire failsafe junit; do has "EVIDENCE: maven dir=. $evidence"; done

mkdir -p "$tmp/rust-cargo/crates/a"
cat >"$tmp/rust-cargo/Cargo.toml" <<'EOF'
[workspace]
members=["crates/a"]
EOF
printf '[package]\nname="a"\n' >"$tmp/rust-cargo/crates/a/Cargo.toml"
run_fixture rust-cargo
shape cargo . rust 'cargo test --all-targets'
has 'EVIDENCE: cargo dir=. cargo workspace'
has 'EVIDENCE: cargo dir=. module crates/a'
[[ $(grep -c '^DETECTED:' <<<"$out") -eq 1 ]] || fail 'Cargo member detected twice'

mkdir -p "$tmp/js-ts" "$tmp/js-yarn" "$tmp/js-npm" "$tmp/js-jest"
cat >"$tmp/js-ts/package.json" <<'EOF'
{"scripts":{"verify":"vitest run","test":"vitest"},"devDependencies":{"vitest":"*","@playwright/test":"*"}}
EOF
touch "$tmp/js-ts/pnpm-lock.yaml" "$tmp/js-ts/tsconfig.json" "$tmp/js-ts/vitest.config.ts" "$tmp/js-ts/playwright.config.ts"
run_fixture js-ts
shape pnpm . js-ts 'pnpm run verify'
for evidence in typescript vitest playwright 'scripts verify' 'scripts test'; do has "EVIDENCE: pnpm dir=. $evidence"; done
for variant in yarn npm; do
  printf '{"scripts":{"verify":"echo ok"}}\n' >"$tmp/js-$variant/package.json"
  [[ "$variant" == yarn ]] && touch "$tmp/js-yarn/yarn.lock" || touch "$tmp/js-npm/package-lock.json"
  run_fixture "js-$variant"
  shape "$variant" . js-ts "$variant run verify"
  has "EVIDENCE: $variant dir=. scripts verify"
done
printf '{"devDependencies":{"jest":"*"}}\n' >"$tmp/js-jest/package.json"
touch "$tmp/js-jest/jest.config.js"
run_fixture js-jest
shape npm . js-ts 'npm run verify'
has 'EVIDENCE: npm dir=. jest'
has 'EVIDENCE: npm dir=. no lockfile'

mkdir -p "$tmp/custom-unknown"
cat >"$tmp/custom-unknown/Makefile" <<'EOF'
verify:
	@echo ok
EOF
run_fixture custom-unknown
has 'DETECTED: unknown dir=. family=unknown'
has 'EVIDENCE: unknown dir=. Makefile target verify'
has 'NEXT: unknown dir=. explicit commands required: enter every CLAUDE_ISSUE_* value as free text'
mapped="$(printf 'CLAUDE_ISSUE_VERIFY_CMD=make verify\nCLAUDE_ISSUE_FOCUSED_TEST_SYNTAX=make test-one\n' | bash "$resolver" map)"
[[ "$mapped" == $'verify.full=make verify\nverify.focused=make test-one' ]] || fail "unknown explicit commands map: $mapped"

mkdir -p "$tmp/monorepo/services/api" "$tmp/monorepo/web/node_modules/x" "$tmp/monorepo/tools/cli" "$tmp/monorepo/ml"
printf '<project/>\n' >"$tmp/monorepo/services/api/pom.xml"
printf '{}\n' >"$tmp/monorepo/web/package.json"
touch "$tmp/monorepo/web/yarn.lock"
printf '[package]\nname="cli"\n' >"$tmp/monorepo/tools/cli/Cargo.toml"
printf '[project]\ndependencies=["pytest"]\n' >"$tmp/monorepo/ml/pyproject.toml"
printf '{}\n' >"$tmp/monorepo/web/node_modules/x/package.json"
run_fixture monorepo
shape maven services/api java './mvnw --batch-mode verify'
shape yarn web js-ts 'yarn run verify'
shape cargo tools/cli rust 'cargo test --all-targets'
shape pytest ml python 'make verify'
has 'EVIDENCE: maven dir=services/api maven wrapper mvnw missing'
has 'EVIDENCE: pytest dir=ml pytest evidence'
has 'MONOREPO: yes detected=4'
[[ $(grep -c '^DETECTED:' <<<"$out") -eq 4 ]] || fail 'monorepo count differs'
absent 'node_modules'

rc=0; bash "$sp" detect "$tmp/missing" >/dev/null 2>&1 || rc=$?
[[ $rc -eq 64 ]] || fail "missing directory exited $rc"
rc=0; bash "$sp" detect "$tmp/js-ts" extra >/dev/null 2>&1 || rc=$?
[[ $rc -eq 64 ]] || fail "extra argument exited $rc"
printf 'PASS: test-stack-detect.sh\n'
