import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

const [file, ...expected] = process.argv.slice(2);
const report = JSON.parse(await readFile(file, 'utf8'));
assert.equal(report.success, true);
assert.equal(report.numFailedTests, 0);
assert.deepEqual(report.testResults.map(test => test.name).sort(), expected.sort());
for (const test of report.testResults) {
  assert.equal(test.status, 'passed');
  assert.ok(test.assertionResults.some(result => result.status === 'passed'));
}
