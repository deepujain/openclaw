set -euo pipefail
source "$CONTROL/sdk/common.sh"
init static
cd "$SOURCE"
proof=$(git rev-parse HEAD)
test "$(git show -s --format="%T %P" HEAD)" = "$candidate_tree $published_parent"
private_step candidate-install deps "$SOURCE"
verify_tree "$SOURCE" "$candidate_tree"
test -z "$(git status --porcelain --untracked-files=all)"
rc=0
"${clean[@]}" pnpm check:changed --base "$published_parent" --head "$proof" --timed >"$run/changed.log" 2>&1 || rc=$?
sed -n "/^\\[check:changed\\] summary\$/,\$p" "$run/changed.log" | grep -E "^[[:space:]]*[0-9.]+(ms|s)[[:space:]]+(ok|failed:[0-9]+)[[:space:]]+[A-Za-z0-9 /:()_.=-]+$" >"$run/receipt" || true
cat "$run/receipt"
if ((rc)); then diagnose changed "$rc"; exit "$rc"; fi
for gate in "format changed files" "lint core changed files" "typecheck core" "typecheck core tests"; do
  grep -Eq "[[:space:]]ok[[:space:]]+${gate}$" "$run/receipt" || fail "missing executed check: $gate"
done
verify_tree "$SOURCE" "$candidate_tree"
test "$(git rev-parse HEAD)" = "$proof"
git reset --soft "$published_parent"
test "$(git rev-parse HEAD)" = "$published_parent"
verify_tree "$SOURCE" "$candidate_tree"
if git diff --cached --quiet; then fail "empty staged candidate"; fi
git diff --cached --check
"${clean[@]}" bash git-hooks/pre-commit
test "$(git rev-parse HEAD)" = "$published_parent"
verify_tree "$SOURCE" "$candidate_tree"
git diff --cached --check
printf "PASS staged whitespace and pre-commit: parent=%s tree=%s\n" "$published_parent" "$candidate_tree"
