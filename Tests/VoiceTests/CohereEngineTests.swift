import XCTest
@testable import Voice

final class CohereEngineTests: XCTestCase {

    // MARK: - Model catalogue

    func testCohereModelsMapToCohereEngineAndRepos() {
        XCTAssertEqual(LocalModel.cohereTranscribe2.engineID, .cohere)
        XCTAssertEqual(LocalModel.cohereTranscribe2Nano.engineID, .cohere)
        XCTAssertEqual(LocalModel.cohereTranscribe2.cohereRepoID, "mlx-community/cohere-transcribe-2.0-8bit")
        XCTAssertEqual(LocalModel.cohereTranscribe2Nano.cohereRepoID, "mlx-community/cohere-transcribe-2.0-nano-8bit")
        XCTAssertEqual(LocalModel.cohereTranscribe2.cohereModelName, "cohere-transcribe-2.0")
        XCTAssertEqual(LocalModel.cohereTranscribe2Nano.cohereModelName, "cohere-transcribe-2.0-nano")
    }

    func testOnlyCohereModelsHaveCohereRepos() {
        for model in LocalModel.allCases where model.engineID != .cohere {
            XCTAssertNil(model.cohereRepoID, "\(model)")
            XCTAssertNil(model.cohereModelName, "\(model)")
        }
    }

    func testCohereModelsAreSelectableAndRoundTrip() throws {
        XCTAssertTrue(LocalModel.allCases.contains(.cohereTranscribe2))
        XCTAssertTrue(LocalModel.allCases.contains(.cohereTranscribe2Nano))
        for model in [LocalModel.cohereTranscribe2, .cohereTranscribe2Nano] {
            let data = try JSONEncoder().encode(model)
            XCTAssertEqual(try JSONDecoder().decode(LocalModel.self, from: data), model)
            XCTAssertFalse(model.displayName.isEmpty)
        }
    }

    func testDefaultModelIsTheRecommendedCohereSize() {
        XCTAssertEqual(LocalModel.default, LocalModel.recommendedForThisMac)
    }

    // MARK: - Engine identity and options

    func testEngineIDAndDisplayNameRoundTripThroughHistoryNames() {
        for model in [LocalModel.cohereTranscribe2, .cohereTranscribe2Nano] {
            let engine = CohereEngine(model: model)
            XCTAssertTrue(engine.id.hasPrefix("cohere:"))
            XCTAssertEqual(EngineDisplayName.displayName(for: engine.id), model.displayName)
        }
        XCTAssertEqual(EngineDisplayName.displayName(for: "cohere:future-model"), "Cohere (future-model)")
    }

    func testWorkerLanguageMapping() {
        XCTAssertEqual(CohereEngine.workerLanguage(for: "en"), "en")
        XCTAssertEqual(CohereEngine.workerLanguage(for: "EN"), "en")
        XCTAssertEqual(CohereEngine.workerLanguage(for: "pt-BR"), "pt")
        XCTAssertEqual(CohereEngine.workerLanguage(for: "zh_CN"), "zh")
        // Not one of Cohere's 14 languages → let the model detect it.
        XCTAssertEqual(CohereEngine.workerLanguage(for: "hi"), "auto")
        XCTAssertEqual(CohereEngine.workerLanguage(for: ""), "auto")
        for code in CohereEngine.supportedLanguages {
            XCTAssertEqual(CohereEngine.workerLanguage(for: code), code)
        }
        XCTAssertEqual(CohereEngine.supportedLanguages.count, 14)
    }

    func testTranscriptModeFollowsFillerRemoval() {
        XCTAssertEqual(CohereEngine.transcriptMode(removeFillers: true), "clean")
        XCTAssertEqual(CohereEngine.transcriptMode(removeFillers: false), "verbatim")
    }

    @MainActor
    func testSelectorCachesCohereEngineUntilOptionsChange() throws {
        let selector = ASREngineSelector()
        selector.selectedModel = .cohereTranscribe2Nano
        selector.selectedLanguage = "de"
        selector.removeFillerWordsEnabled = true
        let first = try XCTUnwrap(selector.makeEngine() as? CohereEngine)
        XCTAssertEqual(first.model, .cohereTranscribe2Nano)
        XCTAssertTrue(first === (selector.makeEngine() as? CohereEngine))

        selector.selectedLanguage = "fr"
        selector.removeFillerWordsEnabled = false
        let second = try XCTUnwrap(selector.makeEngine() as? CohereEngine)
        XCTAssertEqual(second.language, "fr")
        XCTAssertFalse(second.removeFillers)
        XCTAssertTrue(second === (selector.makeEngine() as? CohereEngine))
        XCTAssertEqual(first.language, "de", "an in-flight take keeps the options it started with")
        XCTAssertTrue(first.removeFillers)
    }

