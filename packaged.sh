#!/bin/bash
# One mode per fresh hosted arm64 GUI worker, run by its logged-in user, from $CANDIDATE.
# Control plane: permissions:{}, unauthenticated isolated checkout, allowlisted environment,
# Stage immutable inputs without authentication; no credentials, signing identities or operator state.
# Keep only package-203382/{OpenClaw.zip,manifest.json} and redacted observations. Destroy VM.
set -euo pipefail
set +x
umask 077
case "${1:-}" in
  package|fresh|schema|stable) ;;
  *) echo 'Usage: /bin/bash packaged.sh package|fresh|schema|stable' >&2; exit 64 ;;
esac
[[ $# == 1 && ${CI:-} == true && ${GITHUB_ACTIONS:-} == true && ${RUNNER_OS:-} == macOS && ${RUNNER_ENVIRONMENT:-} == github-hosted && $(/usr/bin/uname -m) == arm64 ]] || {
  echo 'BLOCKED: requires a qualified arm64 macOS Actions guest, not a workstation.' >&2; exit 78;
}
: "${CANDIDATE:?expected admitted checkout}" "${CANDIDATE_SHA:?expected independently pinned commit}" "${RUNNER_TEMP:?expected guest-private scratch}" "${STABLE_TAG:?expected v2026.11.11}"
[[ $(pwd -P) == "$(cd "$CANDIDATE" && pwd -P)" && $STABLE_TAG == v2026.11.11 && $CANDIDATE_SHA =~ ^[a-f0-9]{40}$ ]] || { echo 'BLOCKED: cwd, candidate pin or stable tag.' >&2; exit 78; }
exec /usr/bin/python3 -I -B - "$1" <<'PY'
import contextlib, ctypes, hashlib, json, os, plistlib, pwd, re, secrets, shutil
import sqlite3, subprocess, sys, tempfile, time
from pathlib import Path
from urllib.parse import urlsplit

mode = sys.argv[1]
guest = os.getuid()
home = Path(pwd.getpwuid(guest).pw_dir).resolve()
src = Path.cwd().resolve()
tmp = Path(os.environ['RUNNER_TEMP']).resolve()
commit = os.environ['CANDIDATE_SHA']
phase = 'worker admission'
class Stop(Exception): pass
def require(condition, why):
    if not condition: raise Stop(why)
def step(name):
    global phase
    phase = name
    print(time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), name, flush=True)
def run(*args, env=None, cwd=None, timeout=30, allow=(0,)):
    result = subprocess.run(args, cwd=cwd or tmp, env=clean if env is None else env,
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            timeout=timeout, check=False)
    require(result.returncode in allow, f'{Path(args[0]).name} exited {result.returncode}')
    return result.stdout
def digest(file):
    total = hashlib.sha256()
    with file.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024*1024), b''): total.update(chunk)
    return total.hexdigest()
def wait(check, reason, seconds=180):
    until = time.monotonic()+seconds
    last = 'not ready'
    while time.monotonic() < until:
        try:
            value = check()
            if value: return value
        except Stop as exc: last = str(exc)
        except (OSError, ValueError, KeyError, subprocess.TimeoutExpired): last = 'incomplete response'
        time.sleep(2)
    raise Stop(reason+'; '+last)

clean = dict(PATH='/usr/bin:/bin:/usr/sbin:/sbin', HOME=str(home), USER=pwd.getpwuid(guest).pw_name,
             LOGNAME=pwd.getpwuid(guest).pw_name, LANG='en_US.UTF-8', GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_NOSYSTEM='1', TMPDIR=str(tmp))
