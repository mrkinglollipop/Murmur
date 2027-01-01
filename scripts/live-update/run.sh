#!/usr/bin/env bash
set -euo pipefail

[[ ${RUNNER_ENVIRONMENT:-} == github-hosted && $(uname -m) == arm64 ]]
work=$(mktemp -d "$RUNNER_TEMP/public-update.XXXXXX")
evidence="$RUNNER_TEMP/public-update-evidence"
mkdir -p "$evidence"
domain=com.matt.voice-dictation
install=/Applications/Murmur.app
image="$install/Contents/MacOS/Murmur"
profile="$HOME/Library/Application Support/Voice"
history="$profile/history.json"
live=scripts/live-dictation
driver_app="$work/LiveDictationDriver.app"
driver="$driver_app/Contents/MacOS/Driver"
downloads=https://github.com/mrkinglollipop/Murmur-updates/releases/download
old=${UPDATE_FROM:-}
new=${UPDATE_TO:-}
pid=
stream=
mount=
stage=setup
touch "$work/start"

fail() {
    echo "::error::$stage: $*"
    exit 1
}

cleanup() {
    local rc=$?
    set +e
    if [[ $rc != 0 ]]; then
        echo "::error::Stopped at: $stage"
        /usr/sbin/screencapture -x "$evidence/failure.png"
        if [[ -x "$driver" && -n "$pid" ]]; then
            "$driver" update-ui inspect "$pid" > "$evidence/failure-ax.txt" 2>&1
        fi
        /usr/bin/log show --last 10m --style compact --info --predicate \
            'subsystem == "com.matt.voice-dictation" OR subsystem BEGINSWITH "org.sparkle-project" OR process CONTAINS[c] "Autoupdate" OR process CONTAINS[c] "Installer" OR senderImagePath CONTAINS[c] "Sparkle.framework"' \
            > "$evidence/updater.log"
        find "$HOME/Library/Logs/DiagnosticReports" -name 'Murmur-*.ips' -newer "$work/start" \
            -exec cp {} "$evidence/" \; 2>/dev/null
        [[ ! -f ${debug_log:-} ]] || cp "$debug_log" "$evidence/voice-debug.log"
        tail -70 "$evidence/updater.log"
    fi
    [[ -z "$stream" ]] || kill "$stream" 2>/dev/null
    [[ -z "$mount" ]] || hdiutil detach "$mount"
    launchctl unsetenv VOICE_DEBUG
    exit "$rc"
}
trap cleanup EXIT
test ! -e "$install" && test ! -e "$profile" || fail "Existing install or profile on guest"

stage="select public releases"
if [[ -z "$old" || -z "$new" ]]; then
    pair=$(gh api --paginate --slurp repos/mrkinglollipop/Murmur-updates/releases |
        jq -er '[.[][] | select(.draft == false and .prerelease == false)
            | select(.tag_name | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))
            | . as $release
            | select(any(.assets[]; .name == ("Murmur-" + ($release.tag_name | ltrimstr("v")) + ".dmg")))
            ] | sort_by(.published_at) | .[-2:] | select(length == 2)
            | map(.tag_name | ltrimstr("v")) | @tsv')
    IFS=$'\t' read -r previous latest <<< "$pair"
    old=${old:-$previous}
    new=${new:-$latest}
fi
semver='^[0-9]+\.[0-9]+\.[0-9]+$'
[[ "$old" =~ $semver && "$new" =~ $semver ]] || fail "Use versions such as 0.1.60 (without v)"
python3 - "$old" "$new" <<'PY' || fail "The starting version must be lower than the offered version"
import sys
old, new = (tuple(map(int, version.split("."))) for version in sys.argv[1:])
sys.exit(old >= new)
PY
echo "Public update under test: $old -> $new"

mkdir -p "$(dirname "$driver")"
cat > "$driver_app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Driver</string>
<key>CFBundleIdentifier</key><string>org.murmur.ci.live-dictation</string>
<key>CFBundleName</key><string>Live Update Driver</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSBackgroundOnly</key><true/>
</dict></plist>
PLIST
python3 - "$live/Driver.swift" "$work/main.swift" <<'PY'
from pathlib import Path
import sys
source, main = map(Path, sys.argv[1:])
text = source.read_text()
entry = '    case "route":'
assert text.count(entry) == 1
main.write_text(text.replace(entry, '    case "update-ui":\n        try UpdateUI.run(commandArguments)\n' + entry))
PY
xcrun swiftc "$work/main.swift" scripts/live-update/UpdateUI.swift -o "$driver"
codesign --force --sign - "$driver_app"

