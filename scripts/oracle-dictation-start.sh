#!/usr/bin/env bash
# Product oracle: did the latest installed-app hold start and deliver audio?
#
# VoiceTests green is NOT this check. 2026-08-17 the suite passed while
# every hold SIGABRT'd (prepare() before CurrentDevice), then passed again
# while the HUD said microphone unavailable (0-ch graph bound Continuity).
#
# Usage:
#   bash scripts/oracle-dictation-start.sh              # last 15m
#   bash scripts/oracle-dictation-start.sh 30m
#   bash scripts/oracle-dictation-start.sh --selftest
#
# Fixtures (helpers oracle; skip live log/IPS):
#   ORACLE_DICTATION_LOG_FILE=/path/to/log.json  # /usr/bin/log --style json array
#   ORACLE_DICTATION_PID=1234
#   ORACLE_DICTATION_LAUNCH_TIME=2026-10-11T07:43:38-04:00
#   ORACLE_DICTATION_SKIP_IPS=1
#
# Exit:
#   0  PASS — installed-process engine start followed by captured audio frames
#             since launch, and no Murmur IPS mtime in the window
#   1  FAIL — last event is mic-start failure / NSException bind, or a fresh IPS
#   2  NO HOLD — no qualifying installed-process event (not a pass; do not Sparkle)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if [[ "${1:-}" == "--selftest" ]]; then
  command -v python3 >/dev/null
  # /usr/bin/log exists only on macOS; the offline classifier runs anywhere.
  if [[ "$(uname -s)" == "Darwin" ]]; then
    [[ -x /usr/bin/log ]]
  fi
  echo "ORACLE OK — dictation-start selftest (live log/IPS check not run)"
  exit 0
fi

WINDOW="${1:-15m}"
if [[ ! "$WINDOW" =~ ^[0-9]+m$ ]]; then
  echo "usage: $0 [NNm|--selftest]" >&2
  echo "  NNm = log/IPS window (default 15m)" >&2
  exit 2
fi
MINUTES="${WINDOW%m}"
INSTALLED_IMAGE='/Applications/Murmur.app/Contents/MacOS/Murmur'

classify_audio_log() {
  # stdin = log JSON. Identity and timestamps are checked in fixture mode too.
  python3 -c '
import datetime
import json
import re
import sys

def parse_ts(value):
    # Xcode python3 is 3.9: fromisoformat() rejects "-0400", "Z" and
    # non-3/6-digit fractions, all of which `log --style json` emits. Normalize.
    value = value.strip()
    if value.endswith("Z"):
        value = value[:-1] + "+00:00"
    value = re.sub(r"([+-]\d{2})(\d{2})$", r"\1:\2", value)
    value = re.sub(r"\.(\d+)", lambda m: "." + m.group(1)[:6].ljust(6, "0"), value, count=1)
    return datetime.datetime.fromisoformat(value)

pid, launch, image = sys.argv[1:]
if not pid.isdecimal() or int(pid) <= 0 or not launch:
    sys.exit(2)
try:
    launched_at = parse_ts(launch)
    if launched_at.tzinfo is None:
        raise ValueError("launch time requires a timezone")
    events = json.load(sys.stdin)
    if not isinstance(events, list):
        raise ValueError("log JSON must be an array")
except (ValueError, TypeError) as error:
    print(f"FAIL: invalid oracle metadata/log JSON: {error}", file=sys.stderr)
    sys.exit(1)
start_needle = "AVAudioEngine started — recording"
frames_needle = "Dictation hold finished with audio frames"
blocked_needle = "HOTKEY HOLD BLOCKED"
begin_needle = "HOTKEY HOLD BEGIN"
fail_needles = (
    "mic start failed",
    "AVAudioEngine start failed",
    "Microphone permission denied",
    "Dictation hold ended without confirmed audio frames",
    "No audio captured.",
    "AVAudioEngine start timed out",
    "bindInputNode: NSException",
    "NSException",
    blocked_needle,
)

# Each hold attempt is keyed by its recordingStartGeneration. Events tagged
# "hold=N" or "HOTKEY HOLD BLOCKED N" belong to attempt N; the newest (highest)
# generation decides the result. Generation-tagged holds only accept tagged
# start/frame events; untagged failures (HAL diagnostics) still attach to the
# newest attempt. A later start for the same generation is a retry and resets
# failure/frame state. Pure legacy logs (no generation tags) use the old
# single-state machine.
holds = {}
newest_gen = None
legacy = None

def new_hold():
    return {"started": False, "frames": False, "failed": False}

def note_gen(gen):
    global newest_gen
    if gen not in holds:
        holds[gen] = new_hold()
    if newest_gen is None or gen > newest_gen:
        newest_gen = gen

def tagged_hold(message):
    m = re.search(r"\bhold=(\d+)\b", message)
    return int(m.group(1)) if m else None

for event in events:
    if not isinstance(event, dict):
        continue
    if (event.get("processID") != int(pid)
            or event.get("processImagePath") != image
            or event.get("subsystem") != "com.matt.voice-dictation"
            or event.get("category") != "audio"):
        continue
    try:
        timestamp = parse_ts(event["timestamp"])
        if timestamp.tzinfo is None or timestamp < launched_at:
            continue
    except (KeyError, ValueError, TypeError):
        continue
    message = event.get("eventMessage", "")
    if not isinstance(message, str):
        continue
    if begin_needle in message:
        m = re.search(r"HOTKEY HOLD BEGIN\s+(?:hold=)?(\d+)\b", message)
        if not m:
            m = re.search(r"\bhold=(\d+)\b", message)
        if m:
            gen = int(m.group(1))
            holds[gen] = new_hold()
            note_gen(gen)
            continue
    if blocked_needle in message:
        m = re.search(r"HOTKEY HOLD BLOCKED\s+(?:hold=)?(\d+)\b", message)
        if not m:
            m = re.search(r"\bhold=(\d+)\b", message)
        gen = int(m.group(1)) if m else newest_gen
        if gen is not None:
            note_gen(gen)
            holds[gen]["failed"] = True
        else:
            legacy = "fail"
        continue
    gen = tagged_hold(message)
    is_start = start_needle in message
    is_frames = frames_needle in message
    is_fail = any(n in message for n in fail_needles)

    if gen is not None:
        note_gen(gen)
        if is_start:
            holds[gen] = {"started": True, "frames": False, "failed": False}
        if is_frames and holds[gen]["started"]:
            holds[gen]["frames"] = True
        if is_fail:
            holds[gen]["failed"] = True
        continue
    if holds:
        if is_fail and newest_gen is not None:
            holds[newest_gen]["failed"] = True
        continue
    # Legacy (untagged, pre-generation) log stream.
    if is_start:
        legacy = "started"
    elif is_frames and legacy == "started":
        legacy = "pass"
    elif is_fail:
        legacy = "fail"

if newest_gen is not None:
    state = holds[newest_gen]
    if state["failed"]:
        sys.exit(1)
    if state["started"] and state["frames"]:
        sys.exit(0)
    sys.exit(2)
if legacy in (None, "started"):
    sys.exit(2)
sys.exit(0 if legacy == "pass" else 1)
' "$PROCESS_PID" "$PROCESS_LAUNCH" "$INSTALLED_IMAGE"
}

