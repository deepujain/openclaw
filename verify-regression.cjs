const assert = require('node:assert/strict');
const fs = require('node:fs');
const [file, state] = process.argv.slice(2);
const tests = JSON.parse(fs.readFileSync(file, 'utf8')).testResults.flatMap(suite => suite.assertionResults).filter(result => result.fullName.includes('inbound hardlinks via the public') && result.fullName.includes('keeps invalid-path'));
assert.equal(tests.length, 6);
assert.equal(new Set(tests.map(result => result.fullName)).size, 6);
for (const loader of ["loadWebMedia", "loadWebMediaRaw"]) {
  for (const route of ["channel", "media://inbound", "managed path"]) {
    assert.equal(tests.filter(test => test.fullName.includes(`public ${loader} loader`) && test.fullName.includes(`keeps invalid-path for ${route},`)).length, 1, `${loader}: ${route}`);
  }
}
for (const test of tests) {
  assert.equal(test.status, state);
  if (state === "failed") {
    const message = test.failureMessages.join("\n");
    assert.ok(/export a new standalone file from the source app/i.test(message) && /not safe to read|does not resolve to a file/i.test(message), "Unexpected base failure");
  }
}
console.log('Six public loader and route cases:', state);
