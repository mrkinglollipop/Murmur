import Foundation
import XCTest
@testable import Voice

/// Audit batch 2 (H3): one derivation of where dictation goes, shared by the
/// pipeline and every status line.
final class EngineRouteTests: XCTestCase {
    private func suite() -> UserDefaults {
        UserDefaults(suiteName: "EngineRouteTests.\(UUID().uuidString)")!
    }

    private func serverDefaults(cloud: Bool) -> UserDefaults {
        let d = suite()
        d.set(true, forKey: SelfHostedConnection.useKey)
        d.set("http://mini.local:8790", forKey: SelfHostedConnection.addressKey)
        d.set(cloud, forKey: EngineRouteStore.legacyCloudKey)
        return d
    }

    // MARK: Route

    func testCloudOutranksTheServerSwitch() {
        XCTAssertEqual(EngineRouteStore.route(useCloud: true, serverOn: true), .cloud)
        XCTAssertEqual(EngineRouteStore.route(useCloud: true, serverOn: false), .cloud)
        XCTAssertEqual(EngineRouteStore.route(useCloud: false, serverOn: true), .myMac)
        XCTAssertEqual(EngineRouteStore.route(useCloud: false, serverOn: false), .thisMac)
        XCTAssertEqual(EngineRouteStore.route(suite()), .thisMac)
    }

    /// The pipeline reads the server only through `current`, so under Cloud
    /// it has no server config and a failed cloud request falls back to this
    /// Mac, which is what every status line says.
    func testServerConfigOnlyOnLocal() {
        XCTAssertNil(SelfHostedConnection.current(defaults: serverDefaults(cloud: true), readToken: { _ in "t" }))
        XCTAssertNotNil(SelfHostedConnection.current(defaults: serverDefaults(cloud: false), readToken: { _ in "t" }))
        // Status text still sees the saved server under Cloud.
        XCTAssertNotNil(SelfHostedConnection.saved(defaults: serverDefaults(cloud: true), readToken: { _ in "t" }))
    }

    // MARK: Status text

    private func inputs(_ route: EngineRoute, server: String? = "Mac mini", repair: Bool = false,
                        fallback: Bool = true, key: Bool = true) -> EngineRouteStatus.Inputs {
        .init(route: route, localModelName: "Cohere Transcribe 2", serverName: server,
              serverNeedsRepair: repair, serverFallbackToLocal: fallback,
              cloudProviderName: "xAI", cloudKeyPresent: key)
    }

    func testStatusSaysWhereAudioGoes() {
        let local = EngineRouteStatus.make(inputs(.thisMac))
        XCTAssertEqual(local.menuLine, "Engine: this Mac (Cohere Transcribe 2)")
        XCTAssertEqual(local.tone, .ok)

        let server = EngineRouteStatus.make(inputs(.myMac))
        XCTAssertEqual(server.sentence, "Dictating with Mac mini. If it can't be reached, this Mac takes over with Cohere Transcribe 2.")
        XCTAssertEqual(server.menuLine, "Engine: My Mac server (Mac mini)")

        let noFallback = EngineRouteStatus.make(inputs(.myMac, fallback: false))
        XCTAssertTrue(noFallback.detail.contains("fails instead"))

        let unpaired = EngineRouteStatus.make(inputs(.myMac, server: nil))
        XCTAssertEqual(unpaired.menuLine, "Engine: this Mac · no server paired")
        XCTAssertEqual(unpaired.tone, .caution)

        let repair = EngineRouteStatus.make(inputs(.myMac, repair: true))
        XCTAssertEqual(repair.menuLine, "Engine: Mac mini · needs re-pairing")

        let cloud = EngineRouteStatus.make(inputs(.cloud))
        XCTAssertEqual(cloud.sentence, "Dictating with xAI. Audio leaves this Mac. If xAI refuses, this Mac takes over.")
        XCTAssertEqual(cloud.menuLine, "Engine: xAI (cloud)")
        XCTAssertEqual(cloud.tone, .caution)

        let noKey = EngineRouteStatus.make(inputs(.cloud, key: false))
        XCTAssertEqual(noKey.menuLine, "Engine: this Mac · no xAI key")
    }

    // MARK: Server card (option B)

    func testServerCardDoesNotClaimDictationUnderCloud() {
        XCTAssertEqual(ServerCardCopy.headline(name: "Mac mini", enabled: true, underCloud: false), "Dictating with Mac mini")
        XCTAssertEqual(ServerCardCopy.headline(name: "Mac mini", enabled: true, underCloud: true), "Mac mini is paired")
        XCTAssertEqual(ServerCardCopy.headline(name: "Mac mini", enabled: false, underCloud: true), "Mac mini is paired but turned off")
        XCTAssertEqual(ServerCardCopy.cloudNote(name: "Mac mini"),
                       "Cloud is on, so Mac mini isn't used. Switch the engine to Local to dictate with it.")
    }

