# AGENTS.md

Start with [`HANDOFF.md`](HANDOFF.md) (current state and open work). Primary developer docs: [`CLAUDE.md`](CLAUDE.md) (setup, verify, conventions)
and [`README.md`](README.md) (product overview). This file adds guidance for
**Cursor Cloud (Linux)** agents only.

## Cursor Cloud

**Murmur is macOS-only.** It cannot be built, run, tested, or lint-checked on
the Linux cloud VM. It targets macOS 26.0 and depends on macOS-exclusive
tooling and frameworks:

- `xcodegen` + `xcodebuild` (Xcode) — not available on Linux
- AppKit, SwiftUI Liquid Glass, CGEvent HID taps, Keychain,
  TCC / Accessibility
- Parakeet sidecar (`Resources/parakeet_transcribe.py`) via `parakeet-mlx`
  (Apple MLX / Metal)
- Cohere worker (`Resources/cohere_worker.py`) via a pinned `mlx-audio` in a
  private venv (Apple MLX / Metal). Its JSON protocol is covered by
  `CohereEngineTests` against a stub `mlx_audio`, which runs without MLX.

This clone also contains **`ios/`** (Murmur iOS keyboard). Same rule: do **not**
attempt `xcodegen` / `xcodebuild` / simulator / device work on Linux. iOS verify
is Mac + physical device only — [`ios/README.md`](ios/README.md).

On a Linux cloud agent: do **not** attempt to install a Swift toolchain or fake
a build. Use the commands in [`CLAUDE.md`](CLAUDE.md) on a Mac with Xcode.

**What does run on Linux:** offline release-tooling oracles

```bash
bash scripts/test-publish-sparkle-helpers.sh   # expect: "ORACLE OK", exit 0
bash scripts/test-app-icon-helpers.sh          # partial (skips provenance / icns)
bash scripts/test-oracle-dictation-start-helpers.sh  # expect: "ORACLE OK", exit 0
```

Live dictation hold-start (`bash scripts/oracle-dictation-start.sh`) is
**Mac-only after a fn-hold**. VoiceTests green is not that check — see
[`CLAUDE.md`](CLAUDE.md) Verify. Cloud agents must not claim dictation works.

`test-app-icon-helpers.sh` needs Pillow (`pip install pillow`) for geometry
checks. Full icon verification requires macOS (`sips` + `iconutil`).

**Config prerequisite:**

```bash
[ -f Config/Team.xcconfig ] || cp Config/Team.xcconfig.example Config/Team.xcconfig
```

**CI:** [macOS Verify](.github/workflows/macos-verify.yml) runs the unsigned
build, VoiceTests, and offline checks on a standard Apple Silicon runner.
Linux cannot run the Mac build locally. Signing and the signed-app smoke check
stay on the release Mac; the hosted workflows run the unsigned verification and
macOS Live Dictation. See [`scripts/README.md`](scripts/README.md) for the
Publishing Mac checklist.
