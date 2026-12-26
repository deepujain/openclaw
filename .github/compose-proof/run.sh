#!/usr/bin/env bash
set -euo pipefail
mkdir results evidence
# The image owns the workspace. No container needs the runner's user ID.
workspace=$(docker create --network none --volume /home/node/work compose-runtime true)
trap 'docker rm -v "$workspace" >/dev/null' EXIT
isolation=(--rm --init --user node --cap-drop ALL --security-opt=no-new-privileges
  --volumes-from "$workspace" --hostname local --shm-size 1g)
offline=(--network none --volume "$PWD/.github/compose-proof:/home/node/work/.ws-tmp/proof:ro")
run_step() {
  local phase="$1"
  shift
  echo "Running $phase"
  local rc=0
  docker run -i "${isolation[@]}" "$@" >"$RUNNER_TEMP/$phase.log" 2>&1 || rc=$?
  if ((rc != 0)); then
    echo "Failed during $phase (exit $rc)"
    python3 .github/compose-proof/diagnose.py <"$RUNNER_TEMP/$phase.log"
    exit "$rc"
  fi
}
run_step dependencies --volume "$PWD/candidate:/input:ro" compose-runtime bash -es <<'CONTAINER'
  test "$(id -un)" = node
  test "$(id -u)" = 1000
  test -w "$HOME/stable/node_modules/openclaw"
  test "$(uname -m)" = aarch64
  test -w "$HOME"
  test -w .
  test "$(node --version)" = v26.8.1
  test "$(pnpm --version)" = 12.15.0
  cp -a --no-preserve=ownership /input/. .
  test "$(git rev-parse HEAD)" = 8b8abcd025fc6747d4cdf9f22982143bdfcb03c8
  test "$(git write-tree)" = 0fbc02c0f87ffc93f5bcc76fe350248a76b23144
  mkdir -p .ws-tmp/proof
  pnpm install --ignore-scripts --frozen-lockfile
  node -e 'require("node:assert/strict").equal(require("playwright/package.json").version,"1.66.0")'
CONTAINER
run_step build "${offline[@]}" compose-runtime bash -es <<'CONTAINER'
  mkdir -p .artifacts
  cp -R /opt/worker-native-assets .artifacts/
  echo "prepare validators"
  node scripts/prepare-protocol-validators.mjs
  echo "build runtime"
  NODE_OPTIONS=--max-old-space-size=8192 OPENCLAW_TSDOWN_MAX_OLD_SPACE_MB=8192 pnpm build:runtime
  echo "check tracked sources"
  git diff --exit-code HEAD --
CONTAINER
run_step browser "${offline[@]}" compose-runtime bash -es <<'CONTAINER'
  node .ws-tmp/proof/gateway.mjs seed unchecked checked legacy
  node .ws-tmp/proof/browser.mjs before unchecked checked
  node .ws-tmp/proof/browser.mjs candidate unchecked checked legacy
CONTAINER
docker cp "$workspace:/home/node/work/.ws-tmp/results/." results/
python3 .github/compose-proof/collect.py
