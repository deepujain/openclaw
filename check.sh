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
if [[ $stage == prepare || $stage == prepare-base ]]; then git init -q --template= "$SOURCE"; mkdir -p "$SCRATCH"; fi
cd "$SOURCE"
source "$CONTROL/sdk/common.sh"
init "$stage"
if [[ $stage == prepare || $stage == prepare-base ]]; then
  # The hosted control fetched a shallow public object database before starting
  # the container. The isolated checkout writes only new candidate objects.
  test -s /seed/shallow
  test -d /seed/objects/pack
  test ! -e /seed/objects/info/alternates
  test ! -e /seed/objects/info/http-alternates
  printf '%s\n' /seed/objects > "$SOURCE/.git/objects/info/alternates"
  install -m 0600 /seed/shallow "$SOURCE/.git/shallow"
  git cat-file -e "$published_parent^{commit}"
  git checkout -q --detach "$published_parent"
  test "$(git rev-parse 'HEAD^{tree}')" = "$base_tree"
  git update-ref refs/remotes/origin/main "$published_parent"
  printf '%s  %s\n' 550bd99ceffb38431a41c76e129535523a6ad28a70729a7f2a09914428a8bae5 "$CONTROL/candidate.patch" | sha256sum -c -
  if [[ $stage == prepare-base ]]; then verify_tree "$SOURCE" "$base_tree"; exit 0; fi
  git apply --index "$CONTROL/candidate.patch"
  git diff --cached --check
  verify_tree "$SOURCE" "$candidate_tree"
  witness=$(GIT_AUTHOR_DATE='2026-11-29T09:55:25Z' GIT_COMMITTER_DATE='2026-11-29T09:55:25Z' git -c user.name='Deepak Jain' -c user.email=deepujain@gmail.com commit-tree "$candidate_tree" -p "$published_parent" -m 'test(media): exercise the integrated attachment tree' -m 'Signed-off-by: Deepak Jain <deepujain@gmail.com>')
  git checkout -q --detach "$witness"
  git update-ref refs/proof/witness "$witness"
fi
file=src/media/web-media.test.ts
case_replay() {
  local side=$1 rc=0 report=0
  local target="$SOURCE/.vitest/json/output.json"
  if [[ -e $target || -L $target ]]; then fail "unexpected pre-existing Vitest report"; fi
  touch "$run/cases-started"
  "${clean[@]}" node scripts/run-vitest.mjs run src/media/web-media.test.ts --maxWorkers=1 -t 'inbound hardlinks via the public' --reporter=json >"$run/stdout" 2>"$run/stderr" || rc=$?
  printf 'Vitest child revision=%s checkout=%s exit=%d\n' "$side" "$(git rev-parse HEAD)" "$rc"
  /usr/bin/python3 -I "$CONTROL/assertion-receipts.py" "$side" "$file" "$run/stdout" "$run/stderr" || report=$?
  printf 'Assertion receipt parser revision=%s exit=%d\n' "$side" "$report"
  test "$report" = 0 && { [[ $side == base && $rc == 1 ]] || [[ $side == candidate && $rc == 0 ]]; }
}
if [[ $stage == install-base || $stage == base ]]; then
  test "$(git rev-parse HEAD)" = "$published_parent"
  test "$(git rev-parse refs/remotes/origin/main)" = "$published_parent"
  verify_tree "$SOURCE" "$base_tree"
  if [[ $stage == install-base ]]; then
    private_step install deps "$SOURCE"
  else
    git apply --include="$file" "$CONTROL/candidate.patch"
    test "$(git hash-object "$file")" = c2d1fcdde1aef86ae45c10358792335e19d64774
    test "$(git diff --name-only)" = "$file"
    rc=0; case_replay base || rc=$?
    git restore --worktree -- "$file"
  fi
  verify_tree "$SOURCE" "$base_tree"
  exit "${rc:-0}"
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
candidate) case_replay candidate || status=1 ;;
focused)
  tests=(src/media/web-media.test.ts src/media/store.test.ts src/auto-reply/reply-payload.test.ts src/auto-reply/reply/reply-media-paths.test.ts src/gateway/chat-display-projection.test.ts src/tui/tui-formatters.test.ts src/tui/tui-images.test.ts)
  for spec in "${tests[@]}"; do
    report="$run/${spec##*/}.json"
    if ! check "${spec##*/}" node scripts/run-vitest.mjs run "$spec" --maxWorkers=1 --reporter=json --outputFile="$report" || ! node "$CONTROL/sdk/check-suite.mjs" "$report" "$SOURCE/$spec"; then status=1; fi
  done
  ui=(src/lib/chat/message-normalizer.test.ts src/pages/chat/components/chat-message-attachments.test.tsx)
  if ! check ui pnpm --dir "$SOURCE/ui" test --project unit --maxWorkers=1 --reporter=json --outputFile="$run/ui.json" "${ui[@]}" || ! node "$CONTROL/sdk/check-suite.mjs" "$run/ui.json" "$SOURCE/ui/${ui[0]}" "$SOURCE/ui/${ui[1]}"; then status=1; fi ;;
changed)
  # The aggregate may run for hours. Print selected component events as they happen
  # and preserve the final per-component status even when the wrapper exits nonzero.
  "${clean[@]}" node --import ./scripts/tsx.mjs "$CONTROL/plan.mjs" "$published_parent" "$witness" "$run/plan.json" >"$run/plan.log" 2>&1 || { fail "cannot read the repository check plan"; }
  set +e
  "${clean[@]}" timeout --kill-after=60s 200m pnpm check:changed --base "$published_parent" --head "$witness" --timed 2>&1 |
    tee "$run/changed.log" | /usr/bin/python3 -I -u "$CONTROL/component-receipts.py" "$run/plan.json"
  pipeline=("${PIPESTATUS[@]}")
  set -e
  printf 'check:changed revision=%s status=%s\n' "$witness" "${pipeline[0]}"
  for rc in "${pipeline[@]}"; do [[ $rc == 0 ]] || status=1; done
  if (( status )); then /usr/bin/python3 -I "$CONTROL/first-error.py" "$run/changed.log"; fi ;;
doctor|exports|ratchet)
  args=(); case $stage in
    doctor) guard=check:doctor-deprecation-registry ;;
    exports) guard=deadcode:exports ;;
    ratchet) guard=check:database-worker-ratchet; args=(--base "$published_parent") ;;
  esac
  check "candidate-$stage" pnpm "$guard" "${args[@]}" || status=1 ;;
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
