#!/usr/bin/env bash
set -euo pipefail

[[ ${RUNNER_ENVIRONMENT:-} == github-hosted && -n ${RUNNER_TEMP:-} ]]
tools=scripts/live-dictation
work=$(mktemp -d "$RUNNER_TEMP/live-dictation.XXXXXX")
evidence="$RUNNER_TEMP/live-dictation-diagnostics"
mkdir -p "$evidence"
hold_count=5
if [[ ${LIVE_PAIR_ONLY:-0} == 1 ]]; then hold_count=2; fi
domain=com.matt.voice-dictation
install=/Applications/Murmur.app
image="$install/Contents/MacOS/Murmur"
data="$HOME/Library/Application Support/Voice"
engine=${LIVE_ENGINE:-appleSpeech}
records="$data/Recordings"
driver_app="$work/LiveDictationDriver.app"
driver="$driver_app/Contents/MacOS/Driver"
predicate="processImagePath == \"$image\" AND subsystem == \"$domain\""
oracle=scripts/oracle-dictation-start.sh
touch "$work/start"

diagnostics() {
    local code=$?
    if [[ -n ${audio_stream_pid:-} ]]; then
        kill "$audio_stream_pid" 2>/dev/null || true
        wait "$audio_stream_pid" 2>/dev/null || true
    fi
    launchctl unsetenv VOICE_DEBUG || true
    if [[ "$code" != 0 ]]; then
        if [[ -n "${debug_log:-}" && -f "$debug_log" ]]; then
            cp "$debug_log" "$evidence/voice-debug.log"
            tail -100 "$debug_log" || true
        fi
        /usr/bin/log show --last 5m --style compact --predicate \
            "$predicate" > "$evidence/unified.log" || true
        if [[ -f ${LIVE_AUDIO_START_LOG:-} ]]; then
            cp "$LIVE_AUDIO_START_LOG" "$evidence/live-audio-start.log"
        fi
        tail -100 "$evidence/unified.log" || true
        find "$HOME/Library/Logs/DiagnosticReports" -name 'Murmur-*.ips' -newer "$work/start" \
            -exec head -n 1 {} \; 2>/dev/null || true
    fi
    exit "$code"
}
trap diagnostics EXIT

snapshot_quit() {
    /bin/ps -ww -p "$pid" -o pid=,ppid=,stat=,etime=,comm= | tee "$evidence/process.txt" || true
    /usr/sbin/screencapture -x "$evidence/quit.png" || true
    /usr/bin/sample "$pid" 2 1 -file "$evidence/quit.sample.txt" || true
    if [[ -f "$debug_log" ]]; then
        grep 'QUIT TRACE' "$debug_log" | tail -20 || true
    fi
}

# Fresh guest only: refuse to merge into an existing install or profile.
if [[ -e "$install" || ( -e "$data" && "$engine" != cohereTranscribe2Nano ) ]]; then
    echo "::error::Refusing to use an existing Murmur install or profile."
    exit 1
fi
mkdir -p "$(dirname "$driver")"
cat > "$driver_app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Driver</string>
<key>CFBundleIdentifier</key><string>org.murmur.ci.live-dictation</string>
<key>CFBundleName</key><string>Live Dictation Driver</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSBackgroundOnly</key><true/>
</dict></plist>
PLIST
xcrun swiftc "$tools/Driver.swift" -o "$driver"
codesign --force --sign - "$driver_app"
built="$1/Murmur.app"
codesign --force --deep --sign - "$built"
sudo -n ditto "$built" "$install"
codesign --verify --deep --strict "$install"
/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$install/Contents/Info.plist"
build=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$install/Contents/Info.plist")
echo "Build: $build"
bash "$tools/permissions.sh"

# The cask installs the official driver package. Its reboot suggestion is not
# an acceptance check: `route` verifies a live HAL input AND output.
sudo -n launchctl kickstart -k system/com.apple.audio.coreaudiod
"$driver" route

for fixture in sentence quiet silent first second; do
    python3 "$tools/audio.py" make "$fixture" "$work/$fixture.wav"
done
speech=0
case "$engine" in
    appleSpeech)
        "$driver" speech || speech=$?
        case "$speech" in
            0) ;;
            3) echo "::warning::Apple Speech asset unavailable; checking capture, not typed text." ;;
            *) exit "$speech" ;;
        esac
        ;;
    cohereTranscribe2Nano) test -f "$data/Cohere/runtime/hosted-ci/.installed" ;;
    *) echo "::error::Unsupported hosted speech engine: $engine"; exit 1 ;;
