import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { hash } from './fixture.mjs';

const generic = 'Delivery failed. Try sending this file again.';
const guidance = 'Hardlinked file. Export a new standalone file from the source app to an allowed folder, then try again.';
const timeout = 90_000;

function projected(message, fixture, hardlink) {
  if (message?.role !== 'assistant' || !Array.isArray(message.content)) return false;
  const text = message.content.filter(block => block.type === 'text').map(block => block.text).join('\n').trim();
  const failed = message.content.filter(block => block.type === 'attachment_error').map(block => block.attachment);
  const sent = message.content.filter(block => block.type === 'attachment').map(block => block.attachment);
  return text === fixture.caption && failed.length === 1 && sent.length === 1 &&
    failed[0]?.label === fixture.bad && failed[0].code === 'delivery-failed' &&
    (hardlink ? failed[0].reason === 'hardlink' : !Object.hasOwn(failed[0], 'reason')) && !failed[0].url &&
    sent[0]?.label === fixture.good && sent[0].kind === 'document' && Boolean(sent[0].url);
}

function watch(page, fixture, live, hardlink) {
  const observed = { sends: 0, ack: false, final: false, ready: false, run: null, row: null, invalid: false };
  page.on('websocket', socket => {
    if (new URL(socket.url()).host !== new URL(fixture.origin).host) return;
    const pending = new Map();
    for (const event of ['framesent', 'framereceived']) {
      socket.on(event, ({ payload: raw }) => {
        let frame;
        try { frame = JSON.parse(raw.toString()); } catch { return; }
        let payload = frame?.payload ?? {};
        if (event === 'framesent' && frame.type === 'req') {
          const method = frame.method, params = frame.params ?? {};
          if (method === 'chat.send') {
            observed.sends++;
            if (!live || observed.sends !== 1 || params.sessionKey !== fixture.key || params.message !== fixture.prompt ||
                params.attachments?.length || !params.idempotencyKey) observed.invalid = true;
            observed.run = params.idempotencyKey;
          }
          if (['chat.send', 'chat.history', 'chat.startup'].includes(method) ||
              (method === 'sessions.messages.subscribe' && params.initialHistory && params.key === fixture.key)) pending.set(frame.id, method);
        } else if (event === 'framereceived' && frame.type === 'res' && pending.has(frame.id)) {
          const method = pending.get(frame.id); pending.delete(frame.id);
          if (method === 'sessions.messages.subscribe') {
            if (!payload.initialHistory?.ok) return;
            payload = payload.initialHistory.payload ?? {};
          }
          if (method === 'chat.send') {
            observed.ack = frame.ok === true && payload.runId === observed.run;
          } else if (frame.ok === true && payload.sessionKey === fixture.key) {
            observed.ready = true;
            if (!live && Array.isArray(payload.messages)) {
              const messages = payload.messages, rows = messages.filter(row => row.role === 'assistant');
              const users = messages.filter(row => row.role === 'user');
              if (users.length !== 1 || !JSON.stringify(users[0].content).includes(fixture.prompt) || rows.length !== 1 ||
                  messages.indexOf(users[0]) >= messages.indexOf(rows[0]) || !projected(rows[0], fixture, hardlink)) return;
              const meta = rows[0].__openclaw ?? {};
              if (payload.sessionId && meta.id && meta.runId === fixture.run) observed.row = {
                method, session: hash(payload.sessionId), message: hash(meta.id), run: hash(meta.runId),
                content: hash(JSON.stringify(rows[0].content)),
              };
            }
          }
        } else if (event === 'framereceived' && frame.type === 'event' && frame.event === 'chat' &&
                   observed.run && payload.runId === observed.run && payload.sessionKey === fixture.key) {
          if (['error', 'aborted'].includes(payload.state)) observed.invalid = true;
          if (payload.state === 'final') observed.final ||= projected(payload.message, fixture, hardlink);
        }
      });
    }
  });
  return observed;
}

