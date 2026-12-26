"""Print fixed labels only. Container output may contain credentials or prompt text."""

import sys


BUILD_STEPS = {
    "[build-all] " + step: step
    for step in (
        "native-protocol", "runtime:scripts:check", "protocol-validators",
        "plugins:assets:build", "tsdown", "external-plugins:local-dist",
        "check-cli-bootstrap-imports", "plugins:assets:copy", "runtime-postbuild",
        "build-stamp", "runtime-postbuild-stamp", "ui:build", "write-build-info",
        "write-cli-startup-metadata",
    )
}
for marker in ("prepare validators", "build runtime", "check tracked sources"):
    BUILD_STEPS[marker] = marker

BROWSER_STEPS = {
    f"phase: {mode} {kind} {step}"
    for mode in ("stable", "before", "candidate")
    for kind in ("unchecked", "checked", "legacy")
    for step in (
        "starting", "gateway ready", "process exit", "serving ui", "connected", "saved preferences", "loaded unchanged",
        "removed device", "inventory", "upgrade", "connect", "opening compose",
        "offline", "removal verified", "baseline after deletion", "recovered",
        "legacy", "legacy recovery", "second tab", "preference write", "preference read",
        "after save", "picker", "submit", "next draft", "completed", "complete",
    )
}
ERRORS = (
    "EACCES", "EPERM", "ENOSPC", "ENOMEM", "ENOENT", "EADDRINUSE", "ENETUNREACH",
    "ENOTFOUND", "EAI_AGAIN", "ECONNREFUSED", "ERR_MODULE_NOT_FOUND", "MODULE_NOT_FOUND",
    "ERR_PNPM", "SIGKILL", "SIGABRT", "SIGSEGV", "heap out of memory", "Killed",
    "permission denied", "No space left", "Cannot find module", "Cannot find package",
    "TimeoutError", "TypeError", "SyntaxError", "ReferenceError", "AssertionError",
    "Error: proof:", "Invalid config", "failed to resolve", "not a git repository",
    "dubious ownership", "Cannot read properties", "ELIFECYCLE", "failed to load config",
)
STARTUP = {
    "Gateway startup: " + label
    for label in (
        "EACCES", "EPERM", "EADDRINUSE", "ENOENT", "ENOSPC", "ERR_MODULE_NOT_FOUND",
        "MODULE_NOT_FOUND", "ERR_DLOPEN_FAILED", "SyntaxError", "TypeError", "ReferenceError",
        "Invalid config", "Cannot find package", "Cannot find module", "Permission denied",
        "Gateway failed to start", "Gateway start blocked", "SQLite", "heap out of memory", "GLIBC_",
    )
} | {
    "Gateway exited: " + result
    for result in ("clean", "nonzero", "SIGABRT", "SIGKILL", "SIGILL", "SIGBUS", "SIGSEGV", "SIGTERM")
}
STARTUP.update("Gateway startup: permission " + name for name in (
    "release", "session", "workspace", "temporary", "mkdir", "open", "scandir",
    "spawn", "stat", "access", "copyfile",
))
ASSERTIONS = (
    "gateway stopped", "gateway health", "early Gateway exit", "gateway readiness",
    "served build identity", "served UI", "build version", "build identity",
    "stable marker", "client mode", "handshake retries", "offline node", "active host",
    "local session acceptance", "remote dispatch",
)
recent = []
signals = set()
for raw in sys.stdin.buffer:
    line = raw.decode("utf-8", "replace").strip()
    if line in BUILD_STEPS:
        recent.append(BUILD_STEPS[line])
    elif line in BROWSER_STEPS:
        recent.append(line)
    if line in STARTUP:
        signals.add(line)
    signals.update(label for label in ASSERTIONS if line == "Error: proof:" + label)
    signals.update(label for label in ERRORS if label in line)
print("Last stages", " > ".join(recent[-5:]) or "unavailable")
print("Failure signals", ", ".join(sorted(signals)) or "unclassified")
