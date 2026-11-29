import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import * as fs from 'node:fs';
import { createRequire } from 'node:module';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';

const [leg, source, output, expectedTree, ...extra] = process.argv.slice(2);
assert.ok(['base', 'candidate'].includes(leg) && source && output && !extra.length,
  'Usage: node built-settings-proof.mjs base|candidate SOURCE RESULT_DIR [EXPECTED_GIT_TREE]');
assert.equal(process.platform, 'linux', 'Run only in the disposable Linux proof container');
assert.deepEqual(fs.readdirSync('/sys/class/net'), ['lo'], 'Run proof legs with --network=none');
const root = fs.realpathSync(source);
const result = resolve(output);
const fixed = leg === 'candidate';
const cli = join(root, 'openclaw.mjs');
const uiRoot = join(root, 'dist/control-ui');
for (const file of [cli, join(uiRoot, 'index.html')]) fs.accessSync(file, fs.constants.R_OK);
const entry = ['entry.js', 'entry.mjs'].map(name => join(root, 'dist', name)).find(file => fs.existsSync(file));
assert.ok(entry, 'Build the Gateway first');
const requireUi = createRequire(join(root, 'ui/package.json'));
const { chromium } = requireUi('playwright');
const { expect } = requireUi('playwright/test');
const owner = { owner: 'macos-app', displayName: 'OpenClaw.app',
  updateHint: 'Update OpenClaw.app to update this Gateway.' };
const marker = join(root, 'openclaw-install-owner.json');
const markerJson = { schemaVersion: 1, ...owner };
const image = join(result, `settings-${leg}.png`);
fs.mkdirSync(result, { recursive: true });
assert.ok(!fs.existsSync(image), `Refusing to replace ${image}`);
process.umask(0o077);
const home = fs.mkdtempSync(join(tmpdir(), 'built-settings-'));
const state = join(home, '.openclaw');
const config = join(state, 'openclaw.json');
const env = { PATH: `${dirname(process.execPath)}:/usr/local/bin:/usr/bin:/bin`, HOME: home,
  TMPDIR: join(home, 'tmp'), XDG_CACHE_HOME: join(home, 'cache'), XDG_CONFIG_HOME: join(home, 'config'),
  LANG: 'C.UTF-8', TZ: 'UTC', OPENCLAW_STATE_DIR: state, OPENCLAW_CONFIG_PATH: config,
  OPENCLAW_SKIP_CHANNELS: '1', OPENCLAW_SKIP_PROVIDERS: '1', OPENCLAW_SKIP_GMAIL_WATCHER: '1',
  OPENCLAW_SKIP_CRON: '1', OPENCLAW_SKIP_BROWSER_CONTROL_SERVER: '1', GIT_TERMINAL_PROMPT: '0', GIT_NO_LAZY_FETCH: '1' };
