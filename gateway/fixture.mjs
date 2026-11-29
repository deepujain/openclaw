import { createHash, randomUUID } from 'node:crypto';
import { createServer } from 'node:http';
import { link, lstat, mkdir, readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import assert from 'node:assert/strict';

export const hash = bytes => createHash('sha256').update(bytes).digest('hex');

function pdf(label) {
  const text = `BT /F1 12 Tf 24 64 Td (${label}) Tj ET\n`;
  const objects = ['<< /Type /Catalog /Pages 2 0 R >>', '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 320 120] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>', `<< /Length ${text.length} >>\nstream\n${text}endstream`];
  let file = '%PDF-1.4\n';
  const offsets = ['0000000000 65535 f \n'];
  objects.forEach((obj, index) => {
    offsets.push(`${String(file.length).padStart(10, '0')} 00000 n \n`);
    file += `${index + 1} 0 obj\n${obj}\nendobj\n`;
  });
  return Buffer.from(`${file}xref\n0 6\n${offsets.join('')}trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n${file.length}\n%%EOF\n`);
}

const listen = server => new Promise((resolve, reject) =>
  server.once('error', reject).listen(0, '127.0.0.1', () => resolve(server.address().port)));
const close = server => new Promise(resolve => { server.close(resolve); server.closeAllConnections(); });

export async function fixture(root) {
  const nonce = randomUUID().slice(0, 8), slug = `pickup-${nonce}-proof`, key = `agent:main:${slug}`;
  const bad = `pickup-${nonce}.pdf`, good = `export-${nonce}.pdf`, caption = `Pickup check ${nonce}`;
  const prompt = `Please send the two prepared files for pickup check ${nonce}.`;
  const final = `${caption}\nMEDIA:media://inbound/${bad}\nMEDIA:media://inbound/${good}`;
  const state = join(root, 'state'), work = join(root, 'workspace'), home = join(root, 'home'), tmp = join(root, 'tmp');
  const inbound = join(state, 'media', 'inbound'), original = join(root, 'source.pdf');
  await Promise.all([inbound, work, home, tmp].map(path => mkdir(path, { recursive: true })));
  await writeFile(original, pdf('Held synthetic document'), { flag: 'wx' });
  await link(original, join(inbound, bad));
  await writeFile(join(inbound, good), pdf('Eligible synthetic export'), { flag: 'wx' });
  async function inspect() {
    const rows = await Promise.all([original, join(inbound, bad), join(inbound, good)].map(async path => {
      const info = await lstat(path, { bigint: true }); assert.ok(info.isFile());
      return { dev: info.dev, ino: info.ino, links: Number(info.nlink), digest: hash(await readFile(path)) };
    }));
    assert.deepEqual(rows[0], rows[1]); assert.equal(rows[0].links, 2); assert.equal(rows[2].links, 1);
    assert.notEqual(rows[0].ino, rows[2].ino); assert.notEqual(rows[0].digest, rows[2].digest);
    return rows;
  }
  const initial = await inspect();
  const model = { turns: 0, failures: 0, enabled: false };
  const provider = createServer(async (req, res) => {
    try {
      assert.equal(req.method, 'POST'); assert.equal(req.url, '/v1/responses');
      let raw = ''; for await (const chunk of req) { raw += chunk; assert.ok(raw.length <= 4_000_000); }
      const request = JSON.parse(raw); assert.ok(['echo', 'metadata'].includes(request.model));
      let text = 'Pickup proof';
      if (request.model === 'echo') {
        assert.ok(model.enabled && model.turns === 0 && JSON.stringify(request.input).includes(prompt));
        model.turns++; text = final;
      }
      const id = `msg_${nonce}`, item = { id, type: 'message', role: 'assistant', status: 'completed',
        content: [{ type: 'output_text', text, annotations: [] }] };
      const events = [
        { type: 'response.output_item.added', output_index: 0, item: { ...item, status: 'in_progress', content: [] } },
        { type: 'response.output_text.delta', item_id: id, output_index: 0, content_index: 0, delta: text },
        { type: 'response.output_text.done', item_id: id, output_index: 0, content_index: 0, text },
        { type: 'response.output_item.done', output_index: 0, item },
        { type: 'response.completed', response: { id: `resp_${nonce}`, status: 'completed', output: [item],
          usage: { input_tokens: 1, output_tokens: 1, total_tokens: 2 } } },
      ];
      res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-store' });
      res.end(events.map(event => `data: ${JSON.stringify(event)}\n\n`).join('') + 'data: [DONE]\n\n');
    } catch { model.failures++; res.writeHead(400).end(); }
  });
  const reservation = createServer(), port = await listen(reservation); await close(reservation);
  const modelPort = await listen(provider), providerId = 'media-order-fixture';
  const echo = `${providerId}/echo`, metadata = `${providerId}/metadata`;
  const config = join(state, 'openclaw.json');
  await writeFile(config, JSON.stringify({
    gateway: { mode: 'local', port, bind: 'loopback', auth: { mode: 'token', token: randomUUID() }, controlUi: { enabled: true } },
    cron: { enabled: false }, browser: { enabled: false }, plugins: { allow: ['openai'] },
    agents: { ownership: 'explicit', defaults: { workspace: work, model: echo, utilityModel: metadata,
      models: { [echo]: { params: { transport: 'sse' } }, [metadata]: { params: { transport: 'sse' } } },
      modelPolicy: { allow: [`${providerId}/*`] } }, entries: { main: { identity: { name: 'Pickup proof' } } } },
    models: { catalogRefresh: { enabled: false }, providers: { [providerId]: { api: 'openai-responses',
      apiKey: randomUUID(), baseUrl: `http://127.0.0.1:${modelPort}/v1`, request: { allowPrivateNetwork: true },
      models: [{ id: 'echo', name: 'Pickup' }, { id: 'metadata', name: 'Metadata' }] } } },
  }), { mode: 0o600, flag: 'wx' });
  return { port, root, state, work, home, tmp, config, model, slug, key, good, bad, caption, prompt,
    origin: `http://127.0.0.1:${port}`, heldHash: initial[0].digest, goodHash: initial[2].digest, modelHash: hash(final),
    verify: async () => assert.deepEqual(await inspect(), initial), close: () => close(provider) };
}
