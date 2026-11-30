"""Trusted host boundary for the single catalog recovery artifact. No repository imports."""

import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys

CATALOG = 'ui/src/i18n/.i18n/catalog-fallbacks.json'
LIMIT = 65536
LOCALES = frozenset('ar ca de es fa fr hi id it ja-JP ko nl pl pt-BR ru sv th tr uk vi zh-CN zh-TW'.split())


def insist(ok):
    if not ok:
        raise ValueError('catalog rejected')


def checked_bytes(data):
    def unique(pairs):
        obj = dict(pairs)
        insist(len(obj) == len(pairs))
        return obj

    insist(0 < len(data) <= LIMIT)
    obj = json.loads(data.decode('ascii'), object_pairs_hook=unique)
    insist(type(obj) is dict and list(obj) == ['fallbacks', 'sourceHash', 'version'])
    insist(type(obj['version']) is int and obj['version'] == 1)
    insist(type(obj['sourceHash']) is str and re.fullmatch('[0-9a-f]{64}', obj['sourceHash']))
    fallback = obj['fallbacks']
    insist(type(fallback) is dict and len(fallback) <= 256)
    for key, locales in fallback.items():
        insist(len(key) <= 160 and re.fullmatch(r'[A-Za-z][A-Za-z0-9_-]*(?:\.[A-Za-z0-9_-]+)*', key))
        insist(not {'constructor', 'prototype', '__proto__'}.intersection(key.split('.')))
        insist(type(locales) is list and 0 < len(locales) <= len(LOCALES))
        insist(all(type(locale) is str and locale in LOCALES for locale in locales) and len(set(locales)) == len(locales))
    insist(data == (json.dumps(obj, indent=2, ensure_ascii=True, allow_nan=False)+'\n').encode('ascii'))
    return data


def read_catalog(temp):
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    directory = os.open(temp, flags)
    try:
        for component in ('work/source/'+CATALOG).split('/')[:-1]:
            child = os.open(component, flags, dir_fd=directory)
            os.close(directory)
            directory = child
        fd = os.open('catalog-fallbacks.json', os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
        with os.fdopen(fd, 'rb') as handle:
            info = os.fstat(fd)
            insist(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and not (info.st_mode & 0o7111))
            insist(0 < info.st_size <= LIMIT)
            data = handle.read(LIMIT+1)
            insist(len(data) == info.st_size)
            return checked_bytes(data)
    finally:
        os.close(directory)


def main(mode):
    insist(mode in ('before', 'after'))
    temp = Path(os.environ['RUNNER_TEMP'])
    pins = json.loads((temp/'harness/proof/pins.json').read_bytes())
    data = read_catalog(temp)
    blob = hashlib.sha1(b'blob '+str(len(data)).encode()+b'\0'+data).hexdigest()
    original = pins['catalogBlob']
    insist(re.fullmatch('[0-9a-f]{40}', original))
    if mode == 'before':
        insist(blob == original)
        return
    if blob != original:
        dest = temp/'verified-catalog'
        dest.mkdir(mode=0o700, exist_ok=False)
        with (dest/'catalog-fallbacks.json').open('xb') as out:
            out.write(data)
        print('catalog SHA-256:', hashlib.sha256(data).hexdigest())
    with open(os.environ['GITHUB_OUTPUT'], 'a', encoding='ascii') as output:
        output.write('drift='+('true' if blob != original else 'false')+'\n')


if __name__ == '__main__':
    try:
        main(*sys.argv[1:])
    except (ValueError, RecursionError, OSError, KeyError, TypeError):
        sys.exit('Catalog validation failed; no recovery upload permitted.')
