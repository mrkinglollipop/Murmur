# Murmur

<p align="center">
  <img src="AppIcon.iconset/icon_256x256@2x.png" width="128" alt="Murmur app icon">
</p>

**Murmur** is a macOS menu-bar dictation app. Hold a push-to-talk key, speak, and release — Murmur transcribes your speech and inserts it at the cursor.

It is built for people who dictate into real apps all day: local or cloud speech recognition, optional AI cleanup, a learned dictionary, snippets, and history you can search and export.

**Requirements:** macOS 26 or later · Apple Silicon Mac with a supported CoreML stack for local models.

**Appearance:** Murmur's interface is **dark by design** and does not follow the
system light/dark setting. That is a deliberate product decision, not a missing
feature — the palette and Liquid Glass surfaces are tuned for a single look.

**License:** [AGPL-3.0](LICENSE) ([notice](NOTICE)) · Copyright © 2026 Matthew Schwartz d/b/a [King Lollipop Studios](https://github.com/mrkinglollipop)

---

## Highlights

- **Push-to-talk** — global activation (fn / Globe or Right Option) via a HID-level event tap
- **Toggle-lock** — double-tap the activation key for hands-free recording
- **Live HUD** — waveform feedback while you hold the key
- **Local or cloud ASR** — Cohere Transcribe 2 on-device by default (Large with 16 GB or more, Nano below); optional BYO cloud keys (xAI, ElevenLabs, Gemini, Meta Muse)
- **Cleanup** — optional grammar / punctuation cleanup (on-device Apple Intelligence or cloud LLM), plus a separate **Remove filler words** toggle that works with every engine
- **Voice edit** — select text, hold ⇧ with the dictation key, and speak an instruction
- **Speaker gating** — optional "Focus on my voice" using an enrolled voice profile (experimental)
- **Dictionary & snippets** — corrections learned from edits; spoken phrase expansion
- **Transforms** — saved prompts that rewrite text, with an optional auto-run transform
- **Style** — formality profiles that steer AI cleanup
- **Scratchpad** — a persistent notes pad inside the app
- **Clipboard** — encrypted clipboard history you can search
- **History & Insights** — searchable dictation log with export (the latest 1,000 entries), and lifetime usage stats that keep counting past that cap
- **Auto-update** — Sparkle updates from the public [Murmur-updates](https://github.com/mrkinglollipop/Murmur-updates) feed

---

## Install (end users)

Prefer a signed build from the Sparkle feed or a notarized DMG when available. After install:

1. Open **Murmur** from Applications (menu-bar mic icon). Setup opens on first launch:
   1. **Engine:** a local model (downloads once, keeps downloading in the background; progress shows in the menu-bar menu) or a cloud provider with your API key.
   2. **Permissions:** Input Monitoring, Microphone and Accessibility on one screen (see [Permissions](#permissions) below). Input Monitoring needs a restart, offered in place.
   3. **Key and language:** fn / Globe or Right Option, dictation language, open at login, sounds.
   4. **Try it:** a test box to confirm dictation works.
2. Hold **fn / Globe** (or your configured key), speak, and release. Replay setup any time from Settings.

Updates install in-app via **Check for Updates…** when enabled.

---

## Build from source

You need **Xcode** (with command-line tools) and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
cp Config/Team.xcconfig.example Config/Team.xcconfig   # required by XcodeGen
# Optional: set DEVELOPMENT_TEAM in that file for signed builds
xcodegen generate
xcodebuild -scheme Voice -configuration Debug build CODE_SIGNING_ALLOWED=NO
```

`Voice.xcodeproj` is generated and not tracked — always run `xcodegen generate` after clone or `project.yml` changes.

Unsigned contributor builds should pass `CODE_SIGNING_ALLOWED=NO`. Signed release builds need a stable **Developer ID Application** identity (see the signing comments in [`project.yml`](project.yml)).

### Verify

```bash
xcodebuild test -scheme VoiceTests -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO
```

Hosted GitHub Actions workflows run the unsigned build, VoiceTests and
offline checks, and the hosted **macOS Live Dictation** check. Signed install,
notarization and publishing stay on the release Mac; follow the **Publishing Mac
checklist** in [`scripts/README.md`](scripts/README.md).

### Maintainer install & release

| Script | Purpose |
|--------|---------|
| `bash scripts/install-local.sh` | Signed Release build → `/Applications/Murmur.app` |
| `bash scripts/make-dmg.sh` | Signed DMG (`NOTARIZE=1` recommended) |
| `bash scripts/publish-sparkle.sh` | Notarize, Sparkle-sign, publish DMG + appcast |

Details and the **Publishing Mac checklist**: [`scripts/README.md`](scripts/README.md).
Do not commit team IDs, Sparkle private keys, or API keys.

---

## Permissions

| Permission | Why |
|------------|-----|
| **Input Monitoring** | Global push-to-talk via `CGEvent` HID tap |
| **Microphone** | Audio capture while recording |
| **Accessibility** | Inject text at the focused field |

Grant under **System Settings → Privacy & Security**. Quit and relaunch Murmur after changing toggles.

**Note:** The fn / Globe key is only visible to a HID-level tap (`.cghidEventTap`). Session-level taps never see it — that is why Input Monitoring is required.

---

## Speech engines

### Local (default)

| Model | Engine | Notes |
|-------|--------|-------|
| Cohere Transcribe 2 (MLX) | Python worker (`mlx-audio`) | Default on Macs with 16 GB or more. 2B, 14 languages; ~2.6 GB download |
| Cohere Transcribe 2 Nano (MLX) | Python worker (`mlx-audio`) | Default below 16 GB. 450M, 14 languages; ~0.6 GB |
| Parakeet TDT 0.6B v3 | Python sidecar | Requires `pip install parakeet-mlx` |
| Apple (built in) | macOS SpeechAnalyzer | System-managed speech assets; nothing to download here |

The first Cohere download also sets up a one-time ~150 MB runtime. Setup offers the default and lets you pick another; manage models in **Settings → Engine → Local Model**. Cohere's runtime and model files live under `~/Library/Application Support/Voice/Cohere/`.

Whisper (WhisperKit) was removed: anyone who had a Whisper model selected moves to the recommended Cohere size on their next launch, and the old Whisper files under `~/Library/Application Support/Voice/Models/` are deleted in the background.

### Cloud (bring your own key)

| Provider | Model | Notes |
|----------|-------|-------|
| xAI | Grok Voice Transcribe 2.0 | Live streaming is a toggle (**Settings → Engine → Cloud Model**) |
| ElevenLabs | Scribe v2 Realtime | Always streams (batch only as fallback) |
| Google Gemini | Gemini 3.5 Transcribe | Always streams (batch only as fallback); Preview |
| Meta | Meta Muse Voice Transcribe | Streams live at release |

Keys are stored in the macOS login Keychain. They can migrate with the login-keychain database. Without a key for the selected provider, Murmur falls back to the local engine.

---

### Another Mac's model (My Mac Server)

Run the large Cohere model on an always-on Mac (a Mac mini, say) and dictate
with it from your other Macs. On the server Mac: Settings → My Mac Server →
**Share this Mac**. On the Mac you dictate on: **Use another Mac**, pick it
from the list (Bonjour) and type the 6-digit code it shows. The code never
crosses the network: pairing runs SPAKE2 with it (BoringSSL, as in `adb pair`)
plus key confirmation, so a Mac pretending to be the server gets one guess per
try, at most five tries per code. That agrees a per-Mac key kept in the
Keychain, and every request and answer
is encrypted with it (AES-GCM); nothing to copy. **Check connection** tests
each step and offers a fix; the card's "How it works and FAQ" covers Tailscale
and troubleshooting. If the server can't be reached, this Mac transcribes
locally. A Terminal-only server for Macs without the app lives in
[`server/`](server/README.md).

## Optional AI cleanup

Off by default. When enabled:

- **On-device** — Apple Intelligence / Foundation Models (macOS 26+)
- **Cloud** — OpenAI or xAI (BYO key)
- **Code-aware mode** — preserves identifiers and spoken punctuation
- **Style profiles** — formality hints appended to the cleanup prompt

Configure under **Settings → Text → Cleanup**. **Remove filler words** (um, uh) lives under **Settings → Text → Dictation text**, is on by default, and applies to every engine without needing AI cleanup.

---

## Data on disk

| Location | Contents |
|----------|----------|
| `~/Library/Application Support/Voice/` | History (plus `history.usage.json`, the lifetime Insights counters), dictionary, snippets, transforms, style, `voice-profile.json`, `scratchpad.json`, `corrections-log.json`, and `blocklist.json` |
| `~/Library/Application Support/Voice/Recordings/` | Short retained captures for retry |
| `*.corrupt.<timestamp>` next to a data file | A copy kept when Murmur could not read some or all of that file; Murmur shows a notice when it happens |
| `~/Library/Application Support/Voice/Cohere/` | Cohere runtime (private Python venv) and model weights |
| Temporary directory | Ephemeral capture files (removed after success) |

Debug logging (`VOICE_DEBUG=1`) writes to a owner-only temp log. **Transcript text is never logged** — only counts and timing.

---

## Cohere Transcribe 2 (optional local engine)

Pick **Cohere Transcribe 2 Nano (MLX)** or **Cohere Transcribe 2 (MLX)** in **Settings → Local Model** and press Download. The first download also sets up a private runtime under `~/Library/Application Support/Voice/Cohere/`: Murmur downloads its own pinned, checksum-verified copy of Python and `mlx-audio` (about 150 MB of packages on top of the model) and never uses or touches any Python you have installed. It needs Apple Silicon and an internet connection for that first download only.

The model is loaded on demand (a couple of seconds on the first dictation after a pause) and its memory is freed about 20 seconds after you finish dictating, so nothing stays resident. If you prefer instant starts, turn on **Keep model loaded** in Settings → Local Model (off by default); then it is held for up to 15 idle minutes and preloaded at launch. Murmur's language setting is passed to the model (it auto-detects for languages outside Cohere's 14), and **Remove filler words** switches between Cohere's clean and verbatim transcripts. Deleting a model in Settings removes only that model's weights.

---

## Parakeet (optional local engine)

```bash
pip install parakeet-mlx
```

Murmur launches the bundled sidecar with a resolved `python3` (Homebrew paths, pyenv, then `/usr/bin/env python3`). Finder-launched apps often have a minimal `PATH`; if setup fails, the error names the interpreter that was tried.

---

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md) (CLA / copyright assignment) and [`SECURITY.md`](SECURITY.md) for private vulnerability reporting.

Questions and ideas: GitHub Issues. Security reports: **Security → Report a vulnerability** (not public issues).

---

## Acknowledgements

Bundled components include Sparkle, FluidAudio, Swift Crypto (BoringSSL), and the EB Garamond / Figtree fonts. License texts ship in the app and under [`Resources/Licenses/`](Resources/Licenses/).
