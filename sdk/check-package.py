import hashlib
import json
from pathlib import Path
import re
import sys
import tarfile


def check(condition, reason):
    if not condition:
        raise ValueError(reason)


archive, root, head, built_at = sys.argv[1:]
root = Path(root)
source = json.loads((root / 'package.json').read_bytes())
assets = root / 'dist/control-ui/assets'
check(all(any(assets.glob(pattern)) for pattern in ['*.js', '*.br', '*.gz']), 'missing release UI assets')
required = {'package.json', 'dist/build-info.json', 'dist/control-ui/index.html', 'dist/control-ui/sw.js'}
required.update(str(path.relative_to(root)) for path in assets.rglob('*')
                if path.is_file() and path.suffix not in {'.map', '.br'})
for subpath in ['web-media', 'media-store']:
    entry = source['exports'][f'./plugin-sdk/{subpath}']
    required.update(entry[key].removeprefix('./') for key in ['default', 'types'])
seen = set()
identities = {}
with tarfile.open(archive, 'r|gz') as package:
    for item in package:
        name = item.name.removeprefix('package/')
        if name not in required or item.name != 'package/' + name:
            continue
        check(item.isfile() and item.size > 0 and name not in seen, 'invalid package entry')
        seen.add(name)
        with package.extractfile(item) as packed:
            if name == 'package.json':
                manifest = json.load(packed)
                check(manifest['name'] == source['name'] == 'openclaw', 'wrong package')
                check(manifest['version'] == source['version'], 'wrong version')
                check(manifest['exports'] == source['exports'], 'not full production exports')
            else:
                content = packed.read()
                with (root / name).open('rb') as built:
                    check(hashlib.sha256(content).digest() == hashlib.sha256(built.read()).digest(),
                          'packed artifact differs from candidate build')
                if name == 'dist/build-info.json':
                    identities['runtime'] = json.loads(content)
                elif name == 'dist/control-ui/index.html':
                    match = re.search(rb'globalThis\.OPENCLAW_CONTROL_UI_BUILD_INFO=(\{[^<]+?\});</script>', content)
                    check(match is not None, 'missing packed UI build identity')
                    identities['ui'] = json.loads(match[1])
check(seen == required, 'missing packed SDK or UI file')
for info in identities.values():
    check((info.get('version'), info.get('commit'), info.get('builtAt')) ==
          (source['version'], head, built_at), 'release metadata does not identify candidate')
build_id = identities['ui'].get('buildId')
check(identities['ui'].get('release') is True and build_id not in (None, '', 'dev') and
      build_id == identities['runtime'].get('buildId'), 'inconsistent release build ID')
