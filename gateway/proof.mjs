import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { createRequire } from 'node:module';
import { open, readFile, readdir, readlink, realpath } from 'node:fs/promises';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { promisify } from 'node:util';
import { fixture, hash } from './fixture.mjs';
import { browserPhase } from './browser.mjs';

const [work, source, chrome, output, stableVersion, tree, candidateTarSha256, stableIntegrity] = process.argv.slice(2);
const run = promisify(execFile);
let phase = 'setup', boundary = 'package-provenance';
const step = name => { boundary = name; };
const receipt = fields => console.log(JSON.stringify({ proof: 'gateway-browser-upgrade', ...fields }));
const json = async path => JSON.parse(await readFile(path, 'utf8'));

async function qualify(pkg) {
  const head = (await run('git', ['-C', source, 'rev-parse', 'HEAD'])).stdout.trim();
  const info = await json(join(pkg, 'dist/build-info.json'));
  assert.match(head, /^[a-f0-9]{40}$/); assert.equal(info.commit, head);
  const manifest = await json(join(pkg, 'package.json'));
  assert.equal(manifest.name, 'openclaw'); assert.equal(manifest.version, (await json(join(source, 'package.json'))).version);
  const chunks = (await readdir(join(pkg, 'dist'), { withFileTypes: true })).filter(entry => entry.isFile() && /\.[cm]?js$/.test(entry.name))
    .map(entry => `dist/${entry.name}`).sort();
  assert.ok(chunks.includes('dist/entry.js') || chunks.includes('dist/entry.mjs'));
  const rows = [];
  for (const name of ['openclaw.mjs', 'dist/build-info.json', 'dist/control-ui/index.html', ...chunks]) {
    const digest = hash(await readFile(join(pkg, name))); assert.equal(digest, hash(await readFile(join(source, name))));
    rows.push([name, digest]);
  }
  return { head, tree, candidateTarSha256, matchedFiles: rows.length, manifestSha256: hash(JSON.stringify(rows)) };
}

async function listener(port) {
  const table = await readFile('/proc/net/tcp', 'utf8');
  const addr = '0100007F:' + port.toString(16).toUpperCase().padStart(4, '0');
  return table.split('\n').map(line => line.trim().split(/\s+/)).find(fields => fields[1] === addr && fields[3] === '0A')?.[9];
}

async function owner(port, group) {
  const inode = await listener(port); assert.ok(inode);
  for (const pid of (await readdir('/proc')).filter(name => /^\d+$/.test(name))) {
    const stat = await readFile(`/proc/${pid}/stat`, 'utf8').catch(() => '');
    if (!stat || Number(stat.slice(stat.lastIndexOf(')') + 2).split(' ')[2]) !== group) continue;
    for (const fd of await readdir(`/proc/${pid}/fd`).catch(() => [])) {
      if (await readlink(`/proc/${pid}/fd/${fd}`).catch(() => '') === `socket:[${inode}]`) return Number(pid);
    }
  }
  throw Error('unowned listener');
}

async function gateway({ pkg, scene, chromium, live, hardlink, takePng, diagnostics }) {
  const cli = join(pkg, 'openclaw.mjs');
  const env = { PATH: process.env.PATH, HOME: scene.home, TMPDIR: scene.tmp, CI: 'true', LC_ALL: 'C',
    OPENCLAW_STATE_DIR: scene.state, OPENCLAW_HOME: scene.home, OPENCLAW_CONFIG_PATH: scene.config,
    OPENCLAW_DISABLE_BONJOUR: '1', OPENCLAW_SKIP_CHANNELS: '1', OPENCLAW_SKIP_CRON: '1',
    OPENCLAW_SKIP_GMAIL_WATCHER: '1', OPENCLAW_SKIP_BROWSER_CONTROL_SERVER: '1', OPENCLAW_SKIP_CANVAS_HOST: '1',
    NO_PROXY: 'localhost,127.0.0.1' };
  const invoke = async args => JSON.parse((await run(process.execPath, [cli, ...args], {
    env, cwd: scene.work, timeout: 60_000, maxBuffer: 4_194_304,
  })).stdout);
  await scene.verify(); assert.ok(!await listener(scene.port));
  const args = [cli, 'gateway', 'run', '--port', String(scene.port), '--bind', 'loopback', '--verbose'];
  const proc = spawn(process.execPath, args, { env, cwd: scene.work, detached: true, stdio: ['ignore', 'pipe', 'pipe'] });
  const stopped = new Promise(resolve => { proc.once('exit', () => resolve(true)); proc.once('error', () => resolve(true)); });
  let pickup = false;
  const marker = 'dropping blocked reply media: reason=hardlink';
  for (const pipe of [proc.stdout, proc.stderr]) {
    let tail = '';
    pipe.setEncoding('utf8'); pipe.on('data', data => {
      const text = tail + data;
      if (live && scene.model.turns === 1 && text.includes(marker)) pickup = true;
      tail = text.slice(1 - marker.length);
    });
  }
  const signal = name => { try { if (proc.pid) process.kill(-proc.pid, name); } catch (error) { if (error.code !== 'ESRCH') throw error; } };
  try {
    step('gateway-ready');
    const deadline = Date.now() + 120_000;
    for (;;) {
      assert.ok(proc.exitCode === null && proc.signalCode === null && Date.now() < deadline);
      if (await fetch(`${scene.origin}/readyz`, { redirect: 'error', signal: AbortSignal.timeout(1200) }).then(res => res.ok, () => false)) break;
      await delay(250);
    }
    const listenerPid = await owner(scene.port, proc.pid); assert.notEqual(listenerPid, scene.previousPid); scene.previousPid = listenerPid;
    if (live) {
      step('empty-session');
      await invoke(['gateway', 'call', 'sessions.create', '--port', String(scene.port), '--params',
        JSON.stringify({ key: scene.key, agentId: 'main', label: 'Pickup proof' }), '--json']);
    }
    step('dashboard-handoff');
    const handoff = await invoke(['dashboard', '--json']); assert.ok(handoff.ok);
    const result = await browserPhase({ chromium, chrome, env, pkg, fixture: scene, live, hardlink, handoff: handoff.browserUrl, step, takePng, diagnostics });
    step('pickup-and-fixtures'); if (live && hardlink) assert.ok(pickup);
    await scene.verify(); assert.equal(scene.model.turns, 1); assert.equal(scene.model.failures, 0);
    return { png: result.png, receipt: { ...result.receipt, listenerOwnerVerified: true, modelTurnsInState: scene.model.turns,
      modelOutputSha256: scene.modelHash, heldSha256: scene.heldHash, links: [2, 2, 1], pickupLogMarker: pickup } };
  } finally {
    signal('SIGTERM');
    if (!await Promise.race([stopped, delay(15_000, false, { ref: false })])) { signal('SIGKILL'); await stopped; }
    for (let attempts = 0; attempts < 40 && await listener(scene.port); attempts++) await delay(100);
    assert.ok(!await listener(scene.port));
  }
}

