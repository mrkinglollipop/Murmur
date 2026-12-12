import XCTest
@testable import Voice

/// Drives the real Swift worker host and the real `cohere_worker.py` against a
/// stub `mlx_audio`, so queueing, timeouts, cancellation and model switches
/// are tested end to end without MLX or model weights.
///
/// The stub's decode reads the audio file name: `slow-*` takes 1.5 s,
/// `hang-*` takes 30 s, anything else returns at once. It answers
/// `<repo>:<file name>`, so each reply shows which model decoded it.
final class CohereWorkerQueueTests: XCTestCase {
    private var directory: URL!
    private var launches: LaunchCounter!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("murmur-cohere-queue-\(UUID().uuidString)", isDirectory: true)
        let stub = directory.appendingPathComponent("stub/mlx_audio/stt", isDirectory: true)
        try FileManager.default.createDirectory(at: stub, withIntermediateDirectories: true)
        try "".write(
            to: directory.appendingPathComponent("stub/mlx_audio/__init__.py"), atomically: true, encoding: .utf8)
        try """
        import os, time

        class _Result:
            def __init__(self, text):
                self.text = text

        class _Model:
            def __init__(self, repo):
                self.repo = repo

            def generate(self, path, language=None, transcript_mode=None, **kwargs):
                name = os.path.basename(str(path))
                if name.startswith("hang-"):
                    time.sleep(30)
                elif name.startswith("slow-"):
                    time.sleep(1.5)
                return _Result(self.repo + ":" + name)

        def load(repo):
            return _Model(repo)
        """.write(to: stub.appendingPathComponent("__init__.py"), atomically: true, encoding: .utf8)
        launches = LaunchCounter()
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Tests

    func testTimedOutDecodeFailsOnlyItselfAndTheQueueCarriesOn() async throws {
        let worker = makeWorker(decodeTimeout: 1.0)
        let hang = try audio("hang-1")
        let next = try audio("next-1")

        let stuck = Task { try await worker.transcribe(repo: "a", audioURL: hang, language: "en", mode: "clean") }
        try await waitFor(worker) { $0.decoding }
        let behind = Task { try await worker.transcribe(repo: "a", audioURL: next, language: "en", mode: "clean") }
        try await waitFor(worker) { $0.queued == 1 }

        do {
            _ = try await stuck.value
            XCTFail("the hung decode should time out")
        } catch let error as CohereError {
            guard case .workerError = error else { return XCTFail("unexpected \(error)") }
        }
        let text = try await behind.value
        XCTAssertEqual(text, "a:next-1.wav", "the queued request survives the restart")
        XCTAssertEqual(launches.count, 2, "one restart, for the hung request only")
        await worker.shutdown()
    }

    func testCancellingAQueuedRequestDoesNotTouchTheRunningOne() async throws {
        let worker = makeWorker()
        let slow = try audio("slow-1")
        let queued = try audio("queued-1")

        let running = Task { try await worker.transcribe(repo: "a", audioURL: slow, language: "en", mode: "clean") }
        try await waitFor(worker) { $0.running }
        let waiting = Task { try await worker.transcribe(repo: "a", audioURL: queued, language: "en", mode: "clean") }
        try await waitFor(worker) { $0.queued == 1 }
        waiting.cancel()

        do {
            _ = try await waiting.value
            XCTFail("a cancelled request should throw")
        } catch is CancellationError {}
        let text = try await running.value
        XCTAssertEqual(text, "a:slow-1.wav")
        XCTAssertEqual(launches.count, 1, "cancelling a queued request must not restart the worker")
        await worker.shutdown()
    }

    func testCancellingTheRunningDecodeRestartsForItselfOnly() async throws {
        let worker = makeWorker()
        let hang = try audio("hang-2")
        let next = try audio("next-2")

        let running = Task { try await worker.transcribe(repo: "a", audioURL: hang, language: "en", mode: "clean") }
        // A cancel during the model load lets the load finish; this test is
        // about cancelling the decode itself.
        try await waitFor(worker) { $0.decoding }
        let behind = Task { try await worker.transcribe(repo: "a", audioURL: next, language: "en", mode: "clean") }
        try await waitFor(worker) { $0.queued == 1 }
        running.cancel()

        do {
            _ = try await running.value
            XCTFail("a cancelled request should throw")
        } catch is CancellationError {}
        let text = try await behind.value
        XCTAssertEqual(text, "a:next-2.wav")
        XCTAssertEqual(launches.count, 2)
        await worker.shutdown()
    }

    func testDecodeBudgetIgnoresTimeSpentWaitingInTheQueue() async throws {
        let worker = makeWorker()
        let slow = try audio("slow-3")
        let quick = try audio("quick-3")

        let first = Task { try await worker.transcribe(repo: "a", audioURL: slow, language: "en", mode: "clean") }
        try await waitFor(worker) { $0.running }
        // Waits ~1.5 s behind `first`, three times its own budget.
        let second = Task {
            try await worker.transcribe(
                repo: "a", audioURL: quick, language: "en", mode: "clean",
                decodeBudget: 0.5, budgetError: { BudgetSpent() }
            )
        }
        let firstText = try await first.value
        let secondText = try await second.value
        XCTAssertEqual(firstText, "a:slow-3.wav")
        XCTAssertEqual(secondText, "a:quick-3.wav")
        XCTAssertEqual(launches.count, 1)
        await worker.shutdown()
    }

