"""Read and compare two complete, bounded scanner outputs from this hosted run."""
import json
import re
import sys
from pathlib import Path

KINDS = ('production', 'full-tree', 'script')
def require(condition, problem):
    if not condition:
        raise ValueError(problem)
def parse(text, side, tree, actual_status):
    lines = text.splitlines()
    start = f'KNIP_BEGIN side={side} tree={tree}'
    end = f'KNIP_END side={side} tree={tree} rc={actual_status}'
    require(lines.count(start) == lines.count(end) == 1 and lines[-1] == end, 'missing or incomplete scanner result')
    require(actual_status in (0,1), 'unexpected scanner process status')
    findings = {}
    stream = iter(lines[lines.index(start)+1:-1])
    for line in stream:
        delay = re.fullmatch(r'\[deadcode\] Knip (production|full-tree|script) unused-export scan still running after \d+s\.', line)
        clean = re.fullmatch(r'\[deadcode\] Knip (production|full-tree|script) unused-export scan passed with 0 entries\.', line)
        failed = re.fullmatch(r'(production|full-tree|script) unused-export scan:', line)
        if delay:
            continue
        require(clean or failed, 'unclassified scanner output')
        name = (clean or failed)[1]
        require(name not in findings, 'duplicate scan')
        entries = []
        if failed:
            require(next(stream,None) == 'Unused exports are not allowed:', 'missing findings header')
            for item in stream:
                if item == 'Delete the exports or model their real production consumers in Knip.':
                    break
                require(re.fullmatch(r'  [\w./@+-]+: [\w.$-]+(?: \([\w.$-]+\))?', item, re.ASCII), 'unrecognized export or namespace alias')
                entries.append(item[2:])
            else:
                raise ValueError('truncated findings')
            require(entries and len(set(entries)) == len(entries), 'empty or duplicate findings')
        findings[name] = sorted(entries)
    require(set(findings) == set(KINDS), 'missing scanner lane')
    require(actual_status == int(any(findings.values())), 'findings do not explain exit')
    return findings
def main():
    temp = Path(sys.argv[1])
    pins = json.loads(Path(sys.argv[2]).read_text())
    results = {}
    for side in ('base','candidate'):
        path = temp / ('knip-'+side+'.txt')
        require(path.stat().st_size <= 1048576, 'unexpectedly large scanner report')
        code = int((temp / ('knip-'+side+'.rc')).read_text().strip())
        results[side] = parse(path.read_text(), side, pins[side+'Tree'], code)
        print(json.dumps({'side':side, 'tree':pins[side+'Tree'], 'rawExit':code,'findings':results[side]}, sort_keys=True))
    added = {k: sorted(set(results['candidate'][k])-set(results['base'][k])) for k in KINDS}
    removed = {k: sorted(set(results['base'][k])-set(results['candidate'][k])) for k in KINDS}
    print(json.dumps({'candidateOnly':added, 'baseOnly':removed}, sort_keys=True))
    require(not any(added.values()), 'candidate-only unused exports')
if __name__ == '__main__':
    main()
