"""Keep assertion location, matcher and error fragments, with allowlisted synthetic values."""
import hashlib
import json
import os
import stat
import pathlib
import re
import sys

side, test_file, *streams = sys.argv[1:]
if side not in ("base", "candidate"):
    raise ValueError("unknown revision")
source = pathlib.Path(test_file).read_text().splitlines()
test_start = next(i for i, l in enumerate(source, 1) if 'const denied = load("pickup.pdf")' in l)
expectations = {
    "toBeInstanceOf": ("class", "LocalMediaAccessError"),
    "toMatchObject": ("code", "invalid-path"),
    "toThrow": ("message", "export a new standalone file from the source app"),
    "toSatisfy": ("cause", "FsSafeError hardlink"),
    "toEqual": ("standalone bytes", "%PDF-export"),
}
assertions = []
for line_number in range(test_start, test_start + 18):
    line = source[line_number - 1]
    for matcher, (field, expected) in expectations.items():
        if matcher in line:
            assertions.append((line_number, matcher, field, expected))
assert len(assertions) == 5
test_end = assertions[-1][0]
reports = []
announced = set()
scratch = pathlib.Path(streams[0]).parent
marker = (scratch / "cases-started").stat().st_mtime_ns
ansi = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
for stream in streams:
    file = pathlib.Path(stream)
    if file.stat().st_size > 32 * 1024 * 1024:
        raise ValueError("unexpected report size")
    text = file.read_text(errors="replace")
    for line in text.splitlines():
        match = re.search(r"JSON report written to\s+(.+?)\s*$", ansi.sub("", line))
        if match:
            raw = match[1].strip().strip('"').strip("'")
            path = pathlib.Path(raw)
            if path.name != "output.json" or ".." in path.parts:
                raise ValueError("unexpected report path")
            announced.add(path if path.is_absolute() else pathlib.Path.cwd() / path)
    for start in re.finditer(r"(?m)^\s*\{", text):
        try:
            item, _ = json.JSONDecoder().raw_decode(text[start.end()-1:])
        except ValueError:
            continue
        if isinstance(item, dict) and "testResults" in item:
            reports.append(item)
