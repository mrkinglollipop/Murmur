import XCTest
@testable import Voice

final class SelfHostedConfigTests: XCTestCase {
    func testParseAddsSchemeAndTrimsSlash() {
        let c = SelfHostedConfig.parse(address: " mini.local:8787/ ", token: " t ")
        XCTAssertEqual(c?.baseURL.absoluteString, "http://mini.local:8787")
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