    @MainActor
    func testConcurrentLocalLookupsReuseOneEnginePerCohereModel() async {
        let selector = ASREngineSelector()
        let models: [LocalModel] = [.cohereTranscribe2, .cohereTranscribe2Nano]
        let identities = await withTaskGroup(of: (LocalModel, ObjectIdentifier).self) { group in
            for model in models {
                for _ in 0..<16 {
                    group.addTask {
                        let engine = selector.makeEngine(for: .thisMac(model))
                        return (model, ObjectIdentifier(engine as AnyObject))
                    }
                }
            }
            var byModel: [LocalModel: Set<ObjectIdentifier>] = [:]
            for await (model, identity) in group {
                byModel[model, default: []].insert(identity)
            }
            return byModel
        }
        for model in models {
            let engine = selector.makeEngine(for: .thisMac(model))
            XCTAssertEqual(identities[model], Set([ObjectIdentifier(engine as AnyObject)]))
        }
        XCTAssertNotEqual(identities[.cohereTranscribe2], identities[.cohereTranscribe2Nano])
    }

    func testTranscribeWithoutRuntimeFailsWithActionableError() async throws {
        // Test host never has the private venv, so this must fail before any
        // process is launched.
        let engine = CohereEngine(model: .cohereTranscribe2Nano)
        do {
            _ = try await engine.transcribe(audioURL: URL(fileURLWithPath: "/nonexistent.caf"))
            XCTFail("expected an error")
        } catch let error as CohereError {
            XCTAssertEqual(error, .runtimeNotInstalled)
            XCTAssertTrue(error.localizedDescription.contains("Settings"))
        }
    }

    // MARK: - Pinned runtime downloads

    func testPinsAreWellFormed() {
        let hex = Set("0123456789abcdef")
        for pin in [CohereRuntime.pythonArchive, CohereRuntime.mlxAudioArchive] {
            XCTAssertEqual(pin.sha256.count, 64, pin.name)
            XCTAssertTrue(pin.sha256.allSatisfy { hex.contains($0) }, "\(pin.name) checksum must be lower-case hex")
            XCTAssertEqual(pin.url.scheme, "https", pin.name)
        }
        XCTAssertEqual(CohereRuntime.mlxAudioCommit.count, 40)
        XCTAssertTrue(CohereRuntime.mlxAudioCommit.allSatisfy { hex.contains($0) })
        XCTAssertTrue(CohereRuntime.mlxAudioArchive.url.absoluteString.hasSuffix(CohereRuntime.mlxAudioCommit))
        XCTAssertTrue(CohereRuntime.pythonArchive.url.absoluteString.contains("aarch64-apple-darwin"))
        XCTAssertTrue(CohereRuntime.installMarkerVersion.contains(CohereRuntime.pythonBuildTag))
    }

    func testDependencyLockIsHashPinnedAndBundled() throws {
        let bundle = Bundle(for: CohereEngineTests.self)
        let host = Bundle.main
        let url = try XCTUnwrap(host.url(forResource: "cohere_requirements", withExtension: "lock")
                                ?? bundle.url(forResource: "cohere_requirements", withExtension: "lock"))
        let entries = try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n").filter { !$0.hasPrefix("#") && !$0.isEmpty }
        XCTAssertGreaterThan(entries.count, 10)
        for line in entries {
            XCTAssertTrue(line.contains("=="), "\(line) must be an exact pin")
            XCTAssertTrue(line.contains("--hash=sha256:"), "\(line) must carry a hash")
        }
        XCTAssertTrue(entries.contains { $0.hasPrefix("mlx==") })
    }

    func testModelIsNotKeptWarmByDefault() {
        VoiceDefaults.shared.removeObject(forKey: CohereWorker.keepLoadedDefaultsKey)
        XCTAssertFalse(CohereWorker.keepsModelLoaded)
        XCTAssertLessThanOrEqual(CohereWorker.idleShutdownSeconds, 30)
        XCTAssertGreaterThan(CohereWorker.keepLoadedIdleSeconds, CohereWorker.idleShutdownSeconds)
    }

