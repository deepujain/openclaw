#!/bin/bash
set -euo pipefail
umask 077
base=729fa11a74f93b34868bd2bf3597e075b11e2e82
base_tree=e2d7ecc402730424cd29b42656848f091e223141
tree=6cc5f882c79c540508563a8dd19d9b6be88036c3
transport=2ebc63138fd33e7759ce916d03074aa67cf84bdf586644f85c63491d2a7afaf0
canonical=c2f50b05ca4a0fbccdee7f17ddbd59678208fcf332af0fa13a5d1907d25c5b8e
[[ $(git rev-parse FETCH_HEAD) == "$CONTROL_SHA" && $(git show -s --format=%P "$CONTROL_SHA") == "$base" && $(git rev-parse "$base^{tree}") == "$base_tree" ]]
paths=(.github/proof93/linux-ts.sh .github/proof93/source.patch .github/workflows/proof93.yml)
printf 'A\t%s\n' "${paths[@]}" > ../expected
git diff --no-renames --name-status "$base" "$CONTROL_SHA" > ../actual; cmp -s ../expected ../actual
for path in "${paths[@]}"; do [[ $(git ls-tree "$CONTROL_SHA" -- "$path") == '100644 blob '* ]]; done
git cat-file blob "$CONTROL_SHA:.github/proof93/source.patch" > ../transport
[[ $(wc -c < ../transport) == 398907 ]]; printf '%s  ../transport\n' "$transport" | sha256sum --check --status
awk 'length($0)==0 {$0=" "; n++} {print} END{if(n!=90)exit 1}' ../transport > ../canonical
printf '%s  ../canonical\n' "$canonical" | sha256sum --check --status
git read-tree "$base"; git apply --cached --binary --whitespace=error ../canonical
[[ $(git write-tree) == "$tree" ]]
git diff --quiet "$base" "$tree" -- ':(glob)**/package.json' pnpm-lock.yaml pnpm-workspace.yaml .npmrc patches ':(glob)**/.pnpmfile.*'
git -c diff.suppressBlankEmpty=false diff --no-color --binary --full-index --no-renames --no-ext-diff --no-textconv "$base" "$tree" | cmp -s ../canonical -
printf 'BOUND control=%s parent=%s tree=%s transport=%s canonical=%s\n' "$CONTROL_SHA" "$base" "$tree" "$transport" "$canonical"

