import CryptoKit
import Foundation
import Security
import XCTest
@testable import Voice

/// Records every request made through its session and answers 200 `{}`.
/// Lets a test prove that nothing at all went over the network.
private final class RecordingURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var seen: [URLRequest] = []

    static func reset() { lock.lock(); seen = []; lock.unlock() }
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return seen }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.seen.append(request); Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// An in-memory Keychain whose reads and writes can be made to fail.
private final class FakeKeychain {
    var items: [String: Data] = [:]
    var readStatus: OSStatus?
    /// Reads start failing once anything has been written.
    var readFailsAfterWrite = false
    var writeStatus: OSStatus?
    var deleteStatus: OSStatus?
    var writes = 0

    private func account(_ q: [String: Any]) -> String { q[kSecAttrAccount as String] as? String ?? "" }

    lazy var store = KeychainStore(
        service: "com.matt.voice-dictation.apikeys.TESTS.fake",
        operations: KeychainOperations(
            read: { [unowned self] q in
                if let s = self.readStatus { return (s, nil) }
                if self.readFailsAfterWrite, self.writes > 0 { return (errSecInteractionNotAllowed, nil) }
                guard let data = self.items[self.account(q)] else { return (errSecItemNotFound, nil) }
                return (errSecSuccess, data)
            },
            add: { [unowned self] q in
                self.writes += 1
                if let s = self.writeStatus { return s }
                if self.items[self.account(q)] != nil { return errSecDuplicateItem }
                self.items[self.account(q)] = q[kSecValueData as String] as? Data
                return errSecSuccess
            },
            update: { [unowned self] q, attrs in
                self.writes += 1
                if let s = self.writeStatus { return s }
                self.items[self.account(q)] = attrs[kSecValueData as String] as? Data
                return errSecSuccess
            },
            delete: { [unowned self] q in
                if let s = self.deleteStatus { return s }
                self.items[self.account(q)] = nil
                return errSecSuccess
            }))
}

private func suite() -> UserDefaults {
    UserDefaults(suiteName: "PairingFailClosedTests.\(UUID().uuidString)")!
}

private let pairingToken = MacShareCrypto.token(deviceID: UUID().uuidString, key: SymmetricKey(size: .bits256))

// MARK: - Dictating Mac

final class PairedConnectionFailClosedTests: XCTestCase {
    private func pairedDefaults() -> UserDefaults {
        let d = suite()
        d.set(true, forKey: SelfHostedConnection.useKey)
        d.set("http://mini.local:8790", forKey: SelfHostedConnection.addressKey)
        d.set(true, forKey: SelfHostedConnection.pairedKey)
        return d
    }

    func testUnreadableKeyNeedsRepairInsteadOfPlainToken() {
        struct Boom: Error {}
        let c = SelfHostedConnection.current(defaults: pairedDefaults(), readToken: { _ in throw Boom() })
        XCTAssertNotNil(c)
        XCTAssertEqual(c?.pairedWithApp, true)
        XCTAssertEqual(c?.needsRepair, true)
        XCTAssertEqual(c?.token, "")
    }

    func testMissingOrMalformedKeyNeedsRepair() {
        let d = pairedDefaults()
        XCTAssertEqual(SelfHostedConnection.current(defaults: d, readToken: { _ in nil })?.needsRepair, true)
        // A plain bearer token is never used for a paired connection.
        let plain = SelfHostedConnection.current(defaults: d, readToken: { _ in "bearer-token" })
        XCTAssertEqual(plain?.needsRepair, true)
        XCTAssertEqual(plain?.token, "")
    }

    func testGoodKeyIsReady() {
        let c = SelfHostedConnection.current(defaults: pairedDefaults(), readToken: { _ in pairingToken })
        XCTAssertEqual(c?.needsRepair, false)
        XCTAssertEqual(c?.token, pairingToken)
    }

