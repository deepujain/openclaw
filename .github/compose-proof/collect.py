"""Validate the exported observations without loading any candidate code."""

import hashlib
import json
import os
from pathlib import Path
import re
import struct


def require(condition, message):
    if not condition:
        raise ValueError(message)


def read_file(path, limit):
    require(path.is_file() and not path.is_symlink(), "Expected a regular file")
    require(0 < path.stat().st_size <= limit, "Unexpected evidence size")
    return path.read_bytes()


def capture(folder, name):
    image = read_file(folder / name, 500_000)
    require(image.startswith(b"\x89PNG\r\n\x1a\n"), "Invalid PNG")
    width, height = struct.unpack(">II", image[16:24])
    require(50 <= width <= 700 and 20 <= height <= 700, "Unexpected crop")
    position = 8
    cropped = bytearray(image[:8])
    while position < len(image):
        size = int.from_bytes(image[position:position + 4], "big")
        tag = image[position + 4:position + 8]
        end = position + size + 12
        require(end <= len(image), "Truncated crop")
        if tag in {b"IHDR", b"PLTE", b"tRNS", b"IDAT", b"IEND"}:
            cropped.extend(image[position:end])
        position = end
        if tag == b"IEND":
            break
    require(cropped.endswith(b"IEND\xaeB`\x82"), "Missing PNG end")
    (Path("evidence") / name).write_bytes(cropped)
    return hashlib.sha256(cropped).hexdigest()


def collect(mode, commit, kind):
    folders = list(Path("results").glob(f"compose-{mode}-*"))
    require(len(folders) == 1, "Ambiguous capture")
    folder = folders[0]
    require(folder.is_dir() and not folder.is_symlink(), "Invalid artifact directory")
    data = json.loads(read_file(folder / (kind + ".json"), 200_000))
    require(data["commit"] == commit and data["kind"] == kind, "Wrong build or case")
    require(data["stable"] == "2026.12.13", "Wrong saved state")
    rows = iter(data["trace"])
    observations = []

    def observe(action, **fields):
        for row in rows:
            if row["action"] == action and all(
                type(row.get(k)) is type(v) and row[k] == v for k, v in fields.items()
            ):
                observations.append({"action": action, **fields})
                return
        raise ValueError("Missing observation: " + action)

    legacy = kind == "legacy"
    before = mode == "before"
    screenshots = {}
    observe("upgrade", loadedAllSettings=True, sibling="active-mac",
            olderSelection="deleted-mac", removedBeforeUpgrade=legacy)
    observe("connect", tab="A", ok=True, buildMatches=True)
    if legacy:
        observe("node.list", tab="A", removedAbsent=True)
        observe("legacy recovery", destination="local", enabled=True, storedStillStale=True)
    else:
        observe("offline", remember=kind == "checked", destination="deleted-mac", sendEnabled=False)
        observe("removal verified", savedLocalWithKeepLocal=not before,
                otherFieldsIntact=True, siblingIntact=True)
        if before:
            observe("baseline after deletion", destination="deleted-mac", sendEnabled=False)
            observe("picker", selected="deleted-mac")
        else:
            observe("recovered", destination="local", sendEnabled=True, originalPrompt=True)
            observe("connect", tab="B", ok=True, buildMatches=True)
            observe("preference write", tab="B", destination="active-mac")
            observe("users.prefs.changed", tab="A")
            observe("preference read", tab="A", destination="active-mac")
            observe("after save", destination="local", promptPreserved=True, tabBSaved="active-mac")
            observe("picker", selected="local")
        for suffix in (["before"] if before else ["after", "next"]):
            name = f"{kind}-{suffix}-picker.png"
            screenshots[name] = capture(folder, name)
    if not before:
        observe("sessions.create", tab="A", originalPrompt=True, remoteTarget=False,
                execNodePresent=False)
        observe("sessions.create response", tab="A", ok=True, created=True, runStarted=True,
                runIdPresent=True, runError=False, remoteEntry=False)
        if not legacy:
            observe("next draft", destination="active-mac", empty=True)
            observe("picker", selected="active-mac")
        observe("completed", sessionsCreated=1, accepted=1, dispatch=0, remoteInvocations=0,
                siblingIntact=True)
    return {"commit": commit, "observations": observations, "screenshots": screenshots}


def main():
    proof = os.environ["GITHUB_SHA"]
    require(re.fullmatch("[0-9a-f]{40}", proof), "Invalid proof commit")
    stable = "f3484c090a2a9d18b6ab08360751fb5777898882"
    candidate = "9aba59112c41a5c69315260a5ed685953da8a249"
    receipt = {
        "proof": proof,
        "base": "a12bb8e867bc5ce61db1a8908a87478336672b4d",
        "candidate": candidate,
        "stable": "2026.12.13",
        "fixtures": "Simulated node clients and a loopback model",
        "before": {k: collect("before", stable, k) for k in ("unchecked", "checked")},
        "candidateCases": {k: collect("candidate", candidate, k)
                           for k in ("unchecked", "checked", "legacy")},
    }
    Path("evidence/observations.json").write_text(json.dumps(receipt, indent=2) + "\n")


if __name__ == "__main__":
    main()
