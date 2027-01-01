# Murmur handoff

Read this first if you are picking the project up cold. It is a snapshot,
**updated 2027-01-01 after the macOS 0.1.61 release** (PR #156).
Check the published release before trusting this snapshot.
Standing rules live in [`CLAUDE.md`](CLAUDE.md); product docs in
[`README.md`](README.md). This file points at them rather than repeating them.

## What the product is

Murmur is a macOS 26+ menu-bar push-to-talk dictation app (Apple Silicon).
Hold fn / Globe, speak, release; text lands at the cursor.

Goals the maintainer set (2026-12-08):

- Ordinary people can set it up with **no Terminal and no token copying**.
- It works reliably, and people can fix it themselves (repair buttons,
  connection checks with per-step fixes, in-app guide and FAQ).
- **Cohere Transcribe 2** is the default engine: local first, with the
  person's own Mac running a server as the fast option.
- `main` stays releasable. Releases are cut only after a clean review and need
  the maintainer's OK.
- **Out of scope:** iOS and Windows. `ios/` is a frozen spike; do not extend
  it or add its targets to `project.yml`. The Windows port is maintained by
  someone else in a separate repo.

## State as of 2027-01-01

- **Latest release: 0.1.61 (build 62)**, from PR #156.
- The previous release was 0.1.60 (build 61), published 2026-12-13 from
  `3a95f7b`.
- The Codex audit (report kept outside the repo) was fixed in nine batches,
  PRs #141 to #151, then #152 to #154 for Whisper removal, server messaging
  and release-review fixes.
- **Engines.** Cohere Transcribe 2 (Large on 16 GB or more, Nano below) is the
  only *downloaded* local engine. Apple Speech is built in. Parakeet still
  exists in code (`ParakeetEngine`, `Resources/parakeet_transcribe.py`) as a
  legacy sidecar. **Whisper was removed on 2026-12-13**; a saved Whisper
  choice migrates to Cohere once at launch and old History rows read
  "Whisper (legacy)". Cloud engines are bring-your-own-key (xAI,
  ElevenLabs, Gemini, Meta Muse).
- **Switching Cohere models mid-load** (an old follow-up): the worker now
  serializes loads and decodes (PR #148, comments in `CohereEngine.swift`
  near the worker queue). Believed fixed; not re-verified on a Mac since.

### What 0.1.61 resolves

- Quiet short dictation keeps the audio captured after release. Genuine
  accidental taps are still ignored. Quit and Sparkle wait for stopped takes
  through stream finalization, audio retention and History, even when another
  hold owns the recording indicator.
- History retries survive tab switches, respect later edits, and use this Mac
  by default if the original server cannot be verified. Sending such a
  recording to the configured server is a separate, named choice. History
  saves the new index before deleting a capacity-evicted recording.
- The installed-app microphone check judges the latest hold, including holds
  blocked before the microphone starts. The publish script works from a
  private copy of the DMG and verifies the website's stable download bytes.
- Quit gives cold Cohere decodes their worker budget. The engine cache stays
  on the main queue, deleting the selected model changes the selection, and
  simultaneous Cohere runtime checks share the same work. Cohere still loads
  on demand and unloads after use.

### Open items (not fixed)

- Pin `SPARKLE_SIGN_UPDATE_SHA256` on the publishing Mac at each release (the
  value is in the maintainer's release notes, not here).
- `server/install.sh`'s health probe does not bracket IPv6 hosts.
- Sealed server responses bind path and time, not the request nonce.

Housekeeping: the merged branch `claude/batch8-text-clipboard` could not be
deleted (GitHub refused). Many merged `claude/project-thread-*` branches are
also still on the remote and can be pruned.

Parked: running local LLMs (Qwen, Inkling mini) alongside the work to shadow
and test it. Decided to focus on the release first.

## Map of the code

All app code is `Sources/Voice/` (module `Voice`, product `Murmur`; do **not**
rename it, see `CLAUDE.md`). Rough layout:

| Area | Files |
|------|-------|
| Hotkey and recording | `HotkeyController`, `ActivationController`, `FnActivationLogic`, `AudioRecorder`, `MicHealth`, `RecordingHUD` |
| Pipeline | `TranscriptionPipeline`, `StreamingCoordinator`, `TextInjector`, `CleanupService`, `Spoken*` / `*Normalizer` text rules |
| Engines | `ASREngine` (protocol), `ASREngineSelector`, `LocalModel`, `ModelManager`, `CohereEngine` (+ `Resources/cohere_worker.py`), `AppleSpeechEngine`, `CloudProvider` and the `*Transcriber` cloud clients |
| Where audio goes | `EngineRoute` (this Mac / My Mac server / cloud, derived in one place and frozen per take), `SelfHostedTranscriber`, `MacServerClient` |
| Share this Mac (server) | `MacShareCore`, `MacShareServer`, `MacSharePAKE` (SPAKE2 pairing v2), UI in `UI/ServerConnectionView`, `UI/ServerGuideView` |
| UI | `UI/` (SwiftUI, dark-only Liquid Glass), `UI/OnboardingFlow`, `UI/SettingsView`, `UI/SettingsStore` |
| Storage and secrets | `KeychainStore`, `VoicePaths`, stores under `UI/` (History, Dictionary, Snippets, Clipboard, Scratchpad) |
| Updates | `SparkleSupport`, `WhatsNewStore`, `Resources/WhatsNew/releases.json` |

Other top-level pieces:

- `server/` is the advanced Python Murmur server (address + token, launchd).
  Most people use the in-app **Share this Mac** instead.
- `scripts/` holds install, DMG, publish and oracle scripts (`scripts/README.md`).
- `Tests/VoiceTests/` is the unit suite (about 1,800 tests; the count drifts).
  Stitch fixtures are in `Tests/VoiceTests/Fixtures/`.
- `plans/` is archival engineering notes, not a roadmap (`plans/README.md`).
- `ios/` is the frozen iOS spike (out of scope).

### Things that are easy to get wrong

- **Pairing is v2 (SPAKE2).** A Mac on 0.1.59 cannot pair with one on 0.1.60
  or later; both must update, then pair again. Existing 0.1.59 pairings are
  still honored by newer builds.
- **Don't keep Cohere warm.** The maintainer wants it loaded on demand and
  unloaded after use, in the app and on the server (a few seconds of load
  time is fine).
- **Engine route** is one derived value; do not add a second place that
  combines "use cloud" and "use my server". See `EngineRoute.swift`.
- The audio-engine sharp edges in `CLAUDE.md` (device before `prepare()`,
  AVAudioEngine config-change notification) are real crashes. Read them
  before touching `AudioRecorder`.
- Signing is Manual Developer ID. TCC grants and Keychain items are tied to
  bundle ID and signing identity. `CLAUDE.md` lists the identifiers not to
  change.

## How we work

- [macOS Verify](.github/workflows/macos-verify.yml) runs unsigned builds,
  VoiceTests, and offline checks on free standard Apple Silicon runners for
  pull requests and pushes to `main`, excluding docs-only changes.
- **Builds and tests run on a Mac, not Linux.** Use GitHub Actions for regular
  verification and the Studio for guarded local runs and signed, live
  release checks. Commands are in `CLAUDE.md`. Run local test checkouts outside
  `~/Desktop`: the Cohere worker test stalls on the macOS Desktop-access prompt
  there. Linux agents can run the offline script oracles (`AGENTS.md`).
- On the Studio, keep the hosted test checkout, build products, results and
  test temp files together in a private folder on the internal disk. An app
  copied to the internal disk can still trigger the removable-volume prompt
  if a test opens a fixture or writes a file on `/Volumes/Development`.
  To keep Foundation's temp files in that folder too, create it directly
  under `getconf DARWIN_USER_TEMP_DIR` and pass its basename as
  `DIRHELPER_USER_DIR_SUFFIX` in the test host environment. `TMPDIR` on the
  build command alone does not change Foundation's temp directory.
  Remove the private folder when the run is finished.
- A green build and VoiceTests are not proof that dictation works. Before
  publishing, run the hosted **macOS Live Dictation** workflow on the exact
  release commit (`app_ref` = full SHA); it must pass and replaces a person's
  test dictation. It is not proof of the Developer ID build: keep the
  signed-app smoke check. If the release changes audio-engine code, the
  installed-app hold check in [`CLAUDE.md`](CLAUDE.md) also applies.
- **PRs:** feature branches, conventional commits, tests with behavior
  changes, merge commits. Never push to `main` or force-push.
- **Review:** Cursor's BugBot is the only bot reviewer (it reviews on open or
  ready; comment `bugbot run` after fixing its findings). Codex ended on
  2026-12-12. Docs-only and version-only PRs get no review.
- **Models:** the maintainer plans to run security fixes, mocks, risky
  upgrades and the per-release review on the strongest model; ordinary
  features on a mid-size one.
- **New screens need an approved drawing first** (drawings are kept outside
  the repo in the project's shared files).

## Releasing

Needs the maintainer's explicit OK, and a clean review of the build first.

1. Version bump PR: `project.yml` (`CFBundleShortVersionString`,
   `CFBundleVersion`), `Sources/Voice/Info.plist`, and a new entry in
   `Resources/WhatsNew/releases.json`.
2. Before publishing, run **macOS Live Dictation** on the exact release commit:
   Actions → macOS Live Dictation → Run workflow, with `app_ref` set to the
   commit's full SHA. It must pass. It replaces a person's test dictation, not
   the signed-app smoke check for the Developer ID build. If audio-engine code
   changed, the installed-app oracle in `CLAUDE.md` also applies.
3. On the release Mac (the one holding the Developer ID certificate and the
   notary profile), complete the **Publishing Mac checklist** in
   [`scripts/README.md`](scripts/README.md): internal disk, signed-in desktop
   session, Python/Sparkle setup and rehearsal. Then, from a clean checkout of
   the release commit on the internal disk, run `scripts/publish-sparkle.sh`
   with `NOTARIZE=1` and the environment listed there (leave
   `SKIP_VERSION_BUMP` unset). It builds the DMG, notarizes, signs the appcast
   and publishes to `Murmur-updates`.
4. Releases are GitHub releases on `Murmur-updates` (`v0.1.x`) plus an
   `appcast` release holding `appcast.xml` and the stable `Murmur.dmg`. This
   repo has no tags. Versioned DMGs are immutable; if a publish stops after
   the DMG upload, bump the version before retrying.
5. Update the website (separate repo, King-Lollipop-Studio,
   `site/murmur/index.html`: status line, What's new, download text) and
   deploy to Cloudflare Pages from the publishing Mac. The wrangler login
   there has expired; deploy with an API token supplied via environment
   variable. Never print it or commit it.
6. After publishing, check the public feed, versioned DMG and stable
   `Murmur.dmg` alias. The publish script checks them; check again after the
   website update. If the feed goes missing after a failed upload, run
   `bash scripts/recover-appcast.sh`.
7. Publishing triggers a social-post draft workflow in `Murmur-updates`.

## Machines and secrets

- Secrets (Sparkle key, API tokens, server pairing tokens) are **not** in this
  repo and must never be added to it or to this file. They live on the
  maintainer's machines.
- Mac mini 1 was retired. Do not use Mac mini 2 for Murmur builds or tests.

## Where to look next

- `CLAUDE.md`: setup, verify, conventions, sharp edges.
- `README.md`: features, permissions, build.
- `server/README.md`: advanced server install.
- `scripts/README.md`: release tooling.
- `Tests/VoiceTests/Fixtures/README.md`: stitch fixture format.
- `plans/`: archival audits and plans (`plans/README.md` index).
