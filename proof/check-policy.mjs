import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
const [side, title, status] = process.argv.slice(2);
const red = side === "base";
assert.ok(red || side === "candidate");
assert.equal(Number(status), red ? 1 : 0);
const report = JSON.parse(readFileSync("/work/owner-switch.json", "utf8"));
assert.equal(report.numFailedTests, red ? 1 : 0);
assert.equal(report.testResults.length, 1);
const selected = report.testResults[0].assertionResults.filter(result => ["passed", "failed"].includes(result.status));
assert.equal(selected.length, 1);
const [test] = selected;
assert.equal(test.title, title);
assert.equal(test.status, red ? "failed" : "passed");
if (red) {
  const pins = JSON.parse(readFileSync("/proof/pins.json", "utf8"));
  assert.equal(test.failureMessages.length, 1);
  const [message] = test.failureMessages;
  assert.ok(message.includes("updates-actions.test.tsx:" + pins.settingsSites.ownerSwitch + ":"));
  assert.match(message, /expected[\s\S]*<input[\s\S]*to be null/i);
}
console.log(side + ": " + test.status + " — " + title);
