# Scripts

| Script | Purpose | When |
|--------|---------|------|
| `install-local.sh` | Release build + Developer ID sign → `/Applications/Murmur.app` | Local maintainer install |
| `make-dmg.sh` | Signed DMG (`NOTARIZE=1` recommended) | Package a distributable |
| `publish-sparkle.sh` | Notarize, Sparkle-sign, publish DMG + appcast to `Murmur-updates` | Ship an in-app update |
| `recover-appcast.sh` | Restore a missing appcast from its newest local backup | Recover a failed appcast replacement |
| `release-lib.sh` | Shared release-script validation and helper functions | Sourced by release scripts and their offline helper tests |
| `test-publish-sparkle-helpers.sh` | Offline oracle for publish helpers | After editing `publish-sparkle.sh` |
| `test-install-local-helpers.sh` | Offline oracle for install and shared release helpers | After editing `install-local.sh`, `make-dmg.sh`, or `release-lib.sh` |
| `oracle-dictation-start.sh` | Inspect the live app's recorded dictation-start diagnostic after a fn hold | Product check after audio-engine changes |
| `test-oracle-dictation-start-helpers.sh` | Offline oracle for dictation-start diagnostic helpers | After editing `oracle-dictation-start.sh` |
| `generate-app-icon.sh` | Regenerate iconset + `AppIcon.icns` from source PNG | After changing icon artwork |
| `test-app-icon-helpers.sh` | Offline oracle for icon geometry / drift | After editing icon assets or generator |

## Publishing Mac checklist

`publish-sparkle.sh` always builds a fresh DMG (it refuses `SKIP_MAKE_DMG=1`)
and has no upload dry run. Complete this setup and rehearsal on a Mac before its
first publish.

### One-time setup

- [ ] **Internal disk.** Keep the checkout, `build/DerivedData`,
  `build/dmg-stage`, DMG mount points and `TMPDIR` on the internal disk. A
  background job can fail to mount a staged DMG from an external volume
  ("Permission denied").
- [ ] **Desktop session.** Run in the signed-in Aqua session, for example as a
  LaunchAgent. The login Keychain and notary profile are not reachable over
  plain SSH.
- [ ] **Python.** Put a virtualenv first on `PATH` with `python3`, Pillow, and
  `cryptography` or PyNaCl. Known working: Python 3.13, Pillow 13.0.0,
  cryptography 51.0.1. Without Pillow the icon oracle stops at the start;
  without cryptography or PyNaCl the Sparkle key check stops after the build.
- [ ] **Tools and signing.** Select an active Xcode, and install `xcodegen` and
  `gh`. `xcpretty` is optional. The Developer ID Application certificate and a
  `notarytool` keychain profile must be available in the signed-in desktop
  session.
- [ ] **Config.** Copy `Config/Team.xcconfig.example` to
  `Config/Team.xcconfig`. The file must exist even when `DEVELOPMENT_TEAM` is
  exported, because XcodeGen reads it.
- [ ] **GitHub CLI.** Sign in to `gh` with an account that has write access to
  `mrkinglollipop/Murmur-updates`. Publishing creates or edits releases and
  uploads assets there.
- [ ] **Sparkle tools.** Set `SPARKLE_BIN` to a fixed `Sparkle/bin` directory
  containing `sign_update` and `generate_keys`, and keep that path every
  release. If the key file is on a removable volume, macOS asks once to let that
  `sign_update` read it, and the publish waits for Allow. Pin the binary with
  `SPARKLE_SIGN_UPDATE_SHA256` (the output of
  `shasum -a 256 "$SPARKLE_BIN/sign_update"`).
- [ ] **Environment.** Export these before running (defaults in parentheses):
  - `NOTARIZE=1` (required for a public release; `ALLOW_UNNOTARIZED=1` is
    local-only)
  - `NOTARY_PROFILE` (`AC_PASSWORD`)
  - `DEVELOPMENT_TEAM` (otherwise read from `Config/Team.xcconfig`; a valid
    10-character team ID)
  - `CODE_SIGN_IDENTITY` (`Developer ID Application`)
  - `SPARKLE_BIN`
  - `SPARKLE_SIGN_UPDATE_SHA256`
  - `SPARKLE_PRIVATE_KEY` — path to the EdDSA seed file. The script requires
    this file and derives the app's public key from it. If a Sparkle key is
    readable in the login Keychain, it must match the file.
  - `TMPDIR` — a private directory on the internal disk.
  - `PATH` — the Python virtualenv's `bin` first.
  - `SPARKLE_ACCOUNT` (`murmur`) — only for the optional readable-Keychain-key
    check.
  Leave `SKIP_VERSION_BUMP` unset on a normal release so the script checks the
  new build is higher than the live feed's.

### Rehearse the post-build steps first

Use an existing notarized DMG (for example the current stable download) and a
scratch folder on the internal disk. Do every step without uploading:

- [ ] Mount it read-only with
  `hdiutil attach ... -nobrowse -readonly -mountpoint <scratch-mount>`; confirm
  `Murmur.app` is inside.
- [ ] Check the image with `xcrun stapler validate <dmg>` and the app with
  `codesign --verify --deep --strict <mount>/Murmur.app`.
- [ ] Derive the public key from `SPARKLE_PRIVATE_KEY` with
  `sparkle_public_key_from_seed_file` in `scripts/release-lib.sh`; it must
  equal `SUPublicEDKey` in the mounted app. If
  `generate_keys -p --account "$SPARKLE_ACCOUNT"` returns a Keychain key, it
  must match too.
