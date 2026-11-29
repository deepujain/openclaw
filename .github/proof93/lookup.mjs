import { spawnSync } from "node:child_process";
import { readdirSync } from "node:fs";
import { execLaunchctl } from "./src/daemon/launchd-exec.ts";
import { readLoadedLaunchAgentState } from "./src/daemon/launchd-runtime.ts";

const [side, label, empty] = process.argv.slice(2);
if (
  !["main", "before", "after"].includes(side) ||
  !/^org\.example\.lookup\.[a-f0-9-]{36}$/.test(label) ||
  readdirSync(empty).length
)
  process.exit(2);
const domain = `gui/${process.getuid()}`;
const args = ["print", `${domain}/${label}`];
const absent = `Could not find service "${label}" in domain for user ${domain.replace("/", ": ")}`;
const matches = (text) => text.split("\n").includes(absent);
process.env.PATH = empty;
const control = spawnSync("/bin/launchctl", args, { encoding: "utf8", timeout: 5000 });
if (control.error || control.status !== 113 || !matches(control.stderr)) {
  console.log(`LOOKUP ${side} INCONCLUSIVE native-control`);
  process.exit(2);
}
const adapter = await execLaunchctl(args, 5000);
const found = adapter.termination === "exit" && adapter.code === 113 && matches(adapter.stderr);
const missing = adapter.termination === "error" && adapter.errorCode === "ENOENT";
let reader = "other";
try {
  const state = await readLoadedLaunchAgentState(
    { ...process.env, OPENCLAW_LAUNCHD_LABEL: label },
    { timeoutMs: 5000, requireExactAbsence: true },
  );
  if (state.loadState.status === "not-loaded") reader = "absent";
} catch (error) {
  if (String(error.message).includes(`Cannot inspect launchd job ${domain}/${label}:`))
    reader = "refused";
}
const outcome =
  found && reader === "absent" ? "GREEN" : missing && reader === "refused" ? "RED" : "INCONCLUSIVE";
console.log(
  `LOOKUP ${side} ${outcome} native=113 adapter_absent=${found} adapter_ENOENT=${missing} reader=${reader}`,
);
process.exitCode = { GREEN: 0, RED: 40, INCONCLUSIVE: 2 }[outcome];
