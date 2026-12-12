import XCTest
@testable import Voice

/// Self-checks must not report success that isn't there (audit batch 7).
final class HonestSelfCheckTests: XCTestCase {

    // MARK: Diagnose: model readiness

    func testMissingModelReadyIsNotReportedNeverReady() {
        XCTAssertEqual(ModelReadiness(checkResponse: [:]), .notReported)
        XCTAssertEqual(ModelReadiness(checkResponse: ["ok": true, "model": "x"]), .notReported)
        XCTAssertEqual(ModelReadiness(checkResponse: ["model_ready": "yes"]), .notReported)
    }

    func testModelReadyIsReadFromTheServer() {
        XCTAssertEqual(ModelReadiness(checkResponse: ["model_ready": true]), .ready)
        XCTAssertEqual(ModelReadiness(checkResponse: ["model_ready": false]), .missing)
    }

    // MARK: Onboarding Try it

    private func entry(injected: Bool, failed: Bool = false, savedWithoutInsertion: Bool = false,
                       kind: HistoryEntry.Kind = .dictation) -> HistoryEntry {
        HistoryEntry(text: "hello", engine: "test", injected: injected, failed: failed,
                     savedWithoutInsertion: savedWithoutInsertion, kind: kind)
    }

    func testTryItWaitsUntilANewEntryArrives() {
        let old = entry(injected: true)
        XCTAssertEqual(TryItOutcome.make(newest: nil, baselineID: nil), .waiting)
        XCTAssertEqual(TryItOutcome.make(newest: old, baselineID: old.id), .waiting)
    }

    func testTryItSucceedsOnlyWhenTextWasInserted() {
        XCTAssertEqual(TryItOutcome.make(newest: entry(injected: true), baselineID: nil), .inserted)
    }

    func testTryItDoesNotCountClipboardOnlyAsSuccess() {
        XCTAssertEqual(TryItOutcome.make(newest: entry(injected: false), baselineID: nil), .notInserted)
        XCTAssertEqual(TryItOutcome.make(newest: entry(injected: true, savedWithoutInsertion: true), baselineID: nil),
                       .notInserted)
    }

    func testTryItReportsFailureAndIgnoresEdits() {
        XCTAssertEqual(TryItOutcome.make(newest: entry(injected: false, failed: true), baselineID: nil), .failed)
        XCTAssertEqual(TryItOutcome.make(newest: entry(injected: true, kind: .edit), baselineID: nil), .waiting)
    }

    // MARK: Input Monitoring

    func testInputMonitoringGrantedButNotListeningNeedsRestart() {
        typealias S = OnboardingPermissions.InputMonitoringStatus
        XCTAssertEqual(S.make(granted: false, hotkeyListening: false), .notGranted)
        XCTAssertEqual(S.make(granted: false, hotkeyListening: true), .notGranted)
        XCTAssertEqual(S.make(granted: true, hotkeyListening: false), .needsRestart)
        XCTAssertEqual(S.make(granted: true, hotkeyListening: true), .active)
    }

    // MARK: Voice profile deletion

    private func profile() -> VoiceProfile {
        VoiceProfile(embedding: [0.1, 0.2], createdAt: Date(), modelId: "m")
    }

    private func tempDir() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("murmur-honest-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testDeleteReportsFailureWhenTheFileRemains() {
        struct Boom: Error {}
        let store = VoiceProfileStore(directoryURL: tempDir(), removeProfile: { _ in throw Boom() })
        XCTAssertTrue(store.save(profile()))
        XCTAssertFalse(store.deleteProfile())
        XCTAssertNotNil(store.load(), "the profile is still on disk")
    }

    func testDeleteSucceedsAndIsIdempotent() {
        let store = VoiceProfileStore(directoryURL: tempDir())
        XCTAssertTrue(store.save(profile()))
        XCTAssertTrue(store.deleteProfile())
        XCTAssertNil(store.load())
        XCTAssertTrue(store.deleteProfile(), "nothing left to delete is still success")
    }

    func testCoordinatorKeepsGatingWhenDeleteFails() {
        struct Boom: Error {}
        let store = VoiceProfileStore(directoryURL: tempDir(), removeProfile: { _ in throw Boom() })
        XCTAssertTrue(store.save(profile()))
        var disabled = false
        let coordinator = EnrollmentCoordinator(profileStore: store, sensitivityProvider: { .medium },
                                                onGatingShouldRefresh: {})
        XCTAssertFalse(coordinator.deleteProfile(profileStore: store, disableGating: { disabled = true }))
        XCTAssertFalse(disabled)
    }
}
