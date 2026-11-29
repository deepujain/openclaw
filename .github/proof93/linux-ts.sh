#!/bin/bash
set -euo pipefail
umask 077
base=e8d0b8cae1a8ba95f3a9575157bcca3128c07a75
base_tree=08e6f94d562cd4a5599bc92095dfe6d197fbf28a
tree=1eb6573458cab394d5fdd215e73e911d0466b027
transport=bfa87d02d294f419d4feb2cbb238cd6ac1c0c14fe43e0f9cc0ca911cd5ed54a4
canonical=c3cceced19f8df0c9eedf0f56441669bae24828c397946783cfb151778c8e9ea
[[ $(git rev-parse FETCH_HEAD) == "$CONTROL_SHA" && $(git show -s --format=%P "$CONTROL_SHA") == "$base" && $(git rev-parse "$base^{tree}") == "$base_tree" ]]
paths=(.github/proof93/linux-ts.sh .github/proof93/source.patch .github/workflows/proof93.yml)
printf 'A\t%s\n' "${paths[@]}" > ../expected
git diff --no-renames --name-status "$base" "$CONTROL_SHA" > ../actual; cmp -s ../expected ../actual
for path in "${paths[@]}"; do [[ $(git ls-tree "$CONTROL_SHA" -- "$path") == '100644 blob '* ]]; done
git cat-file blob "$CONTROL_SHA:.github/proof93/source.patch" > ../transport
[[ $(wc -c < ../transport) == 398640 ]]; printf '%s  ../transport\n' "$transport" | sha256sum --check --status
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
