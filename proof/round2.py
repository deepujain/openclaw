"""Round-two comparison, run only in the offline secretless Linux job."""
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

PROOF = Path('/proof')
PREVIOUS = 'a7beacc8f753315171572f3fa6db10f6463fafc8'
FINDINGS = {'dev-retired-during-lookup', 'host-event-during-failure-format', 'stable-null-sha-no-error'}


def need(condition, message):
    if not condition:
        raise SystemExit(message)


def unique(pairs):
    result = dict(pairs)
    need(len(result) == len(pairs), 'duplicate JSON key')
    return result


def load(path):
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def git(*args):
    return subprocess.check_output(['git', *args], text=True).strip()


def main():
    need(Path.cwd() == Path('/work/source') and os.getuid() != 0 and
         {p.name for p in Path('/sys/class/net').iterdir()} == {'lo'}, 'offline container only')
    manifest = load(PROOF / 'round2.json')
    need(manifest.keys() == {'state', 'previousTree', 'sourceTree', 'deltaSha256', 'cases'} and
         manifest['state'] == 'ready' and manifest['previousTree'] == PREVIOUS, 'round two is not sealed')
    source = manifest['sourceTree']
    need(re.fullmatch('[0-9a-f]{40}', source) and source != PREVIOUS, 'invalid candidate source tree')
    need(hashlib.sha256((PROOF / 'round2.patch').read_bytes()).hexdigest() == manifest['deltaSha256'], 'delta digest mismatch')
    by_file = {}
    ids = set()
    for case in manifest['cases']:
        need(case.keys() == {'finding', 'file', 'title', 'line', 'messageContains'}, 'invalid case fields')
        finding, file, title = case['finding'], case['file'], case['title']
        need(finding in FINDINGS and re.fullmatch(r'(?:src|ui/src)/(?:[\w-]+/)*[\w.-]+\.test\.tsx?', file, re.ASCII), 'invalid case identity')
        need(isinstance(title, str) and title.strip() and type(case['line']) is int and case['line'] > 0 and
             isinstance(case['messageContains'], str) and case['messageContains'].strip(), 'unbound red assertion')
        cases = by_file.setdefault(file, {})
        need(title not in cases, f'duplicate title: {file}: {title}')
        cases[title] = case
        ids.add(finding)
    need(ids == FINDINGS, 'missing a round-two finding')
    mode, *args = sys.argv[1:]
    if mode == 'source':
        print(source)
        return
    delta = git('diff', '--name-only', '--no-renames', PREVIOUS, source).splitlines()
    need(set(by_file) <= set(delta), 'each case must use a changed test file')
    if mode == 'files':
        print('\n'.join(sorted(by_file)))
        return
    need(mode == 'run' and len(args) == 3 and args[0] in {'previous', 'candidate'}, 'wrong invocation')
    side, product_tree, tested_tree = args
    red = side == 'previous'
    need(git('write-tree') == tested_tree, 'wrong starting tree')
    if red:
        need(set(git('diff', '--name-only', '--no-renames', product_tree, tested_tree).splitlines()) == set(by_file), 'overlay is not test-only')
    else:
        need(tested_tree == product_tree, 'unexpected candidate overlay')
    runs = []
    for number, (file, cases) in enumerate(sorted(by_file.items())):
        blob = git('rev-parse', f'{source}:{file}')
        need(blob == git('rev-parse', f':{file}') == git('hash-object', '--no-filters', file), 'test bytes differ')
        report = Path(f'/work/round2-{number}.json')
        need(not report.exists(), 'stale report')
        command = ['pnpm', 'test', file, '--maxWorkers=1', '--reporter=default', '--reporter=/proof/round2-reporter.mjs']
        status = subprocess.run(command, env={**os.environ, 'ROUND2_REPORT': str(report)}).returncode
        result = load(report)
        need(status == int(red) and result['reason'] == ('failed' if red else 'passed') and result['unhandled'] == 0, f'wrong process result: {file} ({status})')
        suite, = result['suites']
        need(suite['path'] == str(Path(file).resolve()) and not suite['errors'], f'wrong module or suite failure: {file}')
        seen = set()
        for test in suite['tests']:
            title = test['title']
            need(all(state == 'pass' for state in test['hooks']), f'hook failure: {title}')
            if title in cases:
                need(title not in seen, f'ambiguous case: {title}')
                seen.add(title)
            if red and title in cases:
                case = cases[title]
                error, = test['errors']
                frame = rf'(?:^|[\s(])(?:file://)?{re.escape(str(Path(file).resolve()))}:{case["line"]}:\d+(?:\)|\s|$)'
                location = any(entry['file'] == str(Path(file).resolve()) and entry['line'] == case['line'] for entry in error['frames']) or re.search(frame, error.get('stack') or '')
                need(test['state'] == 'failed' and error['name'] == 'AssertionError' and
                     case['messageContains'] in error['message'] and location, f'wrong failure: {title}')
            else:
                need(test['state'] == 'passed' and not test['errors'], f'unexpected test result: {title}')
        need(seen == cases.keys(), f'missing cases: {cases.keys() - seen}')
        runs.append({'file': file, 'blob': blob, 'exit': status, 'report': result})
    receipt = {'side': side, 'sourceTree': source if not red else PREVIOUS, 'productTree': product_tree,
               'testedTree': tested_tree, 'manifestSha256': hashlib.sha256((PROOF / 'round2.json').read_bytes()).hexdigest(), 'runs': runs}
    with Path(f'/result/round2-{side}.json').open('x') as output:
        json.dump(receipt, output, indent=2)
        output.write('\n')


if __name__ == '__main__':
    main()
