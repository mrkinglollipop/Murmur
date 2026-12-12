import Foundation
import XCTest
@testable import Voice

/// Audit batch 2 (M3): a cancelled or superseded pairing must not switch
/// the active server when its reply arrives late.
final class PairingAttemptsTests: XCTestCase {
    func testOnlyTheLatestUncancelledAttemptCounts() {
        var attempts = PairingAttempts()
        let first = attempts.begin()
        XCTAssertTrue(attempts.isCurrent(first))

        let second = attempts.begin()
        XCTAssertFalse(attempts.isCurrent(first), "a superseded reply is dropped")
        XCTAssertTrue(attempts.isCurrent(second))

        attempts.cancel()
        XCTAssertFalse(attempts.isCurrent(second), "a reply after Cancel is dropped")
        XCTAssertNil(attempts.current)
    }
}
