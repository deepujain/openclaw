import assert from 'node:assert/strict';
import { link, mkdir, mkdtemp, stat, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

export const guidance = /export a new standalone file from the source app to an allowed folder/i;
export const siblingBytes = Buffer.from('%PDF-1.4\n% standalone neighbor\n%%EOF\n');

export async function fixtures() {
  const state = await mkdtemp(join(tmpdir(), 'pickup-'));
  process.env.OPENCLAW_STATE_DIR = state;
  const managed = join(state, 'media', 'inbound');
  const channel = join(state, 'channel');
  for (const [label, dir] of Object.entries({ managed, channel })) {
    await mkdir(dir, { recursive: true });
    const original = join(state, `${label}-original.pdf`);
    const pickup = join(dir, 'pickup.pdf');
    const sibling = join(dir, 'export.pdf');
    await writeFile(original, '%PDF-1.4\n% refused bytes\n%%EOF\n');
    await link(original, pickup);
    await writeFile(sibling, siblingBytes);
    const [source, linked, separate] = await Promise.all([original, pickup, sibling].map(file => stat(file)));
    assert.equal(linked.dev, source.dev);
    assert.equal(linked.ino, source.ino);
    assert.equal(linked.nlink, 2);
    assert.equal(separate.nlink, 1);
  }
  return { managed, channel };
}