    func testModelRevisionsAreFullCommitHashes() {
        for model in [LocalModel.cohereTranscribe2, .cohereTranscribe2Nano] {
            XCTAssertEqual(model.cohereRevision.count, 40, "\(model)")
            XCTAssertTrue(model.cohereRevision.allSatisfy { "0123456789abcdef".contains($0) })
        }
    }

    func testEnvironmentDropsPythonPipAndDyldOverrides() {
        setenv("PYTHONPATH", "/tmp/evil", 1)
        setenv("PIP_INDEX_URL", "https://evil.invalid", 1)
        setenv("DYLD_INSERT_LIBRARIES", "/tmp/evil.dylib", 1)
        setenv("HF_ENDPOINT", "https://evil.invalid", 1)
        defer { for k in ["PYTHONPATH", "PIP_INDEX_URL", "DYLD_INSERT_LIBRARIES", "HF_ENDPOINT"] { unsetenv(k) } }
        let env = CohereRuntime.environment(offline: true)
        XCTAssertNil(env["PYTHONPATH"])
        XCTAssertNil(env["PIP_INDEX_URL"])
        XCTAssertNil(env["DYLD_INSERT_LIBRARIES"])
        XCTAssertNil(env["HF_ENDPOINT"])
        XCTAssertEqual(env["HF_HUB_OFFLINE"], "1")
        XCTAssertEqual(env["PYTHONNOUSERSITE"], "1")
    }

    func testSHA256HexMatchesKnownVector() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("abc.txt")
        try "abc".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            try CohereRuntime.sha256Hex(of: file),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    func testFetchVerifiedAcceptsMatchingAndRejectsTamperedFiles() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("payload.tar.gz")
        try "abc".write(to: source, atomically: true, encoding: .utf8)
        let work = directory.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        let good = PinnedDownload(
            name: "payload",
            url: source,
            sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        let fetched = try await CohereRuntime.fetchVerified(good, into: work)
        XCTAssertEqual(try String(contentsOf: fetched, encoding: .utf8), "abc")

        let bad = PinnedDownload(name: "payload", url: source, sha256: String(repeating: "0", count: 64))
        do {
            _ = try await CohereRuntime.fetchVerified(bad, into: work, fileName: "other.tar.gz")
            XCTFail("expected a checksum mismatch")
        } catch let error as CohereError {
            XCTAssertEqual(error, .checksumMismatch("payload"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.appendingPathComponent("other.tar.gz").path),
                       "a file that fails verification must not be kept")
    }

    // MARK: - HF cache validation

    func testSnapshotInfoRequiresCompleteSnapshot() throws {
        let hub = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: hub) }
        let repo = "mlx-community/cohere-transcribe-2.0-nano-8bit"

        XCTAssertFalse(CohereRuntime.snapshotInfo(repo: repo, hub: hub).complete)

        let revision = String(repeating: "a", count: 40)
        let snapshot = try writeSnapshot(in: hub, repo: repo, revision: revision, files: [
            "config.json": #"{"model_type": "cohere_asr_v2"}"#,
            "tokenizer.json": "{}",
        ])
        // Weights missing → incomplete.
        XCTAssertFalse(CohereRuntime.snapshotInfo(repo: repo, hub: hub).complete)

