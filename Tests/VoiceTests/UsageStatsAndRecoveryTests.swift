import XCTest
@testable import Voice

/// Lifetime Insights counters and per-record store recovery.
final class UsageStatsAndRecoveryTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("murmur-test-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func historyFile() -> URL { tempDir.appendingPathComponent("history.json") }

    func testFailedRowsDoNotCountAsWords() {
        let store = HistoryStore(fileURL: historyFile())
        store.append(text: "", engine: "test", injected: false, failed: true)
        store.append(text: "one two three", engine: "test", injected: true)
        XCTAssertEqual(store.usage.dictations, 1)
        XCTAssertEqual(store.usage.totalWords, 3)
    }

    func testVoiceEditsAreNotCounted() {
        let store = HistoryStore(fileURL: historyFile())
        store.append(text: "make it shorter please", engine: "test", injected: true, kind: .edit, instruction: "shorten")
        XCTAssertEqual(store.usage.dictations, 0)
        XCTAssertEqual(store.usage.totalWords, 0)
    }

    func testCountersSurviveDeleteAndReload() throws {
        let store = HistoryStore(fileURL: historyFile())
        store.append(text: "alpha beta", engine: "test", injected: true)
        let id = try XCTUnwrap(store.entries.first?.id)
        store.delete(id: id)
        XCTAssertEqual(store.usage.totalWords, 2)
        let reloaded = HistoryStore(fileURL: historyFile())
        XCTAssertEqual(reloaded.usage.dictations, 1)
        XCTAssertEqual(reloaded.usage.totalWords, 2)
    }

    func testCountersSurviveHistoryCap() throws {
        let store = HistoryStore(fileURL: historyFile())
        for i in 0..<1005 {
            store.append(text: "word \(i)", engine: "test", injected: true)
        }
        XCTAssertEqual(store.entries.count, 1000)
        XCTAssertEqual(store.usage.dictations, 1005)
        XCTAssertEqual(store.usage.totalWords, 2010)
    }

    func testHistoryCapKeepsFailedRowWithRetryAudio() throws {
        let store = HistoryStore(fileURL: historyFile())
        let audio = tempDir.appendingPathComponent("failed.wav")
        try Data([0]).write(to: audio)
        store.append(text: "", engine: "test", injected: false, audioPath: audio.path, failed: true)
        for i in 0..<1005 {
            store.append(text: "word \(i)", engine: "test", injected: true)
        }
        XCTAssertEqual(store.entries.count, 1000)
        XCTAssertTrue(store.entries.contains { $0.failed && $0.audioPath == audio.path })
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
    }

    func testWordCountSegmentsUnspacedScripts() {
        XCTAssertEqual(UsageStats.wordCount("one two three"), 3)
        XCTAssertGreaterThan(UsageStats.wordCount("今日は天気がいいですね"), 1)
        XCTAssertEqual(UsageStats.wordCount("hello 世界"), UsageStats.wordCount("hello") + UsageStats.wordCount("世界"))
    }

    func testFirstRunSeedsFromExistingHistory() throws {
        var entries = [
            HistoryEntry(text: "one two", engine: "test", injected: true),
            HistoryEntry(text: "", engine: "test", injected: false, failed: true),
            HistoryEntry(text: "edited text here", engine: "test", injected: true, kind: .edit, instruction: "x"),
        ]
        entries[1].text = HistoryEntry.failedPlaceholderText
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(entries).write(to: historyFile())
        let store = HistoryStore(fileURL: historyFile())
        XCTAssertEqual(store.usage.dictations, 1)
        XCTAssertEqual(store.usage.totalWords, 2)
    }

    func testSuccessfulRetryCountsOnce() throws {
        let store = HistoryStore(fileURL: historyFile())
        store.append(text: "", engine: "test", injected: false, failed: true)
        let id = try XCTUnwrap(store.entries.first?.id)
        store.append(text: "recovered words now", engine: "test", injected: false, replaceEntryID: id)
        XCTAssertEqual(store.usage.dictations, 1)
        XCTAssertEqual(store.usage.totalWords, 3)
    }

    func testOneBadHistoryRecordKeepsTheRest() throws {
        let good = HistoryEntry(text: "keep me", engine: "test", injected: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let goodJSON = String(data: try encoder.encode(good), encoding: .utf8)!
        let raw = "[\(goodJSON), {\"id\": \"not-a-uuid\"}, 7]"
        try raw.write(to: historyFile(), atomically: true, encoding: .utf8)
        let store = HistoryStore(fileURL: historyFile())
        XCTAssertEqual(store.entries.map(\.text), ["keep me"])
        XCTAssertNotNil(store.saveFailure.message)
        let siblings = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertTrue(siblings.contains { $0.hasPrefix("history.json.corrupt.") })
    }

    func testLossyArraySkipsBadElements() throws {
        let data = Data("[1, \"x\", 3]".utf8)
        let result = try JSONDecoder().decode(LossyArray<Int>.self, from: data)
        XCTAssertEqual(result.elements, [1, 3])
        XCTAssertEqual(result.skippedCount, 1)
    }
}
