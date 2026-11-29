#!/bin/bash
set -euo pipefail
umask 077

die() { printf 'native: %s\n' "$*" >&2; exit 1; }
: "${BASE:?}" "${SIM_UDID:?}" "${DEVELOPER_DIR:?}" "${RUNNER_TEMP:?}" "${TMPDIR:?}" "${HOME:?}"
head=ec2a608bc7564a78d4fa85e4d8eb78ad3ff4c6c9
[[ $BASE == b48c45ff402a317308a02c6bc5c214f3468a7562 && $(git rev-parse HEAD) == "$head" ]] || die 'unexpected revision'
[[ $(uname -s)/$(uname -m) == Darwin/arm64 ]] || die 'requires an arm64 Mac'
manager=apps/ios/Sources/Voice/TalkModeManager.swift
tests=apps/ios/Tests/TalkModeConfigParsingTests.swift
suite=OpenClawTests/TalkConfigRefreshTests
method='a native turn resuming on a realtime route retires its silence monitor first'
git diff --quiet --no-ext-diff "$BASE" "$head" -- . ":(exclude)$manager" ":(exclude)$tests" || die 'unexpected base/head diff'

work=$(mktemp -d "$RUNNER_TEMP/native-ec2a608.XXXXXX")
printf 'Native simulator proof: %s\n' "$work"
mkdir "$work/src" "$work/results"
git -c tar.umask=0022 archive "$head" | tar -xf - -C "$work/src"
git cat-file blob "$head:$tests" > "$work/test.swift"
git cat-file blob "$head:$manager" > "$work/head.swift"
git cat-file blob "$BASE:$manager" > "$work/base.swift"
cd "$work/src"
export GIT_CEILING_DIRECTORIES="$work"
cmp "$manager" "$work/head.swift"
python3 -I - "$work" <<'PY'
import sys
from pathlib import Path

work = Path(sys.argv[1])
base = (work / 'base.swift').read_bytes()
head = (work / 'head.swift').read_bytes()
anchor = b'    func _test_activePushToTalkCaptureId() -> String? {'
accessor = b'    func _test_hasSilenceMonitor() -> Bool {\n        self.silenceTask != nil\n    }\n\n'
branch = b'        if self.runtimeRoute.usesRealtime, !bypassRealtime {\n'
start = b'            let realtimeStart = self.runtimeRoute == .realtimeRelay\n'
if (base.count(anchor) != 1 or b'_test_hasSilenceMonitor' in base or head.count(accessor + anchor) != 1
        or base.count(branch + start) != 1 or head.count(branch) != 1 or head.count(start) != 1):
    sys.exit('unexpected accessor or realtime startup in pinned sources')
instrumented = base.replace(anchor, accessor + anchor)
before, rest = head.split(branch)
fix, after = rest.split(start)
if (before + branch + start + after != instrumented or
        not fix.endswith(b'            self.silenceTask?.cancel()\n            self.silenceTask = nil\n')):
    sys.exit('production delta is not confined to the realtime startup fix')
(work / 'base-instrumented.swift').write_bytes(instrumented)
PY

export PATH="$work/tools/bin:$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:$PATH:/opt/homebrew/bin:/usr/local/bin"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
[[ $(node -v) == v24.22.1 && $(pnpm -v) == 12.15.0 ]] || die 'expected Node 24.22.1 and pnpm 12.15.0'
xcrun xcodebuild -version
for sdk in iphonesimulator watchsimulator; do xcrun --sdk "$sdk" --show-sdk-path; done
xcrun simctl bootstatus "$SIM_UDID" -b
mkdir -p "$work/tools/bin"
bash scripts/install-xcodegen.sh "$work/tools/bin"
bash scripts/install-swift-tools.sh "$work/tools/bin"
rustup toolchain install nightly-2026-10-02 --profile minimal --component rust-src
pnpm install --frozen-lockfile --filter '@openclaw/mermaid-renderer...' --filter '@openclaw/gateway-protocol...'
# ios:gen's wrappers import root tsx; use the same locked peer already installed with Vite.
if [[ ! -e node_modules/tsx ]]; then
  tsx=$(node -e 'const {createRequire}=require("node:module"),p=require("node:path");const r=createRequire(p.resolve("packages/mermaid-renderer/package.json"));console.log(p.dirname(createRequire(r.resolve("vite/package.json")).resolve("tsx/package.json")))')
  mkdir -p node_modules; ln -s "$tsx" node_modules/tsx
