import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { hash } from './fixture.mjs';

const generic = 'Delivery failed. Try sending this file again.';
const guidance = 'Hardlinked file. Export a new standalone file from the source app to an allowed folder, then try again.';
const timeout = 90_000;

function projected(message, fixture, hardlink, diagnostics) {
  const content = message?.content;
  const shape = diagnostics.projection = { assistant: message?.role === 'assistant',
    content: Array.isArray(content) ? 'blocks' : typeof content === 'string' ? 'string' : content == null ? 'missing' : 'other' };
  if (typeof content === 'string') shape.hasMediaMarker = content.includes('MEDIA:');
  if (!shape.assistant || !Array.isArray(content)) return false;
  const texts = content.filter(block => block.type === 'text');
  const text = texts.map(block => block.text).join('\n').trim();
  const failed = content.filter(block => block.type === 'attachment_error').map(block => block.attachment);
  const sent = content.filter(block => block.type === 'attachment').map(block => block.attachment);
  const reason = !failed[0] || !Object.hasOwn(failed[0], 'reason') ? 'absent' : failed[0].reason === 'hardlink' ? 'hardlink' : 'other';
  Object.assign(shape, { blocks: Math.min(99, content.length), textBlocks: Math.min(99, texts.length),
    captionMatches: text === fixture.caption, hasMediaMarker: text.includes('MEDIA:'),
    failedBlocks: Math.min(99, failed.length), failedLabelMatches: failed[0]?.label === fixture.bad,
    deliveryFailed: failed[0]?.code === 'delivery-failed', reason, failedHasUrl: Boolean(failed[0]?.url),
    sentBlocks: Math.min(99, sent.length), sentLabelMatches: sent[0]?.label === fixture.good,
    document: sent[0]?.kind === 'document', sentHasUrl: Boolean(sent[0]?.url) });
  return shape.captionMatches && failed.length === 1 && sent.length === 1 && shape.failedLabelMatches &&
    shape.deliveryFailed && reason === (hardlink ? 'hardlink' : 'absent') && !shape.failedHasUrl &&
    shape.sentLabelMatches && shape.document && shape.sentHasUrl;
}

