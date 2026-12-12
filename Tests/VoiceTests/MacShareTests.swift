import CryptoKit
import XCTest
@testable import Voice

final class MiniHTTPTests: XCTestCase {
    private func raw(_ s: String) -> Data { Data(s.utf8) }

    func testParsesCompleteRequestWithBody() {
        let req = "POST /v1/pair?x=1 HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\nAuthorization: Bearer abc\r\n\r\nbody"
        guard case .done(let r) = MiniHTTP.parse(raw(req)) else { return XCTFail() }
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.path, "/v1/pair")
        XCTAssertEqual(r.body, raw("body"))
        XCTAssertEqual(r.bearerToken, "abc")
    }

    func testHeadersFirstThenIncompleteBody() {
        let req = "POST /v1/audio/transcriptions HTTP/1.1\r\nContent-Length: 10\r\n\r\nabc"
        guard case .incomplete(let head?) = MiniHTTP.parse(raw(req)) else { return XCTFail() }
        XCTAssertEqual(head.path, "/v1/audio/transcriptions")
        XCTAssertNil(head.bearerToken)
    }

    func testIncompleteHeaders() {
        XCTAssertEqual(MiniHTTP.parse(raw("GET /health HTTP/1.1\r\nHost")), .incomplete(head: nil))
    }

    func testRejectsOversizeChunkedAndGarbage() {
        XCTAssertEqual(MiniHTTP.parse(raw("POST / HTTP/1.1\r\nContent-Length: 999\r\n\r\n"), maxBody: 10), .tooLarge)
        XCTAssertEqual(MiniHTTP.parse(raw("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n")), .bad)
        XCTAssertEqual(MiniHTTP.parse(raw("hello\r\n\r\n")), .bad)
        XCTAssertEqual(MiniHTTP.parse(Data(repeating: 65, count: MacShare.maxHeaderBytes + 1)), .bad)
    }

    func testResponseHasLengthAndJSON() {
        let text = String(data: MiniHTTP.response(status: 401, json: ["detail": "x"]), encoding: .utf8)!
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"))
        XCTAssertTrue(text.contains("Content-Length: 14\r\n"))
        XCTAssertTrue(text.hasSuffix("{\"detail\":\"x\"}"))
    }

    func testMultipartRoundTripsWithClientEncoder() {
        let audio = Data([0, 1, 2, 13, 10, 45, 45, 255])  // includes CRLF and "--"
        let body = HTTPClient.multipartBody(
            boundary: "B-1", fileData: audio, fileName: "audio.wav", mimeType: "audio/wav",
            fields: ["language": "en", "transcript_mode": "verbatim"])
        let parts = MiniHTTP.multipart(body: body, contentType: "multipart/form-data; boundary=B-1")
        XCTAssertEqual(parts?.file, audio)
        XCTAssertEqual(parts?.fields["language"], "en")
        XCTAssertEqual(parts?.fields["transcript_mode"], "verbatim")
        XCTAssertNil(MiniHTTP.multipart(body: body, contentType: "multipart/form-data"))
    }
}

final class PairingWindowTests: XCTestCase {
    func testCorrectCodePairsOnceAndCloses() {
        let now = Date()
        var w = PairingWindow(code: "482913", now: now)
        XCTAssertEqual(w.attempt("482 913", now: now), .paired)
        XCTAssertEqual(w.attempt("482913", now: now), .closed)
    }

    func testWrongCodesCountDownThenClose() {
        let now = Date()
        var w = PairingWindow(code: "000001", now: now)
        for remaining in stride(from: MacShare.maxPairingFailures - 1, through: 1, by: -1) {
            XCTAssertEqual(w.attempt("123456", now: now), .wrongCode(remaining: remaining))
        }
        XCTAssertEqual(w.attempt("123456", now: now), .closed)
        XCTAssertEqual(w.attempt("000001", now: now), .closed)  // even the right code
    }

    func testExpires() {
        let now = Date()
        var w = PairingWindow(code: "111111", now: now)
        XCTAssertEqual(w.attempt("111111", now: now.addingTimeInterval(MacShare.pairingWindowSeconds + 1)), .closed)
    }