fi
GIT_COMMIT="$head" bash scripts/ios-write-version-xcconfig.sh --build-number 1
node scripts/ios-write-swift-filelist.mjs
(cd apps/ios && xcodegen generate)
for input in build/Version.xcconfig SwiftSources.input.xcfilelist build/TestTLS/GatewayIngressIdentity.p12 OpenClaw.xcodeproj/project.pbxproj; do
  [[ -s apps/ios/$input ]] || die "missing generated $input"
done

args=(-project "$PWD/apps/ios/OpenClaw.xcodeproj" -scheme OpenClaw -configuration Debug
  -destination "platform=iOS Simulator,id=$SIM_UDID" -derivedDataPath "$work/build"
  -clonedSourcePackagesDirPath "$work/SourcePackages" -parallel-testing-enabled NO
  -collect-test-diagnostics never -testLanguage en -testRegion US ARCHS=arm64 ONLY_ACTIVE_ARCH=YES
  COMPILER_INDEX_STORE_ENABLE=NO "PATH=$PATH" GITHUB_ACTIONS=true
  "OPENCLAW_WATCH_RTC_CACHE_DIR=$work/watch-rtc")

xcbuild() {
  local log=$1 status=0; shift
  xcrun xcodebuild "${args[@]}" "$@" > "$log" 2>&1 || status=$?
  tail -n 25 "$log"
  return "$status"
}

out=$work/results
for phase in head base; do
  if [[ $phase == base ]]; then
    cp "$work/base-instrumented.swift" "$manager"
    cmp "$manager" "$work/base-instrumented.swift"
  else
    cmp "$manager" "$work/head.swift"
  fi
  cmp "$tests" "$work/test.swift"
  shasum -a 256 "$manager" "$tests"
  bundle="$out/$phase.xcresult"
  printf '%s: %s, simulator %s\n' "$phase" "$suite" "$SIM_UDID"
  status=0; xcbuild "$out/$phase.log" "-only-testing:$suite" -resultBundlePath "$bundle" test || status=$?
  printf '%s\n' "$status" > "$out/$phase.status"
done
for phase in head base; do
  bundle="$out/$phase.xcresult"
  status=$(cat "$out/$phase.status")
  for section in summary tests; do
    xcrun xcresulttool get test-results "$section" --path "$bundle" --compact > "$out/$phase.$section.json"
  done
  python3 -I - "$out" "$phase" "$status" "$suite" "$method" "$SIM_UDID" <<'PY'
import json, re, subprocess, sys
from pathlib import Path
from urllib.parse import unquote, urlsplit

out, phase, status, suite, method, udid = sys.argv[1:]
def load(section):
    return json.loads((Path(out) / f'{phase}.{section}.json').read_text())
def require(ok, why):
    if not ok:
        sys.exit(f'{phase}: {why}')
red = phase == 'base'
expected = 'Failed' if red else 'Passed'
summary = load('summary')
require(int(status) == (65 if red else 0), f'unexpected xcodebuild status {status}')
total = summary['totalTestCount']
require(total >= 4, 'expected all four suite methods, including the parameterized method')
counts = {'passedTests': total - int(red), 'failedTests': int(red), 'skippedTests': 0, 'expectedFailures': 0}
require(summary['result'] == expected and all(summary.get(k) == v for k, v in counts.items()),
        f'unexpected suite counts or outcome: {summary}')
require([entry['device']['deviceId'].lower() for entry in summary['devicesAndConfigurations']] == [udid.lower()],
        'unexpected execution destination')

def nodes(items):
    for item in items:
        yield item
        yield from nodes(item.get('children', []))