bash "$live/permissions.sh" # Exactly once, before launching either release.
sudo -n launchctl kickstart -k system/com.apple.audio.coreaudiod
"$driver" route
for fixture in sentence second; do
    python3 "$live/audio.py" make "$fixture" "$work/$fixture.wav"
done

plist() { /usr/libexec/PlistBuddy -c "Print $2" "$1/Contents/Info.plist"; }
short_version() { plist "$1" CFBundleShortVersionString; }
version() { printf '%s (%s)\n' "$(plist "$1" CFBundleShortVersionString)" "$(plist "$1" CFBundleVersion)"; }
attach() {
    mkdir -p "$work/mount-$1"
    mount="$work/mount-$1"
    hdiutil attach "$work/$1.dmg" -nobrowse -readonly -mountpoint "$mount"
}
detach() { hdiutil detach "$mount"; mount=; }
running() { /bin/ps -axww -o pid=,comm= | awk -v image="$image" '$2 == image {print $1}'; }

stage="install public $old DMG"
for v in "$old" "$new"; do
    curl -fLsS --retry 2 --max-time 120 "$downloads/v$v/Murmur-$v.dmg" -o "$work/$v.dmg"
done
shasum -a 256 "$work/$old.dmg" "$work/$new.dmg"
attach "$old"
test "$(short_version "$mount/Murmur.app")" = "$old"
old_build=$(plist "$mount/Murmur.app" CFBundleVersion)
ditto "$mount/Murmur.app" "$install"
detach
codesign --verify --deep --strict --verbose=2 "$install"
echo "Installed $(version "$install") at $install"
test "$(plist "$install" SUFeedURL)" = "$downloads/appcast/appcast.xml"
echo "Embedded feed: $(plist "$install" SUFeedURL)"

defaults write "$domain" voice.onboardingComplete -bool true
# Right Option is not the factory default; the synthetic Right Option holds
# prove the saved preference was applied before AND after the replacement.
defaults write "$domain" voice.settings.activationKey -string rightOption
defaults write "$domain" voice.settings.selectedLocalModel -string appleSpeech
defaults write "$domain" voice.settings.selectedLanguage -string en
defaults write "$domain" whatsNew.lastSeenBuild -string "$old_build"
for key in useCloudEngine useSelfHostedServer playDictationSound voiceIsolation; do
    defaults write "$domain" "voice.settings.$key" -bool false
done
debug_log="$(getconf DARWIN_USER_TEMP_DIR)voice-debug.log"
launchctl setenv VOICE_DEBUG 1
open "$install"
for ((n=0; n<80; n++)); do
    pid=$(running)
    [[ $pid =~ ^[0-9]+$ ]] && break
    sleep 0.25
done
[[ $pid =~ ^[0-9]+$ ]] || fail "initial launch did not yield one installed process"

dictate() {
    local fixture=$1
    printf 'Murmur public update test\n' > "$work/$fixture.txt"
    open -a TextEdit "$work/$fixture.txt"
    export LIVE_AUDIO_START_LOG="$evidence/audio-$fixture.log"
    /usr/bin/script -q /dev/null /usr/bin/log stream --style compact --predicate \
        "processIdentifier == $pid AND processImagePath == \"$image\" AND category == \"audio\"" \
        > "$LIVE_AUDIO_START_LOG" 2>&1 &
    stream=$!
    for ((n=0; n<50; n++)); do
        if grep -q 'Filtering the log data using' "$LIVE_AUDIO_START_LOG"; then break; fi
        kill -0 "$pid"
        sleep 0.1
    done
    ((n < 50)) || fail "audio log stream did not become ready"
    "$driver" hold "$work/$fixture.wav"
    kill "$stream" 2>/dev/null || true
    wait "$stream" 2>/dev/null || true
    stream=
    python3 scripts/live-update/histories.py "$history" "$work" "$fixture"
}

