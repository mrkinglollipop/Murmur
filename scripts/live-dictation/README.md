# Hosted macOS live dictation

The **macOS Live Dictation** workflow installs an unsigned build on a fresh
standard `xcode-27` guest, waits for the installed app's mic-start event, plays
synthetic speech into BlackHole, and releases a real Right Option hold at
playback completion. It checks the captured waveform
and, with an available engine, the text in the focused TextEdit document. Its
consecutive-take check requests normal quit immediately and then verifies that
the two distinct CAFs match their fixtures and are linked from persisted History.
Only synthetic guest data is used. Do not run the installation or permissions
scripts on a regular Mac.

Use `app_ref` on a manual run to test a specific app commit without merging the
harness into it. The build prints its commit ID. `pair_only` is for isolating
quit from the other live capture scenarios. `quit_diagnostics` adds tracing to
the pre-fix app source during the build and is **not** an exact-commit
validation. `dismiss_release_notes` and `keyboard_quit` isolate the sheet and
the source of the quit request respectively.

By default, the test checks Apple Speech availability. When no asset is
available, it still checks audio retention and quit, but does not claim text
delivery. A manual `cohere` run tries the app's pinned Cohere Nano runtime on
the guest GPU, bounded by a five-minute setup step, then checks live delivery
without using a cloud engine or credentials.

On a stalled quit the workflow attempts a process sample and desktop screenshot
before the guest is destroyed. Find these and the content-free app logs under
the run's **live-dictation-diagnostics** artifact.
