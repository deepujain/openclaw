#!/bin/bash
set -euo pipefail
umask 077
test "$RUNNER_ENVIRONMENT/$RUNNER_OS" = github-hosted/macOS
test "$GITHUB_REPOSITORY/$GITHUB_ACTOR" = deepujain/openclaw/deepujain
test -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}"
unset SSH_AUTH_SOCK
export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_NO_REPLACE_OBJECTS=1 LC_ALL=C
root=$(cd "$RUNNER_TEMP" && pwd -P)/gateway-proof
mkdir "$root" "$root/source"
input=d979384d64bccdb03bc2371a51819b6960931228
old=ba0a7a5fac3e2f1b642d05502273b98dc75adf4f
frozen=21f533227f48ff0037edb1d31f12c09f6d09a48c
published=a5ff32096a970b5b8c1ecd4590d2a09ee380b9a9
base=cd7baef2a9a60705f71bcc38c3e16d2f370eba06
tree=dad96b4bcbeb5b2c30f8625bb3db8efb017d27bf
before=2043596efcb48b396518c8e1b1c5f5a86e39b77c
digest() { test "$(shasum -a 256 < "$2" | cut -d' ' -f1)" = "$1"; }
test "$(git rev-parse HEAD^)" = "$input"
test "$(git rev-parse "$input^{tree}")" = b0dc5489e2a7724a600376aee127501e21507ec8
git show "$input:candidate.pack" > "$root/input.pack"
digest 5ebf3cbe9743bf91980ce96eb2651e896b603011622cc7660bb698d70425629a "$root/input.pack"
digest 3c279bc276b8e58d74c3d0b621f15be43caa73f9b1e0db331ba99c916799a044 "$GITHUB_WORKSPACE/source-delta.patch"
digest 1909899d2245e31cf6b342443ad80cad86fc7f5277f31182746fe929945e7737 "$GITHUB_WORKSPACE/final-message.txt"
cd "$root/source"
git init -q --template=
git -c credential.helper= fetch -q --no-tags --depth=1 https://github.com/openclaw/openclaw.git "$base" "$old" "$published"
git update-ref refs/remotes/origin/main "$base"
export GIT_ALLOW_PROTOCOL=file GIT_NO_LAZY_FETCH=1
test "$(git rev-parse "$base^{tree}")" = 944030a48581efd5dbea493df5a631f8c3e859dc
git index-pack --strict --stdin < "$root/input.pack"
delta() { git diff --no-renames --no-ext-diff --no-textconv --binary --full-index "$1" "$2" --; }
delta "$old" "$frozen" > "$root/frozen.patch"
digest ee66b95d5adc650edf27a23c474c26f99030d34795d7701e1adfce62b6df6c34 "$root/frozen.patch"
export GIT_INDEX_FILE="$root/replay.index"
git read-tree "$base"
git apply --cached --whitespace=error "$root/frozen.patch"
test "$(git write-tree)" = "$before"
delta "$base" "$before" > "$root/prior.patch"; cmp "$root/frozen.patch" "$root/prior.patch"
git apply --cached --whitespace=error "$GITHUB_WORKSPACE/source-delta.patch"
test "$(git write-tree)" = "$tree"
delta "$before" "$tree" > "$root/extra.patch"; cmp "$root/extra.patch" "$GITHUB_WORKSPACE/source-delta.patch"
delta "$base" "$tree" > "$root/final.patch"; digest fb9a1018290b6cc54a2d87c98ebd80de8e558dce484f715c2889b09a96ce4d01 "$root/final.patch"
git diff --check "$base" "$tree"; unset GIT_INDEX_FILE
git rev-list --objects --no-object-names "$tree" "$before" "$base^{tree}" | git cat-file --batch-check='%(objecttype)' | sort | uniq -c > "$root/census"
cat "$root/census"; if grep -q missing "$root/census"; then exit 2; fi
export GIT_AUTHOR_NAME='Deepak Jain' GIT_COMMITTER_NAME='Deepak Jain' GIT_AUTHOR_EMAIL=deepujain@gmail.com GIT_COMMITTER_EMAIL=deepujain@gmail.com
export GIT_AUTHOR_DATE=2026-11-29T04:00:00Z GIT_COMMITTER_DATE=2026-11-29T04:00:00Z
proof=$(git commit-tree "$tree" -p "$base" -F "$GITHUB_WORKSPACE/final-message.txt")
git checkout -q --detach "$proof"
if [[ $PROOF_LANE = focused ]]; then
  prior=$(git commit-tree "$before" -p "$base" -m 'Prior repair on comparison base')
  git worktree add -q --detach "$root/before" "$prior"
  git worktree add -q --detach "$root/base" "$base"
fi
printf 'Verified base=%s before_tree=%s after_tree=%s synthetic_commit=%s\n' "$base" "$before" "$tree" "$proof"
printf 'CANDIDATE=%s\nBEFORE=%s\nBASE=%s\nPR_HEAD=%s\nFINAL_MESSAGE=%s\nSTABLE_TAG=v2026.11.11\n' "$root/source" "$root/before" "$root/base" "$published" "$GITHUB_WORKSPACE/final-message.txt" >> "$GITHUB_ENV"
