import assert from 'node:assert/strict';
import { writeFile } from 'node:fs/promises';
import { resolve, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { fixtures, guidance, siblingBytes } from './fixtures.mjs';

const { channel } = await fixtures();
const entry = pathToFileURL(resolve('src/plugin-sdk/web-media.ts'));
const { loadWebMedia, LocalMediaAccessError } = await import(entry.href);
const opts = { localRoots: [], inboundRoots: [channel] };
const sibling = await loadWebMedia(join(channel, 'export.pdf'), opts);
assert.deepEqual(sibling.buffer, siblingBytes);
let refusal;
await assert.rejects(() => loadWebMedia(join(channel, 'pickup.pdf'), opts), error => {
  assert.ok(error instanceof LocalMediaAccessError);
  assert.match(error.message, guidance);
  refusal = error;
  return true;
});
if (refusal.code === 'hardlink') {
  await writeFile(process.argv[2], 'public-code: expected invalid-path; got hardlink\n', { flag: 'wx' });
  process.exitCode = 42;
} else {
  assert.equal(refusal.code, 'invalid-path');
  await writeFile(process.argv[2], 'public-code: invalid-path\n', { flag: 'wx' });
}