export function watch(page, fixture, live, hardlink, diagnostics) {
  const observed = { sends: 0, ack: false, final: false, cards: false, ready: false, run: null, row: null, invalid: false };
  Object.assign(diagnostics, { sends: 0, ack: 'not-seen', correlatedFinal: false, finalProjected: false, unmatchedFinals: 0,
    terminalError: 'none', rpcErrors: 0, coldRow: live ? 'not-applicable' : 'not-seen' });
  function rpcError(method, error) {
    diagnostics.rpcErrors = Math.min(99, diagnostics.rpcErrors + 1);
    diagnostics.lastRpcMethod = method;
    diagnostics.lastRpcCode = ['INVALID_REQUEST', 'UNAVAILABLE', 'NOT_FOUND', 'UNAUTHORIZED', 'FORBIDDEN'].includes(error?.code) ? error.code : 'other';
  }
  function liveRow(message, envelopeRun, source) {
    if (!live || !observed.run || message?.role !== 'assistant') return;
    const identities = [message.__openclaw?.runId, envelopeRun].filter(id => id != null);
    if (!identities.length || !identities.every(id => id === observed.run)) return;
    if (projected(message, fixture, hardlink, diagnostics)) {
      observed.cards = true; diagnostics.cardsFrom ??= source;
    }
  }
  page.on('websocket', socket => {
    if (new URL(socket.url()).host !== new URL(fixture.origin).host) return;
    const pending = new Map();
    for (const event of ['framesent', 'framereceived']) {
      const inspect = ({ payload: raw }) => {
        let frame;
        try { frame = JSON.parse(raw.toString()); } catch { return; }
        let payload = frame?.payload ?? {};
        if (event === 'framesent' && frame.type === 'req') {
          const method = frame.method, params = frame.params ?? {};
          if (method === 'chat.send') {
            observed.sends++;
            diagnostics.sends = Math.min(99, observed.sends);
            if (!live || observed.sends !== 1 || params.sessionKey !== fixture.key || params.message !== fixture.prompt ||
                params.attachments?.length || typeof params.idempotencyKey !== 'string' || !params.idempotencyKey) observed.invalid = true;
            observed.run = params.idempotencyKey;
          }
          if (['chat.send', 'chat.history', 'chat.startup'].includes(method) ||
              (method === 'sessions.messages.subscribe' && params.initialHistory && params.key === fixture.key)) pending.set(frame.id, method);
        } else if (event === 'framereceived' && frame.type === 'res') {
          const method = pending.get(frame.id); pending.delete(frame.id);
          if (frame.ok === false) rpcError(method ?? 'other', frame.error);
          if (!method) return;
          if (method === 'sessions.messages.subscribe') {
            if (frame.ok === true && payload.initialHistory?.ok === false) rpcError('inline-history', payload.initialHistory.error);
            if (!payload.initialHistory?.ok) return;
            payload = payload.initialHistory.payload ?? {};
          }
          if (method === 'chat.send') {
            observed.ack = frame.ok === true && payload.runId === observed.run && !['error', 'timeout', 'aborted'].includes(payload.status);
            diagnostics.ack = frame.ok !== true ? 'not-ok' : observed.ack ? 'matched' : 'run-mismatch';
            if (!observed.ack) observed.invalid = true;
          } else if (frame.ok === true && payload.sessionKey === fixture.key) {
            observed.ready = true;
            if (live && Array.isArray(payload.messages)) {
              for (const message of payload.messages) liveRow(message, undefined, 'history');
            } else if (!live) {
              if (!Array.isArray(payload.messages)) { diagnostics.coldRow = 'messages-not-array'; return; }
              const messages = payload.messages, rows = messages.filter(row => row.role === 'assistant');
              const users = messages.filter(row => row.role === 'user');
              diagnostics.coldUsers = Math.min(99, users.length); diagnostics.coldAssistants = Math.min(99, rows.length);
              const meta = rows[0]?.__openclaw ?? {};
              if (users.length !== 1) diagnostics.coldRow = 'user-count';
              else if (!JSON.stringify(users[0].content).includes(fixture.prompt)) diagnostics.coldRow = 'prompt';
              else if (rows.length !== 1) diagnostics.coldRow = 'assistant-count';
              else if (messages.indexOf(users[0]) >= messages.indexOf(rows[0])) diagnostics.coldRow = 'order';
              else if (!projected(rows[0], fixture, hardlink, diagnostics)) diagnostics.coldRow = 'projection';
              else if (!payload.sessionId) diagnostics.coldRow = 'missing-session';
              else if (!meta.id) diagnostics.coldRow = 'missing-message';
              else if (meta.runId !== fixture.run) diagnostics.coldRow = 'run-mismatch';
              else {
                diagnostics.coldRow = 'matched';
                observed.row = { method, session: hash(payload.sessionId), message: hash(meta.id), run: hash(meta.runId),
                  content: hash(JSON.stringify(rows[0].content)) };
              }
            }
          }
        } else if (event === 'framereceived' && frame.type === 'event' && frame.event === 'session.message' && payload.sessionKey === fixture.key) {
          liveRow(payload.message, payload.runId, 'session.message');
        } else if (event === 'framereceived' && frame.type === 'event' && frame.event === 'chat' && observed.run) {
          if (payload.runId !== observed.run || payload.sessionKey !== fixture.key) {
            if (payload.state === 'final') diagnostics.unmatchedFinals = Math.min(99, diagnostics.unmatchedFinals + 1);
            return;
          }
          if (['error', 'aborted'].includes(payload.state)) { observed.invalid = true; diagnostics.terminalError = payload.state; }
          if (payload.state === 'final') {
            diagnostics.correlatedFinal = true;
            observed.final = true;
            diagnostics.finalHadMessage = payload.message != null;
            liveRow(payload.message, payload.runId, 'chat.final');
            diagnostics.finalProjected = diagnostics.cardsFrom === 'chat.final';
          }
        }
      };
      socket.on(event, data => {
        try { inspect(data); } catch { observed.invalid = true; diagnostics.invalidFrame = true; }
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

export async function browserPhase({ chromium, chrome, env, pkg, fixture, live, hardlink, handoff, step, takePng, diagnostics }) {
  step('chromium');
  const { browser, sandbox } = await launch(chromium, chrome, env);
  try {
    const context = await browser.newContext({ viewport: { width: 1440, height: 1100 }, deviceScaleFactor: 1,
      acceptDownloads: true, serviceWorkers: 'block', colorScheme: 'light', reducedMotion: 'reduce', locale: 'en-US' });
    await context.route('**/*', route => {
      const url = new URL(route.request().url());
      return (url.origin === fixture.origin || ['data:', 'blob:'].includes(url.protocol)) ? route.continue() : route.abort();
    });
    const page = await context.newPage(); page.setDefaultTimeout(timeout);
    const observed = watch(page, fixture, live, hardlink, diagnostics), assets = new Map();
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
      step('correlated-attachment-row'); await until(() => observed.cards, observed);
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
    let png, annotated;
    if (takePng) {
      const assistantBubble = '.chat-group.assistant .chat-bubble';
      assert.equal(await page.locator(`${assistantBubble}:visible`).count(), 1);
      const captionNode = bubble.getByText(fixture.caption, { exact: true });
      await page.evaluate(() => document.fonts.ready.then(() => true));
      await bubble.scrollIntoViewIfNeeded();
      await bubble.evaluate(node => {
        for (let branch = node; branch;) {
          const parent = branch.parentNode;
          if (branch.assignedSlot) throw Error('Unexpected slotted bubble');
          if (parent) for (const sibling of parent.children) {
            if (sibling !== branch) sibling.setAttribute('data-pickup-outside', '');
          }
          branch = parent instanceof Element ? parent : parent?.host;
        }
      });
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
      const labels = [captionNode, good.getByText(fixture.good, { exact: true }), bad.getByText(fixture.bad, { exact: true }),
        bad.getByText('Not sent', { exact: true }), bad.getByText(reason, { exact: true })];
      const regions = [];
      for (const label of labels) {
        regions.push(await label.evaluate((element, crop) => {
          element.setAttribute('data-pickup-text', '');
          const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT), rects = [];
          for (let text = walker.nextNode(); text; text = walker.nextNode()) {
            if (!text.textContent.trim()) continue;
            const range = document.createRange(); range.selectNodeContents(text);
            for (const rect of range.getClientRects()) if (rect.width && rect.height) {
              rects.push([Math.floor(rect.left - crop.x), Math.floor(rect.top - crop.y),
                Math.ceil(rect.right - crop.x), Math.ceil(rect.bottom - crop.y)]);
            }
          }
          return rects;
        }, clip));
      }
      step('painted-labels');
      const style = '[data-pickup-outside] { opacity: 0 !important; }';
      const options = { clip, animations: 'disabled', caret: 'hide', scale: 'css', type: 'png' };
      png = await page.screenshot({ ...options, style });
      const withoutInk = await page.screenshot({ ...options, style: style +
        ' [data-pickup-text], [data-pickup-text] * { -webkit-text-fill-color: transparent !important; text-shadow: none !important; }' });
      execFileSync('/usr/bin/python3', ['-I', '/control/gateway/paint.py', String(png.length),
        JSON.stringify([clip.width, clip.height, regions])], { input: Buffer.concat([png, withoutInk]), stdio: ['pipe', 'ignore', 'ignore'] });
      const { rasterizeProofAnnotations } = await import('/home/node/source/ui/src/test-helpers/proof-annotations.ts');
      const target = regions.at(-1);
      const rect = {
        x: Math.min(...target.map(line => line[0])) - 3,
        y: Math.min(...target.map(line => line[1])) - 2,
        width: Math.max(...target.map(line => line[2])) - Math.min(...target.map(line => line[0])) + 6,
        height: Math.max(...target.map(line => line[3])) - Math.min(...target.map(line => line[1])) + 4,
      };
      const color = '#006c82', label = hardlink ? 'Export guidance' : 'Generic retry';
      const occupied = regions.flat().slice();
      for (const box of await good.locator('a[href],button').evaluateAll(nodes =>
        nodes.map(node => { const r = node.getBoundingClientRect(); return [r.left, r.top, r.right, r.bottom]; }))) {
        occupied.push([box[0] - clip.x, box[1] - clip.y, box[2] - clip.x, box[3] - clip.y]);
      }
      const labelWidth = label.length * 12 + 40, labelHeight = 64;
      let labelAt;
      for (let y = clip.height - labelHeight - 8; y >= 8 && !labelAt; y -= 4) {
        for (let x = clip.width - labelWidth - 8; x >= 8; x -= 4) {
          if (occupied.every(([l, t, r, b]) => r + 5 <= x || l >= x + labelWidth + 5 ||
              b + 4 <= y || t >= y + labelHeight + 4)) { labelAt = { x, y }; break; }
        }
      }
      assert.ok(labelAt, 'No clear annotation label area');
      const frame = { viewport: { width: clip.width, height: clip.height }, scale: 1,
        annotations: [{ kind: 'outline', rect, color, text: label, labelAt }] };
      annotated = await rasterizeProofAnnotations(browser, { ...frame, image: png });
      diagnostics.annotationFrame = frame;
      diagnostics.paintedLabels = labels.length;
    }
    step('sibling-download');
    const [file] = await Promise.all([page.waitForEvent('download'), download.click()]);
    assert.equal(file.suggestedFilename(), fixture.good);
    assert.equal(hash(await readFile(await file.path())), fixture.goodHash);
    assert.equal(observed.sends, live ? 1 : 0); assert.ok(!observed.invalid);
    assert.equal(fixture.model.turns, 1); assert.equal(fixture.model.failures, 0);
    return { png, annotated, receipt: { browser: browser.version(), chromiumSandbox: sandbox, entrySha256: digests,
      sends: observed.sends, run: hash(fixture.run), history: observed.row, wireReason: hardlink ? 'hardlink' : 'absent',
      display: hardlink ? 'standalone-export-guidance' : 'generic-retry', siblingDownloadSha256: fixture.goodHash } };
  } finally { fixture.model.enabled = false; await browser.close(); }
}