image='docker.io/library/node:24.22.1-trixie@sha256:e8bc2eedd0e82fb45a4d9a68aff03d1fbe478fc5794a67d7dc06b72a2caaa2ec'
engine=(/usr/bin/docker --host=unix:///var/run/docker.sock)
id="proof93-$(cat /proc/sys/kernel/random/uuid)"; volume="$id-data"; seed="$id-warm"; testbox="$id-test"
cleanup() { "${engine[@]}" rm -f "$seed" "$testbox" >/dev/null 2>&1 || :; "${engine[@]}" volume rm "$volume" >/dev/null 2>&1 || :; }
trap cleanup EXIT
"${engine[@]}" pull --quiet --platform=linux/amd64 "$image" >/dev/null
"${engine[@]}" volume create --driver local "$volume" >/dev/null
[[ $("${engine[@]}" volume inspect --format '{{len .Options}}' "$volume") == 0 ]]
start() {
  local box=$1 net=$2
  "${engine[@]}" run --detach --pull=never --platform=linux/amd64 --name "$box" --network="$net" --ipc=private --read-only \
    --user=1000:1000 --cap-drop=ALL --security-opt=no-new-privileges --memory=7g --memory-swap=7g --cpus=2 --pids-limit=512 \
    --mount "type=volume,source=$volume,target=/home/node" --tmpfs /tmp:rw,nosuid,nodev,size=1g --log-driver=none \
    --env HOME=/home/node --env CI=true --env PNPM_CONFIG_FROZEN_LOCKFILE=true --env PNPM_CONFIG_STORE_DIR=/home/node/store \
    --env PNPM_CONFIG_CACHE_DIR=/home/node/store/cache --env GIT_CONFIG_GLOBAL=/dev/null --env GIT_CONFIG_NOSYSTEM=1 \
    --env PATH=/home/node/bin:/usr/local/bin:/usr/bin:/bin --entrypoint=/bin/sleep "$image" infinity >/dev/null
  [[ $("${engine[@]}" inspect -f '{{.HostConfig.NetworkMode}} {{.HostConfig.Privileged}} {{.HostConfig.ReadonlyRootfs}} {{len .Mounts}}{{range .Mounts}} {{.Type}} {{.Name}} {{.Destination}}{{end}}' "$box") == "$net false true 1 volume $volume /home/node" ]]
  "${engine[@]}" exec "$box" bash -ec '[[ $(id -u) == 1000 && $(uname -m) == x86_64 && $(node -v) == v24.22.1 && ! -S /var/run/docker.sock ]]; grep -Eq "^NoNewPrivs:[[:space:]]+1$" /proc/self/status; grep -Eq "^Seccomp:[[:space:]]+2$" /proc/self/status; grep -Eq "^CapEff:[[:space:]]+0+$" /proc/self/status'
}
start "$seed" bridge
warm=("${engine[@]}" exec -i --workdir /home/node "$seed")
"${warm[@]}" mkdir repo bin </dev/null
git archive "$base" -- package.json pnpm-lock.yaml pnpm-workspace.yaml .npmrc patches ui/package.json tools/solid-lint/package.json \
  ':(glob)packages/*/package.json' ':(glob)extensions/*/package.json' ':(glob)examples/*/package.json' | "${warm[@]}" tar -xC repo
warm_step() {
  local stage=$1 rc code detail=''
  shift
  "${warm[@]}" "$@" </dev/null >/dev/null 2>&1 && return 0
  rc=$?
  if [[ $stage == base-install ]]; then
    for code in ERR_PNPM_TARBALL_INTEGRITY ERR_PNPM_FETCH_401 ERR_PNPM_FETCH_403 ERR_PNPM_FETCH_404 ERR_PNPM_OUTDATED_LOCKFILE ERR_PNPM_MINIMUM_RELEASE_AGE ENOSPC; do
      if "${warm[@]}" grep -Fq -- "$code" /tmp/base-install.log </dev/null >/dev/null 2>&1; then detail=" error=$code"; break; fi
    done
  fi
  printf 'BLOCKED fixed-base dependency warmup stage=%s exit=%d%s\n' "$stage" "$rc" "$detail"
  exit 2
}
native=pnpm/node_modules/@pnpm/exe.linux-x64
warm_step pnpm-directories mkdir -p "$native"
warm_download() { warm_step "$1-download" curl -qfsSL --proto '=https' --proto-redir '=https' --max-time 180 "$2" -o "$3"; }
warm_pnpm_archive() {
  warm_download "$1" "$2" archive
  warm_step "$1-sha512" bash -eo pipefail -c 'printf "%s  archive\n" "$1" | sha512sum --check --status' -- "$3"
  warm_step "$1-extract" tar -xzf archive --strip-components=1 -C "$4"
}
warm_pnpm_archive pnpm-wrapper https://registry.npmjs.org/pnpm/-/pnpm-12.15.0.tgz b3951d6d6ff4a9f13dc7cf56cd28d2b8eb37dbcc9c68e52e1e1191873ea9f82a017287ab50baadc5ccc494f036c67c0e47eb13608c2fa36f47711b61ea128e61 pnpm
warm_pnpm_archive pnpm-native https://registry.npmjs.org/@pnpm/exe.linux-x64/-/exe.linux-x64-12.15.0.tgz c9cf9095947ef7e9ebdbd2787d1ce13286a98314c10e776affea5eca8ab55d4b9f9d01677db5d4305b9d0c82b31e2e78e658a71aa98e9977e7d0da2e7cd81c3a "$native"
warm_step pnpm-link bash -ec '[[ -f $1 && ! -L $1 && -x $1 ]]; ln -s "$HOME/$1" bin/pnpm' -- "$native/pnpm"
warm_step pnpm-version bash -ec 'version=$(bin/pnpm -v); [[ $version == 12.15.0 ]]'
warm_download bun https://github.com/oven-sh/bun/releases/download/bun-v1.4.4/bun-linux-x64-baseline.zip bun.zip
warm_step bun-sha256 bash -eo pipefail -c 'printf "%s  bun.zip\n" "$1" | sha256sum --check --status' -- e0446eb55995772eb9894bebae9a6be368d985a8b9271ee124486f9946eedd76
warm_step bun-extract bash -ec 'unzip -p bun.zip bun-linux-x64-baseline/bun > bin/bun; chmod 700 bin/bun'
warm_step bun-version bash -ec 'version=$(bin/bun -v); [[ $version == 1.4.4 ]]'
warm_step archive-cleanup rm -- archive bun.zip
warm_step base-install bash -ec 'cd repo; umask 077; "$HOME/bin/pnpm" install --ignore-scripts --frozen-lockfile --prefer-offline --config.package-import-method=hardlink --store-dir "$HOME/store" > /tmp/base-install.log 2>&1'
warm_step base-links test -x repo/node_modules/.bin/vitest
"${engine[@]}" rm -f "$seed" >/dev/null
start "$testbox" none
offline=("${engine[@]}" exec -i --workdir /home/node/repo "$testbox")
"${engine[@]}" exec -i "$testbox" /bin/bash --noprofile --norc -eu -o pipefail -c '
  umask 077
  fixture_tmp=/home/node/t
  mkdir -m 700 "$fixture_tmp"
  cp /bin/true "$fixture_tmp/exec-check"
  /usr/local/bin/node -e "const fs = require(\"node:fs\"); fs.accessSync(process.argv[1], fs.constants.X_OK)" "$fixture_tmp/exec-check"
  "$fixture_tmp/exec-check"
  rm "$fixture_tmp/exec-check"
  prior=$(mktemp -d /tmp/exec-check.XXXXXX)
  cp /bin/true "$prior/exec-check"
  if grep -Eq "^[^ ]+ [^ ]+ [^ ]+ [^ ]+ /tmp [^ ]*\\bnoexec\\b" /proc/self/mountinfo; then echo "Original /tmp mounted noexec"; else echo "Original /tmp noexec flag not observed"; fi
  if /usr/local/bin/node -e "const fs = require(\"node:fs\"); fs.accessSync(process.argv[1], fs.constants.X_OK)" "$prior/exec-check" 2>/dev/null; then echo "Original /tmp permits X_OK"; else echo "Original /tmp refuses X_OK"; fi
  if "$prior/exec-check" 2>/dev/null; then echo "Original /tmp permits fixture execution"; else echo "Original /tmp refuses fixture execution"; fi
  rm "$prior/exec-check"; rmdir "$prior"
  echo "Private fixture directory permits execution"
' </dev/null
"${offline[@]}" git init -q --template= </dev/null
printf '%s\n' "$base_tree" | git pack-objects --stdout --revs | "${offline[@]}" git index-pack --stdin >/dev/null
[[ $(git cat-file commit "$base" | "${offline[@]}" git hash-object -wt commit --stdin) == "$base" ]]
"${offline[@]}" bash -ec 'printf "%s\n" "$1" > .git/shallow; git update-ref --no-deref HEAD "$1"; git read-tree "$1"; git checkout-index --all --force; git update-index --refresh; [[ $(git write-tree) == "$2" ]]' -- "$base" "$base_tree" </dev/null
"${offline[@]}" git apply --index --binary --whitespace=error - < ../canonical
[[ $("${offline[@]}" git rev-parse HEAD) == "$base" && $("${offline[@]}" git write-tree) == "$tree" ]]
"${offline[@]}" bash -ec 'git diff-files --quiet; [[ -z $(git ls-files --others -- . ":(glob,exclude)**/node_modules/**") && $(ls /sys/class/net) == lo ]]' </dev/null
install_rc=0
"${offline[@]}" bash -ec 'pnpm install --offline --frozen-lockfile --config.package-import-method=hardlink --store-dir /home/node/store > /tmp/offline-install.log 2>&1' </dev/null >/dev/null 2>&1 || install_rc=$?
if [[ $install_rc != 0 ]]; then
  detail=unclassified
  for code in ERR_PNPM_NO_OFFLINE_TARBALL ERR_PNPM_NO_OFFLINE_META ERR_PNPM_OUTDATED_LOCKFILE ERR_PNPM_IGNORED_BUILDS ERR_PNPM_MINIMUM_RELEASE_AGE ENOSPC ELIFECYCLE EACCES ENETUNREACH ENOTFOUND; do
    if "${offline[@]}" grep -Fq -- "$code" /tmp/offline-install.log </dev/null >/dev/null 2>&1; then detail=$code; break; fi
  done
  printf 'BLOCKED offline install exit=%d error=%s\n' "$install_rc" "$detail"; exit 2
fi
intact() { "${offline[@]}" /bin/bash --noprofile --norc -ec '/usr/bin/git -c core.fsmonitor=false diff-files --quiet && [[ $(/usr/bin/git write-tree) == "$1" && $(/usr/bin/git rev-parse HEAD) == "$2" ]]' -- "$tree" "$base" </dev/null >/dev/null 2>&1; }
intact || { echo 'INCONCLUSIVE tracked state after install'; exit 2; }

failed=0
for suite in membership inspection dispatcher recovery; do
  case "$suite" in
    membership)
      file=src/daemon/launchd-service-membership.test.ts
      names=(
        'stops only the captured app definition: matching'
        'stops only the captured app definition: matching wrapped'
        'stops only the captured app definition: other executable'
        'stops only the captured app definition: other label'
        'stops only the captured app definition: changed plist'
        'stops only the captured app definition: changed environment'
        'stops only the captured app definition: changed wrapper'
        'stops only the captured app definition: plist-only wrapped digest'
        'stops only the captured app definition: absent'
        'does not mistake a co-located Gateway port for the node-host port during restart'
        'parses the LaunchAgent enabled override for other.service'
        'parses the LaunchAgent enabled override for ai.openclaw.gateway'
        'fails closed when the enabled state cannot be read'
        'fails closed when the loaded state cannot be read'
        'reports installed but unloaded'
        'reports missing GUI session'
        'reports unexpected inspection failure'
        'reports missing job and plist'
        'reports system ownership even with a loaded user job'
        'discovers stale OpenClaw updater jobs from launchctl list'
        'does not park an external LaunchAgent'
        'allows external install with inherited service markers'
        'allows external uninstall with inherited service markers'
        'restarts with a Gateway ancestor'
        'restarts with an external caller'
        'restarts with a service PID matching the host PID'
        'restarts with a service PID matching the host parent PID'
        'refuses stop with a Gateway ancestor (disable: false)'
        'refuses stop with a Gateway ancestor (disable: true)'
        'parks without env markers when the Gateway is an ancestor'
        'refuses install without env markers with a Gateway ancestor'
        'refuses uninstall without env markers with a Gateway ancestor'
        'refuses legacy Gateway install after probing target first'
        'surfaces synchronous detached handoff failures'
        'surfaces asynchronous detached handoff failures'
        'refuses install before mutation with inside service membership'
        'refuses install before mutation with unknown service membership'
        're-enables the LaunchAgent when the maintenance handoff cannot spawn'
        'hands plist reload off when current LaunchAgent needs rewritten paths'
      ) ;;
    inspection)
      file=src/cli/run-main-service-installation.test.ts
      names=(
        'inspects a service without loading service mutation or database ownership'
        'skips the CLI package when service inspection cannot identify an installation'
        'refuses replacement before Doctor runs if the captured plist is missing, changed or unreadable'
        'admits replacement only for the matching booted-out LaunchAgent'
        'rechecks inline sidecars and runtime for Doctor'
        'rechecks wrapped sidecars and runtime for Doctor'
        'uses installed service default state instead of the inspecting CLI'"'"'s selectors'
        'uses installed service home state instead of the inspecting CLI'"'"'s selectors'
        'uses installed service profile state instead of the inspecting CLI'"'"'s selectors'
        'uses installed service state state instead of the inspecting CLI'"'"'s selectors'
        'uses installed service argv state instead of the inspecting CLI'"'"'s selectors'
        'uses installed service windows state instead of the inspecting CLI'"'"'s selectors'
        'uses installed service windows-lowercase state instead of the inspecting CLI'"'"'s selectors'
      ) ;;
    dispatcher)
      file=src/cli/run-main.profile-env.test.ts
      names=(
        'defers capture before update, Doctor, and proxy dispatch with debug capture enabled'
        'carries the single early update preflight through Commander into Doctor'
      ) ;;
    recovery)
      file=src/infra/update-managed-service-handoff-native-lifecycle.test.ts
      names=(
        'restores launchd synchronously outside the configured service'
      ) ;;
  esac
  pattern=$(python3 -IB -c 'import sys; print("(^| )("+"|".join("".join("\\"+c if c in r"\.^$|?*+()[]{}" else c for c in name) for name in sys.argv[1:])+")$")' "${names[@]}")
  selector=()
  if [[ $suite == dispatcher || $suite == recovery ]]; then selector=("--testNamePattern=$pattern"); fi
  sources=("$file")
  if [[ $suite == recovery ]]; then
    sources=(src/infra/update-managed-service-handoff-boundary.test-support.ts src/infra/update-managed-service-handoff-command.test-support.ts "$file")
  fi
  source_limits=()
  for source in "${sources[@]}"; do source_limits+=("$source:$(git cat-file blob "$tree:$source" | wc -l | tr -d ' ')"); done
  receipt="/tmp/$suite.json"
  test_rc=0
  "${offline[@]}" env TMPDIR=/home/node/t pnpm test "$file" --maxWorkers=1 "${selector[@]}" --reporter=json --outputFile="$receipt" </dev/null >/dev/null 2>&1 || test_rc=$?
  if [[ $test_rc != 0 ]]; then printf 'NOT PASSED suite=%s exit=%d\n' "$suite" "$test_rc"; failed=1; fi
  timeout 20 "${offline[@]}" /bin/cat "$receipt" </dev/null 2>/dev/null | python3 -IB -c '
