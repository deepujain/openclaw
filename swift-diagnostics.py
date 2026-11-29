import os
import re
import subprocess
import sys


LOCATED = re.compile(rb'(?P<file>[^\x00-\x1f|]+?\.(?:swift|h|hpp|c|cc|cpp|m|mm|modulemap)):(?P<line>\d{1,7})(?::(?P<col>\d{1,5}))?: (?:fatal )?error: (?P<body>.+)')
DRIVER = re.compile(rb'(?:(?:swiftc|swift-frontend|clang|ld|swift-build): )?(?:fatal )?error: (?P<body>.+)')
SIGNATURES = (
    (rb'cannot find .+ in scope', 'cannot find declaration in scope'),
    (rb'has no member', 'type has no such member'),
    (rb'no such module|unable to find module dependency|missing required module', 'required module not found'),
    (rb'main actor.isolated|actor.isolated', 'actor isolation violation'),
    (rb'sendable|sending .+ risks causing data races', 'sendability or data race diagnostic'),
    (rb'cannot convert value of type', 'value cannot convert to expected type'),
    (rb'cannot infer|could not be inferred|ambiguous', 'type inference or overload ambiguity'),
    (rb'missing argument|extra argument|incorrect argument label', 'call argument mismatch'),
    (rb'does not conform to protocol', 'protocol conformance missing'),
    (rb'inaccessible due to|protection level', 'declaration is inaccessible'),
    (rb'only available in|requires macos', 'deployment target availability mismatch'),
    (rb'cannot be used on instance|cannot be used on type', 'instance/type member mismatch'),
    (rb'not marked with .?await|not marked with .?try', 'required await/try missing'),
    (rb'not covered by|must be exhaustive', 'switch coverage incomplete'),
    (rb'undefined symbols|symbol\(s\) not found', 'linker unresolved symbol'),
    (rb'no space left', 'insufficient disk space'),
    (rb'package.resolved|automatic dependency resolution is disabled', 'locked dependency resolution failed'),
    (rb'failed to clone|could not resolve host|failed downloading', 'dependency fetch failed'),
    (rb'checksum', 'dependency checksum mismatch'),
    (rb'no such file|cannot open|unable to (?:read|open|load)', 'required build input unavailable'),
    (rb'unknown argument|unsupported option', 'unsupported compiler option'),
    (rb'failed due to signal|killed', 'compiler process terminated by signal'),
    (rb'emit-module command failed', 'module emission command failed'),
    (rb'linker command failed', 'link command failed'),
    (rb'compile command failed', 'compile command failed'),
)


def tracked_sources():
    listing = subprocess.run(['/usr/bin/git', '--no-lazy-fetch', 'ls-tree', '-rz', '--full-tree', 'HEAD'],
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if listing.returncode:
        return {}
    files = {}
    for entry in listing.stdout.split(b'\0'):
        meta, sep, name = entry.partition(b'\t')
        if sep and re.fullmatch(rb'100(?:644|755) blob [0-9a-f]{40}', meta):
            files[name] = meta.split()[-1][:12].decode('ascii')
    return files


def summarize(lines, files, cwd):
    located, driver = [], []
    for raw in lines:
        if len(raw) > 8192:
            continue
        header = re.sub(rb'\x1b\[[0-9;]*m', b'', raw).strip()
        match = LOCATED.fullmatch(header)
        if match:
            path = os.path.normpath(match['file'])
            if os.path.isabs(path):
                path = os.path.relpath(path, cwd)
            blob = files.get(path, 'unmapped')
            location = f"blob={blob} line={int(match['line'])} col={int(match['col'] or b'0')}"
            group = located
        else:
            match = DRIVER.fullmatch(header)
            if not match:
                continue
            location, group = 'driver', driver
        message = match['body'].lower()
        reason = next((label for pattern, label in SIGNATURES if re.search(pattern, message)), 'unclassified error header')
        record = f'SWIFT_DIAG {location} reason={reason}'
        if record not in group and len(group) < 6:
            group.append(record)
    return (located + driver)[:6] or ['SWIFT_DIAG no recognized error header in scanned log']


def log_lines(log):
    limit = 8 * 1024 * 1024
    size = os.fstat(log.fileno()).st_size
    if size <= 2 * limit:
        yield from log.read(2 * limit).split(b'\n')
    else:
        yield from log.read(limit).split(b'\n')[:-1]
        log.seek(-limit, os.SEEK_END)
        yield from log.read(limit).split(b'\n')[1:]


if __name__ == '__main__':
    with open(sys.argv[1], 'rb') as log:
        print(*summarize(log_lines(log), tracked_sources(), os.getcwdb()), sep='\n')
