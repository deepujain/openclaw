set -euo pipefail
umask 077
stage=${1:?qualification step required}
test "$(id -u)" != 0
test -f /.dockerenv
test ! -e /var/run/docker.sock
grep -Eq '^NoNewPrivs:[[:space:]]+1$' /proc/self/status
grep -Eq '^CapBnd:[[:space:]]+0+$' /proc/self/status
test -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}${ACTIONS_RUNTIME_TOKEN:-}${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}${SSH_AUTH_SOCK:-}"
export CONTROL=/control SOURCE=/home/node/source SCRATCH=/home/node/source/.ws-tmp PROOF_OFFLINE=0
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 PATH="/opt/ratchet-tools/usr/bin:$PATH"
if [[ $stage == prepare ]]; then git init -q --template= "$SOURCE"; mkdir -p "$SCRATCH"; fi
cd "$SOURCE"
source "$CONTROL/sdk/common.sh"
init "$stage"
if [[ $stage == prepare ]]; then
  git -c credential.helper= fetch -q --no-tags --depth=2 https://github.com/openclaw/openclaw.git "$published_parent"
  test "$(git rev-parse FETCH_HEAD)" = "$published_parent"
  git checkout -q --detach "$published_parent"
  test "$(git rev-parse 'HEAD^{tree}')" = e6f9d5b3eab1c189e8855ae10aeb38f6f48d4824
  git update-ref refs/remotes/origin/main "$published_parent"
  printf '%s  %s\n' 550bd99ceffb38431a41c76e129535523a6ad28a70729a7f2a09914428a8bae5 "$CONTROL/candidate.patch" | sha256sum -c -
  git apply --index "$CONTROL/candidate.patch"
  git diff --cached --check
  verify_tree "$SOURCE" "$candidate_tree"
  witness=$(GIT_AUTHOR_DATE='2026-11-29T09:55:25Z' GIT_COMMITTER_DATE='2026-11-29T09:55:25Z' git -c user.name='Deepak Jain' -c user.email=deepujain@gmail.com commit-tree "$candidate_tree" -p "$published_parent" -m 'test(media): exercise the integrated attachment tree' -m 'Signed-off-by: Deepak Jain <deepujain@gmail.com>')
  git checkout -q --detach "$witness"
  git update-ref refs/proof/witness "$witness"
fi
witness=$(git rev-parse 'refs/proof/witness^{commit}')
test "$(git show -s --format='%T %P' "$witness")" = "$candidate_tree $published_parent"
test "$(git rev-parse HEAD)" = "$witness"
verify_tree "$SOURCE" "$candidate_tree"
printf 'stage=%s product_tree=%s parent=%s witness=%s\n' "$stage" "$candidate_tree" "$published_parent" "$witness"
check() {
  local label=$1 rc=0; shift
  printf 'Starting %s\n' "$label"
  "${clean[@]}" "$@" >"$run/$label.log" 2>&1 || rc=$?
  printf '%s exit=%s checkout=%s\n' "$label" "$rc" "$(git rev-parse HEAD)"
  if ((rc)); then /usr/bin/python3 -I "$CONTROL/first-error.py" "$run/$label.log"; fi
  return "$rc"
}
status=0
case $stage in
prepare) command -v rg ;;
install) private_step install deps "$SOURCE" ;;
base)
  file=src/media/web-media.test.ts
  git checkout -q --detach "$published_parent"
  trap 'git restore --worktree -- "$file" && git checkout -q --detach "$witness"' EXIT
  git show "$witness:$file" > "$file"
  red=0
  check base-regression node scripts/run-vitest.mjs run "$file" --maxWorkers=1 -t 'inbound hardlinks via the public' --reporter=json --outputFile="$run/base.json" || red=$?
  test "$red" = 1
  node "$CONTROL/verify-regression.cjs" "$run/base.json" failed
  git restore --worktree -- "$file"
  verify_tree "$SOURCE" e6f9d5b3eab1c189e8855ae10aeb38f6f48d4824
  git checkout -q --detach "$witness"; trap - EXIT ;;
focused)
  tests=(src/media/web-media.test.ts src/media/store.test.ts src/auto-reply/reply-payload.test.ts src/auto-reply/reply/reply-media-paths.test.ts src/gateway/chat-display-projection.test.ts src/tui/tui-formatters.test.ts src/tui/tui-images.test.ts)
  for spec in "${tests[@]}"; do
    report="$run/${spec##*/}.json"
    if ! check "${spec##*/}" node scripts/run-vitest.mjs run "$spec" --maxWorkers=1 --reporter=json --outputFile="$report" || ! node "$CONTROL/sdk/check-suite.mjs" "$report" "$SOURCE/$spec"; then status=1; fi
  done
  node "$CONTROL/verify-regression.cjs" "$run/web-media.test.ts.json" passed || status=1
  ui=(src/lib/chat/message-normalizer.test.ts src/pages/chat/components/chat-message-attachments.test.tsx)
  if ! check ui pnpm --dir "$SOURCE/ui" test --project unit --maxWorkers=1 --reporter=json --outputFile="$run/ui.json" "${ui[@]}" || ! node "$CONTROL/sdk/check-suite.mjs" "$run/ui.json" "$SOURCE/ui/${ui[0]}" "$SOURCE/ui/${ui[1]}"; then status=1; fi ;;
doctor|exports|ratchet|changed)
  args=(); case $stage in
    doctor) guard=check:doctor-deprecation-registry ;;
    exports) guard=deadcode:exports ;;
    ratchet) guard=check:database-worker-ratchet; args=(--base "$published_parent") ;;
    changed) guard=check:changed; args=(--base "$published_parent" --head "$witness" --timed) ;;
  esac
  if check "candidate-$stage" pnpm "$guard" "${args[@]}"; then
    if [[ $stage == changed ]]; then
      for gate in 'format changed files' 'lint core changed files' 'typecheck core' 'typecheck core tests' 'typecheck UI'; do
        if ! sed -n '/^\[check:changed\] summary$/,$p' "$run/candidate-$stage.log" | grep -E "^[[:space:]]*[0-9.]+(ms|s)[[:space:]]+ok[[:space:]]+$gate$"; then printf 'No receipt for %s\n' "$gate"; status=1; fi
      done
    fi
  else
    status=1
    git checkout -q --detach "$published_parent"; trap 'git checkout -q --detach "$witness"' EXIT
    check "base-$stage" pnpm "$guard" "${args[@]}" || :
    git checkout -q --detach "$witness"; trap - EXIT
  fi ;;
hook)
  git reset -q --soft "$published_parent"
  verify_tree "$SOURCE" "$candidate_tree"
  test "$(git rev-parse HEAD)" = "$published_parent"
  if git diff --quiet --cached; then fail 'no staged repair for the hook'; fi
  check staged-hook bash git-hooks/pre-commit || status=1
  verify_tree "$SOURCE" "$candidate_tree"; git diff --cached --check
  git reset -q --soft "$witness" ;;
*) exit 2 ;;
esac
test "$(git rev-parse HEAD)" = "$witness"
verify_tree "$SOURCE" "$candidate_tree"
exit "$status"
