import assert from 'node:assert/strict';
import {readFileSync, writeFileSync} from 'node:fs';

export default class CachedGuidanceReporter {
  onTestRunEnd(modules, unhandled, reason) {
    const pins = JSON.parse(readFileSync('/proof/pins.json', 'utf8'));
    const {title} = pins.cachedGuidance;
    const tree = process.env.PROOF_CACHED_TREE, gate = process.env.PROOF_CACHED_GATE;
    assert.ok(gate === 'saved' || gate === 'aggregate');
    const saved = gate === 'saved';
    assert.equal(tree, saved ? pins.savedTree : pins.candidateTree);
    assert.equal(unhandled.length, 0);
    const runtime = '/work/source/ui/src/app/update-confirmation.runtime.test.ts';
    const settings = '/work/source/ui/src/pages/config/updates-actions.test.tsx';
    const admission = '/work/source/ui/src/app/update-confirmation-admission.runtime.test.ts';
    const owner = saved ? runtime : admission;
    const files = [...modules];
    assert.deepEqual(files.map(file => file.moduleId).sort(), (saved ? [runtime,settings] : [admission,runtime,settings]).sort());
    const selected = [];
    const inverseTitle = 'keeps a newer Settings row received before acceptance and acknowledges only the modal’s run';
    const inverse = [];
    for (const file of files) {
      for (const suite of [file, ...file.children.allSuites()]) assert.deepEqual([...suite.errors()], []);
      for (const test of file.children.allTests()) {
        const result = test.result();
        if (!saved && file.moduleId === owner && test.name === inverseTitle) inverse.push(result.state);
        if (file.moduleId === owner && test.name === title) {
          assert.ok(Object.values(test.task.result?.hooks ?? {}).every(state => state === 'pass'));
          selected.push(result);
        } else {
          assert.ok(['skipped','pending','passed'].includes(result.state));
        }
      }
    }
    if (!saved) assert.deepEqual(inverse, ['passed'], inverseTitle);
    assert.equal(selected.length, 1);
    const [{state, errors = []}] = selected;
    assert.equal(state, saved ? 'failed' : 'passed');
    assert.equal(reason, state);
    const receipt = {gate, side:saved ? 'saved' : 'candidate', tree, title, state};
    if (inverse.length) receipt.alsoPassed = [inverseTitle];
    if (state === 'failed') {
      assert.equal(errors.length, 1);
      const [error] = errors;
      assert.equal(error.name, 'AssertionError');
      assert.match(error.message, /^expected true to be false(?: \/\/ Object\.is equality)?$/);
      assert.ok(error.actual === undefined || String(error.actual) === 'true');
      assert.ok(error.expected === undefined || String(error.expected) === 'false');
      const frame = String(error.stack).match(/(?:^|[ (])(?:file:\/\/)?(?:\/work\/source\/ui\/)?src\/app\/update-confirmation\.runtime\.test\.ts:(\d+):\d+/m);
      assert.equal(Number(frame?.[1]), pins.cachedGuidance.savedAckLine);
      Object.assign(receipt, {assertion:'updateRunAcknowledged after closing cached guidance', line:pins.cachedGuidance.savedAckLine, expected:false, actual:true});
    } else {
      assert.equal(errors.length, 0);
    }
    writeFileSync(`/work/${gate}-cached-${state === 'failed' ? 1 : 0}.json`, JSON.stringify(receipt), {flag:'wx'});
  }
}
