#!/bin/bash
set -euo pipefail
umask 077
base=3f17289415e23fd525c0c6f6ed43dde3fb704a56
base_tree=891cdac7af78ddb2c2adb7dd49dc94e5eedff2f0
tree=93a061b3a2d93ef95979bdfb8f9866207ccd0a34
transport=b9b814f52740acea83dc053b7e8881136fb881eb1eec268f6702821b2be1991c
canonical=20fefc13c96a2849093d84a77a3e8c256db5e7eba9193e1112f40acdd639a9c4
[[ $(git rev-parse FETCH_HEAD) == "$CONTROL_SHA" && $(git show -s --format=%P "$CONTROL_SHA") == "$base" && $(git rev-parse "$base^{tree}") == "$base_tree" ]]
paths=(.github/proof93/focused.sh .github/proof93/isolate.py .github/proof93/linux-ts.sh .github/proof93/lookup.mjs .github/proof93/source.patch .github/proof93/verify.sh .github/workflows/proof93.yml)
printf 'A\t%s\n' "${paths[@]}" > ../expected
git diff --no-renames --name-status "$base" "$CONTROL_SHA" > ../actual; cmp -s ../expected ../actual
for path in "${paths[@]}"; do [[ $(git ls-tree "$CONTROL_SHA" -- "$path") == '100644 blob '* ]]; done
git cat-file blob "$CONTROL_SHA:.github/proof93/source.patch" > ../transport
[[ $(wc -c < ../transport) == 363557 ]]; printf '%s  ../transport\n' "$transport" | sha256sum --check --status
awk 'length($0)==0 {$0=" "; n++} {print} END{if(n!=82)exit 1}' ../transport > ../canonical
printf '%s  ../canonical\n' "$canonical" | sha256sum --check --status
git read-tree "$base"; git apply --cached --binary --whitespace=error ../canonical
[[ $(git write-tree) == "$tree" ]]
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
    --env HOME=/home/node --env CI=true --env GIT_CONFIG_GLOBAL=/dev/null --env GIT_CONFIG_NOSYSTEM=1 \
    --env PATH=/home/node/bin:/usr/local/bin:/usr/bin:/bin --entrypoint=/bin/sleep "$image" infinity >/dev/null
  [[ $("${engine[@]}" inspect -f '{{.HostConfig.NetworkMode}} {{.HostConfig.Privileged}} {{.HostConfig.ReadonlyRootfs}} {{len .Mounts}}{{range .Mounts}} {{.Type}} {{.Name}} {{.Destination}}{{end}}' "$box") == "$net false true 1 volume $volume /home/node" ]]
  "${engine[@]}" exec "$box" bash -ec '[[ $(id -u) == 1000 && $(uname -m) == x86_64 && $(node -v) == v24.22.1 && ! -S /var/run/docker.sock ]]; grep -Eq "^NoNewPrivs:[[:space:]]+1$" /proc/self/status; grep -Eq "^Seccomp:[[:space:]]+2$" /proc/self/status; grep -Eq "^CapEff:[[:space:]]+0+$" /proc/self/status'
}
start "$seed" bridge
warm=("${engine[@]}" exec -i --workdir /home/node "$seed")
"${warm[@]}" bash -ec 'cd "$HOME"; mkdir repo bin; git -C repo init -q --template=' </dev/null
printf '%s\n' "$base_tree" | git pack-objects --stdout --revs | "${warm[@]}" git -C /home/node/repo index-pack --stdin >/dev/null
[[ $(git cat-file commit "$base" | "${warm[@]}" git -C /home/node/repo hash-object -wt commit --stdin) == "$base" ]]
warm_step() {
  local stage=$1 rc code detail=''
  shift
  "${warm[@]}" "$@" </dev/null >/dev/null 2>&1 && return 0
  rc=$?
  if [[ $stage == pnpm-fetch ]]; then
    for code in ERR_PNPM_TARBALL_INTEGRITY ERR_PNPM_FETCH_401 ERR_PNPM_FETCH_403 ERR_PNPM_FETCH_404 ERR_PNPM_OUTDATED_LOCKFILE ENOSPC; do
      if "${warm[@]}" grep -Fq -- "$code" /tmp/proof-fetch.log </dev/null >/dev/null 2>&1; then detail=" error=$code"; break; fi
    done
  fi
  printf 'BLOCKED fixed-base dependency warmup stage=%s exit=%d%s\n' "$stage" "$rc" "$detail"
  exit 2
}
warm_step base-checkout bash -ec 'cd repo; printf "%s\n" "$1" > .git/shallow; git checkout -q --detach "$1"' -- "$base"
warm_step base-tree bash -ec '[[ $(git -C repo write-tree) == "$1" ]]' -- "$base_tree"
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
warm_step pnpm-fetch bash -ec 'cd repo; umask 077; "$HOME/bin/pnpm" fetch --ignore-scripts --frozen-lockfile --store-dir "$HOME/store" > /tmp/proof-fetch.log 2>&1'
warm_step base-clean git -C repo clean -ffdx
warm_step base-intact git -C repo diff-files --quiet
"${engine[@]}" rm -f "$seed" >/dev/null
start "$testbox" none
offline=("${engine[@]}" exec -i --workdir /home/node/repo "$testbox")
"${offline[@]}" git apply --index --binary --whitespace=error - < ../canonical
[[ $("${offline[@]}" git rev-parse HEAD) == "$base" && $("${offline[@]}" git write-tree) == "$tree" ]]
"${offline[@]}" bash -ec 'git diff-files --quiet; [[ -z $(git ls-files --others) && $(ls /sys/class/net) == lo ]]' </dev/null
"${offline[@]}" pnpm install --offline --frozen-lockfile --store-dir /home/node/store </dev/null >/dev/null 2>&1 || { echo 'BLOCKED offline dependency installation'; exit 2; }
intact() { "${offline[@]}" /bin/bash --noprofile --norc -ec '/usr/bin/git -c core.fsmonitor=false diff-files --quiet && [[ $(/usr/bin/git write-tree) == "$1" && $(/usr/bin/git rev-parse HEAD) == "$2" ]]' -- "$tree" "$base" </dev/null >/dev/null 2>&1; }
intact || { echo 'INCONCLUSIVE tracked state after install'; exit 2; }

