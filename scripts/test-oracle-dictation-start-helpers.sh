#!/usr/bin/env bash
# Offline oracle: dictation hold-start product check stays encoded, and the
# classifier does not treat "no hold" as pass (2026-08-17 VoiceTests-green miss).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/oracle-dictation-start.sh"
FAIL=0

pass() { echo "  PASS: $*"; }
fail() { echo "  FAIL: $*" >&2; FAIL=1; }

echo "==> bash -n oracle-dictation-start.sh"
if bash -n "$SCRIPT"; then
  pass "bash -n"
else
  fail "bash -n"
fi

echo "==> --selftest"
if bash "$SCRIPT" --selftest >/dev/null; then
  pass "--selftest exit 0"
else
  fail "--selftest"
fi

echo "==> CLAUDE.md / AGENTS.md / 01-verify-oracle.mdc name the script"
for f in \
  "$ROOT/CLAUDE.md" \
  "$ROOT/AGENTS.md" \
  "$ROOT/.cursor/rules/01-verify-oracle.mdc"
do
  if grep -q 'oracle-dictation-start.sh' "$f"; then
    pass "$(basename "$f") names oracle-dictation-start.sh"
  else
    fail "$f must name scripts/oracle-dictation-start.sh"
  fi
done

if grep -q 'not a pass' "$ROOT/CLAUDE.md"; then
  pass "CLAUDE.md says exit 2 / no-hold is not a pass"
else
  fail "CLAUDE.md must say a missing hold is not a pass"
fi

echo "==> classifier fixtures (skip live log/IPS)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/oracle-dictation.XXXXXX")"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

run_fix() {
  local name="$1" expected="$2" body="$3"
  local image="${4-/Applications/Murmur.app/Contents/MacOS/Murmur}"
  local timestamp="${5-2026-10-11 07:44:00.000000-0400}" pid="${6:-1234}"
  local file="$TMP/$name.json"
  python3 - "$body" "$image" "$timestamp" "$pid" >"$file" <<'PY'
import json
import sys
body, image, timestamp, pid = sys.argv[1:]
print(json.dumps([
    {"eventMessage": message, "processImagePath": image, "processID": int(pid),
     "timestamp": timestamp, "subsystem": "com.matt.voice-dictation", "category": "audio"}
    for message in body.splitlines()
], ensure_ascii=False))
PY
  set +e
  ORACLE_DICTATION_SKIP_IPS=1 ORACLE_DICTATION_LOG_FILE="$file" \
    ORACLE_DICTATION_PID=1234 ORACLE_DICTATION_LAUNCH_TIME='2026-10-11T07:43:38-04:00' \
    bash "$SCRIPT" 15m >/dev/null 2>&1
  local rc=$?
  set -e
  if [[ "$rc" -eq "$expected" ]]; then
    pass "fixture $name → exit $expected"
  else
    fail "fixture $name expected $expected got $rc"
  fi
}

run_fix empty 2 ""
complete=$'AVAudioEngine started — recording\nDictation hold finished with audio frames'
run_fix started_only 2 "AVAudioEngine started — recording"
run_fix frames_only 2 "Dictation hold finished with audio frames"
run_fix started_and_captured 0 "$complete"
run_fix no_frames 1 $'AVAudioEngine started — recording\nDictation hold ended without confirmed audio frames'
run_fix new_start_without_frames 2 "$complete"$'\nAVAudioEngine started — recording'
run_fix stale_frames_after_failure 1 $'AVAudioEngine started — recording\nmic start failed\nDictation hold finished with audio frames'
run_fix zero_audio 1 "$complete"$'\nNo audio captured.'
run_fix failed 1 "mic start failed: input format 0 ch"
run_fix timeout 1 "AVAudioEngine start timed out after 2.0s"
run_fix nsexc 1 "bindInputNode: NSException AVAudioEngineGraph::Initialize"
run_fix fail_then_start 0 $'mic start failed\n'"$complete"
run_fix start_then_fail 1 $'AVAudioEngine started — recording\nmic start failed'
run_fix test_host_only 2 "$complete" \
  '/tmp/DerivedData/Build/Products/Debug/Murmur.app/Contents/MacOS/Murmur' \
  '2026-10-11 07:41:00.000000-0400' 5678
run_fix test_host_after_launch 2 "$complete" \
  '/tmp/DerivedData/Build/Products/Debug/Murmur.app/Contents/MacOS/Murmur'
run_fix installed_before_launch 2 "$complete" \
  '/Applications/Murmur.app/Contents/MacOS/Murmur' '2026-10-11 07:41:00.000000-0400'
run_fix installed_other_pid 2 "$complete" \
  '/Applications/Murmur.app/Contents/MacOS/Murmur' '2026-10-11 07:44:00.000000-0400' 5678
run_fix missing_identity 2 "$complete" '' ''
# Shapes `log --style json` emits that Python 3.9's fromisoformat() rejects.
run_fix ts_short_fraction 0 "$complete" \
  '/Applications/Murmur.app/Contents/MacOS/Murmur' '2026-10-11 07:44:00.5-0400'
run_fix ts_zulu 0 "$complete" \
  '/Applications/Murmur.app/Contents/MacOS/Murmur' '2026-10-11T11:44:00.000Z'
run_fix invalid_timestamp 2 "$complete" \
  '/Applications/Murmur.app/Contents/MacOS/Murmur' 'not-a-timestamp'

