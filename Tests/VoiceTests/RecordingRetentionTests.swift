import XCTest
@testable import Voice

final class RecordingRetentionTests: XCTestCase {

    private var tempRoot: URL!
    private var recordingsDir: URL!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("murmur-retention-\(UUID().uuidString)", isDirectory: true)
        recordingsDir = tempRoot.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
        RecordingRetention.recordingsDirectoryOverride = recordingsDir
    }

    override func tearDown() {
        RecordingRetention.recordingsDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    private func writeTempSource(named name: String, bytes: Int) -> URL {
        let url = tempRoot.appendingPathComponent(name)
        let data = Data(repeating: 0xAB, count: bytes)
        try! data.write(to: url)
        return url
    }

    private func touch(_ url: URL, age: TimeInterval) {
        let date = Date().addingTimeInterval(-age)
        try? FileManager.default.setAttributes(
            [.modificationDate: date],
            ofItemAtPath: url.path
        )
    }

    func testRetainCopiesAndRespectsCountLimit() {
        for i in 0 ..< 7 {
            let src = writeTempSource(named: "src-\(i).caf", bytes: 100)
            let retained = RecordingRetention.retain(
                from: src,
                maxCount: 5,
                maxBytes: 10_000_000
            )
            XCTAssertNotNil(retained)
            // Stagger mtimes so prune order is deterministic.
            if let retained {
                touch(retained, age: TimeInterval(7 - i) * 60)
            }
        }
        XCTAssertEqual(RecordingRetention.fileCount(), 5)
    }

    /// The size budget is the governor, not the file count. This used to be
    /// false: a hardcoded 5-file cap bound long before any MB option could, so
    /// the Settings picker was decoration.
    func testBudgetGovernsRatherThanFileCount() {
        for i in 0 ..< 12 {
            let src = writeTempSource(named: "governor-\(i).caf", bytes: 1_000)
            let retained = RecordingRetention.retain(
                from: src,
                maxCount: RecordingRetention.runawayFileCeiling,
                maxBytes: 10_000_000
            )
            XCTAssertNotNil(retained)
            if let retained {
                touch(retained, age: TimeInterval(12 - i) * 60)
            }
        }
        // Well past the old 5-file ring, comfortably inside the byte budget.
        XCTAssertEqual(RecordingRetention.fileCount(), 12)
    }

    func testRunawayCeilingIsNotTheUserFacingLimit() {
        XCTAssertGreaterThan(
            RecordingRetention.runawayFileCeiling,
            1_000,
            "ceiling must sit far above anything a budget option can hold"
        )
    }

    func testBudgetPrunesOldestUnprotected() {
        var urls: [URL] = []
        for i in 0 ..< 4 {
            let src = writeTempSource(named: "budget-\(i).caf", bytes: 1_000)
            guard let retained = RecordingRetention.retain(
                from: src,
                maxCount: 10,
                maxBytes: 10_000_000
            ) else {
                XCTFail("retain failed")
                return
            }
            touch(retained, age: TimeInterval(4 - i) * 120)
            urls.append(retained)
        }

        // 4 × 1000 = 4000 bytes → budget 2500 should drop oldest until under.
        RecordingRetention.pruneNow(maxCount: 10, maxBytes: 2_500)
        let remaining = RecordingRetention.fileCount()
        XCTAssertLessThanOrEqual(RecordingRetention.usageBytes(), 2_500)
        XCTAssertLessThan(remaining, 4)
        // Newest should survive.
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls[3].path))
    }

    func testProtectedPathsSurviveBudgetPrune() {
        let srcA = writeTempSource(named: "prot-a.caf", bytes: 2_000)
        let srcB = writeTempSource(named: "prot-b.caf", bytes: 2_000)
        guard
            let a = RecordingRetention.retain(from: srcA, maxCount: 10, maxBytes: 10_000_000),
            let b = RecordingRetention.retain(from: srcB, maxCount: 10, maxBytes: 10_000_000)
        else {
            XCTFail("retain failed")
            return
        }
        touch(a, age: 300)
        touch(b, age: 60)

        RecordingRetention.pruneNow(keepPaths: [a.path], maxCount: 10, maxBytes: 2_500)
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.path), "protected file must survive")
    }

    func testRetainAssignsUniquePathsForSameSourceName() {
        let firstSource = writeTempSource(named: "same-name.caf", bytes: 128)
        let secondDirectory = tempRoot.appendingPathComponent("other", isDirectory: true)
        try! FileManager.default.createDirectory(
            at: secondDirectory,
            withIntermediateDirectories: true
        )
        let secondSource = secondDirectory.appendingPathComponent("same-name.caf")
        try! Data(repeating: 0xCD, count: 256).write(to: secondSource)

        let first = RecordingRetention.retain(from: firstSource, maxCount: 10, maxBytes: 10_000)
        let second = RecordingRetention.retain(from: secondSource, maxCount: 10, maxBytes: 10_000)

        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertNotEqual(first?.path, second?.path)
        XCTAssertEqual(RecordingRetention.fileCount(), 2)
        XCTAssertEqual(TranscriptionPipeline.streamedAudioPath(first), first?.path)
    }

    func testRetainReturnsNilWhenBudgetImmediatelyPrunesNewFile() {
        let source = writeTempSource(named: "too-large.caf", bytes: 512)
        let retained = RecordingRetention.retain(from: source, maxCount: 10, maxBytes: 1)

        XCTAssertNil(retained)
        XCTAssertEqual(RecordingRetention.fileCount(), 0)
        XCTAssertNil(TranscriptionPipeline.streamedAudioPath(retained))
    }

    func testRecordingsDirectoryIsExcludedFromBackup() throws {
        let directory = RecordingRetention.recordingsDirectory
        XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testOversizedCaptureUsesTempUntilSuccessfulTranscriptionFinishes() throws {
        try checkUnretainedCapture(failed: false, protectExisting: false)
    }

    func testProtectedBudgetUsesTempUntilFailedTranscriptionFinishes() throws {
        try checkUnretainedCapture(failed: true, protectExisting: true)
    }

    private func checkUnretainedCapture(failed: Bool, protectExisting: Bool) throws {
        let source = writeTempSource(named: "fallback.caf", bytes: protectExisting ? 128 : 512)
        let protectedSource = writeTempSource(named: "protected.caf", bytes: 512)
        let protectedURL = protectExisting
            ? try XCTUnwrap(RecordingRetention.retain(from: protectedSource, maxBytes: 1024))
            : nil
        let pipeline = TranscriptionPipeline()
        pipeline.markHoldAbandoned(42)
        let history = HistoryStore(fileURL: tempRoot.appendingPathComponent("history.json"))
        let finished = expectation(description: "transcription completed")
        pipeline.onTranscriptionLogged = { text, engine, injected, audioPath, failed, _ in
            history.append(text: text, engine: engine, injected: injected, audioPath: audioPath, failed: failed)
        }
        RecordingRetention.handoffForTranscription(
            from: source, keepPaths: protectedURL.map { [$0.path] } ?? [], maxBytes: 256
        ) { audioURL, retainedURL, cleanup in
            XCTAssertEqual(audioURL, source)
            XCTAssertNil(retainedURL)
            XCTAssertEqual(try? Data(contentsOf: audioURL), Data(repeating: 0xAB, count: protectExisting ? 128 : 512))
            pipeline.finishTranscription(
                text: failed ? "" : "Recovered all the words.", hadExplicitTrailingNewline: false,
                engineID: "test", audioPath: TranscriptionPipeline.historyAudioPath(
                    audioURL: audioURL, audioIsTemporary: retainedURL == nil
                ), replaceHistoryEntryID: nil, sessionHeldToken: 42,
                sessionHeldSnapshot: nil, sessionHeldFrontmostPID: nil
            ) { result in
                XCTAssertEqual(result, failed ? .failed : .savedToHistory)
                XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
                cleanup()
                XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
                finished.fulfill()
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        }
        wait(for: [finished], timeout: 2)
        if failed {
            // A failed take with no retained audio has nothing to retry, so no row.
            XCTAssertTrue(history.entries.isEmpty)
        } else {
            let entry = try XCTUnwrap(history.entries.first)
            XCTAssertNil(entry.audioPath)
            XCTAssertFalse(entry.failed)
            XCTAssertEqual(entry.text, "Recovered all the words.")
        }
        if let protectedURL { XCTAssertTrue(FileManager.default.fileExists(atPath: protectedURL.path)) }
    }

    func testRetainedHandoffPreservesHistoryAudioAfterTempCleanup() throws {
        let source = writeTempSource(named: "retained.caf", bytes: 128)
        RecordingRetention.handoffForTranscription(from: source, maxBytes: 1024) { audioURL, retainedURL, cleanup in
            XCTAssertEqual(audioURL, source)
            guard let retainedURL else {
                cleanup()
                return XCTFail("Expected retained audio")
            }
            XCTAssertNotEqual(retainedURL, source)
            RecordingRetention.pruneNow(maxCount: 0, maxBytes: 1)
            XCTAssertTrue(FileManager.default.fileExists(atPath: retainedURL.path))
            cleanup()
            XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: retainedURL.path))
        }
    }

    func testConcurrentCapturesStayReadableUntilTheirOwnJobsFinish() throws {
        let firstSource = writeTempSource(named: "first.caf", bytes: 128)
        let secondSource = writeTempSource(named: "second.caf", bytes: 256)
        RecordingRetention.handoffForTranscription(from: firstSource, maxBytes: 1024) { first, firstRetained, finishFirst in
            RecordingRetention.handoffForTranscription(from: secondSource, maxBytes: 1024) { second, secondRetained, finishSecond in
                XCTAssertNotEqual(first, second)
                XCTAssertNotEqual(firstRetained, secondRetained)
                RecordingRetention.pruneNow(maxCount: 0, maxBytes: 1)
                XCTAssertEqual(try? Data(contentsOf: first).count, 128)
                XCTAssertEqual(try? Data(contentsOf: second).count, 256)
                finishFirst()
                XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
                XCTAssertEqual(try? Data(contentsOf: second).count, 256)
                finishSecond()
                XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
            }
        }
    }

    func testDoNotLogOutcomesRemoveRetainedAudio() throws {
        for (secureInput, insertResult) in [(true, TextInjector.InsertResult.failed), (false, .deduped)] {
            let source = writeTempSource(named: "unlogged.caf", bytes: 128)
            let retained = try XCTUnwrap(RecordingRetention.retain(from: source, maxBytes: 1024))
            let outcome = TranscriptionPipeline.secureInputOutcome(secureInput: secureInput, insertResult: insertResult)
            XCTAssertFalse(outcome.shouldLog)
            TranscriptionPipeline.discardUnloggedAudio(audioPath: retained.path, shouldLog: outcome.shouldLog)
            XCTAssertFalse(FileManager.default.fileExists(atPath: retained.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        }
    }

    func testLoggedOutcomesKeepRetainedAudio() throws {
        let source = writeTempSource(named: "logged.caf", bytes: 128)
        let retained = try XCTUnwrap(RecordingRetention.retain(from: source, maxBytes: 1024))
        for insertResult in [TextInjector.InsertResult.inserted(deliveredText: "words"), .failed] {
            let outcome = TranscriptionPipeline.secureInputOutcome(secureInput: false, insertResult: insertResult)
            XCTAssertTrue(outcome.shouldLog)
            TranscriptionPipeline.discardUnloggedAudio(audioPath: retained.path, shouldLog: outcome.shouldLog)
            XCTAssertTrue(FileManager.default.fileExists(atPath: retained.path))
        }
        TranscriptionPipeline.discardUnloggedAudio(audioPath: nil, shouldLog: false)
    }

    func testEditedFailureRemainsVisibleAndExportableAfterUpgrade() throws {
        let historyURL = tempRoot.appendingPathComponent("legacy.json")
        let store = HistoryStore(fileURL: historyURL)
        store.append(text: "", engine: "test", injected: false, failed: true)
        let failed = try XCTUnwrap(store.entries.first)
        XCTAssertFalse(failed.hasDisplayableText)
        store.updateText(id: failed.id, newText: "My saved correction")
        store.flush()
        let updated = try XCTUnwrap(HistoryStore(fileURL: historyURL).entries.first)
        XCTAssertTrue(updated.failed)
        XCTAssertTrue(updated.hasDisplayableText)
        XCTAssertFalse(updated.isLearnableEditSource)

        let archive = tempRoot.appendingPathComponent("edited.zip")
        let result = try RecordingRetention.exportZip(
            to: archive, historyEntries: [updated], includeOrphanRecordings: false
        )
        XCTAssertEqual(result.transcriptCount, 1)
        let name = try XCTUnwrap(try manifestRows(in: archive).first?["transcriptFile"] as? String)
        XCTAssertEqual(try archiveOutput(["-p", archive.path, "transcripts/\(name)"]), "My saved correction")
    }

    func testExportZipPackagesAudioAndTranscripts() throws {
        let src = writeTempSource(named: "export-me.caf", bytes: 512)
        guard let retained = RecordingRetention.retain(
            from: src,
            maxCount: 5,
            maxBytes: 10_000_000
        ) else {
            XCTFail("retain failed")
            return
        }

        let entry = HistoryEntry(
            text: "hello export world",
            engine: "test",
            injected: true,
            audioPath: retained.path,
            failed: false
        )
        let dest = tempRoot.appendingPathComponent("out.zip")
        let result = try RecordingRetention.exportZip(
            to: dest, historyEntries: [entry], includeOrphanRecordings: false
        )
        XCTAssertEqual(result.audioCount, 1)
        XCTAssertEqual(result.transcriptCount, 1)
        XCTAssertTrue(result.omittedFiles.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertGreaterThan((try FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.intValue ?? 0, 0)
    }

    func testExportNothingThrows() {
        XCTAssertThrowsError(
            try RecordingRetention.exportZip(
                to: tempRoot.appendingPathComponent("empty.zip"), historyEntries: [], includeOrphanRecordings: false
            )
        ) { error in
            XCTAssertEqual(error as? RecordingRetention.ExportError, .nothingToExport)
        }
    }

    func testFailedZipPreservesExistingDestination() throws {
        let destination = tempRoot.appendingPathComponent("previous.zip")
        let previous = Data("previous export".utf8)
        try previous.write(to: destination)
        let entry = HistoryEntry(text: "Keep this transcript.", engine: "test", injected: true)
        XCTAssertThrowsError(try RecordingRetention.exportZip(
            to: destination, historyEntries: [entry], includeOrphanRecordings: false,
            zipExecutableURL: URL(fileURLWithPath: "/usr/bin/false")
        ))
        XCTAssertEqual(try Data(contentsOf: destination), previous)
    }

    func testInvalidZipCannotReplaceExistingDestination() throws {
        let destination = tempRoot.appendingPathComponent("previous.zip")
        let previous = Data("previous export".utf8)
        try previous.write(to: destination)
        let fakeZip = tempRoot.appendingPathComponent("fake-zip")
        try """
        #!/bin/sh
        printf 'not a zip' > "$2"
        """.write(to: fakeZip, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeZip.path)
        let entry = HistoryEntry(text: "Keep this transcript.", engine: "test", injected: true)

        XCTAssertThrowsError(try RecordingRetention.exportZip(
            to: destination, historyEntries: [entry], includeOrphanRecordings: false, zipExecutableURL: fakeZip
        ))
        XCTAssertEqual(try Data(contentsOf: destination), previous)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: tempRoot.path)
            .contains { $0.hasPrefix(".murmur-export-") })
    }

    func testPartialExportCannotReplaceAnExistingArchiveOrPublishAnEmptyOne() throws {
        let audio = recordingsDir.appendingPathComponent("bad.caf")
        try Data(count: 16).write(to: audio)
        let previous = tempRoot.appendingPathComponent("previous.zip")
        let sentinel = Data("previous export".utf8)
        try sentinel.write(to: previous)
        let entry = HistoryEntry(text: "example", engine: "test", injected: true, audioPath: audio.path)
        XCTAssertThrowsError(try RecordingRetention.exportZip(
            to: previous, historyEntries: [entry], includeOrphanRecordings: false, fileManager: FailingCopyManager()
        ))
        XCTAssertEqual(try Data(contentsOf: previous), sentinel)
        let empty = tempRoot.appendingPathComponent("empty.zip")
        XCTAssertThrowsError(try RecordingRetention.exportZip(
            to: empty, historyEntries: [], includeOrphanRecordings: true, fileManager: FailingCopyManager()
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.path))
    }

    func testFailedAudioCopyDoesNotLeaveDanglingManifestReferences() throws {
        let good = try XCTUnwrap(RecordingRetention.retain(from: writeTempSource(named: "good.caf", bytes: 8)))
        let bad = recordingsDir.appendingPathComponent("bad.caf")
        try Data(count: 16).write(to: bad)
        let entries = [
            HistoryEntry(text: "first", engine: "test", injected: true, audioPath: good.path),
            HistoryEntry(text: "second", engine: "test", injected: true, audioPath: bad.path)
        ]
        let archive = tempRoot.appendingPathComponent("partial.zip")
        let result = try RecordingRetention.exportZip(
            to: archive, historyEntries: entries, includeOrphanRecordings: true, fileManager: FailingCopyManager()
        )

        XCTAssertEqual(result.audioCount, 1)
        XCTAssertEqual(result.transcriptCount, 2)
        XCTAssertEqual(result.omittedFiles, ["recordings/bad.caf"])
        let contents = try archiveOutput(["-Z1", archive.path])
        let manifest = try manifestRows(in: archive)
        XCTAssertEqual(manifest.count, 2)
        XCTAssertFalse(contents.contains("recordings/bad.caf"))
        for row in manifest {
            if let audio = row["audioFile"] as? String {
                XCTAssertTrue(contents.contains("recordings/\(audio)"))
            }
            if let transcript = row["transcriptFile"] as? String {
                XCTAssertTrue(contents.contains("transcripts/\(transcript)"))
            }
        }
    }

    func testDeletingTranscriptionLeavesAudioForOptInExportAndPreservesSharedFiles() throws {
        let audio = recordingsDir.appendingPathComponent("shared.caf")
        try Data([0]).write(to: audio)
        let store = HistoryStore(fileURL: tempRoot.appendingPathComponent("history.json"))
        store.append(text: "first", engine: "test", injected: true, audioPath: audio.path)
        store.append(text: "second", engine: "test", injected: true, audioPath: audio.path)
        store.append(text: "third", engine: "test", injected: true)

        store.delete(id: store.entries[1].id, deleteAudio: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        store.delete(id: store.entries[1].id, deleteAudio: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))

        let linkedOnly = tempRoot.appendingPathComponent("linked-only.zip")
        let withOrphans = tempRoot.appendingPathComponent("with-orphans.zip")
        XCTAssertEqual(try RecordingRetention.exportZip(
            to: linkedOnly, historyEntries: store.entries, includeOrphanRecordings: false
        ).audioCount, 0)
        XCTAssertEqual(try RecordingRetention.exportZip(
            to: withOrphans, historyEntries: store.entries, includeOrphanRecordings: true
        ).audioCount, 1)
        XCTAssertFalse(try archiveOutput(["-Z1", linkedOnly.path]).contains("shared.caf"))
        XCTAssertTrue(try manifestRows(in: withOrphans).contains { $0["id"] as? String == "orphan-shared.caf" })

        store.append(text: "relinked", engine: "test", injected: true, audioPath: audio.path)
        store.delete(id: store.entries[0].id, deleteAudio: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertEqual(HistoryStore(fileURL: tempRoot.appendingPathComponent("history.json")).entries.count, 1)
    }

    private func manifestRows(in archive: URL) throws -> [[String: Any]] {
        let manifest = try archiveOutput(["-p", archive.path, "manifest.json"])
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(manifest.utf8)) as? [[String: Any]])
    }

    private func archiveOutput(_ arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(decoding: data, as: UTF8.self)
    }

    private final class FailingCopyManager: FileManager, @unchecked Sendable {
        override func copyItem(at srcURL: URL, to dstURL: URL) throws {
            if srcURL.lastPathComponent == "bad.caf" {
                try Data([0]).write(to: dstURL)
                throw CocoaError(.fileReadNoPermission)
            }
            try super.copyItem(at: srcURL, to: dstURL)
        }
    }
}

