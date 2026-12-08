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
    func testStoresHashOnlyAndMatches() {
        let token = PairedDevice.newToken()
        XCTAssertEqual(token.count, 64)
        let d = PairedDevice(id: "1", name: "MacBook", tokenHash: PairedDevice.hash(token), pairedAt: Date(), lastSeen: nil)
        XCTAssertNotEqual(d.tokenHash, token)
        let json = PairedDeviceList.encode([d])
        XCTAssertFalse(json.contains(token))
        let decoded = PairedDeviceList.decode(json)
        XCTAssertEqual(PairedDeviceList.match(token, in: decoded)?.id, "1")
        XCTAssertNil(PairedDeviceList.match("nope", in: decoded))
        XCTAssertEqual(PairedDeviceList.decode(nil), [])
        XCTAssertEqual(PairedDeviceList.decode("garbage"), [])
    }

    func testRepairingSameMacRevokesOldKey() {
        let id = UUID().uuidString
        let old = PairedDevice(id: id, name: "MacBook", tokenHash: PairedDevice.hash("old"), pairedAt: Date(), lastSeen: nil)
        let other = PairedDevice(id: "x", name: "iMac", tokenHash: PairedDevice.hash("o"), pairedAt: Date(), lastSeen: nil)
        let new = PairedDevice(id: id, name: "MacBook", tokenHash: PairedDevice.hash("new"), pairedAt: Date(), lastSeen: nil)
        let list = PairedDeviceList.replacing(new, in: [old, other])
        XCTAssertEqual(list.count, 2)
        XCTAssertNil(PairedDeviceList.match("old", in: list))
        XCTAssertEqual(PairedDeviceList.match("new", in: list)?.id, id)
        XCTAssertNil(PairedDevice.validID("not-a-uuid"))
        XCTAssertEqual(PairedDevice.validID(id), id)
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
            status: 200, data: Data(#"{"token":"t","server_id":"s","name":"Mini"}"#.utf8))
        XCTAssertEqual(ok, PairingResult(token: "t", serverID: "s", name: "Mini"))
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

    func testSaveAndForget() {
        let d = UserDefaults(suiteName: "MacServerPairingTests.\(UUID().uuidString)")!
        let k = KeychainStore(service: "com.matt.voice-dictation.tests.\(UUID().uuidString)")
        MacServerPairing.save(PairingResult(token: "tok", serverID: "sid", name: "Mini"), address: "http://m.local:8790",
                              defaults: d, keychain: k)
        let c = SelfHostedConnection.current(defaults: d, readToken: { k.key(for: $0) })
        XCTAssertEqual(c?.token, "tok")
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
