import AVFoundation
import ApplicationServices
import XCTest
@testable import Voice

/// Audit 2026-12-12, batch 5 (H7): Secure Input protection must hold until
/// capture really ends, and every way a take persists (History, corrections,
/// clipboard) goes through the same delivery decision.
final class SecureInputCaptureGuardTests: XCTestCase {

    // MARK: - Recorder: the guard outlives the key release

    func testGuardCoversHoldGraceAndLiveTapOnly() {
        // Holding.
        XCTAssertTrue(AudioRecorder.secureInputGuardCoversCapture(
            wantsRecording: true, isStopping: false, stopGracePending: false, tapInstalled: true))
        // Released, still inside the post-release capture grace.
        XCTAssertTrue(AudioRecorder.secureInputGuardCoversCapture(
            wantsRecording: false, isStopping: true, stopGracePending: true, tapInstalled: false))
        // Released, stop not yet run, but the tap is still recording.
        XCTAssertTrue(AudioRecorder.secureInputGuardCoversCapture(
            wantsRecording: false, isStopping: false, stopGracePending: false, tapInstalled: true))
        // Capture over.
        XCTAssertFalse(AudioRecorder.secureInputGuardCoversCapture(
            wantsRecording: false, isStopping: true, stopGracePending: false, tapInstalled: false))
    }

    private final class Frames {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func record(_ message: URLSessionWebSocketTask.Message) {
            if case .data = message { lock.withLock { value += 1 } }
        }
    }