tree = list(nodes(load('tests')['testNodes']))
def identity(item):
    return unquote(urlsplit(item['nodeIdentifierURL']).path).strip('/').split('/', 1)[1]
def roster(items):
    return sorted(identity(item) for item in items if item['nodeType'] == 'Test Case')
seen, matches = set(), 0
argument_method = 'talk start keeps the last loaded provider when the config refresh fails'
passed_arguments = set()
argument_value = re.compile(r'\bviaTalkToggle(?:\s*:\s*Bool)?\s*(?:→|:|=)\s*(true|false)\b', re.I)
def collect_arguments(item, argument=None):
    result = item.get('result') or item.get('testResult')
    label = unquote(' '.join(str(item.get(key, '')) for key in ('name', 'nodeIdentifier', 'nodeIdentifierURL', 'testCaseName')))
    values = {value.lower() for value in argument_value.findall(label)}
    if len(values) == 1: argument = values.pop()
    elif values: argument = None
    kind = item.get('nodeType', '')
    if argument and result == 'Passed' and kind in ('Arguments', 'Test Case', 'Test Case Run', 'Repetition'):
        passed_arguments.add(argument)
    for field in ('children', 'testRuns'):
        for nested in item.get(field, []): collect_arguments(nested, argument)
for item in tree:
    if item['nodeType'] != 'Test Case':
        continue
    case = identity(item)
    require(case.startswith(suite + '/'), f'wrong suite: {case}')
    name = case[len(suite)+1:].split('/', 1)[0].split('(', 1)[0].strip('`')
    seen.add(name)
    if name == method:
        require(item['result'] == expected, f'wrong regression result: {item}')
        matches += 1
    else:
        require(item['result'] == 'Passed', f'sibling test did not pass: {item}')
    if name == argument_method:
        collect_arguments(item)
        if passed_arguments != {'true', 'false'}:
            details = subprocess.run(['xcrun', 'xcresulttool', 'get', 'test-results', 'test-details', '--path',
                str(Path(out) / f'{phase}.xcresult'), '--test-id', item['nodeIdentifierURL'], '--compact'],
                capture_output=True, text=True)
            if details.returncode == 0: collect_arguments(json.loads(details.stdout))
require(passed_arguments == {'true', 'false'}, f'missing executed arguments for passing case: {passed_arguments}')
print(f'{phase}: {argument_method}: viaTalkToggle=false and viaTalkToggle=true executed; case Passed')
require(matches == 1 and seen == {method, 'talk start uses the provider and voice changed on the gateway since the last start',
        'talk start keeps the last loaded provider when the config refresh fails',
        'config reload keeps the realtime prefetch until provider model or voice change'}, f'incomplete suite: {seen}')
failures = summary['testFailures']
require(len(failures) == int(red), f'unexpected failures: {failures}')
if red:
    head_tree = json.loads((Path(out) / 'head.tests.json').read_text())
    head_summary = json.loads((Path(out) / 'head.summary.json').read_text())
    require(total == head_summary['totalTestCount'] and roster(tree) == roster(nodes(head_tree['testNodes'])),
            'head and base executed different tests')
    failure = failures[0]
    require(failure['targetName'] == suite.split('/')[0], 'wrong failing target')
    assertion = r'Expectation failed:\s*\(monitorWasRunning\s*→\s*(?:true|(?:Optional(?:<Bool>)?|\.?some)\(true\))\)\s*==\s*false'
    location = r'(?:Issue recorded (?:at )?)?(?:(?:[^\n:]+/)?TalkModeConfigParsingTests\.swift:1294(?::\d+)?:\s*)?'
    require(re.fullmatch(location + assertion, failure['failureText'].strip()), f'wrong base assertion: {failure}')
    require(sum(item['nodeType'] == 'Failure Message' for item in tree) <= 1, 'additional base failure messages')
    print(failure['failureText'])
print(f'{phase}: {summary["passedTests"]} passed, {summary["failedTests"]} failed; regression {expected}: {method}')
PY
done
printf 'Focused simulator regression verified (not E2E). Results: %s\n' "$out"