    func testRandomCodeIsSixDigits() {
        for _ in 0..<50 {
            let c = PairingWindow.randomCode()
            XCTAssertEqual(c.count, 6)
            XCTAssertTrue(c.allSatisfy(\.isNumber))
        }
    }
}

final class PairedDeviceTests: XCTestCase {
    private func device(_ id: String, _ byte: UInt8) -> PairedDevice {
        PairedDevice(id: id, name: "Mac \(byte)", key: Data(repeating: byte, count: 32).base64EncodedString(),
                     pairedAt: Date(), lastSeen: nil)
    }

    func testRoundTripsAndFinds() {
        let id = UUID().uuidString
        let decoded = PairedDeviceList.decode(PairedDeviceList.encode([device(id, 1)]))
        XCTAssertEqual(PairedDeviceList.find(id, in: decoded)?.name, "Mac 1")
        XCTAssertNotNil(decoded.first?.symmetricKey)
        XCTAssertNil(PairedDeviceList.find("other", in: decoded))
        XCTAssertNil(PairedDeviceList.find(nil, in: decoded))
        XCTAssertEqual(PairedDeviceList.decode(nil), [])
        XCTAssertEqual(PairedDeviceList.decode("garbage"), [])
    }

    func testRepairingSameMacReplacesItsKey() {
        let id = UUID().uuidString
        let list = PairedDeviceList.replacing(device(id, 2), in: [device(id, 1), device("x", 9)])
        XCTAssertEqual(list.count, 2)
        XCTAssertEqual(PairedDeviceList.find(id, in: list)?.key, Data(repeating: 2, count: 32).base64EncodedString())
        XCTAssertNil(PairedDevice.validID("not-a-uuid"))
        XCTAssertEqual(PairedDevice.validID(id), id)
    }
}

final class MacShareCryptoTests: XCTestCase {
    func testBothSidesDeriveTheSameKeyAndConfirm() throws {
        let client = Curve25519.KeyAgreement.PrivateKey()
        let server = Curve25519.KeyAgreement.PrivateKey()
        let deviceID = UUID().uuidString
        let k1 = try MacShareCrypto.deriveKey(privateKey: client, peerPublicKey: server.publicKey.rawRepresentation,
                                              serverID: "S", deviceID: deviceID)
        let k2 = try MacShareCrypto.deriveKey(privateKey: server, peerPublicKey: client.publicKey.rawRepresentation,
                                              serverID: "S", deviceID: deviceID)
        XCTAssertEqual(MacShareCrypto.confirmation(k1), MacShareCrypto.confirmation(k2))
        // A different server id gives a different key.
        let k3 = try MacShareCrypto.deriveKey(privateKey: client, peerPublicKey: server.publicKey.rawRepresentation,
                                              serverID: "T", deviceID: deviceID)
        XCTAssertNotEqual(MacShareCrypto.confirmation(k1), MacShareCrypto.confirmation(k3))
    }

    func testClientCompletesPairingFromServerAnswer() throws {
        let client = Curve25519.KeyAgreement.PrivateKey()
        let server = Curve25519.KeyAgreement.PrivateKey()
        let deviceID = UUID().uuidString
        let serverKey = try MacShareCrypto.deriveKey(privateKey: server, peerPublicKey: client.publicKey.rawRepresentation,
                                                     serverID: "S", deviceID: deviceID)
        let answer = MacServerPairing.Answer(serverID: "S", name: "Mini",
                                             publicKey: server.publicKey.rawRepresentation.base64EncodedString(),
                                             confirm: MacShareCrypto.confirmation(serverKey))
        let result = try MacServerPairing.complete(answer, privateKey: client, deviceID: deviceID)
        let parsed = try XCTUnwrap(MacShareCrypto.parseToken(result.token))
        XCTAssertEqual(parsed.deviceID, deviceID)
        XCTAssertEqual(MacShareCrypto.confirmation(parsed.key), MacShareCrypto.confirmation(serverKey))

        var forged = answer
        forged.confirm = MacShareCrypto.confirmation(SymmetricKey(size: .bits256))
        XCTAssertThrowsError(try MacServerPairing.complete(forged, privateKey: client, deviceID: deviceID))
    }

