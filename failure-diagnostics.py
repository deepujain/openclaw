import hashlib
import json
import os
import re
import sys
from pathlib import Path


def sample(path):
    limit = 256 * 1024
    with open(path, 'rb') as log:
        first = log.read(limit)
        if len(first) == limit:
            log.seek(max(limit, os.fstat(log.fileno()).st_size - limit))
        return (first + b'\n' + log.read(limit)).decode(errors='replace').lower()


HOOK = (
    ('missing helper:', 'required formatting helper missing from the staged snapshot'),
    ('formatter returned no output', 'formatter produced no output for a partial stage; inspect the staged version'),
    ('blocked staged content', 'content guard matched; review the staged change without publishing matched values'),
    ('cannot read the private literal file', 'configured content-guard input unreadable; check hook configuration'),
    ('empty or invalid', 'invalid content-guard input; inspect its format privately'),
    ('git could not', 'content guard could not inspect Git state; check the disposable index and objects'),
    ('formatter', 'format stage failed; check pinned formatter availability and staged formatting'),
    ('freshness check', 'freshness stage failed; check generated outputs against the staged tree'),
    ('cannot locate the checkout root', 'hook could not resolve the disposable checkout'),
    ('command not found', 'required hook tool missing; check the isolated PATH'),
    ('err_module_not_found', 'hook module missing; check provisioned workspace dependencies'),
    ('cannot find module', 'hook module missing; check provisioned workspace dependencies'),
    ('unable to create', 'Git could not create a file; check disposable index locks and permissions'),
    ('nothing to commit', 'staged snapshot is empty; check the candidate index'),
    ('not a git repository', 'invalid scratch repository; check hook cwd'),
    ('no space left', 'disk full; check scratch capacity'),
)


def category(text):
    terms = (
        (r'no test files|no tests found', 'test discovery'),
        (r'cannot find module|err_module_not_found|failed to resolve import', 'module resolution'),
        (r'timed out|timeout|exceeded timeout', 'timeout'),
        (r'snapshot', 'snapshot assertion'),
        (r'to have been called|spy|tohavebeencalled', 'mock call assertion'),
        (r'to throw|rejects|resolves|promise rejected|did not throw', 'exception or promise assertion'),
        (r'to be less than|to be greater than', 'numeric bound assertion'),
        (r'deeply equal|strict equality|to equal|to be |to match|to contain', 'value or shape assertion'),
        (r'assertionerror|assertion failed', 'assertion'),
        (r'typeerror|referenceerror|syntaxerror', 'runtime or transform error'),
    )
    return next((label for pattern, label in terms if re.search(pattern, text.lower())), 'unclassified failure')


def key(text):
    return hashlib.sha256(text.encode('utf-8', errors='replace')).hexdigest()[:12]


def location(row, title, source):
    loc = row.get('location') or {}
    line = loc.get('line') if isinstance(loc, dict) else None
    if type(line) is int and 0 < line <= len(source):
        return line
    for num, text in enumerate(source, 1):
        for literal in re.findall(r'''["']([^"'\\]{6,200})["']\s*,''', text):
            parts = re.split(r'%[sdijo#]|\$\w+', literal)
            if re.fullmatch('.*?'.join(map(re.escape, parts)), title):
                return num
    return 0


def vitest(report, file, log):
    if not report.is_file() or report.is_symlink() or report.stat().st_size > 16 * 1024 * 1024:
        return ['VITEST_FAIL suite=selected-file test=unavailable reason='+category(sample(log))]
    try:
        rows = json.loads(report.read_bytes())['testResults']
        suite, = [row for row in rows if os.path.realpath(row['name']) == os.path.realpath(file)]
        source = Path(file).read_text().splitlines()
        output = []
        for index, row in enumerate(suite['assertionResults'], 1):
            if row.get('status') != 'failed':
                continue
            title = row.get('title', '')[:512]; parents = '/'.join(row.get('ancestorTitles', []))
            messages = ' '.join(str(msg)[:2048] for msg in row.get('failureMessages', [])[:3])
            aliases = [('installs only into the captured, empty GUI slot:', 'captured-slot-install'), ('retains ', 'transaction-retention'), ('bounds the runtime read by the supplied deadline', 'runtime-deadline'), ('bounds the enabled read by the supplied deadline', 'enabled-deadline'), ('stops only the captured app definition:', 'captured-definition-stop')]
            alias = next((label for prefix, label in aliases if title.startswith(prefix)), 'case')
            output.append(f'VITEST_FAIL suite={key(parents) if parents else "file-root"} test={alias}:{key(parents+chr(0)+title)} case={index} line={location(row,title,source)} reason={category(messages)}')
            if len(output) == 6: break
        return output or ['VITEST_FAIL suite=selected-file test=unavailable reason='+category(str(suite.get('message', ''))[:4096] or sample(log))]
    except (ValueError, KeyError, TypeError, AttributeError, OSError):
        return ['VITEST_FAIL suite=selected-file test=unavailable reason=invalid per-file report']


if __name__ == '__main__':
    if sys.argv[1] == 'vitest':
        print(*vitest(Path(sys.argv[2]), sys.argv[3], sys.argv[4]), sep='\n')
    elif sys.argv[1] == 'hook':
        raw = sample(sys.argv[2]); reasons = list(dict.fromkeys(reason for token, reason in HOOK if token in raw))
        for reason in reasons[:3] or ['no recognized reason; inspect the hook and staged snapshot privately']:
            print('HOOK_FAIL '+reason)
    else:
        sys.exit(2)
