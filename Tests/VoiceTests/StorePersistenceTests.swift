import XCTest
@testable import Voice

/// Debounced store persistence — always use temp fileURLs (never production App Support).
final class StorePersistenceTests: XCTestCase {

    private var tempURLs: [URL] = []

    override func tearDown() {
        for url in tempURLs {
            try? FileManager.default.removeItem(at: url)
        }
        tempURLs.removeAll()
        super.tearDown()
    }

    private func tempFile(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("murmur-test-\(name)-\(UUID().uuidString).json")
        tempURLs.append(url)
        return url
    }

    // MARK: - R-24 save failures

    private func saveFailureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("murmur-r24-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempURLs.append(directory)
        return directory
    }

    private func makeReadOnly(_ directory: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        addTeardownBlock {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
    }

    @MainActor
    func testR24SnippetsFailedEditWarnsAndRetainsChangesForRetry() throws {
        let directory = try saveFailureDirectory()
        let url = directory.appendingPathComponent("snippets.json")
        let store = SnippetsStore(fileURL: url)
        store.add(trigger: "signature", expansion: "Original")
        store.flush()
        let original = try Data(contentsOf: url)
        var snippet = try XCTUnwrap(store.snippets.first)
        snippet.expansion = "Keep this edit"
        store.update(snippet)
        try makeReadOnly(directory)
        store.flush()
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(store.snippets.first?.expansion, "Keep this edit")
        XCTAssertEqual(store.expand("signature"), "Keep this edit")
        XCTAssertEqual(store.saveFailure.message,
                       "Snippets could not be saved. Copy any changes you want to keep before quitting.")
        store.dismissSaveFailure()
        XCTAssertNil(store.saveFailure.message)
        store.flush()
        XCTAssertNil(store.saveFailure.message, "Warnings stay dismissed for the session")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        store.flush()
        XCTAssertNil(store.saveFailure.message)
        XCTAssertEqual(SnippetsStore(fileURL: url).snippets, store.snippets)
    }

    @MainActor
    func testR24TransformsFailedEditWarnsAndRetainsChangesForRetry() throws {
        let directory = try saveFailureDirectory()
        let url = directory.appendingPathComponent("transforms.json")
        try Data("[]".utf8).write(to: url)
        let store = TransformsStore(fileURL: url)
        store.add(name: "Polish", prompt: "Original")
        store.flush()
        let original = try Data(contentsOf: url)
        var transform = try XCTUnwrap(store.transforms.first)
        transform.prompt = "Keep this edit"
        store.update(transform)
        try makeReadOnly(directory)
        store.flush()
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(store.transforms.first?.prompt, "Keep this edit")
        XCTAssertEqual(store.saveFailure.message,
                       "Transforms could not be saved. Copy any changes you want to keep before quitting.")
        store.dismissSaveFailure()
        XCTAssertNil(store.saveFailure.message)
        store.flush()
        XCTAssertNil(store.saveFailure.message, "Warnings stay dismissed for the session")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        store.flush()
        XCTAssertNil(store.saveFailure.message)
        XCTAssertEqual(TransformsStore(fileURL: url).transforms, store.transforms)
    }

    @MainActor
    func testR24CorrectionsFailedRemovalWarnsAndRetainsChangesForRetry() throws {
        let directory = try saveFailureDirectory()
        let url = directory.appendingPathComponent("corrections-log.json")
        let store = CorrectionsLog(fileURL: url)
        let record = CorrectionRecord(heard: "murmer", replaced: "Murmur", source: .dictionary)
        store.append([record])
        store.flush()
        let original = try Data(contentsOf: url)
        store.remove(id: record.id)
        try makeReadOnly(directory)
        store.flush()
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertEqual(store.saveFailure.message,
                       "Corrections could not be saved. Copy any changes you want to keep before quitting.")
        store.dismissSaveFailure()
        XCTAssertNil(store.saveFailure.message)
        store.flush()
        XCTAssertNil(store.saveFailure.message, "Warnings stay dismissed for the session")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        store.flush()
        XCTAssertNil(store.saveFailure.message)
        XCTAssertTrue(CorrectionsLog(fileURL: url).records.isEmpty)
    }

    @MainActor
    func testR24TransformsFailedFirstRunSeedWarns() throws {
        let directory = try saveFailureDirectory()
        try makeReadOnly(directory)
        let url = directory.appendingPathComponent("transforms.json")
        let store = TransformsStore(fileURL: url)
        XCTAssertEqual(store.transforms.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNotNil(store.saveFailure.message)
    }

    @MainActor
    func testR24UnreadableStoresWarnAndKeepSavesBlocked() throws {
        let directory = try saveFailureDirectory()
        let snippets = SnippetsStore(fileURL: directory)
        let transforms = TransformsStore(fileURL: directory)
        let corrections = CorrectionsLog(fileURL: directory)
        snippets.add(trigger: "signature", expansion: "Keep")
        transforms.add(name: "Keep", prompt: "Keep")
        corrections.append([CorrectionRecord(heard: "a", replaced: "b", source: .dictionary)])
        snippets.flush()
        transforms.flush()
        corrections.flush()
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertNotNil(snippets.saveFailure.message)
        XCTAssertNotNil(transforms.saveFailure.message)
        XCTAssertNotNil(corrections.saveFailure.message)
    }

    @MainActor
    func testR24FailedQuarantineWarnsAndPreservesOriginalFiles() throws {
        let directory = try saveFailureDirectory()
        let urls = ["snippets.json", "transforms.json", "corrections-log.json"].map {
            directory.appendingPathComponent($0)
        }
        let original = Data("recoverable corrupt data".utf8)
        for url in urls { try original.write(to: url) }
        try makeReadOnly(directory)
        let snippets = SnippetsStore(fileURL: urls[0])
        let transforms = TransformsStore(fileURL: urls[1])
        let corrections = CorrectionsLog(fileURL: urls[2])
        XCTAssertTrue(transforms.transforms.isEmpty, "Failed quarantine must not seed defaults")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        snippets.add(trigger: "signature", expansion: "Keep")
        transforms.add(name: "Keep", prompt: "Keep")
        corrections.append([CorrectionRecord(heard: "a", replaced: "b", source: .dictionary)])
        snippets.flush()
        transforms.flush()
        corrections.flush()
        for url in urls { XCTAssertEqual(try Data(contentsOf: url), original) }
        XCTAssertNotNil(snippets.saveFailure.message)
        XCTAssertNotNil(transforms.saveFailure.message)
        XCTAssertNotNil(corrections.saveFailure.message)
    }

    // MARK: - HistoryStore

    @MainActor
    func testAppendCanMarkNewRowSavedWithoutInsertion() {
        let store = HistoryStore(fileURL: tempFile("abandoned-row"))
        store.append(text: "late result", engine: "test", injected: false, savedWithoutInsertion: true)
        XCTAssertEqual(store.entries.first?.savedWithoutInsertion, true)
        store.append(text: "normal", engine: "test", injected: false)
        XCTAssertEqual(store.entries.first?.savedWithoutInsertion, false)
    }

    func testFailedRetryPreservesSuccessfulTranscriptAndProvenance() {
        let store = HistoryStore(fileURL: tempFile("failed-retry"))
        store.append(text: "Keep the original words.", engine: "original", injected: true)
        let original = store.entries[0]
        store.append(text: "", engine: "retry", injected: false, failed: true, replaceEntryID: original.id)
        XCTAssertEqual(store.entries[0], original)
    }

    @MainActor
    func testSuccessfulRetryPersistsHistoryOnlyStatus() {
        let url = tempFile("successful-retry")
        let store = HistoryStore(fileURL: url)
        store.append(text: "Earlier words.", engine: "original", injected: true)
        let id = store.entries[0].id
        store.append(text: "Recovered final words.", engine: "retry", injected: false, replaceEntryID: id)
        let entry = HistoryStore(fileURL: url).entries[0]
        XCTAssertEqual(entry.id, id)
        XCTAssertEqual(entry.text, "Recovered final words.")
        XCTAssertFalse(entry.failed)
        XCTAssertFalse(entry.injected)
        XCTAssertTrue(entry.savedWithoutInsertion)
    }

    func testFailedRetryStatusBelongsOnlyToItsRowUntilRetried() {
        let first = UUID(), second = UUID()
        var state = HistoryRetryState()
        XCTAssertTrue(state.begin(first))
        XCTAssertTrue(state.begin(second))
        state.finish(first, succeeded: false)
        XCTAssertTrue(state.failed(first))
        XCTAssertFalse(state.contains(first))
        XCTAssertTrue(state.contains(second))
        XCTAssertFalse(state.failed(second))
        XCTAssertTrue(state.begin(first))
        XCTAssertFalse(state.failed(first))
        state.finish(first, succeeded: true)
        XCTAssertFalse(state.failed(first))
    }

    private actor RetryGate {
        private var release: CheckedContinuation<Void, Never>?

        func wait(started: XCTestExpectation) async {
            await withCheckedContinuation { continuation in
                release = continuation
                started.fulfill()
            }
        }

        func finish() {
            release?.resume()
            release = nil
        }
    }

    private struct SlowHistoryRetry: ASREngine {
        let id = "slow-retry"
        let displayName = "Slow retry fixture"
        let gate: RetryGate
        let started: XCTestExpectation

        func transcribe(audioURL: URL) async throws -> String {
            await gate.wait(started: started)
            return "Words from the retry."
        }
    }

    @MainActor
    func testSlowHistoryRetryDoesNotOverwriteLaterEdits() async throws {
        for editBackToOriginal in [false, true] {
            let directory = try saveFailureDirectory()
            let file = directory.appendingPathComponent("history.json")
            let audio = directory.appendingPathComponent("fixture.caf")
            try Data([0]).write(to: audio)
            let store = HistoryStore(fileURL: file)
            store.append(text: "Original words.", engine: "original", injected: true, audioPath: audio.path)
            let id = try XCTUnwrap(store.entries.first?.id)

            let selector = ASREngineSelector()
            selector.cleanupEnabled = false
            let gate = RetryGate()
            let started = expectation(description: "retry started")
            let finished = expectation(description: "retry ended")
            selector.pipeline.localEngineProvider = { SlowHistoryRetry(gate: gate, started: started) }
            selector.onTranscriptionLogged = { text, engine, injected, path, failed, replace in
                store.append(text: text, engine: engine, injected: injected, audioPath: path,
                             failed: failed, replaceEntryID: replace)
            }
            store.retryTranscription(id: id, asrSelector: selector) { applied in
                XCTAssertFalse(applied, "The retry was superseded by an edit")
                finished.fulfill()
            }
            await fulfillment(of: [started], timeout: 2)
            XCTAssertTrue(store.retries.contains(id), "Any History view sees the same active retry")
            store.retryTranscription(id: id, asrSelector: selector) { XCTAssertFalse($0) }
            store.updateText(id: id, newText: "The edit wins.")
            if editBackToOriginal { store.updateText(id: id, newText: "Original words.") }
            await gate.finish()
            await fulfillment(of: [finished], timeout: 2)
            XCTAssertFalse(store.retries.contains(id))
            XCTAssertFalse(store.retries.failed(id), "Choosing to keep the edit is not an engine failure")
            store.flush()

            let row = try XCTUnwrap(HistoryStore(fileURL: file).entries.first)
            XCTAssertEqual(row.text, editBackToOriginal ? "Original words." : "The edit wins.")
            XCTAssertEqual(row.engine, "original")
            XCTAssertTrue(row.injected)
        }
    }

    @MainActor
    func testHistoryCapKeepsEvictedAudioUntilTheNewIndexIsSaved() throws {
        let indexDirectory = try saveFailureDirectory()
        let recordings = try saveFailureDirectory()
        let previousDirectory = RecordingRetention.recordingsDirectoryOverride
        RecordingRetention.recordingsDirectoryOverride = recordings
        defer { RecordingRetention.recordingsDirectoryOverride = previousDirectory }

        let file = indexDirectory.appendingPathComponent("history.json")
        let audio = recordings.appendingPathComponent("old-take.caf")
        try Data([1, 2, 3]).write(to: audio)
        let oldest = HistoryEntry(text: "Oldest take.", engine: "fixture", injected: true, audioPath: audio.path)
        let original = (0..<999).map { _ in
            HistoryEntry(text: "Newer take.", engine: "fixture", injected: true)
        } + [oldest]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let originalData = try encoder.encode(original)
        try originalData.write(to: file)
        let store = HistoryStore(fileURL: file)
        try makeReadOnly(indexDirectory)
        store.append(text: "Take 1,001.", engine: "fixture", injected: true)
        XCTAssertNotNil(store.saveFailure.message)
        XCTAssertEqual(try Data(contentsOf: file), originalData)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path), "The on-disk History still references the audio")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: indexDirectory.path)
        store.flush()
        let reloaded = HistoryStore(fileURL: file)
        XCTAssertEqual(reloaded.entries.count, 1000)
        XCTAssertFalse(reloaded.entries.contains { $0.id == oldest.id })
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
    }

    @MainActor
    func testFailedHistoryEvictionKeepsPendingAudioProtectedFromPruning() throws {
        let indexDirectory = try saveFailureDirectory()
        let recordings = try saveFailureDirectory()
        let previousDirectory = RecordingRetention.recordingsDirectoryOverride
        RecordingRetention.recordingsDirectoryOverride = recordings
        defer { RecordingRetention.recordingsDirectoryOverride = previousDirectory }

        let file = indexDirectory.appendingPathComponent("history.json")
        let oldestAudio = recordings.appendingPathComponent("old.caf")
        let currentAudio = recordings.appendingPathComponent("current.caf")
        let unlinkedAudio = recordings.appendingPathComponent("unlinked.caf")
        try Data([1, 2, 3]).write(to: oldestAudio)
        try Data([4, 5, 6]).write(to: currentAudio)
        try Data([7, 8, 9]).write(to: unlinkedAudio)
        let oldest = HistoryEntry(text: "Retry later.", engine: "fixture", injected: false,
                                  audioPath: oldestAudio.path, failed: true)
        let original = (0..<999).map { _ in
            HistoryEntry(text: "Newer failed take.", engine: "fixture", injected: false,
                         audioPath: currentAudio.path, failed: true)
        } + [oldest]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let savedIndex = try encoder.encode(original)
        try savedIndex.write(to: file)
        let store = HistoryStore(fileURL: file)
        try makeReadOnly(indexDirectory)
        store.append(text: "Take 1,001.", engine: "fixture", injected: false,
                     audioPath: currentAudio.path, failed: true)
        XCTAssertFalse(store.entries.contains { $0.id == oldest.id })
        XCTAssertEqual(try Data(contentsOf: file), savedIndex)

        let protect = store.protectedAudioPathsSnapshot()
        XCTAssertTrue(protect.contains(RecordingRetention.normalizedPath(oldestAudio.path)))
        RecordingRetention.pruneNow(keepPaths: protect, maxCount: 0, maxBytes: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unlinkedAudio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldestAudio.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: indexDirectory.path)
        store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldestAudio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: currentAudio.path))
    }

    @MainActor
    func testDeletingSurvivingLegacyRowCanKeepItsSharedRecordingAfterFailedEviction() throws {
        for sharedBeforeEviction in [true, false] {
            let indexDirectory = try saveFailureDirectory()
            let recordings = try saveFailureDirectory()
            let previousDirectory = RecordingRetention.recordingsDirectoryOverride
            RecordingRetention.recordingsDirectoryOverride = recordings
            defer { RecordingRetention.recordingsDirectoryOverride = previousDirectory }

            let file = indexDirectory.appendingPathComponent("history.json")
            let audio = recordings.appendingPathComponent("shared.caf")
            try Data([1, 2, 3]).write(to: audio)
            let oldest = HistoryEntry(text: "Old legacy row.", engine: "fixture", injected: true, audioPath: audio.path)
            let survivor = HistoryEntry(text: "Keep my audio.", engine: "fixture", injected: true, audioPath: audio.path)
            let filler = (0..<(sharedBeforeEviction ? 998 : 999)).map { _ in
                HistoryEntry(text: "Unrelated take.", engine: "fixture", injected: true)
            }
            let original = (sharedBeforeEviction ? [survivor] : []) + filler + [oldest]
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let savedIndex = try encoder.encode(original)
            try savedIndex.write(to: file)

            let store = HistoryStore(fileURL: file)
            try makeReadOnly(indexDirectory)
            store.append(text: "Take 1,001.", engine: "fixture", injected: true)
            XCTAssertFalse(store.entries.contains { $0.id == oldest.id })
            XCTAssertEqual(try Data(contentsOf: file), savedIndex)
            let path = RecordingRetention.normalizedPath(audio.path)
            XCTAssertEqual(store.protectedAudioPathsSnapshot().contains(path), !sharedBeforeEviction)

            let survivorID: UUID
            if sharedBeforeEviction {
                survivorID = survivor.id
            } else {
                // The path was unshared when queued, but a later row links it
                // before the failed index write can be retried.
                store.append(text: survivor.text, engine: survivor.engine, injected: true, audioPath: audio.path)
                survivorID = try XCTUnwrap(store.entries.first?.id)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: indexDirectory.path)
            store.delete(id: survivorID, deleteAudio: false)
            store.flush()
            XCTAssertFalse(HistoryStore(fileURL: file).entries.contains { $0.id == survivorID })
            XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        }
    }

    @MainActor
    func testHistoryRetryFailuresReachHistoryWithoutTakingOverRecordingHUD() async {
        let pipeline = TranscriptionPipeline()
        let id = UUID()
        let finished = expectation(description: "Both retry failures reached History")
        finished.expectedFulfillmentCount = 2
        pipeline.onFailure = { _ in XCTFail("Retry should not change the dictation HUD") }
        let completion: (TranscriptionPipeline.InjectPipelineResult) -> Void = { result in
            XCTAssertEqual(result, .failed)
            finished.fulfill()
        }
        pipeline.reportTranscriptionFailure(engineID: "test", audioPath: nil,
            replaceHistoryEntryID: id, sessionHeldToken: 0, completion: completion)
        pipeline.finishTranscription(text: "", hadExplicitTrailingNewline: false,
            engineID: "test", audioPath: nil, replaceHistoryEntryID: id,
            sessionHeldToken: 0, sessionHeldSnapshot: nil, sessionHeldFrontmostPID: nil,
            completion: completion)
        await fulfillment(of: [finished], timeout: 2)
    }

    @MainActor
    func testHistoryRetryCompletionSavesWithoutInsertionOrHeldContext() async {
        let pipeline = TranscriptionPipeline()
        let id = UUID()
        let finished = expectation(description: "retry saved")
        pipeline.onTextInserted = { _ in XCTFail("History retry must not type into a focused app") }
        pipeline.onTranscriptionLogged = { text, engine, injected, audio, failed, replacement in
            XCTAssertEqual(text, "Recover all the missing words.")
            XCTAssertEqual(replacement, id)
            XCTAssertFalse(injected)
            XCTAssertFalse(failed)
        }
        pipeline.finishTranscription(
            text: "Recover all the missing words", hadExplicitTrailingNewline: false,
            engineID: "test", audioPath: nil, replaceHistoryEntryID: id,
            sessionHeldToken: 0, sessionHeldSnapshot: nil, sessionHeldFrontmostPID: nil
        ) { result in
            XCTAssertEqual(result, .savedToHistory)
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 2)
    }

    @MainActor
    func testFailedAudioProtectionSnapshotUpdatesAfterRetry() {
        let audio = tempFile("retained-audio")
        try? Data([0]).write(to: audio)
        let store = HistoryStore(fileURL: tempFile("protected-snapshot"))
        store.append(text: "", engine: "test", injected: false, audioPath: audio.path, failed: true)
        XCTAssertEqual(store.protectedAudioPathsSnapshot(), [audio.path])
        store.append(text: "Recovered.", engine: "retry", injected: false,
                     audioPath: audio.path, replaceEntryID: store.entries[0].id)
        XCTAssertEqual(store.protectedAudioPathsSnapshot(), [])
    }

    func testHistoryRoundTripAfterFlush() {
        let url = tempFile("history")
        let store = HistoryStore(fileURL: url)
        store.append(text: "hello world", engine: "test", injected: true)
        store.flush()
        let reloaded = HistoryStore(fileURL: url)
        XCTAssertEqual(reloaded.entries.count, 1)
        XCTAssertEqual(reloaded.entries.first?.text, "hello world")
    }

    func testHistoryDebounceDefersUntilFlush() {
        let url = tempFile("history-debounce")
        let store = HistoryStore(fileURL: url)
        store.append(text: "kept", engine: "test", injected: true)
        store.flush()
        let before = try? Data(contentsOf: url)
        store.updateText(id: store.entries[0].id, newText: "edited")
        let mid = try? Data(contentsOf: url)
        XCTAssertEqual(mid, before, "debounced update should not rewrite file yet")
        store.flush()
        let after = HistoryStore(fileURL: url)
        XCTAssertEqual(after.entries.first?.text, "edited")
    }

    func testHistoryCorruptFileLoadsEmpty() {
        let url = tempFile("history-corrupt")
        try? Data("not-json".utf8).write(to: url)
        let store = HistoryStore(fileURL: url)
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testHistoryCapsAt1000() {
        let url = tempFile("history-cap")
        let store = HistoryStore(fileURL: url)
        for i in 0..<1001 {
            store.append(text: "entry \(i)", engine: "test", injected: true)
        }
        XCTAssertEqual(store.entries.count, 1000)
    }

    // MARK: - SnippetsStore

    func testSnippetsRoundTripAfterFlush() {
        let url = tempFile("snippets")
        let store = SnippetsStore(fileURL: url)
        store.add(trigger: "sig", expansion: "Best regards")
        store.flush()
        let reloaded = SnippetsStore(fileURL: url)
        XCTAssertEqual(reloaded.snippets.count, 1)
        XCTAssertEqual(reloaded.snippets.first?.trigger, "sig")
    }

    func testSnippetsDebounceDefersUntilFlush() {
        let url = tempFile("snippets-debounce")
        let store = SnippetsStore(fileURL: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        store.add(trigger: "x", expansion: "y")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        store.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testSnippetsCorruptFileLoadsEmpty() {
        let url = tempFile("snippets-corrupt")
        try? Data("nope".utf8).write(to: url)
        let store = SnippetsStore(fileURL: url)
        XCTAssertTrue(store.snippets.isEmpty)
    }

    // MARK: - TransformsStore

    func testTransformsRoundTripAfterFlush() {
        let url = tempFile("transforms")
        // Avoid seeding defaults: start with empty file content that decodes
        try? Data("[]".utf8).write(to: url)
        let store = TransformsStore(fileURL: url)
        store.add(name: "Tighten", prompt: "Be shorter")
        store.flush()
        let reloaded = TransformsStore(fileURL: url)
        XCTAssertTrue(reloaded.transforms.contains { $0.name == "Tighten" })
    }

    func testTransformsDebounceDefersUntilFlush() {
        let url = tempFile("transforms-debounce")
        try? Data("[]".utf8).write(to: url)
        let store = TransformsStore(fileURL: url)
        let before = try? Data(contentsOf: url)
        store.add(name: "A", prompt: "B")
        let mid = try? Data(contentsOf: url)
        XCTAssertEqual(mid, before)
        store.flush()
        let after = TransformsStore(fileURL: url)
        XCTAssertTrue(after.transforms.contains { $0.name == "A" })
    }

    func testTransformsMissingFileSeedsDefaults() {
        let store = TransformsStore(fileURL: tempFile("transforms-missing"))
        XCTAssertFalse(store.transforms.isEmpty, "first run should seed defaults")
    }

    func testTransformsCorruptFileIsQuarantinedNotSeeded() throws {
        let url = tempFile("transforms-corrupt")
        try Data("garbage".utf8).write(to: url)
        let store = TransformsStore(fileURL: url)
        XCTAssertTrue(store.transforms.isEmpty, "corrupt file must not be replaced by seed data")
        let quarantined = try FileManager.default
            .contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(url.lastPathComponent + ".corrupt.") }
        XCTAssertEqual(quarantined.count, 1)
        for name in quarantined {
            tempURLs.append(url.deletingLastPathComponent().appendingPathComponent(name))
        }
    }

    /// Unreadable-but-present file: the store must not overwrite it.
    func testTransformsUnreadableFileIsNeverOverwritten() throws {
        let url = tempFile("transforms-unreadable")
        let original = Data(#"[{"id":"\#(UUID().uuidString)","name":"Mine","prompt":"keep"}]"#.utf8)
        try original.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        try XCTSkipIf((try? Data(contentsOf: url)) != nil, "file readable despite 0o000 (root?)")

        let store = TransformsStore(fileURL: url)
        XCTAssertTrue(store.transforms.isEmpty)
        store.add(name: "New", prompt: "x")
        store.flush()

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testHistoryUnreadableFileIsNeverOverwritten() throws {
        let url = tempFile("history-unreadable")
        let seed = HistoryStore(fileURL: url)
        seed.append(text: "precious", engine: "test", injected: true)
        seed.flush()
        let original = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        try XCTSkipIf((try? Data(contentsOf: url)) != nil, "file readable despite 0o000 (root?)")

        let store = HistoryStore(fileURL: url)
        XCTAssertTrue(store.entries.isEmpty)
        store.append(text: "new", engine: "test", injected: true)
        store.flush()

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    @MainActor
    func testHistoryCapDeletesOnlyUnreferencedDroppedAudio() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("murmur-history-cap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempURLs.append(directory)
        let previousRecordings = RecordingRetention.recordingsDirectoryOverride
        RecordingRetention.recordingsDirectoryOverride = directory
        defer { RecordingRetention.recordingsDirectoryOverride = previousRecordings }
        let droppedAudio = directory.appendingPathComponent("dropped.caf")
        let sharedAudio = directory.appendingPathComponent("shared.caf")
        let newestAudio = directory.appendingPathComponent("newest.caf")
        for audio in [droppedAudio, sharedAudio, newestAudio] { try Data([0]).write(to: audio) }
        var entries = (0..<998).map { HistoryEntry(text: "row \($0)", engine: "test", injected: true) }
        entries[0].audioPath = sharedAudio.path
        entries.append(HistoryEntry(text: "old shared", engine: "test", injected: true, audioPath: sharedAudio.path))
        // A failed row holding retry audio is now protected from the cap, so the
        // dropped row here is an ordinary one (see testHistoryCapKeepsFailedRowWithRetryAudio).
        entries.append(HistoryEntry(text: "old dropped", engine: "test", injected: true, audioPath: droppedAudio.path))
        let file = directory.appendingPathComponent("history.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(entries).write(to: file)
        let store = HistoryStore(fileURL: file)
        store.append(text: "newest", engine: "test", injected: true, audioPath: newestAudio.path)
        XCTAssertEqual(store.entries.count, 1000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: droppedAudio.path))
        XCTAssertFalse(store.protectedAudioPathsSnapshot().contains(droppedAudio.path))
        store.append(text: "another", engine: "test", injected: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sharedAudio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newestAudio.path))
        XCTAssertEqual(HistoryStore(fileURL: file).entries.count, 1000)
    }

    func testLastSuccessfulTranscriptSkipsEditsAndFailedRows() {
        let store = HistoryStore(fileURL: tempFile("last-successful-transcript"))
        store.append(text: "actual dictation", engine: "test", injected: true)
        store.append(text: "edited selection", engine: "test", injected: true, kind: .edit)
        store.append(text: "", engine: "test", injected: false, failed: true)
        store.append(text: HistoryEntry.failedPlaceholderText, engine: "test", injected: false)
        XCTAssertEqual(store.lastSuccessfulTranscript?.text, "actual dictation")
    }

    func testHistoryDeleteRemovesRetainedAudioFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("murmur-test-audio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempURLs.append(dir)
        let previousRecordings = RecordingRetention.recordingsDirectoryOverride
        RecordingRetention.recordingsDirectoryOverride = dir
        defer { RecordingRetention.recordingsDirectoryOverride = previousRecordings }
        let audio = dir.appendingPathComponent("clip.wav")
        let other = dir.appendingPathComponent("other.wav")
        try Data([0]).write(to: audio)
        try Data([0]).write(to: other)

        let store = HistoryStore(fileURL: dir.appendingPathComponent("history.json"))
        store.append(text: "one", engine: "test", injected: true, audioPath: audio.path)
        store.append(text: "two", engine: "test", injected: true, audioPath: other.path)
        let id = try XCTUnwrap(store.entries.first { $0.audioPath == audio.path }?.id)

        store.delete(id: id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertEqual(store.entries.count, 1)
    }

    func testEditingSelectedTransformUpdatesTheLivePipelineBeforeSave() throws {
        let key = "voice.settings.autoRunTransformID"
        let previous = VoiceDefaults.shared.object(forKey: key)
        defer {
            if let previous { VoiceDefaults.shared.set(previous, forKey: key) }
            else { VoiceDefaults.shared.removeObject(forKey: key) }
        }
        let url = tempFile("live-transform")
        try Data("[]".utf8).write(to: url)
        let store = TransformsStore(fileURL: url)
        let selector = ASREngineSelector()
        store.asrEngineSelector = selector
        store.add(name: "Polish", prompt: "Old instruction")
        var transform = try XCTUnwrap(store.transforms.first)
        store.autoRunTransformID = transform.id
        XCTAssertEqual(selector.autoRunTransform?.prompt, "Old instruction")
        transform.prompt = "Updated instruction"
        store.update(transform)
        XCTAssertEqual(selector.autoRunTransform?.prompt, "Updated instruction")
        store.flush()
    }

    // MARK: - DictionaryStore

    func testDictionaryRoundTripAfterFlush() {
        let url = tempFile("dictionary")
        let store = DictionaryStore(fileURL: url)
        store.add(term: "Murmur", variants: ["murmer"])
        store.flush()
        let reloaded = DictionaryStore(fileURL: url)
        XCTAssertEqual(reloaded.entries.count, 1)
        XCTAssertEqual(reloaded.entries.first?.term, "Murmur")
    }

    func testDictionaryDebounceDefersUntilFlush() {
        let url = tempFile("dictionary-debounce")
        let store = DictionaryStore(fileURL: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        store.add(term: "X", variants: ["y"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        store.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testDictionaryCorruptFileLoadsEmpty() {
        let url = tempFile("dictionary-corrupt")
        try? Data("bad".utf8).write(to: url)
        let store = DictionaryStore(fileURL: url)
        XCTAssertTrue(store.entries.isEmpty)
    }
}