runtime = Path('Contents/Resources/runtime')
pkg = Path('lib/node_modules/openclaw')
buildfile = pkg/'dist/build-info.json'
execfile = Path('Contents/MacOS/OpenClaw')
def metadata(app):
    info = plistlib.loads((app/'Contents/Info.plist').read_bytes())
    build = json.loads((app/runtime/buildfile).read_bytes())
    version, revision, generation = (build[key] for key in ('version','commit','buildId'))
    require(re.fullmatch(r'\d{4}\.\d{1,2}\.\d{1,2}', version) and re.fullmatch('[0-9a-f]{40}', revision)
            and re.fullmatch(r'[a-zA-Z0-9_-][a-zA-Z0-9._-]{0,200}', generation), 'unsupported release/build metadata')
    require(info['CFBundleShortVersionString']==version and info['OpenClawGitCommit']==revision
            and info['OpenClawRuntimeBuildID']==generation and info['CFBundleIdentifier']=='ai.openclaw.mac'
            and info['CFBundleExecutable']=='OpenClaw' and (app/execfile).is_file()
            and json.loads((app/runtime/pkg/'package.json').read_bytes())['version']==version,
            'bundle, identifier, runtime and package do not agree')
    require(re.fullmatch('[0-9]+', str(info['CFBundleVersion'])), 'unsupported CFBundleVersion')
    return version, revision, generation, int(info['CFBundleVersion'])

def qualify():
    require(guest!=0 and os.geteuid()==guest and
            Path(os.environ['HOME']).resolve()==home and home.stat().st_uid==guest and tmp.stat().st_uid==guest,
            'need a nonroot disposable console user, its real home and owned RUNNER_TEMP')
    require(tmp!=src and src not in tmp.parents, 'RUNNER_TEMP may not be inside the candidate')
    require(not any(value and (re.search(r'(TOKEN|PASSWORD|SECRET|PRIVATE_KEY|API_KEY|CREDENTIAL)', name) or
            name in ('GITHUB_ENV','GITHUB_OUTPUT','GITHUB_PATH','GITHUB_STATE','GITHUB_STEP_SUMMARY','SSH_AUTH_SOCK',
                     'BASH_ENV','NODE_OPTIONS','GIT_ASKPASS','SSH_ASKPASS') or name.startswith(('OPENCLAW_', 'DYLD_', 'AWS_')))
            for name,value in os.environ.items()),'pass an allowlisted environment: token, credential, command file or injection variable present')
    require(not any(os.path.lexists(home/name) for name in ('.git-credentials','.netrc','.config/gh/hosts.yml','.aws/credentials',
                '.ssh/id_ed25519','.ssh/id_rsa','.npmrc')) and not os.path.lexists(src/'.env'), 'credential/config file present; use a clean image')
    git=('/usr/bin/git','--no-optional-locks','-c','core.fsmonitor=false','-C',str(src))
    require(run(*git,'rev-parse','HEAD').decode().strip()==commit and not run(*git,'status','--porcelain=v1','--untracked-files=normal'),
            'checkout is dirty or HEAD differs from the pin; stage external inputs outside checkout')
    require(not run(*git,'config','--local','--get-regexp',r'^(http\..*extraheader|credential\..*|url\..*\.insteadof)$',allow=(0,1)),
            'Git credential/header/rewrite configuration present')
    require(not re.search(rb'https?://[^/\s]+@',run(*git,'remote','-v')), 'authenticated Git remote')
    require(re.search(rb'(?m)^\s*0 valid identities found\s*$',run('/usr/bin/security','find-identity','-v','-p','codesigning')),
            'signing identity available or could not verify empty signing inventory')
    run('/bin/launchctl','print',f'gui/{guest}')
    require(Path('/dev/console').stat().st_uid==guest, 'no active console session for synthetic UID')
    pristine()
    step('check selected macOS, Xcode, Swift and SDK versions')
    if os.environ.get('DEVELOPER_DIR'): clean['DEVELOPER_DIR']=os.environ['DEVELOPER_DIR']
    for args,pattern,minimum,labelname in [
        (('/usr/bin/sw_vers','-productVersion'),rb'^(\d+)\.(\d+)',(26,2),'macOS'),
        (('/usr/bin/xcodebuild','-version'),rb'Xcode (\d+)\.(\d+)',(26,4),'full Xcode'),
        (('/usr/bin/xcrun','swiftc','--version'),rb'Swift version (\d+)\.(\d+)',(6,3),'Swift'),
        (('/usr/bin/xcrun','--sdk','macosx','--show-sdk-version'),rb'^(\d+)\.(\d+)',(26,2),'macOS SDK')]:
        match=re.search(pattern,run(*args)); require(match and tuple(map(int,match.groups()))>=minimum, labelname+' below repository minimum')

