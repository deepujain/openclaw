#!/bin/bash
set -euo pipefail
umask 077
scripts=$(cd "$(dirname "$0")" && pwd -P)
cd "$CANDIDATE"
test "$RUNNER_ENVIRONMENT/$RUNNER_OS" = github-hosted/macOS
test "$(uname -m)" = arm64
test -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}${ACTIONS_RUNTIME_TOKEN:-}${SSH_AUTH_SOCK:-}${GITHUB_ENV:-}"
for file in "$HOME/.git-credentials" "$HOME/.netrc" "$HOME/.config/gh/hosts.yml" "$HOME/.aws/credentials" "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa" "$CANDIDATE/.env"; do
  [[ ! -e $file && ! -L $file ]] || { echo 'BLOCKED credential file or dotenv'; exit 2; }
done
if [[ -f $HOME/.npmrc ]] && grep -Eiq '(_auth|password|token|username)' "$HOME/.npmrc"; then echo 'BLOCKED npm credentials'; exit 2; fi
/usr/bin/security find-identity -v -p codesigning | grep -Eq '^[[:space:]]*0 valid identities found[[:space:]]*$'
CANDIDATE_SHA=$(git rev-parse HEAD); export CANDIDATE_SHA
test "$(git show -s --format='%T %P' HEAD)" = 'dad96b4bcbeb5b2c30f8625bb3db8efb017d27bf cd7baef2a9a60705f71bcc38c3e16d2f370eba06'
df -h "$RUNNER_TEMP"
case "$PROOF_LANE" in
  focused)
    test "$(git -C "$BEFORE" rev-parse 'HEAD^{tree}')" = '2043596efcb48b396518c8e1b1c5f5a86e39b77c'
    test "$(git -C "$BASE" rev-parse HEAD)" = 'cd7baef2a9a60705f71bcc38c3e16d2f370eba06'
    label=org.example.lookup.$(node -p "require('node:crypto').randomUUID()")
    empty=$(mktemp -d "$RUNNER_TEMP/empty-path.XXXXXXXX")
    lookup_home=$(mktemp -d "$RUNNER_TEMP/lookup-home.XXXXXXXX")
    failed=0; after_ready=no; before_ready=no; main_ready=no
    for side in main before after; do
      case "$side" in main) checkout=$BASE;; before) checkout=$BEFORE;; after) checkout=$CANDIDATE;; esac
      rc=2
      if (cd "$checkout" && pnpm install --frozen-lockfile && git diff --quiet HEAD --); then
        if [[ $side = after ]]; then after_ready=yes; fi
        if [[ $side = before ]]; then before_ready=yes; fi
        if [[ $side = main ]]; then main_ready=yes; fi
        rc=0
        log="$RUNNER_TEMP/lookup-$side.log"
        (cd "$checkout" && HOME="$lookup_home" TSX_TSCONFIG_PATH="$checkout/tsconfig.json" node --import tsx --input-type=module - "$side" "$label" "$empty" < "$scripts/lookup.mjs") >"$log" 2>&1 || rc=$?
        if [[ $rc = 40 ]] && grep -Fxq "LOOKUP $side RED native=113 adapter_absent=false adapter_ENOENT=true reader=refused" "$log"; then result=RED
        elif [[ $rc = 0 ]] && grep -Fxq "LOOKUP $side GREEN native=113 adapter_absent=true adapter_ENOENT=false reader=absent" "$log"; then result=GREEN
        else
          result=INCONCLUSIVE
          if grep -Fxq "LOOKUP $side INCONCLUSIVE native-control" "$log"; then echo 'LOOKUP_DIAG native control did not confirm exact absence'
          elif grep -Eq 'ERR_MODULE_NOT_FOUND|Cannot find module|does not provide an export' "$log"; then echo 'LOOKUP_DIAG product import unavailable'
          else echo 'LOOKUP_DIAG no conclusive adapter/reader receipt'; fi
        fi
      else
        result=SETUP_FAILED
      fi
      printf 'LOOKUP_RESULT side=%s tree=%s outcome=%s rc=%d\n' "$side" "$(git -C "$checkout" rev-parse 'HEAD^{tree}')" "$result" "$rc"
      case "$side:$result" in main:RED|main:GREEN|before:RED|after:GREEN) ;; *) failed=1;; esac
    done
    for side in before after; do
      ready=${side}_ready; rc=2; log="$RUNNER_TEMP/custody-$side.log"
      : >"$log"
      if [[ ${!ready} = yes ]]; then
        rc=0; CUSTODY_SIDE="$side" /bin/bash "$scripts/focused.sh" custody >"$log" || rc=$?
        cat "$log"
      fi
      for scenario in unchanged state-edit; do
        if ! grep -q "^CUSTODY side=$side case=$scenario " "$log"; then
          printf 'CUSTODY side=%s case=%s NOT-RUN (setup or observer unavailable)\n' "$side" "$scenario"; rc=2
        fi
      done
      if [[ $rc != 0 ]]; then failed=1; fi
    done
    [[ $after_ready = yes ]] || { echo 'BLOCKED candidate dependencies'; exit 2; }
    for lane in ts hooks; do
      rc=0; /bin/bash "$scripts/focused.sh" "$lane" || rc=$?
      printf 'FOCUSED_RESULT lane=%s rc=%d\n' "$lane" "$rc"
      if [[ $rc != 0 ]]; then failed=1; fi
    done
    if [[ $main_ready = yes ]]; then
      /bin/bash "$scripts/focused.sh" regression || failed=1
    else echo 'BLOCKED base regression dependencies'; failed=1; fi
    if swift package --package-path apps/macos resolve --force-resolved-versions >"$RUNNER_TEMP/swift-resolve.log" 2>&1; then
      /bin/bash "$scripts/focused.sh" swift || failed=1
    else python3 -I -B "$scripts/swift-diagnostics.py" "$RUNNER_TEMP/swift-resolve.log"; echo 'BLOCKED SwiftPM locked resolution'; failed=1; fi
    exit "$failed";;
  fresh)
    pnpm install --frozen-lockfile --config.node-linker=hoisted
    /bin/bash "$scripts/packaged.sh" package
    CANDIDATE_ZIP="$RUNNER_TEMP/package-203382/OpenClaw.zip"
    CANDIDATE_ZIP_SHA256=$(shasum -a 256 "$CANDIDATE_ZIP" | cut -d' ' -f1);;
  schema|stable) CANDIDATE_ZIP="$RUNNER_TEMP/package-203382/OpenClaw.zip";;
  *) exit 2;;
esac
[[ $CANDIDATE_ZIP_SHA256 =~ ^[a-f0-9]{64}$ ]]
export CANDIDATE_ZIP CANDIDATE_ZIP_SHA256
/bin/bash "$scripts/packaged.sh" "$PROOF_LANE"
if [[ $PROOF_LANE = fresh ]]; then printf '%s\n' "$CANDIDATE_ZIP_SHA256" > "$RUNNER_TEMP/fresh-verified.sha256"; fi
