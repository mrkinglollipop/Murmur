"""Verify an app-created History row and the audio it links, without editing either."""

import hashlib
import json
from pathlib import Path
import subprocess
import sys
import time


def digest(path):
    with Path(path).open("rb") as audio:
        return hashlib.file_digest(audio, "sha256").hexdigest()


history, work = map(Path, sys.argv[1:3])
fixture = sys.argv[3]
snapshot = work / "original-history.json"

if fixture == "preserved":
    original, sha256 = json.loads(snapshot.read_text())
    saved = json.loads(history.read_text())
    if [row for row in saved if row["id"] == original["id"]] != [original]:
        sys.exit("Original History row is not unchanged.")
    if digest(original["audioPath"]) != sha256:
        sys.exit("Original History audio bytes changed.")
    print(f"PASS original History row {original['id']} and recording SHA-256 {sha256}")
    sys.exit(0)

previous = json.loads(snapshot.read_text())[0] if snapshot.exists() else None
deadline = time.monotonic() + 30
while time.monotonic() < deadline:
    if history.is_file():
        rows = json.loads(history.read_text())
        new = [r for r in rows if previous is None or r["id"] != previous["id"]]
        if len(new) == 1 and new[0].get("audioPath"):
            row = new[0]
            path = Path(row["audioPath"])
            if path.is_file() and path.stat().st_size > 0:
                break
    time.sleep(0.25)
else:
    sys.exit(f"No unique new History row with retained audio after {fixture} hold.")

if row.get("kind", "Dictation") != "Dictation":
    sys.exit("New History row is not a dictation.")
if previous is not None and row["audioPath"] == previous["audioPath"]:
    sys.exit("New History row reuses the original recording.")
subprocess.run(
    [sys.executable, "scripts/live-dictation/audio.py", "check", work / f"{fixture}.wav", path],
    check=True,
)
if fixture == "sentence":
    snapshot.write_text(json.dumps([row, digest(path)]))
print(f"PASS {fixture}: app-created History row {row['id']} with matching audio; failed transcription={row.get('failed', False)}")