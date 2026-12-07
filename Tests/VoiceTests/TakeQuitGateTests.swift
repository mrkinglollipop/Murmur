import XCTest
@testable import Voice

final class TakeQuitGateTests: XCTestCase {
    func testWaitsWhileTakeInFlight() {
        XCTAssertTrue(TakeQuitGate.shouldKeepWaiting(takeInFlight: true, elapsed: 1))
    }

    func testStopsWaitingWhenIdle() {
        XCTAssertFalse(TakeQuitGate.shouldKeepWaiting(takeInFlight: false, elapsed: 0))
    }

    func testGivesUpAfterTimeout() {
        XCTAssertFalse(TakeQuitGate.shouldKeepWaiting(takeInFlight: true, elapsed: TakeQuitGate.timeout))
    }
}
