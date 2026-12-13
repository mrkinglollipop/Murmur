import CryptoKit
import XCTest
@testable import Voice

func keyBytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

/// Runs the client half of pairing v2 against a `MacShareServer`, without sockets.
@MainActor
enum PairingHarness {
    struct Outcome {
        var startStatus: Int
        var startBody: Data = Data()
        var finishStatus: Int?
        var result: PairingResult?
        var clientError: Error?
    }

    static func split(_ response: Data) -> (status: Int, body: Data) {
        let sep = response.range(of: Data("\r\n\r\n".utf8))!
        let head = String(data: response[..<sep.lowerBound], encoding: .utf8)!
        return (Int(head.split(separator: " ")[1])!, Data(response[sep.upperBound...]))
    }

    static func startRequest(deviceID: String, message: Data, name: String = "Test Mac",
                             version: Int = PairingV2.version) -> MiniHTTPRequest {
        let body = try! JSONSerialization.data(withJSONObject: [
            "version": version, "device": name, "device_id": deviceID,
            "message": message.base64EncodedString()])
        return MiniHTTPRequest(method: "POST", path: PairingV2.startPath, headers: [:], body: body)
    }

    static func finishRequest(deviceID: String, confirm: String) -> MiniHTTPRequest {
        let body = try! JSONSerialization.data(withJSONObject: ["device_id": deviceID, "confirm": confirm])
        return MiniHTTPRequest(method: "POST", path: PairingV2.finishPath, headers: [:], body: body)
    }

    /// Exactly what `MacServerPairing.pair` does, with `server.respond` as the network.
    static func pair(_ server: MacShareServer, code: String, deviceID: String = UUID().uuidString,
                     name: String = "Test Mac") async -> Outcome {
        let client = try! SPAKE2Exchange(role: .client, code: code)
        let start = split(await server.respond(to: startRequest(deviceID: deviceID, message: client.message, name: name)))
        var outcome = Outcome(startStatus: start.status, startBody: start.body)
        guard start.status == 200 else { return outcome }
        do {
            let answer = try MacServerPairing.interpret(status: start.status, data: start.body)
            let confirmed = try MacServerPairing.confirm(answer, exchange: client, deviceID: deviceID,
                                                         deviceName: PairingV2.deviceName(name))
            let finish = split(await server.respond(to: finishRequest(deviceID: deviceID,
                                                                     confirm: confirmed.clientConfirm)))
            outcome.finishStatus = finish.status
            try MacServerPairing.interpretFinish(status: finish.status, data: finish.body)
            outcome.result = confirmed.result
        } catch {
            outcome.clientError = error
        }
        return outcome
    }
}

/// BoringSSL's SPAKE2, reached through swift-crypto's CCryptoBoringSSL. If a
/// swift-crypto bump drops or renames it, these fail first.
final class SPAKE2ExchangeTests: XCTestCase {
    func testSameCodeAgreesAndDifferentCodeDoesNot() throws {
        let client = try SPAKE2Exchange(role: .client, code: "482 913")
        let server = try SPAKE2Exchange(role: .server, code: "482913")
        XCTAssertEqual(client.message.count, 32)
        XCTAssertEqual(server.message.count, 32)
        let a = try client.finish(peerMessage: server.message)
        let b = try server.finish(peerMessage: client.message)
        XCTAssertEqual(keyBytes(a), keyBytes(b))
        XCTAssertEqual(a.bitCount, 512)

        let client2 = try SPAKE2Exchange(role: .client, code: "482913")
        let wrong = try SPAKE2Exchange(role: .server, code: "482914")
        let c = try client2.finish(peerMessage: wrong.message)
        let d = try wrong.finish(peerMessage: client2.message)
        XCTAssertNotEqual(keyBytes(c), keyBytes(d))
    }

    func testFreshMessagesEachRunAndRolesMatter() throws {
        let one = try SPAKE2Exchange(role: .client, code: "111111")
        let two = try SPAKE2Exchange(role: .client, code: "111111")
        XCTAssertNotEqual(one.message, two.message)
        // Two clients can't agree: a message reflected back at its sender is useless.
        let a = try one.finish(peerMessage: two.message)
        let b = try two.finish(peerMessage: one.message)
        XCTAssertNotEqual(keyBytes(a), keyBytes(b))
    }