esac
defaults write "$domain" voice.onboardingComplete -bool true
defaults write "$domain" voice.settings.activationKey -string rightOption
defaults write "$domain" voice.settings.selectedLocalModel -string "$engine"
defaults write "$domain" voice.settings.selectedLanguage -string en
if [[ ${LIVE_DISMISS_RELEASE_NOTES:-0} == 1 ]]; then
    defaults write "$domain" whatsNew.lastSeenBuild -string "$build"
fi
for key in useCloudEngine useSelfHostedServer playDictationSound voiceIsolation; do
    defaults write "$domain" "voice.settings.$key" -bool false
done

# Hold from a real focused editor, even if this runner lacks Speech assets.
debug_log="$(getconf DARWIN_USER_TEMP_DIR)voice-debug.log"
test ! -e "$debug_log"
launchctl setenv VOICE_DEBUG 1
open "$install"
printf 'Murmur test\n' > "$work/target.txt"
open -a TextEdit "$work/target.txt"
pid=
for ((n=0; n<50; n++)); do
    pid=$(/bin/ps -axww -o pid=,comm= | awk -v image="$image" '$2 == image {print $1}')
    [[ -n "$pid" ]] && break
    sleep 0.2
done
[[ "$pid" =~ ^[0-9]+$ ]]
export LIVE_AUDIO_START_LOG="$work/live-audio-start.log"
# `script` gives log stream a terminal so start events reach the driver promptly
# even while stdout is captured to a file. Filter to the exact installed PID.
/usr/bin/script -q /dev/null /usr/bin/log stream --style compact --predicate \
    "$predicate AND category == \"audio\" AND processIdentifier == $pid" > "$LIVE_AUDIO_START_LOG" 2>&1 &
audio_stream_pid=$!
launch=$(python3 - "$pid" <<'PY'
from datetime import datetime
import subprocess
import sys
started = subprocess.check_output(
    ["/bin/ps", "-p", sys.argv[1], "-o", "lstart="], text=True, env={"LC_ALL": "C"}
)
print(datetime.strptime(started.strip(), "%a %b %d %H:%M:%S %Y").astimezone().isoformat())
PY
)
# AppDelegate starts a HID tap labelled with its initial fn/Globe default,
# then applies the saved activation key without restarting that tap.
# The first actual Right Option edges below verify the effective setting.
for ((n=0; n<30; n++)); do
    if [[ -f "$debug_log" ]] && grep -q 'TAP INSTALLED' "$debug_log"; then break; fi
    kill -0 "$pid"
    sleep 0.5
done
if [[ "$n" == 30 ]]; then
    if [[ -f "$debug_log" ]]; then grep -E 'TAP INSTALL' "$debug_log" || true; fi
    echo "::error::Murmur did not install its HID tap."
    exit 1
fi
open -a TextEdit "$work/target.txt"
for ((n=0; n<40; n++)); do
    # `log stream` prints the column headings only with its first event.
    if grep -q 'Filtering the log data using' "$LIVE_AUDIO_START_LOG"; then break; fi
    kill -0 "$audio_stream_pid"
    sleep 0.05
done
if [[ "$n" == 40 ]]; then
    echo "::error::The hosted audio log stream did not start."
    exit 1
fi

recordings() {
    if [[ -d "$records" ]]; then
        find "$records" -type f -name 'voice-*.caf' | sort
    fi
}

match_saved() {
    local fixture=$1 before=$2 path stat previous=
    # Only a newly retained file is eligible. Retention copies into its
    # final name, so let its size settle before reading it.
    for ((n=0; n<80; n++)); do
        kill -0 "$pid"
        recordings > "$work/current"
        path=$(comm -13 "$before" "$work/current")
        if [[ -n "$path" ]]; then
            stat=$(stat -f '%z' "$path")
            if [[ "$stat" != 0 && "$previous" == "$path:$stat" ]]; then
                if ! python3 "$tools/audio.py" check "$work/$fixture.wav" "$path"; then
                    echo "::error::Retained audio did not match $fixture."
                    return 1
                fi
                echo "PASS $fixture: retained waveform including the ending"
                return
            fi
            previous="$path:$stat"
        fi
        sleep 0.25
    done
    echo "::error::No matching retained audio for $fixture."
    return 1
}

if [[ "$hold_count" == 5 ]]; then
echo "Scenario: sentence with release at the end of pineapple"
recordings > "$work/before-sentence"
"$driver" hold "$work/sentence.wav"
match_saved sentence "$work/before-sentence"
grep -q 'rightOption DOWN' "$debug_log"
grep -q 'rightOption RELEASE' "$debug_log"
bash "$oracle"
if [[ "$speech" == 0 ]]; then
    # Commit TextEdit's actual text to the already-open plain text document.
    # Do not read the app clipboard or History as a proxy for text delivery.
    for ((n=0; n<60; n++)); do
        "$driver" save-text
        if grep -Eiq 'the final word is pineapple' "$work/target.txt"; then break; fi
        kill -0 "$pid"
        sleep 0.5
    done
    if ! grep -Eiq 'the final word is pineapple' "$work/target.txt"; then
        echo "::error::$engine was available, but the fixture text did not reach TextEdit."
        exit 1
    fi
    echo "PASS focused text: The final word is pineapple"