# Generation-tagged holds: the newest hold attempt decides the result.
run_fix gen_pass 0 $'HOTKEY HOLD BEGIN 1\nAVAudioEngine started — recording; hold=1\nDictation hold finished with audio frames; hold=1'
run_fix gen_pass_then_newer_blocked 1 $'HOTKEY HOLD BEGIN 1\nAVAudioEngine started — recording; hold=1\nDictation hold finished with audio frames; hold=1\nHOTKEY HOLD BEGIN 2\nHOTKEY HOLD BLOCKED 2 — Secure Input before capture'
run_fix gen_pass_then_newer_begun 2 $'HOTKEY HOLD BEGIN 1\nAVAudioEngine started — recording; hold=1\nDictation hold finished with audio frames; hold=1\nHOTKEY HOLD BEGIN 2'
run_fix gen_pass_then_newer_no_frames 1 $'HOTKEY HOLD BEGIN 1\nAVAudioEngine started — recording; hold=1\nDictation hold finished with audio frames; hold=1\nHOTKEY HOLD BEGIN 2\nAVAudioEngine started — recording; hold=2\nDictation hold ended without confirmed audio frames; hold=2'
run_fix gen_fail_then_newer_pass 0 $'HOTKEY HOLD BEGIN 1\nmic start failed; hold=1 — input format 0 ch\nHOTKEY HOLD BEGIN 2\nAVAudioEngine started — recording; hold=2\nDictation hold finished with audio frames; hold=2'
run_fix gen_blocked_before_startup 1 "HOTKEY HOLD BLOCKED 1 — Secure Input before capture"
run_fix gen_blocked_mid_hold 1 $'HOTKEY HOLD BEGIN 1\nAVAudioEngine started — recording; hold=1\nHOTKEY HOLD BLOCKED 1 — Secure Input during capture'
run_fix gen_permission_denied 1 $'HOTKEY HOLD BEGIN 1\nMicrophone permission denied; hold=1'
run_fix gen_stale_frames_old_hold 2 $'HOTKEY HOLD BEGIN 1\nAVAudioEngine started — recording; hold=1\nDictation hold finished with audio frames; hold=1\nHOTKEY HOLD BEGIN 2\nDictation hold finished with audio frames; hold=1'
run_fix gen_frames_without_start 2 $'HOTKEY HOLD BEGIN 1\nDictation hold finished with audio frames; hold=1'
run_fix gen_old_failure_does_not_poison_new 0 $'HOTKEY HOLD BEGIN 1\nAVAudioEngine started — recording; hold=1\nmic start failed; hold=1\nHOTKEY HOLD BEGIN 2\nAVAudioEngine started — recording; hold=2\nDictation hold finished with audio frames; hold=2'
run_fix gen_untagged_failure_after_begin 1 $'HOTKEY HOLD BEGIN 1\nAVAudioEngine started — recording; hold=1\nAVAudioEngine start timed out after 2.0s'
run_fix gen_new_after_legacy_pass 2 "$complete"$'\nHOTKEY HOLD BEGIN 2'
run_fix gen_new_after_legacy_hold_started 2 $'HOTKEY HOLD BEGIN 1\nAVAudioEngine started — recording; hold=1'
run_fix gen_pass_then_failure_tagged 1 $'HOTKEY HOLD BEGIN 1\nAVAudioEngine started — recording; hold=1\nDictation hold finished with audio frames; hold=1\nAVAudioEngine start failed; hold=1: boom'
# A failed start retried within the same hold resets failure/frame state; the
# retry still needs its own successful start followed by frames.
run_fix gen_same_hold_retry_passes 0 $'HOTKEY HOLD BEGIN 1\nmic start failed; hold=1 — input format 0 ch\nAVAudioEngine started — recording; hold=1\nDictation hold finished with audio frames; hold=1'
run_fix gen_same_hold_retry_after_start_passes 0 $'HOTKEY HOLD BEGIN 1\nAVAudioEngine started — recording; hold=1\nAVAudioEngine start failed; hold=1: boom\nAVAudioEngine started — recording; hold=1\nDictation hold finished with audio frames; hold=1'
run_fix gen_same_hold_retry_without_frames 2 $'HOTKEY HOLD BEGIN 1\nmic start failed; hold=1\nAVAudioEngine started — recording; hold=1'
run_fix gen_same_hold_frames_then_fail_then_retry 2 $'HOTKEY HOLD BEGIN 1\nAVAudioEngine started — recording; hold=1\nDictation hold finished with audio frames; hold=1\nmic start failed; hold=1\nAVAudioEngine started — recording; hold=1'
# Newest generation wins monotonically even if a stale older hold event appears.
run_fix gen_stale_older_failure_after_pass 0 $'HOTKEY HOLD BEGIN 2\nAVAudioEngine started — recording; hold=2\nDictation hold finished with audio frames; hold=2\nmic start failed; hold=1'
run_fix gen_older_begin_after_newer 0 $'HOTKEY HOLD BEGIN 2\nAVAudioEngine started — recording; hold=2\nDictation hold finished with audio frames; hold=2\nHOTKEY HOLD BEGIN 1'
# In generation mode untagged start/frames are not credited to the new hold.
run_fix gen_untagged_success_ignored 2 $'HOTKEY HOLD BEGIN 1\nAVAudioEngine started — recording\nDictation hold finished with audio frames'
run_fix gen_mixed_legacy_fail_then_tagged_pass 0 $'mic start failed\nHOTKEY HOLD BEGIN 2\nAVAudioEngine started — recording; hold=2\nDictation hold finished with audio frames; hold=2'

echo ""
if [[ "$FAIL" -ne 0 ]]; then
  echo "ORACLE FAILED"
  exit 1
fi
echo "ORACLE OK — dictation-start helpers"
