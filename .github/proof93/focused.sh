#!/bin/bash
set -euo pipefail
umask 077
case ${1:-}/${2:-} in prepare/ts|prepare/swift|prepare/lookup|install/ts|install/swift|install/lookup|test/ts|test/swift|before/lookup|test/lookup) mode=$1; lane=$2;; *) exit 2;; esac
[[ $# == 2 && $RUNNER_ENVIRONMENT/$RUNNER_OS == github-hosted/macOS && $(uname -sm) == 'Darwin arm64' ]]
[[ $HOME == "$WORK/$mode-home" && $TMPDIR == "$WORK/$mode-tmp/" ]]
base=3f17289415e23fd525c0c6f6ed43dde3fb704a56
tree=93a061b3a2d93ef95979bdfb8f9866207ccd0a34
ts_files=(
  src/cli/daemon-cli/install.definition-repair.test.ts src/cli/daemon-cli/install.test.ts
  src/cli/daemon-cli/lifecycle-core.test.ts src/cli/daemon-cli/lifecycle.test.ts
  src/cli/run-main-service-installation.test.ts src/commands/doctor-gateway-legacy-services.test.ts
  src/commands/doctor-maintenance.service-inspection.test.ts src/daemon/launchd-install-authority.test.ts
  src/daemon/launchd-plist.native.test.ts src/daemon/launchd-service-membership.test.ts
)
suites=(ClientCredentialStartupTests GatewayProcessManagerTests GatewayServiceRuntimeTests GatewayStoppedServicePublicationTests StaleGatewayServiceReplacementTests)
tools=$SEED/tools
logs=$WORK/$mode-logs
mkdir "$logs"
export CI=true LANG=en_US.UTF-8 npm_config_userconfig=/dev/null npm_config_globalconfig=/dev/null
blocked() { printf 'BLOCKED lane=%s phase=%s; no test result for this phase\n' "$lane" "$1"; exit 2; }
provision() (
  set -eu
  cd "$tools" || exit 2
  archive=node-v24.22.1-darwin-arm64.tar.gz
  url=https://nodejs.org/dist/v24.22.1
  get() { curl -qfsSL --retry 2 --proto '=https' --proto-redir '=https' "$1" -o "$2"; }
  get "$url/$archive" "$archive" || exit 2
  get "$url/SHASUMS256.txt" sums || exit 2
  awk -v name="$archive" '$2==name {print; count++} END{exit count!=1}' sums > node.check || exit 2
  shasum -a 256 -c node.check && tar -xzf "$archive" || exit 2
  export PATH="$tools/node-v24.22.1-darwin-arm64/bin:$PATH"
  get https://registry.npmjs.org/pnpm/-/pnpm-12.15.0.tgz pnpm.tgz || exit 2
  [[ $(shasum -a 512 < pnpm.tgz | cut -d' ' -f1) == b3951d6d6ff4a9f13dc7cf56cd28d2b8eb37dbcc9c68e52e1e1191873ea9f82a017287ab50baadc5ccc494f036c67c0e47eb13608c2fa36f47711b61ea128e61 ]] || exit 2
  npm install --prefix "$tools" --no-audit --no-fund --registry=https://registry.npmjs.org ./pnpm.tgz bun@1.4.4
)
if [[ $mode == prepare ]]; then
  [[ $(pwd -P) == "$WORK/base" ]]
  mkdir "$tools"
  provision > "$logs/tool-setup" 2>&1 || blocked tool-download-or-install
elif [[ $mode == install ]]; then
  [[ $(pwd -P) == "$CANDIDATE" && $(git rev-parse HEAD) == "$base" ]]
  git diff-files --quiet --
  [[ -z $(git ls-files --others) ]]
  printf '%s\n' "${ts_files[@]}" > "$WORK/tests.expected"
  printf 'apps/macos/Tests/OpenClawIPCTests/%s.swift\n' "${suites[@]}" >> "$WORK/tests.expected"
  sort -o "$WORK/tests.expected" "$WORK/tests.expected"
  git diff --name-only "$base" "$tree" -- '*.test.ts' '*.spec.ts' 'apps/macos/Tests/**/*.swift' > "$WORK/tests.actual"
  cmp -s "$WORK/tests.expected" "$WORK/tests.actual"
elif [[ $mode == before ]]; then
  [[ $(pwd -P) == "$WORK/base" ]]
else
  [[ $(pwd -P) == "$CANDIDATE" ]]
fi
export PATH="$tools/node_modules/.bin:$tools/node-v24.22.1-darwin-arm64/bin:$PATH"
[[ $(node -v) == v24.22.1 && $(pnpm -v) == 12.15.0 && $(bun -v) == 1.4.4 ]] || blocked tool-versions
printf 'TOOLS node=24.22.1 pnpm=12.15.0 bun=1.4.4\n'
if [[ $mode == prepare ]]; then
  pnpm fetch --frozen-lockfile --store-dir "$WORK/store" > "$logs/fetch" 2>&1 || blocked frozen-fetch
  if [[ $lane == swift ]]; then
    xcrun swift package --package-path apps/macos --scratch-path "$WORK/swift-build" resolve --force-resolved-versions > "$logs/swift-resolve" 2>&1 || blocked swift-resolve
  fi
  exit 0
fi
if [[ $mode != test ]]; then
  cp -R "$SEED/store" "$WORK/store" > "$logs/copy-store" 2>&1 || blocked private-store
  pnpm install --offline --frozen-lockfile --store-dir "$WORK/store" > "$logs/dependencies" 2>&1 || blocked offline-frozen-dependencies
  if [[ $mode == install ]]; then exit 0; fi
fi
failed=0
if [[ $lane == lookup ]]; then
  mkdir "$WORK/empty"
  side=after; want=0; outcome='GREEN native=113 adapter_absent=true adapter_ENOENT=false reader=absent'
  if [[ $mode == before ]]; then side=before; want=40; outcome='RED native=113 adapter_absent=false adapter_ENOENT=true reader=refused'; fi
  rc=0
  TSX_TSCONFIG_PATH="$PWD/tsconfig.json" node --import tsx --input-type=module - "$side" "$LABEL" "$WORK/empty" < "$DRIVERS/lookup.mjs" > "$logs/lookup" 2> "$logs/lookup.err" || rc=$?
  [[ $rc == "$want" && $(cat "$logs/lookup") == "LOOKUP $side $outcome" ]] || blocked lookup-control-or-observation
elif [[ $lane == ts ]]; then
  recovery=src/infra/update-managed-service-handoff-native-lifecycle.test.ts
  for file in "${ts_files[@]}" "$recovery"; do
    receipt="$logs/${file##*/}.json"
    title='restores launchd synchronously outside the configured service'
    options=(); if [[ $file == "$recovery" ]]; then options+=("--testNamePattern=(^| )$title$"); fi
    if ! pnpm test "$file" ${options[@]+"${options[@]}"} --maxWorkers=1 --includeTaskLocation --reporter=json --outputFile="$receipt" > "$logs/${file##*/}.raw" 2>&1; then
      printf 'NOT-PASSED file=%s invocation-nonzero (not a regression diagnosis)\n' "$file"; failed=1; continue
    fi
    if ! /usr/bin/python3 -IB - "$receipt" "$file" "$recovery" "$title" 2>"$logs/reader.err" <<'PY'
import json, os, sys
receipt, filename, recovery, title = sys.argv[1:]
with open(receipt) as stream:
    report = json.load(stream)
row, = report['testResults']
assert report['success'] is True and os.path.realpath(row['name']) == os.path.realpath(filename)
cases = row['assertionResults']
if filename == recovery:
    cases = [case for case in cases if case['status'] not in ('skipped', 'pending', 'todo', 'disabled')]
    assert len(cases) == 1 and cases[0]['title'] == title
assert cases and all(case['status'] == 'passed' for case in cases)
titles = [case['title'] for case in cases]
required = {
    'install.definition-repair.test.ts': ['checks stopped app capture before install: '+value for value in ('current','stale')] + ['binds wrapped rollback through registered gateway start: '+value for value in ('unchanged shell wrapper','unchanged direct wrapper','changed state dir','bare plist digest with changed state dir','changed wrapper','missing environment','missing wrapper')],
    'install.test.ts': ['passes stopped replacement custody without dropping the runtime pin fence','refuses an imported stopped replacement on another platform'],
    'run-main-service-installation.test.ts': ['rechecks '+value+' sidecars and runtime for Doctor' for value in ('inline','wrapped')],
    'launchd-install-authority.test.ts': ['installs only into the captured, empty GUI slot: '+value for value in ('inline environment edited','inline environment edited during staged read','inline wrapper created','inline wrapper created during publication check','inline environment unchanged','inline wrapper unchanged')],
    'launchd-service-membership.test.ts': ['stops only the captured app definition: '+value for value in ('matching','matching wrapped','changed environment','changed wrapper','plist-only wrapped digest')] + ['bounds the '+value+' read by the supplied deadline when launchctl blocks' for value in ('runtime','enabled')],
}.get(os.path.basename(filename), [])
assert all(titles.count(case) == 1 for case in required)
print('TS file=%s passed=%d named_checks=%d' % (filename, len(cases), len(required) + int(filename == recovery)))
PY
    then printf 'INCONCLUSIVE file=%s missing or inconsistent receipt\n' "$file"; failed=1; fi
  done
else
  cp -R "$SEED/swift-build" "$WORK/swift-build" > "$logs/copy-swift" 2>&1 || blocked private-swift-dependencies
  node scripts/prepare-apple-mermaid.mjs > "$logs/apple-assets" 2>&1 || blocked apple-assets
  args=(--package-path apps/macos --scratch-path "$WORK/swift-build" --build-system native --enable-code-coverage --disable-index-store -Xswiftc -gline-tables-only --disable-automatic-resolution --skip-update)
  xcrun swift build "${args[@]}" --build-tests > "$logs/swift-build" 2>&1 || blocked swift-build-tests
  for suite in "${suites[@]}"; do
    if ! xcrun swift test "${args[@]}" --skip-build --filter "$suite" --event-stream-version 6.3 --event-stream-output-path "$logs/$suite.jsonl" > "$logs/$suite.raw" 2>&1; then
      printf 'NOT-PASSED suite=%s invocation-nonzero (not a regression diagnosis)\n' "$suite"; failed=1; continue
    fi
    if ! /usr/bin/python3 -IB - "$logs/$suite.jsonl" "$suite" 2>"$logs/reader.err" <<'PY'
import json, sys
filename, suite = sys.argv[1:]
functions, started, ended = set(), set(), set()
phases = []
with open(filename) as stream:
    for line in stream:
        record = json.loads(line)
        if record['kind'] not in ('event','test'): continue
        assert record['version'] == '6.3.0'
        payload = record['payload']; kind = payload['kind']
        if record['kind'] == 'test' and kind == 'function' and suite+'/' in payload['id']:
            functions.add(payload['id'])
        if record['kind'] != 'event': continue
        ident = payload.get('testID')
        if kind in ('runStarted','runEnded'): phases.append(kind)
        if kind == 'testStarted' and ident in functions: started.add(ident)
        if kind == 'testEnded' and ident in started: ended.add(ident)
        assert not (ident in functions and kind in ('testSkipped','testCancelled'))
assert phases == ['runStarted','runEnded'] and functions and ended == functions
print('SWIFT suite=%s completed_functions=%d' % (suite, len(ended)))
PY
    then printf 'INCONCLUSIVE suite=%s missing or inconsistent receipt\n' "$suite"; failed=1; fi
  done
fi
exit "$failed"
