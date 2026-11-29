import assert from 'node:assert/strict';
import {readFileSync, writeFileSync} from 'node:fs';

export const prefix = 'keeps another operator’s failed row in Settings, not the initiating dialog: ';
export const titles = ['close before acceptance', 'wait for the accepted run'].map(suffix => prefix + suffix);
const foreign = 'd4d010bb-f014-4fbc-8d14-7fdc4cfa575f';
const plain = value => String(value ?? '').replace(/\x1b\[[0-9;]*m/g, '');
const expressed = value => plain(value).trim().replace(/^["'](.*)["']$/s, '$1');
const pending = `Pending update.run: initiating dialog must not display foreign run ${foreign}`;
const close = `Close before acceptance: initiating dialog must not acknowledge foreign run ${foreign}`;

export function signature(error, title, sites) {
  const message = plain(error.message);
  assert.equal(error.name, 'AssertionError');
  assert.doesNotMatch(message, /timed? ?out|timeout/i);
  const frames = [...plain(error.stack).matchAll(/(?:^|[ /(@])update-confirmation\.runtime\.test\.ts:(\d+):\d+/gm)];
  assert.ok(frames.length, 'missing runtime-test source frame');
  const site = sites[frames[0][1]];
  if (site === 'starting' && /to contain ["'‘]Starting update…["'’]/.test(message)) return 'starting';
  const pair = (want, received, comparison) => {
    if (error.expected !== undefined && error.expected !== want && expressed(error.expected) !== String(want)) return false;
    return error.actual !== undefined ? expressed(error.actual) === received : comparison;
  };
  if (site === 'id' && message.includes(pending) && pair(null, foreign,
      new RegExp(`expected ["']?${foreign}["']? to be null`,'i').test(message.replace(pending,'')))) return 'id:foreign';
  if (site === 'closeAck' && title === titles[0] && message.includes(close) && pair(false,'true',
      /expected true to be false/i.test(message.replace(close,'')))) return 'closeAck';
  assert.fail(`unexpected assertion at runtime test line ${frames[0][1]}`);
}

export function qualify(title, signatures, red) {
  assert.ok(titles.includes(title));
  if (!red) { assert.deepEqual(signatures, []); return; }
  const required = title === titles[0] ? ['closeAck','id:foreign'] : ['id:foreign'];
  assert.deepEqual(signatures.filter(item => item !== 'starting').sort(), required);
  assert.ok(signatures.filter(item => item === 'starting').length <= 1);
}

export function exactCases(outcomes) {
  assert.deepEqual(outcomes.map(item => item.title).sort(), [...titles].sort());
}

export default class RaceReporter {
  onTestRunEnd(modules, unhandled, reason) {
    const side = process.env.PROOF_RACE_SIDE;
    const pins = JSON.parse(readFileSync('/proof/pins.json', 'utf8'));
    const tree = pins[{base:'testsTree', saved:'savedTestsTree', candidate:'candidateTree'}[side]];
    assert.match(tree, /^[0-9a-f]{40}$/);
    assert.equal(process.env.PROOF_RACE_TREE, tree);
    const red = side !== 'candidate';
    assert.equal(reason, red ? 'failed' : 'passed');
    assert.equal(unhandled.length, 0);
    const files = [...modules];
    assert.equal(files.length, 1);
    assert.equal(files[0].moduleId, '/work/source/ui/src/app/update-confirmation.runtime.test.ts');
    const outcomes = [];
    for (const suite of [files[0], ...files[0].children.allSuites()]) assert.deepEqual([...suite.errors()], []);
    for (const test of files[0].children.allTests()) {
      const result = test.result();
      if (!titles.includes(test.name)) {
        assert.ok(['pending', 'skipped'].includes(result.state), `unexpected selected test: ${test.name}`);
        continue;
      }
      assert.equal(result.state, red ? 'failed' : 'passed');
      assert.ok(Object.values(test.task.result?.hooks ?? {}).every(state => state === 'pass'));
      const signatures = (result.errors ?? []).map(error => signature(error, test.name, pins.raceSites));
      qualify(test.name, signatures, red);
      outcomes.push({title:test.name, state:result.state, signatures});
    }
    exactCases(outcomes);
    writeFileSync('/work/verified-race.json', JSON.stringify({side, tree, outcomes}), {flag:'wx'});
  }
}
