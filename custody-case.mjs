import { execFileSync } from 'node:child_process';
import { LAUNCH_AGENT_ENV_FILE_HEADER, buildLaunchAgentEnvironmentWrapper } from '../../daemon/launchd-env-wrapper.js';
import { LAUNCH_AGENT_ENV_WRAPPER_SHELL, quoteLaunchAgentEnvironmentValue } from '../../daemon/launchd-plist.js';
import { resolveLaunchAgentEnvFilePath, resolveLaunchAgentEnvWrapperPath } from '../../daemon/launchd-service-files.js';

const boundary = vi.hoisted(() => ({ enter: null, inside: false }));
vi.mock('../../daemon/service-operation-lock.js', async (load) => {
  const real = await load();
  return { ...real, withGatewayServiceOperationLock: (env, operation) =>
    real.withGatewayServiceOperationLock(env, async (current) => {
      if (!boundary.enter || boundary.inside) return operation(current);
      current();
      boundary.inside = true;
      try { await boundary.enter(); return await operation(current); }
      finally { boundary.inside = false; }
    }) };
});

for (const scenario of ['unchanged', 'state-edit']) {
  it(`wrapped custody ${scenario}`, async () => {
    const side = process.env.CUSTODY_SIDE;
    const producer = process.env.CUSTODY_PRODUCER;
    const receipts = process.env.CUSTODY_RECEIPTS;
    expect(['before', 'after']).toContain(side);
    expect(process.platform).toBe('darwin');
    const home = await fs.realpath(dirs.make('custody-'));
    const state = path.join(home, '.openclaw');
    const other = path.join(home, 'other-state');
    const label = 'ai.openclaw.gateway';
    process.env = { HOME: home, NODE_ENV: 'test', OPENCLAW_LAUNCHD_LABEL: label, OPENCLAW_STATE_DIR: state };
    mockSystemAccountHome();
    vi.spyOn(temporaryState, 'resolvePreferredOpenClawTmpDir').mockReturnValue(home);
    const domain = `gui/${process.getuid()}`;
    const plist = resolveLaunchAgentPlistPath(process.env);
    const environment = resolveLaunchAgentEnvFilePath(process.env, label);
    const wrapper = resolveLaunchAgentEnvWrapperPath(process.env, label);
    const args = [LAUNCH_AGENT_ENV_WRAPPER_SHELL, wrapper, environment, '/fixture/bun', '/fixture/entry', 'gateway'];
    const envBytes = value => `${LAUNCH_AGENT_ENV_FILE_HEADER}\nexport OPENCLAW_STATE_DIR=${quoteLaunchAgentEnvironmentValue(value)}\n`;
    const files = [plist, environment, wrapper];
    await writeFixture(plist, createTestLaunchAgentPlist({ label, programArguments: args }), 0o644);
    await writeFixture(environment, envBytes(state), 0o600);
    const target = path.join(home, 'generated-wrapper.sh');
    await writeFixture(target, buildLaunchAgentEnvironmentWrapper(), 0o700);
    await fs.symlink(target, wrapper);
    const fileHex = async file => createHash('sha256').update(await fs.realpath(file)).update('\0').update(await fs.readFile(file)).digest('hex');
    const baseline = await Promise.all(files.map(fileHex));
    const composite = createHash('sha256').update(baseline.join(':')).digest('hex');
    const digest = execFileSync(producer, files, { encoding: 'utf8', timeout: 10000 }).trim();
    expect(composite).not.toBe(baseline[0]);
    expect(digest).toBe(side === 'before' ? baseline[0] : composite);

    let acquired = 0;
    boundary.enter = async () => {
      acquired++;
      expect(await Promise.all(files.map(fileHex))).toEqual(baseline);
    };
    const calls = [];
    vi.spyOn(exec, 'runExec').mockImplementation(async (file, argv, options) => {
      if (file !== '/usr/bin/plutil' || !options?.input) throw Error('unexpected external command');
      return decodeLaunchAgentPlistFixture(options.input, argv[1]);
    });
    native.directLaunchctl.mockImplementation(async argv => {
      expect(boundary.inside).toBe(true);
      calls.push([...argv]);
      if (argv[0] === 'print') {
        expect(argv).toEqual(['print', `${domain}/${label}`]);
        expect(await Promise.all(files.map(fileHex))).toEqual(baseline);
        if (scenario === 'state-edit') await fs.writeFile(environment, envBytes(other));
        return nativeResult('', 113, `Could not find service "${label}" in domain for user ${domain.replace('/', ': ')}`);
      }
      if (argv[0] === 'bootstrap') return nativeResult();
      throw Error('unexpected native command');
    });
    const command = new Command();
    addGatewayServiceCommands(command.command('gateway'));
    let exit = 0;
    try { await command.parseAsync(['gateway', 'start', '--json', '--expected-launchd-definition', digest], { from: 'user' }); }
    catch (error) { if (error?.message !== 'fixture-exit:1') throw error; exit = 1; }
    finally { boundary.enter = null; }
    expect(acquired).toBe(1);
    expect(native.launchctl).not.toHaveBeenCalled();
    expect(native.systemctl).not.toHaveBeenCalled();
    expect(native.runtime.writeJson).toHaveBeenCalledTimes(1);
    const result = firstWrittenJsonArg(native.runtime.writeJson);
    const started = exit === 0 && result?.ok === true && result?.result === 'started';
    const refused = exit === 1 && result?.ok === false && result.error === 'Gateway start failed: Error: The selected LaunchAgent definition does not match the service captured by the app.';
    expect(started || refused).toBe(true);
    const print = ['print', `${domain}/${label}`];
    const bootstrap = ['bootstrap', domain, plist];
    for (const argv of calls) expect(argv).toEqual(argv[0] === 'print' ? print : bootstrap);
    const count = calls.filter(argv => argv[0] === 'bootstrap').length;
    expect(calls).toEqual([print, ...Array.from({length: count}, () => bootstrap)]);
    expect(await fileHex(plist)).toBe(baseline[0]);
    expect(await fileHex(wrapper)).toBe(baseline[2]);
    expect(await read(environment)).toBe(envBytes(scenario === 'state-edit' ? other : state));
    await fs.writeFile(path.join(receipts, scenario + '.json'), JSON.stringify({ side, scenario, count, result: started ? 'started' : 'custody-refused' }), { flag: 'wx' });
  });
}