    func testRefusesBadPeerMessageAndSecondUse() throws {
        let client = try SPAKE2Exchange(role: .client, code: "123456")
        XCTAssertThrowsError(try client.finish(peerMessage: Data(count: 31)))
        let server = try SPAKE2Exchange(role: .server, code: "123456")
        XCTAssertThrowsError(try client.finish(peerMessage: server.message), "single use")
    }
}

final class PairingV2KeysTests: XCTestCase {
    private let transcript = PairingV2.Transcript(
        deviceID: "D", deviceName: "Laptop", serverID: "S", serverName: "Mini",
        clientMessage: Data(repeating: 1, count: 32), serverMessage: Data(repeating: 2, count: 32))

    func testConfirmationsDependOnEveryField() {
        let secret = SymmetricKey(size: SymmetricKeySize(bitCount: 512))
        let keys = PairingV2.Keys(secret: secret, transcript: transcript)
        XCTAssertNotEqual(keys.serverConfirm, keys.clientConfirm)
        XCTAssertEqual(keys.serverConfirm, PairingV2.Keys(secret: secret, transcript: transcript).serverConfirm)
        let changes: [(inout PairingV2.Transcript) -> Void] = [
            { $0.deviceID = "E" }, { $0.deviceName = "Laptop2" }, { $0.serverID = "T" }, { $0.serverName = "Mini2" },
            { $0.clientMessage[0] = 9 }, { $0.serverMessage[0] = 9 },
        ]
        for change in changes {
            var other = transcript
            change(&other)
            let changed = PairingV2.Keys(secret: secret, transcript: other)
            XCTAssertNotEqual(changed.serverConfirm, keys.serverConfirm)
            XCTAssertNotEqual(changed.clientConfirm, keys.clientConfirm)
            XCTAssertNotEqual(keyBytes(changed.pairingKey), keyBytes(keys.pairingKey))
        }
        // Fields can't slide into each other.
        var shifted = transcript
        shifted.deviceID = "DL"; shifted.deviceName = "aptop"
        XCTAssertNotEqual(shifted.encoded, transcript.encoded)
        XCTAssertNotEqual(keyBytes(PairingV2.Keys(secret: SymmetricKey(size: SymmetricKeySize(bitCount: 512)), transcript: transcript).pairingKey),
                          keyBytes(keys.pairingKey))
    }

    func testDeviceNameIsCappedTheSameOnBothSides() {
        XCTAssertEqual(PairingV2.deviceName(String(repeating: "x", count: 100)).count, 60)
        XCTAssertEqual(PairingV2.deviceName(nil), "Mac")
        // A space at the cut point must not make the server's second pass
        // differ from the name the client hashed.
        let spaced = String(repeating: "a", count: 59) + " tail of a long name"
        let once = PairingV2.deviceName(spaced)
        XCTAssertEqual(PairingV2.deviceName(once), once)
        XCTAssertFalse(once.hasSuffix(" "))
        XCTAssertEqual(PairingV2.deviceName("  "), "Mac")
    }
}

final class PairingV2ClientTests: XCTestCase {
    private func answer(server: SPAKE2Exchange, secret: SymmetricKey, client: SPAKE2Exchange,
                        deviceID: String, version: Int = PairingV2.version) -> MacServerPairing.Answer {
        let t = PairingV2.Transcript(deviceID: deviceID, deviceName: "Laptop", serverID: "S", serverName: "Mini",
                                     clientMessage: client.message, serverMessage: server.message)
        return MacServerPairing.Answer(version: version, serverID: "S", name: "Mini",
                                       message: server.message.base64EncodedString(),
                                       confirm: PairingV2.Keys(secret: secret, transcript: t).serverConfirm,
                                       remaining: 3)
    }