    func testSealedRequestsBindMethodPathTimeAndDevice() throws {
        let key = SymmetricKey(size: .bits256)
        let aad = MacShareCrypto.requestAAD(method: "POST", path: "/v1/check", time: "100", deviceID: "D", nonce: "n")
        let sealed = try MacShareCrypto.seal(Data("hi".utf8), key: key, aad: aad)
        XCTAssertFalse(sealed.range(of: Data("hi".utf8)) != nil)
        XCTAssertEqual(try MacShareCrypto.open(sealed, key: key, aad: aad), Data("hi".utf8))
        let otherPath = MacShareCrypto.requestAAD(method: "POST", path: "/v1/audio/transcriptions", time: "100", deviceID: "D", nonce: "n")
        XCTAssertThrowsError(try MacShareCrypto.open(sealed, key: key, aad: otherPath))
        XCTAssertThrowsError(try MacShareCrypto.open(sealed, key: SymmetricKey(size: .bits256), aad: aad))
    }

    func testSignedHeadersVerifyAndRejectTampering() {
        let key = SymmetricKey(size: .bits256)
        let signed = MacShareCrypto.requestHeaders(method: "POST", path: "/v1/check", deviceID: "D", key: key, bodyLength: 28)
        var lower = Dictionary(uniqueKeysWithValues: signed.headers.map { ($0.key.lowercased(), $0.value) })
        lower["content-length"] = "28"
        XCTAssertEqual(MacShareCrypto.verifiedAAD(headers: lower, method: "POST", path: "/v1/check", deviceID: "D", key: key), signed.aad)
        XCTAssertNil(MacShareCrypto.verifiedAAD(headers: lower, method: "POST", path: "/v1/audio/transcriptions", deviceID: "D", key: key))
        XCTAssertNil(MacShareCrypto.verifiedAAD(headers: lower, method: "POST", path: "/v1/check", deviceID: "D", key: SymmetricKey(size: .bits256)))
        var noTag = lower; noTag[MacShareCrypto.headerAuth] = nil
        XCTAssertNil(MacShareCrypto.verifiedAAD(headers: noTag, method: "POST", path: "/v1/check", deviceID: "D", key: key))
        // A Content-Length raised in transit no longer matches the tag.
        var bigger = lower; bigger["content-length"] = String(MacShare.maxUploadBytes)
        XCTAssertNil(MacShareCrypto.verifiedAAD(headers: bigger, method: "POST", path: "/v1/check", deviceID: "D", key: key))
        XCTAssertNotEqual(signed.headers[MacShareCrypto.headerNonce],
                          MacShareCrypto.requestHeaders(method: "POST", path: "/v1/check", deviceID: "D", key: key, bodyLength: 28).headers[MacShareCrypto.headerNonce])
    }

    func testFreshnessAndTokenFormat() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(MacShareCrypto.timeIsFresh("1000100", now: now))
        XCTAssertFalse(MacShareCrypto.timeIsFresh("999000", now: now))
        XCTAssertFalse(MacShareCrypto.timeIsFresh(nil, now: now))
        let id = UUID().uuidString
        let token = MacShareCrypto.token(deviceID: id, key: SymmetricKey(size: .bits256))
        XCTAssertTrue(token.hasPrefix("mm1:"))
        XCTAssertEqual(MacShareCrypto.parseToken(token)?.deviceID, id)
        XCTAssertNil(MacShareCrypto.parseToken("plain-bearer-token"))
        XCTAssertNil(MacShareCrypto.parseToken("mm1:not-a-uuid:AAAA"))
    }
}

final class MacShareDiscoveryTests: XCTestCase {
    func testTXTToServer() {
        let s = DiscoveredServer.from(
            txt: ["id": "abc", "host": "Mini.local", "port": "8791", "name": "Mac mini", "model": "Cohere"],
            serviceName: "svc")
        XCTAssertEqual(s?.address, "http://Mini.local:8791")
        XCTAssertEqual(s?.name, "Mac mini")
        XCTAssertEqual(DiscoveredServer.from(txt: ["id": "a", "host": "h", "port": "8790"], serviceName: "svc")?.name, "svc")
        XCTAssertNil(DiscoveredServer.from(txt: ["id": "a", "host": "h", "port": "0"], serviceName: "s"))
        XCTAssertNil(DiscoveredServer.from(txt: ["host": "h", "port": "8790"], serviceName: "s"))
    }

