import re
import sys


categories = [
    (rb'double-loading config', 'npm loaded the same config file twice'),
    (rb'ENOSPC|No space left on device', 'disk or inode capacity exhausted'),
    (rb'heap out of memory|tsdown-build:memory-refusal|OOMKilled', 'memory budget exhausted'),
    (rb'EAI_AGAIN|ENOTFOUND|ECONNRESET|ETIMEDOUT|ECONNREFUSED', 'dependency network or DNS failure'),
    (rb'ENOTCACHED|ERR_PNPM_NO_OFFLINE|ERR_PNPM_NO_MATCHING_VERSION_INSIDE_WORKSPACE', 'required dependency not available locally'),
    (rb'ERR_PNPM_OUTDATED_LOCKFILE|ERR_PNPM_LOCKFILE_CONFIG_MISMATCH', 'frozen lockfile/config mismatch'),
    (rb'ERR_PNPM_(?:MINIMUM_RELEASE_AGE|TRUST_DOWNGRADE)|minimum release age', 'dependency trust or release-age gate'),
    (rb'ERR_PNPM_(?:TARBALL_INTEGRITY|UNEXPECTED_PKG_CONTENT)|EINTEGRITY', 'package integrity mismatch'),
    (rb'ERR_PNPM_(?:IGNORED_BUILDS|BUILD_NOT_ALLOWED)|ERR_PNPM_DANGEROUSLY', 'dependency build policy rejected install'),
    (rb'ERR_PNPM_(?:UNSUPPORTED_ENGINE|BAD_PM_VERSION)|EBADENGINE|Unsupported engine', 'toolchain or engine mismatch'),
    (rb'ERESOLVE', 'npm dependency resolution conflict'),
    (rb'UNABLE_TO_VERIFY_LEAF_SIGNATURE|CERT_HAS_EXPIRED', 'registry TLS validation failed'),
    (rb'ERR_PNPM_FETCH_40[134]|npm error code E40[134]', 'public registry rejected or could not find dependency'),
    (rb'ERR_MODULE_NOT_FOUND|ERR_PACKAGE_PATH_NOT_EXPORTED|MODULE_NOT_FOUND|Cannot find (?:module|package)', 'module missing or package export unavailable'),
    (rb'ELFCLASS|ERR_DLOPEN_FAILED|Could not locate the bindings file|gyp ERR!', 'native binary/build prerequisites failed'),
    (rb'ENOENT|FileNotFoundError', 'required file or executable missing'),
    (rb'EACCES|EPERM|Permission denied', 'filesystem permission denied'),
    (rb'No test files found', 'selector matched no tests'),
    (rb'missing packed UI build identity|release metadata does not identify candidate|inconsistent release build ID', 'packed UI/runtime release provenance mismatch'),
    (rb'ERR_PNPM_UNEXPECTED_STORE', 'nested pnpm selected a different dependency store'),
    (rb'EUNSUPPORTEDPROTOCOL', 'unsupported dependency specifier in package manifest'),
    (rb'not full production exports|missing release UI assets|packed artifact differs|invalid package entry|missing packed SDK or UI file', 'packed SDK/UI contract mismatch'),
    (rb'expected pnpm 12[.]15[.]0|expected Bun 1[.]4[.]4', 'pinned package manager or Bun version mismatch'),
    (rb'AssertionError|ERR_ASSERTION', 'proof assertion failed'),
    (rb'SyntaxError|TypeError|ReferenceError', 'JavaScript loading or execution error'),
    (rb'Timed out|timed out', 'step or test timed out'),
    (rb'ELIFECYCLE', 'package lifecycle command failed'),
]
with open(sys.argv[1], 'rb') as stream:
    stream.seek(0, 2)
    stream.seek(max(0, stream.tell() - 524288))
    tail = stream.read()
reason = next((label for pattern, label in categories if re.search(pattern, tail, re.I)),
              'unclassified failure; raw child output withheld')
print(reason)
for step in re.findall(rb'^==> (Cleaning OpenClaw package artifacts|Building OpenClaw package artifacts|Packing OpenClaw package|Writing OpenClaw package inventory|Checking OpenClaw package tarball)$', tail, re.M)[-1:]:
    print('last packaging step:', step.decode('ascii'))
for check in re.findall(rb'^proof-check: (web-(?:raw|normal)-(?:channel|managed|uri)|store-(?:path|read)|tarball-integrity|installed-exports)$', tail, re.M)[-1:]:
    print('last check:', check.decode('ascii'))