    func testRightCodeGivesTheServersKey() throws {
        let deviceID = UUID().uuidString
        let client = try SPAKE2Exchange(role: .client, code: "246810")
        let server = try SPAKE2Exchange(role: .server, code: "246810")
        let secret = try server.finish(peerMessage: client.message)
        let a = answer(server: server, secret: secret, client: client, deviceID: deviceID)
        let done = try MacServerPairing.confirm(a, exchange: client, deviceID: deviceID, deviceName: "Laptop")
        let parsed = try XCTUnwrap(MacShareCrypto.parseToken(done.result.token))
        XCTAssertEqual(parsed.deviceID, deviceID)
        let t = PairingV2.Transcript(deviceID: deviceID, deviceName: "Laptop", serverID: "S", serverName: "Mini",
                                     clientMessage: client.message, serverMessage: server.message)
        let serverKeys = PairingV2.Keys(secret: secret, transcript: t)
        XCTAssertEqual(keyBytes(parsed.key), keyBytes(serverKeys.pairingKey))
        XCTAssertEqual(done.clientConfirm, serverKeys.clientConfirm)
    }

    func testWrongCodeOrImpostorIsCaughtBeforeAnythingIsKept() throws {
        let deviceID = UUID().uuidString
        let client = try SPAKE2Exchange(role: .client, code: "246810")
        let impostor = try SPAKE2Exchange(role: .server, code: "000000")
        let secret = try impostor.finish(peerMessage: client.message)
        let a = answer(server: impostor, secret: secret, client: client, deviceID: deviceID)
        XCTAssertThrowsError(try MacServerPairing.confirm(a, exchange: client, deviceID: deviceID, deviceName: "Laptop")) {
            XCTAssertEqual($0.localizedDescription, "That code isn't right. 3 tries left.")
        }
    }

    func testRenamedServerIsCaught() throws {
        let deviceID = UUID().uuidString
        let client = try SPAKE2Exchange(role: .client, code: "246810")
        let server = try SPAKE2Exchange(role: .server, code: "246810")
        let secret = try server.finish(peerMessage: client.message)
        var a = answer(server: server, secret: secret, client: client, deviceID: deviceID)
        a.name = "Someone else's Mac"
        XCTAssertThrowsError(try MacServerPairing.confirm(a, exchange: client, deviceID: deviceID, deviceName: "Laptop"))
    }

    func testOtherVersionsAndOldServersSayUpdate() throws {
        let client = try SPAKE2Exchange(role: .client, code: "246810")
        let server = try SPAKE2Exchange(role: .server, code: "246810")
        let secret = try server.finish(peerMessage: client.message)
        let a = answer(server: server, secret: secret, client: client, deviceID: "D", version: 3)
        XCTAssertThrowsError(try MacServerPairing.confirm(a, exchange: client, deviceID: "D", deviceName: "Laptop")) {
            XCTAssertTrue($0.localizedDescription.contains("Check for Updates"))
        }
        for status in [404, 426] {
            XCTAssertThrowsError(try MacServerPairing.interpret(status: status, data: Data())) {
                XCTAssertTrue($0.localizedDescription.contains("older Murmur"))
            }
        }
    }