stage="create History and retained audio on $old"
dictate sentence
test "$(defaults read "$domain" voice.settings.activationKey)" = rightOption

stage="open Sparkle offer through the app menu"
"$driver" update-ui check "$pid"
for ((n=0; n<75; n++)); do
    rc=0
    "$driver" update-ui offer "$pid" "$new" 2>"$work/ui-error" || rc=$?
    if ((rc == 0)); then break; fi
    if ((rc != 3)); then fail "$(cat "$work/ui-error")"; fi
    sleep 0.5
done
((n < 75)) || fail "no verifiable $new Sparkle offer in 38 seconds"
"$driver" update-ui inspect "$pid" > "$evidence/offer-ax.txt"
/usr/sbin/screencapture -x "$evidence/offer.png"
test -s "$evidence/offer.png"

stage="let Sparkle install and relaunch"
old_pid=$pid
"$driver" update-ui accept "$pid" "$new"
start=$SECONDS
confirmed=0
while ((SECONDS - start < 180)); do
    candidate=$(running)
    if [[ $candidate =~ ^[0-9]+$ && $candidate != "$old_pid" ]] &&
        ! kill -0 "$old_pid" 2>/dev/null && [[ $(short_version "$install") == "$new" ]]; then
        pid=$candidate
        break
    fi
    if [[ "$candidate" == "$old_pid" && "$confirmed" == 0 ]]; then
        rc=0
        "$driver" update-ui confirm "$old_pid" 2>"$work/ui-error" || rc=$?
        case "$rc" in
            0) confirmed=1 ;;
            3) ;;
            *) fail "$(cat "$work/ui-error")" ;;
        esac
    fi
    sleep 0.5
done
[[ "$pid" != "$old_pid" ]] || fail "Sparkle did not replace the old PID with a running $new within 180 seconds"
echo "PASS automatic relaunch: $old_pid → $pid at $image ($(version "$install")); no second launch request."
codesign --verify --deep --strict --verbose=2 "$install"
codesign -dv --verbose=4 "$install" 2> "$evidence/installed-signature.txt"
for ((n=0; n<50; n++)); do
    rc=0
    "$driver" update-ui foreground "$pid" > "$evidence/relaunched-ax.txt" || rc=$?
    if ((rc == 0)); then break; fi
    ((rc == 3)) || fail "Could not inspect the relaunched Murmur process"
    sleep 0.25
done
((n < 50)) || fail "No relaunched window to screenshot"
/usr/sbin/screencapture -x "$evidence/relaunched.png"
test -s "$evidence/relaunched.png"

stage="verify state and capture after Sparkle"
test "$(defaults read "$domain" voice.settings.activationKey)" = rightOption
echo "PASS retained setting: Right Option"
python3 scripts/live-update/histories.py "$history" "$work" preserved
dictate second
python3 scripts/live-update/histories.py "$history" "$work" preserved
test "$(running)" = "$pid"

stage="compare installed app with the public $new DMG"
attach "$new"
test "$(short_version "$mount/Murmur.app")" = "$new"
test "$(version "$install")" = "$(version "$mount/Murmur.app")"
codesign --verify --deep --strict --verbose=2 "$mount/Murmur.app"
codesign -dv --verbose=4 "$mount/Murmur.app" 2> "$evidence/public-dmg-signature.txt"
diff -qr "$mount/Murmur.app" "$install"
# diff compares file content; rsync additionally verifies the symlink targets.
rsync -rlnc --delete --itemize-changes "$mount/Murmur.app/" "$install/" > "$work/bundle-diff"
if [[ -s "$work/bundle-diff" ]]; then cat "$work/bundle-diff"; fail "bundle comparison differed"; fi
grep '^CDHash=' "$evidence/installed-signature.txt" > "$work/installed-hash"
grep '^CDHash=' "$evidence/public-dmg-signature.txt" > "$work/public-hash"
cmp "$work/installed-hash" "$work/public-hash"
cat "$work/installed-hash"
detach
test -z "$(find "$HOME/Library/Logs/DiagnosticReports" -name 'Murmur-*.ips' -newer "$work/start" -print -quit 2>/dev/null || true)" ||
    fail "Murmur generated a crash report"
echo "PASS installed bundle matches the public DMG (file contents, symlinks, CDHash)."