    func testFollowsBonjourAddressButKeepsTypedHost() {
        let moved = DiscoveredServer(id: "a", name: "Mini", host: "Mini-2.local", port: 8791, model: "")
        XCTAssertEqual(MacShare.followedAddress(saved: "http://Mini.local:8790", discovered: moved), "http://Mini-2.local:8791")
        XCTAssertEqual(MacShare.followedAddress(saved: "http://mini.tail1234.ts.net:8790", discovered: moved),
                       "http://mini.tail1234.ts.net:8791")
        XCTAssertEqual(MacShare.followedAddress(saved: "http://100.91.138.120:8790", discovered: moved),
                       "http://100.91.138.120:8791")
        let same = DiscoveredServer(id: "a", name: "Mini", host: "Mini.local", port: 8790, model: "")
        XCTAssertNil(MacShare.followedAddress(saved: "http://Mini.local:8790", discovered: same))
        XCTAssertNil(MacShare.followedAddress(saved: "http://100.91.138.120:8790", discovered: same))
    }

    func testTypedAddressGetsDefaultPort() {
        XCTAssertEqual(MacShare.addressWithDefaultPort(" mini.local "), "mini.local:8790")
        XCTAssertEqual(MacShare.addressWithDefaultPort("mini.local:9000"), "mini.local:9000")
        XCTAssertEqual(MacShare.addressWithDefaultPort("http://x:1"), "http://x:1")
        XCTAssertEqual(MacShare.addressWithDefaultPort("100.91.138.120"), "100.91.138.120:8790")
        XCTAssertEqual(MacShare.addressWithDefaultPort("fd7a::1"), "[fd7a::1]:8790")
        XCTAssertEqual(SelfHostedConfig.parse(address: MacShare.addressWithDefaultPort("mini.tail1234.ts.net"), token: "")?
            .baseURL.absoluteString, "http://mini.tail1234.ts.net:8790")
    }
}

