#!/bin/bash
set -euo pipefail
umask 077
test "$RUNNER_ENVIRONMENT" = github-hosted
test "$RUNNER_OS" = macOS
test "$GITHUB_REPOSITORY" = deepujain/openclaw
test "$GITHUB_ACTOR" = deepujain
unset SSH_AUTH_SOCK
test -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}${SSH_AUTH_SOCK:-}${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}"
export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
root=$(cd "$RUNNER_TEMP" && pwd -P)/gateway-proof
mkdir "$root"
live=4f44c9605641cec82d4043edc71c5688197f699f
old=ba0a7a5fac3e2f1b642d05502273b98dc75adf4f
pr=a5ff32096a970b5b8c1ecd4590d2a09ee380b9a9
frozen=21f533227f48ff0037edb1d31f12c09f6d09a48c
projected=dca6c89859b467500a41b55b13d54dccd325dd40
input=d979384d64bccdb03bc2371a51819b6960931228
test "$(git -C "$GITHUB_WORKSPACE" rev-parse 'HEAD^')" = "$input"
git -C "$GITHUB_WORKSPACE" show "$input:candidate.pack" > "$root/input.pack"
check_digest() { local want=$1 file=$2; test "$(shasum -a 256 "$file" | awk '{print $1}')" = "$want"; }
check_digest 5ebf3cbe9743bf91980ce96eb2651e896b603011622cc7660bb698d70425629a "$root/input.pack"
check_digest 1909899d2245e31cf6b342443ad80cad86fc7f5277f31182746fe929945e7737 "$GITHUB_WORKSPACE/final-message.txt"
mkdir "$root/source"
cd "$root/source"
git init -q --template=
git remote add origin https://github.com/openclaw/openclaw.git
git -c credential.helper= fetch -q --no-tags --depth=1 origin "$live" "$old" "$pr"
git update-ref refs/remotes/origin/main "$live"
export GIT_NO_LAZY_FETCH=1
test "$(git rev-parse "$live^{tree}")" = e11a7658d21f14e68b53a6d7127f772cbd90bfbe
git index-pack --stdin --strict < "$root/input.pack"
git diff --no-ext-diff --no-textconv --binary --full-index "$old" "$frozen" > "$root/candidate.diff"
check_digest ee66b95d5adc650edf27a23c474c26f99030d34795d7701e1adfce62b6df6c34 "$root/candidate.diff"
GIT_INDEX_FILE="$root/project.index" git read-tree "$live"
GIT_INDEX_FILE="$root/project.index" git apply --cached "$root/candidate.diff"
test "$(GIT_INDEX_FILE="$root/project.index" git write-tree)" = "$projected"
git diff --no-ext-diff --no-textconv --binary --full-index "$live" "$projected" > "$root/verified.diff"
cmp "$root/candidate.diff" "$root/verified.diff"
git diff --check "$live" "$projected"
git rev-list --objects --no-object-names "$projected" "$live^{tree}" | git cat-file --batch-check='%(objecttype)' | LC_ALL=C sort | uniq -c > "$root/census"
cat "$root/census"
! grep -q missing "$root/census" || exit 1
git config user.name 'Deepak Jain'
git config user.email deepujain@gmail.com
proof=$(GIT_AUTHOR_DATE='2026-11-29T04:00:00Z' GIT_COMMITTER_DATE='2026-11-29T04:00:00Z' git commit-tree "$projected" -p "$live" -F "$GITHUB_WORKSPACE/final-message.txt")
test "$(git show -s --format='%T %P' "$proof")" = "$projected $live"
git checkout -q --detach "$proof"
git worktree add -q --detach "$root/base" "$live"
printf 'Verified base=%s candidate_tree=%s synthetic_test_commit=%s prior_pr=%s\n' "$live" "$projected" "$proof" "$pr"
printf 'CANDIDATE=%s\nBASE=%s\nPR_HEAD=%s\nFINAL_MESSAGE=%s\nSTABLE_TAG=v2026.11.11\n' "$root/source" "$root/base" "$pr" "$GITHUB_WORKSPACE/final-message.txt" >> "$GITHUB_ENV"