async function until(predicate, observed) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    assert.ok(!observed.invalid);
    if (predicate()) return;
    await delay(100);
  }
  throw Error('proof boundary not reached');
}

async function launch(chromium, chrome, env) {
  const options = { executablePath: chrome, headless: true, chromiumSandbox: true, env,
    args: ['--disable-background-networking', '--disable-dev-shm-usage'] };
  try { return { browser: await chromium.launch(options), sandbox: true }; }
  catch (error) {
    if (env.CI !== 'true' || process.getuid() === 0 || !existsSync('/.dockerenv') || existsSync('/var/run/docker.sock') ||
        !/no usable sandbox|namespace.*(?:not permitted|failed)|failed to move to new namespace|SUID sandbox|sandboxing failed/i.test(String(error))) throw error;
    const status = await readFile('/proc/self/status', 'utf8');
    if (!/^NoNewPrivs:\s+1$/m.test(status) || !/^CapBnd:\s+0+$/m.test(status)) throw error;
    return { browser: await chromium.launch({ ...options, chromiumSandbox: false }), sandbox: false };
  }
}

export async function browserPhase({ chromium, chrome, env, pkg, fixture, live, hardlink, handoff, step, takePng }) {
  step('chromium');
  const { browser, sandbox } = await launch(chromium, chrome, env);
  try {
    const context = await browser.newContext({ viewport: { width: 1440, height: 1100 }, deviceScaleFactor: 1,
      acceptDownloads: true, serviceWorkers: 'block', colorScheme: 'light', locale: 'en-US' });
    await context.route('**/*', route => {
      const url = new URL(route.request().url());
      return (url.origin === fixture.origin || ['data:', 'blob:'].includes(url.protocol)) ? route.continue() : route.abort();
    });
    const page = await context.newPage(); page.setDefaultTimeout(timeout);
    const observed = watch(page, fixture, live, hardlink), assets = new Map();
    page.on('response', response => {
      if (response.ok() && response.request().resourceType() === 'script') assets.set(response.url(), response);
    });
    step('dashboard-pairing');
    const url = new URL(handoff); assert.equal(url.origin, fixture.origin);
    await page.goto(url.href, { waitUntil: 'domcontentloaded' });
    await page.waitForFunction(() => window.openclawControlUi?.snapshot()?.ready, undefined, { timeout });
    step('session-startup');
    await page.goto(`${fixture.origin}/chat/main/${fixture.slug}`, { waitUntil: 'domcontentloaded' });
    await until(() => observed.ready, observed);
    step('served-ui');
    const scripts = await page.locator('script[type=module][src]').evaluateAll(nodes => nodes.map(node => node.src));
    const digests = [];
    assert.ok(scripts.length > 0);
    for (const src of scripts) {
      const entry = new URL(src); assert.equal(entry.origin, fixture.origin);
      assert.match(entry.pathname, /^\/assets\/[\w.-]+\.js$/);
      const loaded = hash(await assets.get(src).body());
      assert.equal(loaded, hash(await readFile(join(pkg, 'dist/control-ui', entry.pathname)))); digests.push(loaded);
    }
    if (live) {
      step('browser-send'); fixture.model.enabled = true;
      await page.getByRole('textbox', { name: 'Chat composer', exact: true }).fill(fixture.prompt);
      await page.getByRole('button', { name: 'Send message', exact: true }).click();
      step('correlated-final'); await until(() => observed.ack && observed.final, observed);
      fixture.model.enabled = false; fixture.run = observed.run;
    } else { step('persisted-assistant'); await until(() => observed.row, observed); }
    step('rendered-cards');
    const bubble = page.locator('.chat-group.assistant .chat-bubble:visible').filter({ hasText: fixture.caption });
    const cards = bubble.locator('.chat-assistant-attachment-card:visible');
    const bad = cards.filter({ has: page.getByText(fixture.bad, { exact: true }) });
    const good = cards.filter({ has: page.getByText(fixture.good, { exact: true }) });
    const reason = hardlink ? guidance : generic;
    await bad.getByText('Not sent', { exact: true }).waitFor(); await bad.getByText(reason, { exact: true }).waitFor();
    assert.equal(await bad.locator('a[href],button:enabled').count(), 0);
    const download = good.getByRole('link', { name: `Download ${fixture.good}`, exact: true })
      .or(good.getByRole('button', { name: `Download ${fixture.good}`, exact: true }));
    await download.waitFor(); assert.equal(await cards.count(), 2);
    step('safe-crop');
    let png;
    if (takePng) {
      const assistantBubble = '.chat-group.assistant .chat-bubble';
      assert.equal(await page.locator(`${assistantBubble}:visible`).count(), 1);
      const captionNode = bubble.getByText(fixture.caption, { exact: true });
      await bubble.scrollIntoViewIfNeeded();
      const bounds = await bubble.boundingBox(); assert.ok(bounds);
      const boxes = await Promise.all([captionNode, good, bad].map(node => node.boundingBox()));
      assert.ok(boxes.every(Boolean));
      const left = Math.floor(Math.min(...boxes.map(box => box.x))), top = Math.floor(Math.min(...boxes.map(box => box.y)));
      const right = Math.ceil(Math.max(...boxes.map(box => box.x + box.width))), bottom = Math.ceil(Math.max(...boxes.map(box => box.y + box.height)));
      assert.ok(0 <= left && 0 <= top && right <= 1440 && bottom <= 1100);
      assert.ok(left >= Math.floor(bounds.x) && top >= Math.floor(bounds.y) &&
        right <= Math.ceil(bounds.x + bounds.width) && bottom <= Math.ceil(bounds.y + bounds.height));
      const clip = { x: left, y: top, width: right - left, height: bottom - top };
      const remaining = (await bubble.innerText()).replaceAll(fixture.caption, '').replaceAll(fixture.bad, '')
        .replaceAll(fixture.good, '').replaceAll(reason, '').replaceAll('Not sent', '')
        .replace(/\b(?:Download|Expand|Open|Preview|File|PDF|\d{1,4}(?:\.\d{1,2})?\s*(?:B|bytes|KB))\b/gi, '').replace(/[\s·]/g, '');
      assert.equal(remaining.length, 0);
      assert.equal(await bubble.locator('iframe,video,canvas,object,embed,img,svg image,svg text,input,textarea').count(), 0);
      for (const element of [captionNode, good, bad]) {
        assert.ok(await element.evaluate(node => {
          const bounds = node.getBoundingClientRect();
          return node.contains(node.getRootNode().elementFromPoint(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2));
        }));
      }
      const hideUnrelated = `*:not(:has(${assistantBubble}), ${assistantBubble}, ${assistantBubble} *) { opacity: 0 !important; }`;
      png = await page.screenshot({ clip, style: hideUnrelated, animations: 'disabled', type: 'png' });
    }
    step('sibling-download');
    const [file] = await Promise.all([page.waitForEvent('download'), download.click()]);
    assert.equal(file.suggestedFilename(), fixture.good);
    assert.equal(hash(await readFile(await file.path())), fixture.goodHash);
    assert.equal(observed.sends, live ? 1 : 0); assert.ok(!observed.invalid);
    assert.equal(fixture.model.turns, 1); assert.equal(fixture.model.failures, 0);
    return { png, receipt: { browser: browser.version(), chromiumSandbox: sandbox, entrySha256: digests,
      sends: observed.sends, run: hash(fixture.run), history: observed.row, wireReason: hardlink ? 'hardlink' : 'absent',
      display: hardlink ? 'standalone-export-guidance' : 'generic-retry', siblingDownloadSha256: fixture.goodHash } };
  } finally { fixture.model.enabled = false; await browser.close(); }
}
