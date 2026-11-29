import pathlib
import re
import subprocess
import sys


def report(log):
    paths = set(subprocess.check_output(['git', 'ls-files', '-z']).decode().split('\0'))
    symbols = None
    ansi = re.compile(r'\x1b\[[0-9;]*[a-zA-Z]')
    known = ('ENOENT', 'ERR_MODULE_NOT_FOUND', 'MODULE_NOT_FOUND', 'ERR_PNPM_FETCH_404',
             'ERR_PNPM_FETCH_403', 'EAI_AGAIN', 'ENOSPC', 'ENOMEM', 'ERR_PNPM_NO_GLOBAL_BIN_DIR',
             'EACCES', 'SIGKILL', 'SIGTERM', 'ERR_PACKAGE_PATH_NOT_EXPORTED', 'ETIMEDOUT')
    for raw in log:
        line = ansi.sub('', raw).strip()
        match = re.fullmatch(r'- ([a-z][a-z0-9-]{1,90}): removeAfter (\d{4}-\d\d-\d\d)', line)
        if match and '"'+match[1]+'"' in pathlib.Path('src/commands/doctor/shared/deprecation-compat.ts').read_text():
            return 'expired record: '+match[1]+'; removeAfter '+match[2]
        for code in known:
            if re.search(r'\b'+code+r'\b', line):
                name = next((n for n in ('rg', 'git', 'pnpm', 'knip', 'tsx', 'node') if re.search(r'\b'+n+r'\b', line)), None)
                return code + (': '+name if name else '') + location(line, paths)
        if 'Unused exports are not allowed:' in line or 'Unused files are not allowed:' in line:
            symbols = 'unused export or file'
            continue
        if symbols:
            file, _, name = line.partition(': ')
            if file in paths:
                if re.fullmatch(r'[a-zA-Z_$][\w$]{0,120}', name) and name in pathlib.Path(file).read_text(errors='replace'):
                    return symbols+': '+file+': '+name
                return symbols+': '+file
        if 'ERROR: Error loading ' in line:
            return 'Knip module resolution failed' + location(line, paths)
        for text in ('requires a Git base commit', 'not a valid object name', 'JavaScript heap out of memory', 'Could not resolve', 'Cannot find package', 'Cannot find module', 'SQLite worker ratchet failed', 'knip timed out'):
            if text.lower() in line.lower():
                return text + location(line, paths)
    return 'unclassified child failure (raw output withheld)'


def location(line, paths):
    for name in re.findall(r'(?:[\w.@-]+/)+[\w.-]+', line):
        parts = name.split('/')
        for index in range(len(parts)):
            suffix = '/'.join(parts[index:])
            if suffix in paths:
                return ': '+suffix
    return ''


with open(sys.argv[1], encoding='utf8', errors='replace') as child:
    print(report(child))