fi

echo "Scenario: short, quiet speech"
recordings > "$work/before-quiet"
"$driver" hold "$work/quiet.wav" quiet
match_saved quiet "$work/before-quiet"
bash "$oracle"

echo "Scenario: silent input (negative control)"
recordings > "$work/before-silent"
"$driver" hold "$work/silent.wav"
# Wait for verified stop/grace and compare any retained output. HAL can
# supply valid but silent frames: a green start oracle is not a content pass.
sleep 1
bash "$oracle"
recordings > "$work/after-silent"
while IFS= read -r path; do
    rc=0
    python3 "$tools/audio.py" check "$work/sentence.wav" "$path" || rc=$?
    test "$rc" == 1
done < <(comm -13 "$work/before-silent" "$work/after-silent")
echo "PASS negative control: a real silent hold did not pass the content check."
fi

echo "Scenario: consecutive takes followed immediately by normal quit"
recordings > "$work/before-pair"
quit_method=${LIVE_QUIT_METHOD:-quit}
if [[ "$quit_method" == quit-keyboard ]]; then
    # Make Murmur the keyboard target before the takes. A background driver
    # cannot reliably steal focus from TextEdit after the final key release.
    open "$install"
fi
"$driver" hold "$work/first.wav"
"$driver" hold "$work/second.wav"
"$driver" "$quit_method"
# No wait for History before requesting quit; the app must settle both takes.
start_quit=$SECONDS
while (( SECONDS - start_quit < 10 )); do
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    sleep 0.1
done
if kill -0 "$pid" 2>/dev/null; then
    echo "::error::Murmur did not complete a normal quit in 10 seconds."
    snapshot_quit
    exit 1
fi
echo "PASS normal quit: installed Murmur pid=$pid exited within $((SECONDS - start_quit + 1))s."
recordings > "$work/after-pair"
comm -13 "$work/before-pair" "$work/after-pair" > "$work/pair"
# Assert exact installed-process identity and newest hold after the process
# has quit. The same oracle classifies the original unified log and checks IPS.
for ((n=0; n<10; n++)); do
    /usr/bin/log show --last 15m --style json \
        --predicate "$predicate AND category == \"audio\" AND processIdentifier == $pid" > "$work/audio-log.json"
    if python3 - "$work/audio-log.json" "$hold_count" <<'PY'
import json
import sys
rows = json.load(open(sys.argv[1]))
begins = [row for row in rows if "HOTKEY HOLD BEGIN" in row.get("eventMessage", "")]
sys.exit(0 if len(begins) == int(sys.argv[2]) else 1)
PY
    then break; fi
    sleep 0.5
done
test "$n" -lt 10
ORACLE_DICTATION_LOG_FILE="$work/audio-log.json" ORACLE_DICTATION_PID="$pid" \
    ORACLE_DICTATION_LAUNCH_TIME="$launch" bash "$oracle"
python3 - "$data/history.json" "$work" "$tools/audio.py" <<'PY'
import json
from collections import Counter
from pathlib import Path
import subprocess
import sys

history_path, work, comparator = map(Path, sys.argv[1:])
history = json.loads(history_path.read_text())
linked = Counter(entry.get("audioPath") for entry in history if entry.get("kind", "Dictation") == "Dictation")
captures = (work / "pair").read_text().splitlines()
if len(captures) != 2:
    sys.exit(f"Expected two distinct CAFs after quit, found {len(captures)}.")
for fixture in ("first", "second"):
    matches = []
    for path in captures:
        result = subprocess.run(
            [sys.executable, comparator, "check", work / f"{fixture}.wav", path],
            capture_output=True, text=True,
        )
        if result.returncode == 0:
            print(result.stdout.strip())
            matches.append(path)
        elif result.returncode != 1:
            sys.exit(result.stderr or result.stdout)
    if len(matches) != 1 or linked[matches[0]] != 1:
        sys.exit(f"{fixture}: no unique content match linked by History after quit.")
    captures.remove(matches[0])
    print(f"PASS {fixture}: waveform through last word and History link survived normal quit.")
PY
if find "$HOME/Library/Logs/DiagnosticReports" -name 'Murmur-*.ips' -newer "$work/start" -print -quit 2>/dev/null | grep -q .; then
    echo "::error::Murmur produced a crash report during the live test."
    exit 1
fi