    func testOlderBuildsArePairedByServerID() {
        let d = suite()
        d.set(true, forKey: SelfHostedConnection.useKey)
        d.set("http://mini.local:8790", forKey: SelfHostedConnection.addressKey)
        d.set("server-id", forKey: MacShare.pairedServerIDKey)
        XCTAssertTrue(SelfHostedConnection.isPaired(d))
        XCTAssertEqual(SelfHostedConnection.current(defaults: d, readToken: { _ in nil })?.needsRepair, true)
    }

    func testTerminalServerTokenStillWorks() {
        let d = suite()
        d.set(true, forKey: SelfHostedConnection.useKey)
        d.set("http://mini.local:8790", forKey: SelfHostedConnection.addressKey)
        let c = SelfHostedConnection.current(defaults: d, readToken: { _ in "bearer-token" })
        XCTAssertEqual(c?.pairedWithApp, false)
        XCTAssertEqual(c?.needsRepair, false)
        XCTAssertEqual(c?.token, "bearer-token")
    }

    func testNeedsRepairSendsNothing() async {
        RecordingURLProtocol.reset()
        let config = SelfHostedConfig.parse(address: "mini.local:8790", token: "", pairedWithApp: true)!
        let service = SelfHostedTranscriptionService(config: config, session: RecordingURLProtocol.session())
        do {
            try await service.check()
            XCTFail("a paired connection without its key must not send")
        } catch {
            XCTAssertEqual((error as? SelfHostedError)?.needsRepair, true)
        }
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("failclosed-\(UUID().uuidString).wav")
        try? SilentWAV.data().write(to: audio)
        defer { try? FileManager.default.removeItem(at: audio) }
        do {
            _ = try await service.transcribe(audioURL: audio, language: "en")
            XCTFail("a paired connection without its key must not send audio")
        } catch {
            XCTAssertEqual((error as? SelfHostedError)?.needsRepair, true)
        }
        XCTAssertTrue(RecordingURLProtocol.requests.isEmpty, "nothing may cross the network")
    }

    @MainActor
    func testDiagnoseShowsRepairNeededBeforeAnyRequest() async {
        RecordingURLProtocol.reset()
        let config = SelfHostedConfig.parse(address: "mini.local:8790", token: "", pairedWithApp: true)
        var last: [DiagnosisStep] = []
        await ServerDiagnosis.run(config: config, serverName: "Mini", session: RecordingURLProtocol.session()) {
            last = $0
        }
        XCTAssertEqual(last[1].title, "Pairing key on this Mac")
        XCTAssertEqual(last[1].state, .failed(.repairNeeded("Mini")))
        XCTAssertEqual(ServerProblem.repairNeeded("Mini").fixes, [.pairAgain, .useThisMac])
        XCTAssertTrue(last[2...].allSatisfy { $0.state == .pending })
        XCTAssertTrue(RecordingURLProtocol.requests.isEmpty)
    }

    func testPairingSaveFailureChangesNothing() {
        let d = suite()
        let fake = FakeKeychain()
        fake.writeStatus = errSecInteractionNotAllowed
        let result = PairingResult(token: pairingToken, serverID: "sid", name: "Mini")
        XCTAssertThrowsError(try MacServerPairing.save(result, address: "http://m.local:8790", defaults: d,
                                                       keychain: fake.store))
        XCTAssertFalse(d.bool(forKey: SelfHostedConnection.useKey))
        XCTAssertNil(d.string(forKey: SelfHostedConnection.addressKey))
        XCTAssertNil(d.string(forKey: MacShare.pairedServerIDKey))
        XCTAssertFalse(SelfHostedConnection.isPaired(d))
    }

    func testPairingSaveFailsWhenKeyDoesNotReadBack() {
        let d = suite()
        let fake = FakeKeychain()
        fake.readStatus = errSecInteractionNotAllowed
        let result = PairingResult(token: pairingToken, serverID: "sid", name: "Mini")
        XCTAssertThrowsError(try MacServerPairing.save(result, address: "http://m.local:8790", defaults: d,
                                                       keychain: fake.store))
        XCTAssertFalse(d.bool(forKey: SelfHostedConnection.useKey))
    }

