#!/bin/bash
set -euo pipefail
umask 077
scripts=$(cd "$(dirname "$0")" && pwd -P)
cd "$CANDIDATE"
export CANDIDATE_SHA
CANDIDATE_SHA=$(git rev-parse HEAD)
test "$(git rev-parse 'HEAD^{tree}')" = dca6c89859b467500a41b55b13d54dccd325dd40
test "$(shasum -a 256 "$FINAL_MESSAGE" | cut -d' ' -f1)" = 1909899d2245e31cf6b342443ad80cad86fc7f5277f31182746fe929945e7737
test -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}${ACTIONS_RUNTIME_TOKEN:-}${SSH_AUTH_SOCK:-}${GITHUB_ENV:-}"
for private_file in "$HOME/.git-credentials" "$HOME/.netrc" "$HOME/.config/gh/hosts.yml" "$HOME/.aws/credentials" "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa" "$CANDIDATE/.env"; do
  [[ ! -e $private_file && ! -L $private_file ]] || { echo 'Worker admission failed: credential file or source .env present.' >&2; exit 1; }
done
if [[ -r "$HOME/.npmrc" ]] && grep -Eiq '(_auth|password|token|username)' "$HOME/.npmrc"; then
  echo 'Worker admission failed: npm credential configuration present.' >&2; exit 1
fi
/usr/bin/security find-identity -v -p codesigning | grep -Eq '^[[:space:]]*0 valid identities found[[:space:]]*$' || { echo 'Worker admission failed: empty signing inventory not verified.' >&2; exit 1; }
df -h "$CANDIDATE"
if [[ $PROOF_LANE == focused ]]; then
  pnpm install --frozen-lockfile
  failed=0
  node --import tsx --input-type=module <<'JS' || failed=1
import { randomUUID } from 'node:crypto';
import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { execLaunchctl } from './src/daemon/launchd-exec.ts';
import { readLoadedLaunchAgentState } from './src/daemon/launchd-runtime.ts';

const label = `org.example.lookup.${randomUUID()}`;
const domain = `gui/${process.getuid()}`;
const args = ['print', `${domain}/${label}`];
const expected = `Could not find service "${label}"`;
const native = spawnSync('/bin/launchctl', args, {encoding: 'utf8', timeout: 5000});
if (native.error || native.status !== 113 || !(native.stdout + native.stderr).includes(expected)) {
  console.log('INCONCLUSIVE native lookup: missing known-absent GUI control'); process.exit(2);
}
process.env.PATH = mkdtempSync(join(tmpdir(), 'empty-command-search-'));
const command = await execLaunchctl(args, 5000);
const same = command.termination === 'exit' && command.code === native.status && (command.stdout + command.stderr).includes(expected);
let observed = false;
try {
  const state = await readLoadedLaunchAgentState({...process.env, OPENCLAW_LAUNCHD_LABEL: label}, {requireExactAbsence: true});
  observed = state.loadState.status === 'not-loaded';
} catch {}
console.log(`READ-ONLY native command lookup: system tool recognized absent label=true; adapter recognized absence=${same}; loaded-state reader recognized absence=${observed}; executable missing=${command.errorCode === 'ENOENT'}`);
if (!same || !observed) process.exitCode = 1;
JS
  (cd "$BASE" && pnpm install --frozen-lockfile)
  for lane in hooks regression ts; do
    bash "$scripts/focused.sh" "$lane" || failed=1
  done
  if swift package --package-path apps/macos resolve --force-resolved-versions; then
    bash "$scripts/focused.sh" swift || failed=1
  else
    echo 'SETUP: SwiftPM could not resolve the locked macOS package dependencies.' >&2
    failed=1
  fi
  exit "$failed"
fi
case "$PROOF_LANE" in fresh|schema|stable) ;; *) exit 2;; esac
pnpm install --frozen-lockfile --config.node-linker=hoisted
bash "$scripts/packaged.sh" package
CANDIDATE_ZIP="$RUNNER_TEMP/package-203382/OpenClaw.zip"
test -s "$CANDIDATE_ZIP"
CANDIDATE_ZIP_SHA256=$(shasum -a 256 "$CANDIDATE_ZIP" | cut -d' ' -f1)
export CANDIDATE_ZIP CANDIDATE_ZIP_SHA256
bash "$scripts/packaged.sh" "$PROOF_LANE"