    // MARK: HUD notice

    func testHUDNoticeNamesWhereAudioGoes() {
        final class Clock { var date = Date(timeIntervalSince1970: 1_800_000_000) }
        let clock = Clock()
        let store = ProviderHealthStore(now: { clock.date }, postsNotifications: false)

        store.recordFailure(.xai, kind: .billing)
        XCTAssertEqual(store.notice(for: .xai)?.retrying, false)
        XCTAssertEqual(store.notice(for: .xai)?.subtitle, "Using this Mac for now · may be slower")
        XCTAssertEqual(store.notice(for: .xai)?.settingsOutcome, "Dictation is using this Mac.")

        // After the retry window the next batch goes to xAI again: say so.
        clock.date = clock.date.addingTimeInterval(ProviderHealthStore.retryWindow + 1)
        XCTAssertTrue(store.allowsBatch(for: .xai))
        XCTAssertEqual(store.notice(for: .xai)?.retrying, true)
        XCTAssertEqual(store.notice(for: .xai)?.subtitle, "Trying xAI again · audio goes to xAI")

        // A provisional (handshake-only) refusal lets the batch through too.
        store.recordFailure(.elevenLabs, kind: .billing, provisional: true)
        XCTAssertTrue(store.allowsBatch(for: .elevenLabs))
        XCTAssertEqual(store.notice(for: .elevenLabs)?.retrying, true)
    }

    // MARK: Onboarding Skip

    func testSkipSavesTheHighlightedCardOnlyWhenItWorks() {
        typealias V = OnboardingEngineValidation
        XCTAssertEqual(V.skipKind(selected: .local, cloudKeyPresent: true, serverEnabled: true), .local)
        XCTAssertEqual(V.skipKind(selected: .cloud, cloudKeyPresent: true, serverEnabled: false), .cloud)
        XCTAssertEqual(V.skipKind(selected: .cloud, cloudKeyPresent: false, serverEnabled: false), .local)
        XCTAssertEqual(V.skipKind(selected: .server, cloudKeyPresent: true, serverEnabled: true), .server)
        XCTAssertEqual(V.skipKind(selected: .server, cloudKeyPresent: true, serverEnabled: false), .local)
        XCTAssertEqual(V.skipCaption(.local), "uses On this Mac")
    }

    /// The menu's engine line is rebuilt from `onCloudSettingsApplied`, so the
    /// key-presence cache must already be current when that callback runs.
    @MainActor
    func testKeyPresenceIsCurrentWhenCloudSettingsApply() throws {
        let suite = "murmur.engine-route.key-order.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = KeychainStore(service: "com.matt.voice-dictation.apikeys.TESTS.\(UUID().uuidString)")
        defer { keychain.deleteKey(for: CloudProvider.xai.keychainAccount) }
        let store = SettingsStore(defaults: defaults, keychain: keychain, apiKeyLookup: { keychain.key(for: $0) })
        let selector = ASREngineSelector()   // held here: the store keeps it weakly
        store.asrEngineSelector = selector
        defer { withExtendedLifetime(selector) {} }

        var seen: [Bool] = []
        store.onCloudSettingsApplied = { seen.append(store.hasAPIKey(for: .xai)) }
        XCTAssertTrue(store.saveAPIKey("test-key", for: .xai))
        XCTAssertEqual(seen.last, true)
        store.removeAPIKey(for: .xai)
        XCTAssertEqual(seen.last, false)
    }

    // Leaving Cloud fetches the local model only on a real change, and only
    // when this Mac's model will be used. Re-asserting Local (onboarding
    // Skip, pairing) must not start a download.
    func testLocalModelFetchOnlyOnRealCloudToLocalChange() {
        typealias S = SettingsStore
        XCTAssertTrue(S.shouldFetchLocalModel(wasCloud: true, isCloud: false, route: .thisMac, serverFallback: false))
        XCTAssertFalse(S.shouldFetchLocalModel(wasCloud: false, isCloud: false, route: .thisMac, serverFallback: true))
        XCTAssertFalse(S.shouldFetchLocalModel(wasCloud: false, isCloud: true, route: .cloud, serverFallback: true))
        XCTAssertFalse(S.shouldFetchLocalModel(wasCloud: true, isCloud: false, route: .myMac, serverFallback: false))
        XCTAssertTrue(S.shouldFetchLocalModel(wasCloud: true, isCloud: false, route: .myMac, serverFallback: true))
    }
}
