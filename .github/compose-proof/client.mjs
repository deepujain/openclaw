import { generateKeyPairSync, createPublicKey, sign, createHash, randomUUID } from "node:crypto";
import fs from "node:fs";
import { buildDeviceAuthPayloadV3 } from "../../packages/gateway-client/src/device-auth.ts";
export function loadOrCreateDeviceIdentity({ env }) {
  const file = env.OPENCLAW_STATE_DIR;
  if (!fs.existsSync(file)) {
    fs.writeFileSync(
      file,
      generateKeyPairSync("ed25519").privateKey.export({ type: "pkcs8", format: "pem" }),
      { mode: 0o600, flag: "wx" },
    );
  }
  const privateKey = fs.readFileSync(file);
  const raw = createPublicKey(privateKey).export({ type: "spki", format: "der" }).subarray(-32);
  return {
    privateKey,
    deviceId: createHash("sha256").update(raw).digest("hex"),
    publicKey: raw.toString("base64url"),
  };
}
export const NODE_WORKER_SUPERVISOR_PROTOCOL_FEATURE = "node-worker-supervisor-v6";
export class GatewayClient {
  constructor(options) {
    this.o = options;
    this.pending = new Map();
  }
  start() {
    const o = this.o;
    const ws = (this.ws = new WebSocket(o.url));
    ws.addEventListener("error", () => o.onConnectError(new Error("socket")));
    ws.addEventListener("message", async ({ data }) => {
      const f = JSON.parse(data);
      if (f.type === "res") {
        const p = this.pending.get(f.id);
        if (!p) {
          return;
        }
        this.pending.delete(f.id);
        clearTimeout(p.timer);
        if (f.ok) {
          p.resolve(f.payload);
        } else {
          const e = new Error(f.error?.message || "failed");
          e.code = f.error?.code;
          p.reject(e);
        }
        return;
      }
      if (f.event !== "connect.challenge") {
        o.onEvent(f);
        return;
      }
      const { deviceIdentity: d, role, scopes, clientName: clientId, mode: clientMode, token } = o,
        nonce = f.payload.nonce,
        signedAtMs = Date.now(),
        platform = process.platform;
      const payload = buildDeviceAuthPayloadV3({
        deviceId: d.deviceId,
        clientId,
        clientMode,
        role,
        scopes,
        signedAtMs,
        token,
        nonce,
        platform,
      });
      const signature = sign(null, Buffer.from(payload), d.privateKey).toString("base64url");
      try {
        o.onHelloOk(
          await this.request("connect", {
            minProtocol: 4,
            maxProtocol: 4,
            client: {
              id: clientId,
              displayName: o.clientDisplayName,
              version: "2026.12.13",
              platform,
              mode: clientMode,
              instanceId: randomUUID(),
            },
            role,
            scopes,
            auth: { token },
            device: {
              id: d.deviceId,
              publicKey: d.publicKey,
              signature,
              signedAt: signedAtMs,
              nonce,
            },
            caps: [],
            commands: [],
          }),
        );
      } catch (e) {
        o.onConnectError(e);
      }
    });
  }
  request(method, params) {
    const id = randomUUID();
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("proof:timed out " + method)), 30000);
      this.pending.set(id, { resolve, reject, timer });
      this.ws.send(JSON.stringify({ type: "req", method, id, params }));
    });
  }
  async stopAndWait() {
    if (this.ws.readyState > 1) {
      return;
    }
    await new Promise((resolve) => {
      const t = setTimeout(resolve, 2000);
      this.ws.addEventListener(
        "close",
        () => {
          clearTimeout(t);
          resolve();
        },
        { once: true },
      );
      this.ws.close();
    });
  }
}
