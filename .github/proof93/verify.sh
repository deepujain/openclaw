#!/bin/bash
set -euo pipefail
umask 077
base=3f17289415e23fd525c0c6f6ed43dde3fb704a56
tree=93a061b3a2d93ef95979bdfb8f9866207ccd0a34
digest=20fefc13c96a2849093d84a77a3e8c256db5e7eba9193e1112f40acdd639a9c4
transport=b9b814f52740acea83dc053b7e8881136fb881eb1eec268f6702821b2be1991c
[[ $RUNNER_ENVIRONMENT/$RUNNER_OS == github-hosted/macOS && $(uname -m) == arm64 ]]
[[ $PROOF_ROOT == /* && $CANDIDATE == "$PROOF_ROOT/source" && $(pwd -P) == "$CANDIDATE" ]]
[[ $CONTROL_SHA =~ ^[0-9a-f]{40}$ && $(git rev-parse FETCH_HEAD) == "$CONTROL_SHA" ]]
[[ $(git show -s --format=%P "$CONTROL_SHA") == "$base" ]]
[[ $(git rev-parse "$base^{tree}") == 891cdac7af78ddb2c2adb7dd49dc94e5eedff2f0 ]]
files=(.github/proof93/focused.sh .github/proof93/isolate.py .github/proof93/linux-ts.sh .github/proof93/lookup.mjs .github/proof93/source.patch .github/proof93/verify.sh .github/workflows/proof93.yml)
printf 'A\t%s\n' "${files[@]}" > "$PROOF_ROOT/expected"
git diff --no-renames --name-status "$base" "$CONTROL_SHA" -- > "$PROOF_ROOT/actual"
cmp -s "$PROOF_ROOT/expected" "$PROOF_ROOT/actual"
for file in "${files[@]}"; do
  [[ $(git ls-tree "$CONTROL_SHA" -- "$file") == '100644 blob '* ]]
done
control=$PROOF_ROOT/control
extract() {
  git cat-file blob "$CONTROL_SHA:.github/proof93/$1" > "$control/$1"
  [[ $(shasum -a 256 < "$control/$1" | cut -d' ' -f1) == "$2" ]]
}
extract focused.sh 2b33cdeb36a282f70feab1e1817de92b98c61b7a9fce7c2dc7dc0df983e47cf4
extract isolate.py 9afa97ec17751a7ad2513cd7d574961ed7b36c3a21e41fe71f3867d49cb92124
extract lookup.mjs 3222be4420719307388cd81ce2858113ea242b61569dbd9028dcd2b2f2d9df2d
extract source.patch "$transport"
awk 'length($0)==0 {$0=" "; n++} {print} END {if(n!=82) exit 1}' "$control/source.patch" > "$control/canonical.patch"
[[ $(shasum -a 256 < "$control/canonical.patch" | cut -d' ' -f1) == "$digest" ]]
git checkout -q --detach "$base"
git apply --index --binary --whitespace=error "$control/canonical.patch"
[[ $(git write-tree) == "$tree" ]]
git -c diff.suppressBlankEmpty=false diff --no-ext-diff --no-textconv --binary --full-index "$base" "$tree" -- > "$control/git.patch"
[[ $(shasum -a 256 < "$control/git.patch" | cut -d' ' -f1) == "$digest" ]]
cmp -s "$control/canonical.patch" "$control/git.patch"
git diff-files --quiet --
git ls-files --others -z > "$control/others"
[[ ! -s $control/others ]]
printf 'TRANSPORT control=%s parent=%s candidate_tree=%s transport_sha256=%s canonical_sha256=%s\n' "$CONTROL_SHA" "$base" "$tree" "$transport" "$digest"
