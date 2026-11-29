import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

const [file, ...expected] = process.argv.slice(2);
const required = new Map([
  ['store.test.ts', [['keeps hardlink failures opaque for both media-store SDK readers', 1]]],
  ['reply-media-paths.test.ts', [['keeps surviving media and appends a named receipt for each dropped item', 1]]],
  ['chat-display-projection.test.ts', [['keeps hardlink guidance in the failure card without replacing the caption', 1]]],
  ['tui-images.test.ts', [['retains streamed captions and thinking before a failure-only final', 1]]],
  ['message-normalizer.test.ts', [['normalizes wire failure ', 4]]],
  ['chat-message-attachments.test.tsx', [['renders delivery-failed failures with separable status and reason text', 1]]],
]);
const report = JSON.parse(await readFile(file, 'utf8'));
assert.equal(report.success, true);
assert.equal(report.numFailedTests, 0);
assert.deepEqual(report.testResults.map(test => test.name).sort(), expected.sort());
for (const test of report.testResults) {
  assert.equal(test.status, 'passed');
  assert.ok(test.assertionResults.some(result => result.status === 'passed'));
  for (const [fragment, count] of required.get(test.name.split('/').at(-1)) ?? []) {
    const matches = test.assertionResults.filter(result => result.fullName.includes(fragment));
    assert.equal(matches.length, count, fragment);
    assert.equal(new Set(matches.map(result => result.fullName)).size, count, fragment);
    assert.ok(matches.every(result => result.status === 'passed'), fragment);
  }
}