async function main() {
  const pkg = mode => join(work, mode, 'node_modules/openclaw');
  for (const mode of ['stable', 'candidate']) assert.equal(await realpath(pkg(mode)), pkg(mode));
  assert.equal((await json(join(pkg('stable'), 'package.json'))).version, stableVersion);
  const build = await qualify(pkg('candidate'));
  receipt({ phase: 'provenance', node: process.version, stableVersion, stableIntegrity, ...build });
  const { chromium } = createRequire(join(work, 'driver/package.json'))('playwright-core');
  const captures = [];
  async function profile(mode, exercise) {
    let scene, diagnostics;
    const providerCounts = () => scene ? { providerTurns: Math.min(99, scene.model.turns), providerFailures: Math.min(99, scene.model.failures) } : {};
    async function observe(name, version, live, hardlink, filename) {
      phase = name; step('starting'); diagnostics = {};
      const result = await gateway({ pkg: pkg(version), scene, chromium, live, hardlink, takePng: Boolean(filename), diagnostics });
      if (filename) captures.push({ filename, bytes: result.png });
      receipt({ phase, status: 'observed', runtime: version, ...result.receipt, diagnostics: { ...diagnostics, ...providerCounts() } });
      return result.receipt;
    }
    phase = `${mode}-profile`; step('fixture');
    try {
      scene = await fixture(join(work, `${mode}-profile`));
      try {
        await exercise(observe);
        phase = `${mode}-profile`; step('close-fixture'); diagnostics = undefined;
      } finally { await scene.close(); }
      return true;
    } catch {
      receipt({ phase, boundary, status: 'failed', diagnostics: { ...diagnostics, ...providerCounts() } });
      return false;
    }
  }
  const stablePassed = await profile('stable', async observe => {
    await observe('stable-live', 'stable', true, false);
    const before = await observe('stable-cold', 'stable', false, false, 'before.png');
    const upgrade = await observe('stable-state-candidate-cold', 'candidate', false, false, 'upgrade.png');
    step('same-persisted-message');
    for (const field of ['session', 'message', 'run', 'content']) {
      if (upgrade.history[field] !== before.history[field]) step(`persisted-${field}-mismatch`);
      assert.equal(upgrade.history[field], before.history[field]);
    }
    receipt({ phase: 'upgrade-identity', sameSessionMessageRun: true, sameSerializedContent: before.history.content === upgrade.history.content });
  });
  const candidatePassed = await profile('candidate', async observe => {
    const live = await observe('candidate-live', 'candidate', true, true, 'candidate-live.png');
    const cold = await observe('candidate-cold', 'candidate', false, true, 'after.png');
    step('same-served-ui'); assert.deepEqual(live.entrySha256, cold.entrySha256);
    step('same-candidate-run'); assert.equal(live.run, cold.history.run);
  });
  phase = 'complete'; step('required-profiles'); assert.ok(stablePassed && candidatePassed);
  phase = 'publish'; step('write-four-pngs');
  assert.equal(captures.length, 4);
  for (const { bytes } of captures) assert.ok(bytes.subarray(0, 8).equals(Buffer.from('89504e470d0a1a0a', 'hex')));
  for (const { filename, bytes } of captures) {
    const file = await open(join(output, filename), 'wx', 0o600);
    try { await file.writeFile(bytes); await file.chmod(0o644); } finally { await file.close(); }
    receipt({ phase, filename, sha256: hash(bytes) });
  }
  receipt({ phase: 'complete', status: 'pass', pngs: captures.length });
}

try { await main(); } catch { receipt({ phase, boundary, status: 'failed' }); process.exitCode = 1; }