    @MainActor
    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func recorder(
        _ coordinator: StreamingCoordinator,
        hud: RecordingHUD = RecordingHUD(presentsWindows: false)
    ) -> AudioRecorder {
        AudioRecorder(
            streamingCoordinator: coordinator,
            voiceProfileStore: VoiceProfileStore(directoryURL: URL(fileURLWithPath: #filePath).deletingLastPathComponent()),
            hud: hud,
            observeInputDevices: false
        )
    }

    private func speechBuffer() throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
        buffer.frameLength = 160
        for index in 0..<160 { buffer.floatChannelData![0][index] = 0.1 }
        return buffer
    }

    /// Releasing the key used to stop the Secure Input poll at once, while the
    /// mic and the cloud stream ran on through the grace. A password field
    /// focused in that window now aborts the take: the stream is detached, the
    /// audio dropped, and the deferred finalize never transcribes or saves it.
    @MainActor
    func testSecureInputDuringReleaseGraceAbortsTakeAndDetachesStream() async throws {
        let frames = Frames()
        let sent = expectation(description: "connected cloud receives pre-release audio")
        let session = XAIStreamingTranscriber(apiKey: "fixture", messageSender: { message in
            frames.record(message)
            if frames.count == 1 { sent.fulfill() }
        })
        try await session.start(beforeReadiness: {
            session.handleServerEvent(#"{"type":"transcript.created"}"#)
        })
        let coordinator = StreamingCoordinator(xaiSession: session)
        let hud = RecordingHUD(presentsWindows: false)
        let recorder = recorder(coordinator, hud: hud)
        recorder.secureInputProbe = { false }
        var failures: [DictationFailure] = []
        recorder.asrSelector.onFailure = { failures.append($0) }
        var logged = 0
        recorder.asrSelector.pipeline.onTranscriptionLogged = { _, _, _, _, _, _ in logged += 1 }
        let buffer = try speechBuffer()
        let token = recorder.asrSelector.pipeline.test_holdSnapshot(.unknown)
        recorder.test_prepareHold(token: token, active: true)
        recorder.test_armSecureInputGuard()
        recorder.test_receiveAudio(buffer)
        await fulfillment(of: [sent], timeout: 2)
        recorder.test_bufferAudio(buffer)

        recorder.stopRecording()
        XCTAssertTrue(recorder.test_secureInputGuardArmed, "Release must not end the guard")
        await drainMainQueue()
        XCTAssertTrue(recorder.test_stopGracePending, "doStop defers capture end to the grace")
        XCTAssertTrue(recorder.hasTakeInFlight, "Quit must wait for the released take during capture grace")
        XCTAssertFalse(hud.isProcessing, "The HUD must still show Listening while audio can reach the provider")
        XCTAssertTrue(recorder.test_secureInputGuardArmed, "The guard holds through the grace")

        // Secure Input off: the poll leaves the take alone.
        recorder.test_pollSecureInput(false)
        XCTAssertNotNil(coordinator.xaiSession)
        XCTAssertTrue(recorder.test_stopGracePending)

        recorder.test_pollSecureInput(true)
        XCTAssertFalse(recorder.test_secureInputGuardArmed)
        XCTAssertFalse(recorder.test_stopGracePending, "The deferred finalize must be cancelled")
        XCTAssertNil(coordinator.xaiSession, "The stream must be detached")
        XCTAssertEqual(recorder.test_bufferCount, 0, "Grace audio must not be retained")
        await drainMainQueue()
        XCTAssertEqual(failures, [.secureInputBlocked])

        // A later flush (re-press) finds nothing to finalize.
        recorder.test_flushStopGrace()
        await drainMainQueue()
        XCTAssertEqual(logged, 0, "Nothing reaches History")
        XCTAssertFalse(recorder.hasTakeInFlight)

        recorder.test_receiveAudio(buffer)
        session.handleServerEvent(#"{"type":"transcript.done"}"#)
        _ = await session.finalize()
        XCTAssertEqual(frames.count, 1, "No audio may reach the provider after the abort")
        session.cancel()
    }

    /// The guard ends when capture ends (finishStop), never before, so a
    /// Secure Input that turns on afterwards does not touch a finished take.
    @MainActor
    func testGuardEndsWhenFinishStopEndsCapture() async throws {
        let recorder = recorder(StreamingCoordinator())
        recorder.secureInputProbe = { false }
        let token = recorder.asrSelector.pipeline.test_holdSnapshot(.unknown)
        recorder.test_prepareHold(token: token, active: true)
        recorder.test_armSecureInputGuard()
        recorder.stopRecording()
        await drainMainQueue()
        XCTAssertTrue(recorder.test_secureInputGuardArmed)
        recorder.test_flushStopGrace()
        XCTAssertFalse(recorder.test_secureInputGuardArmed)
        var failures: [DictationFailure] = []
        recorder.asrSelector.onFailure = { failures.append($0) }
        recorder.test_pollSecureInput(true)
        await drainMainQueue()
        XCTAssertFalse(failures.contains(.secureInputBlocked))
    }

    /// BugBot on PR 142: the poll runs every 0.25 s, and a re-press flushes
    /// the grace straight into `finishStop`. Secure Input that came on since
    /// the last poll must still abort the take at capture end.
    @MainActor
    func testSecureInputAtCaptureEndAbortsTakeOnFlush() async throws {
        let recorder = recorder(StreamingCoordinator())
        var secure = false
        recorder.secureInputProbe = { secure }
        var failures: [DictationFailure] = []
        recorder.asrSelector.onFailure = { failures.append($0) }
        var logged = 0
        recorder.asrSelector.pipeline.onTranscriptionLogged = { _, _, _, _, _, _ in logged += 1 }
        let token = recorder.asrSelector.pipeline.test_holdSnapshot(.unknown)
        recorder.test_prepareHold(token: token, active: true)
        recorder.test_armSecureInputGuard()
        recorder.test_bufferAudio(try speechBuffer())
        recorder.stopRecording()
        await drainMainQueue()
        XCTAssertTrue(recorder.test_stopGracePending)

        secure = true
        recorder.test_flushStopGrace()
        XCTAssertFalse(recorder.test_secureInputGuardArmed)
        XCTAssertEqual(recorder.test_bufferCount, 0, "Grace audio must not be retained")
        await drainMainQueue()
        XCTAssertEqual(failures, [.secureInputBlocked])
        XCTAssertEqual(logged, 0)
    }

    // MARK: - Pipeline: one persistence decision

    private final class Observer: TextInjectionObserver {
        var observedUTF16Units = 0
        var observedPasteChordCount = 0
        var keycodeZeroKeyDownCount = 0
        var canaryObservedCount = 0
        var wentBlind = false
        func resetObservedCount() { observedUTF16Units = 0 }
        func resetCanaryCount() { canaryObservedCount = 0 }
        func stop() {}
    }

    private let releasePID: pid_t = 42

    private func field() -> CaretContext.Snapshot {
        CaretContext.Snapshot(value: "", location: 0, selectionLength: .readable(0),
            precedingChar: .startOfField, isUnknown: false,
            focusedElement: AXUIElementCreateApplication(releasePID),
            focusedRole: kAXTextAreaRole as String, focusedIsEditable: true)
    }

    private struct Outcome {
        let result: TranscriptionPipeline.InjectPipelineResult
        let historyRows: Int
        let corrections: Int
        let failures: [DictationFailure]
    }

    private enum SecureScenario {
        /// Never on.
        case off
        /// On for exactly one injector check mid-insert, off again before the
        /// pipeline re-reads it (audit P1-08-02).
        case transientDuringInsert
        /// On at the pipeline's delivery gate (audit P1-09-05: corrections).
        case onAtGate
    }

    @MainActor
    private func deliver(_ scenario: SecureScenario) -> Outcome {
        TextInjector.resetDedupeStateForTesting()
        defer { TextInjector.resetDedupeStateForTesting() }
        let board = NSPasteboard(name: .init("murmur.secure-gate.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        let pipeline = TranscriptionPipeline()
        pipeline.smartLeadingSpaceEnabled = false
        let held = field()
        let token = pipeline.test_holdSnapshot(held, frontmostPID: releasePID)
        var rows = 0
        var corrections = 0
        var failures: [DictationFailure] = []
        pipeline.onTranscription = { text, _ in
            (text, [CorrectionRecord(heard: "murmer", replaced: "Murmur", source: .dictionary)])
        }
        pipeline.onCorrectionsRecorded = { corrections += $0.count }
        pipeline.onTranscriptionLogged = { _, _, _, _, _, _ in rows += 1 }
        pipeline.onFailure = { failures.append($0) }
        let observer = Observer()
        // Reads left that report Secure Input on; Int.max means "stays on".
        var secureReadsPending = scenario == .onAtGate ? Int.max : 0
        pipeline.deliveryHooks = .init(injector: .init(
            pasteboard: board,
            target: {
                let secure = secureReadsPending > 0
                if secure, secureReadsPending != Int.max { secureReadsPending -= 1 }
                return .init(secureInput: secure, pid: self.releasePID, bundleIdentifier: "com.example.editor")
            },
            createObserver: { observer },
            postUnicode: { text in
                switch scenario {
                case .off:
                    observer.observedUTF16Units += text.utf16.count
                case .transientDuringInsert:
                    // Delivery stays unproven, so the injector rechecks before
                    // its canary probe: that one check sees Secure Input.
                    secureReadsPending = 1
                case .onAtGate:
                    XCTFail("Secure Input at the gate must block typing")
                }
                return text.utf16.count
            },
            postPasteChord: { XCTFail("No paste may follow"); return false },
            postCanary: { XCTFail("The canary must not post"); return false },
            waitForConfirmation: { _, _ in observer.observedUTF16Units }
        ), snapshot: { held })
        var result: TranscriptionPipeline.InjectPipelineResult?
        let done = expectation(description: "delivery completed")
        pipeline.finishTranscription(text: "Hello murmer.", hadExplicitTrailingNewline: false,
            engineID: "fixture", audioPath: nil, replaceHistoryEntryID: nil,
            sessionHeldToken: token, sessionHeldSnapshot: held, sessionHeldFrontmostPID: releasePID,
            completion: { result = $0; done.fulfill() })
        wait(for: [done], timeout: 5)
        let flushed = expectation(description: "main queue drained")
        DispatchQueue.main.async { flushed.fulfill() }
        wait(for: [flushed], timeout: 5)
        XCTAssertNil(board.string(forType: .string), "Nothing may land on the clipboard")
        return Outcome(result: result ?? .failed, historyRows: rows, corrections: corrections, failures: failures)
    }

    @MainActor
    func testDeliveredTakeRecordsHistoryAndCorrectionsOnce() {
        let outcome = deliver(.off)
        XCTAssertEqual(outcome.result, .inserted)
        XCTAssertEqual(outcome.historyRows, 1)
        XCTAssertEqual(outcome.corrections, 1)
        XCTAssertTrue(outcome.failures.isEmpty)
    }

    @MainActor
    func testTransientSecureInputDuringInsertSavesNothing() {
        let outcome = deliver(.transientDuringInsert)
        XCTAssertEqual(outcome.result, .failed)
        XCTAssertEqual(outcome.historyRows, 0, "A Secure Input abort must not reach History")
        XCTAssertEqual(outcome.corrections, 0, "Corrections quote the dictated words")
        XCTAssertEqual(outcome.failures, [.secureInputBlocked])
    }

    @MainActor
    func testSecureInputAtGateRecordsNoCorrections() {
        let outcome = deliver(.onAtGate)
        XCTAssertEqual(outcome.result, .failed)
        XCTAssertEqual(outcome.historyRows, 0)
        XCTAssertEqual(outcome.corrections, 0, "Corrections must wait for the delivery decision")
        XCTAssertEqual(outcome.failures, [.secureInputBlocked])
    }

    func testBlockedBySecureInputNeverLogsEvenWhenLiveFlagCleared() {
        let outcome = TranscriptionPipeline.secureInputOutcome(
            secureInput: false, insertResult: .blockedBySecureInput)
        XCTAssertFalse(outcome.shouldLog)
        XCTAssertEqual(outcome.failure, .secureInputBlocked)
        XCTAssertEqual(outcome.pipelineResult, .failed)
    }
}
