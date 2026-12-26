import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import path from "node:path";
import { setTimeout as wait } from "node:timers/promises";
import { isDeepStrictEqual } from "node:util";
import {
  GatewayClient,
  loadOrCreateDeviceIdentity,
  NODE_WORKER_SUPERVISOR_PROTOCOL_FEATURE,
} from "./client.mjs";
process.umask(0o077);
const root = process.cwd(),
  D = path.resolve(".ws-tmp/sessions");
const main = "new-session.v1:main",
  pal = "new-session.palette.v1",
  sibling = "new-session.v1:other";
const sha = "8b8abcd025fc6747d4cdf9f22982143bdfcb03c8";
const release = "f3484c090a2a9d18b6ab08360751fb5777898882";
export function check(condition, label) {
  if (!condition) {
    throw new Error("proof:" + label);
  }
}
export async function until(test, label, ms = 30000) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    const result = await test();
    if (result) {
      return result;
    }
    await wait(200);
  }
  check(false, label);
}
async function port() {
  const s = net.createServer();
  await new Promise((r) => {
    s.listen(0, "127.0.0.1", r);
  });
  const p = s.address().port;
  await new Promise((r) => {
    s.close(r);
  });
  return p;
}
const safe = (s) =>
  String(s)
    .replace(/[^a-zA-Z0-9_ -]/g, " ")
    .slice(0, 35);