    func testFailedReadBackPutsThePreviousKeyBack() {
        let d = suite()
        let fake = FakeKeychain()
        let old = MacShareCrypto.token(deviceID: UUID().uuidString, key: SymmetricKey(size: .bits256))
        fake.items[SelfHostedConnection.tokenAccount] = Data(old.utf8)
        fake.readFailsAfterWrite = true
        let result = PairingResult(token: pairingToken, serverID: "sid", name: "Mini")
        XCTAssertThrowsError(try MacServerPairing.save(result, address: "http://m.local:8790", defaults: d,
                                                       keychain: fake.store))
        XCTAssertEqual(fake.items[SelfHostedConnection.tokenAccount].flatMap { String(data: $0, encoding: .utf8) }, old)

        // No earlier key: the half-saved one is removed.
        let empty = FakeKeychain()
        empty.readFailsAfterWrite = true
        XCTAssertThrowsError(try MacServerPairing.save(result, address: "http://m.local:8790", defaults: d,
                                                       keychain: empty.store))
        XCTAssertNil(empty.items[SelfHostedConnection.tokenAccount])
    }

    func testPairingSaveAndForgetRoundTrip() throws {
        let d = suite()
        let fake = FakeKeychain()
        let result = PairingResult(token: pairingToken, serverID: "sid", name: "Mini")
        try MacServerPairing.save(result, address: "http://m.local:8790", defaults: d, keychain: fake.store)
        XCTAssertTrue(SelfHostedConnection.isPaired(d))
        let c = SelfHostedConnection.current(defaults: d, readToken: { try fake.store.readKey(for: $0) })
        XCTAssertEqual(c?.token, pairingToken)
        XCTAssertEqual(c?.needsRepair, false)

        // A delete that fails still leaves server mode off.
        fake.deleteStatus = errSecInteractionNotAllowed
        MacServerPairing.forget(defaults: d, keychain: fake.store)
        XCTAssertFalse(SelfHostedConnection.isPaired(d))
        XCTAssertNil(SelfHostedConnection.current(defaults: d, readToken: { try fake.store.readKey(for: $0) }))
    }

    /// Audit batch 2 (H3): pairing while Cloud was on used to leave Cloud
    /// outranking the new server. Pairing now switches the engine to Local.
    func testPairingUnderCloudRoutesToTheServer() throws {
        let d = suite()
        d.set(true, forKey: EngineRouteStore.legacyCloudKey)
        let fake = FakeKeychain()
        let result = PairingResult(token: pairingToken, serverID: "sid", name: "Mini")
        try MacServerPairing.save(result, address: "http://m.local:8790", defaults: d, keychain: fake.store)
        XCTAssertEqual(EngineRouteStore.route(d), .myMac)
        XCTAssertNotNil(SelfHostedConnection.current(defaults: d, readToken: { try fake.store.readKey(for: $0) }))
    }

    func testDeleteKeyReportsFailure() {
        let fake = FakeKeychain()
        XCTAssertTrue(fake.store.deleteKey(for: "absent"))
        fake.deleteStatus = errSecInteractionNotAllowed
        XCTAssertFalse(fake.store.deleteKey(for: "x"))
    }

    func testServerSavePairingFailureMessage() {
        XCTAssertThrowsError(try MacServerPairing.interpret(status: 500, data: Data())) {
            XCTAssertTrue($0.localizedDescription.contains("couldn't save the pairing"))
        }
    }
}

// MARK: - Server Mac

@MainActor
final class MacShareServerKeychainTests: XCTestCase {
    private func split(_ response: Data) -> Int {
        let sep = response.range(of: Data("\r\n\r\n".utf8))!
        let head = String(data: response[..<sep.lowerBound], encoding: .utf8)!
        return Int(head.split(separator: " ")[1])!
    }

    private func storedDevice(_ id: String = UUID().uuidString) -> PairedDevice {
        PairedDevice(id: id, name: "Laptop", key: Data(repeating: 7, count: 32).base64EncodedString(),
                     pairedAt: Date(), lastSeen: nil)
    }

