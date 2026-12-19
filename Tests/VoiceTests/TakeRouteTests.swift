import Foundation
import XCTest
@testable import Voice

/// Audit batch 2 (H4): a take goes where it was headed when recording
/// started, whatever Settings says by the time it is transcribed.
final class TakeRouteTests: XCTestCase {

    // MARK: Fixtures

    private final class Counter {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private struct CountingCloud: CloudTranscriptionService {
        let counter: Counter
        func transcribe(audioURL: URL, apiKey: String, model: CloudModel, language: String) async throws -> String {
            counter.increment()
            throw URLError(.notConnectedToInternet)
        }
    }

    private struct LocalStub: ASREngine {
        let counter: Counter
        let id = "local-stub"
        let displayName = "Local stub"
        func transcribe(audioURL: URL) async throws -> String {
            counter.increment()
            return ""
        }
    }

    /// Runs one take whose recorded route is `recorded` while the selector
    /// has since switched to `liveCloud`. Returns (cloud calls, local calls).
    @MainActor
    private func run(recorded: TakeRoute?, liveCloud: CloudModel?, explicit: TakeRoute? = nil) -> (Int, Int) {
        let selector = ASREngineSelector()
        selector.providerHealth = ProviderHealthStore(postsNotifications: false)
        selector.apiKeyProvider = { _ in "dummy-test-key" }
        let cloud = Counter(), local = Counter()
        let pipeline = selector.pipeline
        pipeline.cloudServiceProvider = { _ in CountingCloud(counter: cloud) }
        pipeline.localEngineProvider = { LocalStub(counter: local) }
        pipeline.onTranscriptionLogged = { _, _, _, _, _, _ in }
        pipeline.onFailure = { _ in }

        let token = pipeline.test_holdSnapshot(.unknown)
        if let recorded { pipeline.rememberTakeRoute(recorded, for: token) }
        // Settings changes while the take is still processing.
        selector.cloudModel = liveCloud

        let done = expectation(description: "pipeline finished")
        pipeline.transcribeAndLog(
            audioURL: URL(fileURLWithPath: "/unused-stub-audio.caf"), audioIsTemporary: true,
            sessionHeldToken: explicit == nil ? token : nil, route: explicit
        ) { _ in done.fulfill() }
        wait(for: [done], timeout: 5)
        if recorded != nil, explicit == nil {
            XCTAssertNil(pipeline.test_takeRoutes[token], "a take's route is consumed once")
        }
        return (cloud.count, local.count)
    }

    // MARK: Pipeline

    @MainActor
    func testLocalTakeIsNotUploadedAfterSwitchingToCloud() {
        let (cloud, local) = run(recorded: .thisMac(.parakeetTDT06BV3), liveCloud: .elevenLabsScribeV2Realtime)
        XCTAssertEqual(cloud, 0, "audio recorded for this Mac went to a cloud provider")
        XCTAssertEqual(local, 1)
    }

    @MainActor
    func testCloudTakeStaysOnItsProviderAfterSwitchingToLocal() {
        let recorded = TakeRoute(route: .cloud, cloudModel: .elevenLabsScribeV2Realtime, server: nil,
                                 fallbackToLocal: true, localModel: .parakeetTDT06BV3)
        let (cloud, local) = run(recorded: recorded, liveCloud: nil)
        XCTAssertEqual(cloud, 1)
        XCTAssertEqual(local, 1, "a failed cloud take recovers on this Mac")
    }

    @MainActor
    func testUnrecordedTakeUsesTheCurrentRoute() {
        let (cloud, _) = run(recorded: nil, liveCloud: .elevenLabsScribeV2Realtime)
        XCTAssertEqual(cloud, 1)
    }

    @MainActor
    func testHistoryMenuReadsSavedCredentialsOnlyOnRetryAndRejectsChangedDestinations() throws {
        let suite = "HistoryRetryChoice.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("first.local:8790", forKey: SelfHostedConnection.addressKey)
        let selector = ASREngineSelector()
        let reads = Counter()
        var address = "first.local:8790"
        selector.savedSelfHostedConfig = {
            reads.increment()
            return SelfHostedConfig.parse(address: address, token: "fixture")
        }
        let engineID = "server:fixture"
        let choices = HistoryRetryChoice.options(engineID: engineID, selector: selector, defaults: defaults)
        XCTAssertEqual(choices.count, 2)
        let first = try XCTUnwrap(choices.first)
        XCTAssertTrue(first.title(serverName: "Studio").contains("Studio"))
        XCTAssertEqual(reads.count, 0)
        XCTAssertEqual(first.resolve(engineID: engineID, selector: selector)?.server?.token, "fixture")
        XCTAssertEqual(reads.count, 1)
        address = "other.local:8790"
        XCTAssertNil(first.resolve(engineID: engineID, selector: selector))
        selector.cloudModel = .xaiGrokSTT
        XCTAssertNil(choices.last?.resolve(engineID: engineID, selector: selector))
    }