export async function run(mode, kind, callback) {
  const stable = mode === "stable",
    before = mode === "before",
    remember = kind === "checked",
    legacy = kind === "legacy";
  const base = path.join(D, kind),
    dir = stable ? path.join(base, "stable") : fs.mkdtempSync(path.join(base, "candidate-"));
  const source = stable || before ? "/home/node/stable/node_modules/openclaw" : root;
  const build = JSON.parse(fs.readFileSync(path.join(source, "dist/build-info.json"), "utf8"));
  check(
    build.buildId && build.version === (stable || before ? "2026.12.13" : "2026.12.20"),
    "build version",
  );
  check(build.commit === (stable || before ? release : sha), "build identity");
  const workspace = path.join(base, "workspace"),
    home = path.join(dir, "home"),
    state = path.join(dir, "state");
  const log = (step) => {
    if (/^[a-z ]{1,32}$/.test(step)) {
      console.log("phase:", mode, kind, step);
    }
  };
  const token = randomBytes(32).toString("hex"),
    p = await port(),
    url = "http://127.0.0.1:" + p;
  if (!stable) {
    check(fs.readFileSync(path.join(base, "seed-ok"), "utf8") === release, "stable marker");
    fs.cpSync(path.join(base, "stable/state"), state, {
      recursive: true,
      preserveTimestamps: true,
    });
    check((fs.statSync(path.join(state, "client")).mode & 0o777) === 0o700, "client mode");
  }
  for (const x of [home, state, workspace, path.join(dir, "tmp")]) {
    fs.mkdirSync(x, { recursive: true, mode: 0o700 });
  }
  const config = path.join(dir, "config.json");
  const model = http.createServer((req, res) => {
    req.resume();
    req.on("end", () => {
      if (req.method === "GET") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(
          JSON.stringify({
            object: "list",
            data: [{ id: "fixture-chat", object: "model", owned_by: "local" }],
          }),
        );
        return;
      }
      log("loopback model request");
      const chunk = (delta, finish_reason = null) =>
        "data: " +
        JSON.stringify({
          id: "test",
          object: "chat.completion.chunk",
          created: Math.floor(Date.now() / 1000),
          model: "fixture-chat",
          choices: [{ index: 0, delta, finish_reason }],
        }) +
        "\n\n";
      res.writeHead(200, { "Content-Type": "text/event-stream" });
      res.end(chunk({ role: "assistant", content: "OK" }) + chunk({}, "stop") + "data: [DONE]\n\n");
    });
  });
  await new Promise((resolve) => {
    model.listen(0, "127.0.0.1", resolve);
  });
  model.unref();
  const provider = {
    baseUrl: "http://127.0.0.1:" + model.address().port + "/v1",
    apiKey: "loopback-only",
    api: "openai-completions",
    models: [
      {
        id: "fixture-chat",
        name: "Fixture Chat",
        reasoning: true,
        input: ["text"],
        contextWindow: 131072,
        maxTokens: 4096,
      },
    ],
  };
  const env = {
    GOMAXPROCS: "1",
    UV_THREADPOOL_SIZE: "2",
    MALLOC_ARENA_MAX: "1",
    RAYON_NUM_THREADS: "1",
    HOME: home,
    PATH: process.env.PATH,
    LANG: "en_US.UTF-8",
    TMPDIR: path.join(dir, "tmp"),
    XDG_CACHE_HOME: path.join(dir, "cache"),
    OPENCLAW_HOME: home,
    OPENCLAW_STATE_DIR: state,
    OPENCLAW_CONFIG_PATH: config,
    OPENCLAW_GATEWAY_TOKEN: token,
    OPENCLAW_GATEWAY_PORT: String(p),
    OPENCLAW_NO_RESPAWN: "1",
    GIT_NO_LAZY_FETCH: "1",
    OPENCLAW_DISABLE_BONJOUR: "1",
    OPENCLAW_SKIP_CHANNELS: "1",
    OPENCLAW_SKIP_GMAIL_WATCHER: "1",
    OPENCLAW_SKIP_ACPX_RUNTIME: "1",
    OPENCLAW_SKIP_BROWSER_CONTROL_SERVER: "1",
    OPENCLAW_SKIP_STARTUP_MODEL_PREWARM: "1",
    NODE_COMPILE_CACHE: path.join(D, "cache/node"),
  };
  fs.writeFileSync(
    config,
    JSON.stringify({
      gateway: {
        mode: "local",
        bind: "loopback",
        port: p,
        auth: { mode: "token" },
        controlUi: {
          enabled: true,
          root: path.resolve(source, "dist/control-ui"),
          allowedOrigins: [url],
        },
      },
      models: { providers: { fixture: provider } },
      agents: {
        defaults: { workspace, skipBootstrap: true, model: { primary: "fixture/fixture-chat" } },
      },
      update: { checkOnStart: false },
      logging: { level: "silent", consoleLevel: "warn", file: path.join(dir, "gateway.log") },
    }),
    { mode: 0o600 },
  );
  const identity = (name) =>
    loadOrCreateDeviceIdentity({
      env: { ...env, OPENCLAW_STATE_DIR: path.join(base, "client-" + name) },
    });
  const removed = identity("removed"),
    active = identity("active"),
    admin = identity("admin"),
    old = removed.deviceId,
    next = active.deviceId;
  const pref = {
    workspace,
    folder: workspace,
    where: { kind: "device", id: old },
    worktree: false,
    freshWorkspace: true,
    thinkingLevel: "medium",
    projectId: "",
  };
  const entries = {
    "new-session.migration.v1": true,
    [main]: pref,
    [sibling]: { workspace, where: { kind: "device", id: next }, thinkingLevel: "high" },
    ...(remember
      ? {
          [pal]: {
            agentId: "main",
            selection: {
              workspace,
              folder: workspace,
              where: pref.where,
              worktree: false,
              freshWorkspace: true,
              projectId: "",
            },
          },
        }
      : {}),
  };
  let gateway,
    op,
    invokes = 0,
    stopped = false;
  const clients = new Set();
  const read = async () => {
    const res = await op.request("users.prefs.get", { keys: Object.keys(entries) });
    check(res.status === "ok", "durable preferences");
    return res.entries;
  };
  const verify = async (reset = false, expected = entries) => {
    const got = await read();
    const wanted = structuredClone(expected);
    if (reset) {
      wanted[main].where = { kind: "local", keepLocal: true };
      if (remember) {
        wanted[pal].selection.where = { kind: "local", keepLocal: true };
      }
    }
    for (const k of Object.keys(wanted)) {
      check(isDeepStrictEqual(got[k], wanted[k]), "preference mismatch " + k);
    }
    log(reset ? "saved reset" : "loaded unchanged");
  };
  const remove = async () => {
    const last = await read();
    check(
      last[main].where.id === old && (!remember || last[pal].selection.where.id === old),
      "saved targets",
    );
    check(isDeepStrictEqual(last[sibling], entries[sibling]), "sibling before removal");
    const r = await op.request("device.pair.remove", { deviceId: old });
    check(r.deviceId === old, "remove");
    log("removed device");
    await verify(!stable && !before, last);
  };
  const connect = async (deviceIdentity, name, attempt = 0) => {
    check(attempt < 12, "handshake retries");
    const node = name !== "operator";
    let accepted = false,
      failed = "",
      error = "",
      pendingHandled = false;
    const c = new GatewayClient({
      url: url.replace("http", "ws"),
      token,
      deviceIdentity,
      clientName: node ? "node-host" : "cli",
      clientDisplayName: name,
      mode: node ? "node" : "cli",
      role: node ? "node" : "operator",
      scopes: node
        ? []
        : [
            "operator.admin",
            "operator.read",
            "operator.write",
            "operator.pairing",
            "operator.approvals",
          ],
      onHelloOk: () => {
        accepted = true;
      },
      onEvent: (e) => {
        if (node && e.event === "node.invoke.request") {
          invokes++;
        }
      },
      onConnectError: (e) => {
        log("connection state");
        error = safe(e.code ?? e.name);
        failed = /pairing required|not paired/i.test(e.message)
          ? "pair"
          : /unauthor/i.test(e.message)
            ? "auth"
            : "other";
      },
    });
    clients.add(c);
    c.start();
    await until(
      async () => {
        if (accepted) {
          return true;
        }
        if (error === "UNAVAILABLE") {
          await wait(1400);
          pendingHandled = true;
          return "retry";
        }
        if (node && !pendingHandled && failed) {
          const { pending } = await op.request("device.pair.list", {});
          const target = pending.find((x) => x.deviceId === deviceIdentity.deviceId);
          if (target) {
            await op.request("device.pair.approve", { requestId: target.requestId });
            pendingHandled = true;
            await c.stopAndWait();
            return "restart";
          }
        }
        if (failed && !node) {
          check(false, "operator auth " + error);
        }
        if (failed === "auth") {
          check(false, "auth " + name);
        }
        return false;
      },
      "connect " + name,
      40000,
    );
    if (pendingHandled) {
      await c.stopAndWait();
      clients.delete(c);
      return await connect(deviceIdentity, name, attempt + 1);
    }
    if (node) {
      await c.request("node.runnerInventory.update", {
        protocolFeatures: [NODE_WORKER_SUPERVISOR_PROTOCOL_FEATURE],
        workerHost: {
          enabled: true,
          capacity: { total: 2, available: 2 },
          environmentSession: 1,
          deviceFolders: true,
          capturedExecPolicy: true,
          promptContext: 1,
          execMemoryBoundary: true,
          workspaceResultVersion: 2,
          workspaceGitInspection: 1,
          preparedWorkspace: 1,
          requesterProcessStop: 1,
        },
      });
    }
    log("connected");
    return c;
  };
  try {
    log("starting");
    gateway = spawn(
      process.execPath,
      [
        path.join(source, "openclaw.mjs"),
        "gateway",
        "run",
        "--port",
        String(p),
        "--bind",
        "loopback",
      ],
      { env, cwd: dir, stdio: ["ignore", "pipe", "pipe"] },
    );
    gateway.stdout.resume();
    // Report only recognized startup errors. Child output can contain private data.
    let starting = true;
    const startup = new Set();
    gateway.stderr.setEncoding("utf8");
    gateway.stderr.on("data", (chunk) => {
      if (starting) {
        if (chunk.includes("EACCES")) {
          for (const [pattern, category] of [
            ["/home/node/stable/", "release"],
            ["/.ws-tmp/sessions/", "session"],
            ["/home/node/work/", "workspace"],
            ["/tmp/", "temporary"],
            ["mkdir", "mkdir"],
            ["open ", "open"],
            ["scandir", "scandir"],
            ["spawn", "spawn"],
            ["stat ", "stat"],
            ["access ", "access"],
            ["copyfile", "copyfile"],
          ]) {
            if (chunk.includes(pattern)) {
              startup.add("permission " + category);
            }
          }
        }
        for (const label of [
          "EACCES",
          "EPERM",
          "EADDRINUSE",
          "ENOENT",
          "ENOSPC",
          "ERR_MODULE_NOT_FOUND",
          "MODULE_NOT_FOUND",
          "ERR_DLOPEN_FAILED",
          "SyntaxError",
          "TypeError",
          "ReferenceError",
          "Invalid config",
          "Cannot find package",
          "Cannot find module",
          "Permission denied",
          "Gateway failed to start",
          "Gateway start blocked",
          "SQLite",
          "heap out of memory",
          "GLIBC_",
        ]) {
          if (chunk.includes(label)) {
            startup.add(label);
          }
        }
      }
    });
    gateway.on("exit", (code, signal) => {
      if (starting) {
        for (const label of startup) {
          console.error("Gateway startup:", label);
        }
        const signals = ["SIGABRT", "SIGKILL", "SIGILL", "SIGBUS", "SIGSEGV", "SIGTERM"];
        const result = signals.includes(signal) ? signal : code === 0 ? "clean" : "nonzero";
        console.error("Gateway exited:", result);
      }
      log("process exit");
      stopped = true;
    });
    await until(
      async () => {
        check(!stopped, "gateway stopped");
        return fetch(url + "/healthz", { signal: AbortSignal.timeout(1500) }).then(
          (x) => x.ok,
          () => false,
        );
      },
      "gateway health",
      240000,
    );
    await until(
      async () => {
        check(!stopped, "early Gateway exit");
        return fetch(url + "/readyz", { signal: AbortSignal.timeout(2500) }).then(
          (r) => r.ok,
          () => false,
        );
      },
      "gateway readiness",
      120000,
    );
    log("gateway ready");
    const ui = await fetch(url + "/new");
    const html = await ui.text();
    check(html.includes(build.commit), "served build identity");
    check(
      ui.ok && html.includes("<script") && html.toLowerCase().includes("<!doctype html"),
      "served UI",
    );
    starting = false;
    log("serving ui");
    op = await connect(admin, "operator");
    if (stable) {
      const off = await connect(removed, "deleted-mac");
      await off.stopAndWait();
      clients.delete(off);
      await connect(active, "active-mac");
      const saved = await op.request("users.prefs.set", { entries });
      check(saved.status === "ok", "stable prefs write " + safe(saved.status));
      log("saved preferences");
      await verify();
      if (legacy) {
        await remove();
      }
    } else {
      await verify();
      await connect(active, "active-mac");
    }
    const { nodes } = await op.request("node.list", {});
    const dropped = nodes.find((n) => n.nodeId === old);
    check(legacy ? !dropped : dropped?.paired && !dropped.connected, "offline node");
    const { environments } = await op.request("environments.list", {});
    const online = environments.find((e) => e.id === "node:" + next);
    log("inventory");
    check(online?.status === "available" && online.sessionHost, "active host");
    if (callback) {
      await callback({
        url,
        token,
        kind,
        remember,
        legacy,
        old,
        next,
        op,
        read,
        remove,
        main,
        pal,
        sibling,
        entries,
        log,
        invokes: () => invokes,
        build,
      });
    }
  } finally {
    model.close();
    for (const c of clients) {
      await c.stopAndWait({ timeoutMs: 2000 }).catch(() => {});
    }
    if (gateway && !stopped) {
      gateway.kill("SIGTERM");
      await until(() => stopped, "gateway exit", 45000).catch(() => {
        if (!stopped) {
          gateway.kill("SIGKILL");
        }
      });
    }
  }
  if (stable) {
    fs.writeFileSync(path.join(base, "seed-ok"), release, { flag: "wx" });
  }
  log("complete");
}
if (process.argv[2] === "seed") {
  for (const kind of process.argv.slice(3)) {
    await run("stable", kind);
  }
}