def package_diagnostics(stream):
    steps=set(b'native-protocol runtime:scripts:check plugins:assets:build tsdown external-plugins:local-dist '
              b'check-cli-bootstrap-imports plugins:assets:copy runtime-postbuild build-stamp runtime-postbuild-stamp '
              b'ui:build write-build-info write-cli-startup-metadata'.split())
    signals=((b'Runtime script assets are stale','generated runtime assets out of date'),
             (b'The resolved OpenClaw build heap is','tsdown heap admission'),
             (b'heap out of memory','Node heap exhausted'),(b'No space left on device','disk full'),
             (b'Cannot find package','missing package'),(b'Cannot find module','missing module'),
             (b'ERR_PNPM_NO_OFFLINE_TARBALL','pnpm store lacks required tarball'),
             (b'ERR_PNPM_FETCH_401','registry refused anonymous fetch (401)'),
             (b'ERR_PNPM_FETCH_403','registry refused anonymous fetch (403)'),
             (b'ELIFECYCLE','pnpm lifecycle failed'), (b'ERR_MODULE_NOT_FOUND','ES module resolution failed'), (b'ERR_PNPM_RECURSIVE_RUN_FIRST_FAIL','workspace script failed'), (b'SIGKILL','child killed'), (b'ERR_DLOPEN_FAILED','native module load failed'),
             (b'Could not resolve host','dependency host unresolved'),(b'ENOTFOUND','DNS lookup failed'),
             (b'command not found','missing executable'),(b'Permission denied','permission denied'),
             (b'JavaScript build provenance does not match','dist/build-info.json provenance mismatch'),
             (b'Failed to clone','SwiftPM clone failed'),(b'Team ID mismatch','native Team ID audit failed'),
             (b'TeamIdentifier missing','native signing audit requires Team ID'),(b'Failed to verify','verification failed'))
    failed=[]; sites=[]; hints=[]; last='none'
    for raw in iter(lambda:stream.readline(16384),b''):
        line=re.sub(rb'\x1b\[[0-9;]*m',b'',raw).strip()
        match=re.fullmatch(rb'\[build-all\] ([a-z:-]+)(?: \(cache restored\)|( failed after) [^\n]+)?',line)
        if match and match[1] in steps:
            label=match[1].decode('ascii')
            if match[2]:
                if label not in failed: failed.append(label)
            else: last=label
        site=re.fullmatch(rb'pack-err (package-mac-app\.sh|mac-pnpm\.sh|swift-toolchain\.sh):([1-9][0-9]{0,4}) rc=([0-9]{1,3})',line)
        if site and len(sites)<3:
            location='%s:%d(rc=%d)' % (site[1].decode('ascii'),int(site[2]),int(site[3]))
            if location not in sites: sites.append(location)
        for needle, hint in signals:
            if needle.lower() in line.lower() and hint not in hints: hints.append(hint)
        for needle, label in [(b'Building JS','JS build'),(b'Building OpenClaw','Swift build'),(b'Compiling app icon','asset catalog'),
                              (b'Provisioning the matching','private runtime staging'),(b'Verifying app native','native closure'),
                              (b'Signing bundle','ad-hoc signing')]:
            if needle in line: step('package: '+label); break
    return (f'build-all failed={",".join(failed) or "not reported"}; last started={last}; '
            f'shell ERR={", ".join(sites) or "not reported"}; signals={", ".join(hints) or "unclassified"}')