- [ ] Sign the DMG with
  `"$SPARKLE_BIN/sign_update" --ed-key-file "$SPARKLE_PRIVATE_KEY" <dmg>`, take
  `sparkle:edSignature` from its output, and run
  `"$SPARKLE_BIN/sign_update" --verify --ed-key-file "$SPARKLE_PRIVATE_KEY" <dmg> <signature>`.
- [ ] Read the live appcast and build a test item plus merged appcast in the
  scratch folder. Confirm every prior item survives and the newest
  `sparkle:version` is the test build.
- [ ] Confirm `gh` can read the updates releases and has write access:
  `gh auth status`, `gh release view appcast --repo mrkinglollipop/Murmur-updates`,
  and the authenticated account's repository permission.
- [ ] Confirm the notary profile is readable in this session:
  `xcrun notarytool history --keychain-profile "$NOTARY_PROFILE"`.

### Release run

- [ ] Merge the version bump PR (`project.yml`, `Sources/Voice/Info.plist`,
  `Resources/WhatsNew/releases.json`) and review the exact commit to publish.
  `CFBundleVersion` must be higher than the live feed's `sparkle:version`, and
  `v<version>` must not already have a DMG. Versioned DMGs are immutable: if a
  publish stopped after the DMG upload, bump the version and commit before
  retrying.
- [ ] Run **macOS Live Dictation** on that exact commit: Actions → macOS Live
  Dictation → Run workflow, with `app_ref` set to the commit's full SHA. It must
  pass before publishing. It replaces a person's test dictation; it does not
  replace the signed-app smoke check for the Developer ID build.
- [ ] In a clean checkout of that commit on the internal disk, with the
  environment above exported, run `bash scripts/publish-sparkle.sh`. Do not set
  `ALLOW_UNNOTARIZED=1` or `SKIP_MAKE_DMG=1` for a public release.
- [ ] After it succeeds, update the website release page (see `HANDOFF.md` →
  Releasing), then check the public URLs again:
  - feed: `https://github.com/mrkinglollipop/Murmur-updates/releases/download/appcast/appcast.xml`
    — newest item is this build
  - versioned DMG:
    `https://github.com/mrkinglollipop/Murmur-updates/releases/download/v<version>/Murmur-<version>.dmg`
    — downloads
  - stable download:
    `https://github.com/mrkinglollipop/Murmur-updates/releases/download/appcast/Murmur.dmg`
    — same bytes as the versioned DMG
  If the feed went missing after a failed upload, run
  `bash scripts/recover-appcast.sh`.
- [ ] Run **macOS Public Update** (Actions → Run workflow, versions left blank).
  It updates the previous release to this one through the live feed and checks
  the relaunch, History and a new recording.

## Public release

`publish-sparkle.sh` builds its own fresh DMG with `make-dmg.sh`, then mounts
that exact artifact to check app identity, versions, notarization and signing.
`DERIVED` can locate Sparkle tools but never selects the app to validate.

Public publishing rejects `SKIP_MAKE_DMG=1`: a reused artifact has no
authenticated binding to the committed source revision. Git status errors and
dirty working trees both stop publication before artifact work.

Versioned DMGs are immutable. `ALLOW_REPUBLISH_VERSION=1` no longer permits
replacement, including after an interrupted publish. Bump both version numbers
before publishing again. Versioned uploads never use `--clobber`, so an asset
appearing after preflight also cannot be deleted. The appcast and stable
`Murmur.dmg` alias retain their existing replacement behavior.

`ALLOW_UNNOTARIZED=1` remains local-only and always builds a fresh artifact.
Run `bash scripts/test-publish-guards.sh` for the offline, shared-lock guard
oracle, and `bash scripts/test-publish-sparkle-helpers.sh` for the helper and
execution-order checks. Both use the same shared lock and private command
stubs; they never build, sign, notarize or upload. The guard oracle injects
harmless exported command wrappers and a `BASH_ENV` fixture to verify that
inherited functions and startup hooks cannot bypass the stubs in child shells.
As with any Bash script, a caller's initial `BASH_ENV` runs before the script
can clear it; only use a trusted startup environment to launch the oracles.

Source status explicitly includes all untracked files, even when Git's
configuration hides them. Status and the reported SHA use the build checkout,
with inherited Git repository-selection variables cleared. Regression cases
exercise the production publish path against stubbed Git responses and
temporary Swift inputs. Execution-order checks run `publish_main` with fixture
files and stubbed external commands, including the local-only path and icon
and team-preflight failures; they do not infer runtime order from line numbers.

## Signing (`DEVELOPMENT_TEAM`)

Signed scripts need an Apple Developer team ID. Each script honors a
`DEVELOPMENT_TEAM` environment override; if unset, it reads
`DEVELOPMENT_TEAM` from `Config/Team.xcconfig` (copy from
`Config/Team.xcconfig.example`). If both are missing, the script fails with a
clear error. Because `project.yml` names `Config/Team.xcconfig` as its config
file, the file must exist for XcodeGen even when `DEVELOPMENT_TEAM` is
exported.

Unsigned contributor builds use `CODE_SIGNING_ALLOWED=NO` on `xcodebuild`
(see the README build section).

## Generated Xcode project

`Voice.xcodeproj` is generated by XcodeGen and listed in `.gitignore`. Always
run `xcodegen generate` after clone or `project.yml` changes.
