#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
export GIT_NO_LAZY_FETCH=1

fail() { printf 'PR 206528: %s\n' "$1" >&2; exit 1; }

init() {
  local stage=$1
  [[ $(uname -s) == Linux ]] || fail 'use the isolated Linux runner only'
  for dir in "${CONTROL:?}" "${SCRATCH:?}"; do
    [[ $dir == /* && -d $dir ]] || fail 'CONTROL and SCRATCH must be existing absolute directories'
  done
  sdk=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
  local control
  control=$(realpath -e -- "$CONTROL")
  [[ $sdk == "$control/sdk" || $sdk == "$control" ]] || fail 'scripts must be in CONTROL/sdk or CONTROL'
  run=$(mktemp -d -- "${SCRATCH%/}/sdk-206528-$stage.XXXXXXXX")
  mkdir -p -- "$run/home" "$run/tmp" "$run/state"
  touch -- "$run/user.npmrc" "$run/global.npmrc"
  local offline=${PROOF_OFFLINE:-1}
  [[ $offline == 1 || $offline == 0 ]] || fail 'PROOF_OFFLINE must be 0 or 1'
  local pm_offline=true
  [[ $offline == 1 ]] || pm_offline=false
  pnpm_store=${PROOF_PNPM_STORE:-$SCRATCH/pnpm-store}
  [[ $pnpm_store == /* ]] || fail 'pnpm store must be absolute across package working directories'
  clean=(env -i "PATH=${PATH:?}" "HOME=$run/home" "TMPDIR=$run/tmp" LANG=C.UTF-8 CI=1
    GIT_NO_LAZY_FETCH=1 GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    "OPENCLAW_STATE_DIR=$run/state" OPENCLAW_TEST_PROJECTS_SERIAL=1 OPENCLAW_VITEST_MAX_WORKERS=1
    OPENCLAW_BUILD_CACHE=0 "PNPM_CONFIG_STORE_DIR=$pnpm_store" "PNPM_CONFIG_OFFLINE=$pm_offline"
    "npm_config_userconfig=$run/user.npmrc" "npm_config_globalconfig=$run/global.npmrc" npm_config_audit=false
    npm_config_fund=false npm_config_update_notifier=false "npm_config_offline=$pm_offline"
    "npm_config_cache=${PROOF_NPM_CACHE:-$SCRATCH/npm-cache}")
  [[ $("${clean[@]}" node --version) == v24.22.1 ]] || fail 'expected pinned Node v24.22.1'
  local pnpm_path
  pnpm_path=$(type -P pnpm) || fail 'pnpm missing from runner PATH'
  "${clean[@]}" node --input-type=commonjs -e '
    const fs = require("node:fs"), path = require("node:path");
    const dir = "/opt/proof/node_modules/pnpm";
    const pkg = JSON.parse(fs.readFileSync(path.join(dir, "package.json")));
    if (pkg.name !== "pnpm" || pkg.version !== "12.15.0" ||
        fs.realpathSync(process.argv[1]) !== fs.realpathSync(path.resolve(dir, pkg.bin.pnpm))) process.exit(1);
  ' "$pnpm_path" 2>/dev/null || fail 'PATH must select the Docker-installed pnpm@12.15.0 executable, not Corepack'
  if [[ $stage != focused ]]; then
    local npm_version status
    npm_version=$("${clean[@]}" npm --version 2>"$run/npm-version.log") || { status=$?; diagnose npm-version "$status"; exit "$status"; }
    [[ $npm_version =~ ^([0-9]+)\.([0-9]+)\.[0-9]+$ ]] &&
      (( BASH_REMATCH[1] > 11 || (BASH_REMATCH[1] == 11 && BASH_REMATCH[2] >= 19) )) ||
      fail 'npm 11.19+ is required for repository pack/install policy'
  fi
  printf 'PR 206528: %s started\n' "$stage"
}

private_step() {
  local label=$1 status=0; shift
  printf 'PR 206528: %s\n' "$label"
  "$@" >"$run/$label.log" 2>&1 || status=$?
  if ((status != 0)); then diagnose "$label" "$status"; exit "$status"; fi
}

diagnose() {
  printf 'PR 206528: %s failed (exit %d): ' "$1" "$2" >&2
  "${clean[@]}" python3 -I "$sdk/diagnose.py" "$run/$1.log" >&2
}

verify_tree() {
  local root=$1 expected=$2
  [[ $root == /* && -d $root ]] || fail 'checkout must be an absolute directory'
  local -a git=("${clean[@]}" git -C "$root")
  [[ $("${git[@]}" rev-parse --show-toplevel) == "$(realpath -e -- "$root")" ]] || fail 'not a worktree root'
  if "${git[@]}" symbolic-ref -q HEAD >/dev/null; then fail 'detached worktree required'; fi
  [[ $("${git[@]}" write-tree) == "$expected" ]] || fail 'unexpected staged tree'
  "${git[@]}" diff --no-ext-diff --quiet -- || fail 'unstaged product edits'
}

candidate_tree=766cc461afc973468a2bad310a43790fd919d5f8
base_tree=fa97e9bb8b06fcd25743d57272c9b72fd0c40ea6
published_parent=943da73f9b0c4c2191eb466b913883033ea5d381

deps() (
  cd -- "$1" || exit 1
  [[ $("${clean[@]}" pnpm --version) == 12.15.0 ]] || fail 'expected pnpm 12.15.0'
  [[ $("${clean[@]}" bun --version) == 1.4.4 ]] || fail 'expected Bun 1.4.4'
  local -a args=(install --frozen-lockfile --store-dir "$pnpm_store")
  if [[ ${PROOF_OFFLINE:-1} == 1 ]]; then args+=(--offline); fi
  "${clean[@]}" pnpm "${args[@]}"
)

check_tgz_path() {
  [[ ${CANDIDATE_TGZ:?} == /* && $CANDIDATE_TGZ == *.tgz ]] || fail 'CANDIDATE_TGZ must be an absolute .tgz path'
  [[ -d $(dirname -- "$CANDIDATE_TGZ") && ! -L $CANDIDATE_TGZ ]] || fail 'missing output parent or symlink target'
}
