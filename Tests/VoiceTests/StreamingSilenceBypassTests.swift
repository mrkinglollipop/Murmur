import AVFoundation
import XCTest
@testable import Voice

/// Short silent gestures, and recovery from live versus finalized text.
final class StreamingSilenceBypassTests: XCTestCase {

    private func shouldCancel(
        held: TimeInterval?,
        captured: TimeInterval,
        speech: Bool = false,
        streamText: Bool = false
    ) -> Bool {
        StreamingCoordinator.shouldTakeSilenceCancel(
            everHadStreamText: streamText,
            heldSeconds: held,
            bufferedSeconds: captured,
            hadSpeech: speech
        )
    }

    func testSilenceCancelWhenNoStreamTextAndNoAudio() {
        XCTAssertTrue(shouldCancel(held: 1.93, captured: 0))
        XCTAssertFalse(shouldCancel(held: 1.93, captured: 0, streamText: true))
    }

    func testTinySilentHoldIsDiscardedEvenWhenReleaseTailCrossesFloor() {
        XCTAssertTrue(shouldCancel(held: 0.15, captured: 0.55))
        XCTAssertTrue(shouldCancel(held: 0.29, captured: 0.69))
    }

    func testQuietLongerHoldAndSpeechAtReleaseBothBypassSilenceCancel() {
        XCTAssertFalse(shouldCancel(held: 1.93, captured: 2.33))
        XCTAssertFalse(shouldCancel(held: 0.15, captured: 0.55, speech: true))
        XCTAssertFalse(shouldCancel(held: 0.15, captured: 0.55, streamText: true))
    }

    func testQuietShortDictationWithReleaseTailIsNotCancelled() {
        XCTAssertFalse(shouldCancel(held: 0.45, captured: 0.85))
    }

    func testFloorBoundary() {
        XCTAssertTrue(shouldCancel(held: 0.29, captured: 0.69))
        XCTAssertFalse(shouldCancel(held: 0.3, captured: 0.7))
        XCTAssertFalse(shouldCancel(held: nil, captured: 0.2))
    }