const groups = new Set();
let browser, ownMarker = false, cleanupTask, stage = 'setup';
function tell(message) { stage = message; console.log(`[${leg}] ${message}`); }
function signalGroup(pid, signal) {
  try { process.kill(-pid, signal); return true; }
  catch (err) { if (err.code !== 'ESRCH') throw err; return false; }
}
async function cleanup() {
  await browser?.close().catch(() => {});
  for (const pid of groups) signalGroup(pid, 'SIGTERM');
  const until = Date.now() + 5000;
  while ([...groups].some(pid => signalGroup(pid, 0)) && Date.now() < until) await sleep(100);
  for (const pid of groups) signalGroup(pid, 'SIGKILL');
  try { if (ownMarker) fs.unlinkSync(marker); }
  finally { fs.rmSync(home, { recursive: true, force: true, maxRetries: 3 }); }
}
function finish() { return cleanupTask ??= cleanup(); }
for (const [signal, code] of [['SIGTERM', 143], ['SIGINT', 130]]) {
  process.once(signal, () => { void finish().finally(() => process.exit(code)); });
}
function start(args, capture = false) {
  assert.ok(!cleanupTask, 'Proof is shutting down');
  const child = spawn(process.execPath, [cli, ...args], { cwd: root, env, detached: true,
    stdio: ['ignore', capture ? 'pipe' : 'ignore', 'ignore'] });
  if (child.pid) groups.add(child.pid);
  return child;
}
async function dashboardLink(origin) {
  const child = start(['dashboard', '--json'], true);
  let raw = '';
  child.stdout.setEncoding('utf8').on('data', chunk => { raw = (raw + chunk).slice(-65536); });
  const timeout = setTimeout(() => { if (child.pid) signalGroup(child.pid, 'SIGKILL'); }, 90_000);
  try {
    await new Promise((done, fail) => {
      child.once('error', fail);
      child.once('close', code => code === 0 ? done() : fail(new Error(`dashboard --json exited ${code}`)));
    });
    let handoff;
    try { handoff = JSON.parse(raw); } catch { throw new Error('Invalid dashboard JSON'); }
    assert.ok(handoff.ok && typeof handoff.browserUrl === 'string', 'No browser pairing handoff');
    const url = new URL(handoff.browserUrl);
    const fragment = new URLSearchParams(url.hash.slice(1));
    assert.ok(url.origin === origin && !url.username && !url.password && !url.search &&
      !fragment.has('token') && fragment.get('bootstrapToken') &&
      new URL(fragment.get('gatewayUrl')).href === `${origin.replace('http:', 'ws:')}/`,
    'Expected a one-time handoff to this loopback Gateway');
    return url.href;
  } finally { clearTimeout(timeout); if (child.pid && !signalGroup(child.pid, 0)) groups.delete(child.pid); }
}
async function freePort() {
  const server = createServer();
  await new Promise((done, fail) => server.once('error', fail).listen(0, '127.0.0.1', done));
  const { port } = server.address();
  await new Promise((done, fail) => server.close(err => err ? fail(err) : done()));
  return port;
}
async function launchBrowser() {
  const noSandbox = process.env.PROOF_CHROMIUM_NO_SANDBOX === '1';
  const options = { headless: true, chromiumSandbox: !noSandbox, env,
    handleSIGHUP: false, handleSIGTERM: false, handleSIGINT: false };
  if (process.env.CHROMIUM_PATH) return chromium.launch({ ...options, executablePath: process.env.CHROMIUM_PATH });
  if (fs.existsSync(chromium.executablePath())) return chromium.launch({ ...options, channel: 'chromium' });
  try { return await chromium.launch(options); }
  catch (err) {
    if (!String(err.message).includes("Executable doesn't exist") || !fs.existsSync('/usr/bin/chromium')) throw err;
    return chromium.launch({ ...options, executablePath: '/usr/bin/chromium' });
  }
}
try {
  for (const dir of [state, env.TMPDIR, env.XDG_CACHE_HOME, env.XDG_CONFIG_HOME]) fs.mkdirSync(dir);
  if (expectedTree !== undefined) {
    assert.match(expectedTree, /^[0-9a-f]{40}$/);
    const git = args => spawnSync('git', ['--no-optional-locks', '-c', 'core.fsmonitor=false', ...args],
      { cwd: root, env, timeout: 90_000, stdio: ['ignore', 'pipe', 'ignore'], encoding: 'utf8' });
    assert.equal(git(['cat-file', '-t', expectedTree]).stdout?.trim(), 'tree', 'Expected an exact Git tree');
    assert.equal(git(['diff', '--quiet', '--no-ext-diff', '--no-textconv', expectedTree, '--']).status, 0,
      'Tracked build inputs differ from expected tree');
  }
  try { fs.writeFileSync(marker, JSON.stringify(markerJson) + '\n', { flag: 'wx' }); ownMarker = true; }
  catch (err) {
    if (err.code !== 'EEXIST') throw err;
    assert.deepEqual(JSON.parse(fs.readFileSync(marker)), markerJson, 'Unexpected existing ownership marker; not replacing it');
  }
  const port = await freePort();
  const origin = `http://127.0.0.1:${port}`;
  fs.writeFileSync(config, JSON.stringify({ gateway: { mode: 'local', bind: 'loopback', port,
    auth: { mode: 'token', token: randomBytes(32).toString('hex') }, controlUi: { enabled: true, root: uiRoot } },
    update: { channel: 'stable', checkOnStart: true, auto: { enabled: true } }, discovery: { mdns: { mode: 'off' } } }));
  tell('starting built Gateway on loopback');
  async function startGateway() {
    const gateway = start(['gateway', 'run', '--bind', 'loopback', '--port', String(port)]);
    let spawnFailure;
    gateway.on('error', err => { spawnFailure = err; });
    const deadline = Date.now() + 180_000;
    for (;;) {
      if (spawnFailure) throw spawnFailure;
      assert.ok(gateway.exitCode === null && gateway.signalCode === null, `Gateway exited before ready (${gateway.exitCode ?? gateway.signalCode})`);
      assert.ok(Date.now() < deadline, 'Gateway /readyz timeout');
      const response = await fetch(`${origin}/readyz`, { redirect: 'error', signal: AbortSignal.timeout(2000) }).catch(() => null);
      await response?.body?.cancel();
      if (response?.ok) return gateway;
      await sleep(350);
    }
  }
  await startGateway();
  tell('launching Chromium');
  browser = await launchBrowser();
  const context = await browser.newContext({ viewport: { width: 1440, height: 1000 }, locale: 'en-US',
    timezoneId: 'UTC', reducedMotion: 'reduce', colorScheme: 'light', serviceWorkers: 'block' });
  await context.route('**/*', route => new URL(route.request().url()).origin === origin ? route.continue() : route.abort());
  const page = await context.newPage();
  page.setDefaultTimeout(60_000);
  const verify = expect.configure({ timeout: 60_000 });
  const wsOrigin = origin.replace('http:', 'ws:');
  let visitingSettings = false, statusReply, mutations = 0;
  page.on('websocket', socket => {
    if (new URL(socket.url()).origin !== wsOrigin) return;
    const settingsSocket = visitingSettings;
    const ids = new Set();
    socket.on('framesent', ({ payload }) => {
      const frame = parseFrame(payload);
      if (frame?.type !== 'req') return;
      if (settingsSocket && frame.method === 'update.status' && frame.params?.refreshCheckout === true) ids.add(frame.id);
      if (frame.method === 'update.run') mutations++;
    });
    socket.on('framereceived', ({ payload }) => {
      const frame = parseFrame(payload);
      if (frame?.type !== 'res' || !ids.delete(frame.id) || !frame.ok) return;
      statusReply = frame.payload;
    });
  });
  function parseFrame(payload) { try { return JSON.parse(payload.toString()); } catch { return null; } }
  tell('pairing with one-time dashboard handoff');
  const handoff = await dashboardLink(origin);
  await page.goto(handoff, { waitUntil: 'domcontentloaded' }).catch(() => { throw new Error('Browser could not load handoff'); });
  const connected = () => page.waitForFunction(() => window.openclawControlUi?.snapshot().gatewayPhase === 'connected');
  await connected();
  const updates = `${origin}/settings/updates`;
  tell('opening built Settings → Updates');
  const scripts = new Map();
  const asset = /^\/assets\/[\w.-]+\.js$/;
  page.on('response', response => {
    const url = new URL(response.url());
    if (url.origin === origin && asset.test(url.pathname)) scripts.set(url.href, response);
  });
  visitingSettings = true;
  const response = await page.goto(updates, { waitUntil: 'domcontentloaded' });
  assert.equal(response?.status(), 200);
  await connected();
  await verify(page).toHaveURL(updates);
  const modules = await page.locator('script[type="module"][src]').evaluateAll(nodes => nodes.map(node => node.src));
  const loaded = modules.map(url => scripts.get(url)).find(Boolean);
  assert.equal(loaded?.status(), 200, 'Browser did not load the built module');
  const bundle = await loaded.body();
  assert.ok(bundle.equals(fs.readFileSync(join(uiRoot, new URL(loaded.url()).pathname))), 'Served entry differs from the tested build');
  tell('checking the Settings update.status refresh');
  await verify.poll(() => Boolean(statusReply)).toBe(true);
  const { schedule, updateAvailable, activeRun, lastRun } = statusReply;
  assert.equal(schedule.channel, 'stable');
  assert.equal(schedule.autoEnabled, !fixed, 'Effective Gateway auto-update policy for the marked install');
  assert.deepEqual(schedule.install, fixed ? { kind: 'host', host: owner } : undefined);
  assert.equal(updateAvailable, null);
  assert.equal(schedule.target, undefined);
  assert.equal(schedule.campaign, undefined);
  assert.equal(activeRun, undefined);
  assert.equal(lastRun, undefined);
  const view = page.locator('#config-section-update');
  const section = name => view.locator('.settings-section').filter({ has: page.getByRole('heading', { name, exact: true }) });
  const status = section('Update status');
  const update = view.getByRole('button', { name: /^Update Gateway(?:…|\.{3})?$/i, includeHidden: true });
  const managed = `Managed by ${owner.displayName}`;
  const hint = status.getByText(`${managed}. ${owner.updateHint}`, { exact: true });
  tell('checking ownership label and Gateway update action');
  await verify(status.getByText(fixed ? managed : 'Update status unavailable', { exact: true })).toBeVisible();
  if (fixed) {
    await verify(hint).toBeVisible();
    await verify(update).toHaveCount(0);
  } else {
    await verify(hint).toHaveCount(0);
    await verify(update).toBeVisible();
    await verify(update).toBeEnabled();
  }
  tell('checking that Settings has no active update countdown');
  await verify(view.getByRole('timer', { includeHidden: true })).toHaveCount(0);
  await verify(page.getByText(/(?:updating in|restarting in|forced update in|resumes in)\s+\d/i)).toHaveCount(0);
  await status.scrollIntoViewIfNeeded();
  await page.evaluate(() => document.fonts.ready.then(() => true));
  const png = await status.screenshot({ type: 'png', animations: 'disabled' });
  assert.equal(mutations, 0, 'Unexpected update.run request');
  fs.writeFileSync(image, png, { flag: 'wx' });
  fs.chmodSync(image, 0o644);
  const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');
  console.log(`[${leg}] tree=${expectedTree ?? 'not-supplied'} gateway-entry-sha256=${sha256(fs.readFileSync(entry))} ui-entry-sha256=${sha256(bundle)} png-sha256=${sha256(png)}`);
} catch (err) {
  const message = String(err.message).replace(/(https?|wss?):\/\/[^\s"'<>]+/g, '[URL]').slice(0, 2400);
  console.error(`FAIL ${leg} (${stage}): ${message}`);
  process.exitCode = 1;
} finally { await finish(); }
if (!process.exitCode) console.log(`PASS ${leg}: ${image}`);
