#!/bin/bash
set -euo pipefail
umask 077
base=294bf1bc5506451dde6f66fee4ad5fb8af4e439b
base_tree=c51795ef7ce3785353c52501fb41788ed2d420fb
tree=8558694a56c997b16ff9d7b64c38e29bc8de2c4f
transport=3228d1bb8c0c96bb966d093b2351bdd5bef08892f7653b8f75a6e9265825b89d
canonical=50238b394486d4cad18214090e2f0d30d228b46bddcdce96a3d628f529cff080
[[ $(git rev-parse FETCH_HEAD) == "$CONTROL_SHA" && $(git show -s --format=%P "$CONTROL_SHA") == "$base" && $(git rev-parse "$base^{tree}") == "$base_tree" ]]
paths=(.github/proof93/linux-ts.sh .github/proof93/source.patch .github/workflows/proof93.yml)
printf 'A\t%s\n' "${paths[@]}" > ../expected
git diff --no-renames --name-status "$base" "$CONTROL_SHA" > ../actual; cmp -s ../expected ../actual
for path in "${paths[@]}"; do [[ $(git ls-tree "$CONTROL_SHA" -- "$path") == '100644 blob '* ]]; done
git cat-file blob "$CONTROL_SHA:.github/proof93/source.patch" > ../transport
[[ $(wc -c < ../transport) == 390968 ]]; printf '%s  ../transport\n' "$transport" | sha256sum --check --status
awk 'length($0)==0 {$0=" "; n++} {print} END{if(n!=88)exit 1}' ../transport > ../canonical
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
for suite in install lifecycle-core lifecycle doctor definition-repair launchd-install-authority launchd-service-membership doctor-inspection doctor-legacy recovery demand-only; do
  file="src/cli/daemon-cli/$suite.test.ts"
  case "$suite" in
    install) names=('passes stopped replacement custody without dropping the runtime pin fence' 'refuses an imported stopped replacement on another platform');;
    lifecycle-core) names=('reports whether a captured stop unloaded the job: true' 'reports whether a captured stop unloaded the job: false' 'refuses a captured stop with missing receipt' 'refuses a captured stop with occupied label');;
    lifecycle) names=('keeps app replacement on launchd even when the job is unloaded');;
    doctor) file=src/cli/run-main-service-installation.test.ts; names=('skips the CLI package when service inspection cannot identify an installation' 'refuses replacement before Doctor runs if the captured plist is missing, changed or unreadable' 'rechecks inline sidecars and runtime for Doctor' 'rechecks wrapped sidecars and runtime for Doctor' 'admits replacement only for the matching booted-out LaunchAgent');;
    definition-repair)
      file=src/cli/daemon-cli/install.definition-repair.test.ts
      names=(
        'rolls back through registered gateway start without adopting or repairing: absent'
        'rolls back through registered gateway start without adopting or repairing: changed'
        'rolls back through registered gateway start without adopting or repairing: system owner'
        'rolls back through registered gateway start without adopting or repairing: loaded'
        'rolls back through registered gateway start without adopting or repairing: collision'
        'rolls back through registered gateway start without adopting or repairing: timeout'
        'rolls back through registered gateway start without adopting or repairing: demand waiting'
        'rolls back through registered gateway start without adopting or repairing: demand running'
        'rolls back through registered gateway start without adopting or repairing: demand reassigned'
        'binds wrapped rollback through registered gateway start: unchanged shell wrapper'
        'binds wrapped rollback through registered gateway start: unchanged direct wrapper'
        'binds wrapped rollback through registered gateway start: changed state dir'
        'binds wrapped rollback through registered gateway start: bare plist digest with changed state dir'
        'binds wrapped rollback through registered gateway start: changed wrapper'
        'binds wrapped rollback through registered gateway start: missing environment'
        'binds wrapped rollback through registered gateway start: missing wrapper'
        'checks stopped app capture before install: current'
        'checks stopped app capture before install: stale'
        'migrates only the retired LaunchAgent timeout (20, throttle=10, portDrift=undefined, updater=undefined)'
        'migrates only the retired LaunchAgent timeout (20, throttle=45, portDrift=undefined, updater=undefined)'
        'migrates only the retired LaunchAgent timeout (20, throttle=45, portDrift=true, updater=undefined)'
        'migrates only the retired LaunchAgent timeout (20, throttle=45, portDrift=undefined, updater=true)'
        'migrates only the retired LaunchAgent timeout (600, throttle=10, portDrift=undefined, updater=undefined)'
        'migrates only the retired LaunchAgent timeout (30, throttle=10, portDrift=undefined, updater=undefined)'
        'migrates only the retired LaunchAgent timeout (600, throttle=1, portDrift=undefined, updater=undefined)'
        'migrates only the retired LaunchAgent timeout (600, throttle=10, portDrift=true, updater=undefined)'
        'migrates only the retired LaunchAgent timeout (30, throttle=10, portDrift=true, updater=undefined)'
        'migrates only the retired LaunchAgent timeout (20, throttle=10, portDrift=undefined, updater=true)'
      ) ;;
    launchd-install-authority)
      file=src/daemon/launchd-install-authority.test.ts
      names=(
        'installs only into the captured, empty GUI slot: foreign during Doctor'
        'installs only into the captured, empty GUI slot: captured job reloaded'
        'installs only into the captured, empty GUI slot: changed digest'
        'installs only into the captured, empty GUI slot: inline plist digest only'
        'installs only into the captured, empty GUI slot: inline environment edited'
        'installs only into the captured, empty GUI slot: inline environment edited during staged read'
        'installs only into the captured, empty GUI slot: inline wrapper created'
        'installs only into the captured, empty GUI slot: inline environment unchanged'
        'installs only into the captured, empty GUI slot: inline wrapper unchanged'
        'installs only into the captured, empty GUI slot: inline wrapper created during publication check'
        'installs only into the captured, empty GUI slot: wrapped unchanged'
        'installs only into the captured, empty GUI slot: wrapped environment edited'
        'installs only into the captured, empty GUI slot: wrapped wrapper edited'
        'installs only into the captured, empty GUI slot: wrapped plist digest only'
        'installs only into the captured, empty GUI slot: ambiguous absence'
        'installs only into the captured, empty GUI slot: foreign before publication'
        'installs only into the captured, empty GUI slot: foreign after publication'
        'installs only into the captured, empty GUI slot: bootstrap collision'
        'installs only into the captured, empty GUI slot: already loaded'
        'installs only into the captured, empty GUI slot: bootstrap failure while absent'
        'installs only into the captured, empty GUI slot: still absent'
        'retains snapshot-read (transaction=false)'
        'retains before-write (transaction=false)'
        'retains before-publication (transaction=false)'
        'retains environment-published (transaction=false)'
        'retains plist-published (transaction=false)'
        'retains publication-error (transaction=false)'
        'retains bootout (transaction=false)'
        'retains bootstrap (transaction=false)'
        'retains plist-published (transaction=true)'
        'retains bootstrap (transaction=true)'
        'retains competing-writer (transaction=false)'
      ) ;;
    launchd-service-membership)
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
      ) ;;
    doctor-inspection)
      file=src/commands/doctor-maintenance.service-inspection.test.ts
      names=(
        'preserves systemd-user-bus-unavailable from native probe through repair and status'
        'preserves launchd-system-owned from native probe through repair and status'
      ) ;;
    doctor-legacy)
      file=src/commands/doctor-gateway-legacy-services.test.ts
      names=(
        'settles legacy macOS cleanup for missing service'
        'settles legacy macOS cleanup for missing process'
        'settles legacy macOS cleanup for registered stopped label'
        'settles legacy macOS cleanup for absent plist'
        'settles legacy macOS cleanup for uninspectable plist'
        'settles legacy macOS cleanup for unmovable plist'
        'settles legacy macOS cleanup for Trash-denied plist'
        'settles legacy macOS cleanup for timeouts'
        'settles legacy macOS cleanup for unknown failures'
        'settles legacy macOS cleanup for loaded probe after successful unload'
        'uses real command outcomes for legacy cleanup (signal=false)'
        'uses real command outcomes for legacy cleanup (signal=true)'
      ) ;;
    demand-only)
      file=src/daemon/launchd.test.ts
      names=('uses the staged demand-only command on the next restart' 'settles restart after kickstart failure (demand-only, Operation not permitted, preserve=true)') ;;
    recovery)
      file=src/infra/update-managed-service-handoff-native-lifecycle.test.ts
      names=('restores launchd synchronously outside the configured service') ;;
  esac
  pattern=$(python3 -IB -c 'import sys; print("(^| )("+"|".join("".join("\\"+c if c in r"\.^$|?*+()[]{}" else c for c in name) for name in sys.argv[1:])+")$")' "${names[@]}")
  sources=("$file")
  if [[ $suite == recovery ]]; then
    sources=(src/infra/update-managed-service-handoff-boundary.test-support.ts src/infra/update-managed-service-handoff-command.test-support.ts "$file")
  fi
  source_limits=()
  for source in "${sources[@]}"; do source_limits+=("$source:$(git cat-file blob "$tree:$source" | wc -l | tr -d ' ')"); done
  receipt="/tmp/$suite.json"
  test_rc=0
  "${offline[@]}" env TMPDIR=/home/node/t pnpm test "$file" --maxWorkers=1 --testNamePattern="$pattern" --reporter=json --outputFile="$receipt" </dev/null >/dev/null 2>&1 || test_rc=$?
  if [[ $test_rc != 0 ]]; then printf 'NOT PASSED suite=%s exit=%d\n' "$suite" "$test_rc"; failed=1; fi
  timeout 20 "${offline[@]}" /bin/cat "$receipt" </dev/null 2>/dev/null | python3 -IB -c '
import json, sys
data=sys.stdin.buffer.read(1048577); assert len(data)<=1048576
report=json.loads(data); row,=report["testResults"]; assert row["name"]=="/home/node/repo/"+sys.argv[1]
items=[case for case in row["assertionResults"] if case["status"] not in ("skipped","pending","todo","disabled")]
import re
sources=[entry.rsplit(":",1) for entry in sys.argv[2].split()]; assert 1<=len(sources)<=3 and all(0<int(size)<=10000 for path,size in sources)
expected_names=sys.argv[3:]; assert sorted(case["title"] for case in items)==sorted(expected_names)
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
