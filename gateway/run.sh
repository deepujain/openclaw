#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
export LC_ALL=C
die() { printf 'gateway proof: %s\n' "$1" >&2; exit 1; }
[[ $(uname -s) == Linux && $(id -u) != 0 && ${CI:-} == true ]] || die 'requires isolated nonroot Linux CI'
for key in SOURCE CONTROL CANDIDATE_TGZ CHROME_BIN EVIDENCE_DIR; do
  [[ ${!key:-} == /* ]] || die "requires absolute $key"
done
[[ -x $CHROME_BIN && -f $CANDIDATE_TGZ ]] || die 'missing Chromium or packed candidate'
[[ ${STABLE_VERSION:?} == 2026.11.12 && ${STABLE_INTEGRITY:?} == 'sha512-YI/DYLQ3t59tMQoWcePggR0X56QUu7odOQf1wj4uNUURjPqdMuUktnxr+E/JKD3zM9NVlgOZwXNubyzGqv+3Hg==' ]] || die 'stable pin mismatch'
source "$CONTROL/sdk/common.sh"
tree=$candidate_tree
[[ $(git -C "$SOURCE" show -s --format='%T %P' HEAD) == "$tree $published_parent" ]] && git -C "$SOURCE" diff --quiet HEAD -- || die 'not the held source tree'
[[ ! -L $CANDIDATE_TGZ && $(sha256sum < "$CANDIDATE_TGZ" | cut -d' ' -f1) == "${CANDIDATE_SHA256:?}" ]] || die 'Gateway consumer candidate digest mismatch'
[[ $(node -v) == v24.22.1 && $(cd / && pnpm -v) == 12.15.0 ]] || die 'requires runner-pinned Node 24.22.1 / pnpm 12.15.0'
work=$(mktemp -d /tmp/gateway-proof.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
mkdir -p -- "$work"/{home,tmp,stable,candidate,driver,packs} "$EVIDENCE_DIR"
[[ ! -L $EVIDENCE_DIR && -d $EVIDENCE_DIR && -w $EVIDENCE_DIR ]] || die 'requires a writable evidence directory (not a symlink)'
(shopt -s dotglob nullglob; files=("$EVIDENCE_DIR"/*); ((${#files[@]} == 0))) || die 'evidence directory must start empty'
cd "$work"
: >"$work/user.npmrc"
: >"$work/global.npmrc"
clean=(env -i PATH="$PATH" HOME="$work/home" TMPDIR="$work/tmp" CI=true LC_ALL=C NO_PROXY=127.0.0.1,localhost)
npm_clean() {
  local stage=$1 code summary hint
  shift
  "${clean[@]}" npm_config_cache="$work/npm-cache" npm_config_userconfig="$work/user.npmrc" npm_config_globalconfig="$work/global.npmrc" \
    timeout --kill-after=15s 12m npm --registry=https://registry.npmjs.org/ --ignore-scripts --no-audit --no-fund --loglevel=error "$@" >"$work/npm.log" 2>&1 && return 0
  code=$?; summary=$(tail -c 32768 "$work/npm.log")
  case "$summary" in
    *double-loading*) hint='config collision: verify distinct user/global npmrc files' ;;
    *EINTEGRITY*) hint='integrity failure: check pinned distribution and registry bytes' ;;
    *ENOSPC*) hint='no space: enlarge the disposable volume' ;;
    *E401*|*E403*) hint='registry access denied: use anonymous public registry access only' ;;
    *E404*|*ETARGET*) hint='missing registry artifact: verify the pinned version and its dependencies' ;;
    *ERESOLVE*) hint='dependency conflict: inspect the package dependency and peer ranges' ;;
    *EUNSUPPORTEDPROTOCOL*) hint='unexpected dependency specifier: verify production packaging' ;;
    *EBADENGINE*|*EBADPLATFORM*) hint='check pinned Node and target platform' ;;
    *ENOTFOUND*|*EAI_AGAIN*|*ETIMEDOUT*|*ECONNRESET*) hint='registry unavailable: check disposable runner DNS and egress' ;;
    *EACCES*|*EPERM*) hint='check nonroot install/cache directory ownership' ;;
    *'Exit handler never called'*) hint='npm did not finish: check Node/npm versions and free memory' ;;
    *) hint='unclassified npm failure: reproduce this stage privately on a fresh runner' ;;
  esac
  case "$code" in
    124) hint='12-minute npm deadline: check registry reachability and runner capacity' ;;
    137) hint='npm was killed: check container memory and deadline' ;;
    127) hint='npm or GNU timeout unavailable: check runner image' ;;
  esac
  printf 'gateway npm stage=%s exit=%d: %s\n' "$stage" "$code" "$hint" >&2; return "$code"
}
sri() { printf 'sha512-'; openssl dgst -sha512 -binary "$1" | openssl base64 -A; }
install_pack() {
  local dest=$1 name=$2 tar=$3 integrity=$4
  [[ $(sri "$tar") == "$integrity" ]] || die "$dest tarball integrity mismatch"
  printf '{"name":"proof-%s","version":"1.0.0","private":true}\n' "$dest" >"$dest/package.json"
  (cd "$dest" && npm_clean "$dest-install" install --save-exact --package-lock=true "$tar") || die "$dest npm install failed"
  "${clean[@]}" node -e '
    const lock = require(process.argv[1]); const row = lock.packages["node_modules/" + process.argv[2]];
    if (!row?.resolved?.startsWith("file:") || row.integrity !== process.argv[3] || row.link) process.exit(1);
  ' "$work/$dest/package-lock.json" "$name" "$integrity" || die "$dest npm lock integrity mismatch"
}
npm_clean stable-pack pack "openclaw@$STABLE_VERSION" --pack-destination="$work/packs" || die 'pinned stable registry fetch failed'
install_pack stable openclaw "$work/packs/openclaw-$STABLE_VERSION.tgz" "$STABLE_INTEGRITY"
install_pack candidate openclaw "$CANDIDATE_TGZ" "$(sri "$CANDIDATE_TGZ")"
npm_clean driver-pack pack playwright-core@1.65.1 --pack-destination="$work/packs" || die 'pinned browser driver fetch failed'
install_pack driver playwright-core "$work/packs/playwright-core-1.65.1.tgz" 'sha512-hqPpz7blSMPxWVdoeE1yiBSzXsKiVOd2k+kjCvmUywD2GPO2Dd9HfcWnq9NN0GHbNZDFgZ9JfBFr+X5/BLo0qw=='
"${clean[@]}" node "$CONTROL/gateway/proof.mjs" "$work" "$SOURCE" "$CHROME_BIN" "$EVIDENCE_DIR" "$STABLE_VERSION" "$tree" "$(sha256sum <"$CANDIDATE_TGZ" | cut -d' ' -f1)" "$STABLE_INTEGRITY"
