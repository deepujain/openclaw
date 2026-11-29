import hashlib
import json
import re
import sys
from pathlib import Path


FIXTURE = 'src/cli/daemon-cli/install.definition-repair.test.ts'
OWNER = 'apps/macos/Sources/OpenClaw/GatewayLaunchAgentManager+ServiceAuthority.swift'
CALLER = 'apps/macos/Sources/OpenClaw/StaleGatewayServiceReplacement.swift'
LAYOUT = 'apps/macos/Sources/OpenClaw/GatewayLaunchAgentManager.swift'
SIDES = ('before', 'after')
CASES = ('unchanged', 'state-edit')


def required(test, why):
    if not test:
        raise ValueError('custody NOT-RUN: ' + why)


def producer(owner, caller, layout, side):
    start = '    struct ServiceDefinitionDigest:'
    end = '    static func gatewayServiceAuthority('
    required(owner.count(start) == owner.count(end) == 1, 'unsupported Swift capture implementation')
    capture = owner[owner.index(start):owner.index(end)]
    block = caller.partition('    static func replacing(')[2].partition('            install: {')[0]
    restore = block.partition('            restore: {')[2]
    pattern = r'runDaemonCommand\(\s*\["start",\s*"--expected-launchd-definition",\s*([.\w]+)\s*\]'
    arguments = re.findall(pattern, restore)
    required(len(arguments) == 1, 'cannot bind the actual Swift restore argument')
    required(side in SIDES, 'unknown side')
    member = 'plist' if side == 'before' else 'rollbackDigest(usesGeneratedEnvironment: previous.usesGeneratedEnvironment)'
    compact = ' '.join(block.split()).replace('( ', '(')
    required(compact.count('let ' + arguments[0] + ' = authority.definition.' + member + ',') == 1, 'cannot bind actual wrapped Swift restore protocol')
    layout_expression = 'snapshot.programArguments.first == "/bin/sh" || snapshot.programArguments.first == environmentWrapper.path'
    required(('usesGeneratedEnvironment: ' + layout_expression + ',') in ' '.join(layout.split()), 'unknown actual Swift wrapped layout predicate')
    return ('import Foundation\nimport CryptoKit\nenum GatewayLaunchAgentManager {\n' + capture + '\n}\n'
            'let files = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }\n'
            'guard files.count == 3 else { exit(2) }\n'
            'let definition = try GatewayLaunchAgentManager.serviceDefinitionDigest(plist: files[0], environment: files[1], wrapper: files[2])\n'
            'let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: files[0]), format: nil) as? [String: Any]\n'
            'guard let argv = plist?["ProgramArguments"] as? [String] else { exit(2) }\n'
            'struct Snapshot { let programArguments: [String] }; struct WrappedCLI { let usesGeneratedEnvironment: Bool }\n'
            'let snapshot = Snapshot(programArguments: argv), environmentWrapper = files[2]\n'
            'let previous = WrappedCLI(usesGeneratedEnvironment: ' + layout_expression + ')\nguard previous.usesGeneratedEnvironment else { exit(2) }\n'
            'let value: String? = definition.' + member + '\nguard let value else { exit(2) }; print(value)\n')


def fixture_prefix(data):
    required(hashlib.sha256(data).hexdigest() == '4702e8f080577cd568f89069b041ab2396557303aa4016dc561dc761952072eb', 'registered native fixture changed')
    return data.decode().split('\nasync function fixture(', 1)[0] + '\n'


def receipt(directory, fixture, side):
    required(side in SIDES, 'unknown side')
    try:
        report = json.loads((directory / 'tests.json').read_bytes())
        suites = report['testResults']
        required(len(suites) == 1 and Path(suites[0]['name']).resolve() == fixture.resolve(), 'suite unavailable')
        tests = suites[0]['assertionResults']
    except (ValueError, OSError, KeyError, TypeError):
        tests = []
    okay = True
    for case in CASES:
        try:
            rows = [row for row in tests if row['title'] == 'wrapped custody ' + case]
            required(len(rows) == 1 and rows[0]['status'] == 'passed', 'test did not complete')
            obs = json.loads((directory / (case + '.json')).read_bytes())
            count, result = obs['count'], obs['result']
            required(obs['side'] == side and obs['scenario'] == case and type(count) is int and 0 <= count <= 32 and result in ('started', 'custody-refused'), 'invalid observation')
        except (ValueError, OSError, KeyError, TypeError):
            print(f'CUSTODY side={side} case={case} NOT-RUN (no validated registered-start observation)')
            okay = False
            continue
        refused = (side, case) == ('after', 'state-edit')
        match = (count, result) == ((0, 'custody-refused') if refused else (1, 'started'))
        print(f'CUSTODY side={side} case={case} protocol={"plist" if side == "before" else "composite"} bootstrap={count} result={result} match={str(match).lower()}')
        okay &= match
    return okay


if __name__ == '__main__':
    mode, side, out, checkout = sys.argv[1:5]
    directory, repo = Path(out), Path(checkout)
    target = repo / FIXTURE
    if mode == 'report':
        sys.exit(0 if receipt(directory, target, side) else 1)
    required(mode == 'instrument', 'unknown mode')
    template = Path(__file__).with_name('custody-case.mjs').read_text()
    source = producer((repo / OWNER).read_text(), (repo / CALLER).read_text(), (repo / LAYOUT).read_text(), side)
    (directory / 'Capture.swift').write_text(source)
    baseline_fixture = Path(sys.argv[5]) / FIXTURE
    target.write_text(fixture_prefix(baseline_fixture.read_bytes()) + template)
