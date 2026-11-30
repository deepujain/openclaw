import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const [side, title, status] = process.argv.slice(2);
assert.ok(side === "base" || side === "candidate");
const red = side === "base";
assert.equal(Number(status), red ? 1 : 0);
const report = JSON.parse(readFileSync("/work/other-run.json", "utf8"));
assert.equal(report.testResults.length, 1);
assert.equal(report.numFailedTests, red ? 1 : 0);
const results = report.testResults[0].assertionResults.filter(result => ["passed", "failed"].includes(result.status));
assert.equal(results.length, 1);
const [result] = results;
assert.equal(result.title, title);
assert.equal(result.status, red ? "failed" : "passed");
if (red) {
  const message = result.failureMessages.join(" ");
  assert.match(message, /updates-actions\.test\.tsx:148:/);
  assert.doesNotMatch(message, /not to contain/i);
  assert.match(message, /to contain .Gateway refused this request./i);
}
console.log(`${side}: ${result.status} - ${title}`);
