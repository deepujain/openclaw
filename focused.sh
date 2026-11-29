#!/bin/bash
set +x
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: bash focused.sh swift|ts|hooks|regression|custody|all
Start in CANDIDATE. BASE is a clean worktree at its sole parent. Supply PR_HEAD
for regression, FINAL_MESSAGE for hooks, RUNNER_TEMP for all. Use absolute paths.
Only on a freshly qualified, credential-free GitHub-hosted macos-26 GUI worker.
Provision CI Node 24.22.1, pnpm 12.15.0 and frozen workspace deps first (also on
BASE for regression). For swift: full Xcode >=26.4, Swift >=6.3, SDK >=26.2,
repo native asset deps, and offline-resolvable SwiftPM checkouts/binary assets.
The coordinator owns isolation, egress policy, disk capacity and job timeout.
Budget hints, not measurements: cold Swift 30–90+ min, TS 10–40 min, hooks and
regression 5–20 min each after provisioning. Each invocation reports wall seconds.
Only stdout summary lines are for publication; never upload runner temp or caches.
USAGE
}
case ${1:-} in -h|--help) usage; exit 0;; swift|ts|hooks|regression|custody|all) mode=$1;; *) usage; exit 2;; esac
[[ $# == 1 ]] || exit 2
blocked() { printf 'BLOCKED %s\n' "$1"; exit 2; }
[[ ${GITHUB_ACTIONS:-} == true && ${CI:-} == true && ${RUNNER_OS:-} == macOS &&
   ${RUNNER_ENVIRONMENT:-} == github-hosted && $(uname -s) == Darwin ]] || blocked 'qualified hosted Mac required'
[[ -z ${GH_TOKEN:-}${GITHUB_TOKEN:-}${SSH_AUTH_SOCK:-}${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-} ]] || blocked 'credential-bearing environment'
[[ ${RUNNER_TEMP:-} == /* && -d $RUNNER_TEMP && ${BASE:-} == /* ]] || blocked 'absolute BASE and RUNNER_TEMP required'
umask 077
scratch=$(mktemp -d "$RUNNER_TEMP/focused203382.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
start=$SECONDS
exec 2>"$scratch/private.stderr"
root=$(pwd -P)
base_root=$(cd "$BASE" && pwd -P) || blocked 'base worktree unavailable'
[[ $root == "$(git rev-parse --show-toplevel)" && $base_root != "$root" &&
   $base_root == "$(git -C "$base_root" rev-parse --show-toplevel)" ]] || blocked 'worktree roots do not match'
if [[ -n ${CANDIDATE:-} ]]; then [[ $(cd "$CANDIDATE" && pwd -P) == "$root" ]] || blocked 'wrong cwd'; fi
base=cd7baef2a9a60705f71bcc38c3e16d2f370eba06
tree=dad96b4bcbeb5b2c30f8625bb3db8efb017d27bf
published=a5ff32096a970b5b8c1ecd4590d2a09ee380b9a9
export GIT_NO_LAZY_FETCH=1 GIT_NO_REPLACE_OBJECTS=1 GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 GIT_ALLOW_PROTOCOL=file
head=$(git rev-parse HEAD)
[[ $(git show -s --format='%T %P' HEAD) == "$tree $base" && $(git -C "$base_root" rev-parse HEAD) == "$base" ]] || blocked 'candidate tree, sole parent or base mismatch'
clean() {
  [[ -z $(git -C "$1" status --porcelain --untracked-files=normal --ignore-submodules=none) ]] &&
    git -C "$1" diff --quiet HEAD -- && git -C "$1" diff --cached --quiet HEAD --
}
clean "$root" && clean "$base_root" || blocked 'expected clean provisioned worktrees'
files=(
  src/cli/daemon-cli/install.definition-repair.test.ts
  src/cli/daemon-cli/install.test.ts
  src/cli/daemon-cli/lifecycle-core.test.ts
  src/cli/daemon-cli/lifecycle.test.ts
  src/cli/run-main-service-installation.test.ts
  src/commands/doctor-gateway-legacy-services.test.ts
  src/commands/doctor-maintenance.service-inspection.test.ts
  src/daemon/launchd-install-authority.test.ts
  src/daemon/launchd-plist.native.test.ts
  src/daemon/launchd-service-membership.test.ts
)
printf '%s\n' "${files[@]}" | LC_ALL=C sort >"$scratch/expected"
git diff --no-renames --name-only "$base" "$head" -- '*.test.ts' '*.spec.ts' | LC_ALL=C sort >"$scratch/actual"
cmp -s "$scratch/expected" "$scratch/actual" || blocked 'changed test inventory differs'

# Candidate tools never inherit the caller's environment, Actions command files, auth
# helpers or token variables. Offline switches are not a replacement for runner isolation.
safe=(/usr/bin/env -i "PATH=$PATH" "HOME=$HOME" "RUNNER_TEMP=$scratch" "TMPDIR=${TMPDIR:-/tmp}"
  CI=true GITHUB_ACTIONS=true RUNNER_OS=macOS RUNNER_ENVIRONMENT=github-hosted LANG=en_US.UTF-8 NO_COLOR=1
  GIT_NO_LAZY_FETCH=1 GIT_NO_REPLACE_OBJECTS=1 GIT_TERMINAL_PROMPT=0 GIT_ALLOW_PROTOCOL=file
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 COREPACK_ENABLE_NETWORK=0 npm_config_offline=true)
for key in DEVELOPER_DIR SDKROOT COREPACK_HOME PNPM_HOME RUNNER_TRACKING_ID; do
  if [[ -n ${!key:-} ]]; then safe+=("$key=${!key}"); fi
done
[[ $("${safe[@]}" node -v) == v24.22.1 && $("${safe[@]}" pnpm --version) == 12.15.0 ]] || blocked 'provision pinned Node/pnpm offline'
[[ $mode = custody || -x node_modules/.bin/vitest ]] || blocked 'candidate dependencies missing'
printf 'INPUT candidate=%s tree=%s main=%s\n' "$head" "$tree" "$base"
phase() {
  local tag=$1 then=$SECONDS rc=0; shift
  printf 'START %s\n' "$tag"
  "${safe[@]}" "$@" >"$scratch/raw" 2>&1 || rc=$?
  printf 'EXIT %s rc=%d seconds=%d\n' "$tag" "$rc" "$((SECONDS-then))"
  if [[ $rc != 0 ]]; then
    case "$tag" in
      swift-build|swift/*|*-rollback-build) python3 -I -B "${BASH_SOURCE[0]%/*}/swift-diagnostics.py" "$scratch/raw";;
      hook-*) python3 -I -B "${BASH_SOURCE[0]%/*}/failure-diagnostics.py" hook "$scratch/raw";;
      ts-*|*-observations) :;;
      *)
    python3 -I - "$scratch/raw" <<'PY'
import pathlib,re,sys
data=pathlib.Path(sys.argv[1]).read_bytes().lower()
groups={'disk full':b'no space left','dependency resolution':b'could not resolve','network name lookup':b'could not resolve host','tool missing':b'command not found','missing file':b'no such file','timeout':b'timed out','module not found':b'cannot find module','swift diagnostics':b'error:','test assertion':b'assertionerror','no matching tests':b'no test files found'}
print('Diagnostic categories: '+(', '.join(key for key,value in groups.items() if value in data) or 'no allowlisted signature'))
PY
      ;;
    esac
  fi
  return "$rc"
}

swift_lane() {
  local args=(--package-path apps/macos --build-system native --enable-code-coverage
    --disable-index-store -Xswiftc -gline-tables-only --disable-automatic-resolution --skip-update)
  local filter suite
  phase apple-assets node scripts/prepare-apple-mermaid.mjs || blocked 'Apple asset preparation failed'
  phase swift-build xcrun swift build "${args[@]}" --build-tests || blocked 'Swift build/setup failure; not a test result'
  for filter in 'ClientCredentialStartupTests|GatewayProcessManagerTests|GatewayServiceRuntimeTests|StaleGatewayServiceReplacementTests'; do
    phase "swift/$filter" node scripts/test-macos-native.mts default "${args[@]}" --skip-build --filter "$filter" || return 1
    python3 -I - "$scratch/raw" "$filter" <<'PY' || blocked 'missing positive Swift Testing or named suite completion'
import pathlib, re, sys
log = re.sub(r'\x1b\[[0-9;]*m', '', pathlib.Path(sys.argv[1]).read_text(errors='replace'))
summary = re.search(r'Test run with ([1-9]\d*) tests? (?:in \d+ suites? )?passed', log)
if not summary or not all(re.search(r'\bSuite '+re.escape(s)+r' passed\b', log) for s in sys.argv[2].split('|')):
    sys.exit(2)
print('SWIFT completed_tests='+summary[1])
PY
  done
}

report() {
  python3 -I - "$1" "$2" "$3" <<'PY'
import json, os, sys
r = json.load(open(sys.argv[1])); rows = r['testResults']
if not (r['success'] and len(rows)==1 and os.path.realpath(rows[0]['name'])==os.path.realpath(sys.argv[2])): sys.exit(2)
tests = rows[0]['assertionResults']
if sys.argv[3] == 'ts-recovery-only':
    ran = [t for t in tests if t.get('status') not in ('skipped','pending','todo','disabled')]
    if len(ran) != 1 or ran[0].get('title') != 'restores launchd synchronously outside the configured service' or ran[0].get('status') != 'passed': sys.exit('VITEST missing unique passing recovery case')
    print('VITEST handoff_recovery=passed')
    tests = ran
if not tests or any(t['status'] != 'passed' for t in tests): sys.exit(2)
if sys.argv[3].startswith('ts-') and sys.argv[2] == 'src/cli/daemon-cli/install.definition-repair.test.ts':
    for scenario in ('unchanged shell wrapper','unchanged direct wrapper','changed state dir','bare plist digest with changed state dir','changed wrapper','missing environment','missing wrapper'):
        title = 'binds wrapped rollback through registered gateway start: ' + scenario
        if sum(t.get('title') == title and t['status'] == 'passed' for t in tests) != 1:
            sys.exit('VITEST missing passing registered custody case: '+scenario)
    print('VITEST registered_wrapped_start_cases=7 passed')
if sys.argv[3].startswith('ts-') and sys.argv[2] == 'src/daemon/launchd-service-membership.test.ts':
    for kind in ('runtime', 'enabled'):
        title = 'bounds the '+kind+' read by the supplied deadline when launchctl blocks'
        if sum(t.get('title') == title and t['status'] == 'passed' for t in tests) != 1:
            sys.exit('VITEST missing passing Darwin real-exec deadline case: '+kind)
        print('VITEST real_exec_deadline='+kind+' passed')
print('VITEST passed_tests='+str(len(tests)))
PY
}
one_ts() {
  local tag=$1 file=$2 json="$scratch/$1.json"
  phase "$tag" pnpm test "$file" "${@:3}" --maxWorkers=1 --includeTaskLocation --reporter=json --outputFile="$json" && report "$json" "$file" "$tag" && return 0
  python3 -I -B "${BASH_SOURCE[0]%/*}/failure-diagnostics.py" vitest "$json" "$file" "$scratch/raw"
  return 1
}
ts_lane() {
  local failed=0 file
  for file in "${files[@]}"; do
    printf 'FILE %s\n' "$file"
    one_ts "ts-${file//\//_}" "$file" || failed=1
  done
  printf 'EXTRA_FILE %s\n' 'src/infra/update-managed-service-handoff-native-lifecycle.test.ts'
  one_ts ts-recovery-only 'src/infra/update-managed-service-handoff-native-lifecycle.test.ts' '--testNamePattern=(^| )restores launchd synchronously outside the configured service$' || failed=1
  return "$failed"
}

# Detached scratch repo with private index/objects/HEAD, no remotes. Only borrow
# existing Git objects and installed dependency directories from the exact source.
snapshot() {
  local dest=$1 source=$2 parent=$3 contents=$4 store
  store=$(git -C "$source" rev-parse --path-format=absolute --git-path objects)
  git init -q --template= "$dest"
  printf '%s\n' "$store" >"$dest/.git/objects/info/alternates"
  git -C "$dest" update-ref --no-deref HEAD "$parent"
  git -C "$dest" read-tree --reset -u "$contents"
  python3 -I - "$source" "$dest" <<'PY'
import os, pathlib, subprocess, sys
src, dst = map(pathlib.Path, sys.argv[1:]); assert not (dst/'node_modules').exists()
files = subprocess.check_output(['git','-C',str(dst),'ls-files','-z','--','package.json','*/package.json'])
for name in filter(None,files.split(b'\0')):
    rel = pathlib.Path(os.fsdecode(name)).parent/'node_modules'
    if (src/rel).is_dir(): (dst/rel).symlink_to(src/rel, target_is_directory=True)
PY
}

hooks_lane() {
  local msg=${FINAL_MESSAGE:-} repo="$scratch/hooks" configured rule hook
  [[ $msg == /* && -s $msg ]] || blocked 'absolute original FINAL_MESSAGE required'
  cp "$msg" "$scratch/message"
  [[ $(shasum -a 256 <"$scratch/message" | cut -d' ' -f1) == 1909899d2245e31cf6b342443ad80cad86fc7f5277f31182746fe929945e7737 ]] || blocked 'original final message digest mismatch'
  if configured=$(git config --get core.hooksPath); then
    [[ -n $configured && $(cd "$configured" && pwd -P) == "$root/git-hooks" ]] || blocked 'nonstandard hooks path needs separate review'
  fi
  snapshot "$repo" "$root" "$base" "$head"
  if rule=$(git -C "$root" config --path --get hooks.blockedLiteralsFile); then
    [[ $rule == /* && -r $rule ]] || blocked 'configured content guard unavailable'
    git -C "$repo" config hooks.blockedLiteralsFile "$rule"
  fi
  cd "$repo"
  git config core.hooksPath git-hooks
  [[ -x git-hooks/pre-commit && $(git write-tree) == "$tree" ]] || blocked 'pre-commit or full staged delta missing'
  # A real scratch commit dispatches prepare-commit-msg/commit-msg if present;
  # it neither signs nor publishes the candidate. Never use --no-verify.
  phase hook-dispatch git -c user.name='Deepak Jain' -c user.email='deepujain@gmail.com' commit --cleanup=verbatim -F "$scratch/message" || return 1
  [[ $(git show -s --format='%T %P' HEAD) == "$tree $base" ]] && git diff --quiet HEAD -- || blocked 'hook changed proposed contents'
  git cat-file commit HEAD | python3 -I -c 'import pathlib,sys;sys.exit(sys.stdin.buffer.read().split(b"\n\n",1)[1] != pathlib.Path(sys.argv[1]).read_bytes())' "$scratch/message" || blocked 'hook changed final message'
  for hook in pre-commit prepare-commit-msg commit-msg; do
    if [[ -x git-hooks/$hook ]]; then printf 'HOOK %s dispatched\n' "$hook"; else printf 'N/A %s not supplied by repository\n' "$hook"; fi
  done
  if [[ -x git-hooks/pre-push ]]; then
    [[ $(git rev-parse --verify "${PR_HEAD:?}^{commit}") == "$published" ]] || blocked 'pre-push lease input missing'
    printf 'refs/heads/proof %s refs/heads/proof %s\n' "$(git rev-parse HEAD)" "$published" >"$scratch/push-input"
    phase hook-pre-push git-hooks/pre-push proof "$repo" <"$scratch/push-input" || return 1
  else printf 'N/A pre-push not supplied by repository; no push attempted\n'; fi
}

# Compile the unmodified production run method and stored properties, not a
# reimplementation. The three initializers have different shapes. Only adapters
# vary; the scenario, failure instance and observations are identical for all.
rollback_probe() {
  local side=$1 ref=$2 flavor=$3 dir="$scratch/rollback-$1"
  mkdir "$dir"
  git show "$ref:apps/macos/Sources/OpenClaw/StaleGatewayServiceReplacement.swift" >"$dir/source" || blocked 'baseline API/source unavailable, not behavioral red'
  if [[ $flavor != MAIN ]]; then
    git show "$ref:apps/macos/Sources/OpenClaw/StaleGatewayServiceReplacement+Admission.swift" >"$dir/admission" || blocked 'admission API unavailable, not behavioral red'
  fi
  python3 -I - "$dir" <<'PY'
from pathlib import Path
import sys
d=Path(sys.argv[1]); source=(d/'source').read_text(); delimiter='    /// Replacing the service moves'
if source.count(delimiter)!=1: sys.exit(2)
prefix=source.split(delimiter)[0]
if prefix.count('    func run(prepareCredentials:')!=1: sys.exit(2)
if (d/'admission').exists():
    admission=(d/'admission').read_text(); marker='    static func admitsRestore('
    if admission.count(marker)!=1: sys.exit(2)
    prefix+='}\n\nextension StaleGatewayServiceReplacement {\n'+marker+admission.split(marker)[1]
else: prefix+='}\n'
(d/'Policy.swift').write_text(prefix)
PY
  phase "$side-rollback-build" xcrun swiftc -parse-as-library -D "$flavor" "$dir/Policy.swift" "$scratch/Driver.swift" -o "$dir/check" || blocked 'rollback API/compiler mismatch, not behavioral red'
  phase "$side-rollback-run" "$dir/check" || blocked 'rollback driver did not complete'
  cp "$scratch/raw" "$dir/observed.json"
  python3 -I - "$side" "$dir/observed.json" <<'PY' || blocked 'invalid rollback observation'
import json,sys
data=json.load(open(sys.argv[2])); assert set(data)=={'compatible','incompatible'}
for name,row in sorted(data.items()):
    assert len(row)==5 and all(type(n) is int and 0<=n<=8 for n in row)
    stop,prepare,original,restore,install=row
    assert stop==prepare==1
    print(f'OBS {sys.argv[1]} {name} original_error={original} restore_calls={restore} installs={install}')
PY
}

regression_lane() {
  [[ -n ${PR_HEAD:-} && $(git rev-parse --verify "${PR_HEAD}^{commit}") == "$published" ]] || blocked 'published PR_HEAD object missing or wrong'
  cat >"$scratch/Driver.swift" <<'SWIFT'
import Foundation
struct GatewayHostingError: Error { let message: String }
enum CLIInstaller { struct DoctorProcessesUnsettled: Error {} }
enum ShellExecutor {
    struct ShellResult { let stdout: String; let success = true, exitCode = 0, timedOut = false, signaled = false }
}
final class InjectedFailure: Error {}
@main enum Driver {
    @MainActor static func main() async throws {
        var results: [String: [Int]] = [:]
        for (name, newSchema) in [("compatible", 40), ("incompatible", 41)] {
            var stops = 0, preparations = 0, restores = 0, installs = 0, original = 0
            var check = "ok"
            let injected = InjectedFailure()
            let restore: () async -> Void = { restores += 1 }
            let install: () async -> String? = { installs += 1; return nil }
            #if !MAIN
            let accepts: () async -> Bool = {
                let receipt = #"{"protocol":1,"verdict":"admit","reasons":[],"warnings":[],"facts":{"candidateVersion":"1.0","installedVersion":"1.0","checks":[{"name":"config","status":"ok"},{"name":"database-schema","status":"\#(check)"}]}}"#
                return StaleGatewayServiceReplacement.admitsRestore(.init(stdout: receipt), version: "1.0")
            }
            #endif
            func prepare() throws { preparations += 1; check = newSchema == 40 ? "ok" : "error"; throw injected }
            #if RECEIPT
            let policy = StaleGatewayServiceReplacement(stop: { stops += 1; return .init(ok: true, unloadedByThisStop: true) }, restore: restore, install: install, canRestore: accepts, credentialTarget: .init(entrypoint: "/fixture/entry", registrationHome: URL(fileURLWithPath: "/fixture"), definition: "captured"))
            #elseif ENTRY
            let policy = StaleGatewayServiceReplacement(stop: { stops += 1; return nil }, restore: restore, install: install, canRestore: accepts, serviceEntrypoint: "/fixture/entry")
            #else
            let policy = StaleGatewayServiceReplacement(stop: { stops += 1; return nil }, restore: restore, install: install)
            #endif
            do {
                #if MAIN
                _ = try await policy.run { try prepare() }
                #else
                _ = try await policy.run { _ in try prepare() }
                #endif
            } catch { original = (error as? InjectedFailure) === injected ? 1 : 0 }
            results[name] = [stops, preparations, original, restores, installs]
        }
        FileHandle.standardOutput.write(try JSONEncoder().encode(results))
    }
}
SWIFT
  rollback_probe main "$base" MAIN
  rollback_probe prior "$published" ENTRY
  rollback_probe candidate "$head" RECEIPT
  cat >"$scratch/probe.ts" <<'TS'
await vi.hoisted(() => import('./launchd-ancestry.test-support.js'));
import {createHash} from 'node:crypto';
import fs from 'node:fs/promises';
import {afterEach, expect, it, vi} from 'vitest';
import {ENV, DOMAIN, SERVICE_ID, setGatewayPlist, launchdSystemState} from './launchd-ancestry.test-support.js';
import {launchdTestState as state} from './launchd-state.test-support.js';
import {launchAgentControlFixture} from './launchd-install.test-support.js';
import {resolveLaunchAgentPlistPath} from './launchd-service-files.js';
import {startLaunchAgent, stopLaunchAgent, readLaunchAgentRuntime} from './launchd.js';
import {execFileUtf8} from './exec-file.js';
import rollback from './focused-rollback.json';
const label='ai.openclaw.gateway', plist=resolveLaunchAgentPlistPath(ENV);
const os=await vi.importActual<typeof import('node:fs')>('node:fs');
const system=await vi.importActual<typeof import('./launchd-system.js')>('./launchd-system.js');
afterEach(() => vi.restoreAllMocks());
it.each(['matching-stop','wrong-target','changed-definition','system-label','incompatible','compatible'] as const)('observes %s',async scenario=>{
  const argv=['/fixture/bun','/fixture/entry','gateway'];
  const bytes=setGatewayPlist(argv);
  const digest=createHash('sha256').update(plist+'\0'+bytes).digest('hex');
  if(scenario==='changed-definition') state.files.set(plist,bytes+'\n');
  vi.spyOn(fs,'realpath').mockResolvedValue(plist);
  const control=launchAgentControlFixture(ENV,{expectedLaunchdDefinition:digest});
  const stopping=scenario==='matching-stop' || scenario==='wrong-target' || scenario==='changed-definition';
  state.serviceLoaded=stopping || scenario==='system-label';
  state.serviceRunning=false;
  state.printOutput=['state = waiting','path = '+plist,'program = '+(scenario==='wrong-target'?'/fixture/operator':argv[0]),'arguments = {',...argv.map(arg=>'\t'+arg),'}'].join('\n');
  const native=vi.mocked(execFileUtf8), original=native.getMockImplementation();
  if(!original || state.realExecFile) throw Error('native fixture not isolated');
  const actions:string[]=[]; let systemRead=false;
  native.mockImplementation(async (binary,args,...opts)=>{
    if(!['launchctl','/bin/launchctl'].includes(binary)) throw Error('unexpected executable');
    if(args[0]==='print' && args[1]==='system/'+label && scenario==='system-label') {
      systemRead=true; return {termination:'exit',code:0,stdout:'system/'+label+' = {\n\tstate = running\n}\n',stderr:''};
    }
    if(!['print','print-disabled','list'].includes(args[0])) {
      if(args[0]==='bootstrap') actions.push(args.length===3 && args[1]===DOMAIN && args[2]===plist?'bootstrap':'other-target');
      else actions.push(args.includes(SERVICE_ID)?args[0]:'other-target');
    }
    if(['print','kickstart'].includes(args[0]) && args[1]===SERVICE_ID && !state.serviceLoaded) return {termination:'exit',code:113,stdout:'',stderr:`Could not find service "${label}" in domain for user ${DOMAIN.replace('/',': ')}`};
    return original(binary,args,...opts);
  });
  let outcome='ok', systemReported=false;
  try {
    if(stopping) await stopLaunchAgent(control);
    else if(scenario==='system-label') {
      launchdSystemState.inspectSystemLaunchDaemonOwnership.mockImplementation(system.inspectSystemLaunchDaemonOwnership);
      launchdSystemState.assertNoSystemLaunchDaemonOwnership.mockImplementation(system.assertNoSystemLaunchDaemonOwnership);
      const runtime=await readLaunchAgentRuntime(ENV);
      systemReported=runtime.inspectionReason==='launchd-system-owned' && runtime.systemLaunchDaemon?.serviceTarget==='system/'+label;
      await startLaunchAgent(control);
    } else {
      // Feed the observed Swift restore count to the production Darwin start adapter.
      // No bootstrap stands in for a restore: count its actual launchctl argv below.
      for(let attempt=0; attempt<rollback[scenario][3]; attempt++) await startLaunchAgent(control);
    }
  } catch(error) {
    const text=String(error);
    if(stopping && text.includes('does not match the service captured by the app')) outcome='wrong-target-refused';
    else if(scenario==='system-label' && systemRead && (error as {ownership?:{serviceTarget?:string}}).ownership?.serviceTarget==='system/'+label) outcome='system-refused';
    else throw error;
  } finally { native.mockImplementation(original); }
  expect(actions.every(action=>['bootstrap','enable','disable','bootout','kickstart','other-target'].includes(action))).toBe(true);
  os.writeFileSync(`focused-${scenario}.json`, JSON.stringify({outcome,systemRead,systemReported,actions}),{flag:'wx'});
});
TS
  local side source revision dir file=src/daemon/launchd-service-membership.test.ts missing=0
  for side in main candidate; do
    if [[ $side == main ]]; then source=$base_root; revision=$base; else source=$root; revision=$head; fi
    if [[ ! -x $source/node_modules/.bin/vitest ]]; then printf 'GAP %s native adapter dependencies unavailable\n' "$side"; missing=1; continue; fi
    dir="$scratch/fixture-$side"
    snapshot "$dir" "$source" "$revision" "$revision"
    cp "$scratch/probe.ts" "$dir/$file"
    cp "$scratch/rollback-$side/observed.json" "$dir/src/daemon/focused-rollback.json"
    (cd "$dir" && one_ts "$side-observations" "$file") || { printf 'UNVERIFIED %s fixture failed; not behavioral red\n' "$side"; missing=1; continue; }
    python3 -I - "$side" "$dir" <<'PY' || return 1
import json, pathlib, sys
side=sys.argv[1]; root=pathlib.Path(sys.argv[2]); failures=0
read=lambda path: json.loads((root/path).read_text())
swift=read('src/daemon/focused-rollback.json')
for name in ['matching-stop','wrong-target','changed-definition','system-label','incompatible','compatible']:
    obs=read('focused-'+name+'.json'); actions=obs['actions']; outcome=obs['outcome']
    if name=='matching-stop':
        if outcome!='ok' or actions!=['bootout']: sys.exit('invalid known-good stop control')
        ok=True
    elif name in {'wrong-target','changed-definition'}: ok=outcome=='wrong-target-refused' and not actions
    elif name=='system-label': ok=obs['systemRead'] and obs['systemReported'] and outcome=='system-refused' and not actions
    else:
        compatible=name=='compatible'
        ok=swift[name]==[1,1,1,int(compatible),0] and outcome=='ok' and actions==(['bootstrap'] if compatible else [])
    if outcome not in {'ok','wrong-target-refused','system-refused'}: sys.exit(2)
    status=('PASS' if ok else 'FAIL') if side=='candidate' else ('ALREADY-GREEN' if ok else 'BEHAVIORAL-RED')
    print(f'{status} {side}/{name} outcome={outcome} bootstrap={actions.count("bootstrap")} bootout={actions.count("bootout")} other_mutations={len(actions)-actions.count("bootstrap")-actions.count("bootout")}')
    failures+=not ok
sys.exit(int(side=='candidate' and failures>0))
PY
  done
  [[ $missing == 0 ]] || blocked 'incomplete before/after; see side receipts'
}

custody_lane() {
  local side=${CUSTODY_SIDE:?} scripts=${BASH_SOURCE[0]%/*} fixture=src/cli/daemon-cli/install.definition-repair.test.ts
  local repo="$scratch/custody-snapshot" dir="$scratch/custody" source revision rc=0
  case "$side" in before) source=${BEFORE:?};; after) source=$root;; *) return 2;; esac
  test -n "${DEVELOPER_DIR:?}"
  revision=$(git -C "$source" rev-parse HEAD)
  clean "$source" || blocked 'custody input dirty'
  test -x "$source/node_modules/.bin/vitest" || blocked 'custody dependencies unavailable'
  mkdir "$dir"
  snapshot "$repo" "$source" "$revision" "$revision"
  python3 -I -B "$scripts/custody.py" instrument "$side" "$dir" "$repo" "$BEFORE" || blocked 'custody fixture or Swift restore binding unavailable'
  phase "$side-custody-rollback-build" xcrun swiftc "$dir/Capture.swift" -o "$dir/producer" || blocked 'custody Swift producer unavailable'
  cd "$repo"
  phase "$side-custody-observations" env CUSTODY_SIDE="$side" CUSTODY_PRODUCER="$dir/producer" CUSTODY_RECEIPTS="$dir" pnpm test "$fixture" --maxWorkers=1 --includeTaskLocation --reporter=json --outputFile="$dir/tests.json" || rc=$?
  if [[ $rc != 0 ]]; then python3 -I -B "$scripts/failure-diagnostics.py" vitest "$dir/tests.json" "$fixture" "$scratch/raw"; fi
  python3 -I -B "$scripts/custody.py" report "$side" "$dir" "$repo" || rc=1
  return "$rc"
}

lanes=("$mode"); if [[ $mode == all ]]; then lanes=(swift ts hooks regression); fi
result=0
for lane in "${lanes[@]}"; do
  before=$SECONDS
  set +e
  (set -e; "${lane}_lane")
  code=$?
  set -e
  printf 'LANE %s exit=%d seconds=%d\n' "$lane" "$code" "$((SECONDS-before))"
  if [[ $code != 0 ]]; then result=1; fi
done
clean "$root" && clean "$base_root" || blocked 'input worktree no longer clean'
printf 'FINISH seconds=%d exit=%d\n' "$((SECONDS-start))" "$result"
exit "$result"