    func testDecodeStrictTellsDamagedFromMissing() {
        XCTAssertEqual(PairedDeviceList.decodeStrict(nil)?.count, 0)
        XCTAssertNil(PairedDeviceList.decodeStrict("not json"))
        let one = PairedDeviceList.encode([storedDevice()])
        XCTAssertEqual(PairedDeviceList.decodeStrict(one)?.count, 1)
    }

    func testUnreadableListNeitherServesNorWrites() async {
        let fake = FakeKeychain()
        fake.readStatus = errSecInteractionNotAllowed
        let server = MacShareServer(defaults: suite(), keychain: fake.store)
        XCTAssertFalse(server.devicesLoaded)

        server.openPairing()
        XCTAssertNil(server.pairing, "no pairing may overwrite a list it couldn't read")
        XCTAssertEqual(server.pairingNote, MacShareServer.devicesUnreadableMessage)
        let pairReply = await PairingHarness.pair(server, code: "123456")
        XCTAssertEqual(pairReply.startStatus, 410)

        let check = MiniHTTPRequest(method: "POST", path: "/v1/check",
                                    headers: [MacShareCrypto.headerDevice: UUID().uuidString], body: Data())
        XCTAssertEqual(server.preflight(check).map(split), 500)
        let checkReply = await server.respond(to: check)
        XCTAssertEqual(split(checkReply), 500)
        XCTAssertEqual(fake.writes, 0)

        // Once the Keychain answers again, the stored list is used as is.
        let existing = storedDevice()
        fake.items[MacShare.devicesAccount] = Data(PairedDeviceList.encode([existing]).utf8)
        fake.readStatus = nil
        server.openPairing()
        XCTAssertNotNil(server.pairing)
        XCTAssertEqual(server.devices.map(\.id), [existing.id])
    }

    func testDamagedListIsNotOverwritten() {
        let fake = FakeKeychain()
        fake.items[MacShare.devicesAccount] = Data("{garbage".utf8)
        let server = MacShareServer(defaults: suite(), keychain: fake.store)
        XCTAssertFalse(server.devicesLoaded)
        server.openPairing()
        XCTAssertNil(server.pairing)
        XCTAssertEqual(fake.writes, 0)
    }

    func testFailedRemoveKeepsTheDeviceAndSaysSo() {
        let fake = FakeKeychain()
        let device = storedDevice()
        fake.items[MacShare.devicesAccount] = Data(PairedDeviceList.encode([device]).utf8)
        let server = MacShareServer(defaults: suite(), keychain: fake.store)
        XCTAssertEqual(server.devices.count, 1)

        fake.writeStatus = errSecInteractionNotAllowed
        server.remove(device)
        XCTAssertEqual(server.devices.map(\.id), [device.id], "a removal that didn't persist must not look done")
        XCTAssertNotNil(server.devicesNote)

        fake.writeStatus = nil
        server.remove(device)
        XCTAssertTrue(server.devices.isEmpty)
        XCTAssertNil(server.devicesNote)
        XCTAssertEqual(PairedDeviceList.decodeStrict(String(data: fake.items[MacShare.devicesAccount]!, encoding: .utf8))?.count, 0)
    }

    func testPairingThatCannotBeSavedIsRefused() async throws {
        let fake = FakeKeychain()
        let existing = storedDevice()
        fake.items[MacShare.devicesAccount] = Data(PairedDeviceList.encode([existing]).utf8)
        let server = MacShareServer(defaults: suite(), keychain: fake.store)
        server.openPairing()
        let code = try XCTUnwrap(server.pairing?.code)

        fake.writeStatus = errSecInteractionNotAllowed
        let reply = await PairingHarness.pair(server, code: code)
        XCTAssertEqual(reply.finishStatus, 500, "the other Mac must not think it is paired")
        XCTAssertNil(reply.result)
        XCTAssertEqual(server.devices.map(\.id), [existing.id])
        XCTAssertNil(server.pairing)
    }
}