    func testBufferedSecondsSumsFrames() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        func buffer(frames: AVAudioFrameCount) -> AVAudioPCMBuffer {
            let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            b.frameLength = frames
            return b
        }
        XCTAssertEqual(StreamingCoordinator.bufferedSeconds([]), 0)
        XCTAssertEqual(
            StreamingCoordinator.bufferedSeconds([buffer(frames: 24_000)]),
            0.5,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            StreamingCoordinator.bufferedSeconds(
                [buffer(frames: 48_000), buffer(frames: 24_000)]
            ),
            1.5,
            accuracy: 0.0001
        )
    }

    @MainActor
    func testGeminiStopKeepsFinalAndDraftSeparate() async throws {
        let fixtures: [(draft: String, final: String, expected: String?)] = [
            (
                "Please book Thursday's meeting and send the agenda to the whole team.",
                "Please cancel Thursday's meeting.",
                nil
            ),
            (
                "Please cancel Thursday's meeting. I'll follow up tomorrow.",
                "Please cancel Thursday's meeting.",
                "Please cancel Thursday's meeting. I'll follow up tomorrow."
            ),
            (
                "Uh, uh, please cancel Thursday's meeting",
                "Please cancel Thursday's meeting.",
                "Please cancel Thursday's meeting."
            )
        ]
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144_000))
        buffer.frameLength = 144_000

        for fixture in fixtures {
            let endFrame = expectation(description: "terminal frame for \(fixture.draft)")
            let result = expectation(description: "stop result for \(fixture.draft)")
            let session = GeminiLiveTranscriber(apiKey: "fixture", messageSender: { message in
                if case .string(let json) = message,
                   json.contains("audioStreamEnd") || json.contains("activityEnd") {
                    endFrame.fulfill()
                }
            })
            try await session.start(beforeReadiness: {
                session.handleServerEvent(#"{"setupComplete":{}}"#)
            })
            session.handleServerEvent(try geminiTranscriptEvent(key: "interimInputTranscription", text: fixture.draft))
            let coordinator = StreamingCoordinator(geminiSession: session)
            XCTAssertTrue(coordinator.handleStopGemini(
                context: .init(duration: 9, heldDuration: 8.6, hadSpeech: true, bufferedAudio: [buffer], streamTextEver: true),
                onSilence: {
                    XCTFail("speech must bypass silence cancellation")
                    result.fulfill()
                },
                onStreamSuccess: { text in
                    XCTAssertEqual(text, fixture.expected)
                    result.fulfill()
                },
                onBatchFallback: { buffers, duration in
                    XCTAssertNil(fixture.expected)
                    XCTAssertTrue(buffers.first === buffer)
                    XCTAssertEqual(duration, 9)
                    result.fulfill()
                }
            ))
            await fulfillment(of: [endFrame], timeout: 2)
            session.handleServerEvent(try geminiTranscriptEvent(key: "inputTranscription", text: fixture.final))
            session.handleServerEvent(#"{"serverContent":{"turnComplete":true}}"#)
            await fulfillment(of: [result], timeout: 3)
        }
    }

    private func geminiTranscriptEvent(key: String, text: String) throws -> String {
        let event = ["serverContent": [key: ["text": text]]]
        return String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
    }

    func testEmptyFinalizeRecoversPreFinalizeSnapshot() {
        let recovered = StreamingCoordinator.streamSuccessTextOrBatchFallback(
            finalizeText: "",
            preFinalizeSnapshot: "hello there",
            truncated: false
        )
        XCTAssertEqual(recovered, "hello there")
    }

    func testEmptyFinalizeWithEmptySnapshotFallsBackToBatch() {
        XCTAssertNil(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: "",
                preFinalizeSnapshot: "   ",
                truncated: false
            )
        )
    }

    func testNonEmptyFinalizePrefersFinalizeText() {
        XCTAssertEqual(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: "final words",
                preFinalizeSnapshot: "stale",
                truncated: false
            ),
            "final words"
        )
    }

    func testTruncatedFinalizeFallsBackEvenWithSnapshot() {
        XCTAssertNil(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: "hi",
                preFinalizeSnapshot: "longer snapshot text",
                truncated: true
            ),
            "truncated non-empty finalize still takes batch fallback when snapshot does not extend"
        )
    }

    func testTailLossRecoversSnapshotWhenFinalizeIsPrefix() {
        let finalize = "I notice it happens with longer dictations."
        let snapshot = finalize + " That's when I'm noticing it."
        XCTAssertEqual(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: finalize,
                preFinalizeSnapshot: snapshot,
                duration: 22,
                truncated: false
            ),
            "I notice it happens with longer dictations. That's when I'm noticing it."
        )
    }

    func testTailLossRecoversSnapshotOnLongHoldEvenWhenFinalizeIsNonEmpty() {
        let firstHalf = String(repeating: "word ", count: 80).trimmingCharacters(in: .whitespaces)
        let secondHalf = "and this is the missing tail at the end."
        let snapshot = firstHalf + " " + secondHalf
        let finalize = firstHalf
        XCTAssertEqual(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: finalize,
                preFinalizeSnapshot: snapshot,
                duration: 90,
                truncated: false
            ),
            snapshot
        )
    }

    func testTruncatedFinalizeStillRecoversWhenSnapshotExtends() {
        let finalize = "short"
        let snapshot = "short but the hud had the whole sentence here"
        XCTAssertEqual(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: finalize,
                preFinalizeSnapshot: snapshot,
                duration: 20,
                truncated: true
            ),
            "short but the hud had the whole sentence here"
        )
    }

    func testLongHoldLengthMismatchWithoutExtensionFallsBackToBatch() {
        XCTAssertNil(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: "hello the world",
                preFinalizeSnapshot: "completely different much longer snapshot text that diverged",
                duration: 60,
                truncated: false
            ),
            "long hold with diverged snapshot must batch re-decode from buffered audio"
        )
    }

    func testShortHoldLengthMismatchDoesNotForceBatch() {
        XCTAssertEqual(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: "hello the world",
                preFinalizeSnapshot: "completely different much longer snapshot text",
                duration: 5,
                truncated: false
            ),
            "hello the world",
            "below duration floor, prefer finalize over batch"
        )
    }

    func testCompetingLongerSnapshotTailFallsBackToBufferedAudio() {
        XCTAssertNil(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: "It's just an ad.",
                preFinalizeSnapshot: "It's just an absolute joke.",
                duration: 12,
                truncated: false
            ),
            "a corrected but shorter final must not silently discard a competing snapshot tail"
        )
    }

    func testMinorAuthoritativeCorrectionDoesNotForceBatch() {
        XCTAssertEqual(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: "I want the red car.",
                preFinalizeSnapshot: "I want the blue car.",
                duration: 12,
                truncated: false
            ),
            "I want the red car."
        )
    }

    func testAbruptlyCutTrailingHyphen() {
        XCTAssertTrue(
            StreamingCoordinator.streamTextLooksAbruptlyCut(
                "I don't know what language that-"
            )
        )
        XCTAssertTrue(
            StreamingCoordinator.streamTextLooksAbruptlyCut(
                "and instead of injecting, it highlighted the-"
            )
        )
        XCTAssertFalse(
            StreamingCoordinator.streamTextLooksAbruptlyCut(
                "Complete sentence with a dash — fine."
            )
        )
        XCTAssertFalse(
            StreamingCoordinator.streamTextLooksAbruptlyCut(
                "Complete sentence."
            )
        )
    }

    func testAbruptlyCutTrailingEllipsis() {
        XCTAssertTrue(
            StreamingCoordinator.streamTextLooksAbruptlyCut(
                "I don't know what language that...   \n"
            )
        )
        XCTAssertTrue(
            StreamingCoordinator.streamTextLooksAbruptlyCut(
                "I don't know what language that…\""
            )
        )
        XCTAssertFalse(
            StreamingCoordinator.streamTextLooksAbruptlyCut("."))
        XCTAssertFalse(
            StreamingCoordinator.streamTextLooksAbruptlyCut("..."))
        XCTAssertFalse(
            StreamingCoordinator.streamTextLooksAbruptlyCut("…"))
        XCTAssertFalse(
            StreamingCoordinator.streamTextLooksAbruptlyCut("Wait... then continue."))
        XCTAssertFalse(
            StreamingCoordinator.streamTextLooksAbruptlyCut("Complete sentence."))
        XCTAssertFalse(
            StreamingCoordinator.streamTextLooksAbruptlyCut("A complete question?"))
    }

    func testAbruptlyCutForcesBatchEvenWhenCpsLooksFine() {
        let cut = "Also, where it says the name Aegis, next to its logo, underneath the main image, and next to Mission Control, I don't know what language that-"
        XCTAssertTrue(StreamingCoordinator.streamTextLooksAbruptlyCut(cut))
        XCTAssertNil(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: cut,
                preFinalizeSnapshot: cut,
                duration: 12,
                truncated: true
            ),
            "mid-word hyphen must not inject — batch from buffered audio"
        )
    }

    func testSnapshotExtendsFinalizeCaseInsensitive() {
        XCTAssertTrue(
            StreamingCoordinator.snapshotExtendsFinalize(
                finalize: "Hello There",
                snapshot: "hello there friend"
            )
        )
    }

    func testSnapshotDoesNotExtendWhenUnrelated() {
        XCTAssertFalse(
            StreamingCoordinator.snapshotExtendsFinalize(
                finalize: "final words",
                snapshot: "stale"
            )
        )
    }

    func testSnapshotExtendsWhenFinalizeAddsTrailingPunctuation() {
        XCTAssertTrue(
            StreamingCoordinator.snapshotExtendsFinalize(
                finalize: "I notice it happens with longer dictations.",
                snapshot: "I notice it happens with longer dictations that's when I'm noticing it"
            )
        )
        XCTAssertEqual(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: "I notice it happens with longer dictations.",
                preFinalizeSnapshot: "I notice it happens with longer dictations that's when I'm noticing it",
                duration: 22,
                truncated: false
            ),
            "I notice it happens with longer dictations. That's when I'm noticing it"
        )
    }

    func testTruncatedExtendingSnapshotStillBelowCpsFallsBackToBatch() {
        XCTAssertNil(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: "short",
                preFinalizeSnapshot: "short and extra",
                duration: 20,
                truncated: true
            ),
            "snapshot that still fails the cps floor must batch, not inject a short HUD"
        )
    }

    func testPostReleaseCaptureGraceScalesForLongHolds() {
        XCTAssertEqual(AudioRecorder.postReleaseCaptureGrace(forHoldDuration: 15), 0.400, accuracy: 0.0001)
        XCTAssertEqual(AudioRecorder.postReleaseCaptureGrace(forHoldDuration: 35), 0.500, accuracy: 0.0001)
        XCTAssertEqual(AudioRecorder.postReleaseCaptureGrace(forHoldDuration: 55), 0.600, accuracy: 0.0001)
        XCTAssertEqual(
            AudioRecorder.postReleaseCaptureGrace(forHoldDuration: 10),
            0.400,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            AudioRecorder.postReleaseCaptureGrace(forHoldDuration: 60),
            0.600,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            AudioRecorder.postReleaseCaptureGrace(forHoldDuration: 180),
            0.600,
            accuracy: 0.0001,
            "long holds cap at 0.6s of post-release capture"
        )
    }

    func testSnapshotSupersetContainsFinalizeHeadLoss() {
        let finalize = "Rest of the sentence."
        let snapshot = "First sentence. Rest of the sentence."
        XCTAssertTrue(
            StreamingCoordinator.snapshotSupersetContainsFinalize(
                finalize: finalize,
                snapshot: snapshot
            )
        )
        XCTAssertEqual(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: finalize,
                preFinalizeSnapshot: snapshot,
                duration: 22,
                truncated: false
            ),
            "First sentence. Rest of the sentence."
        )
    }

    func testSnapshotSupersetRecoversHeadLossDespiteFinalizePunctuation() {
        let finalize = "then we went home."
        let snapshot = "so first we ate then we went home"
        XCTAssertTrue(
            StreamingCoordinator.snapshotSupersetContainsFinalize(
                finalize: finalize,
                snapshot: snapshot
            )
        )
        XCTAssertEqual(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: finalize,
                preFinalizeSnapshot: snapshot,
                duration: 22,
                truncated: false
            ),
            "so first we ate. then we went home."
        )
    }

    func testTailRecoveryKeepsFinalizeWithoutSnapshotFiller() {
        XCTAssertEqual(
            StreamingCoordinator.streamSuccessTextOrBatchFallback(
                finalizeText: "we should go.",
                preFinalizeSnapshot: "we should go you know",
                duration: 12,
                truncated: false
            ),
            "we should go."
        )
    }

    func testSnapshotSupersetDoesNotRecoverUnrelatedText() {
        XCTAssertFalse(
            StreamingCoordinator.snapshotSupersetContainsFinalize(
                finalize: "hello the world",
                snapshot: "completely different much longer snapshot text"
            )
        )
    }

    func testSnapshotSupersetRejectsTriviallyShortFinalizeWithoutMeaningfulExtra() {
        XCTAssertFalse(
            StreamingCoordinator.snapshotSupersetContainsFinalize(
                finalize: "ok",
                snapshot: "ok then"
            )
        )
    }
}
