#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
[[ $# == 0 ]] || exit 2
test "$(uname -s)" = Linux && test "$(id -un)" = node && test "$(id -u)" != 0 || exit 1
test -f /.dockerenv && test ! -e /var/run/docker.sock || exit 1
grep -Eq '^NoNewPrivs:[[:space:]]+1$' /proc/self/status
grep -Eq '^CapBnd:[[:space:]]+0+$' /proc/self/status
test -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}${ACTIONS_RUNTIME_TOKEN:-}${SSH_AUTH_SOCK:-}${NODE_AUTH_TOKEN:-}${NPM_TOKEN:-}"
export CONTROL=/control SCRATCH=/home/node/proof-browser SOURCE=/home/node/source
export PROOF_OFFLINE=0 PROOF_PNPM_STORE="$SCRATCH/pnpm-store" PROOF_NPM_CACHE="$SCRATCH/npm-cache"
export CI=true GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
export CHROME_BIN=/usr/bin/chromium EVIDENCE_DIR=/output
export CANDIDATE_TGZ="$SCRATCH/candidate.tgz" STABLE_VERSION=2026.11.12
export STABLE_INTEGRITY='sha512-YI/DYLQ3t59tMQoWcePggR0X56QUu7odOQf1wj4uNUURjPqdMuUktnxr+E/JKD3zM9NVlgOZwXNubyzGqv+3Hg=='
source "$CONTROL/sdk/common.sh"
[[ -x $CHROME_BIN && -d $EVIDENCE_DIR && -w $EVIDENCE_DIR && ! -L $EVIDENCE_DIR ]] || fail 'missing Chromium or evidence mount'
(shopt -s dotglob nullglob; files=("$EVIDENCE_DIR"/*); ((${#files[@]} == 0))) || fail 'evidence mount must start empty'
mkdir -- "$SCRATCH" || fail 'fresh browser scratch required; do not replay the lane'
init browser
git_source=("${clean[@]}" git -C "$SOURCE")
witness=$("${git_source[@]}" rev-parse --verify 'refs/proof/witness^{commit}')
verify_witness() {
  verify_tree "$SOURCE" "$candidate_tree"
  [[ $("${git_source[@]}" rev-parse HEAD) == "$witness" && $("${git_source[@]}" show -s --format='%T %P' HEAD) == "$candidate_tree $published_parent" ]] || fail 'not the prepared witness and sole parent'
}
verify_witness
printf '%s  %s\n' 550bd99ceffb38431a41c76e129535523a6ad28a70729a7f2a09914428a8bae5 "$CONTROL/candidate.patch" | sha256sum -c -
printf 'lane=package candidate_tree=%s candidate_checkout=%s published_parent=%s stable=%s\n' "$candidate_tree" "$witness" "$published_parent" "$STABLE_VERSION"
"${clean[@]}" node "$CONTROL/gateway/watch-check.mjs"
"${clean[@]}" /usr/bin/python3 -I "$CONTROL/gateway/paint.py" --self-test
bash "$CONTROL/sdk/build.sh"
[[ -f $CANDIDATE_TGZ && ! -L $CANDIDATE_TGZ ]] || fail 'missing candidate archive'
export CANDIDATE_SHA256
CANDIDATE_SHA256=$(sha256sum < "$CANDIDATE_TGZ" | cut -d' ' -f1)
verify_inputs() {
  verify_witness
  [[ -f $CANDIDATE_TGZ && ! -L $CANDIDATE_TGZ ]] || fail 'candidate archive replaced'
  printf '%s  %s\n' "$CANDIDATE_SHA256" "$CANDIDATE_TGZ" | sha256sum -c -
}
verify_inputs
result=0
bash "$CONTROL/sdk/consumer.sh" || result=$?
verify_inputs
(( result == 0 )) || exit "$result"
bash "$CONTROL/gateway/run.sh" || result=$?
verify_inputs
exit "$result"
