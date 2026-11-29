#!/usr/bin/env bash
set -euo pipefail
die() { printf "proof: %s\n" "$*" >&2; exit 1; }
[[ $(pwd -P) == /work && ${BASH_SOURCE[0]} == /proof/validate.sh && -f /.dockerenv && $EUID != 0 ]] || die "wrong proof environment"
if [[ $# == 1 ]]; then
  case "$1" in setup|base|candidate) ;; *) die "wrong mode";; esac
  exec /usr/bin/env -i HOME=/work/home PATH=/usr/local/bin:/usr/bin:/bin CI=true NO_COLOR=1 LC_ALL=C.UTF-8 TZ=UTC GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 GIT_NO_LAZY_FETCH=1 /bin/bash /proof/validate.sh clean "$1"
fi
[[ $# == 2 && $1 == clean ]] || die "invalid invocation"
side=$2
case "$side" in setup|base|candidate) ;; *) die "wrong side";; esac
umask 077
pin() { node -p "require(\"/proof/pins.json\")[process.argv[1]]" "$1"; }
base=$(pin base); base_tree=$(pin baseTree); candidate_tree=$(pin candidateTree); tests_tree=$(pin testsTree); release=$(pin release)
validator=packages/gateway-protocol/src/compiled/protocol.generated/predicates.js
export PROTOCOL_SINCE_BASE_SHA="$base" PNPM_CONFIG_STORE_DIR=/work/store PNPM_CONFIG_PACKAGE_IMPORT_METHOD=hardlink PATH="$HOME/tools/node_modules/.bin:$PATH"
check_tree() {
  test "$(git rev-parse HEAD)" = "$base" && test "$(git rev-parse origin/main)" = "$base" && test "$(git write-tree)" = "$1" || die "unexpected source tree for $side"
  git diff --quiet --no-ext-diff --no-textconv --; git diff --cached --check "$base" --
  test -z "$(git ls-files --others --exclude-standard)" || die "untracked source"
}
if [[ $side == setup ]]; then
  mkdir -m 700 "$HOME" /work/source; cd /work/source
  git init -q --template=
  git -c credential.helper= fetch --no-tags --depth=1 https://github.com/openclaw/openclaw.git "$base:refs/remotes/origin/main" "$release:refs/proof/release"
  git checkout -q --detach "$base"; check_tree "$base_tree"
  test "$(git rev-parse "$release:$validator")" = "$(pin validatorBlob)" || die "release provenance mismatch"
  npm install --prefix "$HOME/tools" --no-audit --no-fund pnpm@12.15.0 bun@1.4.4
  pnpm install --frozen-lockfile
  grep -Fxq 'const KNIP_VERSION = "6.40.0";' scripts/deadcode-knip-runner.mts
  pnpm dlx --package knip@6.40.0 knip --version
  node --import ./scripts/tsx.mjs --input-type=module -e 'import {resolveFsSafePackageManifest} from "./scripts/lib/fs-safe-windows-helper-asset.mts";import {prepareWorkerDarwinNativeAssets} from "./scripts/lib/fs-safe-worker-native-assets.mts";await prepareWorkerDarwinNativeAssets(process.cwd(),resolveFsSafePackageManifest(process.cwd()))'
  check_tree "$base_tree"; exit 0
fi
[[ $(ls -1 /sys/class/net) == lo && -d /result && -z $(ls -A /result) ]] || die "unsafe evaluation environment"
export npm_config_offline=true PNPM_CONFIG_OFFLINE=true
cd /work/source; check_tree "$base_tree"
files=(ui/src/app/overlays-update-triage.test.ts ui/src/app/update-confirmation.runtime.test.ts ui/src/pages/config/updates-actions.test.tsx)
git apply --index /proof/tests-only.patch; check_tree "$tests_tree"
test "$(git diff --cached --name-only "$base")" = "$(printf "%s\n" "${files[@]}")"
if [[ $side == candidate ]]; then
  git restore --source="$base" --staged --worktree -- "${files[@]}"; check_tree "$base_tree"
  git apply --index /proof/candidate.patch; check_tree "$candidate_tree"
  git diff --quiet "$tests_tree" "$candidate_tree" -- "${files[@]}"
fi
case_name="does not offer a retry for an explicitly non-retryable rejection"
rc=0
timeout -k 15s 8m pnpm --dir ui test src/pages/config/updates-actions.test.tsx -t "$case_name" --reporter=json --outputFile=/work/regression.json || rc=$?
node --input-type=module -e 'import fs from "node:fs";import assert from "node:assert/strict";const [side,title,rc]=process.argv.slice(1);const red=side==="base";const report=JSON.parse(fs.readFileSync("/work/regression.json"));assert.equal(+rc,red?1:0);assert.equal(report.testResults.length,1);const results=report.testResults[0].assertionResults.filter(r=>r.status==="passed"||r.status==="failed");assert.equal(results.length,1);const result=results[0];assert.equal(result.title,title);assert.equal(result.status,red?"failed":"passed");assert.equal(report.numFailedTests,red?1:0);if(red){const msg=result.failureMessages.join(" ");assert.match(msg,/button[\s\S]*to be undefined/i);assert.match(msg,/updates-actions\.test\.tsx:125:/);}console.log(`${side}: ${result.status} — ${title}`);' "$side" "$case_name" "$rc"
if [[ $side == base ]]; then
  git restore --source="$base" --staged --worktree -- "${files[@]}"; check_tree "$base_tree"
else
  pnpm --dir ui test src/pages/config/updates-actions.test.tsx src/app/update-confirmation.runtime.test.ts
  for file in "${files[@]}"; do time pnpm test "$file" --maxWorkers=1; done
  pnpm --dir ui test src/app/overlays-update-race.test.ts
  pnpm ui:i18n:baseline; check_tree "$candidate_tree"; pnpm ui:i18n:verify
  pnpm check:changed --staged --base origin/main --timed; check_tree "$candidate_tree"
fi
NODE_OPTIONS=--max-old-space-size=8192 pnpm build:ci-artifacts
pnpm ui:build
test -s dist/control-ui/index.html && [[ -s dist/entry.js || -s dist/entry.mjs ]] || die "build missing"
if [[ $side == base ]]; then check_tree "$base_tree"; else check_tree "$candidate_tree"; fi
