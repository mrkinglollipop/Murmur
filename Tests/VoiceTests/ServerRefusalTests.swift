import Foundation
import XCTest
@testable import Voice

/// Answers each request with the status scripted for its path (default 200
/// `{"text":"from server"}`); `fail` makes every request unreachable.
private final class RefusalURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var statuses: [String: Int] = [:]
    private static var fail = false

    static func script(_ statuses: [String: Int], unreachable: Bool = false) {
        lock.lock(); self.statuses = statuses; fail = unreachable; lock.unlock()
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RefusalURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let unreachable = Self.fail
        let status = Self.statuses.first { request.url?.path.hasSuffix($0.key) == true }?.value ?? 200
        Self.lock.unlock()
        if unreachable {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let body = status == 200 ? #"{"text":"from server"}"# : #"{"detail":"not paired"}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// The 2026-12 MacBook Pro / mini 2 case: an Advanced (Terminal server)
/// token saved for an address that later became a Murmur app's Share this
/// Mac. Every dictation got HTTP 401 and quietly ran locally while Settings
/// said "Dictating with <Mac>". A refusal must now show everywhere and stay
/// shown until the server accepts this Mac again.
final class ServerRefusalTests: XCTestCase {
    private struct LocalStub: ASREngine {
        let id = "cohere-nano"
        let displayName = "Local"
        func transcribe(audioURL: URL) async throws -> String { "from this Mac" }
    }

    private var defaults: UserDefaults!
    private var suite = ""
    private var audio: URL!

    override func setUp() {
        super.setUp()
        suite = "ServerRefusalTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        audio = FileManager.default.temporaryDirectory.appendingPathComponent("refusal-\(UUID().uuidString).wav")
        try? SilentWAV.data().write(to: audio)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: audio)
        super.tearDown()
    }

    /// A Terminal-server token, not a pairing: what the MacBook Pro held.
    private var legacyConfig: SelfHostedConfig {
        SelfHostedConfig.parse(address: "mini.local:8790", token: "0123456789abcdef0123456789abcdef")!
    }

    private func engine(fallback: Bool) -> SelfHostedEngine {
        SelfHostedEngine(config: legacyConfig, language: "en", removeFillers: false,
                         fallback: fallback ? { LocalStub() } : nil,
                         session: RefusalURLProtocol.session(), defaults: defaults)
    }

    func testRefusedDictationFallsBackAndIsRemembered() async throws {
        XCTAssertFalse(legacyConfig.pairedWithApp)
        RefusalURLProtocol.script(["v1/audio/transcriptions": 401])
        let fellBack = expectation(forNotification: .murmurServerFellBack, object: nil) { note in
            note.userInfo?[Notification.fellBackNeedsRepairKey] as? Bool == true
        }
        let e = engine(fallback: true)
        let text = try await e.transcribe(audioURL: audio)
        XCTAssertEqual(text, "from this Mac")
        XCTAssertEqual(e.id, "cohere-nano", "History must record that this Mac did the work")
        XCTAssertTrue(SelfHostedConnection.isRefused(defaults))
        await fulfillment(of: [fellBack], timeout: 1)
    }

    func testRefusalWithoutFallbackStillRemembered() async {
        RefusalURLProtocol.script(["v1/audio/transcriptions": 401])
        do {
            _ = try await engine(fallback: false).transcribe(audioURL: audio)
            XCTFail("401 without fallback must fail")
        } catch {
            XCTAssertEqual((error as? SelfHostedError)?.refused, true)
        }
        XCTAssertTrue(SelfHostedConnection.isRefused(defaults))
    }

    func testUnreachableIsNotARefusal() async throws {
        RefusalURLProtocol.script([:], unreachable: true)
        let fellBack = expectation(forNotification: .murmurServerFellBack, object: nil) { note in
            note.userInfo?[Notification.fellBackNeedsRepairKey] as? Bool == false
        }
        _ = try await engine(fallback: true).transcribe(audioURL: audio)
        XCTAssertFalse(SelfHostedConnection.isRefused(defaults))
        await fulfillment(of: [fellBack], timeout: 1)
    }

    func testServerAnswerClearsRefusal() async throws {
        SelfHostedConnection.noteRefused(defaults)
        RefusalURLProtocol.script([:])
        let text = try await engine(fallback: true).transcribe(audioURL: audio)
        XCTAssertEqual(text, "from server")
        XCTAssertFalse(SelfHostedConnection.isRefused(defaults))
    }

    @MainActor
    func testCheckConnectionNamesAnUnpairedTokenAndRemembersIt() async {
        RefusalURLProtocol.script(["v1/check": 401])
        var last: [DiagnosisStep] = []
        await ServerDiagnosis.run(config: legacyConfig, serverName: "Mini",
                                  session: RefusalURLProtocol.session(), defaults: defaults) { last = $0 }
        XCTAssertEqual(last[3].state, .failed(.notAccepted("Mini")))
        XCTAssertTrue(SelfHostedConnection.isRefused(defaults))
    }

    @MainActor
    func testCheckConnectionPassingClearsRefusal() async {
        SelfHostedConnection.noteRefused(defaults)
        RefusalURLProtocol.script([:])
        await ServerDiagnosis.run(config: legacyConfig, serverName: "Mini",
                                  session: RefusalURLProtocol.session(), defaults: defaults) { _ in }
        XCTAssertFalse(SelfHostedConnection.isRefused(defaults))
    }

    func testRouteStatusSaysTheServerIsntAcceptingThisMac() {
        let status = EngineRouteStatus.make(.init(
            route: .myMac, localModelName: "Cohere Nano", serverName: "Mini",
            serverRefused: true, cloudProviderName: "Groq", cloudKeyPresent: false))
        XCTAssertEqual(status.tone, .caution)
        XCTAssertEqual(status.lead, "Mini isn't accepting this Mac.")
        XCTAssertEqual(status.menuLine, "Engine: this Mac · Mini needs pairing")
        XCTAssertTrue(status.detail.contains("Cohere Nano"))

        let noFallback = EngineRouteStatus.make(.init(
            route: .myMac, localModelName: "Cohere Nano", serverName: "Mini", serverRefused: true,
            serverFallbackToLocal: false, cloudProviderName: "Groq", cloudKeyPresent: false))
        XCTAssertTrue(noFallback.detail.hasSuffix("dictation fails."))
    }

    func testMenuLineSurvivesRelaunchOnlyWhileTheServerIsTheRoute() {
        XCTAssertNil(AppDelegate.launchServerMenuTitle(defaults))
        defaults.set("http://mini.local:8790", forKey: SelfHostedConnection.addressKey)
        defaults.set(true, forKey: SelfHostedConnection.useKey)
        XCTAssertNil(AppDelegate.launchServerMenuTitle(defaults))
        SelfHostedConnection.noteRefused(defaults)
        XCTAssertEqual(AppDelegate.launchServerMenuTitle(defaults), AppDelegate.serverRepairMenuLine)
        defaults.set(true, forKey: EngineRouteStore.legacyCloudKey)
        XCTAssertNil(AppDelegate.launchServerMenuTitle(defaults), "Cloud is the route: the server isn't used")
    }

    func testRefusalChangePostsOnlyWhenItFlips() {
        final class Count: @unchecked Sendable { var value = 0 }
        let posts = Count()
        let token = NotificationCenter.default.addObserver(
            forName: .murmurServerRefusalChanged, object: defaults, queue: nil) { _ in posts.value += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        SelfHostedConnection.noteRefused(defaults)
        SelfHostedConnection.noteRefused(defaults)
        XCTAssertEqual(posts.value, 1)
        SelfHostedConnection.clearRefused(defaults)
        SelfHostedConnection.clearRefused(defaults)
        XCTAssertEqual(posts.value, 2)
    }

    func testRefusalWithoutFallbackStillTellsTheMenuAndCard() async {
        RefusalURLProtocol.script(["v1/audio/transcriptions": 401])
        let changed = expectation(forNotification: .murmurServerRefusalChanged, object: defaults)
        _ = try? await engine(fallback: false).transcribe(audioURL: audio)
        await fulfillment(of: [changed], timeout: 1)
    }

    func testMenuLineFollowsTheRefusalBothWays() {
        defaults.set("http://mini.local:8790", forKey: SelfHostedConnection.addressKey)
        defaults.set(true, forKey: SelfHostedConnection.useKey)
        SelfHostedConnection.noteRefused(defaults)
        XCTAssertEqual(AppDelegate.refusalMenuTitle(current: nil, defaults: defaults), AppDelegate.serverRepairMenuLine)
        SelfHostedConnection.clearRefused(defaults)
        XCTAssertNil(AppDelegate.refusalMenuTitle(current: AppDelegate.serverRepairMenuLine, defaults: defaults))
        XCTAssertEqual(AppDelegate.refusalMenuTitle(current: AppDelegate.serverFallbackMenuLine, defaults: defaults),
                       AppDelegate.serverFallbackMenuLine, "an unreachable line isn't the refusal's to clear")
    }

    @MainActor
    func testCancelledCheckWritesNothing() async {
        RefusalURLProtocol.script(["v1/check": 401])
        let d = defaults!
        let config = legacyConfig
        let run = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await ServerDiagnosis.run(config: config, serverName: "Mini",
                                      session: RefusalURLProtocol.session(), defaults: d) { _ in }
        }
        await run.value
        XCTAssertFalse(SelfHostedConnection.isRefused(d))
    }

    func testHUDSaysNeedsPairingNotUnreachable() {
        XCTAssertEqual(RecordingHUD.successCaption(correctionCount: 0, usedLocalFallback: true, needsPairing: true),
                       RecordingHUD.pairingFallbackCaption)
        XCTAssertEqual(RecordingHUD.successCaption(correctionCount: 0, usedLocalFallback: true),
                       RecordingHUD.localFallbackCaption)
        XCTAssertEqual(RecordingHUD.successAnnouncement(correctionCount: 0, usedLocalFallback: true, needsPairing: true),
                       "Dictation complete. " + RecordingHUD.pairingFallbackAnnouncement)
    }

    func testServerCardNeverCallsATokenPairedOrARefusalDictating() {
        XCTAssertEqual(ServerCardCopy.headline(name: "Mini", enabled: true, underCloud: false),
                       "Dictating with Mini")
        XCTAssertEqual(ServerCardCopy.headline(name: "Mini", enabled: true, underCloud: false, needsPairing: true),
                       "Mini isn't taking this Mac's dictation")
        XCTAssertEqual(ServerCardCopy.headline(name: "Mini", enabled: false, underCloud: false, paired: false),
                       "Mini is saved but turned off")
        XCTAssertEqual(ServerCardCopy.headline(name: "Mini", enabled: true, underCloud: true, paired: false),
                       "Mini is saved")
        XCTAssertTrue(ServerCardCopy.pairingNeededDetail(name: "Mini", keyUnreadable: false, fallback: true)
            .contains("turned down"))
    }
}