def package(work):
    step('package: build in the admitted disposable checkout')
    dest = tmp/'package-203382'
    require(not os.path.lexists(dest), 'output already exists; use a clean worker')
    tools = dict(clean, PATH=os.environ['PATH'], CI='true', GIT_OPTIONAL_LOCKS='0',
                 GIT_TERMINAL_PROMPT='0', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null', COREPACK_ENABLE_DOWNLOAD_PROMPT='0')
    repo = src
    require(not os.path.lexists(repo/'dist/OpenClaw.app'), 'pre-existing candidate app; refusing to replace it')
    step('package: pinned tools, hoisted dependencies, full Xcode')
    require((repo/'node_modules/.bin/tsx').is_file(), 'stage frozen hoisted pnpm dependencies before calling package')
    pin=json.loads((repo/'package.json').read_bytes())['packageManager'].split('+')[0]
    require(run('node','--version',env=tools,cwd=repo).strip()==b'v24.22.1' and
            'pnpm@'+run('pnpm','--version',env=tools,cwd=repo).decode().strip()==pin, 'pinned Node/pnpm not available')
    step('package: check pre-staged Bun release cache and Metal toolchain')
    bun=json.loads((repo/'scripts/lib/openclaw-bun.json').read_bytes()); asset=bun['artifacts']['darwin-arm64']
    cache=repo/'.cache/openclaw-bun'/bun['tag']
    require(all((cache/name).is_file() and not (cache/name).is_symlink() for name in ('manifest.json','SHA256SUMS',asset['asset']))
            and digest(cache/asset['asset'])==asset['sha256'], 'stage complete pin-matched Bun cache (.cache/openclaw-bun/<tag>)')
    run('/usr/bin/xcrun','--sdk','macosx','metal','--version',env=tools)
    step('package: scripts/package-mac-app.sh (release configuration, arm64, ad hoc, no version override)')
    settings=dict(tools, BUILD_ARCHS='arm64', BUILD_CONFIG='release', BUNDLE_ID='ai.openclaw.mac',
                  SKIP_PNPM_INSTALL='1', SIGN_IDENTITY='-', ALLOW_ADHOC_SIGNING='1', CODESIGN_TIMESTAMP='off')
    print('PACKAGE_INPUT freeMiB='+str(shutil.disk_usage(repo).free//(1024**2))+' arm64 release hoisted=true',flush=True)
    launcher=r'''exec 3>&2; trap 'printf "pack-err %s:%d rc=%d\n" "${BASH_SOURCE[0]##*/}" "$LINENO" "$?" >&3' ERR; source "$0"'''
    with subprocess.Popen(['/bin/bash','-E','-c',launcher,'scripts/package-mac-app.sh'], cwd=repo, env=settings, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as child:
        evidence=package_diagnostics(child.stdout)
        code=child.wait()
        if code: raise Stop(f'packager exited {code}; {evidence}; freeMiB={shutil.disk_usage(repo).free//(1024**2)}; raw output withheld')
    app=repo/'dist/OpenClaw.app'
    run('/usr/bin/codesign','--verify','--deep','--strict',str(app),timeout=300)
    version, revision, generation, number=metadata(app)
    require(revision==commit and version==json.loads((repo/'package.json').read_bytes())['version'], 'packaged source/version mismatch')
    archive=work/'OpenClaw.zip'
    run('/usr/bin/ditto','-c','-k','--keepParent','--sequesterRsrc',str(app),str(archive),timeout=1200)
    checksum=digest(archive)
    dest.mkdir(); archive.rename(dest/archive.name)
    (dest/'manifest.json').write_text(json.dumps(dict(commit=revision,version=version,CFBundleVersion=number,
        buildId=generation,sha256=checksum,archive=archive.name))+'\n')
    print(f'PACKAGE_ONLY commit={revision} version={version} CFBundleVersion={number} buildId={generation} sha256={checksum}',flush=True)

released={'stable':('STABLE_ZIP','2026.11.11','17e32ff319bcb952b9038381052e168b10bb07d26b28e9228f6a03c5969d7329'),
          'schema':('SCHEMA_ZIP','2026.11.4','a33796869e74a33eded9661935b6fb23f3458de88644102211891414f026aa14')}
def unpack(work, key, variable, expected):
    require(re.fullmatch('[0-9a-f]{64}',expected or ''), 'missing trusted ZIP checksum')
    archive=Path(os.environ.get(variable,''))
    require(archive.is_absolute() and archive.is_file() and digest(archive)==expected, variable+' missing or checksum mismatch')
    directory=work/key; directory.mkdir()
    run('/usr/bin/ditto','-x','-k',str(archive),str(directory),timeout=600)
    app=directory/'OpenClaw.app'
    run('/usr/bin/codesign','--verify','--deep','--strict',str(app),timeout=300)
    require((app/'Contents/MacOS/openclaw-mac').is_file(),key+' lacks bundled openclaw-mac; cannot observe the native client')
    return app, metadata(app)

state=home/'.openclaw'; db=state/'state/openclaw.sqlite'; app=home/'Applications/OpenClaw.app'
label='ai.openclaw.gateway'; job=f'gui/{guest}/{label}'; plist=home/'Library/LaunchAgents'/f'{label}.plist'
port='18789'; marker='proof-'+secrets.token_hex(10); setting='Pacific/Honolulu'
def mac(*args): return json.loads(run(str(app/'Contents/MacOS/openclaw-mac'),*args,timeout=24))
def cli(*args): return json.loads(run(str(app/runtime/'bin/bun'),str(app/runtime/pkg/'openclaw.mjs'),*args,
                                env=dict(clean,OPENCLAW_SQLITE_LIBRARY=str(app/runtime/'lib/libsqlite3.dylib')),timeout=60))
def rpc(method,params): return cli('gateway','call',method,'--params',json.dumps(params),'--json')
def listener():
    raw=run('/usr/sbin/lsof','-nP','-iTCP:'+port,'-sTCP:LISTEN','-Fp',allow=(0,1))
    pids=set(int(line[1:]) for line in raw.splitlines() if line.startswith(b'p'))
    require(len(pids)<=1,'multiple Gateway listeners'); return next(iter(pids),0)
def jobpid():
    text=run('/bin/launchctl','print',job,allow=(0,3,113)).decode()
    found=re.search(r'^\s*pid = (\d+)\s*$',text,re.M); return int(found[1]) if found else 0
def native_pid():
    raw=run('/usr/bin/pgrep','-U',str(guest),'-x','OpenClaw',allow=(0,1)).split()
    require(len(raw)==1,'expected one packaged app process')
    pid=int(raw[0]); buf=ctypes.create_string_buffer(4096)
    require(ctypes.CDLL('/usr/lib/libproc.dylib').proc_pidpath(pid,buf,len(buf))>0 and
            Path(os.fsdecode(buf.value)).resolve()==(app/execfile).resolve(),'app process is not the installed bundle'); return pid
def descended(pid, owner):
    while pid>1 and owner>1:
        if pid==owner: return True
        parent=int(run('/bin/ps','-p',str(pid),'-o','ppid=').strip()); require(parent!=pid,'invalid process ancestry'); pid=parent
    return False
def running(meta):
    version, revision, generation, number=meta; native=native_pid(); gateway=listener()
    require(gateway and int(run('/bin/ps','-p',str(gateway),'-o','uid='))==guest,'missing synthetic Gateway listener')
    owner=jobpid() if mode!='fresh' else native
    require(descended(gateway,owner),'listener not owned by expected app/LaunchAgent')
    expected=state/'runtime'/generation
    require((state/'runtime/current').resolve()==expected and json.loads((expected/buildfile).read_bytes())==json.loads((app/runtime/buildfile).read_bytes()),'installed runtime generation mismatch')
    maps=run('/usr/sbin/lsof','-nP','-a','-p',str(gateway),'-d','txt','-Fn').decode().splitlines()
    require('n'+str(expected/'lib/libsqlite3.dylib') in maps,'serving process has not mapped expected generation SQLite')
    if mode!='fresh':
        definition=plistlib.loads(plist.read_bytes()); argv=definition['ProgramArguments']
        require(plist.stat().st_uid==guest and not plist.is_symlink() and definition['Label']==label and 'gateway' in argv
                and any(arg.startswith(str(expected/pkg)+'/') for arg in argv),'not the generation-specific managed Gateway service')
    status=mac('status','--no-launch','--timeout','3000','--json'); primary=status['primary']; connection=primary['connection']; url=urlsplit(primary['url'])
    require(status['app']['version']==version and status['app']['profile']=='default' and primary['mode']=='local'
            and connection['state']=='connected' and connection['gatewayVersion']==version and url.hostname in ('localhost','127.0.0.1','::1') and url.port==int(port), 'native client not connected to expected loopback server version')
    sockets=run('/usr/sbin/lsof','-nP','-a','-p',str(native),'-iTCP:'+port,'-sTCP:ESTABLISHED','-Fn').decode()
    require(re.search(r'->(?:127\.0\.0\.1|\[::1\]):18789(?:\s|$)',sockets),'no live native app socket to Gateway')
    return native,gateway,connection['gatewayVersion']

def evidence(meta,jobid):
    clients=rpc('system-presence',{}); paired=rpc('device.pair.list',{})
    require(not paired['pending'],'unexpected pending pairing')
    records=rpc('cron.list',{'includeDisabled':True})['jobs']
    matching=[row for row in records if row['id']==jobid and row['name']==marker and row['enabled'] is False and row['payload'].get('text')==marker]
    require(len(matching)==1,'seeded disabled cron record not readable by Gateway')
    require(cli('config','get','agents.defaults.userTimezone','--json')==setting,'non-default setting not preserved')
    with contextlib.closing(sqlite3.connect(db.as_uri()+'?mode=ro',uri=True,timeout=3)) as conn:
        conn.execute('BEGIN'); version=conn.execute('pragma user_version').fetchone()[0]
        require(version>0 and conn.execute("select schema_version from schema_meta where meta_key='primary'").fetchall()==[(version,)]
                and conn.execute('pragma quick_check').fetchall()==[('ok',)],'shared database schema/integrity unavailable')
    path=state/'client/credentials.sqlite'
    if not path.exists():
        require(version<29,'missing canonical client credential store'); path=db
    # Read-only observations of the synthetic stores, never seed or repair a key/token. No bytes leave the guest.
    with contextlib.closing(sqlite3.connect(path.as_uri()+'?mode=ro',uri=True,timeout=5)) as conn:
        conn.execute('BEGIN')
        identity=conn.execute("select device_id,public_key_pem,private_key_pem from device_identities where identity_key='primary'").fetchone()
        require(identity and all(identity),'missing original client keypair')
        tokens=[]
        for table,scope in [('device_auth_tokens',"''"),('gateway_origin_device_tokens','gateway_scope')]:
            if conn.execute('select 1 from sqlite_master where type=? and name=?',('table',table)).fetchone():
                tokens+=conn.execute('select '+scope+', token from '+table+' where device_id=? and role=?',(identity[0],'operator')).fetchall()
        require(tokens and all(row[1] for row in tokens),'missing original device credential')
    require(any(row.get('deviceId')==identity[0] and row.get('mode')=='ui' for row in clients),'no native UI presence for preserved device')
    paired_row=[row for row in paired['paired'] if row.get('deviceId')==identity[0]]
    require(len(paired_row)==1 and paired_row[0].get('approvedAtMs'),'no approval history for connected device')
    fingerprint=hashlib.sha256(json.dumps([identity,sorted(tokens),paired_row[0]['approvedAtMs']],separators=(',',':')).encode()).digest()
    native,gateway,server_version=running(meta)
    print(f'OBSERVED app={meta[0]} gateway={server_version} buildId={meta[2]} appPid={native} gatewayPid={gateway} schema={version} authenticated=true setting=true seededRecord=true',flush=True)
    return native,gateway,version,fingerprint

def pristine():
    step('verify clean account, default profile, LaunchAgent, app and port')
    require(not any(home.glob('.openclaw*')) and not any((home/'Library/Preferences').glob('ai.openclaw*')) and
            not any((home/'Library/LaunchAgents').glob('ai.openclaw*')) and not any((home/'Library/Application Support').glob('OpenClaw*')) and
            not os.path.lexists(app) and not os.path.lexists('/Applications/OpenClaw.app') and not listener() and
            not run('/usr/bin/pgrep','-U',str(guest),'-x','OpenClaw',allow=(0,1)), 'existing install, state, process or listener; will not clean or reuse it')
    for domain in (f'gui/{guest}',f'user/{guest}','system'):
        result=subprocess.run(['/bin/launchctl','print',domain+'/'+label],env=clean,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
        require(result.returncode in (3,113),'service already claimed or ownership could not be established')

def scenario(work):
    step('verify staged archives, signatures, embedded versions and generations')
    candidate,target=unpack(work,'candidate','CANDIDATE_ZIP',os.environ.get('CANDIDATE_ZIP_SHA256'))
    require(target[1]==commit and target[0]==json.loads((src/'package.json').read_bytes())['version'],'candidate archive not built from requested source/version')
    first,baseline=candidate,target
    if mode!='fresh':
        variable,expected,checksum=released[mode]
        first,baseline=unpack(work,'baseline',variable,checksum)
        require(baseline[0]==expected and baseline[2]!=target[2],'wrong release or identical runtime generation')
        print(f'PAIR old={baseline[0]}({baseline[3]}) candidate={target[0]}({target[3]}) distinctRuntimeBuildIds=true',flush=True)
        if mode=='schema':
            require(tuple(map(int,target[0].split('.')))>tuple(map(int,baseline[0].split('.'))) and target[3]>baseline[3],
                    'not a forward release/build pair for the schema upgrade')
        else:
            step('stable: manual bundle replacement only; no forward stable release or signed Sparkle transaction claimed')
    app.parent.mkdir(exist_ok=True)
    require(app.parent.resolve()==app.parent and app.parent.stat().st_uid==guest,'unsafe installation directory')
    if mode!='fresh': run('/usr/bin/defaults','write','ai.openclaw.mac','gatewayHosting','-string','service')
    shutil.move(str(first),str(app))
    def launch(meta):
        require(metadata(app)==meta,'installed app metadata mismatch')
        run('/usr/bin/open','-n',str(app)); return wait(lambda:running(meta),'automatic local setup/client connection or process provenance unavailable',240)
    step('launch baseline (fresh: first candidate launch); require native client and owned server')
    launch(baseline)
    step('seed one non-default setting and one disabled logical record')
    run(str(app/runtime/'bin/bun'),str(app/runtime/pkg/'openclaw.mjs'),'config','set','agents.defaults.userTimezone',setting,
        env=dict(clean,OPENCLAW_SQLITE_LIBRARY=str(app/runtime/'lib/libsqlite3.dylib')),timeout=60)
    wait(lambda:running(baseline),'baseline did not recover after config write')
    jobid=rpc('cron.add',{'name':marker,'enabled':False,'schedule':{'kind':'every','everyMs':86400000},
                         'sessionTarget':'main','wakeMode':'next-heartbeat','payload':{'kind':'systemEvent','text':marker}})['id']
    require(isinstance(jobid,str) and jobid,'Gateway did not acknowledge seed')
    step('observe baseline pairing, credentials, schema, settings and data')
    before=evidence(baseline,jobid); require(native_pid()==before[0],'app changed before quit')
    require(run('/usr/bin/osascript','-l','JavaScript','-e',
            f"ObjC.import('AppKit'); $.NSRunningApplication.runningApplicationWithProcessIdentifier({before[0]}).terminate").strip()==b'true',
            'macOS did not accept normal termination of the verified app PID')
    def retired(pid):
        try: os.kill(pid,0)
        except ProcessLookupError: return True
        return False
    wait(lambda:retired(before[0]),'owned app did not quit cleanly',45)
    if mode=='fresh': wait(lambda:retired(before[1]) and not listener(),'fresh app-owned Gateway did not quit',60)
    else:
        step('replace only the bundle at the same path; leave baseline LaunchAgent and state untouched')
        require(listener()==before[1] and descended(before[1],jobpid()),'old managed Gateway did not survive app quit')
        shutil.move(str(app),str(work/'retired.app')); shutil.move(str(candidate),str(app))
        require(listener()==before[1] and descended(before[1],jobpid()),'old Gateway lost before candidate launch')
    step('reopen candidate; require authenticated native reconnect without repair or reseeding')
    launch(target); wait(lambda:retired(before[1]),'old serving Gateway process still alive',60)
    after=evidence(target,jobid)
    require(before[0]!=after[0] and before[1]!=after[1] and before[3]==after[3], 'process cutover or credential/pairing continuity failed')
    require(after[2]>before[2] if mode=='schema' else after[2]>=before[2], 'required measured shared-state schema transition not observed')
    print('OBSERVED '+mode+': preserved keys, device tokens, pairing, settings and logical record; no Sparkle delivery tested',flush=True)
    if mode=='stable':
        print('NOT PROVEN: stable updater upgrade; observed manual replacement only.',file=sys.stderr); sys.exit(78)

try:
    qualify()
    work=Path(tempfile.mkdtemp(prefix='probe203382-',dir=tmp))
    clean['TMPDIR']=str(work)+'/'
    if mode=='package': package(work)
    else: scenario(work)
except (Exception,KeyboardInterrupt) as exc:
    detail=str(exc) if isinstance(exc,Stop) else ('missing input/file' if isinstance(exc,FileNotFoundError) else type(exc).__name__)
    print('NOT PROVEN: '+phase+': '+detail,file=sys.stderr); sys.exit(1)
finally:
    print('Controller must destroy this guest, including launchd, Keychain and scratch; export no raw state.',file=sys.stderr)
PY
