import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { createReadStream } from 'node:fs';
import { readFile, realpath } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { fixtures, guidance, siblingBytes } from './fixtures.mjs';

console.error('proof-check: tarball-integrity');
const lock = JSON.parse(await readFile('package-lock.json', 'utf8')).packages['node_modules/openclaw'];
const hash = createHash('sha512');
for await (const chunk of createReadStream('candidate.tgz')) hash.update(chunk);
assert.equal(lock.integrity, `sha512-${hash.digest('base64')}`);
assert.ok(['file:candidate.tgz', 'file:./candidate.tgz'].includes(lock.resolved));
assert.equal(lock.link, undefined);
console.error('proof-check: installed-exports');
const root = resolve('node_modules/openclaw');
assert.equal(await realpath(root), root);
const manifest = JSON.parse(await readFile(join(root, 'package.json'), 'utf8'));
assert.equal(manifest.name, 'openclaw');
for (const entry of ['web-media', 'media-store']) {
  const target = manifest.exports[`./plugin-sdk/${entry}`].default;
  assert.match(target, /^\.\/dist\/plugin-sdk\/[\w-]+\.js$/);
  assert.equal(await realpath(fileURLToPath(import.meta.resolve(`openclaw/plugin-sdk/${entry}`))), resolve(root, target));
}

const { managed, channel } = await fixtures();
const { loadWebMedia, loadWebMediaRaw, LocalMediaAccessError } = await import('openclaw/plugin-sdk/web-media');
const { resolveMediaBufferPath, readMediaBuffer } = await import('openclaw/plugin-sdk/media-store');
for (const load of [loadWebMedia, loadWebMediaRaw]) {
  for (const route of ['channel', 'managed', 'uri']) {
    console.error(`proof-check: web-${load === loadWebMedia ? 'normal' : 'raw'}-${route}`);
    const ref = name => route === 'uri' ? `media://inbound/${name}` : join(route === 'channel' ? channel : managed, name);
    const options = route === 'channel' ? { localRoots: [], inboundRoots: [channel] } : { localRoots: [] };
    await assert.rejects(() => load(ref('pickup.pdf'), options), error => {
      assert.ok(error instanceof LocalMediaAccessError);
      assert.equal(error.code, 'invalid-path');
      assert.match(error.message, guidance);
      return true;
    });
    assert.deepEqual((await load(ref('export.pdf'), options)).buffer, siblingBytes);
  }
}
const siblingPath = await realpath(join(managed, 'export.pdf'));
for (const [name, method] of Object.entries({ resolveMediaBufferPath, readMediaBuffer })) {
  console.error(`proof-check: store-${name === 'readMediaBuffer' ? 'read' : 'path'}`);
  await assert.rejects(() => method('pickup.pdf'), error => {
    assert.equal(Object.getPrototypeOf(error), Error.prototype);
    assert.equal('code' in error, false);
    assert.equal(error.message, `${name}: media ID does not resolve to a file: "pickup.pdf"`);
    return true;
  });
  if (name === 'resolveMediaBufferPath') {
    assert.equal(await method('export.pdf'), siblingPath);
    assert.deepEqual(await readFile(siblingPath), siblingBytes);
  } else {
    const sibling = await method('export.pdf');
    assert.equal(sibling.path, siblingPath);
    assert.deepEqual(sibling.buffer, siblingBytes);
  }
}
