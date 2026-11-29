#!/usr/bin/env bash
set -euo pipefail
umask 077
stage=${1:?stage required}
case $stage in prepare|install|exports) ;; *) exit 2 ;; esac
test "$(id -u)" != 0 && test -f /.dockerenv && test ! -e /var/run/docker.sock
grep -Eq '^NoNewPrivs:[[:space:]]+1$' /proc/self/status
grep -Eq '^CapBnd:[[:space:]]+0+$' /proc/self/status
test -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}${ACTIONS_RUNTIME_TOKEN:-}${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}${SSH_AUTH_SOCK:-}${NPM_TOKEN:-}${NODE_AUTH_TOKEN:-}"
export CONTROL=/control SOURCE=/home/node/source SCRATCH=/home/node/source/.ws-tmp PROOF_OFFLINE=0
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 PATH="/opt/ratchet-tools/usr/bin:$PATH"
if [[ $stage == prepare ]]; then git init -q --template= "$SOURCE"; mkdir -p "$SCRATCH"; fi
cd "$SOURCE"
source "$CONTROL/sdk/common.sh"
init "$stage"
if [[ $stage == prepare ]]; then
  test -s /seed/shallow && test -d /seed/objects/pack
  test ! -e /seed/objects/info/alternates && test ! -e /seed/objects/info/http-alternates
  printf '%s\n' /seed/objects > .git/objects/info/alternates
  install -m 0600 /seed/shallow .git/shallow
  git checkout -q --detach "$published_parent"
  git update-ref refs/remotes/origin/main "$published_parent"
fi
verify_base() {
  test "$(git rev-parse HEAD)" = "$published_parent"
  test "$(git rev-parse 'HEAD^{tree}')" = "$base_tree"
  test "$(git for-each-ref --format='%(refname) %(objectname)')" = "refs/remotes/origin/main $published_parent"
  verify_tree "$SOURCE" "$base_tree"
}
verify_base
printf 'base comparison stage=%s commit=%s tree=%s\n' "$stage" "$published_parent" "$base_tree"
case $stage in
  prepare) command -v rg ;;
  install) private_step install deps "$SOURCE" ;;
  exports)
    rc=0; parse=0
    "${clean[@]}" timeout --kill-after=30s 25m pnpm deadcode:exports >"$run/exports.log" 2>&1 || rc=$?
    printf 'pnpm deadcode:exports base=%s exit=%d\n' "$published_parent" "$rc"
    /usr/bin/python3 -I "$CONTROL/export-receipts.py" "$published_parent" "$rc" "$run/exports.log" || parse=$?
    printf 'Export receipt parser exit=%d\n' "$parse"
    verify_base
    if (( rc )); then exit "$rc"; fi
    exit "$parse" ;;
esac
verify_base
