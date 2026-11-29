#!/bin/bash
set -euo pipefail
umask 077
scripts=$(cd "$(dirname "$0")" && pwd -P)
cd "$CANDIDATE"
export CANDIDATE_SHA
CANDIDATE_SHA=$(git rev-parse HEAD)
test "$(git rev-parse 'HEAD^{tree}')" = 8fb8f1ce43e7ca8e774c4850653785569dce23b1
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
  (cd "$BASE" && pnpm install --frozen-lockfile)
  failed=0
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
