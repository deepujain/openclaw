"""Hosted controller. No candidate stdout, files or commands return to the runner."""
import hashlib
import os
from pathlib import Path
import subprocess as sp
import sys
import uuid

root = Path(os.environ['PROOF_ROOT']).resolve(strict=True)
source = root / 'source'
seed = root / 'prepare'
drivers = root / 'drivers'
lane = sys.argv[1]
base = '3f17289415e23fd525c0c6f6ed43dde3fb704a56'
tree = '93a061b3a2d93ef95979bdfb8f9866207ccd0a34'
gitdir = root / 'git'
assert lane in ('ts', 'swift', 'lookup') and os.environ['RUNNER_ENVIRONMENT'] == 'github-hosted'
assert root.parent == Path('/private/tmp') and Path.cwd() == source and os.uname().machine == 'arm64'
assert not os.geteuid() == 0
os.chdir(root / 'control')
phases = ['prepare'] + (['before'] if lane == 'lookup' else []) + ['install', 'test']
label = 'org.example.lookup.' + str(uuid.uuid4())
drivers.mkdir()
for name in ('focused.sh', 'lookup.mjs'):
    (drivers / name).write_bytes((root / 'control' / name).read_bytes())
index_pin = hashlib.sha256((gitdir/'index').read_bytes()).digest()
(drivers/'tracked').write_bytes(sp.check_output(['/usr/bin/git', '--git-dir='+str(gitdir), 'ls-tree', '-rz', tree], stdin=sp.DEVNULL))
canary = root / 'control' / 'deny-probe'
canary.write_bytes(b'control')
command_files = [Path(os.environ[key]).resolve(strict=True) for key in ('HOST_ENV_FILE', 'HOST_OUTPUT_FILE')]
assert all(item.is_file() and root not in item.parents for item in command_files)

def checked(argv, **opts):
    return sp.check_output(argv, stdin=sp.DEVNULL, stderr=sp.DEVNULL, **opts).decode().strip()

