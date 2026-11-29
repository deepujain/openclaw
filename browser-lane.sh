#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
[[ $# == 1 && ( $1 == base || $1 == candidate ) ]] || exit 2
export PACKAGE_MODE="$1"
test "$(uname -s)" = Linux && test "$(id -un)" = node && test "$(id -u)" != 0 || exit 1
test -f /.dockerenv && test ! -e /var/run/docker.sock || exit 1
grep -Eq '^NoNewPrivs:[[:space:]]+1$' /proc/self/status
grep -Eq '^CapBnd:[[:space:]]+0+$' /proc/self/status
test -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}${ACTIONS_RUNTIME_TOKEN:-}${SSH_AUTH_SOCK:-}${NODE_AUTH_TOKEN:-}${NPM_TOKEN:-}"
export CONTROL=/control SCRATCH=/home/node/proof-browser SOURCE=/home/node/source
export PROOF_OFFLINE=0 PROOF_PNPM_STORE="$SCRATCH/pnpm-store" PROOF_NPM_CACHE="$SCRATCH/npm-cache"
export CI=true GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
export CHROME_BIN=/usr/bin/chromium EVIDENCE_DIR=/output
export CANDIDATE_TGZ="$SCRATCH/package.tgz"
source "$CONTROL/sdk/common.sh"
[[ -x $CHROME_BIN && -d $EVIDENCE_DIR && -w $EVIDENCE_DIR && ! -L $EVIDENCE_DIR ]] || fail 'missing Chromium or evidence mount'
(shopt -s dotglob nullglob; files=("$EVIDENCE_DIR"/*); ((${#files[@]} == 0))) || fail 'evidence mount must start empty'
mkdir -- "$SCRATCH" || fail 'fresh browser scratch required; do not replay the lane'
init browser
git_source=("${clean[@]}" git -C "$SOURCE")
witness=$("${git_source[@]}" rev-parse --verify 'refs/proof/witness^{commit}')
[[ $("${git_source[@]}" show -s --format='%T %P' "$witness") == "$candidate_tree $published_parent" ]] || fail 'witness/tree parent mismatch'
[[ $("${git_source[@]}" rev-parse refs/remotes/origin/main) == "$published_parent" && $("${git_source[@]}" rev-parse "$published_parent^{tree}") == "$base_tree" ]] || fail 'main ref or tree mismatch'
if [[ $PACKAGE_MODE == base ]]; then
  export PACKAGE_HEAD="$published_parent" PACKAGE_TREE="$base_tree"
  "${git_source[@]}" switch --detach "$published_parent"
else
  export PACKAGE_HEAD="$witness" PACKAGE_TREE="$candidate_tree"
fi
verify_revision() {
  verify_tree "$SOURCE" "$PACKAGE_TREE"
  [[ $("${git_source[@]}" rev-parse HEAD) == "$PACKAGE_HEAD" && $("${git_source[@]}" rev-parse 'HEAD^{tree}') == "$PACKAGE_TREE" ]] || fail 'unexpected package source revision'
}
verify_revision
printf 'lane=package-%s revision=%s tree=%s base=%s\n' "$PACKAGE_MODE" "$PACKAGE_HEAD" "$PACKAGE_TREE" "$published_parent"
"${clean[@]}" node "$CONTROL/gateway/watch-check.mjs"
"${clean[@]}" /usr/bin/python3 -I "$CONTROL/gateway/paint.py" --self-test
bash "$CONTROL/sdk/build.sh"
[[ -f $CANDIDATE_TGZ && ! -L $CANDIDATE_TGZ ]] || fail 'missing candidate archive'
export CANDIDATE_SHA256
CANDIDATE_SHA256=$(sha256sum < "$CANDIDATE_TGZ" | cut -d' ' -f1)
verify_inputs() {
  verify_revision
  [[ -f $CANDIDATE_TGZ && ! -L $CANDIDATE_TGZ ]] || fail 'candidate archive replaced'
  printf '%s  %s\n' "$CANDIDATE_SHA256" "$CANDIDATE_TGZ" | sha256sum -c -
}
verify_inputs
result=0
if [[ $PACKAGE_MODE == candidate ]]; then
  bash "$CONTROL/sdk/consumer.sh" || result=$?
fi
verify_inputs
(( result == 0 )) || exit "$result"
bash "$CONTROL/gateway/run.sh" || result=$?
verify_inputs
exit "$result"