    func testInterpretsAnswers() throws {
        let ok = try MacServerPairing.interpret(status: 200, data: Data(
            #"{"version":2,"server_id":"s","name":"Mini","message":"AA==","confirm":"c","remaining":4}"#.utf8))
        XCTAssertEqual(ok.serverID, "s")
        XCTAssertEqual(ok.remaining, 4)
        XCTAssertThrowsError(try MacServerPairing.interpret(status: 200, data: Data(#"{"server_id":"s"}"#.utf8)))
        XCTAssertThrowsError(try MacServerPairing.interpret(status: 403, data: Data(#"{"remaining":2}"#.utf8))) {
            XCTAssertEqual($0.localizedDescription, "That code isn't right. 2 tries left.")
        }
        XCTAssertThrowsError(try MacServerPairing.interpret(status: 403, data: Data(#"{"remaining":0}"#.utf8))) {
            XCTAssertTrue($0.localizedDescription.contains("last try"))
        }
        XCTAssertThrowsError(try MacServerPairing.interpret(status: 410, data: Data())) {
            XCTAssertTrue($0.localizedDescription.contains("Pair a new Mac"))
        }
        XCTAssertNoThrow(try MacServerPairing.interpretFinish(status: 200, data: Data()))
        // After the server's proof checked out, a refused finish is tampering, not a wrong code.
        XCTAssertThrowsError(try MacServerPairing.interpretFinish(status: 403, data: Data(#"{"remaining":2}"#.utf8))) {
            XCTAssertTrue($0.localizedDescription.contains("securely"))
        }
    }

    func testBonjourAdvertisesThePairingVersion() {
        let base = ["id": "s", "host": "mini.local", "port": "8790"]
        XCTAssertFalse(DiscoveredServer.from(txt: base.merging(["v": "1"]) { $1 }, serviceName: "Mini")!.canPair)
        XCTAssertFalse(DiscoveredServer.from(txt: base, serviceName: "Mini")!.canPair)
        XCTAssertTrue(DiscoveredServer.from(txt: base.merging(["v": "2"]) { $1 }, serviceName: "Mini")!.canPair)
    }
}

final class PairingWindowTests: XCTestCase {
    func testEveryAttemptCountsThenItCloses() {
        let now = Date()
        var w = PairingWindow(code: "000001", now: now)
        for remaining in stride(from: MacShare.maxPairingFailures - 1, through: 0, by: -1) {
            XCTAssertEqual(w.startAttempt(now: now), .allowed(remaining: remaining))
        }
        XCTAssertEqual(w.startAttempt(now: now), .closed)
        XCTAssertFalse(w.isActive(now: now))
    }

    func testExpiresAndCloses() {
        let now = Date()
        var w = PairingWindow(code: "111111", now: now)
        XCTAssertEqual(w.startAttempt(now: now.addingTimeInterval(MacShare.pairingWindowSeconds + 1)), .closed)
        var c = PairingWindow(code: "111111", now: now)
        c.close()
        XCTAssertEqual(c.startAttempt(now: now), .closed)
    }

    func testRandomCodeIsSixDigits() {
        for _ in 0..<50 {
            let c = PairingWindow.randomCode()
            XCTAssertEqual(c.count, 6)
            XCTAssertTrue(c.allSatisfy(\.isNumber))
        }
        XCTAssertEqual(PairingWindow.normalize("482-913"), "482913")
    }
}

/// The server's side of pairing v2.
@MainActor
final class MacShareServerPairingV2Tests: XCTestCase {
    private var keychain: KeychainStore!

    override func setUp() async throws {
        keychain = KeychainStore(service: "com.matt.voice-dictation.apikeys.TESTS")
        keychain.deleteKey(for: MacShare.devicesAccount)
    }

    override func tearDown() async throws {
        keychain.deleteKey(for: MacShare.devicesAccount)
    }

    private func makeServer() -> MacShareServer {
        MacShareServer(defaults: UserDefaults(suiteName: "PairingV2.\(UUID().uuidString)")!, keychain: keychain)
    }

    func testRightCodePairsWithMatchingKeys() async throws {
        let server = makeServer()
        let closed = await PairingHarness.pair(server, code: "123456")
        XCTAssertEqual(closed.startStatus, 410, "closed until Pair a new Mac")

        server.openPairing()
        let code = try XCTUnwrap(server.pairing?.code)
        let deviceID = UUID().uuidString
        let outcome = await PairingHarness.pair(server, code: code, deviceID: deviceID,
                                                name: String(repeating: "Long name ", count: 10))
        XCTAssertNil(outcome.clientError)
        XCTAssertEqual(outcome.finishStatus, 200)
        let token = try XCTUnwrap(MacShareCrypto.parseToken(try XCTUnwrap(outcome.result).token))
        let stored = try XCTUnwrap(PairedDeviceList.find(deviceID, in: server.devices))
        XCTAssertEqual(stored.symmetricKey.map(keyBytes), keyBytes(token.key))
        // Cut to 60, then the trailing space at the cut is trimmed (59).
        XCTAssertEqual(stored.name, String(String(repeating: "Long name ", count: 10).prefix(59)))
        XCTAssertNil(server.pairing, "a window pairs one Mac")
        let again = await server.respond(to: PairingHarness.finishRequest(deviceID: deviceID, confirm: "x"))
        XCTAssertEqual(PairingHarness.split(again).status, 410)
    }

    func testWrongCodeNeverPairsAndUsesUpAttempts() async throws {
        let server = makeServer()
        server.openPairing()
        let code = try XCTUnwrap(server.pairing?.code)
        let wrong = code == "000000" ? "111111" : "000000"
        for remaining in stride(from: MacShare.maxPairingFailures - 1, through: 0, by: -1) {
            let outcome = await PairingHarness.pair(server, code: wrong)
            XCTAssertEqual(outcome.startStatus, 200)
            XCTAssertNil(outcome.finishStatus, "the client stops when the server's proof doesn't match")
            XCTAssertTrue(outcome.clientError?.localizedDescription.contains("isn't right") == true)
            let json = try JSONSerialization.jsonObject(with: outcome.startBody) as? [String: Any]
            XCTAssertEqual(json?["remaining"] as? Int, remaining)
        }
        XCTAssertTrue(server.devices.isEmpty)
        // Out of attempts: even the right code is refused now.
        let late = await PairingHarness.pair(server, code: code)
        XCTAssertEqual(late.startStatus, 410)
        XCTAssertNil(server.pairing)
        XCTAssertTrue(server.devices.isEmpty)
    }

    func testImpostorClientWithAWrongProofIsRefused() async throws {
        let server = makeServer()
        server.openPairing()
        let deviceID = UUID().uuidString
        let guess = try SPAKE2Exchange(role: .client, code: "999999")
        let start = PairingHarness.split(await server.respond(to: PairingHarness.startRequest(
            deviceID: deviceID, message: guess.message)))
        XCTAssertEqual(start.status, 200)
        let answer = try XCTUnwrap(try JSONSerialization.jsonObject(with: start.body) as? [String: Any])
        XCTAssertNil(answer["code"], "the code is never sent")
        // A finish for another Mac doesn't match the pending attempt.
        let other = PairingHarness.split(await server.respond(to: PairingHarness.finishRequest(
            deviceID: UUID().uuidString, confirm: "x")))
        XCTAssertEqual(other.status, 410)
        let refused = PairingHarness.split(await server.respond(to: PairingHarness.finishRequest(
            deviceID: deviceID, confirm: Data(count: 32).base64EncodedString())))
        XCTAssertEqual(refused.status, 403)
        // The pending attempt is gone: retrying the same proof doesn't get another check.
        let retried = await server.respond(to: PairingHarness.finishRequest(
            deviceID: deviceID, confirm: Data(count: 32).base64EncodedString()))
        XCTAssertEqual(PairingHarness.split(retried).status, 410)
        XCTAssertTrue(server.devices.isEmpty)
        XCTAssertNotNil(server.pairing, "attempts are left, so the window stays open")
    }

    func testOldClientsAndOtherVersionsAreRefusedWithoutUsingAnAttempt() async throws {
        let server = makeServer()
        server.openPairing()
        let code = try XCTUnwrap(server.pairing?.code)
        // A v1 client sends the code in the clear; it's refused unread.
        let legacy = try JSONSerialization.data(withJSONObject: [
            "code": code, "device": "Old Mac", "device_id": UUID().uuidString, "public_key": "AA=="])
        let legacyReply = PairingHarness.split(await server.respond(to: MiniHTTPRequest(
            method: "POST", path: PairingV2.legacyPath, headers: [:], body: legacy)))
        XCTAssertEqual(legacyReply.status, 426)
        XCTAssertTrue(server.pairingNote?.contains("older Murmur") == true)
        XCTAssertTrue(server.devices.isEmpty)

        let future = try SPAKE2Exchange(role: .client, code: code)
        let futureReply = PairingHarness.split(await server.respond(to: PairingHarness.startRequest(
            deviceID: UUID().uuidString, message: future.message, version: 3)))
        XCTAssertEqual(futureReply.status, 426)
        XCTAssertEqual(server.pairing?.attempts, 0)

        let outcome = await PairingHarness.pair(server, code: code)
        XCTAssertEqual(outcome.finishStatus, 200)
        XCTAssertEqual(server.devices.count, 1)
    }

    func testPairingEndpointsTakeOnlySmallBodies() {
        let server = makeServer()
        for path in [PairingV2.startPath, PairingV2.finishPath, PairingV2.legacyPath] {
            XCTAssertNotNil(server.preflight(MiniHTTPRequest(method: "POST", path: path,
                headers: ["content-length": "999999"], body: Data())))
        }
    }
}
