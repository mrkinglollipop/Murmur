import XCTest
@testable import Voice

final class SelfHostedConfigTests: XCTestCase {
    func testParseAddsSchemeAndTrimsSlash() {
        let c = SelfHostedConfig.parse(address: " mini.local:8790/ ", token: " t ")
        XCTAssertEqual(c?.baseURL.absoluteString, "http://mini.local:8790")
        XCTAssertEqual(c?.token, "t")
    }
    func testParseKeepsHTTPS() {
        XCTAssertEqual(SelfHostedConfig.parse(address: "https://x.example.com", token: "")?.baseURL.scheme, "https")
    }
    func testParseRejectsEmptyAndBadScheme() {
        XCTAssertNil(SelfHostedConfig.parse(address: "  ", token: ""))
        XCTAssertNil(SelfHostedConfig.parse(address: "ftp://x", token: ""))
    }
}

final class SelfHostedConnectionTests: XCTestCase {
    private func suite() -> UserDefaults {
        let d = UserDefaults(suiteName: "SelfHostedConnectionTests.\(UUID().uuidString)")!
        return d
    }
    func testOffByDefault() {
        XCTAssertNil(SelfHostedConnection.current(defaults: suite(), readToken: { _ in "t" }))
    }
    func testOnReadsAddressAndToken() {
        let d = suite()
        d.set(true, forKey: SelfHostedConnection.useKey)
        d.set("mini.local:8790", forKey: SelfHostedConnection.addressKey)
        let c = SelfHostedConnection.current(defaults: d, readToken: { $0 == "selfHostedServer" ? "tok" : nil })
        XCTAssertEqual(c?.baseURL.absoluteString, "http://mini.local:8790")
        XCTAssertEqual(c?.token, "tok")
    }
    func testEngineHistoryName() {
        XCTAssertEqual(EngineDisplayName.displayName(for: "server:cohere"), "My Mac server")
    }
}

final class SelfHostedFallbackTests: XCTestCase {
    func testFallbackDefaultsOn() {
        let d = UserDefaults(suiteName: "SelfHostedFallback.\(UUID().uuidString)")!
        XCTAssertTrue(SelfHostedConnection.fallbackEnabled(d))
        d.set(false, forKey: SelfHostedConnection.fallbackKey)
        XCTAssertFalse(SelfHostedConnection.fallbackEnabled(d))
    }
}
