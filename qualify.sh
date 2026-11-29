set -euo pipefail
umask 077
case "$1" in browser|static) lane=$1 ;; *) exit 2 ;; esac
export CONTROL=/control SCRATCH=/home/node/proof SOURCE=/home/node/source BASE=/home/node/parent
export PROOF_OFFLINE=0
export CI=true GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
export CHROME_BIN=/usr/bin/chromium EVIDENCE_DIR=/output
export CANDIDATE_TGZ="$SCRATCH/candidate.tgz" STABLE_VERSION=2026.11.11
export STABLE_INTEGRITY='sha512-WtdcNM9j4J65Uv/+0qoy44ydBLno1M2BN5S93kOZ1YYHGBJG9VsHT2TPmx1K1HnzjBbfMfEzL5RjTlRXN3TqTA=='
test "$(id -u)" != 0
test -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}${ACTIONS_RUNTIME_TOKEN:-}${SSH_AUTH_SOCK:-}"
test ! -e /var/run/docker.sock
mkdir "$SCRATCH"
parent=0bdf9986dc3ed41336fe47b5811892bd89741416
tree=c4c88fa14e0b26b97660c074249cd044c69fdc0b
git init -q --template= "$SOURCE"
cd "$SOURCE"
git -c credential.helper= fetch --no-tags --depth=2 https://github.com/deepujain/openclaw.git "$parent"
test "$(git rev-parse 'FETCH_HEAD^{commit}')" = "$parent"
test "$(git rev-parse 'FETCH_HEAD^{tree}')" = 4278142d85f1b45820acd1f7072b10d1cb7e992a
git checkout -q --detach "$parent"
cp -a -- "$SOURCE" "$BASE"
test "$(git -C "$BASE" rev-parse HEAD)" = "$parent"
printf '%s  %s\n' 4fdca3f05df1e209cb73b85e1f60c632527e3c4fd0b1e96f1ccf29845e5c2f14 "$CONTROL/candidate.patch" | sha256sum -c -
git apply --index "$CONTROL/candidate.patch"
test "$(git write-tree)" = "$tree"
git diff --cached --check >"$SCRATCH/preflight-whitespace.log" 2>&1 || { echo 'staged whitespace preflight failed'; exit 1; }
export GIT_AUTHOR_DATE='2026-11-29T04:00:00Z' GIT_COMMITTER_DATE='2026-11-29T04:00:00Z'
proof=$(git -c user.name='Deepak Jain' -c user.email=deepujain@gmail.com commit-tree "$tree" -p "$parent" -m 'test(media): qualify the preserved attachment repair' -m 'Signed-off-by: Deepak Jain <deepujain@gmail.com>')
git checkout -q --detach "$proof"
test "$(git show -s --format='%T %P' HEAD)" = "$tree $parent"
test -z "$(git status --porcelain)"
unset GIT_AUTHOR_DATE GIT_COMMITTER_DATE
printf 'lane=%s candidate_tree=%s candidate_checkout=%s published_parent=%s stable=%s\n' "$lane" "$tree" "$proof" "$parent" "$STABLE_VERSION"
if [[ $lane == static ]]; then exec bash "$CONTROL/static.sh"; fi
node "$CONTROL/gateway/watch-check.mjs"
/usr/bin/python3 -I "$CONTROL/gateway/paint.py" --self-test
bash "$CONTROL/sdk/build.sh"
test -f "$CANDIDATE_TGZ" && test ! -L "$CANDIDATE_TGZ"
checksum=$(sha256sum "$CANDIDATE_TGZ")
printf 'Built candidate: %s\n' "$checksum"
verify_inputs() {
  printf '%s\n' "$checksum" | sha256sum -c -
  test "$(git -C "$SOURCE" rev-parse 'HEAD^{tree}')" = "$tree" && git -C "$SOURCE" diff --quiet HEAD -- &&
    test "$(git -C "$BASE" rev-parse HEAD)" = "$parent" && git -C "$BASE" diff --quiet HEAD --
}
verify_inputs
result=0
bash "$CONTROL/gateway/run.sh" || result=1
verify_inputs
exit "$result"