for path in announced:
    root = pathlib.Path.cwd().resolve()
    if path != root / ".vitest/json/output.json":
        raise ValueError("unexpected report destination for the pinned Vitest reporter")
    parts = path.relative_to(root).parts
    # Descend by directory file descriptor without following symlinks on any component.
    flags = os.O_RDONLY | os.O_NOFOLLOW
    fd = os.open(root, flags | os.O_DIRECTORY)
    try:
        for part in parts[:-1]:
            next_fd = os.open(part, flags | os.O_DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = next_fd
        report_fd = os.open(parts[-1], flags | os.O_NONBLOCK, dir_fd=fd)
        with os.fdopen(report_fd, "rb") as report_file:
            info = os.fstat(report_file.fileno())
            assert stat.S_ISREG(info.st_mode) and 0 < info.st_size <= 32 * 1024 * 1024
            assert info.st_nlink == 1 and info.st_mtime_ns >= marker and info.st_ctime_ns >= marker
            parsed = json.loads(report_file.read(32 * 1024 * 1024 + 1))
            assert isinstance(parsed, dict) and "testResults" in parsed
            reports.append(parsed)
    finally:
        os.close(fd)
assert len(reports) == 1, "expected exactly one fresh Vitest JSON report"
routes = ("channel", "media://inbound", "managed path")
loaders = ("loadWebMedia", "loadWebMediaRaw")

# Keep bounded words, punctuation and fixed synthetic values only. Expand truncated
# Vitest previews only as far as the actual received text. No arbitrary paths or data.
vocab = {w.lower() for w in """
AssertionError error expected received got but to throw match matching message object
instance of be function code regex regular expression matching instead satisfy with
asymmetric matcher did not a new the from app export standalone file hardlinked path
access local media id does resolve safe read is allowed an object actual string undefined
not-found invalid-path path-not-allowed hardlink hardlinked invalid missing disallowed
FsSafeError MediaReferenceError LocalMediaAccessError resolveMediaBufferPath
exported.pdf pickup.pdf PDF-export source app allowed folder then try again resolve
at rejected resolved promise rejects toBeInstanceOf toMatchObject toThrow toSatisfy toEqual
new reason not under directory could find source folder
""".split()}
strip_ansi = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
words = re.compile(r"[\w.-]+|[^\w\s]", re.UNICODE)

def sanitized(value):
    if not isinstance(value, str):
        value = json.dumps(value, ensure_ascii=True, default=lambda _: "<unsupported>")
    value = strip_ansi.sub("", value)[:500]
    # Replace whole paths, URLs and arbitrary long identifiers first.
    value = re.sub(r"(?:[a-z]+://|(?:file:)?/)(?!export\b)[^\s'\"<>]*", " [path] ", value, flags=re.I)
    parts = []
    for token in words.findall(value):
        if token.lower() in vocab or token in ":;,[]{}%()/.-+\\'\"…":
            parts.append(token)
        elif token.endswith("...") and len(token) > 3 and any(w.startswith(token[:-3].lower()) for w in vocab):
            parts.append(token)
        elif token in ("...", "[path]"):
            parts.append(token)
        elif not parts or parts[-1] != "…":
            parts.append("…")
    return " ".join(parts)[:280]

def failure_receipt(case):
    text = strip_ansi.sub("", "\n".join(case.get("failureMessages", [])))
    details = case.get("failureDetails") or []
    if not isinstance(details, list):
        details = [details]
    frames = []
    fields = set()
    def record(line_no, col=None):
        if not test_start <= line_no <= test_end:
            return
        eligible = [a for a in assertions if a[0] <= line_no]
        if not eligible:
            return
        number, matcher, field, expected = eligible[-1]
        frame = {"line": line_no, "matcherLine": number, "matcher": matcher,
                 "field": field, "expected": expected}
        if col is not None:
            frame["column"] = col
        if frame not in frames:
            frames.append(frame)
        fields.add(field)
    locations = re.finditer(r"(?<![\w-])(?:src/media/)?web-media\.test\.ts:(\d{1,6}):(\d{1,5})", text)
    for loc in locations:
        record(int(loc[1]), int(loc[2]))
    location = case.get("location")
    if isinstance(location, dict) and type(location.get("line")) is int:
        record(location["line"])
    observed = []
    for raw in text.splitlines():
        clean = raw.strip()
        if not clean or clean.startswith(("at ", "❯", "node:", "file:")):
            continue
        if re.match(r"^\d+\s*\|", clean):
            continue
        if len(observed) < 7:
            observed.append(sanitized(clean))
    structured = []
    for detail in details[:3]:
        if not isinstance(detail, dict):
            continue
        d = {k: sanitized(detail[k]) for k in ("name", "message", "expected", "actual") if k in detail}
        if d:
            structured.append(d)
        for fname in ("stack", "message"):
            for loc in re.finditer(r"web-media\.test\.ts:(\d{1,6}):(\d{1,5})", str(detail.get(fname, ""))):
                record(int(loc[1]), int(loc[2]))
    if not fields:
        # Some versions put only error.message in JSON. Preserve this as a
        # message-derived match, separate from an observed source location.
        for rx, field in ((r"throw (?:an? )?error matching|export a new standalone file", "message"),
                          (r"instance of|instanceof|tobeinstanceof", "class"),
                          (r"invalid-path|tomatchobject", "code"),
                          (r"tosatisfy|to satisfy", "cause"),
                          (r"%PDF-export", "standalone bytes")):
            if re.search(rx, text, re.I):
                fields.add(field)
                break
    return {"frames": frames, "assertionFields": sorted(fields), "failureText": observed,
            "failureDetails": structured, "signature": hashlib.sha256(text.encode()).hexdigest()[:16]}

rows = {}
unmapped = []
for suite in reports[0]["testResults"]:
    for case in suite["assertionResults"]:
        name = case["fullName"]
        matches = [(l, r) for l in loaders for r in routes
                   if f"inbound hardlinks via the public {l} loader" in name
                   and f"keeps invalid-path for {r}," in name]
        if not matches:
            continue
        assert len(matches) == 1 and matches[0] not in rows
        loader, route = matches[0]
        status = case["status"]
        assert status in {"failed", "passed", "pending", "skipped"}
        receipt = {"revision": side, "loader": loader, "route": route, "status": status}
        if status == "failed":
            receipt.update(failure_receipt(case))
            if not receipt["assertionFields"]:
                unmapped.append(matches[0])
        print(json.dumps(receipt), flush=True)
        rows[loader, route] = status
assert len(rows) == 6, "expected exactly six public loader cases"
if side == "candidate":
    assert all(v == "passed" for v in rows.values()), "candidate contract failed or did not run"
else:
    assert all(v == "failed" for v in rows.values()), "expected failures on all six base cases"
    assert not unmapped, "one or more base failures lack a recognized assertion; inspect emitted records"
