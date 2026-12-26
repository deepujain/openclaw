import { randomUUID } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { setTimeout as wait } from "node:timers/promises";
import { isDeepStrictEqual } from "node:util";
import { chromium } from "playwright";
import { createControlUiE2eArtifactDir } from "../../ui/src/test-helpers/control-ui-e2e-artifacts.ts";
import { run, check, until } from "./gateway.mjs";
const mode = process.argv[2],
  before = mode === "before";
const out = createControlUiE2eArtifactDir("compose-" + mode, ".ws-tmp/results");
async function proof({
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
  invokes,
  build,
}) {
  const prompt = randomUUID();
  let stage = "boot",
    dispatch = 0,
    created = 0,
    accepted = 0,
    acceptedKey;
  const trace = [];
  function event(action, fields = {}) {
    const row = { stage, action, ...fields };
    trace.push(row);
    log(action);
    fs.writeFileSync(
      path.join(out, kind + ".json"),
      JSON.stringify({ commit: build.commit, stable: "2026.12.13", kind, trace }, null, 2),
    );
  }
  const browser = await chromium.launch({
    headless: true,
    args: [
      "--disable-partial-raster",
      "--disable-gpu-rasterization",
      "--disable-background-networking",
      "--disable-component-update",
      "--no-first-run",
      "--disable-sync",
      "--disable-default-apps",
    ],
  });
  const ctx = await browser.newContext({
    locale: "en-US",
    serviceWorkers: "block",
    viewport: { width: 1360, height: 910 },
    reducedMotion: "reduce",
  });
  await ctx.route("**/*", (route) => {
    const u = new URL(route.request().url());
    return u.origin === url || ["data:", "blob:"].includes(u.protocol)
      ? route.continue()
      : route.abort();
  });
  function monitor(page, tab) {
    const view = {
      page,
      tab,
      connected: false,
      inventory: 0,
      updated: 0,
      saved: false,
      absence: false,
      paired: false,
    };
    const target = (w) =>
      w?.kind === "local"
        ? "local"
        : w?.id === old
          ? "deleted-mac"
          : w?.id === next
            ? "active-mac"
            : "other";
    const key = remember ? pal : main;
    const dest = (e) => target(remember ? e?.[pal]?.selection?.where : e?.[main]?.where);
    page.on("websocket", (socket) => {
      const requests = new Map();
      socket.on("framesent", ({ payload }) => {
        let f;
        try {
          f = JSON.parse(String(payload));
        } catch {
          return;
        }
        if (!f.method) {
          return;
        }
        const { method, id, params: p } = f;
        requests.set(id, method);
        if (method === "node.invoke" || method === "sessions.place" || method === "sessions.move") {
          dispatch++;
          event(method, { tab });
        }
        if (method === "sessions.dispatch") {
          dispatch++;
          event(method, { tab });
        }
        if (method === "sessions.create") {
          created++;
          const remote = Boolean(
            p.execNode ||
            p.deviceFolder ||
            p.deviceId ||
            p.profileId ||
            p.dispatch ||
            p.placement?.deviceId ||
            p.execHost === "node" ||
            p.workerId ||
            p.workerProfileId,
          );
          const same = p.message === prompt;
          event("sessions.create", {
            tab,
            originalPrompt: same,
            remoteTarget: remote,
            execNodePresent: "execNode" in p,
          });
          if (remote || "execNode" in p || !same || tab !== "A") {
            view.badRequest = true;
          }
        }
        if (method === "users.prefs.set" && key in (p.entries ?? {})) {
          if (tab === "B" && dest(p.entries) === "active-mac") {
            view.wroteActive = true;
          }
          event("preference write", { tab, destination: dest(p.entries) });
        }
      });
      socket.on("framereceived", ({ payload }) => {
        let f;
        try {
          f = JSON.parse(String(payload));
        } catch {
          return;
        }
        if (f.event === "users.prefs.changed" && f.payload?.keys?.includes(key)) {
          view.updated++;
          event("users.prefs.changed", { tab });
        }
        const method = requests.get(f.id);
        if (!method) {
          return;
        }
        requests.delete(f.id);
        const data = f.payload || {};
        if (method === "connect") {
          view.connected = Boolean(f.ok) && data.server?.buildId === build.buildId;
          event("connect", {
            tab,
            ok: Boolean(f.ok),
            buildMatches: data.server?.buildId === build.buildId,
          });
        }
        if (method === "environments.list" && f.ok) {
          view.inventory++;
          view.paired = data.environments?.some((e) => e.id === "node:" + old);
        }
        if (method === "node.list" && f.ok && Array.isArray(data.nodes)) {
          view.absence = !data.nodes.some((n) => n.nodeId === old);
          event("node.list", { tab, removedAbsent: view.absence });
        }
        if (method === "users.prefs.get" && f.ok && data.entries?.[key]) {
          view.saved = dest(data.entries) === "active-mac";
          event("preference read", { tab, destination: dest(data.entries) });
        }
        if (method === "sessions.create") {
          const result = {
            tab,
            ok: f.ok === true,
            created: Boolean(data.key) && Boolean(data.sessionId) && Boolean(data.entry),
            runStarted: data.runStarted === true,
            runError: Boolean(data.runError),
            remoteEntry: Boolean(
              data.entry?.execNode ||
              data.entry?.deviceFolder ||
              data.entry?.workerId ||
              data.entry?.workerProfileId ||
              data.entry?.execHost === "node",
            ),
            runIdPresent: Boolean(data.runId),
          };
          if (
            result.ok &&
            result.created &&
            result.runIdPresent &&
            result.runStarted &&
            !result.runError &&
            !result.remoteEntry
          ) {
            accepted++;
            acceptedKey = data.key;
          }
          view.result = result;
          event("sessions.create response", result);
        }
      });
    });
    return view;
  }
  const launch = async (tab) => {
    const page = await ctx.newPage();
    page.setDefaultTimeout(35000);
    const view = monitor(page, tab);

    await page.goto(url + "/new#token=" + encodeURIComponent(token), {
      waitUntil: "domcontentloaded",
      timeout: 90000,
    });
    await until(() => view.connected && view.inventory, "connected inventory " + tab, 65000);
    view.marker = page.locator("#new-session-where-trigger:visible").first();
    view.input = page.locator(".new-session-page__composer textarea:visible").first();
    view.submit = page.locator(".new-session-page__start-submit:visible").first();
    await view.input.waitFor();
    await view.marker.waitFor();
    return view;
  };
  async function compose(v) {
    const p = v.page;
    await p.keyboard.press("ControlOrMeta+K");
    const input = p.locator(".cmd-palette__input:visible");
    await input.waitFor();
    await p.getByRole("tab", { name: "Compose", exact: true }).click();
    const send = p.getByRole("button", { name: "Start new session in background", exact: true });
    const project = p.locator(".palette-session-settings__workspace:visible").first();
    const open = async () => {
      if (!(await project.isVisible())) {
        await p.getByRole("button", { name: "New session settings", exact: true }).click();
      }
      await project.waitFor();
    };
    await open();
    const checkbox = p.locator(".palette-session-settings__remember input[type=checkbox]").last();
    await checkbox.waitFor({ state: "attached" });
    await until(async () => (await checkbox.isChecked()) === remember, "Remember");
    return { input, send, project, open, checkbox };
  }
  async function picker(d, expected, suffix) {
    const project = d.project,
      p = project.page();
    await d.open();
    await project.click();
    const choices = p.locator(".palette-session-settings__choices:visible").first();
    await choices.waitFor();
    const expectedId =
      expected === "local" ? "local" : "device:" + (expected === "deleted-mac" ? old : next);
    const selected = choices.locator("[data-machine][aria-pressed=true]");
    const machine = (await selected.count())
      ? await selected.first().getAttribute("data-machine")
      : null;
    const active = choices.locator('[data-machine="device:' + next + '"]').first();
    event("picker", {
      selected:
        machine === "local"
          ? "local"
          : machine === "device:" + old
            ? "deleted-mac"
            : machine === "device:" + next
              ? "active-mac"
              : "unavailable",
      activeDisabled: (await active.count())
        ? (await active.getAttribute("aria-disabled")) === "true"
        : null,
    });

    const mask = [choices.locator(".new-session-page__hosted-reason")];
    await p.evaluate(() => document.fonts.ready.then(() => true));
    for (const el of await choices
      .locator(".palette-session-settings__machine,.palette-session-settings__label")
      .all()) {
      const value = (await el.textContent()).trim().toLowerCase();
      if (
        ![
          "active-mac",
          "deleted-mac",
          "this computer",
          "local",
          "new workspace",
          "workspace",
          "unavailable",
          "environment unavailable",
          "device unavailable",
          "auto",
          "auto (least busy)",
        ].includes(value)
      ) {
        mask.push(el);
      }
    }
    check(machine === expectedId, "selected machine");
    await selected
      .first()
      .evaluate((el) => el.scrollIntoView({ block: "center", behavior: "instant" }));
    check(!(await choices.locator("input,textarea,img,canvas,iframe").count()), "picker contents");
    const text = await choices.textContent();
    check(
      ![prompt, old, next, token, entries[main].workspace].some((value) => text.includes(value)) &&
        !text.includes("/"),
      "unsafe picker",
    );
    await choices.screenshot({
      path: path.join(out, kind + "-" + suffix + "-picker.png"),
      mask,
      maskColor: "#8a8d91",
      animations: "disabled",
      timeout: 10000,
    });
    await project.click();
    await choices.waitFor({ state: "hidden" });
  }
  const attrs = async (el) => (await el.getAttribute("aria-label")) || "";
  const local = async (el) =>
    !(await el.getAttribute("data-device-id")) &&
    !(await el.getAttribute("data-cloud-profile")) &&
    !(await el.getAttribute("data-auto-device")) &&
    !(await el.getAttribute("data-hosted-runtime"));
  try {
    event("upgrade", {
      loadedAllSettings: true,
      sibling: "active-mac",
      olderSelection: "deleted-mac",
      removedBeforeUpgrade: legacy,
    });
    const a = await launch("A");
    const page = a.page;
    if (legacy) {
      stage = "legacy /new";
      log("legacy");
      await a.input.fill(prompt);
      await until(
        async () => a.absence && (await local(a.marker)) && (await a.submit.isEnabled()),
        "legacy recovery",
      );
      check((await read())[main].where.id === old, "legacy preference");
      event("legacy recovery", {
        destination: "local",
        enabled: true,
        storedStillStale: (await read())[main].where.id === old,
      });
      await a.submit.click();
    } else {
      stage = "offline";
      log("opening compose");
      const d = await compose(a);
      await d.input.fill(prompt);
      await d.open();
      await until(
        async () => (await attrs(d.project)).includes("deleted-mac") && (await d.send.isDisabled()),
        "offline preserved",
      );
      event("offline", {
        remember: await d.checkbox.isChecked(),
        destination: "deleted-mac",
        sendEnabled: false,
        inCatalog: a.paired,
      });
      check((await d.input.inputValue()) === prompt, "open prompt before removal");
      stage = "removal";
      await remove();
      event("removal verified", {
        savedLocalWithKeepLocal: !before,
        otherFieldsIntact: true,
        siblingIntact: true,
      });
      if (before) {
        check(
          !(await op.request("node.list", {})).nodes.some((n) => n.nodeId === old),
          "stable removal",
        );
        await wait(1600);
        await d.open();
        check(
          (await attrs(d.project)).includes("deleted-mac") && (await d.send.isDisabled()),
          "baseline did not reproduce",
        );
        event("baseline after deletion", { destination: "deleted-mac", sendEnabled: false });
        await picker(d, "deleted-mac", "before");
        return;
      }
      await until(async () => await d.send.isEnabled(), "Local after removal", 30000);
      check(
        !(await op.request("node.list", {})).nodes.some((n) => n.nodeId === old),
        "authoritative removal",
      );
      await d.open();
      const label = await attrs(d.project);
      check(
        label &&
          !label.includes("deleted-mac") &&
          !label.includes("active-mac") &&
          (await d.input.inputValue()) === prompt,
        "Local and intact prompt",
      );
      event("recovered", { destination: "local", sendEnabled: true, originalPrompt: true });
      stage = "save in B";
      log("second tab");
      const b = await launch("B");
      const previous = a.updated;
      if (remember) {
        const other = await compose(b);
        await other.project.click();
        await b.page
          .locator('[data-machine="device:' + next + '"][data-project=""]:visible')
          .first()
          .click();
      } else {
        await b.marker.click();
        await b.page
          .locator('[data-value="device:' + next + '"]:visible')
          .first()
          .click();
      }
      const selected = async () => {
        const e = await read();
        return (remember ? e[pal]?.selection : e[main])?.where?.id === next;
      };
      await until(async () => b.wroteActive && (await selected()), "save from second tab");
      await until(() => a.saved && a.updated > previous, "first tab received refreshed preference");
      await page.bringToFront();
      await d.open();
      check(
        (await attrs(d.project)) === label &&
          (await d.input.inputValue()) === prompt &&
          (await d.send.isEnabled()),
        "original draft moved",
      );
      event("after save", {
        tab: "A",
        destination: "local",
        promptPreserved: true,
        tabBSaved: "active-mac",
      });
      await picker(d, "local", "after");
      stage = "submit";
      log("submit");
      await d.input.focus();
      await d.input.press("ControlOrMeta+Enter");
    }
    await until(() => a.result, "create acknowledgement", 65000);
    check(
      !a.badRequest && created === 1 && accepted === 1 && acceptedKey,
      "local session acceptance",
    );
    if (!legacy) {
      await page.locator(".cmd-palette__input:visible").waitFor({ state: "hidden" });
      stage = "next draft";
      log("next draft");
      const fresh = await compose(a);
      await until(
        async () => (await attrs(fresh.project)).includes("active-mac"),
        "next draft selection",
      );
      check(!(await fresh.input.inputValue()), "next draft empty");
      event("next draft", { destination: "active-mac", empty: true });
      await picker(fresh, "active-mac", "next");
    }
    const after = await read();
    check(isDeepStrictEqual(after[sibling], entries[sibling]), "sibling destination");
    if (legacy) {
      check(after[main].where.id === old, "legacy default overwritten");
    }
    if (!legacy) {
      check(
        (remember ? after[pal]?.selection : after[main])?.where.id === next,
        "newer preference overwritten",
      );
    }
    check(dispatch === 0 && invokes() === 0, "remote dispatch");
    event("completed", {
      sessionsCreated: created,
      accepted,
      dispatch,
      remoteInvocations: invokes(),
      siblingIntact: true,
    });
  } finally {
    await browser.close();
  }
}
for (const kind of process.argv.slice(3)) {
  await run(mode, kind, proof);
}
