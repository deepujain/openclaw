#!/usr/bin/env bash
source "$(dirname -- "$0")/common.sh"
init build
check_tgz_path
[[ ! -e $CANDIDATE_TGZ ]] || fail 'refusing to replace an existing archive'
verify_tree "${SOURCE:?}" "${PACKAGE_TREE:?}"
cd -- "$SOURCE"
git_source=("${clean[@]}" git -C "$SOURCE")
head=$("${git_source[@]}" rev-parse --verify 'HEAD^{commit}')
[[ $head =~ ^[0-9a-f]{40}$ && $head == "${PACKAGE_HEAD:?}" && $("${git_source[@]}" rev-parse "$head^{tree}") == "${PACKAGE_TREE:?}" ]] ||
  fail 'packer requires the selected exact package commit at HEAD, not just a staged patch'
private_step candidate-install deps "$SOURCE"
verify_tree "$SOURCE" "${PACKAGE_TREE:?}"
[[ $("${git_source[@]}" rev-parse HEAD) == "$head" ]] || fail 'candidate HEAD changed during install'
"${git_source[@]}" archive --format=tar HEAD -- src/media/store.ts | tar -xOf - src/media/store.ts | cmp -s - src/media/store.ts ||
  fail 'git archive HEAD does not reproduce the candidate media store'
epoch=$("${git_source[@]}" show -s --format=%ct "$head")
built_at=$(date -u -d "@$epoch" '+%Y-%m-%dT%H:%M:%S.000Z')
mkdir -- "$run/pack"
private_step package-build "${clean[@]}" "GIT_COMMIT=$head" "OPENCLAW_BUILD_TIMESTAMP=$built_at" \
  OPENCLAW_CONTROL_UI_RELEASE_BUILD=1 pnpm --dir "$SOURCE" exec node scripts/package-openclaw-for-docker.mjs \
  --source-dir "$SOURCE" --output-dir "$run/pack" --output-name candidate.tgz --allow-unreleased-changelog
verify_tree "$SOURCE" "${PACKAGE_TREE:?}"
[[ $("${git_source[@]}" rev-parse HEAD) == "$head" ]] || fail 'candidate HEAD changed during pack'
archive=$run/pack/candidate.tgz
private_step package-contract "${clean[@]}" python3 -I "$sdk/check-package.py" "$archive" "$SOURCE" "$head" "$built_at"
tmp=$(mktemp -- "$(dirname -- "$CANDIDATE_TGZ")/.proof-206528.XXXXXXXX")
trap 'rm -f -- "$tmp"' EXIT
cp -- "$archive" "$tmp"
ln -T -- "$tmp" "$CANDIDATE_TGZ"
printf 'PASS package head=%s tree=%s sha256=%s\n' "$head" "${PACKAGE_TREE:?}" "$(sha256sum < "$CANDIDATE_TGZ" | cut -d' ' -f1)"