xcode = None
for app in sorted(Path('/Applications').glob('Xcode*.app')) if lane == 'swift' else ():
    developer = app.resolve() / 'Contents/Developer'
    env = dict(os.environ, DEVELOPER_DIR=str(developer))
    try:
        if checked(['/usr/bin/xcodebuild', '-version'], env=env) != 'Xcode 26.6\nBuild version 17F113': continue
        sdk = checked(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-version'], env=env)
        swift = checked(['/usr/bin/xcrun', 'swift', '--version'], env=env).split('Swift version ')[1].split()[0]
        if tuple(map(int, sdk.split('.')[:2])) < (26, 2) or tuple(map(int, swift.split('.')[:2])) < (6, 3): continue
        xcode = developer; break
    except (sp.SubprocessError, ValueError, IndexError): continue
if lane == 'swift':
    if not xcode: sys.exit('BLOCKED pinned Xcode/Swift/SDK not present')
    print('TOOLS Xcode=26.6 build=17F113 Swift='+swift+' SDK='+sdk, flush=True)
else:
    xcode = Path(checked(['/usr/bin/xcode-select', '-p'])).resolve(strict=True)
    assert xcode == Path('/Library/Developer/CommandLineTools') or (xcode.parent.name == 'Contents' and xcode.parents[1].suffix == '.app' and xcode.parents[2] == Path('/Applications'))

for phase in phases:
    work = root / phase
    work.mkdir()
    for suffix in ('-home', '-tmp'): (work / (phase+suffix)).mkdir()
    if phase in ('install','test'): continue
    checkout = work / 'base'; checkout.mkdir()
    env = dict(os.environ, GIT_INDEX_FILE=str(root / (phase+'.index')), GIT_DIR=str(gitdir), GIT_WORK_TREE=str(checkout))
    checked(['/usr/bin/git', 'read-tree', base], env=env, cwd=checkout)
    checked(['/usr/bin/git', 'checkout-index', '--all', '--index'], env=env, cwd=checkout)
    checked(['/usr/bin/git', 'diff-files', '--quiet', '--'], env=env, cwd=checkout)

profile = '''(version 1)
(deny default)
(allow process-fork process-exec)
(allow signal (target same-sandbox))
(allow file-read-data (literal "/"))
(allow sysctl-read (sysctl-name-prefix "hw.") (sysctl-name-prefix "machdep.cpu.")
  (sysctl-name "kern.osrelease") (sysctl-name "kern.ostype") (sysctl-name "kern.osversion")
  (sysctl-name "kern.osproductversion") (sysctl-name "kern.argmax") (sysctl-name "kern.maxfilesperproc"))
(allow file-read-metadata (literal "/") (literal "/tmp") (literal "/var") (literal "/etc")
  (literal "/private") (literal "/private/tmp") (literal (param "ROOT")) (literal (param "SEED")))
(allow file-read* file-map-executable (subpath "/System/Library") (subpath "/usr/lib") (subpath "/usr/libexec")
  (subpath "/usr/bin") (subpath "/bin") (subpath "/sbin") (subpath "/usr/sbin") (subpath "/usr/share")
  (subpath (param "XCODE")) (subpath "/Library/Developer/CommandLineTools") (subpath (param "DRIVERS"))
  (subpath (param "TOOLS")) (subpath (param "STORE")) (subpath (param "SWIFTDEPS")) (subpath (param "WORK")))
(allow file-read* (literal "/dev/random") (literal "/dev/urandom") (literal "/dev/null") (literal "/dev/zero")
  (literal "/private/etc/localtime") (literal "/private/etc/hosts") (literal "/private/etc/resolv.conf")
  (literal "/private/etc/services") (subpath "/private/etc/ssl"))
(allow file-write* (subpath (param "WORK")) (literal "/dev/null"))
'''
probe = '''import errno, os, signal, socket, subprocess, sys
def refused(path, flags):
    try: fd=os.open(path, flags)
    except OSError as exc: assert exc.errno in (errno.EPERM, errno.EACCES); return
    os.close(fd); raise RuntimeError('unexpected access')
for target in sys.argv[2:5]:
    refused(target, os.O_RDONLY); refused(target, os.O_WRONLY)
refused(sys.argv[5], os.O_WRONLY)
child = subprocess.Popen(['/bin/sleep','3'])
child.terminate()
assert child.wait(timeout=2) == -signal.SIGTERM
if sys.argv[1] not in ('install','test'): refused(sys.argv[6], os.O_RDONLY)
else:
    refused(sys.argv[7], os.O_WRONLY); refused(sys.argv[8], os.O_WRONLY)
if sys.argv[1]!='prepare':
    for addr in ('127.0.0.1','169.254.169.254','192.0.2.1'):
        try:
            with socket.socket() as client:
                client.settimeout(1); code=client.connect_ex((addr,443))
        except OSError as exc: code=exc.errno
        assert code in (errno.EPERM, errno.EACCES)
os.open(os.path.join(os.environ['TMPDIR'],'probe'), os.O_CREAT|os.O_EXCL|os.O_WRONLY,0o600)
'''
bind_probe = '''import errno, socket
with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
    sock.bind(('127.0.0.1', 0)); host, port = sock.getsockname()
    assert host == '127.0.0.1' and port > 0
for addr in [('0.0.0.0',0),('127.0.0.1',port)]:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        try: sock.bind(addr)
        except OSError as error: assert error.errno in (errno.EPERM,errno.EACCES)
        else: raise RuntimeError('bind scope too broad')
'''
audit = r'''import hashlib, os, stat, sys
from pathlib import Path
source, manifest, gitdir = map(Path,sys.argv[1:])
assert (source/'.git').is_file() and not (source/'.git').is_symlink() and (source/'.git').read_bytes() == ('gitdir: '+str(gitdir)+'\n').encode()
flags = os.O_RDONLY | os.O_NOFOLLOW
rootfd = os.open(source, flags | os.O_DIRECTORY)
for row in manifest.read_bytes().split(b'\0')[:-1]:
    entry, path = row.split(b'\t',1); mode, kind, oid = entry.split()
    assert kind == b'blob' and mode in (b'120000',b'100644',b'100755')
    components = path.split(b'/'); folder = os.dup(rootfd)
    try:
        for part in components[:-1]:
            nested = os.open(part,flags|os.O_DIRECTORY,dir_fd=folder); os.close(folder); folder=nested
        name=components[-1]
        if mode == b'120000':
            target=os.readlink(name,dir_fd=folder); digest=hashlib.sha1(b'blob %d\0'%len(target)+target)
        else:
            with os.fdopen(os.open(name,flags|os.O_NONBLOCK,dir_fd=folder),'rb') as stream:
                info=os.fstat(stream.fileno()); assert stat.S_ISREG(info.st_mode) and bool(info.st_mode & stat.S_IXUSR)==(mode==b'100755')
                digest=hashlib.sha1(b'blob %d\0'%info.st_size)
                for chunk in iter(lambda:stream.read(262144),b''): digest.update(chunk)
        assert digest.hexdigest().encode()==oid
    finally: os.close(folder)
'''

for phase in phases:
    work = root / phase
    home = str(work / (phase+'-home'))
    candidate_phase = phase in ('install','test')
    cwd = source if candidate_phase else work / 'base'
    rules = profile
    if phase == 'prepare':
        rules += '''(allow network-outbound (remote tcp "*:443") (remote udp "*:53"))
(allow mach-lookup (global-name "com.apple.SystemConfiguration.DNSConfiguration") (global-name "com.apple.system.opendirectoryd.libinfo"))
'''
    elif candidate_phase:
        rules += '''(allow file-read* (subpath (param "GITDIR")))
(allow file-read* file-write* file-map-executable (subpath (param "SOURCE")))
(deny file-write* (literal (param "SOURCE")) (subpath (param "GITFILE")) (subpath (param "GITDIR")))
'''
        if phase == 'test' and lane == 'swift': rules += '(allow network-bind (local tcp "127.0.0.1:0"))\n'
    rules += '''(deny process-exec (literal "/usr/bin/sudo") (literal "/usr/bin/su") (literal "/usr/bin/codesign")
  (literal "/usr/bin/security") (literal "/usr/bin/ssh") (literal "/usr/bin/osascript"))
'''
    definitions = dict(ROOT=root, WORK=work, SEED=seed, TOOLS=seed/'tools', STORE=seed/'store', SWIFTDEPS=seed/'swift-build', DRIVERS=drivers,
                       XCODE=xcode.parents[1] if xcode.parent.name == 'Contents' else xcode, SOURCE=source, GITDIR=gitdir, GITFILE=source/'.git')
    command = ['/usr/bin/sandbox-exec', *['-D'+key+'='+str(value) for key,value in definitions.items()], '-p', rules]
    env = dict(PATH='/usr/bin:/bin:/usr/sbin:/sbin', HOME=home, CFFIXED_USER_HOME=home, TMPDIR=str(work / (phase+'-tmp'))+'/',
               LC_ALL='C', CI='true', WORK=str(work), SEED=str(seed), DRIVERS=str(drivers), CANDIDATE=str(source), LABEL=label, XDG_RUNTIME_DIR=home,
               DEVELOPER_DIR=str(xcode), GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null', GIT_TERMINAL_PROMPT='0',
               GIT_NO_REPLACE_OBJECTS='1', GIT_ALLOW_PROTOCOL='https' if phase=='prepare' else 'file',
               RUNNER_OS='macOS', RUNNER_ENVIRONMENT='github-hosted')
    opts = dict(cwd=cwd, env=env, stdin=sp.DEVNULL, stdout=sp.DEVNULL, stderr=sp.DEVNULL, close_fds=True, start_new_session=True)
    if sp.run(command+['/usr/bin/python3','-IBS','-c',probe,phase,str(canary),*map(str,command_files),str(drivers/'focused.sh'),str(source/'package.json'),str(source/'.git'),str(gitdir/'index')], **opts).returncode:
        sys.exit('BLOCKED '+phase+' OS boundary or tool unavailable; no product invocation in phase')
    if phase=='test' and lane=='swift' and sp.run(command+['/usr/bin/python3','-IBS','-c',bind_probe], **opts).returncode:
        sys.exit('BLOCKED Swift bind-only ephemeral loopback boundary')
    rc = sp.run(command+['/bin/bash','--noprofile','--norc',str(drivers/'focused.sh'),phase,lane], **opts).returncode
    if candidate_phase:
        read_only=profile+'(allow file-read* (subpath (param "SOURCE")))\n(deny file-write*)\n(deny process-fork)\n'
        audit_opts=dict(opts,cwd=root,env={'PATH':'/usr/bin:/bin','HOME':'/var/empty','DEVELOPER_DIR':str(xcode)})
        result=sp.run(command[:-1]+[read_only,'/usr/bin/python3','-IBS','-c',audit,str(source),str(drivers/'tracked'),str(gitdir)],timeout=600,**audit_opts)
        if result.returncode or hashlib.sha256((gitdir/'index').read_bytes()).digest()!=index_pin:
            sys.exit('BLOCKED '+phase+' tracked bytes, modes, gitfile or protected index mismatch')
    if rc: sys.exit(('BLOCKED/inconclusive' if phase=='prepare' or rc==2 else 'NOT PASSED')+' '+lane+'/'+phase+' rc='+str(rc)+'; not a regression diagnosis')
    receipt = {'prepare':'fresh pinned inputs prepared','install':'offline install; tracked tree and protected index checked','before':'native=113 adapter=ENOENT reader=refused RED',
               'test':{'lookup':'native=113 adapter=found reader=absent GREEN','ts':'10 file receipts + one named recovery case','swift':'build-tests + 5 named suite completion receipts'}[lane]}
    print(lane+'/'+phase+': '+receipt[phase], flush=True)