    @MainActor
    func testHistoryRetryUsesTheRouteItIsGiven() {
        let (cloud, local) = run(recorded: nil, liveCloud: .elevenLabsScribeV2Realtime,
                                 explicit: .thisMac(.parakeetTDT06BV3))
        XCTAssertEqual(cloud, 0)
        XCTAssertEqual(local, 1)
    }

    @MainActor
    func testCurrentRouteFollowsTheSelector() {
        let selector = ASREngineSelector()
        selector.selectedModel = .parakeetTDT06BV3
        XCTAssertEqual(selector.currentTakeRoute(), .thisMac(.parakeetTDT06BV3))
        let server = SelfHostedConfig.parse(address: "mini.local:8790", token: "t")!
        selector.selfHostedConfig = server
        XCTAssertEqual(selector.currentTakeRoute().route, .myMac)
        XCTAssertEqual(selector.currentTakeRoute().server, server)
        selector.selfHostedConfig = nil
        selector.cloudModel = .xaiGrokSTT
        XCTAssertEqual(selector.currentTakeRoute().route, .cloud)
        XCTAssertEqual(selector.currentTakeRoute().cloudModel, .xaiGrokSTT)
    }

    @MainActor
    func testTakeRouteCacheIsCapped() {
        let pipeline = ASREngineSelector().pipeline
        for token in UInt64(1)...40 { pipeline.rememberTakeRoute(.thisMac(.parakeetTDT06BV3), for: token) }
        XCTAssertLessThanOrEqual(pipeline.test_takeRoutes.count, 16)
        XCTAssertNotNil(pipeline.test_takeRoutes[40])
    }

    /// Taps, cancels and delivered streams end with a token-scoped clear and
    /// never reach batch transcription, so the clear must drop the route.
    @MainActor
    func testEndedTakeDropsItsRoute() {
        let pipeline = ASREngineSelector().pipeline
        pipeline.rememberTakeRoute(.thisMac(.parakeetTDT06BV3), for: 7)
        pipeline.rememberTakeRoute(.thisMac(.parakeetTDT06BV3), for: 8)
        pipeline.clearHeldCaretSnapshot(matching: 7)
        XCTAssertNil(pipeline.test_takeRoutes[7])
        XCTAssertNotNil(pipeline.test_takeRoutes[8], "other takes keep their routes")
    }

    // MARK: History "as before"

    private func recorded(_ id: String, server: SelfHostedConfig? = nil, preferred: CloudModel? = nil) -> TakeRoute {
        TakeRoute.recorded(engineID: id, localModel: .parakeetTDT06BV3, savedServer: { server },
                           fallbackToLocal: true, preferredCloudModel: preferred)
    }

    func testRecordedRouteFromHistoryEngineID() {
        XCTAssertEqual(recorded("cloud:xai").cloudModel, .xaiGrokSTT)
        XCTAssertEqual(recorded("cloud:xai-streaming").cloudModel, .xaiGrokSTT)
        XCTAssertEqual(recorded("cloud:elevenlabs-streaming").cloudModel, .elevenLabsScribeV2Realtime)
        XCTAssertEqual(recorded("cloud:elevenLabs").route, .cloud)
        XCTAssertEqual(recorded("cloud:nonsense"), .thisMac(.parakeetTDT06BV3))
        // A take that fell back to this Mac stored the local id: retry stays here.
        XCTAssertEqual(recorded("whisperKit-base"), .thisMac(.parakeetTDT06BV3))
        // Whisper was removed: its old History tags retry on today's local model.
        XCTAssertEqual(recorded("whisperKit:openai_whisper-large-v3_turbo"), .thisMac(.parakeetTDT06BV3))
        XCTAssertEqual(recorded("whisperKit:streaming"), .thisMac(.parakeetTDT06BV3))
        XCTAssertEqual(recorded("file"), .thisMac(.parakeetTDT06BV3))
        // Server takes go back to the saved server, or this Mac without one.
        let server = SelfHostedConfig.parse(address: "mini.local:8790", token: "t")!
        XCTAssertEqual(recorded("server:cohere", server: server).server, server)
        XCTAssertEqual(recorded("server:cohere"), .thisMac(.parakeetTDT06BV3))
    }

    func testRetryMenuWording() {
        let local = TakeRoute.thisMac(.parakeetTDT06BV3)
        XCTAssertEqual(local.retryTitle(asBefore: true, serverName: nil), "Retry on this Mac (as before)")
        let cloud = TakeRoute(route: .cloud, cloudModel: .xaiGrokSTT, server: nil, fallbackToLocal: true, localModel: .parakeetTDT06BV3)
        XCTAssertEqual(cloud.retryTitle(asBefore: false, serverName: nil), "Retry with xAI · audio leaves this Mac")
        XCTAssertFalse(local.sameDestination(as: cloud))
        XCTAssertTrue(local.sameDestination(as: .thisMac(.cohereTranscribe2)))
    }
}
