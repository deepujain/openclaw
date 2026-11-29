set -euo pipefail
umask 077
test "$1" = static
test "$(id -u)" != 0 && test -f /.dockerenv && test ! -e /var/run/docker.sock
test -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}${ACTIONS_RUNTIME_TOKEN:-}${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}${SSH_AUTH_SOCK:-}"
export CONTROL=/control SOURCE=/home/node/source SCRATCH=/home/node/source/.ws-tmp PROOF_OFFLINE=0
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 PATH="/opt/ratchet-tools/usr/bin:$PATH"
command -v rg
git init -q --template= "$SOURCE"
cd "$SOURCE"
mkdir -p "$SCRATCH"
source "$CONTROL/sdk/common.sh"
init static
git -c credential.helper= fetch -q --no-tags --depth=2 https://github.com/openclaw/openclaw.git "$published_parent"
test "$(git rev-parse FETCH_HEAD)" = "$published_parent"
git checkout -q --detach "$published_parent"
test "$(git rev-parse 'HEAD^{tree}')" = e6f9d5b3eab1c189e8855ae10aeb38f6f48d4824
git update-ref refs/remotes/origin/main "$published_parent"
printf '%s  %s\n' 550bd99ceffb38431a41c76e129535523a6ad28a70729a7f2a09914428a8bae5 "$CONTROL/candidate.patch" | sha256sum -c -
git apply --index "$CONTROL/candidate.patch"
verify_tree "$SOURCE" "$candidate_tree"
git diff --cached --check
witness=$(git -c user.name='Deepak Jain' -c user.email=deepujain@gmail.com commit-tree "$candidate_tree" -p "$published_parent" -m 'test(media): exercise the integrated attachment tree' -m 'Signed-off-by: Deepak Jain <deepujain@gmail.com>')
git checkout -q --detach "$witness"
test "$(git show -s --format='%T %P' HEAD)" = "$candidate_tree $published_parent"
printf 'Unpublished test snapshot %s, tree %s, main %s\n' "$witness" "$candidate_tree" "$published_parent"
private_step install deps "$SOURCE"
verify_tree "$SOURCE" "$candidate_tree"
status=0
check() {
  local label=$1 rc=0; shift
  "${clean[@]}" "$@" >"$run/$label.log" 2>&1 || rc=$?
  printf '%s exit=%s checkout=%s\n' "$label" "$rc" "$(git rev-parse HEAD)"
  if ((rc)); then /usr/bin/python3 -I "$CONTROL/first-error.py" "$run/$label.log"; fi
  return "$rc"
}
file=src/media/web-media.test.ts
git checkout -q --detach "$published_parent"
git show "$witness:$file" > "$file"
red=0
check base-regression node scripts/run-vitest.mjs run "$file" --maxWorkers=1 -t 'inbound hardlinks via the public' --reporter=json --outputFile="$run/base.json" || red=$?
if [[ $red != 1 ]] || ! node "$CONTROL/verify-regression.cjs" "$run/base.json" failed; then status=1; fi
git restore --worktree -- "$file"
verify_tree "$SOURCE" e6f9d5b3eab1c189e8855ae10aeb38f6f48d4824
git checkout -q --detach "$witness"
tests=(src/media/web-media.test.ts src/media/store.test.ts src/auto-reply/reply-payload.test.ts src/auto-reply/reply/reply-media-paths.test.ts src/gateway/chat-display-projection.test.ts src/tui/tui-formatters.test.ts src/tui/tui-images.test.ts)
for spec in "${tests[@]}"; do
  report="$run/${spec##*/}.json"
  if ! check "${spec##*/}" node scripts/run-vitest.mjs run "$spec" --maxWorkers=1 --reporter=json --outputFile="$report" || ! node "$CONTROL/sdk/check-suite.mjs" "$report" "$SOURCE/$spec"; then status=1; fi
done
node "$CONTROL/verify-regression.cjs" "$run/web-media.test.ts.json" passed || status=1
ui=(src/lib/chat/message-normalizer.test.ts src/pages/chat/components/chat-message-attachments.test.tsx)
if ! check ui pnpm --dir "$SOURCE/ui" test --project unit --maxWorkers=1 --reporter=json --outputFile="$run/ui.json" "${ui[@]}" || ! node "$CONTROL/sdk/check-suite.mjs" "$run/ui.json" "$SOURCE/ui/${ui[0]}" "$SOURCE/ui/${ui[1]}"; then status=1; fi
day=$(date -u +%F)
for guard in check:doctor-deprecation-registry deadcode:exports check:database-worker-ratchet check:changed; do
  args=(); case $guard in check:database-worker-ratchet) args=(--base "$published_parent");; check:changed) args=(--base "$published_parent" --head "$witness" --timed);; esac
  if check "candidate-$guard" pnpm "$guard" "${args[@]}"; then
    if [[ $guard == check:changed ]]; then
      sed -n "/^\\[check:changed\\] summary\$/,\$p" "$run/candidate-$guard.log" | grep -E "^[[:space:]]*[0-9.]+(ms|s)[[:space:]]+ok[[:space:]]+[A-Za-z0-9 /:()_.=-]+$" > "$run/changed-receipt" || true
      cat "$run/changed-receipt"
      for gate in "format changed files" "lint core changed files" "typecheck core" "typecheck core tests"; do
        if ! grep -Eq "[[:space:]]ok[[:space:]]+${gate}$" "$run/changed-receipt"; then printf "Missing executed gate: %s\n" "$gate"; status=1; fi
      done
    fi
  else
    status=1
    git checkout -q --detach "$published_parent"
    if [[ $guard == check:changed ]]; then printf 'Control executes main with the same file selection; attribute only identical failing child commands on main sources, not Git-range results.\n'; fi
    check "main-$guard" pnpm "$guard" "${args[@]}" || :
    git checkout -q --detach "$witness"
  fi
  test "$(date -u +%F)" = "$day"
  verify_tree "$SOURCE" "$candidate_tree"
done
git reset -q --soft "$published_parent"
verify_tree "$SOURCE" "$candidate_tree"
test "$(git rev-parse HEAD)" = "$published_parent"
if git diff --quiet --cached; then fail "no staged repair for the hook"; fi
check staged-hook bash git-hooks/pre-commit || status=1
verify_tree "$SOURCE" "$candidate_tree"
git diff --cached --check
exit "$status"
