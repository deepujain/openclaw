import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import * as fs from 'node:fs';
import { createRequire } from 'node:module';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';

const [leg, source, output, expectedTree, scenario, ...extra] = process.argv.slice(2);
assert.ok(['base', 'candidate'].includes(leg) && source && output && !extra.length,
  'Usage: node built-settings-proof.mjs base|candidate SOURCE RESULT_DIR [EXPECTED_GIT_TREE]');
assert.equal(process.platform, 'linux', 'Run only in the disposable Linux proof container');
assert.deepEqual(fs.readdirSync('/sys/class/net'), ['lo'], 'Run proof legs with --network=none');
const root = fs.realpathSync(source);
assert.notEqual(process.getuid(), 0);
const pins = JSON.parse(fs.readFileSync("/proof/pins.json", "utf8"));
assert.ok(expectedTree && expectedTree === pins[`${leg}Tree`]);
if (scenario === undefined) {
  for (const mode of ["standalone", "cold-managed", "late-owner"]) {
    const child = spawnSync(process.execPath, [process.argv[1], leg, source, output, expectedTree, mode], { stdio: "inherit" });
    if (child.error) throw child.error;
    if (child.status !== 0) process.exit(child.status ?? 1);
  }
  process.exit(0);
}
assert.ok(["standalone", "cold-managed", "late-owner"].includes(scenario));
const coldManaged = scenario === "cold-managed";
const marked = scenario === "late-owner";
const { isUpdateStatusResult } = await import("/proof/released.mjs");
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
async function exercise() {
  for (const dir of [state, env.TMPDIR, env.XDG_CACHE_HOME, env.XDG_CONFIG_HOME]) fs.mkdirSync(dir);
  if (expectedTree !== undefined) {
    assert.match(expectedTree, /^[0-9a-f]{40}$/);
    const git = args => spawnSync('git', ['--no-optional-locks', '-c', 'core.fsmonitor=false', ...args],
      { cwd: root, env, timeout: 90_000, stdio: ['ignore', 'pipe', 'ignore'], encoding: 'utf8' });
    assert.equal(git(['cat-file', '-t', expectedTree]).stdout?.trim(), 'tree', 'Expected an exact Git tree');
    assert.equal(git(['diff', '--quiet', '--no-ext-diff', '--no-textconv', expectedTree, '--']).status, 0,
      'Tracked build inputs differ from expected tree');
  }
  assert.equal(fs.lstatSync(marker, { throwIfNoEntry: false }), undefined);
  if (coldManaged) {
    fs.writeFileSync(marker, JSON.stringify(markerJson) + "\n", { flag: "wx" }); ownMarker = true;
  }
  const port = await freePort();
  const origin = `http://127.0.0.1:${port}`;
  fs.writeFileSync(config, JSON.stringify({ gateway: { mode: 'local', bind: 'loopback', port,
    auth: { mode: 'token', token: randomBytes(32).toString('hex') }, controlUi: { enabled: true, root: uiRoot } },
    update: { channel: "stable", checkOnStart: false, auto: { enabled: false } }, discovery: { mdns: { mode: "off" } } }));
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
  const firstGateway = await startGateway();
  tell('launching Chromium');
  browser = await launchBrowser();
  const context = await browser.newContext({ viewport: { width: 1440, height: 1000 }, locale: 'en-US',
    timezoneId: 'UTC', reducedMotion: 'reduce', colorScheme: 'light', serviceWorkers: 'block' });
  await context.route('**/*', route => new URL(route.request().url()).origin === origin ? route.continue() : route.abort());
  const page = await context.newPage();
  page.setDefaultTimeout(60_000);
  const verify = expect.configure({ timeout: 60_000 });
  const wsOrigin = origin.replace('http:', 'ws:');
  let advertisedMethods;
  let visitingSettings = false, statusReply, statusSocket, runFrame, mutations = 0;
  let replacing = false, replacementRead = false, faultRuns = 0, armed = false;
  let delayNextRefresh = false, deliverRefresh;
  const retryText = "Update temporarily unavailable in the proof fixture";
  await context.routeWebSocket("**/*", socket => {
    if (new URL(socket.url()).origin !== wsOrigin) { socket.close({code:1008}); return; }
    const replacement = replacing;
    let validatedRead = false;
    const upstream = socket.connectToServer();
    const settingsSocket = visitingSettings;
    const ids = new Set();
    const delayedIds = new Set();
    const runs = new Set();
    socket.onMessage(payload => {
      const frame = parseFrame(payload);
      if (frame?.type === "req" && settingsSocket && frame.method === "update.status" && (replacement || frame.params?.refreshCheckout === true)) ids.add(frame.id);
      if (replacement && delayNextRefresh && frame?.type === "req" && frame.method === "update.status" && frame.params?.refreshCheckout === true) {
        delayNextRefresh = false; delayedIds.add(frame.id);
      }
      if (frame?.type === "req" && frame.method === "update.run") {
        mutations++;
        if (replacement) {
          assert.ok(validatedRead && armed, "Unexpected replacement update request");
          armed = false; faultRuns++;
          socket.send(JSON.stringify({type:"res", id:frame.id, ok:false, error:{code:"UNAVAILABLE", message:retryText, retryable:true}}));
          return;
        }
        assert.deepEqual(JSON.parse(fs.readFileSync(marker, "utf8")), markerJson);
        assert.ok(ownMarker && marked && armed && !replacing && mutations === 1 && socket === statusSocket, "Refusing to forward unexpected update request");
        armed = false; runs.add(frame.id);
      }
      upstream.send(payload);
    });
    upstream.onMessage(payload => {
      const frame = parseFrame(payload);
      if (settingsSocket && !replacement && frame?.type === "res" && frame.ok && frame.payload?.type === "hello-ok") {
        advertisedMethods = frame.payload.features.methods;
      }
      if (frame?.type === "res" && ids.delete(frame.id) && frame.ok) {
        if (replacement) { assert.equal(isUpdateStatusResult(frame.payload), true); validatedRead = true; replacementRead = true; }
        else if (!statusReply) { statusReply = frame.payload; statusSocket = socket; }
      }
      if (frame?.type === "res" && runs.delete(frame.id) && !runFrame) runFrame = frame;
      if (frame?.type === "res" && delayedIds.delete(frame.id)) {
        assert.ok(frame.ok && isUpdateStatusResult(frame.payload), "Expected a valid delayed refresh reply");
        deliverRefresh = () => socket.send(payload);
        return;
      }
      socket.send(payload);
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
  const initialTarget = coldManaged ? 'update.channel' : 'updates.updateNow';
  const linked = updates+'#'+initialTarget;
  const response = await page.goto(linked, { waitUntil: 'domcontentloaded' });
  assert.equal(response?.status(), 200);
  await connected();
  await verify(page).toHaveURL(linked);
  async function verifyArrival(id) {
    const row = page.locator('main .settings-row').and(page.locator('[id="'+id+'"]'));
    await verify(row).toHaveCount(1);
    await verify(row).toBeFocused();
    return row;
  }
  await verifyArrival(initialTarget);
  tell('Settings deep link focused '+initialTarget);
  const modules = await page.locator('script[type="module"][src]').evaluateAll(nodes => nodes.map(node => node.src));
  const loaded = modules.map(url => scripts.get(url)).find(Boolean);
  assert.equal(loaded?.status(), 200, 'Browser did not load the built module');
  const bundle = await loaded.body();
  assert.ok(bundle.equals(fs.readFileSync(join(uiRoot, new URL(loaded.url()).pathname))), 'Served entry differs from the tested build');
  tell('checking the Settings update.status refresh');
  await verify.poll(() => Boolean(statusReply)).toBe(true);
  assert.equal(isUpdateStatusResult(statusReply), true, "Released validator rejected actual update.status reply");
  const sha256 = bytes => createHash("sha256").update(bytes).digest("hex");
  console.log(`[${leg}/${scenario}] release-validator=${pins.validatorBlob} status-valid=true status-sha256=${sha256(JSON.stringify(statusReply))}`);
  const view = page.locator('#config-section-update');
  const section = name => view.locator('.settings-section').filter({ has: page.getByRole('heading', { name, exact: true }) });
  const status = section('Update status');
  const update = view.getByRole('button', { name: /^Update Gateway(?:…|\.{3})?$/i, includeHidden: true });
  const automatic = section("Update policy").getByRole("switch", {name:"Automatic updates", exact:true, includeHidden:true});
  const schedule = section("Update policy").locator('[aria-label="Update schedule"]');
  const managed = `Managed by ${owner.displayName}`;
  const ownerRow = status.locator(".settings-row").filter({ has: page.getByText(owner.updateHint, { exact: true }) });
  assert.ok(Array.isArray(advertisedMethods) && advertisedMethods.includes("update.status"), "Missing real Settings hello");
  assert.equal(advertisedMethods.includes("update.run"), !coldManaged, "Wrong initial update.run advertisement");
  if (coldManaged) {
    await verify(section('Update policy')).toContainText("Updates are managed by the app or host that runs this Gateway.");
    await verify(update).toHaveCount(0);
    assert.equal(mutations, 0);
    await page.evaluate(() => document.fonts.ready.then(() => true));
    const coldImage = await section("Update policy").screenshot({type:"png", animations:"disabled"});
    fs.writeFileSync(join(result, `cold-managed-${leg}.png`), coldImage, {flag:"wx", mode:0o644});
    await verify(automatic).toHaveCount(0);
    await verify(schedule).toHaveCount(0);
    tell("cold managed: real hello omits update.run; no Settings action or mutation");
    return;
  }
  await verify(update).toBeEnabled();
  await verify(automatic).toHaveCount(1);
  await verify(ownerRow).toHaveCount(0);
  assert.equal(mutations, 0, "Cold Settings issued update.run");
  await update.click();
  const modal = page.locator("openclaw-modal-dialog").filter({ has: page.locator(".update-run-dialog") });
  const footer = modal.locator("openclaw-modal-actions");
  const action = name => footer.getByRole("button", { name, exact: true });
  await verify(action("Update and restart")).toBeEnabled();
  assert.equal(mutations, 0, "Opening confirmation issued update.run");
  if (marked) {
    fs.writeFileSync(marker, JSON.stringify(markerJson) + "\n", { flag: "wx" }); ownMarker = true;
    tell("late owner: marker added after a real advertised hello and confirmation, before update.run");
    armed = true;
    await action("Update and restart").click();
    await verify.poll(() => Boolean(runFrame)).toBe(true);
    assert.equal(runFrame.ok, false);
    assert.equal(runFrame.error.code, "UNAVAILABLE");
    assert.equal(runFrame.error.retryable, false);
    assert.equal(runFrame.error.details.reason, "host-owned-install");
    assert.deepEqual(runFrame.error.details.installOwner, markerJson);
    if (fixed) {
      await verify(modal.getByText(owner.updateHint, { exact: true })).toBeVisible();
      await verify(action("Retry update")).toHaveCount(0);
      await verify(action("Review update")).toHaveCount(0);
    } else {
      await verify(modal).toContainText("Couldn’t update OpenClaw.");
      await verify(action("Retry update")).toBeVisible();
    }
    await page.evaluate(() => document.fonts.ready.then(() => true));
    const dialogPng = await modal.locator("dialog[open]").screenshot({ type: "png", animations: "disabled" });
    fs.writeFileSync(join(result, `dialog-${leg}.png`), dialogPng, { flag: "wx", mode: 0o644 });
    console.log(`[${leg}/${scenario}] dialog-sha256=${sha256(dialogPng)}`);
    await action("Close").click();
    await verify(modal).toHaveCount(0);
    if (fixed) {
      await verify(ownerRow.getByText(managed, { exact: true })).toBeVisible();
      await verify(ownerRow).toHaveAttribute("id","updates.updateNow");
      await verify(ownerRow).toHaveCount(1);
      await verify(automatic).toHaveCount(0);
      await verify(schedule).toHaveCount(0);
      await verify(update).toHaveCount(0);
    } else {
      await verify(status).toContainText("Couldn’t update OpenClaw.");
      await verify(update).toBeEnabled();
    }
  } else {
    await page.evaluate(() => document.fonts.ready.then(() => true));
    const standAloneImage = await modal.locator("dialog[open]").screenshot({type:"png", animations:"disabled"});
    fs.writeFileSync(join(result, `standalone-${leg}.png`), standAloneImage, {flag:"wx", mode:0o644});
    await action("Cancel").click();
    await verify(modal).toHaveCount(0);
    await verify(ownerRow).toHaveCount(0);
    await verify(update).toBeEnabled();
  }
  tell('checking that Settings has no active update countdown');
  await verify(view.getByRole('timer', { includeHidden: true })).toHaveCount(0);
  await verify(page.getByText(/(?:updating in|restarting in|forced update in|resumes in)\s+\d/i)).toHaveCount(0);
  if (marked) {
    await status.scrollIntoViewIfNeeded();
    await page.evaluate(() => document.fonts.ready.then(() => true));
    const png = await status.screenshot({ type: "png", animations: "disabled" });
    fs.writeFileSync(image, png, { flag: "wx" }); fs.chmodSync(image, 0o644);
    console.log(`[${leg}/${scenario}] screenshot-sha256=${sha256(png)}`);
  }
  assert.equal(mutations, marked ? 1 : 0);
  console.log(`[${leg}/${scenario}] tree=${expectedTree} update.run=${mutations} gateway-entry-sha256=${sha256(fs.readFileSync(entry))} ui-entry-sha256=${sha256(bundle)}`);
  if (marked && fixed) {
    tell("reconnecting this tab to a separately managed Gateway on the same endpoint");
    replacing = true;
    assert.ok(ownMarker && firstGateway.pid && firstGateway.exitCode === null && firstGateway.signalCode === null);
    const exited = new Promise(done => firstGateway.once("close", done));
    signalGroup(firstGateway.pid, "SIGTERM"); await exited; groups.delete(firstGateway.pid);
    await page.waitForFunction(() => window.openclawControlUi?.snapshot().gatewayPhase !== "connected");
    fs.unlinkSync(marker); ownMarker = false;
    await startGateway(); await connected();
    await verify.poll(() => replacementRead).toBe(true);
    await verify(ownerRow).toHaveCount(0); await verify(update).toBeEnabled();
    await verify(automatic).toHaveCount(1);
    assert.equal(faultRuns, 0, "Reconnect issued update.run");
    await update.click(); armed = true; await action("Update and restart").click();
    await verify(modal).toContainText(retryText); await verify(action("Retry update")).toBeEnabled();
    assert.equal(faultRuns, 1, "Expected one fixture refusal and no automatic retry");
    await action("Close").click(); await verify(modal).toHaveCount(0);
    await verify(status).toContainText(retryText); await verify(update).toBeEnabled();
    tell("same-tab reconnect cleared ownership; a simulated retryable refusal retained Retry");
    await page.evaluate(() => window.openclawControlUi.navigate("appearance"));
    await verify(view).not.toBeVisible();
    delayNextRefresh = true;
    await page.evaluate(() => window.openclawControlUi.navigate("updates"));
    await verify.poll(() => typeof deliverRefresh).toBe("function");
    await verify(update).toBeDisabled();
    deliverRefresh();
    await verify(update).toBeEnabled();
    await verify(status).toContainText(retryText);
    await verify(ownerRow).toHaveCount(0);
    assert.equal(faultRuns, 1);
    tell("a later real status reply preserved the unrelated failure without restoring the previous Gateway owner");
  }
}
try { await exercise(); } catch (err) {
  const message = String(err.message).replace(/(https?|wss?):\/\/[^\s"'<>]+/g, '[URL]').slice(0, 2400);
  console.error(`FAIL ${leg} (${stage}): ${message}`);
  process.exitCode = 1;
} finally { await finish(); }
if (!process.exitCode) console.log(`PASS ${leg}/${scenario}`);
