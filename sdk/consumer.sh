#!/usr/bin/env bash
source "$(dirname -- "$0")/common.sh"
init consumer
check_tgz_path
[[ -s $CANDIDATE_TGZ && -f $CANDIDATE_TGZ ]] || fail 'candidate archive is absent'
mkdir -- "$run/consumer"
cd -- "$run/consumer"
cp -- "$CANDIDATE_TGZ" ./candidate.tgz
digest=$(sha256sum < candidate.tgz | cut -d' ' -f1)
[[ $digest == "${CANDIDATE_SHA256:?}" ]] || fail 'SDK consumer candidate digest mismatch'
printf '%s\n' '{"name":"proof-206528","version":"0.0.0","private":true,"dependencies":{"openclaw":"file:./candidate.tgz"}}' > package.json
cp -- "$sdk/consumer.mjs" "$sdk/fixtures.mjs" .
private_step install-candidate "${clean[@]}" npm install --ignore-scripts --omit=dev --package-lock=true --no-audit --no-fund
private_step installed-sdk "${clean[@]}" node ./consumer.mjs
rm -rf -- "$run/consumer/node_modules"
printf 'PASS installed package sha256=%s web=6/6 store=2/2; standalone bytes verified on every route\n' "$digest"
