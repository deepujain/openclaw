#!/bin/bash
set -euo pipefail
umask 077
base=452057d41352d04b82dadec2944bc353fa5e6889
base_tree=6fab4ffa10d896d82c1758e791d9ecfb19f50aee
tree=2fc2891f0ebeffb30a63bbc6730e0ac2875f9175
transport=ac2a3ca4eccc7cc1ee70d107eb7bbcafdefc0969c48c327b45673f7348f17bf1
canonical=0156f5eade4a15aa69c93ad9aff79e8304f0e863af38b54b299788381aad5b55
[[ $(git rev-parse FETCH_HEAD) == "$CONTROL_SHA" && $(git show -s --format=%P "$CONTROL_SHA") == "$base" && $(git rev-parse "$base^{tree}") == "$base_tree" ]]
paths=(.github/proof93/linux-ts.sh .github/proof93/source.patch .github/workflows/proof93.yml)
printf 'A\t%s\n' "${paths[@]}" > ../expected
git diff --no-renames --name-status "$base" "$CONTROL_SHA" > ../actual; cmp -s ../expected ../actual
for path in "${paths[@]}"; do [[ $(git ls-tree "$CONTROL_SHA" -- "$path") == '100644 blob '* ]]; done
git cat-file blob "$CONTROL_SHA:.github/proof93/source.patch" > ../transport
[[ $(wc -c < ../transport) == 401421 ]]; printf '%s  ../transport\n' "$transport" | sha256sum --check --status
awk 'length($0)==0 {$0=" "; n++} {print} END{if(n!=90)exit 1}' ../transport > ../canonical
printf '%s  ../canonical\n' "$canonical" | sha256sum --check --status
git read-tree "$base"; git apply --cached --binary --whitespace=error ../canonical
[[ $(git write-tree) == "$tree" ]]
git diff --quiet "$base" "$tree" -- ':(glob)**/package.json' pnpm-lock.yaml pnpm-workspace.yaml .npmrc patches ':(glob)**/.pnpmfile.*'
git -c diff.suppressBlankEmpty=false diff --no-color --binary --full-index --no-renames --no-ext-diff --no-textconv "$base" "$tree" | cmp -s ../canonical -
printf 'BOUND control=%s parent=%s tree=%s transport=%s canonical=%s\n' "$CONTROL_SHA" "$base" "$tree" "$transport" "$canonical"