import json, sys
data=sys.stdin.buffer.read(1048577); assert len(data)<=1048576
report=json.loads(data); row,=report["testResults"]; assert row["name"]=="/home/node/repo/"+sys.argv[1]
items=[case for case in row["assertionResults"] if case["status"] not in ("skipped","pending","todo","disabled")]
import re
sources=[entry.rsplit(":",1) for entry in sys.argv[2].split()]; assert 1<=len(sources)<=3 and all(0<int(size)<=10000 for path,size in sources)
expected_names=sys.argv[3:]
if sys.argv[1]=="src/daemon/launchd-service-membership.test.ts":
    skipped=[case["title"] for case in row["assertionResults"] if case["status"] in ("skipped","pending")]
    assert sorted(skipped)==sorted(["bounds the runtime read by the supplied deadline when launchctl blocks", "bounds the enabled read by the supplied deadline when launchctl blocks", "discovers only confirmed stale jobs: profile commands require an OpenClaw update command", "discovers only confirmed stale jobs: generated environment marker confirms an updater", "discovers only confirmed stale jobs: scanner marker cannot confirm a different job", "discovers only confirmed stale jobs: current gateway labels cannot become stale update jobs", "disarms only confirmed updater jobs: native label", "disarms only confirmed updater jobs: configured updater", "disarms only confirmed updater jobs: gateway profile", "disarms only confirmed updater jobs: gateway marker", "disarms only confirmed updater jobs: profile Node command", "disarms only confirmed updater jobs: native handoff marker", "disarms only confirmed updater jobs: unconfirmed configured handoff", "disarms only confirmed updater jobs: confirmed configured handoff", "disarms only confirmed updater jobs: unconfirmed profile gateway"])
    assert len(row["assertionResults"])==54 and len(items)==39
    # Vitest formats %j with the installed runner quoting; identify the two parse fixtures by their labels.
    for case in items:
        if case["title"].startswith("parses the LaunchAgent enabled override "):
            labels=[label for label in ("other.service","ai.openclaw.gateway") if label in case["title"]]
            assert len(labels)==1
            case["title"]="parses the LaunchAgent enabled override for "+labels[0]