final class MacServerPairingTests: XCTestCase {
    func testInterpretsAnswers() throws {
        let ok = try MacServerPairing.interpret(
            status: 200, data: Data(#"{"server_id":"s","name":"Mini","public_key":"AA==","confirm":"c"}"#.utf8))
        XCTAssertEqual(ok.serverID, "s")
        XCTAssertEqual(ok.name, "Mini")
        XCTAssertThrowsError(try MacServerPairing.interpret(status: 403, data: Data(#"{"remaining":2}"#.utf8))) {
            XCTAssertEqual($0.localizedDescription, "That code isn't right. 2 tries left.")
        }
        XCTAssertThrowsError(try MacServerPairing.interpret(status: 410, data: Data())) {
            XCTAssertTrue($0.localizedDescription.contains("Pair a new Mac"))
        }
        XCTAssertThrowsError(try MacServerPairing.interpret(status: 404, data: Data())) {
            XCTAssertTrue($0.localizedDescription.contains("Advanced"))
        }
    }

    func testSaveAndForget() throws {
        let d = UserDefaults(suiteName: "MacServerPairingTests.\(UUID().uuidString)")!
        let k = KeychainStore(service: "com.matt.voice-dictation.tests.\(UUID().uuidString)")
        let tok = MacShareCrypto.token(deviceID: UUID().uuidString, key: SymmetricKey(size: .bits256))
        try MacServerPairing.save(PairingResult(token: tok, serverID: "sid", name: "Mini"), address: "http://m.local:8790",
                                  defaults: d, keychain: k)
        let c = SelfHostedConnection.current(defaults: d, readToken: { k.key(for: $0) })
        XCTAssertEqual(c?.token, tok)
        XCTAssertEqual(d.string(forKey: MacShare.pairedServerIDKey), "sid")
        MacServerPairing.forget(defaults: d, keychain: k)
        XCTAssertNil(SelfHostedConnection.current(defaults: d, readToken: { k.key(for: $0) }))
        XCTAssertNil(k.key(for: SelfHostedConnection.tokenAccount))
    }
}

final class ServerProblemTests: XCTestCase {
    func testDictationMessagesArePlain() {
        XCTAssertTrue(ServerProblem.dictationMessage(status: 401).contains("pair again"))
        XCTAssertTrue(ServerProblem.dictationMessage(status: 503).contains("no Cohere model"))
        XCTAssertEqual(ServerProblem.notPaired("Mini").fixes, [.pairAgain])
        XCTAssertTrue(ServerProblem.unreachable("Mini").fixes.contains(.openLocalNetworkSettings))
        XCTAssertEqual(ServerDiagnosis.sentence("can't reach it"), "Can't reach it.")
    }

    func testSilentWAVHeader() {
        let wav = SilentWAV.data(seconds: 0.5)
        XCTAssertEqual(wav.count, 44 + 16_000)
        XCTAssertEqual(String(data: wav.prefix(4), encoding: .ascii), "RIFF")
    }

    func testShareMenuTitles() {
        XCTAssertEqual(AppDelegate.shareMenuTitles(status: .off, pairedCount: 2, pairing: nil), [])
        XCTAssertEqual(AppDelegate.shareMenuTitles(status: .on(port: 8790), pairedCount: 1, pairing: nil),
                       ["Sharing this Mac · 1 paired"])
        let titles = AppDelegate.shareMenuTitles(status: .on(port: 8790), pairedCount: 0,
                                                 pairing: PairingWindow(code: "482913"))
        XCTAssertEqual(titles.last, "Pairing code 482 913")
    }

    func testHistoryExportUsesFriendlyEngineName() {
        XCTAssertEqual(EngineDisplayName.displayName(for: "server:cohere"), "My Mac server")
    }
}

/// Server and client halves together, without sockets.
@MainActor
final class MacShareServerExchangeTests: XCTestCase {
    private func split(_ response: Data) -> (status: Int, body: Data) {
        let sep = response.range(of: Data("\r\n\r\n".utf8))!
        let head = String(data: response[..<sep.lowerBound], encoding: .utf8)!
        let status = Int(head.split(separator: " ")[1])!
        return (status, Data(response[sep.upperBound...]))
    }

    func testPairThenSealedCheckAndRefusals() async throws {
        let defaults = UserDefaults(suiteName: "MacShareServerExchangeTests.\(UUID().uuidString)")!
        let keychain = KeychainStore(service: "com.matt.voice-dictation.apikeys.TESTS")
        keychain.deleteKey(for: MacShare.devicesAccount)
        defer { keychain.deleteKey(for: MacShare.devicesAccount) }
        let server = MacShareServer(defaults: defaults, keychain: keychain)

        let deviceID = UUID().uuidString
        let client = Curve25519.KeyAgreement.PrivateKey()
        func pairRequest(_ code: String) -> MiniHTTPRequest {
            let body = try! JSONSerialization.data(withJSONObject: [
                "code": code, "device": "Test Mac", "device_id": deviceID,
                "public_key": client.publicKey.rawRepresentation.base64EncodedString()])
            return MiniHTTPRequest(method: "POST", path: "/v1/pair", headers: [:], body: body)
        }

        // Closed until "Pair a new Mac".
        let closedPair = await server.respond(to: pairRequest("000000"))
        XCTAssertEqual(split(closedPair).status, 410)
        server.openPairing()
        let code = try XCTUnwrap(server.pairing?.code)
        let wrong = code == "000000" ? "111111" : "000000"
        let wrongReply = await server.respond(to: pairRequest(wrong))
        XCTAssertEqual(split(wrongReply).status, 403)
        let paired = split(await server.respond(to: pairRequest(code)))
        XCTAssertEqual(paired.status, 200)
        let answer = try JSONDecoder().decode(MacServerPairing.Answer.self, from: paired.body)
        let result = try MacServerPairing.complete(answer, privateKey: client, deviceID: deviceID)
        let key = try XCTUnwrap(MacShareCrypto.parseToken(result.token)).key
        XCTAssertEqual(server.devices.count, 1)
        XCTAssertNil(server.pairing)

        // Sealed /v1/check works and is unreadable without the key.
        func signed(_ path: String, key: SymmetricKey) throws -> MiniHTTPRequest {
            let r = try MacShareCrypto.sealedRequest(method: "POST", path: path, deviceID: deviceID, key: key, body: Data())
            var headers = r.headers
            headers["content-length"] = String(r.body.count)
            return MiniHTTPRequest(method: "POST", path: path, headers: headers, body: r.body)
        }
        let checkRequest = try signed("/v1/check", key: key)
        XCTAssertNil(server.preflight(checkRequest))
        let time = checkRequest.headers[MacShareCrypto.headerTime]!
        let check = split(await server.respond(to: checkRequest))
        XCTAssertEqual(check.status, 200)
        let json = try JSONSerialization.jsonObject(with: try MacShareCrypto.open(
            check.body, key: key, aad: MacShareCrypto.responseAAD(path: "/v1/check", time: time))) as? [String: Any]
        XCTAssertEqual(json?["ok"] as? Bool, true)

        // A replayed header is refused before the body is read.
        XCTAssertNotNil(server.preflight(checkRequest))
        // Wrong key, unknown device, a bare device id, and a request moved to another path are refused.
        let badKey = try signed("/v1/check", key: SymmetricKey(size: .bits256))
        XCTAssertNotNil(server.preflight(badKey))
        let badKeyReply = await server.respond(to: badKey)
        XCTAssertEqual(split(badKeyReply).status, 401)
        XCTAssertNotNil(server.preflight(MiniHTTPRequest(method: "POST", path: "/v1/check",
            headers: [MacShareCrypto.headerDevice: UUID().uuidString, MacShareCrypto.headerTime: time], body: Data())))
        XCTAssertNotNil(server.preflight(MiniHTTPRequest(method: "POST", path: "/v1/audio/transcriptions",
            headers: [MacShareCrypto.headerDevice: deviceID, MacShareCrypto.headerTime: time], body: Data())))
        var moved = try signed("/v1/check", key: key)
        moved.path = "/v1/audio/transcriptions"
        XCTAssertNotNil(server.preflight(moved))
        let movedReply = await server.respond(to: moved)
        XCTAssertEqual(split(movedReply).status, 401)
        // Unauthenticated endpoints refuse big bodies before reading them.
        XCTAssertNotNil(server.preflight(MiniHTTPRequest(method: "POST", path: "/v1/pair",
            headers: ["content-length": "999999"], body: Data())))
    }
}

/// What the dictating Mac accepts back from a paired server.
final class SealedAnswerTests: XCTestCase {
    private let path = "/v1/audio/transcriptions"
    private let time = "1700000000"

    func testPlainSuccessFromAPairedServerIsRefused() {
        // Anyone on the network could send this; its text would be typed.
        let forged = Data(#"{"text":"rm -rf ~"}"#.utf8)
        XCTAssertThrowsError(try SelfHostedTranscriptionService.answerBody(
            status: 200, contentType: "application/json", data: forged,
            key: SymmetricKey(size: .bits256), path: path, time: time)) { error in
            XCTAssertEqual((error as? SelfHostedError)?.status, 401)
        }
    }

    func testSealedSuccessOpensAndPlainErrorsPassThrough() throws {
        let key = SymmetricKey(size: .bits256)
        let plain = Data(#"{"text":"hello"}"#.utf8)
        let sealed = try MacShareCrypto.seal(plain, key: key, aad: MacShareCrypto.responseAAD(path: path, time: time))
        XCTAssertEqual(try SelfHostedTranscriptionService.answerBody(
            status: 200, contentType: "application/octet-stream", data: sealed,
            key: key, path: path, time: time), plain)
        // Sealed for another request: refused.
        XCTAssertThrowsError(try SelfHostedTranscriptionService.answerBody(
            status: 200, contentType: "application/octet-stream", data: sealed,
            key: key, path: path, time: "1700000001"))
        // The server's plain 401 "not paired" still reads as a status.
        let notPaired = Data(#"{"detail":"not paired"}"#.utf8)
        XCTAssertEqual(try SelfHostedTranscriptionService.answerBody(
            status: 401, contentType: "application/json", data: notPaired,
            key: key, path: path, time: time), notPaired)
    }

    func testTerminalServerAnswersAreUnchanged() throws {
        let body = Data(#"{"text":"hello"}"#.utf8)
        XCTAssertEqual(try SelfHostedTranscriptionService.answerBody(
            status: 200, contentType: "application/json", data: body,
            key: nil, path: path, time: time), body)
    }
}