image='docker.io/library/node:24.22.1-trixie@sha256:e8bc2eedd0e82fb45a4d9a68aff03d1fbe478fc5794a67d7dc06b72a2caaa2ec'
engine=(/usr/bin/docker --host=unix:///var/run/docker.sock)
# Exercise only the portable replacement routine. Service operations and the
# previous build's compatibility verdict are injected and never touch launchd.
portable_swift_rollback() {
  local swift_image='docker.io/library/swift:6.2.3-noble@sha256:976e1f9747d050142343d6ca90400cf11e08cef7e204af06a8d23a342831eb60'
  local owner=apps/macos/Sources/OpenClaw/StaleGatewayServiceReplacement.swift
  local src=../rollback-src
  mkdir -p "$src/base" "$src/head" || return 2
  git cat-file blob "$base:$owner" > "$src/base.original" || return 2
  git cat-file blob "$tree:$owner" > "$src/head.original" || return 2
  python3 -IB - "$src" <<'PY' || return 2
import hashlib
import pathlib
import sys
src = pathlib.Path(sys.argv[1])
error = "Invalid client identity requires explicit repair; startup preserved it."
for revision in ("base", "head"):
    original = (src / (revision + ".original")).read_bytes()
    begin = b"@MainActor\nstruct StaleGatewayServiceReplacement {"
    end = b"    /// Replacing the service moves"
    assert original.count(begin) == original.count(end) == 1
    excerpt = original[original.index(begin):original.index(end)]
    assert excerpt.count(b"    func run(prepareCredentials:") == 1
    (src / revision / "Owner.swift").write_bytes(b"import Foundation\n" + excerpt + b"}\n")
    print("ROLLBACK_SOURCE %s excerpt_sha256=%s" % (revision, hashlib.sha256(excerpt).hexdigest()), flush=True)
    is_base = revision == "base"
    stop_result = "nil" if is_base else ".init(ok: true, unloadedByThisStop: true, wasRunning: true)"
    extra = "" if is_base else """,
            canRestore: { compatibilityChecks.append(schema); return schema == 36 },
            credentialTarget: .init(entrypoint: "/fixture/cli", registrationHome: URL(fileURLWithPath: "/fixture"), definition: "fixture")"""
    invocation = "_ = try await replacement.run {" if is_base else "try await replacement.run { _ in"
    expected = "true" if is_base else "schema == 36"
    checked = "[]" if is_base else "[schema]"
    fixture = """import Foundation
import Glibc
struct GatewayHostingError: Error { let message: String }
enum CLIInstaller { struct DoctorProcessesUnsettled: Error {} }
@main struct RollbackCase {
    @MainActor static func main() async {
        guard CommandLine.arguments.count == 2, let target = Int(CommandLine.arguments[1]),
              [36, 41].contains(target) else { exit(1) }
        var schema = 36
        var running = true
        var actions = [String]()
        var compatibilityChecks = [Int]()
        var observedError = false
        let refusal = "REFUSAL"
        let replacement = StaleGatewayServiceReplacement(
            stop: { running = false; actions.append("stop"); return STOP_RESULT },
            restore: { running = true; actions.append("restore") },
            install: { actions.append("install"); return nil }EXTRA)
        do {
            INVOCATION
                schema = target
                throw GatewayHostingError(message: refusal)
            }
        } catch let error as GatewayHostingError {
            observedError = error.message == refusal
        } catch { exit(2) }
        let shouldRestore = EXPECTED
        guard observedError, schema == target, running == shouldRestore,
              actions == (shouldRestore ? ["stop", "restore"] : ["stop"]),
              compatibilityChecks == CHECKED else { exit(3) }
        print("schema=\\(schema) actions=\\(actions.joined(separator: ","))")
    }
}
"""
    for key, value in [("REFUSAL", error), ("STOP_RESULT", stop_result), ("EXTRA", extra),
                       ("INVOCATION", invocation), ("EXPECTED", expected), ("CHECKED", checked)]:
        fixture = fixture.replace(key, value)
    (src / revision / "Case.swift").write_text(fixture)
PY
  "${engine[@]}" pull --quiet --platform=linux/amd64 "$swift_image" >/dev/null || return 2
  [[ $("${engine[@]}" image inspect --format '{{.Os}}/{{.Architecture}}' "$swift_image") == linux/amd64 ]] || return 2
  # No binds, shared volumes, writable root, container network, or inherited
  # credentials. Source and fixtures enter through stdin, after image pull.
  tar -C "$src" -cf - base head | timeout 240 "${engine[@]}" run --rm -i --pull=never --platform=linux/amd64 \
    --network=none --ipc=private --read-only --user=65532:65532 --cap-drop=ALL --security-opt=no-new-privileges \
    --memory=2g --memory-swap=2g --cpus=2 --pids-limit=128 --log-driver=none \
    --tmpfs /proof:rw,exec,nosuid,nodev,mode=1777,size=384m --tmpfs /tmp:rw,nosuid,nodev,mode=1777,size=256m \
    --env HOME=/proof --env TMPDIR=/tmp --entrypoint=/bin/bash "$swift_image" --noprofile --norc -eu -o pipefail -c '
      umask 077
      [[ $(id -u) == 65532 && $(uname -m) == x86_64 && $(ls /sys/class/net) == lo && ! -S /var/run/docker.sock ]]
      grep -Eq "^NoNewPrivs:[[:space:]]+1$" /proc/self/status
      grep -Eq "^Seccomp:[[:space:]]+2$" /proc/self/status
      grep -Eq "^CapEff:[[:space:]]+0+$" /proc/self/status
      cd /proof
      tar --no-same-owner -xf -
      compiler=$(command -v swiftc)
      [[ $compiler == /usr/* ]]
      [[ $(swiftc --version) == *"Swift version 6.2.3"* ]]
      for rev in base head; do
        env -i PATH=/usr/local/bin:/usr/bin:/bin HOME=/proof TMPDIR=/tmp "$compiler" -parse-as-library -module-cache-path /proof/cache \
          "$rev/Owner.swift" "$rev/Case.swift" -o "$rev/check" > /tmp/compiler.log 2>&1 || exit 11
      done
      for cell in base:41:stop,restore head:41:stop head:36:stop,restore; do
        IFS=: read -r rev schema actions <<< "$cell"
        env -i PATH=/usr/bin:/bin HOME=/proof TMPDIR=/tmp "$rev/check" "$schema" > /tmp/result 2>/dev/null || exit 12
        printf "schema=%s actions=%s\n" "$schema" "$actions" | cmp -s - /tmp/result || exit 13
      done
    ' >/dev/null 2>&1 || return $?
  echo 'PORTABLE_ROLLBACK base schema=36->41 invalid-identity actions=stop,restore'
  echo 'PORTABLE_ROLLBACK candidate schema=36->41 invalid-identity actions=stop'
  echo 'PORTABLE_ROLLBACK candidate schema=36 compatible invalid-identity actions=stop,restore'
}


rollback_failed=0
portable_swift_rollback || { rc=$?; printf 'INCONCLUSIVE portable Swift rollback exit=%d\n' "$rc"; rollback_failed=1; }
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
old_base=e8d0b8cae1a8ba95f3a9575157bcca3128c07a75
old_base_tree=08e6f94d562cd4a5599bc92095dfe6d197fbf28a
git merge-base --is-ancestor "$old_base" "$base"
[[ $(git rev-list --count "$old_base..$base") == 8 && $(git rev-parse "$old_base^{tree}") == "$old_base_tree" ]]
printf '%s\n' "$base_tree" "$old_base_tree" | git pack-objects --stdout --revs | "${offline[@]}" git index-pack --stdin >/dev/null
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

cat > ../verify.py <<'PY'
import collections
import hashlib
import json
import re
import sys

path, suite, max_line = sys.argv[1:4]
expected_executed = ["stops only the captured app definition: matching", "stops only the captured app definition: matching wrapped", "stops only the captured app definition: other executable", "stops only the captured app definition: other label", "stops only the captured app definition: changed plist", "stops only the captured app definition: changed environment", "stops only the captured app definition: changed wrapper", "stops only the captured app definition: plist-only wrapped digest", "stops only the captured app definition: absent", "does not mistake a co-located Gateway port for the node-host port during restart", "parses the LaunchAgent enabled override for other.service", "parses the LaunchAgent enabled override for ai.openclaw.gateway", "fails closed when the enabled state cannot be read", "fails closed when the loaded state cannot be read", "reports installed but unloaded", "reports missing GUI session", "reports unexpected inspection failure", "reports missing job and plist", "reports system ownership even with a loaded user job", "discovers stale OpenClaw updater jobs from launchctl list", "does not park an external LaunchAgent", "allows external install with inherited service markers", "allows external uninstall with inherited service markers", "restarts with a Gateway ancestor", "restarts with an external caller", "restarts with a service PID matching the host PID", "restarts with a service PID matching the host parent PID", "refuses stop with a Gateway ancestor (disable: false)", "refuses stop with a Gateway ancestor (disable: true)", "parks without env markers when the Gateway is an ancestor", "refuses install without env markers with a Gateway ancestor", "refuses uninstall without env markers with a Gateway ancestor", "refuses legacy Gateway install after probing target first", "surfaces synchronous detached handoff failures", "surfaces asynchronous detached handoff failures", "refuses install before mutation with inside service membership", "refuses install before mutation with unknown service membership", "re-enables the LaunchAgent when the maintenance handoff cannot spawn", "hands plist reload off when current LaunchAgent needs rewritten paths"]
expected_skipped = ["bounds the runtime read by the supplied deadline when launchctl blocks", "bounds the enabled read by the supplied deadline when launchctl blocks", "discovers only confirmed stale jobs: profile commands require an OpenClaw update command", "discovers only confirmed stale jobs: generated environment marker confirms an updater", "discovers only confirmed stale jobs: scanner marker cannot confirm a different job", "discovers only confirmed stale jobs: current gateway labels cannot become stale update jobs", "disarms only confirmed updater jobs: native label", "disarms only confirmed updater jobs: configured updater", "disarms only confirmed updater jobs: gateway profile", "disarms only confirmed updater jobs: gateway marker", "disarms only confirmed updater jobs: profile Node command", "disarms only confirmed updater jobs: native handoff marker", "disarms only confirmed updater jobs: unconfirmed configured handoff", "disarms only confirmed updater jobs: confirmed configured handoff", "disarms only confirmed updater jobs: unconfirmed profile gateway"]
size_limit = 2 * 1024 * 1024
raw = sys.stdin.buffer.read(size_limit + 1)
assert len(raw) <= size_limit
report = json.loads(raw)
row, = report["testResults"]
assert row["name"] == "/home/node/repo/" + path
cases = row["assertionResults"]
assert isinstance(cases, list) and 0 < len(cases) <= 2000
if suite == "membership":
    assert len(cases) <= len(expected_executed) + len(expected_skipped)
statuses = collections.Counter(case["status"] for case in cases)
inactive = {"skipped", "pending", "todo", "disabled"}
assert set(statuses) <= inactive | {"passed", "failed"}
assert all(isinstance(case["title"], str) for case in cases)
def membership_title(raw):
    for name in expected_executed + expected_skipped:
        if raw == name:
            return name, name
        # Vitest limits the interpolated $name value, independently of the title.
        prefix = "discovers only confirmed stale jobs: "
        if name.startswith(prefix):
            value = name.removeprefix(prefix)
            if len(value) > 40 and raw == prefix + value[:39] + "…":
                return name, raw
    prefix = "parses the LaunchAgent enabled override "
    if raw.startswith(prefix):
        labels = [label for label in ("other.service", "ai.openclaw.gateway") if label in raw]
        if len(labels) == 1:
            return prefix + "for " + labels[0], prefix + "for " + labels[0]
    return None, None
seen = {}
red = False
reported_failures = 0
for index, case in enumerate(cases, 1):
    title, status = case["title"], case["status"]
    if suite == "membership":
        canonical, display = membership_title(title)
        if canonical is None or canonical in seen:
            print("UNRESOLVED membership index=%d title_sha256=%s status=%s" %
                  (index, hashlib.sha256(title.encode()).hexdigest(), status), flush=True)
            red = True
        else:
            seen[canonical] = status
            print("MEMBERSHIP %s %s" % (status, display), flush=True)
    if status != "failed":
        continue
    red = True
    messages = case.get("failureMessages", [])
    assert isinstance(messages, list) and all(isinstance(m, str) for m in messages)
    labels = ("AssertionError", "ENOENT", "EACCES", "timeout", "plutil", "launchctl",
              "does not match the service captured by the app", "Runtime pin migration pending",
              "runtime pin", "expected", "unhandled")
    classification = [label for label in labels if any(label in m for m in messages)]
    location = re.compile(re.escape(path) + r":([0-9]{1,5}):[0-9]{1,5}\b")
    line = next((int(n) for m in messages for n in location.findall(m) if 1 <= int(n) <= int(max_line)), 0)
    # Product output stays inside the offline runner. Report bounded, allowlisted diagnostics only.
    if reported_failures < 8:
        reported_failures += 1
        print("FAILED %s case=%d line=%d signals=%s" %
              (suite, index, line, ",".join(classification) or "unclassified"), flush=True)
if suite == "membership":
    red |= set(seen) != set(expected_executed + expected_skipped)
    red |= any(seen.get(name) != "passed" for name in expected_executed)
    red |= any(seen.get(name) not in {"skipped", "pending"} for name in expected_skipped)
for needed in sys.argv[4:]:
    observed = [case["status"] for case in cases if case["title"] == needed]
    red |= observed != ["passed"]
    if suite == "gateway-restart":
        print("GATEWAY_RESTART %s %s" % (observed[0] if len(observed) == 1 else "unresolved", needed), flush=True)
if suite == "native-plist":
    # Entire suite is macOS-only. This row records collection and cannot prove a Mac assertion.
    red |= any(state not in inactive for state in statuses)
    print("LINUX_NOT_EXERCISED native-plist collected=%d" % len(cases), flush=True)
else:
    red |= statuses["passed"] == 0 or row["status"] != "passed"
red |= report["success"] is not True
print("STRUCTURED suite=%s passed=%d failed=%d skipped=%d" %
      (suite, statuses["passed"], statuses["failed"], sum(statuses[k] for k in inactive)), flush=True)
sys.exit(3 if red else 0)
PY
# Assert the old and revised behavior with the same regression test.
regression_pair() {
  local previous=1eb6573458cab394d5fdd215e73e911d0466b027 replay=e353ce9cd4c43cce09b3b6354b564d03d3a313a1 file=src/cli/run-main-service-installation.test.ts
  local restore_paths=(config/test-lines-allocations/203065-mac-service-replacement.txt src/cli/run-main-service-installation.test.ts src/cli/run-main-service-installation.ts .agents/skills/telegram-e2e-userbot/scripts/triage-mock-openai.mjs config/knip.config.ts docs/gateway/protocol/transport.md extensions/qa-lab/src/providers/mock-openai/mock-openai-assistant-text.ts packages/gateway-client/src/session-projection-run-event.ts packages/gateway-client/src/session-projection.ts scripts/perf/tool-result-lifecycle-measure.ts src/agents/code-mode.bridge.lifecycle.test-support.ts src/agents/tool-search-json.ts src/agents/tool-search-transcript.test.ts src/agents/tool-search-transcript.ts src/agents/tools/tool-results.ts src/gateway/chat-abort.history-budget.test.ts src/gateway/chat-history-budget.ts src/gateway/chat-inflight-snapshot.runtime.ts src/gateway/chat-inflight-snapshot.ts src/gateway/gateway-plugin-forked-turn.test-support.ts src/gateway/github-pr-workspace-refresh.test.ts src/gateway/server-broadcast-live-text.ts src/gateway/server-broadcast.live-text.test.ts src/gateway/server-broadcast.ts src/gateway/server-chat-state.ts src/gateway/server-chat-transcript-publication.ts src/gateway/server-methods/chat-history-handler.test.ts src/gateway/server-methods/chat-history-handler.ts src/gateway/server-methods/chat-history-recovery.test.ts src/gateway/server-methods/chat-history-recovery.ts src/gateway/server-methods/model-discovery-policy.test.ts src/gateway/server-methods/models-list-result.runtime-choices.test.ts src/gateway/server-methods/shared-types.ts src/gateway/server-request-context.ts src/trajectory/runtime.test.ts test/e2e/qa-lab/runtime/channel-progress-presentation.e2e.test.ts ui/src/lib/snapshot-json.ts ui/src/pages/chat/chat-gateway.ts ui/src/pages/chat/chat-history-hydration.ts ui/src/pages/chat/chat-history-live-stream.ts ui/src/pages/chat/chat-history-progress.ts ui/src/pages/chat/chat-history-snapshot.ts ui/src/pages/chat/chat-history-stream.ts ui/src/pages/chat/chat-history.inflight.test-support.ts ui/src/pages/chat/chat-history.inflight.test.ts ui/src/pages/chat/chat-live-events.runtime.ts ui/src/pages/chat/chat-pane-header-layout.ts ui/src/pages/chat/components/chat-details-observers.tsx ui/src/pages/chat/components/chat-details-people-data.ts ui/src/pages/chat/components/chat-details-session.test.ts ui/src/pages/chat/components/chat-details-session.tsx ui/src/pages/chat/components/chat-details-types.ts ui/src/pages/chat/session-details-snapshot-schema.ts ui/src/pages/chat/session-snapshot-record.ts)
  local updated_tests=(src/cli/run-main-service-installation.test.ts)
  local test_titles=('refuses Doctor on reload during Bun verification' 'refuses Doctor on environment edit during Bun verification')
  local title_filter rc cell sha count report
  title_filter=$(python3 -IB -c 'import re,sys; print("(^| )("+"|".join(map(re.escape,sys.argv[1:]))+")$")' "${test_titles[@]}") || return 2
  base64 --decode > ../pre-fix.patch <<'PATCH_BYTES' || return 2
ZGlmZiAtLWdpdCBhL2NvbmZpZy90ZXN0LWxpbmVzLWFsbG9jYXRpb25zLzIwMzA2NS1tYWMtc2Vy
dmljZS1yZXBsYWNlbWVudC50eHQgYi9jb25maWcvdGVzdC1saW5lcy1hbGxvY2F0aW9ucy8yMDMw
NjUtbWFjLXNlcnZpY2UtcmVwbGFjZW1lbnQudHh0CmluZGV4IDU3MWM0Mzc4ZjE4NWVjZDE2NjYw
MTE3NTljMjEyZjAxNTRiM2NmYzYuLmE0ODkwY2U1N2ZlZDI2ZjgyMzc1MTk5MzFjNDg5MmI4ZDMy
M2QyNDkgMTAwNjQ0Ci0tLSBhL2NvbmZpZy90ZXN0LWxpbmVzLWFsbG9jYXRpb25zLzIwMzA2NS1t
YWMtc2VydmljZS1yZXBsYWNlbWVudC50eHQKKysrIGIvY29uZmlnL3Rlc3QtbGluZXMtYWxsb2Nh
dGlvbnMvMjAzMDY1LW1hYy1zZXJ2aWNlLXJlcGxhY2VtZW50LnR4dApAQCAtMSArMSBAQAotNzc0
Cis3MDAKZGlmZiAtLWdpdCBhL3NyYy9jbGkvcnVuLW1haW4tc2VydmljZS1pbnN0YWxsYXRpb24u
dGVzdC50cyBiL3NyYy9jbGkvcnVuLW1haW4tc2VydmljZS1pbnN0YWxsYXRpb24udGVzdC50cwpp
bmRleCBmZWE5YzRhNGY0YjkxY2VmNTdiMWQ3YmZmZDUzYzljNjM5YzMzNjJhLi45MDc1Yzc3Yjkw
OTI5MGJlYTEzOTU5ZDFlYmU0NzI0MTQ2NWI3ZmNjIDEwMDY0NAotLS0gYS9zcmMvY2xpL3J1bi1t
YWluLXNlcnZpY2UtaW5zdGFsbGF0aW9uLnRlc3QudHMKKysrIGIvc3JjL2NsaS9ydW4tbWFpbi1z
ZXJ2aWNlLWluc3RhbGxhdGlvbi50ZXN0LnRzCkBAIC0xNywyMSArMTcsMTggQEAgaW1wb3J0IHsK
IH0gZnJvbSAiLi4vZGFlbW9uL2xhdW5jaGQtc2VydmljZS1maWxlcy5qcyI7CiBpbXBvcnQgKiBh
cyBsYXVuY2hkU3lzdGVtIGZyb20gIi4uL2RhZW1vbi9sYXVuY2hkLXN5c3RlbS5qcyI7CiBpbXBv
cnQgeyBidWlsZFRhc2tTY3JpcHQgfSBmcm9tICIuLi9kYWVtb24vc2NodGFza3MtbGF5b3V0Lmpz
IjsKLWltcG9ydCAqIGFzIGNyeXB0b0RpZ2VzdCBmcm9tICIuLi9pbmZyYS9jcnlwdG8tZGlnZXN0
LmpzIjsKIGltcG9ydCB7IGxvYWRHbG9iYWxSdW50aW1lRG90RW52RmlsZXMsIGxvYWRXb3Jrc3Bh
Y2VEb3RFbnZGaWxlIH0gZnJvbSAiLi4vaW5mcmEvZG90ZW52LmpzIjsKIGltcG9ydCB7IHdpdGhH
YXRld2F5U2VydmljZUluc3RhbGxhdGlvbiB9IGZyb20gIi4uL2luZnJhL2dhdGV3YXktc2Vydmlj
ZS1pbnN0YWxsYXRpb24tY29udGV4dC5qcyI7CiBpbXBvcnQgKiBhcyBvcGVuQ2xhd1Jvb3QgZnJv
bSAiLi4vaW5mcmEvb3BlbmNsYXctcm9vdC5qcyI7CiBpbXBvcnQgeyByZXNvbHZlUnVudGltZVdv
cmtlckFyZ3YsIHJlc29sdmVSdW50aW1lV29ya2VyVXJsIH0gZnJvbSAiLi4vaW5mcmEvcnVudGlt
ZS13b3JrZXItdXJsLmpzIjsKIGltcG9ydCAqIGFzIGV4ZWMgZnJvbSAiLi4vcHJvY2Vzcy9leGVj
LmpzIjsKIGltcG9ydCB7IGFzc2VydEdhdGV3YXlTZXJ2aWNlU2NoZW1hTWlncmF0aW9uQWxsb3dl
ZCB9IGZyb20gIi4uL3N0YXRlL29wZW5jbGF3LXN0YXRlLXNlcnZpY2UtaW5zdGFsbGF0aW9uLmpz
IjsKLWltcG9ydCB7IHdpdGhFbnZBc3luYyB9IGZyb20gIi4uL3Rlc3QtdXRpbHMvZW52LmpzIjsK
IGltcG9ydCB7IHJlc29sdmVUZXN0Tm9kZUV4ZWNQYXRoIH0gZnJvbSAiLi4vdGVzdC11dGlscy9u
b2RlLXByb2Nlc3MuanMiOwogaW1wb3J0IHsgd2l0aE1vY2tlZFBsYXRmb3JtIH0gZnJvbSAiLi4v
dGVzdC11dGlscy92aXRlc3Qtc3BpZXMuanMiOwogaW1wb3J0IHsgY2xpU2VydmljZUluc3BlY3Rp
b25JbXBvcnRFbnRyeXBvaW50IH0gZnJvbSAiLi9jbGktZW50cnlwb2ludC50ZXN0LXN1cHBvcnQu
anMiOwogaW1wb3J0IHsgZm9ybWF0Q2xpUHJvY2Vzc0ZhaWx1cmUsIHJ1bkNsaVByb2Nlc3NDaGls
ZCB9IGZyb20gIi4vY2xpLXByb2Nlc3MtY2hpbGQudGVzdC1oZWxwZXJzLmpzIjsKIGltcG9ydCB7
CiAgIGluc3BlY3RDbGlHYXRld2F5U2VydmljZUluc3RhbGxhdGlvbiwKLSAgcHJlcGFyZUNsaVNl
cnZpY2VJbnN0YWxsYXRpb24sCiAgIFJlcGxhY2VtZW50RG9jdG9yVGFyZ2V0RXJyb3IsCiB9IGZy
b20gIi4vcnVuLW1haW4tc2VydmljZS1pbnN0YWxsYXRpb24uanMiOwogCkBAIC0yODAsMTE5ICsy
NzcsNTAgQEAgaXQoInJlZnVzZXMgcmVwbGFjZW1lbnQgYmVmb3JlIERvY3RvciBydW5zIGlmIHRo
ZSBjYXB0dXJlZCBwbGlzdCBpcyBtaXNzaW5nLCBjaGEKICAgfSk7CiB9KTsKIAotYXN5bmMgZnVu
Y3Rpb24gY3JlYXRlRG9jdG9yU2lkZWNhckZpeHR1cmUod3JhcHBlZDogYm9vbGVhbikgewotICBj
b25zdCBob21lID0gZGlycy5tYWtlKCJkb2N0b3Itc2lkZWNhci0iKTsKLSAgY29uc3QgbGFiZWwg
PSAiYWkub3BlbmNsYXcucmVwbGFjZW1lbnQtdGVzdCI7Ci0gIGNvbnN0IGVudiA9IHsgSE9NRTog
aG9tZSwgT1BFTkNMQVdfU1RBVEVfRElSOiBob21lLCBPUEVOQ0xBV19MQVVOQ0hEX0xBQkVMOiBs
YWJlbCB9OwotICBjb25zdCBwbGlzdCA9IHJlc29sdmVMYXVuY2hBZ2VudFBsaXN0UGF0aChlbnYp
OwotICBjb25zdCB7IGV4cGVjdGVkRW52aXJvbm1lbnRGaWxlUGF0aDogZXhwb3J0cywgZXhwZWN0
ZWRFbnZpcm9ubWVudFdyYXBwZXJQYXRoOiB3cmFwcGVyIH0gPQotICAgIHJlc29sdmVMYXVuY2hB
Z2VudEVudmlyb25tZW50UmVhZE9wdGlvbnMoZW52LCBsYWJlbCk7Ci0gIGNvbnN0IHJ1bnRpbWUg
PSBwYXRoLmpvaW4oaG9tZSwgIi5vcGVuY2xhdy9ydW50aW1lIik7Ci0gIGNvbnN0IHsgY2xpOiBl
bnRyeSwgcm9vdCwgYnVuIH0gPSBhd2FpdCB3cml0ZURvY3RvckJ1aWxkKHJ1bnRpbWUsICJvbGQi
KTsKLSAgY29uc3QgZXhlY3V0YWJsZSA9IHdyYXBwZWQgPyBwYXRoLmpvaW4ocnVudGltZSwgInNl
cnZpY2UvYnVuIikgOiBidW47Ci0gIGNvbnN0IGFyZ3MgPSBbZXhlY3V0YWJsZSwgIi0tbm8taW5z
dGFsbCIsIGVudHJ5LCAiZ2F0ZXdheSJdOwotICBhd2FpdCBmcy5ta2RpcihwYXRoLmRpcm5hbWUo
ZXhwb3J0cyksIHsgcmVjdXJzaXZlOiB0cnVlIH0pOwotICBjb25zdCBvcmlnaW5hbEVudiA9ICJl
eHBvcnQgU0FNUExFPSdvcmlnaW5hbCdcbiI7Ci0gIGF3YWl0IGZzLndyaXRlRmlsZShleHBvcnRz
LCBvcmlnaW5hbEVudik7Ci0gIGlmICh3cmFwcGVkKSB7Ci0gICAgYXdhaXQgZnMubWtkaXIocGF0
aC5kaXJuYW1lKGV4ZWN1dGFibGUpKTsKLSAgICBhd2FpdCBmcy5jb3B5RmlsZShidW4sIGV4ZWN1
dGFibGUpOwotICAgIGF3YWl0IGZzLndyaXRlRmlsZSh3cmFwcGVyLCBidWlsZExhdW5jaEFnZW50
RW52aXJvbm1lbnRXcmFwcGVyKCkpOwotICAgIGFyZ3MudW5zaGlmdCgiL2Jpbi9zaCIsIHdyYXBw
ZXIsIGV4cG9ydHMpOwotICB9Ci0gIGF3YWl0IHdyaXRlRG9jdG9yUGxpc3QocGxpc3QsIGxhYmVs
LCBhcmdzKTsKLSAgY29uc3QgeyBwbGlzdERpZ2VzdCwgcmVwbGFjZW1lbnREaWdlc3QgfSA9IGF3
YWl0IGNhcHR1cmVUZXN0TGF1bmNoQWdlbnREZWZpbml0aW9uKAotICAgIHBsaXN0LAotICAgIGV4
cG9ydHMsCi0gICAgd3JhcHBlZCA/IHdyYXBwZXIgOiB1bmRlZmluZWQsCi0gICk7Ci0gIGNvbnN0
IGRvbWFpbiA9IHJlc29sdmVMYXVuY2hBZ2VudEd1aURvbWFpbigpOwotICBjb25zdCB1bmxvYWRl
ZCA9IHsKLSAgICBjb2RlOiAxMTMsCi0gICAgdGVybWluYXRpb246ICJleGl0IiBhcyBjb25zdCwK
LSAgICBzdGRvdXQ6ICIiLAotICAgIHN0ZGVycjogYENvdWxkIG5vdCBmaW5kIHNlcnZpY2UgIiR7
bGFiZWx9IiBpbiBkb21haW4gZm9yIHVzZXIgJHtkb21haW4ucmVwbGFjZSgiLyIsICI6ICIpfWAs
Ci0gIH07Ci0gIHZpLnNweU9uKGxhdW5jaGRTeXN0ZW0sICJhc3NlcnROb1N5c3RlbUxhdW5jaERh
ZW1vbk93bmVyc2hpcCIpLm1vY2tSZXNvbHZlZFZhbHVlKHVuZGVmaW5lZCk7Ci0gIGNvbnN0IHBy
aW50ID0gdmkuc3B5T24obmF0aXZlU2VydmljZSwgImV4ZWNGaWxlVXRmOCIpLm1vY2tSZXNvbHZl
ZFZhbHVlKHVubG9hZGVkKTsKLSAgY29uc3QgY2FwdHVyZWRFbnRyeSA9IGF3YWl0IGZzLnJlYWxw
YXRoKGVudHJ5KTsKLSAgY29uc3QgYXJndiA9IFsibm9kZSIsICJvcGVuY2xhdy5tanMiLCAuLi5w
cmVwYXJlXTsKLSAgY29uc3QgaW5oZXJpdGVkRW52ID0geyAuLi5lbnYsIFttYXJrZXJdOiBjYXB0
dXJlZEVudHJ5LCBbZGVmaW5pdGlvbl06IHJlcGxhY2VtZW50RGlnZXN0IH07Ci0gIGNvbnN0IGZp
bGVzID0geyByb290LCBidW4sIGV4ZWN1dGFibGUsIGV4cG9ydHMsIHdyYXBwZXIsIG9yaWdpbmFs
RW52IH07Ci0gIGNvbnN0IGluc3BlY3QgPSAoZGlnZXN0OiBzdHJpbmcpID0+Ci0gICAgaW5zcGVj
dENsaUdhdGV3YXlTZXJ2aWNlSW5zdGFsbGF0aW9uKGVudiwgewotICAgICAgYXJndiwKLSAgICAg
IGluaGVyaXRlZEVudjogeyAuLi5pbmhlcml0ZWRFbnYsIFtkZWZpbml0aW9uXTogZGlnZXN0IH0s
Ci0gICAgfSk7Ci0gIHJldHVybiB7Ci0gICAgZmlsZXMsCi0gICAgZW52LAotICAgIGFyZ3YsCi0g
ICAgaW5oZXJpdGVkRW52LAotICAgIGluc3BlY3QsCi0gICAgcmVwbGFjZW1lbnREaWdlc3QsCi0g
ICAgcGxpc3REaWdlc3QsCi0gICAgcHJpbnQsCi0gICAgdW5sb2FkZWQsCi0gIH07Ci19Ci0KLWl0
LmVhY2goWyJyZWxvYWQiLCAiZW52aXJvbm1lbnQgZWRpdCJdKSgKLSAgInJlZnVzZXMgRG9jdG9y
IG9uICVzIGR1cmluZyBCdW4gdmVyaWZpY2F0aW9uIiwKLSAgYXN5bmMgKGNoYW5nZSkgPT4gewot
ICAgIGF3YWl0IHdpdGhNb2NrZWRQbGF0Zm9ybSgiZGFyd2luIiwgYXN5bmMgKCkgPT4gewotICAg
ICAgY29uc3QgeyBlbnYsIGFyZ3YsIGluaGVyaXRlZEVudiwgZmlsZXMsIHByaW50LCB1bmxvYWRl
ZCB9ID0KLSAgICAgICAgYXdhaXQgY3JlYXRlRG9jdG9yU2lkZWNhckZpeHR1cmUodHJ1ZSk7Ci0g
ICAgICBjb25zdCBoYXNoRmlsZSA9IGNyeXB0b0RpZ2VzdC5zaGEyNTZGaWxlOwotICAgICAgY29u
c3QgaGFzaCA9IHZpLnNweU9uKGNyeXB0b0RpZ2VzdCwgInNoYTI1NkZpbGUiKS5tb2NrSW1wbGVt
ZW50YXRpb24oYXN5bmMgKGZpbGUpID0+IHsKLSAgICAgICAgY29uc3QgZGlnZXN0ID0gYXdhaXQg
aGFzaEZpbGUoZmlsZSk7Ci0gICAgICAgIGlmIChmaWxlID09PSBmaWxlcy5leGVjdXRhYmxlKSB7
Ci0gICAgICAgICAgaWYgKGNoYW5nZSA9PT0gInJlbG9hZCIpIHsKLSAgICAgICAgICAgIHByaW50
Lm1vY2tSZXNvbHZlZFZhbHVlKHsKLSAgICAgICAgICAgICAgLi4udW5sb2FkZWQsCi0gICAgICAg
ICAgICAgIGNvZGU6IDAsCi0gICAgICAgICAgICAgIHN0ZG91dDogInN0YXRlID0gcnVubmluZyIs
Ci0gICAgICAgICAgICAgIHN0ZGVycjogIiIsCi0gICAgICAgICAgICB9KTsKLSAgICAgICAgICB9
IGVsc2UgewotICAgICAgICAgICAgYXdhaXQgZnMuYXBwZW5kRmlsZShmaWxlcy5leHBvcnRzLCAi
ZXhwb3J0IFNBTVBMRT0nZWRpdGVkJ1xuIik7Ci0gICAgICAgICAgfQotICAgICAgICB9Ci0gICAg
ICAgIHJldHVybiBkaWdlc3Q7Ci0gICAgICB9KTsKLSAgICAgIGNvbnN0IHByZXZpb3VzRXhpdENv
ZGUgPSBwcm9jZXNzLmV4aXRDb2RlOwotICAgICAgY29uc3QgZXJyb3IgPSB2aS5zcHlPbihjb25z
b2xlLCAiZXJyb3IiKS5tb2NrSW1wbGVtZW50YXRpb24oKCkgPT4ge30pOwotICAgICAgdHJ5IHsK
LSAgICAgICAgcHJvY2Vzcy5leGl0Q29kZSA9IDA7Ci0gICAgICAgIGNvbnN0IGFkbWl0dGVkID0g
YXdhaXQgd2l0aEVudkFzeW5jKAotICAgICAgICAgIHsgLi4uZW52LCBPUEVOQ0xBV19QUk9GSUxF
OiB1bmRlZmluZWQsIE9QRU5DTEFXX0hPTUU6IHVuZGVmaW5lZCB9LAotICAgICAgICAgICgpID0+
Ci0gICAgICAgICAgICBwcmVwYXJlQ2xpU2VydmljZUluc3RhbGxhdGlvbihhcmd2LCB7Ci0gICAg
ICAgICAgICAgIHNlcnZpY2VJbnN0YWxsYXRpb246IHt9LAotICAgICAgICAgICAgICBydW50aW1l
UmVjb3ZlcnlFbnY6IGluaGVyaXRlZEVudiwKLSAgICAgICAgICAgIH0pLAotICAgICAgICApOwot
ICAgICAgICBleHBlY3QoaGFzaCkudG9IYXZlQmVlbkNhbGxlZFdpdGgoZmlsZXMuZXhlY3V0YWJs
ZSk7Ci0gICAgICAgIGV4cGVjdChhZG1pdHRlZCkudG9CZShmYWxzZSk7Ci0gICAgICAgIGV4cGVj
dChwcm9jZXNzLmV4aXRDb2RlKS50b0JlKDc1KTsKLSAgICAgICAgZXhwZWN0KGVycm9yKS50b0hh
dmVCZWVuQ2FsbGVkV2l0aCgKLSAgICAgICAgICBleHBlY3Quc3RyaW5nQ29udGFpbmluZygKLSAg
ICAgICAgICAgIGNoYW5nZSA9PT0gInJlbG9hZCIgPyAiaXMgYm9vdGVkIG91dCIgOiAiZGVmaW5p
dGlvbiBkb2VzIG5vdCBtYXRjaCIsCi0gICAgICAgICAgKSwKLSAgICAgICAgKTsKLSAgICAgIH0g
ZmluYWxseSB7Ci0gICAgICAgIHByb2Nlc3MuZXhpdENvZGUgPSBwcmV2aW91c0V4aXRDb2RlOwot
ICAgICAgfQotICAgIH0pOwotICB9LAotKTsKLQogaXQuZWFjaChbImlubGluZSIsICJ3cmFwcGVk
Il0pKCJyZWNoZWNrcyAlcyBzaWRlY2FycyBhbmQgcnVudGltZSBmb3IgRG9jdG9yIiwgYXN5bmMg
KGtpbmQpID0+IHsKICAgYXdhaXQgd2l0aE1vY2tlZFBsYXRmb3JtKCJkYXJ3aW4iLCBhc3luYyAo
KSA9PiB7CisgICAgY29uc3QgaG9tZSA9IGRpcnMubWFrZSgiZG9jdG9yLXNpZGVjYXItIik7Cisg
ICAgY29uc3QgbGFiZWwgPSAiYWkub3BlbmNsYXcucmVwbGFjZW1lbnQtdGVzdCI7CisgICAgY29u
c3QgZW52ID0geyBIT01FOiBob21lLCBPUEVOQ0xBV19TVEFURV9ESVI6IGhvbWUsIE9QRU5DTEFX
X0xBVU5DSERfTEFCRUw6IGxhYmVsIH07CisgICAgY29uc3QgcGxpc3QgPSByZXNvbHZlTGF1bmNo
QWdlbnRQbGlzdFBhdGgoZW52KTsKKyAgICBjb25zdCB7IGV4cGVjdGVkRW52aXJvbm1lbnRGaWxl
UGF0aDogZXhwb3J0cywgZXhwZWN0ZWRFbnZpcm9ubWVudFdyYXBwZXJQYXRoOiB3cmFwcGVyIH0g
PQorICAgICAgcmVzb2x2ZUxhdW5jaEFnZW50RW52aXJvbm1lbnRSZWFkT3B0aW9ucyhlbnYsIGxh
YmVsKTsKKyAgICBjb25zdCBydW50aW1lID0gcGF0aC5qb2luKGhvbWUsICIub3BlbmNsYXcvcnVu
dGltZSIpOworICAgIGNvbnN0IHsgY2xpOiBlbnRyeSwgcm9vdCwgYnVuIH0gPSBhd2FpdCB3cml0
ZURvY3RvckJ1aWxkKHJ1bnRpbWUsICJvbGQiKTsKICAgICBjb25zdCB3cmFwcGVkID0ga2luZCA9
PT0gIndyYXBwZWQiOwotICAgIGNvbnN0IHsgZmlsZXMsIGluc3BlY3QsIHJlcGxhY2VtZW50RGln
ZXN0LCBwbGlzdERpZ2VzdCwgcHJpbnQsIHVubG9hZGVkIH0gPQotICAgICAgYXdhaXQgY3JlYXRl
RG9jdG9yU2lkZWNhckZpeHR1cmUod3JhcHBlZCk7Ci0gICAgY29uc3QgeyByb290LCBidW4sIGV4
ZWN1dGFibGUsIGV4cG9ydHMsIHdyYXBwZXIsIG9yaWdpbmFsRW52IH0gPSBmaWxlczsKKyAgICBj
b25zdCBleGVjdXRhYmxlID0gd3JhcHBlZCA/IHBhdGguam9pbihydW50aW1lLCAic2VydmljZS9i
dW4iKSA6IGJ1bjsKKyAgICBjb25zdCBhcmdzID0gW2V4ZWN1dGFibGUsICItLW5vLWluc3RhbGwi
LCBlbnRyeSwgImdhdGV3YXkiXTsKKyAgICBhd2FpdCBmcy5ta2RpcihwYXRoLmRpcm5hbWUoZXhw
b3J0cyksIHsgcmVjdXJzaXZlOiB0cnVlIH0pOworICAgIGNvbnN0IG9yaWdpbmFsRW52ID0gImV4
cG9ydCBTQU1QTEU9J29yaWdpbmFsJ1xuIjsKKyAgICBjb25zdCBvcmlnaW5hbFdyYXBwZXIgPSBi
dWlsZExhdW5jaEFnZW50RW52aXJvbm1lbnRXcmFwcGVyKCk7CisgICAgYXdhaXQgZnMud3JpdGVG
aWxlKGV4cG9ydHMsIG9yaWdpbmFsRW52KTsKKyAgICBpZiAod3JhcHBlZCkgeworICAgICAgYXdh
aXQgZnMubWtkaXIocGF0aC5kaXJuYW1lKGV4ZWN1dGFibGUpKTsKKyAgICAgIGF3YWl0IGZzLmNv
cHlGaWxlKGJ1biwgZXhlY3V0YWJsZSk7CisgICAgICBhd2FpdCBmcy53cml0ZUZpbGUod3JhcHBl
ciwgb3JpZ2luYWxXcmFwcGVyKTsKKyAgICAgIGFyZ3MudW5zaGlmdCgiL2Jpbi9zaCIsIHdyYXBw
ZXIsIGV4cG9ydHMpOworICAgIH0KKyAgICBhd2FpdCB3cml0ZURvY3RvclBsaXN0KHBsaXN0LCBs
YWJlbCwgYXJncyk7CisgICAgY29uc3QgeyBwbGlzdERpZ2VzdCwgcmVwbGFjZW1lbnREaWdlc3Qg
fSA9IGF3YWl0IGNhcHR1cmVUZXN0TGF1bmNoQWdlbnREZWZpbml0aW9uKAorICAgICAgcGxpc3Qs
CisgICAgICBleHBvcnRzLAorICAgICAgd3JhcHBlZCA/IHdyYXBwZXIgOiB1bmRlZmluZWQsCisg
ICAgKTsKKyAgICBjb25zdCBkb21haW4gPSByZXNvbHZlTGF1bmNoQWdlbnRHdWlEb21haW4oKTsK
KyAgICBjb25zdCB1bmxvYWRlZCA9IHsKKyAgICAgIGNvZGU6IDExMywKKyAgICAgIHRlcm1pbmF0
aW9uOiAiZXhpdCIgYXMgY29uc3QsCisgICAgICBzdGRvdXQ6ICIiLAorICAgICAgc3RkZXJyOiBg
Q291bGQgbm90IGZpbmQgc2VydmljZSAiJHtsYWJlbH0iIGluIGRvbWFpbiBmb3IgdXNlciAke2Rv
bWFpbi5yZXBsYWNlKCIvIiwgIjogIil9YCwKKyAgICB9OworICAgIHZpLnNweU9uKGxhdW5jaGRT
eXN0ZW0sICJhc3NlcnROb1N5c3RlbUxhdW5jaERhZW1vbk93bmVyc2hpcCIpLm1vY2tSZXNvbHZl
ZFZhbHVlKHVuZGVmaW5lZCk7CisgICAgY29uc3QgcHJpbnQgPSB2aS5zcHlPbihuYXRpdmVTZXJ2
aWNlLCAiZXhlY0ZpbGVVdGY4IikubW9ja1Jlc29sdmVkVmFsdWUodW5sb2FkZWQpOworICAgIGNv
bnN0IGNhcHR1cmVkRW50cnkgPSBhd2FpdCBmcy5yZWFscGF0aChlbnRyeSk7CisgICAgY29uc3Qg
aW5zcGVjdCA9IChkaWdlc3Q6IHN0cmluZykgPT4KKyAgICAgIGluc3BlY3RDbGlHYXRld2F5U2Vy
dmljZUluc3RhbGxhdGlvbihlbnYsIHsKKyAgICAgICAgYXJndjogWyJub2RlIiwgIm9wZW5jbGF3
Lm1qcyIsIC4uLnByZXBhcmVdLAorICAgICAgICBpbmhlcml0ZWRFbnY6IHsgLi4uZW52LCBbbWFy
a2VyXTogY2FwdHVyZWRFbnRyeSwgW2RlZmluaXRpb25dOiBkaWdlc3QgfSwKKyAgICAgIH0pOwog
ICAgIGF3YWl0IGV4cGVjdChpbnNwZWN0KHJlcGxhY2VtZW50RGlnZXN0KSkucmVzb2x2ZXMudG9C
ZVVuZGVmaW5lZCgpOwogICAgIGZvciAoY29uc3QgdGFyZ2V0IG9mIG5ldyBTZXQoW3Jvb3QsIGJ1
biwgZXhlY3V0YWJsZV0pKSB7CiAgICAgICBwcmludC5tb2NrSW1wbGVtZW50YXRpb25PbmNlKGFz
eW5jICgpID0+IHsKQEAgLTUzOSwxMiArNDY3LDEwIEBAIGl0KCJhZG1pdHMgcmVwbGFjZW1lbnQg
b25seSBmb3IgdGhlIG1hdGNoaW5nIGJvb3RlZC1vdXQgTGF1bmNoQWdlbnQiLCBhc3luYyAoKSA9
CiAgICAgICAgIH0KICAgICAgIH0pOwogICAgICAgaWYgKG91dGNvbWUgPT09ICJhZG1pdHRlZCIp
IHsKLSAgICAgICAgY29uc3QgbGFiZWxDaGVjayA9IFtlbnYuT1BFTkNMQVdfTEFVTkNIRF9MQUJF
TF07Ci0gICAgICAgIGV4cGVjdChjaGVja1N5c3RlbS5tb2NrLmNhbGxzKS50b0VxdWFsKFtsYWJl
bENoZWNrLCBsYWJlbENoZWNrXSk7Ci0gICAgICAgIGNvbnN0IHByaW50VGFyZ2V0ID0gWyIvYmlu
L2xhdW5jaGN0bCIsIFsicHJpbnQiLCB0YXJnZXRdXTsKKyAgICAgICAgZXhwZWN0KGNoZWNrU3lz
dGVtKS50b0hhdmVCZWVuQ2FsbGVkRXhhY3RseU9uY2VXaXRoKGVudi5PUEVOQ0xBV19MQVVOQ0hE
X0xBQkVMKTsKICAgICAgICAgZXhwZWN0CiAgICAgICAgICAgLnNvZnQocHJpbnQubW9jay5jYWxs
cy5tYXAoKFtmaWxlLCBjb21tYW5kQXJnc10pID0+IFtmaWxlLCBjb21tYW5kQXJnc10pKQotICAg
ICAgICAgIC50b0VxdWFsKFtwcmludFRhcmdldCwgcHJpbnRUYXJnZXRdKTsKKyAgICAgICAgICAu
dG9FcXVhbChbWyIvYmluL2xhdW5jaGN0bCIsIFsicHJpbnQiLCB0YXJnZXRdXV0pOwogICAgICAg
ICBmb3IgKGNvbnN0IG1lc3NhZ2Ugb2YgWwogICAgICAgICAgICJTeXN0ZW0gTGF1bmNoRGFlbW9u
IG93bnMgdGhpcyBsYWJlbCIsCiAgICAgICAgICAgIkNhbm5vdCB2ZXJpZnkgc3lzdGVtIG93bmVy
c2hpcCIsCmRpZmYgLS1naXQgYS9zcmMvY2xpL3J1bi1tYWluLXNlcnZpY2UtaW5zdGFsbGF0aW9u
LnRzIGIvc3JjL2NsaS9ydW4tbWFpbi1zZXJ2aWNlLWluc3RhbGxhdGlvbi50cwppbmRleCBkZmRh
YTU0NzYxM2M0NzI5N2ViOTJlYzRjYjNiMmFjM2NlMDY5MWY2Li5jZGFlNDJmMmExZWJmOGQ2NjVm
ZWQ5ZTJiY2UzODY2Y2ZjM2I5N2M1IDEwMDY0NAotLS0gYS9zcmMvY2xpL3J1bi1tYWluLXNlcnZp
Y2UtaW5zdGFsbGF0aW9uLnRzCisrKyBiL3NyYy9jbGkvcnVuLW1haW4tc2VydmljZS1pbnN0YWxs
YXRpb24udHMKQEAgLTE1MCw4ICsxNTAsNiBAQCBhc3luYyBmdW5jdGlvbiBhc3NlcnRSZXBsYWNl
bWVudERvY3RvclRhcmdldCgKICAgfQogICBhd2FpdCBjYXB0dXJlZC5hc3NlcnRBYnNlbnRBbmRD
dXJyZW50KCk7CiAgIGF3YWl0IGluc3RhbGxhdGlvbi5hc3NlcnRSZXBsYWNlbWVudERvY3Rvcklu
c3RhbGxhdGlvbihjb21tYW5kLnByb2dyYW1Bcmd1bWVudHMsIHJlcGxhY2VkLCBlbnYpOwotICAv
LyBDb21wYXJpbmcgdGhlIEJ1biBiaW5hcmllcyBjYW4gb3V0bGl2ZSB0aGUgZWFybGllciBsYXVu
Y2hkIGFuZCBmaWxlIGNoZWNrcy4KLSAgYXdhaXQgY2FwdHVyZWQuYXNzZXJ0QWJzZW50QW5kQ3Vy
cmVudCgpOwogfQogCiBleHBvcnQgYXN5bmMgZnVuY3Rpb24gcHJlcGFyZUNsaVNlcnZpY2VJbnN0
YWxsYXRpb24oCg==
PATCH_BYTES
  printf '%s  ../pre-fix.patch\n' 8999d5b130197e3b66ad54549de0858956f3d2f8ffbd224fbcc26cc0c8848b46 | sha256sum --check --status || return 2
  local base_paths=(.agents/skills/telegram-e2e-userbot/scripts/triage-mock-openai.mjs config/knip.config.ts docs/gateway/protocol/transport.md extensions/qa-lab/src/providers/mock-openai/mock-openai-assistant-text.ts packages/gateway-client/src/session-projection-run-event.ts packages/gateway-client/src/session-projection.ts scripts/perf/tool-result-lifecycle-measure.ts src/agents/code-mode.bridge.lifecycle.test-support.ts src/agents/tool-search-json.ts src/agents/tool-search-transcript.test.ts src/agents/tool-search-transcript.ts src/agents/tools/tool-results.ts src/gateway/chat-abort.history-budget.test.ts src/gateway/chat-history-budget.ts src/gateway/chat-inflight-snapshot.runtime.ts src/gateway/chat-inflight-snapshot.ts src/gateway/gateway-plugin-forked-turn.test-support.ts src/gateway/github-pr-workspace-refresh.test.ts src/gateway/server-broadcast-live-text.ts src/gateway/server-broadcast.live-text.test.ts src/gateway/server-broadcast.ts src/gateway/server-chat-state.ts src/gateway/server-chat-transcript-publication.ts src/gateway/server-methods/chat-history-handler.test.ts src/gateway/server-methods/chat-history-handler.ts src/gateway/server-methods/chat-history-recovery.test.ts src/gateway/server-methods/chat-history-recovery.ts src/gateway/server-methods/model-discovery-policy.test.ts src/gateway/server-methods/models-list-result.runtime-choices.test.ts src/gateway/server-methods/shared-types.ts src/gateway/server-request-context.ts src/trajectory/runtime.test.ts test/e2e/qa-lab/runtime/channel-progress-presentation.e2e.test.ts ui/src/lib/snapshot-json.ts ui/src/pages/chat/chat-gateway.ts ui/src/pages/chat/chat-history-hydration.ts ui/src/pages/chat/chat-history-live-stream.ts ui/src/pages/chat/chat-history-progress.ts ui/src/pages/chat/chat-history-snapshot.ts ui/src/pages/chat/chat-history-stream.ts ui/src/pages/chat/chat-history.inflight.test-support.ts ui/src/pages/chat/chat-history.inflight.test.ts ui/src/pages/chat/chat-live-events.runtime.ts ui/src/pages/chat/chat-pane-header-layout.ts ui/src/pages/chat/components/chat-details-observers.tsx ui/src/pages/chat/components/chat-details-people-data.ts ui/src/pages/chat/components/chat-details-session.test.ts ui/src/pages/chat/components/chat-details-session.tsx ui/src/pages/chat/components/chat-details-types.ts ui/src/pages/chat/session-details-snapshot-schema.ts ui/src/pages/chat/session-snapshot-record.ts)
  "${offline[@]}" git restore --staged --worktree --source="$old_base_tree" -- "${base_paths[@]}" </dev/null || return 2
  "${offline[@]}" git apply --index --binary --whitespace=error - < ../pre-fix.patch || return 2
  [[ $("${offline[@]}" git write-tree </dev/null) == "$previous" ]] || return 2
  "${offline[@]}" git restore --staged --worktree --source="$tree" -- "${updated_tests[@]}" </dev/null || return 2
  [[ $("${offline[@]}" git write-tree </dev/null) == "$replay" ]] || return 2
  for cell in previous revised; do
    if [[ $cell == revised ]]; then
      "${offline[@]}" git diff-files --quiet </dev/null || return 2
      "${offline[@]}" git restore --staged --worktree --source="$tree" -- "${restore_paths[@]}" </dev/null || return 2
      intact || return 2
    fi
    report="/tmp/doctor-hash-$cell.json"
    rc=0
    "${offline[@]}" env TMPDIR=/home/node/t pnpm test "$file" --maxWorkers=1 --testNamePattern="$title_filter" --reporter=json --outputFile="$report" </dev/null >/dev/null 2>&1 || rc=$?
    if [[ $cell == previous && $rc != 1 ]] || [[ $cell == revised && $rc != 0 ]]; then
      printf 'INCONCLUSIVE during-hash case %s exit=%d\n' "$cell" "$rc"; return 2
    fi
    timeout 20 "${offline[@]}" /bin/cat "$report" </dev/null 2>/dev/null | python3 -IB ../hash-case.py "$cell" "$file" "${test_titles[@]}" || return 2
  done
}
cat > ../hash-case.py <<'CASE_PY'
import json
import sys
stage, path, *titles = sys.argv[1:]
assert stage in ('previous', 'revised') and titles
raw = sys.stdin.buffer.read(2 * 1024 * 1024 + 1)
assert len(raw) <= 2 * 1024 * 1024
result = json.loads(raw)
row, = result['testResults']
assert row['name'] == '/home/node/repo/' + path
before = stage == 'previous'
desired = 'failed' if before else 'passed'
assert row['status'] == desired and result['success'] is (not before)
active = [case for case in row['assertionResults'] if case['status'] not in {'pending', 'skipped', 'disabled', 'todo'}]
assert sorted(case['title'] for case in active) == sorted(titles)
for case in active:
    assert case['status'] == desired
    if before:
        messages = case['failureMessages']
        assert isinstance(messages,list) and all(isinstance(entry,str) for entry in messages)
        assert any('expected true to be false' in msg and (path + ':376:') in msg for msg in messages)
print('DURING_HASH %s cases=%d outcome=%s' % (stage, len(active), 'admitted changed target' if before else 'refused changed target'))
CASE_PY
regression_pair || { echo 'INCONCLUSIVE before/after during-hash regression'; exit 2; }
intact || { echo 'INCONCLUSIVE tracked state after regression'; exit 2; }


failed=$rollback_failed
if "${offline[@]}" env TMPDIR=/home/node/t pnpm runtime:scripts:check </dev/null >/dev/null 2>&1; then
  echo "Generated runtime scripts match the pinned tree"
else
  echo "FAILED runtime:scripts:check"; failed=1
fi
for suite in membership inspection install-authority launchd gateway-restart install-definition install lifecycle-core lifecycle doctor-legacy doctor-inspection native-plist dispatcher recovery; do
  needed=()
  selector=()
  case "$suite" in
    membership) file=src/daemon/launchd-service-membership.test.ts ;;
    inspection) file=src/cli/run-main-service-installation.test.ts
      needed=("admits replacement only for the matching booted-out LaunchAgent" "rechecks inline sidecars and runtime for Doctor" "rechecks wrapped sidecars and runtime for Doctor") ;;
    install-authority) file=src/daemon/launchd-install-authority.test.ts ;;
    launchd) file=src/daemon/launchd.test.ts
      needed=("uses the matching command on the next restart" "uses the staged command on the next restart" "uses the staged demand-only command on the next restart") ;;
    gateway-restart) file=src/infra/restart.test.ts
      for definition in "matching" "staged arguments" "staged inline environment"; do
        needed+=("uses the $definition launchd definition for a Gateway's own restart")
      done ;;
    install-definition) file=src/cli/daemon-cli/install.definition-repair.test.ts ;;
    install) file=src/cli/daemon-cli/install.test.ts ;;
    lifecycle-core) file=src/cli/daemon-cli/lifecycle-core.test.ts ;;
    lifecycle) file=src/cli/daemon-cli/lifecycle.test.ts ;;
    doctor-legacy) file=src/commands/doctor-gateway-legacy-services.test.ts ;;
    doctor-inspection) file=src/commands/doctor-maintenance.service-inspection.test.ts ;;
    native-plist) file=src/daemon/launchd-plist.native.test.ts ;;
    dispatcher) file=src/cli/run-main.profile-env.test.ts
      needed=("defers capture before update, Doctor, and proxy dispatch with debug capture enabled" "carries the single early update preflight through Commander into Doctor") ;;
    recovery) file=src/infra/update-managed-service-handoff-native-lifecycle.test.ts
      needed=("restores launchd synchronously outside the configured service") ;;
  esac
  if [[ $suite == dispatcher || $suite == recovery ]]; then
    pattern=$(python3 -IB -c 'import re,sys; print("(^| )("+"|".join(map(re.escape,sys.argv[1:]))+")$")' "${needed[@]}")
    selector=("--testNamePattern=$pattern")
  fi
  max_line=$(git cat-file blob "$tree:$file" | wc -l)
  receipt="/tmp/$suite.json"
  test_rc=0
  "${offline[@]}" env TMPDIR=/home/node/t pnpm test "$file" --maxWorkers=1 "${selector[@]}" --reporter=json --outputFile="$receipt" </dev/null >/dev/null 2>&1 || test_rc=$?
  if [[ $test_rc != 0 ]]; then printf 'NOT PASSED suite=%s exit=%d\n' "$suite" "$test_rc"; failed=1; fi
  timeout 20 "${offline[@]}" /bin/cat "$receipt" </dev/null 2>/dev/null |
    python3 -IB ../verify.py "$file" "$suite" "$max_line" "${needed[@]}" 2>/dev/null || {
    rc=$?; if [[ $rc != 3 ]]; then printf 'INCONCLUSIVE %s receipt\n' "$suite"; fi
    failed=1
  }
done
intact || { echo 'INCONCLUSIVE tracked state after tests'; exit 2; }
exit "$failed"
