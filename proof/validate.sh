#!/usr/bin/env bash
set -euo pipefail

die() { printf 'proof: %s\n' "$*" >&2; exit 1; }
[[ $(pwd -P) == /work && ${BASH_SOURCE[0]} == /proof/validate.sh && -f /.dockerenv && $EUID != 0 ]] ||
  die 'run only in the disposable, unprivileged proof container'
if [[ $# == 1 && ( $1 == setup || $1 == base || $1 == previous || $1 == candidate ) ]]; then
  exec /usr/bin/env -i HOME=/work/home PATH=/usr/local/bin:/usr/bin:/bin CI=true NO_COLOR=1 \
    LC_ALL=C.UTF-8 GIT_TERMINAL_PROMPT=0 GIT_NO_LAZY_FETCH=1 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
    /bin/bash /proof/validate.sh --clean-env "$1"
fi
[[ $# == 2 && $1 == --clean-env && ( $2 == setup || $2 == base || $2 == previous || $2 == candidate ) ]] || die 'invalid proof stage'
side=$2
umask 077
validator=packages/gateway-protocol/src/compiled/protocol.generated/predicates.js
updates=ui/src/pages/config/updates.test.ts

declare -A pins=()
while IFS= read -r line || [[ -n $line ]]; do
  [[ $line =~ ^(BASE_SHA|HEAD_SHA|SOURCE_TREE)=([0-9a-f]{40})$ ||
     $line =~ ^(SOURCE_SHA256|REGRESSION_SHA256)=([0-9a-f]{64})$ ]] || die 'invalid literal in pins.env'
  key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
  [[ ! ${pins[$key]+present} ]] || die "duplicate pin: $key"
  pins[$key]=$value
done < /proof/pins.env
[[ ${#pins[@]} == 5 ]] || die 'incomplete pins.env'
base=${pins[BASE_SHA]} head=${pins[HEAD_SHA]} previous=${pins[SOURCE_TREE]}
[[ $base == a736683d51e0b676d3c91a4684cb301ec944daaf ]] || die 'unexpected base commit'
printf '%s  %s\n' "${pins[SOURCE_SHA256]}" /proof/source.patch \
  "${pins[REGRESSION_SHA256]}" /proof/regression.patch | sha256sum --check --strict -

export PROTOCOL_SINCE_BASE_SHA="$base" PNPM_CONFIG_STORE_DIR=/work/store PNPM_CONFIG_PACKAGE_IMPORT_METHOD=hardlink
export PATH="$HOME/tools/node_modules/.bin:$PATH"
if [[ $side == setup ]]; then
  mkdir -m 700 /work/home /work/source
  cd /work/source
  git init -q
  git -c credential.helper= fetch --no-tags --depth=1 https://github.com/openclaw/openclaw.git "$base"
  [[ $(git rev-parse FETCH_HEAD) == "$base" ]] || die 'base fetch mismatch'
  git checkout -q --detach "$base"
  npm install --prefix "$HOME/tools" --no-audit --no-fund pnpm@12.15.0 bun@1.4.4
  node --version; pnpm --version
  pnpm install --frozen-lockfile
  grep -Fxq 'const KNIP_VERSION = "6.40.0";' scripts/deadcode-knip-runner.mts || die 'export scanner version changed'
  pnpm dlx --package knip@6.40.0 knip --version
  node --import ./scripts/tsx.mjs --input-type=module - <<'NATIVE'
import assert from 'node:assert/strict';
import {resolveFsSafePackageManifest} from './scripts/lib/fs-safe-windows-helper-asset.mts';
import {prepareWorkerDarwinNativeAssets} from './scripts/lib/fs-safe-worker-native-assets.mts';
const root = process.cwd();
const assets = await prepareWorkerDarwinNativeAssets(root, resolveFsSafePackageManifest(root));
assert.deepEqual(assets.map(asset => asset.fileName).sort(), ['fs-safe-darwin-arm64.node', 'fs-safe-darwin-x64.node']);
NATIVE
  exit
fi
[[ $(ls -1 /sys/class/net) == lo ]] || die 'product evaluation requires --network none'
[[ -d /result && -z $(ls -A /result) ]] || die 'expected an empty result mount'
cd /work/source
source_tree=$(python3 -I /proof/round2.py source)
base_tree=$(git rev-parse "$base^{tree}")
git apply --index /proof/regression.patch
[[ $(git diff --cached --name-status --no-renames "$base") == $'M\t'"$updates" ]] || die 'regression patch must modify only updates.test.ts'
regression_blob=$(git rev-parse ":$updates")
git restore --source="$base" --staged --worktree -- "$updates"

check_tree() {
  [[ $(git write-tree) == "$1" && $(git rev-parse HEAD) == "$base" ]] || die 'index or checkout changed'
  git diff --exit-code --
  git diff --cached --check "$base"
  local untracked
  untracked=$(git ls-files --others --exclude-standard)
  [[ -z $untracked ]] || die "unexpected untracked source: $untracked"
}
check_tree "$base_tree"
tree=$base_tree
if [[ $side != base ]]; then
  git apply --index /proof/source.patch
  check_tree "$previous"
  [[ $(git diff --cached --name-only --no-renames "$base" | wc -l) -eq 20 ]] || die 'expected the 20-file base diff'
  [[ $(git rev-parse ":$updates") == "$regression_blob" ]] || die 'candidate and regression tests differ'
  git diff --cached --exit-code "$base" -- "$validator"
  git apply --index /proof/round2.patch
  check_tree "$source_tree"
  [[ $(git diff --name-only --no-renames "$base" "$source_tree" | wc -l) -eq 21 ]] || die 'expected a 21-file candidate source diff'
  git diff --exit-code "$previous" "$source_tree" -- "$validator"
  input_tree=$source_tree
  if [[ $side == previous ]]; then
    git read-tree --reset -u "$previous"
    input_tree=$previous
    check_tree "$input_tree"
  fi
  pnpm gateway:validators:gen
  [[ $(git diff --name-only) == "$validator" ]] || die 'expected only the generated predicates to change'
  git add -- "$validator"
  tree=$(git write-tree)
  blob=$(git rev-parse ":$validator")
  [[ $blob != "$(git rev-parse "$base:$validator")" ]] || die 'validator bytes unchanged'
  (
    export GIT_INDEX_FILE=/work/projection.index
    git read-tree "$tree"
    git ls-tree "$base" -- "$validator" | git update-index --index-info
    [[ $(git write-tree) == "$input_tree" ]] || die 'generated tree does not project to input tree'
  )
  pnpm gateway:validators:check
  check_tree "$tree"
  if [[ $side == previous ]]; then
    python3 -I /proof/round2.py files > /work/round2-files
    mapfile -t overlays < /work/round2-files
    git restore --source="$source_tree" --staged --worktree -- "${overlays[@]}"
  fi
  tested_tree=$(git write-tree)
  check_tree "$tested_tree"
  python3 -I /proof/round2.py run "$side" "$tree" "$tested_tree"
  check_tree "$tested_tree"
  if [[ $side == previous ]]; then exit 0; fi
  git cat-file blob "$blob" > /result/predicates.js
  cmp -- "$validator" /result/predicates.js
  (cd /result && sha256sum predicates.js > SHA256SUMS)
  printf 'base=%s\nhead=%s\nsource_tree=%s\ntree=%s\nblob=%s\n' \
    "$base" "$head" "$source_tree" "$tree" "$blob" > /result/tree.txt
fi

cat > /work/ownership-reporter.mjs <<'REPORTER'
import {writeFileSync} from 'node:fs';
export default class OwnershipReporter {
  onTestRunEnd(modules, unhandled, reason) {
    const evidence = modules.map(file => ({
      path: file.moduleId,
      suiteErrors: [file, ...file.children.allSuites()].flatMap(suite => Array.from(suite.errors(), error => error.message)),
      tests: [...file.children.allTests()].map(test => ({
        name: test.name, state: test.result().state,
        hooks: Object.values(test.task.result?.hooks ?? {}),
        errors: (test.result().errors ?? []).map(({name, message}) => ({name, message})),
      })),
    }));
    writeFileSync('/work/ownership.json', JSON.stringify({reason, unhandled: unhandled.length, evidence}), {flag:'wx'});
  }
}
REPORTER
if [[ $side == base ]]; then
  git apply --index /proof/regression.patch
fi
[[ $(git hash-object "$updates") == "$regression_blob" ]] || die 'not running the pinned regression bytes'
status=0
pnpm test "$updates" --maxWorkers=1 --reporter=default --reporter=/work/ownership-reporter.mjs || status=$?
python3 -I - "$side" "$status" "$updates" <<'REGRESSION'
import json, sys
from pathlib import Path
side, status, path = sys.argv[1:]
red = side == 'base'
run = json.loads(Path('/work/ownership.json').read_text())
suite, = run['evidence']
assert int(status) == int(red) and run['reason'] == ('failed' if red else 'passed'), (status, run['reason'])
assert run['unhandled'] == 0 and suite['path'] == str(Path(path).resolve()) and not suite['suiteErrors'], suite['suiteErrors']
titles = {f"shows the owning app's guidance instead of a Gateway update action (previous failure: {flag})" for flag in ('false', 'true')}
tests = suite['tests']
assert sorted(test['name'] for test in tests if test['name'] in titles) == sorted(titles), 'missing or duplicate ownership case'
for test in tests:
    assert all(hook == 'pass' for hook in test['hooks']), test
    if red and test['name'] in titles:
        assert test['state'] == 'failed', test
        error, = test['errors']
        assert error['name'] == 'AssertionError' and error['message'].startswith('expected ') and "to contain 'Managed by OpenClaw.app'" in error['message'], test
        if test['name'].endswith('false)'):
            assert 'Update status unavailable' in error['message'], test
        print('Expected base assertion:', test['name'], error['message'])
    else:
        assert test['state'] == 'passed' and not test['errors'], test
REGRESSION
if [[ $side == base ]]; then
  git restore --source="$base" --staged --worktree -- "$updates"
else
  git diff --cached --name-only --no-renames "$base" -- '*.test.ts' '*.test.tsx' > /work/touched-tests
  python3 -I /proof/round2.py files > /work/round2-files
  while IFS= read -r file; do
    if [[ $file == "$updates" ]] || grep -Fxq -- "$file" /work/round2-files; then continue; fi
    pnpm test "$file" --maxWorkers=1
  done < /work/touched-tests
fi
check_tree "$tree"

node --import ./scripts/tsx.mjs --input-type=module - "$side" <<'VALIDATOR'
import assert from 'node:assert/strict';
import {isUpdateStatusResult} from './packages/gateway-protocol/src/compiled/protocol.generated/predicates.js';
import {validateUpdateStatusResult} from './packages/gateway-protocol/src/index.js';
const host = {owner:'macos-app', displayName:'OpenClaw.app', updateHint:'Update OpenClaw.app to update this Gateway.'};
const reply = {sentinel:null, updateAvailable:null, schedule:{channel:'stable', autoEnabled:false, install:{kind:'host', host}}};
assert.equal(isUpdateStatusResult(reply), process.argv[2] === 'candidate');
assert.equal(validateUpdateStatusResult(reply), process.argv[2] === 'candidate', 'public validator: valid host schedule');
host.owner = 'unknown-owner';
assert.equal(isUpdateStatusResult(reply), false);
assert.equal(validateUpdateStatusResult(reply), false, 'public validator: invalid owner');
VALIDATOR

scan=/result/exports-$side
status=0
pnpm deadcode:exports > /work/exports.stdout 2> "$scan.stderr" || status=$?
printf '%d\n' "$status" > "$scan.exit"
python3 -I - "$side" "$tree" "$scan" "$status" <<'SCAN'
import json, re, sys
from pathlib import Path
side, tree, prefix, code = sys.argv[1:]
stdout = Path('/work/exports.stdout').read_text(errors='replace')
stderr = Path(prefix + '.stderr').read_text(errors='replace')
text = re.sub(r'\x1b\[[0-9;]*m', '', stdout + '\n' + stderr)
scans = {}
for scope in ('production', 'full-tree', 'script'):
    name = scope + ' unused-export scan'
    clean = re.findall(r'^\[deadcode\] Knip ' + re.escape(name) + r' passed with 0 entries\.$', text, re.M)
    findings = re.findall(r'^' + re.escape(name) + r':\nUnused exports are not allowed:\n((?:  [^\n]+: [^\n]+\n)+)Delete the exports or model their real production consumers in Knip\.$', text, re.M)
    failed = re.search(r'^deadcode ' + re.escape(name) + r'\b', text, re.M)
    outcome = 'scan_failure' if failed or len(clean) + len(findings) != 1 else 'findings' if findings else 'clean'
    scans[name] = {'outcome': outcome, 'entries': [row.strip() for row in findings[0].splitlines()] if findings else []}
states = {result['outcome'] for result in scans.values()}
outcome = 'findings' if 'findings' in states else 'clean'
if 'scan_failure' in states or int(code) != int(outcome == 'findings'):
    outcome = 'scan_failure'
report = {'side': side, 'tree': tree, 'command': 'pnpm deadcode:exports', 'exit': int(code), 'outcome': outcome, 'scans': scans, 'stdout': stdout}
Path(prefix + '.json').write_text(json.dumps(report, ensure_ascii=True, indent=2) + '\n')
print(f'{side} exports: {outcome} (exit {code}); compare paired evidence manually')
if outcome == 'scan_failure':
    sys.exit('incomplete or failed export scan; see stdout in report and raw stderr')
SCAN

check_tree "$tree"
printf 'Building %s tree %s on detached base %s\n' "$side" "$tree" "$base"
NODE_OPTIONS=--max-old-space-size=8192 pnpm build:ci-artifacts
pnpm ui:build
[[ -s openclaw.mjs && -s dist/control-ui/index.html && ( -s dist/entry.js || -s dist/entry.mjs ) ]] || die 'missing built browser-proof inputs'
check_tree "$tree"