for suite in install lifecycle-core; do
  file="src/cli/daemon-cli/$suite.test.ts"
  case "$suite" in
    install) names=('passes stopped replacement custody without dropping the runtime pin fence' 'refuses an imported stopped replacement on another platform');;
    lifecycle-core) names=('reports whether a captured stop unloaded the job: true' 'reports whether a captured stop unloaded the job: false' 'refuses a captured stop with missing receipt' 'refuses a captured stop with occupied label');;
  esac
  pattern=$(IFS='|'; printf '(^| )(%s)$' "${names[*]}")
  receipt="/tmp/$suite.json"
  "${offline[@]}" pnpm test "$file" --maxWorkers=1 --testNamePattern="$pattern" --reporter=json --outputFile="$receipt" </dev/null >/dev/null 2>&1 || { echo "NOT PASSED $suite"; exit 1; }
  timeout 20 "${offline[@]}" /bin/cat "$receipt" </dev/null 2>/dev/null | python3 -IB -c '
import json, sys
data=sys.stdin.buffer.read(1048577); assert len(data)<=1048576
report=json.loads(data); row,=report["testResults"]; assert report["success"] is True and row["status"]=="passed" and row["name"]=="/home/node/repo/"+sys.argv[1]
items=[case for case in row["assertionResults"] if case["status"] not in ("skipped","pending","todo","disabled")]
assert all(case["status"]=="passed" for case in items) and sorted(case["title"] for case in items)==sorted(sys.argv[2:])
' "$file" "${names[@]}" 2>/dev/null || { echo "INCONCLUSIVE $suite receipt"; exit 2; }
  printf 'LINUX_MOCKED_TS suite=%s passed=%d\n' "$suite" "${#names[@]}"
done
intact || { echo 'INCONCLUSIVE tracked state after tests'; exit 2; }