IPS_HITS=""
if [[ "${ORACLE_DICTATION_SKIP_IPS:-0}" != "1" ]]; then
  IPS_HITS="$(
    find "$HOME/Library/Logs/DiagnosticReports" \
      "$HOME/Library/Logs/DiagnosticReports/Retired" \
      -name 'Murmur-*.ips' -mmin -"$MINUTES" 2>/dev/null || true
  )"
fi

if [[ -n "${ORACLE_DICTATION_LOG_FILE:-}" ]]; then
  if [[ ! -f "$ORACLE_DICTATION_LOG_FILE" ]]; then
    echo "FAIL: ORACLE_DICTATION_LOG_FILE missing: $ORACLE_DICTATION_LOG_FILE" >&2
    exit 1
  fi
  PROCESS_PID="${ORACLE_DICTATION_PID:-}"
  PROCESS_LAUNCH="${ORACLE_DICTATION_LAUNCH_TIME:-}"
  LOG_TEXT="$(cat "$ORACLE_DICTATION_LOG_FILE")"
else
  # ps inspects the running image without opening or launching the app.
  if ! PROCESS_INFO="$(python3 - "$INSTALLED_IMAGE" <<'PY'
import datetime
import os
import subprocess
import sys

rows = subprocess.check_output(
    ["/bin/ps", "-axww", "-o", "pid=,lstart=,comm="],
    text=True, env={**os.environ, "LC_ALL": "C"},
)
processes = []
for row in rows.splitlines():
    fields = row.split(None, 6)
    if len(fields) != 7 or fields[6] != sys.argv[1]:
        continue
    launch = datetime.datetime.strptime(" ".join(fields[1:6]), "%a %b %d %H:%M:%S %Y")
    processes.append((launch.astimezone(), fields[0]))
if processes:
    launch, pid = max(processes)
    print(pid, launch.isoformat())
PY
  )"; then
    echo "FAIL: could not inspect installed Murmur process" >&2
    exit 1
  fi
  PROCESS_PID="" PROCESS_LAUNCH=""
  read -r PROCESS_PID PROCESS_LAUNCH <<<"$PROCESS_INFO" || true
  LOG_TEXT='[]'
  if [[ -n "$PROCESS_PID" ]]; then
    if ! LOG_TEXT="$(
      /usr/bin/log show --style json --last "$WINDOW" \
        --predicate "subsystem == \"com.matt.voice-dictation\" AND category == \"audio\" AND processIdentifier == $PROCESS_PID AND processImagePath == \"$INSTALLED_IMAGE\""
    )"; then
      echo "FAIL: /usr/bin/log show failed" >&2
      exit 1
    fi
  fi
fi

set +e
printf '%s' "$LOG_TEXT" | classify_audio_log
CLASSIFY_RC=$?
set -e

if [[ -n "$IPS_HITS" ]]; then
  echo "FAIL: Murmur IPS in last ${MINUTES}m (SIGABRT / crash in window):" >&2
  echo "$IPS_HITS" >&2
  exit 1
fi

case "$CLASSIFY_RC" in
  0)
    echo "PASS: engine started and delivered audio frames (installed Murmur PID $PROCESS_PID, since launch, last audio event in ${WINDOW})"
    exit 0
    ;;
  1)
    echo "FAIL: microphone startup or audio capture failed in the latest installed-app hold" >&2
    echo "$LOG_TEXT" | tail -n 40 >&2
    exit 1
    ;;
  2)
    echo "NO COMPLETE HOLD: no confirmed capture in ${WINDOW} — not a pass. Hold fn, speak, release, then re-run." >&2
    exit 2
    ;;
  *)
    echo "FAIL: classifier exit $CLASSIFY_RC" >&2
    exit 1
    ;;
esac
