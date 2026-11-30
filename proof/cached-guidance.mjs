import assert from "node:assert/strict";
import {readFileSync, writeFileSync} from "node:fs";

export default class AdmissionReporter {
  onTestRunEnd(modules, unhandled, reason) {
    const pins = JSON.parse(readFileSync("/proof/pins.json","utf8"));
    const tree = process.env.PROOF_CACHED_TREE;
    assert.equal(tree, pins.candidateTree);
    assert.equal(unhandled.length, 0);
    assert.equal(reason, "passed");
    const app = "/work/source/ui/src/app/";
    const admission = app + "update-confirmation-admission.runtime.test.ts";
    const runtime = app + "update-confirmation.runtime.test.ts";
    const settings = "/work/source/ui/src/pages/config/updates-actions.test.tsx";
    const expected = new Map([
      [pins.startedRunTitle, runtime],
      [pins.cachedGuidance.title, admission],
      ["keeps a newer Settings row received before acceptance and acknowledges only the modal’s run", admission],
    ]);
    const outcomes = [];
    const suites = [...modules];
    assert.deepEqual(suites.map(file => file.moduleId).sort(), [admission,runtime,settings].sort());
    for (const file of suites) {
      for (const suite of [file,...file.children.allSuites()]) assert.deepEqual([...suite.errors()], []);
      for (const test of file.children.allTests()) {
        const result = test.result();
        if (expected.get(test.name) !== file.moduleId) continue;
        assert.equal(result.state, "passed", test.name);
        assert.deepEqual(result.errors ?? [], []);
        assert.ok(Object.values(test.task.result?.hooks ?? {}).every(state => state === "pass"));
        outcomes.push(test.name);
      }
    }
    assert.deepEqual(outcomes.sort(), [...expected.keys()].sort());
    writeFileSync("/work/aggregate-cached-0.json", JSON.stringify({tree, outcomes}), {flag:"wx"});
  }
}