    func testBudgetOverrunThrowsTheCallersErrorAndSparesTheQueue() async throws {
        let worker = makeWorker()
        let slow = try audio("slow-4")
        let next = try audio("next-4")

        let overrun = Task {
            try await worker.transcribe(
                repo: "a", audioURL: slow, language: "en", mode: "clean",
                decodeBudget: 0.3, budgetError: { BudgetSpent() }
            )
        }
        try await waitFor(worker) { $0.running }
        let behind = Task { try await worker.transcribe(repo: "a", audioURL: next, language: "en", mode: "clean") }

        do {
            _ = try await overrun.value
            XCTFail("the decode should run past its budget")
        } catch is BudgetSpent {}
        let text = try await behind.value
        XCTAssertEqual(text, "a:next-4.wav")
        await worker.shutdown()
    }

    func testInterleavedModelSwitchesDecodeWithTheRequestedModel() async throws {
        let worker = makeWorker()
        let one = try audio("slow-5")
        let two = try audio("two-5")
        let three = try audio("three-5")

        let a1 = Task { try await worker.transcribe(repo: "model-a", audioURL: one, language: "en", mode: "clean") }
        try await waitFor(worker) { $0.running }
        async let b = worker.transcribe(repo: "model-b", audioURL: two, language: "en", mode: "clean")
        async let a2 = worker.transcribe(repo: "model-a", audioURL: three, language: "en", mode: "clean")
        let results = try await (a1.value, b, a2)

        XCTAssertEqual(results.0, "model-a:slow-5.wav")
        XCTAssertEqual(results.1, "model-b:two-5.wav")
        XCTAssertEqual(results.2, "model-a:three-5.wav")
        XCTAssertEqual(launches.count, 1, "a model switch reloads in place")
        await worker.shutdown()
    }

    func testShutdownIfIdleRefusesWhileARequestWaits() async throws {
        let worker = makeWorker()
        let slow = try audio("slow-6")
        let running = Task { try await worker.transcribe(repo: "a", audioURL: slow, language: "en", mode: "clean") }
        try await waitFor(worker) { $0.running }
        let stopped = await worker.shutdownIfIdle()
        XCTAssertFalse(stopped)
        _ = try await running.value
        let stoppedNow = await worker.shutdownIfIdle()
        XCTAssertTrue(stoppedNow)
    }

    func testTerminateForAppExitStopsABusyWorkerAtOnce() async throws {
        let worker = makeWorker()
        let hang = try audio("hang-7")
        let running = Task { try await worker.transcribe(repo: "a", audioURL: hang, language: "en", mode: "clean") }
        try await waitFor(worker) { $0.decoding && $0.pid != nil }
        let state = await worker.test_state()
        let pid = try XCTUnwrap(state.pid)

        worker.terminateForAppExit()

        XCTAssertTrue(kill(pid, 0) != 0 || isZombie(pid), "the worker process is gone when quit returns")
        // The killed request's automatic retry must not start a new worker.
        do {
            _ = try await running.value
            XCTFail("the request should fail once Murmur is quitting")
        } catch let error as CohereError {
            guard case .workerLaunchFailed = error else { return XCTFail("unexpected \(error)") }
        }
        XCTAssertEqual(launches.count, 1, "no worker launches after quit")
        let after = await worker.test_state()
        XCTAssertNil(after.pid)
    }

    // MARK: - Helpers

    private struct BudgetSpent: Error {}

    private func makeWorker(decodeTimeout: TimeInterval = 30) -> CohereWorker {
        let runner = """
        import runpy, sys
        sys.path.insert(0, sys.argv[1])
        sys.argv = [sys.argv[2]] + sys.argv[3:]
        runpy.run_path(sys.argv[0], run_name="__main__")
        """
        let stubPath = directory.appendingPathComponent("stub").path
        let script = workerScript.path
        let counter = launches!
        return CohereWorker(
            launcher: {
                counter.increment()
                return CohereWorker.Launch(
                    executable: URL(fileURLWithPath: "/usr/bin/python3"),
                    arguments: ["-c", runner, stubPath, script, "serve"],
                    environment: nil
                )
            },
            loadTimeout: 30,
            decodeTimeout: decodeTimeout,
            idleSeconds: 60
        )
    }

    private var workerScript: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // VoiceTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent("Resources/cohere_worker.py")
    }

    private func audio(_ name: String) throws -> URL {
        let url = directory.appendingPathComponent("\(name).wav")
        try Data(count: 64).write(to: url)
        return url
    }

    private func waitFor(
        _ worker: CohereWorker,
        timeout: TimeInterval = 10,
        _ condition: @escaping ((running: Bool, decoding: Bool, queued: Int, pid: Int32?)) -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition(await worker.test_state()) { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("worker never reached the expected state")
    }

    /// A killed child stays a zombie until Foundation reaps it; that counts as gone.
    private func isZombie(_ pid: Int32) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return true }
        return Int32(info.kp_proc.p_stat) == SZOMB
    }
}

final class LaunchCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func increment() { lock.lock(); value += 1; lock.unlock() }
}
