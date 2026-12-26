#!/usr/bin/env bash
set -euo pipefail
mkdir -p candidate/.ws-tmp/proof results evidence
isolation=(--rm --user "$(id -u):$(id -g)" --cap-drop ALL --security-opt=no-new-privileges
  --volume "$PWD/candidate:/app" --hostname local --shm-size 1g)
offline=(--network none --volume "$PWD/.github/compose-proof:/app/.ws-tmp/proof:ro")
run_step() {
  local phase="$1"
  shift
  echo "Running $phase"
  if ! docker run -i "${isolation[@]}" "$@" >"$RUNNER_TEMP/$phase.log" 2>&1; then
    echo "Failed during $phase"
    grep -E '^phase: (before|candidate|stable) (checked|unchecked|legacy) [a-z ]{1,32}$' "$RUNNER_TEMP/$phase.log" | tail -4 || true
    exit 1
  fi
}
run_step dependencies compose-runtime bash -es <<'CONTAINER'
  mkdir -p "$HOME"
  test "$(node --version)" = v26.8.1
  test "$(pnpm --version)" = 12.15.0
  pnpm install --ignore-scripts --frozen-lockfile
  node -e 'require("node:assert/strict").equal(require("playwright/package.json").version,"1.66.0")'
CONTAINER
run_step build "${offline[@]}" compose-runtime bash -es <<'CONTAINER'
  mkdir -p "$HOME"
  pnpm build:runtime
  git diff --exit-code HEAD --
CONTAINER
run_step browser "${offline[@]}" --volume "$PWD/results:/results" compose-runtime bash -es <<'CONTAINER'
  mkdir -p "$HOME"
  node .ws-tmp/proof/gateway.mjs seed unchecked checked legacy
  node .ws-tmp/proof/browser.mjs before unchecked checked
  node .ws-tmp/proof/browser.mjs candidate unchecked checked legacy
CONTAINER
python3 .github/compose-proof/collect.py