final class RetentionInFlightAndPunctuationTests: XCTestCase {

    func testInFlightRecordingSurvivesPrune() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("murmur-test-inflight-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let older = dir.appendingPathComponent("voice-old.caf")
        let newer = dir.appendingPathComponent("voice-new.caf")
        try Data(count: 100).write(to: older)
        try Data(count: 100).write(to: newer)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -100)], ofItemAtPath: older.path)

        XCTAssertTrue(RecordingRetention.beginUsing(older))
        XCTAssertTrue(RecordingRetention.beginUsing(older))
        RecordingRetention.prune(maxCount: 1, maxBytes: 0, keepPaths: [], in: dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: older.path), "in-flight take must not be pruned")
        RecordingRetention.endUsing(older)
        RecordingRetention.prune(maxCount: 1, maxBytes: 1, keepPaths: [], in: dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: older.path), "a second retry still needs the file")
        RecordingRetention.endUsing(older)
        RecordingRetention.prune(maxCount: 0, maxBytes: 1, keepPaths: [], in: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: older.path))
    }

    func testRemoveEveryExclamationPointStaysWords() {
        XCTAssertEqual(
            SpokenPunctuation.apply("Remove every exclamation point.", codeAware: false),
            "Remove every exclamation point."
        )
        XCTAssertEqual(
            SpokenPunctuation.apply("I need one of these, exclamation point.", codeAware: false),
            "I need one of these!"
        )
    }

    func testSentenceEndingCommandAfterPronounStillConverts() {
        XCTAssertEqual(SpokenPunctuation.apply("Is that all question mark", codeAware: false), "Is that all?")
        XCTAssertEqual(SpokenPunctuation.apply("Do you really want to do this question mark", codeAware: false), "Do you really want to do this?")
        XCTAssertEqual(
            SpokenPunctuation.apply("Remove this exclamation point.", codeAware: false),
            "Remove this exclamation point."
        )
    }

    func testTimePeriodOfIsNotJoined() {
        XCTAssertEqual(SpokenPunctuation.apply("the time period of the lease", codeAware: true), "the time period of the lease")
        XCTAssertEqual(SpokenPunctuation.apply("open conduct dot m d c", codeAware: true), "open conduct.mdc")
    }
}
