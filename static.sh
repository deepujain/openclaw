set -euo pipefail
source "$CONTROL/sdk/common.sh"
init static
cd "$SOURCE"
proof=$(git rev-parse HEAD)
main=fba18beb8885edf752340cff1aca20a9dde1bbc1
day=$(date -u +%F)
test "$(git show -s --format='%T %P' HEAD)" = "$candidate_tree $published_parent"
printf 'UTC=%s candidate=%s parent=%s main=%s\n' "$day" "$proof" "$published_parent" "$main"
private_step candidate-install deps "$SOURCE"
verify_tree "$SOURCE" "$candidate_tree"
check() {
  local label=$1 status=0; shift
  test "$(date -u +%F)" = "$day" || fail 'UTC date changed between comparisons'
  "${clean[@]}" "$@" >"$run/$label.log" 2>&1 || status=$?
  printf 'receipt %s exit=%d head=%s index=%s\n' "$label" "$status" "$(git rev-parse HEAD)" "$(git write-tree)"
  if ((status)); then
    /usr/bin/python3 -I "$CONTROL/first-error.py" "$run/$label.log" || fail 'sanitizer error'
  fi
  return "$status"
}
sqlite=(pnpm check:database-worker-ratchet --base "$published_parent")
doctor=(pnpm check:doctor-deprecation-registry)
dead=(node --import tsx scripts/check-deadcode-exports.mts)
if ! command -v rg >/dev/null; then
  printf 'Prerequisite check: ripgrep absent from original image PATH\n'
  check sqlite-original-image "${sqlite[@]}" || :
  test -x /opt/ratchet-tools/usr/bin/rg
  clean+=("PATH=/opt/ratchet-tools/usr/bin:$PATH")
  "${clean[@]}" rg --version | head -n 1
fi
candidate_failed=0
parent_failed=0
needs_main=()
for lane in sqlite doctor dead; do
  case $lane in sqlite) command=("${sqlite[@]}");; doctor) command=("${doctor[@]}");; dead) command=("${dead[@]}");; esac
  if ! check "candidate-$lane" "${command[@]}"; then candidate_failed=1; needs_main+=("$lane"); fi
done
verify_tree "$SOURCE" "$candidate_tree"
git checkout -q --detach "$published_parent"
verify_tree "$SOURCE" "$(git rev-parse "$published_parent^{tree}")"
test -z "$(git diff --name-only "$proof" HEAD -- pnpm-lock.yaml package.json pnpm-workspace.yaml)"
for lane in sqlite doctor dead; do
  case $lane in sqlite) command=("${sqlite[@]}");; doctor) command=("${doctor[@]}");; dead) command=("${dead[@]}");; esac
  if ! check "parent-$lane" "${command[@]}"; then parent_failed=1; [[ " ${needs_main[*]} " == *" $lane "* ]] || needs_main+=("$lane"); fi
done
verify_tree "$SOURCE" "$(git rev-parse "$published_parent^{tree}")"
if [[ " ${needs_main[*]} " == *' sqlite '* ]]; then
  check parent-sqlite-versus-predecessor pnpm check:database-worker-ratchet --base "$(git rev-parse HEAD^)" || :
fi
if ((${#needs_main[@]})); then
  cd "$BASE"
  git -c credential.helper= fetch --no-tags --depth=2 https://github.com/openclaw/openclaw.git "$main"
  test "$(git rev-parse FETCH_HEAD)" = "$main"
  git checkout -q --detach "$main"
  private_step main-install deps "$BASE"
  for lane in "${needs_main[@]}"; do
    case $lane in sqlite) command=("${sqlite[@]}");; doctor) command=("${doctor[@]}");; dead) command=("${dead[@]}");; esac
    check "main-$lane" "${command[@]}" || :
    if [[ $lane == sqlite ]]; then check main-sqlite-versus-predecessor pnpm check:database-worker-ratchet --base "$(git rev-parse HEAD^)" || :; fi
  done
  verify_tree "$BASE" "$(git rev-parse "$main^{tree}")"
  cd "$SOURCE"
fi
git checkout -q --detach "$proof"
verify_tree "$SOURCE" "$candidate_tree"
qualified=1
if ((candidate_failed)); then
  qualified=0
  printf 'check:changed not repeated: an individually required candidate guard failed\n'
else
  check candidate-changed pnpm check:changed --base "$published_parent" --head "$proof" --timed || qualified=0
  for gate in 'format changed files' 'lint core changed files' 'typecheck core' 'typecheck core tests' 'SQLite worker ratchet' 'doctor deprecation registry' 'dead export scan'; do
    if ! grep -Eq "^[[:space:]]*[0-9.]+(ms|s)[[:space:]]+ok[[:space:]]+${gate}$" "$run/candidate-changed.log"; then printf 'missing successful aggregate lane: %s\n' "$gate"; qualified=0; fi
  done
fi
verify_tree "$SOURCE" "$candidate_tree"
git reset --soft "$published_parent"
test "$(git rev-parse HEAD)" = "$published_parent"
verify_tree "$SOURCE" "$candidate_tree"
if git diff --cached --quiet; then fail 'empty staged candidate'; fi
check staged-whitespace git diff --cached --check || qualified=0
check staged-hook bash git-hooks/pre-commit || qualified=0
if ! (verify_tree "$SOURCE" "$candidate_tree" && test "$(git rev-parse HEAD)" = "$published_parent"); then fail 'hook changed staged tree or worktree'; fi
check staged-whitespace-after git diff --cached --check || qualified=0
test "$(date -u +%F)" = "$day" || fail 'comparisons crossed UTC midnight'
printf 'final candidate_tree=%s candidate_individual_failed=%d parent_individual_failed=%d qualified=%d\n' "$candidate_tree" "$candidate_failed" "$parent_failed" "$qualified"
test "$qualified" = 1