elif sys.argv[1]=="src/cli/run-main-service-installation.test.ts":
    assert len(row["assertionResults"])==len(items)==13
assert sorted(case["title"] for case in items)==sorted(expected_names)
assert all(case["status"] in ("passed","failed") for case in items)
red=any(case["status"]=="failed" for case in items)
assert report["success"] is (not red) and row["status"]==("failed" if red else "passed")
for expected in expected_names:
    case,=(case for case in items if case["title"]==expected)
    if case["status"]!="failed": continue
    messages=case.get("failureMessages",[]); assert isinstance(messages,list) and all(isinstance(message,str) for message in messages)
    labels=("guarded-argv-mismatch","membership-not-outside","identity-env-mismatch","restore-not-observed","sentinel-mismatch","membership-probe-not-seen","Runtime pin migration pending","Runtime pin store directory is unsafe","Runtime pin store cannot be safely opened","does not match the service captured by the app","ENOENT","EACCES","AssertionError","timeout","plutil","launchctl")
    matched=[label for label in labels if any(label in message for message in messages)]
    print("FAILED fixture: "+expected+" ["+",".join(matched or ["unclassified"])+"]",flush=True)
    for path,size in sources:
        location=re.compile(re.escape(path)+r":([0-9]{1,4}):[0-9]{1,5}\b")
        line=next((int(hit) for message in messages for hit in location.findall(message) if 1<=int(hit)<=int(size)),None)
        if line is not None:
            print("Test source: "+path+":"+str(line),flush=True)
            break
sys.exit(3 if red else 0)
' "$file" "${source_limits[*]}" "${names[@]}" 2>/dev/null || { rc=$?; if [[ $rc != 3 ]]; then echo "INCONCLUSIVE $suite receipt"; fi; failed=1; continue; }
  if [[ $test_rc == 0 ]]; then printf 'LINUX_MOCKED_TS suite=%s passed=%d\n' "$suite" "${#names[@]}"; fi
done
intact || { echo 'INCONCLUSIVE tracked state after tests'; exit 2; }
exit "$failed"
