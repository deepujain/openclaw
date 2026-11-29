"""Publish sequential completion separately from the aggregate's authoritative exit statuses."""
import collections
import json
import pathlib
import re
import subprocess
import sys

names = json.loads(pathlib.Path(sys.argv[1]).read_text())
paths = set(subprocess.check_output(["git", "ls-files", "-z"]).decode().split("\0"))
summary = False
started = 0
completed = 0
pending = None
totals = collections.Counter()

def receipt(name, index, **values):
    label = name if re.fullmatch(r"[a-zA-Z0-9 +():._-]{1,120}", name) else "component-" + str(index)
    print(json.dumps({"component": label, "index": index, **values}), flush=True)

for raw in sys.stdin:
    line = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", raw).strip()
    if line.startswith("[check:changed] "):
        name = line.removeprefix("[check:changed] ")
        is_next = started < len(names) and names[started] == name
        if name == "summary" or is_next:
            if pending:
                receipt(*pending, event="finished", exitStatus="awaiting timing summary")
            pending = None
            if is_next:
                started += 1
                pending = (name, started)
                receipt(*pending, event="started")
            else:
                summary = True
        continue
    if summary:
        row = re.fullmatch(r"(\d+(?:\.\d+)?(?:ms|s))\s+(ok|failed:\d+)\s+(.+)", line)
        if row and row[3] in names:
            indices = [i for i, name in enumerate(names, start=1) if name == row[3]]
            ix = totals[row[3]]
            if ix >= len(indices):
                raise ValueError("unexpected repeated timing row")
            totals[row[3]] += 1
            completed += 1
            receipt(row[3], indices[ix], event="timed", outcome=row[2], elapsed=row[1])
    loc = re.search(r"([\w@./-]+)\((\d+),(\d+)\): error (TS\d+)", line)
    if loc and loc[1] in paths:
        print("type diagnostic:", loc[1], loc[2], loc[3], loc[4], flush=True)
if pending:
    receipt(*pending, event="no completion observed")
print(json.dumps({"planned": len(names), "started": started, "timed": completed,
                  "completeTimingSummary": started == completed == len(names) and summary}), flush=True)
sys.exit(0 if started == completed == len(names) and summary else 1)
