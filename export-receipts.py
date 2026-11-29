"""Print each tracked export finding or a bounded diagnostic without publishing private child output."""
import json
import pathlib
import re
import subprocess
import sys

base, code, output = sys.argv[1], int(sys.argv[2]), pathlib.Path(sys.argv[3])
assert base == "943da73f9b0c4c2191eb466b913883033ea5d381"
assert subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip() == base
assert 0 <= code <= 255
if output.stat().st_size > 32 * 1024 * 1024:
    raise ValueError("private output exceeds the parser budget")
entries = subprocess.check_output(["git", "ls-tree", "-rz", "--full-tree", base])
blobs = {}
for entry in entries.split(b"\0"):
    if entry:
        metadata, name = entry.split(b"\t", 1)
        mode, typ, oid = metadata.split(b" ")
        if typ == b"blob" and mode in (b"100644", b"100755"):
            blobs[name.decode()] = oid.decode()
scans = ("production unused-export scan", "full-tree unused-export scan", "script unused-export scan")
scan = None
section = False
passed = set()
findings = set()
unknown = 0
errors = set()
errors_seen = (
    ("could not resolve workspace modules", "Knip could not resolve workspace modules"),
    ("produced no export sections", "Knip produced no export sections"),
    ("JavaScript heap out of memory", "JavaScript heap exhausted"),
    ("knip timed out", "Knip timed out"),
)
tokens = {"EAI_AGAIN", "ENOSPC", "ENOMEM", "ENOENT", "EACCES", "SIGKILL", "SIGTERM",
          "ETIMEDOUT", "ECONNRESET", "ERR_MODULE_NOT_FOUND", "MODULE_NOT_FOUND",
          "ERR_PACKAGE_PATH_NOT_EXPORTED", "ERR_PNPM_FETCH_404", "ERR_PNPM_FETCH_403"}
identifier = r"[$A-Za-z_][$\w]*"
with output.open(errors="replace") as lines:
    for line in lines:
        line = re.sub(r"\x1b\[[0-9;]*[a-zA-Z]", "", line).rstrip()
        for candidate in scans:
            if line == f"[deadcode] Knip {candidate} passed with 0 entries.":
                passed.add(candidate)
            if line == candidate + ":":
                scan = candidate
                section = False
        if line == "Unused exports are not allowed:":
            section = scan in scans
            continue
        if line.startswith("Delete the exports or model their real production consumers in Knip."):
            section = False
        if section and line.startswith("  "):
            name, sep, symbol = line.strip().partition(": ")
            # Validate every component against the immutable blob, including enum/namespace members.
            if sep and name in blobs and re.fullmatch(r"[A-Za-z0-9_()./+@\[\]-]{1,320}", name) and re.fullmatch(identifier + "(?:\\." + identifier + ")*", symbol):
                source = subprocess.check_output(["git", "cat-file", "blob", blobs[name]]).decode(errors="replace")
                if all(re.search(r"(?<![\w$])"+re.escape(part)+r"(?![\w$])", source) for part in symbol.split(".")):
                    findings.add((scan, name, symbol))
                    continue
            unknown += 1
        for pattern, label in errors_seen:
            if pattern.lower() in line.lower():
                errors.add(label)
        errors.update(tokens.intersection(re.findall(r"[A-Z][A-Z_0-9]+", line)))
        err = re.search(r"deadcode (production|full-tree|script) unused-export scan exited with status (\d{1,3})", line)
        if err:
            errors.add(f"{err[1]} unused-export scan exited {err[2]}")
for value in sorted(passed):
    print(json.dumps({"scan": value, "outcome": "passed", "entries": 0}))
for scan_name, name, symbol in sorted(findings):
    print(json.dumps({"scan": scan_name, "path": name, "symbol": symbol}, ensure_ascii=True))
if code == 124:
    errors.add("25-minute export check deadline")
if code and not findings and not errors:
    errors.add("unclassified child failure; private output withheld")
print(json.dumps({"exit": code, "sourceCheckedFindings": len(findings),
                  "unrecognizedFindingRows": unknown, "diagnostics": sorted(errors)}))
if unknown or (not code and (set(scans) != passed or findings)):
    sys.exit(1)
