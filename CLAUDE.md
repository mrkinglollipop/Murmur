# CLAUDE.md

Agent / maintainer notes for Murmur. Product docs for humans: [`README.md`](README.md).
Starting cold? Read [`HANDOFF.md`](HANDOFF.md) first (current state, open work, code map, release flow).

## What this is

macOS 26+ menu-bar push-to-talk dictation. The product is `Murmur.app`; the
Swift module remains `Voice` — intentional post-rebrand residue. Do **not**
rename the module, bundle ID (`com.matt.voice-dictation`), Keychain service
(`com.matt.voice-dictation.apikeys`), or data directory
(`~/Library/Application Support/Voice/`). TCC grants, stored API keys, and
user data are keyed to these identifiers.

## iOS keyboard

Separate XcodeGen project under [`ios/`](ios/README.md). Do **not** add those
targets to the Mac `project.yml`. Spike shipped in PR #35; that README is the
in-repo worksheet. Linux cloud agents cannot build or device-test it.

## Single edition

There is no separate Pro edition: the former `pro` branch was folded into
`main` (2026-10-29). The clipboard manager (`ClipboardCrypto`, `ClipboardStore`,
`ClipboardWatcher`, `ClipboardView`, `RootTab.clipboard`) ships to everyone.
The Supabase sign-in, entitlement checks and `murmur://` Mac URL scheme were
deleted, and the app updates from the public Sparkle feed. Old Supabase
Keychain items may linger on machines that ran Pro builds; leave them alone
(no launch-time Keychain sweeps).

## Setup

```bash
cp Config/Team.xcconfig.example Config/Team.xcconfig   # XcodeGen requires this file
xcodegen generate
```

## Verify

Build + unit suite (necessary; **not** a dictation product pass):

```bash
xcodebuild -scheme Voice -configuration Debug build CODE_SIGNING_ALLOWED=NO
# → ** BUILD SUCCEEDED **

xcodebuild test -scheme VoiceTests -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO
# → expect a green suite (method count drifts as tests are added)
```

**Product oracle (AudioRecorder / HAL / `engine.start` / `bindInputNode`):**
VoiceTests went green twice on 2026-08-17 while every dictation hold either
SIGABRT'd (`prepare()` before CurrentDevice) or HUD-failed (0-ch graph bound
Continuity iPhone). The oracle accepts only audio events from the running installed copy at
`/Applications/Murmur.app`, matching its PID and image path, at or after that
process's launch time. VoiceTests host logs and events before launch cannot pass.
After those files change: `install-local.sh`, one fn-hold, then:

```bash
bash scripts/oracle-dictation-start.sh
# 0 = engine started and delivered audio frames this window
# 1 = crash or mic start failed
# 2 = no complete hold in the window — not a pass; do not Sparkle
```

**Hosted live dictation:** [macOS Live Dictation](.github/workflows/macos-live-dictation.yml)
runs on a standard Apple Silicon runner for recording- and quit-path PRs, or on demand
from Actions → macOS Live Dictation → Run workflow. **Before publishing, run it
manually on the exact release commit (`app_ref` = full commit SHA) and require a
pass; it replaces a person's test dictation.** It uses the installed,
ad-hoc-signed build and actual HID events with a BlackHole virtual microphone.
It checks the hold oracle, waveform content through the final words (including
a short, quiet take), and two back-to-back takes saved after normal quit.
A silent take must not match. When the runner can install the Apple Speech
asset, the sentence must also appear in a focused editor.

This is not proof of the Developer ID build, permission prompts, physical
microphones (including built-in voice processing), the fn/Globe key, or cloud
streaming. The default run does not exercise Cohere; a manual run can select
Cohere Nano. Keep the signed-app smoke check for the release: the hosted pass
replaces a person's test dictation, not that check. A runner setup failure is
not a dictation pass.

**Public update smoke test:** Run [macOS Public Update](.github/workflows/macos-public-update.yml)
after publishing: it uses the live public Sparkle feed. In Actions, set `from` and `to`,
or leave them blank to test the second-newest public release updating to the newest.

Offline encode check (Linux-safe):
`bash scripts/test-oracle-dictation-start-helpers.sh` → `ORACLE OK`.

Do not cut Sparkle on VoiceTests-only after those changes. Public feed ≠
`/Applications` after `install-local.sh`.

Run generate + build + test after any change to `project.yml` — it regenerates
both the Xcode project and `Info.plist`.

## Install locally

`bash scripts/install-local.sh` — Release build, signed with the Developer ID
identity (certificate must be installed), installs to `/Applications/Murmur.app`.
After AudioRecorder / HAL / engine.start / bind changes, a green install is
still not a product pass until `oracle-dictation-start.sh` exits 0.

## Conventions

- Branches: `feat/<slug>` / `fix/<slug>`. Conventional commits. Prefer GitHub
  PRs with merge commits.
- Tests accompany behavior changes.
- Stitch-pipeline changes: add a synthetic replay fixture under
  `Tests/VoiceTests/Fixtures/` before fixing the bug. `StitchReplayTests`
  replays those fixtures through the real ingestion path. See the fixture
  directory's README for the format and privacy constraints.

## Sharp edges

- Signing is Manual with a stable Developer ID (not ad-hoc) — TCC binds
  permission grants to the signing identity. Read the comment block above
  `CODE_SIGN_STYLE` in `project.yml` before changing signing settings.
- `project.yml` requires the naming trio together: `productName: Murmur`,
  `PRODUCT_NAME: Murmur`, `PRODUCT_MODULE_NAME: Voice`. Dropping any one
  breaks the product name or `@testable import Voice` in tests.
- `VOICE_DEBUG=1` enables debug logging to
  `NSTemporaryDirectory()/voice-debug.log` (owner-only `0o600`). On macOS that
  is typically under `$(getconf DARWIN_USER_TEMP_DIR)voice-debug.log`.
  Transcript text is never logged — only counts and timing.
  For Finder- or Sparkle-launched builds, run `launchctl setenv VOICE_DEBUG 1` before launching Murmur.
- [macOS Verify](.github/workflows/macos-verify.yml) runs the unsigned Debug
  build, VoiceTests, and offline checks for pull requests and pushes to
  `main` on a standard Apple Silicon GitHub runner. It skips docs-only changes.
  The Developer ID install and its smoke check, notarization, and publishing
  stay on the Mac Studio.
- `engine.prepare()` before `AudioUnitSetProperty(CurrentDevice)` raises an
  ObjC `NSException`; Swift `try` does not catch it (Sparkle 0.1.36 SIGABRT on
  every hold). Set the device first; `prepare()` inside `ObjCExceptionCatcher`.
- Skipping `prepare()` leaves `inputNode` at 0 ch; the picker falls through to
  Continuity (`ccwl`) / Jump Desktop (`virt`). Those transports are last-resort
  only when they are the Sound Input default.
- `engine.start()` posts `AVAudioEngineConfigurationChange`. Do not fail-closed
  on that notification while start is in-flight.
