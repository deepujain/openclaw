#!/usr/bin/env bash
set -euo pipefail
die() { printf "proof: %s\n" "$*" >&2; exit 1; }
[[ $(pwd -P) == /work && ${BASH_SOURCE[0]} == /proof/validate.sh && -f /.dockerenv && $EUID != 0 ]] || die "wrong proof environment"
if [[ $# == 1 ]]; then
  exec /usr/bin/env -i HOME=/work/home PATH=/usr/local/bin:/usr/bin:/bin CI=true NO_COLOR=1 LC_ALL=C.UTF-8 TZ=UTC GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 GIT_NO_LAZY_FETCH=1 /bin/bash /proof/validate.sh clean "$1"
fi
[[ $# == 2 && $1 == clean ]] || die "invalid invocation"
mode=$2
case "$mode" in setup|preflight|base|candidate|prepare-base|prepare-candidate|browser-base|browser-candidate|built-clean-base|built-clean-candidate|types-candidate|lint-candidate|aggregate-candidate|catalog-candidate|overlay-candidate|format-candidate|lines-candidate|settings-candidate|additional-candidate|knip-base|knip-candidate|source-scope-candidate|i18n-candidate|baseline-candidate) ;; *) die "wrong mode";; esac
side=${mode#checks-}
umask 077
pin() { node -p "require(\"/proof/pins.json\")[process.argv[1]]" "$1"; }
base=$(pin base); base_tree=$(pin baseTree); candidate_tree=$(pin candidateTree); tests_tree=$(pin testsTree); release=$(pin release)
validator=packages/gateway-protocol/src/compiled/protocol.generated/predicates.js
export PROTOCOL_SINCE_BASE_SHA="$base" PNPM_CONFIG_STORE_DIR=/work/store PNPM_CONFIG_PACKAGE_IMPORT_METHOD=hardlink
export COREPACK_HOME="$HOME/corepack" COREPACK_DEFAULT_TO_LATEST=0 COREPACK_ENABLE_DOWNLOAD_PROMPT=0
export PNPM_CONFIG_CACHE_DIR="$HOME/.cache/pnpm" OPENCLAW_BUN_CACHE_ROOT="$HOME/.cache/openclaw-bun"
export OPENCLAW_BUN_PATH="$HOME/tools/bun/bin/bun" PATH="$HOME/bin:$HOME/tools/bun/bin:$PATH"
offline() { export COREPACK_ENABLE_NETWORK=0 npm_config_offline=true PNPM_CONFIG_OFFLINE=true; }
disk_report() { printf "proof: %s disk (%s)\n" "$mode" "$1"; df -h /work /tmp; df -i /work /tmp; }
check_bun() {
  node --import ./scripts/tsx.mjs --input-type=module -e 'import {requirePinnedBun} from "./scripts/lib/pinned-bun.mts"; requirePinnedBun({...process.env, CI:""}, {preparedOnly:true});'
}
check_tree() {
  test "$(git rev-parse HEAD)" = "$base" && test "$(git rev-parse origin/main)" = "$base" && test "$(git write-tree)" = "$1" || die "unexpected source tree for $side"
  git diff --quiet --no-ext-diff --no-textconv --; git diff --cached --check "$base" --
  test -z "$(git ls-files --others --exclude-standard)" || die "untracked source"
}
if [[ $mode == setup ]]; then
  mkdir -m 700 "$HOME" /work/source; cd /work/source
  disk_report "before setup"
  git init -q --template=
  git -c credential.helper= fetch --no-tags --depth=1 https://github.com/openclaw/openclaw.git "$base:refs/remotes/origin/main" "$release:refs/proof/release"
  git checkout -q --detach "$base"; check_tree "$base_tree"
  test "$(git rev-parse "$release:$validator")" = "$(pin validatorBlob)" || die "release provenance mismatch"
  for tool in corepack curl tar unzip shasum; do command -v "$tool" >/dev/null || die "missing setup tool: $tool"; done
  manager=$(node -p 'require("./package.json").packageManager')
  [[ $manager =~ ^pnpm@([0-9]+\.[0-9]+\.[0-9]+)\+sha512\.[0-9a-f]{128}$ ]] || die "expected an integrity-pinned pnpm"
  version=${BASH_REMATCH[1]}
  seeded=$(RUNNER_TEMP="$HOME" node .github/actions/setup-pnpm-store-cache/seed-pnpm-from-image.mjs "$manager")
  [[ $seeded == "$HOME"/openclaw-corepack-* && -d $seeded && ! -e $COREPACK_HOME ]] || die "upstream did not seed the pinned pnpm wrapper and native binary"
  mv -T -- "$seeded" "$COREPACK_HOME"
  mkdir -p "$HOME/bin"
  test "$(command -v pnpm)" = /usr/local/bin/pnpm
  COREPACK_ENABLE_NETWORK=0 corepack prepare "$manager" --activate
  managed_version=$(COREPACK_ENABLE_NETWORK=0 corepack pnpm --version)
  shim_version=$(COREPACK_ENABLE_NETWORK=0 pnpm --version)
  [[ $managed_version == "$version" && $shim_version == "$version" ]] || die "offline pnpm version mismatch"
  /bin/bash scripts/stage-openclaw-bun.sh "$HOME/tools/bun" linux "$(node -p 'process.arch')"
  pnpm install --frozen-lockfile --config.store-dir="$PNPM_CONFIG_STORE_DIR" --config.package-import-method=hardlink
  grep -Fxq 'const KNIP_VERSION = "6.40.0";' scripts/deadcode-knip-runner.mts
  pnpm dlx --package knip@6.40.0 knip --version
  node --import ./scripts/tsx.mjs --input-type=module -e 'import {resolveFsSafePackageManifest} from "./scripts/lib/fs-safe-windows-helper-asset.mts";import {prepareWorkerDarwinNativeAssets} from "./scripts/lib/fs-safe-worker-native-assets.mts";await prepareWorkerDarwinNativeAssets(process.cwd(),resolveFsSafePackageManifest(process.cwd()))'
  offline
  knip_version=$(corepack pnpm dlx --package knip@6.40.0 knip --version)
  [[ $knip_version == 6.40.0 ]] || die "offline Knip version mismatch"
  check_bun
  disk_report "after setup"
  check_tree "$base_tree"; exit 0
fi
[[ $(ls -1 /sys/class/net) == lo && -d /result && ! -L /result && -r /result && -x /result ]] || die "unsafe evaluation environment"
offline
shopt -s nullglob dotglob
entries=(/result/*)
shopt -u nullglob dotglob
(( ${#entries[@]} == 0 )) || die "unexpected result entries"
cd /work/source
if [[ $mode == preflight ]]; then
  check_tree "$base_tree"
  version=12.15.0
  for dir in /work/source /work/source/ui; do
    (
      cd "$dir"
      for cmd in 'pnpm --version' 'corepack pnpm --version' 'pnpm exec corepack pnpm --version'; do
        actual=$(/usr/bin/env -i HOME=/tmp PATH=/usr/local/bin:/usr/bin:/bin CI=true /bin/sh -ec "$cmd")
        [[ $actual == "$version" ]] || die "pristine offline preflight failed: $dir $cmd"
      done
    )
  done
  [[ $(corepack pnpm dlx --package knip@6.40.0 knip --version) == 6.40.0 ]] || die 'offline Knip preflight failed'
  check_bun; check_tree "$base_tree"
  printf 'pristine offline preflight: tree=%s pnpm=%s\n' "$base_tree" "$version"; exit 0
fi
case "$mode" in
  base|candidate) ;; # Witness legs have their own exact-tree/overlay transitions below.
  *)
    side=${mode##*-}; gate=${mode%-*}
    expected=$base_tree
    if [[ $side == candidate ]]; then
      expected=$candidate_tree
    else
      [[ $side == base ]] || die 'unexpected gate side'
    fi
    if [[ $gate == prepare ]]; then
      check_tree "$base_tree"
      if [[ $side == candidate ]]; then git apply --index /proof/candidate.patch; fi
      check_tree "$expected"; exit 0
    fi
    check_tree "$expected"
    if [[ $gate == built-clean ]]; then exit 0; fi
    check_bun
    printf 'proof: gate=%s side=%s tree=%s\n' "$gate" "$side" "$expected"
    rc=0
    case "$gate" in
      types) pnpm tsgo:ui ;;
      lint)
        mapfile -t files < <(node -p 'require("/proof/pins.json").lintPaths.join(String.fromCharCode(10))')
        (( ${#files[@]} > 0 )) || die 'no repaired files'
        node scripts/run-oxlint.mjs --tsconfig config/tsconfig/oxlint.core.json "${files[@]}" ;;
      aggregate)
        PROOF_CACHED_GATE=aggregate PROOF_CACHED_TREE="$expected" pnpm --dir ui test src/app/update-confirmation-admission.runtime.test.ts src/app/update-confirmation.runtime.test.ts src/pages/config/updates-actions.test.tsx \
          --reporter=default --reporter=/proof/cached-guidance.mjs
        test -s /work/aggregate-cached-0.json; cat /work/aggregate-cached-0.json; printf '\n' ;;
      overlay)
        file=src/app/overlays-update-race.test.ts
        test ! -e /work/overlay.json || die 'stale overlay report'
        pnpm --dir ui test "$file" --reporter=default --reporter=json --outputFile=/work/overlay.json
        node --input-type=module -e '
          import assert from "node:assert/strict"; import {readFileSync} from "node:fs";
          const {testResults, success} = JSON.parse(readFileSync("/work/overlay.json", "utf8"));
          assert.equal(success, true); assert.equal(testResults.length, 1);
          assert.equal(testResults[0].name, `/work/source/ui/${process.argv[1]}`);
          for (const status of ["running","succeeded"]) {
            for (const result of ["missing","error"]) {
              const title = "keeps the observed " + status + " receipt when an older targeted read returns " + result;
              assert.deepEqual(testResults[0].assertionResults.filter(row => row.title === title).map(row => row.status), ["passed"], title);
              console.log("candidate: passed — " + title);
            }
          }
          for (const lost of ["admin scope", "update.run advertisement"]) {
            const title = `does not send an update after the config-write barrier loses its ${lost}`;
            assert.deepEqual(testResults[0].assertionResults.filter(row => row.title === title).map(row => row.status), ["passed"], title);
            console.log(`candidate: passed — ${title}`);
          }' "$file" ;;
      catalog)
        test "$(git rev-parse :ui/src/i18n/.i18n/catalog-fallbacks.json)" = "$(pin catalogBlob)"
        test "$(git rev-parse :scripts/control-ui-i18n-verify.ts)" = "$(pin catalogGeneratorBlob)" ;;
      source-scope)
        git diff --cached --name-only --no-renames -z "$base" -- | node --input-type=module -e '
          import assert from "node:assert/strict";
          import {readFileSync} from "node:fs";
          import {assertControlUiGeneratedArtifactsIsolated, shouldStrictControlUiI18n} from "./scripts/ci-changed-scope.mjs";
          const paths = readFileSync(0, "utf8").split("\0").filter(Boolean);
          assert.ok(paths.length); assertControlUiGeneratedArtifactsIsolated(paths);
          assert.equal(shouldStrictControlUiI18n(paths), false, "not a source-only diff");' ;;
      baseline) pnpm ui:i18n:baseline || rc=$? ;;
      i18n) pnpm ui:i18n:verify || rc=$? ;;
      format)
        mapfile -t paths < <(node -p 'require("/proof/pins.json").changedPaths.join(String.fromCharCode(10))')
        (( ${#paths[@]} > 0 )) || die 'no changed paths'
        pnpm format:check --no-error-on-unmatched-pattern -- "${paths[@]}" ;;
      lines)
        pnpm check:line-cap-ratchet --staged --base origin/main
        pnpm check:max-lines-ratchet --staged --base origin/main
        pnpm check:test-lines-ratchet --staged --base origin/main ;;
      settings)
        pnpm check:control-ui-setting-ids
        pnpm check:control-ui-controllers ;;
      additional)
        mapfile -t suites < <(node -p 'require("/proof/pins.json").additionalTests.join(String.fromCharCode(10))')
        (( ${#suites[@]} > 0 )) || die 'no scoped tests'
        PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH=/usr/bin/chromium pnpm --dir ui test "${suites[@]}" ;;
      knip)
        printf 'KNIP_BEGIN side=%s tree=%s\n' "$side" "$expected"
        timeout -k 15s 12m node --import tsx scripts/check-deadcode-exports.mts 2>&1 || rc=$?
        check_tree "$expected"
        printf 'KNIP_END side=%s tree=%s rc=%d\n' "$side" "$expected" "$rc"
        exit "$rc" ;;
      browser)
        disk_report 'before builds'
        NODE_OPTIONS=--max-old-space-size=8192 pnpm build:ci-artifacts
        test -s dist/control-ui/index.html && [[ -s dist/entry.js || -s dist/entry.mjs ]] || die 'build missing' ;;
      *) die 'unexpected independent gate' ;;
    esac
    check_tree "$expected"; exit "$rc" ;;
esac
# Inside validate.sh's existing offline, non-root sandbox, after setup/checks-mode dispatch.
if [[ $side == candidate ]]; then check_tree "$candidate_tree"; else check_tree "$base_tree"; fi
test ! -e /work/verified-race.json
mapfile -t files < <(node -p 'Object.keys(require("/proof/pins.json").testBlobs).join("\n")')
(( ${#files[@]} > 0 )) || die 'no changed test files'
case "$side" in
  base) git apply --index /proof/tests-only.patch; race_tree=$tests_tree ;;
  candidate) race_tree=$candidate_tree ;;
  *) die 'unexpected race side' ;;
esac
check_tree "$race_tree"
for file in "${files[@]}"; do
  expected=$(node -p 'require("/proof/pins.json").testBlobs[process.argv[1]]' "$file")
  test "$(git rev-parse ":$file")" = "$expected" || die "wrong final test blob: $file"
done
rc=0
PROOF_RACE_SIDE="$side" PROOF_RACE_TREE="$race_tree" timeout -k 15s 8m pnpm --dir ui test \
  src/app/update-confirmation-admission.runtime.test.ts -t 'keeps another operator’s failed row in Settings, not the initiating dialog: (close before acceptance|wait for the accepted run)$' \
  --reporter=default --reporter=/proof/race-reporter.mjs || rc=$?
if [[ $side == candidate ]]; then test "$rc" -eq 0; else test "$rc" -eq 1; fi
test -s /work/verified-race.json || die 'no qualified race receipt (setup/selector/unexpected failure is not red)'
cat /work/verified-race.json; printf '\n'
check_tree "$race_tree"

policy_case="replaces the Gateway update action with host instructions until ownership clears"
rc=0
timeout -k 15s 8m pnpm --dir ui test src/pages/config/updates-actions.test.tsx -t "$policy_case" --reporter=json --outputFile=/work/owner-switch.json || rc=$?
node /proof/check-policy.mjs "$side" "$policy_case" "$rc"
case_name="does not offer a retry for an explicitly non-retryable rejection"
other_run_case="keeps a refused Gateway action separate from a historical failed run"
rc=0
timeout -k 15s 8m pnpm --dir ui test src/pages/config/updates-actions.test.tsx -t "$case_name" --reporter=json --outputFile=/work/regression.json || rc=$?
node --input-type=module -e 'import fs from "node:fs";import assert from "node:assert/strict";const [side,title,rc]=process.argv.slice(1);const red=side==="base";const report=JSON.parse(fs.readFileSync("/work/regression.json"));assert.equal(+rc,red?1:0);assert.equal(report.testResults.length,1);const results=report.testResults[0].assertionResults.filter(r=>r.status==="passed"||r.status==="failed");assert.equal(results.length,1);const result=results[0];assert.equal(result.title,title);assert.equal(result.status,red?"failed":"passed");assert.equal(report.numFailedTests,red?1:0);if(red){const msg=result.failureMessages.join(" ");assert.match(msg,/button[\s\S]*to be undefined/i);assert.match(msg,/updates-actions\.test\.tsx:126:/);}console.log(`${side}: ${result.status} — ${title}`);' "$side" "$case_name" "$rc"
rc=0
timeout -k 15s 8m pnpm --dir ui test src/pages/config/updates-actions.test.tsx -t "$other_run_case" --reporter=json --outputFile=/work/other-run.json || rc=$?
node /proof/check-other-run.mjs "$side" "$other_run_case" "$rc"
if [[ $side == base ]]; then git apply -R --index /proof/tests-only.patch; check_tree "$base_tree"; else check_tree "$candidate_tree"; fi