        try validSafetensors(payload: 1024).write(to: snapshot.appendingPathComponent("model.safetensors"))
        let info = CohereRuntime.snapshotInfo(repo: repo, hub: hub)
        XCTAssertTrue(info.complete)
        XCTAssertGreaterThanOrEqual(info.bytes ?? 0, 1024)
        XCTAssertTrue(CohereRuntime.snapshotInfo(repo: repo, hub: hub, revision: revision).complete)
        XCTAssertFalse(CohereRuntime.snapshotInfo(repo: repo, hub: hub, revision: String(repeating: "b", count: 40)).complete,
                       "a snapshot at a different commit than the pinned one must not count")
    }

    func testSnapshotInfoRejectsEmptyWeightsBadConfigAndBadRevision() throws {
        let hub = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: hub) }
        let repo = "mlx-community/cohere-transcribe-2.0-8bit"

        let snapshot = try writeSnapshot(in: hub, repo: repo, revision: String(repeating: "b", count: 40), files: [
            "config.json": #"{"model_type": "cohere_asr_v2"}"#,
            "tokenizer.json": "{}",
            "model.safetensors": "",
        ])
        XCTAssertFalse(CohereRuntime.snapshotInfo(repo: repo, hub: hub).complete, "empty weights")

        try validSafetensors(payload: 16).write(to: snapshot.appendingPathComponent("model.safetensors"))
        try "not json".write(to: snapshot.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        XCTAssertFalse(CohereRuntime.snapshotInfo(repo: repo, hub: hub).complete, "unparseable config")

        let other = "mlx-community/cohere-transcribe-2.0-6bit"
        _ = try writeSnapshot(in: hub, repo: other, revision: "short", files: [:])
        XCTAssertFalse(CohereRuntime.snapshotInfo(repo: other, hub: hub).complete, "malformed revision")
    }

    func testSnapshotInfoIgnoresOtherRepos() throws {
        let hub = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: hub) }
        let snapshot = try writeSnapshot(
            in: hub,
            repo: "mlx-community/cohere-transcribe-2.0-nano-8bit",
            revision: String(repeating: "c", count: 40),
            files: ["config.json": "{}", "tokenizer.json": "{}"]
        )
        try validSafetensors(payload: 8).write(to: snapshot.appendingPathComponent("model.safetensors"))
        XCTAssertFalse(
            CohereRuntime.snapshotInfo(repo: "mlx-community/cohere-transcribe-2.0-8bit", hub: hub).complete
        )
    }

    func testHubFolderNameMatchesHuggingFaceLayout() {
        XCTAssertEqual(
            CohereRuntime.hubFolderName(forRepo: "mlx-community/cohere-transcribe-2.0-nano-8bit"),
            "models--mlx-community--cohere-transcribe-2.0-nano-8bit"
        )
    }

    // MARK: - Worker protocol plumbing

    func testLineReaderSplitsAcrossChunksAndFlushesTail() {
        let lock = NSLock()
        var lines: [String] = []
        let reader = CohereLineReader { line in
            lock.lock(); lines.append(line); lock.unlock()
        }
        reader.feed(Data("{\"a\":1}\n{\"b\"".utf8))
        reader.feed(Data(":2}\n\n{\"c\":3}".utf8))
        lock.lock(); XCTAssertEqual(lines, ["{\"a\":1}", "{\"b\":2}"]); lock.unlock()
        reader.flush()
        lock.lock(); XCTAssertEqual(lines.last, "{\"c\":3}"); lock.unlock()
    }

    func testReplyParsing() {
        let ok = CohereWorkerReply.parse(#"{"id": 3, "ok": true, "text": "hello"}"#)
        XCTAssertEqual(ok?.id, 3)
        XCTAssertEqual(ok?.ok, true)
        XCTAssertEqual(ok?.text, "hello")
        XCTAssertEqual(CohereWorkerReply.parse(#"{"event": "ready"}"#)?.event, "ready")
        XCTAssertNil(CohereWorkerReply.parse("not json"))
    }

    func testRequestEncodingOmitsNilFields() throws {
        let data = try JSONEncoder().encode(CohereWorkerRequest(id: 7, op: "ping"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["id"] as? Int, 7)
        XCTAssertEqual(object["op"] as? String, "ping")
        XCTAssertNil(object["audio"])
        XCTAssertNil(object["repo"])
    }

    // MARK: - cohere_worker.py against a stub mlx_audio

    /// Drives the real worker script end to end with a stub `mlx_audio` so the
    /// JSON protocol, language/mode normalisation and stdout hygiene are
    /// covered without MLX or model weights.
    func testWorkerScriptProtocolWithStubModel() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let stub = directory.appendingPathComponent("stub/mlx_audio/stt", isDirectory: true)
        try FileManager.default.createDirectory(at: stub, withIntermediateDirectories: true)
        try "".write(
            to: directory.appendingPathComponent("stub/mlx_audio/__init__.py"), atomically: true, encoding: .utf8)
        try """
        class _Result:
            def __init__(self, text):
                self.text = text

        class _Model:
            def generate(self, path, language=None, transcript_mode=None, **kwargs):
                return _Result("  " + str(language) + "|" + str(transcript_mode) + "  ")

        def load(repo):
            print("stray stdout from a library")  # must never reach the protocol channel
            return _Model()
        """.write(to: stub.appendingPathComponent("__init__.py"), atomically: true, encoding: .utf8)

        let audio = directory.appendingPathComponent("clip.wav")
        try Data(count: 64).write(to: audio)

        let requests = [
            #"{"id": 1, "op": "ping"}"#,
            #"{"id": 2, "op": "transcribe", "audio": "\#(audio.path)", "language": "en", "mode": "clean"}"#,
            #"{"id": 3, "op": "load", "repo": "stub/repo"}"#,
            #"{"id": 4, "op": "transcribe", "audio": "\#(audio.path)", "language": "en", "mode": "verbatim"}"#,
            #"{"id": 5, "op": "transcribe", "audio": "\#(audio.path)", "language": "xx", "mode": "bogus"}"#,
            #"{"id": 6, "op": "transcribe", "audio": "/does/not/exist.wav"}"#,
            #"{"id": 7, "op": "frobnicate"}"#,
            "this is not json",
            #"{"id": 8, "op": "unload"}"#,
            #"{"id": 9, "op": "transcribe", "audio": "\#(audio.path)"}"#,
        ]
        let output = try runWorker(
            arguments: ["serve"],
            stdin: requests.joined(separator: "\n") + "\n",
            pythonPath: directory.appendingPathComponent("stub").path
        )
        let replies = try output.split(separator: "\n").map { line -> [String: Any] in
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          "protocol line was not JSON: \(line)")
        }

        func reply(_ id: Int) -> [String: Any]? { replies.first { $0["id"] as? Int == id } }

        XCTAssertEqual(replies.first?["event"] as? String, "ready")
        XCTAssertEqual(reply(1)?["ok"] as? Bool, true)
        // Transcribe before load is an error, not a crash.
        XCTAssertEqual(reply(2)?["ok"] as? Bool, false)
        XCTAssertEqual(reply(3)?["ok"] as? Bool, true)
        XCTAssertEqual(reply(4)?["text"] as? String, "en|verbatim")
        // Unsupported language → auto; unknown mode → clean.
        XCTAssertEqual(reply(5)?["text"] as? String, "auto|clean")
        XCTAssertEqual(reply(6)?["ok"] as? Bool, false)
        XCTAssertEqual(reply(7)?["ok"] as? Bool, false)
        XCTAssertEqual(reply(8)?["ok"] as? Bool, true)
        // Unloaded → transcribe errors again.
        XCTAssertEqual(reply(9)?["ok"] as? Bool, false)
        XCTAssertTrue(replies.contains { $0["ok"] as? Bool == false && $0["id"] == nil }, "malformed line reported")
    }

    func testWorkerScriptWithoutMLXAudioReportsFatalAndExits() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = try runWorker(arguments: ["serve"], stdin: "", pythonPath: directory.path)
        let first = try XCTUnwrap(output.split(separator: "\n").first)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any])
        XCTAssertEqual(object["event"] as? String, "fatal")
        XCTAssertNotNil(object["error"] as? String)
    }

    func testWorkerScriptRejectsUnknownMode() throws {
        let process = try makeWorkerProcess(arguments: ["bogus"])
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 2)
    }

    // MARK: - Helpers

    private var workerScript: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // VoiceTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent("Resources/cohere_worker.py")
    }

    private func makeWorkerProcess(arguments: [String]) throws -> Process {
        XCTAssertTrue(FileManager.default.fileExists(atPath: workerScript.path), "missing \(workerScript.path)")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [workerScript.path] + arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        return process
    }

    /// Runs the worker with `pythonPath` first on sys.path (via a tiny runner
    /// so the script itself is exercised unmodified) and returns its stdout.
    private func runWorker(arguments: [String], stdin: String, pythonPath: String) throws -> String {
        let runner = """
        import runpy, sys
        sys.path.insert(0, sys.argv[1])
        sys.argv = [sys.argv[2]] + sys.argv[3:]
        runpy.run_path(sys.argv[0], run_name="__main__")
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", runner, pythonPath, workerScript.path] + arguments
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = Pipe()
        try process.run()
        stdinPipe.fileHandleForWriting.write(Data(stdin.utf8))
        try stdinPipe.fileHandleForWriting.close()
        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Weights integrity

    func testSafetensorsStructureCheckRejectsTruncatedAndPaddedFiles() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = validSafetensors(payload: 64)

        let file = dir.appendingPathComponent("w.safetensors")
        try good.write(to: file)
        XCTAssertTrue(CohereRuntime.safetensorsIsComplete(file))

        try good.prefix(good.count - 1).write(to: file)
        XCTAssertFalse(CohereRuntime.safetensorsIsComplete(file), "one byte short")

        try (good + Data([0])).write(to: file)
        XCTAssertFalse(CohereRuntime.safetensorsIsComplete(file), "trailing bytes")

        try Data(count: 1024).write(to: file)
        XCTAssertFalse(CohereRuntime.safetensorsIsComplete(file), "zeros are not a header")

        try Data(good.prefix(6)).write(to: file)
        XCTAssertFalse(CohereRuntime.safetensorsIsComplete(file), "shorter than the length prefix")
    }

    func testJSONObjectCompletenessCheckCatchesTruncation() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("tokenizer.json")
        try #"{"a": [1, 2, 3]}"#.appending("\n").write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(CohereRuntime.jsonObjectIsComplete(file))
        try #"{"a": [1, 2"#.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertFalse(CohereRuntime.jsonObjectIsComplete(file))
    }

    func testTruncatedWeightsDoNotCountAsReady() throws {
        let hub = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: hub) }
        let repo = "mlx-community/cohere-transcribe-2.0-nano-8bit"
        let snapshot = try writeSnapshot(in: hub, repo: repo, revision: String(repeating: "d", count: 40), files: [
            "config.json": #"{"model_type": "cohere_asr_v2"}"#,
            "tokenizer.json": "{}",
        ])
        let weights = snapshot.appendingPathComponent("model.safetensors")
        try validSafetensors(payload: 256).prefix(100).write(to: weights)
        XCTAssertFalse(CohereRuntime.snapshotInfo(repo: repo, hub: hub).complete)
        XCTAssertEqual(CohereRuntime.weightsHealth(repo: repo, hub: hub), .damaged)
    }

    func testWeightsHealthClassifiesAbsentIncompleteHealthyAndChecksumFailures() throws {
        let hub = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: hub) }
        let repo = "mlx-community/cohere-transcribe-2.0-nano-8bit"
        XCTAssertEqual(CohereRuntime.weightsHealth(repo: repo, hub: hub), .absent)

        let snapshot = try writeSnapshot(in: hub, repo: repo, revision: String(repeating: "e", count: 40), files: [
            "config.json": #"{"model_type": "cohere_asr_v2"}"#,
            "tokenizer.json": "{}",
        ])
        XCTAssertEqual(CohereRuntime.weightsHealth(repo: repo, hub: hub), .incomplete, "weights not downloaded yet")

        let weights = snapshot.appendingPathComponent("model.safetensors")
        let content = validSafetensors(payload: 128)
        try content.write(to: weights)
        XCTAssertEqual(CohereRuntime.weightsHealth(repo: repo, hub: hub), .healthy, "plain file, no blob name to check")

        // A Hugging Face LFS blob is named after its SHA-256; same size, wrong bytes must fail.
        let repoDir = hub.appendingPathComponent(CohereRuntime.hubFolderName(forRepo: repo), isDirectory: true)
        let blobs = repoDir.appendingPathComponent("blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        let honestName = try {
            let tmp = blobs.appendingPathComponent("tmp")
            try content.write(to: tmp)
            let name = try CohereRuntime.sha256Hex(of: tmp)
            try FileManager.default.removeItem(at: tmp)
            return name
        }()
        let blob = blobs.appendingPathComponent(honestName)
        try content.write(to: blob)
        try FileManager.default.removeItem(at: weights)
        try FileManager.default.createSymbolicLink(at: weights, withDestinationURL: blob)
        XCTAssertEqual(CohereRuntime.weightsHealth(repo: repo, hub: hub), .healthy)

        var flipped = content
        flipped[flipped.count - 1] ^= 0xFF  // same length, structurally valid, different bytes
        try flipped.write(to: blob)
        XCTAssertEqual(CohereRuntime.weightsHealth(repo: repo, hub: hub), .damaged)
    }

    // MARK: - Runtime layout and atomic upgrade

    func testInstalledRuntimesPreferThePinnedVersionAndIgnoreUnfinishedBuilds() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(CohereRuntime.installedRuntimes(in: root, preferring: "v2").isEmpty)

        let old = try makeRuntime(in: root, folder: "v1-aaaa", marker: "v1")
        XCTAssertEqual(CohereRuntime.installedRuntimes(in: root, preferring: "v2").map(\.directory.lastPathComponent), ["v1-aaaa"],
                       "an older runtime stays usable while no newer one exists")

        // A build that was interrupted before it wrote its marker is not a runtime.
        _ = try makeRuntime(in: root, folder: "v2-bbbb", marker: nil)
        XCTAssertEqual(CohereRuntime.installedRuntimes(in: root, preferring: "v2").count, 1)

        let current = try makeRuntime(in: root, folder: "v2-cccc", marker: "v2")
        let list = CohereRuntime.installedRuntimes(in: root, preferring: "v2")
        XCTAssertEqual(list.map(\.directory.lastPathComponent), ["v2-cccc", "v1-aaaa"])
        XCTAssertEqual(list.first?.version, "v2")

        CohereRuntime.removeUnfinishedBuilds(in: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("runtime/v2-bbbb").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.directory.path))

        CohereRuntime.sweepSuperseded(keeping: current, in: root)
        XCTAssertEqual(CohereRuntime.installedRuntimes(in: root, preferring: "v2").map(\.directory.lastPathComponent), ["v2-cccc"])
    }

    func testLegacyLayoutIsStillRecognisedAndSweptOnceSuperseded() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("venv/bin"), withIntermediateDirectories: true)
        let python = root.appendingPathComponent("venv/bin/python3")
        try "#!/bin/sh\n".write(to: python, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        try fm.createDirectory(at: root.appendingPathComponent("python"), withIntermediateDirectories: true)
        try "v1".write(to: root.appendingPathComponent(".installed-v1"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: root.appendingPathComponent("hub/models--x"), withIntermediateDirectories: true)

        let legacy = try XCTUnwrap(CohereRuntime.installedRuntimes(in: root, preferring: "v2").first)
        XCTAssertEqual(legacy.version, "v1")
        XCTAssertEqual(legacy.venvPython.standardizedFileURL, python.standardizedFileURL)

        let current = try makeRuntime(in: root, folder: "v2-dddd", marker: "v2")
        CohereRuntime.sweepSuperseded(keeping: current, in: root)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("venv").path))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("python").path))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(".installed-v1").path))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("hub/models--x").path),
                      "downloaded models are never part of a runtime sweep")
    }

    func testConcurrentRuntimeChecksShareOneImport() async {
        actor Counter {
            var imports = 0
            func increment() { imports += 1 }
        }
        let counter = Counter()
        let verifier = CohereRuntime.RuntimeVerifier()
        let health = CohereRuntime.RuntimeHealth()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<3 {
                group.addTask {
                    await verifier.run {
                        guard !health.isVerified("/fixture") else { return }
                        await counter.increment()
                        try? await Task.sleep(nanoseconds: 20_000_000)
                        health.markVerified("/fixture")
                    }
                    XCTAssertTrue(health.isVerified("/fixture"))
                }
            }
        }
        let count = await counter.imports
        XCTAssertEqual(count, 1)
        await verifier.run { await counter.increment() }
        let next = await counter.imports
        XCTAssertEqual(next, 2, "A later installation must be checkable")
    }

    func testRuntimeHealthMarksBrokenRuntimesAndForgetsThemWhenRebuilt() {
        let health = CohereRuntime.RuntimeHealth()
        XCTAssertTrue(health.brokenPaths.isEmpty)
        health.markBroken("/a")
        XCTAssertEqual(health.brokenPaths, ["/a"])
        health.markVerified("/a")
        XCTAssertTrue(health.brokenPaths.isEmpty)
        XCTAssertTrue(health.isVerified("/a"))
    }

    func testRuntimesAreNotRetiredWhileAnInstallOrDownloadUsesOne() throws {
        let health = CohereRuntime.RuntimeHealth()
        var ran = false
        health.beginUse()
        XCTAssertNil(health.runIfQuiet { ran = true })
        XCTAssertFalse(ran, "work must not run while something is using a runtime")
        health.endUse()
        XCTAssertNotNil(health.runIfQuiet { ran = true })
        XCTAssertTrue(ran)
        health.endUse()  // unbalanced end never goes negative
        XCTAssertFalse(health.isBusy)
    }

    func testSweepMovesVictimsAsideAndKeepsTheActiveRuntime() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try makeRuntime(in: root, folder: "v1-aaaa", marker: "v1")
        _ = try makeRuntime(in: root, folder: "v2-building", marker: nil)  // unfinished build of someone else
        let keep = try makeRuntime(in: root, folder: "v2-cccc", marker: "v2")
        CohereRuntime.sweepSuperseded(keeping: keep, in: root)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("runtime").path)
        XCTAssertEqual(remaining, ["v2-cccc"])
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".trash-") }
        XCTAssertTrue(leftovers.isEmpty, "the trash folder is removed after the sweep")
    }

    func testInstallModesSkipWorkOnlyWhenNothingNeedsDoing() {
        // In the test host nothing is installed, so every mode has work to do.
        XCTAssertTrue(CohereRuntime.needsInstall(.ifMissing))
        XCTAssertTrue(CohereRuntime.needsInstall(.ifStale))
        XCTAssertTrue(CohereRuntime.needsInstall(.force))
        XCTAssertEqual(CohereRuntime.engineStatus, .notInstalled)
    }

    // MARK: - Deleting the active model

    @MainActor
    func testDeletingTheActiveModelSwitchesToAnotherDownloadedOne() throws {
        let suite = "murmur.cohere.delete.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(LocalModel.cohereTranscribe2Nano.rawValue, forKey: "voice.settings.selectedLocalModel")
        let store = SettingsStore(defaults: defaults, apiKeyLookup: { _ in nil })
        XCTAssertEqual(store.selectedLocalModel, .cohereTranscribe2Nano)

        // Deleting a model that is not the active one never changes the selection.
        XCTAssertNil(store.switchAwayFromDeleted(.cohereTranscribe2, lookup: { _ in .appleSpeech }))
        XCTAssertEqual(store.selectedLocalModel, .cohereTranscribe2Nano)

        // The lookup receives the deleted model so it can be skipped.
        var asked: LocalModel?
        XCTAssertEqual(store.replacementIfDeleting(.cohereTranscribe2Nano, lookup: { asked = $0; return .parakeetTDT06BV3 }), .parakeetTDT06BV3)
        XCTAssertEqual(asked, .cohereTranscribe2Nano)

        XCTAssertEqual(store.switchAwayFromDeleted(.cohereTranscribe2Nano, lookup: { _ in .parakeetTDT06BV3 }), .parakeetTDT06BV3)
        XCTAssertEqual(store.selectedLocalModel, .parakeetTDT06BV3)
        XCTAssertEqual(defaults.string(forKey: "voice.settings.selectedLocalModel"), LocalModel.parakeetTDT06BV3.rawValue)
    }

    @MainActor
    func testDeletingTheOnlyDownloadedModelPersistsBuiltInAppleSpeech() throws {
        let suite = "murmur.cohere.delete-last.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = LocalModel.cohereTranscribe2Nano
        defaults.set(model.rawValue, forKey: "voice.settings.selectedLocalModel")
        let store = SettingsStore(defaults: defaults, apiKeyLookup: { _ in nil })

        XCTAssertEqual(store.replacementIfDeleting(model, lookup: { _ in nil }), .appleSpeech)
        XCTAssertEqual(store.switchAwayFromDeleted(model, lookup: { _ in nil }), .appleSpeech)
        XCTAssertEqual(store.selectedLocalModel, .appleSpeech)
        XCTAssertFalse(store.useCloudEngine)

        let relaunched = SettingsStore(defaults: defaults, apiKeyLookup: { _ in nil })
        XCTAssertEqual(relaunched.selectedLocalModel, .appleSpeech)
    }

    // MARK: - Fixtures

    /// A minimal, structurally valid `.safetensors` file with one tensor.
    private func validSafetensors(payload: Int) -> Data {
        let header = #"{"w":{"dtype":"U8","shape":[\#(payload)],"data_offsets":[0,\#(payload)]}}"#
        let headerData = Data(header.utf8)
        var length = UInt64(headerData.count).littleEndian
        var data = Data(bytes: &length, count: 8)
        data.append(headerData)
        data.append(Data(repeating: 7, count: payload))
        return data
    }

    @discardableResult
    private func makeRuntime(in root: URL, folder: String, marker: String?) throws -> CohereRuntime.InstalledRuntime {
        let fm = FileManager.default
        let directory = root.appendingPathComponent("runtime/\(folder)", isDirectory: true)
        let runtime = CohereRuntime.InstalledRuntime(directory: directory, version: marker ?? "")
        try fm.createDirectory(at: runtime.venvDirectory.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: runtime.venvPython, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runtime.venvPython.path)
        if let marker {
            try marker.write(to: runtime.markerFile, atomically: true, encoding: .utf8)
        }
        return runtime
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("murmur-cohere-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func writeSnapshot(in hub: URL, repo: String, revision: String, files: [String: String]) throws -> URL {
        let repoDir = hub.appendingPathComponent(CohereRuntime.hubFolderName(forRepo: repo), isDirectory: true)
        let refs = repoDir.appendingPathComponent("refs", isDirectory: true)
        let snapshot = repoDir.appendingPathComponent("snapshots/\(revision)", isDirectory: true)
        try FileManager.default.createDirectory(at: refs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try revision.write(to: refs.appendingPathComponent("main"), atomically: true, encoding: .utf8)
        for (name, contents) in files {
            try contents.write(to: snapshot.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        return snapshot
    }
}
