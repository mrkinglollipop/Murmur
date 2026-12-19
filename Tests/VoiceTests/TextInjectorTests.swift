import AppKit
import XCTest
@testable import Voice

final class TextInjectorTests: XCTestCase {

  private static let testPasteboardName = NSPasteboard.Name("com.matt.voice-dictation.textinjector-tests")

  private var testPasteboard: NSPasteboard {
    NSPasteboard(name: Self.testPasteboardName)
  }

  override func setUp() {
    super.setUp()
    TextInjector.resetDedupeStateForTesting()
    TextInjector.deliveryLaneForTesting = nil
  }

  override func tearDown() {
    TextInjector.resetDedupeStateForTesting()
    TextInjector.deliveryLaneForTesting = nil
    TextInjector.resetDeferredRestoreGenerationForTesting()
    testPasteboard.clearContents()
    super.tearDown()
  }

    // MARK: - Chunking

    func testChunkUTF16Units_emptyString() {
        XCTAssertTrue(TextInjector.chunkUTF16Units("").isEmpty)
    }

    func testChunkUTF16Units_singleChunk() {
        let text = "hello"
        let chunks = TextInjector.chunkUTF16Units(text)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0], Array(text.utf16))
    }

    func testChunkUTF16Units_exactlySixteenUnits() {
        let text = String(repeating: "a", count: 16)
        let chunks = TextInjector.chunkUTF16Units(text)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0].count, 16)
    }

    func testChunkUTF16Units_seventeenUnitsSplitsIntoTwoChunks() {
        let text = String(repeating: "b", count: 17)
        let chunks = TextInjector.chunkUTF16Units(text)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[0].count, 16)
        XCTAssertEqual(chunks[1].count, 1)
        XCTAssertEqual(chunks.flatMap { $0 }, Array(text.utf16))
    }

    func testChunkUTF16Units_surrogatePairCountsAsTwoUTF16Units() {
        let text = "😀"
        XCTAssertEqual(text.utf16.count, 2)
        let chunks = TextInjector.chunkUTF16Units(text)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0].count, 2)
    }

    func testChunkUTF16Units_customChunkSize() {
        let text = "abcdefgh"
        let chunks = TextInjector.chunkUTF16Units(text, maxChunkSize: 3)
        XCTAssertEqual(chunks.map(\.count), [3, 3, 2])
    }

    func testChunkUTF16Units_emojiStraddlingBoundaryStaysWhole() {
        // 15 units then a surrogate pair: a fixed 16-unit split would cut it.
        let text = String(repeating: "a", count: 15) + "😀" + "b"
        let chunks = TextInjector.chunkUTF16Units(text)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[0], Array(String(repeating: "a", count: 15).utf16))
        XCTAssertEqual(chunks[1], Array("😀b".utf16))
        for chunk in chunks {
            // A lone surrogate would decode to U+FFFD.
            XCTAssertFalse(String(decoding: chunk, as: UTF16.self).unicodeScalars.contains("\u{FFFD}"))
        }
        XCTAssertEqual(chunks.flatMap { $0 }, Array(text.utf16))
    }

    func testChunkUTF16Units_graphemeLongerThanCapGoesAlone() {
        let family = "👨‍👩‍👧‍👦" // 11 UTF-16 units
        let text = "abcdefgh" + family + family
        let chunks = TextInjector.chunkUTF16Units(text, maxChunkSize: 8)
        XCTAssertEqual(chunks.map(\.count), [8, 11, 11])
        XCTAssertEqual(chunks.flatMap { $0 }, Array(text.utf16))
    }

    // MARK: - Paste retry gate

    func testShouldRetryPaste_neverRetriesAfterObservedChord() {
        XCTAssertFalse(TextInjector.shouldRetryPaste(chordObserved: true, retryOnAmbiguous: true))
        XCTAssertFalse(TextInjector.shouldRetryPaste(chordObserved: true, retryOnAmbiguous: false))
    }

    func testShouldRetryPaste_retriesDroppedChordOnlyWhenAllowed() {
        XCTAssertTrue(TextInjector.shouldRetryPaste(chordObserved: false, retryOnAmbiguous: true))
        XCTAssertFalse(TextInjector.shouldRetryPaste(chordObserved: false, retryOnAmbiguous: false))
    }

    func testShouldRetryPaste_blindObserverDoesNotDuplicateDeliveredPaste() {
        var field = "delivered transcript"
        if TextInjector.shouldRetryPaste(chordObserved: false, retryOnAmbiguous: true, wentBlind: true) {
            field += "delivered transcript"
        }
        XCTAssertEqual(field, "delivered transcript")
    }

    private final class FakeObserver: TextInjectionObserver {
        var observedUTF16Units = 0
        var observedPasteChordCount = 0
        var keycodeZeroKeyDownCount = 0
        var canaryObservedCount = 0
        var wentBlind = false
        var stopped = false

        func resetObservedCount() {
            observedUTF16Units = 0
            observedPasteChordCount = 0
            keycodeZeroKeyDownCount = 0
            canaryObservedCount = 0
        }
        func resetCanaryCount() { canaryObservedCount = 0 }
        func stop() { stopped = true }
    }

    private final class InjectionHarness {
        let observer = FakeObserver()
        let pasteboard: NSPasteboard
        var secureInput = false
        var pid: pid_t? = 123
        var bundleIdentifier = "com.example.editor"
        var observerAvailable = true
        var unicodePosts = 0
        var pastePosts = 0
        var canaryPosts = 0
        var unicodeResult = 4
        var afterUnicode: (() -> Void)?
        var beforeTargetRead: (() -> Void)?
        var onWait: ((TextInjector.ConfirmationCounter) -> Int)?

        init(pasteboard: NSPasteboard) {
            self.pasteboard = pasteboard
        }

        func injector() -> TextInjector {
            TextInjector(hooks: TextInjector.Hooks(
                pasteboard: pasteboard,
                target: {
                    self.beforeTargetRead?()
                    return TextInjector.InjectionTarget(
                        secureInput: self.secureInput,
                        pid: self.pid,
                        bundleIdentifier: self.bundleIdentifier
                    )
                },
                createObserver: { self.observerAvailable ? self.observer : nil },
                postUnicode: { _ in
                    self.unicodePosts += 1
                    self.afterUnicode?()
                    return self.unicodeResult
                },
                postPasteChord: {
                    self.pastePosts += 1
                    return true
                },
                postCanary: {
                    self.canaryPosts += 1
                    return true
                },
                waitForConfirmation: { _, counter in self.onWait?(counter) ?? 0 }
            ))
        }
    }

    func testSafariPasteRejectsClipboardOverwriteDuringSelectionValidation() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.bundleIdentifier = "com.apple.Safari"
        harness.onWait = { _ in 1 }
        XCTAssertEqual(harness.injector().insert("replacement longer than one chunk", expectedTargetPID: 123,
            validateSelection: {
                self.testPasteboard.clearContents()
                self.testPasteboard.setString("foreign payload", forType: .string)
                return true
            }), .failed)
        XCTAssertEqual(harness.pastePosts, 0, "No chord may consume the foreign payload")
        XCTAssertEqual(harness.unicodePosts, 0)
    }

    func testBlindPasteRejectsClipboardOverwriteDuringSelectionValidation() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.observerAvailable = false
        XCTAssertEqual(harness.injector().insert("replacement", expectedTargetPID: 123,
            validateSelection: {
                self.testPasteboard.clearContents()
                self.testPasteboard.setString("foreign payload", forType: .string)
                return true
            }), .failed)
        XCTAssertEqual(harness.pastePosts, 0, "No blind chord may consume the foreign payload")
    }

    func testPasteFallbackRejectsClipboardOverwriteDuringSelectionValidation() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.unicodeResult = 0
        harness.onWait = { _ in 1 }
        XCTAssertEqual(harness.injector().insert("replacement", expectedTargetPID: 123,
            validateSelection: {
                self.testPasteboard.clearContents()
                self.testPasteboard.setString("foreign payload", forType: .string)
                return true
            }), .failed)
        XCTAssertEqual(harness.pastePosts, 0, "No fallback chord may consume the foreign payload")
    }

    func testEditSelectionChangedAfterEntryPostsNoText() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        var selectionMatches = true
        var reads = 0
        harness.beforeTargetRead = {
            reads += 1
            if reads > 1 { selectionMatches = false }
        }
        harness.onWait = { _ in 4 }
        XCTAssertTrue(selectionMatches) // Pipeline validation succeeded.
        XCTAssertEqual(harness.injector().insert("text", expectedTargetPID: 123,
            validateSelection: { selectionMatches }), .failed)
        XCTAssertEqual(harness.unicodePosts, 0)
        XCTAssertEqual(harness.pastePosts, 0)
    }

    func testEditSelectionChangedBeforeUnicodeRetryDoesNotRetype() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        var selectionMatches = true
        harness.onWait = { counter in
            if case .canary = counter { selectionMatches = false; return 1 }
            return 0
        }
        XCTAssertEqual(harness.injector().insert("text", expectedTargetPID: 123,
            validateSelection: { selectionMatches }), .failed)
        XCTAssertEqual(harness.unicodePosts, 1)
        XCTAssertEqual(harness.pastePosts, 0)
    }

    func testEditSelectionChangedBeforePasteFallbackPostsNoPaste() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        var selectionMatches = true
        harness.unicodeResult = 0
        harness.afterUnicode = { selectionMatches = false }
        XCTAssertEqual(harness.injector().insert("text", expectedTargetPID: 123,
            validateSelection: { selectionMatches }), .failed)
        XCTAssertEqual(harness.pastePosts, 0)
    }

    func testEditPreservesSelectedBoundaryWhitespaceThroughPreparationAndInjection() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.onWait = { _ in 10 }
        let prepared = TranscriptionPipeline.prepareVoiceEditResult("small cat ", selection: "big cat ")
        XCTAssertEqual(prepared, "small cat ")
        let result = harness.injector().insert(prepared, expectedTargetPID: 123,
            validateSelection: { true }, preserveBoundaryWhitespace: true)
        guard case .inserted(let delivered) = result else { return XCTFail("Expected delivery") }
        let field = ("big cat sat" as NSString).replacingCharacters(in: NSRange(location: 0, length: 8), with: delivered)
        XCTAssertEqual(field, "small cat sat")
    }

    func testOrdinaryDictationSwitchAtInjectorEntryPostsNoText() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        let heldPID: pid_t = 42
        XCTAssertFalse(TranscriptionPipeline.shouldAbortInjectAfterTransforms(
            replaceHistoryEntryID: nil, heldPID: heldPID, latePID: heldPID))
        harness.pid = 99
        harness.onWait = { _ in 4 }
        let expected = TranscriptionPipeline.expectedDeliveryPID(heldPID: heldPID, isHistoryRetry: false, latePID: heldPID)
        XCTAssertEqual(harness.injector().insert("text", expectedTargetPID: expected), .failed)
        XCTAssertEqual(harness.unicodePosts, 0)
        XCTAssertEqual(harness.pastePosts, 0)
    }

    func testManualInsertionIntoAnInactiveAppLeavesClipboardUnchanged() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        testPasteboard.clearContents()
        testPasteboard.setString("prior copy", forType: .string)
        harness.pid = 99

        XCTAssertEqual(harness.injector().insert(
            "saved transcript", expectedTargetPID: 123, leaveClipboardOnTargetChange: false
        ), .failed)
        XCTAssertEqual(harness.unicodePosts, 0)
        XCTAssertEqual(harness.pastePosts, 0)
        XCTAssertEqual(testPasteboard.string(forType: .string), "prior copy")
    }

    func testEditSelectionChangedBeforePasteRetryDoesNotPasteAgain() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.unicodeResult = 0
        var selectionMatches = true
        harness.onWait = { counter in
            if case .pasteChord = counter { selectionMatches = false }
            return 0
        }
        XCTAssertEqual(harness.injector().insert("text", expectedTargetPID: 123,
            validateSelection: { selectionMatches }), .failed)
        XCTAssertEqual(harness.pastePosts, 1)
    }

    func testEditSelectionChangedBeforeBlindPastePostsNoText() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.observerAvailable = false
        XCTAssertEqual(harness.injector().insert("text", expectedTargetPID: 123,
            validateSelection: { false }), .failed)
        XCTAssertEqual(harness.unicodePosts, 0)
        XCTAssertEqual(harness.pastePosts, 0)
    }

    func testEditSelectionChangedBeforeSafariPastePostsNoText() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.bundleIdentifier = "com.apple.Safari"
        XCTAssertEqual(harness.injector().insert("long enough for multiple chunks", expectedTargetPID: 123,
            validateSelection: { false }), .failed)
        XCTAssertEqual(harness.unicodePosts, 0)
        XCTAssertEqual(harness.pastePosts, 0)
    }

    func testMissingFrontmostIdentityAfterEntryPostsNoText() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        var reads = 0
        harness.beforeTargetRead = {
            reads += 1
            if reads > 1 { harness.pid = nil }
        }
        XCTAssertEqual(harness.injector().insert("text", expectedTargetPID: 123), .failed)
        XCTAssertEqual(harness.unicodePosts, 0)
        XCTAssertEqual(harness.pastePosts, 0)
    }

    func testDeliveryTargetRequiresOriginalHoldExceptForHistoryRetry() {
        XCTAssertNil(TranscriptionPipeline.expectedDeliveryPID(heldPID: nil, isHistoryRetry: false, latePID: 99))
        XCTAssertEqual(TranscriptionPipeline.expectedDeliveryPID(heldPID: 42, isHistoryRetry: false, latePID: 99), 42)
        XCTAssertEqual(TranscriptionPipeline.expectedDeliveryPID(heldPID: 42, isHistoryRetry: true, latePID: 99), 99)
        XCTAssertNil(TranscriptionPipeline.expectedDeliveryPID(heldPID: 42, isHistoryRetry: true, latePID: nil))
    }

    func testEditWhitespaceUsesSelectionBoundariesEvenWhenModelOmitsThem() {
        XCTAssertEqual(TranscriptionPipeline.prepareVoiceEditResult("word", selection: "    "), "    word")
        XCTAssertEqual(TranscriptionPipeline.prepareVoiceEditResult("small cat", selection: "big cat "), "small cat ")
        XCTAssertEqual(TranscriptionPipeline.prepareVoiceEditResult(" small cat ", selection: "\tbig cat\n"), "\tsmall cat\n")
        XCTAssertEqual(TranscriptionPipeline.prepareVoiceEditResult(" small cat ", selection: "big cat"), "small cat")
    }

    func testInsert_blindPasteObserverPostsOnlyOneChord() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.unicodeResult = 0
        harness.onWait = { counter in
            if case .pasteChord = counter { harness.observer.wentBlind = true }
            return 0
        }
        XCTAssertEqual(harness.injector().insert("text"), .failed)
        XCTAssertEqual(harness.pastePosts, 1)
        XCTAssertTrue(harness.observer.stopped)
    }

    func testInsert_liveObserverZeroPasteEvidenceAllowsOneRetry() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.unicodeResult = 0
        XCTAssertEqual(harness.injector().insert("text"), .failed)
        XCTAssertEqual(harness.pastePosts, 2)
    }

    func testInsert_lateUnicodeEvidenceDuringRetrySafetyCheckPreventsRetype() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        var retryEligible = false
        harness.onWait = { counter in
            if case .canary = counter {
                retryEligible = true
                return 1
            }
            return 0
        }
        harness.beforeTargetRead = {
            if retryEligible { harness.observer.observedUTF16Units = 1 }
        }
        XCTAssertEqual(harness.injector().insert("text"), .inserted(deliveredText: "text"))
        XCTAssertEqual(harness.unicodePosts, 1)
        XCTAssertEqual(harness.pastePosts, 0)
    }

    func testInsert_latePasteEvidenceDuringRetrySafetyCheckPreventsSecondChord() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.unicodeResult = 0
        var retryEligible = false
        harness.onWait = { counter in
            if case .pasteChord = counter {
                retryEligible = true
                self.testPasteboard.clearContents()
                self.testPasteboard.setString("external copy", forType: .string)
            }
            return 0
        }
        harness.beforeTargetRead = {
            if retryEligible { harness.observer.observedPasteChordCount = 1 }
        }
        XCTAssertEqual(harness.injector().insert("text"), .failed)
        XCTAssertEqual(harness.pastePosts, 1)
    }

    func testInsert_secureInputBeforeUnicodeRetryAbortsWithoutClipboardWrite() {
        testPasteboard.clearContents()
        testPasteboard.setString("user copy", forType: .string)
        let count = testPasteboard.changeCount
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.onWait = { counter in
            if case .canary = counter {
                harness.secureInput = true
                return 1
            }
            return 0
        }
        XCTAssertEqual(harness.injector().insert("text"), .blockedBySecureInput)
        XCTAssertEqual(harness.unicodePosts, 1)
        XCTAssertEqual(harness.pastePosts, 0)
        XCTAssertEqual(testPasteboard.changeCount, count)
        XCTAssertEqual(testPasteboard.string(forType: .string), "user copy")
        XCTAssertTrue(harness.observer.stopped)
    }

    func testInsert_appSwitchBeforeUnicodeRetryUsesClipboardFallback() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.onWait = { counter in
            if case .canary = counter {
                harness.pid = 456
                return 1
            }
            return 0
        }
        XCTAssertEqual(harness.injector().insert("text"), .failed)
        XCTAssertEqual(harness.unicodePosts, 1)
        XCTAssertEqual(harness.pastePosts, 0)
        XCTAssertEqual(testPasteboard.string(forType: .string), "text")
    }

    func testInsert_secureInputBeforePasteLaneLeavesClipboardUntouched() {
        testPasteboard.clearContents()
        testPasteboard.setString("user copy", forType: .string)
        let count = testPasteboard.changeCount
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.unicodeResult = 0
        harness.afterUnicode = { harness.secureInput = true }
        XCTAssertEqual(harness.injector().insert("text"), .blockedBySecureInput)
        XCTAssertEqual(harness.pastePosts, 0)
        XCTAssertEqual(testPasteboard.changeCount, count)
    }

    func testInsert_appSwitchBeforePasteLaneUsesClipboardFallback() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.unicodeResult = 0
        harness.afterUnicode = { harness.pid = 456 }
        XCTAssertEqual(harness.injector().insert("text"), .failed)
        XCTAssertEqual(harness.pastePosts, 0)
        XCTAssertEqual(testPasteboard.string(forType: .string), "text")
    }

    func testInsert_secureInputBeforePasteRetryDoesNotPostAgainOrRewriteClipboard() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.unicodeResult = 0
        var countAfterFirstPaste = 0
        harness.onWait = { counter in
            if case .pasteChord = counter {
                countAfterFirstPaste = self.testPasteboard.changeCount
                harness.secureInput = true
            }
            return 0
        }
        XCTAssertEqual(harness.injector().insert("text"), .blockedBySecureInput)
        XCTAssertEqual(harness.pastePosts, 1)
        XCTAssertEqual(testPasteboard.changeCount, countAfterFirstPaste)
    }

    func testInsert_appSwitchBeforePasteRetryUsesClipboardFallback() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.unicodeResult = 0
        harness.onWait = { counter in
            if case .pasteChord = counter { harness.pid = 456 }
            return 0
        }
        XCTAssertEqual(harness.injector().insert("text"), .failed)
        XCTAssertEqual(harness.pastePosts, 1)
        XCTAssertEqual(testPasteboard.string(forType: .string), "text")
    }

    func testInsert_secureInputAfterPasteboardPrepareBlocksChord() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.unicodeResult = 0
        testPasteboard.clearContents()
        harness.beforeTargetRead = {
            if self.testPasteboard.string(forType: .string) == "text" {
                harness.secureInput = true
            }
        }
        XCTAssertEqual(harness.injector().insert("text"), .blockedBySecureInput)
        XCTAssertEqual(harness.pastePosts, 0)
    }

    func testInsert_secureInputAfterPasteboardPrepareRestoresPriorClipboard() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.unicodeResult = 0
        testPasteboard.clearContents()
        testPasteboard.setString("user's prior copy", forType: .string)
        harness.beforeTargetRead = {
            if self.testPasteboard.string(forType: .string) == "text" {
                harness.secureInput = true
            }
        }
        XCTAssertEqual(harness.injector().insert("text"), .blockedBySecureInput)
        XCTAssertEqual(harness.pastePosts, 0)
        XCTAssertEqual(
            testPasteboard.string(forType: .string), "user's prior copy",
            "A secure-input abort must put the user's clipboard back, not leave the transcript"
        )
    }

    func testInsert_appSwitchAfterPasteboardPrepareBlocksChord() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.unicodeResult = 0
        testPasteboard.clearContents()
        harness.beforeTargetRead = {
            if self.testPasteboard.string(forType: .string) == "text" { harness.pid = 456 }
        }
        XCTAssertEqual(harness.injector().insert("text"), .failed)
        XCTAssertEqual(harness.pastePosts, 0)
        XCTAssertEqual(testPasteboard.string(forType: .string), "text")
    }

    func testInsert_appSwitchAbortRechecksSecureInputBeforeClipboardFallback() {
        testPasteboard.clearContents()
        testPasteboard.setString("user copy", forType: .string)
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.unicodeResult = 0
        harness.afterUnicode = { harness.pid = 456 }
        var switchedReads = 0
        harness.beforeTargetRead = {
            if harness.pid == 456 {
                switchedReads += 1
                if switchedReads > 1 { harness.secureInput = true }
            }
        }
        XCTAssertEqual(harness.injector().insert("text"), .failed)
        XCTAssertEqual(harness.pastePosts, 0)
        XCTAssertEqual(testPasteboard.string(forType: .string), "user copy")
    }

    func testInsert_blindPasteLaneRechecksSecureInputBeforeWrite() {
        testPasteboard.clearContents()
        testPasteboard.setString("user copy", forType: .string)
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.observerAvailable = false
        var reads = 0
        harness.beforeTargetRead = {
            reads += 1
            if reads > 1 { harness.secureInput = true }
        }
        XCTAssertEqual(harness.injector().insert("text"), .blockedBySecureInput)
        XCTAssertEqual(harness.pastePosts, 0)
        XCTAssertEqual(testPasteboard.string(forType: .string), "user copy")
    }

    /// Audit P1-08-01: the blind paste (no delivery observer) wrote the
    /// transcript, then a Secure Input check before the chord threw and left
    /// it on the clipboard. No chord was posted, so the user's copy goes back.
    func testInsert_blindPasteSecureAbortAfterWriteRestoresPriorClipboard() {
        testPasteboard.clearContents()
        testPasteboard.setString("user's prior copy", forType: .string)
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.observerAvailable = false
        harness.beforeTargetRead = {
            if self.testPasteboard.string(forType: .string) == "text" {
                harness.secureInput = true
            }
        }
        XCTAssertEqual(harness.injector().insert("text"), .blockedBySecureInput)
        XCTAssertEqual(harness.pastePosts, 0)
        XCTAssertEqual(
            testPasteboard.string(forType: .string), "user's prior copy",
            "A blind-paste Secure Input abort must not leave the transcript on the clipboard"
        )
    }

    func testInsert_blindPasteWithoutSecureInputStillLeavesTranscript() {
        testPasteboard.clearContents()
        testPasteboard.setString("user's prior copy", forType: .string)
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.observerAvailable = false
        XCTAssertEqual(harness.injector().insert("text"), .failed)
        XCTAssertEqual(harness.pastePosts, 1)
        XCTAssertEqual(testPasteboard.string(forType: .string), "text",
                       "An unconfirmed blind paste keeps its paste-it-yourself promise")
    }

    func testInsert_secureInputAtInsertIsBlockedNotFailed() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.secureInput = true
        XCTAssertEqual(harness.injector().insert("text"), .blockedBySecureInput)
        XCTAssertEqual(harness.unicodePosts, 0)
        XCTAssertFalse(TextInjector.InsertResult.blockedBySecureInput.wasInjectedForHistory)
    }

    func testInsert_safariPasteLaneRechecksAppIdentityBeforeWrite() {
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.bundleIdentifier = "com.apple.Safari"
        var reads = 0
        harness.beforeTargetRead = {
            reads += 1
            if reads > 1 { harness.pid = 456 }
        }
        XCTAssertEqual(harness.injector().insert(String(repeating: "a", count: 40)), .failed)
        XCTAssertEqual(harness.unicodePosts, 0)
        XCTAssertEqual(harness.pastePosts, 0)
        XCTAssertEqual(testPasteboard.string(forType: .string), String(repeating: "a", count: 40))
    }

    // MARK: - Safari atomic-paste routing

    func testInjectionLanes_safariMultiChunkUsesOnePasteOnly() {
        XCTAssertEqual(
            TextInjector.injectionLanes(bundleIdentifier: "com.apple.Safari", chunkCount: 4),
            [.pasteOnce]
        )
    }

    func testInjectionLanes_safariSingleChunkKeepsUnicodeThenPasteFallback() {
        XCTAssertEqual(
            TextInjector.injectionLanes(bundleIdentifier: "com.apple.Safari", chunkCount: 1),
            [.unicodeWithEvidence, .pasteOnce]
        )
    }

    func testInjectionLanes_otherAppsKeepUnicodeThenPasteFallback() {
        XCTAssertEqual(
            TextInjector.injectionLanes(bundleIdentifier: "com.apple.TextEdit", chunkCount: 4),
            [.unicodeWithEvidence, .pasteOnce]
        )
        XCTAssertEqual(
            TextInjector.injectionLanes(bundleIdentifier: nil, chunkCount: 4),
            [.unicodeWithEvidence, .pasteOnce]
        )
    }

    func testSafariXRegression_exactChunkPermutationRoutesAwayFromUnicode() {
        let expected = "Another bug fix, quality of life update for Murmur."
        let observedCorruption = "Another bug fix, quality of lifeur. update for Murm"
        let chunks = TextInjector.chunkUTF16Units(expected)

        XCTAssertEqual(chunks.count, 4)
        let swappedTail = chunks[0] + chunks[1] + chunks[3] + chunks[2]
        XCTAssertEqual(String(decoding: swappedTail, as: UTF16.self), observedCorruption)
        XCTAssertEqual(
            TextInjector.injectionLanes(bundleIdentifier: "com.apple.Safari", chunkCount: chunks.count),
            [.pasteOnce],
            "Safari must receive this transcript as one paste payload, with no unicode lane after an ambiguous paste"
        )
    }

    // MARK: - Fallback ordering

    func testResolveOutcome_confirmedOnFirstAttempt() {
        let outcome = TextInjector.resolveOutcome(confirmed: true, retryConfirmed: false)
        XCTAssertEqual(outcome.path, .confirmed)
        XCTAssertTrue(outcome.shouldReturnTrue)
    }

    func testResolveOutcome_confirmedIgnoresRetryFlag() {
        let outcome = TextInjector.resolveOutcome(confirmed: true, retryConfirmed: true)
        XCTAssertEqual(outcome.path, .confirmed)
        XCTAssertTrue(outcome.shouldReturnTrue)
    }

    func testResolveOutcome_confirmedOnRetry() {
        let outcome = TextInjector.resolveOutcome(confirmed: false, retryConfirmed: true)
        XCTAssertEqual(outcome.path, .confirmedOnRetry)
        XCTAssertTrue(outcome.shouldReturnTrue)
    }

    func testResolveOutcome_clipboardWhenAllFail() {
        let outcome = TextInjector.resolveOutcome(confirmed: false, retryConfirmed: false)
        XCTAssertEqual(outcome.path, .clipboard)
        XCTAssertFalse(outcome.shouldReturnTrue)
    }

    func testResolveOutcome_allFourInputCombinations() {
        let expectations: [(
            confirmed: Bool,
            retryConfirmed: Bool,
            path: TextInjector.InsertDeliveryPath,
            shouldReturnTrue: Bool
        )] = [
            (true, false, .confirmed, true),
            (true, true, .confirmed, true),
            (false, true, .confirmedOnRetry, true),
            (false, false, .clipboard, false),
        ]

        for item in expectations {
            let outcome = TextInjector.resolveOutcome(
                confirmed: item.confirmed,
                retryConfirmed: item.retryConfirmed
            )
            XCTAssertEqual(
                outcome.path,
                item.path,
                "confirmed=\(item.confirmed) retry=\(item.retryConfirmed)"
            )
            XCTAssertEqual(
                outcome.shouldReturnTrue,
                item.shouldReturnTrue,
                "confirmed=\(item.confirmed) retry=\(item.retryConfirmed)"
            )
        }
    }

    // MARK: - Unicode-lane evidence ladder (2026-08-31 blind-observer fix)
    //
    // Evidence: `keyboardGetUnicodeString` payload readback returned 0 for our
    // own synthetic events during a system stutter while a keycode-matched
    // Cmd-V chord posted moments later WAS observed. `unicodeLaneVerdict`
    // exists so "payload readback saw nothing" is never conflated with
    // "nothing was delivered".

    func testUnicodeLaneVerdict_confirmedWhenUtf16MeetsTarget() {
        let verdict = TextInjector.unicodeLaneVerdict(
            utf16Observed: 16, utf16Target: 16, keycodeZeroObserved: 0, chunkTarget: 1, wentBlind: false
        )
        XCTAssertEqual(verdict, .confirmed)
    }

    func testUnicodeLaneVerdict_confirmedWhenUtf16ExceedsTarget() {
        let verdict = TextInjector.unicodeLaneVerdict(
            utf16Observed: 20, utf16Target: 16, keycodeZeroObserved: 0, chunkTarget: 1, wentBlind: false
        )
        XCTAssertEqual(verdict, .confirmed)
    }

    func testUnicodeLaneVerdict_confirmedByKeycodeWhenPayloadReadbackBlind() {
        // The 2026-08-31 signature: utf16Observed stuck at 0, but every chunk's
        // keycode-0 keyDown was seen — the events flowed, only the payload
        // readback is blind.
        let verdict = TextInjector.unicodeLaneVerdict(
            utf16Observed: 0, utf16Target: 30, keycodeZeroObserved: 2, chunkTarget: 2, wentBlind: false
        )
        XCTAssertEqual(verdict, .confirmedByKeycode)
    }

    func testUnicodeLaneVerdict_partialUtf16AcceptsWithoutEscalation() {
        let verdict = TextInjector.unicodeLaneVerdict(
            utf16Observed: 10, utf16Target: 30, keycodeZeroObserved: 1, chunkTarget: 2, wentBlind: false
        )
        XCTAssertEqual(verdict, .acceptPartial)
    }

    func testUnicodeLaneVerdict_partialKeycodeOnlyAcceptsWithoutEscalation() {
        // utf16Observed 0, keycodeZeroObserved short of chunkTarget — some
        // evidence, not enough for a full keycode confirmation, but nonzero
        // is still evidence something landed. Anti-double: accept, don't retry.
        let verdict = TextInjector.unicodeLaneVerdict(
            utf16Observed: 0, utf16Target: 30, keycodeZeroObserved: 1, chunkTarget: 3, wentBlind: false
        )
        XCTAssertEqual(verdict, .acceptPartial)
    }

    func testUnicodeLaneVerdict_bothZeroNeedsCanaryProbe() {
        let verdict = TextInjector.unicodeLaneVerdict(
            utf16Observed: 0, utf16Target: 30, keycodeZeroObserved: 0, chunkTarget: 2, wentBlind: false
        )
        XCTAssertEqual(verdict, .needsCanaryProbe)
    }

    func testUnicodeLaneVerdict_degenerateZeroTargetConfirmed() {
        let verdict = TextInjector.unicodeLaneVerdict(
            utf16Observed: 0, utf16Target: 0, keycodeZeroObserved: 0, chunkTarget: 0, wentBlind: false
        )
        XCTAssertEqual(verdict, .confirmed)
    }

    func testUnicodeLaneVerdict_fullUtf16ConfirmedEvenIfWentBlind() {
        // A tap that blacked out mid-window but still banked a full count
        // before/after is real confirmation — wentBlind only degrades trust
        // in partial/keycode-only evidence, not a complete one.
        let verdict = TextInjector.unicodeLaneVerdict(
            utf16Observed: 16, utf16Target: 16, keycodeZeroObserved: 0, chunkTarget: 1, wentBlind: true
        )
        XCTAssertEqual(verdict, .confirmed)
    }

    func testUnicodeLaneVerdict_wentBlindDefersKeycodeEvidenceToCanaryProbe() {
        // Same counts as testUnicodeLaneVerdict_confirmedByKeycodeWhenPayloadReadbackBlind,
        // but the witness admitted blacking out — don't trust the keycode-only
        // read, fall back to the canary probe instead.
        let verdict = TextInjector.unicodeLaneVerdict(
            utf16Observed: 0, utf16Target: 30, keycodeZeroObserved: 2, chunkTarget: 2, wentBlind: true
        )
        XCTAssertEqual(verdict, .needsCanaryProbe)
    }

    func testUnicodeLaneVerdict_wentBlindDefersPartialEvidenceToCanaryProbe() {
        let verdict = TextInjector.unicodeLaneVerdict(
            utf16Observed: 10, utf16Target: 30, keycodeZeroObserved: 0, chunkTarget: 2, wentBlind: true
        )
        XCTAssertEqual(verdict, .needsCanaryProbe)
    }

    // MARK: - Canary probe decision (2026-08-31 blind-observer fix)
    //
    // The F20 canary is a no-op key in effectively every app — it proves the
    // post→WindowServer→tap pipe is live without mutating the document, so
    // "observer blind" can be told apart from "text genuinely did not arrive".

    func testCanaryVerdict_observedFirstAttempt_retypeOnce() {
        let verdict = TextInjector.canaryVerdict(canaryObserved: true, wentBlind: false, isSecondAttempt: false)
        XCTAssertEqual(verdict, .retypeOnce)
    }

    func testCanaryVerdict_observedSecondAttempt_escalateToPaste() {
        let verdict = TextInjector.canaryVerdict(canaryObserved: true, wentBlind: false, isSecondAttempt: true)
        XCTAssertEqual(verdict, .escalateToPaste)
    }

    func testCanaryVerdict_unobservedFirstAttempt_acceptUnverified() {
        let verdict = TextInjector.canaryVerdict(canaryObserved: false, wentBlind: false, isSecondAttempt: false)
        XCTAssertEqual(verdict, .acceptUnverified)
    }

    func testCanaryVerdict_unobservedSecondAttempt_acceptUnverified() {
        let verdict = TextInjector.canaryVerdict(canaryObserved: false, wentBlind: false, isSecondAttempt: true)
        XCTAssertEqual(verdict, .acceptUnverified)
    }

    func testCanaryVerdict_wentBlindForcesAcceptUnverifiedEvenWhenObservedFirstAttempt() {
        let verdict = TextInjector.canaryVerdict(canaryObserved: true, wentBlind: true, isSecondAttempt: false)
        XCTAssertEqual(verdict, .acceptUnverified)
    }

    func testCanaryVerdict_wentBlindForcesAcceptUnverifiedEvenWhenObservedSecondAttempt() {
        let verdict = TextInjector.canaryVerdict(canaryObserved: true, wentBlind: true, isSecondAttempt: true)
        XCTAssertEqual(verdict, .acceptUnverified)
    }

    func testCanaryVerdict_wentBlindForcesAcceptUnverifiedWhenAlsoUnobserved() {
        let verdict = TextInjector.canaryVerdict(canaryObserved: false, wentBlind: true, isSecondAttempt: false)
        XCTAssertEqual(verdict, .acceptUnverified)
    }

    func testCanaryVerdict_lateChunksObservedForcesAcceptUnverified() {
        for isSecondAttempt in [false, true] {
            let verdict = TextInjector.canaryVerdict(
                canaryObserved: true,
                wentBlind: false,
                isSecondAttempt: isSecondAttempt,
                lateChunksObserved: true
            )
            XCTAssertEqual(verdict, .acceptUnverified, "isSecondAttempt=\(isSecondAttempt)")
        }
    }

    func testCanaryVerdict_allEightInputCombinations() {
        let expectations: [(
            canaryObserved: Bool,
            wentBlind: Bool,
            isSecondAttempt: Bool,
            verdict: TextInjector.CanaryVerdict
        )] = [
            (true, false, false, .retypeOnce),
            (true, false, true, .escalateToPaste),
            (true, true, false, .acceptUnverified),
            (true, true, true, .acceptUnverified),
            (false, false, false, .acceptUnverified),
            (false, false, true, .acceptUnverified),
            (false, true, false, .acceptUnverified),
            (false, true, true, .acceptUnverified),
        ]

        for item in expectations {
            let verdict = TextInjector.canaryVerdict(
                canaryObserved: item.canaryObserved,
                wentBlind: item.wentBlind,
                isSecondAttempt: item.isSecondAttempt
            )
            XCTAssertEqual(
                verdict,
                item.verdict,
                "canaryObserved=\(item.canaryObserved) wentBlind=\(item.wentBlind) isSecondAttempt=\(item.isSecondAttempt)"
            )
        }
    }

    // MARK: - Delayed-vs-dropped delivery follow-up (2026-08-31 double-injection fix)

    func testDeliveryFollowUp_observedMeetsTarget_confirmed() {
        XCTAssertEqual(TextInjector.deliveryFollowUp(observed: 5, target: 5), .confirmed)
    }

    func testDeliveryFollowUp_observedExceedsTarget_confirmed() {
        XCTAssertEqual(TextInjector.deliveryFollowUp(observed: 7, target: 5), .confirmed)
    }

    func testDeliveryFollowUp_observedZero_retryEligible() {
        XCTAssertEqual(TextInjector.deliveryFollowUp(observed: 0, target: 5), .retryEligible)
    }

    func testDeliveryFollowUp_observedZeroTargetZero_confirmed() {
        // Degenerate case (nothing was posted, nothing to observe) counts as
        // met rather than eligible for a retry that would post nothing again.
        XCTAssertEqual(TextInjector.deliveryFollowUp(observed: 0, target: 0), .confirmed)
    }

    func testDeliveryFollowUp_observedBetweenZeroAndTarget_acceptPartial() {
        XCTAssertEqual(TextInjector.deliveryFollowUp(observed: 1, target: 5), .acceptPartial)
        XCTAssertEqual(TextInjector.deliveryFollowUp(observed: 4, target: 5), .acceptPartial)
    }

    func testNextConfirmationDeadline_extendsByProgressExtension() {
        let start = Date()
        let currentDeadline = start.addingTimeInterval(0.4)
        let next = TextInjector.nextConfirmationDeadline(
            startedAt: start,
            currentDeadline: currentDeadline,
            progressExtension: 0.4,
            maxWait: 2.5
        )
        XCTAssertEqual(next.timeIntervalSince(start), 0.8, accuracy: 0.0001)
    }

    func testNextConfirmationDeadline_capsAtMaxWaitFromStart() {
        let start = Date()
        let currentDeadline = start.addingTimeInterval(2.3)
        let next = TextInjector.nextConfirmationDeadline(
            startedAt: start,
            currentDeadline: currentDeadline,
            progressExtension: 0.4,
            maxWait: 2.5
        )
        XCTAssertEqual(next.timeIntervalSince(start), 2.5, accuracy: 0.0001)
    }

    func testNextConfirmationDeadline_neverExceedsMaxWaitAcrossRepeatedProgress() {
        let start = Date()
        var deadline = start.addingTimeInterval(0.4)
        for _ in 0..<20 {
            deadline = TextInjector.nextConfirmationDeadline(
                startedAt: start,
                currentDeadline: deadline,
                progressExtension: 0.4,
                maxWait: 2.5
            )
        }
        XCTAssertLessThanOrEqual(deadline.timeIntervalSince(start), 2.5 + 0.0001)
    }

    // MARK: - Saved pasteboard restore decision

    func testResolveSavedPasteboardRestore_pasteSucceeded() {
        let decision = TextInjector.resolveSavedPasteboardRestore(
            pasteSucceeded: true,
            unicodeSucceeded: false,
            allLanesFailed: false
        )
        XCTAssertEqual(decision, .restoreSavedDeferred)
    }

    func testResolveSavedPasteboardRestore_pasteSucceededIgnoresFailureFlags() {
        let decision = TextInjector.resolveSavedPasteboardRestore(
            pasteSucceeded: true,
            unicodeSucceeded: false,
            allLanesFailed: true
        )
        XCTAssertEqual(decision, .restoreSavedDeferred)
    }

    func testResolveSavedPasteboardRestore_unicodeSucceededAfterPasteFailed() {
        let decision = TextInjector.resolveSavedPasteboardRestore(
            pasteSucceeded: false,
            unicodeSucceeded: true,
            allLanesFailed: false
        )
        XCTAssertEqual(decision, .restoreSaved)
    }

    func testResolveSavedPasteboardRestore_allLanesFailed() {
        let decision = TextInjector.resolveSavedPasteboardRestore(
            pasteSucceeded: false,
            unicodeSucceeded: false,
            allLanesFailed: true
        )
        XCTAssertEqual(decision, .doNotRestoreLeaveTranscript)
    }

    func testResolveSavedPasteboardRestore_deferWhileLanesPending() {
        let decision = TextInjector.resolveSavedPasteboardRestore(
            pasteSucceeded: false,
            unicodeSucceeded: false,
            allLanesFailed: false
        )
        XCTAssertEqual(decision, .deferRestore)
    }

    func testResolveSavedPasteboardRestore_allEightInputCombinations() {
        let expectations: [(
            pasteSucceeded: Bool,
            unicodeSucceeded: Bool,
            allLanesFailed: Bool,
            decision: TextInjector.SavedPasteboardRestoreDecision
        )] = [
            (true, false, false, .restoreSavedDeferred),
            (true, false, true, .restoreSavedDeferred),
            (true, true, false, .restoreSavedDeferred),
            (true, true, true, .restoreSavedDeferred),
            (false, true, false, .restoreSaved),
            (false, true, true, .restoreSaved),
            (false, false, true, .doNotRestoreLeaveTranscript),
            (false, false, false, .deferRestore),
        ]

        for item in expectations {
            let decision = TextInjector.resolveSavedPasteboardRestore(
                pasteSucceeded: item.pasteSucceeded,
                unicodeSucceeded: item.unicodeSucceeded,
                allLanesFailed: item.allLanesFailed
            )
            XCTAssertEqual(
                decision,
                item.decision,
                "paste=\(item.pasteSucceeded) unicode=\(item.unicodeSucceeded) failed=\(item.allLanesFailed)"
            )
        }
    }

    /// Paste-lane restore must outlast slow Electron/Cursor consumers — sync
    /// restore after pasteConsumerDelay alone pastes the prior clipboard.
    func testPasteboardRestoreDelay_outlastsConsumerYield() {
        XCTAssertGreaterThan(TextInjector.pasteboardRestoreDelay, 0.25)
        XCTAssertGreaterThanOrEqual(TextInjector.pasteboardRestoreDelay, 2.0)
    }

    func testScheduleDeferredPasteboardRestore_runsAfterDelayWhenTextStillPresent() {
        TextInjector.resetDeferredRestoreGenerationForTesting()
        testPasteboard.clearContents()
        testPasteboard.setString("prior clipboard", forType: .string)
        let saved = TextInjector.pasteboardSnapshot(from: testPasteboard)

        TextInjector.preparePasteboardForPaste("injected transcript", on: testPasteboard)

        var scheduledDelay: TimeInterval?
        var work: (() -> Void)?
        TextInjector.scheduleDeferredPasteboardRestore(
            injectedText: "injected transcript",
            savedPasteboard: saved,
            on: testPasteboard,
            delay: 2.0,
            asyncAfter: { delay, block in
                scheduledDelay = delay
                work = block
            }
        )

        XCTAssertEqual(scheduledDelay, 2.0)
        XCTAssertEqual(testPasteboard.string(forType: .string), "injected transcript",
                       "must not restore synchronously")

        work?()
        XCTAssertEqual(testPasteboard.string(forType: .string), "prior clipboard")
    }

    func testScheduleDeferredPasteboardRestore_skipsWhenOverwritten() {
        TextInjector.resetDeferredRestoreGenerationForTesting()
        testPasteboard.clearContents()
        testPasteboard.setString("prior clipboard", forType: .string)
        let saved = TextInjector.pasteboardSnapshot(from: testPasteboard)

        TextInjector.preparePasteboardForPaste("injected transcript", on: testPasteboard)

        var work: (() -> Void)?
        TextInjector.scheduleDeferredPasteboardRestore(
            injectedText: "injected transcript",
            savedPasteboard: saved,
            on: testPasteboard,
            delay: 2.0,
            asyncAfter: { _, block in work = block }
        )

        testPasteboard.clearContents()
        testPasteboard.setString("user copied something else", forType: .string)
        work?()
        XCTAssertEqual(testPasteboard.string(forType: .string), "user copied something else")
    }

    func testScheduleDeferredPasteboardRestore_supersededSkipsOlderCallback() {
        TextInjector.resetDeferredRestoreGenerationForTesting()
        testPasteboard.clearContents()
        testPasteboard.setString("original", forType: .string)
        let savedOriginal = TextInjector.pasteboardSnapshot(from: testPasteboard)

        TextInjector.preparePasteboardForPaste("first", on: testPasteboard)
        var firstWork: (() -> Void)?
        TextInjector.scheduleDeferredPasteboardRestore(
            injectedText: "first",
            savedPasteboard: savedOriginal,
            on: testPasteboard,
            delay: 2.0,
            asyncAfter: { _, block in firstWork = block }
        )

        let savedAfterFirst = TextInjector.pasteboardSnapshot(from: testPasteboard)
        TextInjector.preparePasteboardForPaste("second", on: testPasteboard)
        var secondWork: (() -> Void)?
        TextInjector.scheduleDeferredPasteboardRestore(
            injectedText: "second",
            savedPasteboard: savedAfterFirst,
            on: testPasteboard,
            delay: 2.0,
            asyncAfter: { _, block in secondWork = block }
        )

        firstWork?()
        XCTAssertEqual(testPasteboard.string(forType: .string), "second",
                       "superseded restore must not clobber newer inject")

        secondWork?()
        XCTAssertEqual(testPasteboard.string(forType: .string), "first")
    }

    func testBackToBackPasteInserts_restoreOriginalClipboard() {
        TextInjector.resetDeferredRestoreGenerationForTesting()
        testPasteboard.clearContents()
        testPasteboard.setString("original", forType: .string)

        var works: [() -> Void] = []
        for transcript in ["first", "second"] {
            let baseline = TextInjector.pasteboardBaselineSnapshot(from: testPasteboard)
            TextInjector.preparePasteboardForPaste(transcript, on: testPasteboard)
            TextInjector.scheduleDeferredPasteboardRestore(
                injectedText: transcript,
                savedPasteboard: baseline,
                on: testPasteboard,
                delay: 2.0,
                asyncAfter: { _, block in works.append(block) }
            )
        }

        works[0]()
        XCTAssertEqual(testPasteboard.string(forType: .string), "second",
                       "superseded restore must not clobber newer inject")
        works[1]()
        XCTAssertEqual(testPasteboard.string(forType: .string), "original")
        testPasteboard.clearContents()
        testPasteboard.setString("later copy", forType: .string)
        let next = TextInjector.pasteboardBaselineSnapshot(from: testPasteboard)
        XCTAssertEqual(next.first?[.string].flatMap { String(data: $0, encoding: .utf8) }, "later copy",
                       "baseline is cleared once the restore ran")
        TextInjector.resetDeferredRestoreGenerationForTesting()
    }

    func testPasteboardBaseline_clearedWhenRestoreSkippedForExternalOverwrite() {
        TextInjector.resetDeferredRestoreGenerationForTesting()
        testPasteboard.clearContents()
        testPasteboard.setString("original", forType: .string)
        let baseline = TextInjector.pasteboardBaselineSnapshot(from: testPasteboard)
        TextInjector.preparePasteboardForPaste("first", on: testPasteboard)

        var work: (() -> Void)?
        TextInjector.scheduleDeferredPasteboardRestore(
            injectedText: "first",
            savedPasteboard: baseline,
            on: testPasteboard,
            delay: 2.0,
            asyncAfter: { _, block in work = block }
        )
        testPasteboard.clearContents()
        testPasteboard.setString("user copy", forType: .string)
        work?()

        let next = TextInjector.pasteboardBaselineSnapshot(from: testPasteboard)
        XCTAssertEqual(next.first?[.string].flatMap { String(data: $0, encoding: .utf8) }, "user copy")
    }

    func testBackToBackPasteInserts_preserveCopyMadeDuringPendingRestore() {
        TextInjector.resetDeferredRestoreGenerationForTesting()
        testPasteboard.clearContents()
        testPasteboard.setString("original", forType: .string)
        var callbacks: [() -> Void] = []
        func pasteInsert(_ text: String) {
            let baseline = TextInjector.pasteboardBaselineSnapshot(from: testPasteboard)
            TextInjector.preparePasteboardForPaste(text, on: testPasteboard)
            TextInjector.scheduleDeferredPasteboardRestore(
                injectedText: text,
                savedPasteboard: baseline,
                on: testPasteboard,
                asyncAfter: { _, callback in callbacks.append(callback) }
            )
        }
        pasteInsert("first")
        testPasteboard.clearContents()
        let userCopy = NSPasteboardItem()
        userCopy.setString("latest copy", forType: .string)
        userCopy.setData(Data([1, 2, 3]), forType: .tiff)
        testPasteboard.writeObjects([userCopy])
        let expected = TextInjector.pasteboardSnapshot(from: testPasteboard)
        pasteInsert("second")
        callbacks[0]()
        XCTAssertEqual(testPasteboard.string(forType: .string), "second")
        callbacks[1]()
        XCTAssertEqual(TextInjector.pasteboardSnapshot(from: testPasteboard), expected)
    }

    func testPasteboardBaseline_newCopyOfSameTranscriptIsPreserved() {
        TextInjector.resetDeferredRestoreGenerationForTesting()
        testPasteboard.clearContents()
        testPasteboard.setString("original", forType: .string)
        let baseline = TextInjector.pasteboardBaselineSnapshot(from: testPasteboard)
        TextInjector.preparePasteboardForPaste("first", on: testPasteboard)
        var callback: (() -> Void)?
        TextInjector.scheduleDeferredPasteboardRestore(
            injectedText: "first", savedPasteboard: baseline, on: testPasteboard,
            asyncAfter: { _, work in callback = work }
        )
        testPasteboard.clearContents()
        testPasteboard.setString("first", forType: .string)
        let latest = TextInjector.pasteboardSnapshot(from: testPasteboard)
        XCTAssertEqual(TextInjector.pasteboardBaselineSnapshot(from: testPasteboard), latest)
        callback?()
        XCTAssertEqual(TextInjector.pasteboardSnapshot(from: testPasteboard), latest)
    }

    func testScheduleDeferredPasteboardRestore_copyBeforeSchedulingIsNotClobbered() {
        TextInjector.resetDeferredRestoreGenerationForTesting()
        testPasteboard.clearContents()
        testPasteboard.setString("original", forType: .string)
        let baseline = TextInjector.pasteboardSnapshot(from: testPasteboard)
        TextInjector.preparePasteboardForPaste("first", on: testPasteboard)
        let countAfterPrepare = testPasteboard.changeCount
        testPasteboard.clearContents()
        testPasteboard.setString("first", forType: .string)
        var callback: (() -> Void)?
        TextInjector.scheduleDeferredPasteboardRestore(
            injectedText: "first", savedPasteboard: baseline, on: testPasteboard,
            expectedChangeCount: countAfterPrepare,
            asyncAfter: { _, work in callback = work }
        )
        XCTAssertEqual(TextInjector.pasteboardBaselineSnapshot(from: testPasteboard),
                       TextInjector.pasteboardSnapshot(from: testPasteboard))
        callback?()
        XCTAssertEqual(testPasteboard.string(forType: .string), "first")
    }

    // MARK: - Pasteboard helpers (named test pasteboard only)

    func testPasteboardSnapshot_emptyWhenPasteboardEmpty() {
        testPasteboard.clearContents()
        XCTAssertTrue(TextInjector.pasteboardSnapshot(from: testPasteboard).isEmpty)
    }

    func testPasteboardSnapshot_capturesExistingString() {
        testPasteboard.clearContents()
        testPasteboard.setString("prior clipboard", forType: .string)
        let snapshot = TextInjector.pasteboardSnapshot(from: testPasteboard)
        XCTAssertEqual(snapshot.count, 1)
        XCTAssertEqual(
            snapshot.first?[.string].flatMap { String(data: $0, encoding: .utf8) },
            "prior clipboard"
        )
    }

    func testPreparePasteboardForPaste_setsStringAndConcealedMarker() {
        testPasteboard.clearContents()
        TextInjector.preparePasteboardForPaste("hello transcript", on: testPasteboard)
        XCTAssertEqual(testPasteboard.string(forType: .string), "hello transcript")
        XCTAssertNotNil(testPasteboard.data(forType: TextInjector.concealedPasteboardType))
    }

    // MARK: - Universal Clipboard locality

    private func recordTransientWrites() -> () -> [(NSPasteboard.Name, NSPasteboard.ContentsOptions)] {
        var recorded: [(NSPasteboard.Name, NSPasteboard.ContentsOptions)] = []
        TextInjector.transientWriteOptionsObserverForTesting = { recorded.append(($0, $1)) }
        addTeardownBlock { TextInjector.transientWriteOptionsObserverForTesting = nil }
        return { recorded }
    }

    func testTransientWrites_requestCurrentHostOnly() {
        let recorded = recordTransientWrites()
        testPasteboard.clearContents()
        testPasteboard.setString("phone copy", forType: .string)
        let saved = TextInjector.pasteboardSnapshot(from: testPasteboard)

        TextInjector.preparePasteboardForPaste("injected", on: testPasteboard)
        XCTAssertTrue(TextInjector.restorePasteboardSnapshot(saved, on: testPasteboard))

        XCTAssertEqual(recorded().count, 2, "paste preparation and restore are both transient writes")
        for (name, options) in recorded() {
            XCTAssertEqual(name, Self.testPasteboardName)
            XCTAssertEqual(options, .currentHostOnly)
        }
        XCTAssertEqual(testPasteboard.string(forType: .string), "phone copy")
    }

    func testFailedInsert_preparesLocalOnlyThenLeavesOrdinaryCopy() {
        let recorded = recordTransientWrites()
        let harness = InjectionHarness(pasteboard: testPasteboard)
        harness.unicodeResult = 0
        XCTAssertEqual(harness.injector().insert("text"), .failed)

        XCTAssertFalse(recorded().isEmpty, "paste lane must have prepared the pasteboard")
        XCTAssertTrue(recorded().allSatisfy { $0.1 == .currentHostOnly })
        XCTAssertEqual(testPasteboard.string(forType: .string), "text")
        XCTAssertNil(testPasteboard.data(forType: TextInjector.concealedPasteboardType),
                     "left-on-clipboard is an ordinary copy, not the concealed paste-lane write")
    }

    func testRestorePasteboardSnapshot_skipsWhenChangeCountMoved() {
        let recorded = recordTransientWrites()
        testPasteboard.clearContents()
        testPasteboard.setString("prior clipboard", forType: .string)
        let saved = TextInjector.pasteboardSnapshot(from: testPasteboard)
        TextInjector.preparePasteboardForPaste("injected", on: testPasteboard)
        let ourWrite = testPasteboard.changeCount

        testPasteboard.clearContents()
        testPasteboard.setString("injected", forType: .string) // Universal Clipboard arrival, same text

        XCTAssertFalse(TextInjector.restorePasteboardSnapshot(saved, on: testPasteboard, ifChangeCountIs: ourWrite))
        XCTAssertEqual(testPasteboard.string(forType: .string), "injected")
        XCTAssertEqual(recorded().count, 1, "a skipped restore must not clear the pasteboard")
    }

    func testScheduleDeferredPasteboardRestore_skipsSameTextArrivalAfterOurWrite() {
        TextInjector.resetDeferredRestoreGenerationForTesting()
        testPasteboard.clearContents()
        testPasteboard.setString("prior clipboard", forType: .string)
        let saved = TextInjector.pasteboardSnapshot(from: testPasteboard)
        TextInjector.preparePasteboardForPaste("injected transcript", on: testPasteboard)

        var work: (() -> Void)?
        TextInjector.scheduleDeferredPasteboardRestore(
            injectedText: "injected transcript",
            savedPasteboard: saved,
            on: testPasteboard,
            delay: 2.0,
            expectedChangeCount: testPasteboard.changeCount,
            asyncAfter: { _, block in work = block }
        )
        testPasteboard.clearContents()
        testPasteboard.setString("injected transcript", forType: .string)
        let arrival = testPasteboard.changeCount

        work?()
        XCTAssertEqual(testPasteboard.changeCount, arrival, "restore must not touch a newer copy")
        XCTAssertEqual(testPasteboard.string(forType: .string), "injected transcript")
    }

    func testRestorePasteboardSnapshot_restoresPriorString() {
        testPasteboard.clearContents()
        testPasteboard.setString("saved snapshot", forType: .string)
        let saved = TextInjector.pasteboardSnapshot(from: testPasteboard)

        TextInjector.preparePasteboardForPaste("injected", on: testPasteboard)
        XCTAssertEqual(testPasteboard.string(forType: .string), "injected")

        TextInjector.restorePasteboardSnapshot(saved, on: testPasteboard)
        XCTAssertEqual(testPasteboard.string(forType: .string), "saved snapshot")
    }

    func testRestorePasteboardSnapshot_clearsWhenPriorWasEmpty() {
        testPasteboard.clearContents()
        let saved = TextInjector.pasteboardSnapshot(from: testPasteboard)
        XCTAssertTrue(saved.isEmpty)

        TextInjector.preparePasteboardForPaste("injected", on: testPasteboard)
        TextInjector.restorePasteboardSnapshot(saved, on: testPasteboard)
        XCTAssertNil(testPasteboard.string(forType: .string))
    }

    /// The regression this snapshot type exists for: a plain-text-only capture
    /// silently destroyed any non-string payload on the user's clipboard.
    func testPasteboardSnapshot_preservesNonStringRepresentations() {
        let tiffType = NSPasteboard.PasteboardType.tiff
        let imageBytes = Data([0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08])

        testPasteboard.clearContents()
        let original = NSPasteboardItem()
        original.setData(imageBytes, forType: tiffType)
        original.setString("alt text", forType: .string)
        testPasteboard.writeObjects([original])

        let saved = TextInjector.pasteboardSnapshot(from: testPasteboard)

        TextInjector.preparePasteboardForPaste("injected", on: testPasteboard)
        XCTAssertNil(testPasteboard.data(forType: tiffType), "precondition: injection clears the image")

        TextInjector.restorePasteboardSnapshot(saved, on: testPasteboard)
        XCTAssertEqual(testPasteboard.data(forType: tiffType), imageBytes)
        XCTAssertEqual(testPasteboard.string(forType: .string), "alt text")
    }

    func testPasteboardSnapshot_preservesMultipleItems() {
        testPasteboard.clearContents()
        let first = NSPasteboardItem()
        first.setString("one", forType: .string)
        let second = NSPasteboardItem()
        second.setString("two", forType: .string)
        testPasteboard.writeObjects([first, second])

        let saved = TextInjector.pasteboardSnapshot(from: testPasteboard)
        XCTAssertEqual(saved.count, 2)

        TextInjector.preparePasteboardForPaste("injected", on: testPasteboard)
        TextInjector.restorePasteboardSnapshot(saved, on: testPasteboard)
        XCTAssertEqual(testPasteboard.pasteboardItems?.count, 2)
    }

    // MARK: - Confirmed-delivery gate for the pasteboard decision (F-01)

    /// `.unverifiedFallback` (pid fallback) was removed 2026-08-31 — it posted
    /// a second, unverifiable copy of the transcript with no way to confirm
    /// delivery. With it gone, `isConfirmedDelivery` and `resolveOutcome`'s
    /// `shouldReturnTrue` now agree on every path: `.confirmed` /
    /// `.confirmedOnRetry` are both true, `.clipboard` is false for both.
    func testIsConfirmedDelivery_trueOnlyForObservedDelivery() {
        XCTAssertTrue(TextInjector.InsertDeliveryPath.confirmed.isConfirmedDelivery)
        XCTAssertTrue(TextInjector.InsertDeliveryPath.confirmedOnRetry.isConfirmedDelivery)
        XCTAssertFalse(TextInjector.InsertDeliveryPath.clipboard.isConfirmedDelivery)
    }

    func testResolveOutcome_isConfirmedDeliveryAlwaysMatchesShouldReturnTrue() {
        for confirmed in [true, false] {
            for retryConfirmed in [true, false] {
                let outcome = TextInjector.resolveOutcome(confirmed: confirmed, retryConfirmed: retryConfirmed)
                XCTAssertEqual(
                    outcome.path.isConfirmedDelivery,
                    outcome.shouldReturnTrue,
                    "confirmed=\(confirmed) retry=\(retryConfirmed)"
                )
            }
        }
    }

    // MARK: - Pasteboard race helpers (Universal Clipboard gate)

    func testPasteboardHoldsExpectedString_match() {
        testPasteboard.clearContents()
        testPasteboard.setString("transcript", forType: .string)
        XCTAssertTrue(
            TextInjector.pasteboardHoldsExpectedString("transcript", on: testPasteboard)
        )
    }

    func testPasteboardHoldsExpectedString_mismatch() {
        testPasteboard.clearContents()
        testPasteboard.setString("stale phone copy", forType: .string)
        XCTAssertFalse(
            TextInjector.pasteboardHoldsExpectedString("fresh dictation", on: testPasteboard)
        )
    }

    func testPreparePasteboardForPasteStable_succeeds() {
        testPasteboard.clearContents()
        XCTAssertTrue(
            TextInjector.preparePasteboardForPasteStable("stable transcript", on: testPasteboard)
        )
        XCTAssertEqual(testPasteboard.string(forType: .string), "stable transcript")
        XCTAssertNotNil(testPasteboard.data(forType: TextInjector.concealedPasteboardType))
    }

    func testShouldRestoreSavedPasteboard_trueWhenInjectedTextPresent() {
        testPasteboard.clearContents()
        TextInjector.preparePasteboardForPaste("injected", on: testPasteboard)
        XCTAssertTrue(
            TextInjector.shouldRestoreSavedPasteboard(injectedText: "injected", on: testPasteboard)
        )
    }

    func testShouldRestoreSavedPasteboard_falseWhenOverwritten() {
        testPasteboard.clearContents()
        TextInjector.preparePasteboardForPaste("injected", on: testPasteboard)
        testPasteboard.clearContents()
        testPasteboard.setString("continuity overwrite", forType: .string)
        XCTAssertFalse(
            TextInjector.shouldRestoreSavedPasteboard(injectedText: "injected", on: testPasteboard)
        )
    }

    // MARK: - Dedupe helper (Tier A)

    func testShouldSuppressDuplicateInsert_sameTextInsideWindow() {
        let now = Date()
        let prior = now.addingTimeInterval(-0.5)
        XCTAssertTrue(
            TextInjector.shouldSuppressDuplicateInsert(
                candidate: "hello",
                lastDeliveredText: "hello",
                lastDeliveredAt: prior,
                now: now,
                window: 1.0
            )
        )
    }

    func testShouldSuppressDuplicateInsert_expiredWindow() {
        let now = Date()
        let prior = now.addingTimeInterval(-1.5)
        XCTAssertFalse(
            TextInjector.shouldSuppressDuplicateInsert(
                candidate: "hello",
                lastDeliveredText: "hello",
                lastDeliveredAt: prior,
                now: now,
                window: 1.0
            )
        )
    }

    func testShouldSuppressDuplicateInsert_differentText() {
        let now = Date()
        let prior = now.addingTimeInterval(-0.5)
        XCTAssertFalse(
            TextInjector.shouldSuppressDuplicateInsert(
                candidate: "hello",
                lastDeliveredText: "world",
                lastDeliveredAt: prior,
                now: now,
                window: 1.0
            )
        )
    }

    func testShouldSuppressDuplicateInsert_noPriorDelivery() {
        let now = Date()
        XCTAssertFalse(
            TextInjector.shouldSuppressDuplicateInsert(
                candidate: "hello",
                lastDeliveredText: nil,
                lastDeliveredAt: nil,
                now: now,
                window: 1.0
            )
        )
    }

    // Failed prior delivery leaves lastDelivered* nil at the call site; the helper
    // treats nil,nil the same as no prior successful delivery (case 4).

    // MARK: - Dedupe insert (Tier B)

    func testInsert_failedDeliveryThenRetryWithinWindow_notSuppressed() {
        var callCount = 0
        TextInjector.deliveryLaneForTesting = { _ in
            callCount += 1
            return callCount > 1
        }

        let injector = TextInjector()
        let text = "retry after failure"

        XCTAssertEqual(injector.insert(text), .failed)
        XCTAssertEqual(injector.insert(text), .inserted(deliveredText: text))
        XCTAssertEqual(callCount, 2)
    }

    func testInsert_concurrentSameText_singleDelivery() {
        let countLock = NSLock()
        var deliveryCount = 0
        TextInjector.deliveryLaneForTesting = { _ in
            countLock.lock()
            deliveryCount += 1
            countLock.unlock()
            return true
        }

        let injector = TextInjector()
        let text = "concurrent dedupe test"
        let iterations = 8

        DispatchQueue.concurrentPerform(iterations: iterations) { _ in
            _ = injector.insert(text)
        }

        XCTAssertEqual(deliveryCount, 1)
    }

    // MARK: - Synthetic modifier flags

    func testSyntheticTypingFlags_stripsInheritedCommand() {
        // The stuck-Cmd case: keycode-0 chunk + Cmd = Select All.
        let inherited: CGEventFlags = [.maskCommand, .maskNonCoalesced]
        let flags = TextInjector.syntheticTypingFlags(inherited: inherited)
        XCTAssertFalse(flags.contains(.maskCommand))
        XCTAssertTrue(flags.contains(.maskNonCoalesced))
    }

    func testSyntheticTypingFlags_stripsEveryUserModifier() {
        let inherited: CGEventFlags = [
            .maskAlphaShift, .maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn,
        ]
        XCTAssertTrue(TextInjector.syntheticTypingFlags(inherited: inherited).isEmpty)
    }

    func testShouldReleaseCommandAfterPasteChord_onlyWhenCmdNotPhysicallyHeld() {
        XCTAssertTrue(TextInjector.shouldReleaseCommandAfterPasteChord(hidFlags: []))
        XCTAssertTrue(TextInjector.shouldReleaseCommandAfterPasteChord(hidFlags: .maskSecondaryFn))
        XCTAssertFalse(TextInjector.shouldReleaseCommandAfterPasteChord(hidFlags: .maskCommand))
    }

    func testCommandReleaseFlags_keepsHeldFnAndOption() {
        let inherited: CGEventFlags = [.maskCommand, .maskSecondaryFn, .maskAlternate]
        let flags = TextInjector.commandReleaseFlags(inherited: inherited)
        XCTAssertFalse(flags.contains(.maskCommand))
        XCTAssertTrue(flags.contains(.maskSecondaryFn))
        XCTAssertTrue(flags.contains(.maskAlternate))
    }

  func testSnapshotIsEmptyWhenAnyItemIsConcealedOrTransient() {
    let pb = testPasteboard
    pb.clearContents()
    let secret = NSPasteboardItem()
    secret.setString("hunter2", forType: .string)
    secret.setData(Data(), forType: TextInjector.concealedPasteboardType)
    let plain = NSPasteboardItem()
    plain.setString("ordinary", forType: .string)
    pb.writeObjects([secret, plain])
    XCTAssertTrue(TextInjector.pasteboardSnapshot(from: pb).isEmpty)

    pb.clearContents()
    let transient = NSPasteboardItem()
    transient.setString("123456", forType: .string)
    transient.setData(Data(), forType: TextInjector.transientPasteboardType)
    pb.writeObjects([transient])
    XCTAssertTrue(TextInjector.pasteboardSnapshot(from: pb).isEmpty)
  }

  func testSnapshotKeepsMurmursOwnConcealedPasteWrite() {
    TextInjector.preparePasteboardForPaste("ours", on: testPasteboard)
    XCTAssertEqual(TextInjector.pasteboardSnapshot(from: testPasteboard).count, 1)
    XCTAssertFalse(TextInjector.isSensitivePasteboardItem(types: [.string]))
    XCTAssertTrue(TextInjector.isSensitivePasteboardItem(types: [.string, TextInjector.concealedPasteboardType]))
  }
}
